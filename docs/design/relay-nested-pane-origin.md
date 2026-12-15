# 상세설계 — relay 안의 원격 pane을 출처로 직접 연결하기

작성일: 2026-12-15
상태: 구현됨 (1~7단계, 브랜치 `feat/relay-pane-origin`). 아래 본문의 [확인]/[미확인] 표기는 설계 당시 기준이다.
관련 코드: `Sources/GhosttyPaneSurfaceProvider.swift`, `Sources/Panels/TerminalPanel.swift`, `Sources/PeerPaneSession.swift`, `Sources/PeerWorkspaceMirror+Reconcile.swift`, `Sources/PeerServerHost.swift`, `swift/PeerProto/Sources/PeerProto/PeerServer.swift`, `swift/PeerProto/Sources/PeerProto/PeerSession.swift`, `daemon/term-meshd/src/peer/connection.rs`, `daemon/term-meshd/src/peer/mesh_host_proof.rs`, `proto/peer/v1/peer.proto`

표기: **[확인]** 은 코드로 확인한 사실, **[미확인]** 은 구현 전에 확인할 항목이다.

---

## 1. 문제

MacBook에서 mac-studio의 relay를 열면 mac-studio의 workspace `Astar`에 있는 mac-sub·mac-sub2 pane이 보이지 않는다. mac-studio 화면에서는 같은 workspace에 세 pane이 모두 있다.

mac-studio 입장에서 mac-sub pane은 자기 PTY가 아니라 다른 기계의 터미널을 빌려 그리는 relay pane이다. 호스트는 relay pane을 레이아웃에서 뺀다.

## 2. 결정

| 옵션 | 내용 | 판단 |
|------|------|------|
| 1. 출처 꼬리표 (선택) | 호스트는 relay pane 자리에 "원래 주인 = 기계 X의 surface Y"라는 꼬리표만 싣는다. 뷰어는 그 칸만 X에 직접 붙는다. | 채택 |
| 2. 중계 | 호스트가 relay pane의 바이트를 다시 내보낸다. | 금지 |

중계를 금지하는 이유:

- 루프 차단 장치(거쳐 온 기계 목록, 단계 상한)가 재연결·백프레셔·중간 기계 종료마다 계속 깨질 수 있다. relay 회귀가 반복된 영역이다.
- 중간 기계의 접속 권한을 제3의 기계에 빌려주는 권한 위임 문제가 생긴다.
- 기존 불변식 "Peer-backed panes are not re-exported"(`docs/peer-federation-protocol.md`)을 깨야 한다.

옵션 1에서는 루프가 구조적으로 생기지 않는다. 꼬리표는 relay pane의 원래 주인만 가리키고, 원래 주인 쪽 pane은 기존 불변식 때문에 반드시 진짜 PTY다. 따라서 꼬리표를 따라가면 한 번에 끝나고, 꼬리표가 또 꼬리표를 가리키는 일이 없다.

뷰어가 원래 주인에 접속할 권한이 없으면 그 칸은 **막혔다는 사실과 이유를 보여준다**. 다른 경로로 넘어가지 않는다 (§7).

## 3. 현재 상태 (As-Is)

- **[확인]** relay pane 판정은 `TerminalPanel.isRemoteOrigin`이다. `peerPaneSession` 또는 `remotePaneID`가 있으면 참이다 (`Sources/Panels/TerminalPanel.swift:54-71`).
- **[확인]** 레이아웃 직렬화 `translateBonsplitNode`가 active tab(`:3733`)과 tab strip(`:3762`)에서 `!isRemoteOrigin`인 pane만 남긴다 (`Sources/GhosttyPaneSurfaceProvider.swift`). 예외는 이 Mac 자신의 daemon이 소유한 pane으로, `session_owner_surface_id`로 내보낸다 (`:3700`).
- **[확인]** relay pane이 기억하는 원래 주인은 `PeerPaneSession.originSpec`/`originSurface`이고, 키는 `PeerPaneHostKey`(`.direct(sockPath)` 또는 `.ssh(target, remoteSockPath, port)`)다 (`Sources/PeerPaneSession.swift:69`, `:818`). SSH 대상 이름과 로컬 소켓은 **mac-studio 기준 주소**라서 MacBook에서는 같은 기계를 가리킨다는 보장이 없다.
- **[확인]** `broadcastWorkspaceLayoutChanged`는 미리 만든 레이아웃 하나를 받아 세션마다 `session.pushWorkspaceLayoutChanged`로 보낸다 (`PeerServer.swift:1401`). 세션은 클라이언트 capability를 안다 (`hasClientCapability`, `:2638`). 지금은 클라이언트별 레이아웃이 없지만, 세션 단위에서 걸러내는 단계를 넣으면 가능하다.
- **[확인]** 모든 leaf가 relay pane인 workspace는 레이아웃이 nil이 되어 목록에서 빠진다 (`collectWorkspaces`, `GhosttyPaneSurfaceProvider.swift:3671`). mac-studio가 mac-sub를 미러링하는 workspace(`Workspace.isPeerMirror`)가 지금 relay에 안 보이는 이유도 이것이다.
- **[확인]** 뷰어 미러는 칸을 **레이아웃의 surface id**(호스트 쪽 id)로 관리한다 (`panelBySurfaceID`, `PeerWorkspaceMirror+Reconcile.swift:298`). session-owner leaf는 attach하는 surface id가 레이아웃 id와 다른데도 이 방식으로 동작한다.
- **[확인]** 뷰어가 한 칸을 다른 연결로 붙이는 선례가 있다. `PeerPaneSession.attachRosterLeaf`는 `session_owner_surface_id`가 있으면 `PeerPaneHostRegistry.acquire(ownerSpec)`로 다른 lease를 얻어 붙는다 (`PeerPaneSession.swift:1575`, 호출부 `PeerWorkspaceMirror+Reconcile.swift:230`).
- **[확인]** 뷰어 쪽 leaf attach 실패는 로그와 제한된 자동 재시도뿐이고, 사용자에게 보이는 상태가 없다 (`PeerWorkspaceMirror+Reconcile.swift:239`).

## 4. 기계 식별자

꼬리표의 핵심은 "mac-studio가 아는 mac-sub와 MacBook이 아는 mac-sub가 같은 기계인가"를 판정하는 식별자다.

### 4.1 후보 검토

| 후보 | 결과 |
|------|------|
| `Hello.peer_id` | **사용 불가.** 클라이언트는 고정 ID(`PeerIdentity`)를 보내지만, Swift 앱 호스트는 연결마다 랜덤 값을 보낸다 (`PeerServer.swift:3081` `randomPeerBytes(count: 16)`). proto 주석과 `docs/peer-federation-protocol.md`의 "stable 128-bit UUID of this install"은 호스트 쪽에서는 사실이 아니다. |
| `Hello.host_instance_id` | **사용 불가.** PTY 소유 프로세스가 재시작할 때마다 바뀐다 (proto 주석). |
| `AuthChallenge.mesh_host_public_key` | **채택 후보.** 기기 키체인(`com.term-mesh.mesh-host-identity`, `AfterFirstUnlockThisDeviceOnly`)의 ed25519 공개키 (`mesh_host_proof.rs:49`). Swift 앱 호스트(`PeerServer.swift:3096`)와 Rust daemon(`connection.rs:549`) 모두 보낸다. 기계는 구분하지만 **같은 기계의 여러 소켓(앱, daemon, 태그 빌드)은 구분하지 못한다.** 소켓은 §5의 `owner_socket`으로 구분한다. |

### 4.2 채택 후보의 제약

- **[확인, 설계 당시]** 클라이언트가 Hello에 `mesh.host-proof.v1`을 광고할 때만 보낸다. 이 브랜치가 `host.machine-key.v1`을 추가해서, 지금은 그 capability를 광고한 클라이언트에게도 보낸다(§4.3). 광고는 `meshHostSigner`가 있을 때만 붙는다 (`PeerSession.swift:2148`). 현재 signer를 넘기는 곳은 `PeerRelaySession.swift:3650` 한 곳이고, 미러 handshake 옵션(`PeerWorkspaceMirror.swift:234`)에는 없다.
- **[확인]** 키는 handshake에서 쓰고 버린다. `PeerSessionInfo`에 저장하는 필드가 없다.
- **[확인]** 키는 기기 키체인 항목이라서 같은 Mac의 태그·Debug 빌드와 공유된다. 기계 단위 식별자로는 원하는 성질이다.
- **[확인] 지문은 자기 주장이다.** handshake에서 서명하는 쪽은 클라이언트뿐이다 (`PeerSession.swift:558`). 호스트는 `mesh_host_public_key`의 개인키를 가졌다는 증명을 하지 않는다. 따라서 §7.1의 지문 재확인은 두 주장을 비교할 뿐이다. 실제 신뢰의 근거는 뷰어가 직접 등록한 SSH 프로필(그 기계에 SSH로 들어갈 수 있다는 사실)이다. 결과적으로 중간 호스트는 뷰어가 이미 신뢰하는 호스트 안의 **아무 surface로나** 뷰어를 유도할 수 있다. 뷰어는 그 호스트에 원래 접속 권한이 있으므로 새 권한이 생기지는 않는다. 다만 사용자가 의도하지 않은 터미널을 보게 될 수 있으므로, 출처 칸에는 항상 "mac-studio가 알려준 mac-sub pane" 출처 표시를 붙인다.
- **[미확인]** 키체인 항목은 앱이 아니라 daemon이 만든다. daemon이 없는 호스트(앱만 단독 실행)에서 `MeshHostProofDaemon.publicKey()`가 nil이면 식별자가 없다. 이 경우는 §7의 `ownerIdentityUnknown`으로 처리한다.

### 4.3 설계

- capability를 둘로 나눈다.
  - `host.machine-key.v1`: 키 전달만. 광고한 클라이언트에게 호스트는 signer 유무와 상관없이 `mesh_host_public_key`를 보낸다. 서명 방식(`mesh-host-ed25519-v1`)은 기존처럼 mesh capability가 있을 때만 제안한다. 중간 호스트(mac-studio)가 원래 주인(mac-sub)의 키를 받으려면 이것이 레이아웃 기능보다 먼저 배포돼야 한다.
  - `pane.origin.v1`: 레이아웃의 출처 칸을 해석할 수 있는 뷰어만 광고한다 (§6.3). 키 전달과 묶으면 뷰어 구현 전에 출처 칸이 구버전 뷰어 로직에 도착한다.
- 키 노출 범위는 지금과 같다. 이미 인증 전 challenge에 실리는 값이다.
- `PeerSessionInfo`에 `hostMachineKey: Data`를 추가하고 handshake에서 채운다. 32바이트가 아니면 빈 값(알 수 없는 기계)으로 둔다.
- 기계 식별자 = **공개키 원본 32바이트**. 공개 값이라 해시로 감출 이유가 없고, daemon 내부 지문(blake3)과 앱(CryptoKit SHA-256)의 해시 함수 차이를 피한다.
- 호스트는 키를 캐시한다. Swift 앱은 handshake마다 daemon RPC(최대 2초)를 기다리지 않도록 `MeshHostMachineKeyCache`에 첫 성공 값을 보관하고 서버 시작 때 미리 받는다. Rust daemon은 `OnceLock`에 보관한다. 실패는 보관하지 않는다. mesh 증명 경로는 캐시를 쓰지 않으므로 인증 동작은 바뀌지 않는다.

구현 상태 (2026-12-15): 위 항목 구현, 테스트 통과 (`PeerServerTests.testMachineKey*`, `MeshHostMachineKeyCacheTests`, `mesh_host_proof_wire::machine_key_reaches_a_client_that_cannot_sign_only_when_asked`). 프로필 지문 기록과 `TerminalPanel.paneOrigin`은 3·4단계에서 소비처와 함께 넣는다.
- 뷰어는 성공한 handshake마다 `PeerHostProfile`에 `machineKeyFingerprint`를 기록한다. 한 번도 연결한 적 없는 호스트는 매칭할 수 없다 (§7 `noMatchingHost`).

## 5. 프로토콜

`WorkspacePane`과 `PaneTab`에 출처를 추가한다.

```proto
message PaneOrigin {
  enum Unavailable {
    UNAVAILABLE_NONE = 0;
    UNAVAILABLE_OWNER_IDENTITY_UNKNOWN = 1;
    UNAVAILABLE_EXPORT_DISABLED = 2;
  }
  // The owner's 32-byte mesh host public key (its machine key). Empty when unavailable.
  bytes machine_key = 1;
  // Surface id on the owner socket below. Empty when unavailable.
  bytes surface_id = 2;
  // Absolute socket path on the owner's filesystem. Portable across viewers,
  // like Hello.session_host_socket; the SSH target and port are not.
  string owner_socket = 3;
  // Display name the intermediate host knows the owner by. For display only.
  string display_name_hint = 4;
  Unavailable unavailable = 5;
}
```

- `WorkspacePane.origin`(새 필드)과 `PaneTab.origin`(새 필드)에 싣는다.
- `owner_socket`이 필요한 이유: mac-studio의 relay pane은 mac-sub의 앱 소켓, session-owner daemon, 태그 빌드 소켓 중 어디에 붙어 있을 수도 있다. 지문은 기계만 가리키므로 같은 surface id라도 소켓이 다르면 다른 터미널이다. 원래 주인 쪽 경로(`PeerPaneHostKey.remoteSockPath`, direct 연결이면 `sockPath`)는 원래 주인 파일시스템의 절대 경로라서 뷰어가 그대로 쓸 수 있다. 뷰어 기준인 것은 SSH 대상과 포트뿐이다.
- 출처가 있는 칸의 `busy`, `cwd`, `project_root`, 에이전트 정보는 비운다. 모두 호스트 로컬 PTY에서 계산하는 값이기 때문이다.
- `surface_id`(기존 필드)에는 호스트 쪽 panel의 surface id를 그대로 둔다. 레이아웃 diff와 포커스 기준점으로만 쓰고 attach에는 쓰지 않는다.

## 6. 호스트

구현 (2026-12-15): `PeerRosterLeaves`(PeerProto)가 session-owner 칸과 출처 칸 제거를 같은 규칙으로 처리한다. `PeerServerSession.rosterWorkspaces`/`rosterLayout`이 ListWorkspaces 응답, 목록 push, 레이아웃 push 세 경로에서 capability별로 적용한다. 꼬리표 생성은 `PaneOriginFacts.wire`(순수 함수)다.

### 6.1 `isRemoteOrigin` 사용처 인벤토리

`GhosttyPaneSurfaceProvider.swift`의 사용처는 두 부류로 나뉜다. **레이아웃 직렬화만 바꾸고, 바이트나 제어가 오가는 경로는 모두 그대로 거부한다.**

| 위치 | 용도 | 변경 |
|------|------|------|
| `:3733`, `:3762` | 레이아웃 active tab / tab strip | **변경**: 출처를 알 수 있으면 `origin`을 채워 포함한다. 모르면 지금처럼 뺀다. |
| `findSurface` (`:3939`) | attach 대상 surface 조회 | **유지**: relay pane은 attach 대상이 아니다. 바이트 재노출 금지 불변식이 걸린 곳이다. 판정은 `servesBytes(isRemoteOrigin:)`로 빼서 테스트한다. |
| `:1423`, `:2164` | 포트 관찰·공유 대상 조회 | 유지 |
| `:2197`, `:2224` | 팀 리더·멤버 조회 | 유지 |
| `:3646`, `:3662`, `:3816`, `:3843`, `:3878`, `:3903` | surface 목록·포트·상태 계산 | 유지 |

**[미확인]** 표의 "유지" 항목은 줄 단위로 용도를 다시 읽어 확인한다. 이 문서에서는 레이아웃 두 곳만 바꾼다는 원칙만 정한다.

### 6.2 꼬리표 생성

- 출처는 **panel에 고정해 둔다**(`TerminalPanel.paneOrigin`). relay pane을 처음 bind할 때 handshake의 `hostMachineKey`, surface id, 원래 주인 소켓으로 만들고, 재연결 중에도 유지한다. `isRemoteOrigin`은 세션이 교체되는 동안 `remotePaneID`만으로도 참이므로, 살아 있는 세션에서 매번 계산하면 그 사이 레이아웃 push에서 칸이 빠진다. 칸이 빠지면 뷰어는 그 pane과 scrollback을 닫는다. 재연결이 다른 `hostMachineKey`를 가져오면 그때만 출처를 갱신한다.
- 키가 없으면(구버전 원래 주인, daemon 없는 호스트) **칸을 빼지 않는다.** `machine_key`를 비우고 `unavailable = UNAVAILABLE_OWNER_IDENTITY_UNKNOWN`, `display_name_hint`만 채워 보낸다. 뷰어는 막힘 칸으로 그린다. 출시 직후에는 원래 주인이 구버전인 경우가 흔하므로 이게 기본 경로다.
- `owner_socket`은 relay pane의 lease spec에서 원래 주인 쪽 경로를 쓴다.
- `display_name_hint`는 `PeerPaneHostKey.shortLabel`을 쓴다.
- **미러 workspace는 출처를 만들지 않는다.** `Workspace.isPeerMirror`인 workspace의 relay pane은 지금처럼 뺀다. 그렇지 않으면 mac-studio가 mac-sub를 미러링하는 workspace 전체가 mac-studio의 relay 목록에 새로 나타난다. 이번 범위는 사용자가 로컬 workspace에 붙인 원격 pane(`Astar` 같은 경우)만이다.

### 6.3 구버전 뷰어 보호

구버전 뷰어는 `origin`을 모르기 때문에 그 칸의 `surface_id`로 `AttachSurface`를 시도하고 거부당한다. 그러면 깨진 pane이 생긴다. 따라서 `pane.origin.v1`을 광고하지 않은 세션에는 **출처가 있는 칸을 레이아웃에서 뺀 버전**을 보낸다. `ListWorkspaces` 응답과 `WorkspaceLayoutChanged` push 둘 다 해당한다.

- 세션별 push 구조라서 가능하다 (§3).
- 제거 함수는 순수 함수(`layout`, `clientSupportsOrigin`) → `layout`으로 두고 단위 테스트한다. split의 한쪽이 비면 기존 규칙대로 접는다.
- **[미확인]** `PeerServerHost.scheduleLayoutBroadcast`가 같은 레이아웃으로 `broadcastWorkspaceListChanged`도 보낸다 (`PeerServerHost.swift:700`). 두 경로 모두 세션 단위에서 걸러지는지 확인한다.

### 6.4 노출 범위

꼬리표는 mac-sub가 직접 허락한 적 없는 MacBook에게 mac-sub의 지문, 표시 이름, surface id, pane 제목을 알려준다. 이 정보는 mac-studio 화면에 이미 보이는 것과 같고, mac-studio에 인증한 클라이언트에게만 간다. 그래도 호스트 설정 `peerFederationExportPaneOrigins`(기본 켜짐)로 끌 수 있게 한다. 끄면 칸은 남기고 지문·surface id·소켓을 비워 `unavailable = UNAVAILABLE_EXPORT_DISABLED`로 보낸다. 뷰어는 "mac-studio가 이 pane의 출처를 공개하지 않아요" 막힘 칸을 그린다. 이렇게 하면 설정을 꺼도 칸이 조용히 사라지지 않는다.

## 7. 뷰어

### 7.1 출처 해석

`PeerWorkspaceMirror` 재조정(reconcile)에서 출처가 있는 칸을 만나면:

0. `unavailable`이 `UNAVAILABLE_NONE`이 아니면 그 이유로 바로 막힘 칸을 그린다.
1. 지문이 **자기 자신**과 같으면(A → B → A) 원격으로 붙지 않는다. "이 Mac의 pane" 안내 칸("This pane runs on this Mac. Find it in this Mac's own workspaces.")으로 표시한다. 같은 터미널을 두 번 렌더링하지 않는다. 그 칸을 눌러 로컬 pane으로 이동하는 기능은 넣지 않았다. surface가 이 앱 workspace에 없고 daemon에만 있을 수도 있어서, 이동할 대상을 늘 찾을 수 있는 것이 아니기 때문이다.
2. 기계 키가 같은 등록 호스트를 찾는다. 이름이 아니라 키로만 매칭한다. 키는 `RemoteHostStore`가 호스트에 연결할 때마다 기록하고 defaults `peerHostMachineKeys`에 남긴다 (mesh 라우팅용 `meshHostKeyFingerprints`와는 별도 맵). 연결 수단(SSH 대상·포트·키 파일)은 그 호스트 것을 빌리고, 소켓은 꼬리표의 `owner_socket`을 쓴다. 단 그 소켓은 **원래 주인이 이 Mac에 직접 알려준 소켓**(프로필 소켓 또는 `Hello.session_host_socket`)과 같을 때만 쓴다. 중간 호스트가 적은 글자만으로 이 Mac의 SSH 계정이 어디에 접속할지 정하게 두지 않기 위해서다. 다르면 `ownerSocketUnknown`.
3. 찾으면 그 프로필의 연결 수단과 `owner_socket`으로 spec을 만들어 `PeerPaneHostRegistry.acquire` → `attach`. 구조는 `attachRosterLeaf`와 같다 (§3). 연결 직후 받은 `hostMachineKey`의 지문이 꼬리표와 다르면 즉시 끊고 `machineMismatch`로 처리한다 (§4.2의 한계 참고).
4. 실패하면 §7.2의 막힘 칸을 표시한다.

### 7.2 막힘 상태 (사용자 요구 사항)

권한이 없거나 닿지 않을 때 **칸을 숨기지 않는다**. 레이아웃 자리에 안내 칸을 그리고 이유를 enum으로 구분한다.

| 이유 (`OriginBlockReason`) | 조건 | 칸에 보이는 문구 (초안) | 동작 |
|------|------|------|------|
| `noMatchingHost` | 같은 지문의 프로필이 없고, 지문이 없는 프로필도 없음 | "mac-sub의 pane · 이 Mac에 등록되지 않은 호스트라 볼 수 없어요" | [호스트 추가] |
| `unverifiedHost` | 지문이 기록되지 않은 프로필이 있음 (업그레이드 뒤 아직 연결 안 함) | "mac-sub일 수 있는 호스트가 있지만 아직 확인 전이에요" | [연결해서 확인]: 연결해 지문을 기록한 뒤 다시 매칭 |
| `ownerSocketUnknown` | 같은 기계의 호스트는 있지만 꼬리표의 소켓을 그 호스트가 이 Mac에 알려준 적 없음 (다른 daemon·태그 빌드) | "mac-sub의 다른 소켓에 있는 pane이라 연결 경로를 몰라요" | [진단] |
| `unreachable` | 프로필은 있으나 연결 실패 (SSH, 네트워크, 소켓) | "mac-sub에 연결할 수 없어요 · <원인 한 줄>" | [다시 시도] [진단] |
| `authRejected` | 인증 거부 | "mac-sub가 이 Mac의 접속을 거부했어요" | [진단] |
| `machineMismatch` | 프로필 이름은 같지만 연결해 보니 다른 기계 | "등록된 mac-sub가 꼬리표의 기계와 달라요" | [진단] |
| `surfaceGone` | 원래 주인에서 그 surface가 사라짐 | "mac-sub에서 이 pane이 닫혔어요" | 다음 레이아웃 push에서 정리 |
| `ownerIdentityUnknown` | `unavailable = UNAVAILABLE_OWNER_IDENTITY_UNKNOWN` (원래 주인이 구버전이거나 daemon 없음) | "mac-sub를 식별할 수 없어 볼 수 없어요 · mac-sub를 최신 버전으로 업데이트하세요" | [진단] |
| `exportDisabled` | `unavailable = UNAVAILABLE_EXPORT_DISABLED` | "mac-studio가 이 pane의 출처를 공개하지 않아요" | 없음 |

- `display_name_hint`는 문구에만 쓴다.
- `unreachable`은 3초, 10초 뒤 두 번 자동 재시도하고, 그동안 막힘 문구를 보여준다. 나머지 이유는 자동 재시도하지 않는다. Return 또는 호스트 변화(키·소켓 기록)로 다시 해석한다.
- 연결 중에 친 키는 버린다. 쌓아두면 attach 순간 원래 주인 셸로 들어가고, 기다리다 친 Return이 그 프롬프트에 남은 명령을 실행한다.
- SSH 권한 거부는 ssh가 바로 끝나며(`BatchMode=no`이지만 askpass가 없음) `PeerSSHTunnelError.spawnFailed`의 stderr에 `Permission denied`가 남는다 (mac-sub-t에서 없는 사용자로 실측). 이 문구와 `Host key verification failed`를 `authRejected`로 분류한다.
- 원래 주인은 같은 surface에 연결별로 하나씩 attach를 허용한다 (Swift `PeerServer.handleAttach`, daemon `connection.rs`의 `attached`가 연결 단위). 그래서 mac-studio가 이미 붙어 있어도 뷰어가 두 번째로 붙을 수 있다.
- 원래 주인 접속은 뷰어가 이미 가진 프로필로만 한다. mac-studio를 경유하는 대체 경로는 없다 (§2).

### 7.3 막힘 칸의 구현 형태

뷰어 미러는 지금 모든 칸이 `PeerPaneSession`을 가진 터미널이라고 가정한다. 막힘 칸은 세션이 없으므로 따로 다뤄야 한다.

- 막힘 칸은 PTY 없는 수동 IO `TerminalPanel`이다 (`DaemonOwnedPanes`의 기다리는 pane과 같은 형태). 레이아웃 반영과 함께 동기적으로 자리를 잡고, 원래 주인 연결은 칸마다 따로 돈다. 그래서 느리거나 거부하는 원래 주인이 mac-studio 레이아웃 전체를 붙잡지 않는다. 안내 문구는 터미널에 직접 쓰고, Return을 누르면 다시 해석한다. 닫기는 다른 미러 칸과 같이 중간 호스트로 간다 (Return으로 닫지 않는다).
- 막힘 칸은 `TerminalPanel.isPaneOriginCell`로 원격 칸 표시를 단다. 세션이 없어도 `isRemoteOrigin`이 참이라 뷰어가 자기 로컬 터미널로 다시 내보내지 않는다.
- 칸 상태(`PaneOriginCell`: 연결 중 / 연결됨 / 이 Mac / 막힘)는 시도 번호를 가진다. 새 꼬리표·재시도·호스트 변화가 이전 시도를 대체하면 그 결과는 버린다. 막힘 칸은 `RemoteHostStore`가 바뀔 때(0.5초 debounce) 다시 해석하되, 답이 달라질 때만 다시 연결한다. 실패한 호스트를 무관한 갱신마다 다시 두드리지 않기 위해서다.
- `panelBySurfaceID`는 막힘 칸도 레이아웃 surface id로 등록한다. 그래야 다음 push에서 "없는 칸"으로 보고 다시 attach를 시도하지 않는다.
- `isRelayLive`를 보는 건강 검사 중 재연결 분류 두 곳(`markPanesStaleKeepingRecovered`, `retargetPanes`)은 꼬리표 칸을 `.keep`으로 둔다. 꼬리표 칸의 터미널은 중간 호스트 연결과 무관하다. 나머지 둘은 세션 없는 칸을 원래 건너뛴다. 세션이 없다는 이유로 죽은 칸으로 판정해 닫거나 재연결하면 안 된다.
- 막힘 칸이 나중에 해석되면(예: 사용자가 호스트를 추가) 같은 자리에서 터미널 칸으로 교체한다.

### 7.4 동작별 대상

출처 칸에는 두 개의 id가 있다. 동작마다 어느 쪽으로 가는지 고정한다.

| 동작 | 대상 | id |
|------|------|------|
| 닫기, 분할, tab 전환, 포커스, 레이아웃 변경 | 중간 호스트 (mac-studio) | 레이아웃 `surface_id` |
| 입력 바이트, 출력, resize | 원래 주인 (mac-sub) | `origin.surface_id` |

**[미확인]** resize 권한(focus가 공유 pane 크기를 갖는 규칙, `1f08bce3`)이 원래 주인 기준으로 그대로 동작하는지 확인한다. mac-studio도 같은 surface를 보고 있으므로 두 뷰어가 크기를 다툰다.

### 7.5 진단

새 창을 만들지 않고 기존 표면을 넓혔다.

- **칸 안 문구**: 막힘 이유, 연결 단계 실패면 그 시도의 실제 오류 한 줄(`원인: ssh exited with code 255: … Permission denied …`), "Return을 누르면 다시 시도해요". 원인은 연결 단계 이유(`unreachable`, `authRejected`, `surfaceGone`, `machineMismatch`)에만 붙여, 이전 시도의 원인이 다른 이유 옆에 남지 않게 한다.
- **칸 배너** (`GhosttySurfaceScrollView.showPaneOriginBanner`): `mac-sub · 접속 거부됨` 같은 한 줄과 [다시 시도], 이유별 버튼 하나. `noMatchingHost` → [호스트 추가…] (사이드바 호스트 편집기), `unverifiedHost`·`ownerSocketUnknown`·`machineMismatch` → [호스트 연결] (해당 저장 호스트에 연결해 키·소켓을 새로 받음). Close 버튼은 없다. 미러 칸을 닫으면 중간 호스트의 pane이 닫히기 때문이다. 처음 계획한 workspace 단위 배너(`PeerRelayBanner`)는 예전 relay 창 전용이라 쓰지 않았다.
- **소켓 명령**: 새 명령 대신 `peer.mirror.status`의 미러 항목에 `origins` 배열을 넣었다 (surface, owner, 키 앞 8자, state, reason, cause, resolved_host, has_session, remote_origin, banner). E2E는 이미 이 명령으로 미러를 기다린다.
- **로그**: 상태가 바뀔 때마다 `RemoteWorkLog`에 한 줄 (`Origin pane surface <id8> on mac-sub (key 5b5b5b5b) → blocked: authRejected`), 연결 실패는 오류 원문 한 줄.
- **노출 설정 UI**: 설정 > peer의 "relay pane의 실행 위치 공유" 토글 (기본 켜짐). 바꾼 값은 다음 레이아웃 push부터 반영된다.
- **[미구현]** `RelayConnectionDiagnostics` 진단 센터 항목과 `PeerHostDoctor` 연결. 칸 안 원인 한 줄과 상태 JSON이 같은 정보를 이미 주므로 E2E 뒤 필요하면 붙인다.

## 8. 불변식과 테스트

| 불변식 | 테스트 |
|------|------|
| relay pane의 바이트는 다시 내보내지 않는다 | 단위: `servesBytes(isRemoteOrigin: true)`가 거짓이고, `findSurface`가 이 판정을 쓴다. 누가 중계를 넣으면 깨진다. |
| 꼬리표는 한 단계만 가리킨다 | 단위: 출처가 있는 칸은 `origin`만 갖고, 그 칸의 출처를 만드는 데 다른 칸의 `origin`을 쓰지 않는다. |
| 구버전 뷰어는 출처 칸을 받지 않는다 | 단위: 제거 순수 함수. split 접기 포함. |
| 이름은 attach 키가 아니다 | 단위: 이름이 같고 지문이 다른 프로필은 매칭하지 않는다 → `noMatchingHost`. |
| A → B → A는 원격 attach 0회 | 단위: 자기 지문이면 attach를 호출하지 않는다. |
| 막힌 칸은 숨지 않는다 | 단위: 각 `OriginBlockReason`이 막힘 칸을 만든다. |

새 가드는 일부러 깨뜨려서 테스트가 실제로 실패하는지 확인한다.

E2E (`tests_v2/`, `scripts/e2e-remote.sh`):

1. 3대 구성: 뷰어 → 중간 호스트 → 원래 주인. 뷰어에 원래 주인 프로필이 있으면 출처 칸이 `resolved`이고 바이트가 오간다.
2. 같은 구성에서 뷰어의 원래 주인 프로필을 지우면 `noMatchingHost` 막힘 칸이 보이고 attach 시도는 0회다.
3. A → B → A: 뷰어 자신의 pane이 중간 호스트에 relay pane으로 있을 때 원격 attach 0회.

결과 (2026-12-15):

- `tests_v2/test_peer_mirror_origin_pane.py`: 한 앱이 중간 호스트와 뷰어를 겸하고 원래 주인은 픽스처다. 원래 주인이 같은 Mac일 때와 다른 Mac(`mac-sub-t`)일 때 모두 첫 시도에 통과했다.
- 실제 3대 수동 확인: 뷰어 Mac mini, 중간 호스트 `mac-sub2-t`, 원래 주인 `mac-sub-t`의 브랜치 daemon. 1·2·3 모두 확인했다. 2는 원래 주인 프로필을 처음부터 넣지 않는 방식으로 봤다(`noMatchingHost`, 배너 [Retry] [Add Host…]). 3은 원래 주인 daemon을 같이 쓰는 두 번째 뷰어를 원래 주인 기계에 띄워 봤다(`this_mac`, pane 세션 0개). 원래 주인이 바뀌지 않아도 두 뷰어가 본 PTY 크기는 흔들리지 않았다.
- 확인하지 못한 것: 실제 3대 구성의 접근 거부 경로, mac-studio 자체.

## 9. 배포 조건

뷰어, 중간 호스트, 원래 주인 **세 기계 모두** 새 빌드여야 출처 칸이 실제로 열린다.

| 구버전인 쪽 | 결과 |
|------|------|
| 뷰어 | `pane.origin.v1`을 광고하지 않으므로 출처 칸을 받지 않는다. 지금과 같다. |
| 중간 호스트 | 출처를 만들지 않는다. 지금과 같다. |
| 원래 주인 | 중간 호스트가 키를 얻지 못한다 → 뷰어에 `ownerIdentityUnknown` 막힘 칸. |

원래 주인 쪽 조건은 엄밀히는 "mesh 호스트 증명(`mesh.host-proof.v1`)이 들어간 빌드"다. relay 연결(`PeerRelayConnection.connect`)은 서명자를 넘기므로 그런 원래 주인은 `host.machine-key.v1` 없이도 challenge에 키를 싣는다. 2026-12-15 기준 그 기능도 v0.315.0 이후 미출시라 실제로는 같은 릴리스가 필요하다.

## 10. 구현 순서

1. 기계 식별자: `host.machine-key.v1` capability, 호스트의 키 전송 조건 확장(Swift·Rust), 호스트 키 캐시, `PeerSessionInfo.hostMachineKey`. **(완료)**
2. proto `PaneOrigin` 추가와 코드 생성. **(완료)**
3. 호스트: `TerminalPanel.paneOriginFacts()`, 레이아웃 두 곳에 출처 채우기, `pane.origin.v1` 세션별 제거 함수, 노출 설정. **(완료)** 노출 설정은 defaults 키(`peerFederationExportPaneOrigins`)만 있고 Settings UI는 5단계에서 붙인다. `pane.origin.v1`은 아직 `PeerCapability.supported`에 없으므로, 4단계 전까지 출처 칸은 어떤 클라이언트에게도 가지 않는다.
4. 뷰어: 프로필 키 기록, 출처 해석, 자기 자신 판정, 직접 attach, 키 재확인. **(완료, 실제 3대 확인은 §8)** `pane.origin.v1`은 미러 handshake(`mirrorHandshakeOptions`, 재연결 포함)에서만 광고한다. 공용 `PeerCapability.supported`에 넣으면 피어 메뉴의 roster 읽기 코드가 꼬리표 칸의 호스트 surface id로 attach한다. 막힘 칸은 터미널 안 안내 문구 + Return 재시도까지 들어갔다.
5. 진단 (§7.5). **(구현·단위 테스트 완료)** 진단 센터 항목은 보류.
6. 불변식 단위 테스트, E2E. **(완료, §8 결과)**
7. `docs/peer-federation-protocol.md`: `Hello.peer_id` 설명을 호스트 쪽 실제 동작에 맞게 고치고, `PaneOrigin`과 재노출 규칙을 추가한다.

## 11. 열린 질문

- daemon이 없는 앱 단독 호스트의 식별자 (§4.2). 앱이 자체 키를 만들면 같은 Mac에 식별자가 둘 생긴다.
- 노출 설정의 기본값을 켜짐으로 둘지 (§6.4).
- 막힘 칸의 구현 형태 (§7.3).
- 출처 칸에 tab strip을 그대로 보여줄지, active tab만 보여줄지. 원래 주인 쪽 tab 전환은 원래 주인의 제어 경로를 거쳐야 한다.
