# 상세설계 — 일반 pane의 Claude 세션을 재시작 뒤 다시 열기

작성일: 2026-12-21
상태: 구현됨 (브랜치 `docs/pane-claude-resume`, 2026-12-21). §4는 구현에 맞춰 고쳤다.
관련 코드: `Sources/ClaudeResume.swift`, `Resources/claude-plugin/hooks/run.sh`, `Resources/claude-plugin/hooks/hooks.json`, `CLI/term-mesh.swift`(`claude-hook`), `Sources/ClaudeInboxDelivery.swift`, `Sources/TabManager.swift`, `Sources/TabManagerSettings.swift`(`SavedWorkspaceState`), `Sources/DaemonOwnedPanes.swift`, `Sources/PeerRelaySession.swift`(`ensureSurface`), `Sources/TeamOrchestrator.swift`(팀 resume)

표기: **[확인]** 은 코드나 실제 파일로 확인한 사실, **[미확인]** 은 구현 전에 확인할 항목이다.

---

## 1. 문제

일반 workspace의 pane에서 `claude`를 돌리다가 셸이 끝나면, 복원된 pane은 같은 디렉터리의 빈 셸로만 돌아온다. 셸이 끝나는 경우는 다음과 같다.

- 앱이 셸을 띄운 pane(데몬 소유 pane 꺼짐, 기본값)에서 앱을 종료하거나 앱이 크래시한 경우
- 데몬 소유 pane에서 데몬이 죽거나 Mac이 재부팅된 경우(`restartPolicy: .never`)

Claude 대화는 `~/.claude/projects/` 아래 transcript로 남아 있어서 `claude --resume <세션 id>`로 다시 열 수 있다. 사용자는 세션 id를 모르기 때문에, 직접 다시 여는 일이 드물다.

비교 대상인 Rex 터미널은 Claude Code 훅으로 세션 id를 받아 pane마다 저장하고, 재시작 뒤 같은 디렉터리에서 `claude --resume <id>`를 실행한다(2026-12-21 분석, mem-mesh `cc2bb42d`).

## 2. 현재 상태

- **[확인]** 팀 복원에만 resume이 있다. 팀 archive에 리더와 에이전트의 Claude 세션 id를 기록하고, 다시 만들 때 `--resume <sid>`를 붙인다(`TeamOrchestrator.swift` 10662~10712행). transcript가 없으면 그 id를 버린다(`transcriptExists`). 세션 id는 FSEvents로 transcript 파일 변화를 지켜보고, 가장 최근에 쓴 파일을 골라 추정한다(`newestSessionId`).
- **[확인]** 일반 workspace의 저장 형식(`SavedWorkspaceState`)에는 pane별 디렉터리(`paneDirectories`), 데몬 셸 정보(`daemonPanes`), 원격 pane(`remotePanes`)만 있다. pane에서 돌던 프로그램은 저장하지 않는다.
- **[확인]** 앱은 모든 pane에 Claude Code 플러그인을 넣는다(`CLAUDE_CODE_PLUGIN_DIRS`, `Resources/claude-plugin`). 이 플러그인의 `SessionStart` 훅이 `term-mesh claude-hook session-start`를 부르고, CLI는 훅 입력에서 `session_id`, `cwd`, `transcript_path`를 꺼낸다. 이어서 `claude.inbox.register`로 앱에 `surface_id`, `session_id`, `claude_pid`, `transcript_path`를 보낸다(`CLI/term-mesh.swift` 4592~4625, 4770~4790행).
- **[확인]** 이 훅은 다음 경우에는 아무것도 하지 않는다(`run.sh`). 따라서 팀 pane과 헤드리스 실행은 이 설계의 대상에서 저절로 빠진다.
  - term-mesh pane이 아닌 경우(`TERMMESH_SURFACE_ID` 없음)
  - Claude Code 연동이 꺼진 경우
  - 팀 에이전트인 경우(`TERMMESH_TEAM_AGENT=1`)
  - 헤드리스 실행인 경우(`CLAUDE_CODE_ENTRYPOINT`가 `cli`가 아님)
- **[확인]** CLI가 쓰는 `~/.termmesh/claude-hook-sessions.json`은 `Stop` 훅이 매 턴 끝에 `consume`한다. 그래서 "지금 pane에서 도는 세션"의 근거로 쓸 수 없다.
- **[확인]** 세션 파일은 변경이 생길 때마다 0.5초 debounce로 저장된다(`TabManager.scheduleSessionSave`). 앱이 비정상 종료돼도 마지막 저장본은 남는다.
- **[확인]** 데몬의 `ensureSurface` 응답은 셸을 새로 만들었는지(`created`, `recreated`), 이미 돌던 셸에 붙었는지(`reused`)를 알려 준다(`PeerRelaySession.swift` 3858~3880행).

## 3. 결정

| 항목 | 선택 | 버린 안과 이유 |
|------|------|----------------|
| 세션 id를 얻는 방법 | 이미 있는 플러그인 `SessionStart` 훅 보고를 쓴다 | transcript 파일 시각으로 추정: 같은 디렉터리에 Claude가 여럿이면 섞인다(팀 코드에 보정이 따로 있을 정도). OSC 7577 같은 터미널 출력 채널: term-mesh에는 pane별 env와 소켓이 이미 있어 새 채널이 필요 없다. |
| 무엇을 저장하나 | 세션 id, 시작 디렉터리, 실행 파일 경로, 처음 실행 때의 플래그 | 보고받은 명령줄을 그대로 저장: 복원 때 자동 실행되므로, 위조된 보고가 곧 코드 실행이 된다. 플래그는 보고가 아니라 실제 Claude 프로세스의 argv에서 읽는다(§4.1). |
| 어디에 적용하나 | "Keep Shells Running After Quit"가 켜진 데몬 셸 pane에서, 사용자가 pane을 닫지 않았는데 셸이 사라진 경우. 기본으로 켠다 | 앱 셸 pane까지: 이 설정이 꺼져 있으면 사용자는 "앱을 끄면 셸이 끝난다"를 고른 것이다. |
| 언제 다시 여나 | 복원된 pane의 셸이 새로 시작된 경우에만 | 항상: 데몬이 셸을 유지한 pane(`reused`)에는 Claude가 아직 돌고 있다. 거기에 다시 열면 같은 세션이 두 개가 된다. |
| 어떻게 시작하나 | 데몬에 넘기는 spec의 실행 인자를 바꾼다: `<셸> -l -i -c 'cd <dir>; <claude> --resume <sid> <플래그>; exec <셸> -l'` | 셸에 글자를 입력: paste→Return 경쟁 사고 이력이 있다(`feedback_paste_enter_race`). `sendTextWhenReady`는 DEBUG 메뉴 전용이다. |

## 4. 설계

### 4.1 기록 받기

1. 플러그인 `run.sh`는 `session-start`에서 `term-mesh claude-hook session-start`를 부른다. **[확인]** 이때 `term-mesh`는 `$TERMMESH_APP_BIN/term-mesh`(지금 앱의 CLI)를 먼저 쓴다. PATH로 찾으면 다른 설치본이 잡힐 수 있다. mac-sub에서는 `~/bin/term-mesh`가 앱의 CLI보다 앞에 있었다. 또 resume을 실행하는 `-c` 셸에는 프롬프트가 없어서, 셸 통합이 첫 프롬프트에서 앱의 `bin`을 PATH 앞으로 옮기는 정리가 일어나지 않는다. 이 처리가 없으면 다시 열린 Claude의 보고가 빠지고, 두 번째 재시작부터 resume이 끊긴다.
2. CLI는 작업 공간을 찾기 전에 새 v2 메서드 `claude.resume.report`를 보낸다. 기존 처리는 작업 공간이나 surface를 찾지 못하면 조용히 끝나므로, 그보다 먼저 보낸다. 보내는 값은 다음과 같다.
   - `surface_id`: 셸 env의 `TERMMESH_SURFACE_ID` 그대로. 데몬 셸이면 32자리 16진수 handle이다.
   - `session_id`, `cwd`, `transcript_path`, `source`: 훅 입력에서 꺼낸다.
   - `claude_pid`: `CLAUDE_PID` env
3. 앱(`TerminalController.v2ClaudeResumeReport`)은 소켓 스레드에서 다음을 확인한다. 데몬 셸 handle이면 기록한다. 앱 셸(pane UUID)은 "Keep Shells Running After Quit"가 켜져 있을 때만 기록한다: 다음 실행이 그 탭에 데몬 셸을 새로 띄우므로, 기록을 탭 id로 저장했다가 새 셸의 key로 옮겨 그 셸이 `claude --resume`을 실행한다. 설정이 꺼져 있으면 기록하지 않는다.
   - `session_id`가 UUID이고 `cwd`가 절대 경로다.
   - `claude_pid`의 환경(`CodexLeaderThreadLocator.processImage(pid:)`)에 있는 `TERMMESH_SURFACE_ID`가 보고한 handle과 같다. 다른 프로세스를 가리키는 위조 보고를 여기서 막는다.
   - 그 프로세스의 argv가 Claude다(`claude`, 또는 `node …claude…/cli.js`).
4. 플래그는 그 argv에서 읽는다(`ClaudeResume.resumeCommand`). `claude --help`(2.1.353)의 옵션을 값 개수(없음, 필수, 선택, 여러 개)와 유지 여부로 표에 적어 두고 분류한다.
   - 빼는 것: 세션이나 모드를 고르는 옵션(`-r/--resume`, `-c/--continue`, `--session-id`, `--fork-session`, `-p/--print`, `-w/--worktree`, `--tmux`, `--bg`, `--cloud`, `--desktop`, `--from-pr`, `--teleport`, `--no-session-persistence` 등)과 위치 인자(첫 프롬프트). 첫 프롬프트를 `--resume`과 함께 다시 넘기면 새 메시지로 전송된다.
   - 표에 없는 옵션이 하나라도 있으면 다음 단어가 값인지 프롬프트인지 알 수 없으므로, 플래그 없이 `--resume <id>`만 쓴다(`flagsComplete = false`).
   - 명령: `argv[0]`이 절대 경로이고 Claude 버전 저장소(`…/claude/versions/…`) 밖이면 그 경로, 아니면 `claude`. **[확인]** 커널이 기록한 실행 파일은 `versions/bundles/2.1.353@…/claude.app/…`처럼 버전에 묶여 있어 업데이트 뒤 사라진다. 그래서 쓰지 않는다.
5. 메인 스레드에서는 handle → panel(`DaemonOwnedPanes.panelID(forSurfaceHandle:)`) → 셸 키(`daemonOwnedSurfaceSpec.key`)로 바꿔 기록하고 세션 저장을 예약한다. 아직 pane에 연결되지 않은 handle이면 보류해 두고, `DaemonOwnedPanes.adopt`가 그 셸을 pane에 붙일 때 옮긴다. 다시 열린 Claude는 복원이 pane을 붙이기 전에 보고할 수 있다.
6. `/clear`나 compact 뒤 새 `SessionStart`는 같은 셸의 기록을 덮어쓴다.

### 4.2 기록 지우기

**[확인]** Claude Code 2.1.353에서 직접 측정한 `SessionEnd`의 `reason`:

| 끝나는 방식 | `reason` |
|-------------|----------|
| `/exit`, Ctrl+C 두 번 | `prompt_input_exit` |
| SIGHUP, SIGTERM, 터미널(PTY) 닫힘 | `other` |

앱 종료, 데몬 종료, 재부팅은 아래 줄에 해당한다. 그래서 `prompt_input_exit`와 `logout`에서만 기록을 지우고(`claude.resume.end`), 나머지는 남긴다.

- 처음 설계에 있던 "pid가 죽었으면 저장할 때 지운다" 규칙은 넣지 않았다. 데몬이 죽으면 모든 Claude pid가 죽은 상태로, 첫 pane이 교체될 때 세션이 저장된다. 그 규칙은 아직 교체를 기다리는 pane의 기록을 지워 버린다. Claude가 `SessionEnd` 없이 죽은 경우에는 기록이 남아 다음 복원에서 다시 열린다.
- pane을 닫으면 그 셸이 세션 파일에서 빠지므로 기록도 함께 빠진다(§4.3).

### 4.3 저장 형식

`SavedWorkspaceState`에 선택 필드 `claudeResume: [셸 키: ClaudeResume.Record]`를 더한다. `daemonPanes`처럼 버전을 올리지 않고, 읽기에 실패해도 그 필드만 버린다.

```swift
struct Record: Codable, Equatable {
    let sessionId: String      // 소문자 UUID
    let cwd: String            // Claude가 시작한 디렉터리
    let transcriptPath: String?
    let command: String        // "claude" 또는 사용자가 쓴 절대 경로
    let flags: [String]        // 세션 선택 인자를 뺀 처음 플래그
    let flagsComplete: Bool
}
```

- 키는 탭 id가 아니라 데몬 셸 키(`local-pane-…`)다. 복원 경로가 셸 키로 셸을 다루므로 그대로 찾을 수 있다.
- 저장할 때는 그 workspace의 `daemonPanes`에 있는 셸의 기록만 쓴다. 닫힌 pane의 기록은 다음 저장에서 사라진다.
- 메시징 토큰과 소켓 경로는 저장하지 않는다.

### 4.4 복원

**[확인]** 데몬은 사용자 셸 키(`local-pane-`)에 대해 spec의 나머지(실행 파일, 인자)를 비교하지 않고 키로만 셸을 찾는다(`surface.rs`의 `is_user_shell_key`). 그래서 복원은 기록이 있으면 언제나 resume 명령을 넣은 spec으로 요청한다.

| 데몬의 답 | 뜻 | 동작 |
|-----------|----|------|
| `reused` | 셸이 살아 있다 | 넘긴 명령은 무시된다. Claude가 아직 돌므로 기록을 그대로 둔다. 결과: `reattached` |
| 셸 없음(`surface is not running`) | 데몬이나 Mac이 다시 시작됐다 | 앱이 새 키로 spec을 만들고 resume 명령을 넣어 요청한다 → `created` |
| `created`(같은 키) | 데몬 상태 파일이 없다 | 처음부터 resume 명령으로 시작한다 |

`recreated`는 이 pane에서 나오지 않는다. 사용자 셸은 `restartPolicy: .never`라서, 복원된 기록이면 데몬이 `NotRunning`을 돌려준다.

새 셸이 시작됐을 때(`created`) 기록으로 정한다(`ClaudeResume.plan`).

1. 설정이 꺼져 있으면 셸만 띄운다(`shell_only`, `disabled`).
2. 보고된 transcript 파일이 없으면 셸만 띄운다(`no_transcript`). **[확인]** 프롬프트를 한 번도 보내지 않은 세션에는 transcript가 생기지 않는다. 다시 열 대화가 없으므로 안내도 띄우지 않는다.
3. `cwd`가 없으면 셸만 띄우고 실패 안내를 띄운다(`missing_directory`).
4. 그 밖에는 resume한다(`resumed`).

**한 번만 시도한다.** 새 셸이 시작되면 기록을 지운다. 다시 열린 Claude가 `SessionStart`(`source=resume`)로 다시 보고해 기록을 만든다. resume이 실패하면 보고가 오지 않으므로 같은 실패를 반복하지 않는다.

**시작 명령**(`ClaudeResume.shellArguments`). 모든 단어를 작은따옴표로 감싸 셸이 해석하지 않게 한다.

```
<loginShell> -l -i -c 'cd <cwd> 2>/dev/null; <claude> --resume <sid> <플래그...>; exec <loginShell> -l'
```

- `-i`는 rc 파일이 정하는 PATH를 읽기 위해서다(`claude`가 `~/.local/bin`에 있는 경우가 많다).
- `cd`를 앞에 두는 이유: 새 셸은 pane의 마지막 디렉터리에서 시작하는데, Claude가 시작한 디렉터리와 다를 수 있다.
- Claude가 끝나면 같은 pane에 로그인 셸이 남는다.
- pane에는 resume 명령이 없는 원래 spec(`-l`)을 저장한다. 명령을 저장하면 한 번만 시도하는 규칙이 깨지고, 쓰지 않기로 한 명령줄이 세션 파일에 남는다.

### 4.5 재부팅과 데몬 종료

두 경로 모두 위 표를 따른다.

- 재부팅, 또는 앱과 데몬이 함께 다시 시작: 세션 복원(`DaemonOwnedPanes.attachWhenDaemonIsUp`)이 셸 없음을 받고 새 키로 resume한다.
- 앱이 도는 중에 데몬만 죽음: `DaemonOwnedPanes.replaceShellEndedWithDaemon`이 pane마다 새 셸을 띄울 때, 죽은 셸의 키로 기록을 찾아 resume한다.

### 4.6 결과와 안내

복원 결과는 pane마다 남고 `claude.resume.status`로 읽는다. 상태는 네 가지다.

| 상태 | 뜻 |
|------|----|
| `reattached` | 셸이 살아 있어 그대로 붙었다 |
| `new_shell` | 셸이 새로 시작됐고 기록된 Claude 세션이 없었다 |
| `resumed` | 셸이 새로 시작됐고 `claude --resume`으로 다시 열었다 |
| `shell_only` | 기록은 있었지만 셸만 띄웠다(`reason`에 이유) |

안내는 pane 터미널 영역 맨 위의 32pt 띠로 띄운다. 기존 `DaemonFallbackBanner`(문구와 닫기 버튼)를 그대로 재사용하고 자리만 따로 둔다(`GhosttySurfaceScrollView.showClaudeResumeBanner`).

- `resumed`: "이전 Claude 세션을 다시 열었습니다 · <디렉터리>". 8초 뒤 저절로 사라진다. 첫 키 입력으로 닫는 동작은 넣지 않았다.
- `shell_only`의 `missing_directory`: "이전 Claude 세션을 다시 열지 못했습니다: 시작 디렉터리가 없습니다". 사라지지 않는다.
- `no_transcript`, `disabled`, `reattached`, `new_shell`: 띠 없음.

## 5. 보안

- 자동으로 실행되는 명령의 모든 부분을 앱이 만든다. 보고에서 쓰는 값은 UUID 형식으로 검증한 `session_id`와, 실존 디렉터리로 확인한 `cwd`뿐이다.
- 실행 파일 경로와 플래그는 보고 값이 아니라, 보고한 surface의 env를 가진 실제 프로세스(`claude_pid`)에서 읽는다(§4.1).
- 플래그는 처음 실행 때 사용자가 쓴 것을 그대로 되살린다. 그 안에 `--dangerously-skip-permissions`가 있으면 복원 때에도 권한 확인 없이 시작한다. 이는 사용자가 정한 동작이다(§9 결정 1). 각 인자는 따옴표 처리해서 하나의 인자로 넘기고, 셸이 해석하지 않게 한다.
- 보고를 보낼 수 있는 것은 이 Mac의 같은 사용자 프로세스다(앱 소켓). 위조된 보고가 할 수 있는 최대치는 "다른 Claude 세션을 다시 연다"이고, 임의 명령은 실행할 수 없다.

## 6. 범위 밖

- 팀과 Project pane: 이미 팀 archive 경로가 있다.
- 원격 pane, mirror: Claude가 다른 Mac에서 돈다. 원격 데몬 쪽에서 따로 다뤄야 한다.
- Codex, Gemini 등: 같은 틀로 넓힐 수 있다(`codex resume <id>`). 이번에는 Claude만 한다.
- 화면 내용(scrollback) 복원: Claude가 transcript로 대화를 다시 그리므로 이 설계에서는 다루지 않는다.

## 7. 테스트

단위 테스트(`termMeshTests/ClaudeResumeTests.swift`, 27개):

- 플래그 분류: `ps`에서 본 argv, 첫 프롬프트, 값을 받는 옵션, 여러 값 옵션, 선택 값 옵션, `--`, 모르는 옵션, 공백과 따옴표가 든 값, 버전 저장소 경로, node 설치
- 보고 검증: 다른 pane의 프로세스, Claude가 아닌 프로세스, UUID가 아닌 id, 상대 경로, 읽을 수 없는 pid
- 복원 판단과 결과 상태, 안내 문구가 뜨는 경우, 시작 명령의 따옴표 처리, spec 변환
- 저장소: 보류한 보고의 이전, 종료 처리, 셸별 저장, 예전 세션 파일과 깨진 필드 읽기

Rust 테스트(`a_running_user_shell_is_reused_whatever_command_the_spec_names`): 살아 있는 사용자 셸에 다른 실행 명령으로 요청해도 `Reused`로 같은 pid가 돌아온다. 이 성질이 두 번째 Claude가 뜨는 것을 막는다.

socket E2E(`tests_v2/test_claude_resume_after_daemon_restart.py`, mac-sub): C로 만든 가짜 `claude`가 argv를 기록하고, 번들된 플러그인 `run.sh`로 보고한다. 데몬을 죽였다가 새로 띄우는 일을 네 번 반복한다.

1. 옵션과 첫 프롬프트로 시작한 세션이 `claude --resume <id> <옵션>`으로 돌아오고(프롬프트 없음) 결과가 `resumed`다.
2. 다시 열린 Claude가 다시 보고해서, 두 번째 데몬 종료 뒤에도 다시 열린다.
3. 사용자가 Claude에서 나가면(`prompt_input_exit`) 다음 복원은 `new_shell`이고 Claude가 실행되지 않는다.
4. transcript가 없는 세션은 `shell_only`(`no_transcript`)다.

## 8. PR 분할

처음에는 기록, 복원, 안내·설정의 세 PR로 나누려 했다. 기록만 쌓이는 첫 PR은 단독으로 확인할 동작이 없어서, 한 브랜치에서 함께 구현하고 E2E로 전체 경로를 확인했다.

## 9. 사용자 결정 (2026-12-21)

1. **플래그:** 처음 실행 때 쓴 플래그를 그대로 되살린다. 어느 세션을 열지 정하는 인자만 뺀다(§4.1). `--dangerously-skip-permissions`도 처음에 있었다면 되살린다.
2. **적용 범위와 기본값:** "Keep Shells Running After Quit"가 켜져 있고, 사용자가 pane을 닫지 않았는데 셸이 사라진 경우에 기본으로 다시 연다. 설정 화면의 같은 카드에 "재시작 후 Claude 세션 다시 열기" 스위치를 두고 기본값을 켬으로 한다. "Keep Shells Running After Quit"가 꺼져 있으면 이 스위치는 비활성으로 보인다.
3. **자동 실행과 안내:** 확인을 묻지 않고 자동으로 다시 열고, pane 위쪽 띠로 알린다(§4.6).

## 10. 확인 결과와 남은 것

- [x] `SessionEnd`의 `reason`: 측정함(§4.2)
- [x] 데몬 재기동 때의 경로: `replaceShellEndedWithDaemon`(§4.5)
- [x] 실행 파일 경로: 버전에 묶인 경로라 쓰지 않음(§4.1)
- [x] `claude --help` 기준 옵션 표(§4.1)
- [ ] compact가 세션 id를 바꾸는지: 확인하지 않았다. 바꾸더라도 새 `SessionStart`가 기록을 덮어쓴다.
- [ ] 실제 Claude로 재부팅 경로를 끝까지 확인하는 일: E2E는 가짜 `claude`로 경로를 확인한다.
