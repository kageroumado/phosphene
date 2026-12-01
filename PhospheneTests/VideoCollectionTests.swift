import CoreGraphics
import Foundation
import Testing

struct VideoCollectionTests {
    @Test
    func `update persists edits and drops malformed entries`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(VideoCollection.read(in: directory).isEmpty)

        let videos = (0 ..< 3).map { _ in UUID().uuidString }
        let calm = VideoCollection(name: "Calm", members: [videos[0]])
        try VideoCollection.update(in: directory) { collections in
            collections = [calm, VideoCollection(id: "../escape", name: "Bad"), calm]
            collections.add([videos[1], videos[0], "not-an-id"], to: calm.id)
        }
        var read = VideoCollection.read(in: directory)
        #expect(read.map(\.id) == [calm.id])
        #expect(read[0].members == [videos[0], videos[1]])

        try VideoCollection.update(in: directory) { $0.remove([videos[0]], from: calm.id) }
        read = VideoCollection.read(in: directory)
        #expect(read[0].members == [videos[1]])

        let file = directory.appendingPathComponent(VideoCollection.fileName)
        for unreadable in [#"not json"#, #"{"version":2,"collections":[]}"#, #"[{"id":"../escape","name":"Bad","members":[]}]"#] {
            try Data(unreadable.utf8).write(to: file)
            #expect(VideoCollection.read(in: directory).isEmpty)
            #expect(throws: (any Error).self) { try VideoCollection.update(in: directory) { $0 = [] } }
            #expect(try String(contentsOf: file, encoding: .utf8) == unreadable)
        }
    }

    @Test
    func `shuffle tiles name their collection`() {
        let id = UUID().uuidString
        let choice = shuffleChoiceID(forCollection: id)
        #expect(shuffledCollectionID(choice) == id)
        #expect(isShuffleChoice(choice) && isShuffleChoice(shuffleChoiceID))
        #expect(shuffledCollectionID(shuffleChoiceID) == nil)
        #expect(!isShuffleChoice(id) && !isShuffleChoice("shuffle-../escape") && !isShuffleChoice(nil))
    }

    @Test
    func `a collection's shuffle pool is its members in the library`() throws {
        let (library, ids) = try makeLibrary(videos: 3)
        defer { try? FileManager.default.removeItem(at: library.videosDir.deletingLastPathComponent()) }
        let collection = VideoCollection(name: "Two", members: [ids[2], UUID().uuidString, ids[0]])
        try VideoCollection.update(in: library.videosDir) { $0 = [collection] }

        #expect(Set(library.shufflePool(for: shuffleChoiceID)) == Set(ids))
        #expect(library.shufflePool(for: shuffleChoiceID(forCollection: collection.id)) == [ids[2], ids[0]])
        #expect(Set(library.shufflePool(for: shuffleChoiceID(forCollection: UUID().uuidString))) == Set(ids))
        #expect(library.shufflePool(for: ids[0]).isEmpty)
    }

    @Test
    func `members resolve to the choices the library shows`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample.mov")
        try Data([1]).write(to: file)
        let identity = try #require(FileIdentity(of: file))
        let validation = AppearancePair.Validation(
            original: identity, alternate: identity, frameTicks: 1, timescale: 24, frameCount: 1, commonSyncFrames: [0],
        )
        let (owner, counterpart, single, missing) = (UUID().uuidString, UUID().uuidString, UUID().uuidString, UUID().uuidString)
        let pair = AppearancePair(owner: owner, counterpart: counterpart, swapped: false, validation: validation)
        let collection = VideoCollection(name: "Mixed", members: [missing, counterpart, single, owner])

        // Both members of the pair are in the library: the pair shows once, as its owner.
        #expect(collection.choices(among: [owner, single], pairs: [pair]) == [owner, single])
        // The owner is gone: the surviving member keeps the pair's place.
        #expect(collection.choices(among: [counterpart, single], pairs: [pair]) == [counterpart, single])
        #expect(collection.choices(among: [], pairs: [pair]).isEmpty)
    }

    @Test
    func `Shuffle All keeps the pick saved under its old key`() {
        let collection = shuffleChoiceID(forCollection: UUID().uuidString)
        #expect(ShuffleKeys.pick(shuffleChoiceID) == "shufflePick")
        #expect(ShuffleKeys.lastAdvance(shuffleChoiceID) == "shuffleLastAdvance")
        #expect(ShuffleKeys.pick(collection) == "shufflePick.\(collection)")
        #expect(ShuffleKeys.lastAdvance(collection) == "shuffleLastAdvance.\(collection)")
    }

    /// `reconcileLibrary` keeps a Shuffle tile's surfaces while its pool holds its pick.
    @Test
    func `an emptied or deleted collection's Shuffle tile keeps playing`() throws {
        let (library, ids) = try makeLibrary(videos: 3)
        defer { try? FileManager.default.removeItem(at: library.videosDir.deletingLastPathComponent()) }
        let collection = VideoCollection(name: "Two", members: [ids[0], ids[1]])
        try VideoCollection.update(in: library.videosDir) { $0 = [collection] }
        let tile = shuffleChoiceID(forCollection: collection.id)

        try VideoCollection.update(in: library.videosDir) { $0[0].members = [] }
        #expect(Set(library.shufflePool(for: tile)) == Set(ids))
        try VideoCollection.update(in: library.videosDir) { $0 = [] }
        #expect(Set(library.shufflePool(for: tile)) == Set(ids))

        let empty = VideoLibrary(documents: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: empty.videosDir.deletingLastPathComponent()) }
        #expect(empty.shufflePool(for: tile).isEmpty)
    }

    /// A library of `videos` entries in a temporary folder.
    private func makeLibrary(videos: Int) throws -> (VideoLibrary, [String]) {
        let library = VideoLibrary(documents: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let ids = (0 ..< videos).map { _ in UUID().uuidString }
        for id in ids {
            let directory = library.videosDir.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let entry = VideoEntry(id: id, name: id, filename: "clip.mov", duration: 1, fps: 24, resolution: .zero, dateAdded: .now)
            try Data([1]).write(to: library.videoURL(for: entry))
            try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent("metadata.json"))
        }
        library.scan()
        return (library, ids)
    }
}
