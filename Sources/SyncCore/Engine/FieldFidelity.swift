import Foundation

// MARK: - Notes and link rendering

enum NotesLink {
    static func clean(_ url: String?) -> String? {
        guard let t = url?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    static func render(thingsNotes: String, existingURL: String?) -> (notes: String, url: String?) {
        let (body, trail) = NoteFormatting.splitTrailingURL(thingsNotes, known: existingURL)
        guard let trail else { return (NoteFormatting.plainText(fromMarkdown: thingsNotes), existingURL) }
        if existingURL == nil || existingURL == trail { return (NoteFormatting.plainText(fromMarkdown: body), trail) }
        return (NoteFormatting.plainText(fromMarkdown: thingsNotes), existingURL)
    }

    static func thingsNotes(notes: String, url: String?) -> String {
        guard let url else { return notes.trimmingCharacters(in: .whitespacesAndNewlines) }
        return NoteFormatting.appendingURL(url, to: notes)
    }

    static func replacingTrailingURL(in notes: String, old: String?, new: String?) -> String {
        var base = notes
        let (body, trail) = NoteFormatting.splitTrailingURL(notes, known: old)
        if let trail, let old, trail == old { base = body }
        guard let new else { return base }
        return NoteFormatting.appendingURL(new, to: base)
    }
}

struct NotesOutcome {
    var thingsNotes: String?
    var reminderNotes: String?
    var reminderURL: String?
    var fpNotes: String
    var fpRemindersNotes: String
    var fpURL: String?
    var conflict = false
}

struct FlagOutcome {
    var reminderFlag: Bool?
    var thingsTag: Bool?
    var fp: Bool?
}

struct TagOutcome {
    var reminderTags: [String]?
    var thingsAdd: [String] = []
    var thingsRemove: [String] = []
    var fp: [String]
}

enum SubtaskOp: Sendable, Equatable {
    case setCompleted(id: String, done: Bool)
    case delete(id: String)
}

struct ChecklistOutcome {
    var addSubtasks: [String] = []
    var subtaskOps: [SubtaskOp] = []
    var thingsChanges: [ThingsChecklistChange] = []
    var fp: [Fingerprint.ChecklistEntry]
    var touched: Set<String> = []
}

struct TagEnvironment {
    var flaggedId: String?
    var priorityId: String?
    var idByKey: [String: String] = [:]
    var titleByKey: [String: String] = [:]
    var idByTitle: [String: String] = [:]

    static func key(_ title: String) -> String { reminderForm(title).lowercased() }

    static func reminderForm(_ title: String) -> String {
        var scalars = title.unicodeScalars.filter { !$0.properties.isWhitespace }[...]
        while scalars.first == "#" { scalars = scalars.dropFirst() }
        return String(String.UnicodeScalarView(scalars))
    }

    static func reminderTags(_ titles: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for form in titles.map(reminderForm) where !form.isEmpty && seen.insert(form.lowercased()).inserted { out.append(form) }
        return out
    }

    func id(forKey key: String, reminderTags: [String]) -> String? {
        for name in reminderTags where TagEnvironment.key(name) == key {
            if let id = idByTitle[TagEnvironment.reminderForm(name)] ?? idByTitle[name] { return id }
        }
        return idByKey[key]
    }
}

func checklistKey(_ title: String) -> String { Fingerprint.normalize(title).lowercased() }

extension SyncPass {
    // MARK: Environment

    func buildTagEnvironment() {
        var env = TagEnvironment()
        let wanted = config.flaggedTagTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let sorted = snapshot.tags.values.sorted { $0.id < $1.id }
        if !wanted.isEmpty { env.flaggedId = sorted.first { $0.title == wanted }?.id }
        var excluded: Set<String> = Set(config.mappings.filter { $0.mode == .tag }.compactMap(\.targetId))
        if let f = env.flaggedId { excluded.insert(f) }
        let priority = (config.priorityTag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !priority.isEmpty {
            var why: String?
            if priority == wanted { why = "`priorityTag` and `flaggedTagTitle` name the same tag, \"\(priority)\"" }
            else if let tag = sorted.first(where: { $0.title == priority }) {
                if excluded.contains(tag.id) { why = "a list already syncs to the tag \"\(priority)\"" }
                else { env.priorityId = tag.id; excluded.insert(tag.id) }
            } else { why = "Things has no tag titled \"\(priority)\" (this app never creates one)" }
            if let why, isFull { log(.info, "Priority is not synced: \(why)") }
        }
        for m in config.mappings {
            guard let wanted = m.alwaysTag?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty else { continue }
            guard let tag = sorted.first(where: { $0.title == wanted }) ?? sorted.first(where: { $0.title.lowercased() == wanted.lowercased() }) else {
                if isFull, activeById[m.id] != nil {
                    log(.info, "\"\(m.listTitle)\": no tag is added to its to-dos, because Things has no tag titled \"\(wanted)\" (this app never creates one)")
                }
                continue
            }
            excluded.insert(tag.id)
            if m.direction != .thingsToReminders { alwaysTagIds[m.id] = tag.id }
        }
        // RemCTL's `set_tags` takes one comma-separated string, so a title with a comma cannot be written to Reminders.
        var shared: [String: [String]] = [:]
        for tag in sorted.sorted(by: { ($0.title, $0.id) < ($1.title, $1.id) })
        where !excluded.contains(tag.id) && !tag.title.contains(",") {
            let key = TagEnvironment.key(tag.title)
            guard !key.isEmpty else { continue }
            if env.idByTitle[tag.title] == nil { env.idByTitle[tag.title] = tag.id; shared[key, default: []].append(tag.title) }
            if env.idByKey[key] == nil { env.idByKey[key] = tag.id; env.titleByKey[key] = tag.title }
        }
        for (_, titles) in shared.sorted(by: { $0.key < $1.key }) where titles.count > 1 && isFull {
            let names = titles.map { "\"\($0)\"" }.joined(separator: ", ")
            log(.info, "The Things tags \(names) are the same tag in Reminders (tags there have no spaces and ignore case). A reminder tag means the one with exactly its title, otherwise \"\(titles[0])\"")
        }
        tagEnv = env
        if isFull, env.flaggedId == nil {
            log(.info, "Flags are not synced: Things has no tag titled \"\(wanted)\" (this app never creates one; set the tag title in the config)")
        }
    }

    func createMissingTags() async {
        guard config.createMissingTags, isFull || remindersChanged else { return }
        let key = TagEnvironment.key
        var taken = Set(snapshot.tags.values.map { key($0.title) })
        for title in [config.flaggedTagTitle, config.priorityTag ?? ""] + config.mappings.compactMap(\.alwaysTag) {
            taken.insert(key(Fingerprint.normalize(title)))
        }
        var linkedThrough: [String: String] = [:]
        for link in store.links { linkedThrough[link.reminderId] = link.mappingId }
        var wanted: [String: (title: String, mappingId: String)] = [:]
        for r in remindersById.values.sorted(by: { $0.id < $1.id }) where !r.tags.isEmpty {
            let mappingId: String
            if let linked = linkedThrough[r.id] { mappingId = linked }
            else if !r.completed, !store.detachedReminderIds.contains(r.id), !Fingerprint.normalize(r.title).isEmpty { mappingId = r.listId }
            else { continue }
            guard let m = activeById[mappingId], m.direction != .thingsToReminders else { continue }
            for name in r.tags {
                let title = TagEnvironment.reminderForm(Fingerprint.normalize(name)), k = key(title)
                guard !title.isEmpty, !title.contains(","), !taken.contains(k), wanted[k] == nil else { continue }
                wanted[k] = (title, m.id)
            }
        }
        for (k, tag) in wanted.sorted(by: { $0.key < $1.key }) {
            do {
                let id = try await things.createTag(title: tag.title, parentId: nil)
                snapshot.tags[id] = ThingsTag(id: id, title: tag.title)
                tagEnv.idByKey[k] = id; tagEnv.titleByKey[k] = tag.title; tagEnv.idByTitle[tag.title] = id
                store.ownedThings.append(OwnedThingsContainer(id: id, kind: .tag, mappingId: tag.mappingId, title: tag.title))
                log(.change, "Created the Things tag \"\(tag.title)\" for a reminder tag")
            } catch {
                log(.warning, "Could not create the Things tag \"\(tag.title)\": \(error.localizedDescription)")
            }
        }
    }

    func thingsTagKeys(_ t: ThingsTask) -> Set<String> {
        Set(t.tagIds.compactMap { snapshot.tags[$0]?.title }.map(TagEnvironment.key).filter { tagEnv.idByKey[$0] != nil })
    }

    // MARK: Notes

    func decideNotesOneWay(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, source: Side) -> NotesOutcome {
        let tn = Fingerprint.normalize(t.notes), nn = Fingerprint.normalize(r.notes)
        let u = NotesLink.clean(r.url)
        func toReminders() -> NotesOutcome {
            let (rn, ru) = NotesLink.render(thingsNotes: t.notes, existingURL: u)
            var out = NotesOutcome(fpNotes: tn, fpRemindersNotes: Fingerprint.normalize(rn), fpURL: ru)
            if out.fpRemindersNotes != nn { out.reminderNotes = rn }
            if u == nil, let ru { out.reminderURL = ru }
            return out
        }
        func toThings(_ wanted: String) -> NotesOutcome {
            var out = NotesOutcome(fpNotes: Fingerprint.normalize(wanted), fpRemindersNotes: nn, fpURL: u)
            if out.fpNotes != tn { out.thingsNotes = wanted }
            return out
        }
        guard let base else {
            let asIs = NotesOutcome(fpNotes: tn, fpRemindersNotes: nn, fpURL: u)
            switch source {
            case .things: return tn.isEmpty ? asIs : toReminders()
            case .reminders:
                if nn.isEmpty { return u == nil ? asIs : toThings(NotesLink.thingsNotes(notes: t.notes, url: u)) }
                return toThings(NotesLink.thingsNotes(notes: r.notes, url: u))
            }
        }
        let legacy = base.remindersNotes == nil
        let t0 = base.notes
        let n0 = base.remindersNotes ?? base.notes
        let u0: String? = legacy ? (u.flatMap { NoteFormatting.containsLink($0, in: t.notes) ? $0 : nil }) : NotesLink.clean(base.url)
        let unchanged = NotesOutcome(fpNotes: t0, fpRemindersNotes: n0, fpURL: u0)
        switch source {
        case .things: return tn != t0 ? toReminders() : unchanged
        case .reminders:
            if nn != n0 { return toThings(NotesLink.thingsNotes(notes: r.notes, url: u)) }
            if u != u0 { return toThings(NotesLink.replacingTrailingURL(in: t.notes, old: u0, new: u)) }
            return unchanged
        }
    }

    func decideNotes(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, later: Side, source: Side? = nil) -> NotesOutcome {
        if let source { return decideNotesOneWay(base: base, reminder: r, task: t, source: source) }
        let tn = Fingerprint.normalize(t.notes), nn = Fingerprint.normalize(r.notes)
        let u = NotesLink.clean(r.url)

        guard let base else {
            if tn.isEmpty {
                let wanted = NotesLink.thingsNotes(notes: r.notes, url: u)
                var out = NotesOutcome(fpNotes: Fingerprint.normalize(wanted), fpRemindersNotes: nn, fpURL: u)
                if out.fpNotes != tn { out.thingsNotes = wanted }
                return out
            }
            let wanted = NotesLink.thingsNotes(notes: t.notes, url: u)
            let (rn, ru) = NotesLink.render(thingsNotes: wanted, existingURL: u)
            var out = NotesOutcome(fpNotes: Fingerprint.normalize(wanted), fpRemindersNotes: Fingerprint.normalize(rn), fpURL: ru)
            if out.fpNotes != tn { out.thingsNotes = wanted }
            if out.fpRemindersNotes != nn { out.reminderNotes = rn }
            if u == nil, let ru { out.reminderURL = ru }
            return out
        }

        let legacy = base.remindersNotes == nil
        let t0 = base.notes
        let n0 = base.remindersNotes ?? base.notes
        let u0: String? = legacy ? (u.flatMap { NoteFormatting.containsLink($0, in: t.notes) ? $0 : nil }) : NotesLink.clean(base.url)
        let tCh = tn != t0, textR = nn != n0, linkR = u != u0

        if !tCh && !textR && !linkR { return NotesOutcome(fpNotes: t0, fpRemindersNotes: n0, fpURL: u0) }

        let (rn, ru) = NotesLink.render(thingsNotes: t.notes, existingURL: u)
        if Fingerprint.normalize(rn) == nn, ru == u, u == nil || NoteFormatting.containsLink(u!, in: t.notes) || u == u0 {
            return NotesOutcome(fpNotes: tn, fpRemindersNotes: nn, fpURL: u)
        }

        if textR && (!tCh || later == .reminders) {
            let wanted = NotesLink.thingsNotes(notes: r.notes, url: u)
            var out = NotesOutcome(fpNotes: Fingerprint.normalize(wanted), fpRemindersNotes: nn, fpURL: u)
            if out.fpNotes != tn { out.thingsNotes = wanted }
            out.conflict = tCh
            return out
        }
        if tCh {
            var wantedThings = t.notes
            if linkR { wantedThings = NotesLink.replacingTrailingURL(in: t.notes, old: u0, new: u) }
            let (rn2, ru2) = NotesLink.render(thingsNotes: wantedThings, existingURL: u)
            var out = NotesOutcome(fpNotes: Fingerprint.normalize(wantedThings), fpRemindersNotes: Fingerprint.normalize(rn2), fpURL: ru2)
            if linkR, out.fpNotes != tn { out.thingsNotes = wantedThings }
            if out.fpRemindersNotes != nn { out.reminderNotes = rn2 }
            if u == nil, let ru2 { out.reminderURL = ru2 }
            out.conflict = textR
            return out
        }
        let wanted = NotesLink.replacingTrailingURL(in: t.notes, old: u0, new: u)
        var out = NotesOutcome(fpNotes: Fingerprint.normalize(wanted), fpRemindersNotes: nn, fpURL: u)
        if out.fpNotes != tn { out.thingsNotes = wanted }
        return out
    }

    // MARK: Flagged

    func decideFlag(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, source: Side? = nil) -> FlagOutcome {
        guard let fid = tagEnv.flaggedId else { return FlagOutcome(fp: base?.flagged) }
        return decideSwitch(reminder: r.flagged, things: t.tagIds.contains(fid), base: base?.flagged ?? false, source: source)
    }

    func decidePriority(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, source: Side? = nil) -> FlagOutcome {
        guard let pid = tagEnv.priorityId else { return FlagOutcome(fp: base?.priorityHigh) }
        return decideSwitch(reminder: r.priority == .high, things: t.tagIds.contains(pid), base: base?.priorityHigh ?? false, source: source)
    }

    func decideSwitch(reminder rf: Bool, things tf: Bool, base b: Bool, source: Side?) -> FlagOutcome {
        if rf == tf { return FlagOutcome(fp: rf) }
        if let source {
            let s = source == .reminders ? rf : tf
            if s == b { return FlagOutcome(fp: s) }
            return source == .reminders ? FlagOutcome(thingsTag: s, fp: s) : FlagOutcome(reminderFlag: s, fp: s)
        }
        if rf != b { return FlagOutcome(thingsTag: rf, fp: rf) }
        return FlagOutcome(reminderFlag: tf, fp: tf)
    }

    // MARK: Tags

    func decideTags(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, source: Side? = nil) -> TagOutcome {
        let key = TagEnvironment.key
        let mappable = Set(tagEnv.idByKey.keys)
        let rset = Set(r.tags.map(key)).intersection(mappable)
        let tset = thingsTagKeys(t)
        let b = Set((base?.tags ?? []).map(key)).intersection(mappable)
        if let source {
            let sset = source == .reminders ? rset : tset, vset = source == .reminders ? tset : rset
            let adds = sset.subtracting(b).subtracting(vset), removes = b.subtracting(sset).intersection(vset)
            var out = TagOutcome(fp: sset.compactMap { tagEnv.titleByKey[$0] }.sorted())
            if source == .reminders {
                out.thingsAdd = adds.sorted().compactMap { tagEnv.id(forKey: $0, reminderTags: r.tags) }
                out.thingsRemove = t.tagIds.filter { id in snapshot.tags[id].map { removes.contains(key($0.title)) } ?? false }
            } else if !adds.isEmpty || !removes.isEmpty {
                out.reminderTags = TagEnvironment.reminderTags(r.tags.filter { !removes.contains(key($0)) } + adds.sorted().compactMap { tagEnv.titleByKey[$0] })
            }
            return out
        }
        let final = b.subtracting(b.subtracting(rset)).subtracting(b.subtracting(tset)).union(rset.subtracting(b)).union(tset.subtracting(b))
        var out = TagOutcome(fp: final.compactMap { tagEnv.titleByKey[$0] }.sorted())
        out.thingsAdd = final.subtracting(tset).sorted().compactMap { tagEnv.id(forKey: $0, reminderTags: r.tags) }
        let removeKeys = tset.subtracting(final)
        out.thingsRemove = t.tagIds.filter { id in snapshot.tags[id].map { removeKeys.contains(key($0.title)) } ?? false }
        let kept = r.tags.filter { !mappable.contains(key($0)) || final.contains(key($0)) }
        let added = final.subtracting(rset).sorted().compactMap { tagEnv.titleByKey[$0] }
        if !added.isEmpty || kept.count != r.tags.count { out.reminderTags = TagEnvironment.reminderTags(kept + added) }
        return out
    }

    // MARK: Checklist

    func decideChecklist(base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, mapping: ListMapping? = nil) -> ChecklistOutcome {
        let write = writesChecklists(mapping)
        let source = mapping?.direction.source
        func unique<T>(_ items: [T], title: (T) -> String) -> [(key: String, item: T)] {
            var seen = Set<String>(), out: [(String, T)] = []
            for i in items {
                let k = checklistKey(title(i))
                if !k.isEmpty, seen.insert(k).inserted { out.append((k, i)) }
            }
            return out
        }
        let rItems = unique(r.subtasks, title: \.title)
        let tItems = unique(t.checklist.sorted { ($0.index, $0.id) < ($1.index, $1.id) }, title: \.title)
        let rMap = Dictionary(uniqueKeysWithValues: rItems.map { ($0.key, $0.item) })
        let tMap = Dictionary(uniqueKeysWithValues: tItems.map { ($0.key, $0.item) })
        var bMap: [String: Fingerprint.ChecklistEntry] = [:]
        for e in base?.checklist ?? [] { let k = checklistKey(e.title); if bMap[k] == nil { bMap[k] = e } }

        var keys: [String] = []
        for k in rItems.map(\.key) + tItems.map(\.key) + (base?.checklist ?? []).map({ checklistKey($0.title) }) where !keys.contains(k) { keys.append(k) }

        var out = ChecklistOutcome(fp: [])
        for key in keys {
            let rs = rMap[key], ts = tMap[key], b = bMap[key]
            func keep(_ title: String, _ done: Bool) { out.fp.append(.init(title: title, done: done)) }
            func keepBase() { if let b { out.fp.append(b) } }
            if let source {
                let s: (title: String, done: Bool)? = source == .reminders ? rs.map { ($0.title, $0.completed) } : ts.map { ($0.title, $0.completed) }
                let receiverDone: Bool? = source == .reminders ? ts?.completed : rs?.completed
                let canWrite = source == .things || write
                switch (s, receiverDone) {
                case let (s?, v?):
                    if s.done == v { keep(ts?.title ?? s.title, s.done); break }
                    guard b.map({ s.done != $0.done }) ?? s.done else {
                        if b != nil { keepBase() } else { keep(s.title, s.done) }
                        break
                    }
                    guard canWrite else { keepBase(); break }
                    if source == .reminders, let ts { out.thingsChanges.append(.setCompleted(id: ts.id, completed: s.done)) }
                    if source == .things, let rs { out.subtaskOps.append(.setCompleted(id: rs.id, done: s.done)); out.touched.insert(key) }
                    keep(s.title, s.done)
                case let (s?, nil):
                    guard b == nil else { keepBase(); break }
                    guard canWrite else { break }
                    if source == .reminders { out.thingsChanges.append(.add(title: s.title, completed: s.done)) }
                    else { out.addSubtasks.append(s.title); out.touched.insert(key) }
                    keep(s.title, s.done)
                case (nil, _?):
                    guard b != nil else { break }
                    guard canWrite else { keepBase(); break }
                    if source == .reminders, let ts { out.thingsChanges.append(.delete(id: ts.id)) }
                    if source == .things, let rs { out.subtaskOps.append(.delete(id: rs.id)); out.touched.insert(key) }
                case (nil, nil): break
                }
                continue
            }
            switch (rs, ts) {
            case let (rs?, ts?):
                var final = rs.completed
                if rs.completed != ts.completed {
                    if b == nil { final = true }
                    else if rs.completed != b!.done { final = rs.completed }
                    else { final = ts.completed }
                }
                var applied = true
                if final != rs.completed { out.subtaskOps.append(.setCompleted(id: rs.id, done: final)); out.touched.insert(key) }
                if final != ts.completed {
                    if write { out.thingsChanges.append(.setCompleted(id: ts.id, completed: final)) } else { applied = false }
                }
                if applied { keep(ts.title, final) } else { keepBase() }
            case let (rs?, nil):
                if b == nil {
                    if write { out.thingsChanges.append(.add(title: rs.title, completed: rs.completed)); keep(rs.title, rs.completed) }
                } else {
                    out.subtaskOps.append(.delete(id: rs.id)); out.touched.insert(key)
                }
            case let (nil, ts?):
                if b == nil {
                    out.addSubtasks.append(ts.title); out.touched.insert(key); keep(ts.title, ts.completed)
                } else if write {
                    out.thingsChanges.append(.delete(id: ts.id))
                } else {
                    keepBase()
                }
            case (nil, nil):
                break
            }
        }
        return out
    }

    // MARK: Merge hook

    func mergeFields(into plan: inout MergePlan, base: Fingerprint?, reminder r: ReminderItem, task t: ThingsTask, mapping: ListMapping? = nil) {
        let source = mapping?.direction.source
        let n = decideNotes(base: base, reminder: r, task: t, later: laterSide(.notes, r, t), source: source)
        plan.reminderPatch.notes = n.reminderNotes
        plan.reminderPatch.url = n.reminderURL
        plan.thingsPatch.notes = n.thingsNotes
        if n.thingsNotes != nil { plan.thingsPatch.notesBase = t.notes }
        if n.conflict { plan.conflicts.append("notes") }
        plan.fingerprint.notes = n.fpNotes; plan.fingerprint.remindersNotes = n.fpRemindersNotes; plan.fingerprint.url = n.fpURL

        let f = decideFlag(base: base, reminder: r, task: t, source: source)
        if let tag = f.thingsTag, let id = tagEnv.flaggedId {
            if tag { plan.thingsPatch.addTagIds = (plan.thingsPatch.addTagIds ?? []) + [id] }
            else { plan.thingsPatch.removeTagIds = (plan.thingsPatch.removeTagIds ?? []) + [id] }
        }
        plan.reminderPatch.flagged = f.reminderFlag
        plan.fingerprint.flagged = f.fp

        let pr = decidePriority(base: base, reminder: r, task: t, source: source)
        if let tag = pr.thingsTag, let id = tagEnv.priorityId {
            if tag { plan.thingsPatch.addTagIds = (plan.thingsPatch.addTagIds ?? []) + [id] }
            else { plan.thingsPatch.removeTagIds = (plan.thingsPatch.removeTagIds ?? []) + [id] }
        }
        if let high = pr.reminderFlag { plan.reminderPatch.priority = high ? .high : ReminderPriority.none }
        plan.fingerprint.priorityHigh = pr.fp

        let g = decideTags(base: base, reminder: r, task: t, source: source)
        if !g.thingsAdd.isEmpty { plan.thingsPatch.addTagIds = (plan.thingsPatch.addTagIds ?? []) + g.thingsAdd }
        if !g.thingsRemove.isEmpty { plan.thingsPatch.removeTagIds = (plan.thingsPatch.removeTagIds ?? []) + g.thingsRemove }
        plan.reminderPatch.tags = g.reminderTags
        plan.fingerprint.tags = g.fp

        let c = decideChecklist(base: base, reminder: r, task: t, mapping: mapping)
        if !c.addSubtasks.isEmpty { plan.reminderPatch.addSubtasks = c.addSubtasks }
        if !c.thingsChanges.isEmpty { plan.thingsPatch.checklist = c.thingsChanges }
        plan.subtaskOps = c.subtaskOps
        plan.checklistTouched = c.touched
        plan.fingerprint.checklist = c.fp
        plan.base = base
    }

    // MARK: Settling after the Reminders write

    func settle(_ plan: inout MergePlan, actual: ReminderItem?, afterwards: ReminderItem?, title: String) {
        let base = plan.base
        if let actual {
            if plan.reminderPatch.notes != nil || plan.reminderPatch.url != nil {
                let gotNotes = Fingerprint.normalize(actual.notes), gotURL = NotesLink.clean(actual.url)
                if gotNotes != plan.fingerprint.remindersNotes || gotURL != plan.fingerprint.url {
                    if let base {
                        plan.fingerprint.notes = base.notes; plan.fingerprint.remindersNotes = base.remindersNotes; plan.fingerprint.url = base.url
                    } else {
                        plan.fingerprint.remindersNotes = gotNotes; plan.fingerprint.url = gotURL
                    }
                    log(.warning, "\"\(title)\": Reminders did not take the notes or link; it will be retried")
                }
            }
            if let wanted = plan.reminderPatch.flagged, actual.flagged != wanted {
                plan.fingerprint.flagged = base != nil ? base!.flagged : actual.flagged
                log(.warning, "\"\(title)\": Reminders did not take the flag; it will be retried")
            }
            if let wanted = plan.reminderPatch.priority, actual.priority != wanted {
                plan.fingerprint.priorityHigh = base != nil ? base!.priorityHigh : (actual.priority == .high)
                log(.warning, "\"\(title)\": Reminders did not take the priority; it will be retried")
            }
            if let wanted = plan.reminderPatch.tags, RemCTLReminders.tagKeys(actual.tags) != RemCTLReminders.tagKeys(wanted) {
                let got = RemCTLReminders.tagKeys(actual.tags)
                plan.fingerprint.tags = base != nil ? base!.tags
                    : (plan.fingerprint.tags ?? []).filter { got.contains(TagEnvironment.key($0)) }
                log(.warning, "\"\(title)\": Reminders did not take the tags; they will be retried")
            }
        }
        if !plan.checklistTouched.isEmpty, let afterwards {
            var actualMap: [String: Bool] = [:]
            for s in afterwards.subtasks where actualMap[checklistKey(s.title)] == nil { actualMap[checklistKey(s.title)] = s.completed }
            var fpMap: [String: Fingerprint.ChecklistEntry] = [:]
            for e in plan.fingerprint.checklist ?? [] { fpMap[checklistKey(e.title)] = e }
            var baseMap: [String: Fingerprint.ChecklistEntry] = [:]
            for e in base?.checklist ?? [] { baseMap[checklistKey(e.title)] = e }
            var changed = false
            for key in plan.checklistTouched where actualMap[key] != fpMap[key]?.done {
                fpMap[key] = baseMap[key]
                changed = true
            }
            if changed {
                var order: [String] = []
                for e in (plan.fingerprint.checklist ?? []) + (base?.checklist ?? []) { let k = checklistKey(e.title); if !order.contains(k) { order.append(k) } }
                plan.fingerprint.checklist = order.compactMap { fpMap[$0] }
                log(.warning, "\"\(title)\": Reminders did not take every subtask change; it will be retried")
            }
        }
    }

    func runSubtaskWrites(_ plan: MergePlan, reminder id: String, listId: String) async throws -> ReminderItem? {
        for op in plan.subtaskOps {
            switch op {
            case let .setCompleted(sid, done): _ = try await reminders.update(id: sid, patch: ReminderPatch(completed: done))
            case let .delete(sid): try await reminders.delete(id: sid)
            }
        }
        guard !plan.checklistTouched.isEmpty else { return nil }
        return try await reminders.reminders(inLists: [listId]).first { $0.id == id }
    }

    // MARK: New partners

    struct ThingsFields {
        var notes: String
        var tagIds: [String]
        var checklist: [ThingsChecklistDraft]
        var flagged: Bool?
        var tags: [String]
        var entries: [Fingerprint.ChecklistEntry]
        var priorityHigh: Bool?
    }

    func thingsFields(from r: ReminderItem, mapping: ListMapping? = nil) -> ThingsFields {
        let writeChecklist = writesChecklists(mapping)
        let u = NotesLink.clean(r.url)
        var tagIds: [String] = []
        var titles: [String] = []
        for name in r.tags {
            let key = TagEnvironment.key(name)
            if let id = tagEnv.id(forKey: key, reminderTags: [name]), !tagIds.contains(id), !titles.contains(tagEnv.titleByKey[key] ?? name) {
                tagIds.append(id); titles.append(tagEnv.titleByKey[key] ?? name)
            }
        }
        var flagged: Bool?
        if let fid = tagEnv.flaggedId { flagged = r.flagged; if r.flagged, !tagIds.contains(fid) { tagIds.append(fid) } }
        var priorityHigh: Bool?
        if let pid = tagEnv.priorityId { priorityHigh = r.priority == .high; if r.priority == .high, !tagIds.contains(pid) { tagIds.append(pid) } }
        var seen = Set<String>(), items: [Fingerprint.ChecklistEntry] = []
        for s in r.subtasks where seen.insert(checklistKey(s.title)).inserted && !checklistKey(s.title).isEmpty {
            items.append(.init(title: s.title, done: s.completed))
        }
        let entries = writeChecklist ? items : []
        return ThingsFields(notes: NotesLink.thingsNotes(notes: r.notes, url: u), tagIds: tagIds,
                            checklist: writeChecklist ? items.map { ThingsChecklistDraft(title: $0.title, completed: $0.done) } : [],
                            flagged: flagged, tags: titles.sorted(), entries: entries, priorityHigh: priorityHigh)
    }

    func fingerprint(forNewThingsFrom r: ReminderItem, group: String?, fields f: ThingsFields) -> Fingerprint {
        var fp = Fingerprint(reminder: r, days: days, group: group)
        fp.notes = Fingerprint.normalize(f.notes)
        fp.remindersNotes = Fingerprint.normalize(r.notes)
        fp.url = NotesLink.clean(r.url)
        fp.flagged = f.flagged
        fp.priorityHigh = f.priorityHigh
        fp.tags = f.tags
        fp.checklist = f.entries
        return fp
    }

    /// Flag, tags, link and subtasks go in a second call (RemCTL needs `private` for them); if it fails the notes fingerprint stays stale so the next pass retries.
    func createReminderCopy(from t: ThingsTask, mapping m: ListMapping, due: DueDate?, completed: Bool, completionDate: Date?,
                            section: String?, recurrence: RepeatRule? = nil) async throws -> (reminder: ReminderItem, fingerprint: Fingerprint) {
        let (notes, url) = NotesLink.render(thingsNotes: t.notes, existingURL: nil)
        let created = try await reminders.create(title: t.title, notes: notes, due: due, completed: completed, completionDate: completionDate,
                                                 listId: m.id, section: section, recurrence: recurrence)
        var fp = Fingerprint(things: t, days: days)
        fp.remindersNotes = Fingerprint.normalize(created.notes); fp.url = NotesLink.clean(created.url)
        var plan = MergePlan(fingerprint: fp)
        var empty = created
        empty.url = nil; empty.tags = []; empty.flagged = false; empty.subtasks = []; empty.priority = .none
        let tagsOnly = decideTags(base: nil, reminder: empty, task: t)
        let flag = decideFlag(base: nil, reminder: empty, task: t)
        let list = decideChecklist(base: nil, reminder: empty, task: t)
        let priority = decidePriority(base: nil, reminder: empty, task: t)
        var patch = ReminderPatch()
        patch.url = url
        patch.flagged = flag.reminderFlag
        if priority.reminderFlag == true { patch.priority = .high }
        patch.tags = tagsOnly.reminderTags
        patch.addSubtasks = list.addSubtasks.isEmpty ? nil : list.addSubtasks
        plan.reminderPatch = patch
        plan.subtaskOps = []
        plan.checklistTouched = list.touched
        plan.fingerprint.notes = Fingerprint.normalize(t.notes)
        plan.fingerprint.remindersNotes = Fingerprint.normalize(created.notes)
        plan.fingerprint.url = url ?? NotesLink.clean(created.url)
        plan.fingerprint.flagged = flag.fp
        plan.fingerprint.priorityHigh = priority.fp
        plan.fingerprint.tags = tagsOnly.fp
        plan.fingerprint.checklist = list.fp
        plan.base = nil
        guard !patch.isEmpty else { return (created, plan.fingerprint) }
        do {
            let updated = try await reminders.update(id: created.id, patch: patch)
            let after = plan.checklistTouched.isEmpty ? nil : try await reminders.reminders(inLists: [m.id]).first { $0.id == created.id }
            settle(&plan, actual: updated, afterwards: after, title: t.title)
            return (updated, plan.fingerprint)
        } catch {
            log(.warning, "Created reminder \"\(t.title)\" but could not add its link, flag, priority, tags or subtasks: \(error.localizedDescription); it will be retried")
            var stale = plan.fingerprint
            if url != nil { stale.notes = "" }
            stale.flagged = nil; stale.tags = nil; stale.checklist = nil; stale.priorityHigh = nil
            return (created, stale)
        }
    }
}
