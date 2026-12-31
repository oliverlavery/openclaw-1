import Foundation
import IOKit.hid
import OSLog

/// Maps Jabra speakerphone call-control HID usages to Talk controls, and drives the
/// on-call ring from Talk state.
///
/// Verified live against a Jabra Speak2 75 (2026-12-30), telephony page 0x0B inputs:
/// 0x20 hook switch (answer button), 0x2F phone mute, 0x97 hook state (1 = off hook).
/// The hangup button sends no press code of its own; it only drops 0x97 from 1 to 0.
/// Ring LEDs are output report 2, byte 1 (telephony page outputs): bit 0 off hook
/// (green), bit 1 mute (lights the mute button). Byte 0 (LED page) does nothing on
/// this firmware.
@MainActor
final class JabraButtonMonitor {
    static let shared = JabraButtonMonitor()

    private let logger = Logger(subsystem: "ai.openclaw", category: "jabra.buttons")
    private var manager: IOHIDManager?
    private var hookState: Int = 0
    /// True only while the device is genuinely off-hook (answer pressed, 0x97 seen at 1).
    /// The speakerphone re-announces hook state spontaneously, so a bare 1->0 edge is
    /// ambiguous; we only treat a drop as hangup when we were actually in a call.
    private var inCall: Bool = false
    /// Opening the Jabra as the audio input makes its firmware re-announce its state
    /// (hook switch 0x20=1, hook state 0x97) about a second later. Those echoes look
    /// exactly like button presses, so button-driven transitions are ignored until
    /// this time after Talk mode starts.
    private var echoGuardUntil: Date = .distantPast
    private static let echoGuardInterval: TimeInterval = 3.0
    private var lastHookSwitchAt: Date = .distantPast

    private static let usagePageTelephony: UInt32 = 0x0B
    /// Vendor mirror page. In the device's sleep/fail state the call-button press is
    /// reported ONLY here (observed 2026-12-30 00:22: telephony page 0xB never carried
    /// usage 0x20 value=1 while the mirror did), so hook-switch presses must be accepted
    /// from both pages — deduped so one physical press cannot toggle Talk twice.
    private static let usagePageVendorMirror: UInt32 = 0xFF30
    private static let hookSwitchDedupeInterval: TimeInterval = 0.5
    private static let usageHookSwitch: UInt32 = 0x20
    private static let usagePhoneMute: UInt32 = 0x2F
    private static let usageHookState: UInt32 = 0x97
    private static let ringReportID: CFIndex = 2
    private static let ringByteOffHook: UInt8 = 0x01
    /// GN Audio / Jabra USB vendor id. Matching by vendor (not usage page) captures
    /// every HID collection the speakerphone exposes — call control lives outside the
    /// consumer page — and keeps keyboards/webcams out of the event trace.
    private static let jabraVendorID: Int = 2830   // 0x0B0E

    var isEnabled: Bool {
        AppDefaults.standard.object(forKey: jabraCallButtonsEnabledKey) as? Bool ?? true
    }

    func start() {
        guard self.manager == nil, !ProcessInfo.processInfo.isRunningTests else { return }
        guard self.isEnabled else {
            Self.diagnose("start skipped: jabraCallButtonsEnabled is false")
            return
        }
        var access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        Self.diagnose("start: IOHIDCheckAccess(listen)=\(Self.accessName(access))")
        if access != kIOHIDAccessTypeGranted {
            self.logger.info("jabra buttons: input monitoring not granted; requesting")
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            // IOHIDRequestAccess can report the grant synchronously when the TCC prompt
            // has already been answered, so re-check and continue instead of bailing out
            // and requiring an app restart (review 2026-12-31 must-fix #5).
            access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
            Self.diagnose("start: after request access=\(Self.accessName(access))")
            if access != kIOHIDAccessTypeGranted {
                self.logger.info("jabra buttons: input monitoring still not granted; not listening")
                return
            }
        }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.jabraVendorID,
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { context, _, _, value in
            guard let context else { return }
            let monitor = Unmanaged<JabraButtonMonitor>.fromOpaque(context).takeUnretainedValue()
            let element = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(element)
            let usage = IOHIDElementGetUsage(element)
            let intValue = IOHIDValueGetIntegerValue(value)
            Task { @MainActor in
                monitor.handle(page: page, usage: usage, value: intValue)
            }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            self.logger.error("jabra buttons: IOHIDManagerOpen failed \(result, privacy: .public)")
            Self.diagnose("start: IOHIDManagerOpen FAILED code=\(result)")
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            return
        }
        self.manager = manager
        var matched: [String] = []
        if let devSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            for d in devSet {
                matched.append(IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String ?? "?")
            }
        }
        Self.diagnose("start: LISTENING (access=granted, open=ok) matchedDevices=[\(matched.joined(separator: ", "))]")
        self.logger.info("jabra buttons: listening")
    }

    /// Writes a trace to a world-readable file. OSLog `.info` is not persisted by
    /// the log daemon, which made the silent-failure path here undebuggable from
    /// outside the app; this gives us an observable record of the access verdict.
    static func diagnose(_ message: String) {
        let line = "\(Date()) [\(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        let url = URL(fileURLWithPath: "/tmp/openclaw-jabra-diag.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    static func accessName(_ access: IOHIDAccessType) -> String {
        switch access {
        case kIOHIDAccessTypeGranted: return "GRANTED"
        case kIOHIDAccessTypeDenied: return "DENIED"
        case kIOHIDAccessTypeUnknown: return "UNKNOWN"
        default: return "raw(\(access.rawValue))"
        }
    }

    func stop() {
        // Drop call tracking so a later start() begins from a clean state and a stale
        // in-call flag cannot survive an unplug/replug (review 2026-12-31 must-fix #3).
        self.inCall = false
        self.hookState = 0
        guard let manager = self.manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
    }

    private func handle(page: UInt32, usage: UInt32, value: Int) {
        // Record EVERY event (any page/usage) to the file diagnostic: OSLog .info is
        // not persisted, so without this a press that "does nothing" is indistinguishable
        // from a press that never arrived, or one that arrived with unexpected codes.
        Self.diagnose("event: page=0x\(String(page, radix: 16, uppercase: true)) usage=0x\(String(usage, radix: 16, uppercase: true)) value=\(value)")
        let isVendorMirror = page == Self.usagePageVendorMirror
        guard page == Self.usagePageTelephony || isVendorMirror else { return }
        // The mirror page only ever contributes hook-switch presses; everything else
        // (hook state, mute) stays telephony-page-only to avoid double handling.
        if isVendorMirror, !(usage == Self.usageHookSwitch && value == 1) { return }
        let guarded = Date() < self.echoGuardUntil
        if guarded, usage == Self.usageHookSwitch, value == 1 {
            Self.diagnose("action: answer ignored (state echo after Talk start)")
            return
        }
        switch usage {
        case Self.usageHookSwitch where value == 1:
            // Cross-page dedupe: a single press can surface on both the telephony page
            // and the vendor mirror; acting twice would toggle Talk straight back off.
            guard Date().timeIntervalSince(self.lastHookSwitchAt) >= Self.hookSwitchDedupeInterval else {
                Self.diagnose("action: answer ignored (duplicate hook switch within dedupe window)")
                break
            }
            self.lastHookSwitchAt = Date()
            Self.diagnose("action: answer -> toggleTalk")
            self.inCall = true
            self.toggleTalk()
        case Self.usagePhoneMute where value == 1:
            Self.diagnose("action: mute -> toggleTalkPause")
            self.toggleTalkPause()
        case Self.usageHookState:
            // The device mirrors the off-hook state here, but it re-announces this
            // spontaneously, so a 1->0 edge alone is NOT proof of a hangup press.
            // Only a drop while genuinely in a call (answer pressed, 0x97 at 1) is.
            let previous = self.hookState
            self.hookState = value
            if value == 1 {
                self.inCall = true
            } else if previous == 1, self.inCall, guarded {
                Self.diagnose("action: hook state 1->0 ignored (state echo after Talk start)")
            } else if previous == 1, self.inCall {
                Self.diagnose("action: hook state 1->0 in call -> stopTalk")
                self.inCall = false
                self.stopTalk()
            } else {
                Self.diagnose("action: hook state 1->0 ignored (not in call)")
            }
        default:
            break
        }
    }

    /// Drives the on-call ring: green while Talk mode is active, dark otherwise.
    func setOnCall(_ on: Bool) {
        if on {
            self.echoGuardUntil = Date().addingTimeInterval(Self.echoGuardInterval)
        } else {
            // Talk ended (app-driven, answer-driven, or permission-denied). Clear any
            // stale call tracking so a delayed/spontaneous 0x97 1->0 from a PREVIOUS Talk
            // session cannot pass the "genuinely in call" gate and terminate a later one
            // (review 2026-12-31 must-fix #3).
            self.inCall = false
            self.hookState = 0
        }
        guard let manager = self.manager else { return }
        guard let device = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first else {
            Self.diagnose("ring: no Jabra device present (onCall=\(on))")
            return
        }
        if IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) != kIOReturnSuccess {
            Self.diagnose("ring: IOHIDDeviceOpen failed (onCall=\(on))")
            return
        }
        // Close the per-report device open so Talk transitions don't leak HID handles
        // (review 2026-12-31 should-fix #2).
        defer { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        let report: [UInt8] = [0x00, on ? Self.ringByteOffHook : 0x00]
        let result = report.withUnsafeBufferPointer { buffer -> IOReturn in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, Self.ringReportID, buffer.baseAddress!, buffer.count)
        }
        Self.diagnose("ring: onCall=\(on) report=\(report) -> \(result == kIOReturnSuccess ? "ok" : "code \(result)")")
        if result != kIOReturnSuccess {
            self.logger.error("jabra buttons: ring report failed \(result, privacy: .public)")
        }
    }

    private func toggleTalk() {
        let enabled = AppStateStore.shared.talkEnabled
        let next = enabled ? "off" : "on"
        self.logger.info("jabra buttons: call -> talk \(next, privacy: .public)")
        if !enabled {
            // Button-initiated Talk has no wake trigger. Set the sentinel so Talk
            // resolves the gateway routing defaultTarget (configured default agent)
            // rather than whatever session happens to be selected.
            AppStateStore.shared.pendingTalkTrigger = jabraButtonTalkRouteSentinel
        }
        Task { await AppStateStore.shared.setTalkEnabled(!enabled) }
    }

    private func stopTalk() {
        guard AppStateStore.shared.talkEnabled else { return }
        self.logger.info("jabra buttons: hangup -> talk off")
        Task { await AppStateStore.shared.setTalkEnabled(false) }
    }

    private func toggleTalkPause() {
        guard AppStateStore.shared.talkEnabled else { return }
        self.logger.info("jabra buttons: mute -> toggle talk pause")
        TalkModeController.shared.togglePaused()
    }
}
