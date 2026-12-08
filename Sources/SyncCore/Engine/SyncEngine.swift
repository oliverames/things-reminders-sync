import Foundation

public enum SyncScope: Sendable, Equatable {
    case full
    case targeted(thingsIds: Set<String>, remindersChanged: Bool)
}

public struct SyncReport: Sendable {
    public var config: SyncConfig
    public var links: LinkStore
    public var createdInThings = 0
    public var createdInReminders = 0
    public var updatedInThings = 0
    public var updatedInReminders = 0
    public var deletedInThings = 0
    public var deletedInReminders = 0
    public var linked = 0
    public var unlinked = 0
    public var failures = 0
    public var firstFailure: String?
    public var deletionsHeld = false
    public var heldDeletions: [HeldDeletions] = []
    public var log: [SyncLogEntry] = []
    public var snapshot = ThingsSnapshot()
    public var reminderLists: [ReminderList] = []
    public var reminders: [ReminderItem] = []
    public var removedContainers = 0

    public var changeCount: Int {
        createdInThings + createdInReminders + updatedInThings + updatedInReminders
            + deletedInThings + deletedInReminders + linked + unlinked
    }
}

public struct SyncEngine: Sendable {
    public static let maxDeletionsPerPass = 10
    public static let maxDeletionFraction = 0.25
    public static let fractionExemptDeletions = 3

    let things: any ThingsBackend
    let reminders: any RemindersBackend
    let timeZone: TimeZone

    public init(things: any ThingsBackend, reminders: any RemindersBackend, timeZone: TimeZone = .current) {
        self.things = things; self.reminders = reminders; self.timeZone = timeZone
    }

    public func sync(config: SyncConfig, links: LinkStore, scope: SyncScope, forceDeletions: Bool = false,
                     forceDeletionsIn: Set<String> = [], backfillLog: [SyncLogEntry]? = nil) async throws -> SyncReport {
        let pass = SyncPass(engine: self, config: config, store: links, scope: scope, force: forceDeletions,
                            forcedLists: forceDeletionsIn, backfillLog: backfillLog)
        return try await pass.run()
    }
}

// MARK: - One pass

enum PendingDelete {
    case trashThings(String)
    case deleteReminder(String)
}

struct MergePlan {
    var reminderPatch = ReminderPatch()
    var thingsPatch = ThingsTodoPatch()
    var fingerprint: Fingerprint
    var conflicts: [String] = []
    var thingsGroup: String??
    var occurrenceWrites: [(id: String, patch: ThingsTodoPatch)] = []
    var reminderAdvances = false
    var replaceThings = false
    var base: Fingerprint?
    var subtaskOps: [SubtaskOp] = []
    var checklistTouched: Set<String> = []
}

struct GroupInput {
    var things: String?
    var reminders: String?
    var remindersReadOnly: Bool
}

final class SyncPass {
    let things: any ThingsBackend
    let reminders: any RemindersBackend
    let days: DayFormatter
    var config: SyncConfig
    var store: LinkStore
    let scope: SyncScope
    let force: Bool
    let forcedLists: Set<String>
    let backfillLog: [SyncLogEntry]?
    var report: SyncReport

    var snapshot = ThingsSnapshot()
    var remindersById: [String: ReminderItem] = [:]
    var remindersByExternal: [String: ReminderItem] = [:]
    var activeById: [String: ListMapping] = [:]
    var activeOrder: [ListMapping] = []
    var thingsScope: [String: String] = [:]
    var mirrorCache: [String: (sections: Set<String>, linked: Set<String>)] = [:]
    var pendingDeletes: [String: [(linkId: UUID, action: PendingDelete, title: String)]] = [:]
    var removedLinks: Set<UUID> = []
    var failedMappings: Set<String> = []
    var groceryLists: Set<String> = []
    var tagEnv = TagEnvironment()
    var resuming: Set<String> = []
    var alwaysTagIds: [String: String] = [:]
    var deleteReasons: [UUID: String] = [:]
    var parkAfterDelete: Set<UUID> = []

    init(engine: SyncEngine, config: SyncConfig, store: LinkStore, scope: SyncScope, force: Bool, forcedLists: Set<String> = [],
         backfillLog: [SyncLogEntry]?) {
        self.forcedLists = forcedLists
        things = engine.things; reminders = engine.reminders; days = DayFormatter(timeZone: engine.timeZone)
        self.config = config; self.store = store; self.scope = scope; self.force = force; self.backfillLog = backfillLog
        report = SyncReport(config: config, links: store)
    }

    var isFull: Bool { if case .full = scope { return true } else { return false } }
    var targetedIds: Set<String> { if case .targeted(let ids, _) = scope { return ids } else { return [] } }
    var remindersChanged: Bool { if case .targeted(_, let r) = scope { return r } else { return true } }

    func log(_ level: SyncLogEntry.Level, _ message: String) {
        report.log.append(SyncLogEntry(level: level, message: message))
    }

    func fail(_ message: String) {
        report.failures += 1
        if report.firstFailure == nil { report.firstFailure = message }
        log(.error, message)
    }

    // MARK: Run

    func run() async throws -> SyncReport {
        // Both sides are read before anything is created: a pass that cannot read must create nothing, or each failure would make the target again.
        let refresh = try await things.refresh()
        snapshot = refresh.snapshot
        let lists = try await reminders.lists()
        let items = try await reminders.reminders(inLists: lists.map(\.id)).filter { $0.parentId == nil }
        await ensureTargets()
        for r in items {
            remindersById[r.id] = r
            if let e = r.externalId { remindersByExternal[e] = r }
        }
        groceryLists = Set(lists.filter(\.isGroceries).map(\.id))
        if isFull, !store.ledgerBackfilled, let backfillLog {
            let result = LedgerBackfill.infer(log: backfillLog, store: store, config: config, snapshot: snapshot, reminders: items)
            store = result.store
            if result.hasChanges { log(.info, "Worked out which items this app created: \(result.summary)") }
        }
        store.pausedMappings.formIntersection(config.mappings.map(\.id))
        store.pausedMappings.formUnion(config.pausedListIds)
        buildActiveMappings(lists: lists)
        resuming = store.pausedMappings.intersection(activeById.keys)
        await migrateRetargetedMappings()
        buildThingsScope()
        buildTagEnvironment()
        await createMissingTags()

        reattachParkedLinks()
        let linksAtStart = store.links
        for link in linksAtStart { await processLink(link) }
        // Taken after the links ran: a link can move to another Things item meanwhile (a to-do that became repeating
        // hands its link to the new template), and that item must not get a second partner.
        let linkedThings = Set(linksAtStart.map(\.thingsId)).union(store.links.map(\.thingsId))
        let linkedReminders = Set(linksAtStart.map(\.reminderId)).union(store.links.map(\.reminderId))
        await processUnlinked(linkedThings: linkedThings, linkedReminders: linkedReminders)
        await runDeletions(linksAtStart: linksAtStart)

        store.links.removeAll { removedLinks.contains($0.id) }
        await recordCreatedSections()
        if isFull {
            if report.failures == 0 { store.pausedMappings.subtract(resuming) }
            if backfillLog != nil { store.ledgerBackfilled = true }
            await cleanUpEmptyHeadingsAndSections(lists: lists)

            store.detachedThingsIds = store.detachedThingsIds.filter { snapshot.tasks[$0].map { !$0.trashed } ?? false }
            store.detachedReminderIds = store.detachedReminderIds.filter { remindersById[$0] != nil }
        }
        report.links = store
        report.config = config
        report.snapshot = snapshot
        report.reminderLists = lists
        report.reminders = items
        return report
    }

    // MARK: Targets and mappings

    func ensureTargets() async {
        for i in config.mappings.indices where config.mappings[i].isLive && config.mappings[i].targetId == nil {
            let m = config.mappings[i]
            do {
                let id: String
                switch m.mode {
                case .project:
                    if let area = m.projectAreaId, snapshot.areas[area] == nil {
                        log(.warning, "Cannot create the Things project \"\(m.targetTitle)\" for list \"\(m.listTitle)\": its area no longer exists; choose a target in Settings")
                        continue
                    }
                    id = try await things.createProject(title: m.targetTitle, areaId: m.projectAreaId)
                    snapshot.tasks[id] = ThingsTask(id: id, kind: .project, title: m.targetTitle, areaId: m.projectAreaId)
                case .area:
                    id = try await things.createArea(title: m.targetTitle)
                    snapshot.areas[id] = ThingsArea(id: id, title: m.targetTitle)
                case .tag:
                    id = try await things.createTag(title: m.targetTitle, parentId: nil)
                    snapshot.tags[id] = ThingsTag(id: id, title: m.targetTitle)
                case .heading:
                    guard let project = m.parentProjectId else {
                        log(.warning, "Cannot create the Things heading \"\(m.targetTitle)\" for list \"\(m.listTitle)\": no project is chosen; skipped")
                        continue
                    }
                    guard targetExists(.project, project) else {
                        log(.warning, "Cannot create the Things heading \"\(m.targetTitle)\" for list \"\(m.listTitle)\": its project no longer exists; choose a target in Settings")
                        continue
                    }
                    id = try await things.createHeading(title: m.targetTitle, projectId: project)
                    snapshot.tasks[id] = ThingsTask(id: id, kind: .heading, title: m.targetTitle, projectId: project)
                }
                config.mappings[i].targetId = id
                store.ownedThings.append(OwnedThingsContainer(id: id, kind: .init(m.mode), mappingId: m.id, title: m.targetTitle))
                log(.change, "Created Things \(m.mode.rawValue) \"\(m.targetTitle)\" for list \"\(m.listTitle)\"")
            } catch {
                fail("Could not create Things \(m.mode.rawValue) \"\(m.targetTitle)\": \(error.localizedDescription)")
            }
        }
    }

    func buildActiveMappings(lists: [ReminderList]) {
        let listsById = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0) })
        for m in config.mappings where m.enabled {
            if m.paused {
                if isFull { log(.info, "\"\(m.listTitle)\" is paused: its items and links are left as they are") }
                continue
            }
            if m.awaitingTarget {
                log(.info, "\"\(m.listTitle)\" is paused until you choose a Things \(m.mode.rawValue) in Settings")
                continue
            }
            guard let list = listsById[m.id] else {
                log(.warning, "Reminders list \"\(m.listTitle)\" is not available; skipped")
                continue
            }
            guard list.allowsModifications else {
                log(.warning, "Reminders list \"\(list.title)\" is read-only; skipped")
                continue
            }
            guard let target = m.targetId, targetExists(m.mode, target) else {
                if m.targetId != nil { log(.warning, "Things \(m.mode.rawValue) for \"\(m.listTitle)\" no longer exists; skipped") }
                continue
            }
            activeById[m.id] = m
            activeOrder.append(m)
        }
    }

    func targetExists(_ mode: MappingMode, _ id: String) -> Bool {
        switch mode {
        case .project: if let t = snapshot.tasks[id] { return t.kind == .project && !t.trashed } else { return false }
        case .area: return snapshot.areas[id] != nil
        case .tag: return snapshot.tags[id] != nil
        case .heading: if let t = snapshot.tasks[id] { return t.kind == .heading && !t.trashed } else { return false }
        }
    }

    func signature(_ m: ListMapping) -> String { "\(m.mode.rawValue):\(m.targetId ?? "")" }

    func targetName(_ mode: MappingMode, _ id: String?) -> String {
        guard let id else { return "?" }
        switch mode {
        case .project, .heading: return snapshot.tasks[id]?.title ?? "?"
        case .area: return snapshot.areas[id]?.title ?? "?"
        case .tag: return snapshot.tags[id]?.title ?? "?"
        }
    }

    func migrateRetargetedMappings() async {
        for m in activeOrder {
            guard let target = m.targetId, let old = store.linkedMappings[m.id], old != signature(m),
                  let colon = old.firstIndex(of: ":"), let oldMode = MappingMode(rawValue: String(old[..<colon]))
            else { continue }
            let oldTargetId = String(old[old.index(after: colon)...])
            var oldMapping = m
            oldMapping.mode = oldMode
            oldMapping.targetId = oldTargetId.isEmpty ? nil : oldTargetId
            if m.direction == .thingsToReminders {
                let left = store.links.filter { link in
                    link.mappingId == m.id && (snapshot.tasks[link.thingsId].map { !$0.trashed && matches($0, oldMapping) && !matches($0, m) } ?? false)
                }.count
                if left > 0 {
                    log(.info, "\"\(m.listTitle)\" syncs one way from Things, so its \(left) linked to-do\(left == 1 ? " was" : "s were") not moved to the new Things \(m.mode.rawValue); to-dos left in the old \(oldMode.rawValue) are no longer synced")
                }
                continue
            }
            var moved = 0
            var failed = false
            for link in store.links where link.mappingId == m.id {
                guard var task = snapshot.tasks[link.thingsId], task.kind == .todo, !task.trashed,
                      oldMapping.targetId != nil, matches(task, oldMapping), !matches(task, m) else { continue }
                var patch = ThingsTodoPatch()
                var newHeading: String?
                do {
                    switch m.mode {
                    case .project:
                        if sectionsActive(m), let group = thingsGroup(task, oldMapping) {
                            newHeading = try await heading(titled: group, in: target, mappingId: m.id)
                            patch.placement = .heading(newHeading!)
                        } else {
                            patch.placement = .project(target)
                        }
                    case .area:
                        if m.sectionsAreProjects, let group = thingsGroup(task, oldMapping) {
                            patch.placement = try await placement(forGroup: group, in: m)
                        } else {
                            patch.placement = .area(target)
                        }
                    case .tag: patch.addTagIds = [target]
                    case .heading: patch.placement = .heading(target)
                    }
                    if oldMode == .tag, let oldTag = oldMapping.targetId, oldTag != target, task.tagIds.contains(oldTag) {
                        patch.removeTagIds = [oldTag]
                    }
                    try await things.updateTodo(id: task.id, patch: patch)
                    switch m.mode {
                    case .project: task.projectId = target; task.areaId = nil; task.headingId = newHeading
                    case .heading: task.headingId = target; task.projectId = nil; task.areaId = nil
                    case .area:
                        task.headingId = nil
                        if case .project(let section)? = patch.placement { task.projectId = section; task.areaId = nil }
                        else { task.areaId = target; task.projectId = nil }
                    case .tag: if !task.tagIds.contains(target) { task.tagIds.append(target) }
                    }
                    if let removed = patch.removeTagIds { task.tagIds.removeAll { removed.contains($0) } }
                    snapshot.tasks[task.id] = task
                    moved += 1
                } catch {
                    fail("Could not move \"\(task.title)\" to the new Things \(m.mode.rawValue): \(error.localizedDescription)")
                    failed = true
                }
            }
            if moved > 0 {
                log(.change, "Moved \(moved) linked to-do\(moved == 1 ? "" : "s") for \"\(m.listTitle)\" from Things \(oldMode.rawValue) \"\(targetName(oldMode, oldMapping.targetId))\" to \(m.mode.rawValue) \"\(targetName(m.mode, target))\"; the old \(oldMode.rawValue) was kept unless this app created it and it is now empty")
            }
            if !failed, let oldId = oldMapping.targetId {
                await removeOwnedIfEmpty(.init(oldMode), id: oldId,
                                         why: "list \"\(m.listTitle)\" moved to \(m.mode.rawValue) \"\(targetName(m.mode, target))\"")
            }
            if failed {
                activeById[m.id] = nil
                activeOrder.removeAll { $0.id == m.id }
            }
        }
    }

    func buildThingsScope() {
        let ordered = activeOrder.filter { $0.mode == .heading } + activeOrder.filter { $0.mode != .heading }
        for task in snapshot.tasks.values.sorted(by: { $0.id < $1.id }) {
            guard task.kind == .todo, !task.trashed, !task.isOccurrence else { continue }
            for m in ordered where matches(task, m) {
                thingsScope[task.id] = m.id
                break
            }
        }
        for task in snapshot.tasks.values.sorted(by: { $0.id < $1.id }) {
            guard task.kind == .todo, !task.trashed, let tid = task.templateId, let template = snapshot.tasks[tid],
                  template.isTemplate, !template.trashed, thingsScope[tid] != nil, !templateSyncs(template) else { continue }
            for m in ordered where matches(task, m) {
                thingsScope[task.id] = m.id
                break
            }
        }
    }

    func matches(_ task: ThingsTask, _ m: ListMapping) -> Bool {
        guard taskMatches(task, m, in: snapshot) else { return false }
        guard m.sectionsAreProjects, task.projectId != nil || task.headingId != nil else { return true }
        guard let project = areaProject(of: task, m) else { return false }
        let state = mirrorState(m)
        if state.linked.contains(task.id) { return true }
        if store.ownedThings.contains(where: { $0.id == project.id && $0.kind == .project && $0.mappingId == m.id }) { return true }
        return Fingerprint.groupKey(project.title).map(state.sections.contains) ?? false
    }

    func mirrorState(_ m: ListMapping) -> (sections: Set<String>, linked: Set<String>) {
        if let cached = mirrorCache[m.id] { return cached }
        var sections = Set(remindersById.values.filter { $0.listId == m.id }.compactMap { Fingerprint.groupKey($0.section) })
        sections.formUnion(store.ownedSections.filter { $0.listId == m.id }.compactMap { Fingerprint.groupKey($0.name) })
        let state = (sections, Set(store.links.filter { $0.mappingId == m.id }.map(\.thingsId)))
        mirrorCache[m.id] = state
        return state
    }

    func areaProject(of task: ThingsTask, _ m: ListMapping) -> ThingsTask? {
        guard m.sectionsAreProjects, let target = m.targetId,
              let pid = task.projectId ?? task.headingId.flatMap({ snapshot.tasks[$0]?.projectId }),
              let project = snapshot.tasks[pid], project.kind == .project, !project.trashed, project.areaId == target,
              !config.targetIds().contains(pid) else { return nil }
        return project
    }

    func project(titled title: String, inArea area: String, mapping m: ListMapping) async throws -> String {
        guard let clean = Fingerprint.cleanGroup(title) else { throw ThingsCloudError.invalidChange(["empty project title"]) }
        let key = clean.lowercased()
        let taken = config.targetIds()
        let hits = snapshot.tasks.values
            .filter { $0.kind == .project && !$0.trashed && $0.status == .open && $0.areaId == area && !taken.contains($0.id)
                && Fingerprint.groupKey($0.title) == key }
            .sorted { ($0.creationDate ?? .distantPast, $0.id) < ($1.creationDate ?? .distantPast, $1.id) }
        if let existing = hits.first { return existing.id }
        let id = try await things.createProject(title: clean, areaId: area)
        snapshot.tasks[id] = ThingsTask(id: id, kind: .project, title: clean, areaId: area)
        store.ownedThings.append(OwnedThingsContainer(id: id, kind: .project, mappingId: m.id, title: clean))
        log(.change, "Created Things project \"\(clean)\" in \"\(snapshot.areas[area]?.title ?? "area")\" for the section of that name")
        return id
    }

    // MARK: Groups (Reminders sections <-> Things headings, or projects of an area)

    func sectionsActive(_ m: ListMapping) -> Bool { m.mirrorsSections }

    func thingsGroup(_ task: ThingsTask, _ m: ListMapping) -> String? {
        if m.sectionsAreProjects { return Fingerprint.cleanGroup(areaProject(of: task, m)?.title) }
        guard sectionsActive(m), let target = m.targetId, let h = task.headingId, let heading = snapshot.tasks[h],
              heading.kind == .heading, !heading.trashed, heading.projectId == target else { return nil }
        return Fingerprint.cleanGroup(heading.title)
    }

    func heading(titled title: String, in project: String, mappingId: String) async throws -> String {
        guard let clean = Fingerprint.cleanGroup(title) else { throw ThingsCloudError.invalidChange(["empty heading title"]) }
        let key = clean.lowercased()
        let hits = snapshot.tasks.values
            .filter { $0.kind == .heading && !$0.trashed && $0.projectId == project && Fingerprint.groupKey($0.title) == key }
            .sorted { ($0.creationDate ?? .distantPast, $0.id) < ($1.creationDate ?? .distantPast, $1.id) }
        if let existing = hits.first { return existing.id }
        let id = try await things.createHeading(title: clean, projectId: project)
        snapshot.tasks[id] = ThingsTask(id: id, kind: .heading, title: clean, projectId: project)
        store.ownedThings.append(OwnedThingsContainer(id: id, kind: .heading, mappingId: mappingId, title: clean))
        log(.change, "Created Things heading \"\(clean)\" in \"\(snapshot.tasks[project]?.title ?? "project")\"")
        return id
    }

    func placement(forGroup group: String?, in m: ListMapping) async throws -> ThingsPlacement {
        guard let target = m.targetId else { throw ThingsCloudError.notFound("target of \(m.listTitle)") }
        if m.sectionsAreProjects {
            guard let group else { return .area(target) }
            return .project(try await project(titled: group, inArea: target, mapping: m))
        }
        guard let group else { return .project(target) }
        return .heading(try await heading(titled: group, in: target, mappingId: m.id))
    }

    func reconcileSection(_ fp: inout Fingerprint, wanted: String?, actual: String?, title: String) {
        let got = Fingerprint.cleanGroup(actual)
        if Fingerprint.groupKey(got) == Fingerprint.groupKey(wanted) { fp.stuckSection = nil; return }
        if wanted == nil {
            fp.stuckSection = got
            log(.info, "\"\(title)\" stays in its Reminders section \"\(got ?? "")\": RemCTL cannot remove a reminder from a section")
        } else {
            fp.group = got
            fp.stuckSection = nil
            log(.warning, "Could not put \"\(title)\" in the Reminders section \"\(wanted ?? "")\"; it will be retried")
        }
    }

    // MARK: Existing links

    func included(_ link: LinkRecord) -> Bool {
        isFull || remindersChanged || targetedIds.contains(link.thingsId)
            || (link.repeatMode == .template && targetedIds.contains { snapshot.tasks[$0]?.templateId == link.thingsId })
    }

    func findReminder(_ link: LinkRecord) -> ReminderItem? {
        if let r = remindersById[link.reminderId] { return r }
        if let e = link.reminderExternalId { return remindersByExternal[e] }
        return nil
    }

    func reattachParkedLinks() {
        var keep: [LinkRecord] = []
        let paused = config.pausedListIds
        for parked in store.parkedLinks {
            if paused.contains(parked.mappingId) { keep.append(parked); continue }
            let task = snapshot.tasks[parked.thingsId].flatMap { $0.trashed ? nil : $0 }
            let reminder = findReminder(parked)
            switch (task, reminder) {
            case let (task?, reminder?):
                let tm = thingsScope[task.id], rm = activeById[reminder.listId]?.id
                guard tm != nil, rm != nil else { keep.append(parked); continue }
                var link = parked
                link.reminderId = reminder.id
                if activeById[link.mappingId] == nil { link.mappingId = tm! }
                store.links.append(link)
                store.detachedThingsIds.remove(task.id)
                store.detachedReminderIds.remove(parked.reminderId)
                store.detachedReminderIds.remove(reminder.id)
                report.linked += 1
                log(.info, "Relinked \"\(task.title)\": both items are back in synced places")
            case (nil, nil):
                store.detachedThingsIds.remove(parked.thingsId)
                store.detachedReminderIds.remove(parked.reminderId)
            case (let task?, nil):
                if task.inSomeday, activeById[parked.mappingId]?.syncSomeday == false { keep.append(parked); continue }
                store.detachedThingsIds.remove(task.id)
            case (nil, let reminder?):
                store.detachedReminderIds.remove(reminder.id)
                store.detachedReminderIds.remove(parked.reminderId)
            }
        }
        store.parkedLinks = keep
    }

    func unlink(_ link: LinkRecord, _ reason: String, park: Bool = false) {
        if park { store.parkedLinks.append(link) }
        removedLinks.insert(link.id)
        store.detachedThingsIds.insert(link.thingsId)
        store.detachedReminderIds.insert(link.reminderId)
        report.unlinked += 1
        log(.info, "Unlinked \"\(link.fingerprint.title)\": \(reason)")
    }

    func processLink(_ link: LinkRecord) async {
        guard let mapping = activeById[link.mappingId], included(link) else { return }
        let source = mapping.direction.source
        let reminder = findReminder(link)
        let task = snapshot.tasks[link.thingsId]
        let thingsGone = task == nil || task!.trashed
        let title = link.fingerprint.title

        switch (reminder, thingsGone) {
        case (nil, true):
            removedLinks.insert(link.id)
            log(.info, "Dropped link for \"\(title)\": gone on both sides")
            return
        case (nil, false):
            if resuming.contains(mapping.id) { unlink(link, "its reminder went missing while the list was paused (nothing is deleted after a pause)") }
            else if source == .things { unlink(link, "reminder deleted (this list syncs one way from Things, so the to-do is kept)") }
            else if propagatesDeletes(mapping) { queueDelete(mapping.id, link.id, .trashThings(link.thingsId), title) }
            else { unlink(link, "reminder deleted (deletes are not propagated)") }
            return
        case (_, true):
            if source != .reminders, link.repeatMode == .template, task == nil, let r = reminder, !r.completed,
               let plain = stoppedSuccessor(for: link, mapping: mapping) {
                await continueStoppedPair(link, reminder: r, task: plain)
                return
            }
            if source != .reminders, link.repeatMode == nil, let r = reminder, !r.completed,
               let template = successorTemplate(for: link, task: nil, mapping: mapping) {
                await convertToTemplatePair(link, reminder: r, template: template)
                return
            }
            if resuming.contains(mapping.id) { unlink(link, "its Things to-do went missing while the list was paused (nothing is deleted after a pause)") }
            else if source == .reminders { unlink(link, "Things to-do deleted (this list syncs one way from Reminders, so the reminder is kept)") }
            else if propagatesDeletes(mapping), let r = reminder { queueDelete(mapping.id, link.id, .deleteReminder(r.id), title) }
            else { unlink(link, "Things to-do deleted (deletes are not propagated)") }
            return
        default: break
        }
        guard var reminder, var task else { return }
        var link = link
        var repeatAdded = false

        switch link.repeatMode {
        case .template:
            if !task.isTemplate, source == .reminders {
                link.repeatMode = .reminderRepeats
                link.fingerprint.reminderRule = link.fingerprint.rule; link.fingerprint.rule = nil
                replace(link)
                log(.info, "\"\(reminder.title)\" no longer repeats in Things; the reminder keeps its repeat (this list syncs one way from Reminders)")
            } else if !task.isTemplate {
                do {
                    reminder = try await reminders.update(id: reminder.id, patch: ReminderPatch(recurrence: .some(nil)))
                    link.repeatMode = nil; link.fingerprint.rule = nil
                    replace(link)
                    log(.change, "Removed the repeat from reminder \"\(reminder.title)\": the Things to-do no longer repeats")
                } catch { fail("Could not remove the repeat from \"\(title)\": \(error.localizedDescription)"); return }
            } else if !reminder.isRepeating, source != .things {
                guard !reminder.completed, task.nextDay != nil else { unlink(link, "the reminder no longer repeats"); return }
                do { (link, task) = try await stopTemplate(link, template: task, reminder: reminder) }
                catch { fail("Could not stop the repeat of \"\(title)\" in Things: \(error.localizedDescription)"); return }
            }
        case .reminderRepeats:
            if task.isRepeating { unlink(link, "the Things to-do became repeating"); return }
            if !reminder.isRepeating { link.repeatMode = nil; replace(link) }
        case nil:
            if source != .reminders, task.isOccurrence, !reminder.completed, let template = successorTemplate(for: link, task: task, mapping: mapping) {
                await convertToTemplatePair(link, reminder: reminder, template: template)
                return
            }
            if task.isTemplate {
                if reminder.isRepeating { link.repeatMode = .template; replace(link) }
                else if source == .reminders { unlink(link, "the Things to-do became repeating (this list syncs one way from Reminders)"); return }
                else if templateSyncs(task) { await convertToTemplatePair(link, reminder: reminder, template: task); return }
                else { unlink(link, "the Things to-do repeats in a way Reminders cannot hold"); return }
            } else if reminder.isRepeating, !task.isOccurrence {
                if source != .things {
                    link.repeatMode = .reminderRepeats
                    repeatAdded = true
                    replace(link)
                    log(.info, "\"\(reminder.title)\" now repeats in Reminders; its Things to-do stands for the current occurrence")
                }
            } else if reminder.isRepeating {
                unlink(link, "repeating item"); return
            }
        }
        let rm = activeById[reminder.listId]?.id
        let tm = thingsScope[task.id]
        guard let rm, let tm else { unlink(link, "moved out of scope", park: true); return }
        if link.repeatMode == nil, source != .reminders, !reminder.completed, propagatesDeletes(mapping), !resuming.contains(mapping.id) {
            if mapping.canceledBecomes == .deleted, task.status == .canceled, !link.fingerprint.completed {
                deleteReasons[link.id] = "its Things to-do was canceled"
                queueDelete(mapping.id, link.id, .deleteReminder(reminder.id), title)
                return
            }
            if !mapping.syncSomeday, task.inSomeday, link.fingerprint.thingsSomeday == false {
                deleteReasons[link.id] = "its Things to-do moved to Someday"
                parkAfterDelete.insert(link.id)
                queueDelete(mapping.id, link.id, .deleteReminder(reminder.id), title)
                return
            }
        }
        if link.repeatMode == .reminderRepeats, link.awaitingReplacement, source != .things, let m = activeById[rm] {
            await finishReplacement(link, reminder: reminder, task: task, mapping: m)
            return
        }

        var destination: ListMapping?
        var movedThings = false
        var movedReminder = false
        var home = tm
        if tm != rm {
            let thingsMoved = tm != link.mappingId
            let reminderMoved = rm != link.mappingId
            let follow: Side?
            if let source {
                follow = (source == .reminders ? reminderMoved : thingsMoved) ? source : nil
                if follow == nil { home = source == .reminders ? rm : tm }
            }
            else if thingsMoved && !reminderMoved { follow = .things }
            else if reminderMoved && !thingsMoved { follow = .reminders }
            else {
                var moved = task.modified(.placement)
                if activeById[tm]?.mode == .tag || activeById[link.mappingId]?.mode == .tag, let tagged = task.modified(.tags) {
                    moved = max(moved ?? tagged, tagged)
                }
                follow = laterSide(reminder.modified(.placement), moved)
            }
            if follow == .things { destination = activeById[tm]; movedReminder = true }
            else if follow == .reminders { destination = activeById[rm]; movedThings = true }
        }

        var groupInput: GroupInput?
        if destination == nil, let m = activeById[home], sectionsActive(m) {
            groupInput = GroupInput(things: thingsGroup(task, m), reminders: reminder.section,
                                    remindersReadOnly: groceryLists.contains(reminder.listId))
        }
        var plan: MergePlan
        switch link.repeatMode {
        case .template:
            let (rEff, tEff) = neutralized(reminder: reminder, task: task, base: link.fingerprint)
            plan = merge(base: link.fingerprint, reminder: rEff, task: tEff, group: groupInput, mapping: mapping)
            plan.fingerprint.rule = link.fingerprint.rule
            templateExtras(link: link, reminder: reminder, task: task, plan: &plan, source: source)
        case .reminderRepeats where source != .things:
            plan = reminderRepeatsPlan(link: link, reminder: reminder, task: task, group: groupInput, mapping: mapping,
                                       ruleEdited: repeatAdded)
        case .reminderRepeats, nil:
            plan = merge(base: link.fingerprint, reminder: reminder, task: task, group: groupInput, mapping: mapping,
                         plain: link.repeatMode == nil)
        }
        if let destination {
            if movedReminder { plan.reminderPatch.listId = destination.id }
            if movedThings { applyPlacement(&plan.thingsPatch, task: task, old: activeById[tm], new: destination) }
            followAcrossMove(&plan, destination: destination, thingsMoves: movedThings, reminder: reminder, task: task)
            if let tag = alwaysTagIds[destination.id], !task.tagIds.contains(tag) {
                plan.thingsPatch.addTagIds = (plan.thingsPatch.addTagIds ?? []) + [tag]
            }
        }
        enforceDirection(&plan, source: source)
        let newMapping = destination?.id ?? home
        do {
            var updated = link
            var advancedReminder: ReminderItem?
            if case .some(let group) = plan.thingsGroup, let m = destination ?? activeById[home] {
                plan.thingsPatch.placement = try await placement(forGroup: group, in: m)
            }
            var actualReminder: ReminderItem?
            if !plan.reminderPatch.isEmpty {
                let r = try await reminders.update(id: reminder.id, patch: plan.reminderPatch)
                actualReminder = r
                if plan.reminderAdvances || plan.replaceThings { advancedReminder = r }
                updated.reminderId = r.id; updated.reminderExternalId = r.externalId ?? updated.reminderExternalId
                var rest = plan.reminderPatch
                rest.section = nil
                if let wanted = plan.reminderPatch.section {
                    reconcileSection(&plan.fingerprint, wanted: wanted, actual: r.section, title: r.title)
                }
                if !rest.isEmpty {
                    report.updatedInReminders += 1
                    log(.change, "Updated reminder \"\(r.title)\"" + (destination != nil && movedReminder ? " (moved to \"\(destination!.listTitle)\")" : ""))
                } else if case .some(.some(let name)) = plan.reminderPatch.section {
                    report.updatedInReminders += 1
                    log(.change, "Moved reminder \"\(r.title)\" to the section \"\(name)\"")
                }
            }
            if plan.replaceThings {
                var checkpoint = updated
                checkpoint.fingerprint.due = (advancedReminder ?? reminder).due
                checkpoint.awaitingReplacement = true
                replace(checkpoint)
            }
            let afterwards = try await runSubtaskWrites(plan, reminder: updated.reminderId, listId: actualReminder?.listId ?? reminder.listId)
            if plan.reminderPatch.isEmpty && !plan.subtaskOps.isEmpty { report.updatedInReminders += 1 }
            settle(&plan, actual: actualReminder, afterwards: afterwards, title: reminder.title)
            if !plan.thingsPatch.isEmpty {
                try await things.updateTodo(id: task.id, patch: plan.thingsPatch)
                report.updatedInThings += 1
                log(.change, "Updated Things to-do \"\(task.title)\"" + (destination != nil && movedThings ? " (moved to \"\(destination!.listTitle)\")" : ""))
            }
            for write in plan.occurrenceWrites {
                try await things.updateTodo(id: write.id, patch: write.patch)
                report.updatedInThings += 1
                log(.change, "Updated Things occurrence of \"\(task.title)\"" + (write.patch.completed == true ? " (completed)" : ""))
            }
            if let advanced = advancedReminder {
                plan.fingerprint.due = advanced.due
                if advanced.completed { plan.fingerprint.completed = true }
            }
            if plan.replaceThings, let fresh = try await replacePlainTodo(link: link, task: task, plan: plan, mapping: destination ?? activeById[home],
                                                                          reminder: advancedReminder ?? reminder) {
                updated.thingsId = fresh.id
                updated.repeatMode = fresh.mode
                plan.fingerprint = fresh.fingerprint
            }
            for field in plan.conflicts {
                log(.warning, "Conflict on \"\(plan.fingerprint.title)\" (\(field)); the newer edit won")
            }
            await syncAssignee(base: link.fingerprint, fingerprint: &plan.fingerprint, reminderId: updated.reminderId,
                               reminder: actualReminder ?? reminder, task: task, mapping: destination ?? activeById[home])
            updated.fingerprint = plan.fingerprint
            updated.mappingId = newMapping
            updated.lastSynced = Date()
            replace(updated)
        } catch {
            fail("Could not sync \"\(title)\": \(error.localizedDescription)")
        }
    }

    func followAcrossMove(_ plan: inout MergePlan, destination: ListMapping, thingsMoves: Bool, reminder: ReminderItem, task: ThingsTask) {
        plan.fingerprint.stuckSection = nil
        guard sectionsActive(destination) else { plan.fingerprint.group = nil; return }
        if thingsMoves {
            let group = Fingerprint.cleanGroup(reminder.section)
            plan.thingsGroup = .some(group)
            plan.fingerprint.group = group
        } else {
            let group = thingsGroup(task, destination)
            if let group, !groceryLists.contains(destination.id) { plan.reminderPatch.section = .some(group) }
            plan.fingerprint.group = groceryLists.contains(destination.id) ? nil : group
        }
    }

    func replace(_ link: LinkRecord) {
        if let i = store.links.firstIndex(where: { $0.id == link.id }) { store.links[i] = link }
    }

    // MARK: Per-list preferences

    func propagatesDeletes(_ m: ListMapping) -> Bool { m.propagateDeletes ?? config.propagateDeletes }
    func writesChecklists(_ m: ListMapping?) -> Bool { m?.syncChecklists ?? config.syncChecklists }

    func enforceDirection(_ plan: inout MergePlan, source: Side?) {
        switch source {
        case .reminders:
            plan.reminderPatch = ReminderPatch(); plan.subtaskOps = []; plan.checklistTouched = []; plan.reminderAdvances = false
        case .things:
            plan.thingsPatch = ThingsTodoPatch(); plan.thingsGroup = nil; plan.occurrenceWrites = []; plan.replaceThings = false
        case nil: break
        }
    }

    func arrival(of r: ReminderItem, in m: ListMapping) -> (when: DueDate?, someday: Bool, undatedDay: String?) {
        guard r.due == nil, !r.completed else { return (r.due, false, nil) }
        switch m.undatedArriveAs {
        case .anytime: return (nil, false, nil)
        case .someday: return (nil, true, nil)
        case .today:
            let today = days.day(Date())
            return (DueDate(day: today), false, today)
        }
    }

    func eveningQualifies(_ due: DueDate?, _ m: ListMapping) -> Bool {
        guard let from = m.eveningFromMinutes, let due, let minutes = due.minutes else { return false }
        return due.day == days.day(Date()) && minutes >= from
    }

    func addAlwaysTag(to t: ThingsTask, mapping m: ListMapping) async {
        guard let tag = alwaysTagIds[m.id], !t.tagIds.contains(tag) else { return }
        do {
            try await things.updateTodo(id: t.id, patch: ThingsTodoPatch(addTagIds: [tag]))
            snapshot.tasks[t.id]?.tagIds.append(tag)
        } catch {
            log(.warning, "Could not add the tag of \"\(m.listTitle)\" to \"\(t.title)\": \(error.localizedDescription)")
        }
    }

    func queueDelete(_ mappingId: String, _ linkId: UUID, _ action: PendingDelete, _ title: String) {
        pendingDeletes[mappingId, default: []].append((linkId, action, title))
    }

    func applyPlacement(_ patch: inout ThingsTodoPatch, task: ThingsTask, old: ListMapping?, new: ListMapping) {
        guard let target = new.targetId else { return }
        var remove: [String] = []
        if let old, old.mode == .tag, let oldTag = old.targetId, oldTag != target, task.tagIds.contains(oldTag) { remove.append(oldTag) }
        switch new.mode {
        case .project: patch.placement = .project(target)
        case .area: patch.placement = .area(target)
        case .heading: patch.placement = .heading(target)
        case .tag:
            if !task.tagIds.contains(target) { patch.addTagIds = (patch.addTagIds ?? []) + [target] }
            if let old, old.mode != .tag { patch.placement = .inbox }
        }
        if !remove.isEmpty { patch.removeTagIds = (patch.removeTagIds ?? []) + remove }
    }

    // MARK: Merge

    func laterSide(_ r: Date?, _ t: Date?) -> Side {
        if let r, let t { return r > t ? .reminders : .things }
        if r != nil { return .reminders }
        return .things
    }

    func laterSide(_ field: SyncField, _ r: ReminderItem, _ t: ThingsTask) -> Side {
        laterSide(r.modified(field), t.modified(field))
    }

    func merge(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, group: GroupInput? = nil,
               mapping: ListMapping? = nil, plain: Bool = false) -> MergePlan {
        let source = mapping?.direction.source
        var rf = Fingerprint(reminder: r, days: days)
        var tf = Fingerprint(things: t, days: days)
        let deadlineMode = plain && mapping?.dueMapsTo == .deadline
        if deadlineMode {
            rf.due = r.due.map { DueDate(day: $0.day) }
            tf.due = t.deadline.map { DueDate(day: $0) }
        }
        let dueBase = base.flatMap { ($0.dueIsDeadline ?? false) == deadlineMode ? $0 : nil }
        var undatedDay: String?
        if !deadlineMode, let day = dueBase?.undatedThingsDay, dueBase?.due == nil, t.startDate == day, t.reminderSeconds == nil {
            tf.due = nil; undatedDay = day
        }
        var plan = MergePlan(fingerprint: rf)
        let firstLink = base == nil

        func decide(_ field: String, _ time: SyncField, equal: Bool, rChanged: Bool, tChanged: Bool, tiebreak: Side? = nil,
                    sourceEmpty: Bool = false, fresh: Bool = false) -> Side? {
            if equal { return nil }
            if let source {
                return (source == .reminders ? rChanged : tChanged) && !((firstLink || fresh) && sourceEmpty) ? source : nil
            }
            if rChanged && !tChanged { return .reminders }
            if tChanged && !rChanged { return .things }
            if base != nil, !fresh { plan.conflicts.append(field) }
            return tiebreak ?? laterSide(time, r, t)
        }

        let titleSide = decide("title", .title, equal: rf.title == tf.title,
                               rChanged: base.map { rf.title != $0.title } ?? true,
                               tChanged: base.map { tf.title != $0.title } ?? true,
                               tiebreak: firstLink ? .things : nil)
        switch titleSide {
        case .reminders: plan.thingsPatch.title = r.title; plan.fingerprint.title = rf.title
        case .things: plan.reminderPatch.title = t.title; plan.fingerprint.title = tf.title
        case nil: if source == .things { plan.fingerprint.title = tf.title }
        }
        var dueTiebreak: Side?
        if dueBase == nil { if rf.due == nil { dueTiebreak = .things } else if tf.due == nil { dueTiebreak = .reminders } }
        let dueSide = decide("due date", .due, equal: rf.due == tf.due,
                             rChanged: dueBase.map { rf.due != $0.due } ?? true,
                             tChanged: dueBase.map { tf.due != $0.due } ?? true, tiebreak: dueTiebreak,
                             sourceEmpty: (source == .reminders ? rf.due : tf.due) == nil, fresh: base != nil && dueBase == nil)
        switch dueSide {
        case .reminders:
            if deadlineMode { plan.thingsPatch.deadline = .some(rf.due?.day) } else { plan.thingsPatch.when = .some(r.due) }
            plan.fingerprint.due = rf.due
        case .things:
            if deadlineMode { plan.reminderPatch.due = .some(tf.due.map { DueDate(day: $0.day, minutes: r.due?.minutes) }) }
            else { plan.reminderPatch.due = .some(t.due) }
            plan.fingerprint.due = tf.due
        case nil: if source == .things { plan.fingerprint.due = tf.due }
        }
        plan.fingerprint.dueIsDeadline = deadlineMode ? true : nil
        plan.fingerprint.undatedThingsDay = plan.fingerprint.due == nil ? undatedDay : nil
        plan.fingerprint.eveningFor = base?.eveningFor
        if plain, !deadlineMode, source != .things, let m = mapping, m.eveningFromMinutes != nil {
            if dueSide == .things {
                plan.fingerprint.eveningFor = eveningQualifies(t.due, m) ? t.due : nil
            } else if !eveningQualifies(r.due, m) {
                plan.fingerprint.eveningFor = nil
            } else if base?.eveningFor != r.due, !r.completed, t.status == .open,
                      dueSide == .reminders || (rf.due == tf.due && t.startDate == r.due?.day) {
                if !t.evening { plan.thingsPatch.evening = true }
                plan.fingerprint.eveningFor = r.due
            }
        }
        plan.fingerprint.thingsSomeday = t.inSomeday
        let compSide = decide("completion", .completion, equal: !Fingerprint.completionDiffers(rf, tf),
                              rChanged: base.map { Fingerprint.completionDiffers(rf, $0) } ?? true,
                              tChanged: base.map { Fingerprint.completionDiffers(tf, $0) } ?? true,
                              tiebreak: firstLink ? (tf.completed || !rf.completed ? .things : .reminders) : nil,
                              sourceEmpty: !(source == .reminders ? rf.completed : tf.completed))
        switch compSide {
        case .reminders:
            plan.thingsPatch.completed = r.completed
            if r.completed { plan.thingsPatch.completionDate = r.completionDate }
            plan.fingerprint.completed = rf.completed; plan.fingerprint.completionDay = rf.completionDay
        case .things:
            plan.reminderPatch.completed = tf.completed
            if tf.completed { plan.reminderPatch.completionDate = t.stopDate }
            plan.fingerprint.completed = tf.completed; plan.fingerprint.completionDay = tf.completionDay
        case nil:
            if let source, Fingerprint.completionDiffers(rf, tf) {
                let kept = source == .reminders ? rf : tf
                plan.fingerprint.completed = kept.completed; plan.fingerprint.completionDay = kept.completionDay
            } else if plan.fingerprint.completionDay == nil {
                plan.fingerprint.completionDay = tf.completionDay
            }
        }
        plan.fingerprint.group = base?.group
        plan.fingerprint.stuckSection = base?.stuckSection
        if let g = group {
            let rg = Fingerprint.cleanGroup(g.reminders), tg = Fingerprint.cleanGroup(g.things)
            let rk = Fingerprint.groupKey(rg), tk = Fingerprint.groupKey(tg), bk = Fingerprint.groupKey(base?.group)
            if rk == tk {
                plan.fingerprint.group = tg ?? rg
                plan.fingerprint.stuckSection = nil
            } else {
                var rChanged = base == nil || rk != bk
                let tChanged = base == nil || tk != bk
                if let stuck = base?.stuckSection, Fingerprint.groupKey(stuck) == rk { rChanged = false }
                var side: Side?
                if g.remindersReadOnly {
                    if rChanged && !(firstLink && rg == nil) { if source != .things { side = .reminders } }
                    else if firstLink { plan.fingerprint.group = rg }
                } else if rChanged || tChanged {
                    side = decide("section", .placement, equal: false, rChanged: rChanged, tChanged: tChanged,
                                  tiebreak: firstLink ? (rg == nil ? .things : tg == nil ? .reminders : .things) : nil,
                                  sourceEmpty: (source == .reminders ? rg : tg) == nil)
                }
                switch side {
                case .reminders:
                    plan.thingsGroup = .some(rg); plan.fingerprint.group = rg; plan.fingerprint.stuckSection = nil
                case .things:
                    plan.reminderPatch.section = .some(tg); plan.fingerprint.group = tg; plan.fingerprint.stuckSection = nil
                case nil: break
                }
            }
        }
        mergeFields(into: &plan, base: base, reminder: r, task: t, mapping: mapping)
        return plan
    }

    // MARK: Unlinked items

    func processUnlinked(linkedThings: Set<String>, linkedReminders: Set<String>) async {
        for m in activeOrder {
            guard let target = m.targetId else { continue }
            let sig = signature(m)
            let isFirst = store.linkedMappings[m.id] != sig
            if isFirst && !isFull { continue }
            let allowCompleted = isFirst && (m.includeCompletedOnFirstLink ?? config.includeCompletedOnFirstLink)
            let source = m.direction.source

            let taskPool = thingsScope.compactMap { (id, mid) -> ThingsTask? in
                guard mid == m.id, !linkedThings.contains(id), !store.detachedThingsIds.contains(id) else { return nil }
                return snapshot.tasks[id]
            }
            .filter { ($0.status == .open || allowCompleted) && !Fingerprint.normalize($0.title).isEmpty }
            .filter { (m.syncSomeday || !$0.inSomeday) && !(m.canceledBecomes == .deleted && $0.status == .canceled) }
            .sorted { ($0.creationDate ?? .distantPast, $0.id) < ($1.creationDate ?? .distantPast, $1.id) }
            let reminderPool = remindersById.values
                .filter { $0.listId == m.id && !linkedReminders.contains($0.id) && !store.detachedReminderIds.contains($0.id) }
                .filter { (!$0.completed || allowCompleted) && !Fingerprint.normalize($0.title).isEmpty }
                .sorted { ($0.lastModified ?? .distantPast, $0.id) < ($1.lastModified ?? .distantPast, $1.id) }

            let failuresBefore = report.failures
            var byTitle: [String: [ReminderItem]] = [:]
            func key(_ title: String, repeating: Bool) -> String { Fingerprint.normalize(title).lowercased() + (repeating ? "\u{1F}rep" : "") }
            for r in reminderPool { byTitle[key(r.title, repeating: r.isRepeating), default: []].append(r) }
            var pairedTasks: Set<String> = [], pairedReminders: Set<String> = []
            for t in taskPool {
                let key = key(t.title, repeating: t.isTemplate)
                guard var queue = byTitle[key], !queue.isEmpty else { continue }
                let r = queue.removeFirst()
                byTitle[key] = queue
                pairedReminders.insert(r.id); pairedTasks.insert(t.id)
                if t.isTemplate { await pairTemplate(reminder: r, task: t, mapping: m) } else { await pair(reminder: r, task: t, mapping: m) }
            }
            let taskCandidates = taskPool.filter { !pairedTasks.contains($0.id) && (isFull || targetedIds.contains($0.id)) }
            let reminderCandidates = isFull || remindersChanged ? reminderPool.filter { !pairedReminders.contains($0.id) } : []
            if source != .things { for r in reminderCandidates { await createThings(from: r, mapping: m, target: target) } }
            if source != .reminders { for t in taskCandidates { await createReminder(from: t, mapping: m) } }

            if isFirst && report.failures == failuresBefore { store.linkedMappings[m.id] = sig }
        }
    }

    func pair(reminder r: ReminderItem, task t: ThingsTask, mapping m: ListMapping) async {
        var groupInput: GroupInput?
        if sectionsActive(m) {
            groupInput = GroupInput(things: thingsGroup(t, m), reminders: r.section, remindersReadOnly: groceryLists.contains(r.listId))
        }
        var plan = merge(base: nil, reminder: r, task: t, group: groupInput, mapping: m, plain: true)
        if let tag = alwaysTagIds[m.id], !t.tagIds.contains(tag) { plan.thingsPatch.addTagIds = (plan.thingsPatch.addTagIds ?? []) + [tag] }
        enforceDirection(&plan, source: m.direction.source)
        do {
            var linkedReminder = r
            var actual: ReminderItem?
            if case .some(let group) = plan.thingsGroup { plan.thingsPatch.placement = try await placement(forGroup: group, in: m) }
            if !plan.reminderPatch.isEmpty {
                linkedReminder = try await reminders.update(id: r.id, patch: plan.reminderPatch)
                actual = linkedReminder
                if let wanted = plan.reminderPatch.section {
                    reconcileSection(&plan.fingerprint, wanted: wanted, actual: linkedReminder.section, title: r.title)
                }
            }
            let afterwards = try await runSubtaskWrites(plan, reminder: linkedReminder.id, listId: linkedReminder.listId)
            settle(&plan, actual: actual, afterwards: afterwards, title: r.title)
            if !plan.thingsPatch.isEmpty { try await things.updateTodo(id: t.id, patch: plan.thingsPatch) }
            store.links.append(LinkRecord(reminderId: linkedReminder.id, reminderExternalId: linkedReminder.externalId ?? r.externalId,
                                          thingsId: t.id, mappingId: m.id, fingerprint: plan.fingerprint))
            report.linked += 1
            log(.change, "Linked \"\(r.title)\" in \"\(m.listTitle)\" with its Things to-do")
            if plan.reminderPatch.notes != nil, !Fingerprint.normalize(r.notes).isEmpty {
                log(.warning, "\"\(r.title)\" had different notes in Reminders and Things when it was linked; the Things notes were kept and replaced the Reminders notes")
            }
            if m.direction == .remindersToThings, plan.thingsPatch.notes != nil, !Fingerprint.normalize(t.notes).isEmpty {
                log(.warning, "\"\(r.title)\" had different notes in Reminders and Things when it was linked; this list syncs one way from Reminders, so the Reminders notes replaced the Things notes")
            }
        } catch {
            fail("Could not link \"\(r.title)\": \(error.localizedDescription)")
        }
    }

    func createThings(from r: ReminderItem, mapping m: ListMapping, target: String) async {
        if r.isRepeating { await createThingsForRepeating(from: r, mapping: m); return }
        let group = sectionsActive(m) ? Fingerprint.cleanGroup(r.section) : nil
        do {
            let (placement, tags) = try await thingsPlacement(for: m, group: group)
            let fields = thingsFields(from: r, mapping: m)
            var start = arrival(of: r, in: m)
            var deadline: String?
            if m.dueMapsTo == .deadline, let due = r.due {
                deadline = due.day
                var undated = r
                undated.due = nil
                start = arrival(of: undated, in: m)
            }
            let evening = deadline == nil && !r.completed && eveningQualifies(r.due, m)
            let draft = ThingsTodoDraft(title: r.title, notes: fields.notes, when: start.when, completed: r.completed,
                                        completionDate: r.completionDate, placement: placement,
                                        tagIds: tags + fields.tagIds.filter { !tags.contains($0) }, checklist: fields.checklist,
                                        someday: start.someday, deadline: deadline, evening: evening)
            let id = try await things.createTodo(draft)
            var fp = fingerprint(forNewThingsFrom: r, group: group, fields: fields)
            fp.undatedThingsDay = start.undatedDay
            if m.dueMapsTo == .deadline { fp.due = r.due.map { DueDate(day: $0.day) }; fp.dueIsDeadline = true }
            if evening { fp.eveningFor = r.due }
            fp.thingsSomeday = start.someday && start.when == nil && !r.completed
            store.links.append(LinkRecord(reminderId: r.id, reminderExternalId: r.externalId, thingsId: id, mappingId: m.id,
                                          fingerprint: fp, copySide: .things, copiedCompleted: r.completed))
            report.createdInThings += 1
            log(.change, "Created Things to-do \"\(r.title)\" from list \"\(m.listTitle)\"")
        } catch {
            fail("Could not create Things to-do \"\(r.title)\": \(error.localizedDescription)")
        }
    }

    func createReminder(from t: ThingsTask, mapping m: ListMapping) async {
        if t.isTemplate { await createReminderForTemplate(from: t, mapping: m); return }
        if let tid = t.templateId, let template = snapshot.tasks[tid] {
            log(.info, "\"\(t.title)\" repeats in Things, but \(whyTemplateDoesNotSync(template)); Reminders gets a plain reminder for this occurrence")
        }
        let done = t.status != .open
        let active = sectionsActive(m)
        let group = active ? thingsGroup(t, m) : nil
        let wanted = groceryLists.contains(m.id) ? nil : group
        do {
            let deadlineMode = m.dueMapsTo == .deadline
            let due = deadlineMode ? t.deadline.map { DueDate(day: $0) } : t.due
            let (r, copied) = try await createReminderCopy(from: t, mapping: m, due: due, completed: done,
                                                           completionDate: done ? t.stopDate : nil, section: wanted)
            var fingerprint = copied
            fingerprint.group = Fingerprint.cleanGroup(group)
            if deadlineMode { fingerprint.due = due; fingerprint.dueIsDeadline = true }
            else if eveningQualifies(due, m) { fingerprint.eveningFor = due }
            fingerprint.thingsSomeday = t.inSomeday
            if done, !r.completed {
                fingerprint.completed = false; fingerprint.completionDay = nil
            }
            if active {
                let actual = Fingerprint.cleanGroup(r.section)
                if Fingerprint.groupKey(actual) != Fingerprint.groupKey(group) { fingerprint.group = actual }
                if wanted != nil, Fingerprint.groupKey(actual) != Fingerprint.groupKey(wanted) {
                    log(.warning, "Could not put \"\(t.title)\" in the Reminders section \"\(wanted ?? "")\"; it will be retried")
                }
            }
            store.links.append(LinkRecord(reminderId: r.id, reminderExternalId: r.externalId, thingsId: t.id, mappingId: m.id,
                                          fingerprint: fingerprint, copySide: .reminders, copiedCompleted: done))
            report.createdInReminders += 1
            log(.change, "Created reminder \"\(t.title)\" in \"\(m.listTitle)\"")
            await addAlwaysTag(to: t, mapping: m)
        } catch {
            fail("Could not create reminder \"\(t.title)\": \(error.localizedDescription)")
        }
    }

    // MARK: Ownership ledger cleanup

    @discardableResult
    func removeOwnedIfEmpty(_ kind: OwnedThingsContainer.Kind, id: String, why: String) async -> Bool {
        guard let entry = store.ownedThings.first(where: { $0.id == id && $0.kind == kind }) else { return false }
        guard snapshot.exists(kind, id: id) else {
            store.ownedThings.removeAll { $0.id == id }
            return false
        }
        guard !config.targetIds().contains(id), snapshot.isEmpty(kind, id: id) else { return false }
        let name = snapshot.displayTitle(kind, id: id) ?? entry.title
        do {
            try await things.removeContainer(entry)
            snapshot.markRemoved(kind, id: id)
            store.ownedThings.removeAll { $0.id == id }
            report.removedContainers += 1
            log(.change, "Removed empty Things \(kind.rawValue) \"\(name)\" (created by this app; \(why))")
            return true
        } catch {
            log(.warning, "Could not remove empty Things \(kind.rawValue) \"\(name)\": \(error.localizedDescription)")
            return false
        }
    }

    func recordCreatedSections() async {
        for c in await reminders.takeCreatedSections()
        where !store.ownedSections.contains(where: { $0.matches(listId: c.listId, name: c.name) }) {
            store.ownedSections.append(OwnedReminderSection(listId: c.listId, name: c.name))
        }
    }

    func cleanUpEmptyHeadingsAndSections(lists: [ReminderList]) async {
        guard report.failures == 0 else { return }
        if !store.ownedThings.isEmpty, let fresh = try? await things.refresh() {
            snapshot = fresh.snapshot
            let paused = config.pausedListIds
            let reminderTags = config.createMissingTags ? Set(remindersById.values.flatMap(\.tags).map(TagEnvironment.key)) : []
            for entry in store.ownedThings where !paused.contains(entry.mappingId) {
                if entry.kind == .tag, reminderTags.contains(TagEnvironment.key(entry.title)) { continue }
                let sectionProject = entry.kind == .project && (activeById[entry.mappingId]?.sectionsAreProjects ?? false)
                await removeOwnedIfEmpty(entry.kind, id: entry.id,
                                         why: entry.kind == .heading || sectionProject ? "it held no to-dos" : "no list syncs to it and it is empty")
            }
        }
        let known = Set(lists.map(\.id))
        let candidates = store.ownedSections.filter { sec in
            known.contains(sec.listId) && !groceryLists.contains(sec.listId) && (activeById[sec.listId].map(sectionsActive) ?? false)
        }
        guard !candidates.isEmpty,
              let fresh = try? await reminders.reminders(inLists: Array(Set(candidates.map(\.listId)))) else { return }
        for sec in candidates {
            let occupied = fresh.contains { $0.listId == sec.listId && Fingerprint.groupKey($0.section) == Fingerprint.groupKey(sec.name) }
            guard !occupied else { continue }
            let listTitle = activeById[sec.listId]?.listTitle ?? sec.listId
            do {
                try await reminders.deleteSection(name: sec.name, listId: sec.listId)
                store.ownedSections.removeAll { $0.matches(listId: sec.listId, name: sec.name) }
                report.removedContainers += 1
                log(.change, "Removed empty Reminders section \"\(sec.name)\" from \"\(listTitle)\" (created by this app)")
            } catch {
                log(.warning, "Could not remove empty Reminders section \"\(sec.name)\": \(error.localizedDescription)")
            }
        }
    }

    // MARK: Deletions

    func runDeletions(linksAtStart: [LinkRecord]) async {
        let overall = pendingDeletes.filter { !forcedLists.contains($0.key) }.values.reduce(0) { $0 + $1.count }
        for (mappingId, items) in pendingDeletes.sorted(by: { $0.key < $1.key }) {
            let total = linksAtStart.filter { $0.mappingId == mappingId }.count
            let n = items.count
            let tripped = !force && !forcedLists.contains(mappingId) && (n > SyncEngine.maxDeletionsPerPass || overall > SyncEngine.maxDeletionsPerPass
                || (n > SyncEngine.fractionExemptDeletions && Double(n) > SyncEngine.maxDeletionFraction * Double(total)))
            let listTitle = activeById[mappingId]?.listTitle ?? mappingId
            if tripped {
                report.deletionsHeld = true
                let trashing = items.filter { if case .trashThings = $0.action { true } else { false } }.count
                report.heldDeletions.append(HeldDeletions(mappingId: mappingId, listTitle: listTitle, remindersToDelete: n - trashing,
                                                          todosToTrash: trashing, titles: items.map(\.title)))
                log(.error, "Held back \(n) deletions in \"\(listTitle)\" (\(total) linked items): over the safety limit. Choose Apply Deletions or Sync Now to apply them.")
                continue
            }
            for item in items {
                do {
                    switch item.action {
                    case .trashThings(let id):
                        try await trashTemplateOccurrences(of: id)
                        try await things.updateTodo(id: id, patch: ThingsTodoPatch(trashed: true))
                        report.deletedInThings += 1
                        log(.change, "Moved Things to-do \"\(item.title)\" to the Trash (reminder was deleted)")
                    case .deleteReminder(let id):
                        try await reminders.delete(id: id)
                        report.deletedInReminders += 1
                        log(.change, "Deleted reminder \"\(item.title)\" (\(deleteReasons[item.linkId] ?? "Things to-do was deleted"))")
                        if parkAfterDelete.contains(item.linkId), let link = store.links.first(where: { $0.id == item.linkId }) {
                            store.parkedLinks.append(link)
                            store.detachedThingsIds.insert(link.thingsId)
                        }
                    }
                    removedLinks.insert(item.linkId)
                } catch {
                    fail("Could not delete \"\(item.title)\": \(error.localizedDescription)")
                }
            }
        }
    }
}
