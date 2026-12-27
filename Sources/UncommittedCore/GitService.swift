import Foundation
import os.log

private let log = Logger(subsystem: "nl.defrog.uncommitted", category: "git")

/// Classified representation of a git command failure. Cases are added
/// as we encounter real examples — unrecognised stderr falls through to
/// `.unknown` which preserves today's behaviour (raw stderr in the alert).
/// The point of classification is layered: a friendlier user-facing
/// message, an audit trail via os.log, and a hook for future smart
/// responses (auto-retry for transient failures, recovery buttons, etc).
public enum GitError: Equatable {
    /// `git pull --ff-only` refused because the local branch has commits
    /// the remote doesn't, and vice versa — not a fast-forward.
    case divergedFFOnly
    /// `git push` rejected because the local branch is behind the remote.
    case pushRejectedNonFastForward
    /// A `.git/*.lock` file blocked the operation — another git process
    /// is (or was) running. Transient in the common case; retried
    /// automatically before surfacing to the user.
    case lockFileExists
    /// The remote couldn't be reached at all — DNS failed, TCP connect
    /// refused or timed out, no route. Says something about this machine's
    /// network, not about the repo, so background schedulers shouldn't
    /// count it against the repo's back-off ladder.
    case networkUnreachable
    /// Fallback: git exited non-zero but we didn't recognise the stderr
    /// pattern. The raw text is preserved so the alert can still show it.
    case unknown(stderr: String, exitStatus: Int32)

    /// Short, user-facing explanation suitable for an alert body. For
    /// `.unknown` the caller falls back to the raw stderr.
    public var userMessage: String? {
        switch self {
        case .divergedFFOnly:
            return "Your branch and the remote have both moved on independently, so this can't be a clean fast-forward. Choose Rebase or Merge to reconcile them here, or open your git client to sort it out by hand."
        case .pushRejectedNonFastForward:
            return "The remote has commits your branch doesn't. Pull first, resolve any conflicts, then push again."
        case .lockFileExists:
            return "Another git process is using this repo. If nothing else is running, the lock file may be stale — delete the .lock file inside .git/ to clear it."
        case .networkUnreachable:
            return "Couldn't reach the remote. Check your network connection (or VPN) and try again."
        case .unknown:
            return nil
        }
    }

    /// Whether this error is transient and worth retrying automatically.
    public var isRetryable: Bool {
        switch self {
        case .lockFileExists: return true
        default: return false
        }
    }
}

public enum GitService {
    public struct ActionResult {
        public let success: Bool
        /// Captured stderr for use in error alerts. Nil on success.
        public let errorOutput: String?
        /// Classified failure kind. Nil on success.
        public let kind: GitError?

        public init(success: Bool, errorOutput: String?, kind: GitError? = nil) {
            self.success = success
            self.errorOutput = errorOutput
            self.kind = kind
        }
    }

    // MARK: - Entry points

    /// Reads repo status via `git status --porcelain=v2 --branch`. Returns
    /// nil if git fails or the output can't be parsed as a valid status.
    /// When the branch is ahead of or behind its upstream, follows up with
    /// `git log` to capture commit subjects for the tooltips.
    ///
    /// Uses `--no-optional-locks` so we never grab `index.lock`. Without
    /// this, every FSEvents-triggered status poll takes a brief lock that
    /// collides with concurrent git operations (other tools, CI, editor
    /// integrations running `git add`/`git commit` in the same repo).
    /// Uses `--untracked-files=all` so individual files inside untracked
    /// directories are counted, matching what other git tools show.
    public static func status(at url: URL) -> RepoStatus? {
        let result = execute(["--no-optional-locks", "status", "--porcelain=v2", "--branch", "--untracked-files=all"], at: url)
        guard result.exitStatus == 0 else {
            let stderrText = String(data: result.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DiagnosticsLog.shared.error("git", "status failed at \(url.path): exit \(result.exitStatus)\(stderrText.isEmpty ? "" : " — \(stderrText)")")
            return nil
        }
        guard let output = String(data: result.stdout, encoding: .utf8) else {
            DiagnosticsLog.shared.error("git", "status: non-UTF8 stdout at \(url.path)")
            return nil
        }
        guard var parsed = parse(output) else {
            DiagnosticsLog.shared.error("git", "status: parse returned nil at \(url.path)")
            return nil
        }

        // Git reports a linked worktree nested in the checkout as one
        // untracked directory. It is a checkout of this same repo, not
        // untracked work.
        if parsed.untrackedPaths.contains(where: { $0.hasSuffix("/") }) {
            let worktrees = linkedWorktreePaths(at: url)
            if !worktrees.isEmpty {
                parsed.untrackedPaths.removeAll {
                    $0.hasSuffix("/") && worktrees.contains(String($0.dropLast()))
                }
            }
        }

        if parsed.ahead > 0 {
            parsed.aheadCommits = commitSubjects(range: "@{u}..HEAD", at: url)
        }
        if parsed.behind > 0 {
            parsed.behindCommits = commitSubjects(range: "HEAD..@{u}", at: url)
        }
        parsed.branches = branchStatuses(at: url, current: parsed.branch)
        parsed.operation = operationInProgress(at: url)
        parsed.lastActivityDate = lastActivityDate(for: parsed, at: url)
        return parsed
    }

    /// Resolves the actual git directory for a repo. `.git` is a directory
    /// in a normal clone, but a *file* containing `gitdir: <path>` in
    /// worktrees and submodules — the marker files live behind that
    /// indirection. Relative gitdir paths resolve against the repo root.
    /// Public for the test runner.
    public static func gitDirectory(for repoURL: URL) -> URL? {
        let dotGit = repoURL.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue { return dotGit }

        guard let contents = try? String(contentsOf: dotGit, encoding: .utf8),
              let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else {
            return nil
        }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return repoURL.appendingPathComponent(path).standardizedFileURL
    }

    /// Repo-relative paths of the linked worktrees (`git worktree add`)
    /// that live inside this checkout, read from the `gitdir` pointer
    /// files under `<common git dir>/worktrees/`. Pure filesystem — no
    /// subprocess. Public for the test runner.
    public static func linkedWorktreePaths(at repoURL: URL) -> Set<String> {
        guard var gitDir = gitDirectory(for: repoURL) else { return [] }
        // A linked worktree's own git dir points back at the shared one.
        if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
            let path = common.trimmingCharacters(in: .whitespacesAndNewlines)
            gitDir = path.hasPrefix("/")
                ? URL(fileURLWithPath: path)
                : gitDir.appendingPathComponent(path).standardizedFileURL
        }
        let fm = FileManager.default
        let registry = gitDir.appendingPathComponent("worktrees")
        guard let entries = try? fm.contentsOfDirectory(atPath: registry.path) else { return [] }

        let root = repoURL.resolvingSymlinksInPath().path
        var result: Set<String> = []
        for entry in entries {
            let pointer = registry.appendingPathComponent(entry).appendingPathComponent("gitdir")
            guard let contents = try? String(contentsOf: pointer, encoding: .utf8) else { continue }
            // The pointer names the worktree's `.git` file.
            let worktree = URL(fileURLWithPath: contents.trimmingCharacters(in: .whitespacesAndNewlines))
                .deletingLastPathComponent().resolvingSymlinksInPath().path
            guard worktree.hasPrefix(root + "/") else { continue }
            result.insert(String(worktree.dropFirst(root.count + 1)))
        }
        return result
    }

    /// Detects a started-but-unfinished multi-step operation from the
    /// marker files git leaves in the git dir. Pure filesystem checks —
    /// no subprocess. Rebase is checked first: a rebase stopped on a
    /// conflict also writes CHERRY_PICK_HEAD (each rebased commit is
    /// cherry-picked internally), which must not read as "cherry-pick in
    /// progress". Public for the test runner.
    public static func operationInProgress(at repoURL: URL) -> RepoOperation? {
        guard let gitDir = gitDirectory(for: repoURL) else { return nil }
        let fm = FileManager.default
        let exists = { (name: String) in
            fm.fileExists(atPath: gitDir.appendingPathComponent(name).path)
        }
        if exists("rebase-merge") || exists("rebase-apply") { return .rebase }
        if exists("MERGE_HEAD") { return .merge }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("REVERT_HEAD") { return .revert }
        if exists("BISECT_LOG") { return .bisect }
        return nil
    }

    /// Per-branch ahead/behind for every local branch that tracks an upstream,
    /// from a single `git for-each-ref`. `%(upstream:track)` gives us the
    /// counts directly — no per-branch `rev-list`. Best-effort enrichment:
    /// empty on any error, never fails the surrounding status. `current` is
    /// the checked-out branch name so the parser can flag `isCurrent`.
    static func branchStatuses(at url: URL, current: String) -> [BranchStatus] {
        let format = "%(refname:short)%09%(upstream:short)%09%(upstream:track,nobracket)"
        let result = execute(["for-each-ref", "--format=\(format)", "refs/heads"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            return []
        }
        return parseBranchStatuses(output, current: current)
    }

    /// Parses the tab-separated `for-each-ref` output. Each line is
    /// `name<TAB>upstream<TAB>track`, where track is "", "gone", "ahead N",
    /// "behind N", or "ahead N, behind M". Branches with no upstream (empty
    /// second field) are dropped — nothing to pull or push against. Public so
    /// the test runner can exercise it directly.
    public static func parseBranchStatuses(_ output: String, current: String) -> [BranchStatus] {
        var result: [BranchStatus] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let name = String(fields[0])
            let upstream = String(fields[1])
            guard !upstream.isEmpty else { continue }
            let track = fields.count >= 3 ? String(fields[2]) : ""

            var ahead = 0
            var behind = 0
            var gone = false
            for token in track.split(separator: ",") {
                let parts = token.split(separator: " ", omittingEmptySubsequences: true)
                guard let key = parts.first else { continue }
                switch key {
                case "gone": gone = true
                case "ahead": if parts.count >= 2 { ahead = Int(parts[1]) ?? 0 }
                case "behind": if parts.count >= 2 { behind = Int(parts[1]) ?? 0 }
                default: break
                }
            }

            result.append(BranchStatus(
                name: name,
                upstream: upstream,
                ahead: ahead,
                behind: behind,
                isCurrent: name == current,
                isGone: gone
            ))
        }
        return result
    }

    /// Most recent timestamp of pending local work: the newest working-tree
    /// file modification (staged/unstaged/untracked) or, if commits sit
    /// unpushed, the newest unpushed commit — whichever is more recent. The
    /// UI reads "how long has this gone untouched" from the gap between this
    /// and now, so the *newest* change is what matters: a repo the user is
    /// still editing shouldn't read as abandoned just because it also holds
    /// one old file. Pull-only "behind" state is deliberately excluded. nil
    /// when nothing is pending or no timestamp could be read.
    static func lastActivityDate(for status: RepoStatus, at url: URL) -> Date? {
        var candidates: [Date] = []
        if let m = latestWorkingTreeModification(
            paths: status.stagedPaths + status.unstagedPaths + status.untrackedPaths,
            relativeTo: url
        ) {
            candidates.append(m)
        }
        if status.ahead > 0, let c = latestUnpushedCommitDate(at: url) {
            candidates.append(c)
        }
        return candidates.max()
    }

    /// Newest modification date across the given repo-relative paths. Files
    /// that no longer exist (e.g. a staged deletion) are skipped — their
    /// mtime isn't meaningful. Public for the test runner.
    public static func latestWorkingTreeModification(paths: [String], relativeTo repo: URL) -> Date? {
        let fm = FileManager.default
        var latest: Date?
        for rel in paths {
            let fileURL = repo.appendingPathComponent(rel)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            if latest == nil || mtime > latest! { latest = mtime }
        }
        return latest
    }

    /// Committer timestamp of the newest unpushed commit. `git log -1` over
    /// `@{u}..HEAD` is newest-first, so the single line is HEAD's own commit
    /// time (`%ct`, Unix seconds). nil on any error.
    private static func latestUnpushedCommitDate(at url: URL) -> Date? {
        let result = execute(["log", "-1", "@{u}..HEAD", "--format=%ct"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8),
              let ct = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return Date(timeIntervalSince1970: TimeInterval(ct))
    }

    /// Number of commits in `to` that are not in `from` (`git rev-list
    /// --count from..to`). nil when either end is unknown in this clone,
    /// so a caller never mistakes "can't tell" for zero.
    public static func commitCount(from: String, to: String, at url: URL) -> Int? {
        // Both ends come from outside (GitHub, the status cache): never
        // let one be read as an option.
        guard !from.hasPrefix("-"), !to.hasPrefix("-") else { return nil }
        let result = execute(["rev-list", "--count", "\(from)..\(to)"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            return nil
        }
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Subjects of the newest `limit` commits `commitCount(from:to:at:)`
    /// counts, newest first. One entry per commit, also for a commit
    /// without a subject, so the length can be checked against the count.
    /// Empty on any error.
    public static func commitSubjects(from: String, to: String, limit: Int, at url: URL) -> [String] {
        guard !from.hasPrefix("-"), !to.hasPrefix("-"), limit > 0 else { return [] }
        let result = execute(["log", "-n", "\(limit)", "--format=%s", "\(from)..\(to)"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            return []
        }
        var lines = output.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines.map { $0.isEmpty ? "(no subject)" : $0 }
    }

    /// Runs `git log <range> --format=%s` and returns each commit's subject
    /// (first line only, which is what `%s` gives us). Empty on any error —
    /// callers treat this as a best-effort enrichment, never a failure.
    private static func commitSubjects(range: String, at url: URL) -> [String] {
        let result = execute(["log", range, "--format=%s"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            return []
        }
        return output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// Prepended to any command that talks to a remote so a broken
    /// network fails fast instead of hanging on libcurl's default
    /// retry timeline. If the transfer drops below 1 KB/s for 20
    /// continuous seconds, git aborts with a "transfer closed" error.
    /// A healthy pull/push even on a weak wifi link stays well above
    /// this; a disconnected machine dies in ~20s.
    private static let lowSpeedGuard: [String] = [
        "-c", "http.lowSpeedLimit=1000",
        "-c", "http.lowSpeedTime=20",
    ]

    public static func push(at url: URL) -> ActionResult {
        remoteAction(Self.lowSpeedGuard + ["push"], at: url)
    }

    /// Pull arguments for a given reconciliation strategy. Pure and public so
    /// tests can assert the flag mapping without invoking git. `--ff-only`
    /// refuses a diverged branch; `--rebase` replays local commits; `--no-rebase`
    /// makes a merge commit.
    public static func pullArguments(strategy: PullStrategy) -> [String] {
        switch strategy {
        case .ffOnly: return ["pull", "--ff-only"]
        case .rebase: return ["pull", "--rebase"]
        case .merge:  return ["pull", "--no-rebase"]
        }
    }

    /// Runs `git pull` with the caller's reconciliation strategy. `.ffOnly`
    /// (the default) fails loudly on a diverged branch rather than merging or
    /// rebasing without intent; `.rebase`/`.merge` reconcile a divergence.
    public static func pull(at url: URL, strategy: PullStrategy = .ffOnly) -> ActionResult {
        remoteAction(Self.lowSpeedGuard + Self.pullArguments(strategy: strategy), at: url)
    }

    /// Fast-forwards a *non-checked-out* local branch to its upstream without a
    /// checkout: `git fetch <remote> <remoteBranch>:<localBranch>`. The refspec
    /// has no leading `+`, so git rejects a non-fast-forward (diverged) update
    /// rather than clobbering local commits, and git itself refuses to update
    /// the currently checked-out branch — callers only use this for others.
    public static func pullBranch(
        at url: URL,
        remote: String,
        remoteBranch: String,
        localBranch: String
    ) -> ActionResult {
        remoteAction(Self.lowSpeedGuard + ["fetch", remote, "\(remoteBranch):\(localBranch)"], at: url)
    }

    /// Pushes a single local branch to its upstream by explicit refspec, so the
    /// result doesn't depend on the user's `push.default`. No `--force`: a
    /// diverged branch is rejected by the remote rather than overwritten.
    public static func pushBranch(
        at url: URL,
        remote: String,
        localBranch: String,
        remoteBranch: String
    ) -> ActionResult {
        remoteAction(Self.lowSpeedGuard + ["push", remote, "\(localBranch):\(remoteBranch)"], at: url)
    }

    /// Deletes a local branch with `-D`. Only offered by the UI for
    /// branches whose upstream is gone, and only after an explicit
    /// confirmation: `-d` is not an option because a squash-merged branch
    /// never registers as merged into HEAD and would be refused.
    public static func deleteBranch(at url: URL, name: String) -> ActionResult {
        action(["branch", "-D", name], at: url)
    }

    /// Background fetch from the given remotes (see `fetchRemotes(at:)`).
    /// `--quiet --no-tags --prune` keeps chatter low and removes server-side
    /// gone branches. Used by the `FetchScheduler`; goes through the same
    /// execute() pipeline as push/pull so SIGKILL-on-timeout still applies
    /// for stuck ssh helpers.
    ///
    /// Every remote is tried, also after an earlier one failed. The result
    /// is a failure when any of them failed. A failure of the repository
    /// itself is reported before an unreachable network, because only the
    /// first kind counts towards the back-off.
    ///
    /// `isCancelled` is checked before each remote, so a push or pull waits
    /// for one remote at most. Returns nil when it stopped the fetch.
    public static func fetch(
        at url: URL,
        remotes: [String],
        isCancelled: () -> Bool = { false }
    ) -> ActionResult? {
        var failures: [ActionResult] = []
        for remote in remotes {
            if isCancelled() { return nil }
            let result = remoteAction(Self.lowSpeedGuard + ["fetch", "--quiet", "--no-tags", "--prune", remote], at: url)
            if !result.success { failures.append(result) }
        }
        return failures.first { $0.kind != .networkUnreachable }
            ?? failures.first
            ?? ActionResult(success: true, errorOutput: nil)
    }

    /// Returns the URL configured for the named remote (default: `origin`),
    /// or nil when the remote isn't configured or `git remote get-url`
    /// fails. Used by the GitHub status feature to discover the
    /// `owner/repo` slug — empty means "skip this repo for GitHub calls."
    public static func remoteURL(at url: URL, name: String = "origin") -> String? {
        let result = execute(["remote", "get-url", name], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            return nil
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The remotes the ahead/behind counts depend on: every remote a local
    /// branch tracks, plus `origin` when it exists. When neither applies,
    /// the only remote there is. Empty means there is nothing to fetch, and
    /// the FetchScheduler then treats the repo as one without a remote.
    ///
    /// A remote whose fetch writes to local branches is never included.
    public static func fetchRemotes(at url: URL) -> [String] {
        let result = execute(["remote"], at: url)
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else {
            // On error, assume `origin` — we'd rather attempt a fetch and
            // let it fail than silently disable a real repo because a
            // single `git remote` invocation hiccupped.
            return ["origin"]
        }
        let names = output.split(separator: "\n").map(String.init)
        guard !names.isEmpty, let unsafe = remotesWritingLocalBranches(at: url) else { return [] }
        let configured = names.filter { !unsafe.contains($0) }

        let refs = execute(["for-each-ref", "--format=%(upstream:remotename)", "refs/heads"], at: url)
        // Without the list of tracked remotes, fetching all of them is
        // better than reporting that there is none.
        guard refs.exitStatus == 0 else { return configured }
        let tracked = Set((String(data: refs.stdout, encoding: .utf8) ?? "")
            .split(separator: "\n").map(String.init))
        // Selecting from the configured remotes also drops ".", which git
        // reports for a branch that tracks another local branch.
        let selected = configured.filter { $0 == "origin" || tracked.contains($0) }
        if selected.isEmpty && names.count == 1 { return configured }
        return selected
    }

    /// Remotes whose fetch refspec stores refs in `refs/heads/`, such as one
    /// added with `git remote add --mirror=fetch`. Fetching those with
    /// `--prune` overwrites and deletes local branches. nil when the
    /// configuration can't be read.
    private static func remotesWritingLocalBranches(at url: URL) -> Set<String>? {
        let result = execute(["config", "-z", "--get-regexp", "^remote\\..*\\.fetch$"], at: url)
        // Exit status 1 means that no remote has a fetch refspec.
        if result.exitStatus == 1 { return [] }
        guard result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8) else { return nil }
        var remotes: Set<String> = []
        for entry in output.split(separator: "\0") {
            // `remote.<name>.fetch<LF><refspec>`
            guard let newline = entry.firstIndex(of: "\n") else { continue }
            let name = entry[..<newline].dropFirst("remote.".count).dropLast(".fetch".count)
            let refspec = entry[entry.index(after: newline)...]
            guard let colon = refspec.firstIndex(of: ":") else { continue }
            let destination = refspec[refspec.index(after: colon)...].prefix { $0 != "*" }
            guard !destination.isEmpty else { continue }
            // A destination without `refs/` is a local branch name.
            if !destination.hasPrefix("refs/")
                || destination.hasPrefix("refs/heads/")
                || "refs/heads/".hasPrefix(destination) {
                remotes.insert(String(name))
            }
        }
        return remotes
    }

    // MARK: - Shared process runner

    private struct ExecuteResult {
        let exitStatus: Int32
        let stdout: Data
        let stderr: Data
        let launchFailure: Error?
    }

    /// After git exits, how long we wait for the stdout/stderr pipes to
    /// drain to EOF. Should be near-instant in the normal case — git is
    /// the only writer, so EOF fires the moment the process dies. If a
    /// child subprocess (credential helper, etc) inherited our pipe FDs
    /// and stays alive past git's exit, EOF is blocked on that child, so
    /// we bail after this timeout and kill the process group. The real
    /// termination status still comes from git itself — the drain timeout
    /// just caps how long we wait to collect its stderr text.
    private static let pipeDrainTimeoutSeconds: Int = 2

    /// Baseline environment for every git invocation. Disables ssh
    /// ControlMaster multiplexing so that the ssh child git spawns for
    /// network ops (fetch/pull/push) exits cleanly with git instead of
    /// forking a long-lived master process that inherits — and holds
    /// open — our stdout/stderr pipes past git's own exit. Without this,
    /// the drain loop stalls until `pipeDrainTimeoutSeconds`, the process
    /// group gets SIGKILL'd, and a successful pull gets reported as a
    /// "background helper kept pipes open" failure.
    ///
    /// Honours an existing `GIT_SSH_COMMAND` if the user has one set —
    /// we only inject defaults when nothing is configured, so a custom
    /// ssh wrapper still wins.
    private static func buildEnvironment() -> [String: String] {
        var env = ChildEnvironment.base
        if env["GIT_SSH_COMMAND"] == nil {
            env["GIT_SSH_COMMAND"] = "ssh -o ControlMaster=no -o ControlPath=none"
        }
        return env
    }

    /// Runs `/usr/bin/git <args>` in `url` with stdout and stderr captured
    /// concurrently on background queues.
    ///
    /// The concurrent drain is necessary to avoid a ~64KB pipe-buffer
    /// deadlock: if we read one pipe sequentially, git can block writing
    /// the other one and deadlock.
    ///
    /// We wait for the process to exit *first* — this is unbounded on
    /// purpose, so a legitimately slow git operation (large fetch, slow
    /// network) has all the time it needs. Only *after* git has exited
    /// do we apply a short timeout to the pipe drain. In the happy path
    /// the pipes see EOF instantly when git dies and this is a no-op. In
    /// the pathological case where a child subprocess kept our pipe FDs
    /// open past git's exit, the short timeout detects that, kills the
    /// process group to sever the children, and force-closes our FDs.
    private static func execute(_ args: [String], at url: URL) -> ExecuteResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = url
        process.arguments = args
        process.environment = buildEnvironment()

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return ExecuteResult(exitStatus: -1, stdout: Data(), stderr: Data(), launchFailure: error)
        }

        // Concurrent drain — neither pipe can starve the other.
        let group = DispatchGroup()
        let concurrentQueue = DispatchQueue(label: "nl.defrog.uncommitted.pipe-drain", attributes: .concurrent)

        var stdoutData = Data()
        var stderrData = Data()

        // Drain via `read(upToCount:)` which is the Swift-throwing API.
        // `readDataToEndOfFile()` goes through Obj-C `readDataOfLength:`
        // and raises an NSException (not a Swift error) when the kernel
        // returns an error on the pending read — e.g. after we SIGKILL
        // the process group to clean up stuck ssh helpers. NSExceptions
        // can't be caught from Swift and propagate out as app crashes.
        func drain(_ handle: FileHandle) -> Data {
            var data = Data()
            do {
                while let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
                    data.append(chunk)
                }
            } catch {
                // Reader was force-closed or the remote end errored —
                // return whatever we managed to collect.
            }
            return data
        }

        group.enter()
        concurrentQueue.async {
            stdoutData = drain(stdoutPipe.fileHandleForReading)
            group.leave()
        }

        group.enter()
        concurrentQueue.async {
            stderrData = drain(stderrPipe.fileHandleForReading)
            group.leave()
        }

        // Wait unbounded for git to actually finish its work.
        process.waitUntilExit()

        // Git is dead. Pipe drains SHOULD be done (or finishing right now)
        // because EOF fires when the last writer closes. If they're still
        // blocked, a child subprocess inherited our pipe FDs.
        let drained = group.wait(timeout: .now() + .seconds(pipeDrainTimeoutSeconds))

        if drained == .timedOut {
            // Sever any surviving children from the pipes by killing the
            // process group. git itself is already gone; this only targets
            // credential helpers or other subprocesses that inherited our
            // pipe FDs. ssh ControlMaster is disabled via GIT_SSH_COMMAND
            // so that specific offender shouldn't reach us any more.
            let pgid = getpgid(process.processIdentifier)
            if pgid > 0 {
                Foundation.kill(-pgid, SIGKILL)
            }

            // Force-close our read ends so the dangling readers see EOF
            // on their next read attempt and release their closure captures.
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()

            // Trust git's own termination status — the drain timeout only
            // tells us "we couldn't collect all of stderr," not "the command
            // failed." Returning whatever stderr we did manage to buffer
            // before the timeout keeps any classified-error messages intact
            // on a genuine failure, and lets a successful exit flow straight
            // through to the success path on the caller side without a
            // spurious "Pull failed" dialog.
            return ExecuteResult(
                exitStatus: process.terminationStatus,
                stdout: stdoutData,
                stderr: stderrData,
                launchFailure: nil
            )
        }

        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()

        return ExecuteResult(
            exitStatus: process.terminationStatus,
            stdout: stdoutData,
            stderr: stderrData,
            launchFailure: nil
        )
    }

    /// How long to watch a lock file before giving up.
    private static let lockWatchTimeout: TimeInterval = 5.0

    /// `action()` for anything that talks to a remote. Holds the repo's
    /// `RepoGitLock` for the duration, so a user's pull/push and a background
    /// fetch on the same repo queue up instead of overlapping — two git
    /// processes writing `.git/FETCH_HEAD` at once tear it, and the pull then
    /// fails with "Cannot rebase onto multiple branches". Local-only commands
    /// stay on the unlocked path; they don't touch FETCH_HEAD and git's own
    /// ref/index locking covers them.
    private static func remoteAction(_ args: [String], at url: URL) -> ActionResult {
        RepoGitLock.shared.withLock(url) {
            action(args, at: url)
        }
    }

    private static func action(_ args: [String], at url: URL) -> ActionResult {
        let firstResult = singleAttempt(args, at: url)
        guard !firstResult.success, case .lockFileExists = firstResult.kind else {
            return firstResult
        }

        // Try to watch the lock file for deletion rather than sleeping
        // blindly. Falls back to a short sleep if we can't parse the
        // path or open the file.
        let lockPath = Self.lockFilePath(from: firstResult.errorOutput ?? "")
        if let lockPath {
            let cleared = waitForLockRelease(path: lockPath, timeout: lockWatchTimeout)
            if cleared {
                log.info("lock file released, retrying at \(url.path, privacy: .public)")
            } else {
                log.info("lock file still present after \(lockWatchTimeout)s at \(url.path, privacy: .public)")
            }
        } else {
            // Couldn't parse lock path — short sleep as fallback.
            log.info("could not parse lock path, sleeping before retry at \(url.path, privacy: .public)")
            Thread.sleep(forTimeInterval: 1.0)
        }

        return singleAttempt(args, at: url)
    }

    /// Extracts the `.lock` file path from git's stderr.
    /// Pattern: `Unable to create '<path>.lock': File exists.`
    private static func lockFilePath(from stderr: String) -> String? {
        guard let range = stderr.range(of: "'[^']+\\.lock'", options: .regularExpression) else {
            return nil
        }
        return String(stderr[range].dropFirst().dropLast())
    }

    /// Watches a lock file using a GCD file-system source (`O_EVTONLY`)
    /// and returns `true` as soon as the file is deleted, or `false` if
    /// the timeout expires. If the file is already gone when we try to
    /// open it, returns `true` immediately.
    private static func waitForLockRelease(path: String, timeout: TimeInterval) -> Bool {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            // File already gone — retry right away.
            return true
        }
        defer { close(fd) }

        let semaphore = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .delete,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { semaphore.signal() }
        source.resume()

        let result = semaphore.wait(timeout: .now() + timeout)
        source.cancel()
        return result == .success
    }

    private static func singleAttempt(_ args: [String], at url: URL) -> ActionResult {
        let result = execute(args, at: url)

        if let launchFailure = result.launchFailure {
            DiagnosticsLog.shared.error("git", "launch failed at \(url.path): \(launchFailure.localizedDescription)")
            return ActionResult(
                success: false,
                errorOutput: launchFailure.localizedDescription,
                kind: nil
            )
        }

        if result.exitStatus == 0 {
            return ActionResult(success: true, errorOutput: nil, kind: nil)
        }

        let text = String(data: result.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = !text.isEmpty ? text : "git exited with status \(result.exitStatus)"
        let kind = classify(exitStatus: result.exitStatus, stderr: text)
        // Lock collisions are retried automatically by action() and are
        // usually transient — log them as warnings so they don't stick as
        // the "last error" in Settings when the retry succeeds.
        let level: DiagnosticsLog.Level = kind.isRetryable ? .warning : .error
        DiagnosticsLog.shared.log(level, "git", "git \(args.joined(separator: " ")) failed at \(url.path): \(String(describing: kind)) — \(text)")
        return ActionResult(success: false, errorOutput: message, kind: kind)
    }

    /// Pattern-match known failure modes from stderr. Conservative on
    /// purpose: anything unrecognised stays `.unknown` and the alert
    /// shows the raw output unchanged. Add new cases as we meet them.
    /// Public so tests can exercise the patterns directly.
    public static func classify(exitStatus: Int32, stderr: String) -> GitError {
        let lower = stderr.lowercased()

        // `git pull --ff-only` failure. Git phrases this two different
        // ways depending on version and locale, so we check both.
        if lower.contains("not possible to fast-forward")
            || lower.contains("diverging branches can't be fast-forwarded") {
            return .divergedFFOnly
        }

        // `git push` rejection. The canonical signal is a "[rejected]"
        // ref line followed by "(non-fast-forward)" in the same block,
        // plus "failed to push some refs to" as a secondary hint.
        if lower.contains("(non-fast-forward)")
            || (lower.contains("[rejected]") && lower.contains("failed to push some refs")) {
            return .pushRejectedNonFastForward
        }

        // Lock file collision: another git process holds a lock on the
        // index or a ref. Matches both `.git/index.lock` and ref-level
        // locks like `.git/refs/heads/main.lock`.
        if lower.contains("unable to create") && lower.contains(".lock") && lower.contains("file exists") {
            return .lockFileExists
        }

        // Network down / host unreachable. Phrasing differs between curl
        // (https remotes) and ssh, so match the common fragments of both.
        // "Operation too slow" is git aborting on our own
        // http.lowSpeedLimit — same root cause, a link that's gone away.
        let networkFragments = [
            "could not resolve host",
            "could not resolve hostname",
            "couldn't connect to server",
            "failed to connect to",
            "network is unreachable",
            "connection timed out",
            "operation timed out",
            "no route to host",
            "operation too slow",
        ]
        if networkFragments.contains(where: lower.contains) {
            return .networkUnreachable
        }

        return .unknown(stderr: stderr, exitStatus: exitStatus)
    }

    // MARK: - Parser

    /// Parses `git status --porcelain=v2 --branch` output. Returns nil if the
    /// output is missing the `branch.oid` header, which git always emits for a
    /// real repository — if it's absent, something is wrong and we'd rather
    /// preserve the previous status than record a bogus "clean" state.
    /// Public so the test runner can exercise it directly.
    public static func parse(_ output: String) -> RepoStatus? {
        var branch = "(detached)"
        var headOid: String?
        var ahead = 0
        var behind = 0
        var stagedPaths: [String] = []
        var unstagedPaths: [String] = []
        var untrackedPaths: [String] = []
        var deletedPaths: [String] = []
        var conflictedPaths: [String] = []

        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let head = line.first else { continue }

            switch head {
            case "#":
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { continue }
                switch parts[1] {
                case "branch.oid":
                    if parts.count >= 3 { headOid = String(parts[2]) }
                case "branch.head":
                    if parts.count >= 3 { branch = String(parts[2]) }
                case "branch.ab":
                    if parts.count >= 4 {
                        ahead = Int(parts[2].dropFirst()) ?? 0
                        behind = Int(parts[3].dropFirst()) ?? 0
                    }
                default: break
                }

            case "1":
                // `1 XY sub mH mI mW hH hI path` — path may contain spaces,
                // so cap the split at 8 so everything after the 8th space is
                // treated as one path field.
                let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard parts.count >= 9 else { continue }
                let xy = parts[1]
                let path = String(parts[8])
                recordEntry(xy: xy, path: path, stagedPaths: &stagedPaths, unstagedPaths: &unstagedPaths, deletedPaths: &deletedPaths)

            case "2":
                // Renamed/copied: `2 XY sub mH mI mW hH hI Xscore path\torigPath`.
                // One extra field (the similarity score), then the path field
                // carries both paths separated by a tab — we only want `path`.
                let parts = line.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                guard parts.count >= 10 else { continue }
                let xy = parts[1]
                let pathField = parts[9]
                let path = String(pathField.split(separator: "\t").first ?? pathField)
                recordEntry(xy: xy, path: path, stagedPaths: &stagedPaths, unstagedPaths: &unstagedPaths, deletedPaths: &deletedPaths)

            case "u":
                // Unmerged: `u XY sub m1 m2 m3 mW h1 h2 h3 path` — ten
                // fields before the path, which may contain spaces. These
                // are the files blocking a merge/rebase; they belong in
                // their own bucket, not in staged/unstaged.
                let parts = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard parts.count >= 11 else { continue }
                conflictedPaths.append(String(parts[10]))

            case "?":
                // `? path` — everything after the space-after-? is the path.
                let afterMarker = line.index(line.startIndex, offsetBy: 2, limitedBy: line.endIndex) ?? line.endIndex
                guard afterMarker < line.endIndex else { continue }
                untrackedPaths.append(String(line[afterMarker...]))

            default:
                break
            }
        }

        // Require at least a branch.oid — every healthy repo emits one.
        // Without it we can't trust that "no entry lines" actually means "clean".
        guard headOid != nil else { return nil }

        return RepoStatus(
            branch: branch,
            headOid: headOid,
            ahead: ahead,
            behind: behind,
            stagedPaths: stagedPaths,
            unstagedPaths: unstagedPaths,
            untrackedPaths: untrackedPaths,
            deletedPaths: deletedPaths,
            conflictedPaths: conflictedPaths
        )
    }

    private static func recordEntry(
        xy: Substring,
        path: String,
        stagedPaths: inout [String],
        unstagedPaths: inout [String],
        deletedPaths: inout [String]
    ) {
        let chars = Array(xy)
        guard chars.count >= 2 else { return }
        // A deletion in either axis is a deleted file — surface it as its own
        // category rather than folding it into staged/unstaged "modified".
        if chars[0] == "D" || chars[1] == "D" {
            deletedPaths.append(path)
            return
        }
        if chars[0] != "." { stagedPaths.append(path) }
        if chars[1] != "." { unstagedPaths.append(path) }
    }
}
