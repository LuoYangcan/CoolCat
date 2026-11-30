import Foundation
import AppKit
import IOKit
import IOKit.hid
import ApplicationServices

enum InputEngineStatus: String {
    case fullHardware = "硬件级全状态监听中 (HID + EventTap)"
    case hidOnly = "硬件 HID 监听中 (游戏/打字全支持)"
    case eventTapOnly = "全局事件监听中 (EventTap)"
    case needsPermission = "需开启「输入监控」以全局监听键盘"
    case needsRestart = "已授权，键盘监听启动失败"

    var needsAttention: Bool {
        self == .needsPermission || self == .needsRestart
    }

    var permissionPillText: String {
        self == .needsRestart ? "监听启动失败，点击重启重试 ↻" : "点击开启全局/游戏键盘监听 🔑"
    }
}

/// Dual-layer full-state keyboard & mouse capture engine for macOS.
/// Layer 1: IOHIDManager (kernel HID — true NKRO, works in games, IME, modifiers, long holds).
/// Layer 2: CGEventTap (.listenOnly — catches trackpad taps, virtual/remapped keys, scroll).
/// Layer 3: Local NSEvent + mouseLocation (always active even before permissions).
final class InputEngine {
    static let shared = InputEngine()

    // Unified active state
    private var hidPressedKeys = Set<PhysicalKey>()
    private var tapPressedKeys = Set<PhysicalKey>()
    private(set) var activeKeys = Set<PhysicalKey>()
    private(set) var pressedOrder: [PhysicalKey] = []

    // Mouse state
    private(set) var leftMouseDown = false
    private(set) var rightMouseDown = false
    private(set) var otherMouseDown = false
    private(set) var lastMouseMoveTime: CFTimeInterval = 0
    private(set) var lastMouseClickTime: CFTimeInterval = 0
    private(set) var lastKeyActivityTime: CFTimeInterval = 0
    private(set) var lastMouseLocation: CGPoint = NSEvent.mouseLocation
    private(set) var mouseVelocity: CGVector = .zero

    // Stats
    private(set) var totalKeystrokesToday: Int = 0
    private var recentKeyTimes: [CFTimeInterval] = []
    private var statsDayString: String = ""

    // Engine handles
    private var hidManager: IOHIDManager?
    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var localMonitor: Any?
    private var permissionCheckTimer: Timer?

    private(set) var isHIDActive = false
    private(set) var isTapActive = false
    private var lastInputAllowed = false
    private var hidRetryCount = 0
    private var nextHIDRetryAt: CFTimeInterval = 0
    private static let hidRetryBackoffs: [CFTimeInterval] = [3, 10, 30]

    // Callbacks
    var onKeyDown: ((PhysicalKey) -> Void)?
    var onKeyUp: ((PhysicalKey) -> Void)?
    var onMouseClick: ((Int, Bool) -> Void)?   // button (0=L,1=R,2=Other), isDown
    var onStatusChanged: ((InputEngineStatus) -> Void)?

    private var lastModifierFlags: CGEventFlags = []
    /// 每个键是什么时候按下的（核对卡住的键用）
    private var keyDownTimes: [PhysicalKey: CFTimeInterval] = [:]
    private var lastStuckCheck: CFTimeInterval = 0
    /// 鼠标每个键（0 左、1 右、2 其他）是什么时候按下的（核对卡住的鼠标键用）
    private var mouseDownTimes: [Int: CFTimeInterval] = [:]
    private var lastMouseStuckCheck: CFTimeInterval = 0
    /// 按下多久之后才核对：短按不用查，也免得和系统状态的更新时差打架
    private static let stuckCheckGrace: CFTimeInterval = 0.4
    /// 多久核对一次
    private static let stuckCheckInterval: CFTimeInterval = 0.25
    /// 按键 → 系统键码（从键码 → 按键那张表反过来建）
    private static let cgKeyCodes: [PhysicalKey: CGKeyCode] = {
        var map: [PhysicalKey: CGKeyCode] = [:]
        for code in UInt16(0)...UInt16(127) {
            if let key = PhysicalKey.fromCGKeyCode(code), map[key] == nil { map[key] = CGKeyCode(code) }
        }
        return map
    }()

    var status: InputEngineStatus {
        guard hasKeyboardGlobalPermission else { return .needsPermission }
        if isHIDActive && isTapActive { return .fullHardware }
        if isHIDActive { return .hidOnly }
        if isTapActive { return .eventTapOnly }
        return .needsRestart
    }

    var hasInputMonitoringPermission: Bool {
        CGPreflightListenEventAccess() || (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
    }

    var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    var hasKeyboardGlobalPermission: Bool {
        hasInputMonitoringPermission || hasAccessibilityPermission
    }

    var currentKPM: Int {
        let now = CACurrentMediaTime()
        let cutoff = now - 10.0
        let count = recentKeyTimes.filter { $0 >= cutoff }.count
        return count * 6
    }

    private init() {
        loadStats()
    }

    func start() {
        hidRetryCount = 0
        nextHIDRetryAt = 0
        lastInputAllowed = hasInputMonitoringPermission
        startLocalFallbackMonitor()
        tryStartHID()
        tryStartEventTap()
        notifyStatus()

        // Periodically check if the user just granted Input Monitoring permission
        permissionCheckTimer?.invalidate()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let prevStatus = self.status
            let inputAllowed = self.hasInputMonitoringPermission
            let keyboardAllowed = inputAllowed || self.hasAccessibilityPermission
            if inputAllowed && !self.lastInputAllowed {
                self.hidRetryCount = 0
                self.nextHIDRetryAt = 0
            }
            self.lastInputAllowed = inputAllowed
            if !inputAllowed && self.isHIDActive {
                self.stopHID()
            }
            if !keyboardAllowed && self.isTapActive {
                self.stopEventTap()
            }
            if let tap = self.eventTap, !CFMachPortIsValid(tap) {
                self.stopEventTap()
            }
            if !self.isHIDActive && inputAllowed && self.shouldRetryHID(now: CACurrentMediaTime()) {
                self.tryStartHID()
            }
            if !self.isTapActive && keyboardAllowed {
                self.tryStartEventTap()
            } else if self.isTapActive, let tap = self.eventTap, !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
                if !CGEvent.tapIsEnabled(tap: tap) {
                    self.stopEventTap()
                }
            }
            if self.status != prevStatus {
                self.notifyStatus()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionCheckTimer = timer
    }

    func stop() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
        stopHID()
        stopEventTap()
        hidRetryCount = 0
        nextHIDRetryAt = 0
        lastInputAllowed = false
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
    }

    /// Request macOS Input Monitoring permission and open System Settings directly.
    func requestPermissionsAndOpenSettings() {
        CGRequestListenEventAccess()
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Called at 60fps from the render loop to sample global cursor motion (requires zero permissions).
    func pollMouse(dt: CGFloat) {
        let loc = NSEvent.mouseLocation
        let dx = loc.x - lastMouseLocation.x
        let dy = loc.y - lastMouseLocation.y
        let dist = hypot(dx, dy)
        if dist > 0.4 {
            lastMouseMoveTime = CACurrentMediaTime()
            if dt > 0.001 {
                mouseVelocity = CGVector(dx: dx / dt, dy: dy / dt)
            }
        } else {
            mouseVelocity = CGVector(dx: mouseVelocity.dx * 0.82, dy: mouseVelocity.dy * 0.82)
        }
        lastMouseLocation = loc

        // Keep KPM sliding window clean
        let now = CACurrentMediaTime()
        if recentKeyTimes.count > 120 {
            recentKeyTimes.removeAll { now - $0 > 12.0 }
        }
        releaseStuckKeys(now: now)
        releaseStuckMouseButtons(now: now)
    }

    // MARK: - Stuck Keys

    /// 键盘的「松开」偶尔会丢：锁屏 / 屏保时按键唤醒、焦点跳进密码框（安全输入）、事件监听被系统暂停的那一下，
    /// 系统都不把松开发给我们，这个键就一直算按着，小猫的爪子一直压在上面。
    /// 每 0.25 秒问一下系统：按着超过 0.4 秒的键现在是不是真的还按着，没按着就当它松开了
    private func releaseStuckKeys(now: CFTimeInterval) {
        guard !activeKeys.isEmpty, now - lastStuckCheck >= Self.stuckCheckInterval else { return }
        lastStuckCheck = now
        let flags = CGEventSource.flagsState(.combinedSessionState)
        for key in activeKeys {
            guard now - (keyDownTimes[key] ?? now) > Self.stuckCheckGrace, !isReallyDown(key, flags: flags) else {
                continue
            }
            forceRelease(key)
        }
    }

    /// 系统眼里这个键现在是不是按着：修饰键看修饰键状态（分不出左右，有一边按着就算），其余按键码查
    private func isReallyDown(_ key: PhysicalKey, flags: CGEventFlags) -> Bool {
        switch key {
        case .leftShift, .rightShift, .leftControl, .rightControl, .leftOption, .rightOption,
             .leftCommand, .rightCommand, .fn:
            return isModifierKeyDown(key: key, flags: flags)
        default:
            // 查不到键码的键没法核对：当它还按着，不误松
            guard let code = Self.cgKeyCodes[key] else { return true }
            return CGEventSource.keyState(.combinedSessionState, key: code)
        }
    }

    /// 两边的按下记录都清掉，照正常松开通知出去（小猫抬爪）
    private func forceRelease(_ key: PhysicalKey) {
        hidPressedKeys.remove(key)
        tapPressedKeys.remove(key)
        let wasActive = activeKeys.contains(key)
        recomputeUnifiedKeys()
        keyDownTimes[key] = nil
        guard wasActive, !activeKeys.contains(key) else { return }
        NSLog("CoolCat: 松开卡住的键 %@（系统里已经没按着了）", key.rawValue)
        pressedOrder.removeAll { $0 == key }
        onKeyUp?(key)
    }

    /// 调试用（`--stuck-key-demo`）：假装硬件只报了按下、松开丢了，看兜底能不能把它松开
    func debugPressWithoutRelease(_ key: PhysicalKey) {
        setKeyState(key, isDown: true, fromHID: true)
    }

    /// 调试用（`--stuck-mouse-demo`）：假装鼠标左键只报了按下、松开丢了
    func debugMouseDownWithoutRelease() {
        updateMouseButton(0, isDown: true)
    }

    // MARK: - Stuck Mouse Buttons

    /// 鼠标的「松开」也会丢：触控板轻点（只有事件监听收得到，没有硬件按键）的那一下监听正好被系统暂停、
    /// 主线程卡了一下……按下记着、松开没来，小猫的爪子就一直压在鼠标上，等你下次点击才抬起来。
    /// 和键盘一样，每 0.25 秒问一下系统：按着超过 0.4 秒的鼠标键现在是不是真的还按着
    private func releaseStuckMouseButtons(now: CFTimeInterval) {
        guard leftMouseDown || rightMouseDown || otherMouseDown,
              now - lastMouseStuckCheck >= Self.stuckCheckInterval else { return }
        lastMouseStuckCheck = now
        for (button, down) in [(0, leftMouseDown), (1, rightMouseDown), (2, otherMouseDown)] where down {
            guard now - (mouseDownTimes[button] ?? now) > Self.stuckCheckGrace, !isMouseReallyDown(button) else {
                continue
            }
            NSLog("CoolCat: 松开卡住的鼠标键 %d（系统里已经没按着了）", button)
            updateMouseButton(button, isDown: false)
        }
    }

    /// 系统眼里这个鼠标键现在是不是按着（不需要任何权限）。「其他键」是中键和侧键合在一起的，有一个按着就算
    private func isMouseReallyDown(_ button: Int) -> Bool {
        let state = { (button: CGMouseButton) in CGEventSource.buttonState(.combinedSessionState, button: button) }
        switch button {
        case 0: return state(.left)
        case 1: return state(.right)
        default: return state(.center) || NSEvent.pressedMouseButtons & ~0b111 != 0
        }
    }

    // MARK: - Layer 1: IOHIDManager (Raw Kernel HID — Best for Games + IME)

    private func shouldRetryHID(now: CFTimeInterval) -> Bool {
        hidRetryCount <= Self.hidRetryBackoffs.count && now >= nextHIDRetryAt
    }

    private func closeHIDManager(_ manager: IOHIDManager) {
        IOHIDManagerRegisterInputValueCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func tryStartHID() {
        guard !isHIDActive else { return }
        guard hasInputMonitoringPermission else { return }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

        let matches: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keypad
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Mouse
            ]
        ]

        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            guard let ctx else { return }
            let engine = Unmanaged<InputEngine>.fromOpaque(ctx).takeUnretainedValue()
            engine.handleHIDValue(value)
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // Treat exclusive-access returns (e.g. Karabiner seizing physical keyboards) as active so
        // non-seized devices keep reporting and we don't leak managers on a retry loop.
        if openResult == kIOReturnSuccess || openResult == kIOReturnExclusiveAccess {
            self.hidManager = manager
            self.isHIDActive = true
            self.hidRetryCount = 0
            self.nextHIDRetryAt = 0
        } else {
            closeHIDManager(manager)
            self.isHIDActive = false
            let delay = Self.hidRetryBackoffs[min(hidRetryCount, Self.hidRetryBackoffs.count - 1)]
            hidRetryCount += 1
            nextHIDRetryAt = CACurrentMediaTime() + delay
        }
    }

    private func stopHID() {
        if let manager = hidManager {
            closeHIDManager(manager)
            hidManager = nil
        }
        isHIDActive = false
        hidRetryCount = 0
        nextHIDRetryAt = 0
        hidPressedKeys.removeAll()
        recomputeUnifiedKeys()
    }

    private func handleHIDValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intVal = IOHIDValueGetIntegerValue(value)

        // Standard Keyboard / Keypad page (0x07)
        if usagePage == UInt32(kHIDPage_KeyboardOrKeypad) {
            // Filter out HID error/rollover pseudo-usages (0x00..0x03)
            guard usage >= 0x04 else { return }
            if let key = PhysicalKey.fromHIDUsage(usage) {
                setKeyState(key, isDown: intVal != 0, fromHID: true)
            }
            return
        }

        // Apple Built-in / Magic Keyboard Fn key (Apple Vendor Top Case page 0xFF, usage 0x03)
        if usagePage == 0xFF && usage == 0x03 {
            setKeyState(.fn, isDown: intVal != 0, fromHID: true)
            return
        }

        // Mouse buttons (Page 0x09)
        if usagePage == UInt32(kHIDPage_Button) {
            let isDown = intVal != 0
            if usage == 1 {
                updateMouseButton(0, isDown: isDown)
            } else if usage == 2 {
                updateMouseButton(1, isDown: isDown)
            } else if usage >= 3 && usage <= 8 {
                updateMouseButton(2, isDown: isDown)
            }
        }
    }

    // MARK: - Layer 2: CGEventTap (Listen-Only Companion for Trackpad, Virtual Keys & Scroll)

    private func tryStartEventTap() {
        guard !isTapActive else { return }
        // Only activate keyboard EventTap when macOS actually granted Input Monitoring or Accessibility;
        // otherwise listenOnly tap silently drops keyboard events while returning non-nil!
        guard hasKeyboardGlobalPermission else { return }

        var mask: CGEventMask = 0
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .scrollWheel
        ]
        for t in types {
            mask |= (1 << t.rawValue)
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, ctx in
                guard let ctx else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<InputEngine>.fromOpaque(ctx).takeUnretainedValue()
                engine.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            isTapActive = false
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.eventTapRunLoopSource = source
        self.isTapActive = true
    }

    private func stopEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        eventTapRunLoopSource = nil
        isTapActive = false
        tapPressedKeys.removeAll()
        recomputeUnifiedKeys()
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 暂停的这段时间里的按键、鼠标事件都收不到：留个记录，卡键时好查
            NSLog("CoolCat: 事件监听被系统暂停（%@），重新打开", type == .tapDisabledByTimeout ? "超时" : "用户输入")
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        switch type {
        case .keyDown:
            // Ignore OS auto-repeat events so holding W in a game doesn't spam floating keycaps!
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if let key = PhysicalKey.fromCGKeyCode(keyCode) {
                if !isRepeat {
                    setKeyState(key, isDown: true, fromHID: false)
                }
            }
        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if let key = PhysicalKey.fromCGKeyCode(keyCode) {
                setKeyState(key, isDown: false, fromHID: false)
            }
        case .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            if let key = PhysicalKey.fromCGKeyCode(keyCode) {
                let isDown = isModifierKeyDown(key: key, flags: flags)
                setKeyState(key, isDown: isDown, fromHID: false)
            }
            lastModifierFlags = flags
        case .leftMouseDown:
            updateMouseButton(0, isDown: true)
        case .leftMouseUp:
            updateMouseButton(0, isDown: false)
        case .rightMouseDown:
            updateMouseButton(1, isDown: true)
        case .rightMouseUp:
            updateMouseButton(1, isDown: false)
        case .otherMouseDown:
            updateMouseButton(2, isDown: true)
        case .otherMouseUp:
            updateMouseButton(2, isDown: false)
        case .scrollWheel:
            lastMouseMoveTime = CACurrentMediaTime()
        default:
            break
        }
    }

    private func isModifierKeyDown(key: PhysicalKey, flags: CGEventFlags) -> Bool {
        switch key {
        case .leftShift, .rightShift: return flags.contains(.maskShift)
        case .leftControl, .rightControl: return flags.contains(.maskControl)
        case .leftOption, .rightOption: return flags.contains(.maskAlternate)
        case .leftCommand, .rightCommand: return flags.contains(.maskCommand)
        case .capsLock: return flags.contains(.maskAlphaShift)
        case .fn: return flags.contains(.maskSecondaryFn)
        default: return false
        }
    }

    // MARK: - Layer 3: Local Window Monitor (Immediate testing before permissions)

    private func startLocalFallbackMonitor() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if !self.isHIDActive && !self.isTapActive {
                if event.type == .keyDown && !event.isARepeat {
                    if let key = PhysicalKey.fromCGKeyCode(event.keyCode) {
                        self.setKeyState(key, isDown: true, fromHID: false)
                    }
                } else if event.type == .keyUp {
                    if let key = PhysicalKey.fromCGKeyCode(event.keyCode) {
                        self.setKeyState(key, isDown: false, fromHID: false)
                    }
                } else if event.type == .flagsChanged {
                    if let key = PhysicalKey.fromCGKeyCode(event.keyCode) {
                        let cgFlags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
                        self.setKeyState(key, isDown: self.isModifierKeyDown(key: key, flags: cgFlags), fromHID: false)
                    }
                }
            }
            return event
        }
    }

    // MARK: - Unified Deduplicated State

    private func setKeyState(_ key: PhysicalKey, isDown: Bool, fromHID: Bool) {
        let wasActive = activeKeys.contains(key)

        if fromHID {
            if isDown {
                hidPressedKeys.insert(key)
            } else {
                hidPressedKeys.remove(key)
                // If HID explicitly says the physical key was released, clear any lingering tap state too
                tapPressedKeys.remove(key)
            }
        } else {
            if isDown {
                tapPressedKeys.insert(key)
            } else {
                tapPressedKeys.remove(key)
                if !isHIDActive {
                    hidPressedKeys.remove(key)
                }
            }
        }

        recomputeUnifiedKeys()
        let isNowActive = activeKeys.contains(key)

        if !wasActive && isNowActive {
            let now = CACurrentMediaTime()
            keyDownTimes[key] = now
            lastKeyActivityTime = now
            recentKeyTimes.append(now)
            incrementTodayStats()
            pressedOrder.removeAll { $0 == key }
            pressedOrder.append(key)
            onKeyDown?(key)
        } else if wasActive && !isNowActive {
            keyDownTimes[key] = nil
            pressedOrder.removeAll { $0 == key }
            onKeyUp?(key)
        }
    }

    private func recomputeUnifiedKeys() {
        activeKeys = hidPressedKeys.union(tapPressedKeys)
    }

    private func updateMouseButton(_ button: Int, isDown: Bool) {
        let prev: Bool
        switch button {
        case 0:
            prev = leftMouseDown
            leftMouseDown = isDown
        case 1:
            prev = rightMouseDown
            rightMouseDown = isDown
        default:
            prev = otherMouseDown
            otherMouseDown = isDown
        }
        if prev != isDown {
            let now = CACurrentMediaTime()
            mouseDownTimes[button] = isDown ? now : nil
            lastMouseMoveTime = now
            if isDown { lastMouseClickTime = now }
            onMouseClick?(button, isDown)
        }
    }

    private func notifyStatus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onStatusChanged?(self.status)
        }
    }

    // MARK: - Daily Stats Persistence

    private func todayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    private func loadStats() {
        let today = todayString()
        statsDayString = today
        let savedDay = UserDefaults.standard.string(forKey: "CoolCat.StatsDay") ?? ""
        if savedDay == today {
            totalKeystrokesToday = UserDefaults.standard.integer(forKey: "CoolCat.TodayKeys")
        } else {
            totalKeystrokesToday = 0
            UserDefaults.standard.set(today, forKey: "CoolCat.StatsDay")
            UserDefaults.standard.set(0, forKey: "CoolCat.TodayKeys")
        }
    }

    private func incrementTodayStats() {
        let today = todayString()
        if today != statsDayString {
            statsDayString = today
            totalKeystrokesToday = 0
            UserDefaults.standard.set(today, forKey: "CoolCat.StatsDay")
        }
        totalKeystrokesToday += 1
        if totalKeystrokesToday % 10 == 0 {
            UserDefaults.standard.set(totalKeystrokesToday, forKey: "CoolCat.TodayKeys")
        }
    }

    func flushStats() {
        UserDefaults.standard.set(statsDayString, forKey: "CoolCat.StatsDay")
        UserDefaults.standard.set(totalKeystrokesToday, forKey: "CoolCat.TodayKeys")
    }
}
