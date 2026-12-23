/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Testing
@testable import TabMail

/// The gate, the clock and the line of a query function's timing (#1451).
@Suite("A query function's timing line")
struct QueryTimingTests {

    private final class Probe {
        var bodies = 0
        var clockReads = 0
        var lines: [String] = []
    }

    private struct Refused: Error, Equatable { let code: Int }

    /// Runs `body` with a clock that moves 2.5 ms a reading.
    private static func run<T>(_ probe: Probe, open: Bool, _ body: () throws -> T) rethrows -> T {
        try QueryTimer.run(
            Self.self, "read(_:id:)", isOpen: { open },
            now: { probe.clockReads += 1; return UInt64(probe.clockReads) * 2_500_000 },
            write: { probe.lines.append($0) },
            { probe.bodies += 1; return try body() })
    }

    @Test("Gate closed: the body runs once and the clock is never read")
    func closedGateOnlyRunsTheBody() {
        let probe = Probe()
        #expect(Self.run(probe, open: false) { 7 } == 7)
        #expect(throws: Refused(code: 3)) { try Self.run(probe, open: false) { throw Refused(code: 3) } }
        #expect(probe.bodies == 2)
        #expect(probe.clockReads == 0)
        #expect(probe.lines.isEmpty)
    }

    @Test("Gate open: the body runs once and writes one line")
    func openGateWritesOneLine() {
        let probe = Probe()
        #expect(Self.run(probe, open: true) { 7 } == 7)
        #expect(probe.bodies == 1)
        #expect(probe.lines == ["[Query] QueryTimingTests.read(_:id:) 2.5 ms"])
    }

    @Test("A collection's line carries its row count")
    func collectionLineCountsRows() {
        let probe = Probe()
        #expect(Self.run(probe, open: true) { ["a", "b", "c"] } == ["a", "b", "c"])
        #expect(Self.run(probe, open: true) { Set<String>() }.isEmpty)
        #expect(probe.lines == ["[Query] QueryTimingTests.read(_:id:) 2.5 ms rows=3",
                                "[Query] QueryTimingTests.read(_:id:) 2.5 ms rows=0"])
    }

    @Test("Gate open: an error passes through and still writes one line")
    func openGatePassesTheError() {
        let probe = Probe()
        #expect(throws: Refused(code: 4)) { try Self.run(probe, open: true) { throw Refused(code: 4) } }
        #expect(probe.bodies == 1)
        #expect(probe.lines == ["[Query] QueryTimingTests.read(_:id:) 2.5 ms"])
    }

    @Test("Both helpers run the body once and pass its value and error through")
    func helpersPassThrough() {
        var bodies = 0
        #expect(QueryTiming.measure(Self.self, #function) { bodies += 1; return 5 } == 5)
        #expect(SharedQueryTiming.measure(Self.self, #function) { bodies += 1; return 6 } == 6)
        #expect(throws: Refused(code: 1)) { try QueryTiming.measure(Self.self, #function) { throw Refused(code: 1) } }
        #expect(throws: Refused(code: 2)) { try SharedQueryTiming.measure(Self.self, #function) { throw Refused(code: 2) } }
        #expect(bodies == 2)
    }
}
