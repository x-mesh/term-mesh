# Mobile Remote Control over Tailscale

Last updated: August 25, 2026
Status: Implemented and verified. Supersedes the 2026-08-21
"Tailscale Serve 기반 모바일 리더 제어면" plan (mem-mesh decision `c0220ed0`).
Code references are against `develop` 7f2be7ad.

Related: [discord-remote-bridge.md](./discord-remote-bridge.md) (contract-first
decision this design consumes), [peer-federation.md](./peer-federation.md),
[peer-linux-host.md](./peer-linux-host.md) (dashboard forwarding precedent),
[native-agent-panes.md](./native-agent-panes.md).

## 0. 결정 요약

1. 제어 단위는 surface(pane)다. team leader는 `kind=leader`인 surface 한 종류이며,
   리더 pane에서만 켜면 "리더만 제어"가 별도 모드 없이 성립한다.
2. 켜는 손잡이는 pane 안에서 치는 `/rc on|off|status` 스킬이고, 스킬은
   `tm-agent remote`를 호출할 뿐이다. 앱 Settings의 "Show All Panes"(기본 꺼짐)를
   켜면 모든 pane이 자동으로 등록된다(§4.1). 실체는 daemon의 exposure registry와
   모바일 listener다. Claude Code와 Codex는 같은 스킬 파일 쌍을 쓴다.
3. 새 원격 프로토콜을 만들지 않는다. app socket의 `team.read` / `team.leader.send`
   / `surface.read_text` / `surface.send_text` / `surface.send_key`와 daemon의
   per-surface 화면 모델(기본 libghostty-vt, `TERMMESH_PEER_SCREEN_ENGINE=vt100`이면 vt100)을 재사용한다.
4. listener는 term-meshd 안의 별도 loopback HTTP(기본 `127.0.0.1:9877`)이며 기존
   dashboard(`:9876`)와 Router를 공유하지 않는다. non-loopback bind는 없다.
5. 외부 노출과 사용자 신원은 Tailscale Serve가 맡는다. 인증 모드 기본값은
   `tailscale`(fail closed)이고, `loopback`은 개발 전용이다. Funnel은 지원하지 않는다.
6. 쓰기는 텍스트(durable request 또는 send_text)와 고정 allowlist 키만 허용한다.
7. Phase 1은 Tailscale 없이 localhost에서 끝내고, Phase 2에서 Serve를 붙이며,
   relay(peer host) surface는 Phase 3에서 다룬다.
8. 푸시 알림과 Tailscale Funnel은 범위 밖이다. 터미널 미러와 Claude/Codex
   session 기반 구조화 Chat은 구현됐다.

## 1. 목표, 범위, 단계

모바일 브라우저에서 term-mesh pane 안의 에이전트(Claude Code, Codex 등) 화면을
읽고 답변 텍스트와 소수의 키를 보낸다. Claude Code `/remote-control`의 term-mesh
판이다. 벤더 relay 없이 tailnet 안에서 동작하고, Codex처럼 동등 기능이 없는 CLI에도
같은 방식으로 적용된다.

### 범위 밖 (v1)

- 푸시 알림
- 브라우저 풀 터미널(xterm.js), 임의 키 입력, WebSocket/SSE 스트리밍
- Tailscale Funnel, 기존 dashboard API의 tailnet 노출
- task create/delegate/approve 같은 팀 제어
- 임의 CLI session을 위한 범용 transcript adapter(현재 Claude/Codex 지원)

### 단계

| Phase | 내용 | 검증 |
|---|---|---|
| 1 | registry, `tm-agent remote`, `/rc` 스킬, loopback listener, 모바일 페이지 | localhost(`auth=loopback`) + mac-sub socket E2E |
| 2 | Tailscale Serve 연동, 신원 헤더 인증, Settings 토글 | tailnet 실기기 |
| 3 | peer host(relay) surface | peer E2E |

## 2. 재사용하는 기존 배선

설계가 기대는 사실은 전부 코드로 확인했다.

| 배선 | 위치 | 이 설계에서의 역할 |
|---|---|---|
| `team.read {agent_name: "leader", lines}` — GUI 리더 pane의 Ghostty scrollback | `Sources/TerminalController.swift` `asyncTeamRead` | 리더 화면 읽기 |
| `team.leader.send {text, request_id?}` — durable leader request board + wake instruction; `team.leader.request.list/take/complete` | 같은 파일 `asyncTeamLeaderSend` | 리더에게 답변, 재시도 idempotent |
| `surface.read_text {surface_id, lines, scrollback}` / `surface.send_text {surface_id, text}` / `surface.send_key {surface_id, key}` | `Sources/TerminalController+Surface.swift` `v2Surface*`, `v2ResolveWorkspace` | 일반 pane 읽기·쓰기·키 |
| GUI pane env: `TERMMESH_SURFACE_ID` = panel UUID, `TERMMESH_DAEMON_UNIX_PATH` = 인스턴스 daemon socket | `Sources/GhosttyTerminalView.swift:750`, `:770` | pane 자기 식별, daemon 도달 |
| daemon surface env: `TERMMESH_SURFACE_ID`(hex), `CMUX_SURFACE_ID`, `TERMMESH_SOCKET`(그 host의 daemon control socket). 내부 identity는 마지막에 덧붙어 client env로 위조 불가 | `daemon/term-meshd/src/peer/surface.rs:2336` `identity_environment`, 적용 `:938`(PTY), `:1176`(agent), precedence 테스트 `:3660` | 원격 pane 자기 식별 |
| daemon socket 경로: `default_socket_path()`가 `TERMMESH_DAEMON_UNIX_PATH`를 존중해 bind | `daemon/term-meshd/src/socket.rs:1116`, `main.rs:455` | 주입값과 실제 경로 일치 |
| `tm-agent`의 daemon socket 해석 순서 `detect_watch_socket` | `daemon/term-mesh-cli/src/tm_agent.rs:12342` | `tm-agent remote`가 재사용 |
| per-surface `ScreenModel`(기본 libghostty-vt, 선택 시 `vt100::Parser`), GridSnapshot = `ScreenModel::snapshot()` | `daemon/term-meshd/src/peer/surface.rs` `ScreenModel` | headless surface 화면 텍스트(`PtySurface::screen_text()`) |
| 키 이름→바이트 표 `key_bytes()` (테스트 포함) | `daemon/term-mesh-cli/src/peer.rs:2092` | 키 allowlist 바이트 |
| `ghostty_surface_render_grid_json_v2` (cmux fork, "mobile mirrors"용): active area + scrollback N행을 `styles`/`row_spans`/`scrollback_spans`/`cursor`가 든 JSON 프레임으로 export | `ghostty/include/ghostty.h:1437`, `ghostty/src/apprt/embedded.zig` `buildRenderGridJson` | 앱 RPC `surface.read_screen_grid` → 색·dim·반전·정확한 커서가 있는 화면 |
| daemon RPC 이름 규칙 `watch.on/off/status`, HTTP→app socket proxy `rpc_team_socket` | `daemon/term-meshd/src/socket.rs`, `http.rs` | `remote.*` RPC, listener proxy |
| leader command 설치 관례: Claude command + Codex prompt + managed 목록 + IME alias | `scripts/copy-claude-commands.sh`, `Sources/ClaudeCommandInstaller.swift`, `Sources/GhosttySurfaceScrollView.swift` `imeSlashCommandAliases()` | `/rc` 스킬 설치 |
| peer tunnel이 원격 dashboard를 로컬 `19876+`로 forward | `Sources/PeerSSHTunnel.swift:142-262`, [peer-linux-host.md](./peer-linux-host.md) | Phase 3 relay 경로 |
| Tailscale Serve 신원 헤더 `Tailscale-User-Login`, `Tailscale-User-Name`; tagged device·Funnel 트래픽에는 없음 | Tailscale KB 1312 | 인증 |

## 3. 아키텍처

```
phone (Safari / PWA)
  │  Phase 2: https://<mac>.<tailnet>.ts.net   (tailscale serve → 127.0.0.1:9877)
  ▼
term-meshd mobile listener  127.0.0.1:9877
  │  auth: loopback(dev) | tailscale(Tailscale-User-Login ∈ allowlist)
  │  exposure registry: surface_id → {kind, team, keys, owner, expires}
  ├─ GUI surface ────── app Unix socket ──┬─ kind=leader: team.read / team.leader.send / surface.send_key
  │                                       └─ kind=pane:   surface.read_text / send_text / send_key
  ├─ daemon surface ─── in-process ──────── screen_text() / Input
  └─ peer host (Phase 3) ── 기존 SSH forward ── 원격 term-meshd의 같은 listener
```

원칙:

- host가 source of truth다. listener는 읽기 projection과 입력 forwarder일 뿐 상태를
  갖지 않는다(registry와 request_id 중복 방지 창 제외).
- 노출은 기본적으로 surface 단위 opt-in이다. 켜지 않은 surface는 목록에도 없다.
  "Show All Panes"를 켠 동안에는 반대로 숨긴 pane만 빠진다.
- 강한 API(spawn, terminate, process stop, task mutation)는 `:9877`에 존재하지 않는다.
- 인증 실패의 기본값은 거부다. 헤더가 없으면 403이다.

## 4. 구성 요소

### 4.1 Exposure registry와 `remote.*` RPC (daemon)

```
entry {
  surface_id     GUI: panel UUID / daemon: hex id (agent: native pane의 panel UUID)
  kind           leader | pane | agent
  team_name      kind=leader|agent일 때 필수
  agent_name     kind=agent일 때 필수 (팀 구성원 이름)
  agent_cli      claude | codex | … (pane 프로필 또는 SurfaceInfo.agent_cli)
  keys           safe | none        (기본 safe)
  owner          등록 요청자 (CLI면 로컬 사용자, HTTP면 tailnet login)
  created_at, expires_at            (기본 TTL 24h)
  auto           "Show All Panes"가 등록했으면 true, `/rc on`이나 헤더 버튼이면 false
  workspace_id, workspace_title     목록 화면의 묶음
  attention      {id, text, at}     앱에서 아직 읽지 않은 알림 (없으면 null)
  this_host      true면 이 Mac의 daemon이 가진 pane (relay 표시를 하지 않음)
  origin_surface this_host pane의 daemon surface id. CLI 프로세스는 이 id로 태그된다
  custom_title   사용자가 직접 붙인 제목이면 true
}
```

daemon control socket RPC. 이름은 `watch.*`를 따른다.

| RPC | 입력 | 출력 |
|---|---|---|
| `remote.on` | `{surface_id, kind, team_name?, app_socket?, agent_cli?, title?, cwd?, keys?, ttl_secs?, owner?}` | `{entry, url, listener_enabled}` |
| `remote.off` | `{surface_id}` | `{removed: bool}` |
| `remote.sync` | `{app_socket, entries: [remote.on 입력], show?: [surface_id]}` | `{hidden, rejected, count}`. 그 app의 `auto` entry를 `entries`로 통째로 바꾼다 |
| `remote.status` | `{surface_id?}` | entry 또는 전체 목록과 `listener_enabled`, `listener_serving`. `listener_enabled`는 daemon에 적용된 설정이고, `listener_serving`은 listener가 바인드에 성공해 지금 연결을 받는지다. `listener_configurable`은 `remote.configure`를 쓸 수 있는 daemon이라는 표시다 |
| `remote.configure` | `{enabled, addr?, auth?, allowed_logins?}` | `{listener_enabled, listener_serving, listener_addr, listener_error}`. 매번 전체 설정을 보내며, daemon을 소유한 app만 부를 수 있다(§4.4) |
| `remote.list` | `{}` | 만료 entry와 app socket이 사라진 entry를 prune한 뒤 반환(`pruned` 포함). surface 자체의 소멸은 listener가 app의 `not_found`로 관찰해 lazy하게 제거 |

`app_socket`은 `tm-agent remote on`이 pane env의 `TERMMESH_SOCKET_PATH`에서 읽어
넘긴다. listener는 이 경로로만 그 surface에 접근하므로 socket 탐색이 필요 없다.

v1은 in-memory다. daemon 재시작 후에는 `/rc on`을 다시 친다.

#### 모든 pane 표시 (`remote.sync`)

앱의 `MobilePaneSync`가 2초마다 모든 main window의 pane 목록을 만들고, 내용이 바뀌었거나
마지막 전송 뒤 30초가 지났을 때만 `remote.sync`를 보낸다. entry의 TTL은 90초다. 그래서
앱이 종료되면 등록이 저절로 만료되고, daemon이 재시작되면 다음 전송 때 되살아난다.

- 수동 entry(`/rc on`, 헤더 버튼)의 `keys`, session, 만료 시각은 바꾸지 않는다. 제목과
  workspace 같은 표시 정보만 갱신한다.
- 헤더의 휴대폰 버튼이나 `/rc off`로 끈 pane은 숨김 목록에 들어가 다시 등록되지 않는다.
  헤더 버튼이나 `/rc on`으로 되돌린다. 숨김 목록은 앱의 UserDefaults에 최근 500개까지
  남는다.
- 숨김은 daemon이 가진 셸이면 surface id로, 앱이 직접 띄운 셸이면 panel UUID로 기억한다.
  panel UUID는 앱을 다시 켜면 바뀌므로 후자는 재시작 뒤 다시 표시된다.
- 브라우저 pane은 등록하지 않는다.
- 켜져 있는 동안 앱은 App Nap에 들어가지 않는다. 가려진 앱의 전송이 90초보다 늦어지면 목록이
  비기 때문이다. Mac의 잠자기는 막지 않는다.

### 4.2 `tm-agent remote`

```
tm-agent remote on  [--terminal] [--keys safe|none] [--ttl 12h] [--surface <id>] [--leader]
tm-agent remote on  --agent <name> [--terminal] [--ttl 12h]   # 리더 pane에서 다른 팀 에이전트를
tm-agent remote off [--surface <id>]
tm-agent remote status
```

기본값은 채팅이다. pane env에 `TERMMESH_AGENT_NAME`이 있으면(팀 에이전트 pane) 이름 없이도
그 에이전트를 대상으로 잡고, app socket `team.status`로 `panel_id`·`cli`를 찾은 뒤
`team.agent.transcript`를 한 번 물어 native pane이면 `kind=agent`(채팅), 아니면(`not_native`)
`kind=pane`(터미널 미러)로 등록한다. `--agent <name>`은 리더 pane(또는 `--team`)에서 다른
에이전트를 고를 때 쓰고, 이름을 생략한 `--agent`는 기본 동작과 같다. `--terminal`은 채팅 대신
이 pane의 surface를 터미널 미러로 등록하며(native pane에는 surface가 없어 오류), `--agent
<name> --terminal`은 그 에이전트의 터미널 pane을 미러한다. 팀 env가 없는 일반 pane(손으로
띄운 Claude/Codex 포함)은 채팅 소스가 없으므로 터미널 미러로 등록하고 그 사실을 note로
알린다. 즉 "native로 볼지"는 등록 시점에 대상 단위로 정해지고 페이지는 `kind`를 따른다.
에이전트 pane이 native인지 자체는 앱 Settings ▸ Agent Teams ▸ Agent Panes(Native/Terminal)가
정한다.

- surface는 `TERMMESH_SURFACE_ID`에서, 팀은 `TERMMESH_TEAM`(없으면 `ws-<hex>`
  규칙)에서 읽는다. `--surface`는 term-mesh 밖에서 띄운 셸처럼 env가 없는 경우의
  fallback이다.
- `--leader`를 주거나 현재 pane이 팀 리더 pane으로 확인되면 `kind=leader`, 그 외는
  `kind=pane`이다.
- daemon socket 해석은 `detect_watch_socket` 순서를 재사용한다:
  `TERMMESH_DAEMON_SOCKET` / `TERMMESH_DAEMON_UNIX_PATH` → daemon socket 타입의
  `TERMMESH_SOCKET` → app socket이면 인스턴스 daemon 유도 → 기본 경로. GUI pane은
  첫 단계, daemon pane은 둘째 단계에서 끝난다. `detect_daemon_socket`은
  `TERMMESH_SOCKET`을 보지 않으므로 쓰지 않는다.
- 출력: URL(Phase 1은 `http://127.0.0.1:9877/t/<surface_id>`, Phase 2부터
  `tailscale serve status`에서 읽은 hostname 포함), keys 정책, 만료 시각.

### 4.3 `/rc` 스킬

leader command 관례대로 네 곳을 함께 추가한다.

1. `.claude/commands/rc.md` — 단일 원본.
2. `Resources/CodexPrompts/rc.md` — Codex 네이티브 `/rc`용 압축 shim.
   `$ARGUMENTS`를 받고 Claude command와 모순되지 않는다.
3. `scripts/copy-claude-commands.sh`의 `COMMANDS`/`CODEX_PROMPTS`,
   `Sources/ClaudeCommandInstaller.swift`의 `managedCommandNames`/`managedCodexPromptNames`.
4. `imeSlashCommandAliases()`에 `"/rc": "~/.codex/prompts/rc.md"`.
5. `Resources/CodexSkills/rc/SKILL.md` — Codex가 `$rc`로 부르는 skill. Codex는
   `~/.codex/skills/<name>/SKILL.md`(와 `~/.agents/skills/`)만 `$` 목록에 올리고
   `~/.codex/prompts`는 슬래시 명령으로 제공하지 않는다. Codex pane에서 `/rc`는
   term-mesh IME 입력 바의 별칭 확장으로만 동작하므로, Codex 자체 composer에서는
   `$rc on …`을 쓴다. 번들은 `copy-claude-commands.sh`의 `CODEX_SKILLS`, 설치는
   `ClaudeCommandInstaller`의 `managedCodexSkillNames`(`~/.codex/skills/rc/`).

스킬이 하는 일은 `tm-agent remote on|off|status`를 실행하고 URL과 정책을 보여
주는 것뿐이다. 에이전트는 polling하지 않는다. 리더는 지금처럼 durable request의
wake instruction으로 깨어나고, 일반 pane은 텍스트가 그대로 타이핑된다.

### 4.4 Mobile listener (daemon)

- 모듈 `daemon/term-meshd/src/http_mobile.rs`. `http.rs`와 Router를 공유하지
  않고, dashboard의 spawn/terminate/input/process/task route는 `:9877`에 마운트하지
  않는다.
- 기동 조건과 환경 변수

| 변수 | 기본 | 의미 |
|---|---|---|
| `TERM_MESH_MOBILE_ENABLED` | 없음 | `1`일 때만 기동(opt-in). 앱 Settings 토글이 넘긴다 |
| `TERM_MESH_MOBILE_ADDR` | `127.0.0.1:9877` | loopback이 아니면 기동 거부 + error 로그 |
| `TERM_MESH_MOBILE_AUTH` | `tailscale` | `loopback`은 개발 전용, 기동 시 warn 로그 |
| `TERM_MESH_MOBILE_ALLOWED_LOGINS` | 없음 | 쉼표 구분 tailnet login. 비어 있으면 모두 403 |

- 환경 변수는 daemon이 시작할 때의 값이다. 실행 중에는 `remote.configure`가 daemon을
  재시작하지 않고 listener만 바꾸므로 셸과 에이전트가 유지된다. 인증과 허용 login은
  이미 열린 연결의 다음 요청부터 적용되고, 포트를 바꾸면 이전 포트를 닫고 새 포트를 연다.
  daemon을 무중단으로 교체하면 바뀐 설정을 새 daemon에 환경 변수로 넘긴다. 이 RPC가 없는
  이전 버전의 daemon은 재시작해야 설정이 적용되며, 앱이 먼저 확인을 받는다.
- tagged app은 `reload.sh`가 태그별 포트를 넘겨 production과 충돌하지 않게 한다
  (`TERM_MESH_HTTP_DISABLED`를 처리하는 `Sources/TermMeshDaemon.swift:538` 부근).
- 모바일 페이지는 외부 asset 없이 `Resources/mobile/{index.html,app.js,app.css}`
  세 파일을 `include_str!`로 내장하고 `/`, `/t/{surface_id}`, `/app.js`,
  `/app.css`로 낸다. 스크립트와 스타일을 분리한 이유는 CSP를 `'unsafe-inline'`
  없이 `script-src 'self'; style-src 'self'`로 두기 위해서다.

### 4.5 Mobile page

`/`는 pane 목록, `/t/<surface_id>`는 pane 화면이다. 목록은 읽지 않은 알림이 있는 pane을
"확인 필요"로 맨 위에 두고, 나머지는 고른 정렬 방식으로 보여 준다. 고른 방식은 그 브라우저에
저장한다.

- 워크스페이스별(기본): workspace로 묶고 앱의 순서를 따른다.
- 활동순: 입력 대기, 작업 중, 최근 답변순, 셸 순서로 묶는다. 작업 중인 pane은 답변 시각이
  계속 바뀌므로 이름순으로 두어, 누르려는 행이 움직이지 않게 한다.
- 프로젝트순: `project`로 묶어 이름순으로 둔다. `project`가 없으면 `cwd`의 마지막 폴더 이름을 쓴다.
- 이름순: 묶지 않고 pane 이름순으로 둔다.

제목·경로·프로젝트·workspace·호스트·CLI로 검색하고 에이전트와 셸로 거른다. pane이 하나뿐이면 바로 연다. pane 화면의 ‹ 버튼은 목록으로
돌아가며, 확인이 필요한 다른 pane의 수를 함께 보여 준다. 휴대폰에서 연 알림은 그 브라우저에만
본 것으로 기록되고 Mac의 읽음 상태는 바뀌지 않는다. 보던 pane이 사라지면 다른 pane을 대신
고르지 않고 목록으로 돌아간다. 작성 중인 글이 엉뚱한 pane으로 가지 않게 하기 위해서다.

대상 목록에는 터미널 pane(리더·일반)과 native 에이전트가 함께 나온다. Claude/Codex
session id가 있는 터미널 pane은 상단 segmented control에서 Chat과 Terminal을 선택하고
target별 선택을 브라우저에 저장한다. 일반 shell은 Terminal만, native 에이전트는 Chat만
제공한다. Chat은 CLI JSONL session log를 읽고 `/transcript`를 2초마다
(턴이 진행 중이면 1초마다) 받아 entry id별로 그린다: 사람/리더의 지시는 오른쪽 말풍선,
답변은 왼쪽, thought는 흐리게, tool 호출은 접히는 행(이름·headline·`+N −M 경로`·결과),
턴 종료는 비용·시간·토큰 메타. composer는 `team.send`로 한 턴을 보내고 진행 중이면
"중단" 버튼이 `team.interrupt`를 부른다. 키 행·화면·커서는 없다. 이것이 Claude
remote-control과 같은 형태이며, 터미널 미러의 색·커서·키·IME 문제가 없다.

터미널 pane 화면: 대상 목록 → 대상 화면. 화면은 `format=styled`로 받은 셀 스타일(색·굵게·dim·기울임·
밑줄·반전)과 커서 위치를 그대로 그린다. 그래서 Claude Code가 dim으로 띄우는 제안
문구와 실제 입력이 구분되고 커서가 어디 있는지 보인다. 2초 자동 refresh와 수동
refresh, 사용자가 하단에 있을 때만 자동 scroll.

입력은 아래 composer(여러 줄·붙여넣기, 리더 pane에서는 durable request)와 키 행
뿐이다. 화면에 직접 타이핑하는 모드는 2026-08-25에 시도했다가 뺐다. 글자마다 요청이
나가 폰에서 느리고 끊겼고(서버 비용은 화면 8 ms·글자 1 ms로 작았지만 왕복이 글자
단위였다), 터미널 미러 위에 키보드를 얹는 것보다 native pane의 구조화 transcript를
채팅으로 보여 주는 편이 맞는 방향이라 판단했다(§11). 하단에 composer, 키 버튼 행(Enter, Esc,
y, n, 1–9, ↑, ↓, Tab, Ctrl-C), 리더면 최근 request 상태. 상태 저장은 없다.

composer는 한 줄로 시작한다. 입력창은 1행에서 시작해 최대 128px까지 늘고, 보낸 뒤 1행으로
돌아간다. 키 버튼 행은 기본으로 숨기고 입력창 왼쪽 ⌨ 버튼으로 연다. 키를 쓸 수 없는
대상(Chat 모드, native agent, `keys=none`)에서는 버튼도 숨긴다. 상태 줄은 메시지가 있을
때만 보이고, 오류가 아닌 완료 메시지는 3초 뒤 지운다. Terminal 모드 pane에서 보내기는
텍스트와 Enter를 한 번에 보낸다(`/text`의 `submit`). 빈 입력으로 보내기를 누르면 Enter만
보낸다.

## 5. 대상별 경로

| 대상 | 읽기 | 텍스트 | 키 | Phase |
|---|---|---|---|---|
| GUI 리더 pane (relay 리더의 mirror pane 포함) | `team.read leader` | `team.leader.send` (durable, 202) | `surface.send_key` | 1 |
| GUI 일반 pane (단독 세션, 워커) | `surface.read_text` | `surface.send_text` | `surface.send_key` | 1 |
| daemon surface (headless, 로컬) | `screen_text()` | `Input` | `Input` (allowlist 바이트) | 3 |
| native agent surface (NDJSON) | transcript 텍스트 (`team.read` native 경로와 동일) | `Input.keys` | 해당 없음 | 1 |
| peer host surface (로컬 mirror 없음) | 원격 host의 같은 listener | 같음 | 같음 | 3 |

리더 pane에 보낸 텍스트는 durable request로 저장되고, 리더는 wake 지시에 따라
`tm-agent leader request take`로 요청을 가져간다. term-mesh가 띄운 리더는
환경변수로 받은 요청 토큰으로 인증한다. `/team-up`으로 붙인 리더는 팀이 생기기
전부터 떠 있어 토큰을 받을 수 없으므로, 호출한 프로세스나 그 조상 중 하나의 제어
터미널이 리더 pane의 PTY인지로 인증한다. 다른 pane의 프로세스는 이 조건을 만족할 수
없다. tmux나 screen 안에서 띄운 리더는 서버가 pane에서 분리되어 조상 사슬이
끊기므로 durable request를 가져가지 못한다. 휴대폰 요청을 받을 리더는 pane에서
직접 띄운다.

GUI pane의 키는 이름을 `surface.send_key {key}`로 넘기고(앱 `sendNamedKey`가
해석), daemon surface는 `key_bytes()`로 바이트를 만들어 `Input`으로 보낸다.
`key_bytes()`는 `term-mesh-cli`에 있으므로 daemon과 공유하려면 `peer-proto`
crate로 옮긴다.

## 6. HTTP API (`:9877`)

공통: 모든 route가 인증을 거친다(정적 페이지 포함). 응답 JSON. 헤더
`Cache-Control: no-store`, `Referrer-Policy: no-referrer`,
`X-Content-Type-Options: nosniff`, `Content-Security-Policy: default-src 'none';
script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:;
frame-ancestors 'none'; base-uri 'none'; form-action 'none'`. CORS 없음. POST는
`application/json`만 받고(아니면 415) 본문 64 KiB를 넘으면 413.

| Method | Route | 요청 | 응답 |
|---|---|---|---|
| GET | `/`, `/t/{surface_id}` | | 모바일 페이지 (`/app.js`, `/app.css` 정적 파일) |
| GET | `/api/health` | | `{ok, auth_mode, version}` |
| GET | `/api/targets?surface=<id>` | `surface`를 주면 그 pane만 | `{targets: [{surface_id, kind, team_name, agent_cli, title, cwd, project, source: gui\|headless, keys, owner, created_at, expires_at, auto, workspace_id, workspace_title, attention, this_host, custom_title, session_name, activity: {state: working\|waiting\|idle\|null, answered_at}\|null}], attention: [{surface_id, id}], total, now}`. `attention`과 `total`은 `surface`와 무관하게 전체 기준이다. 이 Mac의 daemon이 가진 pane(`this_host`)의 `title`과 `cwd`는 daemon이 지금 읽은 값이다. 앱도 모든 pane의 제목과 폴더를 보내지만, 화면에 없는 pane은 예전 값일 수 있어 쓰지 않는다. 직접 붙인 제목은 그대로 둔다. `project`는 `cwd`가 속한 git 저장소의 폴더 이름이고, 연결된 worktree는 원래 저장소의 이름을 쓴다. 저장소가 아니거나 이 Mac에 없는 경로면 빈 문자열이다. `activity`와 `session_name`은 이 Mac에서 실행 중인 CLI만 채운다. Claude의 상태와 이름은 `~/.claude/sessions/<pid>.json`(`busy`/`waiting`/`idle`/`shell`), Codex의 상태는 rollout 로그에서 읽고, `answered_at`은 로그에 남은 마지막 답변 시각(RFC 3339)이다. 다른 호스트의 pane은 null이다. 호출 시 만료·dead socket entry를 prune |
| GET | `/api/targets/{id}/screen?lines=200` | `lines` 20..1000 | `{surface_id, kind, lines, text, captured_at}` |
| GET | `/api/targets/{id}/screen?lines=200&format=styled` | 위와 같음 | `{format: "styled", columns, rows: [[{t, fg?, bg?, b?, d?, i?, u?, inv?}]], cursor: {row, col}\|null, captured_at}`. 앱 `surface.read_screen_grid`(Ghostty render-grid 프레임)의 span을 daemon이 행별로 배치(열 간격은 공백으로 채움, invisible은 공백, scrollback 행 다음에 active 행, 커서·마지막 내용 아래의 빈 행은 제거). fg/bg는 `#rrggbb`(터미널 기본색이면 생략). 구형 앱이면 `format: "text"`로 내려감 |
| POST | `/api/targets/{id}/text` | `{text, request_id?, mode?, submit?}` | leader: 202 `{request_id, stored, wake_dispatched, request_replayed, claimed_by_leader}` / pane: 200 `{delivered, deduplicated, request_id, mode}` / agent: 202 `{delivered, delivery_scope}` (`team.send`로 한 턴 전달, request_id 10분 dedupe) |
| GET | `/api/targets/{id}/requests` | leader만(아니면 409 `not_leader`) | `{count, requests}` (`team.leader.request.list`, 본문 미포함) |
| GET | `/api/targets/{id}/transcript?limit=200` | agent만(아니면 409 `not_an_agent`) | `{running, thinking, in_flight, summary, total, entries: [{id, kind: said\|answered\|thought\|tool\|turn_ended\|notice, …}]}` (`team.agent.transcript`). Claude/Codex 로그의 `answered`에는 기록 시각 `at`(RFC 3339)이 붙고, 페이지는 끝난 턴의 마지막 답변에만 표시한다. entry는 id가 안정적이고 답변·tool 결과는 제자리에서 바뀌므로 페이지는 id별로 다시 그림 |
| POST | `/api/targets/{id}/interrupt` | agent만 | 202 아님, 200 `{interrupted}` (`team.interrupt`) |
| POST | `/api/targets/{id}/key` | `{key}` | 200 `{key, delivered}` |
| GET | `/api/targets/{id}/models` | Claude/Codex를 띄운 terminal pane만(아니면 409 `model_unavailable`) | `{cli, current_model, custom, models: [{id, label, description, current}]}`. CLI의 `/model` 메뉴를 열어 한 바퀴 읽고 닫음 |
| POST | `/api/targets/{id}/model` | `{model, save_default?, custom?}` | 200 `{cli, delivered, message, session_only}` |
| GET | `/api/targets/{id}/prompt` | Claude/Codex terminal pane | `{prompt: null\|{question, context, options: [{index, label}], fingerprint}, preview: [line]}`. 화면 맨 아래의 승인 질문, 없으면 입력창 위 마지막 몇 줄(스트리밍 중인 답) |
| POST | `/api/targets/{id}/prompt` | `{fingerprint, index}` | 200 `{answered}`. 같은 질문(fingerprint)이 아직 떠 있을 때만 숫자 키 하나를 보냄, 아니면 409 `prompt_gone` |
| GET | `/api/targets/{id}/questions` | Claude AskUserQuestion local pane | `{question: null|record}`. relay pane은 409 `questions_unavailable` |
| POST | `/api/targets/{id}/questions/{question_id}/answer` | `{fingerprint, answers}` | 현재 record와 fingerprint가 일치할 때만 처리하고, 아니면 409 `prompt_gone` |
| GET | `/api/targets/{id}/effort` | Claude terminal pane만(아니면 409 `effort_unavailable`) | `{levels, current}`. `/effort` 슬라이더를 열어 읽고 닫음 |
| POST | `/api/targets/{id}/effort` | `{level, save_default?}` | 200 `{message, session_only}` |

키 allowlist(`keys=safe`): `Enter`, `Escape`, `Tab`, `Backspace`, `Up`, `Down`, `Left`,
`Right`, `y`, `n`, `1`–`9`, `C-c`(대소문자 정확히 일치). GUI pane 매핑(`http_mobile::gui_key`):
`Enter`/`Escape`/`Tab`/`C-c`/화살표는 앱의 `sendNamedKey`가 아는 이름
(`enter`/`escape`/`tab`/`ctrl-c`/`up`/`down`/`left`/`right`)으로 `surface.send_key`,
`y`/`n`/숫자는 글자 그대로 `surface.send_text`. 화살표를 `send_text`의 CSI 바이트로
보내는 방식은 tagged smoke에서 Claude Code에 닿지 않았다. Claude Code가 kitty keyboard
protocol을 켜므로 Ghostty가 ESC 바이트를 Escape 키로 인코딩해 시퀀스가 깨진다. 그래서
화살표 named key를 앱(`TerminalController+DebugInput.swift` `sendNamedKey`)에 추가했고,
이 앱 버전 이전에는 화살표가 `Unknown key`(502)로 실패한다. daemon surface용 바이트 표 `key_bytes()`
(`daemon/term-mesh-cli/src/peer.rs:2092`)의 `peer-proto` 이동은 Phase 3.
terminal-backed pane에서 `keys=none`이면 `/key`, `/text`, Chat turn/interrupt는
403 `keys_disabled`, allowlist 밖 키는 403 `key_not_allowed`. 화면과 transcript 읽기는
유지된다. Native Agent와 Leader의 semantic API에는 이 terminal-input 정책을 적용하지 않는다.

멱등성: 리더 텍스트는 durable board가 `request_id`로 중복 실행을 막는다. pane
텍스트는 listener가 `request_id`를 10분간 기억해 재시도 중복 타이핑을 막는다.

pane `/text`: `mode: "chat"` 또는 `submit: true`이면 앱 `surface.send_turn`으로 텍스트와
Return을 한 작업으로 보낸다. 별도 `/key Enter`가 끝나지 않은 붙여넣기와 경쟁하지 않는다.
여러 줄 텍스트는 붙여넣은 뒤 Return을 한 번 누른다(`surface.send_text`는 줄마다 Return을
누른다). `send_turn`은 큐에 넣는 시점에 성공을 반환하므로, 그 뒤 붙여넣기가 버려지면
daemon과 페이지는 알 수 없고 화면 미러로만 확인한다. 이 surface의 첫 붙여넣기는 앱이
출력이 멈출 때까지 최대 약 4초 미룬다. 둘 다 아니면 지금처럼 `surface.send_text`로 입력만 한다.

모델 선택(`/models`, `/model`): 채팅 탭은 CLI의 `/model` 메뉴를 보여 주지 못하므로
daemon이 모델을 바꾼다(`daemon/term-meshd/src/mobile_model.rs`).

- 두 CLI 모두 모델 목록을 `/model` 메뉴 안에서만 보여 준다. daemon이
  `surface.read_text`로 화면을 읽으며 메뉴를 키로 조작한다. 화살표마다 하이라이트 행을
  확인하고(목록이 순환하므로 맹목 이동 금지), 한 바퀴 돌아 창 밖으로 스크롤된 행까지
  읽는다. 화면 문구는 CLI별 `Tui` 프로필(`CODEX`, `CLAUDE`)에 고정돼 있고, 화면이 예상과
  다르면 Escape로 메뉴를 닫고 실패한다.
- 적용은 기본이 이번 세션만(`s`)이고 `save_default: true`이면 Enter(새 세션 기본값 저장).
  Claude는 모델 목록에서 바로 적용한다. Codex는 `/model` 뒤 글자를 프롬프트로 보내므로
  인라인 형식이 없고, 모델 다음 추론 강도 단계에서 Codex가 미리 고른 값을 둔 채 적용한다.
  강도 단계가 없는 Codex 모델은 Codex가 즉시 기본값으로 저장하며 응답의
  `session_only: false`가 이를 알린다.
- Claude의 "직접 입력"(`custom: true`)만 메뉴 대신 `/model <id>` 한 줄을 `send_turn`으로
  보낸다. id는 `[A-Za-z0-9._/:\[\]-]`만 허용하고(`-`로 시작 금지) 그 밖은 400
  `invalid_model`. Claude는 이 경로로 고른 모델을 새 세션 기본값으로 저장한다.
- 시작 전 조건: 입력창이 비어 있음(아니면 `composer_not_empty`), 응답 진행 중 아님
  (`agent_busy`), 다른 메뉴가 열려 있지 않음(`popup_open`). 조작하는 동안 같은 pane의
  `/text`와 `/key`는 409 `model_change_in_flight`.
- Native Agent pane은 키를 받지 않으므로 지원하지 않는다. 명령 목록의 `/model`은
  `action: "pick_model"`, Claude `/effort`는 `action: "pick_effort"`를 달고, 페이지는 입력창
  대신 시트를 연다. 메뉴나 화면 출력으로 답하는 명령(Claude `/permissions`, `/resume`,
  `/mcp`, `/config` 등, Codex는 `/compact`·`/init` 외 전부: Codex는 slash 명령 출력을
  rollout에 남기지 않는다)은 `action: "terminal"`이고, 페이지는 보낸 뒤 터미널 보기로 바꾼다.

승인 질문(`/prompt`): 두 CLI 모두 도구 실행 승인을 터미널 화면에만 묻는다. 페이지는 턴이
진행 중이거나 세션 기록을 아직 못 찾은 동안 `/prompt`를 읽어, 질문이 있으면 선택지 카드를,
없으면 입력창 위 마지막 줄을 미리보기로 보여 준다(Claude 답은 메시지가 끝나야 세션 기록에
들어간다). 두 CLI 모두 숫자 키 하나로 바로 고르므로 daemon은 fingerprint가 같은지 확인한 뒤
숫자만 보낸다. 화면 문구는 `PromptTui`(`CLAUDE_PROMPT`, `CODEX_PROMPT`)에 고정돼 있다.

Claude AskUserQuestion record는 hook과 daemon이 같은 사용자 저장소를 사용한다.
`$XDG_RUNTIME_DIR/term-mesh`를 우선 사용한다. macOS는
`~/Library/Application Support/term-mesh`를 사용한다. 다른 Unix 시스템은
`~/.local/share/term-mesh`를 사용한다. 각 구성요소는 현재 uid가 소유한 symlink가 아닌
`0700` directory여야 한다. record는 `0600` temporary file을 쓴 뒤 atomic rename으로
갱신한다. pending이 아닌 record와 24시간이 지난 record, 24시간이 지난 temporary file은
question 조회 때 제거한다.

`/api/health`는 tagged Debug 앱이면 `tag`를 함께 준다. 같은 페이지를 다른 포트로 띄우는
DEV 앱과 설치된 앱을 페이지 머리의 배지로 구분하기 위해서다.

| 코드 | 경우 (`error.code`) |
|---|---|
| 400 | 잘못된 JSON, `lines` 범위 밖(`invalid_lines`), 빈 텍스트(`empty_text`), 잘못된 request_id(`invalid_request_id`), 잘못된 모델 id(`invalid_model`) |
| 413 / 415 / 422 | 본문 64 KiB 초과 / `application/json` 아님 / 필수 필드 누락 (axum `Json` rejection 그대로) |
| 403 | 신원 없음(`login_required`), allowlist 밖 login(`login_not_allowed`), `keys_disabled`, `key_not_allowed` |
| 404 | 미노출·만료(`not_exposed`), app이 `not_found`를 답해 entry를 제거함(`target_gone`), 없는 route(`no_such_route`) |
| 405 | route는 있으나 method가 다름 |
| 409 | 리더가 아닌 대상의 `/requests`(`not_leader`), daemon 소유 surface(`not_readable`, Phase 3 전까지), 승인 질문(`prompt_unavailable`, `prompt_gone`), effort(`effort_unavailable`), 모델 선택(`model_unavailable`, `model_change_in_flight`, `composer_not_empty`, `agent_busy`, `popup_open`, `unknown_model`, `screen_unrecognized`) |
| 502 | app socket RPC 실패(`app_rpc_failed`) |
| 503 | app socket 연결 불가(`app_unavailable`) |

로그에는 login, surface_id, route, 키 이름만 남긴다. 텍스트 본문과 화면은 남기지
않는다.

## 7. 인증과 노출 경계

- listener는 loopback 전용이고 외부 경로는 Tailscale Serve 하나다.
- `auth=tailscale`(기본): `Tailscale-User-Login`이 `TERM_MESH_MOBILE_ALLOWED_LOGINS`에
  있을 때만 통과. Serve는 tailnet 사용자 요청에만 이 헤더를 붙이고 tagged
  device와 Funnel 트래픽에는 붙이지 않으므로 헤더 부재는 곧 403이다. 헤더 없이
  `curl 127.0.0.1:9877`을 치면 403이 정상이다.
- `auth=loopback`(개발): peer addr가 loopback이면 통과. Phase 1 테스트와 tagged app
  smoke에만 쓴다.
- 같은 사용자 권한의 로컬 프로세스가 헤더를 위조하는 경우는 peer-federation
  threat model과 같이 범위 밖이다.
- dashboard `:9876`과 인증·포트·Router를 공유하지 않는다. dashboard의 password
  체계도 가져오지 않는다.
- "Show All Panes"를 켜면 허용된 login이 다른 호스트의 셸을 포함한 모든 pane에 입력할 수
  있다. 그래서 기본값은 꺼짐이고, 숨길 pane은 헤더의 휴대폰 버튼으로 뺀다.
- 노출은 `remote off`, surface 종료, TTL 만료로 사라진다. `remote.list`가 살아 있는
  surface와 교집합을 내므로 죽은 surface는 목록에 남지 않는다.

## 8. relay (peer host) surface — Phase 3

원격 surface는 두 경우다.

1. Mac 앱이 mirror pane으로 띄우고 있는 원격 surface: mirror pane도 GUI surface라
   Phase 1 경로가 그대로 덮는다. relay 리더는 `sendToLeader` 배선이 있어 durable
   request도 통한다.
2. 로컬에 mirror가 없는 원격 surface: 원격 host의 daemon이 PTY 소유자이므로 registry도
   그쪽에 있다. 원격 pane에서 친 `/rc on`은 주입된 `TERMMESH_SOCKET`으로 그 host
   daemon에 곧바로 등록된다(§2).

권장 경로: host마다 같은 listener를 켜고 Mac listener가 proxy한다.

- 원격 host의 term-meshd도 `TERM_MESH_MOBILE_ENABLED=1`로 자기 listener를
  `127.0.0.1:9877`에 띄운다. 코드는 Mac과 동일하다.
- peer tunnel은 이미 원격 dashboard `9876`을 로컬 `19876+`로 forward한다
  (`PeerSSHTunnel.dashboardRemotePort`, best-effort). 같은 방식으로 원격 `9877`을 두
  번째 forward로 싣고, `peer.host.list`에 `mobile_local_port`를 노출한다.
  현재 tunnel은 dashboard 한 포트만 forward하고 `peer.host.list`는 forward 포트를
  내지 않으므로 이 둘이 Swift 쪽 변경이다.
- Mac listener는 `GET /api/hosts`로 연결된 host를 내고,
  `/api/hosts/{host}/targets…`를 `127.0.0.1:<mobile_local_port>`로 proxy한다.
  원격 listener는 loopback(SSH forward)에서 오므로 `auth=loopback`으로 받고, Mac은
  인증된 login을 `X-TermMesh-Forwarded-Login`으로 넘겨 원격 로그에 남긴다. 키
  allowlist는 Mac에서 먼저 적용한다.

대안: app socket에 `peer.surface.list/snapshot/send_text/send_key` RPC를 추가하고
Mac 앱이 peer 프로토콜로 직접 읽고 쓰는 방식. `SurfaceInfo`에 `remote_control`
플래그와 capability `surface.remote_control.v1`이 필요하다. 원격 listener를 켤 수
없는 host가 생길 때만 고려한다.

폰이 원격 host의 Serve를 직접 열어도 된다(모든 host가 tailnet에 있다). Mac 경유는
목록을 한 곳에 모으는 편의다.

## 9. 단계별 작업, 테스트, 완료 조건

### Phase 1 — localhost

1. daemon registry + `remote.*` RPC. 단위 테스트
   `daemon/term-meshd/tests/remote_registry.rs`: 등록/해제/TTL 만료/stale prune/
   같은 surface 재등록 갱신.
2. `http_mobile.rs` listener. 통합 테스트 `daemon/term-meshd/tests/mobile_http.rs`는
   가짜 app socket(JSON-RPC line server)을 띄워 확인한다: route별 RPC 매핑,
   오류 코드 표, 64 KiB 제한, dashboard route 404/405, 기본 `auth=tailscale`에서
   헤더 없는 요청 403, allowlist 밖 login 403, `keys=none` 403, allowlist 밖 키 403,
   non-loopback bind 거부, 로그에 본문 미기록.
3. (Phase 3로 이동) headless surface 경로와 `key_bytes()`의 `peer-proto` 이동은
   2026-08-25 인터뷰 결정으로 Phase 1에서 제외한다. Phase 1은 GUI pane만 다룬다.
4. `tm-agent remote` + 스킬 네 곳.
5. 모바일 페이지.
6. socket E2E `tests_v2/test_mobile_remote_control.py` (mac-sub 러너, loopback,
   `TERM_MESH_MOBILE_AUTH=loopback`):
   - 팀 생성·리더 attach → 리더 pane env로 `tm-agent remote on` →
     `GET /api/targets`에 `kind=leader` entry
   - `POST /text` 202 → `team.leader.request.list`에 request_id
   - 일반 pane `remote on` → `POST /text` → `surface.read_text`로 수신 확인
   - `POST /key Enter` → 화면 변화 확인
   - `remote off` → 404 ; `keys=none` 재등록 → `/key` 403
   - mac-sub에는 agent CLI가 없으므로 E2E는 shell pane과 repl 리더로 돈다. Claude·Codex
     실제 CLI에서의 `/rc on`·키 반응(화살표 CSI 포함)은 7번의 tagged app 수동 smoke로 확인한다.
7. `(cd daemon && cargo build --release)`, `term-mesh-unit`, Debug build,
   `./scripts/reload.sh --tag mobile-rc`로 tagged app을 띄워(`defaults write
   com.termmesh.app.debug termMeshMobileEnabled -bool true`, `termMeshMobileAuth loopback`)
   Claude pane과 Codex pane에서 `/rc on` → 폰 대신 Mac Safari로 `curl`/페이지 smoke,
   `--cleanup`. 러너는 daemon을 직접 띄우므로 `TERM_MESH_MOBILE_*`를 daemon 실행 줄에
   넣고 `TERMMESH_E2E_MOBILE_ADDR`로 테스트에 전달한다.

완료 조건: 위 테스트 전부 통과. Tailscale 없이 loopback에서 Claude pane과 Codex
pane 각각 `/rc on` → 읽기 → 텍스트 → 키가 동작.

검증 기록 (2026-08-25, `feat/mobile-remote-control` e4cb0a7c):

- 단위·통합: `remote_registry` 12, `mobile_http` 18, `term-mesh-cli` 223+5 통과.
  release build, Debug xcodebuild(번들에 `rc.md` 복사) 통과.
- mac-sub socket E2E `test_mobile_remote_control.py` PASS: shell pane에 `remote on` →
  목록·화면 → 텍스트 타이핑 + `Enter` 실행 → request_id dedupe → `q` 403 →
  `keys=none` 403 → `remote off` 404, repl 리더에 `--leader` → `team.read` 화면 →
  `POST /text` 202 → `/requests`와 app board에서 request 확인.
- tagged app(`--tag mobile-rc`, auth=loopback) 수동 smoke: Claude Code pane에서 텍스트
  타이핑·`Enter`·`Up`/`Down`(입력 히스토리 이동으로 화면 변화 관찰)·`Escape` 전달 확인.
  Codex pane에서 텍스트 타이핑, `/` 팝업 표시, `Escape`로 팝업 닫힘 확인. Codex 팝업의
  선택 강조는 색상만 바뀌어 텍스트 화면으로는 화살표 효과를 관찰할 수 없었다.
- native 채팅 대상(`kind=agent`, 2026-08-25 tagged smoke): app socket으로 native Claude
  에이전트 1명짜리 팀 생성 → `tm-agent remote on --agent chat --team …` → `/api/targets`에
  `kind=agent` → `/transcript` 200 → `/text` 202(`delivery_scope: transport_write`) →
  2초 뒤 transcript에 `said`/`answered("pong")`/`turn_ended`. transcript의 `running`은
  프로세스 생존이라 턴 사이에도 true이고, 턴 진행은 `in_flight`/`thinking`으로 본다.
- 기본값 채팅 전환(2026-08-25 tagged smoke, 같은 topology): 에이전트 env(`TERMMESH_AGENT_NAME`,
  `TERMMESH_TEAM`)를 가진 셸에서 이름 없는 `remote on`과 `--agent` → `kind=agent`;
  같은 env에서 `--terminal` → "no terminal to mirror" 오류(exit 1); 팀 env 없는 pane →
  `kind=pane` + note; native Claude 에이전트가 자기 Bash 도구로
  `"$TERMMESH_APP_BIN/tm-agent" remote on`을 실행해 22초 안에 자신을 `kind=agent`로 등록.
  이때 native pane env에 `TERMMESH_APP_BIN`이 없던 것을 `buildAgentPaneEnv`에 추가해 고쳤다
  (터미널 pane은 `GhosttyTerminalView`가 주입하지만 native pane은 그 경로를 지나지 않는다).
- 두 가지를 구현 중에 고쳤다. (1) 화살표를 `send_text`의 CSI 바이트로 보내면 kitty
  keyboard protocol을 켠 Claude Code에 닿지 않아 앱 `sendNamedKey`/`queuedTextForNamedKey`에
  `up/down/left/right` 키 이벤트를 추가했다. (2) `team.leader.request.list`는 리더 pane의
  capability token이 필요해 `tm-agent remote on --leader`가 `TERMMESH_LEADER_REQUEST_TOKEN`을
  registry에 넘기고(직렬화 안 함) listener가 목록 조회에만 전달한다.

### Phase 2 — Tailscale

구현: Settings ▸ Dashboard 아래 "Mobile Remote Control" 카드(토글, 인증 모드, 허용
login, 포트; 바꾸면 daemon 재시작 없이 적용), `tm-agent remote on|status`가
`tailscale serve status --json`을 읽어 `tailnet:` 줄을 덧붙임(Serve가 없으면 실행할
명령을, Funnel이 켜져 있으면 경고를 출력). term-mesh는 tailscale 상태를 바꾸지 않는다.

운영 절차 (Mac에서 한 번):

```bash
# 1. Settings ▸ Dashboard ▸ Mobile Remote Control
#    - 켜기, Authentication = Tailscale identity, Allowed Logins = 자기 tailnet login
#      (`tailscale status --json`의 Self.UserID에 해당하는 User.LoginName, 예: you@example.com)
#    - 포트는 기본 9877. daemon 재시작 없이 적용된다.
# 2. Serve로 loopback listener를 tailnet HTTPS로 노출 (Funnel은 절대 켜지 않는다)
tailscale serve --bg 9877
tailscale serve status            # https://<mac>.<tailnet>.ts.net → http://127.0.0.1:9877
# 3. Show All Panes를 켰으면 폰에서 https://<mac>.<tailnet>.ts.net 을 열어 pane을 고른다.
#    아니면 표시할 pane 안에서
/rc on                            # url: http://127.0.0.1:9877/t/<id>
                                  # tailnet: https://<mac>.<tailnet>.ts.net/t/<id>
# 4. 끄기
tailscale serve reset                 # Serve 설정 전체 제거 (이 Mac은 mobile listener만 서빙)
```

확인 목록:

- 폰(Tailscale 연결, 같은 tailnet 계정)의 Safari에서 `tailnet:` URL을 열어 목록·화면·
  텍스트·키가 동작한다.
- Mac에서 `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9877/api/health`는
  403이다(Serve를 거치지 않아 신원 헤더가 없음). 같은 요청에
  `-H 'Tailscale-User-Login: you@example.com'`을 붙이면 200이다(로컬 위조는 threat
  model 밖).
- allowlist에 없는 login으로 접속하면 403 `login_not_allowed`.
- `tailscale funnel status`에 이 포트가 없어야 한다. `tm-agent remote status`가
  Funnel 경고를 내면 `tailscale funnel off`.

### Phase 3 — relay

§8 권장 경로: 원격 listener, 두 번째 SSH forward, `peer.host.list` 포트 노출,
local daemon headless surface 경로(`screen_text()` + `Input`)와 `key_bytes()`의
`peer-proto` 이동,
Mac proxy route, peer E2E(`tests_v2/peer_client.py` 기반, `scripts/peer-ssh-demo.sh`
처럼 localhost SSH로 재현).

## 10. 결정 근거

| 결정 | 이유 |
|---|---|
| surface 단위, 스킬로 opt-in | 리더 전용 모드를 따로 두지 않아도 최소 권한이 되고, 팀이 없는 단독 세션도 같은 경로를 쓴다 |
| 새 프로토콜 없이 app socket RPC 재사용 | `surface.*`와 `team.leader.*`가 이미 있고 focus 정책·off-main 규칙을 지킨다 |
| dashboard와 Router 분리 | dashboard에는 spawn/terminate/process stop이 있어 tailnet 노출 시 공격면이 넓다 |
| 기본 `auth=tailscale`, fail closed | Serve 없이 켠 listener가 우연히 열리지 않게 한다. 개발은 명시적으로 `loopback` |
| Serve 신원 헤더에 의존 | 자체 password/session/revoke를 만들지 않는다. 기기 폐기와 revoke는 Tailscale에서 한다 |
| 키 allowlist 고정 | 키 전송은 설계상 원격 실행이므로 프롬프트 응답에 필요한 최소만 연다 |
| Phase 3는 SSH forward proxy | 원격 dashboard forward와 같은 기법이라 peer 프로토콜 변경이 없고 tunnel 소유자가 앱 하나로 유지된다 |
| 전체 표시는 `remote.sync`로 한 번에 교체 | `remote.on`을 반복하면 `/rc on`으로 정한 `keys`와 만료 시각을 덮어쓰고, 앱이 비정상 종료했을 때 남은 등록을 지울 주체가 없다 |
| registry in-memory | 필요성이 확인되기 전에는 영속화하지 않는다 |

## 11. 열린 결정

- registry 영속화(daemon 재시작 후 유지) 여부.
- 구조화 transcript v2: daemon이 이미 `~/.claude/projects/*.jsonl`과
  `~/.codex/sessions/rollout-*.jsonl`을 pane별로 매핑하므로(`tokens.rs:405`,
  `codex_tokens.rs:129`) 같은 파서를 메시지 단위로 확장해 채팅 뷰를 만든다.
- 푸시 알림. 현재 불필요.

## 부록. 8/21 계획과의 차이

| 항목 | 8/21 | v2 |
|---|---|---|
| 대상 단위 | team leader | surface(pane). 리더는 그중 한 종류 |
| 켜는 방법 | 설정에서 listener 기동 | `/rc on` 스킬 → `tm-agent remote` → registry |
| 쓰기 | `team.leader.send`만 | + `surface.send_text` + 키 allowlist |
| 읽기 | `team.read leader` | + `surface.read_text` + daemon `screen_text()` |
| relay | 미정 | Phase 1은 mirror pane, Phase 3은 SSH forward proxy |
| 인증 | Tailscale 전제 | `tailscale`(기본) / `loopback`(개발) 모드 분리 |
| 테스트 | tailnet 실기기 포함 | Phase 1은 localhost만 |

유지: `127.0.0.1:9877`, dashboard 분리, durable request 재사용, 2초 polling, 보안
헤더, 본문 미로깅, 오류 코드 정규화.
