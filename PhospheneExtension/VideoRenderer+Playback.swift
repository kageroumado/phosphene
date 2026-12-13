import AVFoundation
import CoreMedia
import os

extension VideoRenderer {
    // MARK: - Targets

    /// Move toward `target`. Safe from any thread; applied in order on the renderer
    /// queue, and a repeat of the current policy is ignored.
    func apply(_ target: SurfaceTarget) {
        queue.async { [self] in reconcile(to: target) }
    }

    private func reconcile(to target: SurfaceTarget) {
        guard isRunning else { return }
        let dynamicRange = target.hdrMode.dynamicRange
        if displayLayer.preferredDynamicRange != dynamicRange {
            displayLayer.preferredDynamicRange = dynamicRange
            spareLayer?.preferredDynamicRange = dynamicRange
            crossfadeLayer?.preferredDynamicRange = dynamicRange
            appearanceTransition.updateDynamicRange(dynamicRange)
            if target.policy == .paused {
                refreshDeepPausedFrame()
            }
        }
        setExternalToneMapMode(target.hdrMode)
        let blendModeChanged = frameMatchedTransitions != target.frameMatchedTransitions
        frameMatchedTransitions = target.frameMatchedTransitions
        let paired = variantSelector?.pair != nil
        let mustHoldSelection = paired && allowsSelectionPlayback && !target.allowsSelectionPlayback && target.policy == .paused
        let waking = renderingSuspended && !target.renderingSuspended
        allowsSelectionPlayback = target.allowsSelectionPlayback
        renderingSuspended = target.renderingSuspended
        let appearanceChanged = wantsDark != target.wantsDark
        wantsDark = target.wantsDark
        let pauseChanged = (target.policy == .paused) != (currentPolicy == .paused)
        let retargetAppearance = appearanceChanged || blendModeChanged || (pauseChanged && movingAppearance == nil)
        if appearanceChanged, currentFade != nil, !renderingSuspended, !mustHoldSelection,
           let leg = movingAppearance, let pair = variantSelector?.pair, let activePair {
            fadeMovingAppearance(leg, towardIncoming: pair.url(dark: wantsDark, in: activePair) != asset.url)
        } else if renderingSuspended || (matchedDissolve == nil && retargetAppearance) {
            cancelAppearanceCut()
        }
        if renderingSuspended || mustHoldSelection {
            if isPaused, rampTimer != nil {
                scheduleDeepPause()
            }
            cancelRamp()
            CMTimebaseSetRate(timebase, rate: 0)
            suspendPairFeed()
            if renderingSuspended {
                appearanceTransition.cancel()
            }
        }
        guard target.policy != currentPolicy else {
            if appearanceChanged || waking || blendModeChanged {
                prepareAppearanceCut()
            }
            return
        }
        extensionLog("  [target #\(debugID)] \(currentPolicy) → \(target.policy)\(target.ramps ? " (ramp)" : "") asset=\(asset.url.lastPathComponent)")
        currentPolicy = target.policy
        switch (target.policy, target.ramps) {
        case (.paused, true): rampDown()
        case (.paused, false): pause()
        case (_, true): rampUp()
        case (_, false): resume()
        }
        prepareAppearanceCut()
    }

    private func pause() {
        guard !isPaused else { return }
        isPaused = true
        cancelRamp()
        CMTimebaseSetRate(timebase, rate: 0.0)
        suspendPairFeed()
        scheduleDeepPause()
    }

    private func resume() {
        guard isPaused else { return }
        isPaused = false
        cancelRamp()
        cancelDeepPauseTimer()
        if currentReader == nil {
            wakeFromDeepPause()
        } else {
            CMTimebaseSetRate(timebase, rate: 1.0)
            resumePairFeed()
            prepareAppearanceCut()
        }
    }

    /// The readers were freed by a deep pause. Rebuild them continuing from the paused
    /// position, so a lock or display-sleep wake resumes the same moment of the video.
    private func wakeFromDeepPause() {
        guard hasStarted, !flushInFlight, !renderingSuspended else { return }
        if pairReadersReleased {
            prepareAppearanceCut()
            return
        }
        // The feed can already be in a later loop, possibly on a different variant.
        let now = CMTimebaseGetTime(timebase)
        let time = now.isNumeric && lastEnqueuedEnd > .zero && now >= lastEnqueuedEnd
            ? lastEnqueuedEnd - CMTime(value: 1, timescale: 1_000_000_000) : now
        if time.isNumeric, let visible = visibleSources.last(where: { $0.start <= time }),
           let identity = visible.file.identity, loadSource(visible.file.url, pair: nil, matching: identity) {
            ptsOffset = visible.fileLoopStart
            recreatePlayback(resumingAt: time)
        }
        guard currentReader != nil else {
            _ = open(variantSelector?.fallback ?? asset.url, pair: nil, reason: .reload)
            return
        }
        CMTimebaseSetRate(timebase, rate: 1.0)
    }

    // MARK: - Ramp (Apple-like lock screen transition)

    /// Ramp durations in seconds and step interval aligned to display refresh rate.
    /// Ramp-down (unlock → desktop pause) matches the ~6 s deceleration of Apple's
    /// built-in wallpapers after unlock; ramp-up (→ lock screen) stays short so
    /// playback reaches full speed while the lock reveal is still on screen.
    private static let rampUpDuration: TimeInterval = 2.0
    static let rampDownDuration: TimeInterval = 6.0
    private static let rampStepInterval: TimeInterval = 1.0 / 120.0

    /// Give a newly enqueued frame time to appear before holding a paused desktop.
    func startSelectionClock() {
        CMTimebaseSetRate(timebase, rate: 1)
        guard isPaused else { return }
        let deadline = DispatchTime.now() + 0.25
        firstFrameHoldDeadline = deadline
        queue.asyncAfter(deadline: deadline) { [self] in finishFirstFrameHold(at: deadline) }
        scheduleDeepPause()
    }

    func firstFrame(from output: AVAssetReaderTrackOutput) -> CMSampleBuffer? {
        while let sample = output.copyNextSampleBuffer() {
            if sample.numSamples > 0 {
                return sample
            }
        }
        return nil
    }

    /// Gradually reduce the timebase rate to zero, then freeze.
    ///
    /// `isPaused` flips immediately: it is the logical state, and the rate follows.
    /// Flipping it at ramp completion would make a resume arriving mid-ramp look like
    /// a no-op and strand the rate wherever the cancelled ramp left it (slow motion).
    private func rampDown() {
        guard !isPaused else { return }
        isPaused = true
        cancelDeepPauseTimer()
        ramp(to: 0.0, over: Self.rampDownDuration) { [self] in
            suspendPairFeed()
            scheduleDeepPause()
        }
    }

    /// Gradually raise the timebase rate to 1.0 from wherever it is now, so reversing
    /// a mid-flight ramp-down accelerates from the current speed.
    private func rampUp() {
        guard isPaused else { return }
        isPaused = false
        cancelDeepPauseTimer()
        guard currentReader != nil else {
            // No frames to ramp into: wake instantly instead.
            cancelRamp()
            wakeFromDeepPause()
            return
        }
        ramp(to: 1.0, over: Self.rampUpDuration)
        resumePairFeed()
        prepareAppearanceCut()
    }

    /// Ease the timebase rate from its CURRENT value to `target`.
    ///
    /// Starting from the live rate is what makes ramps reversible: a reversal
    /// mid-flight travels the remaining distance in proportionally less time,
    /// keeping the rate curve continuous instead of replaying a full schedule
    /// from 1.0 or 0 (which made a paused wallpaper leap to speed and decelerate).
    func ramp(
        to target: Double, over fullDuration: TimeInterval, continuing phase: RampPhase? = nil, then completion: (() -> Void)? = nil,
    ) {
        cancelRamp()
        let liveRate = CMTimebaseGetRate(timebase)
        let distance = abs(target - liveRate)
        guard phase != nil || distance > 0.001 else {
            CMTimebaseSetRate(timebase, rate: target)
            completion?()
            return
        }
        let interval = Self.rampStepInterval
        let start = phase?.startRate ?? liveRate
        let totalSteps = phase?.totalSteps ?? RampMath.steps(distance: distance, fullDuration: fullDuration, stepInterval: interval)
        let firstTick = phase?.firstTick ?? .now() + interval
        var step = phase?.index ?? 0
        if target == 0 {
            rampDownPhase = RampPhase(startRate: start, totalSteps: totalSteps, firstTick: firstTick, index: step)
        }

        // First step lands immediately so a resume never sits on a dead frame.
        if target > start {
            CMTimebaseSetRate(timebase, rate: max(start, 0.01))
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: firstTick + Double(step) * interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, isRunning else {
                timer.cancel()
                return
            }
            step += 1
            if phase != nil {
                // Catch up to the original schedule if the reader took another tick to install.
                let now = DispatchTime.now().uptimeNanoseconds
                let elapsed = max(now, firstTick.uptimeNanoseconds) - firstTick.uptimeNanoseconds
                let scheduled = Int(Double(elapsed) / (interval * 1_000_000_000)) + 1
                step = min(totalSteps, max(step, scheduled))
            }
            rampDownPhase?.index = step
            let progress = Double(step) / Double(totalSteps)
            let rate = RampMath.rate(from: start, to: target, progress: progress)
            CMTimebaseSetRate(timebase, rate: phase == nil ? rate : min(rate, CMTimebaseGetRate(timebase)))

            if step >= totalSteps {
                timer.cancel()
                rampTimer = nil
                rampDownPhase = nil
                completion?()
            }
        }
        rampTimer = timer
        timer.resume()
    }

    func cancelRamp() {
        firstFrameHoldDeadline = nil
        rampTimer?.cancel()
        rampTimer = nil
        rampDownPhase = nil
    }

    // MARK: - Deep Pause

    //
    // After a sustained pause (lock screen overnight, brightness at zero, etc.)
    // the asset reader still holds decoded buffers and the underlying video
    // decoder. Tearing them down frees memory and lets the system fully idle.
    // On resume we recreate the pipeline from scratch via `recreatePlayback()`.

    private static let deepPauseDelay: TimeInterval = 30

    func scheduleDeepPause() {
        cancelDeepPauseTimer()
        // Startup arms this timer after installing the readers.
        guard hasStarted, currentReader != nil, !pairReadersReleased else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.deepPauseDelay)
        timer.setEventHandler { [weak self] in
            self?.enterDeepPause()
        }
        deepPauseTimer = timer
        timer.resume()
    }

    func cancelDeepPauseTimer() {
        deepPauseTimer?.cancel()
        deepPauseTimer = nil
    }

    /// Runs on the renderer queue when the deep-pause timer fires.
    private func enterDeepPause() {
        cancelDeepPauseTimer()
        guard isRunning, isPaused, currentReader != nil, !flushInFlight else { return }
        if variantSelector?.pair != nil {
            pairReadersReleased = true
            pairFeedSuspended = true
            cancelAppearanceCut()
        }
        releaseReaders()
        extensionLog("  [Renderer] Deep-paused — freed asset readers")
        if pairReadersReleased {
            // Discard queued samples while keeping the current image on the display layer.
            renderer.flush()
            needsDeepPauseFrameRefresh = true
            prepareAppearanceCut()
        }
    }

    private func refreshDeepPausedFrame() {
        guard needsDeepPauseFrameRefresh, pairReadersReleased, currentReader == nil, !flushInFlight,
              CMTimebaseGetRate(timebase) == 0,
              let pixels = renderer.displayedPixelBuffer() else { return }
        let time = CMTimebaseGetTime(timebase)
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        guard let format = try? CMVideoFormatDescription(imageBuffer: pixels),
              let sample = try? CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: timing) else { return }

        // Deep pause discarded the queue and left the held image outside display readiness.
        // Submit the same decoded pixels once to restore live range changes.
        needsDeepPauseFrameRefresh = false
        Self.setAttachment(kCMSampleAttachmentKey_DisplayImmediately, on: sample)
        CATransaction.flush()
        renderer.enqueue(sample)
        traceLog("  [Renderer #\(debugID)] Refreshed deep-paused frame at \(time.seconds)")
    }

    func releaseReaders() {
        // A crossfade can't outlive the readers; finish the switch it started without one.
        if let selector = cancelCrossfade() {
            switchVideo(selector: selector)
        }
        cancelPairRefill()
        feedGeneration &+= 1
        renderer.stopRequestingMediaData()
        currentReader?.cancelReading()
        currentReader = nil
        currentOutput = nil
        discardNextReader()
    }

    /// Rebuild from the visible loop and phase on wake, holding the displayed image.
    /// Error recovery clears the displayed image and starts at time zero.
    private func recreatePlayback(resumingAt resumeTime: CMTime? = nil) {
        traceLog("  [recreatePlayback #\(debugID)] seamless=\(resumeTime != nil) asset=\(asset.url.lastPathComponent)")
        // Recovery restarts the clock under a running crossfade; finish its switch as a cut.
        if resumeTime == nil, let selector = cancelCrossfade() {
            switchVideo(selector: selector)
        }
        renderer.stopRequestingMediaData()
        currentReader?.cancelReading()
        currentReader = nil
        currentOutput = nil
        discardNextReader()

        guard openedFile != nil, openedFile == FileIdentity(of: asset.url), let reader = try? AVAssetReader(asset: asset) else {
            extensionLog("  [recreatePlayback] FAILED to create AVAssetReader for \(asset.url.lastPathComponent)")
            return
        }
        if let resumeTime {
            // Readers seek within the file; the clock also includes completed loops.
            reader.timeRange = CMTimeRange(start: CMTimeMaximum(.zero, resumeTime - ptsOffset), duration: .positiveInfinity)
        }
        let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return }
        reader.add(output)
        guard reader.startReading(), FileIdentity(of: asset.url) == openedFile else {
            reader.cancelReading()
            return
        }
        renderer.flush(removingDisplayedImage: resumeTime == nil)
        currentReader = reader
        currentOutput = output

        lastEnqueuedEnd = resumeTime ?? .zero
        if resumeTime == nil {
            ptsOffset = .zero
        }
        CMTimebaseSetTime(timebase, time: lastEnqueuedEnd)
        if resumeTime == nil {
            schedulePlaythroughCheck(loopStart: .zero)
        }
        recordSnapshotSource(at: lastEnqueuedEnd)
        if resumeTime == nil {
            enqueueRestartFrame(firstFrame(from: output).map(offsetTimingForLoop))
        }

        prepareNextReader()
        feedFromCurrentReader()
    }

    /// Restart playback on the already-set `asset`/`videoTrack` from time 0 — the
    /// video changed, so there's no timeline to preserve (that's only for gapless
    /// looping of the SAME clip). This is `start()`'s sequence applied to a live
    /// renderer: freeze the clock (rate 0) so the fresh PTS-0 frames aren't judged
    /// "late", async-flush the decoder (a `flush` is a decoder RESET and discards
    /// anything enqueued before it completes — that was the "no reaction" bug), then
    /// in the completion reset the timeline to 0, enqueue the first IDR frame, and
    /// resume at rate 1. `removingDisplayedImage:false` holds the last frame (no
    /// black) until that first frame lands. Must run on `queue`.
    func restartWithCurrentAsset(_ reason: SourceChange) {
        // Serialize the decoder reset: if a flush is already in flight, just mark that
        // a restart is wanted. When that flush completes it will restart to whatever
        // `asset` is by then (the latest pick) — so rapid switching coalesces to one
        // reset per settle, never two overlapping flushes.
        traceLog("  [restart #\(debugID)] ENTER flushInFlight=\(flushInFlight) pending=\(pendingRestart != nil) asset=\(asset.url.lastPathComponent)")
        firstFrameHoldDeadline = nil
        if flushInFlight {
            // A library refresh still belongs to the selection whose flush is pending.
            if pendingRestart != .selection {
                pendingRestart = reason
            }
            traceLog("  [restart #\(debugID)] flush in flight → coalescing to latest (\(asset.url.lastPathComponent))")
            return
        }
        needsMatchedRecovery = false
        cancelDeepPauseTimer()
        flushInFlight = true
        appearanceTransition.cancel()
        revealAfterRestart = dissolveNextRestart && hasStarted
        dissolveNextRestart = false
        if revealAfterRestart {
            let pixels = renderer.displayedPixelBuffer()
            appearanceTransition.begin(on: displayLayer, pixels: pixels)
            traceLog("  [restart #\(debugID)] dissolving from \(pixels == nil ? "nothing (cut)" : "the displayed frame")")
        }
        if isPaused, allowsSelectionPlayback, variantSelector?.pair != nil {
            cancelRamp()
        }
        // Freeze the clock up front so it can't advance past PTS 0 during the async
        // flush — otherwise the first frames arrive "late" and get dropped.
        CMTimebaseSetRate(timebase, rate: 0.0)
        releaseReaders()

        traceLog("  [restart #\(debugID)] flushing decoder for \(asset.url.lastPathComponent)")
        // Keep the currently displayed frame (no blank) — the first new frame below is
        // tagged DisplayImmediately, which replaces it the instant it decodes.
        renderer.flush(removingDisplayedImage: false) { [weak self] in
            guard let self else { return }
            queue.async { [weak self] in
                self?.finishRestart(reason)
            }
        }
    }

    private func finishRestart(_ reason: SourceChange) {
        flushInFlight = false
        // Runs after the first frame is queued, or after a failure, which leaves the old frame.
        defer {
            if revealAfterRestart {
                revealAfterRestart = false
                appearanceTransition.reveal(on: queue, over: Self.dissolveDuration)
            }
        }
        guard isRunning else { return }
        traceLog("  [restart #\(debugID)] FLUSH-CB on queue: flushInFlight→false, pending=\(pendingRestart != nil), asset=\(asset.url.lastPathComponent), isRunning=\(isRunning)")
        // Switches arrived during the flush → do exactly one more restart to
        // the newest asset, instead of feeding this (now stale) one.
        if let pendingRestart {
            self.pendingRestart = nil
            traceLog("  [restart #\(debugID)] coalesced → restarting to \(asset.url.lastPathComponent)")
            restartWithCurrentAsset(reason == .selection ? .selection : pendingRestart)
            return
        }
        guard let (reader, output) = startSelectedReader() else {
            extensionLog("  [restart #\(debugID)] FAILED to create AVAssetReader for \(asset.url.lastPathComponent)")
            currentReader = nil
            currentOutput = nil
            return
        }
        currentReader = reader
        currentOutput = output

        // Fresh timeline from 0.
        ptsOffset = .zero
        lastEnqueuedEnd = .zero
        CMTimebaseSetTime(timebase, time: .zero)
        schedulePlaythroughCheck(loopStart: .zero)
        recordSnapshotSource(at: .zero)

        // Enqueue the first (IDR) frame while the clock is still frozen, exactly
        // like start(), so it isn't dropped as late. Tag it DisplayImmediately so
        // it replaces the retained old frame the moment it decodes — an instant,
        // blank-free swap that doesn't depend on the timebase (important since a
        // switch can land while paused, rate=0).
        let paired = variantSelector?.pair != nil
        enqueueRestartFrame(paired ? firstFrame(from: output) : output.copyNextSampleBuffer())

        if !renderingSuspended, !paired || (reason == .selection && allowsSelectionPlayback) {
            startSelectionClock()
        } else if rampTimer == nil {
            CMTimebaseSetRate(timebase, rate: isPaused || renderingSuspended ? 0.0 : 1.0)
            if isPaused {
                suspendPairFeed()
                scheduleDeepPause()
            }
        }
        traceLog(
            "  [restart #\(debugID)] playing \(asset.url.lastPathComponent) rate=\(CMTimebaseGetRate(timebase)) " +
                "rendererStatus=\(renderer.status.rawValue) requiresFlush=\(renderer.requiresFlushToResumeDecoding) " +
                "readerStatus=\(reader.status.rawValue) err=\(renderer.error?.localizedDescription ?? "-")",
        )
        if CMTimebaseGetRate(timebase) > 0, !renderingSuspended {
            pairFeedSuspended = false
        }
        prepareAppearanceCut()
        feedLogBudget = 4
        prepareNextReader()
        feedFromCurrentReader()
    }

    private func enqueueRestartFrame(_ frame: CMSampleBuffer?) {
        guard let frame else { return }
        Self.setAttachment(kCMSampleAttachmentKey_DisplayImmediately, on: frame)
        renderer.enqueue(frame)
        if let end = sampleEnd(frame) {
            lastEnqueuedEnd = end
        }
    }

    // MARK: - Preloaded Loop Reader

    func prepareNextReader() {
        // Deferred to a separate queue job so the (brief, blocking) variant track load
        // doesn't stall whatever called us — but still strictly ordered on `queue`,
        // no Task.
        queue.async { [weak self] in
            guard let self, isRunning, currentReader != nil, !flushInFlight, !renderingSuspended, !pairReadersReleased else { return }
            if let pair = variantSelector?.pair {
                _ = preloadLoopReader(for: pair.url(dark: nextLoopIsDark(for: pair), in: nextPlayback(for: pair)))
            } else {
                _ = preloadLoopReader(for: nextSingleURL())
            }
        }
    }

    private func nextLoopIsDark(for pair: PairRendition) -> Bool {
        guard !useKeyframeCut, let activePair else { return wantsDark }
        return asset.url == pair.url(dark: true, in: activePair)
    }

    private func nextPlayback(for pair: PairRendition) -> PairRendition.Playback {
        // A ramp to pause can cross a loop boundary. Keep its validated tier.
        if isPaused || movingAppearance != nil || matchedDissolve != nil || cutTask != nil, let activePair, pair.retains(activePair) {
            return activePair
        }
        return pair.playback(for: currentPolicy)
    }

    private func nextSingleURL() -> URL {
        variantSelector?.variant(for: currentPolicy) ?? asset.url
    }

    func discardNextReader() {
        nextReader?.cancelReading()
        nextReader = nil
        nextOutput = nil
        nextFile = nil
    }

    /// A reader of `track`'s compressed samples, not yet started.
    static func makeReader(for asset: AVAsset, track: AVAssetTrack) -> (AVAssetReader, AVAssetReaderTrackOutput)? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        return (reader, output)
    }

    private func preloadLoopReader(for url: URL) -> Bool {
        guard let identity = FileIdentity(of: url) else { return false }
        if (nextReader?.asset as? AVURLAsset)?.url == url, nextFile == identity {
            return true
        }
        discardNextReader()

        let sameFile = asset.url == url && openedFile == identity
        let nextAsset = sameFile ? asset : AVURLAsset(url: url)
        guard let track = sameFile ? videoTrack : Self.loadFirstVideoTrackBlocking(nextAsset),
              FileIdentity(of: url) == identity,
              let (reader, output) = Self.makeReader(for: nextAsset, track: track) else {
            return false
        }
        nextReader = reader
        nextOutput = output
        nextFile = identity
        return true
    }

    private func startLoopReader(for url: URL, pair: PairRendition.Playback?) -> Bool {
        guard preloadLoopReader(for: url), let nextReader,
              nextReader.startReading(), nextFile == FileIdentity(of: url),
              pair.map({ $0.identity(for: url) == nextFile && $0.filesMatch }) ?? true else {
            discardNextReader()
            return false
        }
        return true
    }

    /// Swap to the preloaded next reader at a loop boundary.
    /// Uses timing offset for gapless continuation — no flush, no timebase reset.
    private func swapToNextReader() {
        guard isRunning, !flushInFlight, !pairFeedSuspended else { return }
        renderer.stopRequestingMediaData()

        let playback: PairRendition.Playback?
        if let pair = variantSelector?.pair {
            let desired = nextPlayback(for: pair)
            let dark = nextLoopIsDark(for: pair)
            if startLoopReader(for: pair.url(dark: dark, in: desired), pair: desired) {
                playback = desired
            } else if desired != pair.originals, startLoopReader(for: pair.url(dark: dark), pair: pair.originals) {
                playback = pair.originals
            } else {
                extensionLog("  [Renderer #\(debugID)] No validated pair reader for next loop")
                return
            }
        } else {
            let desired = nextSingleURL()
            let original = variantSelector?.fallback ?? asset.url
            guard startLoopReader(for: desired, pair: nil)
                || (desired != original && startLoopReader(for: original, pair: nil)) else {
                extensionLog("  [Renderer #\(debugID)] No reader for next loop")
                return
            }
            playback = nil
        }

        guard let reader = nextReader, let output = nextOutput, let nextAsset = reader.asset as? AVURLAsset else { return }
        if activePair != playback || useKeyframeCut {
            cancelAppearanceCut()
        }
        if asset.url != nextAsset.url {
            traceLog("  [Renderer] Switched variant: \(nextAsset.url.lastPathComponent)")
        }
        ptsOffset = lastEnqueuedEnd
        currentReader = reader
        currentOutput = output
        asset = nextAsset
        videoTrack = output.track
        openedFile = nextFile
        activePair = playback
        nextReader = nil
        nextOutput = nil
        nextFile = nil
        recordSnapshotSource(at: ptsOffset)
        prepareNextReader()
        prepareAppearanceCut()
        feedFromCurrentReader()
    }

    // MARK: - Playthrough

    /// How long a dissolving switch takes to reveal the new source.
    static let dissolveDuration: TimeInterval = 1.2

    /// How long before a loop ends the playthrough check runs: room for the crossfade it
    /// may start, plus opening the next video, to finish before the loop does.
    static let playthroughLead = CMTime(seconds: dissolveDuration + 0.25, preferredTimescale: 600)

    /// The least time a source plays before the playthrough check may report: a short
    /// clip loops until it has played this long.
    static let minimumDwell = CMTime(value: 10, timescale: 1)

    /// Called just before a loop of `choice` ends. Set once at launch; nil in tests.
    static let loopEnding = OSAllocatedUnfairLock<(@Sendable (VideoRenderer, String) -> Void)?>(initialState: nil)

    /// Report to `loopEnding` just before a loop of the current source ends: the first
    /// loop end, counting from `loopStart`, that leaves `minimumDwell` and comes after
    /// the check's lead from now. Call when a source starts on the timebase. The timer
    /// runs on the timebase, so it waits out pauses.
    func schedulePlaythroughCheck(loopStart: CMTime) {
        cancelPlaythroughCheck()
        guard let choice = variantSelector?.choice, loopStart.isNumeric,
              let report = Self.loopEnding.withLock(\.self), let duration = loopDuration() else { return }
        let end = Self.playthroughLoopEnd(loopStart: loopStart, duration: duration, now: CMTimebaseGetTime(timebase))
        playthroughCheck = makeTimebaseTimer(fireAt: end - Self.playthroughLead) { [weak self] timer in
            guard let self, isRunning, playthroughCheck === timer else { return }
            schedulePlaythroughCheck(loopStart: end)
            report(self, choice)
        }
    }

    /// The end of the first whole loop from `loopStart` that is at least `minimumDwell`
    /// in and still `playthroughLead` away at `now`. A crossfade hands off with its new
    /// source already playing, so without the lead a short clip's check would be due
    /// at once.
    static func playthroughLoopEnd(loopStart: CMTime, duration: CMTime, now: CMTime) -> CMTime {
        let earliest = CMTimeMaximum(loopStart + minimumDwell, now.isNumeric ? now + playthroughLead : loopStart)
        let loops = max(1, ((earliest - loopStart).seconds / duration.seconds).rounded(.up))
        return loopStart + CMTimeMultiply(duration, multiplier: Int32(clamping: Int(loops)))
    }

    func cancelPlaythroughCheck() {
        cancelTimebaseTimer(playthroughCheck)
        playthroughCheck = nil
    }

    /// The current track's loop length, loaded once per track.
    private func loopDuration() -> CMTime? {
        if let cached = playthroughLoop, cached.track === videoTrack {
            return cached.duration
        }
        let track = SendableBox(value: videoTrack)
        let loaded = SendableBox(value: OSAllocatedUnfairLock<CMTime?>(initialState: nil))
        let done = DispatchSemaphore(value: 0)
        // Blocks this queue's own thread, like `loadFirstVideoTrackBlocking`.
        Task {
            let range = try? await track.value.load(.timeRange)
            loaded.value.withLock { $0 = range?.duration }
            done.signal()
        }
        done.wait()
        guard let duration = loaded.value.withLock(\.self), duration.isNumeric, duration > .zero else { return nil }
        playthroughLoop = (videoTrack, duration)
        return duration
    }

    // MARK: - Timebase Timers

    /// A one-shot timer on `queue` that fires when the timebase reaches `fireTime`, so it
    /// waits out pauses. Nil when it can't be armed. The handler receives the timer.
    func makeTimebaseTimer(
        fireAt fireTime: CMTime, handler: @escaping (any DispatchSourceTimer) -> Void,
    ) -> (any DispatchSourceTimer)? {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak timer] in
            if let timer {
                handler(timer)
            }
        }
        timer.resume()
        guard let source = timer as? DispatchSource,
              CMTimebaseAddTimerDispatchSource(timebase, timerSource: source) == noErr else {
            timer.cancel()
            return nil
        }
        guard CMTimebaseSetTimerDispatchSourceNextFireTime(timebase, timerSource: source, fireTime: fireTime, flags: 0) == noErr else {
            CMTimebaseRemoveTimerDispatchSource(timebase, timerSource: source)
            timer.cancel()
            return nil
        }
        return timer
    }

    func cancelTimebaseTimer(_ timer: (any DispatchSourceTimer)?) {
        guard let timer else { return }
        if let source = timer as? DispatchSource {
            CMTimebaseRemoveTimerDispatchSource(timebase, timerSource: source)
        }
        timer.cancel()
    }

    // MARK: - Playback Loop

    func cancelPairRefill() {
        cancelTimebaseTimer(pairRefill)
        pairRefill = nil
    }

    /// Keep enough frames for decoding without queuing seconds of an appearance that may be retired.
    private func deferPairFeedIfFull(_ playback: PairRendition.Playback, generation: Int) -> Bool {
        let frame = CMTime(value: playback.validation.frameTicks, timescale: playback.validation.timescale)
        let reserve: CMTime
        if matchedDissolve != nil {
            // Keep the output surface pool small while blending HDR frames.
            reserve = CMTimeMultiply(frame, multiplier: 2)
        } else {
            // A matched transition can only start after the last queued compressed frame.
            let minimum = CMTime(value: 1, timescale: frameMatchedTransitions ? 24 : 8)
            reserve = CMTimeMaximum(minimum, CMTimeMultiply(frame, multiplier: 3))
        }
        guard lastEnqueuedEnd - CMTimebaseGetTime(timebase) >= reserve + reserve,
              let timer = makeTimebaseTimer(fireAt: lastEnqueuedEnd - reserve, handler: { [weak self] _ in
                  guard let self, feedGeneration == generation, isRunning, !flushInFlight, !pairFeedSuspended else { return }
                  feedFromCurrentReader()
              }) else { return false }
        pairRefill = timer
        renderer.stopRequestingMediaData()
        return true
    }

    func feedFromCurrentReader() {
        guard !pairFeedSuspended, !needsMatchedRecovery else { return }
        cancelPairRefill()
        feedGeneration &+= 1
        let generation = feedGeneration
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard self?.feedGeneration == generation else { return }
            guard let self, isRunning, !pairFeedSuspended, !flushInFlight else {
                self?.renderer.stopRequestingMediaData()
                return
            }
            feedReadyFrames(generation: generation)
        }
    }

    private func feedReadyFrames(generation: Int) {
        guard decoderAllowsFeed(generation: generation), pairRefill == nil else { return }
        if let activePair, deferPairFeedIfFull(activePair, generation: generation) {
            return
        }
        var enqueuedThisTick = 0
        // Let the other feed and appearance events run between batches.
        while renderer.isReadyForMoreMediaData, activePair == nil || enqueuedThisTick < 8 {
            if let blend = matchedDissolve, lastEnqueuedEnd >= blend.stream.frontier {
                autoreleasepool { enqueueMatchedFrame() }
                return
            }
            guard let input = currentOutput?.copyNextSampleBuffer() else {
                finishLoop(generation: generation, enqueuedThisTick: enqueuedThisTick)
                return
            }
            if variantSelector?.pair != nil, input.numSamples == 0 {
                continue
            }
            let sample = appearanceSample(input)
            let adjusted = offsetTimingForLoop(sample)
            enqueuedThisTick += 1

            // Track the highest end time for B-frame reordering. Padding samples
            // with invalid PTS must not poison the timeline offset.
            if let end = sampleEnd(adjusted), end > lastEnqueuedEnd {
                lastEnqueuedEnd = end
            }
            renderer.enqueue(adjusted)
        }
        if feedLogBudget > 0 {
            feedLogBudget -= 1
            traceLog(
                "  [feed #\(debugID)] tick enqueued=\(enqueuedThisTick) status=\(renderer.status.rawValue) " +
                    "requiresFlush=\(renderer.requiresFlushToResumeDecoding) ready=\(renderer.isReadyForMoreMediaData) " +
                    "timebase=\(CMTimebaseGetTime(timebase).seconds)",
            )
        }
    }

    private func decoderAllowsFeed(generation: Int) -> Bool {
        if variantSelector?.pair != nil, renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            requestPairedDecoderRecovery()
            return false
        }

        // Dispatch async: requestMediaDataWhenReady is not reentrant.
        if renderer.status == .failed {
            extensionLog("  [Renderer] Status failed: \(renderer.error?.localizedDescription ?? "unknown"), recovering")
            renderer.stopRequestingMediaData()
            queue.async { [weak self] in
                guard self?.feedGeneration == generation else { return }
                self?.recoverFromError()
            }
            return false
        }

        if renderer.requiresFlushToResumeDecoding {
            traceLog(
                "  [feed #\(debugID)] requiresFlushToResumeDecoding=YES → renderer.flush() " +
                    "(frames enqueued after may be discarded); status=\(renderer.status.rawValue)",
            )
            renderer.flush()
        }
        return true
    }

    private func finishLoop(generation: Int, enqueuedThisTick: Int) {
        // Dispatch async: requestMediaDataWhenReady is not reentrant.
        if feedLogBudget > 0 {
            traceLog(
                "  [feed #\(debugID)] reader exhausted after enqueuing this tick=\(enqueuedThisTick); " +
                    "status=\(renderer.status.rawValue) → swapToNextReader",
            )
        }
        renderer.stopRequestingMediaData()
        queue.async { [weak self] in
            guard self?.feedGeneration == generation else { return }
            self?.swapToNextReader()
        }
    }

    func sampleEnd(_ sample: CMSampleBuffer) -> CMTime? {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid else { return nil }
        let duration = CMSampleBufferGetDuration(sample)
        return pts + (duration.isValid && duration > .zero ? duration : CMTime(value: 1, timescale: 60))
    }

    /// Offset both DTS and PTS of a sample for gapless looping.
    /// Returns the original sample unchanged for the first loop (no copy needed).
    /// For subsequent loops, creates a lightweight copy with adjusted timing
    /// (shares the underlying data buffer — only the timing metadata differs).
    func offsetTimingForLoop(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        offsetSampleTiming(sample, by: ptsOffset) ?? sample
    }

    /// Resume the chosen member from a validated sync sample after a decoder reset.
    func requestPairedDecoderRecovery() {
        guard isRunning, hasStarted, !flushInFlight, !pairReadersReleased, variantSelector?.pair != nil, !needsMatchedRecovery else { return }
        cancelAppearanceCut()
        needsMatchedRecovery = true
        renderer.stopRequestingMediaData()
        cancelPairRefill()
        feedGeneration &+= 1
        let generation = cutGeneration
        // Repeated hardware failures must not spin the media queue retrying the same file.
        let deadline = max(.now(), nextDecoderRetry)
        nextDecoderRetry = deadline + .seconds(1)
        extensionLog("[Appearance #\(debugID)] Recovering paired decoder from a sync frame")
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, cutGeneration == generation, needsMatchedRecovery else { return }
            prepareAppearanceCut()
        }
    }

    /// Reset everything and restart playback from scratch after a decoder error.
    private func recoverFromError() {
        recreatePlayback()
        CMTimebaseSetRate(timebase, rate: isPaused ? 0.0 : 1.0)
    }
}
