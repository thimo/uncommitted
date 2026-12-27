import Foundation
import Combine
import AppKit
import os.log

private let log = Logger(subsystem: "nl.defrog.uncommitted", category: "fetch-scheduler")

/// Runs `git fetch` on tracked repos in the background at a tiered cadence
/// (24h for repos active in the last 7 days, 7d otherwise). Failures back
/// off exponentially up to a 30-day cap, then the repo is treated as
/// disabled until a manual fetch revives it. See docs/auto-fetch.md.
public final class FetchScheduler: ObservableObject {
    /// Number of `git fetch` operations currently running. Drives the
    /// header refresh button's spinner so Option-click manual fetches
    /// surface as "busy." Incremented before dispatch, decremented on
    /// completion (both on the main thread).
    @Published public private(set) var inFlightFetches: Int = 0

    /// URLs whose `git fetch` is currently running. Drives the per-repo
    /// spinner in the hover detail panel.
    @Published public private(set) var inFlightURLs: Set<URL> = []

    /// How often the scheduler wakes up to look for work. Each tick is
    /// cheap when there's nothing to do.
    public static let tickInterval: TimeInterval = 5 * 60
    /// Delay before the very first tick after `start()`. Avoids slamming
    /// the network during app launch.
    public static let startupDelay: TimeInterval = 2 * 60
    /// Maximum simultaneous `git fetch` invocations.
    public static let parallelLimit: Int = 3

    /// Cadence for repos with recent local activity.
    public static let activeInterval: TimeInterval = 24 * 60 * 60
    /// Cadence for everything else.
    public static let idleInterval: TimeInterval = 7 * 24 * 60 * 60
    /// "Active" if the HEAD reflog moved within this window.
    public static let activeThreshold: TimeInterval = 7 * 24 * 60 * 60
    /// Minimum age before the popup-open sweep re-fetches a repo. Opening
    /// the popup is the moment the answer has to be true, so this is much
    /// shorter than either tier — but repeatedly opening the popup must
    /// not turn into repeated network traffic.
    public static let openInterval: TimeInterval = 15 * 60
    /// Once the back-off interval would exceed this, the repo is disabled
    /// and the scheduler stops touching it until a manual fetch.
    public static let maxBackoff: TimeInterval = 30 * 24 * 60 * 60

    private let configStore: ConfigStore
    private let repoStore: RepoStore
    private let fetchStateStore: FetchStateStore

    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()
    /// True once `stop()` has been called. In-flight fetch operations
    /// check this before talking to git AND before posting their main-
    /// thread completion blocks, so disabling the toggle while fetches
    /// are running can't write stale state into FetchStateStore.
    private var stopped: Bool = true
    /// URLs whose remotes have been verified during this app run.
    /// Spec says noRemote is re-checked once per launch — we use a
    /// per-launch Set so the check fires exactly once per repo per
    /// launch rather than being tied to whether `lastAttemptAt` is nil
    /// (which silently skips repos whose remote was added or removed
    /// between sessions). Mutated only on the main thread.
    private var remoteCheckedThisLaunch = Set<String>()
    /// In-flight fetch operations keyed by repo URL so push/pull can
    /// cancel a running fetch before starting its own git operation.
    private var inFlightOperations: [URL: Operation] = [:]
    /// Bounded by `parallelLimit` via `maxConcurrentOperationCount`. We
    /// don't reuse the existing GitService dispatch queues because the
    /// fetch operation needs strict parallelism limits and a separate
    /// QoS so a runaway fetch can't starve the user-initiated push/pull
    /// path.
    private let fetchQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "nl.defrog.uncommitted.fetch-scheduler"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = FetchScheduler.parallelLimit
        return q
    }()

    public init(
        configStore: ConfigStore,
        repoStore: RepoStore,
        fetchStateStore: FetchStateStore
    ) {
        self.configStore = configStore
        self.repoStore = repoStore
        self.fetchStateStore = fetchStateStore

        // Track the toggle. Off → stop. On → start (after the startup delay).
        configStore.$config
            .map(\.fetchFromRemotes)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if enabled {
                    self?.start()
                } else {
                    self?.stop()
                }
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    deinit {
        timer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Start / stop

    public func start() {
        stop()
        stopped = false
        // Schedule a one-shot timer for the startup delay, then switch to
        // the recurring tick. This avoids firing immediately when the app
        // launches with the toggle on.
        timer = Timer.scheduledTimer(
            withTimeInterval: Self.startupDelay,
            repeats: false
        ) { [weak self] _ in
            self?.tick()
            self?.scheduleRecurring()
        }
    }

    public func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
        // cancelAllOperations only marks queued operations; running
        // ones must self-check `stopped` (they do, via the closures
        // captured in enqueueFetch). Cancelling here just prevents
        // anything sitting in the queue from spawning a git process.
        fetchQueue.cancelAllOperations()
    }

    private func scheduleRecurring() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(
            withTimeInterval: Self.tickInterval,
            repeats: true
        ) { [weak self] _ in
            self?.tick()
        }
    }

    @objc private func handleSystemWake() {
        // Don't fire all overdue work in one burst — let the normal cadence
        // catch up over the next few ticks. Just make sure the timer is
        // still alive (sleep can pause it on some macOS versions).
        guard configStore.config.fetchFromRemotes else { return }
        if timer == nil {
            scheduleRecurring()
        }
    }

    // MARK: - Tick

    private func tick() {
        let now = Date()
        let candidates = repoStore.repos.filter { repo in
            let state = effectiveState(for: repo)
            if state.noRemote { return false }
            if Self.isDisabled(state) { return false }
            return shouldFetch(repo: repo, state: state, now: now)
        }
        // The OperationQueue's maxConcurrentOperationCount enforces the
        // parallel limit. We can enqueue everything and let the queue
        // drain; remaining work just waits its turn this tick.
        for repo in candidates {
            enqueueFetch(repo: repo, manual: false)
        }
    }

    /// The stored state, with `noRemote` cleared when it has to be checked
    /// again.
    private func effectiveState(for repo: Repo) -> FetchState {
        var state = fetchStateStore.state(for: repo.url)
        state.noRemote = Self.isKnownWithoutRemote(
            state: state,
            checkedThisLaunch: remoteCheckedThisLaunch.contains(repo.url.standardizedFileURL.path),
            branches: repo.status?.branches ?? []
        )
        return state
    }

    /// Whether a stored `noRemote` still holds. It is checked again once per
    /// launch, and as soon as a branch tracks a remote. Public for the test
    /// runner.
    public static func isKnownWithoutRemote(
        state: FetchState,
        checkedThisLaunch: Bool,
        branches: [BranchStatus]
    ) -> Bool {
        // An upstream without a remote branch part is another local branch.
        state.noRemote && checkedThisLaunch && !branches.contains { !$0.remoteBranch.isEmpty }
    }

    /// True if this repo is overdue based on its tier (active vs idle)
    /// and any back-off from prior failures.
    private func shouldFetch(repo: Repo, state: FetchState, now: Date) -> Bool {
        Self.shouldFetch(active: Self.isActive(repoURL: repo.url, now: now), state: state, now: now)
    }

    /// Pure-function counterpart of `shouldFetch(repo:state:now:)`.
    /// Public so unit tests can drive it without a real Repo on disk.
    public static func shouldFetch(active: Bool, state: FetchState, now: Date) -> Bool {
        guard let last = state.lastAttemptAt else {
            // Never tried — fetch on the first eligible tick.
            return true
        }
        let interval = nextInterval(active: active, state: state)
        return now.timeIntervalSince(last) >= interval
    }

    /// Returns the wait interval before the next attempt: the tier base
    /// interval, doubled for each consecutive failure, capped at maxBackoff.
    /// Public so unit tests can verify the back-off ladder directly.
    public static func nextInterval(active: Bool, state: FetchState) -> TimeInterval {
        let base = active ? Self.activeInterval : Self.idleInterval
        let failures = state.consecutiveFailures
        guard failures > 0 else { return base }
        let multiplier = pow(2.0, Double(failures - 1))
        return min(base * multiplier, Self.maxBackoff)
    }

    /// "Active" if a HEAD-moving git operation happened within the activity
    /// window. The signal is the mtime of `logs/HEAD` — the HEAD reflog,
    /// which git appends to on commit, checkout, merge, pull, rebase and
    /// reset.
    ///
    /// `.git/HEAD` on its own is *not* a usable proxy, which is what this
    /// used to read: that file is only rewritten when HEAD itself changes
    /// (a branch switch), so a repo you commit to every day without ever
    /// leaving the branch looks untouched after a week and gets demoted to
    /// the 7-day idle tier — exactly the repo the 24h tier exists for. We
    /// still consult it as a fallback for repos with reflogs disabled
    /// (`core.logAllRefUpdates=false`), and take whichever is newer.
    ///
    /// Public so unit tests can drive it against a fixture directory.
    public static func isActive(repoURL: URL, now: Date = Date()) -> Bool {
        guard let gitDir = GitService.gitDirectory(for: repoURL) else { return false }
        let fm = FileManager.default
        let mtimes = ["logs/HEAD", "HEAD"].compactMap { name -> Date? in
            let path = gitDir.appendingPathComponent(name).path
            return (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        // Couldn't read either — treat as idle to err on the side of less
        // network traffic.
        guard let newest = mtimes.max() else { return false }
        return now.timeIntervalSince(newest) <= Self.activeThreshold
    }

    /// True once the next computed back-off would push the next attempt
    /// past `maxBackoff` (~30 days). The repo is then dormant until a
    /// manual fetch. Public so views can render a muted "disabled" hint
    /// next to the row name without duplicating policy constants.
    public static func isDisabled(_ state: FetchState) -> Bool {
        guard state.consecutiveFailures > 0 else { return false }
        // Same calculation as nextInterval but without needing a Repo —
        // we use idleInterval as the base because the worst case is
        // applied uniformly here: if even an "idle" interval × backoff
        // exceeds the cap, we're done auto-trying.
        let multiplier = pow(2.0, Double(state.consecutiveFailures - 1))
        return Self.idleInterval * multiplier >= Self.maxBackoff
    }

    /// Whether a failed fetch should advance the repo's back-off ladder.
    /// Network-unreachable failures don't: they say nothing about the
    /// repo, and counting them splits clones of one remote into "fresh"
    /// and "penalised" groups depending on which happened to be fetching
    /// when the link dropped. Everything else (auth, missing remote,
    /// unknown) does. Public so tests can pin the policy.
    public static func failureCountsAgainstRepo(_ kind: GitError?) -> Bool {
        if case .networkUnreachable = kind { return false }
        return true
    }

    /// True if this repo's fetch failures should already be visible to
    /// the user. Auto failures need 3+ to surface; manual failures
    /// surface on the very first one (the user just asked, they should
    /// know immediately).
    public static func shouldSurfaceFailure(_ state: FetchState) -> Bool {
        if state.consecutiveFailures == 0 { return false }
        if state.lastAttemptWasManual { return true }
        return state.consecutiveFailures >= 3
    }

    // MARK: - Manual fetch

    /// Force-fetches the given repos immediately, bypassing cadence and
    /// back-off. Marks `lastAttemptWasManual = true` so the row glyph
    /// surfaces failures right away (threshold drops to 1).
    public func manualFetch(repos: [Repo]) {
        for repo in repos {
            enqueueFetch(repo: repo, manual: true)
        }
    }

    // MARK: - Popup-open sweep

    /// Refreshes anything older than `openInterval` when the user opens the
    /// popup. The tiers alone leave remote-tracking refs up to a day (active)
    /// or a week (idle) stale, and with "hide clean repos" on that isn't a
    /// late badge — a repo that's only *behind* looks clean and drops out of
    /// the list entirely, so stale refs read as "nothing to do here."
    ///
    /// Deliberately sweeps every tracked repo, not just the visible ones:
    /// the rows that need this most are precisely the ones missing from the
    /// list. Repos already in back-off are skipped so a flaky remote keeps
    /// its penalty instead of being retried on every open, and the attempt
    /// counts as automatic — the user asked to see the list, not to fetch.
    ///
    /// Cheap enough for the main thread: pure in-memory state lookups, no
    /// git shelling on the caller's side (unlike `GitHubStatusScheduler`'s
    /// eager path, which had to resolve remotes and got moved off-main).
    public func eagerFetch(_ repos: [Repo]) {
        guard !stopped else { return }
        let now = Date()
        for repo in repos where Self.shouldEagerFetch(
            state: effectiveState(for: repo), now: now
        ) {
            enqueueFetch(repo: repo, manual: false)
        }
    }

    /// Pure-function counterpart of `eagerFetch`. Public so unit tests can
    /// drive it without a real Repo on disk.
    public static func shouldEagerFetch(state: FetchState, now: Date) -> Bool {
        if state.noRemote { return false }
        if isDisabled(state) { return false }
        // Anything that has failed at least once stays on the back-off
        // ladder the tick path applies; the open sweep is for healthy repos.
        if state.consecutiveFailures > 0 { return false }
        guard let last = state.lastAttemptAt else { return true }
        return now.timeIntervalSince(last) >= Self.openInterval
    }

    // MARK: - Fetch execution

    private func enqueueFetch(repo: Repo, manual: Bool) {
        let url = repo.url
        // One fetch per repo at a time, and never one on top of a user's
        // push/pull. `RepoGitLock` makes an overlap safe rather than
        // corrupting FETCH_HEAD, but the work would be redundant: a second
        // fetch would just sit on the lock and then re-fetch what the first
        // one (or the pull) already brought in.
        guard !inFlightURLs.contains(url) else { return }
        guard repoStore.inFlight[repo.id] == nil else { return }
        let key = url.standardizedFileURL.path
        // Decide on the main thread whether we need to verify the remote
        // configuration this launch. Reading and updating the
        // `remoteCheckedThisLaunch` set on a background thread would race
        // with the rebuild() pruning path.
        let shouldVerifyRemote = !remoteCheckedThisLaunch.contains(key)
        // Capture state we need on the main thread so the background
        // block doesn't race on main-thread-only properties.
        let storedNoRemote = fetchStateStore.state(for: url).noRemote
        let knownWithoutRemote = effectiveState(for: repo).noRemote
        let isStopped = stopped
        // Bump the in-flight counter immediately on the main thread so
        // the header spinner fires as soon as the user kicks off work —
        // don't wait for the OperationQueue to schedule the block.
        inFlightFetches += 1
        inFlightURLs.insert(url)
        let operation = BlockOperation()
        // Bookkeeping is cleared here rather than on each exit path of the
        // work block: the queue runs a completion block whether the
        // operation did its work or was cancelled before it ever started,
        // and a push/pull cancels queued fetches. Clearing it inside the
        // work block would leak the entry in that case — a spinner stuck on,
        // and (since we now skip a URL that's already in flight) a repo that
        // never fetches again this session. Runs after the completion path's
        // own main-thread block, so the spinner still outlives the state
        // write.
        operation.completionBlock = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlightFetches = max(0, self.inFlightFetches - 1)
                self.inFlightURLs.remove(url)
                self.inFlightOperations.removeValue(forKey: url)
            }
        }
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled else { return }
            if isStopped && !manual { return }

            // Skip silently if we already know this repo has no remote.
            if knownWithoutRemote && !manual { return }

            // Resolved on every fetch, because the remotes that local
            // branches track change while the app runs. Without any, mark
            // noRemote and bail without counting it as a failure. This
            // makes manual fetches on local-only repos quiet instead of
            // surfacing the orange row glyph.
            let remotes = GitService.fetchRemotes(at: url)
            if shouldVerifyRemote || manual || storedNoRemote != remotes.isEmpty {
                DispatchQueue.main.async {
                    self.remoteCheckedThisLaunch.insert(key)
                    self.fetchStateStore.update(url) { $0.noRemote = remotes.isEmpty }
                }
            }
            if remotes.isEmpty { return }

            if operation.isCancelled || (isStopped && !manual) { return }
            guard let result = GitService.fetch(
                at: url,
                remotes: remotes,
                isCancelled: { operation.isCancelled }
            ) else { return }
            let now = Date()

            DispatchQueue.main.async {
                // Bail if the user disabled the feature while this
                // operation was running, OR if the repo was removed
                // from sources between scheduling and completion. In
                // either case writing state would surprise the user.
                if self.stopped && !manual { return }
                guard self.repoStore.repos.contains(where: { $0.url == url }) else { return }

                let name = url.lastPathComponent
                self.fetchStateStore.update(url) { state in
                    state.lastAttemptAt = now
                    state.lastAttemptWasManual = manual
                    if result.success {
                        state.lastSuccessAt = now
                        state.consecutiveFailures = 0
                        // A successful fetch on a repo we'd previously
                        // marked "no remote" means a remote got added.
                        state.noRemote = false
                        // Logged so the fetch history per repo can be
                        // reconstructed from the diagnostics log — without
                        // this only failures leave a trace, and "why did
                        // clone A refresh but clone B not" is unanswerable.
                        DiagnosticsLog.shared.info("fetch", "fetched \(name) (\(manual ? "manual" : "auto"))")
                    } else if Self.failureCountsAgainstRepo(result.kind) {
                        state.consecutiveFailures += 1
                        // Warning, not error: background fetches fail all the
                        // time for boring reasons and shouldn't occupy the
                        // "last error" slot in Settings.
                        DiagnosticsLog.shared.warning("fetch", "fetch failed for \(name): \(result.errorOutput ?? "unknown")")
                    } else {
                        // Offline / host unreachable: the machine's problem,
                        // not the repo's. Leave the back-off ladder alone so
                        // the next popup-open sweep retries as soon as the
                        // network is back, instead of penalising this clone
                        // for a day while its siblings stay fresh.
                        DiagnosticsLog.shared.info("fetch", "fetch skipped for \(name): remote unreachable")
                    }
                }
                if result.success {
                    self.repoStore.refresh(url: url)
                }
            }
        }
        inFlightOperations[url] = operation
        fetchQueue.addOperation(operation)
    }

    /// Cancel any in-flight fetch for a repo. Called by RepoStore before
    /// starting a push or pull, so a fetch that hasn't started yet never
    /// runs. A fetch already inside `git` keeps going — cancellation can't
    /// reach the subprocess — and `RepoGitLock` is what keeps that case from
    /// colliding with the user's command.
    public func cancelFetch(for url: URL) {
        if let op = inFlightOperations.removeValue(forKey: url) {
            op.cancel()
        }
    }
}
