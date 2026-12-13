import AppKit
import Foundation

/// What the teacher wants to add to the glossary, waiting on a person.
///
/// `GlossaryTeacher` used to write a candidate straight into `glossary.json`
/// the moment it reached `promotionThreshold`. Measured over two weeks: that
/// path had run and produced 13 candidates stuck at count 1 and zero silent
/// promotions, and there was nowhere for anyone to look to find out. This file
/// is the fix: a candidate that reaches the threshold becomes a `Proposal`
/// here instead, sits in `glossary-proposals.json` next to the candidates
/// file, and only reaches the glossary through `accept(_:)`.
enum GlossaryProposals {

    /// `alias` proposes a new `glossary.aliases` entry (a mangled word to
    /// respell); `keep` proposes protecting a word from correction. Both are
    /// modelled here even though `GlossaryTeacher.runPass` only ever emits
    /// `alias` today - the keep list's own promotion path stays silent (see
    /// the comment in `runPass`), but a proposal-based keep flow needs
    /// nowhere else to live if that changes later.
    enum Kind: String, Codable {
        case alias
        case keep
    }

    struct Proposal: Codable, Equatable {
        var source: String
        var replacement: String
        var kind: Kind
        var sightings: Int
        var example: String
        var proposedAt: Date
    }

    private struct Store: Codable {
        var proposals: [Proposal] = []
        /// Pairs a person has already said no to, keyed the same way as
        /// `key(_:)`. Kept forever (not pruned with the transcript log) so a
        /// rejected pair never comes back just because the teacher heard it
        /// again - the person already answered that question.
        var rejected: Set<String> = []
    }

    /// Tests point the store at a scratch file; the first test run wrote
    /// its reject markers into the owner's real glossary-proposals.json.
    static var storeURLOverride: URL?

    static var storeURL: URL {
        if let storeURLOverride { return storeURLOverride }
        return GlossaryTeacher.candidatesURL
            .deletingLastPathComponent()
            .appendingPathComponent("glossary-proposals.json")
    }

    /// Proposals waiting on a decision, newest first - what the menu shows.
    static func pending() -> [Proposal] {
        load().proposals.sorted { $0.proposedAt > $1.proposedAt }
    }

    /// Called by `GlossaryTeacher.runPass` for every alias candidate that just
    /// reached `promotionThreshold`. A pair already rejected is dropped
    /// silently - re-proposing it is exactly what `reject` promises will not
    /// happen. A pair already pending is refreshed in place (new sighting
    /// count, new example) rather than duplicated: the teacher can revisit the
    /// same word on a later pass before anyone has acted on it.
    static func propose(alias source: String, replacement: String, sightings: Int, example: String, now: Date = Date()) {
        add(Proposal(source: source, replacement: replacement, kind: .alias, sightings: sightings, example: example, proposedAt: now))
    }

    static func propose(keep word: String, sightings: Int, example: String, now: Date = Date()) {
        add(Proposal(source: word, replacement: word, kind: .keep, sightings: sightings, example: example, proposedAt: now))
    }

    private static func add(_ proposal: Proposal) {
        var store = load()
        let rejectionKey = key(proposal)
        guard !store.rejected.contains(rejectionKey) else { return }
        if let index = store.proposals.firstIndex(where: { key($0) == rejectionKey }) {
            store.proposals[index] = proposal
        } else {
            store.proposals.append(proposal)
        }
        save(store)
    }

    /// Writes the proposal through to the real glossary and removes it from
    /// the pending list. Goes through `GlossaryTeacher.writeGlossary` on
    /// purpose - one function owns the on-disk glossary format, this one only
    /// decides when to call it.
    @discardableResult
    static func accept(_ proposal: Proposal) -> Bool {
        switch proposal.kind {
        case .alias:
            _ = GlossaryTeacher.writeGlossary(adding: [proposal.source: proposal.replacement])
        case .keep:
            _ = GlossaryTeacher.writeGlossary(adding: [:], keeping: [proposal.source])
        }
        // A failed write must leave the proposal available for retry.
        guard let data = try? Data(contentsOf: TermFixer.glossaryURL),
              let persisted = try? JSONDecoder().decode(TermFixer.Glossary.self, from: data) else { return false }
        switch proposal.kind {
        case .alias:
            guard persisted.aliases[proposal.source] == proposal.replacement else { return false }
        case .keep:
            guard persisted.keep.contains(where: { $0.caseInsensitiveCompare(proposal.source) == .orderedSame }) else { return false }
        }
        var store = load()
        store.proposals.removeAll { key($0) == key(proposal) }
        save(store)
        return true
    }

    /// Removes the proposal and remembers the rejection so `propose` never
    /// re-adds it, no matter how many more times the teacher hears the pair.
    static func reject(_ proposal: Proposal) {
        var store = load()
        store.proposals.removeAll { key($0) == key(proposal) }
        store.rejected.insert(key(proposal))
        save(store)
    }

    /// Identity for dedup and rejection purposes: kind plus source. The
    /// replacement is deliberately not part of the key - if the model changes
    /// its mind about what a rejected word should become, that is still the
    /// same question the person already answered.
    private static func key(_ proposal: Proposal) -> String {
        "\(proposal.kind.rawValue):\(proposal.source)"
    }

    private static func load() -> Store {
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? JSONDecoder.glossaryProposalsDecoder.decode(Store.self, from: data)
        else {
            return Store()
        }
        return store
    }

    private static func save(_ store: Store) {
        let url = storeURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(store) {
            try? data.write(to: url)
        }
    }
}

private extension JSONDecoder {
    static let glossaryProposalsDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

// MARK: - Menu

/// A pure builder: given the pending proposals and two callbacks, it returns
/// menu items and touches nothing else - no disk, no `AppDelegate`. The
/// orchestrator wires the callbacks to `GlossaryProposals.accept`/`reject`
/// and a menu rebuild; this file only has to prove the items look right.
enum GlossaryProposalsMenu {

    static func items(
        pending: [GlossaryProposals.Proposal],
        onAccept: @escaping (GlossaryProposals.Proposal) -> Void,
        onReject: @escaping (GlossaryProposals.Proposal) -> Void
    ) -> [NSMenuItem] {
        guard !pending.isEmpty else {
            let empty = NSMenuItem(title: "No proposals", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            return [empty]
        }

        return pending.map { proposal in
            let item = NSMenuItem(title: title(for: proposal), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.addItem(actionItem(title: "Accept") { onAccept(proposal) })
            submenu.addItem(actionItem(title: "Reject") { onReject(proposal) })
            item.submenu = submenu
            return item
        }
    }

    /// A sentence, not the internal shape of a `Proposal` - `->` and `==`
    /// are how this file and `GlossaryTeacher` talk about an alias and a
    /// keep entry to each other, not words a person reads. Whoever opens
    /// this menu already knows Ukrainian or Russian, not Swift.
    private static func title(for proposal: GlossaryProposals.Proposal) -> String {
        switch proposal.kind {
        case .alias:
            return "Change \"\(proposal.source)\" to \"\(proposal.replacement)\" (seen \(proposal.sightings) times)"
        case .keep:
            return "Leave \"\(proposal.source)\" alone (seen \(proposal.sightings) times)"
        }
    }

    /// `NSMenuItem` has no closure-based action, so each item gets its own
    /// tiny target that owns the closure. `representedObject` keeps that
    /// target alive for exactly as long as the menu item is - no separate
    /// bookkeeping needed, and nothing for a caller to retain.
    private static func actionItem(title: String, handler: @escaping () -> Void) -> NSMenuItem {
        let target = MenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        return item
    }
}

private final class MenuAction: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func fire() {
        handler()
    }
}
