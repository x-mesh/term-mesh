import CryptoKit
import Foundation

enum ProjectSourceKind: String, Codable, CaseIterable {
    case clone
    case existingFolder
    case empty
}

enum ProjectLocationSettings {
    static let localProjectsRootKey = "termMesh.localProjectsRoot"
    static let defaultLocalProjectsRoot = "~/work/project"
    static let repositorySearchRootsKey = "termMesh.repositorySearchRoots"

    static var localProjectsRoot: String {
        let saved = UserDefaults.standard.string(forKey: localProjectsRootKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultLocalProjectsRoot : saved
    }

    static func expandedLocalProjectsRoot() -> String {
        (localProjectsRoot as NSString).expandingTildeInPath
    }

    /// Where to look for repositories this machine has already cloned.
    ///
    /// Kept apart from `localProjectsRoot`, which answers a different
    /// question — where a *new* project should be put. Using one setting for
    /// both meant that pointing new projects at a fresh directory also hid
    /// every checkout living anywhere else, and the suggestion list quietly
    /// shrank to whatever happened to be open.
    ///
    /// One path per line. Empty falls back to the project root, which is what
    /// this did before the split.
    static var repositorySearchRoots: [String] {
        let saved = UserDefaults.standard.string(forKey: repositorySearchRootsKey) ?? ""
        let entries = saved
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let roots = entries.isEmpty ? [localProjectsRoot] : entries
        var seen = Set<String>()
        return roots
            .map { ($0 as NSString).expandingTildeInPath }
            .filter { seen.insert($0).inserted }
    }
}

/// Getting a project, and each agent's own copy of it, onto another machine.
///
/// Agents that share one checkout collide in every way that matters: they
/// overwrite each other's files, they are on one branch between them, and
/// their tool state — settings, caches, installed dependencies — is one set of
/// files with several writers.
///
/// Each agent gets a Git worktree. That gives every worker its own index,
/// branch and working files while downloading the repository only once.
/// Branch names and paths are unique even when a preset repeats a role.
enum PeerProjectBootstrap {
    enum DeletionError: LocalizedError {
        case unsafePath(String)

        var errorDescription: String? {
            switch self {
            case .unsafePath(let path):
                return "Refusing to delete unsafe remote path: \(path)"
            }
        }
    }

    struct Plan: Equatable {
        /// The project's own copy, `<root>/<name>`.
        var primaryPath: String
        /// Per agent, the directory it works in and the branch it starts on.
        var agentCheckouts: [(agent: String, path: String, branch: String)]

        static func == (lhs: Plan, rhs: Plan) -> Bool {
            lhs.primaryPath == rhs.primaryPath
                && lhs.agentCheckouts.map(\.path) == rhs.agentCheckouts.map(\.path)
                && lhs.agentCheckouts.map(\.branch) == rhs.agentCheckouts.map(\.branch)
        }
    }

    /// One machine/path participating in a project creation transaction.
    ///
    /// The source checkout, leader checkout and agent checkouts may live on
    /// different machines. Grouping them before any command runs lets the
    /// caller prepare every destination first and launch panes only after the
    /// whole filesystem transaction succeeds.
    struct Placement: Equatable {
        var hostKey: String?
        var projectPath: String
        var agentIndices: [Int]
        var includesLeader: Bool
        var isSource: Bool
    }

    enum PlacementError: LocalizedError, Equatable {
        case missingProjectPath(hostKey: String)

        var errorDescription: String? {
            switch self {
            case .missingProjectPath(let hostKey):
                return "Choose a project folder for \(hostKey)."
            }
        }
    }

    /// Resolve the source, leader and member choices into checkout groups.
    ///
    /// `additionalRemoteProjectPath` supplies the host convention for a peer
    /// that is not the Project machine. A row's explicit directory wins over
    /// that convention. Groups are keyed by both host and project path so two
    /// agents deliberately pointed at different copies on one host remain
    /// different transactions.
    static func placements(
        source: ProjectSource,
        rows: [TeamAgentRow],
        leaderHostKey: String?,
        localProjectsRoot: String,
        additionalRemoteProjectPath: (String) -> String?
    ) throws -> [Placement] {
        let projectName = URL(fileURLWithPath: source.projectPath).lastPathComponent
        var result: [Placement] = []

        func normalized(_ path: String) -> String {
            (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .standardizingPath
        }

        func path(
            for hostKey: String?,
            preferred: String? = nil
        ) throws -> String {
            if let preferred {
                let value = normalized(preferred)
                if !value.isEmpty && value != "." { return value }
            }
            if hostKey == source.hostKey {
                return normalized(source.projectPath)
            }
            if hostKey == nil {
                return normalized(
                    (localProjectsRoot as NSString).appendingPathComponent(projectName)
                )
            }
            guard let hostKey,
                  let predicted = additionalRemoteProjectPath(hostKey),
                  !normalized(predicted).isEmpty,
                  normalized(predicted) != "."
            else {
                throw PlacementError.missingProjectPath(hostKey: hostKey ?? "This Mac")
            }
            return normalized(predicted)
        }

        func merge(
            hostKey: String?,
            projectPath: String,
            agentIndex: Int? = nil,
            includesLeader: Bool = false,
            isSource: Bool = false
        ) {
            if let index = result.firstIndex(where: {
                $0.hostKey == hostKey && $0.projectPath == projectPath
            }) {
                if let agentIndex { result[index].agentIndices.append(agentIndex) }
                result[index].includesLeader = result[index].includesLeader || includesLeader
                result[index].isSource = result[index].isSource || isSource
                return
            }
            result.append(Placement(
                hostKey: hostKey,
                projectPath: projectPath,
                agentIndices: agentIndex.map { [$0] } ?? [],
                includesLeader: includesLeader,
                isSource: isSource
            ))
        }

        let sourcePath = try path(for: source.hostKey, preferred: source.projectPath)
        merge(
            hostKey: source.hostKey,
            projectPath: sourcePath,
            includesLeader: leaderHostKey == source.hostKey,
            isSource: true
        )

        for (index, row) in rows.enumerated() {
            let projectPath = try path(
                for: row.hostKey,
                preferred: row.hostDirectory
            )
            merge(
                hostKey: row.hostKey,
                projectPath: projectPath,
                agentIndex: index
            )
        }

        if leaderHostKey != source.hostKey {
            merge(
                hostKey: leaderHostKey,
                projectPath: try path(for: leaderHostKey),
                includesLeader: true
            )
        }
        return result
    }

    /// A per-creation suffix for agent checkouts: the date it happened and
    /// enough randomness to never repeat.
    ///
    /// Without it, every run of the same project names the same directories
    /// (`demo-executor`), and the idempotent bootstrap script happily adopts
    /// whatever already sits at that path — a previous run's leftovers, or an
    /// unrelated folder that merely has a `.git`. A checkout is an agent
    /// instance's temporary station, so its name carries the instance, not
    /// just the role. One tag per creation transaction, shared by every
    /// machine in it: retries of the same plan stay idempotent, distinct
    /// creations never collide.
    static func makeInstanceTag(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyMMdd"
        formatter.timeZone = TimeZone.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let random = (0..<4).map { _ in
            "0123456789abcdef".randomElement().map(String.init) ?? "0"
        }.joined()
        return "\(formatter.string(from: now))-\(random)"
    }

    // MARK: - One tag per attempt, or one per transaction

    /// The tag an in-flight creation is using, keyed by what the user is
    /// creating.
    ///
    /// A fresh tag per *creation* is right; a fresh tag per *attempt* is not.
    /// `prepareCheckouts` minted one on every call, so pressing Create again
    /// after a mid-transaction failure named a whole new set of checkouts —
    /// `demo-executor-260730-a1b2`, then `-c3d4`, then `-e5f6` — while the
    /// previous ones stayed on disk as worktrees and branches nothing would
    /// ever adopt. The bootstrap script is idempotent by construction, so
    /// reusing the tag makes a retry resume the same transaction instead of
    /// starting a parallel one.
    ///
    /// Held until the creation succeeds (`finishTransaction`), not for the
    /// process's lifetime: a later, deliberate re-creation of the same project
    /// must not adopt this one's leftovers, which is the hazard the random tag
    /// exists to prevent in the first place.
    private static let transactionLock = NSLock()
    private static var transactionTags: [String: String] = [:]

    /// The key is the project as the user identified it: two projects of the
    /// same name in different folders are two transactions.
    static func transactionKey(name: String, sourcePath: String) -> String {
        let path = (sourcePath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .standardizingPath
        return "\(name.trimmingCharacters(in: .whitespacesAndNewlines))\u{1}\(path)"
    }

    /// The tag for this transaction, minted once and reused by every retry.
    static func instanceTag(forTransaction key: String) -> String {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        if let existing = transactionTags[key] { return existing }
        let tag = makeInstanceTag()
        transactionTags[key] = tag
        return tag
    }

    /// The creation finished — the next one is a new transaction. Also called
    /// after a rollback that reclaimed everything, so a retry starts clean.
    static func finishTransaction(_ key: String) {
        transactionLock.lock()
        transactionTags.removeValue(forKey: key)
        transactionLock.unlock()
    }

    // MARK: - Undoing one placement

    /// Whether a placement can be prepared at all without a repository to
    /// clone from.
    ///
    /// An existing folder is a promise about *one* machine. Placed on any
    /// other, `script` reduces to `test -d <path>` — it neither copies the
    /// project nor checks that what is already there is the same project, so a
    /// predicted path that happens to exist starts agents in an unrelated
    /// directory that merely has the right name. There is nothing to compare
    /// against either: the whole premise is that no Git URL was given, so the
    /// two sides share no identity a check could match. Refusing is the only
    /// answer that cannot be silently wrong.
    static func requiresRepositoryURL(
        placement: Placement,
        sourceKind: ProjectSourceKind,
        gitURL: String
    ) -> Bool {
        guard gitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return sourceKind == .existingFolder && !placement.isSource
    }

    /// Take back what this transaction's checkouts added to one machine.
    ///
    /// Only the agent worktrees and branches carrying `instanceTag`, which no
    /// other run can have written: the tag is minted per transaction and
    /// appears in both the directory name and the branch. The primary checkout
    /// is deliberately left alone — it is the one artifact that may have been
    /// there before, `script` already rolls back its own primary when it is the
    /// step that fails, and a leftover clone costs disk while a wrongly deleted
    /// project folder costs the project. What accumulates across retries is
    /// worktrees and branches, and that is exactly what this reclaims.
    static func cleanupScript(for plan: Plan, instanceTag: String) -> String? {
        let tag = instanceTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return nil }
        let owned = plan.agentCheckouts.filter {
            $0.path != plan.primaryPath && $0.branch.contains(tag) && $0.path.contains(tag)
        }
        guard !owned.isEmpty else { return nil }
        let primary = quote(plan.primaryPath)
        var steps = owned.reversed().map { checkout -> String in
            let path = quote(checkout.path)
            let branch = quote(checkout.branch)
            return "git -C \(primary) worktree remove --force \(path) >/dev/null 2>&1 "
                + "|| rm -rf -- \(path); "
                + "git -C \(primary) branch -D \(branch) >/dev/null 2>&1 || true"
        }
        steps.append("git -C \(primary) worktree prune >/dev/null 2>&1 || true")
        // No `set -e`: a rollback that stops halfway leaves more behind than
        // one that tries every step.
        return steps.joined(separator: "; ")
    }

    /// Best effort, and deliberately so: the usual reason a placement failed is
    /// that the machine after it went away, and the machine before it may have
    /// gone with it. A rollback that cannot reach a host reports that and
    /// leaves the transaction tag in place, so the retry adopts those same
    /// checkouts rather than minting another set beside them.
    @discardableResult
    static func cleanup(
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        plan: Plan,
        instanceTag: String,
        environment: [String: String] = [:],
        timeoutSeconds: TimeInterval = 120
    ) async -> Bool {
        guard let script = cleanupScript(for: plan, instanceTag: instanceTag) else {
            return true
        }
        let assignments = PeerHostEnvironment.inlineAssignments(environment)
        let prefixed = assignments.isEmpty ? script : "export \(assignments) && \(script)"
        do {
            try await PeerHostReadinessChecker.runScript(
                sshTarget: sshTarget,
                port: port,
                identityFile: identityFile,
                script: prefixed,
                timeoutSeconds: timeoutSeconds
            )
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func cleanupLocal(
        plan: Plan,
        instanceTag: String,
        timeoutSeconds: TimeInterval = 120
    ) async -> Bool {
        guard let script = cleanupScript(for: plan, instanceTag: instanceTag) else {
            return true
        }
        do {
            try await runLocalScript(script, timeoutSeconds: timeoutSeconds)
            return true
        } catch {
            return false
        }
    }

    /// Where everything goes, without touching the machine.
    ///
    /// Separated from doing it so the paths can be shown before anything is
    /// created, and asserted in a test without an ssh connection.
    ///
    /// `instanceTag` (see `makeInstanceTag`) suffixes every agent checkout
    /// and branch. nil keeps the legacy role-only names — for previews and
    /// tests; real creations should always pass one.
    static func plan(
        projectRoot: String,
        projectName: String,
        agents: [String],
        isolateAgents: Bool,
        instanceTag: String? = nil
    ) -> Plan {
        let root = (projectRoot as NSString).standardizingPath
        let primary = (root as NSString).appendingPathComponent(projectName)
        guard isolateAgents else {
            // Everyone in the project's own copy. Honest when the work is
            // sequential or read-only, and the collision above when it is not.
            return Plan(
                primaryPath: primary,
                agentCheckouts: agents.map { (agent: $0, path: primary, branch: "") }
            )
        }
        var occurrences: [String: Int] = [:]
        return Plan(
            primaryPath: primary,
            agentCheckouts: agents.map { agent in
                let count = (occurrences[agent] ?? 0) + 1
                occurrences[agent] = count
                var suffix = count == 1 ? agent : "\(agent)-\(count)"
                if let instanceTag, !instanceTag.isEmpty {
                    suffix = "\(suffix)-\(instanceTag)"
                }
                return (
                    agent: agent,
                    path: (root as NSString).appendingPathComponent("\(projectName)-\(suffix)"),
                    branch: "agent/\(suffix)"
                )
            }
        )
    }

    /// The shell script that realises a plan, or nil when there is nothing to
    /// do because the project is a plain directory with no isolation asked for.
    ///
    /// Every step is conditional on its result not already being there, so
    /// running it twice is running it once. Artifacts created by this run are
    /// marked as they commit; the EXIT trap removes only those artifacts, in
    /// reverse order, when a later setup step fails.
    /// One directory this run brought into existence, on the machine that
    /// holds it. `nil` host is this Mac, matching `Placement.hostKey`.
    struct CreatedPath: Hashable {
        let hostKey: String?
        let path: String
    }

    /// What a successful run of `plan` made on `hostKey`. Agents that share the
    /// primary name it as their checkout, and only `primaryOwned` says whether
    /// that folder is the run's or the user's.
    static func createdPaths(hostKey: String?, plan: Plan, primaryOwned: Bool) -> Set<CreatedPath> {
        var paths = Set(plan.agentCheckouts.map(\.path).filter { $0 != plan.primaryPath })
        if primaryOwned { paths.insert(plan.primaryPath) }
        return Set(paths.map { CreatedPath(hostKey: hostKey, path: $0) })
    }

    /// How the setup script reports what it actually created, and how the
    /// Swift side reads that answer back out of the run's stdout.
    static let primaryOwnedMarkerPrefix = "tm-primary-owned="

    /// Did the run that produced this output create the primary checkout?
    ///
    /// Absent marker means no: a script that never ran, or one from a build
    /// that predates the marker, must not license a delete.
    static func primaryOwned(inScriptOutput output: String) -> Bool {
        output
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(primaryOwnedMarkerPrefix) }
            .map { $0.dropFirst(primaryOwnedMarkerPrefix.count) == "1" }
            ?? false
    }

    static let baseCommitMarkerPrefix = "tm-base-commit="
    static let checkoutCommitMarkerPrefix = "tm-checkout-commit="
    static let backupRefMarkerPrefix = "tm-backup-ref="
    static let backupStashMarkerPrefix = "tm-backup-stash="

    static let workAtRiskMarkerPrefix = "tm-needs-decision="
    static let keptChangesMarkerPrefix = "tm-kept-changes="

    /// Work in the leader's primary that `align` would lose and a backup can
    /// save. The raw value is what the script prints.
    enum WorkAtRisk: String, CaseIterable {
        case changes, commits, branch

        var description: String {
            switch self {
            case .changes: "uncommitted or untracked changes"
            case .commits: "commits that are not on origin"
            case .branch: "a local branch that does not fast-forward to origin"
            }
        }
    }

    /// What a refused `align` said a backup could save. Empty for every other
    /// failure, including a refusal that a backup does not resolve.
    static func workAtRisk(in error: Error) -> [WorkAtRisk] {
        let output: String
        switch error {
        case ProjectBootstrapError.commandFailed(let message): output = message
        case PeerHostReadinessError.sshFailed(let detail): output = detail
        default: return []
        }
        let codes = output
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(workAtRiskMarkerPrefix) }?
            .dropFirst(workAtRiskMarkerPrefix.count)
            .split(separator: " ") ?? []
        return codes.compactMap { WorkAtRisk(rawValue: String($0)) }
    }

    /// What a setup run may do to a primary checkout that was already there.
    enum PrimaryPolicy: Equatable {
        /// Its branch, HEAD, index and files stay as they are.
        case keep
        /// Move it to the tip of the project's branch on origin, and refuse
        /// when that would lose work.
        case align
        /// As `align`, but save the work that would be lost first.
        case alignAfterBackup
    }

    /// What a setup run reported about the machine it ran on.
    struct Outcome: Equatable {
        var primaryOwned = false
        /// The commit agent worktrees start from. Under `keep` with a
        /// requested base it is that commit, and the primary stays wherever
        /// it was; only the `align` policies leave the primary on it. nil
        /// when the run had no repository URL, or the primary has no commit
        /// yet.
        var baseCommit: String?
        /// The commit each checkout was on when the run succeeded, by the path
        /// the plan gives it. Read from the checkout itself, so a worktree
        /// adopted from an earlier attempt reports its own commit. A path
        /// without a readable commit is absent.
        var checkoutCommits: [String: String] = [:]
        var backupRefs: [String] = []
        /// The stash commit's id. A `stash@{n}` name moves with every later
        /// stash, so it cannot name a backup.
        var backupStash: String?
        /// The primary was already at `baseCommit` with uncommitted changes,
        /// so they stayed in place. Agent worktrees start without them.
        var keptChanges = false

        var backupSummary: String? {
            let parts = backupRefs + (backupStash.map { ["stash \($0)"] } ?? [])
            return parts.isEmpty ? nil : "Earlier work saved as " + parts.joined(separator: ", ")
        }

        var keptChangesSummary: String? {
            keptChanges ? "Uncommitted changes stay in this folder; agents start without them" : nil
        }
    }

    static func outcome(inScriptOutput output: String) -> Outcome {
        func values(_ prefix: String) -> [String] {
            output
                .split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
        }
        return Outcome(
            primaryOwned: primaryOwned(inScriptOutput: output),
            baseCommit: values(baseCommitMarkerPrefix).last.flatMap(commitID),
            checkoutCommits: values(checkoutCommitMarkerPrefix).reduce(into: [:]) { commits, value in
                let parts = value.split(separator: " ", maxSplits: 1)
                guard parts.count == 2 else { return }
                commits[String(parts[1])] = commitID(String(parts[0]))
            },
            backupRefs: values(backupRefMarkerPrefix),
            backupStash: values(backupStashMarkerPrefix).last,
            keptChanges: !values(keptChangesMarkerPrefix).isEmpty
        )
    }

    /// Reports the commit checked out at `path`, as `outcome` reads it.
    static func headCommitScript(path: String) -> String {
        "tm_base=$(git -C \(quote(path)) rev-parse --verify 'HEAD^{commit}') "
            + "&& printf '%s%s\\n' \(quote(baseCommitMarkerPrefix)) \"$tm_base\""
    }

    /// A full commit id, or nil: a login shell's own output must never be
    /// taken for the commit a whole team starts from.
    static func commitID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == 40 || value.count == 64,
              value.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        return value
    }

    /// The text a setup step prints before refusing, so the sheet can show
    /// that sentence instead of the whole stderr of the run.
    static let guardMessagePrefix = "term-mesh: "

    /// The refusal a setup step printed, without its prefix, or nil when the
    /// run failed some other way (git, ssh, a timeout).
    static func guardMessage(in output: String) -> String? {
        output
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(guardMessagePrefix) }
            .map { String($0.dropFirst(guardMessagePrefix.count)) }
    }

    /// Functions every setup script defines before its first step.
    ///
    /// `tm_norm_url` must stay in step with `RepositoryIdentity.normalized`:
    /// the sheet judges a folder with the Swift one and the script checks it
    /// again with this one, and the two have to agree on what "the same
    /// repository" means. `PeerProjectBootstrapTests` runs both on the same
    /// inputs.
    static let shellHelpers =
        "tm_fail() { printf '\(guardMessagePrefix)%s%s\\n' \"$1\" \"${tm_note:-}\" >&2; exit 1; }; "
        + "tm_norm_url() { printf '%s\\n' \"$1\" | sed "
        + "-e 's#^[A-Za-z][A-Za-z0-9+.-]*://##' "
        + "-e 's#^[^@/]*@##' "
        + "-e 's#^\\([^/:]*\\):[0-9][0-9]*/#\\1/#' "
        + "-e 's#^\\([^/:]*\\):#\\1/#' "
        + "-e 's#/*$##' "
        + "-e 's#\\.git$##' "
        + "| tr '[:upper:]' '[:lower:]' | sed -e '/^\\//!s#^[^/]*/##'; }; "
        + "tm_is_repo_root() { tm_top=$(git -C \"$1\" rev-parse --show-toplevel 2>/dev/null) || return 1; "
        + "[ \"$(cd \"$1\" && pwd -P)\" = \"$(cd \"$tm_top\" && pwd -P)\" ]; }"

    /// Functions that put a machine on the project's baseline commit.
    ///
    /// The host's login shell runs these, so they stay within what POSIX sh
    /// and zsh agree on. They are called from inside the `&&` chain, where
    /// `set -e` does not apply: every command that can fail is tested.
    ///
    /// `submodule.recurse` is forced off because a user's own setting would
    /// make checkout and stash rewrite submodules, whose changes no stash of
    /// the outer repository holds.
    private static let baselineHelpers = #"""
    tm_git() { git -c submodule.recurse=false "$@"; }
    tm_one_line() { printf '%s' "$1" | tr '\r\n' '  '; }
    tm_fetch() {
      if ! tm_out=$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$tm_ssh" git -C "$1" fetch --quiet --prune --no-recurse-submodules origin '+refs/heads/*:refs/remotes/origin/*' 2>&1); then
        tm_fail "$(printf 'Could not fetch from origin in %s: %s' "$1" "$(tm_one_line "$tm_out")")"
      fi
    }
    tm_use_commit() {
      if [ "$3" = always ] || ! git -C "$1" cat-file -e "${2}^{commit}" 2>/dev/null; then
        tm_fetch "$1"
      fi
      if ! git -C "$1" cat-file -e "${2}^{commit}" 2>/dev/null; then
        tm_fail "$(printf 'Commit %s is not on origin, so %s cannot start from it. Push the commit the leader is on first, then try again.' "$2" "$1")"
      fi
      tm_base=$2
    }
    tm_share() {
      tm_head=$(git -C "$1" rev-parse -q --verify 'HEAD^{commit}' || true)
      tm_cur=$(git -C "$1" symbolic-ref -q --short HEAD || true)
      if [ "$tm_primary_owned" != 1 ]; then
        if [ "$tm_head" != "$tm_base" ]; then
          tm_fail "$(printf '%s is at commit %s, but the leader starts from %s. Agents on this machine work directly in that folder. Update that checkout to the leader commit, or choose separate worktrees.' "$1" "${tm_head:-none}" "$tm_base")"
        fi
        return 0
      fi
      if [ "$tm_head" = "$tm_base" ] && [ -n "$tm_cur" ]; then return 0; fi
      tm_remote=$(git -C "$1" for-each-ref --points-at "$tm_base" --format='%(refname:strip=3)' refs/remotes/origin | grep -vx HEAD | head -n 1 || true)
      tm_target=${tm_remote:-${tm_cur:-term-mesh/start}}
      if ! tm_out=$(tm_git -C "$1" checkout --quiet --no-track -B "$tm_target" "$tm_base" 2>&1) || [ "$(git -C "$1" rev-parse HEAD)" != "$tm_base" ]; then
        tm_fail "$(printf 'Could not move %s to commit %s: %s' "$1" "$tm_base" "$(tm_one_line "$tm_out")")"
      fi
      if [ -n "$tm_remote" ]; then git -C "$1" branch --quiet --set-upstream-to="origin/$tm_remote" "$tm_target" >/dev/null 2>&1 || true; fi
    }
    tm_at_base() {
      if ! tm_is_repo_root "$1" || [ "$(git -C "$1" symbolic-ref -q HEAD)" != "refs/heads/$2" ]; then
        tm_fail "$(printf '%s already exists and is not the agent worktree for branch %s.' "$1" "$2")"
      fi
      if [ "$(git -C "$1" rev-parse HEAD)" != "$tm_base" ]; then
        tm_git -C "$1" merge --ff-only --quiet "$tm_base" >/dev/null 2>&1 || true
      fi
      if [ "$(git -C "$1" rev-parse HEAD)" != "$tm_base" ]; then
        tm_fail "$(printf '%s is left from an earlier attempt and cannot be moved to commit %s. Remove that worktree, then try again.' "$1" "$tm_base")"
      fi
    }
    tm_inspect() {
      if ! tm_changes=$(git -C "$1" status --porcelain=v2 --untracked-files=all --ignore-submodules=none); then
        tm_fail "$(printf 'Could not read the state of %s.' "$1")"
      fi
      tm_kind=$(printf '%s\n' "$tm_changes" | awk '
        /^[12u] / { if ($3 ~ /^S.*[MU]/) nested = 1; else if (!($2 == ".M" && $3 == "SC..")) dirty = 1 }
        /^\? / { if ($0 ~ /\/"?$/) nested = 1; else dirty = 1 }
        END { if (nested) print "nested"; else if (dirty) print "dirty"; else print "clean" }')
    }
    tm_unpushed() {
      if ! tm_new=$(git -C "$1" rev-list -n 1 "$2" --not --remotes=origin); then
        tm_fail "$(printf 'Could not compare %s with origin.' "$1")"
      fi
      [ -n "$tm_new" ]
    }
    tm_save_commit() {
      tm_ref="refs/term-mesh/backup/$tm_backup_id/$2"
      if ! git -C "$1" update-ref "$tm_ref" "$3" '' || [ "$(git -C "$1" rev-parse -q --verify "$tm_ref")" != "$3" ]; then
        tm_fail "$(printf 'Could not save the commits in %s, so nothing was changed.' "$1")"
      fi
      printf 'tm-backup-ref=%s\n' "$tm_ref"
      tm_note="$tm_note Earlier commits are saved as $tm_ref."
    }
    tm_save_changes() {
      tm_stash_name="term-mesh backup $tm_backup_id"
      if ! tm_out=$(tm_git -C "$1" stash push -u -m "$tm_stash_name" 2>&1); then
        tm_fail "$(printf 'Could not stash the changes in %s: %s' "$1" "$(tm_one_line "$tm_out")")"
      fi
      tm_stash=$(git -C "$1" stash list --format='%H %gs' | awk -v name="$tm_stash_name" 'index($0, name) { print $1; exit }')
      if [ -z "$tm_stash" ] || ! git -C "$1" cat-file -e "${tm_stash}^{commit}" 2>/dev/null; then
        tm_fail "$(printf 'Could not verify the stash of the changes in %s.' "$1")"
      fi
      printf 'tm-backup-stash=%s\n' "$tm_stash"
      tm_note="$tm_note Earlier changes are saved as stash $tm_stash."
      tm_inspect "$1"
      if [ "$tm_kind" != clean ]; then
        tm_fail "$(printf 'Some changes in %s could not be stashed.' "$1")"
      fi
    }
    tm_align() {
      tm_fetch "$1"
      tm_cur=$(git -C "$1" symbolic-ref -q --short HEAD || true)
      tm_remote=$2
      tm_target=$2
      if [ -z "$tm_remote" ] && [ -n "$tm_cur" ] && [ "$(git -C "$1" config --get "branch.$tm_cur.remote")" = origin ]; then
        tm_remote=$(git -C "$1" config --get "branch.$tm_cur.merge" || true)
        tm_remote=${tm_remote#refs/heads/}
        tm_target=$tm_cur
        if ! git -C "$1" show-ref --verify --quiet "refs/remotes/origin/$tm_remote"; then tm_remote=; fi
      fi
      if [ -z "$tm_remote" ]; then
        if ! tm_out=$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$tm_ssh" git -C "$1" ls-remote --symref origin HEAD 2>&1); then
          tm_fail "$(printf 'Could not read the default branch of origin in %s: %s' "$1" "$(tm_one_line "$tm_out")")"
        fi
        tm_remote=$(printf '%s\n' "$tm_out" | sed -n 's#^ref: refs/heads/\(.*\)[[:space:]]HEAD$#\1#p')
        tm_target=$tm_remote
      fi
      if [ -z "$tm_remote" ]; then
        tm_fail "$(printf 'origin has no default branch with a commit, so %s has nothing to start from. Push a first commit, or choose a branch.' "$1")"
      fi
      if ! tm_base=$(git -C "$1" rev-parse -q --verify "refs/remotes/origin/${tm_remote}^{commit}"); then
        tm_fail "$(printf 'origin has no branch named %s.' "$tm_remote")"
      fi
      tm_head=$(git -C "$1" rev-parse -q --verify 'HEAD^{commit}' || true)
      tm_tip=$(git -C "$1" rev-parse -q --verify "refs/heads/${tm_target}^{commit}" || true)
      if [ "$tm_cur" = "$tm_target" ] && [ "$tm_head" = "$tm_base" ]; then
        if [ "$tm_primary_owned" != 1 ]; then
          tm_idle "$1"
          tm_inspect "$1"
          if [ "$tm_kind" != clean ]; then printf 'tm-kept-changes=%s\n' "$tm_kind"; fi
        fi
        return 0
      fi
      if [ "$tm_primary_owned" != 1 ]; then tm_protect "$1" "$3"; fi
      if ! tm_out=$(tm_git -C "$1" checkout --quiet --no-overwrite-ignore --no-track -B "$tm_target" "$tm_base" 2>&1); then
        tm_fail "$(printf 'Could not move %s to %s at %s: %s' "$1" "$tm_target" "$tm_base" "$(tm_one_line "$tm_out")")"
      fi
      if [ "$(git -C "$1" rev-parse HEAD)" != "$tm_base" ]; then
        tm_fail "$(printf '%s is not at commit %s after the checkout.' "$1" "$tm_base")"
      fi
      if [ -z "$tm_tip" ]; then git -C "$1" branch --quiet --set-upstream-to="origin/$tm_remote" "$tm_target" >/dev/null 2>&1 || true; fi
    }
    tm_idle() {
      tm_dir=$(git -C "$1" rev-parse --absolute-git-dir)
      for tm_op in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        if [ -e "$tm_dir/$tm_op" ]; then
          tm_fail "$(printf '%s has a merge, rebase or bisect in progress. Finish or abort it, then try again.' "$1")"
        fi
      done
    }
    tm_protect() {
      tm_idle "$1"
      if [ "$tm_target" != "$tm_cur" ] && git -C "$1" worktree list --porcelain | grep -Fxq "branch refs/heads/$tm_target"; then
        tm_fail "$(printf 'Branch %s is checked out in another worktree of %s, so the leader cannot switch to it.' "$tm_target" "$1")"
      fi
      tm_inspect "$1"
      if [ "$tm_kind" = nested ]; then
        tm_fail "$(printf '%s has changes inside a submodule or a nested repository, which a stash of %s does not save. Commit or discard them there, then try again.' "$1" "$1")"
      fi
      tm_save_head=0
      tm_save_tip=0
      tm_reason=
      tm_loss=
      if [ -n "$tm_head" ] && tm_unpushed "$1" "$tm_head"; then
        tm_save_head=1
        tm_loss=commits
        tm_reason="has commits on ${tm_cur:-a detached HEAD} that are not on origin. Push them"
      fi
      if [ -n "$tm_tip" ] && ! git -C "$1" merge-base --is-ancestor "$tm_tip" "$tm_base"; then
        if [ "$tm_tip" != "$tm_head" ] || [ -z "$tm_loss" ]; then tm_loss="$tm_loss branch"; fi
        if [ "$tm_tip" = "$tm_head" ]; then tm_save_head=1; else tm_save_tip=1; fi
        if [ -z "$tm_reason" ]; then
          tm_reason="has a branch $tm_target that does not fast-forward to origin/$tm_remote. Push or reconcile it"
        fi
      fi
      if [ "$tm_kind" = dirty ]; then
        tm_loss="changes $tm_loss"
        tm_reason="has uncommitted changes. Commit or stash them"
      fi
      if [ -z "$tm_reason" ]; then return 0; fi
      if [ "$2" != backup ]; then
        printf 'tm-needs-decision=%s\n' "$tm_loss" >&2
        tm_fail "$(printf '%s %s, then try again.' "$1" "$tm_reason")"
      fi
      tm_backup_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
      if [ "$tm_save_head" = 1 ]; then tm_save_commit "$1" head "$tm_head"; fi
      if [ "$tm_save_tip" = 1 ]; then tm_save_commit "$1" branch "$tm_tip"; fi
      if [ "$tm_kind" = dirty ]; then tm_save_changes "$1"; fi
    }
    """#

    /// `baseCommit` is the commit agent worktrees start from; nil means the
    /// primary's HEAD. It is fetched when this machine lacks it, and always
    /// for a project with a repository URL.
    ///
    /// `primaryPolicy` says what may happen to a primary that already exists.
    /// An agent whose checkout is the primary itself starts there, so with a
    /// `baseCommit` a clone this run made is moved to it, and a checkout that
    /// was already there has to be on it.
    ///
    /// The two `align` policies need a repository URL. They resolve the
    /// project's baseline themselves, so they take no `baseCommit`.
    static func script(
        for plan: Plan,
        gitURL: String?,
        gitBranch: String? = nil,
        sourceKind: ProjectSourceKind = .clone,
        baseCommit: String? = nil,
        primaryPolicy: PrimaryPolicy = .keep,
        memMeshProjectID: String? = nil
    ) -> String? {
        let hasRepositoryURL = gitURL?.isEmpty == false
        let isolates = plan.agentCheckouts.contains { $0.path != plan.primaryPath }
        let aligns = primaryPolicy != .keep
        precondition(!aligns || (hasRepositoryURL && baseCommit == nil))
        let startsAtBase = aligns || (baseCommit != nil && (hasRepositoryURL || isolates))
        var steps: [String] = []
        var rollbackVariables: [String] = []
        var rollbackSteps: [String] = []
        let primary = quote(plan.primaryPath)
        if let gitURL, !gitURL.isEmpty {
            let branch = gitBranch?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branchArgument = branch.isEmpty ? "" : " --branch \(quote(branch))"
            rollbackVariables.append("tm_primary_owned=0; tm_primary_existed=0")
            rollbackSteps.append(
                "if [ \"$tm_primary_owned\" -eq 1 ]; then "
                    + "if [ \"$tm_primary_existed\" -eq 1 ]; then "
                    + "find \(primary) -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; "
                    + "else rm -rf -- \(primary); fi; fi"
            )
            // An existing checkout is reused only when it is this repository.
            // `test -d .git` alone reused any repository sitting at the path,
            // so a fork or an unrelated project became the team's checkout
            // without a word.
            steps.append(
                "if tm_is_repo_root \(primary); then "
                    + "tm_origin=$(git -C \(primary) config --get remote.origin.url || true); "
                    + "if [ \"$(tm_norm_url \"$tm_origin\")\" != \"$(tm_norm_url \(quote(gitURL)))\" ]; then "
                    + "tm_fail \"$(printf '%s already holds another repository (origin: %s). Move it, or choose another folder.' \(primary) \"${tm_origin:-none}\")\"; fi; "
                    + "else "
                    + "if test -e \(primary); then "
                    + "test -d \(primary) || tm_fail \"$(printf '%s is a file, not a folder.' \(primary))\"; "
                    + "test -z \"$(find \(primary) -mindepth 1 -maxdepth 1 -print -quit)\" "
                    + "|| tm_fail \"$(printf '%s is not empty and is not a clone of this repository. Choose an empty folder.' \(primary))\"; "
                    + "tm_primary_existed=1; "
                    + "fi; tm_primary_owned=1; "
                    + "GIT_SSH_COMMAND=\(quote(nonInteractiveGitSSHCommand)) "
                    + "git clone\(branchArgument) \(quote(gitURL)) \(primary); fi"
            )
        } else {
            if sourceKind == .existingFolder {
                // "Existing" is a promise, not a request to create a missing
                // directory. Failing here keeps the sheet open with a useful
                // error instead of launching panes whose `cd` already failed.
                steps.append("test -d \(primary)")
            } else {
                rollbackVariables.append("tm_primary_owned=0")
                rollbackSteps.append(
                    "if [ \"$tm_primary_owned\" -eq 1 ]; then rm -rf -- \(primary); fi"
                )
                steps.append(
                    "if test -e \(primary); then test -d \(primary) || tm_fail \"$(printf '%s is a file, not a folder.' \(primary))\"; "
                        + "else tm_primary_owned=1; mkdir -p \(primary); fi"
                )
            }
            if sourceKind == .empty {
                rollbackVariables.append("tm_git_owned=0")
                rollbackSteps.append(
                    "if [ \"$tm_git_owned\" -eq 1 ]; then rm -rf -- \(primary)/.git; fi"
                )
                // `rev-parse --git-dir` also succeeds in any folder below
                // another repository, which made that outer repository the
                // project. A folder with files gets `git init` and none of
                // them tracked, so agent worktrees came up without them.
                steps.append(
                    "if tm_is_repo_root \(primary); then :; "
                        + "else tm_outer=$(git -C \(primary) rev-parse --show-toplevel 2>/dev/null || true); "
                        + "test -z \"$tm_outer\" "
                        + "|| tm_fail \"$(printf '%s is inside the Git repository %s. Choose a folder outside it.' \(primary) \"$tm_outer\")\"; "
                        + "test -z \"$(find \(primary) -mindepth 1 -maxdepth 1 -print -quit)\" "
                        + "|| tm_fail \"$(printf '%s already has files. Use Existing folder to open it, or choose an empty folder.' \(primary))\"; "
                        + "tm_git_owned=1; git -C \(primary) init; fi"
                )
                rollbackVariables.append("tm_initial_commit_owned=0")
                rollbackSteps.append(
                    "if [ \"$tm_initial_commit_owned\" -eq 1 ]; then "
                        + "git -C \(primary) update-ref -d HEAD; fi"
                )
                steps.append(
                    "if git -C \(primary) rev-parse --verify HEAD >/dev/null 2>&1; then :; "
                        + "else tm_initial_commit_owned=1; "
                        + "git -C \(primary) -c user.name=term-mesh "
                        + "-c user.email=term-mesh@local commit --allow-empty -m 'Initial commit'; fi"
                )
            } else if plan.agentCheckouts.contains(where: { $0.path != plan.primaryPath }) {
                // A brand-new project has no repository to clone yet. Make
                // the primary directory the repository instead of attempting
                // `git clone <plain folder>`, which fails and used to leave
                // every advertised checkout as an unrelated empty directory.
                //
                // Do not silently turn an existing folder with files into a
                // repository: cloning it would omit every untracked file and
                // give agents checkouts that look valid but contain none of
                // the project.
                rollbackVariables.append("tm_git_owned=0")
                rollbackSteps.append(
                    "if [ \"$tm_git_owned\" -eq 1 ]; then rm -rf -- \(primary)/.git; fi"
                )
                // Worktrees are cut from the folder's own repository at HEAD.
                // `rev-parse --git-dir` also succeeds in a folder inside
                // another repository, which cut the agents' worktrees from
                // that outer repository, and in one with no commit, where
                // `worktree add` then failed with only Git's own message.
                steps.append(
                    "if tm_is_repo_root \(primary); then "
                        + "git -C \(primary) rev-parse --verify -q HEAD >/dev/null 2>&1 "
                        + "|| tm_fail \"$(printf '%s is a Git repository with no commit yet, so agents cannot get their own worktrees. Commit once there, or choose Shared primary checkout.' \(primary))\"; "
                        + "elif tm_top=$(git -C \(primary) rev-parse --show-toplevel 2>/dev/null); then "
                        + "tm_fail \"$(printf '%s is inside the repository at %s, so agents cannot get their own worktrees there. Choose that folder, or Shared primary checkout.' \(primary) \"$tm_top\")\"; "
                        + "else test -z \"$(find \(primary) -mindepth 1 -maxdepth 1 "
                        + "-print -quit)\" "
                        + "|| tm_fail \"$(printf '%s is not a Git repository, so agents cannot get their own worktrees. Choose Shared primary checkout, or run git init there first.' \(primary))\"; "
                        + "tm_git_owned=1; git -C \(primary) init; fi"
                )
            }
        }
        if startsAtBase {
            rollbackVariables.append(
                "tm_base=; tm_note=; tm_ssh=\(quote(nonInteractiveGitSSHCommand))"
            )
            // A failure outside `tm_fail` still has to say where the work went.
            rollbackSteps.append("if [ -n \"$tm_note\" ]; then printf '%s\\n' \"$tm_note\" >&2; fi")
        }
        let reportBase = "printf '%s%s\\n' \(quote(baseCommitMarkerPrefix)) \"$tm_base\""
        if aligns {
            let branch = gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let onLoss = primaryPolicy == .alignAfterBackup ? "backup" : "refuse"
            steps.append("tm_align \(primary) \(quote(branch)) \(onLoss)")
            steps.append(reportBase)
        } else if startsAtBase, let baseCommit {
            steps.append(
                "tm_use_commit \(primary) \(quote(baseCommit)) \(hasRepositoryURL ? "always" : "missing")"
            )
            if hasRepositoryURL, plan.agentCheckouts.contains(where: { $0.path == plan.primaryPath }) {
                steps.append("tm_share \(primary)")
            }
            steps.append(reportBase)
        } else if hasRepositoryURL {
            steps.append(
                "tm_base=$(git -C \(primary) rev-parse -q --verify 'HEAD^{commit}' || true)"
            )
            steps.append(reportBase)
        }
        if isolates {
            // Hygiene before adding more: reclaim the registrations of agent
            // worktrees whose directories are already gone (reaped on agent
            // detach, or deleted by hand). Without it they accumulate in
            // `.git/worktrees` forever — each creation makes new ones now
            // that checkout names carry an instance tag.
            steps.append("git -C \(primary) worktree prune 2>/dev/null || true")
        }
        for (index, checkout) in plan.agentCheckouts.enumerated()
            where checkout.path != plan.primaryPath {
            let path = quote(checkout.path)
            let branch = quote(checkout.branch)
            let worktreeOwned = "tm_worktree_\(index)_owned"
            let worktreeExisted = "tm_worktree_\(index)_existed"
            let branchOwned = "tm_branch_\(index)_owned"
            rollbackVariables.append(
                "\(worktreeOwned)=0; \(worktreeExisted)=0; \(branchOwned)=0"
            )
            rollbackSteps.append(
                "if [ \"$\(worktreeOwned)\" -eq 1 ]; then "
                    + "git -C \(primary) worktree remove --force \(path) >/dev/null 2>&1 "
                    + "|| rm -rf -- \(path); "
                    + "if [ \"$\(worktreeExisted)\" -eq 1 ]; then mkdir -p \(path); fi; fi; "
                    + "if [ \"$\(branchOwned)\" -eq 1 ]; then "
                    + "git -C \(primary) branch -D \(branch) >/dev/null 2>&1 || true; fi"
            )
            steps.append(
                "if git -C \(path) rev-parse --git-dir >/dev/null 2>&1; then :; else "
                    + "if test -e \(path); then "
                    + "test -d \(path) || tm_fail \"$(printf '%s is a file, not a folder.' \(path))\"; "
                    + "test -z \"$(find \(path) -mindepth 1 -maxdepth 1 -print -quit)\" "
                    + "|| tm_fail \"$(printf '%s is not empty, so an agent worktree cannot be made there.' \(path))\"; "
                    + "\(worktreeExisted)=1; fi; "
                    + "\(worktreeOwned)=1; "
                    + "if git -C \(primary) show-ref --verify --quiet refs/heads/\(branch); "
                    + "then git -C \(primary) worktree add \(path) \(branch); "
                    + "else \(branchOwned)=1; "
                    + "git -C \(primary) worktree add -b \(branch) \(path) "
                    + "\(startsAtBase ? "\"$tm_base\"" : "HEAD"); fi; fi"
            )
            // A retry adopts what an earlier attempt left, and origin may have
            // moved since that attempt.
            if startsAtBase {
                steps.append("tm_at_base \(path) \(branch)")
            }
        }
        guard steps.count > 1
                || hasRepositoryURL
                || sourceKind == .existingFolder
        else { return nil }
        // Appended after the guard on purpose: a project that needed no setup
        // still needs none, and there is no repository to name yet either.
        if let memMeshProjectID, !memMeshProjectID.isEmpty {
            steps.append(memMeshIdentityStep(primary: primary, projectID: memMeshProjectID))
        }
        // Whether this run created the primary is a runtime answer, and the
        // caller needs it: Delete Project may remove only what term-mesh made.
        // Comparing paths cannot tell a directory this script cloned from one
        // the user already had at the same location, and guessing in the
        // deleting direction cost two source checkouts once already.
        //
        // The initialiser leads the chain, which is safe because it cannot
        // fail. The report deliberately does NOT trail it: `set -e` is ignored
        // for every command of an AND-OR list except the last, so appending
        // anything after the final setup step silently disarms that step's
        // internal guards. Doing exactly that let a worktree step run past its
        // "directory is empty" check and marked a directory the user had
        // filled as this run's own, which rollback then deleted. The trap
        // reports instead, and only on success: a rolled-back run created
        // nothing that survives for anyone to delete.
        steps.insert("tm_primary_owned=0", at: 0)
        let checkoutPaths = [plan.primaryPath]
            + plan.agentCheckouts.map(\.path).filter { $0 != plan.primaryPath }
        // The empty commit of a folder without one keeps the exit status 0.
        let report = (checkoutPaths.map { path in
            "printf '%s%s %s\\n' \(quote(checkoutCommitMarkerPrefix)) "
                + "\"$(git -C \(quote(path)) rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)\" "
                + quote(path)
        } + ["printf '%s%s\\n' \(quote(primaryOwnedMarkerPrefix)) \"$tm_primary_owned\""])
            .joined(separator: "; ")
        let setup = steps.joined(separator: " && ")
        // No trap means no `set -e` either, so ending the chain with the report
        // keeps a failing step's status and skips the report, as it must.
        // Only steps that can roll back call the helpers, so a script without
        // a trap has no use for them.
        guard !rollbackSteps.isEmpty else { return "\(setup) && { \(report); }" }
        let rollback = rollbackSteps.reversed().joined(separator: "; ")
        let helpers = startsAtBase ? "\(shellHelpers)\n\(baselineHelpers)\n" : "\(shellHelpers); "
        return "\(helpers)set -e; \(rollbackVariables.joined(separator: "; ")); "
            + "tm_rollback() { tm_status=$?; trap - EXIT; "
            + "if [ \"$tm_status\" -ne 0 ]; then set +e; \(rollback); "
            + "else \(report); fi; "
            + "exit \"$tm_status\"; }; trap tm_rollback EXIT; "
            + setup
    }

    /// Why this Repository URL cannot work, or nil when it can (or when it
    /// is empty — emptiness is the caller's decision, not a URL defect).
    ///
    /// Exists because the form used to accept anything and the first thing to
    /// object was `git clone` on a machine at the other end of ssh — a pasted
    /// chat block with a URL somewhere inside it produced
    /// `fatal: protocol 'available skills\n https' is not supported`, on the
    /// one machine that did not already have the clone. The form is where the
    /// mistake happened; the form is where it should be caught.
    static func repositoryURLProblem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains(where: \.isNewline) {
            return "Repository URL is several lines — paste just the URL."
        }
        if trimmed.contains(where: \.isWhitespace) {
            return "Repository URL cannot contain spaces."
        }
        // The shapes git actually accepts: scheme://…, scp-like user@host:path
        // (a colon before any slash), or a filesystem path.
        if let schemeEnd = trimmed.range(of: "://") {
            let scheme = trimmed[trimmed.startIndex..<schemeEnd.lowerBound]
            let validScheme = !scheme.isEmpty && scheme.allSatisfy {
                $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "."
            }
            return validScheme ? nil : "\"\(scheme)\" is not a URL scheme."
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix(".") {
            return nil
        }
        if let colon = trimmed.firstIndex(of: ":"),
           trimmed.startIndex < colon,
           !trimmed[trimmed.startIndex..<colon].contains("/") {
            return nil
        }
        return "Not a git URL — expected https://…, git@host:path, or a path."
    }

    /// The project id mem-mesh should answer with on every machine holding a
    /// copy of this project.
    ///
    /// mem-mesh reads `git config --local mem-mesh.project-id` before falling
    /// back to the checkout's directory name, and a repository's local config
    /// is shared by all of its worktrees. Writing the name once at creation
    /// therefore gives the project one identity across its own worktrees and
    /// across every host term-mesh sets up — each host is written on that
    /// host, with git alone, so a machine receiving a project needs no
    /// mem-mesh installation to agree with the one that sent it. A clone taken
    /// outside term-mesh still gets nothing: `--local` config is not carried
    /// by clone, fetch or push.
    ///
    /// Without this, every copy falls back to its own directory name: the same
    /// project is `demo` here and `demo-executor` in an agent's worktree, and
    /// memories written from one are invisible to a search scoped to the other.
    ///
    /// mem-mesh's charset is `^[a-zA-Z0-9_-]{1,100}$`, which many real names do
    /// not survive — every Korean name reduces to whatever ASCII sits beside
    /// it, so `결제-api` and `인증-api` would both be `api` and share one
    /// namespace. When the slug loses something the name carried, a digest of
    /// the name as typed is appended: readable while it can be, distinct once
    /// it cannot. A name with nothing usable in it is pinned from the digest
    /// alone rather than left unpinned, because unpinned is the per-directory
    /// drift this exists to prevent.
    static func memMeshProjectID(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Lowercased to match the repo's other slugs (`AgentRolePreset.slugify`,
        // `teamNameCandidate`), so one project is not `My-App` to mem-mesh and
        // `my-app` to its own team.
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_-")
        var lostCharacters = false
        let mapped = String(trimmed.lowercased().map { character -> Character in
            if allowed.contains(character) { return character }
            // Whitespace is how people separate words, not information the id
            // drops. Everything else the charset cannot render is a real loss.
            if !character.isWhitespace { lostCharacters = true }
            return "-"
        })
        let slug = mapped
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        guard lostCharacters || slug.count > 100 else { return slug }

        let digest = SHA256.hash(data: Data(trimmed.utf8))
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
        // Trimmed after bounding, not before: cutting a collapsed slug at 100
        // can land on the separator the collapse just removed.
        let head = String(slug.prefix(100 - digest.count - 1))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return head.isEmpty ? digest : "\(head)-\(digest)"
    }

    /// Pin the identity on the project's own repository, once.
    ///
    /// Three properties have to hold together:
    ///
    /// - Failing to name a project must not fail the project. Files in place
    ///   without a pinned name is the better of the two outcomes.
    /// - That fallback must not reach the steps before it. `script` joins every
    ///   step with `&&`, and `A && B || true` parses as `(A && B) || true`, so
    ///   an unscoped `|| true` would report a failed clone as a success. Hence
    ///   the subshell — the same shape the worktree steps already use.
    /// - It must write to this project's repository and no other. `rev-parse
    ///   --git-dir` succeeds from any descendant, so a project folder created
    ///   inside somebody else's checkout would otherwise rename that checkout.
    ///   Comparing toplevel to project path is what separates the two, and both
    ///   sides are resolved because git reports a physical path while the
    ///   caller's may not be (`/var` vs `/private/var` on macOS).
    private static func memMeshIdentityStep(primary: String, projectID: String) -> String {
        "( top=$(git -C \(primary) rev-parse --show-toplevel 2>/dev/null) "
            + "&& here=$(cd \(primary) 2>/dev/null && pwd -P) "
            + "&& [ -n \"$top\" ] && [ \"$top\" = \"$here\" ] "
            + "&& { git -C \(primary) config --local --get mem-mesh.project-id >/dev/null 2>&1 "
            + "|| git -C \(primary) config --local mem-mesh.project-id \(quote(projectID)); } "
            + "|| true )"
    }

    /// Carry out the plan on the host.
    ///
    /// Over ssh rather than through the pane: this has to finish before the
    /// agents start, and a shell that is also a terminal someone is watching
    /// is not a place to wait for a clone.
    ///
    /// Returns what the script reported: whether this run created the primary
    /// checkout, so the caller can record ownership from what happened rather
    /// than from path shapes, and the commit and backups the project needs.
    @discardableResult
    static func run(
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        plan: Plan,
        gitURL: String?,
        gitBranch: String? = nil,
        sourceKind: ProjectSourceKind = .clone,
        // Not defaulted: a caller that forgets either one would start its
        // agents from whatever commit the machine was parked on.
        baseCommit: String?,
        primaryPolicy: PrimaryPolicy,
        // Deliberately not defaulted: `nil` and "the caller forgot" would
        // otherwise be the same value, and a forgotten id is permanent —
        // nothing rewrites a pin once the project exists.
        memMeshProjectID: String?,
        // The host profile's variables — a clone behind a proxy needs them
        // as much as the agent that follows does.
        environment: [String: String] = [:],
        timeoutSeconds: TimeInterval = 300
    ) async throws -> Outcome {
        guard let script = script(
            for: plan,
            gitURL: gitURL,
            gitBranch: gitBranch,
            sourceKind: sourceKind,
            baseCommit: baseCommit,
            primaryPolicy: primaryPolicy,
            memMeshProjectID: memMeshProjectID
        ) else { return Outcome() }
        let assignments = PeerHostEnvironment.inlineAssignments(environment)
        let prefixed = assignments.isEmpty
            ? script
            : "export \(assignments) && \(script)"
        let output = try await PeerHostReadinessChecker.runScript(
            sshTarget: sshTarget,
            port: port,
            identityFile: identityFile,
            script: prefixed,
            timeoutSeconds: timeoutSeconds
        )
        return outcome(inScriptOutput: output)
    }

    @discardableResult
    static func runLocal(
        plan: Plan,
        gitURL: String?,
        gitBranch: String? = nil,
        sourceKind: ProjectSourceKind,
        // See `run` — not defaulted, for the same reasons.
        baseCommit: String?,
        primaryPolicy: PrimaryPolicy,
        memMeshProjectID: String?,
        timeoutSeconds: TimeInterval = 300
    ) async throws -> Outcome {
        guard let script = script(
            for: plan,
            gitURL: gitURL,
            gitBranch: gitBranch,
            sourceKind: sourceKind,
            baseCommit: baseCommit,
            primaryPolicy: primaryPolicy,
            memMeshProjectID: memMeshProjectID
        ) else { return Outcome() }
        return outcome(
            inScriptOutput: try await runLocalScript(
                script, timeoutSeconds: timeoutSeconds
            )
        )
    }

    /// One `/bin/sh -lc` on this Mac, bounded. Split out of `runLocal` so the
    /// rollback above runs its script the same way the setup ran its own.
    ///
    /// Routed through `ProcessRun.capture` rather than a bespoke `Process`
    /// loop. The previous implementation attached stderr to a pipe and only
    /// read it once the process had exited: a `git clone` that emits enough
    /// progress fills the pipe, the child blocks writing, the parent keeps
    /// polling, and a healthy bootstrap is reported as a timeout. Its timeout
    /// path then sent `terminate()` to `/bin/sh` alone and resumed the
    /// continuation immediately, so a descendant `git` could still be mutating
    /// the checkout after the caller had begun transaction rollback or a
    /// retry. `capture` drains stderr concurrently, spawns into its own
    /// process group, and escalates SIGTERM to SIGKILL across the whole group
    /// before it returns.
    /// Internal rather than private so the pipe-deadlock regression can drive
    /// it with a script that actually floods stderr. Going through
    /// `runLocal` cannot reproduce it: git writes progress only to a TTY, so
    /// a piped clone stays far under the 64 KiB buffer that triggers the bug.
    @discardableResult
    static func runLocalScript(
        _ script: String,
        timeoutSeconds: TimeInterval
    ) async throws -> String {
        let output: ProcessRun.Output
        do {
            output = try await ProcessRun.capture(
                executable: "/bin/sh",
                arguments: ["-lc", script],
                timeout: timeoutSeconds
            )
        } catch ProcessRun.Failure.couldNotStart(let message) {
            throw ProjectBootstrapError.commandFailed(message)
        }
        guard !output.timedOut else {
            throw ProjectBootstrapError.timedOut
        }
        guard output.status == 0 else {
            let message = output.stderrText
            throw ProjectBootstrapError.commandFailed(
                message.isEmpty ? "git exited with \(output.status)" : message
            )
        }
        return output.stdoutText
    }

    enum ProjectBootstrapError: LocalizedError {
        case timedOut
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .timedOut:
                return "Project setup timed out."
            case .commandFailed(let message):
                if let refusal = PeerProjectBootstrap.guardMessage(in: message) {
                    return refusal
                }
                return "Project setup failed: \(message)"
            }
        }
    }

    /// Turn common remote Git failures into a next action instead of exposing
    /// SSH's multi-line diagnostic verbatim in the project sheet.
    static func remoteFailureDescription(_ error: Error, gitURL: String?) -> String {
        let detail = error.localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let refusal = guardMessage(in: detail) {
            return refusal
        }
        let lowercased = detail.lowercased()
        let repository = gitURL?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if lowercased.contains("permission denied (publickey)") {
            return repository.isEmpty
                ? "SSH authentication failed. Add an SSH key on this machine, then try again."
                : "Git SSH authentication failed. Add an SSH key with access to this repository on this machine, then try again."
        }
        if lowercased.contains("repository not found") {
            return "The repository was not found or this machine does not have access to it."
        }
        if lowercased.contains("host key verification failed")
            || lowercased.contains("authenticity of host") {
            return "The Git host identity could not be verified. Check this machine's SSH known_hosts entry, then try again."
        }
        if lowercased.contains("could not resolve host")
            || lowercased.contains("temporary failure in name resolution") {
            return "This machine could not reach the Git host. Check its network and DNS settings."
        }
        if lowercased.contains("timed out") {
            return "Project setup timed out on this machine. Check its network connection, then try again."
        }
        return detail.isEmpty ? "Project setup failed on this machine." : detail
    }

    /// Build the one destructive command in the project lifecycle.
    ///
    /// Only absolute, specific paths are accepted. A project root must have
    /// at least two components below `/` (`/tmp/project`, `/app/projects`, …);
    /// broad roots and relative paths never reach `rm`.
    static func deletionScript(paths: [String]) throws -> String {
        let safePaths = try Array(Set(paths)).sorted().map(deletableShellWord)
        guard !safePaths.isEmpty else { throw DeletionError.unsafePath("") }
        return "rm -rf -- " + safePaths.joined(separator: " ")
    }

    /// One path, as the word the peer's shell will read.
    ///
    /// A project recorded as `~/work/projects/demo` names the peer's home, not
    /// this machine's, so expanding the tilde here would delete the wrong
    /// directory whenever the two accounts differ — and rejecting it outright
    /// (what happened before) failed the whole batch, so the sibling checkouts
    /// that were perfectly deletable stayed on the peer too. Leave the
    /// expansion to the host as an unquoted `"$HOME"`, and validate the
    /// remainder the same way an absolute path is validated. `$HOME` is itself
    /// at least two components deep, so one component below it is specific
    /// enough; `~` and `~/` alone are not.
    private static func deletableShellWord(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("~/") else {
            return quote(try validatedDeletablePath(trimmed))
        }
        // Resolved component by component rather than through
        // `standardizingPath`, which also rewrites `/private` prefixes — a
        // rule about this machine's filesystem that must not reach a path
        // being resolved against another machine's home. A `..` with nothing
        // left to pop is dropped, so no input climbs above `$HOME`.
        var components: [Substring] = []
        for component in trimmed.dropFirst(2).split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        guard !components.isEmpty else { throw DeletionError.unsafePath(path) }
        return "\"$HOME\"" + quote("/" + components.joined(separator: "/"))
    }

    private static func validatedDeletablePath(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let standardized = (trimmed as NSString).standardizingPath
        let components = standardized.split(separator: "/")
        guard trimmed.hasPrefix("/"),
              standardized.hasPrefix("/"),
              standardized != "/",
              components.count >= 2
        else {
            throw DeletionError.unsafePath(path)
        }
        return standardized
    }

    /// Remove a detached agent's checkout, but only when git itself proves
    /// it is disposable.
    ///
    /// An instance-tagged checkout has exactly one occupant, ever — nothing
    /// will come back for it — so leaving it behind on detach turns every
    /// removed agent into garbage on someone else's disk. The guards are
    /// structural rather than bookkept: the directory must be a LINKED
    /// worktree (`--git-dir` differs from `--git-common-dir`; a primary
    /// checkout fails this and is never touched), and `status --porcelain`
    /// must be empty (uncommitted work keeps the directory, with committed
    /// work already safe in the `agent/…` branch either way). Anything the
    /// probes cannot prove — not a repo, git too old, permissions — is left
    /// alone; a false "keep" costs a directory, a false "reap" costs work.
    static func reapWorktreeScript(path: String) throws -> String {
        let safe = quote(try validatedDeletablePath(path))
        return """
        WT=\(safe)
        if [ -e "$WT/.git" ]; then
          GD=$(git -C "$WT" rev-parse --absolute-git-dir 2>/dev/null)
          CD=$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
          if [ -n "$GD" ] && [ -n "$CD" ] && [ "$GD" != "$CD" ] \
             && [ -z "$(git -C "$WT" status --porcelain 2>/dev/null)" ]; then
            rm -rf -- "$WT" && git --git-dir "$CD" worktree prune 2>/dev/null || true
          fi
        fi
        """
    }

    /// `reapWorktreeScript` over ssh, as a best effort: the agent is already
    /// gone either way, and a machine that cannot be reached right now keeps
    /// the directory until the next creation's `worktree prune` or the
    /// project's deletion.
    static func reapWorktree(
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        path: String,
        timeoutSeconds: TimeInterval = 60
    ) async {
        guard let script = try? reapWorktreeScript(path: path) else { return }
        _ = try? await PeerHostReadinessChecker.runScript(
            sshTarget: sshTarget,
            port: port,
            identityFile: identityFile,
            script: script,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A project sheet cannot answer an SSH prompt hidden inside a remote
    /// `git clone`. Trust a host only on first sight, reject changed keys, and
    /// fail immediately when credentials need interaction.
    private static let nonInteractiveGitSSHCommand =
        "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
}

/// Where a project comes from and how its members are laid out, as the
/// creation form describes it.
/// What a repository URL names, without the spellings git treats as equal.
///
/// `git@github.com:o/r.git`, `ssh://git@github.com:22/o/r`,
/// `git@github-work:o/r` and `https://github.com/o/r/` all become `o/r`. The setup script's
/// `tm_norm_url` applies the same rules on the machine that holds the folder.
enum RepositoryIdentity {
    static func normalized(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func strip(_ pattern: String) {
            if let range = value.range(of: pattern, options: .regularExpression) {
                value.removeSubrange(range)
            }
        }
        strip("^[A-Za-z][A-Za-z0-9+.-]*://")
        strip("^[^@/]*@")
        if let range = value.range(of: "^[^/:]*:[0-9]+/", options: .regularExpression) {
            let host = value[range].prefix { $0 != ":" }
            value.replaceSubrange(range, with: host + "/")
        } else if let range = value.range(of: "^[^/:]*:", options: .regularExpression) {
            value.replaceSubrange(range, with: value[range].dropLast() + "/")
        }
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        value = value.lowercased()
        // The host is dropped: an ssh alias (`git@github-work:o/r`) or an
        // `insteadOf` rewrite names the same repository with another host.
        if !value.hasPrefix("/"), let slash = value.firstIndex(of: "/") {
            value = String(value[value.index(after: slash)...])
        }
        return value
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool {
        normalized(lhs) == normalized(rhs)
    }
}

/// What is at a project folder before setup runs, read on the machine that
/// will hold it.
///
/// The sheet uses this to say what will happen to the folder while the
/// settings can still change. The setup script checks the same things again
/// when it runs, because the folder can change in between.
struct ProjectFolderInspection: Equatable {
    var exists = false
    var isDirectory = false
    var entryCount = 0
    var sampleEntries: [String] = []
    /// The folder with symlinks resolved, when it exists.
    var resolvedPath: String?
    /// The top of the Git work tree the folder (or, when it does not exist
    /// yet, its nearest existing parent) belongs to.
    var repositoryRoot: String?
    var origin: String?
    var branch: String?
    var hasChanges = false
    /// The first `<folder>-N` sibling that is missing or empty.
    var freeSibling: String?

    var isRepositoryRoot: Bool {
        guard let repositoryRoot, let resolvedPath else { return false }
        return repositoryRoot == resolvedPath
    }

    /// The repository the folder sits inside without being its top.
    var outerRepository: String? {
        guard let repositoryRoot, !isRepositoryRoot else { return nil }
        return repositoryRoot
    }

    static func script(for rawPath: String) -> String {
        let path = RemoteDirectoryLookup.singleLine(rawPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "p=\(quoted); "
            + "case \"$p\" in '~') p=\"$HOME\" ;; '~/'*) p=\"$HOME/${p#??}\" ;; esac; "
            + "tm_free() { for tm_i in 2 3 4 5 6 7 8 9; do tm_c=\"$p-$tm_i\"; "
            + "if [ ! -e \"$tm_c\" ] || { [ -d \"$tm_c\" ] && [ -z \"$(find \"$tm_c\" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)\" ]; }; "
            + "then printf 'free=%s\\n' \"$tm_c\"; return; fi; done; }; "
            + "if [ ! -e \"$p\" ]; then echo exists=0; tm_a=\"$p\"; "
            + "while [ ! -e \"$tm_a\" ] && [ \"$tm_a\" != / ]; do tm_a=$(dirname \"$tm_a\"); done; "
            + "if tm_top=$(git -C \"$tm_a\" rev-parse --show-toplevel 2>/dev/null); then "
            + "printf 'root=%s\\n' \"$(cd \"$tm_top\" && pwd -P)\"; fi; exit 0; fi; "
            + "echo exists=1; "
            + "if [ ! -d \"$p\" ]; then echo dir=0; tm_free; exit 0; fi; "
            + "echo dir=1; "
            + "printf 'entries=%s\\n' \"$(find \"$p\" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')\"; "
            + "find \"$p\" -mindepth 1 -maxdepth 1 2>/dev/null | head -3 "
            + "| while IFS= read -r tm_e; do printf 'sample=%s\\n' \"${tm_e##*/}\"; done; "
            + "printf 'path=%s\\n' \"$(cd \"$p\" && pwd -P)\"; "
            + "if tm_top=$(git -C \"$p\" rev-parse --show-toplevel 2>/dev/null); then "
            + "printf 'root=%s\\n' \"$(cd \"$tm_top\" && pwd -P)\"; "
            + "printf 'origin=%s\\n' \"$(git -C \"$p\" config --get remote.origin.url)\"; "
            + "printf 'branch=%s\\n' \"$(git -C \"$p\" symbolic-ref --short -q HEAD)\"; "
            + "[ -z \"$(git -C \"$p\" status --porcelain --untracked-files=no 2>/dev/null | head -1)\" ] "
            + "|| echo changes=1; fi; "
            + "tm_free"
    }

    static func parse(_ output: String) -> ProjectFolderInspection {
        var result = ProjectFolderInspection()
        for line in output.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals]
            let value = String(line[line.index(after: equals)...])
            switch key {
            case "exists": result.exists = value == "1"
            case "dir": result.isDirectory = value == "1"
            case "entries": result.entryCount = Int(value) ?? 0
            case "sample": result.sampleEntries.append(value)
            case "path": result.resolvedPath = value
            case "root": result.repositoryRoot = value
            case "origin": result.origin = value.isEmpty ? nil : value
            case "branch": result.branch = value.isEmpty ? nil : value
            case "changes": result.hasChanges = value == "1"
            case "free": result.freeSibling = value
            default: continue
            }
        }
        return result
    }

    /// Read the folder on this Mac (`host == nil`) or over ssh. nil when the
    /// read itself failed; setup still checks the folder when it runs.
    static func load(path: String, host: HostEntry?) async -> ProjectFolderInspection? {
        let script = script(for: path)
        let output: String
        do {
            if let host {
                guard let sshTarget = host.sshTarget, !sshTarget.isEmpty else { return nil }
                output = try await PeerHostReadinessChecker.runScript(
                    sshTarget: sshTarget,
                    port: host.sshPort,
                    identityFile: host.identityFile,
                    script: script,
                    timeoutSeconds: 15
                )
            } else {
                output = try await PeerProjectBootstrap.runLocalScript(script, timeoutSeconds: 10)
            }
        } catch {
            return nil
        }
        return parse(output)
    }

    enum Verdict: Equatable {
        /// Missing or empty: setup creates the project here.
        case willCreate
        /// Already the project's repository. Setup uses an empty project's as
        /// it is, and moves the leader's clone to the latest commit of its
        /// branch on origin; a clone on any other machine is only fetched.
        /// `requestedBranch` is set when the form asked for a branch other
        /// than the one checked out; setup switches the leader's clone to it.
        case reuse(branch: String?, hasChanges: Bool, requestedBranch: String? = nil)
        /// Setup would refuse this folder. `canOpenAsExisting` is true when
        /// the folder is worth keeping as the project instead.
        case blocked(reason: String, freeSibling: String?, canOpenAsExisting: Bool)

        var isBlocked: Bool {
            if case .blocked = self { return true }
            return false
        }
    }

    /// What setup will do with this folder, in the same order of checks as
    /// `PeerProjectBootstrap.script`. nil for an existing folder, which is
    /// the user's own and judged elsewhere.
    func verdict(sourceKind: ProjectSourceKind, gitURL: String, gitBranch: String = "") -> Verdict? {
        guard sourceKind != .existingFolder else { return nil }
        let url = gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // Without a URL there is nothing to compare the folder with yet.
        if sourceKind == .clone, url.isEmpty { return nil }
        func count(_ n: Int) -> String { n == 1 ? "1 item" : "\(n) items" }
        let samples = sampleEntries.isEmpty
            ? ""
            : " (\(sampleEntries.joined(separator: ", "))\(entryCount > sampleEntries.count ? ", …" : ""))"
        if exists, !isDirectory {
            return .blocked(
                reason: "This path is a file, not a folder.",
                freeSibling: freeSibling,
                canOpenAsExisting: false
            )
        }
        switch sourceKind {
        case .clone:
            if isRepositoryRoot {
                let origin = origin ?? ""
                if RepositoryIdentity.same(origin, url) {
                    let requested = gitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .reuse(
                        branch: branch,
                        hasChanges: hasChanges,
                        requestedBranch: requested.isEmpty || requested == branch ? nil : requested
                    )
                }
                return .blocked(
                    reason: origin.isEmpty
                        ? "This folder is a Git repository with no origin, not a clone of this repository."
                        : "This folder holds another repository (origin: \(origin)).",
                    freeSibling: freeSibling,
                    canOpenAsExisting: true
                )
            }
            if exists, entryCount > 0 {
                return .blocked(
                    reason: "This folder has \(count(entryCount))\(samples) and is not a clone of this repository.",
                    freeSibling: freeSibling,
                    canOpenAsExisting: true
                )
            }
            return .willCreate
        case .empty:
            if isRepositoryRoot {
                return .reuse(branch: branch, hasChanges: hasChanges)
            }
            if let outer = outerRepository ?? (exists ? nil : repositoryRoot) {
                return .blocked(
                    reason: "This folder is inside the Git repository \(outer).",
                    freeSibling: nil,
                    canOpenAsExisting: false
                )
            }
            if exists, entryCount > 0 {
                return .blocked(
                    reason: "This folder already has \(count(entryCount))\(samples).",
                    freeSibling: freeSibling,
                    canOpenAsExisting: true
                )
            }
            return .willCreate
        case .existingFolder:
            return nil
        }
    }
}

struct ProjectSource: Equatable {
    var kind: ProjectSourceKind
    /// The peer it lives on, or nil for this machine.
    var hostKey: String?
    /// The project's directory on that machine.
    var projectPath: String
    /// A repository to clone if the project is not there yet. Empty means the
    /// directory is expected to be, or to become, whatever the agents make it.
    var gitURL: String
    /// Branch checked out by the primary clone. Empty means the repository's
    /// remote default branch.
    var gitBranch: String
    /// Whether each member gets its own checkout.
    var isolateAgents: Bool

    init(
        hostKey: String?,
        projectPath: String,
        gitURL: String,
        gitBranch: String = "",
        isolateAgents: Bool,
        kind: ProjectSourceKind? = nil
    ) {
        self.kind = kind ?? (gitURL.isEmpty ? .empty : .clone)
        self.hostKey = hostKey
        self.projectPath = projectPath
        self.gitURL = gitURL
        self.gitBranch = gitBranch
        self.isolateAgents = isolateAgents
    }
}

/// What runs the project's leader pane.
///
/// `mode` is an agent CLI name (`claude`, `codex`, …) or `repl` for the manual
/// console. `model` is meaningless for `repl` and ignored there.
struct ProjectLeader: Equatable {
    var mode: String
    var model: String
    var effort: String = ""
    /// The machine that owns the leader pane.  This is deliberately distinct
    /// from `ProjectSource.hostKey`: a project can live on one peer while its
    /// leader is local, or the leader can be on another connected peer.
    ///
    /// Keeping the endpoint in the project request means later bootstrap
    /// stages never need to infer locality from a pane UUID (which is only
    /// unique within its creating host).
    var endpoint: LeaderEndpoint = .local
    var delegationLevel: ProjectDelegationLevel = .leaderFirst
}

/// A leader's address before (and after) it has a pane.  A remote pane ID is
/// not available when New Project is submitted, so host identity is the
/// durable part of the endpoint; the bootstrap protocol supplies its remote
/// surface reference later.
///
/// The explicit `.local` default is the migration path for every existing
/// in-memory/local team that predates peer-hosted leaders.
enum LeaderEndpoint: Hashable, Codable, Sendable {
    case local
    case peer(hostKey: String)

    private enum CodingKeys: String, CodingKey { case kind, hostKey }
    private enum Kind: String, Codable { case local, peer }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .local:
            self = .local
        case .peer:
            self = .peer(hostKey: try container.decode(String.self, forKey: .hostKey))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local:
            try container.encode(Kind.local, forKey: .kind)
        case let .peer(hostKey):
            try container.encode(Kind.peer, forKey: .kind)
            try container.encode(hostKey, forKey: .hostKey)
        }
    }

    var hostKey: String? {
        guard case let .peer(hostKey) = self else { return nil }
        return hostKey
    }
}

/// A surface owned by another peer.  A bare surface UUID is not enough here:
/// UUIDs are only unique inside the peer that created them, and using one as a
/// local pane identifier lets a relay pane accidentally be published again by
/// the next host it passes through.
struct RemoteRef: Hashable, Codable, Sendable {
    /// Stable peer identity, not an SSH target or a transient tunnel path.
    let hostPeerID: String
    let workspaceID: UUID
    /// nil means the remote workspace itself; a value addresses one leaf.
    let surfaceID: UUID?

    init(hostPeerID: String, workspaceID: UUID, surfaceID: UUID? = nil) {
        self.hostPeerID = hostPeerID
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
    }
}

/// A UI selection can point at a local pane or an address in a peer's
/// namespace.  Keeping the two cases distinct prevents callers from dropping
/// the host component while forwarding a selection across a peer boundary.
enum SelectionTarget: Hashable, Sendable {
    case local(workspaceID: UUID, surfaceID: UUID)
    case remote(RemoteRef)

    var workspaceID: UUID {
        switch self {
        case let .local(workspaceID, _): workspaceID
        case let .remote(ref): ref.workspaceID
        }
    }

    var surfaceID: UUID? {
        switch self {
        case let .local(_, surfaceID): surfaceID
        case let .remote(ref): ref.surfaceID
        }
    }
}
