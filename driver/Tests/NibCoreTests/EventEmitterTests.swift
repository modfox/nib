import XCTest
import CoreGraphics
@testable import NibCore

final class EventEmitterTests: XCTestCase {
    private func sample(tip: Bool = false, barrel: Bool = false, secondary: Bool = false,
                        inRange: Bool = true, x: Int = 52643, y: Int = 29787) -> PenSample {
        PenSample(tipDown: tip, barrelButton: barrel, secondaryBarrel: secondary, eraser: false,
                  inverted: false, inRange: inRange, x: x, y: y, pressure: tip ? 4000 : 0,
                  tiltX: 0, tiltY: 0, twist: 0, distance: 0, serial: 0, toolID: 0)
    }
    private func makeEmitter(_ sink: RecordingSink) -> EventEmitter {
        EventEmitter(mapping: DisplayMapping(targetBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                     sink: sink)
    }

    // MARK: Movement deltas (10 raw counts = 1 point)

    private func makeDeltaEmitter(_ sink: RecordingSink) -> EventEmitter {
        EventEmitter(mapping: DisplayMapping(targetBounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
                                             xMax: 10000, yMax: 10000), sink: sink)
    }
    private func deltas(_ sink: RecordingSink, _ type: CGEventType) -> [[Int64]] {
        sink.events.filter { $0.type == type }.map {
            [$0.getIntegerValueField(.mouseEventDeltaX), $0.getIntegerValueField(.mouseEventDeltaY)]
        }
    }

    func testHoverReportsMovement() {
        let sink = RecordingSink(), em = makeDeltaEmitter(sink)
        em.handle(sample(x: 5000, y: 5000))
        em.handle(sample(x: 5050, y: 4970))
        em.handle(sample(x: 5050, y: 4970))
        XCTAssertEqual(deltas(sink, .mouseMoved), [[0, 0], [5, -3], [0, 0]])
    }

    func testDragReportsMovementIncludingThatOfThePress() {
        let sink = RecordingSink(), em = makeDeltaEmitter(sink)
        em.handle(sample(x: 5000, y: 5000))
        em.handle(sample(tip: true, x: 5010, y: 5000))
        em.handle(sample(tip: true, x: 5030, y: 5020))
        XCTAssertEqual(deltas(sink, .leftMouseDown), [[0, 0]])
        XCTAssertEqual(deltas(sink, .leftMouseDragged), [[3, 2]])
    }

    func testSlowMovementAccumulates() {
        let sink = RecordingSink(), em = makeDeltaEmitter(sink)
        for i in 0...50 { em.handle(sample(x: 5000 + 4 * i, y: 5000 - 4 * i)) }   // 0.4 pt a step
        let d = deltas(sink, .mouseMoved)
        // 20 points in all; the last may still be held back by floating-point remainder.
        XCTAssertEqual(Double(d.reduce(0) { $0 + $1[0] }), 20, accuracy: 1)
        XCTAssertEqual(Double(d.reduce(0) { $0 + $1[1] }), -20, accuracy: 1)
        XCTAssertTrue(d.allSatisfy { abs($0[0]) <= 1 && abs($0[1]) <= 1 })
    }

    func testReentryAndRemappingDoNotReportAJump() {
        let sink = RecordingSink(), em = makeDeltaEmitter(sink)
        em.handle(sample(x: 1000, y: 1000))
        em.handle(sample(inRange: false))
        em.handle(sample(x: 9000, y: 9000))
        em.setMapping(DisplayMapping(targetBounds: CGRect(x: 5000, y: 0, width: 1000, height: 1000),
                                     xMax: 10000, yMax: 10000))
        em.handle(sample(x: 9000, y: 9000))
        XCTAssertEqual(deltas(sink, .mouseMoved), [[0, 0], [0, 0], [0, 0]])
    }

    func testEraserContactIsAClick() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        var s = sample(); s.inverted = true
        em.handle(s)                                        // eraser hovering
        var down = s; down.eraser = true; down.pressure = 3000
        em.handle(down); em.handle(down)                    // eraser pressed (Tip bit stays 0)
        em.handle(s)                                        // lifted
        XCTAssertEqual(sink.clicks.map { $0.type }, [.leftMouseDown, .leftMouseUp])
        XCTAssertTrue(sink.types.contains(.leftMouseDragged))
        let prox = sink.events.first { $0.type == .tabletProximity }!
        XCTAssertEqual(prox.getIntegerValueField(.tabletProximityEventPointerType), 3)
        let press = sink.events.first { $0.type == .leftMouseDown }!
        XCTAssertGreaterThan(press.getDoubleValueField(.tabletEventPointPressure), 0)
        XCTAssertEqual(press.getIntegerValueField(.tabletEventPointButtons) & 0x1, 1)
    }

    func testWillPressFiresOncePerPress() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        var presses: [CGPoint] = []
        em.willPress = { presses.append($0) }
        em.handle(sample(tip: true)); em.handle(sample(tip: true)); em.handle(sample())
        var eraser = sample(); eraser.inverted = true; eraser.eraser = true
        em.handle(eraser)
        XCTAssertEqual(presses.count, 2)
        XCTAssertEqual(presses.first, sink.clicks.first?.location)
    }

    func testEventsComeFromTheHIDSystemState() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        em.handle(sample(tip: true))                        // proximity + mouse-down
        XCTAssertFalse(sink.events.isEmpty)
        for e in sink.events {
            XCTAssertEqual(e.getIntegerValueField(.eventSourceStateID),
                           Int64(CGEventSourceStateID.hidSystemState.rawValue))
        }
    }

    func testReassertProximityAnnouncesCurrentPointerType() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        em.reassertProximity()                              // out of range: nothing
        XCTAssertTrue(sink.events.isEmpty)
        var s = sample(); s.inverted = true
        em.handle(s)
        sink.clear()
        em.reassertProximity()
        XCTAssertEqual(sink.types, [.tabletProximity])
        XCTAssertEqual(sink.events[0].getIntegerValueField(.tabletProximityEventEnterProximity), 1)
        XCTAssertEqual(sink.events[0].getIntegerValueField(.tabletProximityEventPointerType), 3)
    }

    func testFlippingPenInRangeReannouncesProximity() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        em.handle(sample())                                 // pen tip enters
        var e = sample(); e.inverted = true
        em.handle(e)                                        // eraser, no exit in between
        let prox = sink.events.filter { $0.type == .tabletProximity }
        XCTAssertEqual(prox.map { $0.getIntegerValueField(.tabletProximityEventPointerType) }, [1, 3])
        sink.clear()
        em.handle(e)                                        // steady state: no repeat
        XCTAssertFalse(sink.types.contains(.tabletProximity))
    }

    func testLeavingProximityWithTipDownReleasesTip() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        em.handle(sample(tip: true))
        em.handle(sample(inRange: false, x: 0, y: 0))
        XCTAssertEqual(sink.clicks.map { $0.type }, [.leftMouseDown, .leftMouseUp])
        // Released where the pen last was, not at the out-of-range sample's (0,0).
        XCTAssertEqual(sink.clicks.last!.location, sink.clicks.first!.location)
        XCTAssertEqual(sink.types.last, .tabletProximity)
    }

    func testResetMidStrokeReleasesEverything() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        em.handle(sample(tip: true, barrel: true, secondary: true))
        sink.clear()
        em.reset()
        XCTAssertEqual(Set(sink.clicks.map { $0.type.rawValue }),
                       Set([CGEventType.leftMouseUp, .rightMouseUp, .otherMouseUp].map { $0.rawValue }))
        XCTAssertEqual(sink.types.last, .tabletProximity)
        sink.clear()
        em.reset()                       // idempotent: nothing left to release
        XCTAssertTrue(sink.events.isEmpty)
    }

    func testPenDoubleTapIsADoubleClick() {
        let sink = RecordingSink(), clock = TestClock()
        let em = EventEmitter(mapping: DisplayMapping(targetBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                              sink: sink, now: { clock.t })
        em.handle(sample(tip: true)); em.handle(sample())
        clock.advance(0.2)
        em.handle(sample(tip: true)); em.handle(sample())
        let states = sink.clicks.map { $0.getIntegerValueField(.mouseEventClickState) }
        XCTAssertEqual(states, [1, 1, 2, 2])
    }

    func testPressureIsScaledByTheProfilesMax() {
        let sink = RecordingSink(), em = makeEmitter(sink)
        var p = DeviceProfile.dth2420
        p.pen.pressureLogicalMax = 2047            // a lower-resolution model
        em.setProfile(p)
        em.handle(sample(tip: true))               // pressure 4000 > 2047 → clamped to 1.0
        let down = sink.events.first { $0.type == .leftMouseDown }!
        XCTAssertEqual(down.getDoubleValueField(.mouseEventPressure), 1.0, accuracy: 1e-6)
        em.setProfile(.dth2420)
        em.handle(sample(tip: true))               // 4000 / 8191
        XCTAssertEqual(sink.events.last { $0.type == .leftMouseDragged }!
                           .getDoubleValueField(.tabletEventPointPressure), 4000.0 / 8191.0, accuracy: 1e-3)
    }
}
