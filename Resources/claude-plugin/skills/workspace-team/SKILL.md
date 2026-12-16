---
name: workspace-team
description: Work with other panes of a term-mesh workspace team through tm-agent. Use when this session runs in a term-mesh pane and the user wants another pane, session, or agent in the same workspace to do some work ("have the kube session do it", "다른 세션이 작업하게 하자", "ask the other pane"), or when a "[term-mesh] This workspace is the term-mesh team" notice appeared. Use tm-agent instead of Claude Code's own cross-session messages for these.
---

# term-mesh workspace team

When the user turns on the team switch on the review board, term-mesh makes the
workspace a team named `ws-<8 hex>`. Its leader and members are the panes the
user chose. Work sent through `tm-agent` gets a task card on the review board,
a status badge on the member's pane, and a result file. Claude Code's own
cross-session messages leave none of these, so do not use them for a pane in
this workspace.

## Check the team

```bash
tm-agent status            # team name, members, their state and tasks
tm-agent recipients        # members with their role (leader or member)
```

If `tm-agent status` answers `Team not found`, the workspace is not a team.
Tell the user that the review board switch is off. Do not create a team
yourself.

A member is named by its agent name (`local-1`, `local-2`, …), not by its pane
title. The `[term-mesh]` notice lists each member with its pane title. If the
user names a pane you cannot match to a member, ask which member it is.

## Leader: hand work to a member

```bash
tm-agent delegate local-2 "<task: goal, context the member lacks, constraints, what to report>"
tm-agent wait --timeout 600 --mode any
```

- The member does not share your context. Put everything it needs in the task.
- `wait` ends when the task settles. A timeout is not success: read the member
  with `tm-agent read local-2` before you decide what to do.
- `tm-agent reports` shows the replies again.

## Member: answer the leader

```bash
tm-agent reply "<result>"
```

Answer every delegated task, including when you could not do it. Say what you
changed, how you checked it, and what remains.

## Limits

- Members of a switch team cannot receive mesh messages (`send --mesh`). Use
  `delegate` or `send`, which type into the member's pane.
- Do not add or remove members, and do not turn the switch on or off. The user
  does that on the review board.
