import XCTest
import AppKit
import CoreGraphics
@testable import NibCore

final class TouchGestureTests: XCTestCase {
    private var sink: RecordingSink!
    private var clock: TestClock!
    private var engine: TouchGestureEngine!
    private var swipes: [Int] = []

    override func setUp() {
        sink = RecordingSink(); clock = TestClock(); swipes = []
        let clock = self.clock!
        engine = TouchGestureEngine(sink: sink, now: { clock.t })
        engine.tapMapping = DisplayMapping(targetBounds: CGRect(x: 0, y: 0, width: 1536, height: 864),
                                           xMax: 15360, yMax: 8640)
        engine.onSwipe = { [unowned self] in self.swipes.append($0) }
    }

    func testQuickTapClicksAtMappedPoint() {
        engine.handle(frame([(7680, 4320)]))
        clock.advance(0.1)
        engine.handle(frame([]))
        XCTAssertEqual(sink.types, [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(sink.events[0].location, CGPoint(x: 768, y: 432))
    }

    func testSlowTouchIsNotATap() {
        engine.handle(frame([(7680, 4320)]))
        clock.advance(0.5)
        engine.handle(frame([]))
        XCTAssertTrue(sink.events.isEmpty)
    }

    func testTwoFingerMoveScrollsAfterSettle() {
        engine.handle(frame([(5000, 4000), (6000, 4000)]))   // landing: not yet settled
        clock.advance(0.1)
        engine.handle(frame([(5000, 4000), (6000, 4000)]))   // settled: records centroid
        XCTAssertTrue(sink.events.isEmpty)
        clock.advance(0.01)
        engine.handle(frame([(5000, 4100), (6000, 4100)]))   // move → scroll
        XCTAssertEqual(sink.types, [.scrollWheel])
    }

    func testThreeFingerSwipeFiresOnce() {
        engine.handle(frame([(4000, 4000), (5000, 4000), (6000, 4000)]))
        clock.advance(0.05)
        engine.handle(frame([(6000, 4000), (7000, 4000), (8000, 4000)]))   // +2000 right
        clock.advance(0.05)
        engine.handle(frame([(8000, 4000), (9000, 4000), (10000, 4000)]))
        XCTAssertEqual(swipes, [123])
        XCTAssertFalse(sink.types.contains(.scrollWheel))
    }

    // MARK: - Pinch

    /// Two fingers `spread` apart horizontally, centred on (7680, 4320), after `dt`.
    private func pinch(_ spread: Int, centerY: Int = 4320, after dt: TimeInterval = 0.01) {
        clock.advance(dt)
        engine.handle(frame([(7680 - spread / 2, centerY), (7680 + spread / 2, centerY)]))
    }
    private var magnifies: [NSEvent] {
        sink.events.filter { $0.type.rawValue == 29 }.compactMap { NSEvent(cgEvent: $0) }
    }

    func testPinchDecodesAsAppKitMagnify() {
        pinch(1000); pinch(1000, after: 0.1)
        pinch(1200); pinch(1500)
        engine.handle(frame([]))
        XCTAssertEqual(magnifies.map(\.type), [.magnify, .magnify, .magnify, .magnify])
        XCTAssertEqual(magnifies.map(\.phase), [.began, .changed, .changed, .ended])
        // The steps multiply up to the overall change in finger distance: 1000 → 1500.
        XCTAssertEqual(magnifies.reduce(1) { $0 * (1 + $1.magnification) }, 1.5, accuracy: 0.001)
        XCTAssertEqual(sink.events.first?.location, CGPoint(x: 768, y: 432))
        XCTAssertFalse(sink.types.contains(.scrollWheel))
    }

    func testPinchingInZoomsOut() {
        pinch(2000); pinch(2000, after: 0.1); pinch(1000)
        XCTAssertEqual(magnifies.last?.magnification ?? 0, -0.5, accuracy: 0.001)
    }

    func testScrollStaysAScrollWhenFingersDriftApart() {
        pinch(1000); pinch(1000, after: 0.1)
        pinch(1020, centerY: 4520); pinch(1400, centerY: 4600)
        XCTAssertEqual(sink.types, [.scrollWheel, .scrollWheel])
    }

    func testSlowScrollKeepsTheTravelBeforeRecognition() {
        engine.scrollGain = 1
        pinch(1000); pinch(1000, after: 0.1)
        pinch(1000, centerY: 4370); pinch(1000, centerY: 4420)
        XCTAssertEqual(sink.events.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, [100])
    }

    func testPinchEndsOnceWhenInterrupted() {
        let interruptions: [(String, () -> Void)] = [
            ("pen", { self.engine.setPenInProximity(true); self.pinch(1500) }),
            ("third finger", { self.engine.handle(frame([(1000, 1000), (2000, 1000), (3000, 1000)])) }),
            ("reset", { self.engine.reset() }),
        ]
        for (name, interrupt) in interruptions {
            setUp()
            pinch(1000); pinch(1000, after: 0.1); pinch(1200)
            interrupt()
            engine.handle(frame([]))
            XCTAssertEqual(magnifies.map(\.phase), [.began, .changed, .ended], name)
        }
    }

    func testPinchDisabledOnlyScrolls() {
        engine.pinchToZoom = false
        pinch(1000); pinch(1000, after: 0.1); pinch(1500); pinch(1500, centerY: 4420)
        XCTAssertEqual(sink.types, [.scrollWheel])
    }

    func testPenProximityBlocksTouch() {
        engine.setPenInProximity(true)
        engine.handle(frame([(7680, 4320)]))
        clock.advance(0.1)
        engine.handle(frame([]))
        XCTAssertTrue(sink.events.isEmpty)
    }

    func testDoubleTapIsADoubleClick() {
        for _ in 0..<2 {
            engine.handle(frame([(7680, 4320)]))
            clock.advance(0.1)
            engine.handle(frame([]))
            clock.advance(0.1)
        }
        XCTAssertEqual(sink.events.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2])
    }
}
