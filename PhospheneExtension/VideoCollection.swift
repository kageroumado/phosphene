import Foundation

/// A named set of library choices. Each collection with a video in it is its own group in
/// System Settings › Wallpaper, beside the group of every video. A video can be in any
/// number of collections; a pair belongs by its owner's ID, the ID of its choice.
nonisolated struct VideoCollection: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    /// Choice IDs in the order the group shows them.
    var members: [String]

    init(id: String = UUID().uuidString, name: String, members: [String] = []) {
        self.id = id
        self.name = name
        self.members = members
    }

    static let fileName = ".collections.json"

    /// The collections in `directory`, in sidebar order. A missing or corrupt file reads
    /// as none, so a hand-edited file can hide collections but never break the library.
    static func read(in directory: URL) -> [Self] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let collections = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return sanitized(collections)
    }

    /// Change the collections under the library lock, so an edit from the app cannot
    /// interleave with another one.
    static func update(in directory: URL, _ change: (inout [Self]) throws -> Void) throws {
        try AppearancePair.withLibraryLock(in: directory) {
            var collections = read(in: directory)
            try change(&collections)
            let data = try JSONEncoder().encode(sanitized(collections))
            try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
        }
    }

    /// Drop malformed IDs and repeats: a collection ID becomes part of a System Settings
    /// group ID, and a member ID is looked up as a library entry.
    static func sanitized(_ collections: [Self]) -> [Self] {
        var seen = Set<String>()
        return collections.compactMap { collection in
            guard PathSafety.isValidEntryID(collection.id), seen.insert(collection.id).inserted else { return nil }
            var members = Set<String>()
            var copy = collection
            copy.members = collection.members.filter { PathSafety.isValidEntryID($0) && members.insert($0).inserted }
            return copy
        }
    }
}

extension [VideoCollection] {
    /// Add `ids` to the collection `id`, after the members it already has.
    mutating func add(_ ids: [String], to id: String) {
        guard let index = firstIndex(where: { $0.id == id }) else { return }
        let present = Set(self[index].members)
        self[index].members += ids.filter { !present.contains($0) }
    }

    mutating func remove(_ ids: Set<String>, from id: String) {
        guard let index = firstIndex(where: { $0.id == id }) else { return }
        self[index].members.removeAll { ids.contains($0) }
    }
}

extension VideoCollection {
    /// The members as choice IDs, in order: a pair member stands for its pair's choice,
    /// so a pair stays in its collections whichever member is left to show it. Members
    /// that are no longer in the library are skipped rather than removed, which keeps
    /// deletion code from having to know about collections.
    func choices(among choiceIDs: Set<String>, pairs: [AppearancePair]) -> [String] {
        var seen = Set<String>()
        return members.compactMap { member in
            let choice = choiceIDs.contains(member) ? member : pairs.first { $0.contains(member) }
                .flatMap { pair in [pair.owner, pair.counterpart].first(where: choiceIDs.contains) }
            guard let choice, seen.insert(choice).inserted else { return nil }
            return choice
        }
    }
}
