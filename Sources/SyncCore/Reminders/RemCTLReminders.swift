import CryptoKit
import Foundation
import os

/// RemCTL has no modification date, so modification times are synthesized from per-field digests.
public actor RemCTLReminders: RemindersBackend {
    struct FieldStamp: Codable, Equatable { var hash: String; var stamp: Date }
    struct Observed: Codable, Equatable {
        var hash: String
        var stamp: Date
        var fields: [String: FieldStamp]?
    }

    private let transport: any RemCTLTransport
    private let stateURL: URL
    private let savesObservedState: Bool
    private let clock: @Sendable () -> Date
    private let logger = Logger(subsystem: "com.oliverames.ThingsRemindersSync", category: "RemCTL")

    private var pollSeconds: Double
    private var watched: Set<String> = []
    private var sectionLists: Set<String> = []
    private var groceryLists: Set<String> = []
    private var sectionCache: [String: [(id: String, name: String)]] = [:]
    private var createdSections: [CreatedReminderSection] = []
    private var executablePath: String?
    private var titleToIds: [String: [String]] = [:]
    private var idToTitle: [String: String] = [:]
    private var knownLists: [Int: String] = [:]
    private var observed: [String: Observed] = [:]
    private var observedLoaded = false
    private var versionDetail = "Not checked yet"

    public init(executablePath: String? = nil, pollSeconds: Int = 10, stateDirectory: URL = StateStore.defaultDirectory,
                savesObservedState: Bool = true) {
        self.init(transport: LiveRemCTLTransport(executablePath: executablePath), executablePath: executablePath,
                  pollSeconds: Double(pollSeconds), stateDirectory: stateDirectory, savesObservedState: savesObservedState)
    }

    init(transport: any RemCTLTransport, executablePath: String? = nil, pollSeconds: Double = 10,
         stateDirectory: URL, savesObservedState: Bool = true, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.savesObservedState = savesObservedState
        self.transport = transport
        self.executablePath = executablePath
        self.pollSeconds = pollSeconds
        self.stateURL = stateDirectory.appendingPathComponent("remctl-observed.json")
        self.clock = clock
    }

    // MARK: Configuration

    public func statusDetail() -> String { versionDetail }

    public func configure(executablePath: String?, pollSeconds: Int) async {
        self.pollSeconds = max(1, Double(pollSeconds))
        let path = executablePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (path?.isEmpty ?? true) ? nil : path
        if normalized != self.executablePath {
            self.executablePath = normalized
            await transport.setExecutablePath(normalized)
        }
    }

    public func apply(_ config: SyncConfig) async {
        await configure(executablePath: config.remctlPath, pollSeconds: config.remindersPollSeconds)
        setWatchedLists(config.watchedListIds)
        setSectionLists(config.sectionListIds)
    }

    public func setWatchedLists(_ ids: [String]) { watched = Set(ids) }

    public func setSectionLists(_ ids: [String]) { sectionLists = Set(ids) }

    // MARK: Access

    public func access() async -> RemindersAccess {
        do {
            _ = try await refreshLists()
            let version = await transport.serverVersion()
            versionDetail = version.map { "Ready via RemCTL \($0)" } ?? "Ready via RemCTL"
            return .granted
        } catch {
            versionDetail = error.localizedDescription
            return .denied
        }
    }

    public func requestAccess() async throws -> RemindersAccess { await access() }

    // MARK: Reading

    public func lists() async throws -> [ReminderList] { try await refreshLists() }

    public func reminders(inLists listIds: [String]) async throws -> [ReminderItem] {
        _ = try await refreshLists()
        let wanted = Set(listIds)
        let rows = try await exportRows()
        let lists = try await listsOfRows(rows, needed: wanted)
        let sections = try await loadSections(for: wanted)
        return observe(rows, lists: lists, sections: sections, sectionsLoaded: wanted.intersection(sectionLists))
            .filter { wanted.contains($0.listId) }
    }

    // MARK: Writing

    public func create(title: String, notes: String, due: DueDate?, completed: Bool, completionDate: Date?, listId: String,
                       section: String?, recurrence: RepeatRule?) async throws -> ReminderItem {
        guard let numericList = Int(listId) else { throw RemCTLError.tool("Reminders list not found") }
        var args: [String: JSONValue] = ["title": .string(title), "list_id": .number(Double(numericList))]
        let sectionName = writableSection(section, listId: listId)
        if let sectionName {
            args["private"] = true
            args.merge(try await sectionArguments(sectionName, listId: listId)) { $1 }
        }
        if !notes.isEmpty { args["notes"] = .string(notes) }
        if let due, let spec = Self.dueSpec(due) {
            args["due"] = .string(spec.due)
            if let alarm = spec.alarm { args["alarm"] = .string(alarm) }
        }
        if let recurrence {
            guard let due, let spec = RemCTLRecurrence.spec(for: recurrence, due: due) else {
                throw RemCTLError.tool("RemCTL cannot write this repeat rule (it needs a due date and a rule RemCTL can express)")
            }
            args["recurrence"] = .string(spec)
        }
        loadObservedIfNeeded()
        let knownBefore = Set(observed.keys)
        var created: JSONValue
        do {
            created = try await transport.callTool("create_reminder", arguments: args)
        } catch let error as RemCTLError where error.kind == .uncertain {
            // The answer was lost, so the reminder may exist. Never create again: look for it instead. When it cannot
            // be found the error stands, and the engine pairs by title if it shows up later.
            guard let found = try await findCreated(title: title, listId: listId, knownBefore: knownBefore) else { throw error }
            logger.warning("create_reminder was not confirmed; found the new reminder \(found, privacy: .public) by re-reading")
            created = ["id": .number(Double(found)), "status": "partial"]
        }
        guard let id = created["id"]?.int else { throw RemCTLError.tool("RemCTL did not return the new reminder id") }
        // From here on the reminder exists. A failure in a later step must not lose its id, or the next pass would
        // create it a second time: the item is returned as it is and the engine retries what is missing.
        if let sectionName, created["status"]?.string == "partial" {
            var retry: [String: JSONValue] = ["reminder_id": .number(Double(id)), "private": true]
            if let extra = try? await sectionArguments(sectionName, listId: listId) { retry.merge(extra) { $1 } }
            if (try? await transport.callTool("update_reminder", arguments: retry)) != nil { noteCreated(retry, sectionName, listId) }
        } else if let sectionName {
            noteCreated(args, sectionName, listId)
        }
        if sectionName != nil { sectionCache[listId] = nil }
        var isCompleted = false
        if completed {
            do {
                try await setCompletion(id, completed: true, date: recurrence == nil ? completionDate : nil, before: nil)
                isCompleted = true
            } catch {
                logger.error("Created reminder \(id, privacy: .public) but could not complete it: \(error.localizedDescription, privacy: .public)")
            }
        }
        do {
            return try await fetch(id: id, listHint: listId)
        } catch {
            logger.error("Created reminder \(id, privacy: .public) but could not read it back: \(error.localizedDescription, privacy: .public)")
            knownLists[id] = listId
            return observe(item: ReminderItem(id: String(id), listId: listId, title: title, notes: notes, due: due, completed: isCompleted,
                                              completionDate: isCompleted ? completionDate : nil, isRepeating: recurrence != nil,
                                              section: sectionLists.contains(listId) ? sectionName : nil, recurrence: recurrence))
        }
    }

    private func findCreated(title: String, listId: String, knownBefore: Set<String>) async throws -> Int? {
        let rows = try await exportRows()
        let lists = try await listsOfRows(rows, needed: [listId])
        let hits = rows.compactMap(Row.init).filter {
            !$0.isSubtask && $0.title == title && lists[$0.id] == listId && !knownBefore.contains(String($0.id))
        }
        return hits.count == 1 ? hits[0].id : nil
    }

    /// RemCTL itself never repeats an uncertain completion of a repeating reminder, because each one advances the series.
    private func setCompletion(_ id: Int, completed: Bool, date: Date?, before: Row?) async throws {
        var args: [String: JSONValue] = ["reminder_id": .number(Double(id)), "completed": .bool(completed)]
        if completed, let date { args["completion_date"] = .string(Self.localISO(date)) }
        do {
            _ = try await transport.callTool("set_completion", arguments: args)
        } catch let error as RemCTLError where error.kind == .uncertain {
            let after = try await row(id: id)
            let advanced = completed && after.isRepeating && before != nil && before?.due != after.due
            guard after.completed == completed || advanced else { throw error }
        }
    }

    public func update(id: String, patch: ReminderPatch) async throws -> ReminderItem {
        guard let numeric = Int(id) else { throw RemCTLError.tool("Reminder not found") }
        var current = numeric
        var fields: [String: JSONValue] = [:]
        if let title = patch.title { fields["title"] = .string(title) }
        if let notes = patch.notes { fields["notes"] = .string(notes) }
        if let due = patch.due {
            if let due, let spec = Self.dueSpec(due) {
                fields["due"] = .string(spec.due)
                if let alarm = spec.alarm, try await row(id: numeric).hasAlarms == false { fields["alarm"] = .string(alarm) }
            } else {
                fields["due"] = "clear"
            }
        }
        if let recurrence = patch.recurrence {
            if let rule = recurrence {
                var dueNow: DueDate?
                if let due = patch.due { dueNow = due } else { dueNow = try await row(id: numeric).due }
                guard let spec = RemCTLRecurrence.spec(for: rule, due: dueNow) else {
                    throw RemCTLError.tool("RemCTL cannot write this repeat rule")
                }
                fields["recurrence"] = .string(spec)
            } else {
                fields["recurrence"] = "clear"
            }
        }
        if let listId = patch.listId {
            guard let numericList = Int(listId) else { throw RemCTLError.tool("Reminders list not found") }
            fields["list_id"] = .number(Double(numericList))
        }
        if let priority = patch.priority { fields["priority"] = .string(priority.rawValue) }
        var privateFields: [String: JSONValue] = [:]
        if let url = patch.url { privateFields["url"] = .string(url) }
        if let flagged = patch.flagged { privateFields["flagged"] = .bool(flagged) }
        if let tags = patch.tags {
            if tags.contains(where: { $0.contains(",") }) { throw RemCTLError.tool("RemCTL cannot write a tag whose name contains a comma") }
            let sent = TagEnvironment.reminderTags(tags)
            if sent.isEmpty { privateFields["clear_tags"] = true } else { privateFields["set_tags"] = .string(sent.joined(separator: ",")) }
        }
        if let subtasks = patch.addSubtasks, !subtasks.isEmpty { privateFields["subtasks"] = .array(subtasks.map { .string($0) }) }
        if let assignee = patch.assignee {
            if let assignee { privateFields["assign"] = .string(assignee) } else { privateFields["unassign"] = true }
        }
        if !privateFields.isEmpty {
            fields.merge(privateFields) { $1 }
            fields["private"] = true
        }
        if !fields.isEmpty {
            fields["reminder_id"] = .number(Double(numeric))
            var result: JSONValue = .null
            do {
                result = try await transport.callTool("update_reminder", arguments: fields)
            } catch let error as RemCTLError where error.kind == .uncertain {
                guard patch.addSubtasks?.isEmpty ?? true, patch.listId == nil,
                      try await plainFieldsLanded(patch, id: numeric) else { throw error }
            }
            // A move into a shared list (or one EventKit rejects) copies the reminder: the result carries the
            // new id (plus `oldId`), and everything after the move must use it.
            if let newId = result["id"]?.int { current = newId }
        }
        // `.some(nil)` (remove from section) is not possible with RemCTL 2.5.0: nothing is sent and the
        // returned item still shows its section, which is how the engine notices.
        if case .some(.some(let wanted)) = patch.section {
            let listId: String?
            if let moved = patch.listId { listId = moved } else { listId = try await listIdOfReminder(current) }
            if let listId, let name = writableSection(wanted, listId: listId) {
                var args: [String: JSONValue] = ["reminder_id": .number(Double(current)), "private": true]
                args.merge(try await sectionArguments(name, listId: listId)) { $1 }
                do {
                    _ = try await transport.callTool("update_reminder", arguments: args)
                } catch let error as RemCTLError where error.kind == .uncertain {
                    let now = try await row(id: current)
                    guard Self.sectionKey(now.section ?? "") == Self.sectionKey(name) else { throw error }
                }
                noteCreated(args, name, listId)
                sectionCache[listId] = nil
            }
        }
        if let completed = patch.completed {
            // Read first: RemCTL rejects a completion date on a recurring reminder.
            var before: Row?
            if completed { before = try await row(id: current) }
            try await setCompletion(current, completed: completed, date: before?.isRepeating == false ? patch.completionDate : nil,
                                    before: before)
        }
        var item = try await fetch(id: current, listHint: patch.listId)
        if !privateFields.isEmpty {
            for delay in privateReadBackDelays where !Self.privateFieldsLanded(patch, in: item) {
                try await Task.sleep(for: delay)
                item = try await fetch(id: current, listHint: patch.listId)
            }
        }
        return item
    }

    private var privateReadBackDelays: [Duration] = [.milliseconds(300), .milliseconds(700), .milliseconds(1500)]
    func setPrivateReadBackDelays(_ delays: [Duration]) { privateReadBackDelays = delays }

    private func plainFieldsLanded(_ patch: ReminderPatch, id: Int) async throws -> Bool {
        let now = try await row(id: id)
        if let title = patch.title, now.title != title { return false }
        if let notes = patch.notes, now.notes != notes { return false }
        if let due = patch.due, now.due != due { return false }
        if let priority = patch.priority, now.priority != priority { return false }
        if let recurrence = patch.recurrence {
            if let rule = recurrence { if now.recurrence?.key != rule.key { return false } } else if now.isRepeating { return false }
        }
        return true
    }

    static func tagKeys(_ tags: [String]) -> Set<String> { Set(tags.map(TagEnvironment.key).filter { !$0.isEmpty }) }

    static func privateFieldsLanded(_ patch: ReminderPatch, in item: ReminderItem) -> Bool {
        if let tags = patch.tags, tagKeys(tags) != tagKeys(item.tags) { return false }
        if let flagged = patch.flagged, flagged != item.flagged { return false }
        if patch.url != nil, item.url == nil { return false }
        return true
    }

    public func delete(id: String) async throws {
        guard let numeric = Int(id) else { return }
        do {
            _ = try await transport.callTool("delete_reminder", arguments: ["reminder_id": .number(Double(numeric))])
        } catch let error as RemCTLError where error.kind == .tool && error.message.lowercased().contains("not found") {
            return
        } catch let error as RemCTLError where error.kind == .uncertain {
            if (try? await row(id: numeric)) != nil { throw error }
        }
        observed[id] = nil
        persistObserved()
    }

    // MARK: Sections

    private static func sectionKey(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private func writableSection(_ name: String?, listId: String) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              !groceryLists.contains(listId) else { return nil }
        return trimmed
    }

    private func sections(ofList listId: String) async throws -> [(id: String, name: String)] {
        if let cached = sectionCache[listId] { return cached }
        guard let numeric = Int(listId) else { throw RemCTLError.tool("Reminders list not found") }
        let result = try await transport.callTool("get_list", arguments: ["list_id": .number(Double(numeric))])
        let found = (result["sections"]?.array ?? []).compactMap { entry -> (id: String, name: String)? in
            guard let name = entry["name"]?.string else { return nil }
            return (entry["id"]?.string ?? "", name)
        }
        sectionCache[listId] = found
        return found
    }

    private func sectionArguments(_ name: String, listId: String) async throws -> [String: JSONValue] {
        let key = Self.sectionKey(name)
        let hits = try await sections(ofList: listId).filter { Self.sectionKey($0.name) == key }
        if hits.count > 1, !hits[0].id.isEmpty { return ["section_id": .string(hits[0].id)] }
        if let hit = hits.first { return ["section": .string(hit.name)] }
        return ["new_section": .string(name)]
    }

    private func noteCreated(_ args: [String: JSONValue], _ name: String, _ listId: String) {
        guard args.keys.contains("new_section") else { return }
        let c = CreatedReminderSection(listId: listId, name: name)
        if !createdSections.contains(c) { createdSections.append(c) }
    }

    public func takeCreatedSections() async -> [CreatedReminderSection] {
        let taken = createdSections
        createdSections = []
        return taken
    }

    public func deleteSection(name: String, listId: String) async throws {
        guard let numeric = Int(listId) else { throw RemCTLError.tool("Reminders list not found") }
        do {
            _ = try await transport.runCLI(["section-delete", name, "--list-id", String(numeric), "--force", "--private", "--json"])
        } catch let error as RemCTLError where error.message.lowercased().contains("not found") {
        }
        sectionCache[listId] = nil
    }

    private func listIdOfReminder(_ id: Int) async throws -> String? {
        let current = try await row(id: id)
        return try? await resolveList(of: current, hint: nil)
    }

    private func loadSections(for lists: Set<String>) async throws -> [Int: String] {
        var map: [Int: String] = [:]
        let candidates = lists.intersection(sectionLists)
        guard !candidates.isEmpty else { return map }
        let overview = try await transport.runCLI(["sections", "--json"])
        guard let byTitle = overview.object else { throw RemCTLError.tool("Unexpected sections output from RemCTL") }
        let sectioned = Set(byTitle.compactMap { title, value -> [String]? in
            (value.array?.isEmpty ?? true) ? nil : (titleToIds[title] ?? [])
        }.flatMap { $0 })
        for list in candidates.intersection(sectioned).sorted() {
            let output = try await transport.runCLI(["show", "--list-id", list, "--completed", "--json"])
            guard let rows = output.array ?? output["items"]?.array else {
                throw RemCTLError.tool("Unexpected show output from RemCTL for list \(list)")
            }
            for json in rows {
                if let id = json["id"]?.int, let name = json["section"]?.string,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { map[id] = name }
            }
        }
        return map
    }

    // MARK: Changes

    public nonisolated func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task { await self.pollLoop(continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func pollLoop(_ continuation: AsyncStream<Void>.Continuation) async {
        var last: (scope: Set<String>, digest: String)?
        while !Task.isCancelled {
            do {
                _ = try await refreshLists()
                let scope = watched
                let rows = try await exportRows()
                let lists = try await listsOfRows(rows, needed: scope)
                let digest = Self.sha(rows.filter { row in
                    scope.isEmpty || row["id"]?.int.flatMap { lists[$0] }.map(scope.contains) == true
                }.map { $0.serialized() }.sorted().joined(separator: "\n"))
                if let last, last.scope == scope, last.digest != digest { continuation.yield() }
                last = (scope, digest)
            } catch {
                logger.error("Reminders poll failed: \(error.localizedDescription, privacy: .public)")
            }
            do { try await Task.sleep(for: .seconds(pollSeconds)) } catch { return }
        }
    }

    private func digest(of items: [ReminderItem]) -> String {
        let joined = items.sorted { $0.id < $1.id }.map { "\($0.id):\(observed[$0.id]?.hash ?? "")" }.joined(separator: "|")
        return Self.sha(joined)
    }

    // MARK: Lists and rows

    private func refreshLists() async throws -> [ReminderList] {
        let result = try await transport.callTool("lists", arguments: [:])
        var lists: [ReminderList] = []
        var byTitle: [String: [String]] = [:]
        var groceries: Set<String> = []
        for entry in result["items"]?.array ?? [] {
            guard let numeric = entry["id"]?.int, let title = entry["title"]?.string, entry["isGroup"]?.flag != true else { continue }
            let id = String(numeric)
            let isGroceries = entry["isGroceries"]?.flag == true
            if isGroceries { groceries.insert(id) }
            lists.append(ReminderList(id: id, title: title, colorHex: entry["color"]?["hex"]?.string, allowsModifications: true,
                                      isGroceries: isGroceries))
            byTitle[title, default: []].append(id)
        }
        titleToIds = byTitle
        groceryLists = groceries
        sectionCache = [:]
        idToTitle = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0.title) })
        return lists
    }

    private struct Row {
        var id: Int
        var title: String
        var list: String?
        var notes: String
        var due: DueDate?
        var completed: Bool
        var completionDate: Date?
        var isRepeating: Bool
        var recurrence: RepeatRule?
        var isSubtask: Bool
        var parentId: Int?
        var deepLink: String?
        var section: String?
        var url: String?
        var tags: [String]
        var flagged: Bool
        var priority: ReminderPriority
        var hasAlarms: Bool

        init?(_ json: JSONValue) {
            guard let id = json["id"]?.int else { return nil }
            self.id = id
            title = json["title"]?.string ?? ""
            list = json["list"]?.string
            notes = json["notes"]?.string ?? ""
            let allDay = json["allDay"]?.flag ?? false
            let display = json["displayDate"]?.string
            due = json["dueDate"]?.string.flatMap { RemCTLReminders.parseDue($0, allDay: allDay, displayDate: display) }
            hasAlarms = !(json["alarms"]?.array ?? []).isEmpty
            completed = json["completed"]?.flag ?? false
            completionDate = json["completionDate"]?.string.flatMap(RemCTLReminders.parseLocal)
            isRepeating = json["recurrence"].map { !$0.isNull } ?? false
            let dueDay = due
            recurrence = json["recurrence"].flatMap { $0.isNull ? nil : RemCTLRecurrence.rule(from: $0, due: dueDay) }
            isSubtask = json["isSubtask"]?.flag ?? false
            parentId = json["parentID"]?.int
            url = json["url"]?.string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            tags = (json["tags"]?.array ?? []).compactMap(\.string)
            flagged = json["flagged"]?.flag ?? false
            priority = json["priority"]?.string.flatMap(ReminderPriority.init(rawValue:)) ?? .none
            deepLink = json["deepLink"]?.string
            section = json["section"]?.string
        }
    }

    private func row(id: Int) async throws -> Row {
        let json = try await transport.callTool("get_reminder", arguments: ["reminder_id": .number(Double(id))])
        guard let row = Row(json) else { throw RemCTLError.tool("Reminder not found") }
        return row
    }

    private func listId(forTitle title: String?) -> String? {
        guard let title, let ids = titleToIds[title], ids.count == 1 else { return nil }
        return ids[0]
    }

    private func fetch(id: Int, listHint: String?) async throws -> ReminderItem {
        let row = try await row(id: id)
        let list = try await resolveList(of: row, hint: listHint)
        knownLists[id] = list
        return observe(item: Self.item(row, listId: list, section: sectionLists.contains(list) ? row.section : nil))
    }

    private func resolveList(of row: Row, hint: String?) async throws -> String {
        if let hint { return hint }
        if listId(forTitle: row.list) == nil, titleToIds[row.list ?? ""] == nil { _ = try await refreshLists() }
        if let unique = listId(forTitle: row.list) { return unique }
        if let known = knownLists[row.id], idToTitle[known] == row.list { return known }
        throw RemCTLError.tool("Could not tell which Reminders list \"\(row.list ?? "")\" is; its title is not unique")
    }

    private func listsOfRows(_ rows: [JSONValue], needed: Set<String>) async throws -> [Int: String] {
        var map: [Int: String] = [:]
        var shared: Set<String> = []
        for json in rows {
            guard let id = json["id"]?.int, let title = json["list"]?.string, let ids = titleToIds[title] else { continue }
            if ids.count == 1 { map[id] = ids[0] } else { shared.insert(title) }
        }
        for title in shared.sorted() {
            let ids = titleToIds[title] ?? []
            guard needed.isEmpty || !needed.isDisjoint(with: ids) else { continue }
            for list in ids.sorted() {
                let output = try await transport.runCLI(["export", "--list-id", list, "--json"])
                guard let own = output.array ?? output["items"]?.array else {
                    throw RemCTLError.tool("Unexpected export output from RemCTL for list \(list)")
                }
                for json in own { if let id = json["id"]?.int { map[id] = list } }
            }
            if rows.contains(where: { $0["list"]?.string == title && $0["id"]?.int.map { map[$0] == nil } == true }) {
                throw RemCTLError.tool("Could not tell which of the Reminders lists named \"\(title)\" a reminder is in")
            }
        }
        knownLists.merge(map) { $1 }
        return map
    }

    private func exportRows() async throws -> [JSONValue] {
        let output = try await transport.runCLI(["export", "--json"])
        if let rows = output.array { return rows }
        if output["truncated"]?.flag == true { throw RemCTLError.tool("RemCTL truncated the export") }
        if let rows = output["items"]?.array { return rows }
        throw RemCTLError.tool("Unexpected export output from RemCTL")
    }

    // MARK: Synthesized modification time

    private func observe(_ rows: [JSONValue], lists: [Int: String], sections: [Int: String], sectionsLoaded: Set<String>) -> [ReminderItem] {
        var items: [ReminderItem] = []
        var seen: Set<String> = []
        var subtasks: [Int: [ReminderSubtask]] = [:]
        for json in rows {
            guard let row = Row(json), row.isSubtask, let parent = row.parentId else { continue }
            subtasks[parent, default: []].append(ReminderSubtask(id: String(row.id), title: row.title, completed: row.completed))
        }
        for json in rows {
            guard let row = Row(json) else { continue }
            seen.insert(String(row.id))
            if row.isSubtask { continue }
            guard let list = lists[row.id] else { continue }
            if sectionLists.contains(list), !sectionsLoaded.contains(list) { continue }
            let section = sectionLists.contains(list) ? sections[row.id] : nil
            items.append(observe(item: Self.item(row, listId: list, section: section, subtasks: subtasks[row.id] ?? []),
                                 subtasksKnown: true, persist: false))
        }
        for id in observed.keys where !seen.contains(id) { observed[id] = nil }
        persistObserved()
        return items
    }

    private func observe(item: ReminderItem, subtasksKnown: Bool = false, persist: Bool = true) -> ReminderItem {
        loadObservedIfNeeded()
        let hash = Self.contentHash(item)
        let now = clock()
        let old = observed[item.id]
        let unchanged = old?.hash == hash
        let stamp = unchanged ? old!.stamp : now
        var fields = old?.fields ?? [:]
        for (field, value) in Self.fieldDigests(item) where subtasksKnown || field != .checklist {
            if let known = fields[field.rawValue] {
                if known.hash != value { fields[field.rawValue] = FieldStamp(hash: value, stamp: now) }
            } else {
                fields[field.rawValue] = FieldStamp(hash: value, stamp: stamp)
            }
        }
        observed[item.id] = Observed(hash: hash, stamp: stamp, fields: fields)
        var result = item
        result.lastModified = stamp
        result.fieldModified = fields.mapValues(\.stamp)
        if persist { persistObserved() }
        return result
    }

    private func loadObservedIfNeeded() {
        guard !observedLoaded else { return }
        observedLoaded = true
        if let data = try? Data(contentsOf: stateURL), let stored = try? JSONDecoder().decode([String: Observed].self, from: data) {
            observed = stored
        }
    }

    private var lastPersisted: [String: Observed] = [:]

    private func persistObserved() {
        loadObservedIfNeeded()
        guard savesObservedState, observed != lastPersisted else { return }
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(observed).write(to: stateURL, options: .atomic)
            lastPersisted = observed
        } catch {
            logger.error("Could not save remctl-observed.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Mapping and formatting helpers

    private static func item(_ row: Row, listId: String, section: String?, subtasks: [ReminderSubtask] = []) -> ReminderItem {
        ReminderItem(id: String(row.id), externalId: row.deepLink, listId: listId, title: row.title, notes: row.notes,
                     due: row.due, completed: row.completed, completionDate: row.completionDate,
                     lastModified: nil, isRepeating: row.isRepeating, section: section, recurrence: row.recurrence,
                     url: row.url, tags: row.tags, flagged: row.flagged, subtasks: subtasks,
                     parentId: row.parentId.map(String.init), priority: row.priority)
    }

    static func contentHash(_ item: ReminderItem) -> String {
        let due = item.due.map { "\($0.day)/\($0.minutes.map(String.init) ?? "-")" } ?? "-"
        let completion = item.completionDate.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
        var parts = [item.title, item.notes, due, item.completed ? "1" : "0", completion, item.listId]
        if let rule = item.recurrence { parts.append("rule:" + stableDescription(rule)) } else if item.isRepeating { parts.append("rule:?") }
        if let section = item.section { parts.append(section) }
        if let url = item.url { parts.append("url:" + url) }
        if !item.tags.isEmpty { parts.append("tags:" + item.tags.sorted().joined(separator: ",")) }
        if item.flagged { parts.append("flagged") }
        if item.priority != .none { parts.append("priority:" + item.priority.rawValue) }
        return sha(parts.joined(separator: "\u{1F}"))
    }

    static func fieldDigests(_ item: ReminderItem) -> [SyncField: String] {
        let sep = "\u{1F}"
        let due = item.due.map { "\($0.day)/\($0.minutes.map(String.init) ?? "-")" } ?? "-"
        let completion = item.completionDate.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
        let values: [SyncField: String] = [
            .title: item.title,
            .notes: item.notes,
            .due: due,
            .completion: (item.completed ? "1" : "0") + sep + completion,
            .placement: item.listId + sep + (item.section ?? ""),
            .rule: item.recurrence.map(stableDescription) ?? (item.isRepeating ? "?" : ""),
            .url: item.url ?? "",
            .tags: item.tags.sorted().joined(separator: ","),
            .flagged: item.flagged ? "1" : "0",
            .checklist: item.subtasks.map { $0.title + sep + ($0.completed ? "1" : "0") }.sorted().joined(separator: sep + sep),
        ]
        return values.mapValues { String(sha($0).prefix(16)) }
    }

    private static func stableDescription(_ rule: RepeatRule) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(rule)).map { String(decoding: $0, as: UTF8.self) } ?? "?"
    }

    private static func sha(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func parseDue(_ text: String, allDay: Bool, displayDate: String? = nil) -> DueDate? {
        let parts = text.split(separator: "T", maxSplits: 1).map(String.init)
        guard let day = parts.first, day.count == 10, day.split(separator: "-").count == 3 else { return nil }
        if allDay, let displayDate, let shown = parseDue(displayDate, allDay: false), shown.day == day,
           let minutes = shown.minutes, minutes > 0 {
            return shown
        }
        guard !allDay, parts.count == 2 else { return DueDate(day: day) }
        let time = parts[1].split(separator: ":").prefix(2).compactMap { Int($0) }
        guard time.count == 2 else { return DueDate(day: day) }
        return DueDate(day: day, minutes: time[0] * 60 + time[1])
    }

    static func parseLocal(_ text: String) -> Date? {
        let halves = text.split(separator: "T", maxSplits: 1).map(String.init)
        guard halves.count == 2 else { return nil }
        let date = halves[0].split(separator: "-").compactMap { Int($0) }
        let timeText = halves[1].split(separator: ".", maxSplits: 1).map(String.init)
        let time = timeText[0].split(separator: ":").compactMap { Int($0) }
        guard date.count == 3, time.count >= 2 else { return nil }
        let nanos = timeText.count > 1 ? Int((Double("0." + timeText[1]) ?? 0) * 1e9) : 0
        let components = DateComponents(year: date[0], month: date[1], day: date[2], hour: time[0], minute: time[1],
                                        second: time.count > 2 ? time[2] : 0, nanosecond: nanos)
        return Calendar.current.date(from: components)
    }

    static func localISO(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func dueSpec(_ due: DueDate) -> (due: String, alarm: String?)? {
        guard due.day.split(separator: "-").count == 3 else { return nil }
        guard let minutes = due.minutes else { return (due.day, nil) }
        let hhmm = String(format: "%02d:%02d", minutes / 60, minutes % 60)
        return ("\(due.day) \(hhmm)", "\(due.day)T\(hhmm):00")
    }
}
