import AVFoundation
import Foundation
import QuartzCore
import Testing

@MainActor
struct VideoRendererTests {
    @Test(arguments: [false, true])
    func `switch submits the requested optimized member before an appearance target arrives`(wantsDark: Bool) async throws {
        let fixture = try RendererLibrary()
        defer { fixture.remove() }
        let single = try fixture.addVideo()
        let pair = try await fixture.addPair()
        try await fixture.optimize(pair)
        try #require(fixture.library.scan())
        let selector = try fixture.selection(pair.owner)
        let rendition = try #require(selector.pair)
        let tier = rendition.playback(for: .full)
        try #require(tier != rendition.originals)
        let requested = rendition.url(dark: wantsDark)
        let optimized = rendition.url(dark: wantsDark, in: tier)

        let renderer = try await start(fixture.selection(single.id), target: SurfaceTarget(policy: .full, ramps: false, wantsDark: !wantsDark))
        defer { renderer.stop() }
        let reloaded = try fixture.selection(pair.owner)
        renderer.queue.sync {
            renderer.switchVideo(to: requested, selector: selector)
            // A rescan can deliver a URL for the previous appearance before the decoder flush completes.
            renderer.reload(to: rendition.url(dark: !wantsDark), selector: reloaded)
        }

        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            let restarted = try renderer.queue.sync {
                guard !renderer.flushInFlight, let reader = renderer.currentReader,
                      renderer.lastEnqueuedEnd > .zero, renderer.activePair != nil else { return false }
                let first = try #require(renderer.visibleSources.first)
                #expect(first.start == .zero)
                #expect(first.url == requested)
                #expect(first.file.url == optimized)
                #expect(first.file.identity == FileIdentity(of: optimized))
                #expect((reader.asset as? AVURLAsset)?.url == optimized)
                #expect(renderer.activePair == tier)
                #expect(renderer.wantsDark == wantsDark)
                #expect(renderer.cutTask == nil)
                #expect(renderer.pendingCut == nil)
                #expect(renderer.movingAppearance == nil)
                #expect(renderer.matchedDissolve == nil)
                return true
            }
            if restarted {
                return
            }
            try #require(ContinuousClock.now < deadline, "The decoder did not submit the selected pair's first frame")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(arguments: [true, false])
    func `reload after adding an unrelated video keeps an underway dissolve`(towardIncoming: Bool) async throws {
        let fixture = try RendererLibrary()
        defer { fixture.remove() }
        let pair = try await fixture.addPair()
        try #require(fixture.library.scan())
        let before = try fixture.selection(pair.owner)
        let renderer = try await start(before, target: .paused)
        defer { renderer.stop() }

        let unrelated = try fixture.addVideo()
        try #require(fixture.library.scan())
        try #require(fixture.library.entry(for: unrelated.id) != nil)
        let after = try fixture.selection(pair.owner)
        let rendition = try #require(after.pair)
        let playback = rendition.originals
        let incoming = rendition.url(dark: true)
        let prepared = try #require(await PreparedPausedAppearance.prepare(playback: playback, url: incoming, at: .zero))

        let (leg, reader) = try renderer.queue.sync {
            let reader = try SendableBox(value: #require(renderer.currentReader))
            let spare = try #require(renderer.spareLayer)
            let leg = try #require(MovingAppearance(
                queue: renderer.queue, timebase: renderer.timebase, layer: spare, renderer: spare.sampleBufferRenderer,
                prepared: prepared, playback: playback,
            ))
            return (leg, reader)
        }
        await withCheckedContinuation { (observed: CheckedContinuation<Void, Never>) in
            renderer.queue.async {
                renderer.wantsDark = towardIncoming
                renderer.movingAppearance = leg
                let cutGeneration = renderer.cutGeneration
                let dissolveGeneration = renderer.dissolveGeneration &+ 1
                // Queue both blocks before starting the fade, whose completion may be immediate.
                renderer.reload(to: incoming, selector: after)
                renderer.queue.async {
                    #expect(renderer.movingAppearance === leg)
                    #expect(renderer.currentFade?.to == (towardIncoming ? 1 : 0))
                    #expect(renderer.currentReader === reader.value)
                    #expect(renderer.cutGeneration == cutGeneration)
                    #expect(renderer.dissolveGeneration == dissolveGeneration)
                    #expect(renderer.asset.url == rendition.url(dark: false))
                    if !towardIncoming {
                        // A fade from zero to zero exercises the immediate completion on any Mac.
                        #expect(renderer.currentFade?.duration == 0)
                    }
                    observed.resume()
                }
                renderer.fadeMovingAppearance(leg, towardIncoming: towardIncoming)
            }
        }
    }

    private func start(_ selector: VideoSourceSelection, target: SurfaceTarget) async throws -> VideoRenderer {
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let renderer = try await VideoRenderer.create(rootLayer: root, videoURL: selector.fallback, stillImage: nil, seedSource: nil)
        await renderer.setVariantSelector(selector)
        renderer.apply(target)
        await renderer.start()
        return renderer
    }
}

private final class RendererLibrary {
    private let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let library: VideoLibrary
    private static let size = CGSize(width: 64, height: 64)

    init() throws {
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        library = VideoLibrary(documents: documents)
    }

    func remove() {
        try? FileManager.default.removeItem(at: documents)
    }

    func selection(_ id: String) throws -> VideoSourceSelection {
        let url = try #require(library.videoURL(for: id))
        return VideoSourceSelection(choice: id, fallback: url, library: library)
    }

    func addVideo() throws -> VideoEntry {
        let entry = VideoEntry(
            id: UUID().uuidString, name: "Fixture", filename: "video.mov", duration: 15 * 1_001 / 24_000, fps: 24_000 / 1_001,
            resolution: Self.size, dateAdded: .now, sourceIsHDR: false,
        )
        let url = library.videoURL(for: entry)
        try copyFixture(to: url)
        try JSONEncoder().encode(entry).write(to: url.deletingLastPathComponent().appendingPathComponent("metadata.json"))
        return entry
    }

    func addPair() async throws -> AppearancePair {
        let owner = try addVideo()
        let alternate = try addVideo()
        let light = library.videoURL(for: owner)
        let dark = library.videoURL(for: alternate)
        let validation = try await PairEligibility.validate(light, dark)
        let pair = AppearancePair(owner: owner.id, counterpart: alternate.id, swapped: false, validation: validation)
        try pair.merge(in: library.videosDir) { (light, dark) }
        return pair
    }

    func optimize(_ pair: AppearancePair) async throws {
        let staging = library.videosDir.appendingPathComponent(".optimization-\(UUID())", isDirectory: true)
        let light = staging.appendingPathComponent("original/light.mov")
        let dark = staging.appendingPathComponent("alternate/dark.mov")
        try copyFixture(to: light)
        try copyFixture(to: dark)
        let validation = try await PairEligibility.validate(light, dark)
        let fps = Double(validation.timescale) / Double(validation.frameTicks)
        let tier = AppearancePair.Tier(fps: Int(fps.rounded()), resolution: Self.size, validation: validation)
        try pair.deployOptimization(from: staging, tiers: [tier], convertToSDR: false, in: library.videosDir) { _ in }
    }

    private func copyFixture(to url: URL) throws {
        let source = try #require(Bundle(for: Self.self).url(forResource: "ConstantFrameRate", withExtension: "mov"))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: url)
    }
}
