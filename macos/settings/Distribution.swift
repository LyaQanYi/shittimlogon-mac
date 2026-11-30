// shittim-logon / macos / settings / Distribution.swift
//
// The Mac counterpart of installer/src/onoff.h and uninstall.cpp.
//
// The overlay is a login item: the app carries Contents/Library/LaunchAgents/
// local.shittim.lockscreen.plist (build.sh `app`), whose BundleProgram is the helper
// at Contents/Library/LoginItems/ShittimLock.app, and SMAppService registers it. That
// is the whole of "installed": launchd starts it in every Aqua session at login, keeps
// it alive if it fails (KeepAlive SuccessfulExit=false), and System Settings → General →
// Login Items lists it under this app's name, where it can be turned off too. Nothing
// needs administrator rights -- the overlay runs as the person, unlike Windows' SYSTEM.
//
// The app must be registered from where it will stay: not from the disk image and not
// from App Translocation (an app opened from Downloads runs from a random read-only
// copy), or the login item points at a path that vanishes.

import AppKit
import ServiceManagement

enum Overlay {
    static let bundleId = "local.shittim.lockscreen"
    static let plist = bundleId + ".plist"
    static var service: SMAppService { SMAppService.agent(plistName: plist) }

    enum State { case on, off, needsApproval, notBundled }

    /// The login item's state. `notBundled` is a development build (build.sh `settings`)
    /// with no helper or plist inside it.
    static var state: State {
        let plistURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/" + plist)
        if !FileManager.default.fileExists(atPath: plistURL.path) { return .notBundled }
        switch service.status {
        case .enabled: return rescued ? .off : .on
        case .requiresApproval: return .needsApproval
        default: return .off
        }
    }

    /// lockscreen.mm's RescuePath: Control+Option+F11 on the lock screen took the overlay
    /// away and keeps it away (rescue.h's `disabled` on Windows). The login item is still
    /// registered, but the overlay leaves at every start, so the switch shows off; turning
    /// it on deletes the marker.
    static var settingsDir: String {
        if let e = ProcessInfo.processInfo.environment["SHITTIM_SETTINGS_DIR"], !e.isEmpty { return e }
        return NSHomeDirectory() + "/Library/Application Support/ShittimLogon"
    }
    static var rescueMarker: String { settingsDir + "/disabled" }
    static var rescued: Bool { FileManager.default.fileExists(atPath: rescueMarker) }

    static var running: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    /// Why the app cannot register from where it is, or nil.
    static var placementProblem: String? {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        if readOnly || url.path.contains("/AppTranslocation/") {
            return T("请先将 Shittim Logon 拖入「应用程序」文件夹，再从该文件夹打开")
        }
        return nil
    }

    /// The build the login item was last registered from (UserDefaults).
    static let registeredBuildKey = "registeredBuild"
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "" }

    /// onoff.h --enable, non-blocking: inspect/kickstart launchd and retry with shorter backoffs.
    /// launchd starts a login item against the code requirement taken when it was
    /// registered (`has LWCR`), and an ad hoc signature is the code's own hash, so a new
    /// build can hit `needs LWCR update` until renewed by unregister/register/kickstart.
    static private(set) var inFlight = false

    struct LaunchdInfo {
        let needsLwcr: Bool
        let state: String
        let lastExit: String
    }

    static func parseLaunchctlOutput(_ output: String) -> LaunchdInfo {
        let needsLwcr = output.range(of: "needs LWCR update", options: .caseInsensitive) != nil
        var state = "unknown"
        var lastExit = "unknown"
        for raw in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("state = ") {
                state = String(line.dropFirst("state = ".count))
            } else if line.hasPrefix("last exit code = ") {
                lastExit = String(line.dropFirst("last exit code = ".count))
            }
        }
        return LaunchdInfo(needsLwcr: needsLwcr, state: state, lastExit: lastExit)
    }

    static func runToolAsync(_ launchPath: String, args: [String], timeout: Double = 3.0,
                             completion: @escaping (Int32, String) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: launchPath)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            let gate = DispatchQueue(label: "local.shittim.tool.\(UUID().uuidString)")
            var finished = false
            func deliver(_ status: Int32, _ text: String) {
                gate.sync {
                    if finished { return }
                    finished = true
                    DispatchQueue.main.async { completion(status, text) }
                }
            }
            do {
                try proc.run()
            } catch {
                deliver(-1, "")
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                if proc.isRunning { proc.terminate() }
                deliver(-1, "")
            }
            timer.resume()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            timer.cancel()
            let text = String(data: data, encoding: .utf8) ?? ""
            deliver(proc.terminationStatus, text)
        }
    }

    static func inspectLaunchdAsync(completion: @escaping (LaunchdInfo?) -> Void) {
        let target = "gui/\(getuid())/\(bundleId)"
        runToolAsync("/bin/launchctl", args: ["print", target]) { status, out in
            if status != 0 && out.isEmpty {
                completion(nil)
            } else {
                completion(parseLaunchctlOutput(out))
            }
        }
    }

    static func kickstartLaunchdAsync(completion: @escaping (Bool) -> Void) {
        let target = "gui/\(getuid())/\(bundleId)"
        runToolAsync("/bin/launchctl", args: ["kickstart", target]) { status, _ in
            completion(status == 0)
        }
    }

    static func pollUntil(seconds: Double, interval: Double, predicate: @escaping () -> Bool,
                          completion: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(max(0, seconds))
        func step() {
            if predicate() {
                completion(true)
                return
            }
            if Date() >= deadline {
                completion(false)
                return
            }
            let wait = max(0.01, min(interval, deadline.timeIntervalSinceNow))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { step() }
        }
        DispatchQueue.main.async { step() }
    }

    static func waitForOverlayAsync(seconds: Double, completion: @escaping (Bool) -> Void) {
        pollUntil(seconds: seconds, interval: 0.15, predicate: { running }, completion: completion)
    }

    static func stopRunningAsync(completion: @escaping () -> Void) {
        DispatchQueue.main.async {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            if apps.isEmpty { completion(); return }
            apps.forEach { $0.terminate() }
            pollUntil(seconds: 3.0, interval: 0.1, predicate: {
                apps.allSatisfy { $0.isTerminated }
            }) { _ in
                apps.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
                completion()
            }
        }
    }

    static func unregisterAsync(completion: @escaping () -> Void) {
        DispatchQueue.main.async {
            var done = false
            service.unregister { _ in DispatchQueue.main.async { done = true } }
            pollUntil(seconds: 8.0, interval: 0.1, predicate: {
                done && service.status != .enabled
            }) { _ in
                stopRunningAsync(completion: completion)
            }
        }
    }

    /// The app is not signed with a Developer ID (a deliberate choice), so a
    /// downloaded copy carries the quarantine flag, and Gatekeeper's 「仍要打开」 releases
    /// only the app that was opened -- this one. The overlay inside it is a second app
    /// that launchd starts, where nobody can be asked, and a quarantined one is refused
    /// at exec: OS_REASON_CODESIGNING, the overlay never appears. Clear quarantine on the
    /// helper and bundled assets before registering it.
    static func clearQuarantine(at urls: [URL]) {
        let fm = FileManager.default
        var paths: [String] = []
        for url in urls {
            let p = url.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            paths.append(p)
            if isDir.boolValue, let e = fm.enumerator(atPath: p) {
                for case let rel as String in e { paths.append(p + "/" + rel) }
            }
        }
        for p in paths where getxattr(p, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 {
            if removexattr(p, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 {
                NSLog("Shittim Logon: could not clear quarantine on \(p): errno \(errno)")
            }
        }
    }

    static func releaseHelper() {
        let base = Bundle.main.bundleURL
        clearQuarantine(at: [
            base.appendingPathComponent("Contents/Library"),
            base.appendingPathComponent("Contents/Resources"),
        ])
    }

    static func releaseHelperAsync(completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            releaseHelper()
            DispatchQueue.main.async { completion() }
        }
    }

    static func enableAsync(onStatus: ((String) -> Void)? = nil,
                            completion: @escaping ((ok: Bool, text: String)) -> Void) {
        DispatchQueue.main.async {
            if let p = placementProblem { completion((false, p)); return }
            if inFlight { completion((false, T("正在等待系统完成登录项登记…"))); return }
            inFlight = true
            func finish(_ res: (ok: Bool, text: String)) {
                inFlight = false
                completion(res)
            }
            try? FileManager.default.removeItem(atPath: rescueMarker)

            func registerOnly(done: @escaping (Bool) -> Void) {
                DispatchQueue.global(qos: .userInitiated).async {
                    var regError: Error? = nil
                    do {
                        try service.register()
                    } catch {
                        regError = error
                    }
                    DispatchQueue.main.async {
                        if let e = regError, service.status != .requiresApproval {
                            NSLog("Shittim Logon: register failed: \(e)")
                            finish((false, T("启用失败：%s", e.localizedDescription)))
                            return
                        }
                        if service.status == .requiresApproval {
                            SMAppService.openSystemSettingsLoginItems()
                            finish((false, T("需要在「系统设置」的「登录项」中允许 Shittim Logon")))
                            return
                        }
                        waitForOverlayAsync(seconds: 3.0, completion: done)
                    }
                }
            }

            func doRegister(done: @escaping (Bool) -> Void) {
                if service.status == .enabled || service.status == .requiresApproval {
                    unregisterAsync { registerOnly(done: done) }
                } else {
                    registerOnly(done: done)
                }
            }

            let backoffs: [Double] = [0.0, 2.0, 4.0, 8.0, 12.0]
            func runAttempt(_ index: Int) {
                if index >= backoffs.count {
                    UserDefaults.standard.set(build, forKey: registeredBuildKey)
                    finish((false, T("已启用，但锁屏程序未能启动；请停用后重新启用，或导出日志反馈")))
                    return
                }
                if index == 0 {
                    doRegister { started in
                        if started {
                            UserDefaults.standard.set(build, forKey: registeredBuildKey)
                            finish((true, T("已启用，按 Control + Command + Q 锁定屏幕即可查看")))
                        } else {
                            NSLog("Shittim Logon: registered, but launchd did not start the overlay (attempt 1)")
                            onStatus?(T("正在等待系统完成登录项登记…"))
                            runAttempt(1)
                        }
                    }
                    return
                }
                inspectLaunchdAsync { info in
                    if let info = info {
                        NSLog("Shittim Logon: launchd inspect attempt \(index + 1): state=\(info.state) lwcr=\(info.needsLwcr) exit=\(info.lastExit)")
                    }
                    waitForOverlayAsync(seconds: backoffs[index]) { started in
                        if started {
                            UserDefaults.standard.set(build, forKey: registeredBuildKey)
                            finish((true, T("已启用，按 Control + Command + Q 锁定屏幕即可查看")))
                            return
                        }
                        let afterKick: () -> Void = {
                            doRegister { regOk in
                                if regOk {
                                    UserDefaults.standard.set(build, forKey: registeredBuildKey)
                                    finish((true, T("已启用，按 Control + Command + Q 锁定屏幕即可查看")))
                                } else {
                                    NSLog("Shittim Logon: registered, but launchd did not start the overlay (attempt \(index + 1))")
                                    runAttempt(index + 1)
                                }
                            }
                        }
                        if index == 1 && info?.needsLwcr == false {
                            kickstartLaunchdAsync { _ in
                                waitForOverlayAsync(seconds: 2.0) { kickedOk in
                                    if kickedOk {
                                        UserDefaults.standard.set(build, forKey: registeredBuildKey)
                                        finish((true, T("已启用，按 Control + Command + Q 锁定屏幕即可查看")))
                                    } else {
                                        afterKick()
                                    }
                                }
                            }
                        } else {
                            afterKick()
                        }
                    }
                }
            }

            releaseHelperAsync { runAttempt(0) }
        }
    }

    static func enable() -> (ok: Bool, text: String) {
        var result: (ok: Bool, text: String)? = nil
        enableAsync(onStatus: nil) { result = $0 }
        while result == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return result!
    }

    /// At every start of the app: a login item that is on but was registered from another
    /// build is registered again, for enable()'s reason -- after an update the overlay
    /// would otherwise not start at the next login. So an update is: replace the app,
    /// open it once.
    static func refreshAfterUpdateAsync(onStatus: ((String) -> Void)? = nil,
                                        completion: @escaping ((ok: Bool, text: String)?) -> Void) {
        DispatchQueue.main.async {
            guard state == .on,
                  UserDefaults.standard.string(forKey: registeredBuildKey) != build,
                  !inFlight else {
                completion(nil)
                return
            }
            onStatus?(T("正在为新版本更新登录项登记…"))
            enableAsync(onStatus: onStatus) { r in
                NSLog("Shittim Logon: registered again for build \(build): \(r.text)")
                completion(r)
            }
        }
    }

    static func refreshAfterUpdate() {
        var done = false
        refreshAfterUpdateAsync(onStatus: nil) { _ in done = true }
        while !done { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// onoff.h --disable: the login item goes, and the overlay running now is stopped
    /// (launchd's SIGTERM; one started by hand is asked to quit as well).
    static func disableAsync(completion: @escaping ((ok: Bool, text: String)) -> Void) {
        DispatchQueue.main.async {
            if inFlight {
                completion((false, T("正在等待系统完成登录项登记…")))
                return
            }
            inFlight = true
            func finish(_ res: (ok: Bool, text: String)) {
                inFlight = false
                completion(res)
            }
            let needUnreg = service.status != .notRegistered && service.status != .notFound
            DispatchQueue.global(qos: .userInitiated).async {
                var failed: Error? = nil
                if needUnreg {
                    do { try service.unregister() } catch { failed = error }
                }
                DispatchQueue.main.async {
                    stopRunningAsync {
                        if let e = failed {
                            NSLog("Shittim Logon: unregister failed: \(e)")
                            finish((false, T("停用失败：%s", e.localizedDescription)))
                        } else {
                            finish((true, T("已停用，锁定屏幕恢复系统默认")))
                        }
                    }
                }
            }
        }
    }

    static func disable() -> (ok: Bool, text: String) {
        var result: (ok: Bool, text: String)? = nil
        disableAsync { result = $0 }
        while result == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        return result!
    }

    /// Asks every running overlay to quit -- its applicationWillTerminate puts the desktop
    /// picture back -- and forces the ones still there after three seconds.
    static func stopRunning() {
        var done = false
        stopRunningAsync { done = true }
        while !done { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// uninstall.cpp without --purge: the login item, the logs, the state files and the
    /// imported copies go; settings.txt stays (somebody reinstalling keeps their choices,
    /// and `bgm_track=` / `voice_pack=custom` in it ask for the file again in one click).
    /// Then the app itself goes to the Trash. Returns the sentences to show.
    static func uninstall(_ store: Store) -> (ok: Bool, text: String) {
        _ = disable()
        store.s.restoreWallpaperIfLeft()
        let fm = FileManager.default
        try? fm.removeItem(atPath: NSHomeDirectory() + "/Library/Logs/ShittimLogon")
        let dir = (store.s.filePath as NSString).deletingLastPathComponent
        let state = ["next-scene", "shown-scene", "shown-track", "lockscreen.lock", "wallpaper-backup.txt", "disabled",
                     "opening-session",
                     "clock-font-custom.ttf", "subtitle-font-custom.ttf",
                     "voice-custom", "voice-custom.partial", "voice-custom.old"]
        for name in state { try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(name)) }
        // The imported tracks, bgm-<id>.pak (bridge_files.h ImportTrackFile), and the room
        // stills the experimental lock wallpaper bakes, lock-room-<scene>-<w>x<h>.png
        // (lockscreen.mm roomStill).
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            where (name.hasPrefix("bgm-") && name.hasSuffix(".pak")) || (name.hasPrefix("lock-room-") && name.hasSuffix(".png")) {
            try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
        }
        var lines = [T("已保留 %s", store.s.filePath)]
        do {
            try fm.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        } catch {
            lines.append(T("无法将本程序移到废纸篓，请手动删除：%s", Bundle.main.bundlePath))
            return (false, lines.joined(separator: "\n"))
        }
        return (true, lines.joined(separator: "\n"))
    }

    /// CFBundleShortVersionString (build CFBundleVersion).
    static var version: String {
        let i = Bundle.main.infoDictionary ?? [:]
        let v = i["CFBundleShortVersionString"] as? String ?? "0"
        let b = i["CFBundleVersion"] as? String ?? "0"
        return "\(v) (\(b))"   // i18n: no
    }
}
