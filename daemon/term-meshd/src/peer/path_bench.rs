use super::{
    framing,
    surface::{surface_id_from_name, PtySurface},
};
use peer_proto::v1::{envelope::Payload, input::Kind, Envelope, Input};
use std::{
    alloc::{GlobalAlloc, Layout, System},
    sync::atomic::{AtomicU64, Ordering::Relaxed},
    time::{Duration, Instant},
};

struct Meter;
static ALLOC: AtomicU64 = AtomicU64::new(0);
#[global_allocator]
static METER: Meter = Meter;
// Forward every layout unchanged. Count cumulative Rust allocation requests, not RSS or native allocations.
unsafe impl GlobalAlloc for Meter {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 {
        ALLOC.fetch_add(l.size() as u64, Relaxed);
        System.alloc(l)
    }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
        System.dealloc(p, l)
    }
    unsafe fn realloc(&self, p: *mut u8, l: Layout, n: usize) -> *mut u8 {
        ALLOC.fetch_add(n as u64, Relaxed);
        System.realloc(p, l, n)
    }
    unsafe fn alloc_zeroed(&self, l: Layout) -> *mut u8 {
        ALLOC.fetch_add(l.size() as u64, Relaxed);
        System.alloc_zeroed(l)
    }
}
// Fixed log2 nanosecond buckets avoid allocating or taking a profiler mutex on reader threads.
static HIST: [[AtomicU64; 64]; 3] = [const { [const { AtomicU64::new(0) }; 64] }; 3];
thread_local! { pub(super) static READER_FD:std::cell::Cell<i32>=const{std::cell::Cell::new(-1)}; }
// Correlation by byte offset is valid only for this unfiltered ASCII workload.
// One shard per FD keeps different panes off the same lock in the common case.
#[derive(Default)]
struct ReadTimes {
    end: u64,
    pending: std::collections::VecDeque<(u64, Instant)>,
}
static READS: [std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<i32, ReadTimes>>>;
    128] = [const { std::sync::LazyLock::new(Default::default) }; 128];
pub(super) fn pump_read(fd: i32, n: usize) {
    let now = Instant::now();
    let mut m = READS[fd as usize % 128].lock().unwrap();
    let h = m.entry(fd).or_default();
    h.end += n as u64;
    h.pending.push_back((h.end, now));
}
pub(super) fn broadcast_end(end: u64) {
    let now = Instant::now();
    let fd = READER_FD.get();
    if fd < 0 {
        return;
    }
    let mut m = READS[fd as usize % 128].lock().unwrap();
    if let Some(h) = m.get_mut(&fd) {
        while h.pending.front().is_some_and(|(off, _)| *off <= end) {
            let (_, t) = h.pending.pop_front().unwrap();
            observe(2, now - t)
        }
    }
}
pub(super) fn observe(k: usize, d: Duration) {
    let n = d.as_nanos().max(1) as u64;
    HIST[k][n.ilog2() as usize].fetch_add(1, Relaxed);
}
fn report(label: &str, mut ns: Vec<u64>) {
    ns.sort_unstable();
    assert!(!ns.is_empty());
    let q = |p: usize| ns[(ns.len() * p).div_ceil(1000) - 1];
    println!(
        "{label} n={} p50_ns={} p99_ns={} p999_ns={}",
        ns.len(),
        q(500),
        q(990),
        q(999)
    );
}
fn ru() -> (i64, i64) {
    let mut r = std::mem::MaybeUninit::uninit();
    assert_eq!(
        unsafe { libc::getrusage(libc::RUSAGE_SELF, r.as_mut_ptr()) },
        0
    );
    let r = unsafe { r.assume_init() };
    (r.ru_nvcsw as i64, r.ru_nivcsw as i64)
}
#[tokio::test(flavor = "current_thread")]
#[ignore]
async fn input_ready_frame() {
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("input.sock");
    let manager = std::sync::Arc::new(super::surface::PtyManager::new());
    let id = surface_id_from_name("bench-input");
    let s = PtySurface::spawn(
        id.clone(),
        "bench".into(),
        "/bin/sh",
        &["-c", "stty raw -echo; exec cat >/dev/null"],
        80,
        24,
        None,
    )
    .unwrap();
    manager.insert_surface(s.clone());
    let (stop, rx) = tokio::sync::watch::channel(false);
    let server = tokio::spawn(super::server::serve_with_manager(sock.clone(), rx, manager));
    tokio::time::timeout(Duration::from_secs(3), async {
        while !sock.exists() {
            tokio::time::sleep(Duration::from_millis(1)).await
        }
    })
    .await
    .unwrap();
    let (_rx, mut tx, _) =
        super::server::integration_tests::attach_surface_by(&sock, "input", Some(id.clone())).await;
    let mut env = Envelope {
        seq: 5,
        correlation_id: 0,
        payload: Some(Payload::Input(Input {
            surface_id: id,
            kind: Some(Kind::Keys(vec![b'k'])),
        })),
    };
    let mut samples = Vec::with_capacity(10000);
    let a = ALLOC.load(Relaxed);
    tokio::time::timeout(Duration::from_secs(15), async {
        for _ in 0..10000 {
            env.seq += 1;
            framing::write_envelope(&mut tx, &env).await.unwrap();
            KEY_DONE.notified().await;
            samples.push(KEY_NS.load(Relaxed));
        }
    })
    .await
    .unwrap();
    let allocated = ALLOC.load(Relaxed) - a;
    s.hangup();
    stop.send(true).unwrap();
    server.await.unwrap().unwrap();
    println!("process_alloc_requested_bytes={allocated}");
    report("socket_header_received_to_master_write_return", samples);
}
static CLOCK: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
pub(super) fn tick() -> u64 {
    CLOCK.get_or_init(Instant::now).elapsed().as_nanos() as u64 + 1
}
pub(super) static KEY_START: AtomicU64 = AtomicU64::new(0);
static KEY_NS: AtomicU64 = AtomicU64::new(0);
static KEY_DONE: tokio::sync::Notify = tokio::sync::Notify::const_new();
pub(super) fn wrote_key() {
    let t = KEY_START.swap(0, Relaxed);
    if t != 0 {
        KEY_NS.store(tick() - t, Relaxed);
        KEY_DONE.notify_one();
    }
}
#[tokio::test(flavor = "current_thread")]
#[ignore]
async fn output_fanout() {
    super::fd_limit::ensure_raised();
    for shard in &READS {
        shard.lock().unwrap().clear();
    }
    let panes: usize = std::env::var("TM_PATH_BENCH_OUTPUT_PANES")
        .unwrap_or_else(|_| "56".into())
        .parse()
        .unwrap();
    assert!((1..=56).contains(&panes));
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("peer.sock");
    let manager = std::sync::Arc::new(super::surface::PtyManager::new());
    let (stop, rx) = tokio::sync::watch::channel(false);
    let server = tokio::spawn(super::server::serve_with_manager(
        sock.clone(),
        rx,
        manager.clone(),
    ));
    tokio::time::timeout(Duration::from_secs(3), async {
        while !sock.exists() {
            tokio::time::sleep(Duration::from_millis(1)).await
        }
    })
    .await
    .unwrap();
    let bytes = 1024 * 1024usize;
    let mut surfaces = vec![];
    let mut readers = vec![];
    for n in 0..panes {
        let id = surface_id_from_name(&format!("bench-{n}"));
        let s=PtySurface::spawn(id,"bench".into(),"/bin/sh", &["-c","stty -echo; printf R; read go; dd if=/dev/zero bs=65536 count=16 2>/dev/null | LC_ALL=C tr '\\000' x"],80,24,None).unwrap();
        manager.insert_surface(s.clone());
        for client in 0..2 {
            let (mut r, w, _) = super::server::integration_tests::attach_surface_by(
                &sock,
                &format!("bench-{n}-{client}"),
                Some(s.surface_id.clone()),
            )
            .await;
            readers.push(tokio::spawn(async move {
                let _keep_writer = w;
                let mut got = 0;
                let mut expected = None;
                while got < bytes {
                    let Some(Payload::PtyData(c)) =
                        framing::read_envelope(&mut r).await.unwrap().payload
                    else {
                        continue;
                    };
                    if let Some(e) = expected {
                        assert_eq!(c.byte_seq, e)
                    }
                    expected = Some(c.byte_seq + c.payload.len() as u64);
                    got += c.payload.iter().filter(|&&b| b == b'x').count();
                }
                assert_eq!(got, bytes);
            }));
        }
        surfaces.push(s);
    }
    for row in &HIST {
        for h in row {
            h.store(0, Relaxed);
        }
    }
    let lag = tokio::spawn(async {
        let mut v = Vec::new();
        let mut next = tokio::time::Instant::now();
        loop {
            next += Duration::from_millis(1);
            tokio::time::sleep_until(next).await;
            v.push(next.elapsed().as_nanos() as u64);
            if STOP.load(Relaxed) != 0 {
                return v;
            }
        }
    });
    tokio::task::yield_now().await;
    let a = ALLOC.load(Relaxed);
    let switches = ru();
    let t = Instant::now();
    for s in &surfaces {
        s.write_all(b"go\n").unwrap();
    }
    tokio::time::timeout(Duration::from_secs(60), async {
        for r in readers {
            r.await.unwrap()
        }
    })
    .await
    .unwrap();
    let elapsed = t.elapsed();
    let alloc = ALLOC.load(Relaxed) - a;
    let end = ru();
    STOP.store(1, Relaxed);
    report("worker_timer_lag", lag.await.unwrap());
    println!("panes={panes} subscribers=2 bytes_per_sec={} process_alloc_requested_bytes={alloc} voluntary={} involuntary={}",(panes*bytes) as f64/elapsed.as_secs_f64(),end.0-switches.0,end.1-switches.1);
    for (i, label) in [
        "reader_read_to_submit_upper_bound",
        "replay_lock_wait_upper_bound",
        "pty_read_to_broadcast_upper_bound",
    ]
    .iter()
    .enumerate()
    {
        let mut v = vec![];
        for (b, h) in HIST[i].iter().enumerate() {
            v.extend(std::iter::repeat_n(
                (2u64 << b).wrapping_sub(1),
                h.load(Relaxed) as usize,
            ));
        }
        report(label, v);
    }
    for s in surfaces {
        s.hangup();
    }
    stop.send(true).unwrap();
    server.await.unwrap().unwrap();
}
static STOP: AtomicU64 = AtomicU64::new(0);
#[test]
#[ignore]
fn upgrade_codec() {
    use super::handoff;
    use std::os::unix::process::CommandExt;
    const LABEL: &str = "peer::path_bench::upgrade_codec";
    if let Some(file) = std::env::var_os("TM_PATH_BENCH_LOAD") {
        let a = ALLOC.load(Relaxed);
        let t = Instant::now();
        let data = std::fs::read(file).unwrap();
        let h = handoff::decode(&data).unwrap();
        let ns = t.elapsed().as_nanos();
        assert!(h
            .manager
            .surfaces
            .iter()
            .all(|s| s.replay.len() == 8192 && s.replay.iter().all(|(_, b)| b.len() == 4096)));
        println!(
            "post_exec_read_decode_ns={ns} process_alloc_requested_bytes={}",
            ALLOC.load(Relaxed) - a
        );
        return;
    }
    if let Some(file) = std::env::var_os("TM_PATH_BENCH_DUMP") {
        let n: usize = std::env::var("TM_PATH_BENCH_PANES")
            .unwrap_or_else(|_| "1".into())
            .parse()
            .unwrap();
        assert!((1..=56).contains(&n));
        let mut h = handoff::tests::sample();
        let mut template = h.manager.surfaces.remove(0);
        h.manager.surfaces.clear();
        template.byte_seq = 32 << 20;
        template.replay = (0..8192).map(|i| (i * 4096, vec![b'x'; 4096])).collect();
        for i in 1..n {
            let mut s = template.clone();
            s.surface_id = surface_id_from_name(&i.to_string());
            h.manager.surfaces.push(s);
        }
        h.manager.surfaces.push(template);
        let a = ALLOC.load(Relaxed);
        let t = Instant::now();
        crate::live_upgrade::write_private(std::path::Path::new(&file), &handoff::encode_parts(&h))
            .unwrap();
        println!(
            "encode_write_fsync_ns={} process_alloc_requested_bytes={}",
            t.elapsed().as_nanos(),
            ALLOC.load(Relaxed) - a
        );
        let e = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", LABEL, "--nocapture"])
            .env_remove("TM_PATH_BENCH_DUMP")
            .env("TM_PATH_BENCH_LOAD", file)
            .exec();
        panic!("exec failed: {e}");
    }
    let dir = tempfile::tempdir().unwrap();
    let mut times = [vec![], vec![]];
    for _ in 0..5 {
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", LABEL, "--nocapture"])
            .env("TM_PATH_BENCH_DUMP", dir.path().join("dump"))
            .output()
            .unwrap();
        assert!(child.status.success(), "{:?}", child);
        let out = String::from_utf8(child.stdout).unwrap();
        for (i, key) in ["encode_write_fsync_ns=", "post_exec_read_decode_ns="]
            .iter()
            .enumerate()
        {
            let (_, tail) = out.split_once(key).unwrap();
            println!("{key}{}", tail.lines().next().unwrap());
            times[i].push(tail.split_whitespace().next().unwrap().parse().unwrap());
        }
    }
    for (name, v) in ["dump", "post_exec_load"].into_iter().zip(times) {
        report(name, v)
    }
}
