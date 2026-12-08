import Foundation

// MARK: - Fingerprint

public struct Fingerprint: Codable, Hashable, Sendable {
    public var title: String
    public var notes: String
    public var due: DueDate?
    public var completed: Bool
    public var completionDay: String?
    public var group: String?
    /// A Reminders section the reminder could not be removed from (RemCTL cannot clear one) while the
    /// Things side sits at no heading. A reminder still reading this section is not a change.
    public var stuckSection: String?
    public var rule: RepeatRule?
    public var remindersNotes: String?
    public var url: String?
    public var flagged: Bool?
    public var tags: [String]?
    public var checklist: [ChecklistEntry]?
    public var undatedThingsDay: String? = nil
    public var dueIsDeadline: Bool? = nil
    public var priorityHigh: Bool? = nil
    public var eveningFor: DueDate? = nil
    public var thingsSomeday: Bool? = nil
    public var assignee: String? = nil
    public var assigneeFailed: String? = nil
    public var reminderRule: RepeatRule? = nil

    public struct ChecklistEntry: Codable, Hashable, Sendable {
        public var title: String
        public var done: Bool
        public init(title: String, done: Bool) { self.title = title; self.done = done }
    }

    public init(title: String, notes: String, due: DueDate?, completed: Bool, completionDay: String?,
                group: String? = nil, stuckSection: String? = nil, rule: RepeatRule? = nil,
                remindersNotes: String? = nil, url: String? = nil, flagged: Bool? = nil, tags: [String]? = nil,
                checklist: [ChecklistEntry]? = nil) {
        self.title = title; self.notes = notes; self.due = due
        self.completed = completed; self.completionDay = completionDay
        self.group = group; self.stuckSection = stuckSection; self.rule = rule
        self.remindersNotes = remindersNotes; self.url = url; self.flagged = flagged; self.tags = tags; self.checklist = checklist
    }

    static func normalize(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func cleanGroup(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = normalize(name)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func groupKey(_ name: String?) -> String? { cleanGroup(name)?.lowercased() }

    init(reminder r: ReminderItem, days: DayFormatter, group: String? = nil) {
        self.init(title: Self.normalize(r.title), notes: Self.normalize(r.notes), due: r.due, completed: r.completed,
                  completionDay: r.completed ? r.completionDate.map(days.day) : nil, group: Self.cleanGroup(group))
    }

    init(things t: ThingsTask, days: DayFormatter, group: String? = nil) {
        let done = t.status != .open
        self.init(title: Self.normalize(t.title), notes: Self.normalize(t.notes), due: t.due, completed: done,
                  completionDay: done ? t.stopDate.map(days.day) : nil, group: Self.cleanGroup(group))
    }

    static func completionDiffers(_ a: Fingerprint, _ b: Fingerprint) -> Bool {
        if a.completed != b.completed { return true }
        guard a.completed, let x = a.completionDay, let y = b.completionDay else { return false }
        return x != y
    }
}

// MARK: - Mapping helpers (Things start date + reminder time <-> DueDate)

extension ThingsTask {
    public var inSomeday: Bool { kind == .todo && status == .open && start == .someday && startDate == nil && !isTemplate }
    public var due: DueDate? {
        guard let day = startDate else { return nil }
        return DueDate(day: day, minutes: reminderSeconds.map { $0 / 60 })
    }
}

extension DueDate {
    /// Things `ato`: seconds after local midnight.
    public var reminderSeconds: Int? { minutes.map { $0 * 60 } }
}

struct DayFormatter: Sendable {
    var timeZone: TimeZone
    func day(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

// MARK: - Link state

public struct LinkRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var reminderId: String
    public var reminderExternalId: String?
    public var thingsId: String
    public var mappingId: String
    public var fingerprint: Fingerprint
    public var lastSynced: Date
    public var copySide: Side?
    public var copiedCompleted: Bool
    public var repeatMode: RepeatLinkMode?
    public var awaitingReplacement: Bool

    public init(id: UUID = UUID(), reminderId: String, reminderExternalId: String? = nil, thingsId: String,
                mappingId: String, fingerprint: Fingerprint, lastSynced: Date = Date(),
                copySide: Side? = nil, copiedCompleted: Bool = false, repeatMode: RepeatLinkMode? = nil,
                awaitingReplacement: Bool = false) {
        self.repeatMode = repeatMode; self.awaitingReplacement = awaitingReplacement
        self.id = id; self.reminderId = reminderId; self.reminderExternalId = reminderExternalId
        self.thingsId = thingsId; self.mappingId = mappingId; self.fingerprint = fingerprint; self.lastSynced = lastSynced
        self.copySide = copySide; self.copiedCompleted = copiedCompleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        reminderId = try c.decode(String.self, forKey: .reminderId)
        reminderExternalId = try c.decodeIfPresent(String.self, forKey: .reminderExternalId)
        thingsId = try c.decode(String.self, forKey: .thingsId)
        mappingId = try c.decode(String.self, forKey: .mappingId)
        fingerprint = try c.decode(Fingerprint.self, forKey: .fingerprint)
        lastSynced = try c.decode(Date.self, forKey: .lastSynced)
        copySide = try c.decodeIfPresent(Side.self, forKey: .copySide)
        copiedCompleted = try c.decodeIfPresent(Bool.self, forKey: .copiedCompleted) ?? false
        repeatMode = try c.decodeIfPresent(RepeatLinkMode.self, forKey: .repeatMode)
        awaitingReplacement = try c.decodeIfPresent(Bool.self, forKey: .awaitingReplacement) ?? false
    }
}

public enum RepeatLinkMode: String, Codable, Hashable, Sendable {
    case template
    case reminderRepeats
}

public struct LinkStore: Codable, Hashable, Sendable {
    public var links: [LinkRecord]
    public var linkedMappings: [String: String]
    public var detachedThingsIds: Set<String>
    public var detachedReminderIds: Set<String>
    public var parkedLinks: [LinkRecord] = []
    public var ownedThings: [OwnedThingsContainer] = []
    public var ownedSections: [OwnedReminderSection] = []
    public var ledgerBackfilled = false
    public var pausedMappings: Set<String> = []

    public init(links: [LinkRecord] = [], linkedMappings: [String: String] = [:],
                detachedThingsIds: Set<String> = [], detachedReminderIds: Set<String> = []) {
        self.links = links; self.linkedMappings = linkedMappings
        self.detachedThingsIds = detachedThingsIds; self.detachedReminderIds = detachedReminderIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        links = try c.decodeIfPresent([LinkRecord].self, forKey: .links) ?? []
        linkedMappings = try c.decodeIfPresent([String: String].self, forKey: .linkedMappings) ?? [:]
        detachedThingsIds = try c.decodeIfPresent(Set<String>.self, forKey: .detachedThingsIds) ?? []
        detachedReminderIds = try c.decodeIfPresent(Set<String>.self, forKey: .detachedReminderIds) ?? []
        parkedLinks = try c.decodeIfPresent([LinkRecord].self, forKey: .parkedLinks) ?? []
        ownedThings = try c.decodeIfPresent([OwnedThingsContainer].self, forKey: .ownedThings) ?? []
        ownedSections = try c.decodeIfPresent([OwnedReminderSection].self, forKey: .ownedSections) ?? []
        ledgerBackfilled = try c.decodeIfPresent(Bool.self, forKey: .ledgerBackfilled) ?? false
        pausedMappings = try c.decodeIfPresent(Set<String>.self, forKey: .pausedMappings) ?? []
    }

    public func count(mappingId: String) -> Int { links.reduce(0) { $0 + ($1.mappingId == mappingId ? 1 : 0) } }
    public var countsByMapping: [String: Int] { Dictionary(grouping: links, by: \.mappingId).mapValues(\.count) }
}
