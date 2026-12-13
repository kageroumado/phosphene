import Testing

struct ShuffleBagTests {
    /// SplitMix64, so a failing pass replays from its seed.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test(arguments: [2, 3, 7])
    func `every pass plays each video once and never repeats across a boundary`(count: Int) throws {
        let pool = (0 ..< count).map { "video-\($0)" }
        for seed in UInt64(0) ..< 50 {
            var generator = SeededGenerator(state: seed)
            var bag = ShuffleBag()
            var current: String? = pool[0]
            var played: [String] = []
            for _ in 0 ..< count * 4 {
                let next = try #require(bag.next(after: current, in: pool, using: &generator))
                #expect(next != current, "seed \(seed)")
                played.append(next)
                current = next
            }
            for pass in stride(from: 0, to: played.count, by: count) {
                #expect(Set(played[pass ..< pass + count]) == Set(pool), "seed \(seed)")
            }
        }
    }

    @Test
    func `pool changes skip removed videos and add new ones at the next pass`() throws {
        var generator = SeededGenerator(state: 7)
        var bag = ShuffleBag()
        let first = try #require(bag.next(after: "a", in: ["a", "b", "c"], using: &generator))
        #expect(bag.upcoming.count == 2)

        let removed = try #require(bag.upcoming.first)
        let shrunk = ["a", "b", "c"].filter { $0 != removed }
        let second = try #require(bag.next(after: first, in: shrunk + ["d"], using: &generator))
        #expect(second != removed)
        #expect(second != "d")
        #expect(bag.upcoming.isEmpty)

        let third = try #require(bag.next(after: second, in: shrunk + ["d"], using: &generator))
        #expect(third != second)
        #expect(Set(bag.upcoming + [third]) == Set(shrunk + ["d"]))
    }
}
