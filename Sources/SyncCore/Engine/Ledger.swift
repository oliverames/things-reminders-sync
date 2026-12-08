import Foundation

public enum Side: String, Codable, Hashable, Sendable { case reminders, things }

public struct OwnedThingsContainer: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case project, area, tag, heading }
    public var id: String
    public var kind: Kind
    public var mappingId: String
    public var title: String
    public var created: Date
    public init(id: String, kind: Kind, mappingId: String, title: String, created: Date = Date()) {
        self.id = id; self.kind = kind; self.mappingId = mappingId; self.title = title; self.created = created
    }
}

public struct OwnedReminderSection: Codable, Hashable, Sendable {
    public var listId: String
    public var name: String
    public var created: Date
    public init(listId: String, name: String, created: Date = Date()) {
        self.listId = listId; self.name = name; self.created = created
    }
    func matches(listId: String, name other: String) -> Bool {
        listId == self.listId && Fingerprint.groupKey(name) == Fingerprint.groupKey(other)
    }
}

extension OwnedThingsContainer.Kind {
    init(_ mode: MappingMode) {
        switch mode {
        case .project: self = .project
        case .area: self = .area
        case .tag: self = .tag
        case .heading: self = .heading
        }
    }
}

func taskMatches(_ task: ThingsTask, _ m: ListMapping, in snapshot: ThingsSnapshot) -> Bool {
    guard let target = m.targetId else { return false }
    switch m.mode {
    case .project:
        if task.projectId == target { return true }
        if let h = task.headingId, let heading = snapshot.tasks[h], heading.projectId == target { return true }
        return false
    case .area:
        if task.areaId == target && task.projectId == nil && task.headingId == nil { return true }
        guard m.sectionsAsProjects, let pid = task.projectId ?? task.headingId.flatMap({ snapshot.tasks[$0]?.projectId }),
              let project = snapshot.tasks[pid] else { return false }
        return project.kind == .project && !project.trashed && project.areaId == target
    case .tag: return task.tagIds.contains(target)
    case .heading: return task.headingId == target
    }
}

extension ThingsSnapshot {
    func isEmpty(_ kind: OwnedThingsContainer.Kind, id: String, ignoring gone: Set<String> = []) -> Bool {
        let live = tasks.values.filter { !$0.trashed && !gone.contains($0.id) }
        switch kind {
        case .project:
            return !live.contains { t in
                guard t.kind == .todo else { return false }
                if t.projectId == id { return true }
                if let h = t.headingId, tasks[h]?.projectId == id { return true }
                return false
            }
        case .area:
            return !tasks.values.contains { !gone.contains($0.id) && ($0.kind == .todo || $0.kind == .project) && $0.areaId == id }
        case .tag:
            return !tasks.values.contains { !gone.contains($0.id) && $0.tagIds.contains(id) }
                && !tags.values.contains { $0.parentId == id } && !areas.values.contains { $0.tagIds.contains(id) }
        case .heading:
            return !live.contains { $0.kind == .todo && $0.headingId == id }
        }
    }

    func exists(_ kind: OwnedThingsContainer.Kind, id: String) -> Bool {
        switch kind {
        case .project: return tasks[id].map { $0.kind == .project && !$0.trashed } ?? false
        case .heading: return tasks[id].map { $0.kind == .heading && !$0.trashed } ?? false
        case .area: return areas[id] != nil
        case .tag: return tags[id] != nil
        }
    }
}

extension SyncConfig {
    var watchedListIds: [String] { mappings.filter { $0.enabled && !$0.paused }.map(\.id) }
    var sectionListIds: [String] { mappings.filter { $0.isLive && $0.mirrorsSections }.map(\.id) }
    var pausedListIds: Set<String> { Set(mappings.filter(\.paused).map(\.id)) }

    func targetIds(excluding mappingId: String? = nil) -> Set<String> {
        var ids = Set<String>()
        for m in mappings where m.id != mappingId {
            if let t = m.targetId { ids.insert(t) }
            if let p = m.parentProjectId { ids.insert(p) }
        }
        return ids
    }
}

extension ThingsSnapshot {
    func displayTitle(_ kind: OwnedThingsContainer.Kind, id: String) -> String? {
        switch kind {
        case .project, .heading: return tasks[id]?.title
        case .area: return areas[id]?.title
        case .tag: return tags[id]?.title
        }
    }

    mutating func markRemoved(_ kind: OwnedThingsContainer.Kind, id: String) {
        switch kind {
        case .project, .heading: tasks[id]?.trashed = true
        case .area: areas[id] = nil
        case .tag: tags[id] = nil
        }
    }
}

extension ThingsBackend {
    func removeContainer(_ c: OwnedThingsContainer) async throws {
        switch c.kind {
        case .project, .heading: try await updateTodo(id: c.id, patch: ThingsTodoPatch(trashed: true))
        case .area: try await deleteArea(id: c.id)
        case .tag: try await deleteTag(id: c.id)
        }
    }
}
