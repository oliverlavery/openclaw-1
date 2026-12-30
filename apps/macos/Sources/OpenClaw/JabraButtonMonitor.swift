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

    var isEnabled: Bool {
        AppDefaults.standard.object(forKey: jabraCallButtonsEnabledKey) as? Bool ?? true
    }

    func start() {
        guard self.manager == nil, !ProcessInfo.processInfo.isRunningTests else { return }
        guard self.isEnabled else { return }
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            self.logger.info("jabra buttons: input monitoring not granted; not listening")
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            return
        }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: Self.usagePageConsumer,
            kIOHIDDeviceUsageKey as String: Self.usageConsumerControl,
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
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            return
        }
        self.manager = manager
        self.logger.info("jabra buttons: listening")
    }

    func stop() {
        guard let manager = self.manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
    }

    private func handle(page: UInt32, usage: UInt32, value: Int) {
        guard page == Self.usagePageConsumer, value == 1 else { return }
        switch usage {
        case Self.usageCall:
            self.toggleTalk()
        case Self.usageHangup:
            self.stopTalk()
        case Self.usageMute:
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
