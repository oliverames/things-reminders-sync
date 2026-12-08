import Foundation

extension SyncPass {
    func wantedAssignee(_ task: ThingsTask, _ m: ListMapping) -> (sharee: String?, several: Bool) {
        let carried = Set(task.tagIds.compactMap { snapshot.tags[$0]?.title }.map(TagEnvironment.key))
        let matches = m.assigneeTags.keys.sorted().filter { carried.contains(TagEnvironment.key(m.assigneeTags[$0] ?? "")) }
        return (matches.first, matches.count > 1)
    }

    func syncAssignee(base: Fingerprint, fingerprint fp: inout Fingerprint, reminderId: String, reminder: ReminderItem,
                      task: ThingsTask, mapping m: ListMapping?) async {
        fp.assignee = base.assignee
        fp.assigneeFailed = base.assigneeFailed
        guard let m, !m.assigneeTags.isEmpty, m.direction.source != .reminders,
              !reminder.completed, task.status == .open else { return }
        let (wanted, several) = wantedAssignee(task, m)
        if wanted == base.assignee { fp.assigneeFailed = nil; return }
        let attempt = task.tagIds.sorted().joined(separator: ",") + "\u{1F}" + (wanted ?? "")
        if base.assigneeFailed == attempt { return }
        if several, let wanted {
            log(.info, "\"\(task.title)\" carries more than one assignee tag; assigning to \(wanted), the first in key order")
        }
        do {
            _ = try await reminders.update(id: reminderId, patch: ReminderPatch(assignee: .some(wanted)))
            fp.assignee = wanted
            fp.assigneeFailed = nil
            report.updatedInReminders += 1
            log(.change, wanted.map { "Assigned reminder \"\(reminder.title)\" to \($0)" } ?? "Cleared the assignment of reminder \"\(reminder.title)\"")
        } catch {
            fp.assigneeFailed = attempt
            log(.warning, "Could not \(wanted == nil ? "clear" : "set") the assignment of \"\(reminder.title)\" (is the list shared?): \(error.localizedDescription)")
        }
    }
}
