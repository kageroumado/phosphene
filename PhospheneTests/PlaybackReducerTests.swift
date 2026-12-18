import Foundation
import Testing

/// Event sequences replayed through the pure reducer. Each test is a field report or a
/// defect of the edge-triggered model this replaced, stated as inputs and the target
/// the renderer must end up following.
@MainActor
struct PlaybackReducerTests {
    private let desktop = SurfaceKey(displayID: 1, surfaceUUID: UUID())
    private let newDesktop = SurfaceKey(displayID: 1, surfaceUUID: UUID())
    private let otherDisplay = SurfaceKey(displayID: 2, surfaceUUID: UUID())
    private let preview = SurfaceKey(displayID: 1, surfaceUUID: UUID())

    private func run(_ events: [PlaybackEvent], from state: PlaybackState = PlaybackState()) -> PlaybackState {
        events.reduce(state, PlaybackReducer.reduce)
    }

    private func policy(_ key: SurfaceKey, _ state: PlaybackState) -> PlaybackPolicy? {
        PlaybackReducer.targets(state)[key]?.policy
    }

    private func ramps(_ key: SurfaceKey, _ state: PlaybackState) -> Bool? {
        PlaybackReducer.targets(state)[key]?.ramps
    }

    private func prefs(_ configure: (inout PlaybackPrefs) -> Void) -> PlaybackEvent {
        var prefs = PlaybackPrefs()
        configure(&prefs)
        return .prefsLoaded(prefs)
    }

    private func acquire(_ key: SurfaceKey, _ choice: String = "A", role: SurfaceRole = .desktop) -> PlaybackEvent {
        .surfaceAcquired(key, displayID: key.displayID, role: role, choice: choice)
    }

    @Test
    func `HDR preference follows running sleeping and late surfaces`() throws {
        for json in [#"{"userPaused":true}"#, #"{"userPaused":true,"hdrMode":"future"}"#] {
            let old = try JSONDecoder().decode(PlaybackPrefs.self, from: Data(json.utf8))
            #expect(old.hdrMode == .automatic && old.userPaused)
        }
        let running = run([acquire(desktop), prefs { $0.hdrMode = .standard }])
        #expect(PlaybackReducer.targets(running)[desktop]?.hdrMode == .standard)
        let asleep = run([.displaysAsleepChanged(true), prefs { $0.hdrMode = .high }, acquire(otherDisplay)], from: running)
        for target in PlaybackReducer.targets(asleep).values {
            #expect(target.policy == .paused && target.hdrMode == .high)
        }
    }

    @Test
    func `frame matching is opt-in and follows existing and new surfaces`() throws {
        let base = run([acquire(desktop)])
        #expect(PlaybackReducer.targets(base)[desktop]?.frameMatchedTransitions == false)

        let legacy = try JSONDecoder().decode(PlaybackPrefs.self, from: Data(#"{"hdrMode":"standard","userPaused":true}"#.utf8))
        let enabled = try JSONDecoder().decode(
            PlaybackPrefs.self, from: Data(#"{"hdrMode":"standard","userPaused":true,"frameMatchedTransitions":true}"#.utf8),
        )
        let legacyState = run([.prefsLoaded(legacy)], from: base)
        var expected = try #require(PlaybackReducer.targets(legacyState)[desktop])
        #expect(!expected.frameMatchedTransitions && expected.hdrMode == .standard && expected.policy == .paused)
        expected.frameMatchedTransitions = true

        let on = run([.prefsLoaded(enabled)], from: legacyState)
        #expect(PlaybackReducer.targets(on)[desktop] == expected)
        let asleep = run([.displaysAsleepChanged(true), acquire(otherDisplay)], from: on)
        #expect(PlaybackReducer.targets(asleep)[otherDisplay]?.frameMatchedTransitions == true)
        var disabled = enabled
        disabled.frameMatchedTransitions = false
        let off = run([.prefsLoaded(disabled)], from: asleep)
        #expect(PlaybackReducer.targets(off)[desktop]?.frameMatchedTransitions == false)
    }

    // MARK: - Display sleep

    /// Sleep used to pause renderers directly while the policy ignored it, so the next
    /// recompute of any kind resumed playback on sleeping displays.
    @Test
    func `sleep holds through every other input`() {
        let state = run([
            acquire(desktop),
            .displaysAsleepChanged(true),
            prefs { _ in },
            .powerChanged(PowerState()),
            .agentUpdate(desktop, mode: .default, activity: .active),
            .screenLockChanged(true),
        ])
        #expect(policy(desktop, state) == .paused)
    }

    @Test
    func `wake restores the policy`() {
        let state = run([acquire(desktop), .displaysAsleepChanged(true), .displaysAsleepChanged(false)])
        #expect(policy(desktop, state) == .full)
    }

    // MARK: - Per-surface presentation

    @Test
    func `invalidated pair defers rendering until acquired again`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .surfaceInvalidated(desktop, isPaired: true),
            .agentUpdate(nil, mode: .locked, activity: .suspended),
            .systemAppearanceChanged(dark: true),
        ])
        let targets = PlaybackReducer.targets(state)
        #expect(targets[desktop]?.policy == .paused)
        #expect(targets[desktop]?.renderingSuspended == true)
        #expect(state.surfaces[desktop]?.mode == .locked)
        let acquired = PlaybackReducer.targets(run([acquire(desktop)], from: state))
        #expect(acquired[desktop]?.renderingSuspended == false)
        #expect(acquired[desktop]?.wantsDark == true)
        #expect(acquired[desktop]?.policy == .full)
    }

    @Test
    func `a replacement inherits the invalidated surface's presentation but starts active`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .suspended),
            .surfaceInvalidated(desktop, isPaired: true),
            acquire(newDesktop),
        ])
        #expect(PlaybackReducer.targets(state)[desktop]?.renderingSuspended == true)
        #expect(PlaybackReducer.targets(state)[newDesktop]?.renderingSuspended == false)
        #expect(policy(newDesktop, state) == .full)
    }

    /// A Settings preview's `idle` used to overwrite the one global presentation mode and
    /// pause the lock screen.
    @Test
    func `preview updates do not reach the desktop`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            acquire(preview, role: .preview),
            .agentUpdate(desktop, mode: .locked, activity: .active),
            .agentUpdate(preview, mode: .idle, activity: .active),
        ])
        #expect(policy(desktop, state) == .full)
        #expect(policy(preview, state) == .paused)
    }

    @Test
    func `late update and teardown for an invalidated preview leave desktops alone`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            acquire(otherDisplay, "single"),
            acquire(preview, role: .preview),
            .screenLockChanged(true),
            .surfaceInvalidated(preview, isPaired: true),
        ])
        let targets = PlaybackReducer.targets(state)
        #expect(targets[desktop]?.policy == .full && targets[desktop]?.ramps == true)
        #expect(targets[otherDisplay]?.policy == .full && targets[otherDisplay]?.ramps == true)
        let liveIDs = [desktop.surfaceUUID: desktop, otherDisplay.surfaceUUID: otherDisplay]
        let lateUpdates = [preview.surfaceUUID, UUID()].compactMap { uuid in
            PlaybackEvent.agentUpdate(wallpaperUUID: uuid, resolved: liveIDs[uuid], mode: .idle, activity: .suspended)
        }
        #expect(lateUpdates.isEmpty)
        #expect(run(lateUpdates, from: state) == state)
        let removed = PlaybackReducer.targets(run([.surfaceRemoved(preview)], from: state))
        #expect(removed[preview] == nil)
        #expect(removed[desktop] == targets[desktop])
        #expect(removed[otherDisplay] == targets[otherDisplay])
    }

    @Test
    func `single keeps playing during grace and follows unaddressed updates`() throws {
        let state = run([acquire(desktop), acquire(otherDisplay, "single")])
        let invalidated = run([.surfaceInvalidated(desktop, isPaired: false)], from: state)
        #expect(invalidated == state)
        let update = try #require(PlaybackEvent.agentUpdate(wallpaperUUID: nil, resolved: nil, mode: .idle, activity: .suspended))
        let suspended = PlaybackReducer.targets(run([update], from: invalidated))
        for key in [desktop, otherDisplay] {
            #expect(suspended[key]?.policy == .paused)
            #expect(suspended[key]?.renderingSuspended == false)
        }
    }

    // MARK: - Lock screen

    @Test
    func `only an active lock-only desktop permits selection playback`() {
        let state = run([prefs { $0.alwaysPauseDesktop = true }, acquire(desktop), acquire(preview, role: .preview)])
        let targets = PlaybackReducer.targets(state)
        #expect(targets[desktop]?.allowsSelectionPlayback == true)
        #expect(targets[preview]?.allowsSelectionPlayback == false)
        let paused = run([prefs { $0.alwaysPauseDesktop = true; $0.userPaused = true }], from: state)
        #expect(PlaybackReducer.targets(paused)[desktop]?.allowsSelectionPlayback == false)
        let asleep = run([.displaysAsleepChanged(true)], from: state)
        #expect(PlaybackReducer.targets(asleep)[desktop]?.allowsSelectionPlayback == false)
    }

    @Test
    func `selection deceleration follows each desktop's pause conditions`() {
        let state = run([acquire(desktop), acquire(otherDisplay), prefs {
            $0.alwaysPauseDesktop = true
            $0.pausedDisplays = [1]
        }])
        #expect(PlaybackReducer.targets(state)[desktop]?.allowsSelectionPlayback == false)
        #expect(PlaybackReducer.targets(state)[otherDisplay]?.allowsSelectionPlayback == true)

        let covered = run([prefs {
            $0.alwaysPauseDesktop = true
            $0.fullscreenDisplays = [2]
        }], from: state)
        #expect(PlaybackReducer.targets(covered)[desktop]?.allowsSelectionPlayback == true)
        #expect(PlaybackReducer.targets(covered)[otherDisplay]?.allowsSelectionPlayback == false)
    }

    @Test
    func `only a different choice can carry desktop selection motion across WallpaperIDs`() {
        let state = run([prefs { $0.alwaysPauseDesktop = true }, acquire(desktop), acquire(preview, "B", role: .preview)])
        let repeated = run([acquire(newDesktop)], from: state)
        #expect(PlaybackReducer.selectionPredecessor(of: newDesktop, in: repeated) == nil)
        let different = run([acquire(newDesktop, "B"), acquire(otherDisplay, "B")], from: state)
        #expect(PlaybackReducer.selectionPredecessor(of: newDesktop, in: different) == desktop)
        #expect(PlaybackReducer.selectionPredecessor(of: otherDisplay, in: different) == nil)
        #expect(PlaybackReducer.selectionPredecessor(of: preview, in: different) == nil)

        let paused = run([prefs { $0.alwaysPauseDesktop = true; $0.pausedDisplays = [1] }], from: different)
        #expect(PlaybackReducer.selectionPredecessor(of: newDesktop, in: paused) == nil)
        let single = run([.surfaceInvalidated(desktop, isPaired: false)], from: different)
        #expect(PlaybackReducer.selectionPredecessor(of: newDesktop, in: single) == desktop)
        let pair = run([.surfaceInvalidated(desktop, isPaired: true)], from: different)
        #expect(PlaybackReducer.selectionPredecessor(of: newDesktop, in: pair) == nil)
    }

    /// loginwindow reports the lock before the agent updates any surface; playback
    /// starts on the notification, with a ramp.
    @Test
    func `lock notification plays before the agent updates`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .screenLockChanged(true),
        ])
        #expect(policy(desktop, state) == .full)
        #expect(ramps(desktop, state) == true)
    }

    @Test
    func `unlock ramps back to paused`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .screenLockChanged(true),
            .screenLockChanged(false),
        ])
        #expect(policy(desktop, state) == .paused)
        #expect(ramps(desktop, state) == true)
    }

    /// An agent update between lock and unlock used to clear the lock flag, so the
    /// lock screen paused whenever the desktop surface was told `default`.
    @Test
    func `agent default during lock keeps playing`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .screenLockChanged(true),
            .agentUpdate(desktop, mode: .default, activity: .active),
        ])
        #expect(policy(desktop, state) == .full)
    }

    /// A foreign screensaver over the lock screen still pauses us.
    @Test
    func `lock does not override A foreign screensaver`() {
        let state = run([
            acquire(desktop),
            .screenLockChanged(true),
            .agentUpdate(desktop, mode: .idle, activity: .active),
        ])
        #expect(policy(desktop, state) == .paused)
    }

    /// The field report: a new wallpaper picked while the desktop is hidden, then the
    /// screen locked. The new surface must play on the lock screen.
    @Test
    func `new wallpaper picked while hidden plays on lock`() {
        let hidden = run([
            prefs {
                $0.pauseWhenOccluded = true
                $0.desktopOccluded = true
            },
            acquire(desktop, "A"),
            acquire(newDesktop, "B"),
            .surfaceRemoved(desktop),
        ])
        #expect(policy(newDesktop, hidden) == .paused)

        let locked = run([.screenLockChanged(true)], from: hidden)
        #expect(policy(newDesktop, locked) == .full)
    }

    @Test
    func `new wallpaper picked in lock screen only mode plays on lock`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop, "A"),
            acquire(newDesktop, "B"),
            .screenLockChanged(true),
        ])
        #expect(policy(newDesktop, state) == .full)
    }

    /// A surface acquired while its predecessor is on the lock screen starts locked,
    /// rather than on the desktop default it would otherwise assume.
    @Test
    func `surface acquired mid lock starts locked`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .active),
            acquire(newDesktop),
        ])
        #expect(policy(newDesktop, state) == .full)
    }

    // MARK: - Ramps

    @Test
    func `presentation change ramps only in lock screen only mode`() {
        let plain = run([
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .active),
        ])
        #expect(ramps(desktop, plain) == false)

        let lockOnly = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .active),
        ])
        #expect(ramps(desktop, lockOnly) == true)
    }

    @Test
    func `suspended activity cuts`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .suspended),
        ])
        #expect(policy(desktop, state) == .paused)
        #expect(ramps(desktop, state) == false)
    }

    @Test
    func `coverage changes ramp and other prefs cut`() {
        let base = run([acquire(desktop), prefs { $0.pauseWhenOccluded = true }])
        let covered = run([prefs {
            $0.pauseWhenOccluded = true
            $0.occludedDisplays = [1]
        }], from: base)
        #expect(policy(desktop, covered) == .paused)
        #expect(ramps(desktop, covered) == true)

        let userPaused = run([prefs {
            $0.pauseWhenOccluded = true
            $0.userPaused = true
        }], from: base)
        #expect(policy(desktop, userPaused) == .paused)
        #expect(ramps(desktop, userPaused) == false)
    }

    @Test
    func `power changes cut`() {
        let state = run([
            prefs { $0.alwaysPauseDesktop = true },
            acquire(desktop),
            .agentUpdate(desktop, mode: .locked, activity: .active),
            .powerChanged(PowerState(thermalState: .critical)),
        ])
        #expect(policy(desktop, state) == .paused)
        #expect(ramps(desktop, state) == false)
    }

    // MARK: - Per-display prefs

    @Test
    func `per display pause leaves other displays playing`() {
        let state = run([acquire(desktop), acquire(otherDisplay), prefs { $0.pausedDisplays = [1] }])
        #expect(policy(desktop, state) == .paused)
        #expect(policy(otherDisplay, state) == .full)
    }

    // MARK: - Published state

    /// The agent never sends `selectedChoicesDidChange` to us on macOS 27, so the
    /// current video comes from the newest desktop surface.
    @Test
    func `current video follows the newest desktop surface`() {
        let state = run([acquire(desktop, "A"), acquire(preview, "C", role: .preview), acquire(newDesktop, "B")])
        let published = PlaybackReducer.published(state)
        #expect(published.currentVideoID == "B")
        #expect(published.isActive)
        #expect(published.displays == [PublishedState.Display(displayID: 1, videoID: "B")])
    }

    @Test
    func `current video outlives teardown`() {
        let state = run([acquire(desktop, "A"), .surfaceRemoved(desktop)])
        let published = PlaybackReducer.published(state)
        #expect(published.currentVideoID == "A")
        #expect(!published.isActive)
    }

    @Test
    func `removed video is forgotten`() {
        let state = run([acquire(desktop, "A"), .surfaceRemoved(desktop), .videoRemoved("A")])
        #expect(PlaybackReducer.published(state).currentVideoID == nil)
    }

    @Test
    func `shuffle resolves to the pick`() {
        let state = run([.shufflePicked("X"), acquire(desktop, shuffleChoiceID), .shufflePicked("Y")])
        #expect(PlaybackReducer.published(state).currentVideoID == "Y")
        #expect(state.lastVideoID == "Y")
        let empty = run([.shufflePicked(nil), .surfaceRemoved(desktop)], from: state)
        #expect(PlaybackReducer.published(empty).currentVideoID == nil)
        #expect(!PlaybackReducer.published(empty).isActive)
    }

    @Test
    func `each shuffle tile resolves to its own pick`() {
        let calm = shuffleChoiceID(forCollection: UUID().uuidString)
        let state = run([
            acquire(desktop, shuffleChoiceID), acquire(otherDisplay, calm),
            .shufflePicked("X"), .shufflePicked("C", choice: calm),
        ])
        let displays = PlaybackReducer.published(state).displays
        #expect(displays.map(\.videoID) == ["X", "C"])
        let removed = run([.videoRemoved("C")], from: state)
        #expect(removed.shufflePicks == [shuffleChoiceID: "X"])
    }

    @Test
    func `repeated lock state leaves state unchanged`() {
        let locked = run([acquire(desktop), .screenLockChanged(true)])
        #expect(run([.screenLockChanged(true)], from: locked) == locked)
    }
}
