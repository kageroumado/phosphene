import Foundation
import os

/// Drives the native Shuffle tiles: "Shuffle All" and one per collection. Each tile is
/// its own stream, with its own current pick, the schedule the user selected for it in
/// System Settings, and its own timer. Advancing a stream retargets the live renderers
/// showing that tile in place via `switchVideo` (no re-acquire, no system re-selection).
///
/// The system treats a shuffle tile as a first-class shuffle selection (the wallpaper
/// store files it under `Choices/Shuffle`), but rotation itself is the provider's
/// job — the host only supplies the frequency (an optionValues entry keyed
/// "shuffleFrequency") and the skip affordance (`skipShuffledContent`).
final class ShuffleController: @unchecked Sendable {
    static let shared = ShuffleController()

    private let queue = Lifecycle.queue
    private let lock = OSAllocatedUnfairLock(initialState: [String: Stream]())
    /// One per stream with a timed frequency. Touched only on `queue`.
    private var timers: [String: any DispatchSourceTimer] = [:]

    private struct Stream {
        /// Whether any surface is currently acquired with this tile.
        var active = false
        var pick: String?
        var frequency: ShuffleFrequencyID = .onWakeup
        var order: ShuffleOrderID = .shuffle
        var bag = ShuffleBag()
        var lastAdvance: Date?
        /// A scheduled advance fired while the display slept or playback was paused;
        /// applied at the next wake.
        var pendingAdvance = false
        /// onLogin advances once per extension lifetime.
        var advancedThisLaunch = false
    }

    private init() {}

    // MARK: - Choice resolution

    /// Whether any Shuffle tile is on screen.
    var isActive: Bool {
        lock.withLock { $0.values.contains(where: \.active) }
    }

    func isActive(_ choice: String) -> Bool {
        lock.withLock { $0[choice]?.active ?? false }
    }

    /// Map a Shuffle tile to its current concrete video id; any other choice passes
    /// through untouched. Establishes a pick on first use.
    func resolveChoice(_ choice: String?) -> String? {
        guard let choice, isShuffleChoice(choice) else { return choice }
        return currentOrNewPick(for: choice)
    }

    /// Called for every acquire. Activates the tile's stream and adopts the frequency and
    /// order the host sent in the descriptor's optionValues (nil = keep current, which
    /// starts at the picker's declared default).
    func noteAcquire(choice: String?, frequencyID: String?, orderID: String?) {
        guard let choice, isShuffleChoice(choice) else {
            // A non-shuffle acquire does not deactivate by itself — another display
            // may still be on shuffle. The acquire records its surface's choice after
            // this call returns; check for remaining shuffle surfaces once that has
            // settled.
            queue.asyncAfter(deadline: .now() + 1.0) { [self] in syncActiveWithSurfaces() }
            return
        }
        let frequency = frequencyID.flatMap(ShuffleFrequencyID.init(rawValue:))
        let order = orderID.flatMap(ShuffleOrderID.init(rawValue:))
        let (becameActive, frequencyChanged, advanceForLogin) = withStream(choice) { stream in
            let wasActive = stream.active
            let oldFrequency = stream.frequency
            stream.active = true
            if let frequency {
                stream.frequency = frequency
            }
            if let order {
                stream.order = order
            }
            // onLogin advances once per extension lifetime, at the first activation
            // (extension launch and login-session start coincide for wallpaper
            // extensions — the system spawns one per login session).
            let login = !wasActive && stream.frequency == .onLogin && !stream.advancedThisLaunch
            if login {
                stream.advancedThisLaunch = true
            }
            return (!wasActive, stream.frequency != oldFrequency, login)
        }
        if becameActive || frequencyChanged {
            let (frequency, order) = withStream(choice) { ($0.frequency, $0.order) }
            extensionLog("[Shuffle] \(choice) active, frequency=\(frequency.rawValue), order=\(order.rawValue)")
            armTimerIfNeeded(for: choice)
        }
        if advanceForLogin {
            queue.async { [self] in advance(choice, reason: "login") }
        }
    }

    /// Called when the host reports a frequency change outside an acquire (option
    /// edits can arrive on the update path). A change addressed to no Shuffle tile
    /// applies to every active one.
    func noteFrequencyChange(_ frequencyID: String?, for choice: String?) {
        guard let frequency = frequencyID.flatMap(ShuffleFrequencyID.init(rawValue:)) else { return }
        for choice in optionTargets(for: choice, describing: "frequency \(frequency.rawValue)") {
            let changed = withStream(choice) { stream in
                let old = stream.frequency
                stream.frequency = frequency
                return old != frequency
            }
            if changed {
                extensionLog("[Shuffle] \(choice) frequency changed → \(frequency.rawValue)")
                armTimerIfNeeded(for: choice)
            }
        }
    }

    /// Same as `noteFrequencyChange`, for the order picker.
    func noteOrderChange(_ orderID: String?, for choice: String?) {
        guard let order = orderID.flatMap(ShuffleOrderID.init(rawValue:)) else { return }
        for choice in optionTargets(for: choice, describing: "order \(order.rawValue)") {
            let changed = withStream(choice) { stream in
                let old = stream.order
                stream.order = order
                return old != order
            }
            if changed {
                extensionLog("[Shuffle] \(choice) order changed → \(order.rawValue)")
            }
        }
    }

    /// The tiles an option change applies to. A change for a tile that can't be resolved
    /// applies only when one stream is running.
    private func optionTargets(for choice: String?, describing change: String) -> [String] {
        if let choice, isShuffleChoice(choice) {
            return [choice]
        }
        let active = lock.withLock { streams in streams.filter(\.value.active).map(\.key) }
        guard active.count == 1 else {
            extensionLog("[Shuffle] \(change) for an unknown tile ignored — \(active.count) active")
            return []
        }
        return active
    }

    /// Deactivate each stream no surface shows anymore (the user picked a specific
    /// video or another tile, or every surface showing it was torn down).
    func syncActiveWithSurfaces() {
        let active = lock.withLock { streams in streams.filter(\.value.active).map(\.key) }
        // Asked outside the lock: the registry has a lock of its own.
        let orphaned = active.filter { !SurfaceRegistry.shared.hasSurface(showing: $0) }
        let deactivated = lock.withLock { streams in
            orphaned.filter { choice in
                guard streams[choice]?.active == true else { return false }
                streams[choice]?.active = false
                return true
            }
        }
        guard !deactivated.isEmpty else { return }
        extensionLog("[Shuffle] no surfaces remain for \(deactivated.joined(separator: ", ")) — deactivated")
        queue.async { [self] in deactivated.forEach(stopTimer) }
    }

    // MARK: - Advance triggers

    /// A renderer is about to finish a loop of `choice`. Advances the "When Video Ends"
    /// tile it shows, so every video plays once. Every renderer showing the tile reports;
    /// the first one moves them all, and the rest then report a pick that is no longer current.
    func loopEnding(on renderer: VideoRenderer, choice: String) {
        let tiles = lock.withLock { streams in
            streams.filter { $0.value.active && $0.value.frequency == .afterEachVideo && $0.value.pick == choice }.map(\.key)
        }
        for tile in tiles where SurfaceRegistry.shared.renderers(showing: tile).contains(where: { $0 === renderer }) {
            queue.async { [self] in advance(tile, reason: "video ended", from: choice) }
        }
    }

    /// Display woke (or screen unlocked). Applies the onWakeup schedule, flushes a
    /// pending timed advance, and catches up a timed schedule that elapsed during sleep.
    func noteWake() {
        let due = lock.withLock { streams -> [(String, String)] in
            streams.compactMap { choice, stream in
                guard stream.active else { return nil }
                switch stream.frequency {
                case .onWakeup:
                    return (choice, "wake")
                case .onLogin, .afterEachVideo:
                    return nil
                default:
                    if stream.pendingAdvance {
                        return (choice, "pending tick")
                    }
                    if let interval = stream.frequency.interval, let last = stream.lastAdvance,
                       Date().timeIntervalSince(last) > interval {
                        return (choice, "elapsed during sleep")
                    }
                    return nil
                }
            }
        }
        for (choice, reason) in due {
            queue.async { [self] in advance(choice, reason: reason) }
        }
    }

    /// Host asked to skip to the next item on `choice`'s tile, or on every active tile.
    /// Returns false when no such tile is active.
    func skip(_ choice: String?) -> Bool {
        let targets: [String] = if let choice, isShuffleChoice(choice) {
            isActive(choice) ? [choice] : []
        } else {
            lock.withLock { streams in streams.filter(\.value.active).map(\.key) }
        }
        for choice in targets {
            queue.async { [self] in advance(choice, reason: "skip") }
        }
        return !targets.isEmpty
    }

    // MARK: - Private

    /// Run `body` on `choice`'s stream, loading its saved pick the first time.
    private func withStream<T>(_ choice: String, _ body: (inout Stream) -> T) -> T {
        let defaults = UserDefaults.standard
        let savedPick = defaults.string(forKey: ShuffleKeys.pick(choice))
        let savedAdvance = defaults.object(forKey: ShuffleKeys.lastAdvance(choice)) as? Date
        // `body` runs synchronously under the lock and never escapes it.
        return lock.withLockUnchecked { streams in
            var stream = streams[choice] ?? Stream(pick: savedPick, lastAdvance: savedAdvance)
            let result = body(&stream)
            streams[choice] = stream
            return result
        }
    }

    private func withStream<T>(_ choice: String, _ keyPath: KeyPath<Stream, T>) -> T {
        withStream(choice) { $0[keyPath: keyPath] }
    }

    private func currentOrNewPick(for choice: String) -> String? {
        let existing = withStream(choice, \.pick)
        let pool = VideoLibrary.shared.shufflePool(for: choice)
        if let existing, pool.contains(existing) {
            return existing
        }
        let fresh = pool.randomElement()
        guard fresh != existing else { return fresh }
        setPick(fresh, for: choice)
        return fresh
    }

    private func setPick(_ pick: String?, for choice: String) {
        let date = pick == nil ? nil : Date.now
        withStream(choice) { stream in
            stream.pick = pick
            stream.lastAdvance = date
        }
        let defaults = UserDefaults.standard
        defaults.set(pick, forKey: ShuffleKeys.pick(choice))
        defaults.set(date, forKey: ShuffleKeys.lastAdvance(choice))
    }

    private func armTimerIfNeeded(for choice: String) {
        queue.async { [self] in
            stopTimer(choice)
            guard let interval = withStream(choice, \.frequency).interval else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval)
            source.setEventHandler { [weak self] in self?.tick(choice) }
            timers[choice] = source
            source.resume()
        }
    }

    private func stopTimer(_ choice: String) {
        timers[choice]?.cancel()
        timers[choice] = nil
    }

    private func tick(_ choice: String) {
        guard isActive(choice) else { return }
        // Switching while nothing is visible would fight the paused policy and waste
        // a decode; defer to the next wake instead.
        if PlaybackStore.snapshot.displaysAsleep {
            withStream(choice) { $0.pendingAdvance = true }
            traceLog("[Shuffle] \(choice) tick deferred — display asleep")
            return
        }
        advance(choice, reason: "timer")
    }

    /// Pick the tile's next video and retarget every live renderer showing the tile.
    /// The renderers keep their pause state across the switch. Runs on `queue`.
    /// With `from`, advances only while that is still the pick.
    private func advance(_ choice: String, reason: String, from expected: String? = nil) {
        if let expected, withStream(choice, \.pick) != expected {
            return
        }
        withStream(choice) { $0.pendingAdvance = false }
        let pool = VideoLibrary.shared.shufflePool(for: choice)
        guard pool.count >= 2 else {
            traceLog("[Shuffle] \(choice) advance skipped — \(pool.count) video(s) to shuffle")
            return
        }
        let current = withStream(choice, \.pick)
        let next: String
        switch withStream(choice, \.order) {
        case .sequential:
            next = current.flatMap(pool.firstIndex(of:)).map { pool[($0 + 1) % pool.count] } ?? pool[0]
        case .shuffle:
            var generator = SystemRandomNumberGenerator()
            next = withStream(choice) { $0.bag.next(after: current, in: pool, using: &generator) } ?? pool[0]
        }
        guard let url = VideoLibrary.shared.videoURL(for: next) else {
            extensionLog("[Shuffle] \(choice) advance failed — no file for \(next)")
            return
        }
        setPick(next, for: choice)

        let selector = VideoSourceSelection(choice: next, fallback: url)
        let renderers = SurfaceRegistry.shared.renderersWithLiveness(showing: choice)
        // A surface waiting out its teardown grace is off screen; cutting spares it a second decode.
        for (renderer, isLive) in renderers {
            if isLive {
                renderer.crossfade(to: selector)
            } else {
                renderer.switchVideo(selector: selector)
            }
        }
        PlaybackStore.post(.shufflePicked(next, choice: choice))
        extensionLog("[Shuffle] \(choice) advanced to \(next) on \(renderers.count) renderer(s) (\(reason))")
    }
}
