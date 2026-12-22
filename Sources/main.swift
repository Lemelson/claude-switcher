// Claude Switcher: a menu-bar account switcher for the Claude app (claude.ai desktop).
//
// How it works: the Claude login is stored in several files in ~/Library/Application Support/Claude
// (cookies, Local Storage, Session Storage, IndexedDB) and in several config.json keys
// (the OAuth token, which the Code tab also uses). For each account we keep a copy of these
// files. Switching: quit Claude -> save the current account -> put the target account's files
// in place -> launch Claude. Everything else (Code sessions, settings, caches, VM) is shared.

import AppKit
import CryptoKit
import ServiceManagement
import SQLite3

// MARK: - Environment hygiene
// Strip Electron / IDE / agent environment variables if Claude Switcher was launched from an editor or agent
// shell (e.g. `ELECTRON_RUN_AS_NODE=1` makes Electron apps like T3 Code and Claude Desktop exit immediately
// as headless Node, and a stale agent TMPDIR breaks `NSTemporaryDirectory()`). Keep `CLAUDE_SWITCHER_*`.
private let _envSanitized: Void = {
    let exact = Set(["ELECTRON_RUN_AS_NODE", "NODE_OPTIONS", "GEMINI_HOME", "BROWSER"])
    let prefixes = ["ELECTRON_", "T3CODE_", "T3_", "ANTIGRAVITY_", "AGY_", "CLAUDE_AGENT_SDK_"]
    for (k, v) in ProcessInfo.processInfo.environment {
        if k.hasPrefix("CLAUDE_SWITCHER_") { continue }
        if exact.contains(k) || prefixes.contains(where: { k.hasPrefix($0) }) {
            unsetenv(k)
        } else if k == "TMPDIR", (v.contains("/.t3/") || !FileManager.default.fileExists(atPath: v)) {
            unsetenv(k)
        }
    }
}()

// MARK: - Paths and constants

let claudeBundleID = "com.anthropic.claudefordesktop"
let t3BundleID = "com.t3tools.t3code"
let antigravityBundleID = "com.google.antigravity"
let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser

let claudeDir: URL = {
    if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CLAUDE_DIR"] { return URL(fileURLWithPath: p) }
    return home.appendingPathComponent("Library/Application Support/Claude")
}()
let cliJsonFile: URL = {
    if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CLI_JSON"] { return URL(fileURLWithPath: p) }
    return home.appendingPathComponent(".claude.json")
}()
let cliKeychainFakeFile: URL? = {
    if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CLI_KEYCHAIN_FILE"] { return URL(fileURLWithPath: p) }
    return nil
}()
let t3StateDB: URL = {
    if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_T3_DB"] { return URL(fileURLWithPath: p) }
    return home.appendingPathComponent(".t3/userdata/statev2.sqlite")
}()
let storeDir: URL = {
    if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_STORE_DIR"] { return URL(fileURLWithPath: p) }
    return home.appendingPathComponent("Library/Application Support/ClaudeSwitcher")
}()
let profilesDir = storeDir.appendingPathComponent("profiles")
let backupsDir = storeDir.appendingPathComponent("backups")
let accountsFile = storeDir.appendingPathComponent("accounts.json")
let configFile = claudeDir.appendingPathComponent("config.json")

/// Files and folders that hold the account login.
let authItems = ["Cookies", "Cookies-journal", "Local Storage", "Session Storage", "IndexedDB"]
/// config.json keys that belong to the account.
let authConfigKeys = ["lastKnownAccountUuid", "bootSideSessions", "sshTransportFlagLastAnswer"]
let authConfigPrefixes = ["oauth:"]

func isAuthConfigKey(_ k: String) -> Bool {
    authConfigKeys.contains(k) || authConfigPrefixes.contains { k.hasPrefix($0) }
}

// MARK: - Interface language
// The interface is English; Russian is used only when Russian is the first preferred system language.
// The log, the command line and the self-test are always English (the log is parsed by usage/core.py).

let interfaceIsRussian = Locale.preferredLanguages.first?.lowercased().hasPrefix("ru") ?? false

/// Interface text: the English string, or the Russian one on a Russian system.
func L(_ en: String, _ ru: String) -> String { interfaceIsRussian ? ru : en }

// MARK: - Log
// ~/Library/Logs/ClaudeSwitcher/switcher.log: every switcher action and the sign-in/sign-out events from the Claude logs.

enum Log {
    static let dir: URL = {
        if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_LOG_DIR"] { return URL(fileURLWithPath: p) }
        return home.appendingPathComponent("Library/Logs/ClaudeSwitcher")
    }()
    static let file = dir.appendingPathComponent("switcher.log")
    static let queue = DispatchQueue(label: "switcher.log")
    static let maxSize: UInt64 = 2_000_000

    static func write(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(f.string(from: Date())) \(msg)\n"
        FileHandle.standardError.write(line.data(using: .utf8)!)
        queue.async {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? UInt64, size > maxSize {
                let old = dir.appendingPathComponent("switcher.1.log")
                try? fm.removeItem(at: old); try? fm.moveItem(at: file, to: old)
            }
            if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            }
        }
    }

    /// Short description of the login files in a folder: sizes and account UUID (without the tokens themselves).
    static func describe(_ dir: URL, configName: String) -> String {
        var parts: [String] = []
        for item in authItems {
            let u = dir.appendingPathComponent(item)
            guard fm.fileExists(atPath: u.path) else { parts.append("\(item)=none"); continue }
            parts.append("\(item)=\(sizeOf(u))")
        }
        if let data = try? Data(contentsOf: dir.appendingPathComponent(configName)),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parts.append("uuid=\(obj["lastKnownAccountUuid"] as? String ?? "-")")
            parts.append("oauth=\(obj.keys.filter { $0.hasPrefix("oauth:") }.sorted().joined(separator: ","))")
        }
        return parts.joined(separator: " ")
    }

    static func sizeOf(_ u: URL) -> Int {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return (try? fm.attributesOfItem(atPath: u.path))?[.size] as? Int ?? 0 }
        var total = 0
        for case let f as URL in fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
            total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return total
    }
}

// MARK: - Watching Claude sign-ins through its log
// Claude writes lines like these to ~/Library/Logs/Claude/main.log
//   [account] Login-state transition (loggedOut: false → true, uuid: <A> → <none>)
// They show when an account signed in to or out of Claude.

enum ClaudeAuthEvent {
    case loggedOut(from: String?)
    case loggedIn(from: String?, to: String)
    case forbidden(String)          // "organization read returned 403" and the like: the server did not accept the saved login
}

@MainActor
final class ClaudeLogWatcher {
    let url: URL = {
        if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CLAUDE_LOG"] { return URL(fileURLWithPath: p) }
        return home.appendingPathComponent("Library/Logs/Claude/main.log")
    }()
    var offset: UInt64 = 0
    var fileId: Int = 0
    var pending = ""
    var timer: Timer?
    let onEvent: (ClaudeAuthEvent) -> Void

    init(onEvent: @escaping (ClaudeAuthEvent) -> Void) { self.onEvent = onEvent }

    func start() {
        let (id, size) = stat()
        fileId = id; offset = size          // old history is not parsed
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        Log.write("watcher: watching \(url.path) (from offset \(size))")
    }

    func stat() -> (Int, UInt64) {
        guard let a = try? fm.attributesOfItem(atPath: url.path) else { return (0, 0) }
        return ((a[.systemFileNumber] as? Int) ?? 0, (a[.size] as? UInt64) ?? 0)
    }

    func poll() {
        let (id, size) = stat()
        if id != fileId || size < offset {   // the Claude log rotated (main.log -> main1.log)
            fileId = id; offset = 0; pending = ""
        }
        guard size > offset, let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        let data = h.readData(ofLength: Int(min(size - offset, 4_000_000)))
        offset += UInt64(data.count)
        pending += String(decoding: data, as: UTF8.self)
        var lines = pending.components(separatedBy: "\n")
        pending = lines.removeLast()
        for l in lines { parse(l) }
    }

    static let transition = try! NSRegularExpression(
        pattern: #"Login-state transition \(loggedOut: (true|false) → (true|false), uuid: (\S+) → ([^\s,)]+)"#)

    func parse(_ line: String) {
        guard line.contains("[account]") else { return }
        let r = NSRange(line.startIndex..., in: line)
        if let m = Self.transition.firstMatch(in: line, range: r) {
            func g(_ i: Int) -> String { String(line[Range(m.range(at: i), in: line)!]) }
            let wasOut = g(1) == "true", nowOut = g(2) == "true"
            let from = g(3) == "<none>" ? nil : g(3), to = g(4) == "<none>" ? nil : g(4)
            Log.write("claude: \(line.drop { $0 != "[" })")
            if !wasOut && nowOut { onEvent(.loggedOut(from: from)) }
            else if wasOut && !nowOut, let to { onEvent(.loggedIn(from: from, to: to)) }
        } else if line.contains("Navigated to /logout") || line.contains("returned 403") {
            Log.write("claude: \(line.drop { $0 != "[" })")
            if line.contains("403") { onEvent(.forbidden(line)) }
        }
    }
}

// MARK: - Model

struct Account: Codable, Equatable {
    var id: String
    var name: String
    var accountUuid: String?
    var savedAt: Date?
    /// The saved login is no longer accepted by the server (the account was signed out in Claude itself).
    var needsRelogin: Bool? = nil
    /// Connect VPN Happ before switching to this account, and disconnect and quit Happ when leaving it.
    var useHapp: Bool? = nil
}

struct AntigravityAccount: Codable, Equatable {
    var id: String
    var name: String
    var email: String
    var planName: String? = nil
    var savedAt: Date? = nil
}

struct Store: Codable {
    var accounts: [Account] = []
    var activeId: String?
    var antigravityAccounts: [AntigravityAccount] = []
    var askOnClaudeLaunch: Bool = true
    var askBeforeRestartingBusyT3: Bool = true
    var didInitialBackup: Bool = false
    var didCliBackup: Bool = false
    var menuIcon: String = MenuIcon.defaultId

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
        activeId = try c.decodeIfPresent(String.self, forKey: .activeId)
        antigravityAccounts = try c.decodeIfPresent([AntigravityAccount].self, forKey: .antigravityAccounts) ?? []
        askOnClaudeLaunch = try c.decodeIfPresent(Bool.self, forKey: .askOnClaudeLaunch) ?? true
        askBeforeRestartingBusyT3 = try c.decodeIfPresent(Bool.self, forKey: .askBeforeRestartingBusyT3) ?? true
        didInitialBackup = try c.decodeIfPresent(Bool.self, forKey: .didInitialBackup) ?? false
        didCliBackup = try c.decodeIfPresent(Bool.self, forKey: .didCliBackup) ?? false
        menuIcon = try c.decodeIfPresent(String.self, forKey: .menuIcon) ?? MenuIcon.defaultId
    }
}

// MARK: - Menu bar icon

struct MenuIcon {
    let id: String
    let title: String
    let showsLetter: Bool
    let make: () -> NSImage?

    static let defaultId = "duo"

    static let all: [MenuIcon] = [
        MenuIcon(id: "duo", title: L("Two silhouettes (like the app icon)", "Два силуэта (как иконка приложения)"), showsLetter: false) { duoImage(gap: true) },
        MenuIcon(id: "duo-letter", title: L("Two silhouettes + account letter", "Два силуэта + буква аккаунта"), showsLetter: true) { duoImage(gap: true) },
        MenuIcon(id: "duo-flat", title: L("Two silhouettes, same brightness", "Два силуэта, оба одной яркости"), showsLetter: false) { duoImage(gap: true, backAlpha: 1) },
        MenuIcon(id: "person.2.fill", title: L("System: two people", "Системный: два человечка"), showsLetter: false) { symbol("person.2.fill", 15) },
        MenuIcon(id: "person.2", title: L("System: two people, outline", "Системный: два человечка, контур"), showsLetter: false) { symbol("person.2", 15) },
        MenuIcon(id: "person.line.dotted.person.fill", title: L("System: two people, dotted line", "Системный: два человечка с пунктиром"), showsLetter: false) { symbol("person.line.dotted.person.fill", 14) },
        MenuIcon(id: "person.fill.and.arrow.left.and.arrow.right", title: L("System: person with arrows", "Системный: человечек со стрелками"), showsLetter: false) { symbol("person.fill.and.arrow.left.and.arrow.right", 14) },
        MenuIcon(id: "person.2.circle", title: L("Old: people in a circle", "Старый: человечки в кружке"), showsLetter: false) { symbol("person.2.circle", 13) },
    ]

    static func find(_ id: String) -> MenuIcon { all.first { $0.id == id } ?? all[0] }

    static func symbol(_ name: String, _ size: CGFloat) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: L("Claude accounts", "Аккаунты Claude"))?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }

    /// The same two silhouettes as on the app icon: the back one semi-transparent, a cutout around the front one.
    static func duoImage(gap: Bool, backAlpha: CGFloat = 0.5, size: CGFloat = 18) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // Geometry from AppIcon.svg (silhouette group 233…794 × 243…803), fitted into size×size.
            let s = (size - 0.6) / 561.0, ox = 0.3 - 233 * s, oy = 0.3 - 243 * s
            func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            func body(_ x0: CGFloat, _ x1: CGFloat, _ yc: CGFloat, _ ry: CGFloat, _ yb: CGFloat, _ r: CGFloat) -> CGPath {
                let a = P(x0, yc), b = P(x1, yc), bottom = P(x0, yb).y, rad = r * s
                let rx = (b.x - a.x) / 2, k = (ry * s) / rx
                let path = CGMutablePath()
                path.move(to: CGPoint(x: a.x, y: bottom - rad))
                path.addLine(to: a)
                path.addArc(center: CGPoint(x: a.x + rx, y: a.y / k), radius: rx, startAngle: .pi, endAngle: 2 * .pi,
                            clockwise: false, transform: CGAffineTransform(scaleX: 1, y: k))
                path.addLine(to: CGPoint(x: b.x, y: bottom - rad))
                path.addArc(tangent1End: CGPoint(x: b.x, y: bottom), tangent2End: CGPoint(x: b.x - rad, y: bottom), radius: rad)
                path.addArc(tangent1End: CGPoint(x: a.x, y: bottom), tangent2End: CGPoint(x: a.x, y: bottom - rad), radius: rad)
                path.closeSubpath()
                return path
            }
            func head(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> CGPath {
                let c = P(x, y); return CGPath(ellipseIn: CGRect(x: c.x - r * s, y: c.y - r * s, width: 2 * r * s, height: 2 * r * s), transform: nil)
            }
            let backHead = head(408, 330, 87.4), backBody = body(233.2, 582.8, 581.16, 138, 682.36, 46)
            let frontHead = head(604, 420, 95), frontBody = body(414, 794, 693, 150, 803, 50)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setAlpha(backAlpha)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.addPath(backHead); ctx.addPath(backBody); ctx.fillPath()
            if gap {   // cutout around the front silhouette so the two do not merge
                ctx.setBlendMode(.clear)
                ctx.setLineWidth(2.6); ctx.setLineJoin(.round)
                for p in [frontHead, frontBody] { ctx.addPath(p); ctx.drawPath(using: .fillStroke) }
                ctx.setBlendMode(.normal)
            }
            ctx.endTransparencyLayer()
            ctx.setAlpha(1)
            ctx.addPath(frontHead); ctx.addPath(frontBody); ctx.fillPath()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = L("Claude accounts", "Аккаунты Claude")
        return img
    }
}

enum SwitchError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

// MARK: - Profile storage

final class Profiles {
    var store = Store()

    init() { load() }

    func load() {
        guard let data = try? Data(contentsOf: accountsFile) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let s = try? dec.decode(Store.self, from: data) { store = s }
    }

    func save() {
        try? fm.createDirectory(at: storeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(store) { try? data.write(to: accountsFile, options: .atomic) }
    }

    var active: Account? { store.accounts.first { $0.id == store.activeId } }

    func account(withUuid uuid: String) -> Account? {
        store.accounts.first { $0.accountUuid?.caseInsensitiveCompare(uuid) == .orderedSame }
    }

    // --- config.json

    func readConfig() -> [String: Any] {
        guard let data = try? Data(contentsOf: configFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    func writeConfig(_ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: configFile, options: .atomic)
    }

    /// UUID of the account currently signed in to Claude (nil: nobody is signed in).
    func currentUuid() -> String? {
        guard hasLoginFiles() else { return nil }
        return readConfig()["lastKnownAccountUuid"] as? String
    }

    func hasLoginFiles() -> Bool { fm.fileExists(atPath: claudeDir.appendingPathComponent("Cookies").path) }

    // --- snapshot and restore

    func profileDir(_ a: Account) -> URL { profilesDir.appendingPathComponent(a.id) }

    /// Copies the current login from the Claude folder into the account profile.
    func snapshot(into a: inout Account) throws {
        guard let liveUuid = currentUuid(), !liveUuid.isEmpty else {
            throw SwitchError.message(L("Refusing to save “\(a.name)”: no active login in Claude config.json.",
                                        "Отказ сохранения «\(a.name)»: в config.json Claude нет активного входа."))
        }
        if let expected = a.accountUuid, expected.caseInsensitiveCompare(liveUuid) != .orderedSame {
            Log.write("ERROR snapshot refused for “\(a.name)”: live Desktop uuid (\(liveUuid)) != expected (\(expected))")
            throw SwitchError.message(L("Refusing to overwrite “\(a.name)” with a different Desktop account (\(liveUuid)).",
                                        "Отказ перезаписать «\(a.name)» другим аккаунтом Desktop (\(liveUuid))."))
        }
        try fm.createDirectory(at: profilesDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = profilesDir.appendingPathComponent(".tmp-\(a.id)-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            for item in authItems {
                let src = claudeDir.appendingPathComponent(item)
                if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: tmp.appendingPathComponent(item)) }
            }
            let cfg = readConfig().filter { isAuthConfigKey($0.key) }
            let data = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted])
            try data.write(to: tmp.appendingPathComponent("config-auth.json"))
            // Preserve saved CLI account metadata when refreshing Desktop auth files.
            let existingCli = profileDir(a).appendingPathComponent("cli-account.json")
            if fm.fileExists(atPath: existingCli.path) {
                try fm.copyItem(at: existingCli, to: tmp.appendingPathComponent("cli-account.json"))
            }
        } catch {
            try? fm.removeItem(at: tmp); throw error
        }
        let dest = profileDir(a)
        // Swap in one step: a crash between "remove" and "move" would leave the account without saved files.
        if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: tmp) }
        else { try fm.moveItem(at: tmp, to: dest) }
        a.accountUuid = liveUuid
        a.savedAt = Date()
        a.needsRelogin = nil
        Log.write("snapshot “\(a.name)” (Claude \(Claude.running == nil ? "closed" : "open")): \(Log.describe(dest, configName: "config-auth.json"))")
    }

    /// Puts the login from a profile into the Claude folder (or clears the login if the profile is nil).
    func restore(_ a: Account?) throws {
        let src = a.map(profileDir)
        var savedAuthCfg: [String: Any]? = nil
        if let a, let src {
            guard fm.fileExists(atPath: src.path) else {
                Log.write("restore “\(a.name)”: no profile folder \(src.path)")
                throw SwitchError.message(L("No saved files for “\(a.name)”. Sign in to this account and save it again.",
                                            "Нет сохранённых файлов для «\(a.name)». Войдите в этот аккаунт и сохраните его заново."))
            }
            let cfgFile = src.appendingPathComponent("config-auth.json")
            if let data = try? Data(contentsOf: cfgFile),
               let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                savedAuthCfg = saved
                if let expected = a.accountUuid, !expected.isEmpty,
                   let savedUuid = saved["lastKnownAccountUuid"] as? String, !savedUuid.isEmpty,
                   savedUuid.caseInsensitiveCompare(expected) != .orderedSame {
                    Log.write("ERROR restore REFUSED poisoned Desktop profile for “\(a.name)”: config-auth.json uuid (\(savedUuid)) != expected (\(expected))")
                    throw SwitchError.message(L("Refusing to restore “\(a.name)”: saved Desktop profile belongs to a different account (\(savedUuid)).",
                                                "Отказ восстановить «\(a.name)»: сохранённый Desktop-профиль принадлежит другому аккаунту (\(savedUuid))."))
                }
            }
        }
        Log.write("restore \(a.map { "“\($0.name)”: " + Log.describe(profileDir($0), configName: "config-auth.json") } ?? "empty login (sign-in screen)")")
        for item in authItems {
            let dst = claudeDir.appendingPathComponent(item)
            if fm.fileExists(atPath: dst.path) || (try? dst.checkResourceIsReachable()) == true { try fm.removeItem(at: dst) }
            if let s = src?.appendingPathComponent(item), fm.fileExists(atPath: s.path) { try fm.copyItem(at: s, to: dst) }
        }
        var cfg = readConfig()
        for k in cfg.keys where isAuthConfigKey(k) { cfg.removeValue(forKey: k) }
        if let savedAuthCfg {
            for (k, v) in savedAuthCfg { cfg[k] = v }
        }
        try writeConfig(cfg)
        if let a, let expected = a.accountUuid, !expected.isEmpty,
           let landed = currentUuid(), landed.caseInsensitiveCompare(expected) != .orderedSame {
            Log.write("ERROR restore post-write Desktop uuid mismatch for “\(a.name)”: got \(landed), expected \(expected)")
            throw SwitchError.message(L("Desktop config.json did not match “\(a.name)” after restore.",
                                        "После восстановления в config.json Claude оказался другой аккаунт вместо «\(a.name)»."))
        }
        // usage/core.py (switch_timeline) parses this line: do not reword "restore done" or the uuid= part.
        // Builds before November 2026 wrote it in Russian ("restore готово"); core.py accepts both forms.
        Log.write("restore done, in the Claude folder: \(Log.describe(claudeDir, configName: "config.json"))")
    }

    /// One-time backup of the original files before the first switch.
    func initialBackupIfNeeded() throws {
        guard !store.didInitialBackup else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = backupsDir.appendingPathComponent("original-\(f.string(from: Date()))")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for item in authItems + ["config.json"] {
            let src = claudeDir.appendingPathComponent(item)
            if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: dir.appendingPathComponent(item)) }
        }
        store.didInitialBackup = true
        save()
        Log.write("backup: \(dir.path)")
    }

    /// Saves the current login into an existing profile (by UUID) or into a new one named name.
    @discardableResult
    func saveCurrent(name: String?) throws -> Account? {
        guard let uuid = currentUuid() else { return nil }
        if var a = account(withUuid: uuid) {
            try snapshot(into: &a)
            if let i = store.accounts.firstIndex(where: { $0.id == a.id }) { store.accounts[i] = a }
            store.activeId = a.id; save(); return a
        }
        guard let name, !name.isEmpty else { return nil }
        var a = Account(id: UUID().uuidString, name: name, accountUuid: uuid, savedAt: nil)
        try snapshot(into: &a)
        store.accounts.append(a); store.activeId = a.id; save()
        return a
    }

    func setNeedsRelogin(uuid: String, _ v: Bool) {
        guard let i = store.accounts.firstIndex(where: { $0.accountUuid == uuid }) else { return }
        store.accounts[i].needsRelogin = v ? true : nil; save()
    }

    func remove(_ a: Account) {
        Log.write("removed account “\(a.name)” \(a.accountUuid ?? "-")")
        ClaudeCLI.removeSavedLogin(accountId: a.id)
        try? fm.removeItem(at: profileDir(a))
        store.accounts.removeAll { $0.id == a.id }
        if store.activeId == a.id { store.activeId = nil }
        save()
    }

    /// One-time backup of ~/.claude.json before the first CLI switch.
    func cliBackupIfNeeded() {
        guard !store.didCliBackup else { return }
        if fm.fileExists(atPath: cliJsonFile.path) {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let dir = backupsDir.appendingPathComponent("cli-original-\(f.string(from: Date()))")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.copyItem(at: cliJsonFile, to: dir.appendingPathComponent("claude.json"))
            Log.write("cli backup: \(dir.path)")
        }
        store.didCliBackup = true
        save()
    }

    /// Saves the currently signed-in Claude CLI login into whichever profile matches its accountUuid,
    /// ONLY if live `~/.claude.json` and Keychain `claudeAiOauth` belong to the same account & organization.
    @discardableResult
    func syncLiveCliToMatchingProfile() -> Account? {
        guard let uuid = ClaudeCLI.currentUuid(), let a = account(withUuid: uuid) else { return nil }
        return ClaudeCLI.snapshotLive(into: a, profileDir: profileDir(a)) ? a : nil
    }

    func cliLoginStatus(_ a: Account) -> ClaudeCLI.SavedLoginStatus {
        ClaudeCLI.savedLoginStatus(account: a, profileDir: profileDir(a))
    }

    func hasCliLogin(_ a: Account) -> Bool {
        cliLoginStatus(a).isValid
    }
}

// MARK: - Claude Code CLI auth (~/.claude.json + Keychain "Claude Code-credentials")
// Used by T3 Code and terminal `claude`. Only the account keys (`oauthAccount` in ~/.claude.json and
// `claudeAiOauth` inside Keychain "Claude Code-credentials") are swapped; shared settings and `mcpOAuth`
// tokens stay untouched. Keychain is accessed via `/usr/bin/security` so the ACL stays compatible with
// `claude` CLI without macOS prompts: stdin (`security -i`) is used for normal-sized payloads (<3500 hex
// chars, keeping tokens out of `ps`), with automatic fallback to direct `-X` when large `mcpOAuth` blobs
// exceed `security -i`'s 4096-byte line buffer.

enum ClaudeCLI {
    static let liveKeychainService = "Claude Code-credentials"
    static let keychainAccount = NSUserName()
    static func profileKeychainService(_ id: String) -> String { "ClaudeSwitcher-cli-\(id)" }

    /// Selftest hook (used only when `fakeClaude == true`) to intercept Terminal launch without opening Terminal.app.
    nonisolated(unsafe) static var testTerminalLauncher: ((Account, String, Bool) -> Bool)?

    enum ValidationResult: Equatable {
        case valid(accountUuid: String, organizationUuid: String?, email: String?)
        case invalid(reason: String)

        var isValid: Bool {
            if case .valid = self { return true }
            return false
        }

        var reason: String? {
            if case .invalid(let r) = self { return r }
            return nil
        }
    }

    enum SavedLoginStatus: Equatable {
        case valid(accountUuid: String, organizationUuid: String?, email: String?)
        case missing
        case poisoned(reason: String)

        var isValid: Bool {
            if case .valid = self { return true }
            return false
        }
    }

    enum RestoreResult: Equatable {
        case restored
        case clearedMissing
        case clearedPoisoned(reason: String)

        var isRestored: Bool {
            if case .restored = self { return true }
            return false
        }
    }

    enum SaveLiveResult: Equatable {
        case saved(accountId: String, accountName: String, accountUuid: String, organizationUuid: String?, email: String?)
        case failed(reason: String, accountMismatch: Bool)
    }

    private static let warnLock = NSLock()
    private static var lastWarnByKey: [String: String] = [:]

    private static func logWarnOnce(key: String, reason: String, message: String) {
        warnLock.lock()
        let shouldLog = lastWarnByKey[key] != reason
        if shouldLog { lastWarnByKey[key] = reason }
        warnLock.unlock()
        if shouldLog { Log.write(message) }
    }

    private static func clearWarnKey(_ key: String) {
        warnLock.lock()
        lastWarnByKey.removeValue(forKey: key)
        warnLock.unlock()
    }

    static var binaryPath: String? {
        let candidates = [
            home.appendingPathComponent(".local/bin/claude").path,
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        for c in candidates where fm.isExecutableFile(atPath: c) { return c }
        let (rc, out) = Happ.run("/usr/bin/which", ["claude"])
        let p = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return rc == 0 && !p.isEmpty && fm.isExecutableFile(atPath: p) ? p : nil
    }

    // --- Keychain helpers (fake JSON store in selftest, real macOS Keychain via /usr/bin/security otherwise)

    private static func readFakeKeychain() -> [String: String] {
        guard let url = cliKeychainFakeFile,
              let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    private static func writeFakeKeychain(_ dict: [String: String]) throws {
        guard let url = cliKeychainFakeFile else { return }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted])
        try data.write(to: url, options: .atomic)
    }

    static func readKeychain(service: String) -> String? {
        if cliKeychainFakeFile != nil { return readFakeKeychain()[service] }
        let (rc, out) = Happ.run("/usr/bin/security", ["find-generic-password", "-a", keychainAccount, "-s", service, "-w"])
        if rc == 0 {
            let trimmed = out.trimmingCharacters(in: .newlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        // Fallback without -a in case an entry was stored under another account attribute.
        let (rc2, out2) = Happ.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"])
        guard rc2 == 0 else { return nil }
        let trimmed2 = out2.trimmingCharacters(in: .newlines)
        return trimmed2.isEmpty ? nil : trimmed2
    }

    static func writeKeychain(service: String, value: String) throws {
        if cliKeychainFakeFile != nil {
            var dict = readFakeKeychain()
            dict[service] = value
            try writeFakeKeychain(dict)
            return
        }
        let hex = Data(value.utf8).map { String(format: "%02x", $0) }.joined()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if hex.count < 3500 {
            // Keep tokens out of process arguments when safely under `security -i`'s 4096-byte line buffer.
            let safeAcct = keychainAccount.replacingOccurrences(of: "\"", with: "")
            let safeSvc = service.replacingOccurrences(of: "\"", with: "")
            let script = "add-generic-password -U -a \"\(safeAcct)\" -s \"\(safeSvc)\" -X \(hex)\n"
            p.arguments = ["-i"]
            let inPipe = Pipe()
            p.standardInput = inPipe
            try p.run()
            inPipe.fileHandleForWriting.write(Data(script.utf8))
            try? inPipe.fileHandleForWriting.close()
        } else {
            // Large payloads (e.g. Claude Code-credentials with big mcpOAuth) exceed `security -i`'s 4096-byte buffer.
            p.arguments = ["add-generic-password", "-U", "-a", keychainAccount, "-s", service, "-X", hex]
            try p.run()
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw SwitchError.message(L("Keychain write failed for \(service) (code \(p.terminationStatus)).",
                                        "Не удалось записать в связку ключей \(service) (код \(p.terminationStatus))."))
        }
    }

    static func deleteKeychain(service: String) {
        if cliKeychainFakeFile != nil {
            var dict = readFakeKeychain()
            dict.removeValue(forKey: service)
            try? writeFakeKeychain(dict)
            return
        }
        _ = Happ.run("/usr/bin/security", ["delete-generic-password", "-a", keychainAccount, "-s", service])
    }

    // --- ~/.claude.json helpers

    static func readJson() -> [String: Any] {
        guard let data = try? Data(contentsOf: cliJsonFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func writeJson(_ obj: [String: Any]) throws {
        try fm.createDirectory(at: cliJsonFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: cliJsonFile, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cliJsonFile.path)
    }

    static func currentAccount() -> [String: Any]? {
        readJson()["oauthAccount"] as? [String: Any]
    }

    static func currentUuid() -> String? {
        (currentAccount()?["accountUuid"] as? String).flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    static func currentEmail() -> String? {
        (currentAccount()?["emailAddress"] as? String).flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    // --- Keychain JSON helpers (preserving mcpOAuth and other non-account keys)

    static func readLiveCredentialsDict() -> [String: Any] {
        guard let raw = readKeychain(service: liveKeychainService),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func readLiveOAuth() -> [String: Any]? {
        readLiveCredentialsDict()["claudeAiOauth"] as? [String: Any]
    }

    static func liveOAuthAccountUuid() -> String? {
        (readLiveOAuth()?["accountUuid"] as? String).flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    static func liveOAuthOrgUuid() -> String? {
        (readLiveOAuth()?["organizationUuid"] as? String).flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    static func writeLiveOAuth(_ oauth: [String: Any]?) throws {
        var dict = readLiveCredentialsDict()
        if let oauth { dict["claudeAiOauth"] = oauth }
        else { dict.removeValue(forKey: "claudeAiOauth") }
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.withoutEscapingSlashes])
        let str = String(decoding: data, as: UTF8.self)
        try writeKeychain(service: liveKeychainService, value: str)
    }

    static func writeLiveAccount(_ acct: [String: Any]?) throws {
        var obj = readJson()
        if let acct { obj["oauthAccount"] = acct }
        else { obj.removeValue(forKey: "oauthAccount") }
        try writeJson(obj)
    }

    /// Writes live `~/.claude.json` (`oauthAccount`) and Keychain (`claudeAiOauth`) as a coordinated pair.
    /// Rolls back `~/.claude.json` if writing Keychain fails so the two stores never drift apart.
    private static func writeLivePair(account acct: [String: Any], oauth: [String: Any]) throws {
        let prevAcct = currentAccount()
        try writeLiveAccount(acct)
        do {
            try writeLiveOAuth(oauth)
        } catch {
            do {
                try writeLiveAccount(prevAcct)
            } catch let rollbackErr {
                Log.write("ERROR cli writeLivePair rollback failed: \(rollbackErr.localizedDescription)")
            }
            throw error
        }
    }

    /// Safely clears live CLI auth, removing Keychain OAuth FIRST (while preserving `mcpOAuth` and
    /// unrelated `~/.claude.json` keys) so a disk failure can never leave a stale OAuth token active.
    static func clearLiveAuth() throws {
        try writeLiveOAuth(nil)
        try writeLiveAccount(nil)
    }

    // --- Validation (accountUuid + organizationUuid integrity across ~/.claude.json, Keychain and Account)

    private static func trimmedNonEmpty(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Validates that a `claudeAiOauth` Keychain dictionary matches an `oauthAccount` metadata dictionary
    /// (and optional expected `accountUuid` / `emailAddress`). Never includes secret tokens in error strings.
    static func validate(
        oauth: [String: Any],
        account acct: [String: Any],
        expectedAccountUuid: String? = nil,
        expectedEmail: String? = nil
    ) -> ValidationResult {
        guard let token = oauth["accessToken"] as? String, !token.isEmpty else {
            return .invalid(reason: "missing accessToken in claudeAiOauth")
        }
        guard let acctUuid = trimmedNonEmpty(acct["accountUuid"]) else {
            return .invalid(reason: "missing accountUuid in oauthAccount")
        }
        let acctOrg = trimmedNonEmpty(acct["organizationUuid"])
        let acctEmail = trimmedNonEmpty(acct["emailAddress"])

        if let expected = trimmedNonEmpty(expectedAccountUuid),
           acctUuid.caseInsensitiveCompare(expected) != .orderedSame {
            return .invalid(reason: "oauthAccount.accountUuid (\(acctUuid)) != expected (\(expected))")
        }

        // In Claude Code 2.1.x claudeAiOauth embeds accountUuid and organizationUuid.
        // Whenever present, both MUST be valid non-empty strings matching oauthAccount (and expectedAccountUuid).
        if oauth["accountUuid"] != nil {
            guard let oauthUuid = trimmedNonEmpty(oauth["accountUuid"]) else {
                return .invalid(reason: "malformed accountUuid in claudeAiOauth")
            }
            if oauthUuid.caseInsensitiveCompare(acctUuid) != .orderedSame {
                return .invalid(reason: "claudeAiOauth.accountUuid (\(oauthUuid)) != oauthAccount.accountUuid (\(acctUuid))")
            }
        }
        if oauth["organizationUuid"] != nil {
            guard let oauthOrg = trimmedNonEmpty(oauth["organizationUuid"]) else {
                return .invalid(reason: "malformed organizationUuid in claudeAiOauth")
            }
            guard let acctOrg else {
                return .invalid(reason: "claudeAiOauth has organizationUuid (\(oauthOrg)) but oauthAccount has none")
            }
            if oauthOrg.caseInsensitiveCompare(acctOrg) != .orderedSame {
                return .invalid(reason: "claudeAiOauth.organizationUuid (\(oauthOrg)) != oauthAccount.organizationUuid (\(acctOrg))")
            }
        }
        if let expEmail = trimmedNonEmpty(expectedEmail) {
            guard let acctEmail, acctEmail.caseInsensitiveCompare(expEmail) == .orderedSame else {
                return .invalid(reason: "oauthAccount.emailAddress (\(acctEmail ?? "none")) != expected (\(expEmail))")
            }
        }
        return .valid(accountUuid: acctUuid, organizationUuid: acctOrg, email: acctEmail)
    }

    /// Validates the live CLI login state across `~/.claude.json` and Keychain `Claude Code-credentials`.
    /// Returns `nil` when completely signed out (neither `oauthAccount` nor `claudeAiOauth` is present).
    static func liveValidation() -> ValidationResult? {
        let acct = currentAccount()
        let oauth = readLiveOAuth()
        if acct == nil && oauth == nil { return nil }
        guard let acct else {
            let oauthUuid = liveOAuthAccountUuid() ?? "unknown"
            return .invalid(reason: "live Keychain has claudeAiOauth (accountUuid=\(oauthUuid)) without ~/.claude.json oauthAccount")
        }
        guard let oauth else {
            let acctUuid = trimmedNonEmpty(acct["accountUuid"]) ?? "unknown"
            return .invalid(reason: "live ~/.claude.json has oauthAccount (\(acctUuid)) without Keychain claudeAiOauth")
        }
        return validate(oauth: oauth, account: acct)
    }

    /// Returns the live CLI `accountUuid` ONLY when both `~/.claude.json` and Keychain `claudeAiOauth` exist
    /// and pass `validate(...)`. Returns `nil` when signed out or desynchronized/poisoned.
    static func verifiedCurrentUuid() -> String? {
        if case .valid(let uuid, _, _) = liveValidation() { return uuid }
        return nil
    }

    // --- Snapshot and restore

    static func savedLoginStatus(accountId: String, profileDir: URL, expectedAccountUuid: String? = nil) -> SavedLoginStatus {
        let acctFile = profileDir.appendingPathComponent("cli-account.json")
        let hasAcctFile = fm.fileExists(atPath: acctFile.path)
        let rawOauth = readKeychain(service: profileKeychainService(accountId))

        if rawOauth == nil {
            // No Keychain token saved (even if cli-account.json remains as metadata/email hint): treat as missing.
            clearWarnKey("saved:\(accountId)")
            return .missing
        }
        guard hasAcctFile else {
            let reason = "saved Keychain token exists without cli-account.json"
            logWarnOnce(key: "saved:\(accountId)", reason: reason,
                        message: "WARN cli saved login poisoned (id=\(accountId)): \(reason)")
            return .poisoned(reason: reason)
        }
        guard let acctData = try? Data(contentsOf: acctFile),
              let acct = try? JSONSerialization.jsonObject(with: acctData) as? [String: Any] else {
            let reason = "unreadable cli-account.json"
            logWarnOnce(key: "saved:\(accountId)", reason: reason,
                        message: "WARN cli saved login poisoned (id=\(accountId)): \(reason)")
            return .poisoned(reason: reason)
        }
        guard let rawOauth,
              let oauthData = rawOauth.data(using: .utf8),
              let oauth = try? JSONSerialization.jsonObject(with: oauthData) as? [String: Any] else {
            let reason = "unreadable Keychain claudeAiOauth JSON"
            logWarnOnce(key: "saved:\(accountId)", reason: reason,
                        message: "WARN cli saved login poisoned (id=\(accountId)): \(reason)")
            return .poisoned(reason: reason)
        }
        switch validate(oauth: oauth, account: acct, expectedAccountUuid: expectedAccountUuid) {
        case .valid(let uuid, let org, let email):
            clearWarnKey("saved:\(accountId)")
            return .valid(accountUuid: uuid, organizationUuid: org, email: email)
        case .invalid(let reason):
            logWarnOnce(key: "saved:\(accountId)", reason: reason,
                        message: "WARN cli saved login poisoned (id=\(accountId)): \(reason)")
            return .poisoned(reason: reason)
        }
    }

    static func savedLoginStatus(account a: Account, profileDir: URL) -> SavedLoginStatus {
        savedLoginStatus(accountId: a.id, profileDir: profileDir, expectedAccountUuid: a.accountUuid)
    }

    static func hasSavedLogin(accountId: String, profileDir: URL, expectedAccountUuid: String? = nil) -> Bool {
        savedLoginStatus(accountId: accountId, profileDir: profileDir, expectedAccountUuid: expectedAccountUuid).isValid
    }

    static func hasSavedLogin(account a: Account, profileDir: URL) -> Bool {
        savedLoginStatus(account: a, profileDir: profileDir).isValid
    }

    @discardableResult
    static func snapshotLive(into a: Account, profileDir: URL) -> Bool {
        guard let acct = currentAccount(),
              let oauth = readLiveOAuth() else { return false }

        let validation = validate(oauth: oauth, account: acct, expectedAccountUuid: a.accountUuid)
        guard case .valid(let uuid, let org, let email) = validation else {
            let reason = validation.reason ?? "validation failed"
            logWarnOnce(key: "snapshot:\(a.id)", reason: reason,
                        message: "WARN cli snapshot refused for “\(a.name)”: \(reason)")
            return false
        }
        clearWarnKey("snapshot:\(a.id)")

        do {
            try fm.createDirectory(at: profileDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let acctData = try JSONSerialization.data(withJSONObject: acct, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            let acctFile = profileDir.appendingPathComponent("cli-account.json")
            let oauthData = try JSONSerialization.data(withJSONObject: oauth, options: [.sortedKeys, .withoutEscapingSlashes])
            let oauthStr = String(decoding: oauthData, as: UTF8.self)

            let existingAcct = try? Data(contentsOf: acctFile)
            let existingOauth = readKeychain(service: profileKeychainService(a.id))
            // Skip redundant disk/Keychain writes and log spam when nothing changed (e.g. menu open).
            if existingAcct == acctData && existingOauth == oauthStr { return true }

            var acctWritten = false
            if existingAcct != acctData {
                try acctData.write(to: acctFile, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: acctFile.path)
                acctWritten = true
            }
            if existingOauth != oauthStr {
                do {
                    try writeKeychain(service: profileKeychainService(a.id), value: oauthStr)
                } catch {
                    if acctWritten {
                        if let existingAcct {
                            try? existingAcct.write(to: acctFile, options: .atomic)
                        } else {
                            try? fm.removeItem(at: acctFile)
                        }
                    }
                    throw error
                }
            }
            clearWarnKey("saved:\(a.id)")
            Log.write("cli snapshot “\(a.name)” uuid=\(uuid) org=\(org ?? "-") email=\(email ?? "-")")
            return true
        } catch {
            Log.write("ERROR cli snapshot “\(a.name)”: \(error.localizedDescription)")
            return false
        }
    }

    /// Strict save used by `ClaudeSwitcher cli-save [--account-id <id>] [--clear-on-mismatch]`.
    /// Validates live `~/.claude.json` + Keychain `claudeAiOauth` and optionally enforces an exact target profile.
    static func saveLive(
        expectedTarget: Account?,
        expectedEmail: String? = nil,
        clearLiveOnMismatch: Bool = false,
        in profiles: Profiles
    ) -> SaveLiveResult {
        guard let acct = currentAccount(), let oauth = readLiveOAuth() else {
            let reason = liveValidation()?.reason ?? "no live Claude CLI login found (missing oauthAccount or Keychain claudeAiOauth)"
            Log.write("ERROR cli-save refused: \(reason)")
            return .failed(reason: reason, accountMismatch: false)
        }

        let target: Account
        let enforcedEmail: String?
        if let expectedTarget {
            target = expectedTarget
            if let exp = trimmedNonEmpty(expectedEmail) {
                enforcedEmail = exp
            } else if trimmedNonEmpty(expectedTarget.accountUuid) == nil {
                enforcedEmail = emailHint(for: expectedTarget, profileDir: profiles.profileDir(expectedTarget))
            } else {
                enforcedEmail = nil
            }
        } else {
            guard let liveUuid = trimmedNonEmpty(acct["accountUuid"]),
                  let matched = profiles.account(withUuid: liveUuid) else {
                let liveUuid = trimmedNonEmpty(acct["accountUuid"]) ?? "none"
                let liveEmail = trimmedNonEmpty(acct["emailAddress"]) ?? "-"
                let reason = "no saved Claude Switcher profile matches live CLI account (uuid=\(liveUuid), email=\(liveEmail))"
                Log.write("ERROR cli-save refused: \(reason)")
                return .failed(reason: reason, accountMismatch: true)
            }
            target = matched
            enforcedEmail = trimmedNonEmpty(expectedEmail)
        }

        let validation = validate(
            oauth: oauth,
            account: acct,
            expectedAccountUuid: target.accountUuid,
            expectedEmail: enforcedEmail
        )
        guard case .valid(let uuid, let org, let email) = validation else {
            let reason = validation.reason ?? "validation failed"
            let liveEmail = trimmedNonEmpty(acct["emailAddress"]) ?? "-"
            let liveUuid = trimmedNonEmpty(acct["accountUuid"]) ?? "-"
            let isMismatch = expectedTarget != nil && (
                (trimmedNonEmpty(target.accountUuid).map { $0.caseInsensitiveCompare(liveUuid) != .orderedSame } ?? false)
                || (enforcedEmail.map { $0.caseInsensitiveCompare(liveEmail) != .orderedSame } ?? false)
            )
            Log.write("ERROR cli-save refused for “\(target.name)”: \(reason) (live email=\(liveEmail), uuid=\(liveUuid))")
            if clearLiveOnMismatch {
                do {
                    try clearLiveAuth()
                    Log.write("cli-save: cleared mismatched/invalid live CLI auth for safety")
                } catch {
                    Log.write("ERROR cli-save: failed to clear mismatched live CLI auth: \(error.localizedDescription)")
                }
            }
            return .failed(reason: reason, accountMismatch: isMismatch)
        }

        guard snapshotLive(into: target, profileDir: profiles.profileDir(target)) else {
            return .failed(reason: "failed to write CLI profile for “\(target.name)” (check switcher.log)", accountMismatch: false)
        }
        return .saved(accountId: target.id, accountName: target.name, accountUuid: uuid, organizationUuid: org, email: email)
    }

    /// Restores the saved CLI login for the account ONLY after strict accountUuid + organizationUuid validation.
    /// If nil, unsaved, or poisoned, safely clears live CLI OAuth (preserving `mcpOAuth`) without writing any token.
    @discardableResult
    static func restoreDetailed(account a: Account?, profileDir: URL?) throws -> RestoreResult {
        if let a, let profileDir {
            let status = savedLoginStatus(account: a, profileDir: profileDir)
            switch status {
            case .valid(let uuid, let org, let email):
                let acctFile = profileDir.appendingPathComponent("cli-account.json")
                if let acctData = try? Data(contentsOf: acctFile),
                   let acct = try? JSONSerialization.jsonObject(with: acctData) as? [String: Any],
                   let raw = readKeychain(service: profileKeychainService(a.id)),
                   let oauthData = raw.data(using: .utf8),
                   let oauth = try? JSONSerialization.jsonObject(with: oauthData) as? [String: Any] {
                    try writeLivePair(account: acct, oauth: oauth)
                    // Post-write read-back verification: ensure live Keychain + ~/.claude.json landed on this exact account/org.
                    guard case .valid(let liveUuid, let liveOrg, _) = liveValidation(),
                          liveUuid.caseInsensitiveCompare(uuid) == .orderedSame,
                          (org == nil || liveOrg?.caseInsensitiveCompare(org!) == .orderedSame) else {
                        let reason = liveValidation()?.reason ?? "post-write read-back mismatch"
                        try? clearLiveAuth()
                        Log.write("ERROR cli restore post-write verification failed for “\(a.name)”: \(reason); cleared live CLI auth")
                        throw SwitchError.message(L("CLI credentials did not land cleanly for “\(a.name)” (\(reason)).",
                                                    "Токен CLI не прошёл проверку после записи для «\(a.name)» (\(reason))."))
                    }
                    // usage/core.py (cli_switch_timeline) parses "cli restore done:" and "uuid=".
                    Log.write("cli restore done: uuid=\(uuid) org=\(org ?? "-") email=\(email ?? "-") account=“\(a.name)”")
                    return .restored
                }
                try clearLiveAuth()
                Log.write("ERROR cli restore REFUSED poisoned profile for “\(a.name)”: vanished during read; cleared live CLI auth")
                return .clearedPoisoned(reason: "saved profile could not be read consistently")
            case .poisoned(let reason):
                try clearLiveAuth()
                Log.write("ERROR cli restore REFUSED poisoned profile for “\(a.name)”: \(reason); cleared live CLI auth")
                return .clearedPoisoned(reason: reason)
            case .missing:
                break
            }
        }
        try clearLiveAuth()
        Log.write("cli restore cleared (\(a.map { "no saved CLI login for “\($0.name)”" } ?? "empty login"))")
        return .clearedMissing
    }

    /// Backwards-compatible wrapper returning true iff a validated saved CLI login was restored.
    @discardableResult
    static func restore(account a: Account?, profileDir: URL?) throws -> Bool {
        try restoreDetailed(account: a, profileDir: profileDir).isRestored
    }

    /// Puts the saved CLI login back when the CLI has no token at all. "Sign in to a new account" clears it, and
    /// signing back in to a known account in Claude Desktop does not bring it back by itself, so Claude Code and
    /// T3 Code stayed signed out. A live token, even another account's, is never touched.
    @discardableResult
    static func restoreIfSignedOut(account a: Account, profileDir: URL) throws -> Bool {
        guard readLiveOAuth() == nil,
              case .valid = savedLoginStatus(account: a, profileDir: profileDir) else { return false }
        return try restoreDetailed(account: a, profileDir: profileDir).isRestored
    }

    static func removeSavedLogin(accountId: String) {
        deleteKeychain(service: profileKeychainService(accountId))
        clearWarnKey("saved:\(accountId)")
        clearWarnKey("snapshot:\(accountId)")
    }

    static func emailHint(for a: Account, profileDir: URL? = nil) -> String? {
        if let profileDir {
            let acctFile = profileDir.appendingPathComponent("cli-account.json")
            if let data = try? Data(contentsOf: acctFile),
               let acct = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let email = trimmedNonEmpty(acct["emailAddress"]) {
                if let expected = trimmedNonEmpty(a.accountUuid),
                   let acctUuid = trimmedNonEmpty(acct["accountUuid"]),
                   acctUuid.caseInsensitiveCompare(expected) == .orderedSame {
                    return email
                }
                if trimmedNonEmpty(a.accountUuid) == nil { return email }
            }
        }
        guard let first = a.name.split(whereSeparator: { $0.isWhitespace }).first, first.contains("@") else { return nil }
        return String(first)
    }

    static func buildTerminalLoginScript(
        for target: Account,
        profileDir: URL? = nil,
        claudeBin: String,
        switcherBin: String,
        relaunchT3: Bool
    ) -> String {
        let email = emailHint(for: target, profileDir: profileDir)
        func shQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let emailFlag = email.map { " --email \(shQuote($0))" } ?? ""
        let relaunchLine = relaunchT3 ? "\n    env -u ELECTRON_RUN_AS_NODE \(shQuote(switcherBin)) launch-t3 >/dev/null 2>&1 || true" : ""
        let vpnLabel = target.useHapp == true ? " (via ClaudeVPN)" : " (direct, no VPN)"
        let safeName = target.name.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "$", with: "")
        return """
        #!/bin/zsh
        clear
        echo "======================================================"
        echo "  Claude Code CLI / T3 Code sign-in:"
        echo "  \(safeName)\(vpnLabel)"
        echo "======================================================"
        echo ""
        export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
        if ! \(shQuote(switcherBin)) ensure-vpn --account-id \(shQuote(target.id)); then
          echo ""
          echo "✗ Network / ClaudeVPN check failed for \(safeName). Sign-in aborted before opening browser."
          rm -f "$0"
          exit 1
        fi
        echo ""
        \(shQuote(claudeBin)) auth login --claudeai\(emailFlag)
        rc=$?
        echo ""
        if [ $rc -eq 0 ]; then
          if \(shQuote(switcherBin)) cli-save --account-id \(shQuote(target.id)) --clear-on-mismatch; then\(relaunchLine)
            echo ""
            echo "✓ Done! Login saved to Claude Switcher. You can close this window."
          else
            echo ""
            echo "✗ Sign-in was NOT saved because the authenticated account did not match \(safeName)."
            echo "  Make sure you sign in with the right browser account and try again."
          fi
        else
          echo "✗ Sign-in did not finish (exit $rc)."\(relaunchLine)
        fi
        rm -f "$0"
        """
    }

    /// Opens Terminal.app with an interactive `claude auth login` command that verifies VPN state first,
    /// saves the token strictly via `ClaudeSwitcher cli-save --account-id <id> --clear-on-mismatch`,
    /// and optionally relaunches T3 Code once sign-in succeeds. Never blocks the menu bar UI.
    @discardableResult
    static func launchTerminalLogin(for target: Account, profileDir: URL? = nil, relaunchT3: Bool) -> Bool {
        let switcherBin = Bundle.main.executablePath ?? CommandLine.arguments[0]
        if fakeClaude, let hook = testTerminalLauncher {
            let script = buildTerminalLoginScript(for: target, profileDir: profileDir, claudeBin: binaryPath ?? "/usr/local/bin/claude", switcherBin: switcherBin, relaunchT3: relaunchT3)
            return hook(target, script, relaunchT3)
        }
        guard let bin = binaryPath else {
            Log.write("ERROR cli login: claude binary not found")
            return false
        }
        let email = emailHint(for: target, profileDir: profileDir)
        let script = buildTerminalLoginScript(for: target, profileDir: profileDir, claudeBin: bin, switcherBin: switcherBin, relaunchT3: relaunchT3)
        let tmpDirPath = fm.fileExists(atPath: NSTemporaryDirectory()) ? NSTemporaryDirectory() : "/tmp"
        let tmp = URL(fileURLWithPath: tmpDirPath).appendingPathComponent("claude-cli-login-\(UUID().uuidString.prefix(8)).command")
        do {
            try script.write(to: tmp, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-a", "Terminal", tmp.path]
            try p.run()
            Log.write("cli login: opened Terminal for “\(target.name)” (vpn=\(target.useHapp == true), email hint: \(email ?? "-"))")
            return true
        } catch {
            Log.write("ERROR cli login: could not open Terminal: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Imposter-safe app launching (shared by Claude Desktop and T3 Code)
// macOS LaunchServices can file helper/child processes spawned inside an app (e.g. Playwright's
// chrome-headless-shell or osascript) under the parent app's bundle ID. If such a process outlives the
// real app as a foreground NSRunningApplication, plain `openApplication` / `open -a` / `open -b` merely
// focuses the ghost process instead of launching the real app. We classify every live instance, safely
// terminate strictly-verified orphaned headless ghosts (so they don't hijack Dock/Cmd+Tab), and bypass
// any remaining non-main imposters with `createsNewApplicationInstance = true` / `open -n -a`.

enum AppLaunch {
    struct InstanceInfo: Equatable {
        let pid: pid_t
        let bundleID: String
        let executablePath: String?
        let bundlePath: String?
        let mainExecutablePath: String?
        let isTerminated: Bool
        let activationPolicy: NSApplication.ActivationPolicy
        let ppid: pid_t?
        let uid: uid_t?
        let commandLine: String?
        let visibleWindowCount: Int?
    }

    enum InstanceRole: Equatable {
        case main
        case reapableOrphanHeadless
        case imposter
    }

    enum LaunchPlan: Equatable {
        case activateExisting(pid: pid_t)
        case launch(newInstance: Bool, reapPids: [pid_t], imposterPids: [pid_t])
    }

    struct Hooks {
        let snapshot: @MainActor () -> [InstanceInfo]
        let activate: @MainActor (pid_t) -> Void
        let reap: @MainActor (InstanceInfo) async -> Bool
        let open: @MainActor (_ newInstance: Bool) async throws -> pid_t?
        let openFallback: @MainActor (_ newInstance: Bool) -> Void
        let sleep: @MainActor (_ nanoseconds: UInt64) async -> Void
    }

    static func procMeta(_ pid: pid_t) -> (ppid: pid_t, uid: uid_t)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return (info.kp_eproc.e_ppid, info.kp_eproc.e_ucred.cr_uid)
    }

    static func commandLine(_ pid: pid_t) -> String? {
        let (rc, out) = Happ.run("/bin/ps", ["-p", String(pid), "-o", "command="])
        guard rc == 0 else { return nil }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Count of normal-layer (layer 0) non-empty windows owned by `pid` across all spaces (including minimized).
    static func layerZeroWindowCount(_ pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return -1
        }
        var count = 0
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            if let bounds = w[kCGWindowBounds as String] as? [String: Any],
               let bw = bounds["Width"] as? Double, let bh = bounds["Height"] as? Double,
               bw <= 0 || bh <= 0 { continue }
            count += 1
        }
        return count
    }

    static func isHeadlessBrowser(executablePath: String, commandLine: String?) -> Bool {
        let lowerExe = executablePath.lowercased()
        let base = URL(fileURLWithPath: lowerExe).lastPathComponent
        if base == "chrome-headless-shell" || base == "headless_shell" { return true }
        if lowerExe.contains("/ms-playwright/") && (base.contains("headless") || base.contains("chrom")) { return true }
        if let cmd = commandLine?.lowercased(), cmd.contains("--headless"),
           (lowerExe.contains("chrom") || lowerExe.contains("playwright") || lowerExe.contains("puppeteer")) {
            return true
        }
        return false
    }

    static func isInsideBundle(executablePath: String, bundlePath: String?) -> Bool {
        guard let bundlePath, !bundlePath.isEmpty else { return false }
        let prefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
        return executablePath.hasPrefix(prefix)
    }

    static func classify(_ info: InstanceInfo, expectedBundleID: String, currentUID: uid_t, excludedCmdSubstrings: [String] = []) -> InstanceRole {
        guard !info.isTerminated, info.bundleID == expectedBundleID else { return .imposter }
        if let exe = info.executablePath, let main = info.mainExecutablePath, exe == main,
           info.activationPolicy != .prohibited {
            let cmd = info.commandLine ?? ""
            if !excludedCmdSubstrings.contains(where: { cmd.contains($0) }) {
                return .main
            }
        }
        if info.activationPolicy == .regular,
           info.ppid == 1,
           info.uid == currentUID,
           info.visibleWindowCount == 0,
           let exe = info.executablePath,
           !isInsideBundle(executablePath: exe, bundlePath: info.bundlePath),
           isHeadlessBrowser(executablePath: exe, commandLine: info.commandLine) {
            return .reapableOrphanHeadless
        }
        return .imposter
    }

    static func planLaunch(instances: [InstanceInfo], expectedBundleID: String, currentUID: uid_t, excludedCmdSubstrings: [String] = []) -> LaunchPlan {
        let live = instances.filter { !$0.isTerminated && $0.bundleID == expectedBundleID }
        var reapPids: [pid_t] = []
        var imposterPids: [pid_t] = []
        for inst in live {
            switch classify(inst, expectedBundleID: expectedBundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings) {
            case .main:
                return .activateExisting(pid: inst.pid)
            case .reapableOrphanHeadless:
                reapPids.append(inst.pid)
            case .imposter:
                imposterPids.append(inst.pid)
            }
        }
        return .launch(newInstance: !imposterPids.isEmpty, reapPids: reapPids, imposterPids: imposterPids)
    }

    static func snapshotLive(bundleID: String, excludedCmdSubstrings: [String] = []) -> [InstanceInfo] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap { app in
            guard !app.isTerminated else { return nil }
            let pid = app.processIdentifier
            let exe = app.executableURL?.resolvingSymlinksInPath().path
            let bundlePath = app.bundleURL?.resolvingSymlinksInPath().path
            let mainExe = app.bundleURL.flatMap { Bundle(url: $0)?.executableURL }?.resolvingSymlinksInPath().path
            let isSameExe = (exe != nil && exe == mainExe)
            // Only query proc/window/cmdline when needed (non-main imposters, or main with excluded substrings).
            let needCmd = !isSameExe || !excludedCmdSubstrings.isEmpty
            let meta = isSameExe ? nil : procMeta(pid)
            let windows = isSameExe ? nil : layerZeroWindowCount(pid)
            let cmd = needCmd ? commandLine(pid) : nil
            return InstanceInfo(
                pid: pid,
                bundleID: app.bundleIdentifier ?? "",
                executablePath: exe,
                bundlePath: bundlePath,
                mainExecutablePath: mainExe,
                isTerminated: app.isTerminated,
                activationPolicy: app.activationPolicy,
                ppid: meta?.ppid,
                uid: meta?.uid,
                commandLine: cmd,
                visibleWindowCount: windows
            )
        }
    }

    @MainActor
    static func reapOrphanLive(_ inst: InstanceInfo, expectedBundleID: String, label: String) async -> Bool {
        let myUID = getuid()
        // Re-verify ownership and identity right before sending SIGTERM.
        guard let liveApp = NSRunningApplication(processIdentifier: inst.pid),
              !liveApp.isTerminated,
              liveApp.bundleIdentifier == expectedBundleID,
              liveApp.activationPolicy == .regular,
              liveApp.executableURL?.resolvingSymlinksInPath().path == inst.executablePath,
              let meta = procMeta(inst.pid), meta.ppid == 1, meta.uid == myUID,
              layerZeroWindowCount(inst.pid) == 0 else {
            return false
        }
        let exeName = inst.executablePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "?"
        Log.write("launch: terminating orphaned headless \(label) imposter (pid \(inst.pid), \(exeName), ppid=1, windows=0)")
        _ = Darwin.kill(inst.pid, SIGTERM)
        for _ in 0..<15 {
            if liveApp.isTerminated || procMeta(inst.pid) == nil {
                Log.write("launch: orphaned headless \(label) imposter (pid \(inst.pid)) exited")
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        Log.write("launch: orphaned headless \(label) imposter (pid \(inst.pid)) still running after SIGTERM; will bypass with createsNewApplicationInstance")
        return false
    }

    @MainActor
    static func runLaunchLoop(
        label: String,
        bundleID: String,
        currentUID: uid_t = getuid(),
        excludedCmdSubstrings: [String] = [],
        canRetry: @escaping @MainActor () -> Bool = { true },
        onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil,
        settleNanos: UInt64 = 1_000_000_000,
        hooks: Hooks
    ) async -> pid_t? {
        for attempt in 1...3 {
            guard !Task.isCancelled, canRetry() else { return nil }
            let initial = hooks.snapshot()
            let initialPlan = planLaunch(instances: initial, expectedBundleID: bundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings)
            switch initialPlan {
            case .activateExisting(let pid):
                hooks.activate(pid)
                onConfirmedPid?(pid)
                Log.write("launch: \(label) already running (pid \(pid)), activated")
                return pid
            case .launch(_, let reapPids, _):
                for pid in reapPids {
                    guard !Task.isCancelled, canRetry() else { return nil }
                    if let inst = initial.first(where: { $0.pid == pid }) {
                        _ = await hooks.reap(inst)
                    }
                }
            }

            guard !Task.isCancelled, canRetry() else { return nil }
            // Re-snapshot right before launching so we never spawn a duplicate if the real app appeared.
            let preLaunch = hooks.snapshot()
            let prePlan = planLaunch(instances: preLaunch, expectedBundleID: bundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings)
            let useNewInstance: Bool
            switch prePlan {
            case .activateExisting(let pid):
                hooks.activate(pid)
                onConfirmedPid?(pid)
                Log.write("launch: \(label) already running (pid \(pid)), activated")
                return pid
            case .launch(let needNew, let stillReapable, let imposters):
                let allRemaining = stillReapable + imposters
                useNewInstance = needNew || !allRemaining.isEmpty || attempt > 1
                if !allRemaining.isEmpty {
                    let desc = allRemaining.map { pid -> String in
                        let exe = preLaunch.first(where: { $0.pid == pid })?.executablePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "?"
                        return "\(pid)(\(exe))"
                    }.joined(separator: ", ")
                    Log.write("launch: non-main \(label) imposter(s) present [\(desc)]; using createsNewApplicationInstance=true")
                }
            }

            do {
                let returnedPid = try await hooks.open(useNewInstance)
                await hooks.sleep(settleNanos)
                guard !Task.isCancelled, canRetry() else { return nil }
                let after = hooks.snapshot()
                let mains = after.filter {
                    classify($0, expectedBundleID: bundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings) == .main
                }
                if let confirmed = mains.first(where: { $0.pid == returnedPid }) ?? mains.first {
                    onConfirmedPid?(confirmed.pid)
                    Log.write("launch: \(label) launched (pid \(confirmed.pid), attempt \(attempt))")
                    return confirmed.pid
                }
                if let returnedPid, let nonMain = after.first(where: { $0.pid == returnedPid }) {
                    let exe = nonMain.executablePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "?"
                    Log.write("launch: \(label) openApplication returned non-main imposter (pid \(returnedPid), \(exe), attempt \(attempt)); retrying")
                } else {
                    Log.write("launch: \(label) exited right after launch (attempt \(attempt)), retrying")
                }
            } catch {
                Log.write("launch: \(label) openApplication attempt \(attempt) failed: \(error.localizedDescription)")
                guard !Task.isCancelled, canRetry() else { return nil }
                let beforeFallback = hooks.snapshot()
                if case .activateExisting(let pid) = planLaunch(instances: beforeFallback, expectedBundleID: bundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings) {
                    hooks.activate(pid)
                    onConfirmedPid?(pid)
                    Log.write("launch: \(label) already running (pid \(pid)), activated")
                    return pid
                }
                hooks.openFallback(useNewInstance)
                await hooks.sleep(settleNanos)
                guard !Task.isCancelled, canRetry() else { return nil }
                let afterFallback = hooks.snapshot()
                if case .activateExisting(let pid) = planLaunch(instances: afterFallback, expectedBundleID: bundleID, currentUID: currentUID, excludedCmdSubstrings: excludedCmdSubstrings) {
                    onConfirmedPid?(pid)
                    Log.write("launch: \(label) running via open fallback (pid \(pid))")
                    return pid
                }
            }
        }
        if !Task.isCancelled { Log.write("ERROR launch: \(label) did not start after 3 attempts") }
        return nil
    }

    @MainActor
    static func launchLive(
        label: String,
        bundleID: String,
        appURL: URL,
        excludedCmdSubstrings: [String] = [],
        canRetry: @escaping @MainActor () -> Bool = { true },
        onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil
    ) async -> pid_t? {
        let hooks = Hooks(
            snapshot: { snapshotLive(bundleID: bundleID, excludedCmdSubstrings: excludedCmdSubstrings) },
            activate: { pid in NSRunningApplication(processIdentifier: pid)?.activate() },
            reap: { inst in await reapOrphanLive(inst, expectedBundleID: bundleID, label: label) },
            open: { newInstance in
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                cfg.createsNewApplicationInstance = newInstance
                let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
                return app.processIdentifier
            },
            openFallback: { newInstance in
                let args = newInstance ? ["-n", "-a", appURL.path] : ["-a", appURL.path]
                _ = Happ.run("/usr/bin/open", args)
            },
            sleep: { ns in try? await Task.sleep(nanoseconds: ns) }
        )
        return await runLaunchLoop(
            label: label,
            bundleID: bundleID,
            excludedCmdSubstrings: excludedCmdSubstrings,
            canRetry: canRetry,
            onConfirmedPid: onConfirmedPid,
            hooks: hooks
        )
    }
}

// MARK: - Controlling the Claude app

/// Self-test: the real Claude is not touched (CLAUDE_SWITCHER_FAKE_CLAUDE=1).
let fakeClaude = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_FAKE_CLAUDE"] != nil

enum Claude {
    static var running: NSRunningApplication? {
        if fakeClaude { return nil }
        return realRunning
    }
    static var realRunning: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first { !$0.isTerminated && isMainProcess($0) }
    }

    /// Whether this is the real Claude. macOS also files other programs launched from its sessions under the Claude id
    /// (for example, /usr/bin/osascript showing a notification), so we compare the executable itself.
    static func isMainProcess(_ app: NSRunningApplication) -> Bool {
        guard app.bundleIdentifier == claudeBundleID,
              app.activationPolicy != .prohibited,
              let exe = app.executableURL,
              let main = app.bundleURL.flatMap({ Bundle(url: $0)?.executableURL }) else { return false }
        return exe.resolvingSymlinksInPath().path == main.resolvingSymlinksInPath().path
    }

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID)
            ?? (fm.fileExists(atPath: "/Applications/Claude.app") ? URL(fileURLWithPath: "/Applications/Claude.app") : nil)
    }

    /// Quits Claude and waits; if it did not quit, asks about force-quitting.
    @MainActor
    static func quit() async -> Bool {
        guard let app = running else { Log.write("quit: Claude is not running"); return true }
        Log.write("quit: quitting Claude (pid \(app.processIdentifier))")
        app.terminate()
        for _ in 0..<300 {                      // up to 30 seconds (100ms poll)
            if app.isTerminated || running == nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let still = running {
            let alert = NSAlert()
            alert.messageText = L("Claude did not quit", "Claude не закрылся")
            alert.informativeText = L("It may be waiting for an answer in one of its windows. Force quit it?",
                                      "Возможно, он ждёт ответа в своём окне. Закрыть принудительно?")
            alert.addButton(withTitle: L("Force quit", "Закрыть принудительно"))
            alert.addButton(withTitle: L("Cancel", "Отмена"))
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { Log.write("quit: cancelled"); return false }
            Log.write("quit: forced")
            still.forceTerminate()
            for _ in 0..<40 where running != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        // Wait for Electron helpers to flush LevelDB and exit (capped at 1.0s), then short 150ms settle.
        for _ in 0..<10 {
            let (rc, _) = Happ.run("/usr/bin/pgrep", ["-f", "Claude\\.app/Contents/Frameworks/Claude Helper"])
            if rc != 0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        Log.write("quit: \(running == nil ? "Claude closed" : "Claude still running")")
        return running == nil
    }

    @MainActor private static var launchTask: Task<pid_t?, Never>?

    @MainActor
    @discardableResult
    static func launchAndWait(onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil) async -> pid_t? {
        if fakeClaude { Log.write("launch: (self-test) Claude would be launched"); return nil }
        guard let url = appURL else { Log.write("launch: Claude.app not found"); return nil }
        launchTask?.cancel()
        Log.write("launch: launching Claude (\(url.path))")
        let task = Task { @MainActor in
            await AppLaunch.launchLive(label: "Claude", bundleID: claudeBundleID, appURL: url, onConfirmedPid: onConfirmedPid)
        }
        launchTask = task
        return await task.value
    }

    @MainActor
    static func launch(onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil) {
        if fakeClaude { Log.write("launch: (self-test) Claude would be launched"); return }
        guard let url = appURL else { Log.write("launch: Claude.app not found"); return }
        launchTask?.cancel()
        Log.write("launch: launching Claude (\(url.path))")
        launchTask = Task { @MainActor in
            await AppLaunch.launchLive(label: "Claude", bundleID: claudeBundleID, appURL: url, onConfirmedPid: onConfirmedPid)
        }
    }
}

// MARK: - Controlling T3 Code

enum T3Code {
    struct ActiveRun {
        let threadId: String
        let title: String
        let provider: String
        let status: String
    }

    /// Selftest hooks (used only when `fakeClaude == true`) so codex-selftest exercises the real quit -> promote -> launch flow.
    struct TestController {
        var isRunning: () -> Bool
        var quit: () async -> Bool
        var launch: () async -> pid_t?
    }
    nonisolated(unsafe) static var testController: TestController?

    static let excludedCmdSubstrings = ["apps/server/dist/bin.mjs", "acp-mcp-"]

    @MainActor private static var launchTask: Task<pid_t?, Never>?

    static var isRunningNow: Bool {
        if fakeClaude { return testController?.isRunning() ?? false }
        return realRunning != nil
    }

    static var running: NSRunningApplication? {
        if fakeClaude { return nil }
        return realRunning
    }
    static var realRunning: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: t3BundleID).first { !$0.isTerminated && isMainProcess($0) }
    }

    static func isMainProcess(_ app: NSRunningApplication) -> Bool {
        guard app.bundleIdentifier == t3BundleID,
              app.activationPolicy != .prohibited,
              let exe = app.executableURL,
              let main = app.bundleURL.flatMap({ Bundle(url: $0)?.executableURL }) else { return false }
        guard exe.resolvingSymlinksInPath().path == main.resolvingSymlinksInPath().path else { return false }
        if let cmd = AppLaunch.commandLine(app.processIdentifier),
           excludedCmdSubstrings.contains(where: { cmd.contains($0) }) {
            return false
        }
        return true
    }

    /// True if T3 Code's own embedded backend server (`apps/server/dist/bin.mjs`, excluding agent `acp-mcp-*` helpers) is running.
    static func isOwnServerRunning() -> Bool {
        let (rc, out) = Happ.run("/bin/ps", ["-axo", "command="])
        guard rc == 0 else { return false }
        let mainExe = appURL.flatMap { Bundle(url: $0)?.executableURL }?.resolvingSymlinksInPath().path
        for line in out.split(separator: "\n") {
            if line.contains("acp-mcp-") { continue }
            if line.contains("apps/server/dist/bin.mjs") { return true }
            if let mainExe, line.contains(mainExe) { return true }
            if line.contains("T3 Code (Beta).app/Contents/MacOS/T3 Code") { return true }
        }
        return false
    }

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: t3BundleID)
            ?? (fm.fileExists(atPath: "/Applications/T3 Code (Beta).app") ? URL(fileURLWithPath: "/Applications/T3 Code (Beta).app") : nil)
    }

    /// Reads T3 Code's SQLite database read-only to see if any threads are currently generating or queued.
    static func activeRuns() -> [ActiveRun] {
        guard fm.fileExists(atPath: t3StateDB.path) else { return [] }
        var db: OpaquePointer?
        let encoded = t3StateDB.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? t3StateDB.path
        let uri = "file:\(encoded)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        var seen = Set<String>()
        var result: [ActiveRun] = []

        func runQuery(_ sql: String) {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                func col(_ i: Int32) -> String {
                    sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
                }
                let tid = col(0)
                guard !tid.isEmpty, !seen.contains(tid) else { continue }
                seen.insert(tid)
                result.append(ActiveRun(threadId: tid, title: col(3), provider: col(1), status: col(2)))
            }
        }

        runQuery("""
            SELECT r.thread_id, COALESCE(r.provider, ''), r.status, COALESCE(t.title, '')
            FROM orchestration_v2_projection_runs r
            LEFT JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
            WHERE r.status IN ('running', 'starting', 'preparing', 'queued', 'waiting')
              AND COALESCE(t.deleted_at, '') = '' AND COALESCE(t.archived_at, '') = ''
            """)
        runQuery("""
            SELECT s.thread_id, COALESCE(s.provider_name, ''), COALESCE(s.status, ''), COALESCE(t.title, '')
            FROM projection_thread_sessions s
            LEFT JOIN projection_threads t ON t.thread_id = s.thread_id
            WHERE (s.active_turn_id IS NOT NULL OR s.status IN ('running', 'starting', 'preparing', 'working'))
              AND COALESCE(t.deleted_at, '') = '' AND COALESCE(t.archived_at, '') = ''
            """)
        return result
    }

    @MainActor
    static func quit() async -> Bool {
        launchTask?.cancel()
        launchTask = nil
        if fakeClaude, let tc = testController { return await tc.quit() }
        if let app = running {
            Log.write("quit: quitting T3 Code (pid \(app.processIdentifier))")
            app.terminate()
            for _ in 0..<150 {                      // up to 15 seconds (100ms poll)
                if app.isTerminated || running == nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if let still = running {
                let alert = NSAlert()
                alert.messageText = L("T3 Code did not quit", "T3 Code не закрылся")
                alert.informativeText = L("It may be finishing a turn or waiting for confirmation. Force quit it?",
                                          "Возможно, он завершает задачу или ждёт подтверждения. Закрыть принудительно?")
                alert.addButton(withTitle: L("Force quit", "Закрыть принудительно"))
                alert.addButton(withTitle: L("Cancel", "Отмена"))
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { Log.write("quit: T3 Code cancelled"); return false }
                Log.write("quit: T3 Code forced")
                still.forceTerminate()
                for _ in 0..<40 where running != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            }
        } else {
            Log.write("quit: T3 Code is not running")
        }
        // Wait briefly for T3 Code's own backend server (ignoring agent acp-mcp-* processes) to exit.
        if !fakeClaude {
            for _ in 0..<25 {
                if !isOwnServerRunning() { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if isOwnServerRunning() {
                Log.write("quit: WARNING T3 Code backend server still running after 2.5s")
            }
        }
        Log.write("quit: \(running == nil ? "T3 Code closed" : "T3 Code still running")")
        return running == nil
    }

    @MainActor
    @discardableResult
    static func launchAndWait(canRetry: @escaping @MainActor () -> Bool = { true }, onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil) async -> pid_t? {
        if fakeClaude {
            if let tc = testController {
                let pid = await tc.launch()
                if let pid { onConfirmedPid?(pid) }
                return pid
            }
            Log.write("launch: (self-test) T3 Code would be launched")
            return nil
        }
        guard let url = appURL else { Log.write("launch: T3 Code.app not found"); return nil }
        launchTask?.cancel()
        Log.write("launch: launching T3 Code (\(url.path))")
        let task = Task { @MainActor in
            await AppLaunch.launchLive(
                label: "T3 Code",
                bundleID: t3BundleID,
                appURL: url,
                excludedCmdSubstrings: excludedCmdSubstrings,
                canRetry: canRetry,
                onConfirmedPid: onConfirmedPid
            )
        }
        launchTask = task
        return await task.value
    }

    @MainActor
    static func launch(canRetry: @escaping @MainActor () -> Bool = { true }, onConfirmedPid: (@MainActor (pid_t) -> Void)? = nil) {
        if fakeClaude {
            if let tc = testController {
                launchTask?.cancel()
                launchTask = Task { @MainActor in
                    let pid = await tc.launch()
                    if let pid { onConfirmedPid?(pid) }
                    return pid
                }
                return
            }
            Log.write("launch: (self-test) T3 Code would be launched")
            return
        }
        guard let url = appURL else { Log.write("launch: T3 Code.app not found"); return }
        launchTask?.cancel()
        Log.write("launch: launching T3 Code (\(url.path))")
        launchTask = Task { @MainActor in
            await AppLaunch.launchLive(
                label: "T3 Code",
                bundleID: t3BundleID,
                appURL: url,
                excludedCmdSubstrings: excludedCmdSubstrings,
                canRetry: canRetry,
                onConfirmedPid: onConfirmedPid
            )
        }
    }
}

// MARK: - VPN (ClaudeVPN: open-source xray-core + sing-box split-tunnel)
// Managed by root-owned /usr/local/libexec/claude-vpn/ctl via passwordless sudoers rule.
// Connected = default route goes through utun and both xray and sing-box cores are running.

enum Happ {
    static let ctlPath = "/usr/local/libexec/claude-vpn/ctl"

    /// Selftest hooks (used only when `fakeClaude == true`) so isolated tests can verify VPN ordering
    /// and failure handling without touching the real ClaudeVPN daemon on macOS.
    struct TestController {
        var installed: () -> Bool = { true }
        var isConnected: () -> Bool
        var connect: () async -> Bool
        var shutdown: () async -> Bool
    }
    nonisolated(unsafe) static var testController: TestController?

    static var installed: Bool {
        if fakeClaude, let tc = testController { return tc.installed() }
        return FileManager.default.isExecutableFile(atPath: ctlPath)
    }
    static var app: NSRunningApplication? { nil }

    static func run(_ path: String, _ args: [String]) -> (Int32, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func runAsync(_ path: String, _ args: [String]) async -> (Int32, String) {
        await Task.detached(priority: .userInitiated) {
            run(path, args)
        }.value
    }

    static func defaultRouteInterface() -> String {
        // Query a public Anthropic IP rather than "default": sing-box auto_route installs split routes
        // (0/1, 128/1 -> utun99) without replacing the system default entry on en0.
        let (_, out) = run("/sbin/route", ["-n", "get", "160.79.104.10"])
        for l in out.split(separator: "\n") where l.contains("interface:") {
            return l.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        }
        return ""
    }

    static func isConnected() -> Bool {
        if fakeClaude, let tc = testController { return tc.isConnected() }
        return defaultRouteInterface().hasPrefix("utun")
            && run("/usr/bin/pgrep", ["-x", "xray"]).0 == 0
            && run("/usr/bin/pgrep", ["-x", "sing-box"]).0 == 0
    }

    static func state() -> String {
        if fakeClaude, let tc = testController {
            return "ClaudeVPN (mock) installed=\(tc.installed()), connected=\(tc.isConnected())"
        }
        let xray = run("/usr/bin/pgrep", ["-x", "xray"]).0 == 0 ? "yes" : "no"
        let sb = run("/usr/bin/pgrep", ["-x", "sing-box"]).0 == 0 ? "yes" : "no"
        return "ClaudeVPN route: \(defaultRouteInterface()), xray: \(xray), sing-box: \(sb)"
    }

    /// Checks that the internet really works through the tunnel: any HTTP response from api.anthropic.com.
    static func probe() async -> Bool {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.httpMethod = "HEAD"
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 6
        do { let (_, r) = try await URLSession(configuration: cfg).data(for: req); return r is HTTPURLResponse }
        catch { return false }
    }

    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    // --- external IP: for Claude Switcher (in Claude process scope) and claude.ai edge it must be the VPN IP;
    // after disconnecting it must be the direct residential IP again.
    struct IPInfo { let ip: String; let place: String }

    static var directIP: String? {
        get { UserDefaults.standard.string(forKey: "directIP") }
        set { UserDefaults.standard.set(newValue, forKey: "directIP") }
    }
    static var vpnIP: String? {
        get { UserDefaults.standard.string(forKey: "vpnIP") }
        set { UserDefaults.standard.set(newValue, forKey: "vpnIP") }
    }

    static func publicIP() async -> IPInfo? {
        if fakeClaude, let tc = testController {
            return tc.isConnected() ? IPInfo(ip: "198.51.100.20", place: "NL, MockVPN") : IPInfo(ip: "203.0.113.10", place: "RS, MockDirect")
        }
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: cfg)
        for _ in 1...2 {
            if let (d, _) = try? await session.data(from: URL(string: "https://ipinfo.io/json")!),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let ip = o["ip"] as? String {
                let place = [o["country"], o["city"], o["org"]].compactMap { $0 as? String }.joined(separator: ", ")
                return IPInfo(ip: ip, place: place)
            }
            if let (d, _) = try? await session.data(from: URL(string: "https://api.ipify.org")!),
               let ip = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty, ip.count < 46 {
                return IPInfo(ip: ip, place: "?")
            }
            await sleep(1.5)
        }
        return nil
    }

    /// Checks what IP the Anthropic/Cloudflare edge (`claude.ai/cdn-cgi/trace`) sees.
    static func claudeTraceIP() async -> IPInfo? {
        let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: cfg)
        for _ in 1...2 {
            if let (d, _) = try? await session.data(from: URL(string: "https://claude.ai/cdn-cgi/trace")!),
               let body = String(data: d, encoding: .utf8) {
                var ip = ""; var loc = ""; var colo = ""
                for line in body.split(separator: "\n") {
                    if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
                    else if line.hasPrefix("loc=") { loc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
                    else if line.hasPrefix("colo=") { colo = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                if !ip.isEmpty {
                    let place = [loc, colo].filter { !$0.isEmpty }.joined(separator: ", ")
                    return IPInfo(ip: ip, place: place)
                }
            }
            await sleep(1.0)
        }
        return nil
    }

    /// Negative split-tunnel check: external `/usr/bin/curl` is outside Claude scope and should see direct residential IP.
    static func directCurlIP() async -> IPInfo? {
        let (rc, out) = await runAsync("/usr/bin/curl", ["-s", "--max-time", "6", "https://ipinfo.io/json"])
        guard rc == 0,
              let data = out.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = o["ip"] as? String else { return nil }
        let place = [o["country"], o["city"]].compactMap { $0 as? String }.joined(separator: ", ")
        return IPInfo(ip: ip, place: place)
    }

    static var serviceAlive: Bool { installed }

    @discardableResult
    static func ensureService() async -> Bool { installed }

    /// Starts ClaudeVPN split-tunnel via `ctl start` and verifies:
    /// 1) api.anthropic.com responds,
    /// 2) Claude Switcher process routes via VPN (process rule),
    /// 3) claude.ai edge sees VPN IP (domain + FakeIP rule),
    /// 4) non-Claude process (`/usr/bin/curl`) stays on direct residential IP (logged).
    static func connect(prefetchedDirectIP: IPInfo? = nil) async -> Bool {
        if fakeClaude, let tc = testController {
            guard tc.installed() else {
                Log.write("claude-vpn: ERROR, \(ctlPath) not found (mock)")
                return false
            }
            return await tc.connect()
        }
        guard installed else {
            Log.write("claude-vpn: ERROR, \(ctlPath) not found")
            return false
        }
        Log.write("claude-vpn: connecting. Now: \(state())")
        if !isConnected() {
            let directInfo: IPInfo?
            if let prefetchedDirectIP { directInfo = prefetchedDirectIP }
            else { directInfo = await publicIP() }
            if let d = directInfo { directIP = d.ip; Log.write("claude-vpn: direct IP before connecting: \(d.ip) (\(d.place))") }
            else { Log.write("claude-vpn: could not get the direct IP (no internet?)") }

            let (rc, out) = await runAsync("/usr/bin/sudo", ["-n", ctlPath, "start"])
            Log.write("claude-vpn: ctl start rc=\(rc) out=\(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            for _ in 0..<40 where !isConnected() { await sleep(0.15) }
        }
        guard isConnected() else {
            Log.write("claude-vpn: ERROR, did not connect. \(state())")
            return false
        }

        // Run Anthropic reachability, process-scope IP, claude.ai edge trace, and direct split check in parallel.
        async let probeTask: Bool = {
            for i in 1...5 {
                if await probe() { Log.write("claude-vpn: api.anthropic.com reachable (check \(i)). \(state())"); return true }
                await sleep(1.0)
            }
            return false
        }()
        async let procIPTask = publicIP()
        async let traceTask = claudeTraceIP()
        async let directCheckTask = directCurlIP()

        let (online, procIP, traceIP, macDirect) = await (probeTask, procIPTask, traceTask, directCheckTask)
        guard online else {
            Log.write("claude-vpn: ERROR, tunnel is up but api.anthropic.com does not answer. \(state())")
            return false
        }

        let effectiveVPN = traceIP ?? procIP
        guard let v = effectiveVPN else {
            Log.write("claude-vpn: ERROR, could not verify external IP through the tunnel")
            return false
        }
        if let d = directIP {
            if let t = traceIP, t.ip == d {
                Log.write("claude-vpn: ERROR, claude.ai edge still sees direct IP (\(t.ip))!")
                return false
            }
            if let p = procIP, p.ip == d {
                Log.write("claude-vpn: ERROR, Claude Switcher process IP did not change (\(p.ip)): process rule bypassed VPN!")
                return false
            }
            if v.ip == d {
                Log.write("claude-vpn: ERROR, external IP did not change (\(v.ip)): traffic bypasses the VPN")
                return false
            }
        }
        vpnIP = v.ip
        let splitNote = macDirect.map { "\($0.ip) (\($0.place))" } ?? "unavailable"
        let traceNote = traceIP.map { "\($0.ip) (\($0.place))" } ?? "unavailable"
        let procNote = procIP.map { "\($0.ip) (\($0.place))" } ?? "unavailable"
        Log.write("claude-vpn: ALL OK. Connected. claude.ai trace: \(traceNote); process IP: \(procNote); Mac direct IP: \(splitNote)")
        return true
    }

    /// Stops ClaudeVPN split-tunnel via `ctl stop` and verifies IP returned to direct.
    @discardableResult
    static func shutdown() async -> Bool {
        if fakeClaude, let tc = testController {
            guard tc.isConnected() else { Log.write("claude-vpn: already disconnected (mock)"); return true }
            return await tc.shutdown()
        }
        guard isConnected() else { Log.write("claude-vpn: already disconnected"); return true }
        Log.write("claude-vpn: disconnecting. Now: \(state())")
        let (rc, out) = await runAsync("/usr/bin/sudo", ["-n", ctlPath, "stop"])
        Log.write("claude-vpn: ctl stop rc=\(rc) out=\(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        for _ in 0..<40 where isConnected() { await sleep(0.15) }
        guard !isConnected() else {
            Log.write("claude-vpn: ERROR, tunnel is still up after ctl stop. \(state())")
            return false
        }
        var ip: IPInfo?
        for _ in 1...3 { ip = await publicIP(); if ip != nil { break }; await sleep(0.8) }
        guard let ip else {
            Log.write("claude-vpn: disconnected, no tunnel, but could not fetch external IP")
            return true
        }
        if let v = vpnIP, v == ip.ip {
            Log.write("claude-vpn: ERROR, after disconnect IP is still the VPN one (\(ip.ip))")
            return false
        }
        directIP = ip.ip
        Log.write("claude-vpn: ALL OK. Disconnected, IP is direct again: \(ip.ip) (\(ip.place))")
        return true
    }

    /// Guarantees ClaudeVPN matches `target.useHapp`:
    /// - for VPN accounts: verifies ClaudeVPN is installed, connected, and reachable (connecting if needed);
    /// - for direct accounts: ensures ClaudeVPN is fully disconnected.
    static func ensureForAccount(_ target: Account, prefetchedDirectIP: IPInfo? = nil) async -> (ok: Bool, errorTitle: String?, errorMessage: String?) {
        if target.useHapp == true {
            guard installed else {
                Log.write("ERROR: ClaudeVPN is not installed (needed for “\(target.name)”)")
                return (false,
                        L("ClaudeVPN not found", "ClaudeVPN не найден"),
                        L("“\(target.name)” needs ClaudeVPN, but \(ctlPath) is missing.",
                          "Для «\(target.name)» нужен ClaudeVPN, но \(ctlPath) не найден."))
            }
            if isConnected() {
                if fakeClaude, testController != nil { return (true, nil, nil) }
                if await probe() { return (true, nil, nil) }
                Log.write("claude-vpn: tunnel looked up but api.anthropic.com probe failed; re-running connect()")
            }
            guard await connect(prefetchedDirectIP: prefetchedDirectIP) else {
                return (false,
                        L("ClaudeVPN did not connect", "ClaudeVPN не подключился"),
                        L("Action for “\(target.name)” was stopped so that you do not connect without ClaudeVPN. Details are in the log (menu → “Open log”).",
                          "Действие для «\(target.name)» остановлено, чтобы не подключаться без ClaudeVPN. Подробности в журнале (меню → «Открыть журнал»)."))
            }
            return (true, nil, nil)
        } else {
            if isConnected() {
                guard await shutdown() else {
                    return (false,
                            L("ClaudeVPN did not disconnect", "ClaudeVPN не отключился"),
                            L("Action for “\(target.name)” was stopped so that this account does not use the VPN IP. Disconnect ClaudeVPN manually and try again.",
                              "Действие для «\(target.name)» остановлено, чтобы этот аккаунт не использовал IP VPN. Отключите ClaudeVPN вручную и повторите попытку."))
                }
            }
            return (true, nil, nil)
        }
    }
}

// MARK: - Usage collector refresh after account switch

enum UsageCollector {
    static let switchStartedNotification = Notification.Name("com.lemelson.claudeswitcher.accountDidSwitch")
    static let switchFinishedNotification = Notification.Name("com.lemelson.claudeswitcher.usageRefreshDidFinish")
    static let stateFile = storeDir.appendingPathComponent("usage/state.json")
    static let launchAgentPlist = home.appendingPathComponent("Library/LaunchAgents/com.lemelson.claude-usage.plist")

    /// Reads the latest collector poll status per Claude account UUID (lowercased -> e.g. "ok", "auth_rejected")
    /// from `usage/state.json` so the menu can visually separate unavailable / on-hold accounts.
    static func accountPollStatuses() -> [String: String] {
        guard let data = try? Data(contentsOf: stateFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = root["accounts"] as? [[String: Any]] else { return [:] }
        var out: [String: String] = [:]
        for a in accounts {
            guard let uuid = (a["uuid"] as? String)?.lowercased(), !uuid.isEmpty,
                  let lastPoll = a["lastPoll"] as? [String: Any],
                  let status = lastPoll["status"] as? String, !status.isEmpty else { continue }
            out[uuid] = status
        }
        return out
    }

    private static func isValidCollector(python: String, tick: String) -> Bool {
        tick.hasSuffix("/usage/tick.py")
            && fm.fileExists(atPath: tick)
            && fm.isExecutableFile(atPath: python)
    }

    /// Reads the collector python and `usage/tick.py` paths from `state.json` (same contract CodexBar uses),
    /// falling back to the installed LaunchAgent plist if `state.json` is absent or temporarily unreadable.
    static func resolve() -> (python: String, tick: String)? {
        if let data = try? Data(contentsOf: stateFile),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let collector = root["collector"] as? [String: Any],
           let python = collector["python"] as? String,
           let tick = collector["tick"] as? String,
           isValidCollector(python: python, tick: tick) {
            return (python, tick)
        }
        if let data = try? Data(contentsOf: launchAgentPlist),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let args = plist["ProgramArguments"] as? [String],
           args.count >= 2,
           isValidCollector(python: args[0], tick: args[1]) {
            return (args[0], args[1])
        }
        return nil
    }

    /// Fires a non-blocking `tick.py --switch` pass right after an account switch finishes and notifies CodexBar
    /// when the refresh begins and ends so both the menu bar and open menu update immediately.
    static func triggerAfterSwitch(account: Account?) {
        triggerAfterSwitch(uuid: account?.accountUuid ?? "", label: account?.name ?? "unknown", provider: "claude")
    }

    /// The `tick.py` arguments of a switch pass. Claude: `--account <uuid>` (the account the pass must find
    /// active). Codex: `--provider codex` (the Claude side did not change: only the Codex block and spend24h).
    /// Antigravity: plain `--switch` (runs a normal switch refresh pass).
    static func tickArguments(tick: String, uuid: String, provider: String) -> [String] {
        if provider == "codex" { return [tick, "--switch", "--provider", "codex"] }
        if provider == "antigravity" { return [tick, "--switch", "--provider", "antigravity"] }
        return uuid.isEmpty ? [tick, "--switch"] : [tick, "--switch", "--account", uuid]
    }

    /// The last switch refresh asked for (the self-test reads it; the self-test itself starts no collector).
    nonisolated(unsafe) static var lastRequest: (uuid: String, provider: String)?

    /// `uuid`: the newly active account, in both notifications: a Claude account uuid, or for Codex the
    /// account's state.json uuid (CodexAccount.stateUuid).
    static func triggerAfterSwitch(uuid: String, label: String, provider: String) {
        lastRequest = (uuid, provider)
        guard !fakeClaude else { return }
        let token = UUID().uuidString
        let shortToken = String(token.prefix(8))

        var startedProcess: Process?
        // Gate terminationHandler so switchFinishedNotification can never be posted before switchStartedNotification.
        let orderLock = NSLock()
        var startedPosted = false
        var deferredFinish: Int?

        func postFinished(_ rc: Int) {
            DistributedNotificationCenter.default().postNotificationName(
                switchFinishedNotification,
                object: nil,
                userInfo: ["token": token, "uuid": uuid, "exitCode": rc, "provider": provider],
                deliverImmediately: true
            )
        }

        if let collector = resolve() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: collector.python)
            p.arguments = tickArguments(tick: collector.tick, uuid: uuid, provider: provider)
            if provider == "codex" {
                var env = ProcessInfo.processInfo.environment
                env["CODEX_HOME"] = CodexAccounts.codexHome.path
                p.environment = env
            }
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice

            let watchdog = DispatchWorkItem {
                if p.isRunning {
                    Log.write("usage refresh: timed out after 65s, terminating (token=\(shortToken))")
                    p.terminate()
                }
            }
            p.terminationHandler = { proc in
                watchdog.cancel()
                let rc = Int(proc.terminationStatus)
                Log.write("usage refresh: finished for “\(label)” (rc=\(rc), token=\(shortToken))")
                orderLock.lock()
                let canPostNow = startedPosted
                if !canPostNow { deferredFinish = rc }
                orderLock.unlock()
                if canPostNow { postFinished(rc) }
            }
            do {
                try p.run()
                startedProcess = p
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 65, execute: watchdog)
                Log.write("usage refresh: started tick.py \(p.arguments!.dropFirst().joined(separator: " ")) for “\(label)” (token=\(shortToken))")
            } catch {
                p.terminationHandler = nil
                Log.write("usage refresh: failed to launch collector for “\(label)”: \(error.localizedDescription)")
            }
        } else {
            Log.write("usage refresh: collector not found, notifying CodexBar only (token=\(shortToken))")
        }

        DistributedNotificationCenter.default().postNotificationName(
            switchStartedNotification,
            object: nil,
            userInfo: [
                "token": token,
                "uuid": uuid,
                "collectorStarted": startedProcess != nil,
                "provider": provider,
            ],
            deliverImmediately: true
        )
        orderLock.lock()
        startedPosted = true
        let delayedRc = deferredFinish
        deferredFinish = nil
        orderLock.unlock()
        if let rc = delayedRc { postFinished(rc) }
    }
}

// MARK: - Codex accounts
// The ChatGPT accounts Codex can use on this Mac: the live system account in ~/.codex/auth.json and the
// accounts CodexBar keeps in managed-codex-accounts.json. Everything here only reads those files (never a
// token kept, logged or refreshed). Switching is CodexBar's own `CodexBarCLI codex-accounts promote`, which
// first preserves the live account as a managed one and then swaps ~/.codex/auth.json.
// The same discovery rules as usage/codex_accounts.py (CODEX-STATE.md, "Accounts list").

struct CodexAccount {
    /// Normalized (lowercase) ChatGPT account id; nil when only the e-mail is known.
    var accountId: String?
    var email: String?
    /// CodexBar's managed-account UUID (exact case, as `promote` wants it), if CodexBar keeps this account.
    var managedId: String?
    var rawPlan: String?
    var isActive = false
    var displayName = ""
    var sources: [String] = []

    var key: String? { accountId ?? email.map { "email:\($0)" } }
    /// The `uuid` of this account's block in state.json (usage/codex_accounts.block_uuid): the account id, else
    /// "email-hash:" + the first 12 hex digits of the e-mail's SHA-256. Never empty.
    var stateUuid: String { accountId ?? email.map(CodexAccounts.emailUuid) ?? "unknown" }
    /// What `promote` gets: the exact managed UUID, else the e-mail.
    var promoteTarget: String? { managedId ?? email }
    var planName: String? { CodexAccounts.planName(rawPlan) }
}

enum CodexAccounts {
    static let codexHome: URL = {
        let env = ProcessInfo.processInfo.environment
        if let p = env["CLAUDE_SWITCHER_CODEX_HOME"] ?? env["CODEX_HOME"] { return URL(fileURLWithPath: p) }
        return home.appendingPathComponent(".codex")
    }()
    static let codexBarDir: URL = {
        if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CODEXBAR_DIR"] { return URL(fileURLWithPath: p) }
        return home.appendingPathComponent("Library/Application Support/CodexBar")
    }()
    static let authFile = codexHome.appendingPathComponent("auth.json")
    static let managedFile = codexBarDir.appendingPathComponent("managed-codex-accounts.json")
    static let managedHomes = codexBarDir.appendingPathComponent("managed-codex-homes")
    /// The owner's display names (Claude and Codex accounts), kept next to the usage data.
    static let namesFile = storeDir.appendingPathComponent("usage/account-names.json")
    static let cliPath = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CODEXBAR_CLI"]
        ?? "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI"

    static func emailUuid(_ email: String) -> String {
        "email-hash:" + SHA256.hash(data: Data(email.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
    }

    static func norm(_ s: Any?) -> String? {
        guard let s = s as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t.isEmpty ? nil : t
    }

    static func planName(_ raw: String?) -> String? {
        guard let raw = norm(raw) else { return nil }
        switch raw {
        case "plus": return "Plus"
        case "prolite": return "Pro 5x"
        case "pro": return "Pro"
        case "team", "business": return "Business"
        case "enterprise": return "Enterprise"
        case "edu": return "Edu"
        case "free": return "Free"
        case "go": return "Go"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    /// The payload of a JWT (no signature check: only the e-mail, the account id and the plan are read).
    static func jwtClaims(_ token: String) -> [String: Any] {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return [:] }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    /// Checks internal consistency of a Codex `auth.json` across `tokens.account_id`, `id_token` JWT, and
    /// `access_token` JWT (when present). Returns nil if consistent, or a human-readable mismatch reason.
    static func identityIntegrityError(authFile: URL) -> String? {
        guard let data = try? Data(contentsOf: authFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tokens = obj["tokens"] as? [String: Any] ?? [:]
        let topId = norm(tokens["account_id"])
        let idClaims = (tokens["id_token"] as? String).map(jwtClaims) ?? [:]
        let idAuth = idClaims["https://api.openai.com/auth"] as? [String: Any] ?? [:]
        let idTokId = norm(idAuth["chatgpt_account_id"])
        let idEmail = norm(idClaims["email"])

        if let topId, let idTokId, topId != idTokId {
            return "tokens.account_id (\(topId)) != id_token chatgpt_account_id (\(idTokId))"
        }
        let refId = topId ?? idTokId

        if let atStr = tokens["access_token"] as? String, atStr.split(separator: ".").count >= 2 {
            let atClaims = jwtClaims(atStr)
            let atAuth = atClaims["https://api.openai.com/auth"] as? [String: Any] ?? [:]
            if let atId = norm(atAuth["chatgpt_account_id"]), let refId, atId != refId {
                return "access_token chatgpt_account_id (\(atId)) != auth.json account_id (\(refId))"
            }
            let atProf = atClaims["https://api.openai.com/profile"] as? [String: Any] ?? [:]
            if let atEmail = norm(atProf["email"]), let idEmail, atEmail != idEmail {
                return "access_token email (\(emailUuid(atEmail))) != id_token email (\(emailUuid(idEmail)))"
            }
        }
        return nil
    }

    /// (account id, e-mail, raw plan) of a Codex auth.json, read-only.
    static func identity(authFile: URL) -> (id: String?, email: String?, plan: String?)? {
        guard let data = try? Data(contentsOf: authFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tokens = obj["tokens"] as? [String: Any] ?? [:]
        let claims = (tokens["id_token"] as? String).map(jwtClaims) ?? [:]
        let auth = claims["https://api.openai.com/auth"] as? [String: Any] ?? [:]
        let id = norm(tokens["account_id"]) ?? norm(auth["chatgpt_account_id"])
        let email = norm(claims["email"])
        guard id != nil || email != nil else { return nil }
        return (id, email, norm(auth["chatgpt_plan_type"]))
    }

    /// Top-level keys of a flat JSON object in file order (JSONSerialization loses the order).
    static func orderedKeys(_ text: String) -> [String] {
        var keys: [String] = []
        var depth = 0, inString = false, escaped = false
        var current = "", last: String?
        for ch in text {
            if inString {
                if escaped { current.append(ch); escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false; last = current }
                else { current.append(ch) }
                continue
            }
            switch ch {
            case "\"": inString = true; current = ""
            case "{", "[": depth += 1; last = nil
            case "}", "]": depth -= 1; last = nil
            case ":": if depth == 1, let k = last { keys.append(k) }; last = nil
            case ",": last = nil
            default: break
            }
        }
        return keys
    }

    /// The owner's names: (lowercased key -> name, lowercased keys in file order).
    static func displayNames() -> ([String: String], [String]) {
        guard let data = try? Data(contentsOf: namesFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], []) }
        var names: [String: String] = [:]
        for (k, v) in obj {
            if let v = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { names[k.lowercased()] = v }
        }
        return (names, orderedKeys(String(decoding: data, as: UTF8.self)).map { $0.lowercased() })
    }

    /// Every Codex account on this Mac, one per lowercase workspace account id (else e-mail), in the order of the
    /// ids in account-names.json, then by e-mail. The account of ~/.codex/auth.json is the active one.
    /// Two passes, as usage/codex_accounts.py: first every record with an id; then each e-mail-only record joins
    /// the one entry with that e-mail, or stays its own entry when none or several (two workspaces of one login)
    /// have it. The active mark follows the live record wherever it lands.
    static func discover() -> [CodexAccount] {
        typealias Raw = (id: String?, email: String?, source: String, managedId: String?, plan: String?)
        var raw: [Raw] = []
        if let live = identity(authFile: authFile) { raw.append((live.id, live.email, "live", nil, live.plan)) }
        if let data = try? Data(contentsOf: managedFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["accounts"] as? [[String: Any]] {
            let homesRoot = managedHomes.resolvingSymlinksInPath().path + "/"
            for r in list {
                // CodexBar's effectiveWorkspaceAccountID: the workspace first, then the provider account
                var id = norm(r["workspaceAccountID"]) ?? norm(r["providerAccountID"])
                var email = norm(r["email"])
                var plan: String?
                // Only a home inside CodexBar's own folder is looked into (its auth.json, for the plan claim).
                if let h = r["managedHomePath"] as? String,
                   URL(fileURLWithPath: h).resolvingSymlinksInPath().path.hasPrefix(homesRoot),
                   let ident = identity(authFile: URL(fileURLWithPath: h).appendingPathComponent("auth.json")) {
                    id = id ?? ident.id; email = email ?? ident.email; plan = ident.plan
                }
                raw.append((id, email, "managed", r["id"] as? String, plan))
            }
        }
        var found: [CodexAccount] = []
        func merge(_ j: Int, _ r: Raw) {
            if found[j].email == nil { found[j].email = r.email }
            if found[j].managedId == nil { found[j].managedId = r.managedId }
            if found[j].rawPlan == nil { found[j].rawPlan = r.plan }
            if !found[j].sources.contains(r.source) { found[j].sources.append(r.source) }
        }
        func new(_ id: String?, _ email: String?) -> Int { found.append(CodexAccount(accountId: id, email: email)); return found.count - 1 }
        for r in raw where r.id != nil {
            merge(found.firstIndex { $0.accountId == r.id } ?? new(r.id, r.email), r)
        }
        for r in raw where r.id == nil {
            guard let email = r.email else { continue }
            let withId = found.indices.filter { found[$0].accountId != nil && found[$0].email == email }
            let j = withId.count == 1 ? withId[0]
                : (found.firstIndex { $0.accountId == nil && $0.email == email } ?? new(nil, email))
            merge(j, r)
        }
        let (names, order) = displayNames()
        func rank(_ a: CodexAccount) -> Int {
            a.accountId.flatMap { order.firstIndex(of: $0) } ?? a.email.flatMap { order.firstIndex(of: $0) } ?? order.count
        }
        for i in found.indices {
            found[i].isActive = found[i].sources.contains("live")
            found[i].displayName = found[i].accountId.flatMap { names[$0] } ?? found[i].email.flatMap { names[$0] }
                ?? found[i].email ?? found[i].accountId ?? "?"
        }
        return found.sorted { (rank($0), $0.email ?? "", $0.accountId ?? "") < (rank($1), $1.email ?? "", $1.accountId ?? "") }
    }

    struct PromoteResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        var ok: Bool { exitCode == 0 }
    }

    /// Runs `CodexBarCLI codex-accounts promote <target> --json` off the main thread (60 s at most).
    static func promote(_ target: String) async -> PromoteResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: cliPath)
                p.arguments = ["codex-accounts", "promote", target, "--json"]
                // CodexBarCLI swaps the auth.json of the same folder this app reads (CLAUDE_SWITCHER_CODEX_HOME)
                var env = ProcessInfo.processInfo.environment
                env["CODEX_HOME"] = codexHome.path
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    cont.resume(returning: PromoteResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)); return
                }
                let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
                // stderr on its own queue so a full pipe never blocks the other one
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                watchdog.cancel()
                cont.resume(returning: PromoteResult(exitCode: p.terminationStatus,
                                                     stdout: String(decoding: outData, as: UTF8.self),
                                                     stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }

    // --- Adding an account: the same steps as CodexBar's "Add Account" (ManagedCodexAccountService)

    static var loginBinary: String? {
        BrowserSignIn.findBinary("CLAUDE_SWITCHER_CODEX_BIN", [
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex", home.appendingPathComponent(".local/bin/codex").path,
            "/Applications/ChatGPT.app/Contents/Resources/codex",
        ])
    }

    /// `codex login` in a new home inside CodexBar's folder. A plain `codex login` would overwrite the account
    /// in ~/.codex/auth.json; this one leaves it alone.
    @MainActor
    static func signIn(_ session: BrowserSignIn, binary: String) async throws -> (key: String, isNew: Bool) {
        let newHome = managedHomes.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: newHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let r = try await session.run(binary, ["login"], env: ["CODEX_HOME": newHome.path])
            guard r.rc == 0 else { throw SwitchError.message(BrowserSignIn.reason(r.output)) }
            return try addManaged(home: newHome)
        } catch {
            try? fm.removeItem(at: newHome)
            throw error
        }
    }

    /// Adds the login in `newHome` to CodexBar's list, or replaces the saved login of the same account.
    /// Records are edited as plain JSON, so fields this app does not know survive.
    static func addManaged(home newHome: URL) throws -> (key: String, isNew: Bool) {
        let auth = newHome.appendingPathComponent("auth.json")
        guard let ident = identity(authFile: auth), let email = ident.email, let authData = try? Data(contentsOf: auth) else {
            throw SwitchError.message(L("The sign-in finished, but Codex did not say which account it is.",
                                        "Вход завершён, но Codex не сообщил, что это за аккаунт."))
        }
        if let err = identityIntegrityError(authFile: auth) { throw SwitchError.message(err) }
        return try withManagedLock {
            var root: [String: Any] = ["version": 3, "accounts": [[String: Any]]()]
            if fm.fileExists(atPath: managedFile.path) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(contentsOf: managedFile)) as? [String: Any],
                      let v = obj["version"] as? Int, (1...3).contains(v), obj["accounts"] is [[String: Any]] else {
                    throw SwitchError.message(L("CodexBar's account list has an unknown format, so it was left as it is.",
                                                "Список аккаунтов CodexBar в незнакомом формате, поэтому он не изменён."))
                }
                root = obj
            }
            var list = root["accounts"] as? [[String: Any]] ?? []
            let now = Date().timeIntervalSince1970
            let i = list.firstIndex {
                norm($0["email"]) == email && (norm($0["workspaceAccountID"]) ?? norm($0["providerAccountID"])) == ident.id
            }
            var rec = i.map { list[$0] } ?? ["id": UUID().uuidString, "createdAt": now]
            let oldHome = rec["managedHomePath"] as? String
            rec["email"] = email
            rec["managedHomePath"] = newHome.path
            rec["authFingerprint"] = SHA256.hash(data: authData).map { String(format: "%02x", $0) }.joined()
            rec["updatedAt"] = now
            rec["lastAuthenticatedAt"] = now
            if let id = ident.id { rec["providerAccountID"] = id; rec["workspaceAccountID"] = id }
            if let i { list[i] = rec } else { list.append(rec) }
            root["accounts"] = list
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: managedFile, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: managedFile.path)
            // the login just replaced: only a folder inside CodexBar's own, and only if no other record uses it
            if let oldHome, oldHome != newHome.path, !list.contains(where: { $0["managedHomePath"] as? String == oldHome }),
               URL(fileURLWithPath: oldHome).resolvingSymlinksInPath().path.hasPrefix(managedHomes.resolvingSymlinksInPath().path + "/") {
                try? fm.removeItem(atPath: oldHome)
            }
            return (ident.id ?? "email:\(email)", i == nil)
        }
    }

    /// CodexBar takes the same lock file for every change of its list.
    private static func withManagedLock<T>(_ body: () throws -> T) throws -> T {
        try fm.createDirectory(at: codexBarDir, withIntermediateDirectories: true)
        let fd = open(managedFile.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SwitchError.message(L("Could not lock CodexBar's account list.", "Не удалось заблокировать список аккаунтов CodexBar.")) }
        defer { close(fd) }
        var tries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            tries += 1
            guard tries < 30 else { throw SwitchError.message(L("CodexBar is changing its account list. Try again.", "CodexBar сейчас меняет список аккаунтов. Попробуйте ещё раз.")) }
            usleep(100_000)
        }
        return try body()
    }
}

// MARK: - Browser sign-in with a provider's own CLI

/// One run of `codex login` / `agy login`: the CLI opens the browser and waits for the person to finish there.
/// Each run gets a private temporary folder, so the login in use now is never read, replaced or signed out.
@MainActor
final class BrowserSignIn {
    let provider: String
    /// In the switcher's own folder, so a self-test never clears the folder of a real sign-in.
    let workDir = storeDir.appendingPathComponent("sign-in")
    private(set) var cancelled = false
    private(set) var timedOut = false
    private let process = Process()

    init(provider: String) throws {
        self.provider = provider
        cleanUp()  // what a crash or a forced quit left behind; only one sign-in runs at a time
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func cleanUp() { try? fm.removeItem(at: workDir) }

    nonisolated static func findBinary(_ override: String, _ candidates: [String]) -> String? {
        if let p = ProcessInfo.processInfo.environment[override] { return fm.isExecutableFile(atPath: p) ? p : nil }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Exit code and what the CLI printed. The output goes to a file: a pipe would stay open for as long as any
    /// helper the CLI leaves running.
    func run(_ path: String, _ args: [String], env extra: [String: String], timeout: TimeInterval = 600) async throws -> (rc: Int32, output: String) {
        let out = workDir.appendingPathComponent("login.log")
        fm.createFile(atPath: out.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        var env = ["HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8",
                   "PATH": "\(URL(fileURLWithPath: path).deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        env.merge(extra) { $1 }
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = env
        process.currentDirectoryURL = workDir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle; process.standardError = handle
        let watchdog = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.timedOut = true; self?.stop() }
        }
        let rc: Int32 = try await withCheckedThrowingContinuation { cont in
            process.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { process.terminationHandler = nil; cont.resume(throwing: error); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        }
        watchdog.cancel()
        return (rc, (try? String(contentsOf: out, encoding: .utf8)) ?? "")
    }

    func cancel() { cancelled = true; stop() }

    private func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { if self?.process.isRunning == true { kill(pid, SIGKILL) } }
        }
    }

    /// The CLI's last words without the sign-in link, for an alert.
    static func reason(_ output: String) -> String {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.contains("://") }
        return String((lines.last ?? "").prefix(300))
    }
}

// MARK: - Controlling Antigravity.app

enum AntigravityApp {
    struct TestController {
        var isRunning: () -> Bool
        var quit: () async -> Bool
        var launch: () async -> pid_t?
    }
    nonisolated(unsafe) static var testController: TestController?

    static var running: NSRunningApplication? {
        if fakeClaude { return nil }
        return realRunning
    }
    static var realRunning: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: antigravityBundleID)
            .first { !$0.isTerminated && $0.activationPolicy != .prohibited }
    }
    static var isRunningNow: Bool {
        if let tc = testController { return tc.isRunning() }
        return running != nil
    }
    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: antigravityBundleID)
            ?? (fm.fileExists(atPath: "/Applications/Antigravity.app") ? URL(fileURLWithPath: "/Applications/Antigravity.app") : nil)
    }

    @MainActor
    static func quit() async -> Bool {
        if let tc = testController { return await tc.quit() }
        guard let app = running else { Log.write("quit: Antigravity is not running"); return true }
        Log.write("quit: quitting Antigravity (pid \(app.processIdentifier))")
        app.terminate()
        for _ in 0..<200 {
            if app.isTerminated || running == nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let still = running {
            Log.write("quit: Antigravity did not terminate gracefully, forcing")
            still.forceTerminate()
            for _ in 0..<40 where running != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        // Wait for Antigravity helper processes (language_server / agy acp) to exit before Keychain swap.
        for _ in 0..<30 {
            let (rc1, _) = Happ.run("/usr/bin/pgrep", ["-f", "Antigravity\\.app/Contents/Resources/bin/language_server"])
            if rc1 != 0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        Log.write("quit: \(running == nil ? "Antigravity closed" : "Antigravity still running")")
        return running == nil
    }

    @MainActor
    static func waitForCliHelpersToExit() async {
        if fakeClaude { return }
        for _ in 0..<30 {
            let (rc1, _) = Happ.run("/usr/bin/pgrep", ["-f", "Antigravity\\.app/Contents/Resources/bin/language_server"])
            let (rc2, _) = Happ.run("/usr/bin/pgrep", ["-f", "/agy acp"])
            if rc1 != 0 && rc2 != 0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    @MainActor
    @discardableResult
    static func launchAndWait() async -> pid_t? {
        if let tc = testController { return await tc.launch() }
        if fakeClaude { Log.write("launch: (self-test) Antigravity would be launched"); return nil }
        guard let url = appURL else { Log.write("launch: Antigravity.app not found"); return nil }
        Log.write("launch: launching Antigravity (\(url.path))")
        return await AppLaunch.launchLive(label: "Antigravity", bundleID: antigravityBundleID, appURL: url)
    }
}

// MARK: - Antigravity accounts
// Antigravity (App 2.0, agy CLI, and T3 Code's antigravity-acp) shares one live OAuth credential in macOS
// Keychain under service="gemini", account="antigravity", encoded as `go-keyring-base64:<base64(json)>`.
// Each saved account keeps its credential JSON in its own Keychain item `ClaudeSwitcher-antigravity-<id>`
// (never in accounts.json, never in logs). Switching saves the leaving account's live credential, refreshes
// the target access token if needed, writes the live Keychain entry, and restarts Antigravity / T3 Code.

struct DiscoveredAntigravityAccount {
    var saved: AntigravityAccount?
    var email: String
    var displayName: String
    var planName: String?
    var isActive: Bool
    var hasStoredCredential: Bool
    var poisonedReason: String? = nil

    var key: String { saved?.id ?? "live:\(email)" }
    var stateUuid: String { CodexAccounts.emailUuid(email) }
}

enum AntigravityAccounts {
    static let liveKeychainService = "gemini"
    static let liveKeychainAccount = "antigravity"
    static let goKeyringPrefix = "go-keyring-base64:"
    static let fakeLiveKeychainKey = "__antigravity_live__"
    static let consumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    /// A refresh token works only with the client that issued it; `agy login` has used the second one since 1.6.
    static let clientIDs = [consumerClientID, "884354919052-36trc1jjb3tguiac32ov6cod268c5blh.apps.googleusercontent.com"]
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    static let userInfoURL = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
    static let loadCodeAssistURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    static let oauthUserAgent = "vscode/1.X.X (Antigravity/4.3.0)"
    static let cloudCodeUserAgent = "antigravity/hub/2.9.1 darwin/arm64"

    static func profileKeychainService(_ id: String) -> String { "ClaudeSwitcher-antigravity-\(id)" }

    static var geminiDir: URL {
        if let p = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_GEMINI_DIR"] {
            return URL(fileURLWithPath: p)
        }
        return home.appendingPathComponent(".gemini")
    }

    static var fallbackFiles: [URL] {
        [
            geminiDir.appendingPathComponent("jetski-standalone-oauth-token"),
            geminiDir.appendingPathComponent("antigravity-cli/antigravity-oauth-token"),
        ]
    }

    static var defaultProjectIdFile: URL {
        geminiDir.appendingPathComponent("antigravity-cli/cache/default_project_id.txt")
    }

    static var switchLedgerFile: URL {
        storeDir.appendingPathComponent("usage/antigravity-switches.jsonl")
    }

    static func appendSwitchLedger(fromEmail: String?, toEmail: String) {
        let toUid = CodexAccounts.emailUuid(toEmail.lowercased())
        let fromUid: Any = fromEmail.map { CodexAccounts.emailUuid($0.lowercased()) } ?? NSNull()
        let rec: [String: Any] = ["ts": Int(Date().timeIntervalSince1970), "from": fromUid, "to": toUid, "source": "switcher"]
        guard let data = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        try? fm.createDirectory(at: switchLedgerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data((line + "\n").utf8)
        if fm.fileExists(atPath: switchLedgerFile.path),
           let h = try? FileHandle(forWritingTo: switchLedgerFile) {
            h.seekToEndOfFile(); h.write(bytes); try? h.close()
        } else {
            try? bytes.write(to: switchLedgerFile, options: .atomic)
        }
    }

    static func clearDefaultProjectCache() {
        if fm.fileExists(atPath: defaultProjectIdFile.path) {
            try? fm.removeItem(at: defaultProjectIdFile)
        }
    }

    /// Strips bulky optional fields (such as raw JWT `id_token`) when a JSON payload would exceed
    /// `security -i`'s 4096-byte stdin line limit, keeping tokens off process arguments.
    static func compactPayloadJson(_ payloadJson: String) -> String {
        guard payloadJson.utf8.count > 1600,
              let data = payloadJson.data(using: .utf8),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["id_token"] != nil else {
            return payloadJson
        }
        if obj["id_token_email"] == nil, let idTok = obj["id_token"] as? String,
           let em = CodexAccounts.norm(CodexAccounts.jwtClaims(idTok)["email"]) {
            obj["id_token_email"] = em
        }
        obj.removeValue(forKey: "id_token")
        guard let compact = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
            return payloadJson
        }
        return String(decoding: compact, as: UTF8.self)
    }

    private static let secretLock = NSLock()
    nonisolated(unsafe) private static var cachedClientSecret: String?

    /// Discovers candidate Google OAuth client secrets from env or installed agy / Antigravity.app binaries
    /// so no client secret is hardcoded in source.
    static func candidateClientSecrets() -> [String] {
        var result: [String] = []
        secretLock.lock()
        if let cached = cachedClientSecret { result.append(cached) }
        secretLock.unlock()
        if let envSec = ProcessInfo.processInfo.environment["ANTIGRAVITY_OAUTH_CLIENT_SECRET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !envSec.isEmpty {
            if !result.contains(envSec) { result.append(envSec) }
        }
        let paths = [
            home.appendingPathComponent(".local/bin/agy").path,
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server_macos",
            "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos",
            "/Applications/Antigravity.app/Contents/Resources/app/out/main.js",
        ]
        let marker = Data("GOCSPX-".utf8)
        func isTokenChar(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
        }
        for path in paths where fm.fileExists(atPath: path) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else { continue }
            var search = data.startIndex..<data.endIndex
            var foundAny = false
            while let range = data.range(of: marker, in: search) {
                search = range.upperBound..<data.endIndex
                let end = range.upperBound + 28
                guard end <= data.endIndex else { continue }
                let slice = data[range.lowerBound..<end]
                guard slice.allSatisfy(isTokenChar),
                      let str = String(data: slice, encoding: .ascii) else { continue }
                if !result.contains(str) { result.append(str) }
                foundAny = true
            }
            if foundAny { break }
        }
        return result
    }

    static func rememberClientSecret(_ sec: String) {
        secretLock.lock()
        cachedClientSecret = sec
        secretLock.unlock()
    }

    static func encodeGoKeyring(_ payloadJson: String) -> String {
        goKeyringPrefix + Data(payloadJson.utf8).base64EncodedString()
    }

    static func decodeGoKeyring(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(goKeyringPrefix) {
            let b64 = String(trimmed.dropFirst(goKeyringPrefix.count))
            guard let data = Data(base64Encoded: b64) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        return trimmed
    }

    struct ParsedPayload {
        let jsonString: String
        let object: [String: Any]
        let email: String?
        let jwtEmail: String?
        let refreshToken: String?
        let accessToken: String?
        let expiryDate: Date?

        var hasToken: Bool {
            !(refreshToken ?? "").isEmpty || !(accessToken ?? "").isEmpty
        }
    }

    static func parseDate(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    static func parsePayload(_ rawOrJson: String) -> ParsedPayload? {
        guard let jsonStr = decodeGoKeyring(rawOrJson),
              let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tok = obj["token"] as? [String: Any]
        let rt = (tok?["refresh_token"] as? String) ?? (obj["refresh_token"] as? String)
        let at = (tok?["access_token"] as? String) ?? (obj["access_token"] as? String)
        let expStr = (tok?["expiry"] as? String) ?? (obj["expiry"] as? String)
        let jwtEmail = (obj["id_token"] as? String).flatMap { CodexAccounts.norm(CodexAccounts.jwtClaims($0)["email"]) }
        let fieldEmail = CodexAccounts.norm(obj["id_token_email"]) ?? CodexAccounts.norm(obj["email"])
        let email = fieldEmail ?? jwtEmail
        return ParsedPayload(
            jsonString: jsonStr,
            object: obj,
            email: email,
            jwtEmail: jwtEmail,
            refreshToken: rt?.trimmingCharacters(in: .whitespacesAndNewlines),
            accessToken: at?.trimmingCharacters(in: .whitespacesAndNewlines),
            expiryDate: parseDate(expStr)
        )
    }

    /// Validates that an Antigravity payload has a valid email, at least one non-empty OAuth token,
    /// consistent `id_token_email` vs JWT `id_token`, and matches `expectedEmail` when provided.
    /// Returns nil when valid, or a non-secret error description (using hashed email IDs, never raw tokens/emails).
    static func validatePayload(_ payload: ParsedPayload, expectedEmail: String? = nil) -> String? {
        guard let email = payload.email, !email.isEmpty else {
            return "missing email in Antigravity payload"
        }
        guard payload.hasToken else {
            return "missing access_token and refresh_token in Antigravity payload"
        }
        if let jwtEmail = payload.jwtEmail, jwtEmail != email {
            return "id_token JWT email (\(CodexAccounts.emailUuid(jwtEmail))) != id_token_email (\(CodexAccounts.emailUuid(email)))"
        }
        if let exp = CodexAccounts.norm(expectedEmail), email != exp {
            return "stored payload email (\(CodexAccounts.emailUuid(email))) != expected account (\(CodexAccounts.emailUuid(exp)))"
        }
        return nil
    }

    // --- Live Keychain (`service="gemini"`, `account="antigravity"`)

    static func readLiveRaw() -> String? {
        if cliKeychainFakeFile != nil {
            return ClaudeCLI.readKeychain(service: fakeLiveKeychainKey)
        }
        let (rc, out) = Happ.run("/usr/bin/security", [
            "find-generic-password", "-s", liveKeychainService, "-a", liveKeychainAccount, "-w",
        ])
        guard rc == 0 else { return nil }
        let trimmed = out.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func readLivePayload() -> ParsedPayload? {
        readLiveRaw().flatMap(parsePayload)
    }

    static func currentEmail() -> String? {
        readLivePayload()?.email
    }

    /// Writes `payloadJson` into macOS Keychain (`gemini` / `antigravity`) as `go-keyring-base64:<b64>`
    /// without `-A`/`-T` so macOS preserves the existing ACL and does not prompt on every switch.
    /// Rolls back Keychain if syncing an existing fallback file fails.
    static func writeLivePayloadJson(_ payloadJson: String) throws {
        let compact = compactPayloadJson(payloadJson)
        let encoded = encodeGoKeyring(compact)
        let previousRaw = readLiveRaw()
        func writeEncoded(_ val: String) throws {
            if cliKeychainFakeFile != nil {
                try ClaudeCLI.writeKeychain(service: fakeLiveKeychainKey, value: val)
                return
            }
            guard val.utf8.count < 3500 else {
                throw SwitchError.message(L("Antigravity credential payload is unexpectedly large; refusing to pass via argv.",
                                            "Слишком большой размер токена Antigravity; отмена записи."))
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            p.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            p.standardError = errPipe
            let script = "add-generic-password -U -s \"\(liveKeychainService)\" -a \"\(liveKeychainAccount)\" -w \"\(val)\"\n"
            p.arguments = ["-i"]
            let inPipe = Pipe()
            p.standardInput = inPipe
            try p.run()
            inPipe.fileHandleForWriting.write(Data(script.utf8))
            try? inPipe.fileHandleForWriting.close()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw SwitchError.message(L("Keychain write failed for Antigravity (code \(p.terminationStatus)): \(errStr)",
                                            "Не удалось записать токен Antigravity в связку ключей (код \(p.terminationStatus)): \(errStr)"))
            }
        }
        try writeEncoded(encoded)
        // Keep existing fallback files in sync; on failure roll back Keychain cleanly.
        do {
            for url in fallbackFiles where fm.fileExists(atPath: url.path) {
                try Data(compact.utf8).write(to: url, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        } catch {
            if let previousRaw { try? writeEncoded(previousRaw) }
            throw error
        }
    }

    /// Returns an error description if the stored Keychain entry for `account` is corrupted, missing tokens,
    /// or belongs to a different email; returns nil if absent or valid.
    static func storedPayloadError(for account: AntigravityAccount) -> String? {
        guard let raw = ClaudeCLI.readKeychain(service: profileKeychainService(account.id)) else { return nil }
        guard let parsed = parsePayload(raw) else {
            return "corrupted Antigravity Keychain JSON"
        }
        return validatePayload(parsed, expectedEmail: account.email)
    }

    static func readStoredPayload(for account: AntigravityAccount) -> ParsedPayload? {
        guard let raw = ClaudeCLI.readKeychain(service: profileKeychainService(account.id)),
              let parsed = parsePayload(raw),
              validatePayload(parsed, expectedEmail: account.email) == nil else { return nil }
        return parsed
    }

    static func writeStoredPayloadJson(_ payloadJson: String, for account: AntigravityAccount) throws {
        guard let parsed = parsePayload(payloadJson) else {
            throw SwitchError.message(L("Refusing to save invalid Antigravity token JSON.",
                                        "Отказ сохранить повреждённый JSON токена Antigravity."))
        }
        if let err = validatePayload(parsed, expectedEmail: account.email) {
            Log.write("ERROR antigravity writeStoredPayloadJson refused for \(CodexAccounts.emailUuid(account.email)): \(err)")
            throw SwitchError.message(L("Refusing to save Antigravity token: \(err).",
                                        "Отказ сохранить токен Antigravity: \(err)."))
        }
        try ClaudeCLI.writeKeychain(service: profileKeychainService(account.id), value: compactPayloadJson(payloadJson))
    }

    static func deleteStoredPayload(for account: AntigravityAccount) {
        ClaudeCLI.deleteKeychain(service: profileKeychainService(account.id))
    }

    static func normalizePlanName(paidId: String?, paidName: String?, curId: String?, curName: String?) -> String? {
        let joined = [paidId, paidName, curId, curName].compactMap { $0?.lowercased() }.joined(separator: " ")
        if joined.contains("ultra-lite") || joined.contains("ultra_lite") { return "Ultra 5x" }
        if joined.contains("g1-ultra-tier") { return "Ultra 20x" }
        if joined.contains("ultra") { return "Ultra" }
        if joined.contains("pro") { return "Pro" }
        if joined.contains("plus") { return "Plus" }
        if joined.contains("free") { return "Free" }
        if let n = paidName, !n.isEmpty { return n }
        if let n = curName, !n.isEmpty, n.lowercased() != "antigravity" { return n }
        return nil
    }

    struct ExchangeResult {
        let email: String
        let planName: String?
        let payloadJson: String
        let hasAicodeScope: Bool
    }

    private static func formEncoded(_ pairs: [(String, String)]) -> Data {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        let s = pairs.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: cs) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: cs) ?? v)"
        }.joined(separator: "&")
        return Data(s.utf8)
    }

    /// Exchanges a Google OAuth refresh token directly with oauth2.googleapis.com, fetches user email
    /// and Antigravity plan tier directly from Google, and builds the exact `agy`-compatible JSON payload.
    /// `base`: the saved payload being refreshed; its other fields (how the account signed in) are kept.
    static func exchangeRefreshToken(_ rawToken: String, base: [String: Any]? = nil) async throws -> ExchangeResult {
        let rt = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rt.isEmpty else {
            throw SwitchError.message(L("Refresh token is empty.", "Токен обновления пустой."))
        }
        let secrets = candidateClientSecrets()
        guard !secrets.isEmpty else {
            throw SwitchError.message(L("Could not find Antigravity OAuth client in installed agy / Antigravity.app.",
                                        "Не удалось найти OAuth-клиент Antigravity в установленных agy / Antigravity.app."))
        }

        let session = googleSession()
        defer { session.invalidateAndCancel() }

        var tokenBody: [String: Any]?
        var lastError = "OAuth exchange failed"

        clients: for client in clientIDs {
            for sec in secrets {
                var req = URLRequest(url: tokenURL)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.setValue(oauthUserAgent, forHTTPHeaderField: "User-Agent")
                req.httpBody = formEncoded([
                    ("client_id", client),
                    ("client_secret", sec),
                    ("refresh_token", rt),
                    ("grant_type", "refresh_token"),
                ])
                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                if code >= 200 && code < 300, (obj["access_token"] as? String)?.isEmpty == false {
                    rememberClientSecret(sec)
                    tokenBody = obj
                    break clients
                }
                let errCode = (obj["error"] as? String) ?? ""
                if errCode == "invalid_client" { continue }  // the secret of another client
                // Google knew the client and refused the token: it is dead, or it belongs to the other client.
                // invalid_grant stays the reported reason whichever client said it.
                if !lastError.contains("invalid_grant") {
                    lastError = "HTTP \(code): \(errCode) \((obj["error_description"] as? String) ?? "")".trimmingCharacters(in: .whitespaces)
                }
                break
            }
        }

        guard let tok = tokenBody,
              let accessToken = tok["access_token"] as? String, !accessToken.isEmpty else {
            throw SwitchError.message(L("Google rejected this refresh token (\(lastError)).",
                                        "Google отклонил этот refresh token (\(lastError))."))
        }

        let expiresIn = (tok["expires_in"] as? Int) ?? Int((tok["expires_in"] as? Double) ?? 3599)
        let effectiveRT = ((tok["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? rt
        let scope = (tok["scope"] as? String) ?? ""
        let hasAicode = scope.isEmpty || scope.split(separator: " ").contains { $0.lowercased() == "https://www.googleapis.com/auth/aicode" }

        // 1. Email via userinfo, else the id_token, else the payload being refreshed
        let idTokenEmail = (tok["id_token"] as? String).flatMap { CodexAccounts.norm(CodexAccounts.jwtClaims($0)["email"]) }
        guard let resolvedEmail = await fetchEmail(session, accessToken) ?? idTokenEmail ?? CodexAccounts.norm(base?["id_token_email"]) else {
            throw SwitchError.message(L("Google returned a token, but the account email could not be determined.",
                                        "Google принял токен, но не удалось определить email аккаунта."))
        }

        // 2. Detect plan via loadCodeAssist (best-effort)
        let planName = await fetchPlan(session, accessToken)

        // 3. Build native `agy`-compatible Keychain JSON (compact, under `security -i` line buffer)
        let expiryFmt = ISO8601DateFormatter()
        expiryFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiryStr = expiryFmt.string(from: Date().addingTimeInterval(TimeInterval(expiresIn)))
        var payload = base ?? ["auth_method": "consumer"]
        payload["token"] = [
            "access_token": accessToken,
            "token_type": (tok["token_type"] as? String) ?? "Bearer",
            "refresh_token": effectiveRT,
            "expiry": expiryStr,
            "expires_in": expiresIn,
        ] as [String: Any]
        payload["id_token"] = nil  // of the old access token
        payload["id_token_email"] = resolvedEmail
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let payloadJson = String(decoding: payloadData, as: UTF8.self)
        return ExchangeResult(email: resolvedEmail, planName: planName, payloadJson: payloadJson, hasAicodeScope: hasAicode)
    }

    private static func googleSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 20
        return URLSession(configuration: cfg)
    }

    private static func fetchEmail(_ session: URLSession, _ accessToken: String) async -> String? {
        var req = URLRequest(url: userInfoURL)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return CodexAccounts.norm(obj["email"])
    }

    private static func fetchPlan(_ session: URLSession, _ accessToken: String) async -> String? {
        var req = URLRequest(url: loadCodeAssistURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(cloudCodeUserAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"],
        ])
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let lc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let paid = lc["paidTier"] as? [String: Any]
        let cur = lc["currentTier"] as? [String: Any]
        return normalizePlanName(paidId: paid?["id"] as? String, paidName: paid?["name"] as? String,
                                 curId: cur?["id"] as? String, curName: cur?["name"] as? String)
    }

    // --- Adding an account with `agy login`

    static var loginBinary: String? {
        BrowserSignIn.findBinary("CLAUDE_SWITCHER_AGY_BIN", [
            home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
        ])
    }

    /// `agy login` with a home folder and a Keychain of its own: `agy` keeps one login per Mac, and signing in the
    /// usual way would replace the account Antigravity and T3 Code use now. macOS finds the login Keychain through
    /// HOME, so the new login lands in the temporary one, is read from there, and the Keychain is deleted.
    @MainActor
    static func signIn(_ session: BrowserSignIn, binary: String) async throws -> ParsedPayload {
        let tmpHome = session.workDir.appendingPathComponent("home")
        let chain = tmpHome.appendingPathComponent("Library/Keychains/login.keychain-db").path
        for d in ["Library/Keychains", "Library/Preferences"] {
            try fm.createDirectory(at: tmpHome.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        func security(_ args: [String]) -> (Int32, String) {
            Happ.run("/usr/bin/env", ["HOME=\(tmpHome.path)", "/usr/bin/security"] + args)
        }
        // Without a default Keychain macOS would put a "Keychain Not Found" window on the screen, so no Keychain, no sign-in.
        for step in [["create-keychain", "-p", UUID().uuidString, chain], ["set-keychain-settings", chain],
                     ["list-keychains", "-d", "user", "-s", chain], ["default-keychain", "-d", "user", "-s", chain]] {
            let (rc, _) = security(step)
            guard rc == 0 else {
                throw SwitchError.message(L("Could not prepare a temporary Keychain (\(step[0]), code \(rc)).",
                                            "Не удалось подготовить временную связку ключей (\(step[0]), код \(rc))."))
            }
        }
        defer { _ = security(["delete-keychain", chain]) }
        let r = try await session.run(binary, ["login"], env: ["HOME": tmpHome.path])
        guard r.rc == 0 else { throw SwitchError.message(BrowserSignIn.reason(r.output)) }
        let (rc, raw) = security(["find-generic-password", "-s", liveKeychainService, "-a", liveKeychainAccount, "-w"])
        let inFile = fallbackFiles.lazy.compactMap {  // where agy keeps the login when the Keychain refuses it
            try? String(contentsOf: tmpHome.appendingPathComponent(".gemini/" + $0.path.dropFirst(geminiDir.path.count + 1)), encoding: .utf8)
        }.first
        guard let payload = (rc == 0 ? parsePayload(raw) : nil) ?? inFile.flatMap(parsePayload), payload.hasToken else {
            throw SwitchError.message(L("The sign-in finished, but Antigravity did not save a login.",
                                        "Вход завершён, но Antigravity не сохранил данные входа."))
        }
        return payload
    }

    /// The account and plan of a login, asked from Google when the payload does not name them.
    static func describe(_ payload: ParsedPayload) async -> (email: String?, plan: String?) {
        guard !fakeClaude, let token = payload.accessToken, !token.isEmpty else { return (payload.email, nil) }
        let session = googleSession()
        defer { session.invalidateAndCancel() }
        var email = payload.email
        if email == nil { email = await fetchEmail(session, token) }
        return (email, await fetchPlan(session, token))
    }

    static func defaultDisplayName(for email: String) -> String {
        let local = email.split(separator: "@").first.map(String.init) ?? email
        return local.isEmpty ? email : local
    }

    /// Syncs the live Keychain credential back to a matching saved account so fresh tokens are never lost.
    /// Refuses to overwrite a saved profile if the live payload is invalid, missing tokens, or has mismatched JWT email.
    @discardableResult
    static func syncLiveToMatchingProfile(in profiles: Profiles) -> AntigravityAccount? {
        guard let live = readLivePayload(), let email = live.email else { return nil }
        if let err = validatePayload(live) {
            Log.write("WARN antigravity syncLive refused (\(CodexAccounts.emailUuid(email))): \(err)")
            return nil
        }
        guard let idx = profiles.store.antigravityAccounts.firstIndex(where: { $0.email.lowercased() == email }) else {
            return nil
        }
        let existing = profiles.store.antigravityAccounts[idx]
        if let stored = readStoredPayload(for: existing), stored.jsonString == live.jsonString {
            return existing
        }
        do {
            try writeStoredPayloadJson(live.jsonString, for: existing)
            profiles.store.antigravityAccounts[idx].savedAt = Date()
            profiles.save()
            return profiles.store.antigravityAccounts[idx]
        } catch {
            Log.write("WARN antigravity syncLive write failed (\(CodexAccounts.emailUuid(email))): \(error.localizedDescription)")
            return nil
        }
    }

    /// Saves the currently signed-in Antigravity Keychain account into `Claude Switcher`.
    @discardableResult
    static func saveCurrent(in profiles: Profiles, name: String? = nil, planName: String? = nil) throws -> AntigravityAccount? {
        guard let live = readLivePayload(), let email = live.email else { return nil }
        if let err = validatePayload(live) {
            throw SwitchError.message(L("Current Antigravity Keychain entry is invalid (\(err)).",
                                        "Текущая запись Antigravity в связке ключей некорректна (\(err))."))
        }
        return try save(live.jsonString, email: email, name: name, planName: planName, in: profiles)
    }

    /// Saves a login under its e-mail: a new account, or fresh credentials for the one already in the list.
    static func save(_ payloadJson: String, email: String, name: String?, planName: String?, in profiles: Profiles) throws -> AntigravityAccount {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let idx = profiles.store.antigravityAccounts.firstIndex { $0.email.lowercased() == email }
        var account = idx.map { profiles.store.antigravityAccounts[$0] }
            ?? AntigravityAccount(id: UUID().uuidString, name: defaultDisplayName(for: email), email: email)
        if !name.isEmpty { account.name = name }
        if let planName, !planName.isEmpty { account.planName = planName }
        account.savedAt = Date()
        try writeStoredPayloadJson(payloadJson, for: account)
        if let idx { profiles.store.antigravityAccounts[idx] = account } else { profiles.store.antigravityAccounts.append(account) }
        profiles.save()
        return account
    }

    /// Validates a refresh token against Google OAuth and saves/updates the account in `Claude Switcher`.
    @discardableResult
    static func addByRefreshToken(_ refreshToken: String, name: String?, in profiles: Profiles) async throws -> (account: AntigravityAccount, hasAicodeScope: Bool) {
        let ex = try await exchangeRefreshToken(refreshToken)
        return (try save(ex.payloadJson, email: ex.email, name: name, planName: ex.planName, in: profiles), ex.hasAicodeScope)
    }

    static func discover(in profiles: Profiles) -> [DiscoveredAntigravityAccount] {
        let livePayload = readLivePayload()
        let liveValidEmail: String? = livePayload.flatMap { validatePayload($0) == nil ? $0.email : nil }
        let (names, _) = CodexAccounts.displayNames()
        var out: [DiscoveredAntigravityAccount] = []
        var seenEmails = Set<String>()
        for a in profiles.store.antigravityAccounts {
            let e = a.email.lowercased()
            seenEmails.insert(e)
            let err = storedPayloadError(for: a)
            let hasCred = (err == nil) && (readStoredPayload(for: a) != nil)
            let customName = names[e] ?? a.name
            out.append(DiscoveredAntigravityAccount(
                saved: a,
                email: e,
                displayName: customName.isEmpty ? defaultDisplayName(for: e) : customName,
                planName: a.planName,
                isActive: liveValidEmail == e,
                hasStoredCredential: hasCred,
                poisonedReason: err
            ))
        }
        if let liveValidEmail, !seenEmails.contains(liveValidEmail) {
            let customName = names[liveValidEmail] ?? defaultDisplayName(for: liveValidEmail)
            out.append(DiscoveredAntigravityAccount(
                saved: nil,
                email: liveValidEmail,
                displayName: customName,
                planName: nil,
                isActive: true,
                hasStoredCredential: true,
                poisonedReason: nil
            ))
        }
        return out
    }
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let profiles = Profiles()
    var statusItem: NSStatusItem!
    var busy = false
    /// The Codex or Antigravity sign-in now waiting for the browser.
    var signIn: BrowserSignIn?
    var suppressLaunchPromptUntil = Date.distantPast
    var suppressT3LaunchPromptUntil = Date.distantPast
    var managedClaudeLaunchPids = Set<pid_t>()
    var managedT3LaunchPids = Set<pid_t>()
    var watcher: ClaudeLogWatcher!
    /// After a switch we wait to see whether the server accepts the login we put in place for this account.
    var expecting: (uuid: String, until: Date)?
    var autosaveWork: DispatchWorkItem?
    var declinedUuids = Set<String>()
    var promptOpen = false
    var lastAlert: String?
    /// The text of the last alert (self-test only, like lastAlert).
    var lastAlertText: String?

    func applicationDidFinishLaunching(_ n: Notification) {
        _ = profiles.syncLiveCliToMatchingProfile()
        _ = AntigravityAccounts.syncLiveToMatchingProfile(in: profiles)
        // usage/core.py (switch_timeline) parses this line: do not reword the start or "in Claude now: <uuid>".
        // Builds before November 2026 wrote it in Russian ("в Claude сейчас"); core.py accepts both forms.
        let agNowUid = AntigravityAccounts.currentEmail().map(CodexAccounts.emailUuid) ?? "nobody"
        let liveCliValidation = ClaudeCLI.liveValidation()
        let liveCliLog: String
        switch liveCliValidation {
        case .valid(let u, _, _): liveCliLog = u
        case .invalid(let reason): liveCliLog = "nobody (mismatch: \(reason))"
        case nil: liveCliLog = "nobody"
        }
        let accountsLog = profiles.store.accounts.map { a -> String in
            let cliTag: String
            switch profiles.cliLoginStatus(a) {
            case .valid: cliTag = "[cli]"
            case .missing: cliTag = ""
            case .poisoned: cliTag = "[cli-poisoned]"
            }
            return "\(a.name)=\(a.accountUuid ?? "-")\(a.needsRelogin == true ? "(needs sign-in)" : "")\(cliTag)"
        }.joined(separator: ", ")
        Log.write("=== Claude Switcher started. Accounts: \(accountsLog); in Claude now: \(profiles.currentUuid() ?? "nobody"); Claude \(Claude.running == nil ? "closed" : "open"); in CLI now: \(liveCliLog); T3Code \(T3Code.running == nil ? "closed" : "open"); Antigravity: \(agNowUid) (\(profiles.store.antigravityAccounts.count) saved)")
        watcher = ClaudeLogWatcher { [weak self] e in self?.handle(e) }
        watcher.start()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        statusItem.menu = menu
        updateTooltip()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)

        // First launch: right away offer to save the account that is signed in.
        if profiles.store.accounts.isEmpty, profiles.currentUuid() != nil {
            DispatchQueue.main.async { self.addCurrentAccount() }
        }
    }

    /// The app is reopened (from Spotlight / Finder / Dock): show the account picker.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPicker(reason: Claude.running == nil ? L("Which account should Claude open?", "В какой аккаунт зайти?")
                                                  : L("Switch the Claude account?", "Переключить аккаунт Claude?"))
        return false
    }

    /// Draws the menu bar icon in the selected variant (and the current account's letter, if needed).
    func applyMenuIcon() {
        guard let b = statusItem?.button else { return }
        let icon = MenuIcon.find(profiles.store.menuIcon)
        b.image = icon.make()
        b.imagePosition = .imageLeading
        if icon.showsLetter, let cur = profiles.currentUuid().flatMap({ profiles.account(withUuid: $0) }),
           let ch = cur.name.first {
            b.attributedTitle = NSAttributedString(string: String(ch).uppercased(),
                attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .baselineOffset: 0.5])
        } else {
            b.title = ""
        }
    }

    func updateTooltip() {
        applyMenuIcon()
        let cur = profiles.currentUuid().flatMap { profiles.account(withUuid: $0) }
        statusItem?.button?.toolTip = "Claude: " + (cur?.name ?? L("account not saved", "аккаунт не сохранён"))
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        _ = profiles.syncLiveCliToMatchingProfile()
        _ = AntigravityAccounts.syncLiveToMatchingProfile(in: profiles)
        menu.removeAllItems()
        let curUuid = profiles.currentUuid()
        let liveCliValidation = ClaudeCLI.liveValidation()
        let curCliUuid: String? = {
            if case .valid(let u, _, _) = liveCliValidation { return u }
            return nil
        }()
        let current = curUuid.flatMap { profiles.account(withUuid: $0) }

        let header = NSMenuItem(title: L("Claude accounts", "Аккаунты Claude"), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if profiles.store.accounts.isEmpty {
            let empty = NSMenuItem(title: L("No saved accounts yet", "Пока нет сохранённых аккаунтов"), action: nil, keyEquivalent: "")
            empty.isEnabled = false; menu.addItem(empty)
        }
        let pollStatuses = UsageCollector.accountPollStatuses()
        func isAccountUnavailable(_ a: Account) -> Bool {
            if a.needsRelogin == true { return true }
            if let u = a.accountUuid?.lowercased(), pollStatuses[u] == "auth_rejected" { return true }
            return false
        }
        // Available accounts first, unavailable (on hold / auth_rejected / logged out) separated below.
        let orderedAccounts = profiles.store.accounts.filter { !isAccountUnavailable($0) }
            + profiles.store.accounts.filter { isAccountUnavailable($0) }
        let menuFont = NSFont.menuFont(ofSize: 0)
        for (i, a) in orderedAccounts.enumerated() {
            let unavailable = isAccountUnavailable(a)
            let cliStatus = profiles.cliLoginStatus(a)
            let baseText = a.name + (a.useHapp == true ? "  · VPN" : "")
            let statusText: String
            let statusColor: NSColor?
            if unavailable {
                if case .poisoned = cliStatus {
                    statusText = L(" · unavailable · CLI token mismatch", " · недоступен · конфликт CLI")
                } else {
                    statusText = L(" · unavailable (sign in again)", " · недоступен (нужен вход)")
                }
                statusColor = .systemRed
            } else {
                switch cliStatus {
                case .valid:
                    statusText = ""
                    statusColor = nil
                case .missing:
                    statusText = L(" · CLI sign-in needed", " · нужен вход CLI")
                    statusColor = .systemOrange
                case .poisoned:
                    statusText = L(" · CLI token mismatch (re-sign in)", " · конфликт токена CLI (нужен вход)")
                    statusColor = .systemRed
                }
            }
            let fullTitle = baseText + statusText
            let item = NSMenuItem(title: fullTitle, action: #selector(pickAccount(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : "")
            if unavailable || statusColor != nil {
                let attr = NSMutableAttributedString(
                    string: baseText,
                    attributes: [.font: menuFont, .foregroundColor: unavailable ? NSColor.secondaryLabelColor : NSColor.labelColor]
                )
                if !statusText.isEmpty, let statusColor {
                    attr.append(NSAttributedString(
                        string: statusText,
                        attributes: [.font: menuFont, .foregroundColor: statusColor]
                    ))
                }
                item.attributedTitle = attr
            }
            item.target = self
            item.representedObject = a.id
            item.state = (a.id == current?.id) ? .on : .off
            item.isEnabled = !busy
            menu.addItem(item)
        }
        if case .invalid = liveCliValidation {
            let warnNote = NSMenuItem(
                title: L("⚠ T3 Code / CLI token mismatch — re-sign in needed", "⚠ Конфликт токена T3 Code / CLI — нужен повторный вход"),
                action: nil, keyEquivalent: ""
            )
            warnNote.isEnabled = false
            menu.addItem(warnNote)
        } else if let curUuid, curCliUuid?.caseInsensitiveCompare(curUuid) != .orderedSame {
            let cliName = curCliUuid.flatMap { profiles.account(withUuid: $0)?.name } ?? (curCliUuid != nil ? ClaudeCLI.currentEmail() : nil) ?? L("not signed in", "нет входа")
            let syncNote = NSMenuItem(title: L("T3 Code / CLI now: \(cliName)", "В T3 Code / CLI сейчас: \(cliName)"), action: nil, keyEquivalent: "")
            syncNote.isEnabled = false
            menu.addItem(syncNote)
        }
        menu.addItem(.separator())

        // Codex accounts (hidden when Codex has no account on this Mac)
        let codex = CodexAccounts.discover()
        if !codex.isEmpty {
            let codexHeader = NSMenuItem(title: L("Codex accounts", "Аккаунты Codex"), action: nil, keyEquivalent: "")
            codexHeader.isEnabled = false
            menu.addItem(codexHeader)
            for c in codex {
                let title = c.displayName + (c.planName.map { "  · \($0)" } ?? "")
                let item = NSMenuItem(title: title, action: #selector(pickCodexAccount(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = c.key
                item.state = c.isActive ? .on : .off
                item.toolTip = c.email
                item.isEnabled = !busy && (c.isActive || c.promoteTarget != nil)
                menu.addItem(item)
            }
            if CodexAccounts.identityIntegrityError(authFile: CodexAccounts.authFile) != nil {
                let warnCodex = NSMenuItem(
                    title: L("⚠ Codex auth.json token mismatch — re-sign in needed", "⚠ Конфликт токенов в Codex auth.json — нужен повторный вход"),
                    action: nil, keyEquivalent: ""
                )
                warnCodex.isEnabled = false
                menu.addItem(warnCodex)
            }
            menu.addItem(.separator())
        }

        // Antigravity accounts (shown when saved or live Antigravity login exists)
        let agAccounts = AntigravityAccounts.discover(in: profiles)
        if !agAccounts.isEmpty {
            let agHeader = NSMenuItem(title: L("Antigravity accounts", "Аккаунты Antigravity"), action: nil, keyEquivalent: "")
            agHeader.isEnabled = false
            menu.addItem(agHeader)
            for ag in agAccounts {
                let errSuffix = ag.poisonedReason != nil ? L(" · token mismatch", " · конфликт токена") : ""
                let title = ag.displayName + (ag.planName.map { "  · \($0)" } ?? "") + errSuffix
                let item = NSMenuItem(title: title, action: #selector(pickAntigravityAccount(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ag.key
                item.state = ag.isActive ? .on : .off
                item.toolTip = ag.email
                item.isEnabled = !busy && ag.poisonedReason == nil && (ag.isActive || ag.hasStoredCredential)
                menu.addItem(item)
            }
            if let liveAg = AntigravityAccounts.readLivePayload(), AntigravityAccounts.validatePayload(liveAg) != nil {
                let warnAg = NSMenuItem(
                    title: L("⚠ Antigravity token mismatch — re-add account", "⚠ Конфликт токена Antigravity — добавьте аккаунт заново"),
                    action: nil, keyEquivalent: ""
                )
                warnAg.isEnabled = false
                menu.addItem(warnAg)
            }
            menu.addItem(.separator())
        }

        if curUuid != nil && current == nil {
            add(menu, L("Save current account…", "Сохранить текущий аккаунт…"), #selector(addCurrentAccountAction))
        }
        if let s = signIn {
            add(menu, L("Cancel \(s.provider) sign-in (waiting for the browser)", "Отменить вход в \(s.provider) (жду браузер)"), #selector(cancelSignIn)).isEnabled = true
        } else {
            let signInItem = NSMenuItem(title: L("Sign in to a new account", "Войти в новый аккаунт"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.autoenablesItems = false
            add(sub, "Claude…", #selector(addNewAccount)).toolTip = L("Claude restarts on its sign-in screen", "Claude перезапустится на экране входа")
            add(sub, L("Claude via ClaudeVPN…", "Claude через ClaudeVPN…"), #selector(addNewAccountViaHapp)).isEnabled = !busy && Happ.installed
            sub.addItem(.separator())
            add(sub, "Codex…", #selector(addCodexAccountAction)).toolTip = L("Sign in with ChatGPT in the browser", "Вход через ChatGPT в браузере")
            sub.addItem(.separator())
            add(sub, "Antigravity…", #selector(addAntigravityAccountAction)).toolTip = L("Sign in with Google in the browser", "Вход через Google в браузере")
            add(sub, L("Antigravity by token…", "Antigravity по токену…"), #selector(addAntigravityByTokenAction))
            signInItem.submenu = sub; menu.addItem(signInItem)
        }

        if !profiles.store.accounts.isEmpty || !profiles.store.antigravityAccounts.isEmpty {
            let manage = NSMenuItem(title: L("Manage accounts", "Управление"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for a in profiles.store.accounts {
                let m = NSMenuItem(title: a.name, action: nil, keyEquivalent: "")
                let s = NSMenu()
                let cliTitle = profiles.hasCliLogin(a)
                    ? L("Re-sign in CLI / T3 Code…", "Обновить вход CLI / T3 Code…")
                    : L("Sign in CLI / T3 Code…", "Войти в CLI / T3 Code…")
                let c = NSMenuItem(title: cliTitle, action: #selector(signInCliForAccount(_:)), keyEquivalent: "")
                c.target = self; c.representedObject = a.id; c.isEnabled = !busy; s.addItem(c)
                let r = NSMenuItem(title: L("Rename…", "Переименовать…"), action: #selector(renameAccount(_:)), keyEquivalent: "")
                r.target = self; r.representedObject = a.id; s.addItem(r)
                let v = NSMenuItem(title: L("Connect ClaudeVPN", "Подключать ClaudeVPN"), action: #selector(toggleHapp(_:)), keyEquivalent: "")
                v.target = self; v.representedObject = a.id; v.state = a.useHapp == true ? .on : .off
                v.isEnabled = Happ.installed; s.addItem(v)
                let d = NSMenuItem(title: L("Remove from list…", "Удалить из списка…"), action: #selector(deleteAccount(_:)), keyEquivalent: "")
                d.target = self; d.representedObject = a.id; s.addItem(d)
                m.submenu = s; sub.addItem(m)
            }
            if !profiles.store.antigravityAccounts.isEmpty {
                if !profiles.store.accounts.isEmpty { sub.addItem(.separator()) }
                let agHdr = NSMenuItem(title: "Antigravity", action: nil, keyEquivalent: "")
                agHdr.isEnabled = false; sub.addItem(agHdr)
                for ag in profiles.store.antigravityAccounts {
                    let m = NSMenuItem(title: ag.name + (ag.planName.map { " · \($0)" } ?? ""), action: nil, keyEquivalent: "")
                    m.toolTip = ag.email
                    let s = NSMenu()
                    let r = NSMenuItem(title: L("Rename…", "Переименовать…"), action: #selector(renameAntigravityAccount(_:)), keyEquivalent: "")
                    r.target = self; r.representedObject = ag.id; s.addItem(r)
                    let d = NSMenuItem(title: L("Remove from list…", "Удалить из списка…"), action: #selector(deleteAntigravityAccount(_:)), keyEquivalent: "")
                    d.target = self; d.representedObject = ag.id; s.addItem(d)
                    m.submenu = s; sub.addItem(m)
                }
            }
            manage.submenu = sub; menu.addItem(manage)
        }
        menu.addItem(.separator())

        let iconItem = NSMenuItem(title: L("Menu bar icon", "Значок в строке меню"), action: nil, keyEquivalent: "")
        let iconMenu = NSMenu()
        for icon in MenuIcon.all {
            let i = NSMenuItem(title: icon.title, action: #selector(pickMenuIcon(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = icon.id
            i.image = icon.make()
            i.state = icon.id == MenuIcon.find(profiles.store.menuIcon).id ? .on : .off
            iconMenu.addItem(i)
        }
        iconItem.submenu = iconMenu; menu.addItem(iconItem)

        let ask = add(menu, L("Ask for an account when Claude starts", "Спрашивать аккаунт при запуске Claude"), #selector(toggleAsk))
        ask.state = profiles.store.askOnClaudeLaunch ? .on : .off
        let askT3 = add(menu, L("Confirm before restarting busy T3 Code", "Спрашивать перед перезапуском занятого T3 Code"), #selector(toggleAskBusyT3))
        askT3.state = profiles.store.askBeforeRestartingBusyT3 ? .on : .off
        let login = add(menu, L("Open at login", "Запускать при входе в систему"), #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add(menu, L("Open profiles folder", "Открыть папку с профилями"), #selector(openStore))
        add(menu, L("Open log", "Открыть журнал"), #selector(openLog))
        menu.addItem(.separator())
        add(menu, L("Quit Claude Switcher", "Выйти из Claude Switcher"), #selector(quitSelf), key: "q")
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self; i.isEnabled = !busy; menu.addItem(i); return i
    }

    // MARK: actions

    @objc func pickAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let a = profiles.store.accounts.first(where: { $0.id == id }) else { return }
        Task { await switchTo(a) }
    }

    @objc func pickCodexAccount(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let c = CodexAccounts.discover().first(where: { $0.key == key }) else { return }
        guard !c.isActive else { Log.write("codex switch: “\(c.displayName)” is already the active Codex account"); return }
        Task { await switchCodexTo(c) }
    }

    /// Makes `target` the system Codex account (~/.codex/auth.json) with CodexBar's `promote`. T3 Code runs
    /// Codex with the account it started with, so it is restarted around the swap (after the busy check).
    func switchCodexTo(_ target: CodexAccount) async {
        guard !busy else { Log.write("codex switch to “\(target.displayName)” rejected: another switch is in progress"); return }
        guard let arg = target.promoteTarget else {
            alert(L("Cannot switch Codex", "Не удалось переключить Codex"),
                  L("“\(target.displayName)” is not one of CodexBar's saved accounts. Add it in CodexBar first.",
                    "«\(target.displayName)» нет среди сохранённых аккаунтов CodexBar. Сначала добавьте его в CodexBar."))
            return
        }
        guard fm.isExecutableFile(atPath: CodexAccounts.cliPath) else {
            Log.write("ERROR codex switch: CodexBarCLI not found at \(CodexAccounts.cliPath)")
            alert(L("CodexBar not found", "CodexBar не найден"),
                  L("Switching Codex accounts needs CodexBar in /Applications.", "Для смены аккаунта Codex нужен CodexBar в /Applications."))
            return
        }
        let beforeIdent = CodexAccounts.identity(authFile: CodexAccounts.authFile)
        let before = beforeIdent?.id
        let discovered = CodexAccounts.discover()
        // ids of the other listed accounts: an e-mail-only target must not "land" on one of them
        let otherIds = Set(discovered.compactMap(\.accountId).filter { $0 != target.accountId })
        let emailUnique = target.email.map { e in discovered.filter { $0.email == e }.count <= 1 } ?? false
        let t3WasOpen = T3Code.isRunningNow
        Log.write("codex switch: “\(target.displayName)” (\(target.accountId ?? "-"), \(target.managedId != nil ? "managed id" : "by e-mail")), Codex now \(before ?? beforeIdent?.email.map { _ in "an e-mail-only account" } ?? "nobody"), T3Code \(t3WasOpen ? "open" : "closed")")
        // Taken before the confirmation: its dialog runs the event loop, and a second switch must not start there.
        busy = true; defer { busy = false }
        if t3WasOpen {
            guard confirmBusyT3RestartIfNeeded() else { return }
            guard await T3Code.quit() else { Log.write("codex switch aborted: T3 Code did not quit"); return }
        }
        let r = await CodexAccounts.promote(arg)
        let afterIdent = CodexAccounts.identity(authFile: CodexAccounts.authFile)
        let integrityErr = CodexAccounts.identityIntegrityError(authFile: CodexAccounts.authFile)
        let after = afterIdent?.id
        let sameEmail = target.email != nil && afterIdent?.email == target.email
        let idLanded: Bool
        if let want = target.accountId {
            // by id; an auth.json that names no id counts by its e-mail only when that e-mail is unique
            idLanded = after == want || (after == nil && sameEmail && emailUnique)
        } else {
            idLanded = sameEmail && (after == nil || !otherIds.contains(after!))
        }
        let landed = idLanded && integrityErr == nil
        func clip(_ s: String) -> String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            return t.count > 300 ? String(t.prefix(300)) + "…" : t
        }
        Log.write("codex switch: promote rc=\(r.exitCode)\(r.stderr.isEmpty ? "" : ", stderr: \(clip(r.stderr))"), Codex now \(after ?? (afterIdent == nil ? "nobody" : "an e-mail-only account"))\(integrityErr.map { ", integrityError=\($0)" } ?? ""), landed=\(landed)")
        var t3LaunchedPid: pid_t?
        if t3WasOpen {
            // relaunched whether or not the promote worked: T3 Code was closed for this switch only
            suppressT3LaunchPromptUntil = Date().addingTimeInterval(30)
            t3LaunchedPid = await T3Code.launchAndWait(onConfirmedPid: { [weak self] pid in
                self?.managedT3LaunchPids.insert(pid)
            })
        }
        let t3LaunchFailed = t3WasOpen && !fakeClaude && t3LaunchedPid == nil
        guard r.ok, landed else {
            // what auth.json holds now, read again: the alert names it instead of assuming the previous account
            let now = CodexAccounts.identity(authFile: CodexAccounts.authFile)
            let nowAccount = CodexAccounts.discover().first { $0.isActive }
            let unchanged = now?.id == beforeIdent?.id && now?.email == beforeIdent?.email
            let nowName = nowAccount?.displayName ?? now?.email ?? now?.id
            Log.write("ERROR codex switch to “\(target.displayName)” failed (rc=\(r.exitCode), auth.json \(unchanged ? "unchanged" : "now has \(now?.id ?? (now == nil ? "nobody" : "an e-mail-only account"))"))")
            if !unchanged, let nowAccount {
                UsageCollector.triggerAfterSwitch(uuid: nowAccount.stateUuid, label: nowAccount.displayName, provider: "codex")
            }
            let detail = clip(r.stderr.isEmpty ? r.stdout : r.stderr)
            let state: String
            if now == nil {
                state = L("Codex has no signed-in account now.", "Сейчас в Codex не выполнен вход ни в один аккаунт.")
            } else if unchanged {
                state = L("Codex is still signed in to “\(nowName ?? "?")”, as before.",
                          "В Codex по-прежнему аккаунт «\(nowName ?? "?")».")
            } else {
                state = L("Codex is now signed in to “\(nowName ?? "?")”.", "Сейчас в Codex аккаунт «\(nowName ?? "?")».")
            }
            let t3Note: String
            if t3LaunchFailed {
                t3Note = L("\n\nT3 Code did not reopen automatically. Open it manually (details are in the log).",
                           "\n\nT3 Code не смог открыться сам. Откройте его вручную (подробности в журнале).")
            } else if t3WasOpen {
                t3Note = L("\n\nT3 Code has been restarted and will use the account Codex has now.",
                           "\n\nT3 Code перезапущен и будет работать с аккаунтом, который сейчас в Codex.")
            } else {
                t3Note = ""
            }
            alert(L("Could not switch Codex", "Не удалось переключить Codex"),
                  (integrityErr != nil
                        ? L("Codex auth.json failed token integrity verification (\(integrityErr!)).",
                            "Токены в Codex auth.json не прошли проверку целостности (\(integrityErr!)).")
                        : (r.ok ? L("CodexBar reported success, but Codex is not signed in to “\(target.displayName)”.",
                                    "CodexBar сообщил об успехе, но в Codex не аккаунт «\(target.displayName)».")
                                : L("CodexBar could not make “\(target.displayName)” the Codex account (exit code \(r.exitCode)).",
                                    "CodexBar не смог сделать «\(target.displayName)» аккаунтом Codex (код \(r.exitCode))."))) +
                  "\n\n" + state +
                  (detail.isEmpty ? "" : "\n\n" + detail) +
                  t3Note)
            return
        }
        let landedAccount = CodexAccounts.discover().first { $0.isActive }
        UsageCollector.triggerAfterSwitch(uuid: landedAccount?.stateUuid ?? target.stateUuid, label: target.displayName, provider: "codex")
        if t3LaunchFailed {
            alert(L("Codex switched, but T3 Code did not reopen", "Codex переключён, но T3 Code не открылся"),
                  L("Codex is now signed in to “\(target.displayName)”, but T3 Code did not start after 3 attempts. Check the log (menu → “Open log”).",
                    "В Codex теперь аккаунт «\(target.displayName)», но T3 Code не запустился после 3 попыток. Проверьте журнал (меню → «Открыть журнал»)."))
        }
        Log.write("codex switch: “\(target.displayName)” ready (T3Code \(t3WasOpen ? (t3LaunchFailed ? "relaunch failed" : "relaunched") : "kept closed"))")
    }

    @objc func pickAntigravityAccount(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let ag = AntigravityAccounts.discover(in: profiles).first(where: { $0.key == key }) else { return }
        guard !ag.isActive else { Log.write("antigravity switch: “\(ag.displayName)” is already the active Antigravity account"); return }
        Task { await switchAntigravityTo(ag) }
    }

    /// Makes `target` the live Antigravity account (macOS Keychain `gemini` / `antigravity`).
    /// Preserves the leaving account's live credential, refreshes the target token if expired, and
    /// restarts Antigravity.app and T3 Code around the swap when they were running.
    func switchAntigravityTo(_ target: DiscoveredAntigravityAccount) async {
        guard !busy else { Log.write("antigravity switch to “\(target.displayName)” rejected: another switch is in progress"); return }
        guard let saved = target.saved else {
            alert(L("Cannot switch Antigravity", "Не удалось переключить Antigravity"),
                  L("No saved credentials found for “\(target.displayName)”. Add the account again by token.",
                    "Не найдены сохранённые данные входа для «\(target.displayName)». Добавьте аккаунт заново по токену."))
            return
        }
        if let err = AntigravityAccounts.storedPayloadError(for: saved) {
            Log.write("ERROR antigravity switch refused poisoned profile \(target.stateUuid): \(err)")
            alert(L("Antigravity token mismatch", "Конфликт токена Antigravity"),
                  L("Saved credentials for “\(target.displayName)” did not match this account (\(err)) and were NOT loaded. Re-add this account by token.",
                    "Сохранённые данные для «\(target.displayName)» не совпали с этим аккаунтом (\(err)) и НЕ были загружены. Добавьте аккаунт заново по токену."))
            return
        }
        guard let stored = AntigravityAccounts.readStoredPayload(for: saved) else {
            alert(L("Cannot switch Antigravity", "Не удалось переключить Antigravity"),
                  L("No saved credentials found for “\(target.displayName)”. Add the account again by token.",
                    "Не найдены сохранённые данные входа для «\(target.displayName)». Добавьте аккаунт заново по токену."))
            return
        }
        let beforeEmail = AntigravityAccounts.currentEmail()
        let beforeUid = beforeEmail.map(CodexAccounts.emailUuid) ?? "nobody"
        let agWasOpen = AntigravityApp.isRunningNow
        let t3WasOpen = T3Code.isRunningNow
        Log.write("antigravity switch: “\(target.displayName)” (\(target.stateUuid)), Antigravity now \(beforeUid), AntigravityApp \(agWasOpen ? "open" : "closed"), T3Code \(t3WasOpen ? "open" : "closed")")

        busy = true; defer { busy = false }
        if t3WasOpen {
            guard confirmBusyT3RestartIfNeeded() else { return }
        }

        // Preserve leaving account BEFORE quitting apps or modifying Keychain: abort if saving fails so the leaving login cannot be lost.
        if beforeEmail != nil {
            do {
                _ = try AntigravityAccounts.saveCurrent(in: profiles)
            } catch {
                Log.write("ERROR antigravity switch aborted: could not preserve leaving account \(beforeUid): \(error.localizedDescription)")
                alert(L("Could not save current Antigravity account", "Не удалось сохранить текущий аккаунт Antigravity"),
                      L("Switching was aborted so your current Antigravity login is not lost.\n\n\(error.localizedDescription)",
                        "Переключение отменено, чтобы не потерять текущий вход Antigravity.\n\n\(error.localizedDescription)"))
                return
            }
        }

        // Refresh target access token if expired or expiring within 2 minutes.
        // Abort if Google explicitly rejects the token (`invalid_grant`); allow offline fallback for transient errors.
        var payloadToWrite = stored.jsonString
        var refreshedPlan: String? = nil
        let needsRefresh = !fakeClaude && (stored.expiryDate.map { $0.timeIntervalSinceNow <= 120 } ?? true)
        if needsRefresh, let rt = stored.refreshToken, !rt.isEmpty {
            do {
                let ex = try await AntigravityAccounts.exchangeRefreshToken(rt, base: stored.object)
                guard ex.email.lowercased() == target.email.lowercased() else {
                    Log.write("ERROR antigravity switch aborted: refreshed token email mismatch for \(target.stateUuid)")
                    alert(L("Antigravity token mismatch", "Несоответствие токена Antigravity"),
                          L("The stored refresh token belongs to a different account than “\(target.displayName)”.",
                            "Сохранённый refresh token принадлежит другому аккаунту, а не «\(target.displayName)»."))
                    return
                }
                payloadToWrite = ex.payloadJson
                refreshedPlan = ex.planName
                try? AntigravityAccounts.writeStoredPayloadJson(ex.payloadJson, for: saved)
                if let idx = profiles.store.antigravityAccounts.firstIndex(where: { $0.id == saved.id }) {
                    if let p = refreshedPlan { profiles.store.antigravityAccounts[idx].planName = p }
                    profiles.store.antigravityAccounts[idx].savedAt = Date()
                    profiles.save()
                }
            } catch {
                let msg = error.localizedDescription
                if msg.lowercased().contains("invalid_grant") {
                    Log.write("ERROR antigravity switch aborted: token invalid_grant for \(target.stateUuid)")
                    alert(L("Antigravity token expired or revoked", "Токен Antigravity отозван или недействителен"),
                          L("Google rejected the token for “\(target.displayName)” (invalid_grant). Your current account was left unchanged.",
                            "Google отклонил токен для «\(target.displayName)» (invalid_grant). Текущий аккаунт не изменён."))
                    return
                }
                Log.write("antigravity switch: token refresh before switch failed (will use stored payload): \(msg)")
            }
        }

        // Final pre-write validation (covers both refreshed and offline/cached payload paths).
        guard let finalParsed = AntigravityAccounts.parsePayload(payloadToWrite),
              AntigravityAccounts.validatePayload(finalParsed, expectedEmail: target.email) == nil else {
            let err = AntigravityAccounts.parsePayload(payloadToWrite).flatMap {
                AntigravityAccounts.validatePayload($0, expectedEmail: target.email)
            } ?? "unparseable payload"
            Log.write("ERROR antigravity switch aborted before write for \(target.stateUuid): \(err)")
            alert(L("Antigravity token mismatch", "Конфликт токена Antigravity"),
                  L("Refusing to write Antigravity credentials for “\(target.displayName)”: \(err).",
                    "Отказ записать токен Antigravity для «\(target.displayName)»: \(err)."))
            return
        }

        if agWasOpen {
            guard await AntigravityApp.quit() else { Log.write("antigravity switch aborted: Antigravity did not quit"); return }
        }
        if t3WasOpen {
            guard await T3Code.quit() else {
                Log.write("antigravity switch aborted: T3 Code did not quit")
                if agWasOpen { _ = await AntigravityApp.launchAndWait() }
                return
            }
        }
        await AntigravityApp.waitForCliHelpersToExit()

        // Capture any token refresh performed by Antigravity / agy right as it shut down (only if still matching beforeEmail).
        if let beforeEmail, AntigravityAccounts.currentEmail() == beforeEmail {
            _ = AntigravityAccounts.syncLiveToMatchingProfile(in: profiles)
        }
        let previousLivePayloadJson = AntigravityAccounts.readLivePayload()?.jsonString

        var writeError: String? = nil
        do {
            try AntigravityAccounts.writeLivePayloadJson(payloadToWrite)
            AntigravityAccounts.clearDefaultProjectCache()
        } catch {
            writeError = error.localizedDescription
        }

        let afterPayload = AntigravityAccounts.readLivePayload()
        let afterEmail = afterPayload?.email
        let afterUid = afterEmail.map(CodexAccounts.emailUuid) ?? "nobody"
        let afterValid = afterPayload.map { AntigravityAccounts.validatePayload($0, expectedEmail: target.email) == nil } ?? false
        let landed = (writeError == nil) && afterValid && (afterEmail == target.email.lowercased())
        Log.write("antigravity switch: live now \(afterUid), landed=\(landed)")

        if !landed, let prev = previousLivePayloadJson {
            try? AntigravityAccounts.writeLivePayloadJson(prev)
            Log.write("antigravity switch: rolled back live Keychain to previous account after failed verification")
        }

        if landed {
            AntigravityAccounts.appendSwitchLedger(fromEmail: beforeEmail, toEmail: target.email)
        }

        var agLaunchedPid: pid_t?
        var t3LaunchedPid: pid_t?
        if agWasOpen { agLaunchedPid = await AntigravityApp.launchAndWait() }
        if t3WasOpen {
            suppressT3LaunchPromptUntil = Date().addingTimeInterval(30)
            t3LaunchedPid = await T3Code.launchAndWait(onConfirmedPid: { [weak self] pid in
                self?.managedT3LaunchPids.insert(pid)
            })
        }
        let agLaunchFailed = agWasOpen && !fakeClaude && agLaunchedPid == nil
        let t3LaunchFailed = t3WasOpen && !fakeClaude && t3LaunchedPid == nil

        guard landed else {
            Log.write("ERROR antigravity switch to “\(target.displayName)” failed: \(writeError ?? "live account mismatch")")
            alert(L("Could not switch Antigravity", "Не удалось переключить Antigravity"),
                  writeError ?? L("Keychain does not show “\(target.displayName)” after writing.",
                                  "После записи в связке ключей не оказался аккаунт «\(target.displayName)»."))
            return
        }

        UsageCollector.triggerAfterSwitch(uuid: target.stateUuid, label: target.displayName, provider: "antigravity")
        if t3LaunchFailed || agLaunchFailed {
            let failedApps = [agLaunchFailed ? "Antigravity" : nil, t3LaunchFailed ? "T3 Code" : nil].compactMap { $0 }.joined(separator: " / ")
            alert(L("Antigravity switched, but \(failedApps) did not reopen", "Antigravity переключён, но \(failedApps) не открылся"),
                  L("Antigravity is now signed in to “\(target.displayName)”, but \(failedApps) did not start automatically.",
                    "В Antigravity теперь аккаунт «\(target.displayName)», но \(failedApps) не запустился автоматически."))
        }
        Log.write("antigravity switch: “\(target.displayName)” ready (AntigravityApp \(agWasOpen ? (agLaunchFailed ? "relaunch failed" : "relaunched") : "kept closed"), T3Code \(t3WasOpen ? (t3LaunchFailed ? "relaunch failed" : "relaunched") : "kept closed"))")
    }

    @objc func cancelSignIn() { signIn?.cancel() }
    @objc func addCodexAccountAction() { Task { await addCodexAccount() } }
    @objc func addAntigravityAccountAction() { Task { await addAntigravityAccount() } }

    /// Runs one browser sign-in and reports what went wrong; nil when it did not finish. Nothing is switched here,
    /// so the rest of the menu stays usable while the browser is open.
    private func browserSignIn<T>(_ provider: String, binary: String?, installHint: String, _ body: (BrowserSignIn, String) async throws -> T) async -> T? {
        guard signIn == nil else { return nil }
        let failed = L("Could not sign in to \(provider)", "Не удалось войти в \(provider)")
        guard let binary else {
            Log.write("ERROR \(provider) sign-in: CLI not found")
            alert(failed, installHint)
            return nil
        }
        do {
            let s = try BrowserSignIn(provider: provider)
            signIn = s
            defer { s.cleanUp(); signIn = nil }
            Log.write("\(provider) sign-in: started (\(binary))")
            do { return try await body(s, binary) } catch {
                if s.cancelled { Log.write("\(provider) sign-in: cancelled"); return nil }
                Log.write("ERROR \(provider) sign-in: \(s.timedOut ? "timed out" : error.localizedDescription)")
                alert(failed, s.timedOut ? L("The browser sign-in was not finished within 10 minutes.", "Вход в браузере не завершён за 10 минут.")
                                         : error.localizedDescription)
            }
        } catch { alert(failed, error.localizedDescription) }
        return nil
    }

    func addCodexAccount() async {
        guard let added = await browserSignIn("Codex", binary: CodexAccounts.loginBinary,
                                              installHint: L("The Codex CLI was not found. Install it (brew install codex) and try again.",
                                                             "Не найден Codex CLI. Установите его (brew install codex) и повторите."),
                                              { try await CodexAccounts.signIn($0, binary: $1) }),
              let account = CodexAccounts.discover().first(where: { $0.key == added.key }) else { return }
        Log.write("codex: \(added.isNew ? "added" : "updated") \(account.stateUuid)")
        if account.isActive {
            alert(L("This is the account Codex already uses", "Этот аккаунт уже выбран в Codex"),
                  L("“\(account.displayName)” is active now. To add another one, choose a different ChatGPT account in the browser.",
                    "«\(account.displayName)» сейчас активен. Чтобы добавить другой, выберите в браузере другой аккаунт ChatGPT."))
        } else if offerSwitch(account.displayName, "Codex", isNew: added.isNew) {
            await switchCodexTo(account)
        }
    }

    func addAntigravityAccount() async {
        guard let payload = await browserSignIn("Antigravity", binary: AntigravityAccounts.loginBinary,
                                                installHint: L("The Antigravity CLI (agy) was not found. Install it and try again, or add the account by token.",
                                                               "Не найден Antigravity CLI (agy). Установите его и повторите или добавьте аккаунт по токену."),
                                                { try await AntigravityAccounts.signIn($0, binary: $1) }) else { return }
        var (email, plan) = await AntigravityAccounts.describe(payload)
        if email == nil {
            email = CodexAccounts.norm(ask(L("Which Google account is this?", "Какой это аккаунт Google?"),
                                           L("The sign-in worked, but Google did not name the account. Enter its e-mail.",
                                             "Вход выполнен, но Google не назвал аккаунт. Введите его почту."), defaultValue: ""))
        }
        guard let email, email.contains("@") else { Log.write("antigravity: sign-in not saved, no e-mail"); return }
        do {
            var obj = payload.object
            obj["id_token_email"] = email
            let json = String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]), as: UTF8.self)
            let isNew = !profiles.store.antigravityAccounts.contains { $0.email.lowercased() == email }
            let saved = try AntigravityAccounts.save(json, email: email, name: nil, planName: plan, in: profiles)
            Log.write("antigravity: \(isNew ? "added" : "updated") \(CodexAccounts.emailUuid(email)) (plan=\(plan ?? "-"))")
            // Also for the account in use now: the switch puts the new login in place of the old one.
            guard let account = AntigravityAccounts.discover(in: profiles).first(where: { $0.saved?.id == saved.id }),
                  offerSwitch(account.displayName, "Antigravity", isNew: isNew) else { return }
            await switchAntigravityTo(account)
        } catch {
            Log.write("ERROR antigravity add account: \(error.localizedDescription)")
            alert(L("Could not add Antigravity account", "Не удалось добавить аккаунт Antigravity"), error.localizedDescription)
        }
    }

    private func offerSwitch(_ name: String, _ provider: String, isNew: Bool) -> Bool {
        confirm(isNew ? L("\(provider) account added", "Аккаунт \(provider) добавлен") : L("\(provider) sign-in updated", "Вход в \(provider) обновлён"),
                L("Switch \(provider) to “\(name)” now? You can also do it later from the menu.",
                  "Переключить \(provider) на «\(name)» сейчас? Это можно сделать и позже из меню."),
                ok: L("Switch now", "Переключить"), cancel: L("Later", "Позже"))
    }

    func applicationWillTerminate(_ n: Notification) { signIn?.cancel() }

    @objc func addAntigravityByTokenAction() {
        guard !busy else { return }
        guard let (token, name) = askAntigravityToken() else { return }
        Task {
            guard !busy else { return }
            busy = true; defer { busy = false }
            do {
                // Auto-save currently active live account first so switching back is always one click away.
                if AntigravityAccounts.currentEmail() != nil {
                    _ = try? AntigravityAccounts.saveCurrent(in: profiles)
                }
                let (saved, hasAicode) = try await AntigravityAccounts.addByRefreshToken(token, name: name, in: profiles)
                Log.write("antigravity: added “\(saved.name)” (\(CodexAccounts.emailUuid(saved.email)), plan=\(saved.planName ?? "-"), aicode=\(hasAicode))")
                let warn = hasAicode ? "" : L("\n\nWarning: Google did not return the aicode scope; Antigravity 2.35+ may sign out.",
                                              "\n\nВнимание: у токена нет скоупа aicode; свежий Antigravity 2.35+ может разлогиниваться.")
                alert(L("Antigravity account added", "Аккаунт Antigravity добавлен"),
                      L("Saved “\(saved.name)” (\(saved.email)\(saved.planName.map { " · \($0)" } ?? "")). Select it in the menu to switch.\(warn)",
                        "Сохранён «\(saved.name)» (\(saved.email)\(saved.planName.map { " · \($0)" } ?? "")). Выберите его в меню для переключения.\(warn)"))
            } catch {
                Log.write("ERROR antigravity add token: \(error.localizedDescription)")
                alert(L("Could not add Antigravity account", "Не удалось добавить аккаунт Antigravity"), error.localizedDescription)
            }
        }
    }

    @objc func renameAntigravityAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let idx = profiles.store.antigravityAccounts.firstIndex(where: { $0.id == id }) else { return }
        let cur = profiles.store.antigravityAccounts[idx]
        guard let newName = ask(L("Rename Antigravity account", "Переименовать аккаунт Antigravity"),
                                L("New display name for \(cur.email):", "Новое название для \(cur.email):"),
                                defaultValue: cur.name) else { return }
        profiles.store.antigravityAccounts[idx].name = newName
        profiles.save()
        Log.write("antigravity: renamed \(CodexAccounts.emailUuid(cur.email)) -> “\(newName)”")
    }

    @objc func deleteAntigravityAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let idx = profiles.store.antigravityAccounts.firstIndex(where: { $0.id == id }) else { return }
        let cur = profiles.store.antigravityAccounts[idx]
        guard confirm(L("Remove “\(cur.name)”?", "Удалить «\(cur.name)»?"),
                      L("The saved Antigravity token for \(cur.email) will be removed from Claude Switcher. The currently active Keychain login is not deleted.",
                        "Сохранённый токен Antigravity для \(cur.email) будет удалён из Claude Switcher. Текущий активный вход в связке ключей не удаляется."),
                      ok: L("Remove", "Удалить")) else { return }
        AntigravityAccounts.deleteStoredPayload(for: cur)
        profiles.store.antigravityAccounts.remove(at: idx)
        profiles.save()
        Log.write("antigravity: removed “\(cur.name)” (\(CodexAccounts.emailUuid(cur.email)))")
    }

    func askAntigravityToken() -> (token: String, name: String?)? {
        let a = NSAlert()
        a.messageText = L("Add Antigravity account by refresh token", "Добавить Antigravity по refresh token")
        a.informativeText = L("Paste a Google OAuth refresh token (starts with 1//…). It is verified directly with oauth2.googleapis.com and stored in macOS Keychain.",
                              "Вставьте Google OAuth refresh token (начинается с 1//…). Он проверяется напрямую через oauth2.googleapis.com и хранится в связке ключей macOS.")
        let tokenField = NSSecureTextField(frame: NSRect(x: 0, y: 34, width: 340, height: 24))
        tokenField.placeholderString = "1//0..."
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        nameField.placeholderString = L("Display name (optional, e.g. Ultra #2)", "Название (необязательно, например Ultra #2)")
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
        v.addSubview(tokenField); v.addSubview(nameField)
        a.accessoryView = v
        a.addButton(withTitle: L("Verify & Save", "Проверить и сохранить"))
        a.addButton(withTitle: L("Cancel", "Отмена"))
        a.window.initialFirstResponder = tokenField
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (token, name.isEmpty ? nil : name)
    }

    @objc func addCurrentAccountAction() { addCurrentAccount() }

    func addCurrentAccount() {
        guard profiles.currentUuid() != nil else {
            alert(L("No one is signed in to Claude", "Сейчас в Claude никто не вошёл"),
                  L("Sign in to an account in the Claude app and try again.", "Войдите в аккаунт в приложении Claude и повторите.")); return
        }
        if let existing = profiles.currentUuid().flatMap({ profiles.account(withUuid: $0) }) {
            do { try profiles.saveCurrent(name: nil) } catch { alert(L("Could not save", "Не удалось сохранить"), error.localizedDescription) }
            alert(L("Already saved", "Уже сохранён"),
                  L("This account is already in the list as “\(existing.name)”. Its sign-in data has been updated.",
                    "Этот аккаунт уже есть в списке как «\(existing.name)». Данные входа обновлены."))
            return
        }
        guard let (name, vpn) = askNewAccount(L("What should this account be called?", "Как назвать этот аккаунт?"),
                                                 L("For example, the email you signed in to Claude with.", "Например, почта, с которой вы вошли в Claude.")) else { return }
        do {
            try profiles.saveCurrent(name: name)
            setHapp(name: name, vpn)
            Log.write("saved manually: “\(name)” \(profiles.currentUuid() ?? "-")")
            updateTooltip()
        } catch { Log.write("ERROR saving: \(error.localizedDescription)"); alert(L("Could not save", "Не удалось сохранить"), error.localizedDescription) }
    }

    /// Quit Claude, save the current account, clear the login and open Claude on the sign-in screen.
    @objc func addNewAccount() { startNewAccount(viaHapp: false) }
    @objc func addNewAccountViaHapp() { startNewAccount(viaHapp: true) }

    private static func displayProvider(_ raw: String) -> String {
        switch raw.lowercased() {
        case "claudeagent", "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "cursor": return "Cursor"
        case "opencode": return "OpenCode"
        case "grok": return "Grok"
        case "": return ""
        default: return raw
        }
    }

    func confirmBusyT3RestartIfNeeded() -> Bool {
        guard T3Code.running != nil, !fakeClaude, profiles.store.askBeforeRestartingBusyT3 else { return true }
        let runs = T3Code.activeRuns()
        guard !runs.isEmpty else { return true }
        let list = runs.prefix(6).map { r -> String in
            let title = r.title.isEmpty ? r.threadId : r.title
            let prov = Self.displayProvider(r.provider)
            return prov.isEmpty ? "• \(title)" : "• \(title) — \(prov)"
        }.joined(separator: "\n")
        let extra = runs.count > 6
            ? L("\n…and \(runs.count - 6) more", "\n…и ещё \(runs.count - 6)")
            : ""
        let a = NSAlert()
        a.messageText = L("T3 Code has active tasks (\(runs.count))", "В T3 Code сейчас работают чаты (\(runs.count))")
        a.informativeText = L(
            "Switching the account will restart T3 Code and interrupt these active tasks:\n\n\(list)\(extra)",
            "Смена аккаунта перезапустит T3 Code и прервёт эти активные задачи:\n\n\(list)\(extra)"
        )
        a.showsSuppressionButton = true
        a.suppressionButton?.title = L("Do not ask again (always restart T3 Code)", "Больше не спрашивать (всегда перезапускать T3 Code)")
        a.addButton(withTitle: L("Restart and switch", "Перезапустить и переключить"))
        a.addButton(withTitle: L("Cancel", "Отмена"))
        NSApp.activate(ignoringOtherApps: true)
        let ok = a.runModal() == .alertFirstButtonReturn
        if ok, a.suppressionButton?.state == .on {
            profiles.store.askBeforeRestartingBusyT3 = false
            profiles.save()
            Log.write("t3: user disabled busy-restart confirmation")
        }
        if !ok { Log.write("switch aborted: user cancelled busy T3 Code restart") }
        return ok
    }

    func startNewAccount(viaHapp: Bool) {
        Task {
            guard !busy else { return }
            guard confirmBusyT3RestartIfNeeded() else { return }
            Log.write("new account sign-in\(viaHapp ? " via ClaudeVPN" : ""): starting")
            busy = true; defer { busy = false }
            autosaveWork?.cancel()
            let leaving = profiles.currentUuid().flatMap { profiles.account(withUuid: $0) } ?? profiles.active
            let claudeWasOpen = Claude.running != nil
            let t3WasOpen = T3Code.isRunningNow
            if claudeWasOpen { guard await Claude.quit() else { return } }
            if t3WasOpen { guard await T3Code.quit() else { if claudeWasOpen { Claude.launch() }; return } }
            // Snapshot current Desktop & validated CLI login BEFORE changing VPN or clearing auth.
            do {
                try profiles.initialBackupIfNeeded()
                profiles.cliBackupIfNeeded()
                try saveCurrentBeforeLeaving()
                _ = profiles.syncLiveCliToMatchingProfile()
            } catch {
                Log.write("ERROR saving before new account sign-in: \(error.localizedDescription)")
                alert(L("Error", "Ошибка"), error.localizedDescription)
                if claudeWasOpen { Claude.launch() }
                if t3WasOpen { T3Code.launch() }
                return
            }
            if viaHapp {
                guard await Happ.connect() else {
                    alert(L("ClaudeVPN did not connect", "ClaudeVPN не подключился"),
                          L("Signing in to a new account was cancelled so that you do not sign in without the VPN. Details are in the log.",
                            "Вход в новый аккаунт отменён, чтобы не входить без VPN. Подробности в журнале."))
                    if leaving?.useHapp != true {
                        if claudeWasOpen { Claude.launch() }
                        if t3WasOpen { T3Code.launch() }
                    }
                    return
                }
            } else if Happ.app != nil || Happ.isConnected() {
                guard await Happ.shutdown() else {
                    alert(L("ClaudeVPN did not disconnect", "ClaudeVPN не отключился"),
                          L("Signing in to a new account was stopped so that the account is not tied to the VPN IP. Disconnect ClaudeVPN manually.",
                            "Вход в новый аккаунт остановлен, чтобы он не был связан с IP VPN. Отключите ClaudeVPN вручную."))
                    return
                }
            }
            do {
                try profiles.restore(nil)
                _ = try ClaudeCLI.restoreDetailed(account: nil, profileDir: nil)
                profiles.store.activeId = nil; profiles.save()
            } catch {
                Log.write("ERROR signing in to a new account: \(error.localizedDescription)")
                alert(L("Error", "Ошибка"), error.localizedDescription)
                if (leaving?.useHapp == true) == viaHapp {
                    if claudeWasOpen { Claude.launch() }
                    if t3WasOpen { T3Code.launch() }
                }
                return
            }
            suppressLaunchPromptUntil = Date().addingTimeInterval(20)
            Claude.launch()
            updateTooltip()
        }
    }

    /// Before leaving an account we save its fresh tokens (if the account is unknown, we ask for a name).
    func saveCurrentBeforeLeaving() throws {
        guard let uuid = profiles.currentUuid() else { return }
        if profiles.account(withUuid: uuid) != nil { try profiles.saveCurrent(name: nil); return }
        if let name = ask(L("Save the current account?", "Сохранить текущий аккаунт?"),
                          L("Claude is signed in to an account that is not in the list. What should it be called? (Cancel: do not save.)",
                            "В Claude выполнен вход в аккаунт, которого нет в списке. Как его назвать? (Отмена — не сохранять.)"),
                          defaultValue: "") {
            try profiles.saveCurrent(name: name)
        }
    }

    @discardableResult
    func switchTo(
        _ target: Account,
        forceLaunchClaude: Bool = false,
        offerCliLogin: Bool = true,
        relaunchT3AfterSwitch: Bool = true
    ) async -> Bool {
        guard !busy else { Log.write("switch to “\(target.name)” rejected: another one is in progress"); return false }
        _ = profiles.syncLiveCliToMatchingProfile()
        let curUuid = profiles.currentUuid()
        let curCliUuid = ClaudeCLI.verifiedCurrentUuid()
        let liveCliValidation = ClaudeCLI.liveValidation()
        let desktopMatches = (curUuid != nil && target.accountUuid.map { curUuid!.caseInsensitiveCompare($0) == .orderedSame } == true)
        let cliMatches = (curCliUuid != nil && target.accountUuid.map { curCliUuid!.caseInsensitiveCompare($0) == .orderedSame } == true)
        let claudeWasOpen = Claude.running != nil
        let t3WasOpen = T3Code.isRunningNow
        let cliStateNote: String
        switch liveCliValidation {
        case .valid(let u, _, _): cliStateNote = u
        case .invalid(let reason): cliStateNote = "MISMATCH(\(reason))"
        case nil: cliStateNote = "nobody"
        }
        Log.write("switch: “\(target.name)” (\(target.accountUuid ?? "-")), in Claude now \(curUuid ?? "nobody"), in CLI now \(cliStateNote), Claude \(claudeWasOpen ? "open" : "closed"), T3Code \(t3WasOpen ? "open" : "closed")")
        // Taken before the first await: while VPN service is being checked the main actor is free,
        // and a second switch (or an autosave) must not start in that gap.
        busy = true; defer { busy = false }
        await Happ.ensureService()
        let dead = target.needsRelogin == true
        let needVPN = target.useHapp == true
        let hasAnyVpnAccount = profiles.store.accounts.contains { $0.useHapp == true }
        let relaunchApps = { [weak self] (launchClaude: Bool, launchT3: Bool) in
            guard let self else { return }
            if launchClaude {
                self.suppressLaunchPromptUntil = Date().addingTimeInterval(30)
                Claude.launch(onConfirmedPid: { [weak self] pid in self?.managedClaudeLaunchPids.insert(pid) })
            }
            if launchT3 {
                self.suppressT3LaunchPromptUntil = Date().addingTimeInterval(30)
                T3Code.launch(canRetry: { !self.busy }, onConfirmedPid: { [weak self] pid in self?.managedT3LaunchPids.insert(pid) })
            }
        }

        if desktopMatches && cliMatches && !dead {
            if needVPN, !Happ.isConnected() {
                Log.write("switch: this is the current account, but ClaudeVPN is not connected; reconnecting")
                if t3WasOpen { guard confirmBusyT3RestartIfNeeded() else { return false } }
                async let directIPTask = Happ.publicIP()
                async let qClaude = claudeWasOpen ? Claude.quit() : true
                async let qT3 = t3WasOpen ? T3Code.quit() : true
                let (cOk, tOk, preDirect) = await (qClaude, qT3, directIPTask)
                guard cOk && tOk else {
                    if claudeWasOpen && cOk && !tOk { relaunchApps(true, false) }
                    return false
                }
                guard await Happ.connect(prefetchedDirectIP: preDirect) else {
                    alert(L("ClaudeVPN did not connect", "ClaudeVPN не подключился"),
                          L("Apps were not reopened so that you do not sign in to “\(target.name)” without the VPN. Connect ClaudeVPN manually and choose the account again. Details are in the log.",
                            "Приложения не открыты, чтобы не входить в «\(target.name)» без VPN. Подключите ClaudeVPN вручную и выберите аккаунт ещё раз. Подробности в журнале."))
                    return false
                }
                relaunchApps(claudeWasOpen || forceLaunchClaude, t3WasOpen && relaunchT3AfterSwitch)
                UsageCollector.triggerAfterSwitch(account: target)
                return true
            }
            if !needVPN, Happ.isConnected(), hasAnyVpnAccount {
                Log.write("switch: this is the current direct account, but ClaudeVPN is still connected; disconnecting")
                if t3WasOpen { guard confirmBusyT3RestartIfNeeded() else { return false } }
                async let qClaude = claudeWasOpen ? Claude.quit() : true
                async let qT3 = t3WasOpen ? T3Code.quit() : true
                let (cOk, tOk) = await (qClaude, qT3)
                guard cOk && tOk else {
                    if claudeWasOpen && cOk && !tOk { relaunchApps(true, false) }
                    return false
                }
                guard await Happ.shutdown() else {
                    alert(L("ClaudeVPN did not disconnect", "ClaudeVPN не отключился"),
                          L("Apps were not reopened so that “\(target.name)” does not use the VPN IP. Disconnect ClaudeVPN manually and choose the account again.",
                            "Приложения не открыты, чтобы «\(target.name)» не использовал IP VPN. Отключите ClaudeVPN вручную и выберите аккаунт ещё раз."))
                    return false
                }
                relaunchApps(claudeWasOpen || forceLaunchClaude, t3WasOpen && relaunchT3AfterSwitch)
                UsageCollector.triggerAfterSwitch(account: target)
                return true
            }
            Log.write("switch: this is already the current account in both Desktop and CLI")
            if forceLaunchClaude && !claudeWasOpen {
                relaunchApps(true, false)
            } else if claudeWasOpen && !t3WasOpen {
                Claude.running?.activate()
            }
            return true
        }

        // Ask before interrupting an active generation in T3 Code (unless user disabled the warning).
        if t3WasOpen {
            guard confirmBusyT3RestartIfNeeded() else { return false }
        }

        if dead { Log.write("switch: the saved sign-in for “\(target.name)” is stale, opening the sign-in screen") }
        autosaveWork?.cancel()
        // Quit open apps in parallel, and prefetch direct IP concurrently when switching to a VPN account.
        let shouldPrefetchDirectIP = needVPN && !Happ.isConnected()
        async let preDirectTask: Happ.IPInfo? = shouldPrefetchDirectIP ? Happ.publicIP() : nil
        async let quitClaudeTask = claudeWasOpen ? Claude.quit() : true
        async let quitT3Task = t3WasOpen ? T3Code.quit() : true
        let (claudeQuitOk, t3QuitOk, prefetchedDirectIP) = await (quitClaudeTask, quitT3Task, preDirectTask)
        guard claudeQuitOk else {
            Log.write("switch aborted: Claude did not quit")
            if t3WasOpen && t3QuitOk { relaunchApps(false, true) }
            return false
        }
        guard t3QuitOk else {
            Log.write("switch aborted: T3 Code did not quit")
            if claudeWasOpen { relaunchApps(true, false) }
            return false
        }

        // Preserve leaving account (Desktop + validated CLI) AFTER apps quit and BEFORE changing VPN / restoring target.
        do {
            try profiles.initialBackupIfNeeded()
            profiles.cliBackupIfNeeded()
            try saveCurrentBeforeLeaving()
            _ = profiles.syncLiveCliToMatchingProfile()
        } catch {
            Log.write("ERROR saving current account before switch: \(error.localizedDescription)")
            alert(L("Could not save current account", "Не удалось сохранить текущий аккаунт"),
                  error.localizedDescription)
            relaunchApps(claudeWasOpen, t3WasOpen)
            updateTooltip()
            return false
        }

        let leaving = curUuid.flatMap { profiles.account(withUuid: $0) } ?? profiles.active
        let leavingCli = curCliUuid.flatMap { profiles.account(withUuid: $0) }
        let liveOAuthAccount = ClaudeCLI.liveOAuthAccountUuid().flatMap { profiles.account(withUuid: $0) }
        let leavingNeedsVPN = (leaving?.useHapp == true) || (leavingCli?.useHapp == true) || (liveOAuthAccount?.useHapp == true)
        if needVPN {
            guard Happ.installed else {
                Log.write("ERROR: ClaudeVPN is not installed")
                alert(L("ClaudeVPN not found", "ClaudeVPN не найден"),
                      L("“\(target.name)” needs ClaudeVPN, but /usr/local/libexec/claude-vpn/ctl is missing.",
                        "Для «\(target.name)» нужен ClaudeVPN, но /usr/local/libexec/claude-vpn/ctl не найден."))
                if !leavingNeedsVPN { relaunchApps(claudeWasOpen, t3WasOpen) }
                return false
            }
            guard await Happ.connect(prefetchedDirectIP: prefetchedDirectIP) else {
                alert(L("ClaudeVPN did not connect", "ClaudeVPN не подключился"),
                      L("Switching to “\(target.name)” was cancelled so that you do not sign in without the VPN. Details are in the log (menu → “Open log”).",
                        "Переключение на «\(target.name)» отменено, чтобы не входить без VPN. Подробности в журнале (меню → «Открыть журнал»)."))
                if !leavingNeedsVPN { relaunchApps(claudeWasOpen, t3WasOpen) }
                return false
            }
        } else if leavingNeedsVPN || ((Happ.app != nil || Happ.isConnected()) && hasAnyVpnAccount) {
            // Leaving a VPN account (or ClaudeVPN stayed connected): disconnect and make sure the IP is direct again.
            guard await Happ.shutdown() else {
                alert(L("ClaudeVPN did not disconnect", "ClaudeVPN не отключился"),
                      L("Switching to “\(target.name)” was stopped so that this account does not sign in from the VPN IP. Disconnect ClaudeVPN manually and choose the account again.",
                        "Переключение на «\(target.name)» остановлено, чтобы этот аккаунт не зашёл с IP VPN. Отключите ClaudeVPN вручную и выберите аккаунт ещё раз."))
                return false
            }
        }
        Log.write("switch: apps closed (Claude \(Claude.running == nil ? "ok" : "NO!"), T3Code \(T3Code.running == nil ? "ok" : "NO!")), network ready, putting “\(target.name)” in place")
        var restoreStarted = false
        var cliRestoreResult: ClaudeCLI.RestoreResult = .clearedMissing
        do {
            restoreStarted = true
            if !desktopMatches || dead {
                try profiles.restore(dead ? nil : target)
            }
            cliRestoreResult = try ClaudeCLI.restoreDetailed(account: dead ? nil : target, profileDir: dead ? nil : profiles.profileDir(target))
            profiles.store.activeId = target.id; profiles.save()
        } catch {
            Log.write("ERROR switching: \(error.localizedDescription)")
            // A restore that failed halfway leaves files of two accounts in the Claude folder: put the previous account back.
            var rolledBack = !restoreStarted
            if restoreStarted {
                do {
                    if !desktopMatches { try profiles.restore(leaving) }
                    _ = try ClaudeCLI.restoreDetailed(account: leavingCli, profileDir: leavingCli.map { profiles.profileDir($0) })
                    rolledBack = true
                    Log.write("switch: the files of “\(leaving?.name ?? "empty login")” are back in place")
                } catch let rollbackError {
                    Log.write("ERROR rolling back: \(rollbackError.localizedDescription)")
                }
            }
            // The network is already set up for the target, so apps reopen only if the previous account
            // lives on the same side of the VPN. Otherwise they stay closed: never a mixed login, never the wrong IP.
            let sameSide = (leaving?.useHapp == true) == needVPN
            let reopen = rolledBack && sameSide
            alert(L("Could not switch", "Не удалось переключить"),
                  error.localizedDescription + (reopen ? "" : L("\n\nApps were not reopened. Choose the account again.",
                                                               "\n\nПриложения не открыты. Выберите аккаунт ещё раз.")))
            if reopen { relaunchApps(claudeWasOpen, t3WasOpen) }
            updateTooltip()
            return false
        }
        if !dead, !desktopMatches, let u = target.accountUuid {
            expecting = (u, Date().addingTimeInterval(120))
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.expecting?.uuid == u else { return }
                    self.expecting = nil
                    Log.write("switch confirmed: Claude did not sign out of “\(target.name)” within 2 minutes, config.json has \(self.profiles.currentUuid() ?? "nobody")")
                }
            }
        }

        let shouldLaunchClaude = claudeWasOpen || forceLaunchClaude || (dead && !t3WasOpen)
        relaunchApps(shouldLaunchClaude, false)
        updateTooltip()

        switch cliRestoreResult {
        case .clearedPoisoned(let reason):
            let title = L("CLI token mismatch for “\(target.name)”",
                          "Конфликт CLI-токена для «\(target.name)»")
            let body = L(
                "The saved Claude Code CLI token for “\(target.name)” did not match this account and was NOT loaded (live CLI sign-in was safely cleared).\n\nReason: \(reason)\n\nClick “Sign in now” to open a clean browser sign-in\(needVPN ? " (through ClaudeVPN)" : "").",
                "Сохранённый токен Claude Code CLI для «\(target.name)» не совпал с этим аккаунтом и НЕ был загружен (активный CLI-вход безопасно очищен).\n\nПричина: \(reason)\n\nНажмите «Войти сейчас» — откроется браузер для чистого входа\(needVPN ? " (через ClaudeVPN)" : "")."
            )
            if fakeClaude {
                alert(title, body)
            } else if offerCliLogin && !dead {
                let a = NSAlert()
                a.messageText = title
                a.informativeText = body
                a.addButton(withTitle: L("Sign in now", "Войти сейчас"))
                a.addButton(withTitle: L("Later", "Позже"))
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn {
                    _ = await performCliLogin(for: target, relaunchT3: t3WasOpen && relaunchT3AfterSwitch)
                    UsageCollector.triggerAfterSwitch(account: target)
                    return true
                }
            }
        case .clearedMissing:
            // If the target has no saved CLI login yet, offer a one-time `claude auth login` right now (VPN is already set up).
            if offerCliLogin && !fakeClaude && !dead && (t3WasOpen || !claudeWasOpen) {
                let a = NSAlert()
                a.messageText = L("One-time CLI sign-in needed for “\(target.name)”",
                                  "Нужен разовый вход в CLI / T3 Code для «\(target.name)»")
                a.informativeText = L(
                    "Account switched, but Claude Code CLI (used by T3 Code) does not have a saved sign-in for “\(target.name)” yet.\n\nClick “Sign in now” to open browser sign-in\(needVPN ? " (through ClaudeVPN)" : ""). After you finish, the switcher saves it automatically and won't ask again.",
                    "Аккаунт переключён, но для «\(target.name)» ещё не сохранён вход Claude Code CLI (который использует T3 Code).\n\nНажмите «Войти сейчас» — откроется браузер для входа\(needVPN ? " (уже через ClaudeVPN)" : ""). После входа переключатель сам сохранит токен и больше спрашивать не будет."
                )
                a.addButton(withTitle: L("Sign in now", "Войти сейчас"))
                a.addButton(withTitle: L("Later", "Позже"))
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn {
                    _ = await performCliLogin(for: target, relaunchT3: t3WasOpen && relaunchT3AfterSwitch)
                    UsageCollector.triggerAfterSwitch(account: target)
                    return true
                }
            }
        case .restored:
            break
        }
        let willLaunchT3 = t3WasOpen && relaunchT3AfterSwitch
        if willLaunchT3 { relaunchApps(false, true) }
        UsageCollector.triggerAfterSwitch(account: target)
        let cliOutcome: String
        switch cliRestoreResult {
        case .restored: cliOutcome = "restored"
        case .clearedMissing: cliOutcome = "cleared"
        case .clearedPoisoned: cliOutcome = "cleared (poisoned token rejected)"
        }
        Log.write("switch: “\(target.name)” ready (Claude \(shouldLaunchClaude ? "launched" : "kept closed"), T3Code \(willLaunchT3 ? "launched" : "kept closed"), CLI \(cliOutcome))")
        return true
    }

    @discardableResult
    func performCliLogin(for target: Account, relaunchT3: Bool) async -> Bool {
        // Guarantee VPN matches the target account BEFORE launching `claude auth login` in Terminal.
        let vpn = await Happ.ensureForAccount(target)
        guard vpn.ok else {
            alert(vpn.errorTitle ?? L("ClaudeVPN error", "Ошибка ClaudeVPN"),
                  vpn.errorMessage ?? L("VPN state does not match “\(target.name)”. CLI sign-in cancelled.",
                                        "Состояние VPN не соответствует «\(target.name)». Вход в CLI отменён."))
            return false
        }
        if !ClaudeCLI.launchTerminalLogin(for: target, profileDir: profiles.profileDir(target), relaunchT3: relaunchT3) {
            alert(L("Could not open Terminal", "Не удалось открыть Терминал"),
                  L("Run `claude auth login --claudeai` in Terminal manually.", "Выполните `claude auth login --claudeai` в Терминале вручную."))
            if relaunchT3 {
                suppressT3LaunchPromptUntil = Date().addingTimeInterval(30)
                _ = await T3Code.launchAndWait(onConfirmedPid: { [weak self] pid in
                    self?.managedT3LaunchPids.insert(pid)
                })
            }
            updateTooltip()
            return false
        }
        updateTooltip()
        return true
    }

    @discardableResult
    func signInCli(for a: Account) async -> Bool {
        guard !busy else { return false }
        let curUuid = profiles.currentUuid()
        let needVPN = a.useHapp == true
        let hasAnyVpnAccount = profiles.store.accounts.contains { $0.useHapp == true }
        let t3WasOpen = T3Code.isRunningNow
        let desktopMatches = (curUuid != nil && a.accountUuid.map { curUuid!.caseInsensitiveCompare($0) == .orderedSame } == true)
        let vpnMismatch = (needVPN && !Happ.isConnected()) || (!needVPN && Happ.isConnected() && hasAnyVpnAccount)
        if !desktopMatches || vpnMismatch {
            // Switch first (without opening an extra prompt or relaunching T3) so Desktop profile and ClaudeVPN
            // match the target account before browser login.
            guard await switchTo(a, offerCliLogin: false, relaunchT3AfterSwitch: false) else { return false }
        }
        guard !busy else { return false }
        if T3Code.isRunningNow {
            guard confirmBusyT3RestartIfNeeded() else { return false }
        }
        busy = true; defer { busy = false }
        if T3Code.isRunningNow {
            guard await T3Code.quit() else { return false }
        }
        return await performCliLogin(for: a, relaunchT3: t3WasOpen)
    }

    @objc func signInCliForAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let a = profiles.store.accounts.first(where: { $0.id == id }) else { return }
        Task { _ = await signInCli(for: a) }
    }

    @objc func toggleHapp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let i = profiles.store.accounts.firstIndex(where: { $0.id == id }) else { return }
        let on = profiles.store.accounts[i].useHapp != true
        profiles.store.accounts[i].useHapp = on ? true : nil; profiles.save()
        Log.write("Happ VPN for “\(profiles.store.accounts[i].name)”: \(on ? "on" : "off")")
    }

    @objc func renameAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let i = profiles.store.accounts.firstIndex(where: { $0.id == id }) else { return }
        if let name = ask(L("New name", "Новое имя"), "", defaultValue: profiles.store.accounts[i].name) {
            profiles.store.accounts[i].name = name; profiles.save(); updateTooltip()
        }
    }

    @objc func deleteAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let a = profiles.store.accounts.first(where: { $0.id == id }) else { return }
        if confirm(L("Remove “\(a.name)” from the list?", "Удалить «\(a.name)» из списка?"),
                   L("The saved sign-in will be deleted from the switcher. Nothing changes in Claude itself.",
                     "Сохранённый вход будет удалён из переключателя. В самом Claude ничего не изменится."),
                   ok: L("Remove", "Удалить")) {
            profiles.remove(a); updateTooltip()
        }
    }

    @objc func pickMenuIcon(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        profiles.store.menuIcon = id; profiles.save(); applyMenuIcon()
    }

    @objc func toggleAsk() { profiles.store.askOnClaudeLaunch.toggle(); profiles.save() }

    @objc func toggleAskBusyT3() { profiles.store.askBeforeRestartingBusyT3.toggle(); profiles.save() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { alert(L("That did not work", "Не получилось"), error.localizedDescription) }
    }

    @objc func openStore() {
        try? fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(storeDir)
    }

    @objc func openLog() {
        if !fm.fileExists(atPath: Log.file.path) { Log.write("log created") ; Thread.sleep(forTimeInterval: 0.2) }
        NSWorkspace.shared.open(Log.file)
    }

    @objc func quitSelf() { Log.write("quitting Claude Switcher"); NSApp.terminate(nil) }

    // MARK: Claude sign-in/sign-out events

    func handle(_ e: ClaudeAuthEvent) {
        switch e {
        case .loggedOut(let from):
            autosaveWork?.cancel()
            guard !busy, let from, let a = profiles.account(withUuid: from) else { return }
            let afterSwitch = expecting.map { $0.uuid == from && Date() < $0.until } ?? false
            expecting = nil
            profiles.setNeedsRelogin(uuid: from, true)
            updateTooltip()
            if afterSwitch {
                Log.write("ERROR: the server did not accept the saved sign-in for “\(a.name)”, Claude showed the sign-in screen")
                alert(L("The saved sign-in for “\(a.name)” no longer works", "Сохранённый вход «\(a.name)» больше не действует"),
                      L("Claude opened on the sign-in screen: the server rejected the saved data. This happens if someone logged out of this account in Claude itself: logging out ends the sign-in on the server.\n\nSign in to “\(a.name)” in the Claude window. A minute after you sign in, the switcher saves it again by itself.",
                        "Claude открылся на экране входа: сервер отклонил сохранённые данные. Так бывает, если в самом Claude нажимали «Выйти» из этого аккаунта: выход отменяет вход на сервере.\n\nВойдите в «\(a.name)» в окне Claude. Через минуту после входа переключатель сам сохранит его заново."))
            } else {
                Log.write("logged out of “\(a.name)” in Claude itself: the saved sign-in of this account is now invalid")
                alert(L("You logged out of “\(a.name)” in Claude itself", "Вы вышли из «\(a.name)» в самом Claude"),
                      L("Logging out in Claude ends the sign-in on the server, so the saved copy of “\(a.name)” will not open any more. To get this account back, sign in to it again: the switcher saves the sign-in by itself.\n\nTo change accounts without logging out of the current one, use the switcher menu: “Sign in to a new account…” or pick an account.",
                        "Выход в Claude отменяет вход на сервере, поэтому сохранённая копия «\(a.name)» больше не откроется. Чтобы вернуть этот аккаунт, войдите в него снова: переключатель сохранит вход сам.\n\nЧтобы сменить аккаунт, не выходя из текущего, пользуйтесь меню переключателя: «Войти в новый аккаунт…» или выбор аккаунта."))
            }
        case .loggedIn(_, let to):
            expecting = nil
            scheduleAutosave(uuid: to)
        case .forbidden:
            break
        }
    }

    /// 45 s after sign-in we save the login (Chromium does not flush cookies to disk right away, roughly every 30 s).
    func scheduleAutosave(uuid: String) {
        autosaveWork?.cancel()
        Log.write("signed in to Claude: \(uuid); saving the sign-in in 45 s")
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.autosave(uuid: uuid) } }
        autosaveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: w)
    }

    func autosave(uuid: String) {
        guard !busy else { Log.write("autosave skipped: a switch is in progress"); return }
        guard profiles.currentUuid() == uuid else {
            Log.write("autosave skipped: config.json now has \(profiles.currentUuid() ?? "nobody"), expected \(uuid)"); return
        }
        do {
            if let a = profiles.account(withUuid: uuid) {
                try profiles.saveCurrent(name: nil)
                Log.write("autosave: sign-in for “\(a.name)” updated")
                do { try ClaudeCLI.restoreIfSignedOut(account: a, profileDir: profiles.profileDir(a)) }
                catch { Log.write("ERROR restoring the CLI login after sign-in: \(error.localizedDescription)") }
                UsageCollector.triggerAfterSwitch(account: a)
            } else {
                guard !declinedUuids.contains(uuid), !promptOpen else { return }
                promptOpen = true; defer { promptOpen = false }
                if let (name, vpn) = askNewAccount(L("Claude is signed in to a new account", "В Claude выполнен вход в новый аккаунт"),
                                  L("It is not in the switcher's list. What should it be called? (Cancel: do not save.)",
                                    "Его нет в списке переключателя. Как его назвать? (Отмена — не сохранять.)")) {
                    let saved = try profiles.saveCurrent(name: name)
                    setHapp(name: name, vpn)
                    Log.write("autosave: added account “\(name)” \(uuid)")
                    UsageCollector.triggerAfterSwitch(account: saved)
                } else {
                    declinedUuids.insert(uuid); Log.write("autosave: the user declined to save \(uuid)")
                }
            }
        } catch {
            Log.write("ERROR in autosave: \(error.localizedDescription)")
            alert(L("Could not save the sign-in", "Не удалось сохранить вход"), error.localizedDescription)
        }
        updateTooltip()
    }

    // MARK: account picker when Claude launches

    @objc func appLaunched(_ n: Notification) {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == claudeBundleID {
            guard Claude.isMainProcess(app) else {
                Log.write("launch under the Claude id ignored: not Claude but \(app.executableURL?.path ?? "an unknown file") (pid \(app.processIdentifier))")
                return
            }
            if managedClaudeLaunchPids.remove(app.processIdentifier) != nil { return }
            guard !busy, Date() > suppressLaunchPromptUntil else { return }
            if profiles.store.askOnClaudeLaunch, profiles.store.accounts.count >= 2,
               showPicker(reason: L("Claude is starting. Which account should it open?", "Claude запускается. В какой аккаунт зайти?"), forceLaunchClaude: true) { return }
            // Claude was opened manually in an account that needs the VPN, and Happ is not connected: quit, connect, reopen.
            if let cur = profiles.currentUuid().flatMap({ profiles.account(withUuid: $0) }), cur.useHapp == true, !Happ.isConnected() {
                Log.write("Claude opened in “\(cur.name)” without the VPN: quitting, connecting Happ, reopening")
                Task { await switchTo(cur, forceLaunchClaude: true) }
            }
        } else if app.bundleIdentifier == t3BundleID {
            guard T3Code.isMainProcess(app) else { return }
            if managedT3LaunchPids.remove(app.processIdentifier) != nil { return }
            guard !busy, Date() > suppressT3LaunchPromptUntil else { return }
            let cliAcc = ClaudeCLI.verifiedCurrentUuid().flatMap { profiles.account(withUuid: $0) }
                ?? ClaudeCLI.liveOAuthAccountUuid().flatMap { profiles.account(withUuid: $0) }
                ?? ClaudeCLI.currentUuid().flatMap { profiles.account(withUuid: $0) }
            if let cur = cliAcc, cur.useHapp == true, !Happ.isConnected() {
                Log.write("T3 Code opened in “\(cur.name)” without the VPN: quitting, connecting ClaudeVPN, reopening")
                Task { await switchTo(cur) }
            }
        }
    }

    /// Returns true if an account was chosen (the switch has started).
    @discardableResult
    func showPicker(reason: String, forceLaunchClaude: Bool = false) -> Bool {
        guard !busy else { return false }
        let accounts = profiles.store.accounts
        guard !accounts.isEmpty else { statusItem.button?.performClick(nil); return false }
        Log.write("account picker: “\(reason)”")
        let curUuid = profiles.currentUuid()
        let alert = NSAlert()
        alert.messageText = reason
        alert.informativeText = curUuid.flatMap { profiles.account(withUuid: $0) }.map { L("Current: ", "Сейчас: ") + $0.name } ?? ""
        // The current account goes first (the default button, Enter).
        let ordered = accounts.sorted { ($0.accountUuid == curUuid ? 0 : 1) < ($1.accountUuid == curUuid ? 0 : 1) }
        for a in ordered { alert.addButton(withTitle: (a.accountUuid == curUuid ? "✓ " : "") + a.name + (a.useHapp == true ? " · VPN" : "")) }
        alert.addButton(withTitle: L("Cancel", "Отмена"))
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        let r = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard r >= 0, r < ordered.count else { return false }
        Task { await switchTo(ordered[r], forceLaunchClaude: forceLaunchClaude) }
        return true
    }

    // MARK: dialogs

    func alert(_ title: String, _ text: String) {
        let clipped = text.count > 500 ? String(text.prefix(500)) + "…" : text
        if fakeClaude { Log.write("ALERT: \(title) — \(clipped)"); lastAlert = title; lastAlertText = text; return }
        let a = NSAlert(); a.messageText = title; a.informativeText = clipped
        NSApp.activate(ignoringOtherApps: true); a.runModal()
    }

    /// What the self-test answers to `confirm`.
    var testConfirmAnswer = false

    func confirm(_ title: String, _ text: String, ok: String, cancel: String? = nil) -> Bool {
        if fakeClaude { lastAlert = title; lastAlertText = text; return testConfirmAnswer }
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        a.addButton(withTitle: ok); a.addButton(withTitle: cancel ?? L("Cancel", "Отмена"))
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Name of the new account and the "Connect VPN Happ" checkbox (checked by default if Happ is connected now).
    func askNewAccount(_ title: String, _ text: String) -> (String, Bool)? {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        field.placeholderString = "name@example.com"
        let box = NSButton(checkboxWithTitle: L("Connect ClaudeVPN for this account", "Подключать ClaudeVPN для этого аккаунта"), target: nil, action: nil)
        box.frame = NSRect(x: 0, y: 0, width: 300, height: 22)
        box.state = Happ.installed && Happ.isConnected() ? .on : .off
        box.isEnabled = Happ.installed
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56)); v.addSubview(field); v.addSubview(box)
        a.accessoryView = v
        a.addButton(withTitle: L("Save", "Сохранить")); a.addButton(withTitle: L("Cancel", "Отмена"))
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : (name, box.state == .on)
    }

    func setHapp(name: String, _ on: Bool) {
        guard let uuid = profiles.currentUuid(), let i = profiles.store.accounts.firstIndex(where: { $0.accountUuid == uuid }) else { return }
        profiles.store.accounts[i].useHapp = on ? true : nil; profiles.save()
        Log.write("Happ VPN for “\(name)”: \(on ? "on" : "off") (when saving)")
    }

    func ask(_ title: String, _ text: String, defaultValue: String) -> String? {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = defaultValue; field.placeholderString = "name@example.com"
        a.accessoryView = field
        a.addButton(withTitle: L("Save", "Сохранить")); a.addButton(withTitle: L("Cancel", "Отмена"))
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let v = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }
}

// MARK: - Command line (for testing and initial setup)
//   ClaudeSwitcher list
//   ClaudeSwitcher add-current <name>     save the current login under a name
//   ClaudeSwitcher restore <name>         put a login in place (only while Claude is closed)
//   ClaudeSwitcher set-happ <name> on|off connect Happ VPN for this account or not
//   ClaudeSwitcher happ-test [connect|service|shutdown|ip|state]   try the Happ steps on their own
//   ClaudeSwitcher render-menu-icons <dir> draw every menu bar icon variant into PNGs
//   ClaudeSwitcher selftest               switching self-test with fake accounts (uses the real ClaudeVPN)
//   ClaudeSwitcher cli-selftest           isolated CLI OAuth integrity, anti-poisoning, cli-save & VPN self-test
//   ClaudeSwitcher codex-list [--json]    the Codex accounts found on this Mac (read-only, no tokens)
//   ClaudeSwitcher codex-selftest         Codex discovery and switching on fake files and a fake CodexBarCLI

let args = CommandLine.arguments
if args.count >= 3, args[1] == "render-menu-icons" {
    // Draws each variant on a "menu bar" strip (dark and light) into a @2x PNG.
    let dir = URL(fileURLWithPath: args[2])
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for icon in MenuIcon.all {
        for (mode, bg, fg) in [("dark", NSColor(white: 0.16, alpha: 1), NSColor.white), ("light", NSColor(white: 0.93, alpha: 1), NSColor.black)] {
            let W = 56, H = 24, scale = 2
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W * scale, pixelsHigh: H * scale, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: W, height: H)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            bg.setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
            guard let img = icon.make() else { NSGraphicsContext.restoreGraphicsState(); print("no such symbol:", icon.id); continue }
            let letter = icon.showsLetter ? NSAttributedString(string: "A", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: fg]) : nil
            let total = img.size.width + (letter.map { 3 + $0.size().width } ?? 0)
            let x = (CGFloat(W) - total) / 2, y = (CGFloat(H) - img.size.height) / 2
            let tinted = NSImage(size: img.size, flipped: false) { r in
                img.draw(in: r); fg.set(); r.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: NSRect(x: x, y: y, width: img.size.width, height: img.size.height))
            if let letter { letter.draw(at: NSPoint(x: x + img.size.width + 3, y: (CGFloat(H) - letter.size().height) / 2)) }
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(icon.id)-\(mode).png"))
        }
    }
    exit(0)
}

// Self-test of switching with the real ClaudeVPN, but with fake accounts in a separate folder.
// Run: ClaudeSwitcher selftest  (it sets CLAUDE_SWITCHER_* itself and relaunches itself)
if args.count >= 2, args[1] == "selftest" {
    let env = ProcessInfo.processInfo.environment
    if env["CLAUDE_SWITCHER_FAKE_CLAUDE"] == nil {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-switcher-selftest-\(UUID().uuidString.prefix(8))")
        let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["selftest"]
        var e = env
        e["CLAUDE_SWITCHER_FAKE_CLAUDE"] = "1"
        e["CLAUDE_SWITCHER_CLAUDE_DIR"] = root.appendingPathComponent("claude").path
        e["CLAUDE_SWITCHER_STORE_DIR"] = root.appendingPathComponent("store").path
        e["CLAUDE_SWITCHER_CLI_JSON"] = root.appendingPathComponent("claude.json").path
        e["CLAUDE_SWITCHER_CLI_KEYCHAIN_FILE"] = root.appendingPathComponent("keychain.json").path
        e["CLAUDE_SWITCHER_LOG_DIR"] = root.appendingPathComponent("logs").path
        p.environment = e
        try! p.run(); p.waitUntilExit(); exit(p.terminationStatus)
    }
    try! fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    let accts: [(String, String, String, Bool)] = [
        ("A-no-VPN", "aaaaaaaa-0000-0000-0000-000000000001", "11111111-0000-0000-0000-000000000001", false),
        ("B-no-VPN", "bbbbbbbb-0000-0000-0000-000000000002", "22222222-0000-0000-0000-000000000002", false),
        ("C-VPN",    "cccccccc-0000-0000-0000-000000000003", "33333333-0000-0000-0000-000000000003", true),
    ]
    func fakeLogin(_ uuid: String, _ orgUuid: String, _ name: String) {
        try! "cookies-\(uuid)".write(to: claudeDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        let cfg: [String: Any] = ["lastKnownAccountUuid": uuid, "oauth:tokenCache": "token-\(uuid)", "userThemeMode": "dark"]
        try! JSONSerialization.data(withJSONObject: cfg).write(to: configFile)
        // Populate realistic Claude Code 2.1.x CLI auth (accountUuid + organizationUuid in both stores) + mcpOAuth.
        let cliCfg: [String: Any] = [
            "sharedSetting": "keep-me",
            "oauthAccount": ["accountUuid": uuid, "organizationUuid": orgUuid, "emailAddress": "\(name)@example.com"],
        ]
        try! ClaudeCLI.writeJson(cliCfg)
        var kc = ClaudeCLI.readLiveCredentialsDict()
        kc["mcpOAuth"] = ["serverA": ["token": "mcp-keep"]]
        kc["claudeAiOauth"] = [
            "accessToken": "cli-token-\(uuid)",
            "refreshToken": "cli-refresh-\(uuid)",
            "accountUuid": uuid,
            "organizationUuid": orgUuid,
        ]
        let kcData = try! JSONSerialization.data(withJSONObject: kc)
        try! ClaudeCLI.writeKeychain(service: ClaudeCLI.liveKeychainService, value: String(decoding: kcData, as: UTF8.self))
    }
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓" : "  ✗ FAILED:", what); if !ok { failures += 1 } }
    print("Self-test. Folder: \(claudeDir.deletingLastPathComponent().path)")
    MainActor.assumeIsolated {
        let d = AppDelegate()
        for (name, uuid, orgUuid, vpn) in accts {
            fakeLogin(uuid, orgUuid, name); try! d.profiles.saveCurrent(name: name)
            _ = d.profiles.syncLiveCliToMatchingProfile()
            if vpn { d.profiles.store.accounts[d.profiles.store.accounts.count - 1].useHapp = true; d.profiles.save() }
        }
        // Start as in real life: account A is in Claude & CLI.
        try! d.profiles.restore(d.profiles.store.accounts[0])
        _ = try! ClaudeCLI.restore(account: d.profiles.store.accounts[0], profileDir: d.profiles.profileDir(d.profiles.store.accounts[0]))
        let order = ["C-VPN", "B-no-VPN", "C-VPN", "A-no-VPN", "B-no-VPN", "C-VPN", "A-no-VPN"]
        var done = false
        Task { @MainActor in
            if Happ.isConnected() { print("ClaudeVPN is connected before the start: stopping it to begin with a direct account"); await Happ.shutdown() }
            let direct = await Happ.publicIP()
            print("Direct IP: \(direct?.ip ?? "?") (\(direct?.place ?? ""))")
            for name in order {
                let t = d.profiles.store.accounts.first { $0.name == name }!
                let expectedOrg = accts.first { $0.0 == name }!.2
                print("→ switching to \(name)")
                d.lastAlert = nil
                await d.switchTo(t)
                let cfg = d.profiles.readConfig()
                check(d.lastAlert == nil, "no error alerts\(d.lastAlert.map { ": " + $0 } ?? "")")
                check(cfg["lastKnownAccountUuid"] as? String == t.accountUuid, "Claude has the login of \(name)")
                check(cfg["oauth:tokenCache"] as? String == "token-\(t.accountUuid!)", "the token belongs to this very account")
                check(cfg["userThemeMode"] as? String == "dark", "shared Claude settings untouched")
                let cliJson = ClaudeCLI.readJson()
                let cliKc = ClaudeCLI.readLiveCredentialsDict()
                let liveOauth = cliKc["claudeAiOauth"] as? [String: Any]
                check(ClaudeCLI.verifiedCurrentUuid() == t.accountUuid, "CLI verified live accountUuid is \(name)")
                check(liveOauth?["accessToken"] as? String == "cli-token-\(t.accountUuid!)", "CLI Keychain token belongs to \(name)")
                check(liveOauth?["organizationUuid"] as? String == expectedOrg, "CLI Keychain organizationUuid belongs to \(name)")
                check(cliJson["sharedSetting"] as? String == "keep-me", "shared ~/.claude.json keys untouched")
                check(((cliKc["mcpOAuth"] as? [String: Any])?["serverA"] as? [String: Any])?["token"] as? String == "mcp-keep", "Keychain mcpOAuth untouched")
                let ip = await Happ.publicIP()
                if t.useHapp == true {
                    check(Happ.isConnected(), "ClaudeVPN connected (route via utun, xray + sing-box running)")
                    check(ip != nil && ip?.ip != direct?.ip, "external IP via the VPN: \(ip?.ip ?? "?") (\(ip?.place ?? ""))")
                } else {
                    check(Happ.app == nil, "ClaudeVPN stopped")
                    check(!Happ.isConnected(), "no tunnel")
                    check(ip != nil && ip?.ip == direct?.ip, "external IP is direct: \(ip?.ip ?? "?") (\(ip?.place ?? ""))")
                }
            }
            print(failures == 0 ? "RESULT: all passed, no failures" : "RESULT: \(failures) failures")
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    }
    try? fm.removeItem(at: claudeDir.deletingLastPathComponent())
    exit(failures == 0 ? 0 : 1)
}

// Isolated CLI OAuth integrity, anti-poisoning, cli-save & VPN ordering self-test.
// Uses fake Keychain file, fake ~/.claude.json, mock T3Code, mock ClaudeVPN and mock Terminal launcher —
// never touches real Keychain, real ~/.claude.json, real T3 Code, real Terminal or real ClaudeVPN.
if args.count >= 2, args[1] == "cli-selftest" {
    let env = ProcessInfo.processInfo.environment
    if env["CLAUDE_SWITCHER_CLI_SELFTEST_CHILD"] != "1" {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-switcher-cli-selftest-\(UUID().uuidString.prefix(8))")
        let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["cli-selftest"]
        var e = env
        e["CLAUDE_SWITCHER_CLI_SELFTEST_CHILD"] = "1"
        e["CLAUDE_SWITCHER_FAKE_CLAUDE"] = "1"
        e["CLAUDE_SWITCHER_CLAUDE_DIR"] = root.appendingPathComponent("claude").path
        e["CLAUDE_SWITCHER_STORE_DIR"] = root.appendingPathComponent("store").path
        e["CLAUDE_SWITCHER_CLI_JSON"] = root.appendingPathComponent("claude.json").path
        e["CLAUDE_SWITCHER_CLI_KEYCHAIN_FILE"] = root.appendingPathComponent("keychain.json").path
        e["CLAUDE_SWITCHER_LOG_DIR"] = root.appendingPathComponent("logs").path
        p.environment = e
        try! p.run(); p.waitUntilExit()
        try? fm.removeItem(at: root)
        exit(p.terminationStatus)
    }
    try! fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓" : "  ✗ FAILED:", what); if !ok { failures += 1 } }
    print("CLI OAuth & VPN self-test. Folder: \(claudeDir.deletingLastPathComponent().path)")

    let uuidA = "aaaaaaaa-0000-4000-8000-000000000001", orgA = "11111111-0000-4000-8000-000000000001", emailA = "alpha@example.com"
    let uuidB = "bbbbbbbb-0000-4000-8000-000000000002", orgB = "22222222-0000-4000-8000-000000000002", emailB = "beta@example.com"
    let uuidC = "cccccccc-0000-4000-8000-000000000003", orgC = "33333333-0000-4000-8000-000000000003", emailC = "gamma@example.com"
    let uuidBanned = "dddddddd-0000-4000-8000-000000000004", orgBanned = "44444444-0000-4000-8000-000000000004"

    func makeOAuth(uuid: String?, org: String?, token: String) -> [String: Any] {
        var o: [String: Any] = ["accessToken": token, "refreshToken": "SECRET_REFRESH_\(token)"]
        if let uuid { o["accountUuid"] = uuid }
        if let org { o["organizationUuid"] = org }
        return o
    }
    func makeAcct(uuid: String, org: String?, email: String) -> [String: Any] {
        var a: [String: Any] = ["accountUuid": uuid, "emailAddress": email]
        if let org { a["organizationUuid"] = org }
        return a
    }
    func seedLive(desktopUuid: String, cliAcct: [String: Any]?, cliOauth: [String: Any]?) {
        try! "cookies-\(desktopUuid)".write(to: claudeDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        let cfg: [String: Any] = ["lastKnownAccountUuid": desktopUuid, "oauth:tokenCache": "desk-tok-\(desktopUuid)", "userThemeMode": "dark"]
        try! JSONSerialization.data(withJSONObject: cfg).write(to: configFile)
        var cliJson: [String: Any] = ["sharedSetting": "keep-me"]
        if let cliAcct { cliJson["oauthAccount"] = cliAcct }
        try! ClaudeCLI.writeJson(cliJson)
        var kc: [String: Any] = ["mcpOAuth": ["serverA": ["token": "mcp-keep"]]]
        if let cliOauth { kc["claudeAiOauth"] = cliOauth }
        let kcData = try! JSONSerialization.data(withJSONObject: kc)
        try! ClaudeCLI.writeKeychain(service: ClaudeCLI.liveKeychainService, value: String(decoding: kcData, as: UTF8.self))
    }
    func runSubcommand(_ subArgs: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = subArgs
        p.environment = ProcessInfo.processInfo.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try! p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }

    // 1. Pure validation unit checks
    check(ClaudeCLI.validate(oauth: makeOAuth(uuid: uuidA, org: orgA, token: "TOK_A"),
                             account: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                             expectedAccountUuid: uuidA).isValid,
          "validate: matching accountUuid + organizationUuid -> valid")
    check(!ClaudeCLI.validate(oauth: makeOAuth(uuid: uuidBanned, org: orgBanned, token: "TOK_BANNED"),
                              account: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                              expectedAccountUuid: uuidA).isValid,
          "validate: mismatched oauth.accountUuid (banned token in account A) -> invalid")
    check(!ClaudeCLI.validate(oauth: makeOAuth(uuid: uuidA, org: orgBanned, token: "TOK_BADORG"),
                              account: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                              expectedAccountUuid: uuidA).isValid,
          "validate: same accountUuid but mismatched oauth.organizationUuid -> invalid")
    check(!ClaudeCLI.validate(oauth: makeOAuth(uuid: uuidB, org: orgB, token: "TOK_B"),
                              account: makeAcct(uuid: uuidB, org: orgB, email: emailB),
                              expectedAccountUuid: uuidA).isValid,
          "validate: consistent pair for B but expected A -> invalid")
    check(!ClaudeCLI.validate(oauth: makeOAuth(uuid: uuidA, org: orgA, token: "TOK_NO_ACCT_ORG"),
                              account: makeAcct(uuid: uuidA, org: nil, email: emailA),
                              expectedAccountUuid: uuidA).isValid,
          "validate: oauth has organizationUuid while oauthAccount lacks it -> invalid")
    check(!ClaudeCLI.validate(oauth: makeOAuth(uuid: "", org: orgA, token: "TOK_EMPTY_UUID"),
                              account: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                              expectedAccountUuid: uuidA).isValid,
          "validate: malformed empty oauth.accountUuid -> invalid")

    MainActor.assumeIsolated {
        let d = AppDelegate()
        // Seed 3 clean profiles: A (direct), B (direct), C (VPN)
        seedLive(desktopUuid: uuidA, cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA), cliOauth: makeOAuth(uuid: uuidA, org: orgA, token: "SECRET_TOK_A"))
        let accA = try! d.profiles.saveCurrent(name: "alpha@example.com")!
        check(d.profiles.syncLiveCliToMatchingProfile()?.id == accA.id, "clean snapshotLive saves profile A")

        seedLive(desktopUuid: uuidB, cliAcct: makeAcct(uuid: uuidB, org: orgB, email: emailB), cliOauth: makeOAuth(uuid: uuidB, org: orgB, token: "SECRET_TOK_B"))
        let accB = try! d.profiles.saveCurrent(name: "beta@example.com")!
        check(d.profiles.syncLiveCliToMatchingProfile()?.id == accB.id, "clean snapshotLive saves profile B")

        seedLive(desktopUuid: uuidC, cliAcct: makeAcct(uuid: uuidC, org: orgC, email: emailC), cliOauth: makeOAuth(uuid: uuidC, org: orgC, token: "SECRET_TOK_C"))
        var accC = try! d.profiles.saveCurrent(name: "gamma@example.com (VPN)")!
        if let idx = d.profiles.store.accounts.firstIndex(where: { $0.id == accC.id }) {
            d.profiles.store.accounts[idx].useHapp = true
            accC = d.profiles.store.accounts[idx]
            d.profiles.save()
        }
        check(d.profiles.syncLiveCliToMatchingProfile()?.id == accC.id, "clean snapshotLive saves profile C (VPN)")

        // 2. Desynced live state (reproducing the exact Dec 2026 bug: ~/.claude.json = A, Keychain = banned account)
        seedLive(desktopUuid: uuidA,
                 cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                 cliOauth: makeOAuth(uuid: uuidBanned, org: orgBanned, token: "SECRET_TOK_BANNED"))
        check(ClaudeCLI.verifiedCurrentUuid() == nil, "desynced live CLI: verifiedCurrentUuid() returns nil")
        check(!(ClaudeCLI.liveValidation()?.isValid ?? true), "desynced live CLI: liveValidation() reports invalid")
        check(!ClaudeCLI.snapshotLive(into: accA, profileDir: d.profiles.profileDir(accA)), "snapshotLive refuses poisoned live Keychain")
        check(d.profiles.syncLiveCliToMatchingProfile() == nil, "syncLiveCliToMatchingProfile refuses poisoned live Keychain")
        // Verify saved profile A still has clean SECRET_TOK_A
        let savedARaw = ClaudeCLI.readKeychain(service: ClaudeCLI.profileKeychainService(accA.id)) ?? ""
        check(savedARaw.contains("SECRET_TOK_A") && !savedARaw.contains("SECRET_TOK_BANNED"), "saved profile A remains clean and uncorrupted")

        // 3. Poison saved profile B in Keychain with banned account token -> rejected by hasSavedLogin, restore, and menu
        let poisonedBJson = String(decoding: try! JSONSerialization.data(withJSONObject: makeOAuth(uuid: uuidBanned, org: orgBanned, token: "SECRET_TOK_BANNED")), as: UTF8.self)
        try! ClaudeCLI.writeKeychain(service: ClaudeCLI.profileKeychainService(accB.id), value: poisonedBJson)
        check(!d.profiles.hasCliLogin(accB), "hasCliLogin(B) returns false for poisoned Keychain profile")
        if case .poisoned = d.profiles.cliLoginStatus(accB) { check(true, "cliLoginStatus(B) reports .poisoned") }
        else { check(false, "cliLoginStatus(B) should report .poisoned") }

        let menu1 = NSMenu()
        d.menuNeedsUpdate(menu1)
        check(menu1.items.contains { $0.title.contains("beta@example.com") && ($0.title.contains("mismatch") || $0.title.contains("конфликт")) },
              "menu flags poisoned profile B with mismatch warning")
        check(menu1.items.contains { $0.title.contains("⚠") },
              "menu displays live CLI token mismatch warning")

        let resPoison = try! ClaudeCLI.restoreDetailed(account: accB, profileDir: d.profiles.profileDir(accB))
        if case .clearedPoisoned = resPoison { check(true, "restoreDetailed(B) refuses poisoned token and returns .clearedPoisoned") }
        else { check(false, "restoreDetailed(B) should return .clearedPoisoned, got \(resPoison)") }
        check(ClaudeCLI.readLiveOAuth() == nil && ClaudeCLI.currentAccount() == nil, "live CLI auth safely cleared after poisoned restore")
        check(((ClaudeCLI.readLiveCredentialsDict()["mcpOAuth"] as? [String: Any])?["serverA"] as? [String: Any])?["token"] as? String == "mcp-keep",
              "mcpOAuth preserved when clearing poisoned live CLI auth")
        check(ClaudeCLI.readJson()["sharedSetting"] as? String == "keep-me",
              "shared ~/.claude.json settings preserved when clearing poisoned live CLI auth")

        // 3b. Poison profile B with SAME accountUuid but WRONG organizationUuid -> also rejected
        let poisonedOrgB = String(decoding: try! JSONSerialization.data(withJSONObject: makeOAuth(uuid: uuidB, org: orgBanned, token: "SECRET_TOK_BADORG")), as: UTF8.self)
        try! ClaudeCLI.writeKeychain(service: ClaudeCLI.profileKeychainService(accB.id), value: poisonedOrgB)
        check(!d.profiles.hasCliLogin(accB), "hasCliLogin(B) rejects wrong organizationUuid even with matching accountUuid")

        // 3c. Signed out of the CLI, then back in to a known account in Desktop -> the saved CLI login returns
        check((try? ClaudeCLI.restoreIfSignedOut(account: accB, profileDir: d.profiles.profileDir(accB))) == false
              && ClaudeCLI.readLiveOAuth() == nil, "restoreIfSignedOut(B) writes nothing from a poisoned profile")
        check((try? ClaudeCLI.restoreIfSignedOut(account: accA, profileDir: d.profiles.profileDir(accA))) == true
              && ClaudeCLI.verifiedCurrentUuid() == uuidA, "restoreIfSignedOut(A) brings the saved CLI login back")
        check((try? ClaudeCLI.restoreIfSignedOut(account: accA, profileDir: d.profiles.profileDir(accA))) == false
              && ClaudeCLI.verifiedCurrentUuid() == uuidA, "restoreIfSignedOut leaves a live CLI login alone")
        let (rcRestoreLive, _) = runSubcommand(["cli-restore", accA.name])
        check(rcRestoreLive == 1 && ClaudeCLI.verifiedCurrentUuid() == uuidA, "cli-restore refuses when the CLI already has a login (rc=\(rcRestoreLive))")
        try! ClaudeCLI.clearLiveAuth()
        let (rcRestore, _) = runSubcommand(["cli-restore", accA.name])
        check(rcRestore == 0 && ClaudeCLI.verifiedCurrentUuid() == uuidA, "cli-restore brings back a missing CLI login (rc=\(rcRestore))")

        // 4. cli-save subcommand tests
        // 4a. Desynced live state -> cli-save refuses
        seedLive(desktopUuid: uuidA,
                 cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                 cliOauth: makeOAuth(uuid: uuidBanned, org: orgBanned, token: "SECRET_TOK_BANNED"))
        let (rcDesync, outDesync) = runSubcommand(["cli-save", "--account-id", accA.id])
        check(rcDesync != 0 && outDesync.contains("refused"), "cli-save refuses desynced live oauth/oauthAccount (rc=\(rcDesync))")

        // 4b. User signed in to A in browser while cli-save expected C (VPN) with --clear-on-mismatch -> refuses & clears live CLI
        seedLive(desktopUuid: uuidC,
                 cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                 cliOauth: makeOAuth(uuid: uuidA, org: orgA, token: "SECRET_TOK_A_NEW"))
        let (rcWrong, outWrong) = runSubcommand(["cli-save", "--account-id", accC.id, "--clear-on-mismatch"])
        check(rcWrong != 0 && outWrong.contains("refused"), "cli-save --account-id C refuses valid login for wrong account A (rc=\(rcWrong))")
        let savedCRaw = ClaudeCLI.readKeychain(service: ClaudeCLI.profileKeychainService(accC.id)) ?? ""
        check(savedCRaw.contains("SECRET_TOK_C") && !savedCRaw.contains("SECRET_TOK_A_NEW"), "profile C NOT overwritten by wrong-account cli-save")
        check(ClaudeCLI.readLiveOAuth() == nil && ClaudeCLI.currentAccount() == nil, "--clear-on-mismatch cleared mismatched live CLI login")
        check(((ClaudeCLI.readLiveCredentialsDict()["mcpOAuth"] as? [String: Any])?["serverA"] as? [String: Any])?["token"] as? String == "mcp-keep",
              "--clear-on-mismatch preserved mcpOAuth")

        // 4c. Valid login for B -> cli-save --account-id B succeeds and heals poisoned profile B
        seedLive(desktopUuid: uuidB,
                 cliAcct: makeAcct(uuid: uuidB, org: orgB, email: emailB),
                 cliOauth: makeOAuth(uuid: uuidB, org: orgB, token: "SECRET_TOK_B_CLEAN"))
        let (rcGood, _) = runSubcommand(["cli-save", "--account-id", accB.id, "--clear-on-mismatch"])
        check(rcGood == 0 && d.profiles.hasCliLogin(accB), "cli-save --account-id B succeeds for matching account and heals profile B")

        // 5. Full switchTo & VPN lifecycle tests with mock T3Code + mock ClaudeVPN + mock Terminal
        var vpnUp = false
        var vpnConnectShouldSucceed = true
        var vpnShutdownShouldSucceed = true
        var t3Open = true
        var events: [String] = []
        var launchedScripts: [(account: Account, script: String, relaunchT3: Bool)] = []

        Happ.testController = .init(
            installed: { true },
            isConnected: { vpnUp },
            connect: {
                events.append("vpn-connect")
                if vpnConnectShouldSucceed { vpnUp = true; return true }
                return false
            },
            shutdown: {
                events.append("vpn-shutdown")
                if vpnShutdownShouldSucceed { vpnUp = false; return true }
                return false
            }
        )
        T3Code.testController = .init(
            isRunning: { t3Open },
            quit: { events.append("t3-quit"); t3Open = false; return true },
            launch: { events.append("t3-launch"); t3Open = true; return 77701 }
        )
        ClaudeCLI.testTerminalLauncher = { target, script, relaunch in
            events.append("terminal:\(target.name)")
            launchedScripts.append((target, script, relaunch))
            return true
        }
        defer {
            Happ.testController = nil
            T3Code.testController = nil
            ClaudeCLI.testTerminalLauncher = nil
        }

        var done = false
        Task { @MainActor in
            func drainMainTasks() async {
                for _ in 0..<4 { await Task.yield() }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            // 5a. Start on A with DESYNCED live Keychain (banned token): switchTo(A) must NOT short-circuit, must heal live Keychain!
            seedLive(desktopUuid: uuidA,
                     cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA),
                     cliOauth: makeOAuth(uuid: uuidBanned, org: orgBanned, token: "SECRET_TOK_BANNED"))
            events.removeAll(); d.lastAlert = nil
            let okHeal = await d.switchTo(accA)
            await drainMainTasks()
            check(okHeal && d.lastAlert == nil, "switchTo(A) when live CLI was desynced succeeds cleanly")
            check(ClaudeCLI.verifiedCurrentUuid() == uuidA && (ClaudeCLI.readLiveOAuth()?["accessToken"] as? String) == "SECRET_TOK_A",
                  "switchTo(A) repaired live Keychain from clean saved profile A")

            // 5b. Switch A (direct) -> C (VPN): verifies order t3-quit -> vpn-connect -> t3-launch and clean tokens
            events.removeAll(); d.lastAlert = nil
            let okAC = await d.switchTo(accC)
            await drainMainTasks()
            check(okAC && d.lastAlert == nil && vpnUp, "switch A -> C-VPN connects ClaudeVPN without alert")
            check(events == ["t3-quit", "vpn-connect", "t3-launch"], "A -> C-VPN lifecycle order: \(events)")
            check(ClaudeCLI.verifiedCurrentUuid() == uuidC && (ClaudeCLI.readLiveOAuth()?["accessToken"] as? String) == "SECRET_TOK_C",
                  "C-VPN CLI token cleanly restored without mixing A")

            // 5c. Switch C (VPN) -> A (direct) when VPN shutdown FAILS: must abort, NOT load A under VPN
            vpnShutdownShouldSucceed = false
            events.removeAll(); d.lastAlert = nil
            let okCAFail = await d.switchTo(accA)
            await drainMainTasks()
            check(!okCAFail && d.lastAlert != nil && vpnUp, "C-VPN -> A aborts with alert when ClaudeVPN fails to disconnect")
            check(ClaudeCLI.verifiedCurrentUuid() == uuidC, "aborted VPN shutdown leaves C active and never loads A under VPN")
            vpnShutdownShouldSucceed = true

            // 5d. Switch C (VPN) -> A (direct) normally: disconnects VPN, restores A
            t3Open = true
            events.removeAll(); d.lastAlert = nil
            let okCA = await d.switchTo(accA)
            await drainMainTasks()
            check(okCA && d.lastAlert == nil && !vpnUp, "switch C-VPN -> A disconnects ClaudeVPN")
            check(events == ["t3-quit", "vpn-shutdown", "t3-launch"], "C-VPN -> A lifecycle order: \(events)")
            check(ClaudeCLI.verifiedCurrentUuid() == uuidA && (ClaudeCLI.readLiveOAuth()?["accessToken"] as? String) == "SECRET_TOK_A",
                  "A CLI token cleanly restored after leaving VPN account")

            // 5e. Switch A (direct) -> C (VPN) when VPN connect FAILS: aborts, leaves A intact, relaunches T3
            vpnConnectShouldSucceed = false
            events.removeAll(); d.lastAlert = nil
            let okACFail = await d.switchTo(accC)
            await drainMainTasks()
            check(!okACFail && d.lastAlert != nil && !vpnUp, "A -> C-VPN aborts with alert when ClaudeVPN fails to connect")
            check(ClaudeCLI.verifiedCurrentUuid() == uuidA, "aborted VPN connect leaves A active and never loads C without VPN")
            vpnConnectShouldSucceed = true

            // 5f. Poison profile B again, switch A -> B: refuses poisoned token, alerts, clears live CLI, preserves mcpOAuth
            try! ClaudeCLI.writeKeychain(service: ClaudeCLI.profileKeychainService(accB.id), value: poisonedBJson)
            t3Open = true; events.removeAll(); d.lastAlert = nil
            let okABPoison = await d.switchTo(accB)
            await drainMainTasks()
            check(okABPoison && d.lastAlert != nil, "switch A -> poisoned B triggers mismatch warning alert")
            check(ClaudeCLI.readLiveOAuth() == nil && ClaudeCLI.currentAccount() == nil, "switch to poisoned B leaves live CLI safely cleared (never loads banned token)")
            check(((ClaudeCLI.readLiveCredentialsDict()["mcpOAuth"] as? [String: Any])?["serverA"] as? [String: Any])?["token"] as? String == "mcp-keep",
                  "switch to poisoned B preserves mcpOAuth")

            // 5g. Switch back to A, then test direct account with stray VPN connected -> disconnects VPN!
            _ = await d.switchTo(accA)
            await drainMainTasks()
            vpnUp = true; t3Open = true; events.removeAll(); d.lastAlert = nil
            let okStrayVpn = await d.switchTo(accA)
            await drainMainTasks()
            check(okStrayVpn && !vpnUp && events == ["t3-quit", "vpn-shutdown", "t3-launch"],
                  "switchTo(current direct account) with stray VPN disconnects ClaudeVPN (\(events))")

            // 5h. signInCli(for: C-VPN) from direct A: connects VPN BEFORE opening Terminal, opens Terminal ONCE, verifies script flags
            t3Open = true; vpnUp = false; events.removeAll(); launchedScripts.removeAll(); d.lastAlert = nil
            let okCliVpn = await d.signInCli(for: accC)
            await drainMainTasks()
            check(okCliVpn && vpnUp && launchedScripts.count == 1,
                  "signInCli(C-VPN) raises ClaudeVPN and opens Terminal exactly once (count=\(launchedScripts.count))")
            check(events == ["t3-quit", "vpn-connect", "terminal:\(accC.name)"],
                  "signInCli(C-VPN) exact event order (no premature T3 launch): \(events)")
            if let launched = launchedScripts.first {
                check(launched.relaunchT3 == true, "signInCli preserves relaunchT3=true when T3 was open")
                check(launched.script.contains("ensure-vpn --account-id '\(accC.id)'"), "Terminal script verifies VPN via ensure-vpn --account-id")
                check(launched.script.contains("auth login --claudeai --email '\(emailC)'"), "Terminal script passes --email hint for C")
                check(launched.script.contains("cli-save --account-id '\(accC.id)' --clear-on-mismatch"), "Terminal script enforces strict cli-save --account-id --clear-on-mismatch")
                // Verify launch-t3 is NOT inside the cli-save failure else branch
                let parts = launched.script.components(separatedBy: "cli-save --account-id")
                let afterSave = parts.count > 1 ? parts[1] : ""
                let failBranch = afterSave.components(separatedBy: "  else\n").dropFirst().first?.components(separatedBy: "  fi").first ?? ""
                check(!failBranch.contains("launch-t3"), "Terminal script does NOT relaunch T3 Code when cli-save rejects wrong account")
            }

            // 5i. performCliLogin(for: C-VPN) when VPN is down and fails to connect: refuses to open Terminal!
            vpnUp = false; vpnConnectShouldSucceed = false
            launchedScripts.removeAll(); d.lastAlert = nil
            let okFailLogin = await d.performCliLogin(for: accC, relaunchT3: false)
            check(!okFailLogin && launchedScripts.isEmpty && d.lastAlert != nil,
                  "performCliLogin(C-VPN) refuses to open Terminal when ClaudeVPN cannot connect")
            vpnConnectShouldSucceed = true

            // 5j. Claude Desktop snapshot & restore poisoning guards
            seedLive(desktopUuid: uuidA, cliAcct: makeAcct(uuid: uuidA, org: orgA, email: emailA), cliOauth: makeOAuth(uuid: uuidA, org: orgA, token: "SECRET_TOK_A"))
            var mismatchedTarget = accB
            var snapRejected = false
            do { try d.profiles.snapshot(into: &mismatchedTarget) } catch { snapRejected = true }
            check(snapRejected, "Desktop Profiles.snapshot refuses overwriting B with live Desktop account A")

            let bCfgFile = d.profiles.profileDir(accB).appendingPathComponent("config-auth.json")
            let origBCfg = try! Data(contentsOf: bCfgFile)
            let poisonedDesktopCfg = try! JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": uuidBanned, "oauth:tokenCache": "desk-tok-banned"])
            try! poisonedDesktopCfg.write(to: bCfgFile)
            var restoreRejected = false
            do { try d.profiles.restore(accB) } catch { restoreRejected = true }
            check(restoreRejected && d.profiles.currentUuid() == uuidA,
                  "Desktop Profiles.restore refuses poisoned config-auth.json without touching live Claude dir")
            try! origBCfg.write(to: bCfgFile)

            // 5k. Unavailable account (auth_rejected in usage/state.json) moves to bottom of menu with muted+red styling
            try! fm.createDirectory(at: UsageCollector.stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fakeState: [String: Any] = ["accounts": [
                ["uuid": uuidA, "lastPoll": ["status": "ok"]],
                ["uuid": uuidB, "lastPoll": ["status": "auth_rejected"]],
                ["uuid": uuidC, "lastPoll": ["status": "ok"]],
            ]]
            try! JSONSerialization.data(withJSONObject: fakeState).write(to: UsageCollector.stateFile)
            let menuUnavail = NSMenu()
            d.menuNeedsUpdate(menuUnavail)
            let claudePickItems = menuUnavail.items.filter { $0.action == #selector(AppDelegate.pickAccount(_:)) }
            let lastItem = claudePickItems.last
            check((lastItem?.representedObject as? String) == accB.id,
                  "unavailable (auth_rejected) account B sorted to bottom of Claude menu")
            check((lastItem?.title.contains("unavailable") == true || lastItem?.title.contains("недоступен") == true)
                  && lastItem?.attributedTitle != nil,
                  "unavailable account B shows styled unavailable badge in menu")

            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    // 6. Secret hygiene check: no access/refresh tokens leaked to switcher.log or accounts.json
    let logText = (try? String(contentsOf: Log.file, encoding: .utf8)) ?? ""
    check(!logText.contains("SECRET_TOK_") && !logText.contains("SECRET_REFRESH_"),
          "no CLI accessToken or refreshToken leaked into switcher.log")
    let acctJson = (try? String(contentsOf: accountsFile, encoding: .utf8)) ?? ""
    check(!acctJson.contains("SECRET_TOK_") && !acctJson.contains("SECRET_REFRESH_"),
          "no CLI accessToken or refreshToken stored in accounts.json")
    print(failures == 0 ? "RESULT: all passed, no failures" : "RESULT: \(failures) failures")
    exit(failures == 0 ? 0 : 1)
}

if args.count >= 2, args[1] == "codex-list" {
    let list = CodexAccounts.discover()
    if args.contains("--json") {
        let rows: [[String: Any]] = list.map { c in
            ["accountId": c.accountId ?? NSNull(), "email": c.email ?? NSNull(), "displayName": c.displayName,
             "managedId": c.managedId ?? NSNull(), "plan": c.planName ?? NSNull(), "active": c.isActive,
             "promoteTarget": c.promoteTarget ?? NSNull(), "sources": c.sources]
        }
        let data = try! JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("codex home:", CodexAccounts.codexHome.path, "| CodexBarCLI:", fm.isExecutableFile(atPath: CodexAccounts.cliPath) ? "found" : "missing")
        if list.isEmpty { print("no Codex accounts (the menu hides the Codex section)") }
        for c in list {
            print(c.isActive ? "✓" : " ", c.displayName, "<\(c.email ?? "-")>", c.accountId ?? "-",
                  "plan=\(c.planName ?? "-")", "managed=\(c.managedId ?? "-")", "from=\(c.sources.joined(separator: ","))")
        }
    }
    exit(0)
}

if args.count >= 2, args[1] == "antigravity-list" {
    let p = Profiles()
    let list = AntigravityAccounts.discover(in: p)
    if args.contains("--json") {
        let rows: [[String: Any]] = list.map { ag in
            ["id": ag.saved?.id ?? NSNull(), "email": ag.email, "displayName": ag.displayName,
             "plan": ag.planName ?? NSNull(), "active": ag.isActive, "saved": ag.saved != nil,
             "hasCredential": ag.hasStoredCredential]
        }
        let data = try! JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("live Antigravity:", AntigravityAccounts.currentEmail() ?? "nobody")
        if list.isEmpty { print("no Antigravity accounts") }
        for ag in list {
            print(ag.isActive ? "✓" : " ", ag.displayName, "<\(ag.email)>",
                  "plan=\(ag.planName ?? "-")", ag.saved != nil ? "[saved]" : "[live-only]")
        }
    }
    exit(0)
}

if args.count >= 2, args[1] == "antigravity-save-current" {
    let p = Profiles()
    var name: String? = nil
    var plan: String? = nil
    if let i = args.firstIndex(of: "--name"), i + 1 < args.count { name = args[i + 1] }
    if let i = args.firstIndex(of: "--plan"), i + 1 < args.count { plan = args[i + 1] }
    do {
        guard let saved = try AntigravityAccounts.saveCurrent(in: p, name: name, planName: plan) else {
            print("error: no active Antigravity account in Keychain (gemini / antigravity)"); exit(1)
        }
        print("saved:", saved.name, "<\(saved.email)>", "plan=\(saved.planName ?? "-")", "id=\(saved.id)")
    } catch {
        print("error:", error.localizedDescription); exit(1)
    }
    exit(0)
}

if args.count >= 2, args[1] == "antigravity-add-token" {
    let p = Profiles()
    var name: String? = nil
    if let i = args.firstIndex(of: "--name"), i + 1 < args.count { name = args[i + 1] }
    let tokenData = FileHandle.standardInput.readDataToEndOfFile()
    let rt = String(decoding: tokenData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rt.isEmpty else {
        print("usage: printf '%s' '<refresh_token>' | ClaudeSwitcher antigravity-add-token [--name <name>]"); exit(2)
    }
    var exitCode: Int32 = 0
    var done = false
    MainActor.assumeIsolated {
        Task { @MainActor in
            do {
                let (saved, hasAicode) = try await AntigravityAccounts.addByRefreshToken(rt, name: name, in: p)
                print("added:", saved.name, "<\(saved.email)>", "plan=\(saved.planName ?? "-")", "aicode=\(hasAicode)", "id=\(saved.id)")
            } catch {
                print("error:", error.localizedDescription)
                exitCode = 1
            }
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
    exit(exitCode)
}

// Antigravity accounts self-test on fake Keychain and fake store (never touches real Keychain, Antigravity or T3 Code).
if args.count >= 2, args[1] == "antigravity-selftest" {
    let env = ProcessInfo.processInfo.environment
    if env["CLAUDE_SWITCHER_AG_SELFTEST_CHILD"] != "1" {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-switcher-ag-selftest-\(UUID().uuidString.prefix(8))")
        let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["antigravity-selftest"]
        var e = env
        e["CLAUDE_SWITCHER_AG_SELFTEST_CHILD"] = "1"
        e["CLAUDE_SWITCHER_FAKE_CLAUDE"] = "1"
        e["CLAUDE_SWITCHER_STORE_DIR"] = root.appendingPathComponent("store").path
        e["CLAUDE_SWITCHER_CLI_KEYCHAIN_FILE"] = root.appendingPathComponent("keychain.json").path
        e["CLAUDE_SWITCHER_LOG_DIR"] = root.appendingPathComponent("logs").path
        e["CLAUDE_SWITCHER_GEMINI_DIR"] = root.appendingPathComponent("gemini").path
        e["CLAUDE_SWITCHER_AGY_BIN"] = root.appendingPathComponent("fake-agy").path
        p.environment = e
        try! p.run(); p.waitUntilExit()
        try? fm.removeItem(at: root)
        exit(p.terminationStatus)
    }
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓" : "  ✗ FAILED:", what); if !ok { failures += 1 } }
    print("Antigravity self-test. Store: \(storeDir.path)")
    func makePayload(email: String, secret: String) -> String {
        let obj: [String: Any] = [
            "token": [
                "access_token": "ya29.fake-\(secret)",
                "token_type": "Bearer",
                "refresh_token": "1//0fake-\(secret)",
                "expiry": "2030-01-01T00:00:00Z",
                "expires_in": 3599,
            ],
            "auth_method": "consumer",
            "id_token_email": email,
        ]
        return String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }
    MainActor.assumeIsolated {
        let d = AppDelegate()
        // 1. Seed live Keychain with Account A + existing fallback file
        let fb = AntigravityAccounts.fallbackFiles[0]
        try! fm.createDirectory(at: fb.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "stale".write(to: fb, atomically: true, encoding: .utf8)
        let projFile = AntigravityAccounts.defaultProjectIdFile
        try! fm.createDirectory(at: projFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "old-project".write(to: projFile, atomically: true, encoding: .utf8)
        let payA = makePayload(email: "alpha@example.com", secret: "SECRET_ALPHA_TOKEN")
        let payB = makePayload(email: "beta@example.com", secret: "SECRET_BETA_TOKEN")
        try! AntigravityAccounts.writeLivePayloadJson(payA)
        check(AntigravityAccounts.currentEmail() == "alpha@example.com", "live Keychain decodes go-keyring-base64 email")
        check((try? String(contentsOf: fb, encoding: .utf8)) == payA, "existing fallback file synced on write")

        // 2. Save current account A and add account B directly into store + fake keychain
        let savedA = try! AntigravityAccounts.saveCurrent(in: d.profiles, name: "Alpha", planName: "Ultra")!
        let savedB = AntigravityAccount(id: UUID().uuidString, name: "Beta", email: "beta@example.com", planName: "Ultra", savedAt: Date())
        try! AntigravityAccounts.writeStoredPayloadJson(payB, for: savedB)
        d.profiles.store.antigravityAccounts.append(savedB)
        d.profiles.save()

        let list1 = AntigravityAccounts.discover(in: d.profiles)
        check(list1.count == 2 && list1[0].isActive && !list1[1].isActive, "discover shows 2 accounts with Alpha active")

        // 3. Menu renders Antigravity section with both items and Add-by-token action
        let menu = NSMenu()
        d.menuNeedsUpdate(menu)
        check(menu.items.contains { $0.title == L("Antigravity accounts", "Аккаунты Antigravity") }, "menu has Antigravity header")
        let agItems = menu.items.filter { $0.action == #selector(AppDelegate.pickAntigravityAccount(_:)) }
        check(agItems.count == 2 && agItems[0].state == .on && agItems[1].state == .off, "menu lists both Antigravity accounts with checkmark on active")
        let choices = menu.items.compactMap(\.submenu).flatMap(\.items).map(\.action)
        check(choices.contains(#selector(AppDelegate.addAntigravityAccountAction)) && choices.contains(#selector(AppDelegate.addAntigravityByTokenAction)),
              "menu offers Antigravity sign-in in the browser and by token")

        // 4. Switch Alpha -> Beta with fake running Antigravity.app & T3 Code
        var events: [String] = []
        AntigravityApp.testController = .init(
            isRunning: { true },
            quit: { events.append("ag-quit"); return true },
            launch: { events.append("ag-launch"); return 101 }
        )
        T3Code.testController = .init(
            isRunning: { true },
            quit: { events.append("t3-quit"); return true },
            launch: { events.append("t3-launch"); return 102 }
        )
        var done = false
        Task { @MainActor in
            await d.switchAntigravityTo(list1[1])
            check(d.lastAlert == nil, "no alert on switch\(d.lastAlert.map { ": \($0)" } ?? "")")
            check(AntigravityAccounts.currentEmail() == "beta@example.com", "live Keychain switched to Beta")
            check((try? String(contentsOf: fb, encoding: .utf8)) == payB, "fallback file updated to Beta")
            check(!fm.fileExists(atPath: projFile.path), "default_project_id.txt cleared on switch")
            check(events == ["ag-quit", "t3-quit", "ag-launch", "t3-launch"], "quit & relaunched both Antigravity and T3 Code: \(events)")
            check(UsageCollector.lastRequest?.provider == "antigravity", "triggered collector notification for antigravity")

            // 5. Switch back Beta -> Alpha
            let list2 = AntigravityAccounts.discover(in: d.profiles)
            check(!list2[0].isActive && list2[1].isActive, "discover now shows Beta active")
            await d.switchAntigravityTo(list2[0])
            check(AntigravityAccounts.currentEmail() == "alpha@example.com", "switched back to Alpha cleanly")
            check(AntigravityAccounts.readStoredPayload(for: savedA)?.email == "alpha@example.com", "Alpha credential preserved in Keychain")

            // 6. Anti-poisoning guards for Antigravity (wrong email in Keychain slot, missing tokens, JWT email mismatch)
            var writeWrongRejected = false
            do { try AntigravityAccounts.writeStoredPayloadJson(payA, for: savedB) } catch { writeWrongRejected = true }
            check(writeWrongRejected, "writeStoredPayloadJson refuses storing Alpha payload into Beta slot")

            let emptyTokPayload = String(decoding: try! JSONSerialization.data(withJSONObject: ["id_token_email": "beta@example.com", "token": [:]]), as: UTF8.self)
            var writeEmptyRejected = false
            do { try AntigravityAccounts.writeStoredPayloadJson(emptyTokPayload, for: savedB) } catch { writeEmptyRejected = true }
            check(writeEmptyRejected, "writeStoredPayloadJson refuses payload with no access/refresh tokens")

            // Poison Beta Keychain slot directly with Alpha's payload -> rejected in discover, menu, and switchAntigravityTo
            try! ClaudeCLI.writeKeychain(service: AntigravityAccounts.profileKeychainService(savedB.id), value: payA)
            check(AntigravityAccounts.storedPayloadError(for: savedB) != nil, "storedPayloadError detects Alpha payload poisoned into Beta slot")
            check(AntigravityAccounts.readStoredPayload(for: savedB) == nil, "readStoredPayload rejects poisoned Beta slot")
            let listPoison = AntigravityAccounts.discover(in: d.profiles)
            let betaPoison = listPoison.first { $0.saved?.id == savedB.id }!
            check(!betaPoison.hasStoredCredential && betaPoison.poisonedReason != nil, "discover flags poisoned Beta slot")
            let menuPoison = NSMenu()
            d.menuNeedsUpdate(menuPoison)
            let betaItem = menuPoison.items.first { ($0.representedObject as? String) == savedB.id }
            check(betaItem?.isEnabled == false && (betaItem?.title.contains("mismatch") == true || betaItem?.title.contains("конфликт") == true),
                  "menu disables poisoned Antigravity item and marks token mismatch")
            events.removeAll(); d.lastAlert = nil
            await d.switchAntigravityTo(betaPoison)
            check(d.lastAlert != nil && events.isEmpty && AntigravityAccounts.currentEmail() == "alpha@example.com",
                  "switchAntigravityTo refuses poisoned Beta BEFORE quitting apps or touching live Keychain")

            // Live JWT id_token email mismatch -> syncLiveToMatchingProfile must NOT overwrite clean Alpha slot
            func agJwt(_ claims: [String: Any]) -> String {
                func enc(_ o: [String: Any]) -> String {
                    try! JSONSerialization.data(withJSONObject: o).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                }
                return "\(enc(["alg": "none"])).\(enc(claims)).sig"
            }
            let mismatchLiveObj: [String: Any] = [
                "token": ["access_token": "ya29.fake-MISMATCH", "refresh_token": "1//0fake-MISMATCH"],
                "id_token_email": "alpha@example.com",
                "id_token": agJwt(["email": "beta@example.com"]),
            ]
            let mismatchLiveJson = String(decoding: try! JSONSerialization.data(withJSONObject: mismatchLiveObj), as: UTF8.self)
            try! ClaudeCLI.writeKeychain(service: AntigravityAccounts.fakeLiveKeychainKey, value: AntigravityAccounts.encodeGoKeyring(mismatchLiveJson))
            check(AntigravityAccounts.syncLiveToMatchingProfile(in: d.profiles) == nil,
                  "syncLiveToMatchingProfile refuses live payload with id_token JWT email != id_token_email")
            check(AntigravityAccounts.readStoredPayload(for: savedA)?.refreshToken == "1//0fake-SECRET_ALPHA_TOKEN",
                  "saved Alpha Keychain slot remains clean after live JWT mismatch")

            // Restore clean payA live & payB stored
            try! AntigravityAccounts.writeLivePayloadJson(payA)
            try! AntigravityAccounts.writeStoredPayloadJson(payB, for: savedB)

            // 7. "Sign in to a new account → Antigravity" with a fake `agy login`: it saves the login the way agy does
            // (/usr/bin/security in its own HOME), then in agy's file, then not at all.
            let agy = URL(fileURLWithPath: env["CLAUDE_SWITCHER_AGY_BIN"]!)
            func fakeAgy(_ save: String) {
                try! "#!/bin/sh\n[ \"$*\" = login ] && [ \"$HOME\" != \"\(home.path)\" ] || exit 64\n\(save)\n".write(to: agy, atomically: true, encoding: .utf8)
                try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
            }
            let keychains = Happ.run("/usr/bin/security", ["list-keychains"]).1 + Happ.run("/usr/bin/security", ["default-keychain"]).1
            let payC = makePayload(email: "gamma@example.com", secret: "SECRET_GAMMA_TOKEN"), payD = makePayload(email: "beta@example.com", secret: "SECRET_DELTA_TOKEN")
            fakeAgy("echo 'add-generic-password -U -s \"gemini\" -a \"antigravity\" -w \"\(AntigravityAccounts.encodeGoKeyring(payC))\"' | /usr/bin/security -i")
            events.removeAll(); d.lastAlert = nil
            await d.addAntigravityAccount()
            let gamma = d.profiles.store.antigravityAccounts.last
            check(gamma?.email == "gamma@example.com" && gamma.flatMap { AntigravityAccounts.readStoredPayload(for: $0)?.refreshToken } == "1//0fake-SECRET_GAMMA_TOKEN",
                  "Antigravity sign-in: the new account is saved (\(d.lastAlertText ?? "-"))")
            check(AntigravityAccounts.currentEmail() == "alpha@example.com" && events.isEmpty && d.lastAlert == L("Antigravity account added", "Аккаунт Antigravity добавлен"),
                  "Antigravity sign-in: the account in use and the running apps are not touched, switching is offered")
            fakeAgy("mkdir -p \"$HOME/.gemini/antigravity-cli\"; printf '%s' '\(payD)' > \"$HOME/.gemini/antigravity-cli/antigravity-oauth-token\"")
            await d.addAntigravityAccount()
            check(d.profiles.store.antigravityAccounts.count == 3 && AntigravityAccounts.readStoredPayload(for: savedB)?.refreshToken == "1//0fake-SECRET_DELTA_TOKEN"
                  && d.lastAlert == L("Antigravity sign-in updated", "Вход в Antigravity обновлён"), "Antigravity sign-in to a known account: its login is replaced")
            fakeAgy("exit 0")
            await d.addAntigravityAccount()
            check(d.profiles.store.antigravityAccounts.count == 3 && d.lastAlert == L("Could not sign in to Antigravity", "Не удалось войти в Antigravity"),
                  "Antigravity sign-in without a saved login: an alert, nothing added")
            check(Happ.run("/usr/bin/security", ["list-keychains"]).1 + Happ.run("/usr/bin/security", ["default-keychain"]).1 == keychains,
                  "the Mac's own Keychain list is unchanged")
            check(!fm.fileExists(atPath: storeDir.appendingPathComponent("sign-in").path),
                  "the temporary Keychain and folder are deleted")
            try! AntigravityAccounts.writeStoredPayloadJson(payB, for: savedB)

            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
    let ledgerText = (try? String(contentsOf: AntigravityAccounts.switchLedgerFile, encoding: .utf8)) ?? ""
    let ledgerLines = ledgerText.split(separator: "\n")
    check(ledgerLines.count == 2 && !ledgerText.contains("@"), "switch ledger has 2 hash-only entries (no raw emails)")
    let logText = (try? String(contentsOf: Log.file, encoding: .utf8)) ?? ""
    check(!logText.contains("SECRET_ALPHA_TOKEN") && !logText.contains("SECRET_BETA_TOKEN") && !logText.contains("SECRET_GAMMA_TOKEN") && !logText.contains("SECRET_DELTA_TOKEN") && !logText.contains("ya29.fake") && !logText.contains("1//0fake") && !logText.contains("alpha@example.com") && !logText.contains("beta@example.com"),
          "no tokens or raw Antigravity emails leaked in switcher.log")
    let acctJson = (try? String(contentsOf: accountsFile, encoding: .utf8)) ?? ""
    check(!acctJson.contains("SECRET_ALPHA_TOKEN") && !acctJson.contains("SECRET_BETA_TOKEN") && !acctJson.contains("1//0fake"),
          "no tokens stored in accounts.json")
    print(failures == 0 ? "RESULT: all passed, no failures" : "RESULT: \(failures) failures")
    exit(failures == 0 ? 0 : 1)
}

// Codex accounts on made-up files in a temporary folder: discovery rules and switchCodexTo with a fake
// CodexBarCLI (never the real ~/.codex/auth.json, CodexBar or T3 Code). Run: ClaudeSwitcher codex-selftest
if args.count >= 2, args[1] == "codex-selftest" {
    let env = ProcessInfo.processInfo.environment
    let childMarker = "CLAUDE_SWITCHER_CODEX_SELFTEST_CHILD", rootKey = "CLAUDE_SWITCHER_CODEX_SELFTEST_ROOT"
    /// Every file the Codex code writes or deletes, resolved strictly inside `root` (no "..", no symlink out).
    func outsideRoot(_ root: String) -> [String] {
        let r = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
        // a folder this self-test made: claude-switcher-codex-selftest-<id>[/<run>]
        guard URL(fileURLWithPath: r).pathComponents.dropLast().last.map({ $0.hasPrefix("claude-switcher-codex-selftest-") }) == true
              || URL(fileURLWithPath: r).lastPathComponent.hasPrefix("claude-switcher-codex-selftest-") else { return ["root \(root)"] }
        return [CodexAccounts.authFile, CodexAccounts.managedFile, CodexAccounts.managedHomes,
                URL(fileURLWithPath: CodexAccounts.cliPath), CodexAccounts.namesFile, Log.file,
                URL(fileURLWithPath: env["CLAUDE_SWITCHER_CODEX_BIN"] ?? "/none")].compactMap { u in
            let std = u.standardizedFileURL
            // the deepest existing folder, resolved: a symlink there must not lead out of the root
            var dir = std.deletingLastPathComponent()
            while !fm.fileExists(atPath: dir.path), dir.path != "/" { dir = dir.deletingLastPathComponent() }
            let resolved = dir.resolvingSymlinksInPath().path + String(std.path.dropFirst(dir.path.count))
            let inside = { (x: String) in x.hasPrefix(r + "/") || x.hasPrefix(root + "/") }
            return inside(std.path) && inside(resolved) && !std.pathComponents.contains("..") ? nil : std.path
        }
    }
    if env[childMarker] != "1" {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("claude-switcher-codex-selftest-\(UUID().uuidString.prefix(8))")
        func child(_ sub: String, override: [String: String] = [:], drop: [String] = []) -> Int32 {
            let base = root.appendingPathComponent(sub)
            let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["codex-selftest"]
            var e = env
            e[childMarker] = "1"
            e[rootKey] = base.path
            // the real Claude and T3 Code are never touched by the child either
            e["CLAUDE_SWITCHER_FAKE_CLAUDE"] = "1"
            for (k, s) in [("CLAUDE_SWITCHER_CLAUDE_DIR", "claude"), ("CLAUDE_SWITCHER_STORE_DIR", "store"),
                           ("CLAUDE_SWITCHER_CLI_JSON", "claude.json"), ("CLAUDE_SWITCHER_CLI_KEYCHAIN_FILE", "keychain.json"),
                           ("CLAUDE_SWITCHER_LOG_DIR", "logs"), ("CLAUDE_SWITCHER_CODEX_HOME", "codex"),
                           ("CLAUDE_SWITCHER_CODEXBAR_DIR", "codexbar"), ("CLAUDE_SWITCHER_CODEXBAR_CLI", "fake-codexbar-cli"),
                           ("CLAUDE_SWITCHER_CODEX_BIN", "fake-codex")] {
                e[k] = base.appendingPathComponent(s).path
            }
            e.removeValue(forKey: "CODEX_HOME")
            for (k, v) in override { e[k] = v }
            for k in drop { e.removeValue(forKey: k) }
            p.environment = e
            p.standardOutput = sub == "run" ? FileHandle.standardOutput : FileHandle.nullDevice
            try! p.run(); p.waitUntilExit()
            return p.terminationStatus
        }
        var bad = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓" : "  ✗ FAILED:", what); if !ok { bad += 1 } }
        print("Codex self-test, child-root safety (the child refuses to run with any path outside its root):")
        let outside = root.appendingPathComponent("outside-codex")
        check(child("guard1", override: ["CLAUDE_SWITCHER_CODEX_HOME": outside.path]) == 1
              && !fm.fileExists(atPath: outside.appendingPathComponent("auth.json").path)
              && !fm.fileExists(atPath: root.appendingPathComponent("guard1/codexbar").path),
              "CODEX_HOME outside the root: exit 1 before writing anything")
        check(child("guard2", override: ["CLAUDE_SWITCHER_CODEXBAR_DIR": root.appendingPathComponent("guard2/../elsewhere").path]) == 1
              && !fm.fileExists(atPath: root.appendingPathComponent("elsewhere").path), "a “..” path out of the root: exit 1")
        check(child("guard3", drop: [rootKey]) == 1, "no root given: exit 1")
        check(child("guard4", override: [rootKey: NSHomeDirectory()]) == 1, "the home folder as the root: exit 1")
        let rc = child("run")
        try? fm.removeItem(at: root)
        if bad > 0 { print("RESULT: \(bad) child-root safety failures") }
        exit(rc == 0 && bad == 0 ? 0 : 1)
    }
    guard let selftestRoot = env[rootKey], outsideRoot(selftestRoot).isEmpty else {
        FileHandle.standardError.write(Data("codex-selftest: refusing to run, outside \(env[rootKey] ?? "(no root)"): \(env[rootKey].map(outsideRoot) ?? [])\n".utf8))
        exit(1)
    }
    let root = URL(fileURLWithPath: selftestRoot)
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓" : "  ✗ FAILED:", what); if !ok { failures += 1 } }
    func jwt(_ claims: [String: Any]) -> String {
        func enc(_ o: [String: Any]) -> String {
            try! JSONSerialization.data(withJSONObject: o).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return "\(enc(["alg": "none"])).\(enc(claims)).sig"
    }
    func writeAuth(_ url: URL, _ id: String?, _ email: String, _ plan: String) {
        try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var tokens: [String: Any] = ["refresh_token": "never-read",
            "id_token": jwt(["email": email, "https://api.openai.com/auth": ["chatgpt_plan_type": plan].merging(id.map { ["chatgpt_account_id": $0] } ?? [:]) { a, _ in a }])]
        if let id { tokens["account_id"] = id }
        let obj: [String: Any] = ["auth_mode": "chatgpt", "tokens": tokens]
        try! JSONSerialization.data(withJSONObject: obj).write(to: url)
    }
    let A = "aaaaaaaa-0000-4000-8000-00000000000a", B = "bbbbbbbb-0000-4000-8000-00000000000b"
    let C = "cccccccc-0000-4000-8000-0000000000cc", D = "dddddddd-0000-4000-8000-0000000000dd"
    let homes = CodexAccounts.managedHomes
    writeAuth(CodexAccounts.authFile, A, "plus.user@example.com", "plus")
    writeAuth(homes.appendingPathComponent("M2/auth.json"), B, "pro.user@example.com", "prolite")
    let managed: [String: Any] = ["version": 3, "accounts": [
        ["id": "M1", "email": "Plus.User@Example.com", "providerAccountID": A.uppercased(), "workspaceAccountID": A.uppercased(),
         "managedHomePath": homes.appendingPathComponent("M1").path],
        ["id": "M2", "email": "pro.user@example.com", "providerAccountID": B, "workspaceAccountID": B,
         "managedHomePath": homes.appendingPathComponent("M2").path],
        ["id": "M3", "email": "third@example.com", "providerAccountID": C, "managedHomePath": "/etc"],
        ["id": "M4", "email": "fourth@example.com", "providerAccountID": D]]]
    try! JSONSerialization.data(withJSONObject: managed).write(to: CodexAccounts.managedFile)
    try! fm.createDirectory(at: CodexAccounts.namesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! "{\"11111111-claude-account\": \"Claude\", \"\(B)\": \"Second\", \"\(A)\": \"First\"}".write(to: CodexAccounts.namesFile, atomically: true, encoding: .utf8)
    // What `promote <id>` would put in place; M3 fails, M4 exits 0 without changing anything.
    writeAuth(root.appendingPathComponent("promote/M1.json"), A, "plus.user@example.com", "plus")
    writeAuth(root.appendingPathComponent("promote/M2.json"), B, "pro.user@example.com", "prolite")
    // e-mail-only targets: M5 lands (auth.json with that e-mail, no id), M6 exits 0 but leaves B's login in place;
    // M7 (workspace W7, provider id P7) lands with an auth.json that names its e-mail only
    let W7 = "77777777-0000-4000-8000-000000000077"
    writeAuth(root.appendingPathComponent("promote/M5.json"), nil, "fifth@example.com", "plus")
    writeAuth(root.appendingPathComponent("promote/M6.json"), B, "pro.user@example.com", "prolite")
    writeAuth(root.appendingPathComponent("promote/M7.json"), nil, "seventh@example.com", "plus")
    let script = """
        #!/bin/sh
        [ "$1 $2 $4" = "codex-accounts promote --json" ] || { echo "bad arguments: $*" >&2; exit 64; }
        [ "$CODEX_HOME" = "\(CodexAccounts.codexHome.path)" ] || { echo "CODEX_HOME is not the switcher's: $CODEX_HOME" >&2; exit 65; }
        case "$3" in
          M3) echo "Error: account changed concurrently" >&2; exit 3 ;;
          M4) echo '{"promoted": true}'; exit 0 ;;
        esac
        cp "\(root.path)/promote/$3.json" "\(CodexAccounts.authFile.path)" && echo '{"promoted": true}'
        """
    try! script.write(to: URL(fileURLWithPath: CodexAccounts.cliPath), atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: CodexAccounts.cliPath)

    print("Codex self-test. Folder: \(root.path)")
    check(CodexAccounts.orderedKeys("{\"b\": \"x\", \"a\": {\"z\": 1}, \"c\": \"y\\\"q\"}") == ["b", "a", "c"], "names-file keys in file order")
    var list = CodexAccounts.discover()
    check(list.map(\.accountId) == [B, A, D, C], "one entry per lower-case id, names-file order, then e-mail")
    check(list.map(\.displayName) == ["Second", "First", "fourth@example.com", "third@example.com"], "display name, else the e-mail")
    check(list.map(\.isActive) == [false, true, false, false], "active = the account of auth.json")
    func byId(_ id: String) -> CodexAccount { list.first { $0.accountId == id }! }
    check(list[1].managedId == "M1" && list[1].sources.sorted() == ["live", "managed"], "the live account keeps its managed UUID")
    check(byId(B).planName == "Pro 5x" && byId(A).planName == "Plus" && byId(C).planName == nil, "plans: prolite = Pro 5x; no claim from a home outside CodexBar's folder")
    MainActor.assumeIsolated {
        let d = AppDelegate()
        // the real menu, built as when it opens: Codex section below the Claude one, before "Sign in…"
        let menu = NSMenu()
        d.menuNeedsUpdate(menu)
        let titles = menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        let h = titles.firstIndex(of: L("Codex accounts", "Аккаунты Codex")) ?? -1
        let signIn = titles.firstIndex(of: L("Sign in to a new account", "Войти в новый аккаунт")) ?? -1
        let claudeHeader = titles.firstIndex(of: L("Claude accounts", "Аккаунты Claude")) ?? -1
        check(claudeHeader >= 0 && h > claudeHeader && signIn > h && titles[h - 1] == "---" && titles[signIn - 1] == "---",
              "menu: Codex section between the Claude accounts and “Sign in…”, separated (\(titles.prefix(9)))")
        let choices = signIn >= 0 ? (menu.items[signIn].submenu?.items ?? []).filter { !$0.isSeparatorItem } : []
        check(choices.map(\.action) == [#selector(AppDelegate.addNewAccount), #selector(AppDelegate.addNewAccountViaHapp), #selector(AppDelegate.addCodexAccountAction),
                                        #selector(AppDelegate.addAntigravityAccountAction), #selector(AppDelegate.addAntigravityByTokenAction)]
              && choices.allSatisfy { $0.target === d } && choices[2].isEnabled && choices[3].isEnabled,
              "menu: “Sign in…” asks which service (\(choices.map(\.title)))")
        let rows = h >= 0 ? Array(menu.items[(h + 1)...].prefix { !$0.isSeparatorItem }) : []
        check(rows.map(\.title) == ["Second  · Pro 5x", "First  · Plus", "fourth@example.com", "third@example.com"],
              "menu: one row per Codex account with its plan (\(rows.map(\.title)))")
        check(rows.map { $0.state == .on } == [false, true, false, false] && rows.allSatisfy { $0.action == #selector(AppDelegate.pickCodexAccount(_:)) },
              "menu: ✓ on the active Codex account, every row switches")
        var done = false
        Task { @MainActor in
            await d.switchCodexTo(byId(B))
            check(d.lastAlert == nil, "switch to the managed account: no alert\(d.lastAlert.map { ": " + $0 } ?? "")")
            check(CodexAccounts.identity(authFile: CodexAccounts.authFile)?.id == B, "auth.json now has the target account")
            list = CodexAccounts.discover()
            check(list.first { $0.isActive }?.accountId == B, "the menu now marks the target as active")
            check(!d.busy, "not busy after the switch")
            d.lastAlert = nil
            await d.switchCodexTo(byId(C))
            check(d.lastAlert != nil, "a failing promote shows an alert")
            check(CodexAccounts.identity(authFile: CodexAccounts.authFile)?.id == B, "a failing promote leaves auth.json as it was")
            d.lastAlert = nil
            await d.switchCodexTo(byId(D))
            check(d.lastAlert != nil, "promote reporting success without changing the account shows an alert")
            check(d.lastAlertText?.contains(L("Codex is still signed in to “Second”, as before.", "В Codex по-прежнему аккаунт «Second».")) == true,
                  "the failure alert names the account auth.json really has (\(d.lastAlertText ?? "-"))")
            check(UsageCollector.lastRequest.map { $0 == (B, "codex") } == true, "the refresh after the switch to B: provider codex, uuid = B")
            check(UsageCollector.tickArguments(tick: "t", uuid: B, provider: "codex") == ["t", "--switch", "--provider", "codex"]
                  && UsageCollector.tickArguments(tick: "t", uuid: "u", provider: "claude") == ["t", "--switch", "--account", "u"],
                  "tick.py: --provider codex for Codex, --account for Claude")
            // e-mail-only accounts and a workspace id that differs from the provider id, added now
            var m = (try! JSONSerialization.jsonObject(with: Data(contentsOf: CodexAccounts.managedFile))) as! [String: Any]
            m["accounts"] = (m["accounts"] as! [[String: Any]]) + [
                ["id": "M5", "email": "fifth@example.com"], ["id": "M6", "email": "sixth@example.com"],
                ["id": "M7", "email": "seventh@example.com", "providerAccountID": "P7-provider", "workspaceAccountID": W7.uppercased()]]
            try! JSONSerialization.data(withJSONObject: m).write(to: CodexAccounts.managedFile)
            list = CodexAccounts.discover()
            func byMail(_ e: String) -> CodexAccount { list.first { $0.email == e }! }
            check(byMail("seventh@example.com").accountId == W7, "workspaceAccountID wins over providerAccountID")
            check(byMail("fifth@example.com").accountId == nil && byMail("fifth@example.com").stateUuid == CodexAccounts.emailUuid("fifth@example.com")
                  && CodexAccounts.emailUuid("noid@example.com") == "email-hash:ab3c8025639b",
                  "an account without an id: stateUuid email-hash:<12 hex> (same as codex_accounts.py)")
            d.lastAlert = nil
            UsageCollector.lastRequest = nil
            await d.switchCodexTo(byMail("fifth@example.com"))
            check(d.lastAlert == nil && CodexAccounts.discover().first { $0.isActive }?.email == "fifth@example.com",
                  "e-mail-only target: landed by its e-mail\(d.lastAlert.map { ": " + $0 } ?? "")")
            check(UsageCollector.lastRequest.map { $0 == (CodexAccounts.emailUuid("fifth@example.com"), "codex") } == true,
                  "e-mail-only switch: the refresh carries its email-hash uuid")
            d.lastAlert = nil
            await d.switchCodexTo(byMail("sixth@example.com"))
            check(d.lastAlert != nil && CodexAccounts.identity(authFile: CodexAccounts.authFile)?.id == B,
                  "e-mail-only target whose promote leaves another login: alert, not “landed”")
            check(d.lastAlertText?.contains(L("Codex is now signed in to “Second”.", "Сейчас в Codex аккаунт «Second».")) == true,
                  "that alert names the account Codex has now (\(d.lastAlertText ?? "-"))")
            d.lastAlert = nil
            await d.switchCodexTo(byMail("seventh@example.com"))
            let act = CodexAccounts.discover().filter { $0.isActive }
            check(d.lastAlert == nil && act.count == 1 && act[0].accountId == W7 && act[0].managedId == "M7",
                  "an e-mail-only auth.json merged into the managed workspace id stays active\(d.lastAlert.map { ": " + $0 } ?? "")")
            check(UsageCollector.lastRequest.map { $0 == (W7, "codex") } == true, "the refresh carries the workspace id W7")
            d.lastAlert = nil
            await d.switchCodexTo(byId(A))
            check(d.lastAlert == nil && CodexAccounts.identity(authFile: CodexAccounts.authFile)?.id == A, "and back to the first account by its managed UUID")

            // --- T3 Code relaunch lifecycle & VPN independence during Codex switch ---
            var t3Open = true
            var t3Events: [String] = []
            T3Code.testController = T3Code.TestController(
                isRunning: { t3Open },
                quit: { t3Events.append("quit"); t3Open = false; return true },
                launch: { t3Events.append("launch"); t3Open = true; return 42424 }
            )
            defer { T3Code.testController = nil }
            d.lastAlert = nil
            d.managedT3LaunchPids.removeAll()
            await d.switchCodexTo(byId(B))
            check(d.lastAlert == nil && t3Events == ["quit", "launch"] && d.managedT3LaunchPids.contains(42424),
                  "codex switch with T3 open: quits T3, promotes, relaunches and tracks managed PID (\(t3Events), pids=\(d.managedT3LaunchPids))")

            // --- Shared-email workspace guard: e-mail-only auth.json must NOT land on an ambiguous workspace ---
            let W8 = "88888888-0000-4000-8000-000000000088", W9 = "99999999-0000-4000-8000-000000000099"
            writeAuth(root.appendingPathComponent("promote/M8.json"), nil, "shared@example.com", "plus")
            var m2 = (try! JSONSerialization.jsonObject(with: Data(contentsOf: CodexAccounts.managedFile))) as! [String: Any]
            m2["accounts"] = (m2["accounts"] as! [[String: Any]]) + [
                ["id": "M8", "email": "shared@example.com", "workspaceAccountID": W8],
                ["id": "M9", "email": "shared@example.com", "workspaceAccountID": W9]]
            try! JSONSerialization.data(withJSONObject: m2).write(to: CodexAccounts.managedFile)
            list = CodexAccounts.discover()
            d.lastAlert = nil
            t3Events.removeAll()
            await d.switchCodexTo(list.first { $0.accountId == W8 }!)
            check(d.lastAlert != nil && t3Events == ["quit", "launch"],
                  "shared-email workspace with id-less auth.json: rejected as ambiguous, T3 still relaunched")

            // --- Codex token integrity guard: mismatched access_token JWT vs id_token / account_id must NOT land ---
            let poisonedCodexPath = root.appendingPathComponent("promote/M_POISON.json")
            let poisonedCodexObj: [String: Any] = [
                "auth_mode": "chatgpt",
                "tokens": [
                    "account_id": B,
                    "refresh_token": "never-read",
                    "id_token": jwt(["email": "pro.user@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": B, "chatgpt_plan_type": "prolite"]]),
                    "access_token": jwt(["https://api.openai.com/auth": ["chatgpt_account_id": A], "https://api.openai.com/profile": ["email": "plus.user@example.com"]]),
                ],
            ]
            try! JSONSerialization.data(withJSONObject: poisonedCodexObj).write(to: poisonedCodexPath)
            check(CodexAccounts.identityIntegrityError(authFile: poisonedCodexPath) != nil,
                  "CodexAccounts.identityIntegrityError catches access_token JWT account_id != id_token account_id")
            let badTopIdPath = root.appendingPathComponent("promote/M_BADTOP.json")
            let badTopObj: [String: Any] = [
                "auth_mode": "chatgpt",
                "tokens": [
                    "account_id": B,
                    "refresh_token": "never-read",
                    "id_token": jwt(["email": "pro.user@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": A, "chatgpt_plan_type": "prolite"]]),
                ],
            ]
            try! JSONSerialization.data(withJSONObject: badTopObj).write(to: badTopIdPath)
            check(CodexAccounts.identityIntegrityError(authFile: badTopIdPath) != nil,
                  "CodexAccounts.identityIntegrityError catches tokens.account_id != id_token chatgpt_account_id")
            // Inject poisoned file into promote target M_POISON and verify switchCodexTo rejects it with alert
            var m3 = (try! JSONSerialization.jsonObject(with: Data(contentsOf: CodexAccounts.managedFile))) as! [String: Any]
            let W_POISON = "bbbbbbbb-0000-4000-8000-0000000000bb"
            let poisonedPromoteForW = root.appendingPathComponent("promote/M_P1.json")
            let poisonedForWObj: [String: Any] = [
                "auth_mode": "chatgpt",
                "tokens": [
                    "account_id": W_POISON,
                    "refresh_token": "never-read",
                    "id_token": jwt(["email": "poison@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": W_POISON, "chatgpt_plan_type": "plus"]]),
                    "access_token": jwt(["https://api.openai.com/auth": ["chatgpt_account_id": A], "https://api.openai.com/profile": ["email": "plus.user@example.com"]]),
                ],
            ]
            try! JSONSerialization.data(withJSONObject: poisonedForWObj).write(to: poisonedPromoteForW)
            m3["accounts"] = (m3["accounts"] as! [[String: Any]]) + [["id": "M_P1", "email": "poison@example.com", "workspaceAccountID": W_POISON]]
            try! JSONSerialization.data(withJSONObject: m3).write(to: CodexAccounts.managedFile)
            list = CodexAccounts.discover()
            d.lastAlert = nil
            await d.switchCodexTo(list.first { $0.accountId == W_POISON }!)
            check(d.lastAlert != nil && (d.lastAlertText?.contains("integrity") == true || d.lastAlertText?.contains("целостности") == true),
                  "switchCodexTo rejects promoted auth.json with mismatched access_token JWT")

            // Restore clean account A before finishing codex-selftest checks
            T3Code.testController = nil
            d.lastAlert = nil
            await d.switchCodexTo(byId(A))

            // --- AppLaunch imposter classification, planning, and retry loop regression tests ---
            let uid: uid_t = 501
            let t3App = "/Applications/T3 Code (Beta).app"
            let t3MainExe = "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)"
            let orphanHeadless = AppLaunch.InstanceInfo(
                pid: 98611, bundleID: t3BundleID,
                executablePath: "/Users/test/Library/Caches/ms-playwright/chromium_headless_shell-1248/chrome-headless-shell-mac-arm64/chrome-headless-shell",
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 1, uid: uid,
                commandLine: ".../chrome-headless-shell --remote-debugging-port=0 --no-sandbox http://127.0.0.1:56667/",
                visibleWindowCount: 0)
            let liveHeadless = AppLaunch.InstanceInfo(
                pid: 98612, bundleID: t3BundleID, executablePath: orphanHeadless.executablePath,
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 5555, uid: uid, commandLine: orphanHeadless.commandLine, visibleWindowCount: 0)
            let windowedHeadless = AppLaunch.InstanceInfo(
                pid: 98613, bundleID: t3BundleID, executablePath: orphanHeadless.executablePath,
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 1, uid: uid, commandLine: orphanHeadless.commandLine, visibleWindowCount: 1)
            let helperInsideBundle = AppLaunch.InstanceInfo(
                pid: 98614, bundleID: t3BundleID,
                executablePath: "/Applications/T3 Code (Beta).app/Contents/Frameworks/T3 Code Helper.app/Contents/MacOS/chrome-headless-shell",
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 1, uid: uid, commandLine: "--headless", visibleWindowCount: 0)
            let claudeOsascript = AppLaunch.InstanceInfo(
                pid: 98615, bundleID: claudeBundleID, executablePath: "/usr/bin/osascript",
                bundlePath: "/Applications/Claude.app", mainExecutablePath: "/Applications/Claude.app/Contents/MacOS/Claude",
                isTerminated: false, activationPolicy: .regular, ppid: 1, uid: uid, commandLine: "osascript -e beep", visibleWindowCount: 0)
            let t3BackendNode = AppLaunch.InstanceInfo(
                pid: 98616, bundleID: t3BundleID, executablePath: t3MainExe,
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 1, uid: uid,
                commandLine: "\(t3MainExe) /Applications/T3 Code (Beta).app/Contents/Resources/app.asar/apps/server/dist/bin.mjs",
                visibleWindowCount: 0)
            let t3MainGui = AppLaunch.InstanceInfo(
                pid: 77777, bundleID: t3BundleID, executablePath: t3MainExe,
                bundlePath: t3App, mainExecutablePath: t3MainExe, isTerminated: false,
                activationPolicy: .regular, ppid: 1, uid: uid, commandLine: t3MainExe, visibleWindowCount: 1)

            check(AppLaunch.classify(orphanHeadless, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .reapableOrphanHeadless,
                  "classify: orphaned Playwright chrome-headless-shell (ppid=1, 0 windows) -> reapableOrphanHeadless")
            check(AppLaunch.classify(liveHeadless, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .imposter,
                  "classify: live headless browser (ppid!=1) -> imposter (never killed)")
            check(AppLaunch.classify(windowedHeadless, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .imposter,
                  "classify: browser with visible window -> imposter (never killed)")
            check(AppLaunch.classify(helperInsideBundle, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .imposter,
                  "classify: binary inside .app bundle -> imposter (never killed)")
            check(AppLaunch.classify(claudeOsascript, expectedBundleID: claudeBundleID, currentUID: uid) == .imposter,
                  "classify: osascript under Claude bundleID -> imposter (never killed)")
            check(AppLaunch.classify(t3BackendNode, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .imposter,
                  "classify: T3 backend bin.mjs sharing main binary -> NOT main")
            check(AppLaunch.classify(t3MainGui, expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .main,
                  "classify: real T3 Code GUI -> main")

            check(AppLaunch.planLaunch(instances: [orphanHeadless, t3MainGui], expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .activateExisting(pid: 77777),
                  "planLaunch: real main alongside imposter -> activate existing, no duplicate")
            check(AppLaunch.planLaunch(instances: [], expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .launch(newInstance: false, reapPids: [], imposterPids: []),
                  "planLaunch: empty -> normal launch (newInstance=false)")
            check(AppLaunch.planLaunch(instances: [liveHeadless], expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .launch(newInstance: true, reapPids: [], imposterPids: [98612]),
                  "planLaunch: non-reapable imposter -> newInstance=true, reapPids=[]")
            check(AppLaunch.planLaunch(instances: [orphanHeadless], expectedBundleID: t3BundleID, currentUID: uid, excludedCmdSubstrings: T3Code.excludedCmdSubstrings) == .launch(newInstance: false, reapPids: [98611], imposterPids: []),
                  "planLaunch: reapable orphan -> scheduled for reap")

            // Retry loop test 1: orphan reaped cleanly -> normal launch succeeds with real PID
            var simList = [orphanHeadless]
            var openFlags: [Bool] = []
            var reapedPids: [pid_t] = []
            let pid1 = await AppLaunch.runLaunchLoop(
                label: "T3 Code", bundleID: t3BundleID, currentUID: uid,
                excludedCmdSubstrings: T3Code.excludedCmdSubstrings, settleNanos: 0,
                hooks: AppLaunch.Hooks(
                    snapshot: { simList },
                    activate: { _ in },
                    reap: { inst in reapedPids.append(inst.pid); simList.removeAll { $0.pid == inst.pid }; return true },
                    open: { newInst in openFlags.append(newInst); simList.append(t3MainGui); return t3MainGui.pid },
                    openFallback: { _ in },
                    sleep: { _ in }
                ))
            check(pid1 == 77777 && reapedPids == [98611] && openFlags == [false],
                  "runLaunchLoop: reaps orphan, launches normally, returns real PID")

            // Retry loop test 2: non-reapable imposter present -> uses newInstance=true, never kills imposter
            simList = [liveHeadless]; openFlags = []; reapedPids = []
            let pid2 = await AppLaunch.runLaunchLoop(
                label: "T3 Code", bundleID: t3BundleID, currentUID: uid,
                excludedCmdSubstrings: T3Code.excludedCmdSubstrings, settleNanos: 0,
                hooks: AppLaunch.Hooks(
                    snapshot: { simList },
                    activate: { _ in },
                    reap: { inst in reapedPids.append(inst.pid); return false },
                    open: { newInst in openFlags.append(newInst); simList.append(t3MainGui); return t3MainGui.pid },
                    openFallback: { _ in },
                    sleep: { _ in }
                ))
            check(pid2 == 77777 && reapedPids.isEmpty && openFlags == [true],
                  "runLaunchLoop: non-reapable imposter -> bypasses with newInstance=true, zero kills")

            // Retry loop test 3: attempt 1 returns imposter PID (reproducing the exact bug!) -> rejected & retried with newInstance=true
            simList = []; openFlags = []
            var openCall = 0
            let pid3 = await AppLaunch.runLaunchLoop(
                label: "T3 Code", bundleID: t3BundleID, currentUID: uid,
                excludedCmdSubstrings: T3Code.excludedCmdSubstrings, settleNanos: 0,
                hooks: AppLaunch.Hooks(
                    snapshot: { simList },
                    activate: { _ in },
                    reap: { _ in false },
                    open: { newInst in
                        openCall += 1; openFlags.append(newInst)
                        if openCall == 1 { simList = [liveHeadless]; return liveHeadless.pid }
                        simList.append(t3MainGui); return t3MainGui.pid
                    },
                    openFallback: { _ in },
                    sleep: { _ in }
                ))
            check(pid3 == 77777 && openFlags == [false, true],
                  "runLaunchLoop: imposter returned on attempt 1 -> rejected, retried with newInstance=true")

            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
    // "Sign in to a new account → Codex" with a fake `codex login`
    MainActor.assumeIsolated {
        let E = "eeeeeeee-0000-4000-8000-0000000000ee"
        let next = root.appendingPathComponent("next-login.json"), hang = root.appendingPathComponent("hang")
        let codexBin = URL(fileURLWithPath: CodexAccounts.loginBinary ?? env["CLAUDE_SWITCHER_CODEX_BIN"]!)
        try! """
            #!/bin/sh
            [ "$*" = "login" ] || { echo "bad arguments: $*" >&2; exit 64; }
            [ -e "\(hang.path)" ] && { echo "waiting"; exec sleep 30; }
            echo "open https://auth.example.com/?state=x"
            cp "\(next.path)" "$CODEX_HOME/auth.json" 2>/dev/null || { echo "Error: access denied" >&2; exit 1; }
            """.write(to: codexBin, atomically: true, encoding: .utf8)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexBin.path)
        func records() -> [[String: Any]] {
            let o = try? JSONSerialization.jsonObject(with: Data(contentsOf: CodexAccounts.managedFile)) as? [String: Any]
            return o?["accounts"] as? [[String: Any]] ?? []
        }
        func homeCount() -> Int { (try? fm.contentsOfDirectory(atPath: homes.path).count) ?? 0 }
        let d = AppDelegate()
        let live = try! Data(contentsOf: CodexAccounts.authFile), before = records(), homesBefore = homeCount()
        var done = false
        Task { @MainActor in
            writeAuth(next, E, "New.User@example.com", "plus")
            await d.addCodexAccount()
            let rec = records().last ?? [:]
            let recHome = rec["managedHomePath"] as? String ?? "-"
            check(records().count == before.count + 1 && rec["email"] as? String == "new.user@example.com" && rec["workspaceAccountID"] as? String == E
                  && (rec["authFingerprint"] as? String)?.count == 64 && UUID(uuidString: rec["id"] as? String ?? "") != nil,
                  "Codex sign-in: the new account is in CodexBar's list")
            check(NSArray(array: Array(records().dropLast())).isEqual(to: before), "Codex sign-in: the other records are unchanged")
            check((try? Data(contentsOf: CodexAccounts.authFile)) == live, "Codex sign-in: ~/.codex/auth.json is not touched")
            check(d.lastAlert == L("Codex account added", "Аккаунт Codex добавлен") && d.signIn == nil, "Codex sign-in: offers to switch (\(d.lastAlert ?? "-"))")

            // the same account again, and this time "Switch now"
            try! fm.copyItem(at: next, to: root.appendingPathComponent("promote/\(rec["id"] as? String ?? "-").json"))
            d.testConfirmAnswer = true
            await d.addCodexAccount()
            let again = records().last ?? [:]
            check(records().count == before.count + 1 && again["id"] as? String == rec["id"] as? String && again["managedHomePath"] as? String != recHome
                  && !fm.fileExists(atPath: recHome) && homeCount() == homesBefore + 1, "Codex sign-in again: same record, new login, old folder removed")
            check(CodexAccounts.identity(authFile: CodexAccounts.authFile)?.id == E, "Codex sign-in: “Switch now” makes it the active account")

            // refused in the browser
            try! fm.removeItem(at: next); d.lastAlert = nil
            await d.addCodexAccount()
            check(d.lastAlertText == "Error: access denied" && records().count == before.count + 1 && homeCount() == homesBefore + 1,
                  "Codex sign-in refused: the reason is shown, nothing is added (\(d.lastAlertText ?? "-"))")

            // cancelled from the menu
            fm.createFile(atPath: hang.path, contents: nil); d.lastAlert = nil
            let started = Date()
            let running = Task { await d.addCodexAccount() }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let menu = NSMenu()
            d.menuNeedsUpdate(menu)
            let cancel = menu.items.first { $0.action == #selector(AppDelegate.cancelSignIn) }
            check(cancel?.isEnabled == true && !menu.items.contains { $0.title == L("Sign in to a new account", "Войти в новый аккаунт") },
                  "menu: “Cancel…” while the browser is open (\(cancel?.title ?? "-"))")
            d.cancelSignIn()
            await running.value
            check(d.signIn == nil && d.lastAlert == nil && Date().timeIntervalSince(started) < 10 && homeCount() == homesBefore + 1,
                  "Codex sign-in cancelled: stops at once, no alert, nothing left behind")
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }
    let log = (try? String(contentsOf: Log.file, encoding: .utf8)) ?? ""
    check(log.contains("codex switch: promote rc=3") && log.contains("ready"), "switches are in the log")
    check(!log.contains("never-read") && !log.contains("eyJ"), "no token in the log")
    try? fm.removeItem(at: CodexAccounts.authFile); try? fm.removeItem(at: CodexAccounts.managedFile)
    check(CodexAccounts.discover().isEmpty, "no Codex account: empty list")
    MainActor.assumeIsolated {
        let menu = NSMenu()
        AppDelegate().menuNeedsUpdate(menu)
        check(!menu.items.contains { $0.title == L("Codex accounts", "Аккаунты Codex") } && !menu.items.contains { $0.action == #selector(AppDelegate.pickCodexAccount(_:)) },
              "no Codex account: the menu has no Codex section")
        let t = menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        check(!zip(t, t.dropFirst()).contains { $0 == "---" && $1 == "---" }, "no Codex account: no doubled separator")
    }
    print(failures == 0 ? "RESULT: all passed, no failures" : "RESULT: \(failures) failures")
    exit(failures == 0 ? 0 : 1)
}

if args.count >= 2, ["list", "add-current", "restore", "set-happ", "happ-test", "cli-status", "cli-save", "cli-restore", "cli-login", "ensure-vpn", "launch-t3"].contains(args[1]) {
    let p = Profiles()
    func formatCliStatus(_ a: Account) -> String {
        switch p.cliLoginStatus(a) {
        case .valid: return "[CLI ok]"
        case .missing: return "[CLI missing]"
        case .poisoned(let reason): return "[CLI POISONED: \(reason)]"
        }
    }
    func formatLiveCliState() -> String {
        switch ClaudeCLI.liveValidation() {
        case .valid(let uuid, let org, let email):
            return "valid uuid=\(uuid) org=\(org ?? "-") email=\(email ?? "-")"
        case .invalid(let reason):
            return "MISMATCH (\(reason))"
        case nil:
            return "signed out"
        }
    }
    do {
        switch args[1] {
        case "launch-t3":
            var ok = false
            var done = false
            MainActor.assumeIsolated {
                Task { @MainActor in
                    ok = (await T3Code.launchAndWait()) != nil
                    done = true
                }
                while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            }
            exit(ok ? 0 : 1)
        case "list":
            print("current desktop uuid:", p.currentUuid() ?? "-")
            print("current cli:", formatLiveCliState())
            for a in p.store.accounts {
                print(a.id == p.store.activeId ? "*" : " ", a.name, a.accountUuid ?? "-",
                      formatCliStatus(a),
                      a.useHapp == true ? "ClaudeVPN" : "")
            }
        case "cli-status":
            print("CLI live:", formatLiveCliState())
            print("ClaudeVPN:", Happ.state(), "| connected:", Happ.isConnected())
            print("T3 Code running:", T3Code.realRunning != nil)
            let runs = T3Code.activeRuns()
            print("T3 Code active runs:", runs.count)
            for r in runs { print("  -", r.title.isEmpty ? r.threadId : r.title, "(\(r.provider), \(r.status))") }
            for a in p.store.accounts {
                print(" ", a.name, "->", formatCliStatus(a), a.useHapp == true ? "(ClaudeVPN)" : "(direct)")
            }
        case "cli-save":
            var targetId: String? = nil
            var expectedEmail: String? = nil
            let clearOnMismatch = args.contains("--clear-on-mismatch")
            if let i = args.firstIndex(of: "--account-id"), i + 1 < args.count { targetId = args[i + 1] }
            if let i = args.firstIndex(of: "--expected-email"), i + 1 < args.count { expectedEmail = args[i + 1] }
            var expectedTarget: Account? = nil
            if let targetId {
                guard let found = p.store.accounts.first(where: { $0.id == targetId }) else {
                    print("ERROR: no account found with id \(targetId)")
                    exit(2)
                }
                expectedTarget = found
            }
            switch ClaudeCLI.saveLive(
                expectedTarget: expectedTarget,
                expectedEmail: expectedEmail,
                clearLiveOnMismatch: clearOnMismatch,
                in: p
            ) {
            case .saved(_, let name, let uuid, let org, let email):
                print("saved CLI login for:", name, "uuid=\(uuid)", "org=\(org ?? "-")", "email=\(email ?? "-")")
            case .failed(let reason, _):
                print("ERROR cli-save refused:", reason)
                exit(1)
            }
        case "cli-restore":  // ClaudeSwitcher cli-restore <name>: safe while Claude is open, only fills in a missing CLI login
            guard args.count >= 3, let a = p.store.accounts.first(where: { $0.name == args[2] }) else { print("usage: cli-restore <name>"); exit(2) }
            guard try ClaudeCLI.restoreIfSignedOut(account: a, profileDir: p.profileDir(a)) else {
                print("nothing restored: the CLI already has a token, or there is no valid saved login for", a.name); exit(1)
            }
            print("restored CLI login for:", a.name)
        case "ensure-vpn":
            var target: Account? = nil
            if let i = args.firstIndex(of: "--account-id"), i + 1 < args.count {
                target = p.store.accounts.first { $0.id == args[i + 1] }
            } else if args.count >= 3 {
                target = p.store.accounts.first { $0.name == args[2] }
            }
            guard let target else { print("usage: ensure-vpn --account-id <id> | <name>"); exit(2) }
            var ok = false
            var errMsg: String? = nil
            var done = false
            MainActor.assumeIsolated {
                Task { @MainActor in
                    let r = await Happ.ensureForAccount(target)
                    ok = r.ok
                    errMsg = r.errorMessage
                    done = true
                }
                while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            }
            if ok {
                print("VPN ok for \(target.name): \(target.useHapp == true ? "ClaudeVPN connected" : "direct (no VPN)")")
            } else {
                print("ERROR:", errMsg ?? "VPN state mismatch")
                exit(1)
            }
        case "cli-login":
            guard args.count >= 3, let a = p.store.accounts.first(where: { $0.name == args[2] }) else { print("usage: cli-login <name>"); exit(2) }
            var vpnOk = false
            var vpnErr: String? = nil
            var done = false
            MainActor.assumeIsolated {
                Task { @MainActor in
                    let r = await Happ.ensureForAccount(a)
                    vpnOk = r.ok
                    vpnErr = r.errorMessage
                    done = true
                }
                while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            }
            guard vpnOk else {
                print("ERROR: refusing to start CLI login:", vpnErr ?? "ClaudeVPN mismatch")
                exit(1)
            }
            guard ClaudeCLI.launchTerminalLogin(for: a, profileDir: p.profileDir(a), relaunchT3: false) else { print("failed to open Terminal"); exit(1) }
            print("opened Terminal login for:", a.name, a.useHapp == true ? "(via ClaudeVPN)" : "(direct)")
        case "set-happ":   // ClaudeSwitcher set-happ <name> on|off
            guard args.count >= 4, let i = p.store.accounts.firstIndex(where: { $0.name == args[2] }) else { print("usage: set-happ <name> on|off"); exit(2) }
            p.store.accounts[i].useHapp = args[3] == "on" ? true : nil; p.save()
            Log.write("Happ VPN for “\(args[2])”: \(args[3]) (command line)"); print("ok")
        case "happ-test":  // ClaudeSwitcher happ-test connect|shutdown|state
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                switch args.count >= 3 ? args[2] : "state" {
                case "connect": print("connect:", await Happ.connect())
                case "service": print("service:", await Happ.ensureService(), "| socket:", Happ.serviceAlive)
                case "shutdown": print("shutdown:", await Happ.shutdown())
                case "ip": let i = await Happ.publicIP(); print("ip:", i?.ip ?? "-", i?.place ?? "", "| direct:", Happ.directIP ?? "-", "vpn:", Happ.vpnIP ?? "-")
                default: print(Happ.state(), "connected:", Happ.isConnected())
                }
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        case "add-current":
            guard args.count >= 3 else { print("usage: add-current <name>"); exit(2) }
            if let a = try p.saveCurrent(name: args[2]) {
                _ = p.syncLiveCliToMatchingProfile()
                print("saved:", a.name, a.accountUuid ?? "-")
            } else { print("no one is signed in to Claude"); exit(1) }
        case "restore":
            guard args.count >= 3, let a = p.store.accounts.first(where: { $0.name == args[2] }) else { print("no such account"); exit(2) }
            if (Claude.running != nil || T3Code.running != nil) && ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_CLAUDE_DIR"] == nil {
                print("quit Claude and T3 Code first"); exit(1)
            }
            try p.initialBackupIfNeeded()
            p.cliBackupIfNeeded()
            try p.restore(a)
            let cliRes = try ClaudeCLI.restoreDetailed(account: a, profileDir: p.profileDir(a))
            p.store.activeId = a.id; p.save()
            switch cliRes {
            case .restored: print("restored:", a.name, "(desktop + CLI)")
            case .clearedMissing: print("restored:", a.name, "(desktop; CLI cleared — no saved CLI login)")
            case .clearedPoisoned(let reason): print("restored:", a.name, "(desktop; CLI cleared — POISONED token refused: \(reason))")
            }
        default: break
        }
    } catch { print("error:", error.localizedDescription); exit(1) }
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
