import Foundation

/// A named set of library videos, published as its own group in System Settings.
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

    /// The collections in `directory`; a missing or corrupt file reads as none.
    static func read(in directory: URL) -> [Self] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let collections = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return sanitized(collections)
    }

    /// Change the collections under the library lock.
    static func update(in directory: URL, _ change: (inout [Self]) throws -> Void) throws {
        try AppearancePair.withLibraryLock(in: directory) {
            var collections = try readForMutation(in: directory)
            try change(&collections)
            let data = try JSONEncoder().encode(sanitized(collections))
            try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
        }
    }

    /// A file that can't be read throws rather than reading as none, so a write can't
    /// replace it.
    private static func readForMutation(in directory: URL) throws -> [Self] {
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent(fileName))
            let collections = try JSONDecoder().decode([Self].self, from: data)
            guard sanitized(collections) == collections else { throw CocoaError(.fileReadCorruptFile) }
            return collections
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    /// Drop malformed and repeated IDs.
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

nonisolated extension [VideoCollection] {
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
    /// The members as choice IDs, in order. A pair member stands for its pair's choice,
    /// and members no longer in the library are skipped.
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
