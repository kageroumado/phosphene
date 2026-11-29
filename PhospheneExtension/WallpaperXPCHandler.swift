import AppKit
import AVFoundation
import CoreMedia
import os
import QuartzCore

/// Carries a non-Sendable value (e.g. a `CALayer`) into a `Task` without tainting the
/// closure's isolation region. `nonisolated(unsafe)` on a local isn't enough under Swift 6.2
/// region-based isolation — capturing the raw layer merges other (Sendable) captures like
/// `videoURL` into a non-Sendable region, which then trips the `sending` checker across the
/// sibling BMP-snapshot Task. Boxing makes the capture genuinely Sendable.
struct SendableBox<T>: @unchecked Sendable { let value: T }

/// Process-wide serialization for wallpaper lifecycle XPC. Every connection gets its
/// own `WallpaperXPCHandler`, but the Agent multiplexes desktop + Settings-preview +
/// thumbnail connections, so lifecycle callbacks (acquire/update/invalidate/choice
/// change) can otherwise interleave across connections. We funnel them all through ONE
/// serial queue — mirroring Apple's single `Controller`-actor `AsyncQueue` — so an
/// invalidate can't slip between the halves of an acquire.
enum Lifecycle {
    static let queue = DispatchQueue(label: "glass.kagerou.phosphene.lifecycle")

    /// Pending per-surface teardown timers. Touched only on `queue`.
    nonisolated(unsafe) static var teardownTimers: [SurfaceKey: DispatchWorkItem] = [:]

    /// Grace between an invalidate of a display's LIVE wallpaper and actually tearing it
    /// down. A re-acquire (display woke / switched) cancels it; only a display that stays
    /// gone (asleep/removed) lets it fire. Short enough to save power promptly, long enough
    /// to ride out a brief sleep/wake flicker.
    static let teardownGrace: TimeInterval = 15.0
}

/// Arm (or re-arm) the teardown timer for a surface that was invalidated.
/// Must be called on `Lifecycle.queue`.
private func scheduleTeardown(for key: SurfaceKey) {
    Lifecycle.teardownTimers[key]?.cancel()
    let item = DispatchWorkItem {
        Lifecycle.teardownTimers[key] = nil
        let torn = SurfaceRegistry.shared.tearDown(key)
        PlaybackStore.post(.surfaceRemoved(key))
        extensionLog("  [teardown] grace fired for \(key) → \(torn ? "stopped renderer + invalidated CAContext" : "nothing to tear down")")
        ShuffleController.shared.syncActiveWithSurfaces()
    }
    Lifecycle.teardownTimers[key] = item
    Lifecycle.queue.asyncAfter(deadline: .now() + Lifecycle.teardownGrace, execute: item)
}

/// Cancel a surface's pending teardown because it was re-acquired.
/// Must be called on `Lifecycle.queue`.
private func cancelTeardown(for key: SurfaceKey) {
    if let item = Lifecycle.teardownTimers.removeValue(forKey: key) {
        item.cancel()
        extensionLog("  [teardown] cancelled pending teardown for \(key) (re-acquired)")
    }
}

final class WallpaperXPCHandler: NSObject, WallpaperExtensionXPCProtocol {
    /// Proxy to call methods on WallpaperAgent (ping, invalidateSnapshots, etc.).
    /// Lock-backed: it's assigned in `accept(connection:)` and nilled from the
    /// invalidation queue, while XPC callbacks read it from the message queue.
    /// The proxy existential isn't Sendable, so this uses a plain `NSLock` around
    /// `nonisolated(unsafe)` storage rather than `OSAllocatedUnfairLock` (whose
    /// `withLock` body is `@Sendable` and would reject the non-Sendable value).
    private let agentProxyLock = NSLock()
    private nonisolated(unsafe) var _agentProxy: (any WallpaperExtensionProxyXPCProtocol)?
    var agentProxy: (any WallpaperExtensionProxyXPCProtocol)? {
        get { agentProxyLock.lock(); defer { agentProxyLock.unlock() }; return _agentProxy }
        set { agentProxyLock.lock(); defer { agentProxyLock.unlock() }; _agentProxy = newValue }
    }

    /// PID of the peer on this connection (WallpaperAgent vs. Settings preview vs.
    /// the thumbnail service), set in `accept(connection:)`. Logged so acquire and
    /// invalidation can be attributed to a specific connection.
    var connectionPID: Int32 = -1

    /// Whether this connection's most recent acquire was a Settings *preview*
    /// (`isPreview: true`). A preview connection reports its own presentation state
    /// (which idles/toggles as the picker is interacted with), and since every
    /// connection shares the one desktop renderer, letting a preview's `update()`
    /// apply pause policy would freeze the visible desktop wallpaper. Preview
    /// connections therefore don't drive playback; only the live desktop connection
    /// (`isPreview: false`) does.
    private var acquiredAsPreview = false

    /// Whether any exported method has been invoked on this connection. Read by the
    /// invalidationHandler: a connection that is accepted and invalidated without ever
    /// serving a method is "empty" — the WallpaperAgent spiral-of-death signal
    /// (see SpiralRecovery). Set synchronously at each method's entry, before any queue hop.
    private let servedMethod = OSAllocatedUnfairLock(initialState: false)
    var didServeMethod: Bool {
        servedMethod.withLock { $0 }
    }

    /// Mark this connection as healthy (a real method arrived) and clear any spiral run.
    /// Call first thing in every exported entry point.
    private func markServed() {
        servedMethod.withLock { $0 = true }
        SpiralRecovery.noteHealthyConnection()
    }

    // MARK: - Lifecycle

    /// Stable per-display surface UUID for the rare acquire that carries no WallpaperID — so
    /// such acquires still collapse to one context per display (old behavior) instead of
    /// minting a fresh context each time. Encodes the displayID into a fixed UUID layout.
    static func fallbackSurfaceUUID(forDisplay displayID: UInt32) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", displayID))
            ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    func acquire(withId id: Any?, request: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        markServed()
        nonisolated(unsafe) let unsafeRequest = request
        nonisolated(unsafe) let unsafeID = id
        nonisolated(unsafe) let handler = self
        Lifecycle.queue.async { handler.acquireBody(id: unsafeID, request: unsafeRequest, reply: reply) }
    }

    private typealias AcquireDestination = (size: CGSize, scale: CGFloat, isPreview: Bool, displayID: UInt32?)
    private typealias AcquireReply = @Sendable (Any?, (any Error)?) -> Void

    /// Source and poster lookup are lazy so a same-choice re-acquire can reuse its renderer.
    private final class Acquisition {
        let key: SurfaceKey
        let destination: AcquireDestination
        let choice: String?
        let hasWallpaperID: Bool

        private let renderChoice: String?
        private let usesDark: () -> Bool

        init(key: SurfaceKey, destination: AcquireDestination, choice: String?, hasWallpaperID: Bool, renderChoice: String?, usesDark: @escaping () -> Bool) {
            self.key = key
            self.destination = destination
            self.choice = choice
            self.hasWallpaperID = hasWallpaperID
            self.renderChoice = renderChoice
            self.usesDark = usesDark
        }

        lazy var selection = findVideoURL(forChoice: renderChoice).map { VideoSourceSelection(choice: renderChoice, fallback: $0) }
        lazy var videoURL = selection?.pair?.url(dark: usesDark()) ?? selection?.fallback
        lazy var seedSource = videoURL.flatMap(FileIdentity.init(of:))
        lazy var cachedStill = loadCachedSnapshotImage(
            forChoice: choice, source: seedSource, videoURL: videoURL, pair: selection?.pair,
            width: Int(destination.size.width * destination.scale), height: Int(destination.size.height * destination.scale),
        )
    }

    private func acquireBody(id: Any?, request: Any?, reply: @escaping AcquireReply) {
        traceLog("=== ACQUIRE ===")

        let destination = Self.acquireDestination(from: request)
        let (destSize, scaleFactor, isPreview, displayID) = destination
        let (choiceConfiguration, choiceFiles) = Self.acquireChoice(from: request)
        traceLog(
            "  destination: \(destSize) @\(scaleFactor)x, isPreview: \(isPreview), pid: \(connectionPID), "
                + "choice: \(choiceConfiguration ?? "nil"), files: \(choiceFiles)",
        )

        // Native shuffle: adopt the frequency the host sent (optionValues in the
        // descriptor; absent until the user touches the picker), then resolve the
        // sentinel to the concrete video this surface should render. Surfaces keep
        // the raw choice so re-acquires and switch decisions compare correctly.
        let shuffleFrequency = extractPickerOptionValue("shuffleFrequency", fromRequest: request)
        ShuffleController.shared.noteAcquire(choice: choiceConfiguration, frequencyID: shuffleFrequency)
        let renderChoice = ShuffleController.shared.resolveChoice(choiceConfiguration)
        acquiredAsPreview = isPreview

        // Each WallpaperID (a Space, the lock-screen surface, or a Settings preview) is its
        // own hosted surface with its own CAContext; see `SurfaceKey`. An id without a UUID
        // falls back to a per-display constant.
        let displayID0 = displayID ?? 0
        let wallpaperUUID = extractWallpaperUUID(fromID: id)
        let surfaceUUID = wallpaperUUID ?? Self.fallbackSurfaceUUID(forDisplay: displayID0)
        let key = SurfaceKey(displayID: displayID0, surfaceUUID: surfaceUUID)
        let role: SurfaceRole = isPreview ? .preview : .desktop
        let registry = SurfaceRegistry.shared
        registry.register(wallpaperID: surfaceUUID, as: key)
        if let choiceConfiguration, isShuffleChoice(choiceConfiguration), let renderChoice {
            PlaybackStore.post(.shufflePicked(renderChoice, choice: choiceConfiguration))
        }
        let rawAppearance = extractPickerOptionValue(PairAppearanceMode.optionID, fromRequest: request)
        let appearance = rawAppearance.flatMap(PairAppearanceMode.init(rawValue:)) ?? .automatic
        let systemDark = extractSystemDark(fromRequest: request)
        if let systemDark {
            PlaybackStore.post(.systemAppearanceChanged(dark: systemDark))
        }
        PlaybackStore.post(.surfaceAcquired(key, displayID: displayID, role: role, choice: choiceConfiguration, appearance: appearance))
        // A re-acquire of this surface (display woke / preview refresh / switch) cancels
        // its pending teardown, so a brief invalidate→re-acquire flicker doesn't drop it.
        cancelTeardown(for: key)

        let acquisition = Acquisition(
            key: key, destination: destination, choice: choiceConfiguration,
            hasWallpaperID: wallpaperUUID != nil, renderChoice: renderChoice,
        ) {
            appearance.usesDark(systemDark: systemDark ?? PlaybackStore.snapshot.systemDark)
        }
        if Bisect.stillOnly {
            acquireStillOnlyBisect(acquisition, videoURL: acquisition.videoURL, cachedStill: acquisition.cachedStill, reply: reply)
        } else if let existing = registry.surface(for: key) {
            reuseSurface(existing, for: acquisition, reply: reply)
        } else {
            createSurface(for: acquisition, reply: reply)
        }
    }

    private static func acquireDestination(from request: Any?) -> AcquireDestination {
        // Extract destination size from WallpaperCreationRequestXPC
        var destSize = CGSize(width: 2_560, height: 1_440) // fallback
        var scaleFactor: CGFloat = 2.0
        var isPreview = false
        var displayID: UInt32?
        if let reqObj = request as? NSObject {
            let mirror = Mirror(reflecting: reqObj)
            for child in mirror.children {
                let reqMirror = Mirror(reflecting: child.value)
                for prop in reqMirror.children {
                    if prop.label == "destination" {
                        let destMirror = Mirror(reflecting: prop.value)
                        for destProp in destMirror.children {
                            if destProp.label == "size", let size = destProp.value as? CGSize {
                                destSize = size
                            } else if destProp.label == "scaleFactor", let sf = destProp.value as? CGFloat {
                                scaleFactor = sf
                            } else if destProp.label == "directDisplayID", let did = destProp.value as? UInt32 {
                                displayID = did
                            }
                        }
                    } else if prop.label == "isPreview", let preview = prop.value as? Bool {
                        isPreview = preview
                    } else if prop.label == "cacheDirectory", let url = prop.value as? URL {
                        SurfaceRegistry.shared.cacheDirectoryURL = url
                    }
                }
            }
        }
        return (destSize, scaleFactor, isPreview, displayID)
    }

    private static func acquireChoice(from request: Any?) -> (String?, [URL]) {
        // Extract choice configuration and files from descriptor via Mirror traversal
        // Path: WallpaperCreationRequestXPC.rawValue.descriptor.{configuration, files}
        var choiceConfiguration: String?
        var choiceFiles: [URL] = []
        if let reqObj = request as? NSObject {
            let mirror = Mirror(reflecting: reqObj)
            if let rawValue = mirror.children.first?.value {
                let rawMirror = Mirror(reflecting: rawValue)
                for prop in rawMirror.children where prop.label == "descriptor" {
                    let descMirror = Mirror(reflecting: prop.value)
                    for descProp in descMirror.children {
                        if descProp.label == "configuration" {
                            if let data = descProp.value as? Data, !data.isEmpty {
                                choiceConfiguration = String(data: data, encoding: .utf8)
                            }
                        } else if descProp.label == "files", let urls = descProp.value as? [URL] {
                            choiceFiles = urls
                        }
                    }
                }
            }
            // If direct Mirror didn't work, try string description parsing as fallback
            if choiceConfiguration == nil {
                let desc = String(describing: reqObj)
                // Look for our identifier in the description
                if let idRange = desc.range(of: "identifier: \"") {
                    let after = desc[idRange.upperBound...]
                    if let endQuote = after.firstIndex(of: "\"") {
                        let identifier = String(after[..<endQuote])
                        traceLog("  [Choice] Fallback extraction from description: identifier=\(identifier)")
                        choiceConfiguration = identifier
                    }
                }
            }
        }

        return (choiceConfiguration, choiceFiles)
    }

    private func reuseSurface(_ existing: HostedSurface, for acquisition: Acquisition, reply: @escaping AcquireReply) {
        let (key, choiceConfiguration) = (acquisition.key, acquisition.choice)
        let (destSize, scaleFactor, _, _) = acquisition.destination
        let registry = SurfaceRegistry.shared
        traceLog(
            "  [acquire] REUSE ctx=\(existing.contextId) \(key) storedVideoID=\(existing.videoID ?? "nil") "
                + "newChoice=\(choiceConfiguration ?? "nil") renderer=\(existing.renderer.map { "#\($0.debugID)" } ?? "nil")",
        )

        // Geometry may have changed since this surface was created: a bigger or
        // smaller display reconnected, or the display switched resolution. Re-frame
        // the root and renderer layers before re-hosting (issue #21).
        if let resized = registry.updateGeometryIfChanged(destSize: destSize, scaleFactor: scaleFactor, for: key) {
            layOutSurface(resized, destSize: destSize, scaleFactor: scaleFactor)
            extensionLog("  [acquire] REUSE geometry changed → resized \(key) to \(destSize) @\(scaleFactor)x")
        }
        reconcileSurfaceGeometry(for: key, because: "re-acquire")

        guard let replyObj = createRemoteContextXPC(contextId: existing.contextId) else {
            reply(nil, NSError(domain: "PhospheneExtension", code: 3, userInfo: nil)); return
        }
        reply(replyObj, nil)

        if ColorDiag.enabled {
            colorDiagInstall(rootLayer: existing.rootLayer, for: key); return
        }

        if existing.videoID == choiceConfiguration, existing.renderer != nil {
            refreshBMPSnapshot(for: key)
            traceLog("  [acquire] same choice (\(choiceConfiguration ?? "nil")) and renderer present → no swap")
            return
        }
        guard let videoURL = acquisition.videoURL, let selector = acquisition.selection else {
            traceLog("  [acquire] no video for new choice, keeping current")
            return
        }
        extensionLog("  [acquire] switching to \(videoURL.lastPathComponent) (renderer \(existing.renderer != nil ? "present → switchVideo" : "nil → create"))")
        if let renderer = existing.renderer {
            // Switch in place on the already-hosted display layer: a new
            // AVSampleBufferDisplayLayer added to a hosted context doesn't composite.
            renderer.switchVideo(to: videoURL, selector: selector)
            registry.updateVideoID(choiceConfiguration, for: key)
        } else if registry.claimRendererCreate(for: key) {
            let boxedRoot = SendableBox(value: existing.rootLayer)
            let cachedStill = acquisition.cachedStill
            let seedSource = acquisition.seedSource
            let contextID = existing.contextId
            Task(name: "Attach renderer \(key)") {
                let renderer: VideoRenderer
                do {
                    renderer = try await VideoRenderer.create(rootLayer: boxedRoot.value, videoURL: videoURL, stillImage: cachedStill, seedSource: seedSource)
                } catch {
                    extensionLog("  [Renderer] swap create failed: \(error)")
                    SurfaceRegistry.shared.clearRendererPending(for: key, contextID: contextID)
                    return
                }
                await renderer.setVariantSelector(selector)
                guard await SurfaceRegistry.shared.installRenderer(renderer, videoID: choiceConfiguration, for: key, contextID: contextID) else {
                    renderer.stop()
                    return
                }
                await PlaybackStore.shared.follow(renderer, surface: key)
                await renderer.start()
            }
        } else {
            traceLog("  [acquire] renderer create already in flight for \(key) — skipping duplicate")
        }
        refreshBMPSnapshot(for: key)
    }

    private func createSurface(for acquisition: Acquisition, reply: @escaping AcquireReply) {
        let (key, choiceConfiguration) = (acquisition.key, acquisition.choice)
        let (destSize, scaleFactor, isPreview, displayID) = acquisition.destination
        let registry = SurfaceRegistry.shared
        guard let caContext = Self.makeRemoteContext(displayID: displayID) else {
            extensionLog("  ERROR: remote CAContext creation failed — failing acquire")
            reply(nil, NSError(domain: "PhospheneExtension", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create remote CAContext"]))
            return
        }
        let contextId = caContext.contextId

        let layerFrame = CGRect(origin: .zero, size: destSize)
        let rootLayer = CALayer()
        rootLayer.frame = layerFrame
        rootLayer.contentsScale = scaleFactor
        rootLayer.contentsGravity = .resizeAspectFill
        if let cachedStill = acquisition.cachedStill {
            rootLayer.contents = cachedStill
        }
        caContext.layer = rootLayer
        CATransaction.flush()

        guard let replyObj = createRemoteContextXPC(contextId: contextId) else {
            reply(nil, NSError(domain: "PhospheneExtension", code: 3, userInfo: nil)); return
        }

        // Install the surface now (renderer added async) so a concurrent acquire for the
        // same surface reuses this context instead of creating another.
        registry.install(
            HostedSurface(
                caContext: caContext, contextId: contextId, rootLayer: rootLayer, renderer: nil, displayID: displayID,
                videoID: choiceConfiguration, isPreview: isPreview, destSize: destSize, scaleFactor: scaleFactor,
            ),
            for: key,
        )
        extensionLog("  Created context \(contextId) for \(key) at \(destSize) @\(scaleFactor)x")
        reconcileSurfaceGeometry(for: key, because: "acquire")

        // The XPC reply is deferred until the new context displays video. WallpaperAgent
        // hosts a context only after it receives the reply and keeps compositing the old
        // wallpaper's context until then; replying early made it swap to a context that
        // wasn't rendering yet (a blink / still-flash / zoom on every switch). Every
        // branch below replies exactly once, so the acquire can never hang.

        if ColorDiag.enabled {
            reply(replyObj, nil); colorDiagInstall(rootLayer: rootLayer, for: key); return
        }

        guard let videoURL = acquisition.videoURL, let selector = acquisition.selection else {
            // No video file: solid gradient fallback. Static, so it's ready at once.
            Self.showGradient(on: rootLayer, frame: layerFrame, scaleFactor: scaleFactor)
            reply(replyObj, nil)
            extensionLog("  No video file found — solid color fallback")
            return
        }
        startRenderer(
            for: acquisition, rootLayer: rootLayer, contextId: contextId,
            media: (videoURL, selector), replyObj: replyObj, reply: reply,
        )
    }

    private static func makeRemoteContext(displayID: UInt32?) -> CAContext? {
        var contextOptions: [String: Any] = [:]
        if let did = displayID {
            contextOptions["displayId"] = did
        }
        let caContextRaw: Any? = contextOptions.isEmpty
            ? CAContext.remoteContext()
            : CAContext.perform(NSSelectorFromString("remoteContextWithOptions:"), with: contextOptions)?.takeUnretainedValue()
        guard let caContext = caContextRaw as? CAContext, caContext.contextId != 0 else { return nil }
        return caContext
    }

    private static func showGradient(on rootLayer: CALayer, frame: CGRect, scaleFactor: CGFloat) {
        let gradientLayer = CAGradientLayer()
        gradientLayer.colors = [
            CGColor(red: 0.2, green: 0.0, blue: 0.5, alpha: 1.0),
            CGColor(red: 0.0, green: 0.3, blue: 0.7, alpha: 1.0),
            CGColor(red: 0.0, green: 0.6, blue: 0.4, alpha: 1.0),
        ]
        gradientLayer.startPoint = CGPoint(x: 0, y: 0)
        gradientLayer.endPoint = CGPoint(x: 1, y: 1)
        gradientLayer.frame = frame
        gradientLayer.contentsScale = scaleFactor
        CATransaction.begin(); CATransaction.setDisableActions(true)
        rootLayer.addSublayer(gradientLayer)
        CATransaction.commit(); CATransaction.flush()
    }

    private func startRenderer(
        for acquisition: Acquisition, rootLayer: CALayer, contextId: UInt32,
        media: (URL, VideoSourceSelection), replyObj: AnyObject, reply: @escaping AcquireReply,
    ) {
        let (videoURL, selector) = media
        // Cold start = no Phosphene surface in the same role (preview vs. live desktop) on
        // this display that the agent could keep compositing during the swap. On a switch
        // the outgoing context is ours and stays hosted (teardown grace) until we reply.
        // On a cold start the agent shows whatever our context holds the instant it hosts
        // it, and `rootLayer.contents` is black cross-process (only IOSurface-backed
        // AVSampleBufferDisplayLayer content composites remotely — see
        // Research/wallpaper-extension-issue13-and-rendering-findings.md). So a cold start
        // replies as soon as `VideoRenderer.create()` has seeded the IOSurface still, and a
        // switch waits for the first video frame.
        //
        // Filtering by role fixes the WallpaperAgent-restart ordering: a preview-first,
        // desktop-second boot must not make the desktop acquire look like a switch, since
        // the desktop CALayerHost has never hosted anything of ours.
        let (key, choiceConfiguration) = (acquisition.key, acquisition.choice)
        let registry = SurfaceRegistry.shared
        let coldStart = !registry.hasLiveRenderer(onDisplay: key.displayID, isPreview: acquisition.destination.isPreview)

        // Claim this surface's single create slot; a racing acquire that lost skips.
        if registry.claimRendererCreate(for: key) {
            traceLog("  Setting up VideoRenderer with: \(videoURL.lastPathComponent) (coldStart=\(coldStart))")
            let boxedRoot = SendableBox(value: rootLayer)
            let boxedReply = SendableBox(value: replyObj)
            let canHandoff = !coldStart && acquisition.hasWallpaperID
            let cachedStill = acquisition.cachedStill
            let seedSource = acquisition.seedSource
            Task(name: "Create renderer \(key)") {
                let renderer: VideoRenderer
                do {
                    renderer = try await VideoRenderer.create(rootLayer: boxedRoot.value, videoURL: videoURL, stillImage: cachedStill, seedSource: seedSource)
                } catch {
                    extensionLog("  [Renderer] Failed to create: \(error)")
                    SurfaceRegistry.shared.clearRendererPending(for: key, contextID: contextId)
                    reply(boxedReply.value, nil) // unblock the acquire regardless
                    return
                }
                await renderer.setVariantSelector(selector)
                guard await SurfaceRegistry.shared.installRenderer(renderer, videoID: choiceConfiguration, for: key, contextID: contextId) else {
                    renderer.stop()
                    reply(nil, CocoaError(.userCancelled))
                    return
                }
                // Cold start: the IOSurface still is seeded and flushed, so the agent can
                // host our context without a black gap while the video comes up over it.
                let repliedWithStill = coldStart && renderer.seededStill && seedSource == FileIdentity(of: videoURL)
                if repliedWithStill {
                    reply(boxedReply.value, nil)
                    traceLog("  [acquire] cold start → replied after still seeded for \(videoURL.lastPathComponent)")
                }
                await PlaybackStore.shared.follow(renderer, surface: key)
                let handoff: VideoRenderer.StartHandoff? = if canHandoff, let pair = selector.pair, let choiceConfiguration {
                    Self.appearanceHandoff(to: key, choice: choiceConfiguration, pair: pair, renderer: renderer)
                } else {
                    nil
                }
                await renderer.start(handoff: handoff)
                // Switch: reply once the first frame is composited.
                if !repliedWithStill {
                    reply(boxedReply.value, nil)
                }
            }
        } else {
            traceLog("  [acquire] renderer create already in flight for \(key) — skipping duplicate (create path)")
            reply(replyObj, nil)
        }
        refreshBMPSnapshot(for: key)
    }

    private static func appearanceHandoff(
        to key: SurfaceKey, choice: String, pair: PairRendition, renderer: VideoRenderer,
    ) -> VideoRenderer.StartHandoff? {
        @Sendable
        func predecessor(in state: PlaybackState) -> (key: SurfaceKey, surface: Surface)? {
            guard let current = state.surfaces[key], let displayID = current.displayID,
                  current.choice == choice, current.activity == .active,
                  let previous = state.surfaces.lazy.filter({ $0.key != key && $0.value.displayID == displayID && $0.value.role == current.role })
                      .max(by: { $0.value.generation < $1.value.generation }),
                  previous.value.generation < current.generation, previous.value.choice == choice,
                  previous.value.activity == .active, previous.value.mode == current.mode else { return nil }
            return (previous.key, previous.value)
        }

        let state = PlaybackStore.snapshot
        let registry = SurfaceRegistry.shared
        guard let previous = predecessor(in: state), let current = state.surfaces[key],
              let donor = registry.surface(for: previous.key)?.renderer, donor !== renderer else { return nil }
        let isCurrent: @Sendable () -> Bool = {
            let state = PlaybackStore.snapshot
            guard let latest = predecessor(in: state), latest.key == previous.key,
                  latest.surface.generation == previous.surface.generation, state.surfaces[key]?.generation == current.generation,
                  registry.key(forWallpaperID: previous.key.surfaceUUID) == previous.key,
                  registry.key(forWallpaperID: key.surfaceUUID) == key,
                  let prior = registry.surface(for: previous.key), prior.videoID == choice, prior.renderer === donor,
                  let replacement = registry.surface(for: key), replacement.videoID == choice,
                  prior.isPreview == (current.role == .preview), replacement.isPreview == prior.isPreview else { return false }
            return replacement.renderer === renderer
        }
        guard isCurrent() else { return nil }
        return VideoRenderer.StartHandoff(
            predecessor: donor, pair: pair, wantsDark: current.appearance.usesDark(systemDark: state.systemDark), isCurrent: isCurrent,
        )
    }

    /// Bisection acquire: identical CAContext reuse/create/reply as `acquireBody`, but
    /// hosts a still (via `bisectShowStill`) instead of a VideoRenderer. Runs on
    /// `Lifecycle.queue`. See StillBisect.swift.
    private func acquireStillOnlyBisect(_ acquisition: Acquisition, videoURL: URL?, cachedStill: CGImage?, reply: AcquireReply) {
        let (key, choice) = (acquisition.key, acquisition.choice)
        let (destSize, scaleFactor, _, displayID) = acquisition.destination
        if let existing = SurfaceRegistry.shared.surface(for: key) {
            traceLog("  [bisect] REUSE ctx=\(existing.contextId) display=\(key.displayID) stored=\(existing.videoID ?? "nil") new=\(choice ?? "nil")")
            guard let replyObj = createRemoteContextXPC(contextId: existing.contextId) else {
                reply(nil, NSError(domain: "PhospheneExtension", code: 3, userInfo: nil)); return
            }
            reply(replyObj, nil)
            if existing.videoID == choice {
                traceLog("  [bisect] SAME choice → no re-seed")
                return
            }
            bisectShowStill(videoURL: videoURL, cachedStill: cachedStill, rootLayer: existing.rootLayer, for: key)
            SurfaceRegistry.shared.updateVideoID(choice, for: key)
            return
        }

        guard let caContext = Self.makeRemoteContext(displayID: displayID) else {
            reply(nil, NSError(domain: "PhospheneExtension", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create remote CAContext"]))
            return
        }
        let rootLayer = CALayer()
        rootLayer.frame = CGRect(origin: .zero, size: destSize)
        rootLayer.contentsScale = scaleFactor
        rootLayer.contentsGravity = .resizeAspectFill
        caContext.layer = rootLayer
        CATransaction.flush()
        guard let replyObj = createRemoteContextXPC(contextId: caContext.contextId) else {
            reply(nil, NSError(domain: "PhospheneExtension", code: 3, userInfo: nil)); return
        }
        SurfaceRegistry.shared.install(
            HostedSurface(
                caContext: caContext, contextId: caContext.contextId, rootLayer: rootLayer, renderer: nil, displayID: displayID,
                videoID: choice, isPreview: acquiredAsPreview, destSize: destSize, scaleFactor: scaleFactor,
            ),
            for: key,
        )
        reply(replyObj, nil)
        traceLog("  [bisect] CREATED ctx=\(caContext.contextId) display=\(key.displayID) choice=\(choice ?? "nil")")
        bisectShowStill(videoURL: videoURL, cachedStill: cachedStill, rootLayer: rootLayer, for: key)
    }

    func update(withId id: Any?, request: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        nonisolated(unsafe) let unsafeRequest = request
        nonisolated(unsafe) let unsafeID = id
        nonisolated(unsafe) let handler = self
        Lifecycle.queue.async { handler.updateBody(id: unsafeID, request: unsafeRequest, reply: reply) }
    }

    private func updateBody(id: Any?, request: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        // Read the enum cases through Mirror rather than a stringified description,
        // whose format changes silently. A field that can't be found reads as the
        // benign desktop-active value.
        let mode = request.flatMap { mirrorFindProperty("presentationMode", in: $0) }
            .map { PresentationMode(caseName: enumCaseName($0)) } ?? .default
        let activity = request.flatMap { mirrorFindProperty("activityState", in: $0) }
            .map { ActivityState(caseName: enumCaseName($0)) } ?? .active

        let registry = SurfaceRegistry.shared
        let uuid = extractWallpaperUUID(fromID: id)
        let key = uuid.flatMap { uuid -> SurfaceKey? in
            guard let key = registry.key(forWallpaperID: uuid), registry.surface(for: key) != nil else { return nil }
            return key
        }
        guard let update = PlaybackEvent.agentUpdate(wallpaperUUID: uuid, resolved: key, mode: mode, activity: activity) else {
            traceLog("=== UPDATE (pid \(connectionPID)) === ignored unmapped WallpaperID \(String(describing: uuid))")
            reply(nil)
            return
        }

        // Option edits can travel on the update path; adopt a shuffle-frequency
        // change without waiting for the next acquire.
        if let frequency = extractPickerOptionValue("shuffleFrequency", fromRequest: request) {
            ShuffleController.shared.noteFrequencyChange(frequency, for: key.flatMap { registry.surface(for: $0)?.videoID })
        }
        if let key, let raw = extractPickerOptionValue(PairAppearanceMode.optionID, fromRequest: request),
           let appearance = PairAppearanceMode(rawValue: raw) {
            PlaybackStore.post(.appearanceSelected(key, appearance))
        }
        let systemDark = extractSystemDark(fromRequest: request)
        if let systemDark {
            PlaybackStore.post(.systemAppearanceChanged(dark: systemDark))
        }
        PlaybackStore.post(update)
        let systemAppearance = systemDark.map { $0 ? "dark" : "light" } ?? "absent"
        extensionLog(
            "=== UPDATE (pid \(connectionPID)) === \(key.map(\.description) ?? "unaddressed → all") "
                + "mode: \(mode), activity: \(activity), systemAppearance: \(systemAppearance)",
        )
        reply(nil)
    }

    func invalidate(withId id: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        nonisolated(unsafe) let unsafeID = id
        nonisolated(unsafe) let handler = self
        Lifecycle.queue.async { handler.invalidateBody(id: unsafeID, reply: reply) }
    }

    private func invalidateBody(id: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        // Per-surface teardown after a short grace, resolved through the WallpaperID UUID
        // learned at acquire. A re-acquire of the same UUID (display sleep/wake, a quick
        // Space revisit) cancels it. Scoped to one surface, it can never black out another
        // Space, and a superseded UUID cleans up its own context instead of leaking it.
        let registry = SurfaceRegistry.shared
        guard let uuid = extractWallpaperUUID(fromID: id) else {
            extensionLog("=== INVALIDATE === no UUID in id → ignore (kept \(registry.count) surface(s))")
            reply(nil); return
        }
        guard let key = registry.key(forWallpaperID: uuid) else {
            extensionLog("=== INVALIDATE === UUID \(uuid) unknown (not ours / already forgotten) → ignore")
            reply(nil); return
        }
        registry.forget(wallpaperID: uuid)
        let choice = registry.surface(for: key).flatMap { ShuffleController.shared.resolveChoice($0.videoID) }
        let isPaired = choice.flatMap { VideoLibrary.shared.pairRendition(for: $0) } != nil
        PlaybackStore.post(.surfaceInvalidated(key, isPaired: isPaired))
        scheduleTeardown(for: key)
        extensionLog("=== INVALIDATE === \(key) → tear down in \(Lifecycle.teardownGrace)s unless re-acquired")
        reply(nil)
    }

    func snapshot(withId id: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        let requestedAt = CMClockGetTime(CMClockGetHostTimeClock())
        markServed()

        let registry = SurfaceRegistry.shared
        let uuid = extractWallpaperUUID(fromID: id)
        let key = uuid.flatMap { registry.key(forWallpaperID: $0) }
        let surface = key.flatMap { registry.surface(for: $0) }
        let renderer = surface?.renderer
        let pid = connectionPID
        Task {
            let selection: WallpaperSnapshotSelection?
            let fallbackRoute: String
            if let renderer {
                selection = await renderer.snapshotSelection(requestedAt: requestedAt)
                fallbackRoute = "no-renderer"
            } else {
                (selection, fallbackRoute) = Self.snapshotFallback(for: key, surface: surface, registry: registry)
            }
            let snapshot: (payload: AnyObject, route: String, format: OSType)? = if let selection {
                await createSnapshotViaRuntime(selection, requestedAt: requestedAt)
            } else {
                nil
            }
            reply(snapshot?.payload, nil)
            if verboseLoggingEnabled {
                let elapsed = CMClockGetTime(CMClockGetHostTimeClock()) - requestedAt
                let route = renderer == nil ? fallbackRoute : snapshot?.route ?? "unavailable"
                let format = snapshot.map { String($0.format, radix: 16) } ?? "nil"
                traceLog(
                    "[Snapshot host=\(requestedAt.seconds)] pid=\(pid) id=\(uuid?.uuidString ?? "nil") surface=\(key?.description ?? "unresolved") "
                        + "renderer=\(renderer?.debugID.description ?? "nil") route=\(route) file=\(selection?.file?.url.lastPathComponent ?? "nil") "
                        + "local=\(selection?.localTime.seconds.description ?? "nil") replyFormat=\(format) elapsed=\(elapsed.seconds)s",
                )
            }
        }
    }

    private static func snapshotFallback(
        for key: SurfaceKey?, surface: HostedSurface?, registry: SurfaceRegistry,
    ) -> (WallpaperSnapshotSelection?, String) {
        let state = PlaybackStore.snapshot
        let target = key.flatMap { state.surfaces[$0] }
        let candidates: [(choice: String, dark: Bool)] = if let choice = target?.choice ?? surface?.videoID {
            [(choice, (target?.appearance ?? .automatic).usesDark(systemDark: state.systemDark))]
        } else {
            Set(state.surfaces.keys).union(registry.surfaceKeys).compactMap { candidate in
                let surface = state.surfaces[candidate]
                guard let choice = surface?.choice ?? registry.surface(for: candidate)?.videoID else { return nil }
                return (choice, (surface?.appearance ?? .automatic).usesDark(systemDark: state.systemDark))
            }
        }
        let choices = Set(candidates.map(\.choice))
        guard choices.count <= 1 else { return (nil, "no-renderer-ambiguous") }

        let requested = choices.first ?? PlaybackReducer.published(state).currentVideoID
        let choice = PlaybackReducer.resolve(requested, in: state)
        let pair = choice.flatMap { VideoLibrary.shared.pairRendition(for: $0) }
        let appearances = Set(candidates.map(\.dark))
        guard pair == nil || appearances.count <= 1 else { return (nil, "no-renderer-ambiguous") }

        let url: URL? = if let pair {
            pair.url(dark: appearances.first ?? state.systemDark)
        } else if let choice {
            findVideoURL(forChoice: choice)
        } else {
            requested == nil ? findVideoURL(forChoice: nil) : nil
        }
        let selection = url.map { WallpaperSnapshotSelection(
            frame: .file, file: SnapshotVideoFile(url: $0, identity: FileIdentity(of: $0)), localTime: .zero,
            exactFileTime: false, hdrMode: state.prefs.hdrMode,
        ) }
        return (selection, "no-renderer")
    }

    // MARK: - Settings

    func provideSettingsViewModels(withContentTypes _: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        markServed()
        traceLog("=== PROVIDE SETTINGS VIEW MODELS ===")

        Task {
            if let result = await buildSettingsViewModelsXPC() {
                traceLog("  [Settings] Remapped to \(NSStringFromClass(type(of: result as AnyObject)))")
                reply(result, nil)
            } else {
                traceLog("  [Settings] Build failed, using empty fallback")
                reply(makeEmptyGroupsResponse(), nil)
            }
        }
    }

    // MARK: - Choices

    func addChoiceRequest(withChoiceRequest _: Any?, onBehalfOfProcess _: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        markServed()
        traceLog("=== ADD CHOICE REQUEST ===")
        reply(nil, nil)
    }

    /// WallpaperAgent routes a removal request by its case (image, folder, color,
    /// screensaver, Photos) to Apple's own providers, so none reaches a third-party
    /// extension. Local video tiles are deleted through removeDownload(for:).
    func removeChoiceRequest(withChoiceRequest _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        extensionLog("=== REMOVE CHOICE REQUEST === (not routed to third-party providers; ignored)")
        reply(nil)
    }

    func selectedChoicesDidChange(for id: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        nonisolated(unsafe) let unsafeID = id
        nonisolated(unsafe) let handler = self
        Lifecycle.queue.async { handler.selectedChoicesDidChangeBody(id: unsafeID, reply: reply) }
    }

    /// The agent sends this to Aerials but not to third-party providers on macOS 27;
    /// the acquire that follows a pick is what carries the choice. Refresh snapshots
    /// so the picker re-fetches the new video's still.
    private func selectedChoicesDidChangeBody(id _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        extensionLog("=== SELECTED CHOICES DID CHANGE ===")
        agentProxy?.invalidateSnapshots { error in
            if let error {
                extensionLog("  [Choice] invalidateSnapshots error: \(error)")
            }
        }
        reply(nil)
    }

    func invokeContextMenuAction(withMenuItemID menuItemID: Any?, groupItemID _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        let identifier = (menuItemID as? String) ?? String(describing: menuItemID ?? "nil")
        extensionLog("=== CONTEXT MENU ACTION === identifier: \(identifier)")

        let urlByAction = [
            "add-video": "phosphene://add-video",
            "manage-library": "phosphene://library",
        ]
        if let urlString = urlByAction[identifier], let url = URL(string: urlString) {
            extensionLog("  Launching companion app via NSWorkspace: \(urlString)")
            let opened = NSWorkspace.shared.open(url)
            traceLog("  NSWorkspace.open = \(opened)")
        }

        reply(nil)
    }

    // MARK: - Downloads

    func isChoiceDownloaded(with choiceID: Any?, reply: @escaping @Sendable (NSNumber?, (any Error)?) -> Void) {
        markServed()
        traceLog("isChoiceDownloaded")
        reply(NSNumber(value: Self.isLocalChoiceAvailable(choiceID)), nil)
    }

    func download(withChoiceID choiceID: Any?, reply: ((any Error)?) -> Void) -> Any? {
        markServed()
        traceLog("download")
        reply(Self.isLocalChoiceAvailable(choiceID) ? nil : CocoaError(.fileReadNoSuchFile))
        return nil
    }

    private static func isLocalChoiceAvailable(_ choiceID: Any?) -> Bool {
        guard let id = configuredChoiceID(choiceID) else { return false }
        switch id {
        case addVideoPlaceholderChoiceID: return true
        case _ where isShuffleChoice(id): return !VideoLibrary.shared.shufflePool(for: id).isEmpty
        default: return VideoLibrary.shared.isChoiceDownloaded(id)
        }
    }

    func pauseDownload(for _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func cancelDownload(for _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func resumeDownload(for _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    /// The Settings pane forwards Remove Download for purgeable local tiles.
    func removeDownload(for choiceID: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        guard let id = Self.configuredChoiceID(choiceID), PathSafety.isValidEntryID(id) else {
            reply(nil)
            return
        }
        let files = choiceID.flatMap { mirrorFindProperty("files", in: $0) as? [URL] } ?? []
        nonisolated(unsafe) let handler = self
        Lifecycle.queue.async { handler.removeDownloadBody(id: id, files: files, reply: reply) }
    }

    private func removeDownloadBody(id: String, files: [URL], reply: @escaping @Sendable ((any Error)?) -> Void) {
        let library = VideoLibrary.shared
        do {
            extensionLog("=== REMOVE DOWNLOAD === \(id)")
            try library.removeDownloadedChoice(id, files: files)
        } catch {
            reply(error)
            return
        }
        if library.scan() {
            SurfaceRegistry.shared.reconcileLibrary()
        }
        DispatchQueue.main.async { SettingsPush.libraryDidChange() }
        agentProxy?.invalidateSnapshots { error in
            if let error {
                extensionLog("  [Remove] invalidateSnapshots error: \(error)")
            }
        }
        reply(nil)
    }

    private static func configuredChoiceID(_ choiceID: Any?) -> String? {
        guard let choiceID, let configuration = mirrorFindProperty("configuration", in: choiceID) as? Data else { return nil }
        return String(data: configuration, encoding: .utf8)
    }

    // MARK: - Migration

    func migrateSelectedChoice(for _: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        traceLog("migrateSelectedChoice")
        reply(nil, nil)
    }

    func migrate(from _: Any?, to _: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        traceLog("migrate")
        reply(nil)
    }

    // MARK: - Shuffle

    func skipShuffledContent(withId id: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        markServed()
        let handled = ShuffleController.shared.skip(Self.shuffleChoice(forWallpaperID: id))
        extensionLog("=== SKIP SHUFFLED CONTENT === handled=\(handled)")
        reply(nil)
    }

    func canSkipShuffledContent(withId id: Any?, reply: @escaping @Sendable (Bool, (any Error)?) -> Void) {
        traceLog("canSkipShuffledContent")
        let shuffle = ShuffleController.shared
        reply(Self.shuffleChoice(forWallpaperID: id).map(shuffle.isActive) ?? shuffle.isActive, nil)
    }

    /// The Shuffle tile a WallpaperID's surface shows; nil when the ID names no surface
    /// of ours or its surface shows one video.
    private static func shuffleChoice(forWallpaperID id: Any?) -> String? {
        let registry = SurfaceRegistry.shared
        guard let uuid = extractWallpaperUUID(fromID: id), let key = registry.key(forWallpaperID: uuid),
              let choice = registry.surface(for: key)?.videoID, isShuffleChoice(choice) else { return nil }
        return choice
    }

    // MARK: - Debug & Notifications

    func handleDebugRequest(for _: Any?, reply: @escaping @Sendable (Any?, (any Error)?) -> Void) {
        traceLog("handleDebugRequest")
        reply(nil, nil)
    }

    func handleNotification(withNamed name: Any?, reply: @escaping @Sendable ((any Error)?) -> Void) {
        traceLog("handleNotification(\(name ?? "nil"))")
        reply(nil)
    }
}

/// The system appearance is independent of presentation mode and picker overrides.
private func extractSystemDark(fromRequest request: Any?) -> Bool? {
    guard let request, let appearance = mirrorFindProperty("systemAppearance", in: request) else { return nil }
    switch enumCaseName(appearance) {
    case "dark": return true
    case "light": return false
    default: return nil
    }
}

/// Extract the selected id of a picker option (e.g. "shuffleFrequency") from an XPC
/// request whose descriptor carries `optionValues` — a
/// `WallpaperChoiceOptionValues(values: [String: Kind])` map where a picker's value
/// is `Kind.picker(PickerValue(id:))`. The key is absent until the user touches the
/// picker; callers treat nil as "keep the declared default".
func extractPickerOptionValue(_ optionID: String, fromRequest request: Any?) -> String? {
    guard let request,
          let optionValues = mirrorFindProperty("optionValues", in: request),
          let values = mirrorFindProperty("values", in: optionValues)
    else { return nil }
    for entry in Mirror(reflecting: values).children {
        var key: String?
        var kind: Any?
        for pair in Mirror(reflecting: entry.value).children {
            if pair.label == "key" {
                key = pair.value as? String
            }
            if pair.label == "value" {
                kind = pair.value
            }
        }
        guard key == optionID, let kind else { continue }
        let kindMirror = Mirror(reflecting: kind)
        guard kindMirror.displayStyle == .enum,
              let payload = kindMirror.children.first, payload.label == "picker"
        else { return nil }
        return mirrorFindProperty("id", in: payload.value) as? String
    }
    return nil
}

/// Recursively search a value's `Mirror` for a stored property with the given
/// label, to a shallow depth. Robust to the XPC wrapper nesting, unlike scanning
/// a stringified description.
private func mirrorFindProperty(_ label: String, in value: Any, depth: Int = 0) -> Any? {
    guard depth < 6 else { return nil }
    for child in Mirror(reflecting: value).children {
        if child.label == label {
            return child.value
        }
        if let found = mirrorFindProperty(label, in: child.value, depth: depth + 1) {
            return found
        }
    }
    return nil
}

/// Extract an enum case name from a value: `.idle` → `"idle"`,
/// `.suspended(reason)` → `"suspended"`. Falls back to `String(describing:)` for
/// non-enums or payload-less cases (whose description is already the case name).
private func enumCaseName(_ value: Any) -> String {
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .enum, let label = mirror.children.first?.label {
        return label
    }
    return String(describing: value)
}
