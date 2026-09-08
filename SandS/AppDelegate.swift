import Cocoa
import IOKit

enum SecureInputState {
    case normal
    case leaked
}

// While Secure Event Input is held, keyboard events stop reaching event taps.
// A holder that died without releasing (leak) keeps it stuck until the screen
// is locked and unlocked, so the app icon flags that state.
enum SecureInputMonitor {
    static func currentState() -> SecureInputState {
        for pid in secureInputHolderPIDs() where !isProcessAlive(pid) {
            return .leaked
        }
        return .normal
    }

    private static func secureInputHolderPIDs() -> [Int] {
        let root = IORegistryGetRootEntry(kIOMasterPortDefault)
        guard root != 0 else { return [] }
        defer { IOObjectRelease(root) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        guard let sessions = IORegistryEntrySearchCFProperty(
            root, kIOServicePlane, "IOConsoleUsers" as CFString, kCFAllocatorDefault, options
        ) as? [[String: Any]] else { return [] }
        return sessions.compactMap { $0["kCGSSessionSecureInputPID"] as? Int }.filter { $0 > 0 }
    }

    private static func isProcessAlive(_ pid: Int) -> Bool {
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
    }
}

func interceptCGEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let r = refcon {
        let hook = Unmanaged<Interceptor>.fromOpaque(r).takeUnretainedValue()
        return hook.intercept(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}

@main
class AppDelegate: NSObject, NSApplicationDelegate {

    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var interceptor: Interceptor!
    private var secureInputTimer: Timer?
    private var lastSecureInputState: SecureInputState?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // MENU
        let menu = NSMenu()
        if let button = statusItem.button {
            button.image = createStatusBarIcon(color: .black, template: true)
        }
        statusItem.menu = menu
        menu.addItem(withTitle: "Quit", action: #selector(AppDelegate.quit(_:)), keyEquivalent: "")

        // STATUS ICON reflects leaked Secure Input
        secureInputTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateStatusBarIcon()
        }
        updateStatusBarIcon()

        // INTERCEPTER for SandS
        self.interceptor = Interceptor()
        let axTrustedCheckOptionPrompt = kAXTrustedCheckOptionPrompt.takeRetainedValue() as String
        if AXIsProcessTrustedWithOptions([axTrustedCheckOptionPrompt: true] as CFDictionary) {
            activate()
            return
        }
        Timer.scheduledTimer(
            timeInterval: 1.0,
            target: self,
            selector: #selector(AppDelegate.checkAXIsProcessTrusted(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { return false }

    @objc func checkAXIsProcessTrusted(_ timer: Timer) {
        if AXIsProcessTrusted() {
            timer.invalidate()
            activate()
        }
    }

    func activate() {
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(
                (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            ),
            callback: interceptCGEvent,
            userInfo: UnsafeMutableRawPointer(Unmanaged.passRetained(interceptor).toOpaque())
            ) else {
                print("failed to create event tap")
                exit(1)
        }

        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    @objc func quit(_ sender: Any) {
        NSApplication.shared.terminate(self)
    }

    private func updateStatusBarIcon() {
        let state = SecureInputMonitor.currentState()
        if state == lastSecureInputState { return }
        lastSecureInputState = state
        switch state {
        case .normal:
            statusItem.button?.image = createStatusBarIcon(color: .black, template: true)
            statusItem.button?.toolTip = "SandS"
        case .leaked:
            statusItem.button?.image = createStatusBarIcon(color: .systemRed, template: false)
            statusItem.button?.toolTip = "SandS stopped: Secure Input leaked. Lock the screen once to recover."
        }
    }

    private func createStatusBarIcon(color: NSColor, template: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let font = NSFont.boldSystemFont(ofSize: 14)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color
            ]
            let str = "S"
            let strSize = str.size(withAttributes: attributes)
            let point = NSPoint(
                x: (size.width - strSize.width) / 2,
                y: (size.height - strSize.height) / 2
            )
            str.draw(at: point, withAttributes: attributes)
            return true
        }
        image.isTemplate = template
        return image
    }
}
