# 설계 — workspace 팀 스위치와 "작업 보내기"

작성일: 2026-12-15
상태: 1a와 1b는 develop에 머지했다(1a #1356·#1359, 1b #1357·#1358·#1360). 1b 두 Mac E2E(#1362)와 2단계(#1361)는 PR이 열려 있다. 남은 작업은 §12에 정리했다.
관련 코드: `Sources/TeamOrchestrator.swift`, `Sources/TeamOrchestrator+AdoptRemote.swift`, `Sources/ReviewBoardWorkspaceTeamSwitch.swift`, `Sources/GhosttyPaneSurfaceProvider.swift`, `daemon/term-mesh-cli/src/tm_agent.rs`, `daemon/term-mesh-cli/src/tm_agent/remote_leader.rs`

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

| 단계 | 내용 | PR |
|---|---|---|
| 1a | 리뷰보드의 workspace 팀 스위치. 이 Mac의 pane만 멤버로 받는다. 이름 환경 변수 없는 `tm-agent reply` 회신, pane 상태 배지 | #1356, #1359 (머지) |
| 1b | relay pane(다른 Mac의 세션)을 멤버로 받기. route 파일 회신 경로 | #1357, #1358, #1360 (머지), #1362 (E2E, 열림) |
| 2 | 명령 팔레트 "작업 보내기": 수신자 고르기, 작업 템플릿, 소유 파일 충돌 경고 | #1361 (열림) |

1a는 1b 없이 혼자 출시하고 시험할 수 있게 나눴다. 원격 회신 경로를 정하는 일이 스위치 전체를 막지 않게 하기 위해서였다.

범위 밖:
- 새 agent pane을 띄우는 일. 이미 `/team-up`, `tm-agent attach`가 한다.
- 공유 보드(작업 캡슐을 여러 호스트가 같이 보는 문서). `tm-agent context`가 팀 단위 키-값 저장소로 이미 있으므로, 필요해지면 이것을 먼저 검토한다.

## 3. 설계 전에 코드에서 확인한 것

각 항목은 재사용(그대로 씀), 신규(새로 만듦), 미확인(실험이 필요함) 중 하나로 분류했다. 마지막 열은 구현 결과다.

| 항목 | 분류 | 근거 | 결과 |
|---|---|---|---|
| workspace 팀 이름 `ws-<첫 8자리 hex>` | 재사용 | `TeamOrchestrator.workspaceTeamName(for:)` (`TeamOrchestrator.swift:3993`). `tm-agent`도 `TERMMESH_WORKSPACE_ID`로 같은 이름을 계산한다 | 그대로 썼다 |
| `ws-`가 아닌 팀이 이미 있는 workspace는 거부 | 재사용 | `attachToWorkspace`의 R7 검사 (`TeamOrchestrator.swift:4012`) | `team.adopt_panels`가 같은 규칙으로 거부한다(#1356) |
| 팀 멤버 모델 | 재사용 | `AgentMember`에 `panelId`, `workspaceId`, `agentInstanceId`가 있고, 원격 pane이면 `remoteSurfaceID`가 있다 (`TeamOrchestrator.swift:433`, `:476`) | 그대로 썼다 |
| 원격 pane으로 텍스트와 Return 보내기 | 재사용 | 원격 pane이면 텍스트와 Return 사이에 1.5초를 둔다(`remoteReturnGap`) | 그대로 썼다 |
| 리뷰보드가 팀 작업을 보여 줌 | 재사용 | `ReviewBoardCoordinatorService`가 모든 팀 작업을 모으고, 한 지시를 여러 agent에게 보낸 묶음(dispatch)을 카드 하나로 합친다 | 그대로 썼다 |
| 이미 떠 있는 pane을 멤버로 등록 | 신규 | `tm-agent attach`는 새 agent pane을 split으로 띄운다. 실행 중인 pane을 등록하는 경로는 없었다 | `team.adopt_panels` RPC (#1356) |
| 로컬 pane에서 `reply`의 보낸 사람 식별 | 신규 | 등록만 된 pane에는 agent 이름 환경 변수가 없다 | `TERMMESH_PANEL_ID`로 멤버를 찾는 경로 (#1356). 이 코드는 `reply.rs`가 아니라 `tm_agent.rs`의 Reply 분기에 있다 |
| 원격 pane에서 `reply`의 회신 경로 | 미확인 | route 파일은 프로세스를 띄울 때 넣는 환경 변수로만 찾았다 | §5의 A안 (#1357, #1358, #1360) |
| 원격 회신의 위조 거부 | 재사용 | 395ea901(#1255)이 원격 worker의 회신이 한 번만 들어가고 `--from`·`--team` 위조가 거부된다는 것을 E2E로 확인했다 | 그대로 썼다. #1362가 채택한 relay pane에서 다시 확인한다 |

## 4. 1a — 로컬 pane (#1356, #1359)

### 4.1 스위치

- 리뷰보드 머리에 "이 workspace를 팀으로" 스위치를 둔다. 대상 workspace 이름과 켜진 상태(팀 이름, 멤버 수)를 보여 준다. `ws-`가 아닌 팀이 이미 있으면 켤 수 없다고 표시한다.
- 스위치 상태와 멤버 목록은 UserDefaults(`termmesh.workspaceTeamSwitches`)에 저장한다.
- 앱을 다시 띄우면 저장 기록을 복원한다. 복원된 pane은 새 panel id를 받으므로 panel id로 먼저 찾고, daemon 소유 shell은 runner key로 찾는다. 복원 재시도(1초, 3초, 8초)는 window가 리뷰보드를 연결할 때마다 그 window에서 따로 돈다. 아직 열리지 않은 window의 workspace 기록은 지우지 않는다. 열려 있지만 pane이 돌아오지 않은 workspace의 기록은, 그 workspace를 처음 본 뒤 재시도 구간 전체가 지나야 지운다.

### 4.2 켜기

1. 리더 후보는 그 workspace에서 포커스된 로컬 pane이고, 확인 창에서 바꿀 수 있다.
2. 멤버 후보는 agent CLI가 실행 중인 로컬 pane이다. 판정에는 탭 로고와 같은 신호인 `TerminalPanel.agentCLI`를 쓴다. daemon이 폴링한 foreground 앱 가운데 claude, codex, cursor, agy, kiro, gemini, opencode만 agent로 본다. 후보는 모두 체크된 상태로 보여 준다.
3. 기본 이름은 `local-1`, `local-2`처럼 만들고 확인 창에서 고칠 수 있다. 이름은 `^[a-zA-Z0-9_-]{1,32}$`를 따른다.
4. 확인하면 `team.adopt_panels`(인자 `workspace_id`, `leader_panel_id`, `members[{panel_id, name}]`)와 같은 경로를 앱 안에서 부른다. 앱은 `ws-<hex>` 팀을 만들거나 재사용하고, 멤버마다 기존 `panelId`를 가진 `AgentMember`를 만든다. 프로세스를 띄우지 않고 초기 프롬프트도 보내지 않으며, 포커스와 선택도 바꾸지 않는다.
5. 다른 Mac의 relay pane은 확인 창 후보에서 빠지고 "Panes on other Macs are not supported yet."으로 표시된다. relay pane은 지금 `team.adopt_panels` RPC로만 채택할 수 있다(§5, §12).

### 4.3 보내기

설계는 `tm-agent send @이름`이 리뷰보드에 작업 카드를 남긴다고 적었지만, 실제 `send`는 pane에 전달만 하고 작업을 기록하지 않는다. 그래서 카드가 필요한 경로는 `team.delegate`를 쓴다.

- 1a E2E(`tests_v2/test_workspace_team_switch_local.py`)는 `send`로 전달을 확인하고, 카드와 회신, `wait --tasks`는 `delegate`로 확인한다.
- 2단계의 팔레트도 `team.delegate`를 부른다(§6).

### 4.4 회신

- 등록된 pane에서 `tm-agent reply`를 실행하면, 팀 이름은 `TERMMESH_WORKSPACE_ID`에서 `ws-<hex>`로 정해진다.
- `--from`, `TERMMESH_AGENT_NAME`, `TERMMESH_AGENT_INSTANCE_ID`, remote leader route가 모두 없으면 `TERMMESH_PANEL_ID`로 `team.status`의 멤버를 찾는다(`adopted_reply_panel`, `daemon/term-mesh-cli/src/tm_agent/reply.rs:386`). 찾은 결과에 따라 sender가 다음과 같이 정해진다.

| `TERMMESH_PANEL_ID`의 멤버 | sender | 근거 |
|---|---|---|
| 정확히 1명 | 그 멤버 이름 | `adopted_member_for_panel`, `reply.rs:422` |
| 0명 | 기본 발신자(`TERMMESH_AGENT_NAME`, 없으면 `anonymous`) | `reply.rs:421`, `tm_agent.rs:5641`, `:7370` |
| 2명 이상 | 거부. `--from`을 쓰라는 오류 | `reply.rs:424` |
| `team.status` 실패, 또는 응답에 `agents`가 없음 | 경고를 출력하고 기본 발신자 | `reply.rs:456`, `:461` |

- 0명일 때 거부하지 않고 기본 발신자로 보내는 것은 리더 pane 때문이다. `/team-up`이나 `team.adopt_panels`의 리더는 roster에 agent로 들어가지 않고 팀의 `leaderPanelId`로만 저장되므로, 리더 pane의 이름 없는 `reply`가 0명 경우에 해당한다(#1356 리뷰 L3, `a07cabf3`).
- 알려진 제한: 재시작 뒤 복원된 daemon shell은 환경에 예전 `TERMMESH_PANEL_ID`를 갖고 있다. 그 panel id의 멤버는 0명이므로, 그 pane의 이름 없는 `reply`는 기본 발신자로 나간다.

### 4.5 상태 배지

- pane 머리에 `작업 중`, `대기 중`, `막힘`, `완료` 배지를 붙인다. 머리 도구 버튼이 숨을 때도 배지는 보인다.
- 값은 `agentRuntimeState`, `agentIsWaitingInput`, 그 멤버의 최신 작업 상태에서 정한다. 최신 작업이 `blocked`나 `failed`이면 agent 상태와 관계없이 `막힘`이다.
- 작업 상태는 `TeamDataStore`에서 읽는다. 소켓 요청(`team.task.*`, `tm-agent delegate`)으로 만든 작업은 `TeamOrchestrator.taskBoards`가 아니라 여기에 저장된다.
- 회신 직후에는 pane이 출력 중이라 배지가 6초(`AutoReplyPoller.activityWindow`) 동안 `작업 중`으로 남는다.

### 4.6 끄기와 정리

- 끄기는 팀 멤버십만 해제한다. pane과 그 안의 프로세스는 종료하지 않는다.
- 끝나지 않은 작업이 있으면 개수를 보여 주고 확인을 받는다. DEBUG 소켓 명령 `debug.workspace_team_switch`의 `off`는 `force` 없이 `unfinished_tasks`로 거부한다.
- 정리는 닫힘 hook이 아니라 2초 주기 타이머로 한다. 타이머는 스위치 팀이 하나라도 있을 때만 돈다.
  - pane이 닫힌 멤버를 뺀다.
  - 리더 pane이 닫히거나, 멤버가 모두 없어지거나, 추적하던 pane을 하나도 찾지 못하면 팀을 해제한다.
  - 팀이 아직 없는 기록은 복원을 기다리는 중으로 보고 건너뛴다.
  - 앱 종료 중에는 해제하지 않는다. 종료 과정에서 window가 닫혀도 다음 실행에서 복원할 기록을 남기기 위해서다.

## 5. 1b — relay pane (#1357, #1358, #1360)

보내기는 1a와 같다. 원격 pane에 텍스트를 넣는 경로(`remoteReturnGap`)가 이미 있기 때문이다. 문제는 회신이었고, 후보는 두 가지였다.

| 후보 | 방식 | 장점 | 단점 |
|---|---|---|---|
| A. 원격 surface 기준 route 파일 | 리더 앱이 원격 호스트에 `~/.term-mesh/agent-routes/surface-<원격 surface id>.json`을 둔다. `remote_leader.rs`의 route 찾기에 "`TERMMESH_SURFACE_ID`로 정한 경로" 단계를 더한다 | 이미 떠 있는 세션에 환경 변수를 넣지 않아도 된다. #1255의 route 파일 인증과 위조 거부를 그대로 쓴다 | 두 Mac 모두 새 `tm-agent`가 필요하다. route 파일의 생명주기를 새로 관리해야 한다 |
| B. mesh 보내기와 `mesh-reply` | 리더가 mesh로 보내고, 원격 세션이 머리말의 `tm-agent mesh-reply`로 답한다 | 환경 변수가 필요 없고, 이미 출시된 경로다 | 한 요청에 한 번만, 기본 15분 안에만 답할 수 있다. 진행 보고나 막힘 보고를 여러 번 보낼 수 없다 |

A를 채택했다. 작업 하나에 여러 번 보고하는 사용법(진행, 막힘, 완료)에는 B의 일회용 답장이 맞지 않는다.

### 5.1 실험 결과 (2026-12-15, 판정: 조건부)

브랜치 `spike/remote-reply-route`(로컬 커밋 `c6e04cb7`)에서 A를 실험했다. route 파일 인증, 역방향 hop, 위조 거부는 그때 코드로 성립했다. 다만 route 파일만 두어서는 회신이 받아들여지지 않았다.

- 리더 앱은 보낸 사람을 grant와 멤버의 연결로 정한다(`remoteAgentReportAuthor`, `TeamOrchestrator+RemoteAgent.swift:5690`). 원격 pane이 멤버로 등록되어 있고 그 멤버에 묶인 grant lease가 있어야 한다. 없으면 `report_requires_agent_route`로 거부한다. 손으로 만든 grant는 그보다 앞에서 `unknown_grant`로 거부한다.
- env가 없는 세션의 `tm-agent reply`는 자기 Mac의 workspace로 계산한 팀과 sender `anonymous`를 보낸다. 리더 앱은 이것을 `forged_team`으로 거부한다.
- route 파일은 peer 연결이 아니라 SSH로 배치한다(`stageRemoteAgentRouteFile`, `TeamOrchestrator+RemoteAgent.swift:9995`). 그래서 `sshTarget`이 없는 호스트에는 둘 수 없다. 파일 소유자와 pane 셸의 계정이 같아야 한다.

### 5.2 구현 결과

| 묶음 항목 | 구현 | PR |
|---|---|---|
| tm-agent의 surface 기준 route 찾기 | 명시 route 파일과 team UUID 파일 다음, 실행 때 받은 환경 변수보다 앞에서 `surface-<소문자 surface id>.json`을 찾는다. 소유자·권한 검사는 다른 route 파일과 같다 | #1357 |
| route의 팀과 sender | route 파일의 선택 필드 `team_name`·`agent_name`을 읽는다. route를 쓰고 팀 이름이 계산된 기본값일 때만 route 팀으로 바꾼다. `--team`이나 `TERMMESH_TEAM`으로 지정한 값은 바꾸지 않는다. `TERMMESH_AGENT_NAME`이 없으면 `team.report`의 기본 sender를 보내지 않는다 | #1357 |
| relay pane 채택 | `team.adopt_panels`가 relay pane 멤버를 받는다. 원격 surface id와 호스트를 찾아 `remoteSurfaceID`를 가진 `AgentMember`를 만들고, `agentInstanceId`를 준다. 채택한 멤버는 `hostKey`를 비워, 앱이 띄운 원격 CLI처럼 종료 대상이 되지 않게 한다 | #1358 |
| grant와 lease | 멤버마다 `bootstrapRemoteAgentRoute`로 grant를 발급하고 `startRemoteAgentRouteKeepalive`로 lease를 등록한다 | #1358 |
| route 파일 배치 | 기존 SSH 배치 스크립트로 route 파일을 둔다. payload에 `team_name`과 `agent_name`을 넣는다. 원격 `TERMMESH_SURFACE_ID` 표기가 둘 다 가능해 두 이름으로 쓴다. 파일 이름 규칙은 Swift와 Rust 테스트가 같은 벡터 파일(`daemon/term-mesh-cli/src/tm_agent/testdata/surface_route_file_names.json`)로 고정한다 | #1358 |
| 쓸 수 없는 호스트 | `sshTarget`이 없거나, surface id가 16바이트가 아니거나, 호스트 목록에 없으면 `remote_member_unavailable`로 거부하고 이유를 돌려준다 | #1358 |
| 정리 | 멤버가 빠지거나, 팀이 삭제되거나, pane이 닫히면 grant를 철회하고 원격 파일을 지운다. 지우는 대상은 지금 grant를 담은 파일뿐이다 | #1358 |
| 메시지 바인딩 | 원격 worker의 `reply`는 `team.report` 다음에 `team.message.post`를 보낸다. 리더 앱은 이제 둘 다 grant의 멤버로 묶는다. 다른 팀은 `forged_team`, 다른 보낸 사람은 `forged_agent`로 거부하고, `from`이 없거나 `anonymous`이면 멤버 이름으로 채운다(`bindRemoteAgentRequest`, `GhosttyPaneSurfaceProvider.swift:2611`). tm-agent도 `team.message.post`의 기본 `from`을 route의 `agent_name`으로 바꾼다 | #1360 |
| 두 Mac E2E | `tests_v2/test_workspace_team_remote_member_reply.py`: 채택 전 환경 변수 없음, 채택 뒤 route 파일 두 개(`0600`), env 없는 `reply`가 report와 inbox 메시지 한 건씩 `from=remote-mate`로 남음, `--from`·`--team` 위조 거부, `team.detach` 뒤 파일 삭제와 회신 차단을 확인한다 | #1362 (열림) |

#1358에서 확인한 제한:
- RPC는 route 파일이 생기기 전에 성공을 돌려준다. 나중에 설치가 실패하면 그 멤버를 빼고 remote-work 로그에만 남긴다.
- 한 요청에 쓸 수 없는 relay pane이 하나라도 있으면 요청 전체가 거부된다.
- 앱이 종료·재시작·충돌하면 원격 파일이 철회된 grant를 가진 채 남고, 그 pane의 팀 명령이 실패한다.
- pane이 닫히면 route는 내리지만 팀 멤버에서는 빼지 않는다.
- `PeerMenu`의 미러 열기는 채택한 pane이 든 원격 workspace를 새로 열지 않고 팀의 로컬 workspace로 이동한다.

알려진 제한: 원격 회신의 신원은 원격 pane의 surface id에 묶여 있다.
- tm-agent는 `HOME`과 `TERMMESH_SURFACE_ID`만으로 `surface-<id>.json`을 찾는다(`remote_leader.rs:295`, `:317`). route 파일에는 세션을 가리는 값이 없고, 리더 앱은 grant의 멤버로 sender를 정한다. 그래서 채택한 relay pane 안에서 이 환경을 물려받은 다른 프로세스의 `reply`도 같은 멤버로 기록된다. 그 pane에서 시작한 Claude 백그라운드 세션(`/bg`)이 이 환경을 물려받으면 여기에 해당한다.
- daemon은 이름 key로 만든 surface의 id를 그 key의 UUIDv5로 정한다(`surface_id_from_name`, `daemon/term-meshd/src/peer/surface.rs:5133`, `ensure_surface_with_env`, `daemon/term-meshd/src/peer/layout.rs:3254`). 같은 key로 surface를 다시 만들면 같은 id를 받는다. 그 id의 route 파일과 grant가 아직 살아 있으면, 새 pane의 `reply`도 기존 멤버로 기록된다. split으로 만든 pane은 daemon 실행마다 바뀌는 nonce를 id에 넣으므로 재시작 뒤에도 id가 반복되지 않는다(`layout.rs:3964`).
- pane이 닫히면 #1358의 정리가 grant를 철회하고 파일을 지운다. 그 뒤에 같은 id로 보낸 회신은 grant 검사에서 거부된다. 다만 앱이 재시작되면 파일이 남는다.

## 6. 2단계 — 명령 팔레트 "작업 보내기" (#1361, 열림)

| 단계 | 내용 |
|---|---|
| 열기 | 명령 팔레트에서 "작업 보내기". 스위치가 켜진 workspace에서만 보인다 |
| 수신자 | 팀 멤버를 pane 배지와 함께 보여 주고, 하나 이상 고른다. 배지가 `작업 중`인 멤버를 고르면 "대기열에 들어감"을 표시한다 |
| 템플릿 | 작업 내용(필수), 브랜치, 소유 파일, 금지 경로, 검증 방법, 보고 형식, 머지 금지 |
| 보내기 | `team.send`는 카드를 남기지 않으므로 `team.delegate`를 앱 안에서 부른다. `panel_id`로 pane을 지정하고 `submit_return`을 켠다. 여러 명에게 보내면 같은 `wave_id`를 붙여 리뷰보드에서 dispatch 카드 하나로 묶는다 |
| 소유 파일 경고 | 같은 팀의 끝나지 않은 작업 description에서 `Owned files:` 목록을 읽어 비교한다. 겹치면 경고하고 버튼이 "그래도 보내기"로 바뀐다 |

`panel_id`로 지정하면 delegate의 idle pool 판정을 거치지 않는다. 그래서 바쁜 멤버에게 보낸 작업은 그 agent의 입력 대기열에 붙여 넣어진다.

## 7. 결정

| 항목 | 결정 | 이유 | 반영 |
|---|---|---|---|
| 켜진 동안 새로 연 agent pane | 리뷰보드에서 확인 후 합류 | 스위치를 켠 의도가 "지금 화면의 세션들"인지 분명하지 않다 | 자동 합류는 넣지 않았다 |
| 원격 회신 경로 | §5의 A | 여러 번 보고하는 사용법에 맞다 | #1357, #1358, #1360 |
| 스위치 상태 저장 | 저장 | 이런 구성은 몇 시간씩 이어진다 | #1359 (UserDefaults) |
| 기존 팀과 겹칠 때 | 합치지 않고 안내 | `attachToWorkspace`와 같은 규칙 | #1356, #1359 |
| 리더 | 켤 때 포커스된 pane, 확인 창에서 변경 가능 | 패널 UI에는 호출한 pane이 없다 | #1359 |
| 카드가 필요한 보내기 | `team.delegate` | `tm-agent send`는 작업을 기록하지 않는다 | #1359 E2E, #1361 |
| pane 닫힘 정리 | 2초 타이머, 스위치 팀이 있을 때만 | 닫힘 hook이 1a 소유 범위 밖 파일에 있었다 | #1359 |
| route 파일 배치 | SSH | 기존 `stageRemoteAgentRouteFile` 경로가 SSH다 | #1358 |

## 8. 설계 때 남긴 확인 항목의 결과

- agent CLI 실행 판정: `TerminalPanel.agentCLI`를 쓴다(§4.2).
- 등록된 pane이 닫혔을 때의 정리: 기존 agent pane 닫힘 처리(`archive_pane`) 대신 2초 타이머로 한다(§4.6).
- `team.send`가 여러 줄 텍스트를 등록된 pane에 그대로 넣는지: 카드가 필요한 경로가 `team.delegate`로 바뀌어서, `team.send`의 여러 줄 처리는 따로 확인하지 않았다.

## 9. 제약

- 보내기와 등록은 macOS 포커스와 앱 안 선택을 바꾸지 않는다(소켓 포커스 정책).
- 새 소켓 명령은 main 스레드 밖에서 파싱하고 검증한다. `team.adopt_panels`는 호출자가 결과를 받아야 하므로 `team.attach`처럼 `MainActor.run` 한 번에서 앱 상태를 확인하고 roster를 기록한다.
- UI 문자열은 `Resources/Localizable.xcstrings`에 넣는다.
- 새 leader 명령을 추가하면 Claude 명령, Codex prompt, Codex skill, installer 관리 목록, IME alias를 함께 고친다.

## 10. 검증

| 대상 | 방법 | 상태 |
|---|---|---|
| 이름 규칙, panel id로 멤버 찾기, 입력 검증 | Rust 단위 테스트, Swift `TeamAdoptPanelsTests` | #1356 |
| 스위치, 복원, 정리, 배지 | Swift `WorkspaceTeamSwitchTests` | #1359 |
| 1a 전체 흐름 | `tests_v2/test_workspace_team_switch_local.py`(mac-sub2): 스위치 on → worker가 `ws-<hex>`로 해석 → `send` 전달 → `delegate` 카드 → 이름 없는 `reply` → `wait --tasks` → force 없는 off 거부 → 포커스 불변 → off 뒤 pane 유지 | #1359 |
| route 찾기와 팀·sender 치환 | Rust `remote_leader` 테스트 | #1357, #1360 |
| relay 채택, 설치 실패, 철회 | Swift `TeamAdoptRemoteMembersTests` | #1358 |
| 원격 회신 바인딩 | Swift `RemoteAgentReportBindingTests` | #1360 |
| 1b 원격 회신 | 두 Mac E2E(runner mac-sub2, fixture mac-sub) | #1362 (열림) |
| 팔레트 | `tests_v2/test_send_task_palette.py`, Swift `SendTaskTests` | #1361 (열림) |

## 11. PR

| 순서 | 내용 | PR | 상태 |
|---|---|---|---|
| 1 | `team.adopt_panels` RPC와 `reply`의 panel id 경로 | #1356 | 머지 |
| 2 | 리뷰보드 스위치, 확인 창, 상태 배지, 1a E2E | #1359 | 머지 |
| 3 | 원격 회신 경로 실험(§5.1) | 로컬 브랜치 `spike/remote-reply-route` | 결과만 이 문서에 반영 |
| 4 | tm-agent surface route 찾기, route 팀·sender | #1357 | 머지 |
| 5 | relay pane 채택, grant·lease, route 파일 배치와 정리 | #1358 | 머지 |
| 6 | 원격 `team.message.post`를 grant 멤버로 바인딩 | #1360 | 머지 |
| 7 | 1b 두 Mac E2E | #1362 | 열림 |
| 8 | 명령 팔레트 "작업 보내기" | #1361 | 열림 |

## 12. 남은 작업

- later 연동: later 항목을 고르면 제목, 이유, `--files`가 템플릿에 들어가고 보낼 때 그 항목을 `promote`한다. #1361 범위 밖이다.
- 저장소별 템플릿 기본값 저장. #1361 범위 밖이다.
- relay pane 수신자: 팔레트(#1361)와 스위치 확인 창(#1359)은 아직 relay pane을 받지 않는다. relay pane은 지금 `team.adopt_panels` RPC로만 채택할 수 있다.
- #1355 리뷰 L4 시험 공백: daemon 이벤트 구독이 재연결된 뒤 앱 경로를 다시 등록하는 분기(`Sources/TermMeshDaemon.swift`)에 테스트가 없다.
- 1b 제한(§5.2): 재시작 뒤 남는 원격 route 파일, RPC가 route 설치보다 먼저 응답하는 것.
- 원격 회신의 세션 구분(§5.2): route에 세션 단위 토큰을 더해, 채택한 pane의 세션만 그 멤버로 회신하게 하는 방안을 검토한다. 지금은 surface id만으로 신원이 정해져, 같은 pane의 다른 세션이나 같은 id를 다시 받은 pane의 회신도 기존 멤버로 기록된다.
- 1a 제한(§4.4): 재시작 뒤 복원된 daemon shell의 이름 없는 `reply`는 panel id로 멤버를 찾지 못해 기본 발신자로 나간다.
- #1362를 머지한 뒤 `scripts/e2e-relay-suite.sh`의 `gui_tests` 배열에 넣을지 정한다.
