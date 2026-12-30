# OSC 7501 상태 수신 보강 설계

작성일: 2026-12-30. 상태: 0단계 재현 완료, 1단계 구현.

표기: **[확인]** 코드나 실행으로 확인함, **[추정]** 아직 재현하지 않음.

## 1. 목적

OSC 7501은 프로그램이 터미널에 자기 상태(`idle`, `working`, `done`, `blocked`, `error`)를 알리는 신호다. term-mesh는 v0.280.0(#841)부터 이 신호를 받는다. 그런데 데몬 소유 pane의 Claude 상태가 앱에 나타나지 않는다. 이 문서는 그 원인과 수정안을 다룬다.

## 2. 현재 상태

- **[확인]** ghostty가 신호를 해석해 `GHOSTTY_ACTION_PROGRAM_STATUS`로 앱에 넘긴다. 지원 여부를 묻는 `OSC 7501;?`에도 ghostty가 답한다.
- **[확인]** 앱은 pane별로 상태를 저장하고, 사이드바에 가장 급한 상태 하나를 보여 준다. 소켓에서는 `workspace.sidebar_state`의 `program_status`와 `program_statuses`로 읽는다(`Sources/GhosttyApp.swift`, `Sources/WorkspaceModels.swift`).
- **[확인]** 실행 중인 앱(0.316.0-preview.43)은 데몬 소유 pane 설정이 켜져 있다. workspace 3개의 pane 12개 중 상태가 있는 것은 `antigravity` 하나이고, `claude-code` 기록은 없다.

## 3. 원인 후보

재현 결과 원인 1이 맞고 원인 2는 아니었다(4절).

### 원인 1. Claude가 상태를 보내지 않는다 [확인]

Claude는 시작할 때 `OSC 7501;?`를 보내고 바로 뒤에 `CSI c`(DA1)를 보낸다. DA1 응답이 먼저 오면 7501을 지원하지 않는 터미널로 보고, 그 실행 동안 상태를 보내지 않는다.

가짜 터미널에서 Claude Code 2.1.358로 확인한 결과는 다음과 같다. DA1에는 모두 즉시 답했다.

| 7501 응답 | Claude가 보낸 상태 |
|---|---|
| DA1보다 먼저 | `state=blocked:kind=permission` |
| DA1 응답 바로 뒤에 붙여서 | 없음 |
| 0.5, 1, 4, 30, 150 ms 뒤 | 없음 |
| 응답 없음 | 없음 |

데몬 소유 pane은 응답이 늦는 쪽에 해당한다.

- **[확인]** DA1은 데몬이 즉시 답한다(`query_filter.rs`의 `csi_query_reply`).
- **[확인]** `7501;?`는 데몬이 모르는 질의라 그대로 통과시킨다. 앱의 ghostty가 답하고, 그 응답이 relay를 거쳐 돌아온다.
- **[확인]** 따라서 7501 응답이 DA1 응답보다 늦는다(4절).

### 원인 2. 앱이 데몬 소유 pane의 상태를 버린다 [배제]

#841은 relay pane의 상태가 workspace를 찾지 못해 버려질 수 있다고 적었다. 재현에서는 상태가 앱에 도달했다.

## 4. 0단계: 재현 결과

mac-sub의 Debug 앱(수정 전 develop `6043300e`)에서 데몬 소유 pane을 열고 3회 쟀다. 테스트는 `tests_v2/test_daemon_owned_program_status.py`이다.

| 측정 | 결과 |
|---|---|
| `7501;?`와 `CSI c`를 함께 보냄 | DA1 응답이 0.1~0.6 ms에, 7501 응답이 0.5~3.9 ms에 도착. 항상 DA1이 먼저 |
| 셸에서 `state=working`을 보냄 | 앱의 `program_statuses`에 기록됨 |

## 5. 1단계: 수정

### 5.1 데몬이 질의에 직접 답한다 (원인 1)

`daemon/term-meshd/src/peer/query_filter.rs`의 `osc_query_reply`가 `7501;?`를 처리한다.

- 응답 본문은 앱의 ghostty가 실제로 보내는 것과 같은 `7501;?`이다. Claude는 이 형식도 지원으로 받아들인다.
- 응답은 질의와 같은 종결자로 끝낸다. Claude는 BEL을 쓴다. 지금 함수는 본문만 받으므로 종결자를 인자로 추가하고, OSC 10/11의 동작은 바꾸지 않는다.
- 질의는 앱으로 보내는 출력에서 뺀다. 남겨 두면 앱도 답해서 응답이 두 번 간다.
- `state=...` 보고는 지금처럼 앱으로 통과시킨다.

### 5.2 늦은 응답이 셸 입력으로 들어가지 않게 한다

옛 데몬이나 재생된 출력에 남은 질의에는 앱이 다시 답할 수 있다. 그 응답이 원격 셸에 입력되지 않도록, relay의 입력 필터가 `OSC 7501;?`로 시작하는 응답을 버린다. 같은 규칙을 두 구현에 넣는다.

- `daemon/term-mesh-peer-relay/src/main.rs`의 `is_terminal_osc_response`
- `Sources/RelayInputFilter.swift`

옛 데몬에 연결하면 Claude가 지금처럼 상태를 보내지 않는다. 이 경우는 데몬을 업데이트해야 해결된다.

### 5.3 Mac 앱이 호스트인 원격 pane

`PeerTerminalQueryStripper.isOSCQuery`는 OSC 10/11 질의만 뺀다. 여기서는 호스트의 ghostty가 이미 제때 답하므로 뷰어의 두 번째 응답만 막으면 된다. 같은 PR에서 `7501;?`를 추가한다.

## 6. 유지하는 결정

- `prompt_start`는 상태를 지우는 신호로 쓰지 않는다. 셸이 프롬프트를 그릴 때마다 와서, 보고 23 ms 뒤에 상태를 지운 적이 있다.
- `msg`와 `title`은 저장하지도 표시하지도 않는다. 명령 내용이 들어갈 수 있다.
- 새 소켓 명령을 만들지 않고 `workspace.sidebar_state`를 쓴다.

## 7. 검증

| 대상 | 방법 |
|---|---|
| 응답 순서 | 데몬 단위 테스트: `7501;?`와 `CSI c`를 함께 넣으면 7501 응답이 먼저 나온다 |
| 질의 제거와 종결자 | 데몬 단위 테스트: BEL과 ST 각각, 바이트를 나눠 넣은 경우 포함 |
| 보고 통과 | 데몬 단위 테스트: `state=...`는 바뀌지 않고 통과한다 |
| 입력 필터 | Rust와 Swift에 같은 입력을 쓰는 테스트 |
| 전체 경로 | mac-sub `tests_v2`: 데몬 소유 pane에서 질의 순서와 `program_statuses` 확인 |
| 실제 Claude | 새 데몬에서 새로 시작한 Claude의 신뢰 확인 화면에서 `blocked/permission` 확인 |

Claude는 시작할 때만 질의한다. 이미 떠 있는 Claude에서는 수정 효과가 보이지 않는다.

## 8. 2단계 후보

1단계 결과를 본 뒤 각각 따로 결정한다.

- **hook 상태와 통합:** hook이 쓰는 "Running", "Needs input"은 workspace 단위라 7501과 함께 보일 수 있다. 7501 기록이 있는 pane은 7501을 우선한다.
- **재접속 때 복원:** 앱을 다시 열었을 때 마지막 상태가 돌아오는지 확인이 필요하다. 돌아오지 않으면 데몬이 마지막 상태를 보관했다가 내려 준다. 창 제목을 보관하는 `set_live_title`이 선례다.
- **비정상 종료 정리:** Claude가 강제 종료되면 `clear`가 오지 않아 상태가 남는다. 보고한 프로그램이 foreground에서 빠졌는지로 판단한다.
- **모바일 표시:** 데몬이 상태를 보관하게 되면 모바일 목록에도 같은 값을 쓴다.
