import Foundation

// MARK: - Calendar date shared by both sides

/// Things stores the day as `sr` (midnight UTC) and the time as `ato` (seconds after local midnight).
public struct DueDate: Codable, Hashable, Sendable {
    public var day: String
    public var minutes: Int?

    public init(day: String, minutes: Int? = nil) {
        self.day = day
        self.minutes = minutes
    }
}

// MARK: - Things

public enum ThingsTaskKind: Int, Codable, Sendable { case todo = 0, project = 1, heading = 2 }
public enum ThingsStatus: Int, Codable, Sendable { case open = 0, canceled = 2, completed = 3 }
public enum ThingsStart: Int, Codable, Sendable { case inbox = 0, anytime = 1, someday = 2 }

public struct ThingsChecklistItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var completed: Bool
    public var index: Double
    public init(id: String, title: String, completed: Bool = false, index: Double = 0) {
        self.id = id; self.title = title; self.completed = completed; self.index = index
    }
}

public struct ThingsChecklistDraft: Codable, Hashable, Sendable {
    public var title: String
    public var completed: Bool
    public init(title: String, completed: Bool = false) { self.title = title; self.completed = completed }
}

public enum ThingsChecklistChange: Codable, Hashable, Sendable {
    case add(title: String, completed: Bool)
    case rename(id: String, title: String)
    case setCompleted(id: String, completed: Bool)
    case delete(id: String)
}

public enum SyncField: String, Codable, Sendable, CaseIterable {
    case title, notes, due, completion
    case placement
    case tags, flagged, rule, url, checklist
}

public struct ThingsTask: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var kind: ThingsTaskKind
    public var title: String
    public var notes: String
    public var status: ThingsStatus
    public var stopDate: Date?
    public var trashed: Bool
    public var start: ThingsStart
    public var startDate: String?
    /// Reminder time as seconds after local midnight (`ato`), if any.
    public var reminderSeconds: Int?
    public var evening: Bool
    public var deadline: String?
    public var projectId: String?
    public var headingId: String?
    public var areaId: String?
    public var tagIds: [String]
    public var creationDate: Date?
    public var modificationDate: Date?
    public var fieldModified: [String: Date]?
    public var isRepeating: Bool
    public var recurrence: RepeatRule?
    public var templateId: String?
    public var nextDay: String?
    public var instanceDay: String?
    public var instancesCreated: Int?
    public var checklist: [ThingsChecklistItem] {
        get { storedChecklist ?? [] }
        set { storedChecklist = newValue.isEmpty ? nil : newValue }
    }
    private var storedChecklist: [ThingsChecklistItem]?

    public init(id: String, kind: ThingsTaskKind = .todo, title: String, notes: String = "", status: ThingsStatus = .open,
                stopDate: Date? = nil, trashed: Bool = false, start: ThingsStart = .anytime, startDate: String? = nil,
                reminderSeconds: Int? = nil, evening: Bool = false, deadline: String? = nil, projectId: String? = nil,
                headingId: String? = nil, areaId: String? = nil, tagIds: [String] = [], creationDate: Date? = nil,
                modificationDate: Date? = nil, isRepeating: Bool = false, recurrence: RepeatRule? = nil,
                templateId: String? = nil, nextDay: String? = nil, instanceDay: String? = nil, instancesCreated: Int? = nil,
                checklist: [ThingsChecklistItem] = []) {
        self.storedChecklist = checklist.isEmpty ? nil : checklist
        self.id = id; self.kind = kind; self.title = title; self.notes = notes; self.status = status
        self.stopDate = stopDate; self.trashed = trashed; self.start = start; self.startDate = startDate
        self.reminderSeconds = reminderSeconds; self.evening = evening; self.deadline = deadline
        self.projectId = projectId; self.headingId = headingId; self.areaId = areaId; self.tagIds = tagIds
        self.creationDate = creationDate; self.modificationDate = modificationDate; self.isRepeating = isRepeating
        self.recurrence = recurrence; self.templateId = templateId; self.nextDay = nextDay
        self.instanceDay = instanceDay; self.instancesCreated = instancesCreated
    }

    public func modified(_ field: SyncField) -> Date? {
        let own: SyncField = field == .flagged ? .tags : field == .url ? .notes : field
        return fieldModified?[own.rawValue] ?? modificationDate ?? creationDate
    }

    public var isTemplate: Bool { isRepeating && templateId == nil }
    public var isOccurrence: Bool { templateId != nil }
}

public struct ThingsArea: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var tagIds: [String]
    public init(id: String, title: String, tagIds: [String] = []) { self.id = id; self.title = title; self.tagIds = tagIds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        tagIds = try c.decodeIfPresent([String].self, forKey: .tagIds) ?? []
    }
}

public struct ThingsTag: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var parentId: String?
    public init(id: String, title: String, parentId: String? = nil) { self.id = id; self.title = title; self.parentId = parentId }
}

public enum ThingsPlacement: Codable, Hashable, Sendable {
    case inbox
    case project(String)
    case area(String)
    case heading(String)
}

public struct ThingsTodoPatch: Codable, Hashable, Sendable {
    public var title: String?
    public var notes: String?
    public var when: DueDate??
    public var completed: Bool?
    public var completionDate: Date?
    public var placement: ThingsPlacement?
    public var addTagIds: [String]?
    public var removeTagIds: [String]?
    public var trashed: Bool?
    public var recurrence: RepeatRule?
    public var templateNext: DueDate?
    public var templateMinutes: Int??
    public var notesBase: String?
    public var checklist: [ThingsChecklistChange]?
    public var deadline: String??
    public var evening: Bool?

    public init(title: String? = nil, notes: String? = nil, when: DueDate?? = nil, completed: Bool? = nil,
                completionDate: Date? = nil, placement: ThingsPlacement? = nil, addTagIds: [String]? = nil,
                removeTagIds: [String]? = nil, trashed: Bool? = nil, recurrence: RepeatRule? = nil,
                templateNext: DueDate? = nil, checklist: [ThingsChecklistChange]? = nil,
                templateMinutes: Int?? = nil, notesBase: String? = nil, deadline: String?? = nil, evening: Bool? = nil) {
        self.deadline = deadline; self.evening = evening
        self.checklist = checklist; self.templateMinutes = templateMinutes; self.notesBase = notesBase
        self.title = title; self.notes = notes; self.when = when; self.completed = completed
        self.completionDate = completionDate; self.placement = placement; self.addTagIds = addTagIds
        self.removeTagIds = removeTagIds; self.trashed = trashed; self.recurrence = recurrence
        self.templateNext = templateNext
    }

    public var isEmpty: Bool {
        title == nil && notes == nil && when == nil && completed == nil && placement == nil
            && addTagIds == nil && removeTagIds == nil && trashed == nil && recurrence == nil && templateNext == nil
            && templateMinutes == nil && (checklist?.isEmpty ?? true) && deadline == nil && evening == nil
    }
}

public struct ThingsTodoDraft: Codable, Hashable, Sendable {
    public var title: String
    public var notes: String
    public var when: DueDate?
    public var completed: Bool
    public var completionDate: Date?
    public var placement: ThingsPlacement
    public var tagIds: [String]
    public var recurrence: RepeatRule?
    public var checklist: [ThingsChecklistDraft]
    public var someday: Bool
    public var deadline: String?
    public var evening: Bool

    public init(title: String, notes: String = "", when: DueDate? = nil, completed: Bool = false,
                completionDate: Date? = nil, placement: ThingsPlacement = .inbox, tagIds: [String] = [],
                recurrence: RepeatRule? = nil, checklist: [ThingsChecklistDraft] = [], someday: Bool = false,
                deadline: String? = nil, evening: Bool = false) {
        self.deadline = deadline; self.evening = evening
        self.checklist = checklist; self.someday = someday
        self.title = title; self.notes = notes; self.when = when; self.completed = completed
        self.completionDate = completionDate; self.placement = placement; self.tagIds = tagIds
        self.recurrence = recurrence
    }
}

public struct ThingsSnapshot: Sendable {
    public var tasks: [String: ThingsTask]
    public var areas: [String: ThingsArea]
    public var tags: [String: ThingsTag]
    public var removedTemplates: [String: String]
    public init(tasks: [String: ThingsTask] = [:], areas: [String: ThingsArea] = [:], tags: [String: ThingsTag] = [:],
                removedTemplates: [String: String] = [:]) {
        self.tasks = tasks; self.areas = areas; self.tags = tags; self.removedTemplates = removedTemplates
    }
    public var projects: [ThingsTask] { tasks.values.filter { $0.kind == .project && !$0.trashed } }
    public var headings: [ThingsTask] { tasks.values.filter { $0.kind == .heading && !$0.trashed } }
}

public struct ThingsRefreshResult: Sendable {
    public var snapshot: ThingsSnapshot
    public var changedTaskIds: Set<String>
    public var fullReload: Bool
    public init(snapshot: ThingsSnapshot, changedTaskIds: Set<String>, fullReload: Bool) {
        self.snapshot = snapshot; self.changedTaskIds = changedTaskIds; self.fullReload = fullReload
    }
}

public struct ThingsStopResult: Hashable, Sendable {
    public var todoId: String
    public var checklistIds: [String: String]
    public init(todoId: String, checklistIds: [String: String] = [:]) { self.todoId = todoId; self.checklistIds = checklistIds }
}

public protocol ThingsBackend: Sendable {
    func refresh() async throws -> ThingsRefreshResult
    func createTodo(_ draft: ThingsTodoDraft) async throws -> String
    func updateTodo(id: String, patch: ThingsTodoPatch) async throws
    func stopRepeating(templateId: String) async throws -> ThingsStopResult
    func createProject(title: String, areaId: String?) async throws -> String
    func createHeading(title: String, projectId: String) async throws -> String
    func createArea(title: String) async throws -> String
    func createTag(title: String, parentId: String?) async throws -> String
    func deleteArea(id: String) async throws
    func deleteTag(id: String) async throws
}

// MARK: - Reminders

public struct ReminderList: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var colorHex: String?
    public var sourceTitle: String?
    public var allowsModifications: Bool
    public var isGroceries: Bool
    public init(id: String, title: String, colorHex: String? = nil, sourceTitle: String? = nil, allowsModifications: Bool = true,
                isGroceries: Bool = false) {
        self.id = id; self.title = title; self.colorHex = colorHex; self.sourceTitle = sourceTitle
        self.allowsModifications = allowsModifications; self.isGroceries = isGroceries
    }
}

public struct ReminderSubtask: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var completed: Bool
    public init(id: String, title: String, completed: Bool = false) { self.id = id; self.title = title; self.completed = completed }
}

public struct ReminderItem: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var externalId: String?
    public var listId: String
    public var title: String
    public var notes: String
    public var due: DueDate?
    public var completed: Bool
    public var completionDate: Date?
    public var lastModified: Date?
    public var fieldModified: [String: Date]?
    public var isRepeating: Bool
    public var recurrence: RepeatRule?
    public var section: String?
    public var url: String?
    public var tags: [String] {
        get { storedTags ?? [] }
        set { storedTags = newValue.isEmpty ? nil : newValue }
    }
    public var flagged: Bool {
        get { storedFlagged ?? false }
        set { storedFlagged = newValue ? true : nil }
    }
    public var subtasks: [ReminderSubtask] {
        get { storedSubtasks ?? [] }
        set { storedSubtasks = newValue.isEmpty ? nil : newValue }
    }
    private var storedTags: [String]?
    private var storedFlagged: Bool?
    private var storedSubtasks: [ReminderSubtask]?
    public var priority: ReminderPriority {
        get { storedPriority ?? .none }
        set { storedPriority = newValue == .none ? nil : newValue }
    }
    private var storedPriority: ReminderPriority?
    public var parentId: String?
    public init(id: String, externalId: String? = nil, listId: String, title: String, notes: String = "",
                due: DueDate? = nil, completed: Bool = false, completionDate: Date? = nil,
                lastModified: Date? = nil, isRepeating: Bool = false, section: String? = nil,
                recurrence: RepeatRule? = nil, url: String? = nil, tags: [String] = [], flagged: Bool = false,
                subtasks: [ReminderSubtask] = [], parentId: String? = nil, priority: ReminderPriority = .none) {
        self.url = url; self.parentId = parentId; self.storedPriority = priority == .none ? nil : priority
        self.storedTags = tags.isEmpty ? nil : tags; self.storedFlagged = flagged ? true : nil
        self.storedSubtasks = subtasks.isEmpty ? nil : subtasks
        self.recurrence = recurrence
        self.id = id; self.externalId = externalId; self.listId = listId; self.title = title; self.notes = notes
        self.due = due; self.completed = completed; self.completionDate = completionDate
        self.lastModified = lastModified; self.isRepeating = isRepeating; self.section = section
    }

    public func modified(_ field: SyncField) -> Date? { fieldModified?[field.rawValue] ?? lastModified }
}

public enum ReminderPriority: String, Codable, CaseIterable, Sendable { case none, low, medium, high }

public struct ReminderPatch: Codable, Hashable, Sendable {
    public var title: String?
    public var notes: String?
    public var due: DueDate??
    public var completed: Bool?
    public var completionDate: Date?
    public var listId: String?
    /// `.some(nil)` asks to remove the reminder from its section, which RemCTL 2.5.0 cannot do.
    public var section: String??
    public var recurrence: RepeatRule??
    public var url: String?
    public var flagged: Bool?
    public var tags: [String]?
    public var addSubtasks: [String]?
    public var priority: ReminderPriority?
    /// "me"); `.some(nil)` clears the assignment (`--private --unassign`). RemCTL cannot read an assignment back.
    public var assignee: String??
    public init(title: String? = nil, notes: String? = nil, due: DueDate?? = nil, completed: Bool? = nil,
                completionDate: Date? = nil, listId: String? = nil, section: String?? = nil, recurrence: RepeatRule?? = nil,
                url: String? = nil, flagged: Bool? = nil, tags: [String]? = nil, addSubtasks: [String]? = nil,
                priority: ReminderPriority? = nil, assignee: String?? = nil) {
        self.priority = priority; self.assignee = assignee
        self.url = url; self.flagged = flagged; self.tags = tags; self.addSubtasks = addSubtasks
        self.title = title; self.notes = notes; self.due = due; self.completed = completed
        self.completionDate = completionDate; self.listId = listId; self.section = section; self.recurrence = recurrence
    }
    public var isEmpty: Bool {
        title == nil && notes == nil && due == nil && completed == nil && listId == nil && section == nil && recurrence == nil
            && url == nil && flagged == nil && tags == nil && (addSubtasks?.isEmpty ?? true) && priority == nil && assignee == nil
    }
}

public enum RemindersAccess: String, Codable, Sendable { case notDetermined, granted, denied }

public protocol RemindersBackend: Sendable {
    func access() async -> RemindersAccess
    func requestAccess() async throws -> RemindersAccess
    func lists() async throws -> [ReminderList]
    func reminders(inLists listIds: [String]) async throws -> [ReminderItem]
    func create(title: String, notes: String, due: DueDate?, completed: Bool, completionDate: Date?, listId: String,
                section: String?, recurrence: RepeatRule?) async throws -> ReminderItem
    func update(id: String, patch: ReminderPatch) async throws -> ReminderItem
    func delete(id: String) async throws
    func changes() -> AsyncStream<Void>
    func takeCreatedSections() async -> [CreatedReminderSection]
    func deleteSection(name: String, listId: String) async throws
}

public struct CreatedReminderSection: Hashable, Sendable {
    public var listId: String
    public var name: String
    public init(listId: String, name: String) { self.listId = listId; self.name = name }
}

extension RemindersBackend {
    public func create(title: String, notes: String, due: DueDate?, completed: Bool, completionDate: Date?, listId: String,
                       section: String?) async throws -> ReminderItem {
        try await create(title: title, notes: notes, due: due, completed: completed, completionDate: completionDate,
                         listId: listId, section: section, recurrence: nil)
    }
    public func takeCreatedSections() async -> [CreatedReminderSection] { [] }
    public func deleteSection(name: String, listId: String) async throws {}
}

// MARK: - Configuration

public enum MappingMode: String, Codable, CaseIterable, Sendable {
    case project
    case area
    case tag
    case heading
}

public enum SyncDirection: String, Codable, CaseIterable, Sendable {
    case twoWay, remindersToThings, thingsToReminders

    public var source: Side? {
        switch self {
        case .twoWay: return nil
        case .remindersToThings: return .reminders
        case .thingsToReminders: return .things
        }
    }
}

public enum UndatedArrival: String, Codable, CaseIterable, Sendable {
    case anytime
    case someday
    case today
}

public enum DueTarget: String, Codable, CaseIterable, Sendable {
    case when
    case deadline
}

public enum CanceledOutcome: String, Codable, CaseIterable, Sendable {
    case completed
    case deleted
}

public struct ListMapping: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var listTitle: String
    public var enabled: Bool
    public var mode: MappingMode
    public var targetId: String?
    public var targetTitle: String
    public var projectAreaId: String?
    public var awaitingTarget: Bool
    public var parentProjectId: String?
    public var syncSections: Bool
    public var direction: SyncDirection
    public var paused: Bool
    public var propagateDeletes: Bool?
    public var undatedArriveAs: UndatedArrival
    public var alwaysTag: String?
    public var includeCompletedOnFirstLink: Bool?
    public var syncChecklists: Bool?
    public var dueMapsTo: DueTarget
    public var eveningFromHour: Int?
    public var canceledBecomes: CanceledOutcome
    public var syncSomeday: Bool
    /// assigns its reminder to that sharee. One way only: RemCTL cannot read an assignment. Empty for off.
    public var assigneeTags: [String: String]
    public var sectionsAsProjects: Bool

    public init(id: String, listTitle: String, enabled: Bool = true, mode: MappingMode = .project,
                targetId: String? = nil, targetTitle: String, projectAreaId: String? = nil, awaitingTarget: Bool = false,
                parentProjectId: String? = nil, syncSections: Bool = true, direction: SyncDirection = .twoWay,
                paused: Bool = false, propagateDeletes: Bool? = nil, undatedArriveAs: UndatedArrival = .anytime,
                alwaysTag: String? = nil, includeCompletedOnFirstLink: Bool? = nil, syncChecklists: Bool? = nil,
                dueMapsTo: DueTarget = .when, eveningFromHour: Int? = nil, canceledBecomes: CanceledOutcome = .completed,
                syncSomeday: Bool = true, assigneeTags: [String: String] = [:], sectionsAsProjects: Bool = false) {
        self.assigneeTags = assigneeTags; self.sectionsAsProjects = sectionsAsProjects
        self.dueMapsTo = dueMapsTo; self.eveningFromHour = eveningFromHour
        self.canceledBecomes = canceledBecomes; self.syncSomeday = syncSomeday
        self.id = id; self.listTitle = listTitle; self.enabled = enabled; self.mode = mode
        self.targetId = targetId; self.targetTitle = targetTitle; self.projectAreaId = projectAreaId
        self.awaitingTarget = awaitingTarget; self.parentProjectId = parentProjectId; self.syncSections = syncSections
        self.direction = direction; self.paused = paused; self.propagateDeletes = propagateDeletes
        self.undatedArriveAs = undatedArriveAs; self.alwaysTag = alwaysTag
        self.includeCompletedOnFirstLink = includeCompletedOnFirstLink; self.syncChecklists = syncChecklists
    }

    private enum CodingKeys: String, CodingKey {
        case id, listTitle, enabled, mode, targetId, targetTitle, projectAreaId, awaitingTarget, parentProjectId, syncSections
        case direction, paused, propagateDeletes, undatedArriveAs, alwaysTag, includeCompletedOnFirstLink, syncChecklists
        case dueMapsTo, eveningFromHour, canceledBecomes, syncSomeday, assigneeTags, sectionsAsProjects
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        listTitle = try c.decode(String.self, forKey: .listTitle)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        mode = try c.decodeIfPresent(MappingMode.self, forKey: .mode) ?? .project
        targetId = try c.decodeIfPresent(String.self, forKey: .targetId)
        targetTitle = try c.decodeIfPresent(String.self, forKey: .targetTitle) ?? listTitle
        projectAreaId = try c.decodeIfPresent(String.self, forKey: .projectAreaId)
        awaitingTarget = try c.decodeIfPresent(Bool.self, forKey: .awaitingTarget) ?? false
        parentProjectId = try c.decodeIfPresent(String.self, forKey: .parentProjectId)
        syncSections = try c.decodeIfPresent(Bool.self, forKey: .syncSections) ?? true
        direction = try c.decodeIfPresent(SyncDirection.self, forKey: .direction) ?? .twoWay
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        propagateDeletes = try c.decodeIfPresent(Bool.self, forKey: .propagateDeletes)
        undatedArriveAs = try c.decodeIfPresent(UndatedArrival.self, forKey: .undatedArriveAs) ?? .anytime
        alwaysTag = try c.decodeIfPresent(String.self, forKey: .alwaysTag)
        includeCompletedOnFirstLink = try c.decodeIfPresent(Bool.self, forKey: .includeCompletedOnFirstLink)
        syncChecklists = try c.decodeIfPresent(Bool.self, forKey: .syncChecklists)
        dueMapsTo = try c.decodeIfPresent(DueTarget.self, forKey: .dueMapsTo) ?? .when
        eveningFromHour = try c.decodeIfPresent(Int.self, forKey: .eveningFromHour)
        canceledBecomes = try c.decodeIfPresent(CanceledOutcome.self, forKey: .canceledBecomes) ?? .completed
        syncSomeday = try c.decodeIfPresent(Bool.self, forKey: .syncSomeday) ?? true
        assigneeTags = try c.decodeIfPresent([String: String].self, forKey: .assigneeTags) ?? [:]
        sectionsAsProjects = try c.decodeIfPresent(Bool.self, forKey: .sectionsAsProjects) ?? false
    }

    public var eveningFromMinutes: Int? {
        guard let hour = eveningFromHour, (0...23).contains(hour) else { return nil }
        return hour * 60
    }

    public var mirrorsSections: Bool { (mode == .project && syncSections) || sectionsAreProjects }
    public var sectionsAreProjects: Bool { mode == .area && sectionsAsProjects }

    public var isLive: Bool { enabled && !paused && !awaitingTarget }
}

public struct SyncConfig: Codable, Hashable, Sendable {
    public var mappings: [ListMapping]
    public var pollSeconds: Int
    public var reconcileMinutes: Int
    public var includeCompletedOnFirstLink: Bool
    public var propagateDeletes: Bool
    public var remindersPollSeconds: Int
    public var remctlPath: String?
    public var flaggedTagTitle: String
    public var syncChecklists: Bool
    public var priorityTag: String?
    public var createMissingTags: Bool

    public init(mappings: [ListMapping] = [], pollSeconds: Int = 15, reconcileMinutes: Int = 10,
                includeCompletedOnFirstLink: Bool = false, propagateDeletes: Bool = true,
                remindersPollSeconds: Int = 10, remctlPath: String? = nil,
                flaggedTagTitle: String = "Important", syncChecklists: Bool = true,
                priorityTag: String? = nil, createMissingTags: Bool = false) {
        self.priorityTag = priorityTag; self.createMissingTags = createMissingTags
        self.flaggedTagTitle = flaggedTagTitle; self.syncChecklists = syncChecklists
        self.mappings = mappings; self.pollSeconds = pollSeconds; self.reconcileMinutes = reconcileMinutes
        self.includeCompletedOnFirstLink = includeCompletedOnFirstLink; self.propagateDeletes = propagateDeletes
        self.remindersPollSeconds = remindersPollSeconds; self.remctlPath = remctlPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mappings = try c.decodeIfPresent([ListMapping].self, forKey: .mappings) ?? []
        pollSeconds = try c.decodeIfPresent(Int.self, forKey: .pollSeconds) ?? 15
        reconcileMinutes = try c.decodeIfPresent(Int.self, forKey: .reconcileMinutes) ?? 10
        includeCompletedOnFirstLink = try c.decodeIfPresent(Bool.self, forKey: .includeCompletedOnFirstLink) ?? false
        propagateDeletes = try c.decodeIfPresent(Bool.self, forKey: .propagateDeletes) ?? true
        remindersPollSeconds = try c.decodeIfPresent(Int.self, forKey: .remindersPollSeconds) ?? 10
        remctlPath = try c.decodeIfPresent(String.self, forKey: .remctlPath)
        flaggedTagTitle = try c.decodeIfPresent(String.self, forKey: .flaggedTagTitle) ?? "Important"
        syncChecklists = try c.decodeIfPresent(Bool.self, forKey: .syncChecklists) ?? true
        priorityTag = try c.decodeIfPresent(String.self, forKey: .priorityTag)
        createMissingTags = try c.decodeIfPresent(Bool.self, forKey: .createMissingTags) ?? false
    }
}

// MARK: - Activity log

public struct SyncLogEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Level: String, Codable, Sendable { case info, change, warning, error }
    public var id: UUID
    public var date: Date
    public var level: Level
    public var message: String
    public init(id: UUID = UUID(), date: Date = Date(), level: Level, message: String) {
        self.id = id; self.date = date; self.level = level; self.message = message
    }
}
