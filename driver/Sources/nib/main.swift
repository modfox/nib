import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import NibCore

/// Activate the app that owns the normal window under `pt`, if it isn't already frontmost.
/// A pen press raises a background window, but macOS doesn't let a synthesized click activate
/// its app, so the app never gets proximity events and ignores the pen's tool (pen vs eraser).
/// Uses Accessibility (already granted for posting events) rather than relying on the click.
func activateApp(under pt: CGPoint) {
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return }
    for w in windows {                                       // front to back
        guard let b = w[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b), r.contains(pt) else { continue }
        if let alpha = w[kCGWindowAlpha as String] as? Double, alpha == 0 { continue }
        // Topmost visible window under the pen. Only normal windows (layer 0); the menu bar,
        // Dock, panels and overlays don't take focus from the frontmost app.
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              pid != getpid(),
              pid != NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)            // a hung app mustn't stall the pen
        if AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
        return
    }
}

// Resolve the device Nib should drive from whatever tablet is actually plugged in; fall
// back to the reference device if nothing recognized is connected. All model-specific
// identity, report layouts, mode-switch and touch-enable live in the profile — see
// NibCore/DeviceProfile.swift. The one-shot modes (log/touchlog/calibrate) resolve once
// via this helper; `run` delegates ongoing resolution + hotplug to DeviceManager.
func detectProfile() -> DeviceProfile {
    let detected = DeviceProfile.detectConnected()
    if let p = detected.first {
        FileHandle.standardError.write("nib: detected \(p.name)\n".data(using: .utf8)!)
        return p
    }
    FileHandle.standardError.write("nib: no known tablet detected, defaulting to \(DeviceProfile.dth2420.name)\n".data(using: .utf8)!)
    return .dth2420
}

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "run"

// The tablet's own display often re-registers with the window server *after* its HID
// interface re-attaches (e.g. on replug), so a mapping computed at attach time can land
// on the wrong screen. Rebuild mappings whenever the display configuration settles.
var onDisplayReconfigured: (() -> Void)?
func displayReconfigCallback(_ display: CGDirectDisplayID,
                             _ flags: CGDisplayChangeSummaryFlags,
                             _ userInfo: UnsafeMutableRawPointer?) {
    // Fires with .beginConfigurationFlag before the change and again after; act on "after".
    if flags.contains(.beginConfigurationFlag) { return }
    onDisplayReconfigured?()
}

/// Locate the tablet's own display so the pen maps 1:1 onto the tablet surface.
/// Matched by EDID, then native panel size (see DisplayLocator); falls back to the main display.
func cintiqDisplayBounds(_ profile: DeviceProfile) -> CGRect {
    if let id = DisplayLocator.tabletDisplayID(for: profile) {
        let b = CGDisplayBounds(id)
        FileHandle.standardError.write("nib: mapping to tablet display id=\(id) bounds=\(b)\n".data(using: .utf8)!)
        return b
    }
    FileHandle.standardError.write("nib: tablet display not found, using main display\n".data(using: .utf8)!)
    return CGDisplayBounds(CGMainDisplayID())
}

// Pen mode-switch: send the profile's feature reports to put the pen into its native
// high-resolution mode (buffers include the report-ID byte as data[0]).
func enableNativeMode(_ t: HIDTransport, _ profile: DeviceProfile) {
    let results = zip(profile.initSequence, t.applyFeatures(profile.initSequence))
    let summary = results.map { String(format: "0x%02x=%@", $0.0.reportID, $0.1 ? "ok" : "FAIL") }.joined(separator: ", ")
    FileHandle.standardError.write("nib: mode-switch sent (\(summary))\n".data(using: .utf8)!)
}

// Touch enable: send the profile's vendor OUTPUT reports to enable the multitouch sensor.
func enableTouch(_ t: HIDTransport, _ profile: DeviceProfile) {
    // Label by index + report ID so the log stays correct for any profile's sequence,
    // not just the DTH2420's specific two-write enable.
    let summary = zip(profile.touchEnable, t.applyOutputs(profile.touchEnable)).enumerated()
        .map { String(format: "[%d] 0x%02x=%@", $0.offset, $0.element.0.reportID, $0.element.1 ? "ok" : "FAIL") }
        .joined(separator: ", ")
    FileHandle.standardError.write("nib: touch-enable sent (\(summary))\n".data(using: .utf8)!)
}

switch mode {
case "log":
    // Confirm report-0x10 field offsets against real gestures.
    FileHandle.standardError.write("nib: logging pen reports (Ctrl-C to stop)\n".data(using: .utf8)!)
    let profile = detectProfile()
    var transport: HIDTransport!
    transport = HIDTransport(
        vendorID: profile.vendorID, productID: profile.penPID,
        onAttach: { enableNativeMode(transport, profile) },
        onReport: { reportID, payload in
            guard reportID == profile.pen.reportID, let s = PenReport.parse(payload, profile.pen) else { return }
            let line = String(format: "tiltX=%4d tiltY=%4d | tip=%d barrel=%d barrel2=%d eraser=%d prox=%d | x=%6d y=%6d p=%4d\n",
                              s.tiltX, s.tiltY,
                              s.tipDown ? 1 : 0, s.barrelButton ? 1 : 0, s.secondaryBarrel ? 1 : 0,
                              s.eraser ? 1 : 0, s.inRange ? 1 : 0, s.x, s.y, s.pressure)
            FileHandle.standardOutput.write(line.data(using: .utf8)!)
        })
    transport.start()
    CFRunLoopRun()

case "touchlog":
    // Raw-hex dump of the touch interface (PID 0x0355) to decode the finger report layout.
    FileHandle.standardError.write("nib: logging TOUCH reports (Ctrl-C to stop)\n".data(using: .utf8)!)
    let profile = detectProfile()
    var touchT: HIDTransport!
    touchT = HIDTransport(
        vendorID: profile.vendorID, productID: profile.touchPID,
        onAttach: {
            FileHandle.standardError.write("nib: TOUCH device opened; sending enable…\n".data(using: .utf8)!)
            enableTouch(touchT, profile)
        },
        onReport: { reportID, payload in
            let hex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
            FileHandle.standardOutput.write(String(format: "id=0x%02x len=%3d | %@\n", reportID, payload.count, hex).data(using: .utf8)!)
        })
    touchT.start()
    CFRunLoopRun()

case "calibrate":
    // Two-point calibration: warp the cursor to a target, the user aligns the pen tip
    // and holds; we capture the raw pen coords, then derive the pen active-range that
    // spans the display and save it. Does NOT emit pen events (cursor stays on target).
    let profile = detectProfile()
    let bounds = cintiqDisplayBounds(profile)
    func cerr(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
    // Targets as fractions of the display (the solver's space) and as screen points.
    let f1 = CGPoint(x: 0.15, y: 0.15), f2 = CGPoint(x: 0.85, y: 0.85)
    let p1 = CGPoint(x: bounds.minX + f1.x * bounds.width, y: bounds.minY + f1.y * bounds.height)
    let p2 = CGPoint(x: bounds.minX + f2.x * bounds.width, y: bounds.minY + f2.y * bounds.height)
    var solver = CalibrationSolver(target1: f1, target2: f2, pen: profile.pen)

    CGWarpMouseCursorPosition(p1)
    cerr("nib: CALIBRATION — place the pen tip exactly on the cursor dot (upper-left area) and hold still…")
    var calTransport: HIDTransport!
    calTransport = HIDTransport(
        vendorID: profile.vendorID, productID: profile.penPID,
        onAttach: { enableNativeMode(calTransport, profile) },
        onReport: { reportID, payload in
            guard reportID == profile.pen.reportID, let s = PenReport.parse(payload, profile.pen) else { return }
            switch solver.feed(s) {
            case .none: break
            case .firstCaptured:
                cerr("nib: got point 1. Lift the pen.")
            case .awaitingSecond:
                CGWarpMouseCursorPosition(p2)
                cerr("nib: point 1 captured. Now align the pen to the cursor (lower-right area) and hold…")
            case .finished(let cal):
                do { try cal.save(); cerr("nib: calibration saved to \(Calibration.fileURL.path)") }
                catch { cerr("nib: save failed: \(error)") }
                cerr(String(format: "nib: active raw range X[%.0f..%.0f] Y[%.0f..%.0f]",
                            cal.xMin, cal.xMax, cal.yMin, cal.yMax))
                exit(0)
            case .rejected:
                CGWarpMouseCursorPosition(p1)
                cerr("nib: calibration rejected (points too close or reversed) — try again from the upper-left dot")
            }
        })
    calTransport.start()
    CFRunLoopRun()

case "run":
    // Pen -> cursor with pressure/tilt via CGEvent tablet events.
    // Posting synthetic events requires the process to be Accessibility-trusted.
    // Key value equals kAXTrustedCheckOptionPrompt; use the literal to stay Swift-6 safe.
    let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(opts)
    FileHandle.standardError.write("nib: Accessibility trusted = \(trusted)\n".data(using: .utf8)!)
    if !trusted {
        FileHandle.standardError.write("nib: NOT trusted — events will be dropped. Grant this binary Accessibility in System Settings, then relaunch.\n".data(using: .utf8)!)
    }
    func log(_ s: String) { FileHandle.standardError.write("nib: \(s)\n".data(using: .utf8)!) }

    let config = NibConfig.load()
    // Start with an identity mapping; DeviceManager rebuilds it once a profile resolves.
    let emitter = EventEmitter(mapping: DisplayMapping(targetBounds: CGDisplayBounds(CGMainDisplayID())))
    let touchGesture = TouchGestureEngine()
    emitter.willPress = { activateApp(under: $0) }

    // (Re)build the pen + touch coordinate mappings for a given tablet. Called whenever the
    // active device changes, and after an in-app calibration.
    var activeProfile = DeviceProfile.dth2420
    func rebuildMappings(for profile: DeviceProfile) {
        let bounds = cintiqDisplayBounds(profile)
        var penMap = DisplayMapping(targetBounds: bounds,
                                    xMax: Double(profile.pen.xLogicalMax),
                                    yMax: Double(profile.pen.yLogicalMax))
        if let cal = Calibration.load() {
            cal.apply(to: &penMap)
            log("loaded calibration \(Calibration.fileURL.path)")
        } else {
            log("no calibration found, using full pen range")
        }
        emitter.setMapping(penMap)
        emitter.setProfile(profile)
        touchGesture.tapMapping = DisplayMapping(
            targetBounds: bounds,
            xMin: 0, xMax: Double(profile.touch.xLogicalMax),
            yMin: 0, yMax: Double(profile.touch.yLogicalMax))
    }

    // In-app calibration: captures raw pen coords at two on-screen targets, then applies
    // them against the currently-active device's display bounds.
    let calibration = CalibrationController(profile: { activeProfile }, apply: { cal in
        let m = DisplayMapping(targetBounds: cintiqDisplayBounds(activeProfile),
                               xMin: cal.xMin, xMax: cal.xMax, yMin: cal.yMin, yMax: cal.yMax)
        emitter.setMapping(m)
        try? cal.save()
    })

    // DeviceManager owns the pen/touch transports and re-resolves the profile on hotplug,
    // so plugging in a supported tablet later (or swapping models) just works.
    let manager = DeviceManager(handlers: .init(
        onPen: { s in
            if calibration.isActive { calibration.feed(s); return }   // capture instead of emit
            emitter.handle(s)
            touchGesture.setPenInProximity(s.inRange)                 // palm rejection gating
        },
        onTouch: { f in
            guard !calibration.isActive else { return }               // ignore touch during calibration
            touchGesture.handle(f)
        },
        onProfileChange: { p in
            emitter.reset()   // release anything held by the previous/unplugged device
            touchGesture.reset()
            if let p = p {
                activeProfile = p
                log("now driving \(p.name)")
                rebuildMappings(for: p)
            } else {
                // Keep `activeProfile` at its last value: with no tablet, display-bounds and
                // recalibration have no meaningful target anyway, and the last-known profile
                // is the sanest fallback (and the likely one on replug).
                log("no supported tablet connected")
            }
        },
        onEnableResult: { iface, results in
            let ok = results.allSatisfy { $0 }
            log("\(iface)-enable \(ok ? "ok" : "FAILED \(results)")")
        }))
    manager.start()

    // Re-map when displays change — notably when the tablet's panel appears a beat after
    // its HID interface on replug (otherwise the pen lands on the fallback display).
    onDisplayReconfigured = { rebuildMappings(for: activeProfile) }
    CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, nil)

    FileHandle.standardError.write("nib: running (needs Accessibility/Input-Monitoring permission)\n".data(using: .utf8)!)
    // Menu-bar agent: status item applies config live to the engines. NSApplication.run()
    // drives the main run loop, which the HID transports are scheduled on.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let statusBar = StatusBarController(config: config, emitter: emitter, touch: touchGesture,
                                        calibration: calibration,
                                        beforeCalibration: { emitter.reset(); touchGesture.reset() },
                                        calibrationBounds: { cintiqDisplayBounds(activeProfile) })
    _ = statusBar   // retained for the process lifetime

    // Proximity events only reach the frontmost app; re-announce the pen to whichever app
    // just became active so it picks up the current tool (pen vs eraser).
    let activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { _ in emitter.reassertProximity() }
    _ = activationObserver
    app.run()

case "capture":
    // Raw multi-interface HID dump for bringing up a NEW device. Opens every connected
    // interface of each known vendor and dumps every report as raw hex tagged by PID; with
    // --send-enable it first sends the best-guess (DTH2420) Wacom enable sequences. Run
    // this, then perform the labeled gestures from docs/ADDING-A-DEVICE.md (corners, hard
    // press, lift, 1/2/3-finger touches) to produce a capture bundle for a new
    // DeviceProfile + fixtures.
    // Passive by default: the DTH2420's vendor reports may mean something else on another
    // model, so they are only sent when the contributor opts in with --send-enable.
    let sendEnable = args.dropFirst(2).contains("--send-enable")
    FileHandle.standardError.write("nib: CAPTURE mode — raw report dump for a new device (Ctrl-C to stop)\n".data(using: .utf8)!)
    FileHandle.standardError.write((sendEnable
        ? "nib: --send-enable: sending the DTH2420 mode-switch + touch-enable to every interface\n"
        : "nib: passive capture (nothing is sent to the tablet; add --send-enable if the pen shows no reports)\n")
        .data(using: .utf8)!)
    let guess = DeviceProfile.dth2420   // best-guess enable sequences for the Wacom family
    var ifaces: [(vendor: UInt16, pid: UInt16)] = []
    for v in Set(DeviceProfile.all.map({ $0.vendorID })) {
        for info in HIDTransport.enumerate(vendorID: v)
        where !ifaces.contains(where: { $0.vendor == info.vendorID && $0.pid == info.productID }) {
            ifaces.append((info.vendorID, info.productID))
        }
    }
    if ifaces.isEmpty {
        FileHandle.standardError.write("nib: no HID interfaces found for known vendors\n".data(using: .utf8)!)
        exit(1)
    }
    let ifaceList = ifaces.map { String(format: "0x%04x", $0.pid) }.joined(separator: " ")
    FileHandle.standardError.write("nib: capturing \(ifaces.count) interface(s): \(ifaceList)\n".data(using: .utf8)!)
    var captureTransports: [HIDTransport] = []
    for iface in ifaces {
        var t: HIDTransport!
        t = HIDTransport(
            vendorID: iface.vendor, productID: iface.pid,
            onAttach: {
                guard sendEnable else {
                    FileHandle.standardError.write(String(format: "nib: opened 0x%04x (passive)\n", iface.pid).data(using: .utf8)!)
                    return
                }
                FileHandle.standardError.write(String(format: "nib: opened 0x%04x; sending best-guess enable\n", iface.pid).data(using: .utf8)!)
                _ = t.applyFeatures(guess.initSequence)   // best effort; failures are expected on non-pen interfaces
                _ = t.applyOutputs(guess.touchEnable)      // best effort; failures are expected on non-touch interfaces
            },
            onReport: { reportID, payload in
                let hex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
                FileHandle.standardOutput.write(String(format: "pid=0x%04x id=0x%02x len=%3d | %@\n",
                                                       iface.pid, reportID, payload.count, hex).data(using: .utf8)!)
            })
        t.start()
        captureTransports.append(t)
    }
    _ = captureTransports   // retained for the process lifetime
    CFRunLoopRun()

default:
    FileHandle.standardError.write("usage: nib [run|log|touchlog|calibrate|capture [--send-enable]]\n".data(using: .utf8)!)
    exit(2)
}
