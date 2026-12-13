import AVFoundation
import CoreMedia
import QuartzCore

/// A crossfade between two unrelated videos, both playing: the incoming one runs on
/// `crossfadeLayer` against the shared timebase while that layer fades in over the
/// outgoing one, then the layers trade places. Confined to the renderer's queue.
extension VideoRenderer {
    struct Crossfade {
        let selector: VideoSourceSelection
        let asset: AVURLAsset
        let track: AVAssetTrack
        let identity: FileIdentity?
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        /// Timebase time the incoming video's first frame is shown.
        let start: CMTime
        var lastEnqueuedEnd: CMTime
        let generation: Int
    }

    /// Lets the incoming decoder get its first frame ready before the fade begins.
    private static let crossfadeWarmup = CMTime(value: 15, timescale: 100)
    /// How far ahead of the clock the incoming feed queues frames.
    private static let crossfadeFeedLead = CMTime(value: 1, timescale: 2)

    /// Register the first crossfade slot before the remote context is first hosted, like
    /// the pair slot. Later slots are made per crossfade and discarded after it.
    func installCrossfadeLayer() {
        guard crossfadeLayer == nil else { return }
        makeCrossfadeLayer()
    }

    /// A hidden slot under the playing video, set as `crossfadeLayer`.
    @discardableResult
    private func makeCrossfadeLayer() -> AVSampleBufferDisplayLayer? {
        guard let root = displayLayer.superlayer else { return nil }
        let layer = Self.makeVideoLayer(in: root)
        layer.controlTimebase = timebase
        layer.opacity = 0
        layer.preferredDynamicRange = displayLayer.preferredDynamicRange
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.insertSublayer(layer, below: displayLayer)
        CATransaction.commit()
        CATransaction.flush()
        crossfadeLayer = layer
        return layer
    }

    /// Crossfade to `selector`'s video. Where a crossfade can't run, or two decodes would
    /// cost too much (a pair on either side, paused, a policy below full, reduced motion,
    /// no second layer), the switch dissolves from a held frame instead.
    func crossfade(to selector: VideoSourceSelection) {
        queue.async { [self] in
            guard isRunning else { return }
            if !startCrossfade(to: selector) {
                changeSourceOnQueue(to: nil, selector: selector, reason: .selection, dissolve: true)
            }
        }
    }

    private func startCrossfade(to selector: VideoSourceSelection) -> Bool {
        guard hasStarted, !flushInFlight, !renderingSuspended, !isPaused, currentPolicy == .full,
              CMTimebaseGetRate(timebase) > 0,
              crossfade == nil, let incoming = crossfadeLayer ?? makeCrossfadeLayer(), currentReader != nil,
              selector.pair == nil, variantSelector?.pair == nil, activePair == nil,
              movingAppearance == nil, matchedDissolve == nil, !AppearanceTransition.reduceMotion else { return false }
        let url = selector.variant(for: currentPolicy)
        let asset = AVURLAsset(url: url)
        guard let identity = FileIdentity(of: url), let track = Self.loadFirstVideoTrackBlocking(asset),
              FileIdentity(of: url) == identity, let (reader, output) = Self.makeReader(for: asset, track: track),
              reader.startReading() else { return false }

        let now = CMTimebaseGetTime(timebase)
        let start = now + Self.crossfadeWarmup
        crossfadeGeneration &+= 1
        crossfade = Crossfade(
            selector: selector, asset: asset, track: track, identity: identity, reader: reader, output: output,
            start: start, lastEnqueuedEnd: start, generation: crossfadeGeneration,
        )
        cancelPlaythroughCheck()

        // The model opacity is the end state; the animation holds 0 until the incoming
        // video's first frame is due.
        let delay = Self.crossfadeWarmup.seconds / Double(CMTimebaseGetRate(timebase))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.preferredDynamicRange = displayLayer.preferredDynamicRange
        incoming.isHidden = false
        incoming.zPosition = 1
        displayLayer.zPosition = 0
        incoming.opacity = 1
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0
        animation.toValue = 1
        animation.beginTime = incoming.convertTime(CACurrentMediaTime() + delay, from: nil)
        animation.duration = Self.dissolveDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.fillMode = .backwards
        incoming.add(animation, forKey: "crossfadeOpacity")
        CATransaction.commit()
        CATransaction.flush()

        feedCrossfade(generation: crossfadeGeneration)
        let generation = crossfadeGeneration
        queue.asyncAfter(deadline: .now() + delay + Self.dissolveDuration) { [weak self] in
            self?.finishCrossfade(generation: generation)
        }
        extensionLog("  [Renderer #\(debugID)] crossfading \(self.asset.url.lastPathComponent) → \(url.lastPathComponent)")
        return true
    }

    private func feedCrossfade(generation: Int) {
        guard let incoming = crossfadeLayer, crossfade?.generation == generation else { return }
        incoming.sampleBufferRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            // A stale callback must not stop the renderer: after the handoff it is the primary's.
            // While the crossfade runs, its layer is the incoming one.
            guard let self, isRunning, var fade = crossfade, fade.generation == generation,
                  let renderer = crossfadeLayer?.sampleBufferRenderer else { return }
            defer { crossfade = fade }
            while renderer.isReadyForMoreMediaData {
                // A layer without a compositing target may accept far-future frames.
                if fade.lastEnqueuedEnd >= CMTimebaseGetTime(timebase) + Self.crossfadeFeedLead {
                    renderer.stopRequestingMediaData()
                    queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                        self?.feedCrossfade(generation: generation)
                    }
                    return
                }
                guard let sample = fade.output.copyNextSampleBuffer() else {
                    // A clip shorter than the fade: the primary feed loops it after the handoff.
                    renderer.stopRequestingMediaData()
                    return
                }
                guard let adjusted = offsetSampleTiming(sample, by: fade.start) else { continue }
                if let end = sampleEnd(adjusted), end > fade.lastEnqueuedEnd {
                    fade.lastEnqueuedEnd = end
                }
                renderer.enqueue(adjusted)
            }
        }
    }

    /// Make the incoming video the primary source and retire the outgoing layer as the
    /// next crossfade's slot.
    private func finishCrossfade(generation: Int) {
        guard isRunning, let fade = crossfade, fade.generation == generation, let incoming = crossfadeLayer else { return }
        // Paused before the incoming video's first frame was due: handing off would show
        // an empty layer.
        guard CMTimebaseGetTime(timebase) >= fade.start else {
            cancelCrossfade()
            changeSourceOnQueue(to: nil, selector: fade.selector, reason: .selection, dissolve: false)
            return
        }
        crossfade = nil
        let outgoing = displayLayer
        incoming.sampleBufferRenderer.stopRequestingMediaData()
        renderer.stopRequestingMediaData()
        cancelPairRefill()
        feedGeneration &+= 1
        cancelPlaythroughCheck()
        currentReader?.cancelReading()
        discardNextReader()

        displayLayer = incoming
        renderer = incoming.sampleBufferRenderer
        crossfadeLayer = outgoing
        variantSelector = fade.selector
        activePair = nil
        asset = fade.asset
        videoTrack = fade.track
        openedFile = fade.identity
        currentReader = fade.reader
        currentOutput = fade.output
        ptsOffset = fade.start
        lastEnqueuedEnd = fade.lastEnqueuedEnd
        schedulePlaythroughCheck(loopStart: fade.start)
        recordSnapshotSource(at: fade.start)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        incoming.removeAnimation(forKey: "crossfadeOpacity")
        incoming.zPosition = 0
        outgoing.opacity = 0
        outgoing.isHidden = true
        outgoing.zPosition = 0
        CATransaction.commit()
        CATransaction.flush()
        discardIdleLayer(outgoing)

        if isPaused {
            scheduleDeepPause()
        }
        prepareNextReader()
        feedFromCurrentReader()
        traceLog("  [Renderer #\(debugID)] crossfade finished → \(asset.url.lastPathComponent)")
    }

    /// Discard the idle slot; the next crossfade makes a new one. The layer keeps its
    /// decoder for as long as it exists, flushed or out of the tree, so keeping it would
    /// hold a second decoder per surface between fades.
    private func discardIdleLayer(_ layer: AVSampleBufferDisplayLayer) {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeFromSuperlayer()
        CATransaction.commit()
        CATransaction.flush()
        if crossfadeLayer === layer {
            crossfadeLayer = nil
        }
    }

    /// Abandon a running crossfade, leaving the outgoing video on screen. Returns the
    /// selection it was heading to.
    @discardableResult
    func cancelCrossfade() -> VideoSourceSelection? {
        guard let fade = crossfade else { return nil }
        crossfade = nil
        fade.reader.cancelReading()
        if let incoming = crossfadeLayer {
            incoming.sampleBufferRenderer.stopRequestingMediaData()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            incoming.removeAnimation(forKey: "crossfadeOpacity")
            incoming.opacity = 0
            incoming.isHidden = true
            incoming.zPosition = 0
            CATransaction.commit()
            CATransaction.flush()
            discardIdleLayer(incoming)
        }
        traceLog("  [Renderer #\(debugID)] crossfade cancelled")
        return fade.selector
    }
}
