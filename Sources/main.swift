import AppKit
import IOKit.ps
import ServiceManagement

// MARK: - Power control

/// Wraps `pmset disablesleep`, which stops macOS from sleeping, including when the lid is closed.
enum SleepControl {
    static let sudoersPath = "/etc/sudoers.d/lidawake"

    /// True when `pmset -g` reports `SleepDisabled 1`.
    static func isSleepDisabled() -> Bool {
        guard let output = run("/usr/bin/pmset", ["-g"]).output else { return false }
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count >= 2, parts[0] == "SleepDisabled" {
                return parts[1] == "1"
            }
        }
        return false
    }

    /// Sets `disablesleep`. Installs a narrow sudoers rule (one admin prompt) the first time.
    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> Bool {
        let value = disabled ? "1" : "0"
        if trySudo(value) { return true }
        guard installSudoersRule() else { return false }
        return trySudo(value)
    }

    private static func trySudo(_ value: String) -> Bool {
        run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]).status == 0
    }

    /// Allows only `pmset -a disablesleep 0|1` without a password, for the current user only.
    static func installSudoersRule() -> Bool {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
        let rule = """
        # Installed by LidAwake. Delete this file to revoke.
        \(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1

        """
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lidawake-sudoers-\(UUID().uuidString)")
        do {
            try rule.write(to: tmp, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        let shell = "/usr/sbin/visudo -cf '\(tmp.path)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp.path)' '\(sudoersPath)'"
        let source = """
        do shell script "\(shell)" with administrator privileges with prompt "LidAwake needs permission to change the sleep setting. You will only be asked once."
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    /// Removes the sudoers rule (admin prompt).
    static func removeSudoersRule() -> Bool {
        let source = """
        do shell script "/bin/rm -f '\(sudoersPath)'" with administrator privileges with prompt "LidAwake needs permission to remove its sleep permission rule."
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return (-1, nil)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8))
    }
}

// MARK: - Battery

enum Battery {
    /// Returns (percent, isOnBattery), or nil on Macs without a battery.
    static func status() -> (percent: Int, onBattery: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let onBattery = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            return (current * 100 / max, onBattery)
        }
        return nil
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Keys {
        static let wantsAwake = "wantsAwake"
        static let batteryThreshold = "batteryThreshold"
        static let didSetupLoginItem = "didSetupLoginItem"
    }

    /// Selectable minimum battery levels. 10% is the lowest allowed.
    private let thresholdOptions = [10, 15, 20, 25, 30, 40, 50]
    private let minimumThreshold = 10
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var timer: Timer?
    private var isAwake = false

    /// Below this battery level (while unplugged) LidAwake turns itself off.
    private var batteryThreshold: Int {
        get {
            let stored = defaults.integer(forKey: Keys.batteryThreshold)
            return stored == 0 ? minimumThreshold : max(stored, minimumThreshold)
        }
        set { defaults.set(max(newValue, minimumThreshold), forKey: Keys.batteryThreshold) }
    }

    /// True when running on battery below the configured minimum level.
    private var isBatteryTooLow: Bool {
        guard let battery = Battery.status() else { return false }
        return battery.onBattery && battery.percent < batteryThreshold
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        menu.delegate = self

        setupLoginItemOnFirstRun()

        isAwake = SleepControl.isSleepDisabled()
        // Restore the last state the user chose.
        if defaults.bool(forKey: Keys.wantsAwake), !isAwake, !isBatteryTooLow {
            setAwake(true)
        }
        updateIcon()

        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.periodicCheck()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave the Mac unable to sleep once the app is gone.
        if isAwake { SleepControl.setSleepDisabled(false) }
    }

    // MARK: Clicks

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if wantsMenu {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggleAwake()
        }
    }

    @objc private func toggleAwake() {
        if !isAwake, isBatteryTooLow {
            showAlert(
                "Battery too low",
                "Your battery is below the \(batteryThreshold)% minimum. Plug in your Mac or lower the minimum battery level from the menu."
            )
            return
        }
        setAwake(!isAwake)
    }

    private func setAwake(_ awake: Bool) {
        if SleepControl.setSleepDisabled(awake) {
            defaults.set(awake, forKey: Keys.wantsAwake)
        }
        isAwake = SleepControl.isSleepDisabled()
        updateIcon()
    }

    private func periodicCheck() {
        isAwake = SleepControl.isSleepDisabled()
        if isAwake, isBatteryTooLow {
            setAwake(false)
            return
        }
        updateIcon()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let name = isAwake ? "sun.max.fill" : "moon.zzz"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: isAwake ? "Awake" : "Normal sleep")
        image?.isTemplate = true
        button.image = image
        button.toolTip = isAwake
            ? "LidAwake: your Mac stays awake, even with the lid closed"
            : "LidAwake: normal sleep (click to keep awake)"
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        isAwake = SleepControl.isSleepDisabled()
        updateIcon()
        menu.removeAllItems()

        let status = NSMenuItem(title: isAwake ? "Status: Staying awake" : "Status: Normal sleep", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Keep Awake with Lid Closed", action: #selector(toggleAwake), keyEquivalent: "")
        toggle.target = self
        toggle.state = isAwake ? .on : .off
        menu.addItem(toggle)

        let thresholdMenu = NSMenu()
        for value in thresholdOptions {
            let item = NSMenuItem(title: "\(value)%", action: #selector(selectThreshold(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = value == batteryThreshold ? .on : .off
            thresholdMenu.addItem(item)
        }
        let thresholdItem = NSMenuItem(title: "Minimum Battery: \(batteryThreshold)%", action: nil, keyEquivalent: "")
        thresholdItem.submenu = thresholdMenu
        menu.addItem(thresholdItem)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())

        let remove = NSMenuItem(title: "Remove Admin Permission…", action: #selector(removePermission), keyEquivalent: "")
        remove.target = self
        remove.isHidden = !FileManager.default.fileExists(atPath: SleepControl.sudoersPath)
        menu.addItem(remove)

        let about = NSMenuItem(title: "About LidAwake", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let quit = NSMenuItem(title: "Quit LidAwake", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func selectThreshold(_ sender: NSMenuItem) {
        batteryThreshold = sender.tag
        periodicCheck()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            showAlert("Could not change Launch at Login", error.localizedDescription)
        }
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func setupLoginItemOnFirstRun() {
        guard !defaults.bool(forKey: Keys.didSetupLoginItem) else { return }
        defaults.set(true, forKey: Keys.didSetupLoginItem)
        try? SMAppService.mainApp.register()
    }

    @objc private func removePermission() {
        if isAwake { setAwake(false) }
        if !SleepControl.removeSudoersRule() {
            showAlert("Could not remove permission", "The admin rule at \(SleepControl.sudoersPath) was not removed.")
        }
    }

    @objc private func showAbout() {
        showAlert(
            "LidAwake",
            """
            Click the menu bar icon to toggle. Right-click for options.

            When on, your Mac will not sleep, even with the lid closed and no external display (uses "pmset disablesleep"). Normal sleep is restored when you turn it off or quit the app.

            While unplugged, it turns itself off when the battery drops below the minimum level you choose in the menu (10% or higher).

            Tip: do not put the Mac in a bag while it is on, it can get hot.
            """
        )
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
