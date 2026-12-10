import AppKit
import SwiftUI
import Observation
import SimMonitorCore

enum SimAction: String, Identifiable {
    case boot, shutdown, restart, erase, delete

    var id: String { rawValue }

    var title: String {
        switch self {
        case .boot: "Boot"
        case .shutdown: "Shut Down"
        case .restart: "Restart"
        case .erase: "Erase"
        case .delete: "Delete"
        }
    }

    var progressTitle: String {
        switch self {
        case .boot: "Booting…"
        case .shutdown: "Shutting down…"
        case .restart: "Restarting…"
        case .erase: "Erasing…"
        case .delete: "Deleting…"
        }
    }

    /// Destructive actions ask for confirmation first.
    var confirmation: String? {
        switch self {
        case .erase: "Erase all apps, data and settings? The simulator itself is kept."
        case .delete: "Delete this simulator and everything on it? This can't be undone."
        default: nil
        }
    }
}

@MainActor
@Observable
final class SimulatorStore {
    static let shared = SimulatorStore()

    private(set) var simulators: [Simulator] = [] {
        didSet { simulatorsByID = Dictionary(simulators.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    /// Lets each row look up its own simulator, so it always draws the current state.
    private(set) var simulatorsByID: [String: Simulator] = [:]
    /// Leftover parallel-testing clones from ~/Library/Developer/XCTestDevices. They live in
    /// their own device set, so they're listed and acted on apart from the rest.
    private(set) var clones: [Simulator] = [] {
        didSet { clonesByID = Dictionary(clones.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    private(set) var clonesByID: [String: Simulator] = [:]
    /// Leases from the shared `simpool` pool, keyed by UDID. Empty when the pool isn't in use.
    private(set) var poolClaims: [String: PoolClaim] = [:]
    /// The Test Clones section is open. There can be hundreds, so it starts closed.
    var showsClones = false
    private(set) var usage: [String: ResourceUsage] = [:]
    /// Progress label per simulator that has an action in flight.
    private(set) var pending: [String: String] = [:]
    private(set) var hasLoaded = false
    var errorMessage: String?
    var expandedID: String?
    /// The row the keyboard or pointer is on.
    var highlightedID: String?
    /// Bumped when the highlight moves by keyboard, so the list can scroll to follow it.
    private(set) var keyboardMoveCount = 0
    var isSelecting = false {
        didSet { if !isSelecting { selection = [] } }
    }
    var selection: Set<String> = []
    /// The New Simulator form is showing in place of the list.
    var isCreating = false
    /// A `simctl create` is running.
    private(set) var isSubmittingCreation = false
    /// A simulator created while the popover was closed, to reveal when it opens.
    @ObservationIgnored private var revealOnOpen: String?
    /// The popover is on screen, so poll faster.
    var isVisible = false {
        didSet {
            guard isVisible, !oldValue else { return }
            // Whatever happened while the popover was closed, open on fresh data.
            // The list is rebuilt scrolled to the top, so nothing further down stays
            // highlighted or expanded out of sight.
            openCount += 1
            if !isSubmittingCreation { isCreating = false }
            highlightedID = revealOnOpen
            expandedID = revealOnOpen
            revealOnOpen = nil
            lastListRefresh = nil
            viewer = Self.findViewer()
            wake()
        }
    }
    /// Counts popover openings. The list is rebuilt for each one.
    private(set) var openCount = 0
    /// The app that shows a simulator's screen: Device Hub from Xcode 27, Simulator before.
    private(set) var viewer: SimulatorViewer? = SimulatorStore.findViewer()

    private let sampler = Sampler()
    private var pollTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var lastListRefresh: ContinuousClock.Instant?
    private var loader: Task<Void, Never>?
    private var refreshesRequested = 0
    private var refreshesCovered = 0
    private var listFailures = 0
    private var hasReportedListFailure = false
    private var reportNextListFailure = false
    /// Where the pointer was at the last key press. Rows scrolling under a pointer that
    /// hasn't moved shouldn't steal the highlight from the keyboard.
    @ObservationIgnored private var pointerAtLastKeyPress: CGPoint?

    private init() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                let delay: Duration = self.isVisible ? .seconds(2) : .seconds(5)
                let sleep = Task<Void, Never> { try? await Task.sleep(for: delay) }
                self.sleepTask = sleep
                await sleep.value
            }
        }
    }

    @ObservationIgnored private var isDemo = false

    #if DEBUG
    /// Stops polling and shows fixed data instead, for screenshots.
    func loadDemoData(
        simulators: [Simulator], clones: [Simulator] = [], poolClaims: [String: PoolClaim] = [:],
        usage: [String: ResourceUsage]
    ) {
        isDemo = true
        pollTask?.cancel()
        self.simulators = simulators
        self.clones = clones
        self.poolClaims = poolClaims
        self.usage = usage
        hasLoaded = true
    }
    #endif

    // MARK: Derived

    /// Rows in the order the list shows them.
    var ordered: [Simulator] { running + stopped }
    /// The list's contents: a header for each section that has simulators, then its rows.
    var listItems: [ListItem] {
        var items: [ListItem] = []
        for (section, simulators) in [(ListSection.running, running), (.stopped, stopped)] where !simulators.isEmpty {
            items.append(.header(section))
            items += simulators.map { .simulator($0.udid) }
        }
        if !clones.isEmpty {
            items.append(.header(.clones))
            if showsClones { items += clones.map { .clone($0.udid) } }
        }
        return items
    }
    func simulators(in section: ListSection) -> [Simulator] {
        switch section {
        case .running: running
        case .stopped: stopped
        case .clones: clones
        }
    }
    var selected: [Simulator] { simulators.filter { selection.contains($0.udid) } }
    var running: [Simulator] { simulators.filter(\.isRunning) }
    var stopped: [Simulator] { simulators.filter { !$0.isRunning } }
    var runningCount: Int { simulators.count(where: \.isRunning) }
    var unavailableCount: Int { simulators.count { !$0.isAvailable } }
    var totalUsage: ResourceUsage { usage.values.reduce(ResourceUsage(), +) }
    var totalDiskBytes: Int64 { simulators.reduce(0) { $0 + $1.dataSize } }
    /// Clones that are safe to delete.
    var deletableClones: [Simulator] {
        clones.filter { pending[$0.udid] == nil && !$0.isCloneInUse(among: clones) }
    }

    // MARK: Polling

    /// Cuts the current wait short so the next sample happens now.
    private func wake() {
        sleepTask?.cancel()
    }

    private func tick() async {
        guard !isDemo else { return }
        let sample = await sampler.sample()
        if sample != usage { usage = sample }

        // The process table is cheap to read, so use it to notice boots and shutdowns
        // right away and only re-run simctl when something changed or the list is stale.
        let knownRunning = Set((simulators + clones).lazy.filter(\.isRunning).map(\.udid))
        let staleAfter: Duration = isVisible ? .seconds(6) : .seconds(30)
        let isStale = lastListRefresh.map { ContinuousClock.now - $0 > staleAfter } ?? true
        if isStale || Set(sample.keys) != knownRunning {
            await refreshList()
        }
    }

    /// Reloads the list from simctl. Reloads run one at a time, and a caller only returns
    /// once a reload that started after its request has finished, so it sees the effect of
    /// whatever it just did and an older answer can never replace a newer one. Callers that
    /// arrive while one is running share the next one.
    func refreshList(reportingFailure: Bool = false) async {
        guard !isDemo else { return }
        if reportingFailure { reportNextListFailure = true }
        refreshesRequested += 1
        let mine = refreshesRequested
        while refreshesCovered < mine {
            if let loader {
                await loader.value
                continue
            }
            let covering = refreshesRequested
            let task = Task {
                await loadList()
                refreshesCovered = max(refreshesCovered, covering)
                loader = nil
            }
            loader = task
            await task.value
        }
    }

    private func loadList() async {
        guard !isDemo else { return }
        lastListRefresh = .now
        // The clone set is listed alongside. If it can't be read, the main list still updates
        // and the clones keep their last known state.
        async let cloneList = Self.listClones()
        do {
            let list = try await Simctl.list()
            guard !isDemo else { return }
            if list != simulators {
                simulators = list
                let ids = Set(list.map(\.udid))
                if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
                if let id = highlightedID, !ids.contains(id) { highlightedID = nil }
                if let id = expandedID, !ids.contains(id) { expandedID = nil }
            }
            hasLoaded = true
            listFailures = 0
            hasReportedListFailure = false
            reportNextListFailure = false
        } catch {
            // One failed poll isn't worth a banner, but a list that stays stale is, once.
            // A refresh the user asked for always reports.
            listFailures += 1
            let isStale = listFailures >= 3 && !hasReportedListFailure
            if !hasLoaded || isStale || reportNextListFailure {
                errorMessage = "Couldn't list simulators: \(error.localizedDescription)"
                hasReportedListFailure = true
            }
            reportNextListFailure = false
        }
        if let clones = await cloneList, !isDemo, clones != self.clones {
            self.clones = clones
        }
        // A small JSON file, cheap to read with every list.
        let claims = SimPool.claims()
        if !isDemo, claims != poolClaims { poolClaims = claims }
    }

    private nonisolated static func listClones() async -> [Simulator]? {
        try? await Simctl.list(in: .testClones)
    }

    // MARK: Actions

    func perform(_ action: SimAction, on simulator: Simulator) {
        let udid = simulator.udid
        guard pending[udid] == nil else { return }
        pending[udid] = action.progressTitle
        Task {
            do {
                try await Self.run(action, on: simulator)
            } catch {
                errorMessage = "\(action.title) failed for “\(simulator.name)”: \(error.localizedDescription)"
            }
            await refreshList()
            pending[udid] = nil
            wake()
        }
    }

    /// The selected simulators this action would actually change.
    func targets(of action: SimAction) -> [Simulator] {
        selected.filter { simulator in
            guard pending[simulator.udid] == nil else { return false }
            switch action {
            case .boot: return !simulator.isRunning && simulator.isAvailable
            case .shutdown, .restart: return simulator.isRunning
            case .erase: return simulator.isAvailable
            case .delete: return true
            }
        }
    }

    /// Runs the action on every selected simulator it applies to, all at once.
    func performOnSelection(_ action: SimAction) {
        let targets = targets(of: action)
        guard !targets.isEmpty else { return }
        for simulator in targets { pending[simulator.udid] = action.progressTitle }
        Task {
            let failures = await withTaskGroup(of: String?.self) { group in
                for simulator in targets {
                    group.addTask {
                        do {
                            try await Self.run(action, on: simulator)
                            return nil
                        } catch {
                            return "“\(simulator.name)”: \(error.localizedDescription)"
                        }
                    }
                }
                var failures: [String] = []
                for await failure in group {
                    if let failure { failures.append(failure) }
                }
                return failures
            }
            if !failures.isEmpty {
                errorMessage = "\(action.title) failed for \(failures.count) of \(targets.count). "
                    + failures.prefix(3).joined(separator: " ")
            }
            await refreshList()
            for simulator in targets { pending[simulator.udid] = nil }
            if selection.isEmpty { isSelecting = false }
            wake()
        }
    }

    private nonisolated static func run(_ action: SimAction, on simulator: Simulator) async throws {
        let udid = simulator.udid
        switch action {
        case .boot:
            try await Simctl.boot(udid)
        case .shutdown:
            try await Simctl.shutdown(udid)
        case .restart:
            try? await Simctl.shutdown(udid)
            try await Simctl.boot(udid)
        case .erase:
            // simctl refuses to erase a booted device, so cycle it and put it back.
            if simulator.isRunning { try? await Simctl.shutdown(udid) }
            try await Simctl.erase(udid)
            if simulator.isRunning { try await Simctl.boot(udid) }
        case .delete:
            if simulator.isRunning { try? await Simctl.shutdown(udid) }
            try await Simctl.delete(udid)
        }
    }

    /// Creates a simulator, then returns to the list with the new one highlighted and
    /// expanded. On failure the form stays up and the error shows in the banner.
    func create(name: String, deviceType: DeviceType, runtime: Runtime) {
        guard !isSubmittingCreation, !isDemo else { return }
        isSubmittingCreation = true
        Task {
            defer { isSubmittingCreation = false }
            do {
                let udid = try await Simctl.create(name: name, deviceType: deviceType.identifier, runtime: runtime.identifier)
                await refreshList()
                let found = simulatorsByID[udid] != nil
                withAnimation(.snappy(duration: 0.2)) {
                    isCreating = false
                    if found {
                        highlightedID = udid
                        expandedID = udid
                    }
                }
                if found && !isVisible { revealOnOpen = udid }
                wake()
            } catch {
                errorMessage = "Couldn't create “\(name)”: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Highlight and selection

    /// Moves the highlight up or down the list. With `extendingSelection`, also selects
    /// the rows it passes over, entering selection mode if needed.
    func moveHighlight(by offset: Int, extendingSelection: Bool = false) {
        let rows = ordered
        guard !rows.isEmpty else { return }
        pointerAtLastKeyPress = NSEvent.mouseLocation
        let current = highlightedID.flatMap { id in rows.firstIndex { $0.udid == id } }
        let next: Int
        if let current {
            next = min(max(current + offset, 0), rows.count - 1)
        } else {
            next = offset > 0 ? 0 : rows.count - 1
        }
        if extendingSelection {
            isSelecting = true
            if let current { selection.insert(rows[current].udid) }
            selection.insert(rows[next].udid)
        }
        highlightedID = rows[next].udid
        keyboardMoveCount += 1
    }

    func pointerEntered(_ udid: String) {
        if let anchor = pointerAtLastKeyPress, anchor == NSEvent.mouseLocation { return }
        pointerAtLastKeyPress = nil
        if highlightedID != udid { highlightedID = udid }
    }

    func toggleExpanded(_ udid: String) {
        expandedID = expandedID == udid ? nil : udid
    }

    func toggleSelection(_ udid: String) {
        if selection.contains(udid) {
            selection.remove(udid)
        } else {
            selection.insert(udid)
        }
    }

    func beginSelecting(with udid: String? = nil) {
        isSelecting = true
        expandedID = nil
        if let udid { selection.insert(udid) }
    }

    func setSelected(_ isSelected: Bool, for simulators: [Simulator]) {
        let ids = simulators.map(\.udid)
        if isSelected {
            isSelecting = true
            selection.formUnion(ids)
        } else {
            selection.subtract(ids)
        }
    }

    func shutdownAll() {
        let targets = running.map(\.udid).filter { pending[$0] == nil }
        guard !targets.isEmpty else { return }
        for udid in targets { pending[udid] = SimAction.shutdown.progressTitle }
        Task {
            do {
                try await Simctl.shutdownAll()
            } catch {
                errorMessage = "Shut Down All failed: \(error.localizedDescription)"
            }
            await refreshList()
            for udid in targets { pending[udid] = nil }
            wake()
        }
    }

    /// Deletes one shut-down test clone. A booted one is in use by a test and is left alone.
    func deleteClone(_ clone: Simulator) {
        deleteClones([clone])
    }

    /// Deletes these test clones, the ones a confirmation listed. Any a test has started
    /// using since are left alone.
    func deleteClones(_ candidates: [Simulator]) {
        let candidates = candidates.filter { pending[$0.udid] == nil && !$0.isCloneInUse(among: clones) }
        guard !candidates.isEmpty, !isDemo else { return }
        for clone in candidates { pending[clone.udid] = SimAction.delete.progressTitle }
        Task {
            // A test run may boot a clone at any time, and simctl would shut it down and
            // delete it from under the test. So delete a few at a time (hundreds at once
            // would swamp CoreSimulator) and re-read the set just before each batch.
            var failures: [String] = []
            var attempted = 0
            var listFailed = false
            var batchesChecked = 0
            for batch in stride(from: 0, to: candidates.count, by: 4).map({ candidates[$0..<min($0 + 4, candidates.count)] }) {
                guard let current = await Self.listClones() else {
                    listFailed = true
                    break
                }
                batchesChecked += 1
                let free = Set(current.filter { !$0.isCloneInUse(among: current) }.map(\.udid))
                let targets = batch.filter { free.contains($0.udid) }
                attempted += targets.count
                failures += await withTaskGroup(of: String?.self) { group in
                    for clone in targets {
                        group.addTask {
                            do {
                                try await Simctl.delete(clone.udid, in: .testClones)
                                return nil
                            } catch {
                                return "“\(clone.name)”: \(error.localizedDescription)"
                            }
                        }
                    }
                    var failures: [String] = []
                    for await failure in group {
                        if let failure { failures.append(failure) }
                    }
                    return failures
                }
            }
            let checked = min(batchesChecked * 4, candidates.count)
            let kept = checked - attempted
            var messages: [String] = []
            if listFailed {
                messages.append("Couldn't list test clones, so \(candidates.count - checked) weren't deleted.")
            }
            if kept > 0 {
                messages.append("Kept \(kept) \(kept == 1 ? "clone" : "clones") a test started using.")
            }
            if !failures.isEmpty {
                messages.append("Delete failed for \(failures.count) of \(attempted) clones. "
                    + failures.prefix(3).joined(separator: " "))
            }
            if !messages.isEmpty { errorMessage = messages.joined(separator: " ") }
            await refreshList()
            for clone in candidates { pending[clone.udid] = nil }
            wake()
        }
    }

    func deleteUnavailable() {
        Task {
            do {
                try await Simctl.deleteUnavailable()
            } catch {
                errorMessage = "Couldn't delete unavailable simulators: \(error.localizedDescription)"
            }
            await refreshList()
        }
    }

    /// Shows the device's screen in Device Hub (or Simulator, before Xcode 27), booting it
    /// first if needed.
    func open(_ simulator: Simulator) {
        let udid = simulator.udid
        guard pending[udid] == nil else { return }
        guard let viewer = Self.findViewer() else {
            errorMessage = "Couldn't find Device Hub or Simulator. Open Xcode once so it can finish installing."
            return
        }
        self.viewer = viewer
        let needsBoot = !simulator.isRunning
        if needsBoot { pending[udid] = SimAction.boot.progressTitle }
        Task {
            do {
                if needsBoot { try await Simctl.boot(udid) }
                try await viewer.show(udid)
            } catch {
                errorMessage = "Couldn't open “\(simulator.name)” in \(viewer.name): \(error.localizedDescription)"
            }
            if needsBoot {
                await refreshList()
                pending[udid] = nil
                wake()
            }
        }
    }

    private static func findViewer() -> SimulatorViewer? {
        let workspace = NSWorkspace.shared
        if let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.dt.Devices") {
            return SimulatorViewer(kind: .deviceHub, applicationURL: url)
        }
        if let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.iphonesimulator") {
            return SimulatorViewer(kind: .simulator, applicationURL: url)
        }
        return nil
    }

    func revealInFinder(_ simulator: Simulator) {
        let url = URL(fileURLWithPath: simulator.devicePath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

enum ListSection: String {
    case running, stopped, clones

    var title: String {
        switch self {
        case .running: "Running"
        case .stopped: "Shut Down"
        case .clones: "Test Clones"
        }
    }
}

/// One line of the list. Headers and rows share a single flat sequence so a simulator that
/// boots or shuts down moves within it, instead of leaving one container for another.
enum ListItem: Identifiable, Hashable {
    case header(ListSection)
    case simulator(String)
    case clone(String)

    var id: String {
        switch self {
        case .header(let section): "section:\(section.rawValue)"
        case .simulator(let udid), .clone(let udid): udid
        }
    }
}

struct SimulatorViewer: Sendable {
    enum Kind: Sendable { case deviceHub, simulator }

    var kind: Kind
    var applicationURL: URL

    var name: String { kind == .deviceHub ? "Device Hub" : "Simulator" }

    @MainActor
    func show(_ udid: String) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        switch kind {
        case .deviceHub:
            // Device Hub opens a window for the device when asked through its URL scheme.
            guard let url = URL(string: "devices://device/open?id=\(udid)") else { return }
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: applicationURL, configuration: configuration)
        case .simulator:
            configuration.arguments = ["-CurrentDeviceUDID", udid]
            _ = try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration)
        }
    }
}

private actor Sampler {
    private var sampler = ProcessSampler()

    func sample() -> [String: ResourceUsage] {
        sampler.sample()
    }
}
