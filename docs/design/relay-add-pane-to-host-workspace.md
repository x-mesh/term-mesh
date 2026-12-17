# 상세설계 — 미러 workspace에 원격 pane 추가하기 (출처 연결의 역방향)

작성일: 2026-12-17
상태: 11절 1~6단계 구현 (E2E는 작성했고, 실행 결과는 아직 없다)
선행 설계: [`relay-nested-pane-origin.md`](relay-nested-pane-origin.md) (PR #1367, 구현됨)
관련 코드: `Sources/PaneOriginResolver.swift`, `Sources/PeerWorkspaceMirror+Origins.swift`, `Sources/GhosttyPaneSurfaceProvider.swift`, `Sources/Workspace.swift`, `Sources/CommandPaletteSwitcherModel.swift`, `Sources/ContentView.swift`, `Sources/PeerMenu.swift`, `Sources/Panels/TerminalPanel.swift`, `proto/peer/v1/peer.proto`

표기: **[확인]** 은 코드로 확인한 사실, **[미확인]** 은 구현 전에 확인할 항목이다.

용어:

- **뷰어**: 사용자가 앞에 앉은 Mac (예: MacBook).
- **호스트**: 뷰어가 미러로 보고 있는 workspace의 주인 (예: mac-studio).
- **원래 주인**: pane의 PTY가 실제로 도는 기계 (예: mac-sub).
- **relay pane**: 다른 기계의 PTY에 붙어서 그리는 pane. PTY를 갖지 않는 뷰어다.

---

## 1. 문제

MacBook이 두 relay 호스트의 workspace를 미러로 열어 두었다. 하나는 mac-sub의 workspace이고, 다른 하나는 mac-studio의 workspace `Astar`다. 사용자는 mac-sub 미러에 있는 pane 하나를 `Astar`에 넣고 싶다. 넣은 뒤에는 mac-studio 화면에서도 `Astar` 안에 mac-sub pane이 보여야 한다.

MacBook 로컬 workspace에 있는 mac-sub relay pane을 `Astar`에 넣는 경우도 같은 문제다. 원본 칸이 미러 칸이든 로컬 relay pane이든 둘 다 원래 주인에 붙은 뷰어이기 때문이다 (§4).

지금은 넣을 수 없다. 미러는 호스트 레이아웃을 비춰 보이기만 하므로, 뷰어가 미러에 칸을 직접 만들 수 없다. mac-studio 화면에도 보이려면 mac-studio가 직접 mac-sub에 relay pane을 열어야 한다.

## 2. 결정

| 항목 | 결정 | 이유 |
|------|------|------|
| 의미 | **추가**. 뷰어의 원래 칸은 그대로 둔다. | relay pane은 뷰어라서 "이동"은 닫기와 열기를 합친 것일 뿐이다. 추가는 실패해도 원래 칸을 잃지 않는다. 로컬 workspace로 relay pane을 드래그할 때도 이미 추가로 동작한다 (§3). |
| 누가 붙는가 | **호스트가 자기 경로로** 원래 주인에 붙는다. | 호스트 화면에도 보이려면 호스트가 relay pane을 가져야 한다. 뷰어 경로를 빌려 쓰면 #1367이 금지한 권한 위임이 된다. |
| 뷰어 화면 | 호스트가 붙은 뒤 내보내는 레이아웃의 **출처 꼬리표**로 뷰어가 원래 주인에 직접 붙는다. | #1367 경로를 그대로 쓴다. 바이트 중계가 없다. |
| 메시지 형태 | 응답이 있는 **요청/응답 쌍**. `WorkspaceControl`에 넣지 않는다. | 호스트의 SSH 연결은 몇 초 걸리고 실패할 수 있다. `WorkspaceControl`은 응답이 없어서 실패하면 뷰어가 아무것도 모른다. |
| 해석 규칙 | 호스트는 `PaneOriginResolver.resolve`를 **자기 키와 자기 후보 목록으로** 호출한다. | 뷰어 쪽 규칙(키 매칭, 소켓 검사, 이름 대조)이 같은 이유로 호스트 쪽에도 필요하다. 규칙을 두 벌로 만들지 않는다. |

루프는 생기지 않는다. 요청에 실리는 출처는 언제나 진짜 PTY를 가리키고(§4), 호스트가 새로 만드는 relay pane도 원래 주인에 직접 붙는다. 꼬리표가 꼬리표를 가리키는 일은 #1367과 같은 이유로 없다.

## 3. 현재 상태 (As-Is)

- **[확인]** 팔레트의 "여기에 가져오기"는 대상이 미러이면 동작을 내지 않는다. `CommandPaletteSwitcherModel.bringHereAction`의 첫 `guard`가 `!destinationIsMirror`다 (`Sources/CommandPaletteSwitcherModel.swift:439`). 원본이 relay 뷰어이면 `.openHereToo`(추가)를 고른다 (`:446`).
- **[확인]** 실제 동작 `Workspace.bringPanelHere`와 드래그 경로 `handleExternalTabDrop`은 둘 다 `!mirrorForwardsLocalActions`로 미러 대상을 거부한다 (`Sources/Workspace.swift:3475`, `:3503`).
- **[확인]** 로컬 workspace로 relay pane을 드래그하면 원래 칸을 두고 새 뷰어를 붙인다. `handleExternalTabDrop`이 `sourcePanel.peerPaneSession`의 lease와 `originSurface`로 `PeerPaneSession.attach`를 호출한다 (`Sources/Workspace.swift:3530`). 이 설계의 "추가" 의미는 이 선례와 같다.
- **[확인]** 미러에서 하는 레이아웃 조작은 `WorkspaceControl`로 호스트에 간다. 종류는 split, close, focus, divider, new tab, activate tab 여섯 가지이고 응답이 없다 (`proto/peer/v1/peer.proto:723`). 호스트는 `GhosttyPaneSurfaceProvider.applyWorkspaceControl`에서 처리한다 (`Sources/GhosttyPaneSurfaceProvider.swift:3158`).
- **[확인]** 응답이 있는 workspace 요청의 선례는 `CreateWorkspaceRequest`/`CreateWorkspaceResponse`(`accepted`, `reason`)다 (`proto/peer/v1/peer.proto:675`). envelope `oneof payload`에서 쓰는 번호는 74(`PortsControlPairResponse`)까지이고, `Error`가 99를 쓴다. envelope에 `reserved` 번호는 없다.
- **[확인]** 뷰어는 호스트가 광고한 capability를 `connection.hostCapabilities`로 읽는다 (예: `Sources/PeerMenu.swift:1776`의 `workspaceLifecycleV1` 검사). 호스트 쪽 광고를 조건으로 동작을 켜는 선례가 있다.
- **[확인]** Rust daemon도 workspace 레이아웃과 `WorkspaceControl`을 처리하는 호스트다 (`daemon/term-meshd/src/peer/connection.rs:1321`). 모르는 payload는 `unhandled Ready-state payload`로 debug 로그만 남기고 무시한다 (`:1832`).
- **[확인]** 미러의 session-owner 칸은 `PeerPaneSession.attachRosterLeaf`가 daemon 소켓 spec(`spec.sessionOwner(sockPath:)`)과 daemon surface id로 붙인다 (`Sources/PeerPaneSession.swift:1575`). 이 spec과 surface가 세션의 `originSpec`, `originSurface`가 되므로, 그 칸의 `paneOriginFacts()`는 앱 surface가 아니라 실제 PTY를 가진 daemon을 가리킨다.
- **[확인]** relay pane은 출처를 `TerminalPanel.paneOriginFacts()`로 내놓는다 (`Sources/Panels/TerminalPanel.swift:102`). 값은 handshake의 기계 키, 원래 주인 surface id, SSH spec의 원격 소켓이다. direct spec으로 붙은 pane은 소켓이 nil이다 (`PaneOriginFacts`, `Sources/GhosttyPaneSurfaceProvider.swift:5706`).
- **[확인]** 뷰어의 출처 해석은 순수 함수 `PaneOriginResolver.resolve(_:thisMachineKey:candidates:)`다 (`Sources/PaneOriginResolver.swift:37`). 결과는 `.attach(hostID, spec, surfaceID)`, `.thisMac`, `.blocked(reason)` 셋이다. 후보는 `RemoteHostStore.shared.paneOriginCandidates`이고, 호스트별 기계 키는 defaults `peerHostMachineKeys`에 남는다.
- **[확인]** 호스트가 relay pane을 workspace에 끼우는 기존 흐름은 `PeerMenu.openRemotePaneFlow(spec:workspaceID:surfaceID:besidePanel:)`다 (`Sources/PeerMenu.swift:1345`). 실패하면 알림 창을 띄우는데, 원격 요청에서는 알림 창이 맞지 않는다 (§6.3).

## 4. 원본 칸에서 출처 만들기

뷰어는 원본 칸을 `Termmesh_Peer_V1_PaneOrigin` 하나로 바꿔 요청에 싣는다. 형식은 #1367의 꼬리표와 같다.

| 원본 칸 | 출처를 만드는 방법 | 비고 |
|------|------|------|
| 다른 호스트 미러의 칸 (그 호스트 자신의 pane) | `paneOriginFacts()` → `PaneOriginFacts.wire`. 미러 칸도 `peerPaneSession`을 가진 relay pane이다. | 주된 사용 예. session-owner 칸은 daemon 소켓과 daemon surface id가 들어간다 (§3). |
| 뷰어 로컬 workspace의 relay pane | 같음. | |
| 미러의 출처 칸 (#1367, 붙은 상태) | 같음. | |
| 미러의 출처 칸 (막힘 상태) | 칸이 가진 꼬리표(`originCells[..].cell.origin`)를 그대로 쓴다. | 뷰어가 못 붙는 원래 주인에 호스트는 붙을 수 있다. |
| 이 Mac의 pane (앱 PTY 또는 이 Mac daemon의 pane) | 이번 범위 밖 (§12). | 이 Mac daemon의 pane은 `peerPaneSession`이 있어 팔레트가 relay 뷰어로 본다 (`ContentView.commandPaletteBringHereSource`의 `isRelayViewer`). `PaneOriginFacts.ownerIsThisMac`이 참이면 동작을 내지 않는다. |
| 에이전트 칸 (`AgentPanel`) | 이번 범위 밖. | 터미널 relay만 다룬다. |

- `PaneOriginFacts.wire`의 `exportEnabled`에는 늘 `true`를 넘긴다. 이 Mac의 공개 설정("Share where relayed panes run")은 다른 뷰어에게 꼬리표를 내보낼지를 정하는 값이다. 사용자가 직접 고른 추가 동작을 막는 데 쓰지 않는다.
- 출처를 만들 수 없는 칸(direct spec, 기계 키 없음)과 이 Mac의 pane에는 팔레트 동작을 내지 않고, 드래그는 놓을 수 없게 한다. 누른 뒤에 실패하는 대신 처음부터 제외한다.

## 5. 프로토콜

capability `pane.origin.add.v1`을 새로 둔다. 호스트가 광고하고, 뷰어는 미러 연결의 `hostCapabilities`에 이 값이 있을 때만 요청을 보낸다. 광고하지 않은 호스트의 미러에서는 지금처럼 동작이 나타나지 않는다.

- 앱 호스트만 광고한다. Rust daemon 호스트는 relay pane을 가질 수 없으므로 광고하지 않는다. 뷰어가 실수로 보내더라도 daemon은 모르는 payload를 무시하므로(§3) 동작이 바뀌지 않는다. 다만 응답이 오지 않으므로 뷰어는 광고 검사를 반드시 먼저 한다.
- **[확인]** 미러 연결도 handshake 결과에서 호스트 capability를 읽는다. `startSubscription`이 `info.hasHostCapability(PeerCapability.workspaceDurableV1)`를 `supportsDurableWorkspace`에 담는다 (`Sources/PeerWorkspaceMirror.swift:276`). 같은 자리에 `supportsAddOriginPane`을 둔다. 재연결 handshake(`:1356`)에서도 다시 읽어서, 호스트가 구버전으로 바뀐 경우를 반영한다.

```proto
message AddOriginPaneRequest {
  // Host-side workspace that receives the pane.
  bytes workspace_id = 1;
  // Layout surface id of the pane to split beside. Empty = the workspace's
  // focused pane on the host, or the seed of an empty workspace.
  bytes beside_surface_id = 2;
  // "horizontal" (side-by-side) or "vertical" (stacked), as SplitPaneRequest.
  string orientation = 3;
  // Where the terminal runs, in the same form a host tags a relay leaf with.
  PaneOrigin origin = 4;
  // Viewer-chosen id that stays the same when the viewer resends after a
  // timeout or a reconnect. The host dedupes on it; the response itself is
  // matched by envelope seq, as CreateWorkspaceResponse is.
  bytes request_id = 5;
  // Put the new pane before (left of or above) `beside_surface_id` instead of
  // after it, as a drop on that edge asks.
  bool insert_first = 6;
}

message AddOriginPaneResponse {
  enum Result {
    RESULT_UNSPECIFIED = 0;
    RESULT_ADDED = 1;
    RESULT_DISABLED = 2;           // host setting is off
    RESULT_OWNER_IS_HOST = 3;      // origin machine key is the host's own
    RESULT_NO_MATCHING_HOST = 4;
    RESULT_UNVERIFIED_HOST = 5;
    RESULT_OWNER_SOCKET_UNKNOWN = 6;
    RESULT_MACHINE_MISMATCH = 7;
    RESULT_OWNER_IDENTITY_UNKNOWN = 8;
    RESULT_UNREACHABLE = 9;
    RESULT_AUTH_REJECTED = 10;
    RESULT_SURFACE_GONE = 11;
    RESULT_TARGET_GONE = 12;       // workspace or beside pane no longer exists
    RESULT_TARGET_IS_MIRROR = 13;  // the host's workspace is itself a mirror
  }
  bytes request_id = 1;
  Result result = 2;
  // Host-side surface id of the new relay pane. Empty unless RESULT_ADDED.
  bytes surface_id = 3;
  // One line of the underlying error for RESULT_UNREACHABLE and
  // RESULT_AUTH_REJECTED. Display only; sanitized by the receiver.
  string cause = 4;
}
```

- envelope `oneof payload`에 75, 76번으로 넣는다 (§3).
- 응답 매칭은 `CreateWorkspaceResponse`처럼 envelope `seq`로 한다. 호스트는 `sendEnvelopeWithCorrelation(env.seq)`로 답한다 (`swift/PeerProto/Sources/PeerProto/PeerServer.swift:3367`). `seq`는 연결마다 새로 시작하므로, 재연결을 넘어 같은 요청임을 알리는 데는 `request_id`를 쓴다.
- 호스트는 처리 중이거나 최근에 끝낸 `request_id`를 기억하고, 같은 `request_id`가 다시 오면 새로 붙지 않고 같은 결과를 돌려준다. 뷰어가 시간 초과나 재연결 뒤 다시 보내도 칸이 두 개 생기지 않게 하기 위해서다. 뷰어 쪽에서 시간 초과는 실패가 아니라 "결과를 모름"으로 다룬다. 다음 레이아웃 push에 칸이 나타날 수 있다.
- 결과는 문자열이 아니라 enum이다. #1367 백로그에 "거부 사유를 영어 문구로 판정한다"가 남아 있으므로 새 메시지는 처음부터 코드로 보낸다. 4~11번은 `PaneOriginBlockReason`과 일대일로 대응한다. 단, `PaneOriginBlockReason.exportDisabled`에는 대응하는 코드가 없다. 뷰어는 쓸 수 있는 출처만 보내므로(§4) 호스트가 이 값을 받는 경우는 출처를 모르는 경우와 같고, `RESULT_OWNER_IDENTITY_UNKNOWN`으로 답한다 (`AddOriginPaneResult.init(_:)`).
- `cause`는 다른 기계가 보낸 문자열이다. #1367과 같이 제어 문자를 지우고 한 줄로 줄여서 표시한다.

## 6. 호스트

### 6.1 처리 순서

1. 설정이 꺼져 있으면 `RESULT_DISABLED` (§8).
2. `workspace_id`의 workspace가 없거나 미러 workspace(`isPeerMirror`)이면 각각 `RESULT_TARGET_GONE`, `RESULT_TARGET_IS_MIRROR`. 호스트의 미러 workspace에 넣으면 그 칸이 다시 미러 너머로 전달돼야 하는데, 이번 범위가 아니다.
3. `PaneOriginResolver.resolve(origin, thisMachineKey: 호스트 키, candidates: 호스트의 paneOriginCandidates)`.
   - `.thisMac` → `RESULT_OWNER_IS_HOST`. 같은 터미널을 호스트 안에서 두 번 그리지 않는다.
   - `.blocked(reason)` → 대응하는 결과 코드.
   - `.attach(hostID, spec, surfaceID)` → 4로.
4. `PeerPaneHostRegistry.acquire(spec)` → `PeerPaneSession.attach`로 relay pane을 만들고 `beside_surface_id` 옆에 `orientation`으로 분할해 넣는다. 원래 주인의 surface 목록에 `surfaceID`가 없으면 `RESULT_SURFACE_GONE`.
5. 연결 직후 받은 `hostMachineKey`가 출처의 기계 키와 다르면 끊고 `RESULT_MACHINE_MISMATCH` (#1367 §7.1의 3과 같다).
6. 성공하면 `RESULT_ADDED`와 새 칸의 surface id로 응답한다. 레이아웃 push는 기존 경로로 나간다.

### 6.2 꼬리표로 이어지는 부분

새 relay pane은 일반 relay pane과 같은 `TerminalPanel`이라서 `paneOriginFacts()`가 출처를 기억한다. 다음 레이아웃 push에서 이 칸은 #1367 규칙대로 출처 꼬리표를 달고 나간다. 뷰어 쪽에 새 코드가 필요 없다. 뷰어 미러는 원래 주인에 직접 붙거나 막힘 칸을 그린다.

### 6.3 기존 흐름과 다른 점

`openRemotePaneFlow`는 사용자가 앞에 있다고 가정하고 실패 시 알림 창을 띄운다. 원격 요청에서 호스트 화면에 알림 창이 뜨면 안 된다 (호스트 앞에 아무도 없을 수 있고, 소켓 포커스 정책과도 맞지 않는다). 그래서 relay pane을 만들고 끼우는 부분을 결과 값을 돌려주는 함수로 빼고, 알림 창은 기존 메뉴 경로에만 남긴다.

- **[확인]** `openRemotePaneFlow`를 쪼개지 않고, 드래그 경로가 쓰는 조각을 재사용한다. 드래그 경로는 `PeerPaneSession.attach(lease:surface:title:spec:manualIO:)` → `placeExternalRemotePane(session:destination:)` 순서다 (`Sources/Workspace.swift:3537`, `:3809`). 자리는 `ExternalTabDropRequest.Destination.split(targetPane:orientation:insertFirst:)`로 주므로 `beside_surface_id`와 `orientation`을 그대로 옮길 수 있다. 실패 시 알림 창(`presentExternalRemotePaneDropFailure`)은 드래그 경로의 호출부에서만 띄우므로 호스트 경로는 부르지 않으면 된다.
- **[확인]** `placeExternalRemotePane`은 끝에서 새 칸으로 포커스를 옮긴다 (`focusPane`, `selectTab`, `focusPanel`). 원격 요청은 앱 안의 선택도 바꾸면 안 되므로(프로젝트 소켓 포커스 정책), 호스트 경로는 포커스를 옮기지 않는 변형 `placeRemotePaneKeepingFocus`를 쓰고, 기존 함수는 그 위에 포커스를 더하는 형태로 바꿨다.
- **[구현 중 확인]** 포커스 세 줄을 빼는 것만으로는 부족하다. `materializeExternalRemotePane` 안에서 Bonsplit의 `createTab`이 대상 칸의 선택 탭을 바꾸고, `splitPane(movingTab:)`이 새 칸에 포커스를 준다. 그래서 `materializeExternalRemotePane`에 `keepFocus`를 두고, 배치 전의 포커스 칸과 칸별 선택 탭을 되돌린다. 탭 선택은 `reselectTabQuietly`로 delegate 없이 되돌리고, 포커스 칸이 바뀐 경우에만 `focusPane`으로 원래 칸을 다시 지정한다.
- 원래 주인의 surface 정보(`SurfaceInfo`)는 lease에서 `PeerPaneSession.listSurfaces`로 얻는다. 목록에 `surfaceID`가 없으면 `RESULT_SURFACE_GONE`이다.
- 메인 스레드에서는 workspace 변경만 한다. SSH 연결과 attach는 비동기로 기다린다.
- `PeerServer`는 이 요청을 연결의 읽기 루프에서 기다리지 않고 별도 Task에서 처리한 뒤 envelope `seq`로 답한다. 읽기 루프에서 기다리면 SSH 연결이 끝날 때까지 같은 연결의 입력과 크기 변경이 멈춘다 (`PeerAddOriginPaneTests.testSlowAddDoesNotHoldUpTheConnection`). 한 연결에서 동시에 처리하는 요청은 4개까지다 (`PeerServerSession.addOriginPaneLimit`). 넘는 요청은 provider에 넘기지 않고 바로 `RESULT_UNREACHABLE`로 답한다. 인증된 피어가 서로 다른 `request_id`로 요청을 쏟아내도 SSH 연결 작업이 무한히 늘지 않게 하기 위해서다.
- 호스트는 끝난 응답을 `request_id`별로 최근 64개까지 기억한다 (`AddOriginPaneHost.finishedLimit`). 뷰어는 시간 초과나 재연결 뒤 자동으로 다시 보내지 않는다. 다만 응답을 받지 못한 요청은 호스트가 나중에 칸을 추가할 수 있으므로, 사용자가 같은 pane을 다시 추가하면 뷰어는 같은 `request_id`를 다시 쓴다 (`AddOriginPaneRequestIDs`). 응답을 받으면 그 ID를 버린다.
- **[미확인]** 선택되지 않은 호스트 workspace에 넣은 relay pane은 그 workspace가 화면에 올라오기 전까지 surface가 만들어지지 않는다. relay leaf는 surface 없이도 레이아웃에 실리므로(`layoutGridSize`) 뷰어 미러에는 나타나야 한다. 호스트 화면에서 그 workspace를 열었을 때 relay pane이 정상으로 그려지는지는 E2E로 확인한다.
- **[구현 중 확인]** 호스트가 자기 기계 키를 모르면(`MeshHostMachineKeyCache`가 nil) resolver에 빈 키를 넘기므로 `.thisMac`을 판정할 수 없다. 이때 호스트 자신을 가리키는 출처는 호스트 후보에 자기 자신이 등록된 경우에만 attach까지 간다.

### 6.4 시간 제한

SSH 연결과 attach는 몇 초 걸릴 수 있다. 호스트는 연결 단계 오류를 `RESULT_UNREACHABLE`과 `cause`로 돌려준다. 뷰어는 응답을 기다리는 동안 진행 표시를 보여 준다.

**[확인]** 호스트 쪽 기존 상한은 다음과 같다.

| 단계 | 상한 | 위치 |
|------|------|------|
| ssh 접속 | 10초 (`ConnectTimeout`) | `PeerSSHTunnel.sshConnectTimeoutSeconds` |
| 터널 소켓이 생길 때까지 | 15초 | `PeerSSHTunnel.forwardSocketDeadlineSeconds` |
| `acquire` 대기자 한 명 | 20초 | `PeerPaneHostRegistry.replacementJoinDeadlineSeconds`. 대기자를 받을 때마다 `armWaiterDeadline`이 걸린다 (`PeerHostMachine.admit`). |

그 뒤의 `listSurfaces`와 `attach`는 이미 열린 터널 위의 요청이라 짧다. 뷰어의 대기 상한은 30초로 둔다. 30초가 지나면 §5의 규칙대로 "결과를 모름"으로 표시하고, 다음 레이아웃 push를 기다린다.

## 7. 뷰어

### 7.1 진입점

| 진입점 | 변경 |
|------|------|
| 팔레트 "여기에도 열기" | `bringHereAction`이 대상이 미러이고, 그 호스트가 `pane.origin.add.v1`을 광고했고, 원본에서 출처를 만들 수 있으면(`hasAddableOrigin`) `.openHereToo`를 돌려준다. 조건을 "relay 뷰어"가 아니라 "출처를 만들 수 있음"으로 둔 이유는 §4의 막힘 상태 출처 칸이 relay 세션 없이 꼬리표만 가진 칸이기 때문이다. 그 밖의 칸은 계속 막는다. |
| 드래그 | 미러로 드래그해 놓으면 같은 요청을 보낸다. 로컬 workspace에서도 relay pane 드래그는 이미 추가이므로 의미가 같다. 놓는 자리(대상 칸과 방향)를 `beside_surface_id`, `orientation`으로 보낸다. **[구현 중 확인]** 왼쪽이나 위쪽 가장자리에 놓으면 새 칸이 대상 칸 앞에 와야 하는데, `orientation`만으로는 그 정보가 없어 `insert_first`(6번)를 추가했다. 칸 가운데나 탭 줄에 놓는 경우(`.insert`)에는 호스트가 탭이 아니라 분할만 받으므로 대상 칸 오른쪽에 나란히 연다 (`Workspace.mirrorAddPlacement`). |

`bringPanelHere`와 `handleExternalTabDrop`의 `!mirrorForwardsLocalActions` 가드는 지우지 않는다. 미러 대상일 때만 relay 원본을 요청으로 바꾸는 분기(`Workspace.requestAddToMirror`)를 가드 앞에 둔다. 그 밖의 칸은 지금처럼 거부한다. **[미확인]** 출처를 만들 수 없는 칸을 미러에 끌고 가도 Bonsplit의 드롭 표시는 나타나고, 놓으면 아무 일도 일어나지 않는다. 드롭 표시 단계에서 거부하려면 Bonsplit에 수락 여부를 묻는 hook이 필요해 이번에는 넣지 않았다.

### 7.2 결과 표시

- 원래 칸은 어떤 결과에서도 건드리지 않는다.
- `RESULT_ADDED`: 별도 표시가 없다. 레이아웃 push로 칸이 나타난다.
- 진행 중: 요청을 보낸 시점에 미러에서 포커스가 있던 칸 위에 "mac-studio에 이 pane을 추가해 달라고 요청하는 중…"을 띄운다. 그 칸이 출처 칸이면 출처 칸 배너를 덮지 않도록 띄우지 않는다. 안내는 출처 칸 배너와 같은 `showPaneOriginBanner`를 쓴다.
- 그 밖의 결과: 미러 workspace에 한 줄 안내를 띄운다. 문구는 #1367 막힘 칸 문구를 "mac-studio가" 주어로 바꿔 쓴다. 예: "mac-studio에 mac-sub가 등록되어 있지 않아 추가할 수 없어요". 호스트의 호스트 목록은 뷰어가 고칠 수 없으므로 [호스트 추가…] 같은 버튼은 두지 않는다.
- 같은 출처로 진행 중인 요청이 있으면 새 요청을 보내지 않는다.

## 8. 권한과 노출

- 이 요청은 뷰어가 **호스트의 SSH 계정으로** 바깥 연결을 일으키게 한다. 미러를 조작할 수 있는 클라이언트는 이미 호스트 셸에 입력할 수 있으므로 할 수 있는 일의 범위는 넓어지지 않는다.
- **[확인]** 호스트가 강제하는 클라이언트 등급은 없다. 인증을 마친(`.ready`) 세션은 누구나 `WorkspaceControl`을 보낼 수 있고 (`PeerServer.swift:3360`), attach 모드도 클라이언트가 고른다. 클라이언트가 `coWrite`나 `takeOver`를 요청하면 호스트는 `coWrite`를 준다 (Swift `PeerServer.swift:4054`, daemon `connection.rs:1456`). 읽기 전용은 클라이언트가 스스로 고르는 모드일 뿐, 호스트가 제한하는 권한이 아니다. 따라서 이 요청에 따로 등급 검사를 두지 않는다. 나중에 등급이 생기면 그 등급의 `WorkspaceControl` 규칙을 따른다.
- 호스트가 붙을 수 있는 곳은 호스트가 직접 등록하고 기계 키를 확인한 호스트, 그리고 그 호스트가 직접 알려 준 소켓뿐이다 (`PaneOriginResolver`의 소켓 검사). 뷰어가 보낸 글자만으로 호스트의 SSH 계정이 임의의 소켓에 접속하지 않는다.
- 호스트 설정 `peerFederationAcceptAddedPanes`(설정 > peer, "다른 Mac이 이 Mac의 workspace에 원격 pane을 추가하도록 허용")를 둔다. 기본값은 §12의 열린 질문이다.
- 뷰어는 원래 주인의 기계 키, surface id, 소켓 경로를 호스트에 알린다. 이 값은 뷰어가 이미 가진 relay 연결의 정보이고 인증된 호스트에게만 간다.

## 9. 불변식과 테스트

| 불변식 | 테스트 |
|------|------|
| 원래 칸은 결과와 상관없이 남는다 | 단위: 모든 결과 코드에서 원본 panel이 workspace에 있다. |
| 호스트는 바이트를 중계하지 않는다 | 기존 `servesBytes` 테스트가 그대로 지킨다. 새 relay pane도 attach 대상이 아니다. |
| 호스트는 자기 키 출처를 붙지 않는다 | 단위: `.thisMac`이면 attach 호출 0회, `RESULT_OWNER_IS_HOST`. |
| 호스트는 직접 듣지 않은 소켓에 붙지 않는다 | 단위: resolver 재사용. 호스트 후보의 `ownSockets`에 없는 소켓 → `RESULT_OWNER_SOCKET_UNKNOWN`. |
| 원격 요청은 알림 창과 포커스 변경을 만들지 않는다 | 단위: 실패 경로가 결과 값만 돌려준다. E2E: 요청 전후 호스트의 선택 workspace와 key window가 같다. |
| capability 없는 호스트에는 요청을 보내지 않는다 | 단위: `bringHereAction`이 nil. |

새 가드는 일부러 깨뜨려서 테스트가 실제로 실패하는지 확인한다.

E2E (`tests_v2/`, `scripts/e2e-remote.sh`):

**[구현 중 확인]** 구현한 E2E는 `tests_v2/test_peer_mirror_add_origin_pane.py`이다. 아래 1~4의 3대 구성이 아니라 #1367의 `test_peer_mirror_origin_pane.py`와 같은 구성(앱 하나와 원격 GUI fixture)을 쓴다. 앱이 자기 workspace B를 자기 peer 서버로 미러하므로 호스트와 뷰어를 겸하고, fixture가 원래 주인이다. 기존 E2E 실행기(`e2e-remote.sh`)가 이 구성을 지원하고, 뷰어 미러 칸이 원래 주인에 직접 붙는 경로와 호스트가 자기 SSH 경로로 붙는 경로를 모두 지난다. 이 구성의 차이는 다음과 같다.

- 3번(`RESULT_OWNER_IS_HOST`)은 뷰어와 호스트가 다른 Mac이어야 생긴다. 이 구성에서는 뷰어가 "이 Mac의 pane"으로 보고 요청을 보내지 않는 것을 확인하고, 호스트 쪽 응답은 단위 테스트가 맡는다.
- 2번은 호스트의 프로필을 지우는 대신, DEBUG 소켓 명령 `debug.peer.add_origin_pane_settings`의 `hide_host`로 요청 처리기에서만 그 호스트를 숨긴다. 같은 명령의 `accept`로 Settings 토글을 끄고 `RESULT_DISABLED`도 확인한다.
- 원래 주인 쪽 칸은 fixture의 GUI pane(`gui-peer.sock`) 하나만 시험한다. daemon pane 경우는 3대 구성에서 따로 확인해야 한다.
- 결과 코드는 `debug.peer.mirror_status`의 `add_origin_pane`(`accepts`, `in_flight`, `answers`, `last`, `last_cause`)으로 읽는다.

1. 3대 구성: 뷰어가 원래 주인 workspace와 호스트 workspace를 미러로 열고, 원래 주인 미러의 칸을 호스트 미러에 추가한다. 원래 주인 쪽 칸은 session-owner 칸(daemon pane)과 앱 pane을 각각 시험한다. 호스트 화면(소켓 상태와 스크린샷)에 새 칸이 있고, 뷰어 미러의 같은 자리가 원래 주인에 직접 붙은 출처 칸이다. 호스트 칸, 뷰어 미러 칸, 뷰어 원래 칸 세 곳에서 같은 출력이 보인다.
2. 호스트에서 원래 주인 프로필을 지운 뒤 추가하면 `RESULT_NO_MATCHING_HOST`이고, 호스트 레이아웃은 바뀌지 않는다.
3. 원본이 호스트 자신의 pane인 출처로 요청하면 `RESULT_OWNER_IS_HOST`이다.
4. 뷰어 미러에서 추가된 칸을 닫으면 호스트의 relay pane만 닫히고, 원래 주인의 PTY와 뷰어의 원래 칸은 남는다.
   - **[확인, 코드 기준]** 호스트는 `ClosePaneRequest`를 `performClose` → `workspace.closePanel(force: true)`로 처리한다 (`GhosttyPaneSurfaceProvider.swift:3381`). relay pane의 `TerminalPanel.close()`는 `peerPaneSession.teardown()`으로 연결만 끊는다 (`Sources/Panels/TerminalPanel.swift:243`). 원래 주인 surface를 종료하는 `requestRemoteClose`는 `Workspace.terminateRemotePane` 한 곳에서만 부르고, 그 함수는 검색 화면의 종료 버튼(`WorkspaceRetrievalViews.swift:117`)에서만 쓰인다. 실제 실행 결과는 이 E2E로 확인한다.

## 10. 배포 조건

| 구버전인 쪽 | 결과 |
|------|------|
| 뷰어 | 요청을 보내지 않는다. 지금과 같다. |
| 호스트 | `pane.origin.add.v1`을 광고하지 않으므로 뷰어에 동작이 나타나지 않는다. |
| 원래 주인 | 원래 주인이 기계 키를 보내지 않으므로 뷰어가 출처를 만들 수 없다. 동작이 나타나지 않는다 (§4). 키는 #1367이 들어간 빌드부터 보낸다. |

뷰어 미러가 출처 칸을 붙이려면 #1367의 배포 조건(세 기계 모두 #1367 이후 빌드)도 함께 필요하다.

## 11. 구현 순서

1. proto: `AddOriginPaneRequest`/`Response`, envelope 75·76, capability `pane.origin.add.v1`. Swift(PeerProto)와 Rust daemon 양쪽 코드 생성. daemon은 메시지를 처리하지 않지만 같은 proto로 빌드되므로 함께 생성한다.
   - **[구현 중 확인]** Rust 바인딩은 `daemon/peer-proto/build.rs`가 빌드할 때 만들므로 커밋할 생성 파일이 없다. capability 상수도 Rust `capability` 모듈에 넣지 않았다. daemon은 이 capability를 광고하지도 읽지도 않으며, 앞선 `pane.origin.v1`도 같은 이유로 Rust 쪽 상수가 없다.
2. 호스트: 결과를 돌려주는 relay pane 추가 함수 분리(§6.3), 요청 처리(§6.1), 설정 키. 단위 테스트(§9 표의 호스트 행).
3. 뷰어: 원본 칸 → 출처 변환(§4), `bringHereAction` 분기, 요청과 응답 대기, 결과 안내(§7.2).
4. 드래그 진입점.
5. Settings UI 토글.
6. E2E(§9), `docs/peer-federation-protocol.md`에 16항 추가.

1~3을 한 PR로, 4~6을 다음 PR로 나누는 것을 권한다. 1~3만으로 팔레트에서 기능 전체를 확인할 수 있다.

## 12. 열린 질문

- ~~설정 `peerFederationAcceptAddedPanes`의 기본값.~~ 켜짐으로 구현했다 (`PeerFederationSettings.acceptsAddedPanes`). §8의 근거(미러 조작자는 이미 셸 입력 권한이 있고, 호스트는 자기가 등록하고 키를 확인한 호스트의 자기가 들은 소켓에만 붙는다)를 따랐다. Settings > peer의 "Let other Macs add remote panes here" 토글로 끈다. 토글은 다음 요청부터 적용되고, capability 광고는 바꾸지 않는다(꺼져 있으면 `RESULT_DISABLED`).
- 뷰어 자신의 pane(§4)을 호스트 workspace에 넣는 기능. 같은 요청 형식으로 가능하지만, 호스트가 뷰어에 들어오는 SSH 경로를 가져야 하고 뷰어 앱이 소유한 PTY의 소켓을 알려야 한다.
- `RESULT_OWNER_IS_HOST`를 거부 대신 "호스트 안에서 그 pane을 이 workspace로 옮기기"로 바꿀지. 호스트 pane은 PTY 소유 칸이라 이번에는 추가가 아니라 이동이 맞고, 의미가 달라서 따로 정한다.
- 두 뷰어와 호스트가 같은 PTY를 볼 때 크기 권한. #1367에서도 열린 항목이고, 이 기능을 쓰면 세 곳이 동시에 보는 상황이 흔해진다.
