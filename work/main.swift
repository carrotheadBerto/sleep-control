import AppKit
import CryptoKit
import Darwin
import Foundation

private enum AppLanguage: String, CaseIterable {
    case system
    case ko
    case en
}

private enum LanguagePreferences {
    static let key = "preferredLanguage"

    static func selection(in defaults: UserDefaults = .standard) -> AppLanguage {
        AppLanguage(rawValue: defaults.string(forKey: key) ?? "system") ?? .system
    }

    static func set(_ language: AppLanguage, in defaults: UserDefaults = .standard) {
        if language == .system {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(language.rawValue, forKey: key)
        }
    }

    static func text(_ key: String, language: AppLanguage = selection()) -> String {
        if language != .system,
           let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle.localizedString(forKey: key, value: key, table: nil)
        }
        return Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }
}

private func L(_ key: String) -> String {
    LanguagePreferences.text(key)
}

enum SleepStatus: Equatable {
    case enabled
    case enabledWithoutSnapshot
    case disabled
    case restorePending
    case backupUnavailable
    case unknown

    static func parse(_ output: String) -> SleepStatus {
        let pattern = #"^\s*SleepDisabled\s+([01])(?:\s|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return .unknown
        }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        let matches = regex.matches(in: output, range: range)
        guard matches.count == 1,
              let valueRange = Range(matches[0].range(at: 1), in: output) else {
            return .unknown
        }
        return output[valueRange] == "1" ? .enabled : .disabled
    }
}

enum PowerSettings {
    static func read() -> SleepStatus {
        autoreleasepool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["-g"]
            let pipe = Pipe()
            defer {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                try pipe.fileHandleForWriting.close()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      let output = String(data: data, encoding: .utf8) else {
                    return .unknown
                }
                return SleepStatus.parse(output)
            } catch {
                return .unknown
            }
        }
    }

}

private enum HelperClient {
    static let socketPath = "/var/run/local.sleepcontrol.sock"

    static func installedMatches() -> Bool {
        let helper = "/Library/PrivilegedHelperTools/local.sleepcontrol.helper"
        let plist = "/Library/LaunchDaemons/local.sleepcontrol.helper.plist"
        for (path, mode) in [(helper, mode_t(0o755)), (plist, mode_t(0o644))] {
            var info = stat()
            guard lstat(path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == 0,
                  (info.st_mode & 0o777) == mode else { return false }
        }
        guard let helperData = try? Data(contentsOf: URL(fileURLWithPath: helper)),
              let plistData = try? Data(contentsOf: URL(fileURLWithPath: plist)) else { return false }
        let hash = SHA256.hash(data: helperData).map { String(format: "%02x", $0) }.joined()
        guard hash == helperExpectedSHA256,
              let value = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let dictionary = value as? [String: Any],
              Set(dictionary.keys) == Set(["Label", "ProgramArguments", "RunAtLoad", "KeepAlive"]),
              dictionary["Label"] as? String == "local.sleepcontrol.helper",
              dictionary["ProgramArguments"] as? [String] == [helper, "--serve", String(getuid())],
              dictionary["RunAtLoad"] as? Bool == true,
              dictionary["KeepAlive"] as? Bool == true else { return false }
        return true
    }

    static func exchange(_ command: String) -> String? {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(descriptor, &peerUID, &peerGID) == 0, peerUID == 0 else { return nil }
        let bytes = Array("\(command)\n".utf8)
        guard bytes.withUnsafeBytes({ write(descriptor, $0.baseAddress, bytes.count) }) == bytes.count else { return nil }
        _ = shutdown(descriptor, SHUT_WR)
        var response = [UInt8](repeating: 0, count: 32)
        var count = 0
        while count < response.count {
            let capacity = response.count
            let received = response.withUnsafeMutableBytes {
                read(descriptor, $0.baseAddress!.advanced(by: count), capacity - count)
            }
            if received == 0 { break }
            if received < 0 { return nil }
            count += received
        }
        guard count > 0, count < response.count else { return nil }
        return String(bytes: response.prefix(count), encoding: .utf8)
    }
}

private enum HelperInstaller {
    static func install() -> (number: Int, message: String)? {
        guard let sourcePath = Bundle.main.path(forResource: "SleepControlHelper", ofType: nil),
              getuid() > 0 else { return (0, L("error.helperMissing")) }
        let command = installationCommand(sourcePath: sourcePath, uid: getuid())
        guard let script = NSAppleScript(source: appleScriptSource(command)) else {
            return (0, L("error.authorizationUnavailable"))
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        if let error {
            return ((error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0,
                    (error[NSAppleScript.errorMessage] as? String) ?? L("error.installFailed"))
        }
        return nil
    }

    static func installationCommand(sourcePath: String, uid: uid_t) -> String {
        let source = shellQuote(sourcePath)
        // The privileged shell can only place a helper whose copied bytes match
        // the SHA-256 compiled into this app at build time.
        return """
        set -eu
        src=\(source)
        expected='\(helperExpectedSHA256)'
        uid='\(uid)'
        helper_dir=/Library/PrivilegedHelperTools
        daemon_dir=/Library/LaunchDaemons
        helper="$helper_dir/local.sleepcontrol.helper"
        plist="$daemon_dir/local.sleepcontrol.helper.plist"
        [ "$(id -u)" = 0 ]
        [ "${#expected}" -eq 64 ]
        case "$expected" in *[!0-9a-f]*) exit 1;; esac
        case "$uid" in ''|*[!0-9]*) exit 1;; esac
        for dir in "$helper_dir" "$daemon_dir"; do
          if [ ! -e "$dir" ]; then /usr/bin/install -d -o root -g wheel -m 755 "$dir"; fi
          [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(/usr/bin/stat -f %u "$dir")" = 0 ]
          [ "$(/usr/bin/stat -f %Lp "$dir")" = 755 ]
        done
        for target in "$helper" "$plist"; do
          [ ! -L "$target" ] && [ ! -d "$target" ]
          if [ -e "$target" ]; then [ "$(/usr/bin/stat -f %u "$target")" = 0 ]; fi
        done
        staged_helper=$(/usr/bin/mktemp "$helper_dir/.local.sleepcontrol.helper.XXXXXX")
        staged_plist=$(/usr/bin/mktemp "$daemon_dir/.local.sleepcontrol.helper.XXXXXX")
        trap '/bin/rm -f "$staged_helper" "$staged_plist"' EXIT
        /bin/cp "$src" "$staged_helper"
        actual=$(/usr/bin/shasum -a 256 "$staged_helper" | /usr/bin/awk '{print $1}')
        [ "$actual" = "$expected" ]
        /usr/sbin/chown root:wheel "$staged_helper"
        /bin/chmod 755 "$staged_helper"
        /bin/cat > "$staged_plist" <<EOF
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>local.sleepcontrol.helper</string>
        <key>ProgramArguments</key><array>
        <string>/Library/PrivilegedHelperTools/local.sleepcontrol.helper</string>
        <string>--serve</string><string>$uid</string>
        </array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        </dict></plist>
        EOF
        /usr/bin/plutil -lint "$staged_plist" >/dev/null
        /usr/sbin/chown root:wheel "$staged_plist"
        /bin/chmod 644 "$staged_plist"
        /bin/mv -f "$staged_helper" "$helper"
        /bin/mv -f "$staged_plist" "$plist"
        /bin/launchctl bootout system/local.sleepcontrol.helper >/dev/null 2>&1 || true
        attempts=0
        while /bin/launchctl print system/local.sleepcontrol.helper >/dev/null 2>&1; do
          attempts=$((attempts + 1))
          if [ "$attempts" -ge 50 ]; then
            /bin/echo 'Timed out waiting for previous helper to stop.' >&2
            exit 1
          fi
          /bin/sleep 0.1
        done
        /bin/launchctl bootstrap system "$plist"
        """
    }

    static func appleScriptSource(_ command: String) -> String {
        "do shell script \"\(appleScriptEscape("/bin/sh -c \(shellQuote(command))"))\" with administrator privileges"
    }

    private static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

final class SleepControlApp: NSObject, NSApplicationDelegate {
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private let settingsHeading = NSTextField(labelWithString: L("settings.heading"))
    private let settingsLanguageLabel = NSTextField(labelWithString: L("settings.language"))
    private let settingsExplanation = NSTextField(labelWithString: L("settings.explanation"))
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let setupButton = NSButton(title: "", target: nil, action: nil)
    private var status: SleepStatus = .unknown
    private var isChanging = false
    private var helperReady = false
    private var refreshTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenus()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        helperReady = HelperClient.installedMatches() && HelperClient.exchange("HELLO2") == "V2\n"
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func makeMenus() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem(title: "Sleep Control", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Sleep Control")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        addMenuItem(to: appMenu, title: L("menu.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        appMenu.addItem(.separator())
        addMenuItem(to: appMenu, title: L("menu.settings"), action: #selector(showSettings(_:)), key: ",", target: self)
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: L("menu.services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: L("menu.services"))
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        addMenuItem(to: appMenu, title: L("menu.hide"), action: #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        addMenuItem(to: appMenu, title: L("menu.hideOthers"), action: #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option], target: NSApp)
        addMenuItem(to: appMenu, title: L("menu.showAll"), action: #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        appMenu.addItem(.separator())
        addMenuItem(to: appMenu, title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)

        let fileItem = NSMenuItem(title: L("menu.file"), action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: L("menu.file"))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)
        addMenuItem(to: fileMenu, title: L("menu.closeWindow"), action: #selector(NSWindow.performClose(_:)), key: "w")

        let editItem = NSMenuItem(title: L("menu.edit"), action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: L("menu.edit"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        addMenuItem(to: editMenu, title: L("menu.undo"), action: Selector(("undo:")), key: "z")
        addMenuItem(to: editMenu, title: L("menu.redo"), action: Selector(("redo:")), key: "z", modifiers: [.command, .shift])
        editMenu.addItem(.separator())
        addMenuItem(to: editMenu, title: L("menu.cut"), action: #selector(NSText.cut(_:)), key: "x")
        addMenuItem(to: editMenu, title: L("menu.copy"), action: #selector(NSText.copy(_:)), key: "c")
        addMenuItem(to: editMenu, title: L("menu.paste"), action: #selector(NSText.paste(_:)), key: "v")
        addMenuItem(to: editMenu, title: L("menu.selectAll"), action: #selector(NSText.selectAll(_:)), key: "a")

        let windowItem = NSMenuItem(title: L("menu.window"), action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: L("menu.window"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        addMenuItem(to: windowMenu, title: L("menu.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), key: "m")
        addMenuItem(to: windowMenu, title: L("menu.zoom"), action: #selector(NSWindow.performZoom(_:)))
        windowMenu.addItem(.separator())
        addMenuItem(to: windowMenu, title: L("menu.bringAllToFront"), action: #selector(NSApplication.arrangeInFront(_:)), target: NSApp)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func addMenuItem(to menu: NSMenu, title: String, action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        menu.addItem(item)
    }

    @objc private func showSettings(_ sender: Any?) {
        if settingsWindow == nil { makeSettingsWindow() }
        refreshSettingsUI()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeSettingsWindow() {
        let settings = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 370, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settings.isReleasedWhenClosed = false
        settings.center()
        settingsWindow = settings
        guard let content = settings.contentView else { return }

        settingsHeading.font = .systemFont(ofSize: 19, weight: .semibold)
        settingsHeading.translatesAutoresizingMaskIntoConstraints = false
        settingsLanguageLabel.font = .systemFont(ofSize: 13)
        settingsLanguageLabel.translatesAutoresizingMaskIntoConstraints = false
        settingsExplanation.font = .systemFont(ofSize: 11)
        settingsExplanation.textColor = .secondaryLabelColor
        settingsExplanation.translatesAutoresizingMaskIntoConstraints = false
        languagePopup.target = self
        languagePopup.action = #selector(changeLanguage(_:))
        languagePopup.translatesAutoresizingMaskIntoConstraints = false
        setupButton.bezelStyle = .rounded
        setupButton.target = self
        setupButton.action = #selector(finishSetup(_:))
        setupButton.translatesAutoresizingMaskIntoConstraints = false

        [settingsHeading, settingsLanguageLabel, settingsExplanation, languagePopup, setupButton].forEach(content.addSubview)
        NSLayoutConstraint.activate([
            settingsHeading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            settingsHeading.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            settingsLanguageLabel.leadingAnchor.constraint(equalTo: settingsHeading.leadingAnchor),
            settingsLanguageLabel.topAnchor.constraint(equalTo: settingsHeading.bottomAnchor, constant: 20),
            languagePopup.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            languagePopup.centerYAnchor.constraint(equalTo: settingsLanguageLabel.centerYAnchor),
            languagePopup.widthAnchor.constraint(equalToConstant: 180),
            settingsExplanation.leadingAnchor.constraint(equalTo: settingsHeading.leadingAnchor),
            settingsExplanation.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            settingsExplanation.topAnchor.constraint(equalTo: languagePopup.bottomAnchor, constant: 14),
            setupButton.leadingAnchor.constraint(equalTo: settingsHeading.leadingAnchor),
            setupButton.topAnchor.constraint(equalTo: settingsExplanation.bottomAnchor, constant: 14)
        ])
    }

    private func refreshSettingsUI() {
        settingsWindow?.title = L("settings.title")
        settingsHeading.stringValue = L("settings.heading")
        settingsLanguageLabel.stringValue = L("settings.language")
        settingsExplanation.stringValue = L("settings.explanation")
        setupButton.title = L("settings.finishSetup")
        setupButton.isHidden = helperReady
        setupButton.isEnabled = !isChanging
        languagePopup.removeAllItems()
        languagePopup.addItems(withTitles: [L("language.system"), L("language.korean"), L("language.english")])
        let index = AppLanguage.allCases.firstIndex(of: LanguagePreferences.selection()) ?? 0
        languagePopup.selectItem(at: index)
    }

    @objc private func changeLanguage(_ sender: Any?) {
        guard AppLanguage.allCases.indices.contains(languagePopup.indexOfSelectedItem) else { return }
        let language = AppLanguage.allCases[languagePopup.indexOfSelectedItem]
        LanguagePreferences.set(language)
        makeMenus()
        refresh()
        refreshSettingsUI()
    }

    @objc private func finishSetup(_ sender: Any?) {
        guard !helperReady, !isChanging else { return }
        isChanging = true
        updateStatusItem()
        refreshSettingsUI()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let installError = HelperInstaller.install()
            for _ in 0..<20 {
                if HelperClient.installedMatches() && HelperClient.exchange("HELLO2") == "V2\n" {
                    self.helperReady = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
            self.isChanging = false
            self.refresh()
            self.refreshSettingsUI()
            if !self.helperReady, let installError, installError.number != -128 {
                self.showError(installError.message)
            } else if installError == nil && !self.helperReady {
                self.showError(L("error.helperUnavailable"))
            }
        }
    }

    private func refresh() {
        guard !isChanging else { return }
        if !helperReady {
            helperReady = HelperClient.installedMatches() && HelperClient.exchange("HELLO2") == "V2\n"
            if helperReady && settingsWindow != nil { refreshSettingsUI() }
        }
        let actual = PowerSettings.read()
        if helperReady {
            switch HelperClient.exchange("STATUS2") {
            case "STATE:ON:1\n": status = actual == .enabled ? .enabled : .unknown
            case "STATE:ON:0\n": status = actual == .enabled ? .enabledWithoutSnapshot : .unknown
            case "STATE:OFF:0\n": status = actual == .disabled ? .disabled : .unknown
            case "STATE:RESTORE:1\n": status = actual == .disabled ? .restorePending : .unknown
            case "ERR:BACKUP\n": status = .backupUnavailable
            default: status = .unknown
            }
        } else {
            status = actual == .enabled ? .enabledWithoutSnapshot : actual
        }
        updateStatusItem()
    }

    private var menuState: (title: String, action: String, canToggle: Bool) {
        if isChanging { return (L("status.changing"), L("action.wait"), false) }
        switch status {
        case .enabled, .enabledWithoutSnapshot: return (L("status.on"), L("action.off"), true)
        case .disabled: return (L("status.off"), L("action.on"), true)
        case .restorePending: return (L("status.restorePending"), L("action.restore"), true)
        case .backupUnavailable: return (L("status.backupUnavailable"), L("action.unavailable"), false)
        case .unknown: return (L("status.unknown"), L("action.unavailable"), false)
        }
    }

    private func updateStatusItem() {
        guard let statusItem, let button = statusItem.button else { return }
        let display = menuState
        let symbolName: String
        switch status {
        case .enabled, .enabledWithoutSnapshot: symbolName = "moon"
        case .disabled: symbolName = "moon"
        case .restorePending, .backupUnavailable: symbolName = "exclamationmark.triangle"
        case .unknown: symbolName = "questionmark.circle"
        }
        let icon: NSImage?
        if status == .enabled || status == .enabledWithoutSnapshot {
            icon = slashedMoonImage()
        } else {
            icon = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        }
        icon?.isTemplate = true
        button.image = icon
        button.imagePosition = .imageOnly
        button.toolTip = display.title
        button.setAccessibilityLabel("Sleep Control: \(display.title)")

        let menu = NSMenu()
        let stateItem = NSMenuItem(title: display.title, action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)
        menu.addItem(.separator())
        let action = NSMenuItem(title: display.action, action: #selector(toggle), keyEquivalent: "")
        action.target = self
        action.isEnabled = display.canToggle
        menu.addItem(action)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: L("menu.settings"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = [.command]
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = [.command]
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu
    }

    private func slashedMoonImage() -> NSImage? {
        guard let moon = NSImage(systemSymbolName: "moon", accessibilityDescription: nil) else { return nil }
        let image = NSImage(size: NSSize(width: 18, height: 18))
        image.lockFocus()
        moon.draw(in: NSRect(x: 1, y: 1, width: 16, height: 16))
        let slash = NSBezierPath()
        slash.move(to: NSPoint(x: 2, y: 2))
        slash.line(to: NSPoint(x: 16, y: 16))
        slash.lineWidth = 2
        slash.lineCapStyle = .round
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        slash.lineWidth = 4
        slash.stroke()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.setStroke()
        slash.lineWidth = 2
        slash.stroke()
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    @objc private func toggle() {
        guard !isChanging, status != .unknown, status != .backupUnavailable else { return }
        let desiredDisabled = status == .disabled
        isChanging = true
        updateStatusItem()
        // Let the progress state draw before macOS presents the administrator prompt.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.helperReady {
                let installError = HelperInstaller.install()
                for _ in 0..<20 {
                    if HelperClient.installedMatches() && HelperClient.exchange("HELLO2") == "V2\n" { self.helperReady = true; break }
                    Thread.sleep(forTimeInterval: 0.15)
                }
                if !self.helperReady, let error = installError {
                    self.isChanging = false
                    self.refresh()
                    if error.number != -128 { self.showError(error.message) }
                    return
                }
            }
            let changed = self.helperReady && HelperClient.exchange(desiredDisabled ? "ON" : "OFF") == "OK\n"
            self.isChanging = false
            self.refresh()
            if !changed {
                self.showError(L("error.helperUnavailable"))
            } else if self.status != (desiredDisabled ? .enabled : .disabled) {
                self.showError(L("error.stateMismatch"))
            }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = L("error.changeTitle")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

func runSelfTests() -> Bool {
    let cases: [(String, SleepStatus)] = [
        ("System-wide power settings:\n SleepDisabled\t\t0\nCurrently in use:\n sleep 1\n", .disabled),
        ("System-wide power settings:\n SleepDisabled 1\nCurrently in use:\n sleep 0\n", .enabled),
        ("System-wide power settings:\n sleep 1\n", .unknown),
        (" SleepDisabled 2\n", .unknown),
        (" SleepDisabled 1\n SleepDisabled 0\n", .unknown),
        ("NotSleepDisabled 1\n", .unknown)
    ]
    for (index, test) in cases.enumerated() where SleepStatus.parse(test.0) != test.1 {
        fputs("Self-test \(index + 1) failed\n", stderr)
        return false
    }
    let installCommand = HelperInstaller.installationCommand(sourcePath: "/tmp/example'source", uid: getuid())
    guard let bootoutRange = installCommand.range(of: "/bin/launchctl bootout system/local.sleepcontrol.helper"),
          let waitRange = installCommand.range(of: "while /bin/launchctl print system/local.sleepcontrol.helper"),
          let deadlineRange = installCommand.range(of: "if [ \"$attempts\" -ge 50 ]"),
          let bootstrapRange = installCommand.range(of: "/bin/launchctl bootstrap system \"$plist\""),
          bootoutRange.lowerBound < waitRange.lowerBound,
          waitRange.lowerBound < deadlineRange.lowerBound,
          deadlineRange.lowerBound < bootstrapRange.lowerBound else {
        fputs("Installer unload/wait/bootstrap order test failed\n", stderr)
        return false
    }
    let syntaxCheck = Process()
    syntaxCheck.executableURL = URL(fileURLWithPath: "/bin/sh")
    syntaxCheck.arguments = ["-n"]
    let input = Pipe()
    syntaxCheck.standardInput = input
    syntaxCheck.standardError = Pipe()
    do {
        try syntaxCheck.run()
        input.fileHandleForWriting.write(Data(installCommand.utf8))
        try input.fileHandleForWriting.close()
        syntaxCheck.waitUntilExit()
    } catch {
        fputs("Installer syntax test could not run\n", stderr)
        return false
    }
    guard syntaxCheck.terminationStatus == 0,
          let appleScript = NSAppleScript(source: HelperInstaller.appleScriptSource(installCommand)) else {
        fputs("Installer syntax test failed\n", stderr)
        return false
    }
    var compileError: NSDictionary?
    guard appleScript.compileAndReturnError(&compileError) else {
        fputs("Administrator dialog script syntax test failed\n", stderr)
        return false
    }
    print("6 status parser tests and installer syntax tests passed")
    return true
}

func runLocalizationTests() -> Bool {
    let keys = Set([
        "menu.about", "menu.settings", "menu.services", "menu.hide", "menu.hideOthers", "menu.showAll", "menu.quit",
        "menu.file", "menu.closeWindow", "menu.edit", "menu.undo", "menu.redo", "menu.cut",
        "menu.copy", "menu.paste", "menu.selectAll", "menu.window", "menu.minimize", "menu.zoom",
        "menu.bringAllToFront", "status.changing", "action.wait", "status.on", "action.off", "status.off", "action.on",
        "status.restorePending", "action.restore", "status.backupUnavailable", "settings.finishSetup",
        "status.unknown", "action.unavailable", "error.helperMissing",
        "error.authorizationUnavailable", "error.installFailed", "error.helperUnavailable",
        "error.stateMismatch", "error.changeTitle", "settings.title", "settings.heading",
        "settings.language", "settings.explanation", "language.system", "language.korean", "language.english"
    ])
    guard let resources = Bundle.main.resourceURL else { return false }
    for language in ["en", "ko"] {
        let url = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
        guard let data = try? Data(contentsOf: url),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String],
              Set(values.keys) == keys,
              values.values.allSatisfy({ !$0.isEmpty }) else {
            fputs("\(language) localization resource audit failed\n", stderr)
            return false
        }
    }
    let testSuite = "local.sleepcontrol.localization-test.\(UUID().uuidString)"
    guard let isolatedDefaults = UserDefaults(suiteName: testSuite) else { return false }
    defer { isolatedDefaults.removePersistentDomain(forName: testSuite) }
    guard LanguagePreferences.selection(in: isolatedDefaults) == .system else { return false }
    LanguagePreferences.set(.ko, in: isolatedDefaults)
    guard LanguagePreferences.selection(in: isolatedDefaults) == .ko,
          LanguagePreferences.text("menu.settings", language: .ko) == "설정…" else { return false }
    _ = isolatedDefaults.synchronize()
    guard let reopenedDefaults = UserDefaults(suiteName: testSuite),
          LanguagePreferences.selection(in: reopenedDefaults) == .ko else { return false }
    LanguagePreferences.set(.en, in: isolatedDefaults)
    guard LanguagePreferences.selection(in: isolatedDefaults) == .en,
          LanguagePreferences.text("menu.settings", language: .en) == "Settings…" else { return false }
    LanguagePreferences.set(.system, in: isolatedDefaults)
    guard LanguagePreferences.selection(in: isolatedDefaults) == .system,
          isolatedDefaults.object(forKey: LanguagePreferences.key) == nil else { return false }
    print("English, Korean, and isolated language preference tests passed")
    return true
}

if CommandLine.arguments.contains("--localization-self-test") {
    exit(runLocalizationTests() ? 0 : 1)
}

if CommandLine.arguments.contains("--localization-preview") {
    print("preferredLocalizations=\(Bundle.main.preferredLocalizations.joined(separator: ","))")
    print("appLanguage=\(LanguagePreferences.selection().rawValue)")
    print("menu.settings=\(L("menu.settings"))")
    print("menu.file=\(L("menu.file"))")
    print("action.on=\(L("action.on"))")
    exit(0)
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTests() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = SleepControlApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
