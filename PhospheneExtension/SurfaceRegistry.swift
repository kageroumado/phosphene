import Foundation
import os
import QuartzCore

/// The resources behind one hosted surface: its remote `CAContext`, the root layer
/// WallpaperAgent composites, and the renderer drawing into it.
struct HostedSurface: @unchecked Sendable {
    let caContext: AnyObject // CAContext (private class, hold as AnyObject)
    let contextId: UInt32
    let rootLayer: CALayer
    var renderer: VideoRenderer?
    let displayID: UInt32?
    var videoID: String?
    /// Set from the acquire's `isPreview` flag. `hasLiveRenderer(onDisplay:isPreview:)`
    /// filters on it so a preview-first / desktop-second boot doesn't take the desktop
    /// acquire for a switch (which would defer its reply and leave the desktop black).
    let isPreview: Bool
    /// The geometry (points) and backing scale the layer tree was last laid out for,
    /// so a re-acquire at a new resolution re-frames the layers.
    var destSize: CGSize
    var scaleFactor: CGFloat
    /// A `VideoRenderer.create` is in flight for this surface. Stops a racing acquire
    /// from building a duplicate renderer on the same root layer.
    var rendererPending = false
    var reloadOnInstall = false
}

/// Owns every hosted surface's resources, keyed by surface. Playback decisions live in
/// `PlaybackStore`; this is only the mechanism the acquire/invalidate protocol drives.
final class SurfaceRegistry: Sendable {
    static let shared = SurfaceRegistry()

    private struct Contents: @unchecked Sendable {
        var surfaces: [SurfaceKey: HostedSurface] = [:]
        /// WallpaperID UUID → surface, learned at acquire, so `invalidate(UUID)` and
        /// `update(UUID)` resolve their surface.
        var keyForWallpaperUUID: [UUID: SurfaceKey] = [:]
        var cacheDirectoryURL: URL?
    }

    private let lock = OSAllocatedUnfairLock(initialState: Contents())

    private init() {}

    // MARK: - Surfaces

    func surface(for key: SurfaceKey) -> HostedSurface? {
        lock.withLock { $0.surfaces[key] }
    }

    func install(_ surface: HostedSurface, for key: SurfaceKey) {
        lock.withLock { $0.surfaces[key] = surface }
    }

    /// Every hosted surface's key, for a pass over all surfaces outside the lock.
    var surfaceKeys: [SurfaceKey] {
        lock.withLock { Array($0.surfaces.keys) }
    }

    /// Claim the right to create this surface's renderer. True only when the surface
    /// has no renderer and no create in flight, in which case a create is marked
    /// pending. This is what keeps racing desktop + preview acquires to one renderer.
    func claimRendererCreate(for key: SurfaceKey) -> Bool {
        let claimed = lock.withLock { contents -> Bool in
            guard var surface = contents.surfaces[key] else { return false }
            if surface.renderer != nil || surface.rendererPending {
                return false
            }
            surface.rendererPending = true
            contents.surfaces[key] = surface
            return true
        }
        traceLog("  [claimRendererCreate] \(key) → \(claimed ? "CLAIMED" : "denied (renderer exists or create pending)")")
        return claimed
    }

    /// Release a create claim without installing a renderer (the create threw).
    func clearRendererPending(for key: SurfaceKey, contextID: UInt32) {
        lock.withLock { contents in
            if contents.surfaces[key]?.contextId == contextID {
                contents.surfaces[key]?.rendererPending = false
            }
        }
    }

    /// A library edit can tear down the claimed context while its renderer is being created.
    func installRenderer(_ renderer: VideoRenderer, videoID: String?, for key: SurfaceKey, contextID: UInt32) async -> Bool {
        let needsReload = lock.withLock { contents -> Bool? in
            guard var surface = contents.surfaces[key], surface.contextId == contextID,
                  surface.rendererPending, surface.renderer == nil else { return nil }
            surface.renderer = renderer
            surface.videoID = videoID
            surface.rendererPending = false
            let needsReload = surface.reloadOnInstall
            surface.reloadOnInstall = false
            contents.surfaces[key] = surface
            return needsReload
        }
        guard let needsReload else { return false }
        guard needsReload else { return true }
        return await withCheckedContinuation { ready in
            Lifecycle.queue.async { [self] in
                guard let surface = surface(for: key), surface.renderer === renderer else {
                    ready.resume(returning: false)
                    return
                }
                reload(renderer, for: key, choice: ShuffleController.shared.resolveChoice(surface.videoID))
                ready.resume(returning: true)
            }
        }
    }

    /// Record a surface's geometry, returning the surface only when it changed since
    /// the layers were last laid out.
    func updateGeometryIfChanged(destSize: CGSize, scaleFactor: CGFloat, for key: SurfaceKey) -> HostedSurface? {
        lock.withLock { contents -> HostedSurface? in
            guard var surface = contents.surfaces[key] else { return nil }
            if surface.destSize == destSize, surface.scaleFactor == scaleFactor {
                return nil
            }
            surface.destSize = destSize
            surface.scaleFactor = scaleFactor
            contents.surfaces[key] = surface
            return surface
        }
    }

    /// Record the choice a surface shows after an in-place `switchVideo`.
    func updateVideoID(_ videoID: String?, for key: SurfaceKey) {
        lock.withLock { $0.surfaces[key]?.videoID = videoID }
    }

    /// Run `body` for each renderer, outside the lock.
    func forEachRenderer(_ body: (VideoRenderer) -> Void) {
        let renderers = lock.withLock { $0.surfaces.values.compactMap(\.renderer) }
        renderers.forEach(body)
    }

    /// Stop removed choices and reload the remaining renderers after a library change.
    func reconcileLibrary() {
        let state = PlaybackStore.snapshot
        let hosted = lock.withLock { $0.surfaces.values.compactMap(\.videoID) }
        for id in Set(hosted + [state.lastVideoID].compactMap(\.self) + state.shufflePicks.values)
            where PathSafety.isValidEntryID(id) && VideoLibrary.shared.videoURL(for: id) == nil {
            removeSurfaces(showing: id)
            PlaybackStore.post(.videoRemoved(id))
        }

        // Re-pick each Shuffle tile, and drop its surfaces when it has nothing to play.
        let shuffle = ShuffleController.shared
        var shufflePicks = [String: String]()
        for choice in Set(hosted) where isShuffleChoice(choice) {
            let pick = shuffle.resolveChoice(choice)
            PlaybackStore.post(.shufflePicked(pick, choice: choice))
            if let pick {
                shufflePicks[choice] = pick
            } else {
                removeSurfaces(showing: choice)
                shuffle.syncActiveWithSurfaces()
            }
        }
        for key in surfaceKeys {
            let surface = lock.withLock { contents in
                if contents.surfaces[key]?.rendererPending == true {
                    contents.surfaces[key]?.reloadOnInstall = true
                }
                return contents.surfaces[key]
            }
            guard let surface else { continue }
            if let renderer = surface.renderer {
                reload(renderer, for: key, choice: surface.videoID.flatMap { shufflePicks[$0] } ?? surface.videoID)
            }
            refreshBMPSnapshot(for: key)
        }
    }

    private func reload(_ renderer: VideoRenderer, for key: SurfaceKey, choice: String?) {
        guard let url = findVideoURL(forChoice: choice) else { return }
        let selector = VideoSourceSelection(choice: choice, fallback: url)
        let state = PlaybackStore.snapshot
        let mode = state.surfaces[key]?.appearance ?? .automatic
        let source = selector.pair?.url(dark: mode.usesDark(systemDark: state.systemDark)) ?? url
        renderer.reload(to: source, selector: selector)
    }

    /// Whether any surface shows the given choice.
    func hasSurface(showing videoID: String) -> Bool {
        lock.withLock { $0.surfaces.values.contains { $0.videoID == videoID } }
    }

    /// Renderers of the surfaces showing the given choice (e.g. the shuffle choice).
    func renderers(showing videoID: String) -> [VideoRenderer] {
        lock.withLock { contents in
            contents.surfaces.values.filter { $0.videoID == videoID }.compactMap(\.renderer)
        }
    }

    /// Like `renderers(showing:)`, with whether the agent still holds a WallpaperID for
    /// each surface. One it invalidated is off screen, waiting out its teardown grace.
    func renderersWithLiveness(showing videoID: String) -> [(renderer: VideoRenderer, isLive: Bool)] {
        lock.withLock { contents in
            let live = Set(contents.keyForWallpaperUUID.values)
            return contents.surfaces.filter { $0.value.videoID == videoID }.compactMap { key, surface in
                surface.renderer.map { ($0, live.contains(key)) }
            }
        }
    }

    /// Tear down every surface showing a choice that left the library.
    private func removeSurfaces(showing videoID: String) {
        let removed = lock.withLock { contents -> [SurfaceKey: HostedSurface] in
            let matches = contents.surfaces.filter { $0.value.videoID == videoID }
            for key in matches.keys {
                contents.surfaces[key] = nil
            }
            return matches
        }
        for (key, surface) in removed {
            surface.renderer?.stop()
            invalidateRemoteContext(surface.caContext)
            PlaybackStore.post(.surfaceRemoved(key))
        }
    }

    /// Stop one surface's renderer and invalidate its context, leaving the others
    /// playing. Returns whether there was anything to tear down.
    @discardableResult
    func tearDown(_ key: SurfaceKey) -> Bool {
        guard let removed = lock.withLock({ $0.surfaces.removeValue(forKey: key) }) else { return false }
        removed.renderer?.stop()
        invalidateRemoteContext(removed.caContext)
        return true
    }

    var count: Int {
        lock.withLock { $0.surfaces.count }
    }

    /// Whether this display already has a live renderer in the same role (preview or
    /// desktop): an existing Phosphene surface WallpaperAgent keeps compositing in the
    /// same `CALayerHost` while the new context comes up. On a cold start (nothing to
    /// hold for this role) the acquire replies as soon as the poster still is up; on a
    /// same-role switch it defers the reply until the new context renders video.
    func hasLiveRenderer(onDisplay displayID: UInt32, isPreview: Bool) -> Bool {
        lock.withLock { contents in
            contents.surfaces.values.contains { $0.displayID == displayID && $0.renderer != nil && $0.isPreview == isPreview }
        }
    }

    // MARK: - WallpaperID mapping

    func register(wallpaperID uuid: UUID, as key: SurfaceKey) {
        lock.withLock { $0.keyForWallpaperUUID[uuid] = key }
    }

    func key(forWallpaperID uuid: UUID) -> SurfaceKey? {
        lock.withLock { $0.keyForWallpaperUUID[uuid] }
    }

    func forget(wallpaperID uuid: UUID) {
        lock.withLock { _ = $0.keyForWallpaperUUID.removeValue(forKey: uuid) }
    }

    // MARK: - Cache directory

    /// The agent-provided cache directory from the latest acquire, where the BMP
    /// snapshot for the lock-screen fallback goes.
    var cacheDirectoryURL: URL? {
        get { lock.withLock { $0.cacheDirectoryURL } }
        set { lock.withLock { $0.cacheDirectoryURL = newValue } }
    }
}

/// Force the WindowServer to reclaim a remote `CAContext`. Dropping our reference is
/// not enough: WallpaperAgent's `CALayerHost` keeps the layer tree resident in the
/// render server until the context is explicitly invalidated, so every switch would
/// otherwise pin a tree (escalating composite cost / gray, reset only by
/// `killall WallpaperAgent`).
func invalidateRemoteContext(_ caContext: AnyObject) {
    let sel = NSSelectorFromString("invalidate")
    guard let object = caContext as? NSObject, object.responds(to: sel) else { return }
    object.perform(sel)
}
