import SwiftUI
import AppKit
import UncommittedCore

struct MenuContentView: View {
    @EnvironmentObject var store: RepoStore
    @EnvironmentObject var configStore: ConfigStore
    @EnvironmentObject var fetchScheduler: FetchScheduler
    @EnvironmentObject var githubScheduler: GitHubStatusScheduler
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismissPopover) private var dismissPopover
    @Environment(\.resizePanel) private var resizePanel
    @Environment(\.hoverDetail) private var hoverDetail

    /// Tracks whether the Option modifier is currently held. Updated by
    /// a long-lived NSEvent monitor owned by the StateObject below — a
    /// plain @State + closure approach would capture a stale view value
    /// and stop working after the popup is closed and reopened.
    @StateObject private var modifierTracker = ModifierTracker()
    @StateObject private var busyIndicator = BusyIndicator()

    /// Header search query. When non-empty it overrides the "hide clean
    /// repos" filter and matches across *all* repos by name and path —
    /// the point of search is to find a repo even when it's fully
    /// committed and would normally be hidden.
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool

    /// True only while the popup is on screen. The detail popover is
    /// shown via async work (`reportSelectedFrame` hops a runloop,
    /// `HoverDetailController.showDetail` adds its own `showDelay`), so
    /// pressing Return — which closes the popup immediately — can leave
    /// that work to fire afterwards and pop an orphan panel for the
    /// just-activated (or a previously hovered) repo. Gating every
    /// present on this flag drops those late shows.
    @State private var isPopupOpen = false

    /// The active row in `visibleRepos` — the one that's highlighted and
    /// whose detail popover is showing. `nil` means nothing is selected
    /// (the default: we deliberately don't pre-select the first row).
    /// Mouse hover and arrow keys both write here, so arrowing continues
    /// from wherever the mouse last was.
    @State private var selectedIndex: Int?

    /// True when the last selection change came from the keyboard. Gates
    /// the auto-scroll so mouse-hovering down the list doesn't yank the
    /// scroll position around.
    @State private var selectionFromKeyboard = false

    /// Mouse location (screen coords) captured at the last keyboard
    /// selection. A keyboard-driven scroll slides rows under a stationary
    /// cursor, which makes SwiftUI fire spurious `.onHover` events that
    /// would steal the selection straight back. We accept a hover as a
    /// real mouse interaction only once the pointer has actually moved
    /// away from this point.
    @State private var keyboardSelectionMouseLocation: NSPoint?

    private func moveSelection(_ delta: Int) {
        let count = visibleRepos.count
        guard count > 0 else { return }
        selectionFromKeyboard = true
        keyboardSelectionMouseLocation = NSEvent.mouseLocation
        // No selection yet → first ↓ or ↑ lands on the first row.
        let base = selectedIndex ?? -1
        selectedIndex = max(0, min(count - 1, base + delta))
    }

    /// Whether a hover event reflects a genuine pointer move (vs. a row
    /// scrolling under a parked cursor right after an arrow press).
    private func isRealMouseHover() -> Bool {
        guard let parked = keyboardSelectionMouseLocation else { return true }
        // Any measurable movement from the parked point counts as real.
        let now = NSEvent.mouseLocation
        return abs(now.x - parked.x) > 1 || abs(now.y - parked.y) > 1
    }

    /// Index Return acts on: the explicit selection, or — when the
    /// search has narrowed to a single repo — that lone result, so
    /// "⌘⇧U → type → ⏎" still works without touching the arrows.
    private var activationIndex: Int? {
        if let selectedIndex { return selectedIndex }
        return visibleRepos.count == 1 ? 0 : nil
    }

    private func activateSelected() {
        guard let idx = activationIndex,
              visibleRepos.indices.contains(idx),
              let first = configStore.config.actions.first else { return }
        let repo = visibleRepos[idx]
        // Close the gate before dismissing so any already-queued detail
        // show that runs after this is suppressed (belt to the
        // notification's suspenders).
        isPopupOpen = false
        ActionRunner.run(repoURL: repo.url, action: first)
        dismissPopover()
    }

    /// Shows (or instantly swaps) the floating detail popover for `repo`,
    /// positioned next to `frame`. Shared by mouse hover and keyboard
    /// selection so both routes produce the identical panel.
    private func presentDetail(for repo: Repo, frame: NSRect, immediate: Bool = false) {
        // The single choke point for showing the detail panel — covers
        // both the mouse-hover and keyboard-selection routes. If the
        // popup is gone, this is a stale late call: drop it.
        guard isPopupOpen else { return }
        hoverDetail?.showDetail(
            for: repo,
            store: store,
            rowFrameOnScreen: frame,
            actions: configStore.config.actions,
            onAction: { action in
                ActionRunner.run(repoURL: repo.url, action: action)
                dismissPopover()
            },
            onFetch: {
                // The row shows GitHub data too (issues, PRs, CI), so a
                // refresh the user asks for has to refetch that as well.
                fetchScheduler.manualFetch(repos: [repo])
                githubScheduler.eagerRefresh([repo])
            },
            onOpenFile: { fileURL in
                // Open the clicked file with the repo's default action (the
                // same one the row's name runs) — set your editor as the
                // default action to open files in it. Switching apps closes
                // the transient popup; dismiss explicitly to be sure.
                if let first = configStore.config.actions.first {
                    ActionRunner.run(repoURL: fileURL, action: first)
                }
                dismissPopover()
            },
            immediate: immediate
        )
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var visibleRepos: [Repo] {
        // Search wins over every other filter: match name or full path,
        // case-insensitively, against the entire repo set.
        if isSearching {
            let q = trimmedQuery.lowercased()
            return store.repos.filter {
                $0.name.lowercased().contains(q)
                    || $0.url.path.lowercased().contains(q)
            }
        }

        // Holding Option temporarily reveals clean repos even when the filter
        // is on — a peek, not a state change. The header toggle is for the
        // persisted preference.
        let hide = configStore.config.hideCleanRepos && !modifierTracker.optionHeld
        guard hide else { return store.repos }
        let muted = Set(configStore.config.gitHubMutedRepos)
        return store.repos.filter { repo in
            // Local git state needs attention…
            if !(repo.status?.isClean ?? false) { return true }
            // …or a branch you're not standing on can pull/push (e.g. local
            // `main` fell behind `origin/main` while you work on `develop`).
            // The current branch reads clean, but there's still work to do.
            if repo.status?.hasActionableOtherBranch == true { return true }
            // …or GitHub side does, but only if the user hasn't muted
            // this repo's GitHub status — a muted row is "I don't want
            // to see this", which has to extend to the visibility
            // filter, not just the badges.
            let isMuted = muted.contains(repo.url.standardizedFileURL.path)
            guard !isMuted else { return false }
            guard let gh = githubScheduler.status(for: repo.url) else { return false }
            // Failing or running CI — keep visible.
            if gh.ciStatus == .failure || gh.ciStatus == .pending { return true }
            // Open PRs (any author) — keep visible too. Dependabot pile-ups
            // are still "something to deal with", just at lower urgency.
            if gh.hasOpenPRs { return true }
            // Finished but undeployed work is still something to do.
            if gh.undeployedCommitCount > 0 { return true }
            // Open issues count the same way — but never issues carrying
            // the ignored label (a repo whose only open issues are
            // "someday" reads as clean, same as the badge). With issues
            // turned off, `status(for:)` has already dropped them.
            return gh.hasOpenIssues(ignoringLabel: configStore.config.gitHubIgnoredIssueLabel)
        }
    }

    /// Cap the repo list at ~55% of the current screen's visible height
    /// so the popover grows with the display instead of sitting at a
    /// hardcoded 440pt. Falls back to 440 if we can't read the screen.
    private var maxListHeight: CGFloat {
        guard let screenHeight = NSScreen.main?.visibleFrame.height else {
            return 440
        }
        return max(300, screenHeight * 0.55)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            repoList(for: visibleRepos)
            Divider()
            footer
        }
        .frame(width: 360)
        .onChange(of: fetchScheduler.inFlightFetches) { _, newValue in
            busyIndicator.update(busy: newValue > 0)
        }
        .onChange(of: modifierTracker.optionHeld) { _, _ in
            // Dispatch to the next runloop so SwiftUI has committed the
            // updated body before we read the hosting view's fitting size
            // — reading it synchronously inside onChange sometimes returns
            // the stale size, leaving the resize a no-op until Auto
            // Layout's own cadence kicks in 100–300ms later. The panel's
            // resize notification handler in AppDelegate re-anchors the
            // top edge whenever the panel actually changes size.
            DispatchQueue.main.async {
                resizePanel()
            }
        }
        .onChange(of: visibleRepos.count) { _, newCount in
            // A repo dropping off the visible list (e.g. push cleared
            // its unpushed count and "hide clean repos" is on) has to
            // shrink the panel too — the controller's $repos sink fires
            // before SwiftUI commits the new layout, so it'd read the
            // old fittingSize. Hopping to the next runloop after we
            // already saw the count change gives layout a beat to land.
            DispatchQueue.main.async {
                resizePanel()
            }
            // Keep the selection inside the (possibly shrunk) result set.
            if let idx = selectedIndex, idx >= newCount {
                selectedIndex = newCount > 0 ? newCount - 1 : nil
            }
        }
        .onChange(of: selectedIndex) { _, idx in
            // Selection cleared (typing, Esc-clear, fresh open) → fade the
            // floating detail panel out with it.
            if idx == nil, let shown = hoverDetail?.hoveredRepoId {
                hoverDetail?.scheduleDismiss(for: shown)
            }
        }
        .onDisappear {
            // Popup closed — drop any lingering hover detail panel.
            isPopupOpen = false
            hoverDetail?.dismissImmediately()
        }
        .onReceive(NotificationCenter.default.publisher(for: .popupDidOpen)) { _ in
            // Fresh session: clear the previous query, drop any stale
            // selection, and focus the field so the user can type
            // immediately. The selection reset can't be left to the
            // searchQuery .onChange — when the query is already "" (it's
            // cleared on close) re-setting "" is a no-op, so a row
            // arrowed-to last session would otherwise still show
            // selected on reopen. Hop a runloop so the panel has
            // finished becoming key before we assert focus.
            isPopupOpen = true
            searchQuery = ""
            selectedIndex = nil
            selectionFromKeyboard = false
            keyboardSelectionMouseLocation = nil
            // Focus synchronously: `panel.makeKey()` already ran before
            // this notification was posted, so the field can become
            // first responder right now. Deferring it a runloop (as
            // before) meant a fast ↓ right after ⌘⇧U hit an unfocused
            // field and was dropped — the first selection only landed on
            // the second press. The async re-assert stays as a fallback
            // for the rare case the panel isn't key yet.
            searchFocused = true
            DispatchQueue.main.async { searchFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .popupDidClose)) { _ in
            isPopupOpen = false
            searchQuery = ""
            selectedIndex = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .popupKeyCommand)) { note in
            switch note.userInfo?["cmd"] as? String {
            case "down": moveSelection(1)
            case "up": moveSelection(-1)
            case "return": activateSelected()
            case "escape":
                // Clear the query first, then (if already empty) close
                // the popup — Spotlight behaviour.
                if searchQuery.isEmpty { dismissPopover() } else { searchQuery = "" }
            default: break
            }
        }
        .onChange(of: searchQuery) { _, _ in
            // The result set (and thus content height) changes as the
            // user types — re-fit the panel like the other filters do.
            DispatchQueue.main.async { resizePanel() }
            // Don't carry a stale selection across a changed result set,
            // and don't auto-pick the first row — selection stays empty
            // until the user arrows (or there's a single match for ⏎).
            selectedIndex = nil
        }
    }

    @ViewBuilder
    private func repoList(for visible: [Repo]) -> some View {
        if store.repos.isEmpty {
            emptyNoSources
        } else if visible.isEmpty {
            if isSearching { emptyNoMatches } else { emptyAllClean }
        } else {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, repo in
                        RepoRow(
                            repo: repo,
                            actions: configStore.config.actions,
                            isSelected: index == selectedIndex,
                            onDefault: {
                                guard let first = configStore.config.actions.first else { return }
                                ActionRunner.run(repoURL: repo.url, action: first)
                                // The other app becoming active should auto-close a
                                // transient popover, but the timing isn't reliable —
                                // sometimes the popover stays open. Explicit dismiss.
                                dismissPopover()
                            },
                            onAlternate: { action in
                                ActionRunner.run(repoURL: repo.url, action: action)
                                dismissPopover()
                            },
                            onHoverChange: { hovering, rowFrameOnScreen in
                                if hovering, let frame = rowFrameOnScreen {
                                    // Ignore hovers caused by the list
                                    // scrolling under a parked cursor
                                    // right after an arrow press — they'd
                                    // steal the keyboard selection back.
                                    guard isRealMouseHover() else { return }
                                    // Real pointer move: mouse takes over
                                    // the selection so a following arrow
                                    // steps from the hovered row. Not
                                    // keyboard-driven, so it must not
                                    // auto-scroll.
                                    keyboardSelectionMouseLocation = nil
                                    selectionFromKeyboard = false
                                    selectedIndex = index
                                    presentDetail(for: repo, frame: frame)
                                } else {
                                    // Only the keyboard-suppressed case is
                                    // special: a scroll-induced hover-out
                                    // shouldn't dismiss the panel the
                                    // keyboard selection is showing.
                                    guard isRealMouseHover() else { return }
                                    hoverDetail?.scheduleDismiss(for: repo.id)
                                }
                            },
                            onSelectedShow: { frame in
                                // Keyboard moved selection onto this row —
                                // pop the same detail panel to the side,
                                // immediately (no hover show-delay).
                                presentDetail(for: repo, frame: frame, immediate: true)
                            }
                        )
                        .id(repo.id)
                        if index < visible.count - 1 {
                            Divider().padding(.horizontal, 10)
                        }
                    }
                }
            }
            .frame(maxHeight: maxListHeight)
            .onChange(of: selectedIndex) { _, idx in
                guard selectionFromKeyboard,
                      let idx, visible.indices.contains(idx) else { return }
                // No explicit anchor → SwiftUI scrolls the *minimum*
                // needed to reveal the row. A row that's already on
                // screen doesn't move at all (centering it here is what
                // made the list jump back when arrowing off a hovered
                // mid-list row); only off-screen rows get pulled in.
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(visible[idx].id)
                }
            }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            searchField
            Button {
                // One-click "refresh everything": rescan source folders
                // (catches just-cloned repos), kick a manual `git fetch`
                // on every repo (bypasses cadence + back-off), and
                // poke the GitHub scheduler so CI/PR badges aren't
                // stuck on the last cadence tick.
                //
                // No pulse() here: manualFetch synchronously bumps
                // FetchScheduler.inFlightFetches on the main thread,
                // which drives the spinner via .onChange. Pulsing on
                // top of that produced a visible flicker (pulse hides
                // at 0.5s, then the real fetch counter shows the
                // spinner again).
                store.rebuildFromConfig()
                fetchScheduler.manualFetch(repos: store.repos)
                githubScheduler.eagerRefresh(store.repos)
            } label: {
                Group {
                    if busyIndicator.visible {
                        // Same pattern as ActionBadge uses for push/pull
                        // in-flight: a scaled-down system ProgressView.
                        // Built-in animation, no custom rotation math to
                        // fight with the button's own hover/press states.
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .regular))
                    }
                }
                .frame(width: 16, height: 16)
                .foregroundStyle(.primary.opacity(0.70))
            }
            .buttonStyle(GhostButtonStyle())
            .pointingHandCursor()
            .hoverTip("Refresh local repos and remotes", growsLeft: true)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    /// Always-visible search box in the header. Focused automatically
    /// when the popup opens (see the `.popupDidOpen` handler) and cleared
    /// per session so each open starts fresh.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.45))
            TextField("Search repositories", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($searchFocused)
                // ↑/↓/⏎/Esc are handled by AppDelegate's key-down
                // monitor (see `.popupKeyCommand` below), not SwiftUI
                // key modifiers — the monitor fires the moment the panel
                // is key, so a fast arrow right after ⌘⇧U isn't lost
                // while the field is still becoming first responder.
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.35))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: interactiveCornerRadius)
                .fill(Color.primary.opacity(0.06))
        )
        .frame(maxWidth: .infinity)
    }

    private var emptyNoMatches: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.primary.opacity(0.50))
            Text("No repositories match “\(trimmedQuery)”")
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.70))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var emptyNoSources: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder.badge.questionmark")
                .font(.largeTitle)
                .foregroundStyle(.primary.opacity(0.70))
            Text("No repositories configured")
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.70))
            Text("Open Settings to add a folder.")
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.50))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var emptyAllClean: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .font(.largeTitle)
                .foregroundStyle(.green)
            Text("You're fully committed")
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.70))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var footer: some View {
        HStack {
            Button {
                // LSUIElement apps don't auto-activate when a SwiftUI window
                // opens, so without this the Settings window comes up with
                // an inactive titlebar. dismissPopover() is hosted by our
                // AppDelegate via the DismissPopoverKey environment.
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
                dismissPopover()
            } label: {
                Text(Image(systemName: "gearshape"))
            }
            .buttonStyle(GhostButtonStyle())
            .foregroundStyle(.primary.opacity(0.70))
            .font(.callout)
            .keyboardShortcut(",")
            .help("Settings")
            .pointingHandCursor()

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(GhostButtonStyle())
            .foregroundStyle(.primary.opacity(0.70))
            .font(.callout)
            .keyboardShortcut("q")
            .pointingHandCursor()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Hover cursor helper

extension View {
    /// Changes the cursor to a pointing hand while hovering this view so
    /// clickable controls read as clickable (macOS doesn't do this by
    /// default the way web browsers do).
    ///
    /// Uses `onContinuousHover` + `NSCursor.set()` rather than the
    /// `push()`/`pop()` stack. The stack desyncs in this popup: SwiftUI
    /// drops the hover-out when rows recycle in the LazyVStack or scroll,
    /// leaving an unbalanced `push` so the cursor sticks (often on the
    /// I-beam the hosting view falls back to). `set()` carries no state,
    /// and re-asserting it on every move inside the target overrides any
    /// cursor rect the host resets between events. `enabled == false`
    /// keeps the arrow (for controls that are momentarily non-clickable).
    func pointingHandCursor(_ enabled: Bool = true) -> some View {
        onContinuousHover { phase in
            switch phase {
            case .active:
                if enabled {
                    NSCursor.pointingHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            case .ended:
                NSCursor.arrow.set()
            }
        }
    }

    /// SwiftUI-only hover tip. `.help()` is broken in our popover host
    /// because the panel uses `.nonactivatingPanel` (never becomes key),
    /// and AppKit's tooltip subsystem requires a key window. This
    /// modifier just listens for hover, then renders a small caption
    /// box below the view — no AppKit tooltip-tracking needed.
    /// `growsLeft` controls overflow direction: trailing-anchored
    /// labels grow left so they stay inside the popover for buttons
    /// on the right edge (like the header refresh).
    func hoverTip(_ text: String, growsLeft: Bool = false) -> some View {
        modifier(HoverTipModifier(text: text, growsLeft: growsLeft))
    }
}

private struct HoverTipModifier: ViewModifier {
    let text: String
    let growsLeft: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .onHover { isHovered = $0 }
            .overlay(alignment: growsLeft ? .bottomTrailing : .bottom) {
                if isHovered {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.thickMaterial,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.12),
                                radius: 6, x: 0, y: 2)
                        .fixedSize()
                        .offset(y: 26)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                        .zIndex(999)
                }
            }
            .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - Busy indicator

/// Debounced "is the app doing work right now?" signal for the header
/// refresh button's spinner. Raw counter changes from RepoStore and
/// FetchScheduler blink rapidly during FSEvents-driven status refreshes,
/// so we wrap them in a leading-edge delay (brief bursts under 150ms
/// never surface a spinner) and a minimum visible duration (once shown,
/// the spinner holds for at least 400ms so it doesn't flicker off as
/// quick refreshes finish). Together these match the "was there sustained
/// activity worth showing" heuristic we actually want.
final class BusyIndicator: ObservableObject {
    @Published var visible = false

    private var showWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var shownAt: Date?

    private static let leadingDelay: TimeInterval = 0.15
    private static let minDuration: TimeInterval = 0.40

    /// Forces the spinner visible for at least `duration` seconds,
    /// regardless of whether any underlying work is actually running.
    /// Used as "click feedback" for the refresh button — the refresh
    /// itself is often faster than the eye can register, so we pulse
    /// the spinner for a fixed window just to confirm the click.
    func pulse(duration: TimeInterval = 0.5) {
        showWork?.cancel()
        showWork = nil
        hideWork?.cancel()
        visible = true
        shownAt = Date()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.visible = false
            self.shownAt = nil
            self.hideWork = nil
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func update(busy: Bool) {
        if busy {
            // Cancel any pending hide — work picked back up.
            hideWork?.cancel()
            hideWork = nil
            if visible || showWork != nil { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.visible = true
                self.shownAt = Date()
                self.showWork = nil
            }
            showWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.leadingDelay, execute: work)
        } else {
            // Cancel any pending show — burst ended before the leading
            // delay elapsed, so we skip rendering the spinner entirely.
            showWork?.cancel()
            showWork = nil
            if !visible || hideWork != nil { return }
            let elapsed = shownAt.map { Date().timeIntervalSince($0) } ?? 0
            let delay = max(0, Self.minDuration - elapsed)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.visible = false
                self.shownAt = nil
                self.hideWork = nil
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}

// MARK: - Modifier tracking

/// Polls the system modifier state at ~60Hz so SwiftUI views can react to
/// Option being held. We can't use `NSEvent.addLocalMonitor(.flagsChanged)`
/// because the popup is hosted in a `.nonactivatingPanel` — local
/// monitors only fire while the app is `.active`, which our popup is
/// careful to avoid. Polling `NSEvent.modifierFlags` (a static system
/// query) works regardless of activation state at negligible cost.
final class ModifierTracker: ObservableObject {
    @Published var optionHeld: Bool

    private var timer: Timer?

    init() {
        self.optionHeld = NSEvent.modifierFlags.contains(.option)
        self.timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let held = NSEvent.modifierFlags.contains(.option)
            if self.optionHeld != held {
                self.optionHeld = held
            }
        }
    }

    deinit {
        timer?.invalidate()
    }
}

// MARK: - Ghost button style

/// Shared corner radius for interactive elements (ghost buttons, action
/// badges, row hover highlights). Kept in one place so adjusting the
/// overall "roundness" is a single-constant change.
let interactiveCornerRadius: CGFloat = 6

/// A compact button style with a rounded-rect hover fill and a pressed
/// state — used for the popover's chrome (Settings, Quit, Refresh).
/// Adds 6pt horizontal / 3pt vertical internal padding so the fill has
/// room to breathe around the label.
struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GhostButtonBody(label: configuration.label, isPressed: configuration.isPressed)
    }
}

private struct GhostButtonBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    @State private var isHovered = false

    var body: some View {
        label
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(fill)
                    // Animate ONLY on press state changes so the click
                    // fades in/out instead of snapping. Scoping to
                    // `value: isPressed` keeps the animation from
                    // bleeding into other properties.
                    .animation(.easeOut(duration: 0.35), value: isPressed)
            )
            .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
            .onHover { isHovered = $0 }
    }

    private var fill: Color {
        if isPressed { return Color.primary.opacity(0.18) }
        if isHovered { return Color.primary.opacity(0.08) }
        return .clear
    }
}

struct RepoRow: View {
    let repo: Repo
    let actions: [Action]
    /// Keyboard-selected row highlight (independent of mouse hover).
    var isSelected: Bool = false
    let onDefault: () -> Void
    let onAlternate: (Action) -> Void
    /// Reports hover state changes along with the row's screen-space
    /// frame so the hover detail controller can position its floating
    /// panel next to the correct row. Frame is nil on hover-out.
    let onHoverChange: (Bool, NSRect?) -> Void
    /// Called when this row becomes the keyboard-selected one, handing up
    /// its on-screen frame so the parent can pop the same detail panel a
    /// mouse hover would. The row owns its frame (`frameRef`), so it's
    /// the right place to source this.
    var onSelectedShow: (NSRect) -> Void = { _ in }

    @EnvironmentObject var store: RepoStore
    @EnvironmentObject var fetchStateStore: FetchStateStore
    @EnvironmentObject var fetchScheduler: FetchScheduler
    @EnvironmentObject var githubScheduler: GitHubStatusScheduler
    @EnvironmentObject var configStore: ConfigStore
    @State private var isHovered = false
    @StateObject private var frameRef = RowFrameReference()

    var body: some View {
        let fetchState = fetchStateStore.states[repo.url.standardizedFileURL.path]
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            // Name + branch. Clickable area for the default action.
            Button(action: onDefault) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(repo.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)
                        if let fetchState, FetchScheduler.shouldSurfaceFailure(fetchState) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(FetchScheduler.isDisabled(fetchState)
                                                 ? Color.primary.opacity(0.40)
                                                 : Color.orange)
                                .help(fetchFailureTooltip(fetchState))
                        }
                    }
                    HStack(spacing: 4) {
                        Text(repo.status?.displayBranch ?? "Loading…")
                            .foregroundStyle(.primary.opacity(0.70))
                            .lineLimit(1)
                            .layoutPriority(0)
                        if let op = repo.status?.operation {
                            // A parked merge/rebase outranks any other
                            // subtitle info — orange so it reads as "needs
                            // finishing", higher priority than the branch
                            // name so it never truncates away.
                            Text("· \(op.compactLabel)")
                                .foregroundStyle(Color.orange)
                                .layoutPriority(1)
                        }
                        if let age = pendingAge {
                            // Ambient "how long pending" on every dirty row.
                            // Muted so it reads as metadata, not an alarm;
                            // higher layout priority so a long branch name
                            // truncates before the age does.
                            Text("· \(age)")
                                .foregroundStyle(.primary.opacity(0.45))
                                .layoutPriority(1)
                        }
                    }
                    .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()

            // Right: status badges. Push and pull badges are independently
            // clickable; the rest are read-only counts.
            if let status = repo.status {
                StatusBadges(
                    status: status,
                    githubStatus: displayableGitHubStatus,
                    ignoredIssueLabel: configStore.config.gitHubIgnoredIssueLabel,
                    inFlight: store.inFlight[repo.id],
                    onPush: { store.push(repo: repo) },
                    onPull: { store.pull(repo: repo) },
                    onOpenPRs: { openPRsPage() },
                    onOpenIssues: { openIssuesPage() },
                    onOpenDeploy: { openDeployComparePage() },
                    onOpenCI: { openCIPage() }
                )
            }

        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: interactiveCornerRadius)
                .fill(isSelected
                      ? Color.primary.opacity(0.12)
                      : (isHovered ? Color.primary.opacity(0.08) : Color.clear))
        )
        // Outer padding: the "gap" between rows at the popup edge still
        // counts as part of the row for hover purposes. Without
        // contentShape the outer padding is empty space and the hover
        // flickers off when the cursor drifts into it.
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .background(RowFrameReader(reference: frameRef))
        .onHover { hovering in
            isHovered = hovering
            onHoverChange(hovering, hovering ? frameRef.currentFrameOnScreen : nil)
        }
        .onChange(of: isSelected) { _, selected in
            if selected { reportSelectedFrame() }
        }
        .onAppear {
            // A row arrowed-to while off-screen is created here already
            // selected (the parent scrolled it in) — fire on appear too.
            if isSelected { reportSelectedFrame() }
        }
        .contextMenu {
            Section("Open with") {
                ForEach(actions) { action in
                    Button {
                        onAlternate(action)
                    } label: {
                        Label {
                            Text(action.name)
                        } icon: {
                            if let nsImage = AppIcons.icon(for: action) {
                                Image(nsImage: resized(nsImage, to: 16))
                            } else {
                                Image(systemName: "terminal")
                            }
                        }
                    }
                }
            }
            if let deployCommand = DeployLauncher.deployCommand(forRepoAt: repo.url) {
                Section {
                    // Raw scheduler status on purpose: a muted repo still
                    // has a default branch to check against.
                    let blocker = DeployLauncher.blocker(
                        status: repo.status,
                        defaultBranch: githubScheduler.statuses[repo.url]?.deploymentLag?.defaultBranch
                    )
                    Button {
                        let scheduler = githubScheduler
                        let url = repo.url
                        // Kamal ships the local HEAD as it is now.
                        let head = repo.status?.headOid
                        DeployLauncher.launch(
                            repoURL: url,
                            command: deployCommand,
                            terminal: DeployLauncher.terminalApp(in: configStore.config.actions),
                            onFinished: { scheduler.refreshAfterDeploy(of: url, deployedHead: head) }
                        )
                    } label: {
                        Label(blocker.map { "Deploy with Kamal — \($0)" } ?? "Deploy with Kamal",
                              systemImage: "shippingbox")
                    }
                    .disabled(blocker != nil)
                }
            }
            Section {
                let noRemote = fetchState?.noRemote == true
                Button {
                    fetchScheduler.manualFetch(repos: [repo])
                    githubScheduler.eagerRefresh([repo])
                } label: {
                    Label("Fetch from remote", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(noRemote)
                Button {
                    openRemoteInBrowser()
                } label: {
                    Label("Open remote in browser", systemImage: "safari")
                }
                .disabled(noRemote)
                if configStore.config.showGitHubStatus {
                    Button {
                        toggleGitHubMute()
                    } label: {
                        if showGitHubStatusForThisRepo {
                            Label("Mute GitHub status", systemImage: "eye.slash")
                        } else {
                            Label("Unmute GitHub status", systemImage: "eye")
                        }
                    }
                    .disabled(noRemote)
                }
            }
        }
    }

    /// Hand the row's live on-screen frame up so the parent can pop the
    /// detail panel beside it. Deferred a runloop tick: when this fires
    /// from `onAppear` right after a programmatic scroll, the NSView
    /// hasn't been positioned yet and `currentFrameOnScreen` would read
    /// zero/stale. Re-checks `isSelected` so a fast arrow burst doesn't
    /// fire stale rows.
    private func reportSelectedFrame() {
        DispatchQueue.main.async {
            guard isSelected, let frame = frameRef.currentFrameOnScreen else { return }
            onSelectedShow(frame)
        }
    }

    /// Compact age of the repo's pending work for the row suffix, or nil when
    /// there's no pending local work. Shown on every dirty row (no threshold) —
    /// it's ambient "how long has this been sitting" info, so a stale repo
    /// simply shows a bigger number.
    private var pendingAge: String? {
        guard let date = repo.status?.lastActivityDate else { return nil }
        return Staleness.age(since: date).compact
    }

    /// Whether GitHub-side badges should render for this row. Honors
    /// both the global Show toggle and the per-repo mute list.
    private var showGitHubStatusForThisRepo: Bool {
        guard configStore.config.showGitHubStatus else { return false }
        return !configStore.config.gitHubMutedRepos.contains(repo.url.standardizedFileURL.path)
    }

    /// GitHub status for this row's badges — nil when the row's GitHub
    /// status is hidden (global toggle or per-repo mute).
    private var displayableGitHubStatus: GitHubRepoStatus? {
        showGitHubStatusForThisRepo ? githubScheduler.status(for: repo.url) : nil
    }

    private func toggleGitHubMute() {
        let key = repo.url.standardizedFileURL.path
        if let idx = configStore.config.gitHubMutedRepos.firstIndex(of: key) {
            configStore.config.gitHubMutedRepos.remove(at: idx)
        } else {
            configStore.config.gitHubMutedRepos.append(key)
        }
    }

    /// Opens the repo's remote in the user's default browser. Works for
    /// any host (GitHub, GitLab, Bitbucket, self-hosted) by translating
    /// the SSH or HTTPS clone URL into the host's web URL.
    private func openRemoteInBrowser() {
        guard let urlString = GitService.remoteURL(at: repo.url),
              let webURL = Self.remoteWebURL(from: urlString) else {
            return
        }
        NSWorkspace.shared.open(webURL)
    }

    /// Translate any remote URL — SSH `git@host:owner/repo[.git]`,
    /// `ssh://git@host/path`, or `https://host/path[.git]` — into the
    /// host's web URL. Returns nil for unparseable input or local-only
    /// remotes; callers treat that as "no remote, don't open."
    static func remoteWebURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // SCP-style SSH: `git@host:owner/repo[.git]`. Has no scheme,
        // contains a colon, and the part before the colon parses as
        // user@host.
        if !trimmed.contains("://"), let colonIdx = trimmed.firstIndex(of: ":") {
            let userHost = trimmed[..<colonIdx]
            let pathPart = trimmed[trimmed.index(after: colonIdx)...]
            let host = userHost.split(separator: "@").last.map(String.init) ?? String(userHost)
            let cleaned = stripDotGit(String(pathPart))
            guard !host.isEmpty, !cleaned.isEmpty else { return nil }
            return URL(string: "https://\(host)/\(cleaned)")
        }

        // URL form (ssh://, https://, http://, git://).
        guard let url = URL(string: trimmed),
              let host = url.host, !host.isEmpty else { return nil }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleaned = stripDotGit(path)
        guard !cleaned.isEmpty else { return nil }
        return URL(string: "https://\(host)/\(cleaned)")
    }

    private static func stripDotGit(_ path: String) -> String {
        path.hasSuffix(".git") ? String(path.dropLast(4)) : path
    }

    /// Opens the PR list page for this repo on github.com. Resolves the
    /// owner/repo from the local origin URL — if the remote isn't a
    /// GitHub remote, the click does nothing (the badge wouldn't have
    /// been rendered in that case anyway).
    private func openPRsPage() {
        openGitHubPage(forRepoAt: repo.url, path: "pulls")
    }

    /// Opens the issues list page for this repo on github.com. Mirrors
    /// `openPRsPage`.
    private func openIssuesPage() {
        openGitHubPage(forRepoAt: repo.url, path: "issues")
    }

    /// Opens the compare view production → default branch: the commits
    /// that are not deployed yet.
    private func openDeployComparePage() {
        guard let lag = displayableGitHubStatus?.deploymentLag else { return }
        openGitHubPage(forRepoAt: repo.url, path: githubComparePath(for: lag))
    }

    /// Opens what made the badge red — the failing run, or the commit
    /// that carries a failing status, which the Actions page doesn't show.
    /// Otherwise the Actions page, pre-filtered to the current branch.
    private func openCIPage() {
        if let gh = displayableGitHubStatus, gh.ciStatus == .failure,
           let string = gh.ciFailureURL, let url = URL(string: string) {
            NSWorkspace.shared.open(url)
            return
        }
        guard let urlString = GitService.remoteURL(at: repo.url),
              let remote = GitHubRemoteParser.parse(urlString) else {
            return
        }
        var path = "https://github.com/\(remote.owner)/\(remote.repo)/actions"
        if let branch = repo.status?.branch, branch != "(detached)",
           let encoded = branch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?query=branch:\(encoded)"
        }
        if let url = URL(string: path) {
            NSWorkspace.shared.open(url)
        }
    }

    private func fetchFailureTooltip(_ state: FetchState) -> String {
        if FetchScheduler.isDisabled(state) {
            return "Fetch disabled — Option-click refresh to retry"
        }
        let n = state.consecutiveFailures
        let attempts = n == 1 ? "1 attempt" : "\(n) attempts"
        return "Fetch failed (\(attempts))"
    }

    private func resized(_ image: NSImage, to size: CGFloat) -> NSImage {
        let target = NSSize(width: size, height: size)
        let resized = NSImage(size: target)
        resized.lockFocus()
        image.draw(
            in: NSRect(origin: .zero, size: target),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        resized.unlockFocus()
        return resized
    }
}

/// Rich hover detail for a repo row. Shows every pending state as its own
/// section with a colored glyph, count, and the paths or commit subjects
/// backing it. Matches the glyph/color scheme of the inline badges so the
/// popover reads as "the badges, expanded".
struct RepoDetailPopover: View {
    let repoName: String
    let repoURL: URL
    /// When set (with `store`), the "Other branches" section renders, reading
    /// live per-branch counts + in-flight state from the store.
    var repoID: UUID? = nil
    var store: RepoStore? = nil
    let status: RepoStatus
    var actions: [Action] = []
    var fetchEnabled: Bool = false
    var fetchStateStore: FetchStateStore? = nil
    var fetchScheduler: FetchScheduler? = nil
    var githubStatus: GitHubRepoStatus? = nil
    /// Issue label as typed in Settings — plumbed in from `AppDelegate`
    /// the same way `githubStatus` reaches this view, via
    /// `HoverDetailController`. Empty means the ignore feature is off.
    var ignoredIssueLabel: String = ""
    var onAction: (Action) -> Void = { _ in }
    var onFetch: (() -> Void)? = nil
    /// Opens a changed file (repo-relative path resolved against `repoURL`)
    /// with the user's default action. Nil leaves the file lists read-only.
    var onOpenFile: ((URL) -> Void)? = nil

    /// Max paths/commits to list per section before "+N more".
    private static let itemLimit = 12

    /// Turns a repo-relative path into an open action, or nil when file
    /// opening is disabled — passed only to the file sections so commit
    /// subjects (ahead/behind) stay unclickable.
    private var fileOpener: ((String) -> Void)? {
        guard let onOpenFile else { return nil }
        return { rel in onOpenFile(repoURL.appendingPathComponent(rel)) }
    }

    /// Live repo from the store (when wired) so the current-branch counts and
    /// in-flight spinner update after a pull/push, like the "Other branches"
    /// section. Falls back to the snapshot passed at show time.
    private var liveRepo: Repo? {
        guard let store, let repoID else { return nil }
        return store.repos.first { $0.id == repoID }
    }
    private var displayStatus: RepoStatus { liveRepo?.status ?? status }
    private var inFlight: InFlightAction? {
        guard let store, let repoID else { return nil }
        return store.inFlight[repoID]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            // "Clean" here also requires no other-branch drift — otherwise a
            // repo that's only behind on main (current branch clean) would
            // show "No pending changes" and hide the very thing we want.
            if displayStatus.isClean && !hasGitHubSignal
                && displayStatus.otherBranches.isEmpty && displayStatus.goneBranches.isEmpty {
                cleanMessage
            } else {
                sections
                githubSections
                if let gh = githubStatus, !gh.prs.isEmpty {
                    PullRequestsSection(prs: gh.prs, onOpenAll: openPRsListPage)
                }
                if let gh = githubStatus, !gh.issues.isEmpty {
                    IssuesSection(
                        issues: gh.issues,
                        openIssueCount: gh.openIssueCount,
                        ignoredIssueLabel: ignoredIssueLabel,
                        onOpenAll: openIssuesListPage
                    )
                }
                if let store, let repoID {
                    OtherBranchesSection(store: store, repoID: repoID)
                }
            }
            if fetchEnabled,
               let fetchStateStore,
               let fetchScheduler {
                LiveFetchStatusLine(
                    repoURL: repoURL,
                    fetchStateStore: fetchStateStore,
                    fetchScheduler: fetchScheduler,
                    onFetch: onFetch
                )
            }
        }
        .padding(14)
        .frame(minWidth: 260, idealWidth: 320, maxWidth: 420, alignment: .leading)
    }

    /// True if there's a non-trivial GitHub signal worth explaining —
    /// otherwise we still show "No pending changes" for clean repos.
    /// Any open PR counts here, including drafts — the hover panel is
    /// the one place drafts show at all, so a draft-only repo still
    /// needs to skip the "clean" message to surface it.
    private var hasGitHubSignal: Bool {
        guard let gh = githubStatus else { return false }
        if gh.ciStatus == .failure || gh.ciStatus == .pending { return true }
        if !gh.prs.isEmpty { return true }
        if !gh.issues.isEmpty { return true }
        if gh.undeployedCommitCount > 0 { return true }
        return false
    }

    @ViewBuilder
    private var githubSections: some View {
        if let gh = githubStatus {
            // CI: failure and pending each get a one-liner with the
            // matching badge icon. Green is silent. Phrasing is kept
            // tight so the line wraps to one row in the typical card
            // width — the panel's branch context already implies "this
            // branch", so we don't repeat it.
            switch gh.ciStatus {
            case .failure:
                GitHubLine(
                    systemImage: "xmark.circle.fill",
                    color: .red,
                    text: failureText(failing: gh.failingCheckNames)
                )
            case .pending:
                GitHubLine(
                    systemImage: "record.circle.fill",
                    color: .yellow,
                    text: "CI is running on the latest push"
                )
            default:
                EmptyView()
            }
            if let lag = gh.deploymentLag, lag.aheadBy > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    // Header in the wording and weight of "1 commit to push";
                    // the branch and "production" are in the pill's tooltip.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "shippingbox")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.brown)
                            .frame(width: 16, alignment: .center)
                        Text("\(lag.aheadBy) commit\(lag.aheadBy == 1 ? "" : "s") to deploy")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    // Same list as "commits to push": subjects, newest
                    // first. Absent when the clone doesn't hold them all.
                    if let subjects = lag.subjects, !subjects.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(subjects.enumerated()), id: \.offset) { _, subject in
                                Text(subject)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary.opacity(0.70))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            // The list is capped at `DeploymentLag.subjectLimit`.
                            if lag.aheadBy > subjects.count {
                                Text("+\(lag.aheadBy - subjects.count) more")
                                    .font(.caption)
                                    .foregroundStyle(.primary.opacity(0.50))
                            }
                        }
                        .padding(.leading, 22) // under the line's text, past its icon
                    }
                }
            }
        }
    }

    /// Failure line text. When we know which check broke, name it —
    /// otherwise stick with the generic phrasing. Capping at three names
    /// keeps the line readable when many checks fail at once.
    private func failureText(failing names: [String]) -> String {
        guard !names.isEmpty else { return "CI failed on the latest push" }
        let head = names.prefix(3).joined(separator: ", ")
        if names.count > 3 {
            return "CI failed: \(head) +\(names.count - 3) more"
        }
        return "CI failed: \(head)"
    }

    /// Opens the repo's PR list page on github.com — same destination the
    /// row's PR badge opens. Rebuilt from `repoURL` rather than plumbed in
    /// from the row view: this popover already resolves its own remote,
    /// and threading a closure through `HoverDetailWindow` for one link
    /// would be more surface area than it's worth.
    private func openPRsListPage() {
        openGitHubPage(forRepoAt: repoURL, path: "pulls")
    }

    /// Opens the repo's issues list page on github.com — same destination
    /// the row's issue badge opens. Mirrors `openPRsListPage`.
    private func openIssuesListPage() {
        openGitHubPage(forRepoAt: repoURL, path: "issues")
    }

    /// Bottom-row "Last fetched X ago" line, observing FetchStateStore +
    /// FetchScheduler so the text refreshes the moment a fetch completes
    /// and the icon swaps to a spinner while one is in flight. Clickable
    /// to force a fetch when `onFetch` is wired — same call as the
    /// "Fetch from remote" item in the row's right-click menu.
    private struct LiveFetchStatusLine: View {
        let repoURL: URL
        @ObservedObject var fetchStateStore: FetchStateStore
        @ObservedObject var fetchScheduler: FetchScheduler
        let onFetch: (() -> Void)?
        @State private var isHovering = false

        private var state: FetchState { fetchStateStore.state(for: repoURL) }
        private var isFetching: Bool { fetchScheduler.inFlightURLs.contains(repoURL) }

        var body: some View {
            if state.noRemote {
                // Don't waste a row on no-remote repos in the detail panel.
                EmptyView()
            } else {
                Divider()
                if let onFetch {
                    Button(action: onFetch) {
                        content
                    }
                    .buttonStyle(.plain)
                    .disabled(isFetching)
                    .onHover { isHovering = $0 && !isFetching }
                    .pointingHandCursor(!isFetching)
                } else {
                    content
                }
            }
        }

        @ViewBuilder
        private var content: some View {
            HStack(spacing: 6) {
                if isFetching {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: state.consecutiveFailures == 0
                          ? "arrow.clockwise"
                          : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(state.consecutiveFailures == 0
                                         ? .primary.opacity(isHovering ? 0.85 : 0.50)
                                         : Color.orange)
                        .frame(width: 12, height: 12)
                }
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(isHovering ? 0.95 : 0.70))
            }
        }

        private var statusText: String {
            if isFetching { return "Fetching…" }
            if state.consecutiveFailures > 0 {
                if let last = state.lastAttemptAt {
                    return "Last fetch failed \(Self.relativeFormatter.localizedString(for: last, relativeTo: Date()))"
                }
                return "Last fetch failed"
            }
            if let success = state.lastSuccessAt {
                return "Last fetched \(Self.relativeFormatter.localizedString(for: success, relativeTo: Date()))"
            }
            return "Not fetched yet"
        }

        private static let relativeFormatter: RelativeDateTimeFormatter = {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            return f
        }()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(repoName)
                .font(.headline)
            Text(status.displayBranch)
                .font(.caption)
                .foregroundStyle(.primary.opacity(0.70))
                .monospaced()
            // Unlike the popup row's threshold-gated suffix, the panel is the
            // "tell me everything" surface — show the age whenever there's
            // pending local work, so a fresh repo reads "2 hours" too. Same
            // computed unit as the row's compact suffix (no clock glyph, so
            // the text left-aligns with the name and branch above it).
            if let date = status.lastActivityDate {
                Text("Last change \(Staleness.age(since: date).ago)")
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.55))
                    .padding(.top, 1)
            }
        }
    }

    private var cleanMessage: some View {
        Label("No pending changes", systemImage: "checkmark.circle.fill")
            .font(.callout)
            .foregroundStyle(.green)
    }

    /// Single-line GitHub-side signal explainer used in the hover detail
    /// panel. Mirrors the icon + color of the popover badge so the line
    /// reads as "the badge, in words". Aligned to the first text baseline
    /// so the icon sits next to the first line if the text wraps to two.
    private struct GitHubLine: View {
        let systemImage: String
        let color: Color
        let text: String

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: systemImage)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(color)
                    .frame(width: 16, alignment: .center)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.primary)
            }
        }
    }

    @ViewBuilder
    private var sections: some View {
        let s = displayStatus
        if let op = s.operation {
            // Same visual language as the GitHub signal lines: icon +
            // one sentence. There's no safe menu-bar action for a parked
            // operation (continue/abort both need context), so the line
            // explains instead of offering buttons.
            GitHubLine(
                systemImage: "exclamationmark.triangle.fill",
                color: .orange,
                text: "\(op.panelLabel) — finish or abort it in your editor or terminal"
            )
        }
        if s.conflicted > 0 {
            DetailSection(
                glyph: "⚠",
                noun: "conflicted file",
                count: s.conflicted,
                items: s.conflictedPaths,
                color: .red,
                limit: Self.itemLimit,
                onOpenItem: fileOpener
            )
        }
        if s.ahead > 0 {
            DetailSection(
                glyph: "↑",
                noun: "commit to push",
                pluralNoun: "commits to push",
                count: s.ahead,
                items: s.aheadCommits,
                color: .blue,
                limit: Self.itemLimit,
                actionGlyph: pushAction != nil ? "↑" : nil,
                actionInFlight: inFlight == .push,
                action: pushAction
            )
        }
        if s.behind > 0 {
            DetailSection(
                glyph: "↓",
                noun: "commit to pull",
                pluralNoun: "commits to pull",
                count: s.behind,
                items: s.behindCommits,
                color: .purple,
                limit: Self.itemLimit,
                actionGlyph: pullAction != nil ? "↓" : nil,
                actionInFlight: inFlight == .pull,
                action: pullAction
            )
        }
        if s.untracked > 0 {
            DetailSection(
                glyph: "★",
                noun: "untracked file",
                count: s.untracked,
                items: s.untrackedPaths,
                color: .green,
                limit: Self.itemLimit,
                onOpenItem: fileOpener
            )
        }
        if s.unstaged > 0 {
            DetailSection(
                glyph: "●",
                noun: "modified file",
                count: s.unstaged,
                items: s.unstagedPaths,
                color: .orange,
                limit: Self.itemLimit,
                onOpenItem: fileOpener
            )
        }
        if s.deleted > 0 {
            DetailSection(
                glyph: "−",
                noun: "deleted file",
                count: s.deleted,
                items: s.deletedPaths,
                color: .red,
                limit: Self.itemLimit,
                onOpenItem: fileOpener
            )
        }
        if s.staged > 0 {
            DetailSection(
                glyph: "+",
                noun: "staged file",
                count: s.staged,
                items: s.stagedPaths,
                color: .teal,
                limit: Self.itemLimit,
                onOpenItem: fileOpener
            )
        }
    }

    /// Pull/push the current branch — wired only when the store and a live
    /// repo are available. The current branch keeps `--ff-only` pull and a
    /// plain push, same as the main row's badges.
    private var pullAction: (() -> Void)? {
        guard let store, let repo = liveRepo else { return nil }
        return { store.pull(repo: repo) }
    }
    private var pushAction: (() -> Void)? {
        guard let store, let repo = liveRepo else { return nil }
        return { store.push(repo: repo) }
    }
}

private struct DetailSection: View {
    let glyph: String
    let noun: String
    /// Explicit plural for nouns where the head word isn't the last one
    /// ("commit to pull" → "commits to pull", not "commit to pulls").
    /// Defaults to `noun + "s"`, which is right for the file sections.
    var pluralNoun: String? = nil
    let count: Int
    let items: [String]
    let color: Color
    let limit: Int
    /// When set, each listed path becomes a button that opens that file.
    /// Left nil for commit-subject sections (ahead/behind), which aren't paths.
    var onOpenItem: ((String) -> Void)? = nil
    /// When set, a trailing compact badge in the header runs this action —
    /// pull/push the current branch, matching the "Other branches" rows.
    /// `actionGlyph` is the badge arrow; nil leaves the section read-only.
    var actionGlyph: String? = nil
    var actionInFlight: Bool = false
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(glyph)
                    .font(.body.weight(.semibold).monospacedDigit())
                    .foregroundStyle(color)
                Text(headerText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let action, let actionGlyph {
                    Spacer(minLength: 8)
                    ActionBadge(glyph: actionGlyph, count: count, color: color,
                                isInFlight: actionInFlight, compact: true, action: action)
                        .disabled(actionInFlight)
                }
            }

            if items.isEmpty {
                // `git log` follow-up failed (rare) — header alone is fine.
                EmptyView()
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, text in
                        if let onOpenItem {
                            ClickablePath(text: text) { onOpenItem(text) }
                        } else {
                            Text(text)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary.opacity(0.70))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if items.count > limit {
                        Text("+\(items.count - limit) more")
                            .font(.caption)
                            .foregroundStyle(.primary.opacity(0.50))
                    }
                }
                .padding(.leading, 18) // align under the header text, not the glyph
            }
        }
    }

    private var headerText: String {
        let word = count == 1 ? noun : (pluralNoun ?? noun + "s")
        return "\(count) \(word)"
    }
}

/// "Other branches" block in the detail panel: every local tracking branch
/// except the checked-out one, with its own pull (behind-only) or push
/// (ahead-only) action. Reads live from the store so counts update and the
/// header spinner shows while a per-branch action runs; renders nothing when
/// there's no drift to act on.
private struct OtherBranchesSection: View {
    @ObservedObject var store: RepoStore
    let repoID: UUID

    private var repo: Repo? { store.repos.first { $0.id == repoID } }
    private var branches: [BranchStatus] { repo?.status?.otherBranches ?? [] }
    private var goneBranches: [BranchStatus] { repo?.status?.goneBranches ?? [] }
    /// In-flight is tracked per repo, not per branch, so any branch action
    /// disables them all and shows one spinner in the header. Avoids painting
    /// a misleading spinner on every row when we can't say which one is busy.
    private var isInFlight: Bool { store.inFlight[repoID] != nil }

    var body: some View {
        if let repo, !branches.isEmpty || !goneBranches.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Other branches")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if isInFlight {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.6)
                            .frame(width: 12, height: 12)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(branches, id: \.name) { branch in
                        OtherBranchRow(
                            branch: branch,
                            isInFlight: isInFlight,
                            onPull: { store.pullBranch(repo: repo, branch: branch) },
                            onPush: { store.pushBranch(repo: repo, branch: branch) }
                        )
                    }
                    // Leftovers last — they're housekeeping, not pending work.
                    ForEach(goneBranches, id: \.name) { branch in
                        GoneBranchRow(
                            branch: branch,
                            isInFlight: isInFlight,
                            onDelete: { confirmDelete(repo: repo, branch: branch) }
                        )
                    }
                }
                .padding(.leading, 2)
            }
        }
    }

    /// Deleting uses `-D` (squash-merged branches never register as merged,
    /// so `-d` would refuse) — which can genuinely discard commits. That
    /// earns a modal confirmation, same pattern as the push/pull error alerts.
    private func confirmDelete(repo: Repo, branch: BranchStatus) {
        let alert = NSAlert()
        alert.messageText = "Delete branch “\(branch.name)”?"
        alert.informativeText = "Its upstream \(branch.upstream) no longer exists on the remote — usually a merged PR whose branch was cleaned up. Deleting can discard commits git can't verify as merged (e.g. after a squash merge)."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            store.deleteBranch(repo: repo, branch: branch)
        }
    }
}

/// "Pull requests" block in the detail panel: every open PR, drafts
/// included — this is the one place drafts show at all, since they never
/// make the row badge appear. Sorted so whatever needs the viewer floats
/// to the top; capped at `rowLimit` with a "+N more" row that opens the
/// repo's full PR list on github.com. Modeled on `OtherBranchesSection`.
private struct PullRequestsSection: View {
    let prs: [PRSummary]
    let onOpenAll: () -> Void

    private static let rowLimit = 8

    private var sorted: [PRSummary] {
        prs.sorted { lhs, rhs in
            if lhs.attention.sortRank != rhs.attention.sortRank {
                return lhs.attention.sortRank < rhs.attention.sortRank
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pull requests")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(sorted.prefix(Self.rowLimit)) { pr in
                    PullRequestRow(pr: pr)
                }
                if sorted.count > Self.rowLimit {
                    Button(action: onOpenAll) {
                        Text("+\(sorted.count - Self.rowLimit) more")
                            .font(.caption)
                            .foregroundStyle(.primary.opacity(0.50))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
            }
            .padding(.leading, 2)
        }
    }
}

/// One PR row: an attention dot, the number and title on the first line,
/// and an "@author · reason" caption underneath. Two lines on purpose —
/// the panel is ~320pt wide and a trailing caption like "waiting on
/// @some-long-login" squeezed the title down to an ellipsis and wrapped
/// the number. The whole row opens the PR on github.com — there's no
/// single safe inline action the way pull/push have one, so unlike
/// `OtherBranchRow` this doesn't carry a badge.
private struct PullRequestRow: View {
    let pr: PRSummary
    @State private var isHovered = false

    var body: some View {
        Button(action: openPR) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                dot
                Text("#\(pr.number)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    Text(pr.title)
                        .font(.callout)
                        .foregroundStyle(pr.attention.isMine ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !trailingText.isEmpty {
                        Text(trailingText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? Color.primary.opacity(0.08) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var dot: some View {
        switch pr.attention {
        case .mine:
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.indigo)
        case .waiting:
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
        case .draft:
            Image(systemName: "circle")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
        }
    }

    /// "@author · reason", collapsing the redundant halves: bot rows drop
    /// the reason ("bot" just repeats what the login already says), the
    /// waiting-on-author reason folds the author into itself (so we don't
    /// say "@author · waiting on @author"), and a blank reason
    /// (not-involved) leaves just the author.
    private var trailingText: String {
        let author = pr.authorLogin.isEmpty ? "" : "@\(pr.authorLogin)"
        let reason = pr.attention.reason
        if reason == .bot {
            return author
        }
        if reason == .waitingOnAuthor {
            return reason.label.replacingOccurrences(of: "<author>", with: pr.authorLogin)
        }
        let label = reason.label
        if label.isEmpty {
            return author
        }
        return author.isEmpty ? label : "\(author) · \(label)"
    }

    private func openPR() {
        guard let url = URL(string: pr.url) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// "Issues" block in the detail panel: every open issue we fetched (up to
/// 50), sorted so anything that needs the viewer floats to the top.
/// Capped at `rowLimit` with a "+N more" row — computed from
/// `openIssueCount` (the GraphQL total) rather than the fetched array, so
/// the count stays accurate for a repo with more than 50 open issues.
/// Modeled on `PullRequestsSection`.
private struct IssuesSection: View {
    let issues: [IssueSummary]
    let openIssueCount: Int
    /// Label as typed in Settings — drives both the sort (ignored issues
    /// sink to the bottom) and each row's ignored styling/caption.
    let ignoredIssueLabel: String
    let onOpenAll: () -> Void

    private static let rowLimit = 8

    /// Assigned-to-me first, then unclaimed, then somebody else's,
    /// ignored last —
    /// ignored issues stay listed (right-click "why is this here" should
    /// always have an answer) but sink below issues that actually need a
    /// look. `updatedAt` desc breaks ties within each group.
    private var sorted: [IssueSummary] {
        issues.sorted { lhs, rhs in
            let l = sortRank(lhs)
            let r = sortRank(rhs)
            if l != r { return l < r }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    private func sortRank(_ issue: IssueSummary) -> Int {
        if issue.isIgnored(label: ignoredIssueLabel) { return 3 }
        if issue.isAssignedToMe { return 0 }
        return issue.isUnclaimed ? 1 : 2
    }

    private var remainingCount: Int {
        // Against the rows actually shown, so rows + "more" always adds
        // up to the total even when fewer than `rowLimit` came back.
        max(0, openIssueCount - min(issues.count, Self.rowLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Issues")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(sorted.prefix(Self.rowLimit)) { issue in
                    IssueRow(issue: issue, ignoredIssueLabel: ignoredIssueLabel)
                }
                if remainingCount > 0 {
                    Button(action: onOpenAll) {
                        Text("+\(remainingCount) more")
                            .font(.caption)
                            .foregroundStyle(.primary.opacity(0.50))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
            }
            .padding(.leading, 2)
        }
    }
}

/// One issue row: an attention dot, the number and title on the first
/// line, and an "@author" caption underneath (with "assigned to you"
/// appended when it is, or the ignored label's name when it's ignored).
/// The whole row opens the issue on github.com — modeled on
/// `PullRequestRow`.
private struct IssueRow: View {
    let issue: IssueSummary
    let ignoredIssueLabel: String
    @State private var isHovered = false

    private var isIgnored: Bool { issue.isIgnored(label: ignoredIssueLabel) }

    var body: some View {
        Button(action: openIssue) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                dot
                Text("#\(issue.number)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    Text(issue.title)
                        .font(.callout)
                        .foregroundStyle(issue.needsMe && !isIgnored ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !trailingText.isEmpty {
                        Text(trailingText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? Color.primary.opacity(0.08) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
    }

    /// Hollow dot for an ignored issue — same look as a draft PR's dot in
    /// `PullRequestRow`: neither "needs you" nor "waiting", just parked.
    ///
    /// Otherwise filled: magenta when it needs the viewer (assigned to
    /// them, or unclaimed), grey when it's somebody else's.
    @ViewBuilder
    private var dot: some View {
        if isIgnored {
            Image(systemName: "circle")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
        } else {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(issue.needsMe ? issueColor : .secondary)
        }
    }

    /// "@author · assigned to you" / "@author · <label>" for an ignored
    /// issue (the label exactly as typed in Settings, not as GitHub
    /// happens to capitalize it) / just the author otherwise — collapsing
    /// to one half when the author is empty (deleted account) or is the
    /// viewer, whose own login on every row of a solo repo is just noise.
    /// Unclaimed gets no caption for the same reason: it'd be
    /// "unassigned" on every single row, and the dot already says it.
    private var trailingText: String {
        let author = issue.authorLogin.isEmpty || issue.isAuthoredByMe ? "" : "@\(issue.authorLogin)"
        if isIgnored {
            let label = ignoredIssueLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return author.isEmpty ? label : "\(author) · \(label)"
        }
        guard issue.isAssignedToMe else { return author }
        return author.isEmpty ? "assigned to you" : "\(author) · assigned to you"
    }

    private func openIssue() {
        guard let url = URL(string: issue.url) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// One upstream-gone branch: muted name, a "gone" tag explaining why it's
/// listed, and a trash button. No counts — ahead/behind are meaningless
/// against an upstream that no longer exists.
private struct GoneBranchRow: View {
    let branch: BranchStatus
    let isInFlight: Bool
    let onDelete: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Text(branch.name)
                .font(.caption.monospaced())
                .foregroundStyle(.primary.opacity(0.45))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            Text("upstream gone")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(isHovered ? Color.red : Color.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: interactiveCornerRadius)
                            .fill(isHovered ? Color.red.opacity(0.15) : .clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
            }
            .buttonStyle(.plain)
            .disabled(isInFlight)
            .pointingHandCursor(!isInFlight)
            .onHover { isHovered = $0 }
            .help("Delete this local branch")
        }
    }
}

/// One branch row: name on the left, an interactive badge on the right whose
/// glyph encodes the only safe action — `↓` pull for behind-only, `↑` push for
/// ahead-only. Diverged branches show both counts greyed with a "diverged"
/// tag and no action (can't fast-forward either way).
private struct OtherBranchRow: View {
    let branch: BranchStatus
    let isInFlight: Bool
    let onPull: () -> Void
    let onPush: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(branch.name)
                .font(.caption.monospaced())
                .foregroundStyle(.primary.opacity(branch.isDiverged ? 0.45 : 0.80))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if branch.isDiverged {
                ReadOnlyBadge(glyph: "↑", count: branch.ahead, color: .secondary, compact: true)
                ReadOnlyBadge(glyph: "↓", count: branch.behind, color: .secondary, compact: true)
                Text("diverged")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if branch.isFastForwardable {
                ActionBadge(glyph: "↓", count: branch.behind, color: .purple,
                            isInFlight: false, compact: true, action: onPull)
                    .disabled(isInFlight)
            } else if branch.isPushable {
                ActionBadge(glyph: "↑", count: branch.ahead, color: .blue,
                            isInFlight: false, compact: true, action: onPush)
                    .disabled(isInFlight)
            }
        }
    }
}

/// A monospaced file path that opens the file on click. Brightens and
/// underlines on hover with a pointing-hand cursor so it reads as a link.
private struct ClickablePath: View {
    let text: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.caption.monospaced())
                .foregroundStyle(.primary.opacity(hovered ? 1.0 : 0.70))
                .underline(hovered)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { hovered = $0 }
    }
}

/// Opens `https://github.com/<owner>/<repo>/<path>` for the repo at
/// `repoURL`, resolving owner/repo from the local origin URL. Does
/// nothing when the remote isn't on github.com — the badges that lead
/// here wouldn't have rendered in that case anyway.
private func openGitHubPage(forRepoAt repoURL: URL, path: String) {
    guard let urlString = GitService.remoteURL(at: repoURL),
          let remote = GitHubRemoteParser.parse(urlString),
          let url = URL(string: "https://github.com/\(remote.owner)/\(remote.repo)/\(path)") else {
        return
    }
    NSWorkspace.shared.open(url)
}

/// "3 commits on main not deployed to production".
private func undeployedText(_ lag: DeploymentLag) -> String {
    "\(lag.aheadBy) commit\(lag.aheadBy == 1 ? "" : "s") on \(lag.defaultBranch) not deployed to production"
}

/// Compare path production → default branch, branch percent-encoded.
private func githubComparePath(for lag: DeploymentLag) -> String {
    let branch = lag.defaultBranch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? lag.defaultBranch
    return "compare/\(lag.deployedSHA)...\(branch)"
}

/// "2 other branches have commits to pull".
private func otherBranchesText(_ count: Int, verb: String) -> String {
    "\(count) other \(count == 1 ? "branch has" : "branches have") commits to \(verb)"
}

struct StatusBadges: View {
    let status: RepoStatus
    let githubStatus: GitHubRepoStatus?
    /// Issue label treated as "not something to act on" — plain string
    /// rather than reading `ConfigStore` directly, since this view has
    /// no environment object of its own. See `Config.gitHubIgnoredIssueLabel`.
    let ignoredIssueLabel: String
    let inFlight: InFlightAction?
    let onPush: () -> Void
    let onPull: () -> Void
    let onOpenPRs: () -> Void
    let onOpenIssues: () -> Void
    let onOpenDeploy: () -> Void
    let onOpenCI: () -> Void

    var body: some View {
        // The green "all clear" checkmark only appears when *nothing*
        // needs attention — local-clean alone isn't enough, since a
        // failing CI, an open PR, or an open (non-ignored) issue also
        // counts. Otherwise it'd sit next to the very badges it
        // contradicts.
        let hasCIBadge = githubStatus?.ciStatus == .failure
                      || githubStatus?.ciStatus == .pending
        let hasPRBadge = githubStatus?.hasOpenPRs == true
        // Built once per render — it walks every fetched issue's labels.
        let issueCount = githubStatus?.issueCount(ignoringLabel: ignoredIssueLabel)
        let hasIssueBadge = issueCount?.isEmpty == false
        let hasDeployBadge = (githubStatus?.undeployedCommitCount ?? 0) > 0
        // A pullable/pushable *other* branch also counts as "not clear" — the
        // muted teaser below would otherwise sit next to a green checkmark.
        let allClear = status.isClean && !hasCIBadge && !hasPRBadge && !hasIssueBadge && !hasDeployBadge
                    && !status.hasActionableOtherBranch

        HStack(spacing: 4) {
            // GitHub-side signals come first — they're "outside world"
            // status, separate from the local git state pills on the right.
            // CI red/running is rendered as a single icon (no count); PR
            // and issue pills show the mine/other split with the muted tail.
            if let gh = githubStatus {
                CIBadge(status: gh.ciStatus, action: onOpenCI)
                if gh.hasOpenPRs {
                    PRBadge(count: gh.prCount, action: onOpenPRs)
                }
                if let issueCount, hasIssueBadge {
                    IssueBadge(
                        count: issueCount,
                        ignoredIssueLabel: ignoredIssueLabel,
                        action: onOpenIssues
                    )
                }
                if let lag = gh.deploymentLag, hasDeployBadge {
                    DeployBadge(lag: lag, action: onOpenDeploy)
                }
            }

            if allClear {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.green)
            } else if !status.isClean {
                // Commit-level state first (ahead / behind), then file-level
                // as a progression (untracked → unstaged → staged). Unicode
                // arrows for direction, git porcelain letters for file state.
                // The ahead/behind badges are interactive — click to push/pull.
                if status.ahead > 0 {
                    ActionBadge(
                        glyph: "↑",
                        count: status.ahead,
                        color: .blue,
                        isInFlight: inFlight == .push,
                        action: onPush
                    )
                }
                if status.behind > 0 {
                    ActionBadge(
                        glyph: "↓",
                        count: status.behind,
                        color: .purple,
                        isInFlight: inFlight == .pull,
                        action: onPull
                    )
                }
                // Conflicts lead the file badges — they block everything
                // else and are the one state that can't wait.
                if status.conflicted > 0 {
                    ReadOnlyBadge(glyph: "⚠", count: status.conflicted, color: .red)
                }
                if status.untracked > 0 {
                    ReadOnlyBadge(glyph: "★", count: status.untracked, color: .green)
                }
                if status.unstaged > 0 {
                    ReadOnlyBadge(glyph: "●", count: status.unstaged, color: .orange)
                }
                if status.deleted > 0 {
                    ReadOnlyBadge(glyph: "−", count: status.deleted, color: .red)
                }
                if status.staged > 0 {
                    ReadOnlyBadge(glyph: "+", count: status.staged, color: .teal)
                }
            }

            // Muted other-branch teaser — shown whether or not the current
            // branch is dirty. Non-interactive on purpose: the hover panel's
            // "Other branches" section owns the per-branch pull/push (it knows
            // which branch). This badge just gets the repo to surface and
            // nudges you to look. `.secondary` keeps it visually subordinate
            // to the loud current-branch pills. Counts branches, not commits:
            // next to a branch without an upstream, a sum of commits reads as
            // that branch's own. The panel shows the commits per branch.
            let otherPull = status.pullableOtherBranches.count
            let otherPush = status.pushableOtherBranches.count
            if otherPull > 0 {
                ReadOnlyBadge(glyph: "↓", count: otherPull, color: .secondary)
                    .help(otherBranchesText(otherPull, verb: "pull"))
            }
            if otherPush > 0 {
                ReadOnlyBadge(glyph: "↑", count: otherPush, color: .secondary)
                    .help(otherBranchesText(otherPush, verb: "push"))
            }
        }
    }
}

/// Compact PR pill: `⤴ 2 / 3` where `2` is PRs that need the viewer's
/// action (indigo) and `/ 3` is everything else still open — waiting on
/// someone else, or a bot's — in a muted indigo tail. When nothing needs
/// the viewer the whole pill (icon, number, border) turns `.secondary`
/// instead, so it reads as background noise rather than a call to
/// action; it still shows the waiting count so the repo doesn't look
/// PR-free. Drafts never factor in here — they only ever show up in the
/// hover panel's PR list.
private struct PRBadge: View {
    let count: PRCount
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let needsMe = count.mine > 0
        // Indigo when something needs the viewer, otherwise the pill
        // fully desaturates to .secondary — icon, number and border all
        // follow `primary` so there's one flip between the two states
        // instead of three independent ones to keep in sync.
        let primary: Color = needsMe ? .indigo : .secondary
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(primary)
                Text("\(needsMe ? count.mine : count.waiting)")
                    .foregroundStyle(primary)
                if needsMe && count.waiting > 0 {
                    // Stay in the indigo family but much lighter, so the
                    // waiting tail recedes visually while still feeling
                    // like part of the same pill rather than disconnected
                    // grey text.
                    Text("/ \(count.waiting)")
                        .foregroundStyle(primary.opacity(0.4))
                }
            }
            .fixedSize()
            .font(.body.weight(.medium).monospacedDigit())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? primary.opacity(0.18) : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .strokeBorder(primary.opacity(isHovered ? 0.0 : 0.35), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .help(prTooltip)
    }

    private var prTooltip: String {
        let m = count.mine
        let w = count.waiting
        if m > 0 && w > 0 {
            return "\(m) need\(m == 1 ? "s" : "") you · \(w) waiting"
        }
        if m > 0 {
            return "\(m) need\(m == 1 ? "s" : "") you"
        }
        return "\(w) open, none need you"
    }
}

/// Issue accent: a custom magenta, because every system hue is either
/// taken or sits next to one that is. Green collided with the untracked
/// ★ and the all-clear checkmark, indigo with the blue push pill, and
/// system pink is ~12° from red so it read as an error. Magenta sits in
/// the one real gap on the wheel, between purple (pull) and red.
private let issueColor = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(srgbRed: 0.94, green: 0.38, blue: 0.75, alpha: 1)  // #F062C0
        : NSColor(srgbRed: 0.81, green: 0.18, blue: 0.63, alpha: 1)  // #CF2FA0
})

/// Compact issue pill, modeled 1:1 on `PRBadge`: `⊙ 2 / 3` where `2` is
/// issues that need the viewer (magenta) — assigned to them, or assigned
/// to nobody on a repo they maintain — and `/ 3` is somebody else's, in
/// a muted magenta tail. When nothing needs the viewer the whole pill
/// turns `.secondary` — same single-`primary` flip
/// as `PRBadge`, so it reads as background noise rather than a call to
/// action, while still showing the open count so the repo doesn't look
/// issue-free.
private struct IssueBadge: View {
    let count: IssueCount
    /// Label as typed in Settings — only needed for the tooltip's
    /// "labelled <label>" tail, since `count.ignored` already reflects
    /// the filtered math.
    let ignoredIssueLabel: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let needsMe = count.mine > 0
        let primary: Color = needsMe ? issueColor : .secondary
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "smallcircle.filled.circle")
                    .foregroundStyle(primary)
                Text("\(needsMe ? count.mine : count.other)")
                    .foregroundStyle(primary)
                if needsMe && count.other > 0 {
                    Text("/ \(count.other)")
                        .foregroundStyle(primary.opacity(0.4))
                }
            }
            .fixedSize()
            .font(.body.weight(.medium).monospacedDigit())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? primary.opacity(0.18) : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .strokeBorder(primary.opacity(isHovered ? 0.0 : 0.35), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .help(issueTooltip)
    }

    private var issueTooltip: String {
        let m = count.mine
        let o = count.other
        let base: String
        if m > 0 && o > 0 {
            base = "\(m) need\(m == 1 ? "s" : "") you · \(o) someone else's"
        } else if m > 0 {
            base = "\(m) need\(m == 1 ? "s" : "") you"
        } else {
            base = "\(o) open, none need you"
        }
        guard count.ignored > 0 else { return base }
        let label = ignoredIssueLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(base) · \(count.ignored) labelled \(label)"
    }
}

/// Undeployed-commits pill: `📦 3`, modeled on `PRBadge`. Only rendered
/// when the default branch is ahead of production.
private struct DeployBadge: View {
    let lag: DeploymentLag
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let primary: Color = .brown
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "shippingbox")
                    .foregroundStyle(primary)
                Text("\(lag.aheadBy)")
                    .foregroundStyle(primary)
            }
            .fixedSize()
            .font(.body.weight(.medium).monospacedDigit())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? primary.opacity(0.18) : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .strokeBorder(primary.opacity(isHovered ? 0.0 : 0.35), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .help(undeployedText(lag))
    }
}

/// CI status indicator. Renders nothing for `.success` and `.none` —
/// matches the "hide repos with no changes" philosophy: green CI is not
/// a signal worth showing. `.failure` and `.pending` get visible icons.
private struct CIBadge: View {
    let status: CIStatus
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        // Icon + color follow GitHub Actions' own visual language so
        // the badges read as "this is what github.com would show":
        //   ✕ red filled circle  → failure
        //   ◉ yellow ring + dot  → running / queued
        switch status {
        case .failure:
            badge(systemName: "xmark.circle.fill", color: .red, tip: "CI failed on the latest push to this branch")
        case .pending:
            badge(systemName: "record.circle.fill", color: .yellow, tip: "CI is running on the latest push")
        default:
            EmptyView()
        }
    }

    private func badge(systemName: String, color: Color, tip: String) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.body.weight(.medium))
                .foregroundStyle(color)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: interactiveCornerRadius)
                        .fill(isHovered ? color.opacity(0.18) : .clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: interactiveCornerRadius)
                        .strokeBorder(color.opacity(isHovered ? 0.0 : 0.35), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .help(tip)
    }
}

/// Read-only status indicator — untracked / modified / staged. No hover
/// state, no tooltip — the enclosing row's detail popover surfaces the
/// full breakdown on hover.
private struct ReadOnlyBadge: View {
    let glyph: String
    let count: Int
    let color: Color
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 2) {
            Text(glyph)
            Text("\(count)")
        }
        .fixedSize()
        .font((compact ? Font.caption : Font.body).weight(.medium).monospacedDigit())
        .foregroundStyle(color)
        .padding(.horizontal, 4)
        .padding(.vertical, compact ? 1 : 2)
    }
}


/// Interactive push/pull badge. Shows a hover-fill and a pointing-hand
/// cursor so it's obviously clickable, and swaps to a spinner while the
/// command is running. Details (counts, commit subjects) are surfaced
/// via the enclosing row's hover popover instead of a per-badge tooltip.
private struct ActionBadge: View {
    let glyph: String
    let count: Int
    let color: Color
    let isInFlight: Bool
    var compact: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isInFlight {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 22, height: 14)
                } else {
                    HStack(spacing: 2) {
                        Text(glyph)
                        Text("\(count)")
                    }
                }
            }
            .fixedSize()
            .font((compact ? Font.caption : Font.body).weight(.medium).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, compact ? 4 : 5)
            .padding(.vertical, compact ? 1 : 2)
            .background(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .fill(isHovered ? color.opacity(0.18) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: interactiveCornerRadius)
                    .strokeBorder(color.opacity(isHovered ? 0.0 : 0.35), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: interactiveCornerRadius))
        }
        .buttonStyle(.plain)
        .disabled(isInFlight)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

// MARK: - Actions menu button

/// A "⋯" button that shows the configured actions as a native NSMenu.
/// Replaces SwiftUI's `.contextMenu` which doesn't work inside an
/// NSMenu custom-view item (the menu's tracking loop swallows events).
private struct ActionsMenuButton: View {
    let actions: [Action]
    let onAction: (Action) -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            showMenu()
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.primary.opacity(isHovered ? 0.70 : 0.40))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
    }

    private func showMenu() {
        let menu = NSMenu()
        let header = NSMenuItem(title: "Open with", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        for action in actions {
            let item = ActionMenuItem(title: action.name, callback: { onAction(action) })
            if let nsImage = AppIcons.icon(for: action) {
                let size: CGFloat = 16
                let resized = NSImage(size: NSSize(width: size, height: size))
                resized.lockFocus()
                nsImage.draw(in: NSRect(origin: .zero, size: NSSize(width: size, height: size)),
                             from: .zero, operation: .sourceOver, fraction: 1.0)
                resized.unlockFocus()
                item.image = resized
            }
            menu.addItem(item)
        }

        // Show at the mouse location.
        if let event = NSApp.currentEvent {
            NSMenu.popUpContextMenu(menu, with: event, for: NSApp.keyWindow?.contentView ?? NSView())
        }
    }
}

/// NSMenuItem subclass that holds a closure callback instead of
/// relying on target-action with a stable `self` reference.
private final class ActionMenuItem: NSMenuItem {
    private let callback: () -> Void

    init(title: String, callback: @escaping () -> Void) {
        self.callback = callback
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { callback() }
}
