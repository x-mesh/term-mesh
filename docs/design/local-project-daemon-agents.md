# 상세설계 — 이 Mac Project의 pane을 이 Mac 데몬이 소유하기

작성일: 2026-12-17
갱신: 2026-12-18
상태: B안 선택. native Claude 에이전트 이전(PR B)까지 구현됨, 리더와 Codex는 남음
기준: 조사 `origin/develop` `372f412c`, 구현 상태 `dabf7e31`
관련 문서: `docs/design/restore-fleet-session-persistence.md`, `docs/design/workspace-team-switch.md`, `docs/native-agent-panes.md`

구현 상태 (2026-12-18):

- 기준선 결함: native 에이전트 session id 기록과 `--resume`은 #1398, 업데이트 직전 Project 팀 저장은 #1403에서 고쳤다.
- 재부착 기록: 수신 큐 바이트 예산(#1406), agent surface 첫 attach의 ring 전체 받기(#1407), 다시 만든 pane의 프로세스 판별(#1408), 빈 ring 회귀 수정(#1410).
- PR B: 이 Mac Project의 native Claude 에이전트를 데몬이 띄운다(#1411). 설정 `localProjectDaemonAgents`는 기본 꺼짐이고 설정 화면 스위치는 없다.
- 남은 것은 §10에 있다. §2~§7은 조사 당시의 기록이라 고치지 않았다. 구현이 계획과 달라진 곳은 §8에 적었다.

---

## 1. 문제

New Project에서 실행 위치를 "This Mac"으로 고른 Project는 앱을 업데이트하거나 재시작하면 리더와 에이전트 프로세스가 모두 끝난다. 원격 호스트에 만든 Project는 그 호스트의 데몬이 프로세스를 소유하므로 앱이 바뀌어도 살아남고, 재시작한 앱이 같은 surface에 다시 붙는다. 일반 terminal pane도 #1387·#1394 이후 이 Mac의 데몬이 소유하면 같은 성질을 갖는다.

목표는 이 Mac Project의 리더와 에이전트도 이 Mac의 데몬이 소유하게 해서, 앱 업데이트와 재시작이 진행 중인 turn을 끊지 않게 하는 것이다.

비목표:

- 원격 Project 경로 변경
- 데몬 자체가 재시작될 때(재부팅, 크래시)의 보존. 이 경우는 지금처럼 Restore Fleet이 맡는다.

## 2. 현재 상태 (As-Is)

| 대상 | 프로세스 부모 | 앱 재시작 후 |
|------|--------------|-------------|
| 이 Mac Project 리더 | 앱. `createTeam`이 `workspace.newTerminalSplit(command:)`로 띄운다 (`TeamOrchestrator.swift` `createTeam`의 local leader 분기) | 끝남 |
| 이 Mac Project native 에이전트 | 앱. `AgentSession.start`가 `Process()`로 띄운다 (`Sources/Panels/AgentSession.swift:2331`) | 끝남 |
| 원격 Project 리더·에이전트 | 원격 데몬 | 살아남고 다시 붙음 (`restoreOwnedRemoteProjectsIfNeeded`, `TeamOrchestrator+RemoteAgent.swift:2746`) |
| 이 Mac 일반 terminal pane | 이 Mac 데몬 (`local-pane-` 키, `DaemonOwnedPanes`) | 다시 붙음 |

이 Mac Project를 위한 현재의 복원 수단은 Restore Fleet이다.

- 앱이 소유한 Project 팀은 live 스냅샷으로 데몬에 저장된다 (`snapshotLivePaneTeams` → `team.snapshot_pane`, 저장 조건 `shouldPersistProjectPresentationSnapshot`).
- 재시작 뒤 `detectRestorableFleets`가 사이드바 배너를 띄우고, `restoreFleet` → `team.resume_pane` → `adoptResumedPaneTeam`이 팀을 다시 만든다.
- terminal Claude 에이전트와 리더는 `--resume <sid>`로 대화를 이어 붙인다. 복원 경로는 sid를 `agentCommand` 문자열에 붙이고 (`addAgentPaneToWorkspace`), sid는 `ClaudeSessionWatcher`가 `~/.claude/projects` 파일로 잡는다.
- native 에이전트는 `--resume`을 쓰지 않는다. native 분기는 `agentPanel.start(...)`를 따로 부르고, 이 호출에는 resume 인자가 없다. 감시자 등록도 terminal 분기에만 있다.
- 이것은 새 프로세스를 띄우는 복원이다. 진행 중이던 turn은 끊기고, native 에이전트와 Claude 외 CLI는 대화 맥락 없이 다시 시작한다.

### 2.1 기준선 E2E 결과 (2026-12-17, mac-sub, 3회 같은 결과)

기준선 E2E(`test_local_project_restore_fleet_baseline.py`, 병합하지 않음. 같은 확인은 지금 `tests_v2/test_local_project_native_resume.py`가 한다)로 이 Mac Project(리더 claude + native tester 1개)를 만들고 앱을 정상 종료한 뒤 다시 띄웠다. 팀은 돌아오지 않았다. 데몬 로그로 확인한 원인은 다음과 같다.

1. native 에이전트의 sid가 기록되지 않는다. `AgentSession.system()`이 stream-json `init` 이벤트의 `session_id`를 읽지 않는다.
2. 정상 종료 때 quit hook(`archiveAllLivePaneTeamsForQuit`)이 live 스냅샷을 archive로 바꾼다. 그래서 Restore Fleet 배너에는 나오지 않고 Resume Team 피커에만 나온다.
3. 리더와 에이전트의 sid가 모두 비어 있으면 데몬 gc가 그 archive를 "zombie pane archive"로 지운다. 이번에는 약 90초 뒤에 지워졌다.
4. 감지 코드가 실행 중인 팀을 대소문자 구분으로 제외한다. 앱의 uuid는 대문자이고 데몬은 소문자로 바꾼다. 그래서 실행 중인 팀이 복원 후보가 된다. `adoptResumedPaneTeam`의 이름 가드 때문에 이중 실행은 없었다.
5. 앱이 끝난 뒤에도 native claude가 진행 중이던 turn을 계속 돌다가 끝났다. 그 결과는 어느 pane에도 도착하지 않았다.

## 3. 확인한 사실

### 3.1 데몬은 이미 준비돼 있다

- 이 Mac의 데몬과 원격 호스트의 데몬은 같은 바이너리다. `TERMMESH_PEER_SOCKET`이 있으면 `peer::serve`가 team·agent manager와 함께 뜬다 (`daemon/term-meshd/src/main.rs:733-781`).
- `EnsureSurface`의 `SurfaceKind::Agent`는 `host.pty.ensure_with_env`로 가서 비PTY agent 자식을 띄운다 (`peer/connection.rs:396-414`, `peer/surface.rs:6348` `spawn_agent`). 로컬 peer라고 끄는 분기는 찾지 못했다.
- 데몬 교체(`daemon.replace`) 때 agent surface도 넘어간다. handoff 형식 v2에 agent 구역이 있고 (`peer/handoff.rs:24-30`), `handoff()`가 살아 있는 agent를 담는다 (`peer/surface.rs:4857-4870`). 단위 테스트 `agent-handoff-adopt`, `agent-handoff-resume`이 있다 (`peer/surface.rs:11301`, `:11364`).
- 이 Mac에서 실제로 agent가 인계된 적은 없다. 오늘 업데이트 로그 3건이 모두 `0 agent surface(s) handed over`였다.
- agent surface마다 replay ring이 기본 32 MiB이다 (`peer/surface.rs:150`). 처음 붙으면 끝 64 KiB만 받고 (`replay_snapshot_fresh`, `peer/connection.rs:1589`), `resume_from_seq`로 붙으면 그 지점부터 받는다. 범위를 벗어난 resume에는 ring 전체를 보낸다 (`peer/connection.rs:1535-1566`).

### 3.2 앱도 절반은 준비돼 있다

- 이 Mac 데몬에는 HostEntry 없이 `PeerPaneHostSpec.direct(sockPath: daemonPeerSocketPath)`로 바로 붙는다 (`DaemonOwnedPanes.swift:102-111`).
- 원격 native pane은 프로세스 없이 `AgentSession.startRemote(sink:)`로 돈다 (`AgentSession.swift:2500`). NDJSON 한 줄은 `Input.keys` 프레임 하나로 보내고, 받는 쪽은 `relay.onPtyData` → `consume`이다. `consume`은 멱등이 아니어서, 다시 붙을 때는 pane을 새로 만든다 (`AgentSession.swift:2865-2877`).
- 원격 에이전트의 surface spec은 `peerAgentSurfaceSpec`이 만든다 (`TeamOrchestrator+RemoteAgent.swift:8374`). Claude는 `/bin/sh -c "exec claude <stream-json flags>"`, 그 밖의 CLI는 `tm-agent-bridge`이고, 키는 `termmesh/team/<team>/agent/<instanceId>`이다.
- 2546c47f 이후 데몬 pane은 팀의 리더와 멤버가 될 수 있고, tm-agent는 32자리 데몬 surface id를 `system.identify`로 앱의 panel id로 바꾼다.

### 3.3 원격 Project 경로는 SSH를 전제한다

이 Mac의 데몬은 sshTarget이 없어서 아래 지점에서 모두 걸린다.

- `NewProjectView.placeableHosts`가 sshTarget이 있는 호스트만 보여 준다 (`NewProjectView.swift:2024-2026`).
- `remoteAgentFactory`는 sshTarget이 없으면 `.terminal`을 고른다 (`TeamOrchestrator+RemoteAgent.swift:8008-8011`). `canUsePeerOwnedAgent`도 sshTarget을 요구한다 (`:8262-8263`).
- 복구 단계의 `mintAdoptedRemoteAgentRoutes`는 sshTarget이 없으면 nil을 돌려준다 (`:10328`). 원격 Project 복구가 이 Mac에서는 시작도 못 한다.
- 리더 route 파일 업로드, CLI probe, prompt·turn hook·launch 업로드가 SSH로 간다 (`:10142`, `:6673`, `:6900`, `:7053`, `:7123`, `:5466`).
- 이 Mac 행은 peer 목록과 팔레트에서 일부러 숨겨져 있다 (`RemoteHostStore.swift:1330-1367`). 이 행의 `isLaunchable`은 provenance가 없어 항상 false다.

## 4. 선택지

| | A. 이 Mac을 `.peer` Project 호스트로 | B. 팀은 `.local`, 프로세스만 데몬으로 | C. Restore Fleet 보강 |
|---|---|---|---|
| 진행 중인 turn | 살아남음 | 살아남음 | 끊김 |
| Claude 외 CLI의 맥락 | 유지 | 유지 | 잃음 |
| 바꿀 곳 | SSH 전제 10곳 이상, 숨김 필터, 팀 모델 | 에이전트·리더 spawn, 스냅샷, 복원 분기 | 복원 검증과 빈틈 |
| 재사용 | 원격 Project 경로 전체 | `DaemonOwnedPanes`, `startRemote`, agent EnsureSurface, Restore Fleet | Restore Fleet |
| 위험 | 원격 경로를 건드려 회귀 범위가 넓다 | 이중 실행과 고아 agent | 낮다 |

A는 grant·route 파일·manifest 같은 원격 전용 장치를 같은 기계에 억지로 맞추는 작업이 대부분이고, 원격 Project의 회귀 위험을 함께 진다. C는 "업데이트해도 작업이 끊기지 않는다"는 목표를 채우지 못한다.

## 5. 권장: B를 단계적으로

진행 중인 turn과 Claude 외 CLI의 맥락까지 지켜야 한다면 B가 비용 대비 가장 낫다. 그 정도가 필요 없다면 C만 하고 멈춘다. 이 선택은 사용 방식에 달린 판단이다.

### 5.1 흐름

생성:

1. `createTeam`은 지금처럼 `.local` 팀을 만든다.
2. native 에이전트는 `AgentSession.start(Process())` 대신, 이 Mac 데몬에 `EnsureSurface(kind=agent)`를 보낸다. spec은 `peerAgentSurfaceSpec`과 같은 모양이고, 지금 `Launch.environment`에 넣는 팀 신원과 계정 환경을 env로 넘긴다.
3. pane은 원격 native pane처럼 `startRemote(sink:)`로 붙는다. 연결은 `.direct(daemonPeerSocketPath)`다.
4. 리더는 `local-pane-`류의 데몬 셸 surface로 띄우고 리더 명령을 실행한다.

저장:

- Project workspace는 `session.json`에서 계속 빠진다. 대신 live 스냅샷의 에이전트·리더 항목에 데몬 surface 키를 더한다. 데몬이 이미 보관하는 기록이고 Restore Fleet이 읽는 곳이다.

재시작:

1. `detectRestorableFleets`가 스냅샷을 읽은 뒤, 각 키의 surface가 이 Mac 데몬에 살아 있는지 `ListSurfaces`로 확인한다.
2. 모두 살아 있으면 배너를 묻지 않고 그 surface에 붙어 팀을 다시 세운다. 새로 띄우지 않는다.
3. 일부만 살아 있으면 살아 있는 것은 붙이고, 끝난 것만 `--resume`으로 새로 띄운다.
4. 모두 끝났으면 지금의 Restore Fleet과 같다.

종료:

- 사용자가 pane을 닫거나 Project를 지우면 데몬 surface를 닫는다.
- 앱이 끝날 때는 닫지 않는다 (`DaemonOwnedPanes.appIsQuitting`와 같은 규칙).

### 5.2 바꿀 곳

- `TeamOrchestrator.createTeam`: 리더와 native 에이전트 spawn 분기
- `AgentSession`: 이 Mac 데몬 연결로 `startRemote` 경로를 쓰는 생성자
- `snapshotLivePaneTeams` / 데몬 `headless` 스냅샷 스키마: surface 키 필드
- `restoreFleet` / `adoptResumedPaneTeam`: 붙기 모드
- 설정 게이트: `terminal.daemonOwnedPanes.enabled`를 함께 쓸지, 별도 키를 둘지

원격 Project 경로, HostEntry, peer 목록 필터는 바꾸지 않는다.

## 6. 불변식과 테스트

- 이중 실행 0: 데몬에 살아 있는 agent와 같은 팀·같은 이름의 agent를 Restore Fleet이 새로 띄우지 않는다. `session.json` 저장 제외 주석에 남은 Kiro 64개 사고와 같은 종류의 결함이다.
- 고아 agent 0: Project 삭제, pane 닫기, 팀 해체 뒤에 그 팀의 데몬 surface가 남지 않는다. 스냅샷 없는 agent 키는 데몬 gc가 정리한다.
- 같은 프로세스 재부착: 앱 재시작과 데몬 교체 뒤 각 agent의 PID와 데몬 surface id가 전과 같다.
- 진행 중인 turn 보존: turn 도중 앱을 재시작해도 그 turn의 result 이벤트가 새 pane에 도착한다.
- 팔레트 비노출: Project의 리더와 native 에이전트 surface는 팔레트의 "분리된 셸" 구역에 나오지 않는다. 이 구역은 `user_shells.list`를 쓰고, 그 목록은 `local-pane-` 키(`USER_SHELL_KEY_PREFIX`)만 담는다. 그래서 Project surface에는 다른 키 접두사를 쓰고, 복원은 Project 복원 경로가 맡는다.

E2E는 mac-sub에서 돌린다. 기존 `test_workspace_identity_survives_relaunch.py`와 같은 재시작 구조에 Project 생성과 PID 비교를 더하는 형태가 된다.

## 7. 미확인 항목 (스파이크에서 확인)

- 재부착 화면: 처음 붙으면 끝 64 KiB만 오고 `consume`이 멱등이 아니다. NDJSON 중간부터 받은 AgentPanel이 무엇을 그리는지 확인해야 한다. `resume_from_seq: 0`으로 ring 전체를 받는 방법이 유력하다.
- 리더 pane의 종류: Project workspace는 `DaemonOwnedPanes.applies`에서 빠진다. 리더를 데몬 셸로 띄우려면 이 제외 규칙과 저장 위치를 따로 정해야 한다.
- 낡은 panel id: agent env의 `TERMMESH_PANEL_ID`는 재부착 뒤 새 panel과 맞지 않는다. `agentInstanceId`로 라우팅하는지, 앱이 옛 id를 새 id로 바꿔 주는지 확인해야 한다.
- 데몬이 띄운 CLI의 환경: agent env는 allowlist로 다시 짜이고 PATH는 고정 `REMOTE_PATH`가 된다 (`peer/surface.rs:2428-2445`). `~/.local/bin`의 claude, 계정 환경 변수, 데몬의 env 크기 제한을 확인해야 한다.

### 7.1 스파이크 결과 (2026-12-18, mac-sub·mac-sub2)

실험 코드는 `spike/local-daemon-agent` 브랜치(015d89a7)에만 있고 병합하지 않는다. 실제 claude 대신 가짜 agent를 `restart_policy: NEVER`로 띄웠고, 같은 프로세스인지는 `pid`·`instance_id`·`generation`으로 판정했다.

**1단계: 데몬 단독** (`tests_v2/test_spike_local_daemon_agent.py`, 격리 fixture 데몬)

| 항목 | 결과 |
|---|---|
| agent surface 생성, turn 왕복 | 정상. 입력 한 줄에 20줄이 빠짐없이 순서대로 온다. |
| 뷰어 0명 | turn 도중 detach하고 연결을 닫아도 같은 프로세스로 남고, 다시 붙어 보낸 다음 turn도 받는다. |
| 데몬 교체 | `daemon.replace` 뒤 데몬 pid가 같고 `1 agent surface(s) handed over`가 남는다. agent도 같은 프로세스이고 turn이 돈다. 이 Mac 데몬에서 agent가 인계된 첫 실행이다. |
| 처음 붙기 (`resume_from_seq: 0`) | 출력이 64 KiB 이하면 처음부터, 218 KB 뒤에는 끝 65,532바이트만 온다(`initial_seq` 152674). |
| 정확한 resume | 요청한 지점부터 온다(597 → `initial_seq` 597, 217,206 → 1,000바이트). peer가 `replay.ring.v1`을 광고해야 한다. 광고하지 않으면 데몬은 resume을 무시하고 처음 붙기로 처리한다(`connection.rs:2011`). 앱은 광고한다. |
| 범위 밖 resume | ring 전체가 온다(218 KB 뒤 218,206바이트, `initial_seq` 0). |
| 출력 맨 앞 | 데몬이 `{"type":"system","subtype":"environment",...}` 한 줄(158바이트)을 넣는다. |
| agent 환경 | `PATH` = `$HOME/.local/bin` + 데몬의 PATH + 요청한 `PATH`. `HOME`은 데몬의 HOME이다. `TERMMESH_PANEL_ID`·`TERMMESH_SURFACE_ID`는 데몬 surface id(32자리)이고 `TERMMESH_SOCKET`은 데몬 소켓이다. |

**2단계 a: 앱이 Project 표시 정보로 여는 경로** (`tests_v2/test_spike_local_daemon_agent_app.py`, E2E 앱과 runner 데몬)

데몬에 리더 terminal surface와 agent surface를 만들고 `UpsertProjectPresentationRequest`로 Project를 올렸다. Swift는 바꾸지 않았다.

| 항목 | 결과 |
|---|---|
| 자동으로 열기 | `SessionHostPanes.reconcile`이 15.2초 뒤(첫 poll) native AgentPanel 1개를 연다. |
| 재시작에 걸친 turn | 60초 turn의 5번째 줄에서 앱을 재시작했다. 2.6초 뒤 pane이 다시 열리고 agent는 같은 프로세스다. turn 60줄이 중복 없이 모두 보이고 앞 turn 20줄도 남는다. |
| 중복 pane | 15초 poll 3회 동안 1개로 유지된다. |
| 150 KB 뒤 재시작 | 끝 200줄(L201–L400)만 남는다. 처음 줄, 앞 turn, 64 KiB보다 긴 한 줄은 사라진다. 줄 중간에서 잘려도 pane은 계속 동작하고 다음 turn 20줄을 모두 받는다. |

§7의 항목은 이렇게 정리된다.

- 재부착 화면: 앱이 처음 붙을 때 `resume_from_seq: 0`을 쓰므로 64 KiB를 넘긴 agent는 앞 기록을 잃는다. 범위 밖 resume으로 붙으면 ring 전체(최대 32 MiB)를 받으므로, 앱이 agent surface에만 범위 밖 resume으로 붙게 바꾸는 것이 유력하다. 큰 ring을 매번 다시 그리는 비용은 따로 재야 한다.
- 낡은 panel id: agent가 받는 id는 데몬 surface id라 재부착해도 바뀌지 않는다. tm-agent는 32자리 데몬 id를 `system.identify`로 앱 panel id로 바꾼다(2546c47f). `TERMMESH_SOCKET`이 데몬 소켓일 때 tm-agent가 앱에 닿는지는 아직 확인하지 않았다.
- CLI 환경: 실제 데몬은 사용자 HOME으로 돌므로 `~/.local/bin`이 PATH 맨 앞에 온다. 실제 claude 실행은 아직 확인하지 않았다.
- 리더 pane의 종류: 확인하지 않았다.
- 2단계 a가 답하지 못하는 것: 이 경로는 원격 Project를 보는 뷰어 경로다. B안의 `.local` 팀 멤버에서 `team.send`가 데몬 agent로 가는지, Project 표시 정보 없이 재시작 뒤 누가 pane을 다시 여는지, Restore Fleet이 살아 있는 agent를 다시 띄우지 않는지는 2단계 b에서 확인한다.

## 8. 구현 순서

1단계(기준선)와 2단계(스파이크)는 끝났다(§2.1, §7.1). 기준선에서 찾은 native session id 기록 문제는 #1398에서, 업데이트 시 Project 팀이 archive로 바뀌는 문제는 #1403에서 고쳤다.

### 8.1 그대로 쓰는 경로 (코드에서 확인)

- 원격 Project의 `attachPeerOwnedAgent`(`TeamOrchestrator+RemoteAgent.swift:9174` 부근)가 이미 같은 일을 한다. `peerAgentSurfaceSpec`으로 spec을 만들고, `PeerPaneSession.ensureAndAttach`로 데몬에 띄워 붙인 뒤 `openRemoteAgentPane`과 `bindPeerOwnedAgentPanel`로 팀 pane에 묶는다. 다른 점은 lease가 SSH 호스트 spec이라는 것 하나다. 이 Mac은 `SessionHostPanes`처럼 `.direct(sockPath:)`를 쓴다.
- `team.send`는 `nativeAgentPanel` → `deliverNatively` → `session.send` → `writeToTransport`를 지난다. 로컬 프로세스가 없으면 `startRemote`가 설치한 sink로 보내므로 데몬 agent에도 그대로 간다.
- 데몬 surface 키 `termmesh/team/<team>/agent/<id>`는 `local-pane-`로 시작하지 않으므로 팔레트의 분리된 셸 목록에 나오지 않는다.

### 8.2 PR A: agent surface는 처음 붙을 때 ring 전체를 받는다 (구현됨: #1406, #1407, #1408, #1410)

구현은 계획과 이렇게 달라졌다.

- 범위 밖 resume만으로는 효과가 거의 없었다. 앱 수신 큐가 앞 프레임을 버렸기 때문이다(§9.1). 그래서 수신 큐를 바이트 예산으로 바꾼 #1406을 먼저 냈다.
- ring 전체를 받으면, 원격 agent pane을 다시 만들 때 쓰는 64 KiB 경계 가정(`RemoteAgentReplayBoundary`)이 깨진다. #1407은 새 attach가 ring 전체를 받았고 호스트 instance가 같을 때만 상한을 데몬 ring 최대 용량으로 올린다.
- 같은 데몬 안에서 같은 surface id로 프로세스가 다시 뜨는 경우는 호스트 instance로 구분되지 않는다. #1408은 attach 응답에 `process_instance_id`를 실어, 다른 프로세스면 이어받던 작업을 넘기지 않는다.
- #1407은 첫 출력 전에 붙으면 출력이 모두 사라지는 회귀를 냈다. 빈 ring에 범위 밖 resume을 받으면 데몬이 `initial_seq = u64::MAX`를 보고했기 때문이다. #1410에서 데몬은 이 경우를 "이어 붙일 수 없음"으로 답하고, 앱은 막 만든 surface에 resume 0으로 붙는다.
- 아래는 계획 당시의 글이다.

- 바꿀 곳: `PeerPaneSession.attach`가 agent surface에 처음 붙을 때 `resume_from_seq: 0` 대신 범위 밖 값을 보낸다. 데몬은 agent surface의 범위 밖 resume에 ring 전체를 준다(§7.1). `AgentSession`은 `initial_seq`가 요청과 다르면 해석기를 다시 시작하므로 중복 표시는 생기지 않는다.
- 이 PR만으로 원격 Project도 앱 재시작 뒤 앞 기록을 잃지 않는다. B안과 독립적이라 먼저 낸다.
- 측정: 출력이 큰 agent(수 MB)에 다시 붙을 때 pane이 그려지기까지 걸리는 시간과 메인 스레드 정지를 A/B로 잰다. 너무 크면 상한을 둔다.
- 검증: 스파이크의 a6(150 KB 뒤 재시작)을 E2E로 옮기고, 앞 turn이 남는지 단언한다.

### 8.3 PR B: 이 Mac Project의 native Claude agent를 데몬이 띄운다 (설정, 기본 꺼짐) (구현됨: #1411)

구현은 계획과 이렇게 달라졌다.

- 키: 데몬 키는 launch마다 새로 만든다(`termmesh/team/<team>/agent/<id>/<launchID>`). 같은 키로 다시 ensure하면 데몬이 기존 프로세스를 돌려주거나 spec 충돌로 거부하므로, hard restart가 새 프로세스를 얻을 수 없다. 대신 멤버가 surface id(`localDaemonAgentSurfaceID`)를 들고, 스냅샷과 archive 행의 `daemon_surface_id`에 저장한다.
- 재시작 뒤 다시 묶기: ensure의 `REUSED`가 아니라 저장된 surface id로 판정한다. `reattachLocalDaemonAgent`가 `listSurfaces`에서 id가 일치하고 attachable이면 ensure 없이 붙는다. 끝나 있으면 terminate를 확인한 뒤에만 `--resume`으로 새로 띄우고 멤버 id를 갱신한다. attach 오류에는 두 번째 agent를 띄우지 않는다. surface id는 이름이 아니라 roster 순서로 `createTeam`에 넘긴다. 같은 이름의 멤버가 둘일 수 있기 때문이다.
- Restore Fleet: 후보에서 빼는 대신, Restore Fleet과 Resume Team이 모두 지나는 `adoptResumedPaneTeam`에서 위의 재부착을 한다. 그래서 정상 종료 뒤 archive된 팀도 같은 agent로 돌아온다.
- 지난 turn 재보고: 재부착하면 ring 전체가 다시 재생되고, 그 안의 `result` 이벤트가 보고 파일과 자동 답장을 다시 만들었다. `AttachResult`에 `replay_end_seq`를 더하고, 앱은 `replay_end_seq - initial_seq` 바이트를 기록으로만 그린다(`expectReplayHistory`, 기한 60초).
- archive 보존: 데몬 zombie gc는 `session_id` 없는 pane archive를 지운다. 이 데몬에서 아직 살아 있는 surface를 가리키는 archive는 남긴다. 피어 호스트가 부팅 때 살아 있는 surface 목록을 알려 준다(`set_live_surface_ids_provider`).
- 끊긴 pane: Project poller는 팀 agent surface를 다시 열지 않는다. 연결이 끊기면 팀이 `restartAgentPaneHard(keepDaemonAgent: true)`로 같은 자리에 pane을 다시 만들어 같은 surface에 붙는다.
- agent 안의 tm-agent: 데몬은 환경에 `TERMMESH_VIEWED_ON_THIS_MACHINE=1`이 있는 agent에 앱 소켓을 `TERMMESH_SOCKET`으로 남긴다.
- 검증: `tests_v2/test_local_daemon_native_agent.py`(데몬이 부모, 앱 소켓, 팀 삭제 뒤 0개)와 `tests_v2/test_local_daemon_native_agent_restart.py`(충돌·업데이트·정상 종료·Resume Team 뒤 같은 PID, 재보고 없음, 재부착 뒤 turn, `daemon.replace` 뒤 turn). 재생 창을 끈 빌드에서는 두 번째 E2E가 3번 모두 실패했다. CLI는 계획과 달리 실제 claude로 시험했다.
- 아래는 계획 당시의 글이다.

- 설정: 새 설정을 두고 기본은 끈다. 켜져 있고 이 Mac 데몬의 peer 소켓이 응답할 때만 새 경로를 탄다. 아니면 지금처럼 앱이 띄운다.
- 띄우기: `.local` 팀에 native Claude agent를 추가하는 경로에서, `attachPeerOwnedAgent`를 본뜬 함수가 `.direct` lease로 ensure한다. CLI와 `tm-agent-bridge` 경로는 SSH probe 대신 이 Mac에서 찾는다. 원격 전용 단계(grant, route 파일 업로드, worktree 원격 생성)는 건너뛴다.
- agent 안의 tm-agent: 지금 데몬은 agent 환경에 데몬 소켓을 `TERMMESH_SOCKET`으로 넣는다. 데몬은 팀 명령에 답하지 않으므로, 이 Mac 앱이 보는 surface에서는 터미널 pane처럼 `TERMMESH_SOCKET`을 빼고 앱 소켓(`TERMMESH_SOCKET_PATH`)을 넘겨야 한다. 데몬의 `pane_environment`가 터미널에 이미 이렇게 한다(`surface.rs:4233`). PR B 안에서 실제 tm-agent 왕복으로 확인한다.
- 재시작 뒤 다시 묶기: #1403이 팀 workspace를 복원할 때, 데몬 키가 기록된 멤버는 먼저 ensure한다. `REUSED`면 붙어서 pane에 묶고 새로 띄우지 않는다. 데몬에 없으면 지금의 `--resume` 경로(#1398)로 새로 띄운다.
- Restore Fleet: 데몬에 살아 있는 agent는 복원 후보에서 뺀다(이중 실행 0).
- 정리: agent를 빼거나 팀을 없애면 데몬 surface를 terminate한다(고아 0). 앱 종료는 detach만 한다.
- 표시: `SessionHostPanes`는 Project 표시 정보가 있는 surface만 연다. 이 Mac 팀은 표시 정보를 올리지 않으므로 같은 surface를 두 번 열지 않는다. E2E로 확인한다.
- 검증(mac-sub E2E): ① 이 Mac Project를 만들고 turn 왕복 ② turn 도중 앱 재시작 → 같은 PID, turn 완료, pane 1개 ③ 재시작 뒤 `team.send` ④ agent 안 `tm-agent`가 앱에 닿음 ⑤ 팀 삭제 → 데몬 agent surface 0개 ⑥ 앱이 붙은 채 `daemon.replace`. CLI는 실제 claude 대신 PATH 앞에 둔 가짜 claude로 시험한다.

### 8.4 그 뒤

- PR C: 리더를 데몬 셸로 옮긴다. Project workspace를 `DaemonOwnedPanes.applies`에서 빼는 규칙과 저장 위치를 정한다.
- PR D: Codex native agent, gc·고아 정리 규칙, 설정 기본값을 켤지 정한다.

## 9. 재부착 뒤 기록: 수신 손실과 transcript 복원 (2026-12-18)

### 9.1 PR A가 막힌 원인

PR A(§8.2)를 mac-sub E2E로 돌리자, 데몬은 ring 전체(1,531 프레임, 407 KB)를 보냈지만 pane에는 마지막 255 프레임만 남았다. 원인은 앱의 `PeerSession` 수신 큐다. 큐는 메시지 256개까지만 두고 넘치면 가장 오래된 PtyData를 버렸다. relay pump는 첫 프레임을 받을 때 seq 기준을 새로 잡으므로, 맨 앞에서 버려진 프레임은 gap으로도 잡히지 않았다.

### 9.2 2안: 수신 큐를 바이트 예산으로 (#1406)

- PtyData는 개수 대신 바이트로 센다. 예산은 기존 최악값과 같은 16 MiB(256 × 데몬 최대 청크 64 KiB)이고, 프레임마다 128 B의 고정 비용을 더해 빈 프레임 폭주도 묶는다.
- 제어 메시지는 따로 256개 상한을 둔다. 제어 메시지가 넘쳐도 PtyData를 버리지 않는다.
- 소켓 읽기를 늦추는 방식은 쓰지 않는다. 읽기가 멈추면 Pong과 수신 시각이 함께 멈춰 heartbeat가 연결을 죽은 것으로 판정할 수 있고, 데몬 송신 큐로 손실 위치만 옮겨질 수 있다.
- 재현 단위 테스트: `MockTransport`로 271 B 프레임 1,531개를 소비 전에 보낸다. 수정 전에는 앞 1,275개가 버려지고, 수정 뒤에는 모두 남는다.
- 남는 한계: 32 MiB ring 전체(작은 프레임 약 12만 개)는 예산을 넘는다. 이때는 여전히 앞쪽이 버려지므로, 맨 앞 손실 감지(`expectedByteSeq`를 attach의 `initial_seq`로 초기화)를 함께 넣어야 손실이 드러난다. heal이 같은 burst를 다시 받으면 같은 이유로 또 잃을 수 있어 감지만으로는 복구되지 않는다.

### 9.3 1안: Claude transcript에서 기록 복원 (조사만)

- Claude는 `--print` 모드에서도 `~/.claude/projects/<인코딩된 cwd>/<sid>.jsonl`에 기록한다(`entrypoint: sdk-cli` 파일로 확인). `AgentSession.swift:460`의 "쓰지 않는다" 주석은 사실과 다르다.
- sid는 `AgentMember.claudeSessionId`에 있고(#1398), 경로는 `ClaudeSessionWatcher.encodedProjectDir(workDir:)`로 만든다.
- 디스크 포맷을 entry로 바꾸는 구현은 데몬 `http_mobile.rs`의 `claude_entries`뿐이다(모바일 채팅용, 끝 8 MiB·5,000줄). Swift에는 없다.
- 디스크 포맷은 stream-json과 다르다. `stream_event`·`result`가 없어 turn 종료(비용·시간)를 복원할 수 없고, assistant 메시지 하나가 블록별로 여러 줄에 나뉘며, 대화가 아닌 레코드가 많이 섞인다.
- 주입 지점: `AgentSession`에 과거 entry를 넣는 API가 없다. `handle(obj)`에 디스크 레코드를 넣으면 turn 상태와 busy 상태가 바뀐다. 새 pane을 만든 직후, 바이트 재생 전에 `[Entry]`를 앞에 넣는 메서드가 필요하다.
- 한계: Claude 전용이다. Codex native agent는 브리지가 thread id를 앱에 넘기지 않는다. 원격 호스트 agent의 jsonl은 원격에 있어 `surface.transcript`를 거쳐야 한다.
- 함께 발견한 불일치: `http_mobile.rs:2856 claude_session_path_in`과 `TeamCreationView.swift:42·956`은 아직 `/`만 `-`로 바꾸는 옛 인코딩을 쓴다. 경로에 `_`나 `.`이 있으면 transcript를 찾지 못할 것으로 보인다(미검증).

### 9.4 결론

2안은 공유 수신 경로의 조용한 손실을 고치므로 단독 PR(#1406)로 냈다. 1안은 2안의 대체가 아니라 보완이다. ring이 비었거나(데몬 재시작) 예산을 넘은 경우를 메운다. PR B에는 넣지 않았고 §10에 남겼다.

## 10. 남은 것 (2026-12-18)

- 리더 이전(§8.4 PR C): 리더는 아직 앱이 띄운다. 앱이 끝나면 리더 turn은 끊긴다.
- Codex native agent(§8.4 PR D): 아직 앱이 띄운다. 브리지가 thread id를 앱에 넘기지 않아 재시작 뒤 맥락 복원 방법도 정해지지 않았다.
- 설정 기본값과 설정 화면 스위치: 지금은 `defaults write com.termmesh.app localProjectDaemonAgents -bool true`로만 켠다.
- 끊긴 pane 다시 열기의 E2E: `daemon.replace` 단계에서는 연결이 끊기지 않아 이 경로를 지나지 않았다.
- archive 보존 기간: archive가 7일 보존 기간을 넘겨 지워지면 그 archive가 가리키던 데몬 agent는 고아가 된다.
- 원격 Project의 재보고: 원격 agent pane을 앱 재시작 뒤 다시 붙일 때도 지난 turn이 다시 보고될 수 있는지 확인하지 않았다. 재생 창은 이 Mac 데몬 agent에만 적용된다.
- 이름 키로 남은 session id 맵: 복원의 `agentResumeMap`은 이름을 키로 쓴다. 같은 이름의 멤버 둘이 같은 session으로 `--resume`할 수 있는지는 확인하지 않았다.
- 32 MiB ring 전체가 작은 프레임으로 오면 수신 예산을 넘는다(§9.2). 맨 앞 손실 감지와 transcript 복원(§9.3)은 하지 않았다.
- `AgentSession.swift`의 "`--print`에서는 transcript를 쓰지 않는다" 주석은 사실과 다르다(§9.3). 옛 경로 인코딩을 쓰는 `http_mobile.rs`와 `TeamCreationView.swift`도 고치지 않았다.
