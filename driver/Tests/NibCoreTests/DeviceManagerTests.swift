import XCTest
@testable import NibCore

final class DeviceManagerTests: XCTestCase {
    /// Attaching must send each interface's enable sequence. The transports aren't started, so
    /// the writes themselves fail; what matters is that every one of them is attempted.
    func testAttachSendsEnableSequences() {
        var attempts: [String: Int] = [:]
        let manager = DeviceManager(handlers: .init(
            onPen: { _ in }, onTouch: { _ in }, onProfileChange: { _ in },
            onEnableResult: { attempts[$0] = $1.count }))
        let profile = DeviceProfile.dth2420

        let transports = manager.makeTransports(profile)
        transports.pen.didAttach()
        transports.touch.didAttach()

        XCTAssertEqual(attempts, ["pen": profile.initSequence.count,
                                  "touch": profile.touchEnable.count])
    }

    /// Transports are rebuilt on every hotplug, so their handlers must not keep them alive.
    func testTransportsAreNotRetainedByTheirHandlers() {
        let manager = DeviceManager(handlers: .init(
            onPen: { _ in }, onTouch: { _ in }, onProfileChange: { _ in }))
        weak var pen: HIDTransport?
        weak var touch: HIDTransport?
        do {
            let transports = manager.makeTransports(.dth2420)
            pen = transports.pen
            touch = transports.touch
        }
        XCTAssertNil(pen)
        XCTAssertNil(touch)
    }
}
