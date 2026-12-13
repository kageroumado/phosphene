import CoreMedia
import Testing

struct PlaythroughScheduleTests {
    private func seconds(_ value: Double) -> CMTime {
        CMTime(seconds: value, preferredTimescale: 600)
    }

    @Test
    func `a long video reports at its first loop end`() {
        let end = VideoRenderer.playthroughLoopEnd(loopStart: seconds(100), duration: seconds(30), now: seconds(101.2))
        #expect(end == seconds(130))
    }

    @Test(arguments: [0.5, 2.0, 3.0, 4.0, 9.9])
    func `a short clip loops until the minimum dwell has played`(duration: Double) {
        let start = seconds(100)
        // A crossfade hands off about 1.2 s after the incoming clip started.
        let end = VideoRenderer.playthroughLoopEnd(loopStart: start, duration: seconds(duration), now: start + seconds(1.2))
        let played = (end - start).seconds
        #expect(played >= VideoRenderer.minimumDwell.seconds)
        #expect(played < VideoRenderer.minimumDwell.seconds + duration)
        let loops = played / duration
        #expect(abs(loops - loops.rounded()) < 1e-9, "ends on a loop boundary")
    }

    @Test
    func `the check is never due before its lead`() {
        // Rearmed late, e.g. after a long pause: skip to a loop end the lead still fits before.
        let now = seconds(160)
        let end = VideoRenderer.playthroughLoopEnd(loopStart: seconds(100), duration: seconds(30), now: now)
        #expect(end - VideoRenderer.playthroughLead >= now)
        #expect(end == seconds(190))
    }
}
