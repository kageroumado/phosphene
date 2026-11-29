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

        try Data("not json".utf8).write(to: directory.appendingPathComponent(VideoCollection.fileName))
        #expect(VideoCollection.read(in: directory).isEmpty)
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
}
