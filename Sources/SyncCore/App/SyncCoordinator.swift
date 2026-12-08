import Foundation
import AppKit
import Observation

@MainActor
@Observable
public final class SyncCoordinator {
    public enum Phase: Equatable, Sendable {
        case needsSetup
        case idle
        case syncing
        case paused
        case error(String)
    }

    public enum ThingsAccount: Equatable, Sendable {
        case signedOut
        case signedIn(email: String)
    }

    public private(set) var phase: Phase = .needsSetup
    public private(set) var thingsAccount: ThingsAccount = .signedOut
    public private(set) var remindersAccess: RemindersAccess = .notDetermined
    public private(set) var remindersDetail: String = "Not checked yet"
    public private(set) var lastSync: Date?
    public private(set) var log: [SyncLogEntry] = []
    public private(set) var reminderLists: [ReminderList] = []
    public private(set) var thingsProjects: [ThingsTask] = []
    public private(set) var thingsHeadings: [ThingsTask] = []
    public private(set) var thingsAreas: [ThingsArea] = []
    public private(set) var thingsTags: [ThingsTag] = []
    public private(set) var linkedCounts: [String: Int] = [:]
    public private(set) var config: SyncConfig = SyncConfig()
    public private(set) var heldDeletions: [HeldDeletions] = []

    // MARK: Dependencies (internal so tests and previews can supply fakes)

    struct Dependencies {
        var stateStore: StateStore
        var credentials: any CredentialStore
        var reminders: any RemindersBackend
        var remctl: RemCTLReminders?
        var makeThings: @Sendable (_ email: String, _ password: String) -> any ThingsBackend
        var verifyThings: @Sendable (_ email: String, _ password: String) async throws -> String
        var runsObservers = true

        static func live() -> Dependencies {
            let remctl = RemCTLReminders()
            return Dependencies(
                stateStore: StateStore(), credentials: Keychain(), reminders: remctl, remctl: remctl,
                makeThings: { ThingsCloudClient(email: $0, password: $1, timeZone: .current) },
                verifyThings: { try await ThingsCloudClient.verify(email: $0, password: $1) })
        }
    }

    private struct PendingWork {
        var full = false
        var force = false
        var forceLists: Set<String> = []
        var pollThings = false
        var remindersChanged = false
        var thingsIds: Set<String> = []
        var isEmpty: Bool { !full && !pollThings && !remindersChanged && thingsIds.isEmpty }
        mutating func merge(_ o: PendingWork) {
            full = full || o.full; force = force || o.force; pollThings = pollThings || o.pollThings
            forceLists.formUnion(o.forceLists)
            remindersChanged = remindersChanged || o.remindersChanged; thingsIds.formUnion(o.thingsIds)
        }
    }

    @ObservationIgnored private let deps: Dependencies
    @ObservationIgnored private var thingsBackend: (any ThingsBackend)?
    @ObservationIgnored private var links = LinkStore()
    @ObservationIgnored private var pending = PendingWork()
    @ObservationIgnored private var running = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var observerTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var userPaused = false
    @ObservationIgnored private var lastSnapshot = ThingsSnapshot()
    @ObservationIgnored private var lastReminders: [ReminderItem] = []
    @ObservationIgnored private var safetyHold = false

    public init() { deps = .live() }

    init(dependencies: Dependencies) { deps = dependencies }

    // MARK: Public API

    public func start() async {
        config = deps.stateStore.loadConfig()
        links = deps.stateStore.loadLinks()
        log = deps.stateStore.loadLog()
        await applyRemindersConfig()
        linkedCounts = links.countsByMapping
        if let creds = try? deps.credentials.loadAccount() {
            thingsBackend = deps.makeThings(creds.email, creds.password)
            thingsAccount = .signedIn(email: creds.email)
        }
        remindersAccess = await deps.reminders.access()
        await refreshRemindersDetail()
        refreshPhase()
        await reloadCatalog()
        startObserversIfReady()
        await request(PendingWork(full: true))
    }

    public func signIn(email: String, password: String) async throws {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await deps.verifyThings(email, password)
        if case .signedIn(let old) = thingsAccount, old != email { try? deps.credentials.delete(email: old) }
        try deps.credentials.save(email: email, password: password)
        thingsBackend = deps.makeThings(email, password)
        thingsAccount = .signedIn(email: email)
        refreshPhase()
        await reloadCatalog()
        startObserversIfReady()
        await request(PendingWork(full: true))
    }

    public func signOut() {
        if case .signedIn(let email) = thingsAccount { try? deps.credentials.delete(email: email) }
        thingsBackend = nil
        thingsAccount = .signedOut
        thingsProjects = []; thingsHeadings = []; thingsAreas = []; thingsTags = []
        stopObservers()
        refreshPhase()
    }

    public func requestRemindersAccess() async {
        await applyRemindersConfig()
        if let granted = try? await deps.reminders.requestAccess() { remindersAccess = granted }
        else { remindersAccess = await deps.reminders.access() }
        await refreshRemindersDetail()
        refreshPhase()
        await reloadCatalog()
        startObserversIfReady()
        await request(PendingWork(full: true))
    }

    public func updateConfig(_ config: SyncConfig) async {
        let pathChanged = config.remctlPath != self.config.remctlPath
        self.config = config
        await applyRemindersConfig()
        let ids = Set(config.mappings.map(\.id))
        links.links.removeAll { !ids.contains($0.mappingId) }
        links.linkedMappings = links.linkedMappings.filter { ids.contains($0.key) }
        linkedCounts = links.countsByMapping
        persist()
        if pathChanged {
            await requestRemindersAccess()
            return
        }
        if !observerTasks.isEmpty { stopObservers(); startObserversIfReady() }
        await request(PendingWork(full: true))
    }

    public func syncNow() async {
        await request(PendingWork(full: true, force: safetyHold))
    }

    public func applyHeldDeletions(listId: String) async {
        await request(PendingWork(full: true, forceLists: [listId]))
    }

    public func heldDeletions(forList listId: String) -> HeldDeletions? { heldDeletions.first { $0.mappingId == listId } }

    public func pause() {
        userPaused = true
        stopObservers()
        phase = .paused
    }

    public func resume() {
        userPaused = false
        refreshPhase()
        startObserversIfReady()
        Task { await request(PendingWork(full: true)) }
    }

    public func reloadCatalog() async {
        if remindersAccess == .granted, let lists = try? await deps.reminders.lists() { reminderLists = lists }
        if let things = thingsBackend, let result = try? await things.refresh() { applyCatalog(result.snapshot) }
    }

    // MARK: Teardown (docs/SPEC.md, "Ownership ledger")

    public func teardownPreview(listId: String) -> TeardownPreview {
        Teardown.preview(listId: listId, config: config, store: links, snapshot: lastSnapshot, reminders: lastReminders,
                         groceryLists: Set(reminderLists.filter(\.isGroceries).map(\.id)))
    }

    public func stopSyncing(listId: String, removeCopies: Bool, removeMapping: Bool) async {
        guard let things = thingsBackend, remindersAccess == .granted else { return }
        await exclusive {
            await deps.remctl?.setSectionLists(config.sectionListIds + [listId])
            do {
                let engine = SyncEngine(things: things, reminders: deps.reminders)
                let report = try await engine.teardown(config: config, links: links, listId: listId,
                                                       removeCopies: removeCopies, removeMapping: removeMapping)
                applyTeardown(report, listId: listId, removeMapping: removeMapping)
            } catch {
                append([SyncLogEntry(level: .error, message: "Could not stop syncing: \(error.localizedDescription)")])
                persist()
            }
            await applyRemindersConfig()
        }
        await request(PendingWork(full: true))
    }

    public func completedCopiesPreview() -> CompletedCopiesPreview {
        let c = Teardown.copies(of: Teardown.completedCopyLinks(links, config: config), snapshot: lastSnapshot, reminders: lastReminders,
                                onlyCompleted: true)
        return CompletedCopiesPreview(thingsTodosToTrash: c.things.count, remindersToDelete: c.reminders.count)
    }

    public func removeCompletedCopies() async {
        guard let things = thingsBackend, remindersAccess == .granted else { return }
        await exclusive {
            do {
                let engine = SyncEngine(things: things, reminders: deps.reminders)
                let report = try await engine.removeCompletedCopies(config: config, links: links)
                append(report.log)
                links = Self.pruneLinks(report.links, to: config)
                lastSnapshot = report.snapshot; lastReminders = report.reminders
                applyCatalog(report.snapshot)
                linkedCounts = links.countsByMapping
                persist()
            } catch {
                append([SyncLogEntry(level: .error, message: "Could not remove completed copies: \(error.localizedDescription)")])
                persist()
            }
        }
        await request(PendingWork(full: true))
    }

    private func applyTeardown(_ report: TeardownReport, listId: String, removeMapping: Bool) {
        if let i = config.mappings.firstIndex(where: { $0.id == listId }) {
            if removeMapping && report.completed { config.mappings.remove(at: i) }
            else {
                config.mappings[i].enabled = false
                if let done = report.config.mappings.first(where: { $0.id == listId }), done.targetId == nil { config.mappings[i].targetId = nil }
            }
        }
        links = Self.pruneLinks(report.links, to: config)
        append(report.log)
        lastSnapshot = report.snapshot; lastReminders = report.reminders
        applyCatalog(report.snapshot)
        linkedCounts = links.countsByMapping
        persist()
    }

    // MARK: State

    private func applyRemindersConfig() async {
        guard let remctl = deps.remctl else { return }
        await remctl.apply(config)
    }

    private func refreshRemindersDetail() async {
        if let remctl = deps.remctl { remindersDetail = await remctl.statusDetail() }
        else { remindersDetail = remindersAccess == .granted ? "Ready" : "Reminders unavailable" }
    }

    private var canSync: Bool { thingsBackend != nil && remindersAccess == .granted && !userPaused }

    private func refreshPhase() {
        if userPaused { phase = .paused; return }
        guard thingsBackend != nil, remindersAccess == .granted else { phase = .needsSetup; return }
        if phase == .needsSetup || phase == .paused { phase = .idle }
    }

    private func applyCatalog(_ snapshot: ThingsSnapshot) {
        thingsProjects = snapshot.projects.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        thingsHeadings = snapshot.headings.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        thingsAreas = snapshot.areas.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        thingsTags = snapshot.tags.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func persist() {
        try? deps.stateStore.saveConfig(config)
        try? deps.stateStore.saveLinks(links)
        try? deps.stateStore.saveLog(log)
    }

    private func append(_ entries: [SyncLogEntry]) {
        log = Array((entries.reversed() + log).prefix(StateStore.logLimit))
    }

    // MARK: Observers and timers

    private func startObserversIfReady() {
        guard deps.runsObservers, canSync, observerTasks.isEmpty else { return }
        let reminders = deps.reminders

        observerTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                let seconds = max(5, self?.config.pollSeconds ?? 15)
                try? await Task.sleep(for: .seconds(seconds))
                if Task.isCancelled { return }
                await self?.request(PendingWork(pollThings: true))
            }
        })
        let stream = reminders.changes()
        observerTasks.append(Task { [weak self] in
            for await _ in stream {
                if Task.isCancelled { return }
                await self?.request(PendingWork(remindersChanged: true))
            }
        })
        observerTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                let minutes = max(1, self?.config.reconcileMinutes ?? 10)
                try? await Task.sleep(for: .seconds(minutes * 60))
                if Task.isCancelled { return }
                await self?.request(PendingWork(full: true))
            }
        })
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    await self?.request(PendingWork(full: true))
                }
            }
        }
    }

    private func stopObservers() {
        observerTasks.forEach { $0.cancel() }
        observerTasks = []
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    // MARK: Serialized passes

    /// Never two passes at once; triggers that arrive meanwhile coalesce.
    private func request(_ work: PendingWork) async {
        guard canSync else { return }
        pending.merge(work)
        while running { await withCheckedContinuation { waiters.append($0) } }
        guard !pending.isEmpty, canSync else { return }
        running = true
        while !pending.isEmpty, canSync {
            let next = pending
            pending = PendingWork()
            await execute(next)
        }
        finishRunning()
    }

    private func exclusive(_ body: () async -> Void) async {
        while running { await withCheckedContinuation { waiters.append($0) } }
        running = true
        await body()
        finishRunning()
    }

    private func finishRunning() {
        running = false
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
    }

    private func execute(_ work: PendingWork) async {
        guard let things = thingsBackend else { return }
        do {
            var scope: SyncScope
            var ids = work.thingsIds
            var full = work.full
            if work.pollThings && !full {
                let result = try await things.refresh()
                if result.fullReload { full = true } else { ids.formUnion(result.changedTaskIds) }
            }
            if full { scope = .full }
            else if ids.isEmpty && !work.remindersChanged { return }
            else { scope = .targeted(thingsIds: ids, remindersChanged: work.remindersChanged) }

            phase = .syncing
            let engine = SyncEngine(things: things, reminders: deps.reminders)
            let startedWith = config
            let report = try await engine.sync(config: startedWith, links: links, scope: scope, forceDeletions: work.force,
                                               forceDeletionsIn: work.forceLists, backfillLog: links.ledgerBackfilled ? nil : log)
            apply(report, startedWith: startedWith, forced: work.force, forcedLists: work.forceLists, fullPass: scope == .full)
        } catch {
            let message = error.localizedDescription
            if phase != .error(message) { append([SyncLogEntry(level: .error, message: "Sync failed: \(message)")]) }
            phase = userPaused ? .paused : .error(message)
            persist()
        }
    }

    static func mergeEngineConfig(current: SyncConfig, startedWith: SyncConfig, engine: SyncConfig) -> SyncConfig {
        var merged = current
        for created in engine.mappings {
            guard let newId = created.targetId,
                  let before = startedWith.mappings.first(where: { $0.id == created.id }), before.targetId == nil,
                  let i = merged.mappings.firstIndex(where: { $0.id == created.id }),
                  merged.mappings[i].targetId == nil, merged.mappings[i].mode == before.mode,
                  merged.mappings[i].targetTitle == before.targetTitle,
                  merged.mappings[i].parentProjectId == before.parentProjectId
            else { continue }
            merged.mappings[i].targetId = newId
        }
        return merged
    }

    static func pruneLinks(_ store: LinkStore, to config: SyncConfig) -> LinkStore {
        let ids = Set(config.mappings.map(\.id))
        var pruned = store
        pruned.links.removeAll { !ids.contains($0.mappingId) }
        pruned.linkedMappings = pruned.linkedMappings.filter { ids.contains($0.key) }
        return pruned
    }

    private func apply(_ report: SyncReport, startedWith: SyncConfig, forced: Bool, forcedLists: Set<String>, fullPass: Bool) {
        let configChanged = config != startedWith
        config = Self.mergeEngineConfig(current: config, startedWith: startedWith, engine: report.config)
        links = Self.pruneLinks(report.links, to: config)
        if configChanged { persist() }
        linkedCounts = links.countsByMapping
        append(report.log)
        reminderLists = report.reminderLists
        Task { await applyRemindersConfig() }
        applyCatalog(report.snapshot)
        lastSnapshot = report.snapshot; lastReminders = report.reminders
        lastSync = Date()
        let live = Set(config.mappings.filter(\.isLive).map(\.id))
        heldDeletions = HeldDeletions.merged(heldDeletions, report: report, forcedAll: forced, forcedLists: forcedLists, fullPass: fullPass)
            .filter { live.contains($0.mappingId) }
        safetyHold = !heldDeletions.isEmpty
        persist()
        if userPaused { phase = .paused }
        else if let failure = report.firstFailure { phase = .error(failure) }
        else if safetyHold { phase = .error("Deletions held back by the safety limit. Choose Apply Deletions or Sync Now to apply them.") }
        else { phase = .idle }
    }
}
