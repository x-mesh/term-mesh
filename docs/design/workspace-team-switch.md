# 설계 초안 — workspace 팀 스위치와 "작업 보내기"

작성일: 2026-12-15
상태: 초안. 구현 전. §7은 2026-12-15에 권장안으로 확정했다(원격 회신 경로는 §5 실험 뒤 최종 확정).
관련 코드: `Sources/TeamOrchestrator.swift`, `Sources/ReviewBoardPanelView.swift`, `Sources/ReviewBoardCoordinatorService.swift`, `daemon/term-mesh-cli/src/tm_agent/reply.rs`, `daemon/term-mesh-cli/src/tm_agent/remote_leader.rs`

---

## 1. 배경

한 workspace에 이미 실행 중인 agent 세션을 여러 개 띄워 두고, 그중 하나를 리더로 써서 일을 나누는 사용법이 생겼다. 2026-12-15에 실제로 쓴 구성은 다음과 같다.

| pane | 호스트 | 역할 |
|---|---|---|
| `surface:3` | 이 Mac | 리더 |
| `surface:4` | 이 Mac | worker |
| `surface:17` | mac-sub (relay pane) | worker |
| `surface:18` | mac-sub2 (relay pane) | worker |

이 구성으로 하달할 때 네 가지가 걸렸다.

1. 이 workspace에는 팀이 없었다(`team not found: ws-dc159fd6`). 그래서 리더는 `term-mesh send --surface surface:17`로 지시를 직접 입력했다. surface 번호는 화면 배치와 따로 움직이고, 레이아웃이 바뀌면 함께 바뀐다.
2. 2KB짜리 지시를 한 줄로 만들어 입력하고 Enter를 따로 보냈다. 상대 세션이 바쁘면 지시가 대기열에 들어갔는지 알 수 없었다.
3. 원격 worker에는 리더 쪽 later 목록도, 리더가 읽은 코드도 없다. 그래서 파일 경로, 줄 번호, 규칙을 지시마다 다시 적었다.
4. 결과는 1분마다 세 화면을 읽어 `LEADER-REPORT` 줄을 찾는 방식으로 회수했다. 바쁨, 대기, 막힘 같은 상태는 보이지 않았다.

다만 같은 workspace에 있다고 해서 항상 팀으로 묶어도 되는 것은 아니다. 목적이 다른 pane이 섞여 있으면 지시가 엉뚱한 세션에 갈 수 있다. 그래서 기본은 지금처럼 일반 workspace로 두고, 사용자가 스위치를 켰을 때만 팀이 되게 한다.

## 2. 범위

| 단계 | 내용 |
|---|---|
| 1a | 리뷰보드의 workspace 팀 스위치. 이 Mac의 pane만 멤버로 받는다. `@이름`으로 보내기, `tm-agent reply` 회신, pane 상태 배지 |
| 1b | relay pane(다른 Mac의 세션)을 멤버로 받기. §5의 회신 경로 실험 결과에 따라 진행한다 |
| 2 | 명령 팔레트 "작업 보내기": 수신자 고르기, 작업 템플릿, later 연동, 소유 파일 충돌 경고 |

1a는 1b 없이 혼자 출시하고 시험할 수 있다. 원격 회신 경로를 아직 정하지 못했기 때문에, 그 결정이 스위치 전체를 막지 않도록 나눈다.

범위 밖:
- 새 agent pane을 띄우는 일. 이미 `/team-up`, `tm-agent attach`가 한다.
- 공유 보드(작업 캡슐을 여러 호스트가 같이 보는 문서). `tm-agent context`가 팀 단위 키-값 저장소로 이미 있으므로, 2단계에서 필요할 때 이것을 먼저 검토한다.

## 3. 지금 코드에서 확인한 것

각 항목은 재사용(그대로 씀), 신규(새로 만듦), 미확인(실험이 필요함) 중 하나다.

| 항목 | 분류 | 근거 |
|---|---|---|
| workspace 팀 이름 `ws-<첫 8자리 hex>` | 재사용 | `TeamOrchestrator.workspaceTeamName(for:)` (`TeamOrchestrator.swift:3989`). `tm-agent`도 `TERMMESH_WORKSPACE_ID`로 같은 이름을 계산한다 |
| `ws-`가 아닌 팀이 이미 있는 workspace는 거부 | 재사용 | `attachToWorkspace`의 R7 검사 (`TeamOrchestrator.swift:4026`). §7의 "기존 팀과 겹칠 때"는 이 규칙을 따른다 |
| 팀 멤버 모델 | 재사용 | `AgentMember`에 `panelId`, `workspaceId`, `agentInstanceId`가 있고, 원격 pane이면 `remoteSurfaceID`가 있다 (`TeamOrchestrator.swift:433`, `:476`) |
| 원격 pane으로 텍스트와 Return 보내기 | 재사용 | 원격 pane이면 텍스트와 Return 사이에 1.5초를 둔다(`remoteReturnGap`, `TeamOrchestrator.swift:8002`, `:8171`) |
| 리뷰보드가 팀 작업을 보여 줌 | 재사용 | `ReviewBoardCoordinatorService`가 `TeamOrchestrator.shared.listTeams()`의 모든 팀 작업을 모은다. 한 지시를 여러 agent에게 보낸 묶음(dispatch)도 카드 하나로 합친다 |
| 이미 떠 있는 pane을 멤버로 등록 | 신규 | `tm-agent attach`는 새 agent pane을 split으로 띄운다(`agentCli`, `agentModel`을 받는다). 실행 중인 pane을 프로세스를 띄우지 않고 등록하는 경로는 없다. CLI가 부르는 `team.register_agent`는 앱에 처리기가 없다 |
| 로컬 pane에서 `reply`의 보낸 사람 식별 | 신규 | `reply.rs:331`은 `TERMMESH_AGENT_INSTANCE_ID`를 먼저 보고, 없으면 `TERMMESH_AGENT_NAME`과 `TERMMESH_PANEL_ID`가 모두 맞는 멤버를 찾는다. 등록만 된 pane에는 agent 이름 환경 변수가 없으므로, panel id만으로 멤버를 찾는 경로가 필요하다 |
| 원격 pane에서 `reply`의 회신 경로 | 미확인 | `remote_leader.rs:249`는 route 파일을 `TERMMESH_LEADER_ROUTE_FILE`, 또는 `TERMMESH_LEADER_TEAM_UUID`로 정한 경로에서 찾는다. 두 변수 모두 프로세스를 띄울 때 넣는 값이다. mac-sub의 claude에는 이 변수가 없고, 자기 Mac의 `TERMMESH_WORKSPACE_ID`(`546B52D0…`)와 앱 소켓을 갖는다. 그래서 그 안에서 `tm-agent reply`를 실행하면 리더 팀 `ws-dc159fd6`가 아니라 mac-sub의 `ws-546b52d0`로 갈 것이다(추정) |
| 원격 회신의 위조 거부 | 재사용 | 395ea901(#1255)이 원격 worker의 route 파일 회신이 결과 보드에 한 번만 들어가고, `--from`과 `--team` 위조는 거부된다는 것을 E2E로 확인했다 |

## 4. 1a 설계 — 로컬 pane

### 4.1 스위치

- 리뷰보드 머리에 "이 workspace를 팀으로" 스위치를 둔다. 대상은 리뷰보드가 지금 보여 주는 창의 선택된 workspace다.
- 리뷰보드는 앱 전체의 팀을 보여 주므로, 스위치 옆에 대상 workspace 이름을 표시한다.
- 스위치 상태와 멤버 목록은 workspace 설정으로 저장한다. 앱을 다시 띄워도 유지한다.

### 4.2 켜기

1. 리더를 정한다. 스위치는 pane이 아니라 패널 UI이므로 "호출한 pane"이 없다. 그래서 켜는 순간 그 workspace에서 포커스된 pane을 리더 후보로 보여 주고, 사용자가 바꿀 수 있게 한다.
2. 멤버 후보를 보여 준다. 그 workspace에서 agent CLI(claude, codex 등)가 실행 중인 pane을 후보로 고르고, 모두 체크된 상태로 확인 창을 띄운다. agent 실행 여부를 판정하는 기존 신호가 무엇인지는 구현 전에 확인한다(§8).
3. 이름을 정한다. 기본 이름은 호스트와 pane 제목에서 만든다. 예를 들어 `local-1`, `mac-sub`처럼 만들고, 겹치면 `-2`를 붙인다. 확인 창에서 고칠 수 있다. 이름은 `^[a-zA-Z0-9_-]{1,32}$`를 따른다(기존 agent 이름 규칙).
4. 새 RPC `team.adopt_panels`로 등록한다. 인자는 `workspace_id`, `leader_panel_id`, `members[{panel_id, name}]`이다. 앱은 `ws-<hex>` 팀을 만들고 리더를 넘겨받은 뒤, 멤버마다 기존 `panelId`를 가진 `AgentMember`를 만든다. 프로세스를 띄우지 않고, 초기 프롬프트도 보내지 않는다.
5. 리더 pane에 한 줄 안내를 보내지 않는다. 사용자가 고른 세션의 대화에 끼어들지 않기 위해서다. 팀이 생겼다는 사실은 리뷰보드와 pane 배지로만 알린다.

### 4.3 보내기

- `tm-agent send @local-1 "…"`는 기존 `team.send` 경로를 탄다. 지시는 리뷰보드에 작업 카드로 남는다.
- 여러 줄 지시는 기존 send 경로가 처리하는 방식을 따른다. 사람이 입력하는 경로(`term-mesh send`)처럼 한 줄로 만들 필요가 없어야 한다. 이것이 실제로 되는지는 구현할 때 확인한다.
- 받는 세션이 바쁘면, 지시가 그 CLI의 대기열에 들어갔다는 사실을 카드에 표시한다.

### 4.4 회신

- 등록된 pane에서 `tm-agent reply`를 실행하면, 팀 이름은 지금처럼 `TERMMESH_WORKSPACE_ID`에서 `ws-<hex>`로 정해진다.
- 보낸 사람은 `TERMMESH_PANEL_ID`만으로 찾는다. `instance_id_from_current_pane`에 "이름 환경 변수가 없으면 panel id가 맞는 멤버 하나"라는 경로를 더한다. 맞는 멤버가 없거나 둘 이상이면 지금처럼 거부한다.
- 회신은 리뷰보드 카드로 들어오고, 리더는 `tm-agent wait --mode any`로 기다린다. 화면을 읽어 결과를 찾는 일이 없어진다.

### 4.5 상태 배지

- pane 머리에 `작업 중`, `대기`, `막힘`, `완료` 배지를 붙인다.
- 값은 기존 agent 상태(`agent_state`)와 입력 대기(`waiting_input`)에서 가져온다(Mission Control 설계 `docs/design/mission-control-approval-queue.md` §3 참고).

### 4.6 끄기

- 팀 멤버십만 해제한다. pane과 그 안의 프로세스는 종료하지 않는다.
- 끝나지 않은 작업 카드가 있으면 끄기 전에 개수를 보여 주고 확인을 받는다.

## 5. 1b 설계 — relay pane

보내기는 1a와 같다. 원격 pane에 텍스트를 넣는 경로(`remoteReturnGap`)가 이미 있기 때문이다. 문제는 회신이다. 후보는 두 가지다.

| 후보 | 방식 | 장점 | 단점 |
|---|---|---|---|
| A. 원격 surface 기준 route 파일 | 리더 앱이 peer 연결로 원격 호스트에 `~/.term-mesh/agent-routes/surface-<원격 surface id>.json`을 둔다. `remote_leader.rs`의 route 찾기에 "`TERMMESH_SURFACE_ID`로 정한 경로" 단계를 더한다 | 이미 떠 있는 세션에 환경 변수를 넣지 않아도 된다. #1255의 route 파일 인증과 위조 거부를 그대로 쓴다. 리더 쪽 peer list의 surface id(`[f2023e62]`)와 원격 프로세스의 `TERMMESH_SURFACE_ID`(`F2023E62-…`)가 같다는 것은 확인했다 | 두 Mac 모두 새 `tm-agent`가 필요하다. route 파일을 두고 지우는 생명주기(끄기, 재시작, pane 닫힘)를 새로 관리해야 한다 |
| B. mesh 보내기와 `mesh-reply` | 리더가 mesh로 보내고, 원격 세션이 머리말의 `tm-agent mesh-reply`로 답한다 | 환경 변수가 필요 없고, 이미 출시된 경로다 | 한 요청에 한 번만, 기본 15분 안에만 답할 수 있다. 원격 쪽에도 팀이 있어야 하고, 원격 호스트가 리더 호스트에 연결된 적이 있어야 한다. 진행 보고나 막힘 보고를 여러 번 보낼 수 없다 |

권장은 A다. 작업 하나에 여러 번 보고하는 사용법(진행, 막힘, 완료)에는 B의 일회용 답장이 맞지 않는다.

### 5.1 실험 결과 (2026-12-15, 판정: 조건부)

브랜치 `spike/remote-reply-route`(로컬 커밋 `c6e04cb7`)에서 A를 실험했다. route 파일 인증, 역방향 hop, 위조 거부는 지금 코드로 성립한다. 다만 route 파일만 두어서는 회신이 받아들여지지 않는다.

- 리더 앱은 보낸 사람을 grant와 멤버의 연결로 정한다(`remoteAgentReportAuthor`, `TeamOrchestrator+RemoteAgent.swift:5690`). 원격 pane이 멤버로 등록되어 있고 그 멤버에 묶인 grant lease가 있어야 한다. 없으면 `report_requires_agent_route`로 거부한다. 손으로 만든 grant는 그보다 앞에서 `unknown_grant`로 거부한다.
- env가 없는 세션의 `tm-agent reply`는 자기 Mac의 workspace로 계산한 팀(`ws-546b52d0`)과 sender `anonymous`를 보낸다. 리더 앱은 이것을 `forged_team`으로 거부한다. route의 팀을 쓰고 sender를 비우면 수락하고, sender는 grant의 멤버로 채운다(Swift 단위 테스트로 확인).
- route 파일은 peer 연결이 아니라 SSH로 배치한다(`stageRemoteAgentRouteFile`, `:9988`). 그래서 `sshTarget`이 없는 호스트에는 둘 수 없다. 파일 소유자와 pane 셸의 계정이 같아야 한다(`remote_leader.rs:334`).
- 위조 거부는 리더 앱이 grant로 판정하므로, surface 기준 찾기 단계를 더해도 약해지지 않는다(`validateGrant`, `forged_team`, `forged_agent`).
- 실제 두 Mac 회신은 아직 관찰하지 못했다. 멤버와 lease를 만드는 경로가 없기 때문이다.

### 5.2 1b 구현 묶음

아래를 한 묶음으로 구현해야 1b가 성립한다.

1. `team.adopt_panels`의 원격 멤버 처리: `agentInstanceId` 부여, `remoteSurfaceID`를 가진 `AgentMember` 생성, grant 발급(`bootstrapRemoteAgentRoute`), lease와 keepalive 등록(`startRemoteAgentRouteKeepalive`). 두 함수는 지금 `private`이다.
2. `surface-<원격 surface id>.json` route 파일 배치. 기존 SSH 배치 스크립트를 쓰고, 바이트 surface id를 원격 `TERMMESH_SURFACE_ID` 표기로 바꾸는 규칙을 Rust 쪽 파일 이름 규칙과 맞춘다.
3. route 파일에 `team_name`을 더하고, tm-agent는 route가 있으면 팀 이름을 이 값에서 가져온다.
4. tm-agent의 surface 기준 찾기 단계와 sender 처리: route가 있고 `TERMMESH_AGENT_NAME`이 없으면 `agent_name`을 보내지 않는다. 두 Mac 모두 새 tm-agent가 필요하다.
5. 생명주기: 스위치를 끌 때, 멤버를 뺄 때, pane이 닫힐 때 원격 파일을 지우고 lease를 revoke한다. 남은 파일은 그 pane의 모든 팀 명령을 리더로 보내 `unknown_grant`로 실패하게 만든다. 파일의 만료값은 keepalive 뒤에도 바뀌지 않으므로 클라이언트 만료 검사로는 막을 수 없다.
6. 알려진 위험: Claude 백그라운드 세션(`/bg`)은 시작한 pane의 `TERMMESH_SURFACE_ID`를 물려받아 같은 멤버로 회신한다. daemon은 이름에서 surface id를 만들므로 id가 재사용될 수 있다. 5의 정리가 두 위험을 함께 줄인다.
7. 두 Mac relay E2E: env 없는 원격 세션의 회신이 한 번만 도착하는지, `--from`·`--team` 위조가 어디에도 남지 않는지.

## 6. 2단계 — 명령 팔레트 "작업 보내기"

1a(와 1b)의 수신자 목록, 회신 경로, 상태 배지 위에 얹는 UI다.

| 단계 | 내용 |
|---|---|
| 열기 | 명령 팔레트에서 "작업 보내기". 스위치가 켜진 workspace에서만 보인다 |
| 수신자 | 팀 멤버를 상태 배지와 함께 보여 주고, 하나 이상 고른다. 바쁜 멤버를 고르면 "대기열에 들어감"을 표시한다 |
| 템플릿 | 브랜치, 소유 파일, 금지 경로, 검증 방법, 보고 형식, 머지 금지 여부 |
| 보내기 | `team.send`로 보낸다. 여러 명에게 보내면 리뷰보드에서 dispatch 카드 하나로 묶인다 |

함께 넣을 기능:
- later 항목을 고르면 제목, 이유, `--files`가 템플릿에 들어가고, 보낼 때 그 항목을 `promote`한다.
- 이미 다른 멤버에게 준 소유 파일과 겹치면 보내기 전에 경고한다.
- 저장소별 템플릿 기본값을 저장한다.

## 7. 결정

2026-12-15에 아래 권장안을 채택했다.

| 항목 | 결정 | 이유 |
|---|---|---|
| 켜진 동안 새로 연 agent pane | 리뷰보드에서 확인 후 합류 | 스위치를 켠 의도가 "지금 화면의 세션들"인지 분명하지 않다 |
| 원격 회신 경로 | §5의 A. 실험 판정 조건부, §5.2 묶음으로 구현 | 여러 번 보고하는 사용법에 맞다 |
| 스위치 상태 저장 | 저장 | 이런 구성은 몇 시간씩 이어진다 |
| 기존 팀과 겹칠 때 | 합치지 않고 안내 | `attachToWorkspace`가 이미 `ws-`가 아닌 팀이 있는 workspace를 거부한다. 같은 규칙을 따른다 |
| 리더 | 켤 때 포커스된 pane, 확인 창에서 변경 가능 | 패널 UI에는 호출한 pane이 없다 |

## 8. 구현 전에 확인할 것

- pane에서 agent CLI가 실행 중인지 판정하는 기존 신호. 후보는 agent 세션 감지, pane 제목, Claude 세션 파일 감지(`claudeSessionId` 캡처)다.
- `team.send`가 여러 줄 텍스트를 등록된(새로 띄우지 않은) pane에 그대로 넣을 수 있는지.
- 등록된 pane이 닫혔을 때 멤버를 어떻게 정리할지. 기존 agent pane 닫힘 처리(`archive_pane`)를 그대로 쓸 수 있는지 본다.

## 9. 제약

- 보내기와 등록은 macOS 포커스와 앱 안 선택을 바꾸지 않는다(소켓 포커스 정책).
- 새 소켓 명령(`team.adopt_panels` 등)은 main 스레드 밖에서 파싱하고 검증한다. 모델과 UI를 바꾸는 최소 부분만 `DispatchQueue.main.async`로 보낸다.
- UI 문자열은 `Resources/Localizable.xcstrings`에 넣는다.
- 새 leader 명령을 추가하면 Claude 명령, Codex prompt, Codex skill, installer 관리 목록, IME alias를 함께 고친다.

## 10. 검증 계획

| 대상 | 방법 |
|---|---|
| 이름 규칙, panel id만으로 멤버 찾기, 위조 거부 | Rust 단위 테스트(`reply.rs`), Swift 단위 테스트(`team.adopt_panels` 입력 검증) |
| 1a 전체 흐름 | `tests_v2` socket E2E, mac-sub에서 `scripts/e2e-remote.sh run`. pane 둘을 띄운 뒤 스위치를 켜고 등록, `send @이름`, 그 pane에서 `reply`, 리뷰보드 카드와 `wait` 결과를 확인한다. worker가 해석한 팀 이름이 `ws-<hex>`인지 단언한다 |
| 1b 원격 회신 | 두 Mac relay E2E(`scripts/e2e-relay-suite.sh --groups gui` 구성). 원격 pane의 `reply`가 리더 보드에 한 번만 들어오는지, `--from`과 `--team` 위조가 어디에도 기록되지 않는지 확인한다 |
| 포커스 | 등록과 보내기 전후에 포커스된 workspace와 pane이 같은지 단언한다 |

## 11. PR 나누기

1. `reply`의 panel id 경로와 `team.adopt_panels` RPC, 단위 테스트
2. 리뷰보드 스위치, 확인 창, 상태 배지, 1a E2E
3. 원격 회신 경로 실험(§5 A) 결과 정리
4. 1b 구현과 두 Mac E2E
5. 명령 팔레트 "작업 보내기"
