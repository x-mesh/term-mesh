# 공통 부록 — 모든 에이전트 (universal addendum)

이 파일은 모든 역할 runbook 위에 자동으로 얹히는 공통 규칙이다.
`tm-agent runbook install --tool all` 실행 시 자동 배포된다.

---

## P0. Task lifecycle invariant — 절대 위반 금지

조사·분석·코드 변경·검증, 어떤 형태의 작업이든 **종료 header 없이 끝내지 않는다.**
leader가 작업의 종료를 알 수 있는 신호는 이 header뿐이다. header를 전달하는 방법은 두 가지다.

- **`tm-agent reply '<header + 본문>'`**: 정확한 경로. 지정한 task를 닫고, 앱이 보고를 기록하지 못하면
  `report_not_recorded`와 종료 코드 1로 알려 준다. 어디서 실행하든 같다.
- **마지막 응답에 header를 출력**: task capsule의 `[HOW TO REPORT]`가 말하는 방법이다. 앱이 띄운 agent pane에서는
  이것으로 보고가 끝나며 `tm-agent reply`를 따로 실행하지 않아도 된다. 앱이 띄우지 않은 곳에서는 task를 닫지 못한다.
  - native agent pane: task capsule로 시작한 턴의 마지막 답변에 `STATUS:` 줄이 있으면 그 task를 닫는다.
    마지막 응답 전체가 결과로 기록된다. `STATUS:`가 없으면 진행 기록만 남고 task는 열린 채로 있다.
  - terminal agent pane(auto-reply 켜짐)과 headless daemon agent: 화면에서 header를 찾아 task를 고르고,
    마지막 header 줄 아래만 결과로 기록한다.
    열린 task가 여럿이면 다른 task가 닫힐 수 있으므로 `tm-agent reply --task-id <id>`를 쓴다.
  - 출력이 전달되지 않았어도 에이전트는 알 수 없다. 전달 여부를 확인해야 하면 reply를 쓴다.

다음 경우에는 출력만으로는 부족하므로 **반드시 `tm-agent reply`** 를 쓴다.

- 앱이 띄우지 않은 셸이나 프로세스에서 작업할 때
- auto-reply가 꺼져 있을 때(`TERMMESH_AUTO_REPLY=off` 또는 `termmesh.autoReply.enabled = false`)
- task 없이 받은 메시지(`--task` 없는 `send`, broadcast)가 보고를 요구할 때: 닫을 task가 없어 출력한 header는
  leader에게 전달되지 않는다. `STATUS:` 바로 다음 줄에 `TASK: none`을 넣는다. 이 줄이 없으면 열려 있는 다른 task를
  닫을 수 있다
- stateless watcher(`watcher` role)처럼 닫을 task 없이 verdict를 남길 때
- terminal pane이나 headless agent에 열린 task가 여럿일 때

### 종료 순서 (이 순서 고정)

1. **header와 본문을 전달한다.** reply를 쓸 때는 본문 전체를 하나의 따옴표 positional argument로 넘긴다(heredoc 아님):

   ```text
   tm-agent reply 'STATUS: DONE
   ATTEMPT: 1
   FILES: none
   VERIFY: n/a
   NEXT: NONE
   FULL_REPORT: n/a

   <요약/본문>'
   ```

   - 첫 줄은 반드시 `STATUS: DONE`(또는 BLOCKED / NEEDS_REVIEW). TM-PROTOCOL-v1 header 필드는 `STATUS / FILES / VERIFY / NEXT / FULL_REPORT` 5개가 의무다.
   - task capsule이 `ATTEMPT:` 줄을 주면 받은 값 그대로 두 번째 줄에 넣는다. 앱이 그 턴을 시작한 전달의 attempt를 알면 앱의 값이 우선한다.
   - task 없는 메시지에 답할 때는 `ATTEMPT:` 대신 `TASK: none`을 두 번째 줄에 넣는다. 첫 빈 줄 앞에 이 줄이 있으면
     reply는 어떤 task도 닫지 않고 leader에게 전달만 한다(`reply recorded (no task to close)`, 종료 코드 0).
     `--task-id`를 함께 주면 `--task-id`가 우선한다. task capsule에 답할 때는 넣지 않는다.
   - header를 출력할 때도 같은 형식으로 쓰고, 답은 header 아래에 둔다. 일부 pane은 header 아래만 기록하고
     task board는 약 1500자만 보관하므로 결과부터 쓴다.
   - heredoc(`<<'EOF'`)·파이프도 동작하지만(stdin fallback), 위 arg 형식이 가장 안전하다.
   - `TASK: none`이 없는 reply 호출은 동시에 active task를 자동 완료 처리한다. stateless watcher(`watcher` role)는 닫을 task가 없으므로 `--task-id` 없이 호출하면 "no active task" 경고 없이 정상 종료한다(verdict는 alias 파일로 전달). 그 외 역할은 active task가 자동 선택되며, 후보가 여럿이라는 경고가 뜨면 `--task-id <id>`로 지정한다.
2. **(옵션) `tm-agent task done <task_id>`**
   - 명시적 task ID로 완료 보고가 필요할 때만. 일반적으로 1번이 대체한다.
3. **`tm-agent inbox` / `tm-agent msg list`**
   - 받은 후속 지시 확인은 **종료 header 이후**. header 전에 inbox 작업을 하지 않는다.

### 메시지·inbox 호출이 실패할 때

`tm-agent reply`가 **결과를 확인할 수 있는 전달 경로**다. `msg send` / `inbox` / `task *`는
`no_app`·connection reset·non-zero exit로 실패할 수 있다.

피어 호스트에서 실행 중인 에이전트는 앱이 띄울 때 준 route로 리더 Mac에 돌아온다.
`reply`의 보고(`team.report`)·메시지·task 완료가 이 route로 리더에게 도착하고, 앱은
그 에이전트 자신의 team과 이름으로 된 보고만 받는다. 다른 team이나 다른 에이전트
이름으로 보고하면 거절된다. 보고에 적은 결과 파일 경로는 리더 Mac에서 열 수 없으므로
전달되지 않는다: 리더가 받는 것은 reply 본문의 요약(1500자)이다.

리더 쪽 앱이 보고를 거절하거나 받지 못하면 reply는 task를 닫지 않고 `report_not_recorded`와 함께
종료 코드 1로 끝난다. 결과 파일은 이 호스트에만 남는다. 오류가 `forged_*` 같은 거절이면 다시 보내도
결과가 같고, 연결 실패라면 같은 내용으로 한 번 더 reply한다.

실패하면:

- ❌ 재시도 루프를 돌지 않는다. 몇 번을 불러도 결과는 같다.
- ❌ BLOCKED로 보고하지 않는다. 작업이 막힌 게 아니다.
- ✅ 전하려던 내용을 **reply 본문에 담고** 하던 일을 계속한다.

### 금지 패턴 (anti-pattern)

- ❌ `tm-agent msg send` 한 줄만 보내고 종료 — leader 입장에서 task는 여전히 assigned/in-progress.
- ❌ header 없이 본문만 출력하고 종료 — native pane에서도 `STATUS:` 줄이 없으면 task가 닫히지 않는다.
- ❌ 앱이 띄우지 않은 셸, auto-reply가 꺼진 pane에서 header를 출력만 하고 reply 누락 — leader에는 전달 안 됨.
- ❌ 종료 header 전에 `inbox` 폴링 루프 — 새 task가 들어와도 이전 task가 종료되지 않은 채로 컨텍스트가 누적됨.

### 응답이 1000자 초과인 경우

소켓 전송은 1500자 truncate 되므로 상세는 파일로 남긴다. **먼저 고유 파일을 직접 쓰고**,
그 경로를 헤더에 명시한다:

```
~/.term-mesh/results/<team>/<task_id>-full.md   # 권장 이름
FULL_REPORT: <위에서 쓴 그 경로>
```

- ❌ `<agent>-reply.md` / `<agent>-<instance>-reply.md` / `<task_id>.md` 를 FULL_REPORT로 쓰지 말 것.
  이 셋은 `tm-agent reply`가 **제출 내용으로 통째 덮어쓰는 envelope 보존본**이다(append 아님).
  여기에 상세를 먼저 써 두면 뒤이은 reply가 그대로 지운다 — 실제로 ADR 본문이 이렇게 유실됐다.
- 상세 파일이 따로 없으면 `FULL_REPORT: n/a`.

---

## P0. Git 상태 변경 금지 — 절대 위반 금지 (모든 역할 공통)

**위임 task에 명시적 지시가 없으면 git 상태를 바꾸지 않는다.** 코드/문서 변경은 working tree에 그대로 두고, 커밋 시점·메시지·squash는 **leader/사용자가 결정**한다.

### 금지 (명시 요청이 없는 한)
- ❌ `git commit` / `git add -A` / `git add .` / `git push` / `git reset` / `git checkout -- <file>` / `git stash` 등 git 상태·인덱스·히스토리 변경
- ❌ "작업을 끝냈으니 커밋해 두자"는 자체 판단 — task가 "커밋하라"고 명시하지 않았으면 커밋하지 않는다
- ❌ 다른 에이전트/사용자의 변경 revert·overwrite

### 허용
- ✅ 변경을 working tree에 남기고 `tm-agent reply`의 FILES 필드에 경로만 보고 (uncommitted가 정상 — 위반 아님)
- ✅ task에 "커밋하라"/"commit" 명시가 있을 때만: 지시된 파일만 `git add <files>` 후 `git commit` (`git add -A` 금지, `--amend`/force-push/`--no-verify` 금지)
- ✅ task가 branch와 base를 지정하고 "push하고 PR을 열어라"고 명시했을 때만: 그 branch만 push하고 그 base로 PR 생성 (force-push 금지, 다른 branch push 금지)
- ✅ 읽기 전용 git 조회(`git status`, `git diff`, `git log`)

> 이 규칙은 각 역할 runbook보다 우선한다. 과거 일부 runbook이 "reply 전 commit"을 요구했더라도 이 P0가 무효화한다.

---

## 참고

- 페르소나별 본문 포맷(예: explorer `path:line`, security `[SEVERITY][CWE]...`, reviewer `[P0-P3]...`)은 각 역할 runbook을 따른다.
- 공통 헤더 5필드(capsule이 주면 `ATTEMPT` 포함 6줄)는 **모든 페르소나가 동일**. 본문 포맷이 헤더 필드와 중복되면 같은 값을 그대로 채운다.
- `tm-agent runbook install --tool all` 은 이 `_common.md` 를 모든 도구(claude / codex / opencode 등) 프롬프트 디렉터리에 자동 배치한다. 수동 복사 불필요.
