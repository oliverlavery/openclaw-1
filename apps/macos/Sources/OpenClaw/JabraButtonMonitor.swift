import Foundation
import IOKit.hid
import OSLog

/// Maps headset call-control HID usages to Talk controls.
///
/// Jabra (GN Audio) headsets send their call buttons as HID consumer-page usages:
/// 0x0298 call/answer, 0x029C hook switch (hang up) and 0x00E2 mute. Listening for
/// them directly means the buttons control Talk without Karabiner or Jabra Direct.
@MainActor
final class JabraButtonMonitor {
    static let shared = JabraButtonMonitor()

    private let logger = Logger(subsystem: "ai.openclaw", category: "jabra.buttons")
    private var manager: IOHIDManager?

    private static let usagePageConsumer: UInt32 = 0x0C
    private static let usageConsumerControl: UInt32 = 0x01
    private static let usageCall: UInt32 = 0x0298
    private static let usageHangup: UInt32 = 0x029C
    private static let usageMute: UInt32 = 0x00E2
    /// GN Audio / Jabra USB vendor id. Matching by vendor (not usage page) captures
    /// every HID collection the speakerphone exposes — call control lives outside the
    /// consumer page — and keeps keyboards/webcams out of the event trace.
    private static let jabraVendorID: Int = 2830   // 0x0B16

    var isEnabled: Bool {
        AppDefaults.standard.object(forKey: jabraCallButtonsEnabledKey) as? Bool ?? true
    }

    func start() {
        guard self.manager == nil, !ProcessInfo.processInfo.isRunningTests else { return }
        guard self.isEnabled else {
            Self.diagnose("start skipped: jabraCallButtonsEnabled is false")
            return
        }
        let initialAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        Self.diagnose("start: IOHIDCheckAccess(listen)=\(Self.accessName(initialAccess))")
        if initialAccess != kIOHIDAccessTypeGranted {
            self.logger.info("jabra buttons: input monitoring not granted; not listening")
            let requested = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            Self.diagnose("start: IOHIDRequestAccess returned \(requested); recheck=\(Self.accessName(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)))")
            return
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
        guard page == Self.usagePageConsumer, value == 1 else { return }
        switch usage {
        case Self.usageCall:
            Self.diagnose("action: call -> toggleTalk")
            self.toggleTalk()
        case Self.usageHangup:
            Self.diagnose("action: hangup -> stopTalk")
            self.stopTalk()
        case Self.usageMute:
            Self.diagnose("action: mute -> toggleTalkPause")
            self.toggleTalkPause()
        default:
            break
        }
    }

    private func toggleTalk() {
        let enabled = AppStateStore.shared.talkEnabled
        let next = enabled ? "off" : "on"
        self.logger.info("jabra buttons: call -> talk \(next, privacy: .public)")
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
