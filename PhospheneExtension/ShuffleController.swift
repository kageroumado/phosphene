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
        var lastAdvance: Date?
        /// A scheduled advance fired while the display slept or playback was paused;
        /// applied at the next wake.
        var pendingAdvance = false
        /// onLogin advances once per extension lifetime.
        var advancedThisLaunch = false
    }

    /// Shuffle All keeps the keys it has always used, so an update keeps its pick.
    private enum Keys {
        static func pick(_ choice: String) -> String {
            choice == shuffleChoiceID ? "shufflePick" : "shufflePick.\(choice)"
        }

        static func lastAdvance(_ choice: String) -> String {
            choice == shuffleChoiceID ? "shuffleLastAdvance" : "shuffleLastAdvance.\(choice)"
        }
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

    /// Called for every acquire. Activates the tile's stream and adopts the frequency the
    /// host sent in the descriptor's optionValues (nil = keep current, which starts at the
    /// picker's declared default).
    func noteAcquire(choice: String?, frequencyID: String?) {
        guard let choice, isShuffleChoice(choice) else {
            // A non-shuffle acquire does not deactivate by itself — another display
            // may still be on shuffle. The acquire records its surface's choice after
            // this call returns; check for remaining shuffle surfaces once that has
            // settled.
            queue.asyncAfter(deadline: .now() + 1.0) { [self] in syncActiveWithSurfaces() }
            return
        }
        let frequency = frequencyID.flatMap(ShuffleFrequencyID.init(rawValue:))
        let (becameActive, frequencyChanged, advanceForLogin) = withStream(choice) { stream in
            let wasActive = stream.active
            let oldFrequency = stream.frequency
            stream.active = true
            if let frequency {
                stream.frequency = frequency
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
            extensionLog("[Shuffle] \(choice) active, frequency=\(withStream(choice, \.frequency).rawValue)")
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
        let targets: [String] = if let choice, isShuffleChoice(choice) {
            [choice]
        } else {
            lock.withLock { streams in streams.filter(\.value.active).map(\.key) }
        }
        for choice in targets {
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

    /// Display woke (or screen unlocked). Applies the onWakeup schedule, flushes a
    /// pending timed advance, and catches up a timed schedule that elapsed during sleep.
    func noteWake() {
        let due = lock.withLock { streams -> [(String, String)] in
            streams.compactMap { choice, stream in
                guard stream.active else { return nil }
                switch stream.frequency {
                case .onWakeup:
                    return (choice, "wake")
                case .onLogin:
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

    /// Host asked to skip to the next item (the system shuffle affordance) on the tile
    /// `choice`, or on every active tile when the request names none. Returns false when
    /// no such tile is active.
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
        let savedPick = defaults.string(forKey: Keys.pick(choice))
        let savedAdvance = defaults.object(forKey: Keys.lastAdvance(choice)) as? Date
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
        defaults.set(pick, forKey: Keys.pick(choice))
        defaults.set(date, forKey: Keys.lastAdvance(choice))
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
    private func advance(_ choice: String, reason: String) {
        withStream(choice) { $0.pendingAdvance = false }
        let pool = VideoLibrary.shared.shufflePool(for: choice)
        guard pool.count >= 2 else {
            traceLog("[Shuffle] \(choice) advance skipped — \(pool.count) video(s) to shuffle")
            return
        }
        let current = withStream(choice, \.pick)
        var next = pool.randomElement() ?? pool[0]
        if next == current {
            let index = pool.firstIndex(of: next) ?? 0
            next = pool[(index + 1) % pool.count]
        }
        guard let url = VideoLibrary.shared.videoURL(for: next) else {
            extensionLog("[Shuffle] \(choice) advance failed — no file for \(next)")
            return
        }
        setPick(next, for: choice)

        let selector = VideoSourceSelection(choice: next, fallback: url)
        let renderers = SurfaceRegistry.shared.renderers(showing: choice)
        for renderer in renderers {
            renderer.switchVideo(selector: selector)
        }
        PlaybackStore.post(.shufflePicked(next, choice: choice))
        extensionLog("[Shuffle] \(choice) advanced to \(next) on \(renderers.count) renderer(s) (\(reason))")
    }
}
