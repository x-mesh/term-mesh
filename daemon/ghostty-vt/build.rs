use std::env;
use std::path::PathBuf;

/// Zig triple of the prebuilt asset for the Rust target being built. Must
/// match the names `scripts/fetch-libghostty-vt.sh` accepts.
fn zig_target() -> String {
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    match (os.as_str(), arch.as_str()) {
        ("macos", "aarch64") => "aarch64-macos".into(),
        ("linux", "x86_64") => "x86_64-linux-gnu.2.17".into(),
        ("linux", "aarch64") => "aarch64-linux-gnu.2.17".into(),
        _ => panic!(
            "ghostty-vt: no prebuilt libghostty-vt for target {os}/{arch}. \
             Build it from the ghostty submodule and set GHOSTTY_VT_LIB_DIR to its lib directory."
        ),
    }
}

fn cache_lib_dir() -> PathBuf {
    let sha_file = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("GHOSTTY_SHA");
    let sha = std::fs::read_to_string(&sha_file)
        .unwrap_or_else(|e| panic!("ghostty-vt: cannot read {}: {e}", sha_file.display()));
    let root = env::var_os("TERMMESH_LIBGHOSTTY_VT_CACHE_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env::var_os("HOME").expect("ghostty-vt: HOME is not set"))
                .join(".cache/term-mesh/libghostty-vt")
        });
    root.join(sha.trim()).join(zig_target()).join("lib")
}

fn main() {
    println!("cargo:rerun-if-env-changed=GHOSTTY_VT_LIB_DIR");
    println!("cargo:rerun-if-env-changed=TERMMESH_LIBGHOSTTY_VT_CACHE_DIR");
    println!("cargo:rerun-if-changed=GHOSTTY_SHA");

    let lib_dir = match env::var_os("GHOSTTY_VT_LIB_DIR") {
        Some(dir) => PathBuf::from(dir),
        None => cache_lib_dir(),
    };
    let lib = lib_dir.join("libghostty-vt.a");
    println!("cargo:rerun-if-changed={}", lib.display());
    if !lib.is_file() {
        panic!(
            "ghostty-vt: {} not found. Run `./scripts/fetch-libghostty-vt.sh` \
             (add `--target {}` when cross-compiling), or set GHOSTTY_VT_LIB_DIR.",
            lib.display(),
            zig_target()
        );
    }
    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=static=ghostty-vt");
}
