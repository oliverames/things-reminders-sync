import Foundation

public enum OverrideChoice: String, CaseIterable, Sendable, Identifiable {
    case global, on, off

    public var id: String { rawValue }

    public init(_ value: Bool?) {
        switch value {
        case nil: self = .global
        case true?: self = .on
        case false?: self = .off
        }
    }

    public var value: Bool? {
        switch self {
        case .global: return nil
        case .on: return true
        case .off: return false
        }
    }
}

public enum ListPreference: Sendable, CaseIterable {
    case undatedArriveAs, alwaysTag, eveningFromHour, canceledBecomes, assigneeTags, sectionsAsProjects
}

extension ListMapping {
    public var effectiveAlwaysTag: String? {
        guard let tag = alwaysTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else { return nil }
        return tag
    }

    public var hasCustomPreferences: Bool {
        direction != .twoWay || propagateDeletes != nil || undatedArriveAs != .anytime || effectiveAlwaysTag != nil
            || includeCompletedOnFirstLink != nil || syncChecklists != nil || dueMapsTo != .when
            || eveningFromMinutes != nil || canceledBecomes != .completed || !syncSomeday || !assigneeTags.isEmpty
            || sectionsAreProjects
    }

    public func reasonIgnored(_ preference: ListPreference, deletesPropagate: Bool) -> String? {
        switch preference {
        case .undatedArriveAs:
            return direction == .thingsToReminders
                ? "Not used: this list syncs from Things only, so the app creates no to-dos." : nil
        case .alwaysTag:
            return direction == .thingsToReminders
                ? "Not used: this list syncs from Things only, so the app writes nothing to Things." : nil
        case .eveningFromHour:
            if dueMapsTo == .deadline { return "Not used while due dates map to deadlines." }
            return direction == .thingsToReminders
                ? "Not used: this list syncs from Things only, so the app moves no to-dos." : nil
        case .canceledBecomes:
            if direction == .remindersToThings {
                return "Not used: this list syncs from Reminders only, so the app writes nothing to Reminders."
            }
            return (propagateDeletes ?? deletesPropagate)
                ? nil : "Deleting needs deletes to be passed on for this list. Until then the reminder is completed."
        case .assigneeTags:
            return direction == .remindersToThings
                ? "Not used: this list syncs from Reminders only, so the app writes nothing to Reminders." : nil
        case .sectionsAsProjects:
            return mode == .area ? nil : "Only for lists mirrored as a Things area."
        }
    }
}

extension SyncConfig {
    public var effectiveFlaggedTag: String? {
        let title = flaggedTagTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    public var effectivePriorityTag: String? {
        guard let title = priorityTag?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }

    public var priorityTagClashesWithFlag: Bool {
        guard let priority = effectivePriorityTag else { return false }
        return priority == effectiveFlaggedTag
    }
}

public struct TagMenu: Hashable, Sendable {
    public var titles: [String]
    public var missing: String?

    public init(known: [String], current: String?) {
        var seen = Set<String>()
        titles = known.filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let wanted = current?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        missing = wanted.isEmpty || seen.contains(wanted) ? nil : wanted
    }
}

public struct AssigneeTagRow: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var sharee: String
    public var tag: String

    public init(id: UUID = UUID(), sharee: String = "", tag: String = "") {
        self.id = id; self.sharee = sharee; self.tag = tag
    }

    public var isComplete: Bool {
        !sharee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !tag.isEmpty
    }

    public static func rows(from assigneeTags: [String: String]) -> [AssigneeTagRow] {
        assigneeTags.keys.sorted().map { AssigneeTagRow(sharee: $0, tag: assigneeTags[$0] ?? "") }
    }

    public static func assigneeTags(from rows: [AssigneeTagRow]) -> [String: String] {
        var result: [String: String] = [:]
        for row in rows where row.isComplete {
            let sharee = row.sharee.trimmingCharacters(in: .whitespacesAndNewlines)
            if result[sharee] == nil { result[sharee] = row.tag }
        }
        return result
    }
}
