# 설계 — New Project 흐름 개선 (단계형 시트)

작성일: 2026-12-21
상태: 방향 확정(E안: Project → Team → Review 단계 탭). 1단계는 `fix/new-project-folder-verdict`(#1446), 2단계는 `feat/new-project-step-tabs`(#1448), 3단계는 `feat/new-project-review-plan`(#1449), 4단계는 `feat/new-project-progress` 브랜치에서 구현했다.
관련 코드: `Sources/NewProjectView.swift`, `Sources/PeerProjectBootstrap.swift`, `Sources/TeamAgentComposer.swift`, `Sources/TerminalController+Debug.swift`(`project.create`), `Sources/TeamOrchestrator+RemoteAgent.swift`(원격 에이전트 추가)
시안: `.jstyle/new-project-flow/board2/e/` (로컬 전용, Git 제외)

---

## 1. 문제

New Project 시트는 대상 폴더의 상태를 시작 전에 판정하지 않는다. 판정은 부트스트랩 셸 스크립트(`PeerProjectBootstrap.script`)가 실행 중에 하고, 실패하면 `exit` 코드와 함께 멈춘다. 로컬(`runLocal`)과 원격(`run`), 소켓 `project.create`가 모두 같은 스크립트를 쓴다.

2026-12-21에 스크립트의 clone·empty·existing 단계를 임시 폴더에서 그대로 실행해 재현했다(앱 빌드 없이 셸 조각만 실행). 실제 실행처럼 clone 단계 뒤에 mem-mesh 단계를 붙이고 EXIT trap 롤백을 함께 실행했다.

| 출처 | 대상 폴더 | 지금 동작 | 판정 |
|---|---|---|---|
| clone | 없음 / 빈 폴더 | clone | 정상 |
| clone | 파일 있음, Git 아님 | clone이 실패해 중단하고, 롤백이 폴더 안의 사용자 파일을 모두 지움 | 사용자 보고 증상. 데이터 손실 |
| clone | `.git`이 파일(linked worktree, submodule) | 위와 같이 중단하고 폴더 내용을 지움 | 같은 저장소인데 데이터 손실 |
| clone | 폴더가 아닌 파일 | 중단 | 원인 문구 없음 |
| clone | 같은 origin 저장소 | clone 건너뛰고 재사용 | 정상이지만 브랜치·변경 여부를 알리지 않음 |
| clone | 다른 origin 저장소 | clone 건너뛰고 그 저장소로 팀 시작 | 잘못된 저장소를 조용히 사용 |
| empty | 파일 있음, Git 아님 | `git init` 후 빈 커밋. 파일은 추적되지 않음 | 에이전트 worktree에 사용자 파일이 없음 |
| empty | 다른 저장소의 하위 폴더 | 이미 저장소로 보고 init 생략 | 상위 저장소에서 worktree를 만듦 |
| existing | 커밋 없는 저장소(`git init`만) + worktree per agent | "Could not create the project team."로 중단 | 시트가 Git 폴더로 판정해 worktree를 허용하고, HEAD가 없어 worktree 생성이 실패한다(5단계에서 확인·수정) |
| existing | 다른 저장소의 하위 폴더 + worktree per agent | 상위 저장소 전체로 worktree를 만듦 | 에이전트가 고른 폴더가 아닌 상위 저장소 루트에서 일한다(5단계에서 수정) |

파일이 지워지는 원인은 `set -e`의 예외 규칙이다. `&&`로 이은 목록에서 마지막이 아닌 명령이 실패하면 `set -e`가 셸을 멈추지 않는다. 그래서 `test -z` 실패를 지나 `tm_primary_owned=1`이 설정되고, 뒤이은 `git clone` 실패가 롤백을 부른다. 롤백은 이 실행이 폴더를 만들었다고 보고 내용을 지운다. 에이전트 worktree 단계도 같은 구조였다.

`detectExistingFolderGitWorkTree`는 `git rev-parse --is-inside-work-tree`만 보므로 상위 저장소 안의 일반 폴더도 저장소로 판정한다. 폴더 판정에 그대로 쓸 수 없다.

## 2. 방향

시트를 세 단계 탭으로 나눈다. 단계는 순서와 관계없이 열 수 있고, 막는 문제가 없으면 어느 단계에서든 Return으로 시작한다. 지금 시트가 Create에 Return을 쓰므로 단축키는 바꾸지 않았다.

1. **Project**: 출처, 저장소, 브랜치, 이름, 실행 머신, 폴더. 폴더 아래에 판정 카드를 둔다.
2. **Team**: 프리셋, 리더(CLI·모델·effort·위임 수준·배치), `TeamAgentComposer`를 시트 전 폭으로 사용.
3. **Review**: 실행 계획(머신 연결 → 폴더 처리 → worktree → 리더·에이전트 시작 → 브리핑)과 요약. Start를 누르면 같은 목록이 진행 화면이 된다.

판정 원칙:

- 시작 전 판정은 안내용이다. 판정 후 폴더가 바뀔 수 있으므로 스크립트도 같은 조건을 다시 검사하고, 다르면 읽을 수 있는 문구로 실패한다.
- 기존 폴더는 수정하거나 삭제하지 않는다. 충돌하면 기본 선택지로 빈 새 폴더(`<name>-2`, `-3` …)를 미리 고른다.
- 미리 고른 안전한 선택지는 "해결됨"으로 본다. Review에서 ✓로 표시하고 Start를 막지 않는다.
- Start를 막는 것은 사용자가 정해야만 풀리는 것뿐이다: 이름 충돌, 연결할 수 없는 머신, 존재하지 않는 브랜치, 판정 실패.

## 3. 기본값으로 정한 결정

사용자가 다르게 정하면 바꾼다.

| 질문 | 기본값 |
|---|---|
| 같은 origin인데 다른 브랜치가 체크아웃되어 있을 때 | 재사용하고 브랜치를 바꾸지 않는다. Review에 "develop 요청, feature/x 체크아웃됨"을 경고로 표시한다. |
| 같은 origin인데 커밋하지 않은 변경이 있을 때 | 재사용한다. 에이전트 worktree는 HEAD에서 갈라진다는 안내를 표시한다. |
| 새 폴더 이름을 바꾸면 Project 이름도 바꾸는지 | 바꾸지 않는다. 이름 충돌 검사는 지금처럼 이름 기준으로 한다. |
| 프리셋 CLI가 없을 때 | 지금처럼 설치된 CLI로 자동 대체하고 배지로 알린다(`ProviderBadge.fallback`). 막지 않는다. |
| 시작 중에 시트를 닫을 수 있는지 | 지금 동작을 유지한다("Keep this window open…"). 이번 범위에서 바꾸지 않는다. |
| 진행 화면의 에이전트별 로그 창 | 이번 범위에서 제외한다. `ProjectCreationEvent`에 출력 이벤트가 없어 새 경로가 필요하다. |

## 4. 구현 단계 (PR 단위)

각 PR은 develop으로 PR한다. 앞 단계가 머지되기 전이면 그 브랜치 위에 쌓는다. 1단계만으로 중단·오용 문제가 고쳐져야 한다.

### 1단계 — 폴더 판정과 스크립트 가드 (버그 수정, 화면 구조 유지)

- `ProjectFolderInspection`: 한 셸 스크립트로 존재 여부, 종류, 항목 수와 이름 몇 개, `git rev-parse --show-toplevel`, `.git` 종류, origin URL, 현재 브랜치, 변경 여부를 출력한다. 로컬은 `PeerProjectBootstrap.runLocalScript`, 원격은 `PeerHostReadinessChecker.runScript`로 실행해 같은 판정을 얻는다. 출력 파싱은 순수 함수로 둔다.
- 판정 열거형: `absent`, `emptyDirectory`, `sameRepository(branch, dirty)`, `otherRepository(origin)`, `nonGitFiles(count, sample)`, `insideParentRepository(toplevel)`, `notADirectory`, `unknown(error)`.
- 저장소 URL 비교 함수: `git@host:o/r.git`, `ssh://git@host/o/r`, `https://host/o/r` 를 같은 값으로 본다. 저장소에 같은 일을 하는 함수가 없음을 확인했다(2026-12-21 검색).
- `PeerProjectBootstrap.script` 수정:
  - clone: `.git`이 있으면 origin을 비교하고 다르면 실패한다. `.git` 파일은 `--show-toplevel`이 대상 경로와 같을 때 저장소로 본다.
  - empty: 파일이 있는 비 Git 폴더와 상위 저장소의 하위 폴더를 거부한다.
  - 실패 문구를 `ProjectBootstrapError`의 읽을 수 있는 메시지로 바꾼다.
- 현재 시트에 판정 카드(Destination 아래)와 readiness 행 "Folder"를 더한다. 충돌하면 Start를 막고 `Use <name>-2`(비어 있거나 없는 첫 형제 폴더)와 `Open as Existing folder` 버튼을 보여 준다. 선택지를 미리 골라 두는 방식은 2절의 원칙대로 Review 단계와 함께 넣는다.
- 테스트: URL 비교, 판정 파싱 단위 테스트와, 1절 표의 각 행을 임시 폴더에서 실제 스크립트로 실행하는 `PeerProjectBootstrapTests` 확장.

### 2단계 — 3단계 탭 틀

- `NewProjectStep` 열거형과 단계 헤더. 단계 배지는 공통 차단 목록에서 계산한다.
- 차단 목록 통합: `projectConflictMessage`, `placementBlockerMessage`, 폴더 판정, 브랜치 존재 여부를 `[CreationBlocker(step, message)]` 하나로 모은다. footer 문구와 Start 활성화가 이 목록 하나를 본다.
- 배치:
  - Project: `projectFields`, `remoteCollisionDetails`, Agent environment 행
  - Team: `teamPresetRow`, `teamRuntimeRow`, `TeamAgentComposer`
  - Review: 기존 `preflightSection`의 행과 요약 카드
- `teamSummaryRow`와 `showsTeamEditor` 펼침을 없앤다. 테스트 코드에서 `newProject.teamEditorToggle`을 쓰는 곳은 없음을 확인했다.
- 시트 크기는 1060×680을 유지한다.
- 구현 결과: 입력하지 않은 항목(URL, 폴더, 이름)은 Create만 끄고 배지나 경고는 띄우지 않는다. 저장소에 없는 브랜치는 배지와 Review 목록에 경고로 보이지만 Create를 막지 않는다. 브랜치 목록 조회가 틀릴 수 있고, 지금도 막지 않기 때문이다. 제출할 때 이름 충돌이 생기면 Project 단계로 돌아간다. DEBUG 빌드는 `termMesh.debug.newProjectStep`(0~2) 기본값으로 시작 단계를 정할 수 있다.

### 3단계 — Review 계획과 진행 목록 통합

- `plannedLaunchSteps`는 이미 리더와 에이전트별 단계를 만든다. 여기에 머신 연결, 폴더 처리, worktree 단계를 더하고, 시작 전 상태(준비됨, 경고, 차단)를 `ProjectBootStep`에 표시한다.
- Review 목록과 진행 목록이 같은 `bootSteps`를 그린다. 실패 footer(Troubleshoot, Back to settings, Check Host, Keep as is, Retry)는 진행 화면에 그대로 둔다.
- 구현 결과:
  - 단계 정의는 `ProjectCreationFlow.plannedRun` 한 곳에 둔다. 머신별 checkout, 리더, 에이전트 단계를 `create`가 보고하는 것과 같은 id·순서·제목으로 만든다. Start를 누르면 이 목록이 그대로 진행 목록이 된다.
  - "머신 연결"과 "worktree" 단계는 따로 만들지 않았다. 실행 중에 그 단계를 보고하는 이벤트가 없어서, 따로 두면 진행 중에 pending으로 남는다. 머신 상태와 worktree 경로는 checkout·에이전트 행의 내용과 시작 전 표시에 넣었다. 에이전트별 worktree 하위 행은 4단계에서 다룬다.
  - 시작 전 표시는 `ProjectBootStep.attention`(note, warning, blocked)이다. 폴더 판정과 브랜치 경고는 원본 checkout 행에, 연결되지 않은 머신은 그 머신의 checkout 행에 붙인다. 이름 충돌은 대응하는 행이 없어 Review 위쪽 카드에 남긴다.
  - 계획 행으로 옮긴 Machine, Folder, Branch 점검 행은 지웠다. Project roster와 Project name 행은 남는다.

### 4단계 — 진행 화면 다듬기

- 전체 진행 막대와 단계 수 표시. 에이전트별 하위 행.
- 로그 창은 3절 결정에 따라 제외한다.
- 구현 결과:
  - 제목 아래에 진행 막대를 둔다. 실행 중인 단계는 절반으로 센다. 단계가 오래 걸려도 시작하는 순간 막대가 움직이게 하기 위해서다. 실패하면 막대가 빨간색이 된다.
  - 단계를 "Prepare folders", "Start the team", "Clean up" 세 묶음으로 나눈다. 묶음은 `create`가 보고하는 id 접두사로 정한다. 묶음 제목 옆에 완료 수를 보이되, 시작 전(Review)에는 모두 0이므로 숨긴다.
  - 에이전트 행은 리더 아래 하위 행으로 들여 쓴다. Review와 진행 화면이 같은 묶음 뷰를 쓴다.
  - 시안의 "STATUS 대기" 표시는 넣지 않았다. 에이전트가 STATUS를 보냈는지 시트에 알리는 이벤트가 없다.
  - DEBUG 빌드에서 `termMesh.debug.newProjectProgressPreview`를 켜면 시트가 진행 중인 예시 상태로 열린다. Create를 누르는 소켓 명령이 없어서, 진행 화면 캡처에 쓴다.

## 5. 검증

- 단위 테스트: `term-mesh-unit` 스킴. 새 테스트 파일은 `project.pbxproj`에 등록하고 실제로 실행된 테스트 수를 확인한다.
- 앱 동작: mac-sub에서 `scripts/e2e-remote.sh run mac-sub`로 `tests_v2` 소켓 E2E를 실행한다. 1절 표의 clone·empty·existing 행을 `project.create`로 만든다.
- 화면: 태그 앱(`./scripts/reload.sh --tag new-project-flow`)으로 단계별 전체 화면 스크린샷을 확인한다.
- 릴리스 전 `-configuration Release` 빌드를 한 번 실행한다.

## 6. 남은 확인

- `tm_norm_url`은 POSIX BRE만 쓰지만, GNU sed(Linux 원격 머신)에서는 실행해 보지 않았다.

- existing 폴더 중단의 원인은 판정 지연이 아니었다. 시트는 판정 전에 공유 폴더로 두므로 지연만으로는 중단되지 않는다. 5단계에서 mac-sub로 재현해 원인을 확정했다.
- 원격 머신의 CLI 설치 여부는 시트가 연결된 머신마다 한 번 묻는다(`TeamOrchestrator.remoteCLIAvailability`). 실행이 쓰는 두 검사, 곧 리더의 일반 셸과 에이전트의 로그인 셸 `command -v`를 같은 ssh 왕복에서 함께 확인한다. 없는 CLI는 Team 단계 경고와 해당 계획 행의 경고로 보이고, Create는 막지 않는다. 묻지 못한 머신과 끝까지 응답하지 않은 검사는 아무것도 표시하지 않는다.
- 남은 한계:
  - 프리셋의 CLI 대체(`ProviderDetector`)는 여전히 이 Mac 기준이다. 원격에는 있는 CLI가 로컬에 없다는 이유로 다른 CLI로 바뀔 수 있다.
  - 조회는 시트를 연 동안 머신과 그 머신이 보고한 bin dirs 조합마다 한 번만 한다. 다시 연결해 bin dirs가 바뀌면 다시 묻지만, 같은 연결에서 원격에 CLI를 설치한 뒤에는 시트를 다시 열어야 경고가 사라진다.
  - 원격 머신이 연결된 상태의 시트 화면은 캡처로 확인하지 않았다. 조회 스크립트는 mac-sub, mac-sub2에 ssh로 직접 실행해 확인했다.

### 5단계 — existing 폴더의 에이전트 worktree

mac-sub에서 `debug.project.creation_attempt`로 폴더 상태별 생성을 실행해 재현했다.

| 폴더 상태 | worktree | 이전 결과 |
|---|---|---|
| 파일 있음, Git 아님 | 공유 | 생성됨 |
| 파일 있음, Git 아님 | 에이전트별 | "Could not create the project team."으로 중단 |
| `git init`만 하고 커밋 없음 | 에이전트별 | 같은 문구로 중단. 실제 원인은 `cannot resolve HEAD` |
| 정상 저장소 | 에이전트별 | 생성됨 |
| 다른 저장소의 하위 폴더 | 에이전트별 | 생성되지만 worktree가 상위 저장소 전체이고, 에이전트는 그 루트에서 일함 |

- 원인 1: 시트의 판정이 `git rev-parse --is-inside-work-tree`라서 커밋 없는 저장소와 하위 폴더도 Git 폴더로 봤다.
- 원인 2: 로컬 에이전트 worktree는 bootstrap 스크립트가 아니라 `TeamOrchestrator.createTeam`이 만든다. 실패하면 이유 없이 nil을 돌려줘서 시트가 원인을 보여 줄 수 없었다. 1단계의 스크립트 가드는 이 경로를 지나지 않는다.
- 수정:
  - 시트 판정을 `RemoteDirectoryLookup.GitFolderState`(repository, noCommits, insideRepository, notRepository)로 바꿨다. `--show-toplevel`이 폴더 자신이고 HEAD가 있을 때만 에이전트별 worktree를 허용한다. 나머지는 공유 폴더로 강제하고 이유를 Advanced options와 Project 단계 경고에 보여 준다. 판정 명령 자체가 실패하면 이유 없이 공유로 둔다.
  - `TeamOrchestrator.lastTeamCreationFailure`에 실패 이유를 남기고, 생성 흐름이 그 이유를 오류 문구로 쓴다.
  - bootstrap 스크립트의 existing 경로에도 같은 판정을 넣었다. 시트를 거치지 않는 실행(다른 머신의 checkout, 소켓 요청)에서 커밋 없는 저장소는 git 원문 오류로 중단했고, 하위 폴더는 상위 저장소에서 worktree를 만들었다. 이제 둘 다 이유 문구와 함께 중단한다.
  - Git이 아닌 일반 폴더는 경고 배지를 붙이지 않는다. 공유하는 것이 정상 사용이므로 이유는 Advanced options에만 보인다.
- 회귀 테스트: `tests_v2/test_project_existing_folder_worktrees.py`(시트를 거치지 않는 경로에서 이유 문구와 파일 보존 확인), 단위 테스트(판정 상태 4가지를 실제 `sh`로 확인).
- #1451 뒤에도 로컬 생성 경로는 막혀 있지 않았다. 시트를 거치지 않는 요청(소켓 `project.create`)으로 다른 저장소의 하위 폴더에 isolated Project를 만들면, `TeamOrchestrator.createTeam`이 `findGitRoot`로 상위 저장소를 찾아 그곳에서 worktree를 만들었다. 후속 PR에서 생성 흐름이 `createTeam`을 부르기 전에 같은 판정(`RemoteDirectoryLookup.localGitFolderState`)으로 거부한다. `createTeam` 자체는 고치지 않았다. 일반 팀 생성 등 다른 호출자 8곳이 하위 폴더에서 상위 저장소를 쓰는 동작에 기댈 수 있기 때문이다.
- 남은 것:
  - worktree 생성 실패 때 orchestrator가 띄우는 별도 경고창은 그대로 두었다. 시트와 같은 이유를 두 번 보여 줄 수 있으나 화면으로 확인하지 않았다.
  - 시트의 판정 결과가 공유 강제와 경고로 이어지는 부분은 화면으로 확인하지 않았다. 출처와 폴더를 미리 채우는 방법이 없어 태그 앱에서 입력 없이 열 수 없다.
  - 재현 중 삭제한 프로젝트의 에이전트 worktree가 남은 것은 앱 문제가 아니었다. 삭제가 worktree를 비동기로 지우기 전에 테스트가 원본 저장소를 지운 탓이다. 테스트는 이제 제거를 기다린다. mac-sub에 그때 남은 3개는 원본이 없어 `tm-agent gc`가 `unopenable`로 막는다.
