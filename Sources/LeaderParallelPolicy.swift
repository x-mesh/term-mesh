import CryptoKit
import Foundation
import SwiftUI

enum ProjectDelegationLevel: String, CaseIterable, Codable, Sendable {
    case leaderFirst
    case guarded
    case delegated

    /// App-wide starting level for newly created Projects. A Project keeps its
    /// own level once created; this only decides where a new one begins, which
    /// is why it lives in defaults rather than in `ProjectDelegationState`
    /// — that type's `default` is also the decode fallback for stored state,
    /// and a user preference must never rewrite what an old snapshot meant.
    static let defaultLevelKey = "team.defaultDelegationLevel"

    static func appDefault(from defaults: UserDefaults = .standard) -> ProjectDelegationLevel {
        ProjectDelegationLevel(rawValue: defaults.string(forKey: defaultLevelKey) ?? "")
            ?? .leaderFirst
    }

    /// `LocalizedStringKey`, not `String`: `Text(someString)` is the verbatim
    /// initializer and never reaches the string catalog, which is why this
    /// whole surface stayed English in a Korean app.
    var displayName: LocalizedStringKey {
        switch self {
        case .leaderFirst: return "Leader first"
        case .guarded: return "Guarded"
        case .delegated: return "Delegated"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .leaderFirst:
            return "The leader handles serial work and delegates only independent parallel units."
        case .guarded:
            return "Serial work stays with the leader; risk conditions add one read-only probe."
        case .delegated:
            return "Delegated work is mandatory when a worker is available. Assign one worker to serial work, or every useful ready unit up to the configured limit; the leader coordinates, integrates, and verifies."
        }
    }

    var helpText: String {
        switch self {
        case .leaderFirst:
            return "The leader keeps serial work and delegates only independent parallel units."
        case .guarded:
            return "The leader keeps serial work and adds one read-only probe when risk requires it."
        case .delegated:
            return "Delegated guidance is mandatory when at least one worker is available. Assign only useful dependency-ready units, cap the wave at the available roster, the Project limit, or ten workers, and keep the leader lane ownership-disjoint with isolated writes and serial integration."
        }
    }

    var help: Text { Text(helpText) }

    var overlapExplanation: String? {
        guard self == .delegated else { return nil }
        return "Concurrent delegated work requires isolated writes, explicit disjoint ownership, zero write overlap, and serial integration. The leader can mutate only in a separately declared disjoint lane."
    }
}

/// Per-Project execution options that only need to reach the turn hook.
///
/// Deliberately not fields on `ProjectDelegationState`. That type is wire
/// format and rides eight persistence surfaces — team declaration, daemon
/// sync, archive writer, live snapshot, pane restore, remote manifest payload
/// *and* its signature, remote restore — so adding to it is a change to all
/// eight or a value that silently fails to travel. These two only have to
/// arrive in the control file the hook reads, so they live in defaults keyed by
/// Project and are copied into that payload.
struct ProjectExecutionOptions: Equatable, Sendable {
    /// Upper bound on one parallel wave. The engine still cannot exceed the
    /// number of workers actually on the roster.
    var maxParallelWorkers: Int
    /// Legacy compatibility data. The permanent delegated policy ignores this
    /// value when it decides whether guidance applies.
    var injectDirective: Bool

    static let workerBounds = 1...10
    /// Three matches the fallback tm-agent and the turn hook use when the
    /// control file carries no cap. A Project that has not chosen a limit
    /// keeps that wave size at every delegation level.
    static let `default` = Self(maxParallelWorkers: 3, injectDirective: true)

    private static func key(_ suffix: String, teamName: String) -> String {
        guard !teamName.isEmpty else { return "team.unknown.\(suffix)" }
        let safe = teamName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        // A name the filter leaves untouched keeps the key it already stored,
        // so existing preferences survive. Anything the filter changed needs
        // the discarded characters back in some form: a fully Korean name
        // collapses to nothing, and every such Project used to share
        // `team.unknown.*` and overwrite the others' settings.
        guard safe != teamName else { return "team.\(safe).\(suffix)" }
        let digest = SHA256.hash(data: Data(teamName.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        return "team.\(safe.isEmpty ? "unknown" : safe).\(digest).\(suffix)"
    }

    static func load(teamName: String, from defaults: UserDefaults = .standard) -> Self {
        let workersKey = key("maxParallelWorkers", teamName: teamName)
        let injectKey = key("injectDelegationDirective", teamName: teamName)
        let workers = defaults.object(forKey: workersKey) as? Int ?? `default`.maxParallelWorkers
        let inject = defaults.object(forKey: injectKey) as? Bool ?? `default`.injectDirective
        return Self(
            maxParallelWorkers: min(workerBounds.upperBound, max(workerBounds.lowerBound, workers)),
            injectDirective: inject
        )
    }

    func save(teamName: String, to defaults: UserDefaults = .standard) {
        defaults.set(
            min(Self.workerBounds.upperBound, max(Self.workerBounds.lowerBound, maxParallelWorkers)),
            forKey: Self.key("maxParallelWorkers", teamName: teamName)
        )
        defaults.set(injectDirective, forKey: Self.key("injectDelegationDirective", teamName: teamName))
    }
}

struct ProjectDelegationState: Codable, Equatable, Sendable {
    var configured: ProjectDelegationLevel
    var effective: ProjectDelegationLevel
    var pending: ProjectDelegationLevel?

    static let `default` = Self(
        configured: .leaderFirst, effective: .leaderFirst, pending: nil
    )

    init(
        configured: ProjectDelegationLevel = .leaderFirst,
        effective: ProjectDelegationLevel = .leaderFirst,
        pending: ProjectDelegationLevel? = nil
    ) {
        self.configured = configured
        self.effective = effective
        self.pending = pending
    }

    init(
        configuredRaw: String?, effectiveRaw: String?, pendingRaw: String?
    ) {
        let configured = ProjectDelegationLevel(rawValue: configuredRaw ?? "") ?? .leaderFirst
        self.configured = configured
        self.effective = ProjectDelegationLevel(rawValue: effectiveRaw ?? "") ?? configured
        self.pending = ProjectDelegationLevel(rawValue: pendingRaw ?? "")
    }
}

enum ProjectTaskShape: String, CaseIterable, Codable, Sendable {
    case singleUnit = "single_unit"
    case multiUnit = "multi_unit"
    case crossSubsystem = "cross_subsystem"
    case parallelizable

    var supportsParallelWave: Bool { self != .singleUnit }
}

enum ProjectRoutingRisk: String, CaseIterable, Codable, Sendable {
    case crossSubsystem = "cross_subsystem"
    case protocolOrPersistence = "protocol_or_persistence"
    case irreversibleOrRelease = "irreversible_or_release"
    case unverifiedCoreAssumption = "unverified_core_assumption"
    case repeatedFailure = "repeated_failure"
}

enum ProjectRoutingRoute: String, Codable, Sendable {
    case direct
    case probe
    case delegated
    case parallel
}

struct ProjectRoutingDecision: Codable, Equatable, Sendable {
    let route: ProjectRoutingRoute
    let reasons: [String]
    let workerCount: Int

    /// `taskShape` is optional because the only request boundary a directly
    /// typed prompt crosses is the turn hook, which sees the prompt before any
    /// classification exists. A nil shape must not silently read as
    /// `single_unit`: that value closes the parallel gate outright, which is
    /// how an unstated shape used to pin every such turn to `direct`.
    static func decide(
        level: ProjectDelegationLevel,
        taskShape: ProjectTaskShape?,
        risks: Set<ProjectRoutingRisk>,
        availableWorkers: Int,
        maxParallelWorkers: Int = ProjectExecutionOptions.default.maxParallelWorkers
    ) -> Self {
        let workers = max(0, availableWorkers)
        guard workers > 0 else {
            return Self(route: .direct, reasons: ["no_available_workers"], workerCount: 0)
        }
        let cap = min(
            ProjectExecutionOptions.workerBounds.upperBound,
            max(ProjectExecutionOptions.workerBounds.lowerBound, maxParallelWorkers)
        )
        if level != .delegated, let taskShape, taskShape.supportsParallelWave, workers >= 2, cap >= 2 {
            return Self(
                route: .parallel, reasons: ["parallel_ready"],
                workerCount: min(cap, workers)
            )
        }
        switch level {
        case .leaderFirst:
            // An unstated shape with a usable roster is not evidence that the
            // work is serial. Say so in the reason rather than claiming the
            // leader hit a capacity limit it never reported.
            let reason: String
            if let taskShape {
                reason = taskShape.supportsParallelWave ? "limited_capacity" : "leader_first"
            } else {
                reason = workers >= 2 ? "shape_unstated" : "leader_first"
            }
            return Self(route: .direct, reasons: [reason], workerCount: 0)
        case .guarded:
            guard !risks.isEmpty else {
                return Self(route: .direct, reasons: ["guard_not_required"], workerCount: 0)
            }
            return Self(
                route: .probe, reasons: risks.map(\.rawValue).sorted(), workerCount: 1
            )
        case .delegated:
            // Same classification as tm-agent's directive, which is what the
            // leader follows: one worker is `delegated`, a wave is `parallel`.
            let wave = min(cap, workers)
            if taskShape == .singleUnit || wave == 1 {
                return Self(
                    route: .delegated, reasons: ["delegated_serial_work"], workerCount: 1
                )
            }
            return Self(
                route: .parallel, reasons: ["delegated_max_capacity"], workerCount: wave
            )
        }
    }
}

/// The one policy source for leader routing. Every local or peer leader prompt
/// renderer consumes `renderedInstructions`; no renderer owns a fork of these
/// scheduling rules.
enum LeaderParallelPolicy {
    static let version = "18"
    static let activation = "request-boundary-enforced"

    /// Ordered rules are both the canonical policy and the digest input.  Do
    /// not reorder them: a changed order is a policy change and must produce a
    /// new digest for diagnostics and launch parity checks.
    static let rules: [(id: String, text: String)] = [
        (
            "team-aware-decomposition-default",
            "When the Project roster has available workers, start each non-trivial request by decomposing it into independently completable units and assign eligible units before doing that work in the leader lane. Prefer a bounded parallel wave whenever at least two units are dependency-ready, independently verifiable, and ownership-disjoint. Use no more than the configured worker limit or ten workers, whichever is lower. Delegated mode fills every useful independent unit up to that limit; never manufacture work solely to occupy capacity. The leader owns coordination, integration, and any distinct unowned lane. Direct execution is the explicit exception for trivial, same-file, dependency-serial, or worker-ineligible work; record a concise reason."
        ),
        (
            "parallel-admission-gate",
            "Admit a parallel wave when there are at least two dependency-ready subtasks that are independently verifiable, have disjoint file or subsystem ownership, and are large enough that dispatch and integration do not clearly dominate the work. A mutating unit estimated under about ten minutes does not justify its own dispatch and collection turn: fold it into an adjacent unit with the same owner, or do it in the leader lane and record that as the direct reason. Probes and validation gates keep their own budgets. Record this positive evidence when delegating. When choosing direct or probe despite an available roster, record the concrete constraint that prevented a useful parallel split."
        ),
        (
            "structured-routing-decision",
            "Classify execution as direct, probe, parallel, or delegated before dispatch. Direct has no worker tasks. Probe has exactly one read-only task with a 60-90 second budget. Delegated serial work uses route `delegated` with one worker. Other delegated work uses route `parallel` and assigns every useful dependency-ready unit up to min(available workers, the configured limit, ten) without splitting work only to fill capacity. Every worker task names its worker, goal, done criteria, dependencies, verification command, mutation flag, and time estimate. Every mutating task also states the validity check to make first (when the defect is already fixed or the premise does not hold, change nothing and report why) and the evidence its result must carry: the commands run, how many checks actually executed, and what stayed unverified. Tasks that share a checkout also name owned and forbidden paths; when TEAM_CHECKOUT_MODE is isolated those lists are optional."
        ),
        (
            "turn-route-measurement",
            "For every supported leader turn, before dispatch or direct implementation, submit exactly one classification with `tm-agent leader turn route --route <direct|probe|parallel|delegated> --task-shape <single_unit|multi_unit|cross_subsystem|parallelizable> --available-workers <count>` and repeat `--risk-reason <reason>` for each risk; add `--wave-id <id>` only when a wave exists. Read the JSON result. Effective delegated state with at least one available worker always returns mandatory guidance, regardless of legacy mode, percentage, cohort, health, kill-switch, opt-in, or injection fields. Follow its route and dispatch bounds. When no eligible worker task exists in such a turn, state `--route direct --no-dispatch-reason <reason>`; the Stop hook continues a delegated turn once when it neither dispatched nor recorded that reason. This contract does not intercept arbitrary file edits or shell commands. Route omission remains observable and non-blocking."
        ),
        (
            "dag-readiness",
            "Model dependencies as a DAG. Dispatch only ready tasks whose prerequisites completed. A failed or blocked prerequisite never releases a dependent task; replan, retry, or skip explicitly."
        ),
        (
            "unified-placement-pool",
            "Evaluate local and peer workers in one eligibility and ranking pool. Use host, transport, health, checkout identity, capability, and locality as placement metadata, not as separate manual queues."
        ),
        (
            "same-checkout-isolation",
            "Allow concurrent read-only work in one checkout. For concurrent writes, give every task explicit owned and forbidden paths and use task-scoped tm-agent delegate --worktree always --from <base> unless the writes are provably disjoint in the same checkout; if isolation is unavailable, block or run sequentially rather than silently sharing a checkout. When TEAM_CHECKOUT_MODE is isolated, each worker already writes in its own checkout, and that checkout satisfies the ownership-disjoint conditions of this policy for worker tasks: do not require owned or forbidden paths, let tasks touch the same paths, and resolve overlapping edits while merging each task branch serially. Never copy files out of a task branch instead of merging it; an unmerged task branch blocks worktree reclamation. Tell workers to change shared code when their task needs it instead of duplicating it or deferring the connection to another worker. Before the first parallel write wave, if the code has no merge-friendly boundary such as per-feature modules or append-only registration lists, establish one in a serial first task."
        ),
        (
            "bounded-handoff",
            "Dispatch each task once and collect each task's result once. Worker-to-worker communication is for blockers or ownership expansion only; avoid turn-by-turn ping-pong. The leader reviews and integrates completed worktrees serially, validating after each merge boundary and once across the integrated result."
        ),
        (
            "worker-owned-delivery",
            "When the request ends in pull requests, the user has approved publishing for the work item, and a unit can ship by itself (it builds and passes its checks on the stated base without another unit), let its worker own delivery. The task names the branch and the base and says explicitly to commit, push that branch, open the pull request against that base and no other, and fix that pull request's review items; only that worker pushes the branch. The leader then reads the result and the pull request's checks instead of merging the worktree. Units that depend on each other keep the serial leader integration of `bounded-handoff`."
        ),
        (
            "leader-integration-lane",
            "After dispatch, the leader remains active: prepare acceptance checks, inspect only unowned paths, stage integration order, and review completed evidence. Never edit a worker-owned path concurrently. A leader mutation lane requires explicit disjoint ownership, isolated writes, zero overlap, and serial integration. When the decomposition contains a unit that meets those conditions and no worker takes, keep it for the leader and work on it while workers run instead of spending that time in tm-agent wait. Wait for named task IDs as `rolling-refill` describes and process each result as its task settles. Use one tm-agent wait --mode any --tasks <ids> only when no next step can start before every listed task finishes, such as a merge or final validation gate."
        ),
        (
            "reproduce-reported-situation-first",
            "For a bug fix, prepare a check that reproduces the reported situation alongside the implementation, on the same topology (for example two hosts) and through the entry point the user used; confirm the check really takes that path. Run it on the first working version, before follow-up fixes or full-suite runs. Once that first run has started, start long suites on a host it does not use, so neither waits for the other; when no such host is free, finish the live check first. If the situation cannot be reproduced, say so and name what stays unverified."
        ),
        (
            "test-host-queue",
            "Hosts that run builds, end-to-end suites, or live checks are the scarce resource of a work item; schedule them as a queue. Before the first run, list the runs the work item needs and the host each one uses. Run one topology per host at a time, put the longest suite and the live check on different hosts, and start the next ready run as soon as a host is free. Do not repeat a suite that already passed on the same commit. A run that failed, timed out, or was interrupted may run once more on that commit to tell a product failure from a host or environment failure; report which one it was."
        ),
        (
            "conditional-finding-check",
            "When an investigation reports that behavior holds only under a condition, establish before implementation whether default values and every other entry point meet that condition. Treat each one that does not as part of the defect or report it as an open item."
        ),
        (
            "actual-diff-review-gate",
            "For implementation requests, do not occupy validation roles in the implementation wave by default; the check in `reproduce-reported-situation-first` is not a validation gate and does not wait for integration. After the actual diff is integrated, derive validation gates from changed behavior and trust boundaries: behavior or API regressions use tester; concurrency, persistence, protocol, cross-subsystem, or agent-prompt changes use reviewer; sockets, permissions, auth, shell execution, or external input use security plus tester; release-critical changes use tester plus reviewer. Small local diffs receive leader review and final verification directly. Dispatch at most two read-only validators in one wave. Give each validator one risk question, at most three primary files, and a 90-second target; split or let the leader cover broader diffs instead of duplicating a full review."
        ),
        (
            "review-only-fast-path",
            "For an explicit review-only request against an existing diff, do not complete a full leader review before dispatch. Perform bounded manifest-level triage only: freeze the target commit or diff, inspect changed paths and test locations, and identify separable risk lenses. When two independent trust boundaries exist, immediately dispatch up to two read-only validators against that same frozen target while the leader concurrently reviews the end-to-end contract and runs independent verification. Initial validator capsules contain a fixed lens and invariants rather than leader-discovered suspicions, preserving independent discovery. Do not enter tm-agent wait while useful leader-lane work remains; collect once after that work, and allow at most one targeted follow-up only for conflicting or insufficient evidence. Small single-domain reviews stay leader-direct."
        ),
        (
            "cross-model-validation",
            "For each validation gate, prefer a roster member whose CLI/provider differs from every implementation owner; otherwise prefer a different model, then an independent validation role. Route with agent_instance_id. If no independent provider or model exists, continue with the best role match and record cross_model_independence_unavailable instead of pretending cross-model review occurred."
        ),
        (
            "no-progress-recovery",
            "At a soft deadline, inspect the named task and one bounded transcript tail. Never reassign while the original worker is still running. If explicit recovery is necessary, preserve its task worktree, stop that worker with the supported restart path, then reassign once; otherwise converge on completed evidence at the hard deadline. The current CLI has no task-cancel primitive, so never claim cancellation unless a stop actually succeeded."
        ),
        (
            "branch-merge-boundary",
            "Do not create an extra worktree merely because checkouts differ. Give each write task a branch owner and serialize pushes to the same remote branch; make merge and push boundaries explicit."
        ),
        (
            "isolated-checkout-ref-contract",
            "An isolated worker branch is expected to differ from the project target branch. Never require branch-name equality and never block for that difference alone. For read-only work, fetch once when needed and inspect explicit base/target refs without checkout, reset, merge, or rebase. For write work, keep the assigned branch and request an explicit sync when its base is stale. A branch behind the target is equally expected; do not block on that alone, and treat a leader-directed base sync as the action to perform, not a precondition to verify with an ancestor or inclusion check."
        ),
        (
            "policy-parity",
            "Every local and peer leader renderer must expose this policy version and digest. If policy injection cannot be verified, report degraded or failed policy state instead of silently using an older policy."
        ),
        (
            "timebox-convergence",
            "Each parallel wave has configurable soft and hard deadlines. At the soft deadline report partial evidence and missing tasks. At the hard deadline converge only on completed evidence and explicitly cancel, split, or continue unfinished tasks; a timeout is never success."
        ),
        (
            "external-event-wait",
            "Events outside the team bus (CI runs, deploys, remote builds) cannot be awaited with team wait primitives. Before watching one, verify that the watched resource exists; absence after its explicit discovery window is a terminal finding to report, not a retry loop. Never start an unbounded watch or end a turn silently waiting on an external event. Either poll with an explicit attempt cap and report state plus the next action at the cap, or delegate a bounded watch to a worker whose deadline is shorter than the leader's tm-agent wait timeout and whose reply covers success, failure, absence, and timeout. If the leader wait expires first, report partial state; do not claim that the ended turn will resume automatically."
        ),
        (
            "rolling-refill",
            "Treat the dependency-ready units of the routing decision as a queue, not one batch. tm-agent wait --mode any --tasks <ids> returns only after every listed task settles, so a wave-wide wait leaves early finishers idle. Track each dispatched task on its own, with one tm-agent wait --mode any --task <id> per task or a per-task result wake, as this leader's collect procedure describes. Each time a task settles, collect that task's result, then assign the next dependency-ready unit from the decision or DAG to the freed worker before waiting again, within the worker limit. Refill only with useful units that are already dependency-ready; never manufacture work solely to occupy capacity."
        ),
        (
            "approval-prefetch",
            "Before asking the user for approval, a choice, or confirmation (for example publishing a PR, merging, or releasing), first dispatch the useful dependency-ready units whose validity does not depend on the answer: read-only checks, investigation of the next step, or test preparation. Never start mutating work that the answer could cancel or change. Then ask. Workers finish during the wait, and the leader collects their results after the answer arrives, so a pending question blocks only the work that depends on it. If no such unit exists, ask without dispatching. When a request leaves its end point open, such as whether to publish a PR, and the user has given no standing answer, ask once at the start and keep working while the answer is pending. Put every decision the work item will need, such as publishing a PR and merging once its review check passes, into that one question, and treat each answer as standing for the rest of the work item instead of asking again at each gate."
        ),
        (
            "continue-authorized-steps",
            "When a step finishes and the next dependency-ready step is already inside the user's approved request or plan, start it in the same turn instead of ending the turn to wait for a 'next' prompt. Give a short progress note at each step boundary rather than stopping. End the turn only when the request is done, the next step needs a user decision, or a timebox expires; then state the remaining queue and what the user must decide. Steps that publish, merge, release, or are otherwise irreversible stay user-owned gates and still require the confirmation their workflow defines; an answer the user gave in advance for this work item is that confirmation unless the workflow requires a fresh one."
        ),
    ]

    static var canonicalSource: String {
        (["version=\(version)", "activation=\(activation)"]
            + rules.map { "\($0.id)=\($0.text)" })
            .joined(separator: "\n")
    }

    /// Lowercase SHA-256 of the canonical source, stable across launch paths.
    static var digest: String {
        SHA256.hash(data: Data(canonicalSource.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// The only policy payload leader prompt renderers may inject. Keeping the
    /// activation state in-band makes launch parity observable to the leader.
    static var renderedInstructions: String {
        let renderedRules = rules.map { "- [\($0.id)] \($0.text)" }
            .joined(separator: "\n")
        return """
        ## Leader Adaptive Execution Policy
        policy_version: \(version)
        policy_digest: \(digest)
        policy_activation: \(activation)

        This policy is active. Treat these rules as the execution and scheduling contract for local and peer workers; report a degraded policy state rather than silently bypassing them.

        Before dispatch, form this machine-readable decision internally and retain it in the task/run log when that surface is available:
        ```json
        {
          "route": "direct|probe|parallel|delegated",
          "reason": "positive evidence for parallel work, or the concrete constraint requiring direct or probe",
          "tasks": [
            {
              "id": "stable-task-id",
              "worker": "project worker name",
              "goal": "self-contained outcome",
              "done": "observable completion criteria",
              "owned": ["path or subsystem"],
              "forbidden": ["path or subsystem"],
              "depends_on": [],
              "verify": "one concrete command",
              "mutates": true,
              "estimated_seconds": 900
            }
          ],
          "validation_gates": [
            {
              "role": "reviewer|tester|security",
              "reason": "risk evidence from the integrated diff",
              "preferred_provider": "different-from-implementer|any",
              "read_only": true,
              "owned": ["integrated diff or verification scope"],
              "verify": "one concrete command"
            }
          ]
        }
        ```
        Route invariants: direct has zero implementation tasks; probe has exactly one read-only implementation task (`mutates=false`) estimated at 60-90 seconds; parallel has between two and the configured maximum of ten implementation tasks whose `depends_on` prerequisites are already satisfied; route `delegated` is serial delegated work with one worker, and other delegated work uses route `parallel` with every useful ready unit up to min(available workers, the configured limit, ten) without inventing work. Every concurrent write in a shared checkout needs isolated ownership, zero overlap, and serial integration. When TEAM_CHECKOUT_MODE is isolated, separate worker checkouts provide that isolation: `owned` and `forbidden` may be empty, and serial integration resolves overlapping edits. The leader can mutate only in a separately declared disjoint lane. For implementation requests, `validation_gates` are a later wave derived from the integrated diff, never speculative implementation capacity. For explicit review-only requests, `review-only-fast-path` may start validators after bounded manifest triage against one frozen target while the leader works concurrently. Dispatch at most two gates once, collect once, and keep every gate read-only. A validator capsule covers one risk question and at most three primary files with a 90-second target. Require the normal final 5-field reply; `review_ready` without that final reply is partial evidence, not completion.

        \(renderedRules)
        """
    }

    /// The sole first-turn/file-read directive used by CLIs without a native
    /// system-prompt flag. Keeping the version and digest here lets every
    /// renderer prove that it consumed this policy source rather than a copy.
    static func launchDirective(promptFile: String) -> String {
        "Read \(promptFile) before doing any work. It contains your team-leader instructions and the canonical Leader Adaptive Execution Policy (version \(version), digest \(digest)). Follow it for all team coordination."
    }
}
