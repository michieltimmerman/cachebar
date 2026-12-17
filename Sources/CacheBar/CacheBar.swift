// CacheBar — macOS menu bar item for AI prompt-cache warmth.
//
// Data comes from ai-cache-bar.py --json (bundled into the app at build time),
// which stays the single source of truth for how cache state, chat titles and the
// plan budget are derived, so the rules never fork between this app and the CLI
// surfaces. The app finds a Python 3 to run it with (Python.swift), polls it every
// 15 s, and says in the menu when it can't: no Python, or the script failing, with
// the last good data kept but marked stale.
//
// Notifications use UNUserNotificationCenter when macOS allows it. That depends on
// where the app lives, not on its signature: ad-hoc and Apple Development builds
// alike get it from ~/Applications, the Desktop, Downloads or a build folder, and
// UNErrorDomain Code=1 ("Notifications are not allowed for this application") from
// /private/tmp (macOS 26, 2026-10-31). What macOS answered is read from its
// notification settings, not from the authorization request, which comes back
// without a grant and with an error both when macOS refuses this copy and when
// the user switched CacheBar off in System Settings (macOS 27.2.1, 2026-12-10).
// Switched off: nothing is posted, and the menu says so. Refused: banners go
// through the deprecated NSUserNotificationCenter up to macOS 26, and through
// osascript from macOS 27, which denies the old center to a process that has
// talked to the new one. A bare binary (`swift run`) has no bundle for either
// center and uses osascript too.
import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

let appEnv = ProcessInfo.processInfo.environment
/// Test hook: CACHEBAR_TIME_SCALE=30 polls 30x as often.
let timeScale = Double(appEnv["CACHEBAR_TIME_SCALE"] ?? "").flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? 1
let pollEvery: TimeInterval = max(0.1, 15 / timeScale)
/// Polls that a transcript write asks for (Watch.swift) keep this far apart: a
/// chat that is streaming writes many times a second.
let watchGap: TimeInterval = 2 / timeScale
/// A poll still running after this is killed; polls never overlap.
let scriptTimeout: TimeInterval = 20
/// `--calibrate` scans up to a month of transcripts: give it room.
let calibrateTimeout: TimeInterval = 600
let debugOn = appEnv["CACHEBAR_DEBUG"] == "1"
/// Test hook: CACHEBAR_NO_BANNERS=1 still logs each notification (CACHEBAR_DEBUG)
/// but delivers none.
let noBanners = appEnv["CACHEBAR_NO_BANNERS"] == "1"
/// Sessions idle longer than this never notify — the script's own --notify knob.
let notifyMaxAge = Int(appEnv["AI_CACHE_NOTIFY_MAX_AGE"] ?? "") ?? 7200
let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"

/// CACHEBAR_DEBUG=1: one line per event on stderr — `python: <path>`, `poll: …`,
/// `notify: …`, `error: …`.
func debug(_ msg: @autoclosure () -> String) {
    guard debugOn else { return }
    FileHandle.standardError.write("[cachebar] \(msg())\n".data(using: .utf8)!)
}

struct Session: Decodable, Identifiable {
    let tool: String
    let session: String
    let title: String?
    let label: String
    let display: String
    let model: String
    let age: Int
    let left: Int
    let cached: Int
    let ttl_known: Bool
    let ttl_estimate: Bool?
    let maybe_pct: Int?
    let state: String
    let hit_rate: Int?
    let rewrote: Int?
    let rewrite_at: Int?
    let rewrite_age: Int?
    let rewrite_gap: Int?
    let rewrite_pct_5h: Double?
    /// The chat's cache tier in seconds (claude rows; older scripts omit it).
    let ttl: Int?
    /// Claude Code's own idle compaction covers this chat (the script decides;
    /// older scripts omit it). Whether it ran is not known, so texts say "unless".
    let idle_compact: Bool?

    var id: String { session }

    var icon: String {
        switch state {
        case "warm": return "🔥"
        case "expiring": return "⚠️"
        case "cold": return "❄️"
        // codex: estimated states get a traffic light, not claude's
        // deterministic fire/snow — past warm_s nothing is knowable.
        case "est_warm": return "🟢"
        case "uncertain": return "🟡"
        case "est_gone": return "🔴"
        case "compacted": return "🧹"
        default: return "🟡"
        }
    }

    var detail: String {
        // Compacted chats are ttl_known == false too, but their story is the
        // compaction, not an untracked cache.
        if state == "compacted" {
            return "compacted \(hms(age)) ago — next turn writes a fresh prefix"
        }
        if !ttl_known {
            return "\(kt(cached)) cached · \(hit_rate ?? 0)% hit · idle \(hms(age))"
        }
        let hit = hit_rate.map { " · \($0)% hit" } ?? ""
        switch state {
        case "est_warm":
            return "~\(hms(left)) left · \(kt(cached))\(hit)"
        case "uncertain":
            return "maybe still warm (~\(maybe_pct ?? 50)%) · idle \(hms(age))\(hit)"
        case "est_gone":
            return "likely evicted — idle \(hms(age))\(hit)"
        case "cold":
            return "cold \(hms(age)) — rewrites \(kt(cached))"
                + ((idle_compact ?? false) ? ", unless idle compaction ran" : "")
        default:
            return "\(hms(left)) left · \(kt(cached))"
        }
    }
}

/// What compacting every open chat would cost against the plan limits. Percentages
/// come from ai-cache-bar.py, which owns the calibration.
struct Budget: Decodable {
    let chats: Int
    let cold_chats: Int
    let compaction_pct_5h: Double
    let cold_share_pct_5h: Double
    /// Plan percentages are numbers that may be fractional: decoded as Double and
    /// shown rounded.
    let used_pct_5h: Double?
    let left_pct_5h: Double?
    let would_exhaust_5h: Bool
    let reset: Reset?
    let calibration: Calibration?
    /// Seconds since the plan-usage sample the percentages come from.
    let usage_sample_age: Double?

    struct Reset: Decodable {
        let resets_in: Int
        let kind: String?
    }

    /// How the script turns tokens into plan percent: "fitted" to this Mac's usage
    /// history, its built-in "default", or "env" (AI_CACHE_5H_PER_PCT).
    struct Calibration: Decodable {
        let source: String?
        let windows: Int?
        let per_pct_5h: Double?
    }

    enum CodingKeys: String, CodingKey {
        case chats, cold_chats, compaction_pct_5h, cold_share_pct_5h, used_pct_5h, left_pct_5h,
             would_exhaust_5h, reset, calibration, usage_sample_age
    }

    /// The optional fields are lenient: one the script gets wrong (or an older script
    /// lacks) blanks itself instead of failing the whole payload and freezing the menu.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chats = try c.decode(Int.self, forKey: .chats)
        cold_chats = try c.decode(Int.self, forKey: .cold_chats)
        compaction_pct_5h = try c.decode(Double.self, forKey: .compaction_pct_5h)
        cold_share_pct_5h = try c.decode(Double.self, forKey: .cold_share_pct_5h)
        would_exhaust_5h = try c.decode(Bool.self, forKey: .would_exhaust_5h)
        used_pct_5h = try? c.decodeIfPresent(Double.self, forKey: .used_pct_5h)
        left_pct_5h = try? c.decodeIfPresent(Double.self, forKey: .left_pct_5h)
        reset = try? c.decodeIfPresent(Reset.self, forKey: .reset)
        calibration = try? c.decodeIfPresent(Calibration.self, forKey: .calibration)
        usage_sample_age = try? c.decodeIfPresent(Double.self, forKey: .usage_sample_age)
    }

    var line: String {
        let cost = String(format: "compacting %d chats ≈ %.1f%% of the 5h limit",
                          chats, compaction_pct_5h)
        guard let left = left_pct_5h else { return cost + " (plan usage unknown)" }
        // The desktop app samples plan usage every ~5 minutes while it runs.
        let asOf = usage_sample_age.flatMap { $0 > 1800 ? " (usage as of \(ago($0)) ago)" : nil } ?? ""
        return "\(cost) · \(pct(left))% left\(asOf)"
    }

    var detail: String {
        guard cold_chats > 0 else {
            return "all warm — their context re-reads from cache for free"
        }
        return String(format: "%d cold → %.1fpp of it; reopening one before it chills makes it free",
                      cold_chats, cold_share_pct_5h)
    }

    var calibrationNote: String? {
        calibration?.source == "default"
            ? "plan % uses a default calibration until there's enough usage history" : nil
    }
}

/// ai-cache-bar.py --json emits {"sessions", "budget"}; a bare array is still
/// accepted so an older script keeps working.
struct Payload: Decodable {
    let sessions: [Session]
    let budget: Budget?
}

func hms(_ seconds: Int) -> String {
    let s = abs(seconds)
    if s >= 3600 { return String(format: "%dh%02dm", s / 3600, (s % 3600) / 60) }
    if s >= 60 { return "\(s / 60)m" }
    return "\(s)s"
}

func kt(_ n: Int) -> String { n >= 1000 ? "\(n / 1000)k" : "\(n)" }

/// How long ago, coarsely: "40s", "3m", "2h", "5d".
func ago(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 48 * 3600 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

func pct(_ v: Double) -> String { String(Int(v.rounded())) }

/// A decode failure as a path and a reason: "budget.chats: expected Int".
func describe(_ error: Error) -> String {
    guard let e = error as? DecodingError else { return error.localizedDescription }
    func path(_ keys: [CodingKey]) -> String {
        let p = keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        return p.hasPrefix(".") ? String(p.dropFirst()) : p
    }
    switch e {
    case .typeMismatch(let type, let c): return "\(path(c.codingPath)): expected \(type)"
    case .valueNotFound(let type, let c): return "\(path(c.codingPath)): null, expected \(type)"
    case .keyNotFound(let key, let c): return "\(path(c.codingPath + [key])): missing"
    case .dataCorrupted(let c):
        let at = path(c.codingPath)
        return (at.isEmpty ? "" : "\(at): ") + c.debugDescription
    @unknown default: return String(describing: e)
    }
}

// MARK: - Notifications

/// What a click does: on a notification, or on the menu's line about notifications
/// that can't arrive. Never "open the chat": no deep link into an existing chat is
/// safe (AGENTS.md, Hazards), so chat notifications carry none.
enum NoteAction: String {
    /// Open the newer release's page.
    case update
    case settings
    /// System Settings → Notifications → CacheBar.
    case notifications

    static let key = "cachebar-action"

    func perform() {
        debug("click: \(rawValue)")
        switch self {
        case .update: Monitor.shared.availableUpdate.map { Updates.open($0.page) }
        case .settings: SettingsWindow.shared.show()
        case .notifications: Notifier.systemSettings.map(Updates.open)
        }
    }

    init?(userInfo: [AnyHashable: Any]?) {
        guard let raw = userInfo?[Self.key] as? String else { return nil }
        self.init(rawValue: raw)
    }
}

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// How a notification leaves the app.
    enum Route: Equatable {
        /// macOS hasn't answered yet (its permission prompt may be showing).
        case pending
        /// macOS answered the request with nothing on record: no yes, no no, no
        /// refusal (a prompt that went unanswered). Held as while pending, and
        /// the menu says so.
        case unanswered
        case native
        /// Off for CacheBar in System Settings. Respected — nothing is posted
        /// through another route — but the menu says so, as a silent CacheBar
        /// looks like a broken one.
        case off
        /// macOS refuses this copy the native route (seen for an app under
        /// /private/tmp, whatever its signature), with its reason.
        case refused(String)
        /// A bare binary (`swift run`): no bundle for either center.
        case script
    }

    private struct Note {
        let title: String
        let body: String
        let group: String
        let action: NoteAction?
        let at = Date()
    }

    private enum Channel: String {
        case native = "UNUserNotificationCenter"
        case legacy = "NSUserNotificationCenter"
        case script = "osascript"
    }

    private(set) var route = Route.pending {
        didSet { if route != oldValue { onChange?(route) } }
    }
    /// Called on the main thread when the route changes (the menu's note).
    var onChange: ((Route) -> Void)?
    /// Posted before macOS answered; delivered once it has, the newest per group.
    private var held: [Note] = []
    /// A held notification older than this is dropped instead: "5m left" is no
    /// longer true by the time a prompt that sat unanswered gets its yes.
    private static let heldLimit: TimeInterval = 300 / timeScale
    /// Test hook: the inbox's "click" performs the last notification's action.
    private(set) var lastAction: NoteAction?

    /// Test hook: CACHEBAR_NO_BANNERS=1 logs each delivery instead of making it.
    private var banners: Bool { !noBanners }
    /// Test hook: CACHEBAR_TEST_NOTIFICATIONS=off|refused|native|pending|unanswered
    /// stands in for macOS's answer, which a test can't set; the inbox's
    /// "notifications <answer>" changes it while running (`force`).
    private var forced = Notifier.testRoute(appEnv["CACHEBAR_TEST_NOTIFICATIONS"])

    private static func testRoute(_ name: String?) -> Route? {
        switch name {
        case "off": return .off
        case "refused": return .refused("test")
        case "native": return .native
        case "pending": return .pending
        case "unanswered": return .unanswered
        default: return nil
        }
    }

    /// Test hook: macOS's answer changes while the app runs (a switch flipped in
    /// System Settings, a prompt answered).
    func force(_ name: String) {
        guard let new = Self.testRoute(name) else { return }
        forced = new
        settle(new)
    }

    /// macOS 27 denies NSUserNotificationCenter to a process that has talked to
    /// UNUserNotificationCenter ("You can't mix modern clients with legacy
    /// clients" in usernoted's log), and asking for authorization is such talk.
    private var legacyUsable: Bool {
        if #available(macOS 27, *) { return false }
        return true
    }

    func requestAuthorization() {
        if let forced {
            settle(forced)
            return
        }
        guard Bundle.main.bundleIdentifier != nil else {
            debug("notifications: osascript (no app bundle)")
            settle(.script)
            return
        }
        guard banners else {
            // Nothing is delivered, so there is nothing to ask macOS.
            debug("notifications: logged, not delivered (CACHEBAR_NO_BANNERS)")
            settle(.native, quiet: true)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            let why = error.map(Self.describe)
            // The grant alone can't tell "off in System Settings" from "macOS
            // refuses this copy": both come back without a grant, and both can
            // carry an error. The settings can.
            center.getNotificationSettings { settings in
                let status = settings.authorizationStatus
                DispatchQueue.main.async { self.settle(Self.route(granted: granted, status: status, why: why)) }
            }
        }
    }

    /// Ask again: System Settings may have been changed since (every tick), also
    /// while the request is still out or went unanswered.
    func refresh() {
        guard banners, forced == nil, route != .script else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async {
                switch status {
                case .authorized, .provisional: self.settle(.native)
                case .denied: self.settle(.off)
                // Nothing on record: what the request made of it stands.
                default: break
                }
            }
        }
    }

    static func route(granted: Bool, status: UNAuthorizationStatus, why: String?) -> Route {
        if granted || status == .authorized || status == .provisional { return .native }
        if status == .denied { return .off }
        // Nothing on record. With an error macOS refuses this copy; without one
        // the prompt went unanswered.
        return why.map { .refused($0) } ?? .unanswered
    }

    static func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.domain) \(e.code): \(e.localizedDescription)"
    }

    private func settle(_ new: Route, quiet: Bool = false) {
        guard new != route else { return }
        if !quiet {
            switch new {
            case .native: debug("notifications: UNUserNotificationCenter")
            case .off: debug("notifications: off for CacheBar in System Settings")
            case .unanswered: debug("notifications: macOS has no answer on record")
            case .refused(let why):
                debug("notifications: \(legacyUsable ? "NSUserNotificationCenter" : "osascript") (native refused: \(why))")
            case .pending, .script: break
            }
        }
        route = new
        guard new != .pending, new != .unanswered else { return }
        let waiting = held
        held = []
        for n in waiting {
            if Date().timeIntervalSince(n.at) <= Self.heldLimit {
                deliver(n)
            } else {
                debug("notifications: dropped \"\(n.title)\", held too long to still be true")
            }
        }
    }

    /// What the menu says while notifications can't arrive as they should.
    var note: (text: String, opensSettings: Bool)? {
        switch route {
        case .off:
            return ("⚠️ Notifications are off for CacheBar — open System Settings…", true)
        case .unanswered:
            return ("⚠️ Notifications for CacheBar aren't allowed yet — open System Settings…", true)
        case .refused where !legacyUsable:
            return ("⚠️ macOS refuses CacheBar's notifications here: plain banners that can't be clicked", false)
        default:
            return nil
        }
    }

    /// System Settings → Notifications → CacheBar.
    static var systemSettings: URL? {
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id="
            + (Bundle.main.bundleIdentifier ?? ""))
    }

    /// One `group` per session: a session's newer banner replaces its own earlier
    /// one, never another session's.
    /// False when it was dropped because notifications are off, so a once-only
    /// notice can be kept for when they are on again.
    @discardableResult
    func post(title: String, body: String, group: String = "cachebar", action: NoteAction? = nil) -> Bool {
        debug("notify: \(title) — \(body)" + (action.map { " [click: \($0.rawValue)]" } ?? ""))
        lastAction = action
        return deliver(Note(title: title, body: body, group: group, action: action))
    }

    @discardableResult
    private func deliver(_ n: Note) -> Bool {
        let (title, body, group) = (n.title, n.body, n.group)
        let info: [String: Any] = n.action.map { [NoteAction.key: $0.rawValue] } ?? [:]
        let channel: Channel
        switch route {
        case .pending, .unanswered:
            held.removeAll { $0.group == group }
            held.append(n)
            debug("notifications: held \"\(title)\" until macOS answers")
            return true
        case .off:
            debug("notifications: not posted, they are off: \"\(title)\"")
            return false
        case .native: channel = .native
        case .refused where legacyUsable: channel = .legacy
        case .refused, .script: channel = .script
        }
        guard banners else {
            debug("deliver: \(channel.rawValue): \(title)")
            return true
        }
        switch channel {
        case .native:
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.userInfo = info
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: group, content: content, trigger: nil)
            ) { error in
                if let error { debug("error: notification not accepted: \(Self.describe(error))") }
            }
        case .legacy:
            LegacyNotifier.shared.post(title: title, body: body, group: group, info: info)
        case .script:
            // Title and body travel as arguments, never inside the script text, so a
            // chat title can't break (or inject into) the AppleScript; "--" keeps a
            // title that starts with "-" from being read as an osascript option.
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", "on run argv",
                              "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
                              "-e", "end run", "--", title, body]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
        }
        return true
    }

    // LSUIElement apps are never "frontmost" in the usual sense; show banners anyway.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completion:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .sound, .list])
    }

    /// A click on the banner, or on it in Notification Center.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? NoteAction(userInfo: response.notification.request.content.userInfo) : nil
        DispatchQueue.main.async {
            action?.perform()
            completion()
        }
    }
}

/// The fallback when macOS refuses UNUserNotificationCenter, up to macOS 26
/// (`Notifier.legacyUsable`). The deprecated NSUserNotificationCenter asks for no
/// authorization, and its banners still show as CacheBar, with its icon.
/// Its deprecation warnings are expected; Swift has no way to silence them here.
final class LegacyNotifier: NSObject, NSUserNotificationCenterDelegate {
    static let shared = LegacyNotifier()

    func post(title: String, body: String, group: String, info: [String: Any]) {
        let center = NSUserNotificationCenter.default
        center.delegate = self
        let note = NSUserNotification()
        note.title = title
        note.informativeText = body
        note.userInfo = info
        // As with UNNotificationRequest's identifier, a newer notification
        // replaces the one still showing from the same group.
        note.identifier = group
        center.deliver(note)
    }

    /// Show banners even while CacheBar is the active app (its Settings window).
    func userNotificationCenter(_ center: NSUserNotificationCenter,
                                shouldPresent notification: NSUserNotification) -> Bool {
        true
    }

    func userNotificationCenter(_ center: NSUserNotificationCenter,
                                didActivate notification: NSUserNotification) {
        guard let action = NoteAction(userInfo: notification.userInfo) else { return }
        DispatchQueue.main.async { action.perform() }
    }
}

// MARK: - Settings values

/// What the Settings window saves, in the app's defaults (`defaults read
/// com.michieltimmerman.cachebar`). A nil number leaves the script's own default.
struct Prefs: Equatable {
    var notify = true
    var checkUpdates = true
    var warnMinutes: Int?
    var maxRows: Int?
    var lookbackHours: Int?

    static func load() -> Prefs {
        let d = UserDefaults.standard
        /// Accepts `defaults write … KEY -int 5` and plain `KEY 5` alike.
        func number(_ key: String) -> Int? {
            let v = d.object(forKey: key)
            let n = (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0) }
            return n.flatMap { $0 > 0 ? $0 : nil }
        }
        var p = Prefs()
        if d.object(forKey: "notifications") != nil { p.notify = d.bool(forKey: "notifications") }
        if d.object(forKey: "checkUpdates") != nil { p.checkUpdates = d.bool(forKey: "checkUpdates") }
        p.warnMinutes = number("warnMinutes")
        p.maxRows = number("maxRows")
        p.lookbackHours = number("lookbackHours")
        return p
    }

    func save() {
        let d = UserDefaults.standard
        d.set(notify, forKey: "notifications")
        d.set(checkUpdates, forKey: "checkUpdates")
        for (key, value) in [("warnMinutes", warnMinutes), ("maxRows", maxRows), ("lookbackHours", lookbackHours)] {
            if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    // What the app acts on: a command-line argument wins (Arguments.swift), then the
    // environment, then the saved setting. Never saved.
    var notifies: Bool { overrides.notifications ?? notify }
    var checksUpdates: Bool { overrides.checkUpdates ?? checkUpdates }

    var warn: Knob {
        Knob(flag: "--warn-minutes", env: "AI_CACHE_WARN_SECONDS", scale: 60, envSeconds: 1,
             standard: 10, unit: ("minute", "minutes"), argument: overrides.warnMinutes, saved: warnMinutes)
    }
    /// Also the menu's row count; the script's --json lists every chat regardless.
    var rows: Knob {
        Knob(flag: "--max-rows", env: "AI_CACHE_MAX_ROWS", scale: 1, envSeconds: nil,
             standard: 10, unit: ("row", "rows"), argument: overrides.maxRows, saved: maxRows)
    }
    var lookback: Knob {
        Knob(flag: "--lookback-hours", env: "AI_CACHE_LOOKBACK_MIN", scale: 60, envSeconds: 60,
             standard: 4, unit: ("hour", "hours"), argument: overrides.lookbackHours, saved: lookbackHours)
    }

    /// The script's environment: CacheBar's own, with these settings layered over it.
    var scriptEnv: [String: String] {
        var e = appEnv
        for k in [warn, rows, lookback] {
            if let v = k.envValue { e[k.env] = v }
        }
        // The app runs --calibrate itself (`Monitor.calibrateIfDue`).
        e["AI_CACHE_INLINE_FIT"] = "0"
        return e
    }

    /// "notifications on · warn 10 minutes · 10 rows · look back 4 hours", with
    /// where a value came from when it isn't Settings.
    var summary: String {
        func from(_ k: Knob) -> String { k.fixedBy.map { " (\($0))" } ?? "" }
        let n = overrides.notifications != nil ? " (--notifications)" : ""
        return "notifications \(notifies ? "on" : "off")\(n) · warn \(warn.text)\(from(warn))"
            + " · \(rows.text)\(from(rows)) · look back \(lookback.text)\(from(lookback))"
    }
}

/// One number the script reads from its environment. For this run an argument
/// wins, then the environment CacheBar was started with, then Settings; with none
/// of them the script keeps its own default.
struct Knob {
    let flag: String
    let env: String
    /// Environment units per setting unit: 60 turns minutes into seconds.
    let scale: Int
    /// Seconds per environment unit, for showing an inherited duration exactly.
    let envSeconds: Int?
    /// The script's default in setting units, shown while nothing is set.
    let standard: Int
    let unit: (one: String, many: String)
    let argument: Int?
    let saved: Int?

    var inherited: Int? { appEnv[env].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }

    /// The flag or variable fixing this for the run; nil when Settings decides.
    var fixedBy: String? { argument != nil ? flag : inherited != nil ? env : nil }

    /// In setting units; an inherited value rounds down, never to zero.
    var value: Int { argument ?? inherited.map { max(1, $0 / scale) } ?? saved ?? standard }

    func label(_ n: Int) -> String { "\(n) \(n == 1 ? unit.one : unit.many)" }

    /// `value` as text, exact for an inherited duration ("20s").
    var text: String {
        if argument == nil, let v = inherited, let s = envSeconds { return hms(v * s) }
        return label(value)
    }

    /// Layered over the inherited environment; nil keeps whatever is inherited.
    var envValue: String? {
        if let a = argument { return String(a * scale) }
        if inherited != nil { return nil }
        return saved.map { String($0 * scale) }
    }
}

// MARK: - Data

enum PollResult {
    case data([Session], Budget?)
    case failed(String)
    /// The interpreter itself would not start (uninstalled since it was found).
    case pythonGone(String)

    static func read(_ r: Ran) -> PollResult {
        if let e = r.launchError { return .pythonGone(e) }
        if let why = r.failure { return .failed("ai-cache-bar.py \(why)") }
        if r.stdout.isEmpty { return .failed("ai-cache-bar.py --json printed nothing") }
        let decoder = JSONDecoder()
        do {
            let payload = try decoder.decode(Payload.self, from: r.stdout)
            return .data(payload.sessions, payload.budget)
        } catch {
            if let bare = try? decoder.decode([Session].self, from: r.stdout) { return .data(bare, nil) }
            return .failed("couldn't read ai-cache-bar.py --json: \(describe(error))")
        }
    }
}

/// `ai-cache-bar.py --compat --json`: whether the files Claude Code, the desktop
/// app and Codex write still have what the script reads. The script decides; the
/// app only shows it.
struct CompatReport: Decodable {
    struct Item: Decodable {
        let tool: String
        let ok: Bool
        let fatal: Bool
        let serves: String
        let detail: String
    }

    let items: [Item]
    let failures: Int
    let warnings: Int
    /// What was checked, e.g. "Claude Code 2.1.325, Codex 0.153.4".
    let key: String
    let summary: String

    var problems: [Item] { items.filter { !$0.ok } }
}

/// The once-a-day checks run at most this often (scaled for tests).
let dailyEvery: TimeInterval = 24 * 3600 / timeScale

final class Monitor: ObservableObject {
    static let shared = Monitor()

    @Published var sessions: [Session] = []
    @Published var budget: Budget?
    /// When `sessions` were read; nil until the first good poll.
    @Published var dataAt: Date?
    /// What went wrong on the latest poll. The last good data stays up, marked stale.
    @Published var problem: String?
    @Published var python = PythonLookup.locating
    @Published var prefs = Prefs.load() {
        didSet {
            guard prefs != oldValue else { return }
            prefs.save()
            // A longer look-back brings in chats that were already cold: record
            // them on the next poll instead of announcing them as news. A poll
            // already running still has the old look-back, so it is not that poll.
            if prefs.lookback.envValue != oldValue.lookback.envValue {
                seeded = false
                seedFrom = Date()
            }
            refresh()
        }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Why Launch at login isn't on, when macOS said no.
    @Published var launchAtLoginNote: String?
    /// The latest --compat report, and why the last run gave none.
    @Published var compat: CompatReport?
    @Published var compatProblem: String?
    /// The latest release the update check saw, and its outcome for Settings.
    @Published var latest: Release? = {
        let d = UserDefaults.standard
        guard let v = d.string(forKey: "latestVersion"),
              let page = d.string(forKey: "latestPage").flatMap(URL.init(string:)) else { return nil }
        return Release(version: v, page: page)
    }()
    @Published var updateStatus: String?
    /// Why notifications don't arrive as they should (`Notifier.note`).
    @Published var notificationNote: (text: String, opensSettings: Bool)?

    private var dataTitle = "🫥"
    private var lastState: [String: String] = [:]
    private var lastRewriteAt: [String: Int] = [:]
    private var lastBudgetTight = false
    /// The first poll only records state. Without this, launching while sessions are
    /// already cold fires a notification per session for news you did not ask for.
    private var seeded = false
    private var polling = false
    /// Refresh asked for while a poll was running: one more right after it.
    private var pollAgain = false
    private var locating = false
    private var locateAgain = false
    private var calibrating = false
    private var lastCalibration: Date?
    private var checkingCompat = false
    private var checkingUpdates = false
    /// Between the Mac's willSleep and didWake: no polls, so nothing that changed
    /// while asleep is announced (didWake records it instead).
    private var asleep = false
    /// The last wake or look-back change. A poll that started before it saw the
    /// Mac before sleep, or the old look-back, so it records quietly and leaves
    /// the next poll to seed from.
    private var seedFrom: Date?
    private var timer: Timer?
    private lazy var watcher = ChatWatcher { [weak self] in self?.chatsChanged() }
    private var lastPollStart: Date?
    private var watchWaiting = false
    /// A failed update check is tried again from this time (`updateRetryEvery`).
    private var updateRetryAt: Date?
    private var sigterm: DispatchSourceSignal?

    func start() {
        Notifier.shared.onChange = { [weak self] _ in
            let note = Notifier.shared.note
            debug("menu note: \(note?.text ?? "none")"
                + (note != nil && self?.prefs.notifies == false ? " (hidden: CacheBar's Notifications setting is off)" : ""))
            self?.notificationNote = note
        }
        Notifier.shared.requestAuthorization()
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in self?.wentToSleep()
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.cameBack(fromSleep: true)
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in self?.cameBack(fromSleep: false) }
        // A running --calibrate (or poll) must not outlive the app.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in terminateRunningTools() }
        signal(SIGTERM, SIG_IGN)
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler {
            terminateRunningTools()
            exit(0)
        }
        sigterm?.resume()
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            launchAtLoginNote = "Move CacheBar to Applications to enable Launch at login"
        }
        debug("script: \(scriptPath)")
        locate()
        // CACHEBAR_TEST_NOTIFICATION=1 fires one notification a few seconds after
        // launch, once authorization has had a chance to resolve.
        if appEnv["CACHEBAR_TEST_NOTIFICATION"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.sendTestNotification() }
        }
        watcher.update()
        timer = Timer.scheduledTimer(withTimeInterval: pollEvery, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        readInbox()
        // The switch in System Settings may have been flipped since.
        Notifier.shared.refresh()
        watcher.update()
        if prefs.checksUpdates, !asleep, updateRetryAt.map({ Date() >= $0 }) ?? true,
           lastUpdateCheck.map({ Date().timeIntervalSince($0) >= updateCheckEvery }) ?? true {
            checkForUpdates()
        }
        switch python {
        case .found: poll()
        case .locating: break
        // Look again in case one was installed meanwhile (xcode-select --install).
        case .none, .unusable: locate()
        }
    }

    /// Find a Python off the main thread, then poll. Also run when Settings changes
    /// the override, and on every tick while none is usable.
    func locate() {
        guard !locating else {
            locateAgain = true
            return
        }
        locating = true
        let remembered = UserDefaults.standard.string(forKey: rememberedPythonKey)
        DispatchQueue.global(qos: .utility).async {
            let found = Pythons.resolve(remembered: remembered)
            DispatchQueue.main.async { self.located(found) }
        }
    }

    private func located(_ found: PythonLookup) {
        locating = false
        if locateAgain {
            locateAgain = false
            locate()
            return
        }
        let changed = found != python
        python = found
        switch found {
        case .found(let py):
            if changed { debug("python: \(py.path)") }
            if py.source == "detected" { UserDefaults.standard.set(py.path, forKey: rememberedPythonKey) }
            calibrateIfDue(py)
            refresh()
        case .none:
            if changed { debug("error: no usable Python 3 found") }
        case .unusable(let path, let source, let why):
            if changed { debug("error: python \(path) (\(originPhrase(source))) is not usable: \(why)") }
        case .locating:
            break
        }
    }

    /// Settings changed the Python override, or asked to look again.
    func pythonSettingChanged() {
        python = .locating
        locate()
    }

    /// Remeasure the plan and codex calibrations at launch and then daily, off the
    /// poll path: polls tell the script not to measure inline (AI_CACHE_INLINE_FIT
    /// in `Prefs.scriptEnv`), because a scan of a large history could outlast the
    /// poll timeout and be killed every time.
    private func calibrateIfDue(_ py: Python) {
        guard !calibrating, lastCalibration.map({ Date().timeIntervalSince($0) >= dailyEvery }) ?? true
        else { return }
        let env = prefs.scriptEnv
        let script = scriptPath
        guard FileManager.default.fileExists(atPath: script) else { return }
        calibrating = true
        lastCalibration = Date()
        DispatchQueue.global(qos: .background).async { [weak self] in
            let r = runTool(py.path, [script, "--calibrate"], env: env, timeout: calibrateTimeout)
            if let why = r.failure { debug("error: ai-cache-bar.py --calibrate \(why)") } else { debug("calibrate: done") }
            DispatchQueue.main.async {
                self?.calibrating = false
                // Daily too, after the calibration so the two scans never overlap.
                self?.checkCompat()
            }
        }
    }

    /// `ai-cache-bar.py --compat --json`: at launch, daily, and from Settings. A
    /// problem is announced once per tool version (the report's `key`).
    func checkCompat() {
        guard case .found(let py) = python, !checkingCompat else { return }
        checkingCompat = true
        let env = prefs.scriptEnv
        let script = scriptPath
        DispatchQueue.global(qos: .background).async { [weak self] in
            // Exit 1 (problems) and 2 (nothing to check) still print the report.
            let r = runTool(py.path, [script, "--compat", "--json"], env: env, timeout: calibrateTimeout)
            let report = try? JSONDecoder().decode(CompatReport.self, from: r.stdout)
            DispatchQueue.main.async { self?.compatDone(report, r) }
        }
    }

    private func compatDone(_ report: CompatReport?, _ r: Ran) {
        checkingCompat = false
        guard let report else {
            compatProblem = "ai-cache-bar.py --compat \(r.failure ?? "printed no report")"
            debug("error: \(compatProblem!)")
            return
        }
        compat = report
        compatProblem = nil
        debug("compat: \(report.key.isEmpty ? "" : report.key + ": ")\(report.summary)")
        let d = UserDefaults.standard
        guard report.failures > 0, prefs.notifies, d.string(forKey: "compatNotified") != report.key,
              let first = report.items.first(where: { !$0.ok && $0.fatal }) else { return }
        // Remembered only once it was posted (see checkForUpdates).
        if Notifier.shared.post(
            title: "CacheBar can't read part of your chats",
            body: "\(report.key) changed what CacheBar relies on: \(first.serves)"
                + (report.failures > 1 ? " (+\(report.failures - 1) more)" : "") + ". Click for details.",
            group: "cachebar-compat", action: .settings) {
            d.set(report.key, forKey: "compatNotified")
        }
    }

    // MARK: Updates

    private var lastUpdateCheck: Date? { UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date }

    /// A newer release than this build, from the last update check.
    var availableUpdate: Release? {
        guard let l = latest, Updates.isNewer(l.version, than: Updates.currentVersion) else { return nil }
        return l
    }

    /// Daily, and from Settings; a check that failed (offline at login, say) is
    /// tried again after `updateRetryEvery`.
    func checkForUpdates() {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateStatus = "Checking…"
        Updates.fetchLatest { [weak self] result in
            guard let self else { return }
            self.checkingUpdates = false
            switch result {
            case .failure(let e):
                debug("update check failed: \(e.localizedDescription)")
                self.updateStatus = "Check failed: \(e.localizedDescription)"
                self.updateRetryAt = Date().addingTimeInterval(updateRetryEvery)
            case .success(let r):
                debug("update check: latest \(r.version), running \(Updates.currentVersion)")
                self.updateRetryAt = nil
                let d = UserDefaults.standard
                d.set(Date(), forKey: "lastUpdateCheck")
                d.set(r.version, forKey: "latestVersion")
                d.set(r.page.absoluteString, forKey: "latestPage")
                self.latest = r
                guard let u = self.availableUpdate else {
                    self.updateStatus = "Up to date (\(Updates.currentVersion))"
                    return
                }
                self.updateStatus = "CacheBar \(u.version) is available"
                // A banner like the others: not with the Notifications setting
                // off (the menu item still says it). Remembered only once it was
                // posted, so with notifications off in System Settings it is said
                // when they are on again.
                if self.prefs.notifies, d.string(forKey: "updateNotified") != u.version,
                   Notifier.shared.post(title: "CacheBar \(u.version) is available",
                                        body: "You have \(Updates.currentVersion). Click to open the release page.",
                                        group: "cachebar-update", action: .update) {
                    d.set(u.version, forKey: "updateNotified")
                }
            }
        }
    }

    // MARK: Sleep and wake

    private func wentToSleep() {
        asleep = true
        debug("sleep: polls paused")
    }

    /// Back from sleep: what changed meanwhile (chats that went cold overnight) is
    /// recorded, not announced, as at launch, and the menu refreshes at once rather
    /// than on the next tick. An unlock without sleep only refreshes: polls and
    /// notifications went on while the screen was locked.
    private func cameBack(fromSleep: Bool) {
        if fromSleep || asleep {
            asleep = false
            seeded = false
            seedFrom = Date()
            debug("wake: recording what changed while asleep, not announcing it")
        } else {
            debug("unlock: refresh")
        }
        refresh()
    }

    /// Test hook: CACHEBAR_TEST_INBOX names a file of actions (one per line),
    /// consumed on the next tick — a script can't click the menu, sleep the Mac
    /// or flip a switch in System Settings.
    private func readInbox() {
        guard let path = appEnv["CACHEBAR_TEST_INBOX"],
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(atPath: path)
        for action in text.split(separator: "\n") {
            debug("inbox: \(action)")
            switch action {
            case "refresh": refresh()
            case "test notification": sendTestNotification()
            case "sleep": wentToSleep()
            case "wake": cameBack(fromSleep: true)
            case "unlock": cameBack(fromSleep: false)
            case "click": Notifier.shared.lastAction?.perform()
            case "check updates": checkForUpdates()
            case "compat": checkCompat()
            case "settings": SettingsWindow.shared.show()
            case "notification settings": NoteAction.notifications.perform()
            case let a where a.hasPrefix("notifications "):
                Notifier.shared.force(String(a.dropFirst("notifications ".count)))
            default: break
            }
        }
    }

    /// A chat's transcript changed (Watch.swift): poll, but `watchGap` after the
    /// last poll began at the earliest. The last write of a burst still gets its
    /// poll, as one is left waiting for it.
    private func chatsChanged() {
        guard !watchWaiting else { return }
        let wait = lastPollStart.map { watchGap - Date().timeIntervalSince($0) } ?? 0
        guard wait > 0 else {
            refresh()
            return
        }
        watchWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.watchWaiting = false
            self?.refresh()
        }
    }

    /// Poll now (menu, Settings): right after the running poll, if there is one.
    func refresh() {
        if asleep { return }
        if polling { pollAgain = true } else { poll() }
    }

    /// The 15 s cadence. A poll still running (a slow or hung script) is never
    /// overlapped; it is killed at `scriptTimeout`.
    private func poll() {
        guard case .found(let py) = python, !polling, !asleep else { return }
        calibrateIfDue(py)
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            fail(appEnv["CACHEBAR_SCRIPT"] != nil
                 ? "CACHEBAR_SCRIPT: \(scriptPath) does not exist"
                 : "ai-cache-bar.py is missing (\(scriptPath)) — reinstall CacheBar")
            return
        }
        polling = true
        let env = prefs.scriptEnv
        let script = scriptPath
        let started = Date()
        lastPollStart = started
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = PollResult.read(runTool(py.path, [script, "--json"], env: env, timeout: scriptTimeout))
            DispatchQueue.main.async { self?.finish(result, python: py, started: started) }
        }
    }

    private func finish(_ result: PollResult, python py: Python, started: Date) {
        polling = false
        switch result {
        case .data(let rows, let b):
            problem = nil
            apply(rows, b, seeds: seedFrom.map { started >= $0 } ?? true)
        case .failed(let why):
            fail(why)
        case .pythonGone(let why):
            fail("\(py.path) could not start: \(why)")
            // Uninstalled or moved since it was found (a Homebrew or mise upgrade).
            if py.source == "detected" { UserDefaults.standard.removeObject(forKey: rememberedPythonKey) }
            pythonSettingChanged()
            return
        }
        if pollAgain {
            pollAgain = false
            poll()
        }
    }

    private func fail(_ why: String) {
        problem = why
        debug("error: \(why)")
    }

    /// `seeds` false: data from before a wake or a look-back change, recorded but
    /// never the baseline that later polls announce against.
    private func apply(_ rows: [Session], _ newBudget: Budget?, seeds: Bool = true) {
        sessions = rows
        budget = newBudget
        dataAt = Date()
        let counts = Dictionary(grouping: rows, by: \.state)
            .map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " ")
        debug("poll: \(rows.count) sessions" + (counts.isEmpty ? "" : " \(counts)"))
        if let top = rows.first(where: { $0.ttl_known }) {
            let est = (top.ttl_estimate ?? false) ? "~" : ""
            dataTitle = ["cold", "est_gone", "uncertain"].contains(top.state)
                ? "\(top.icon) \(hms(top.age))"
                : "\(top.icon) \(est)\(hms(top.left))"
        } else {
            dataTitle = "🫥"
        }

        let notify = prefs.notifies
        for row in rows where row.ttl_known && row.age < notifyMaxAge && !(row.ttl_estimate ?? false) {
            // Cold tax already paid: a fresh prefix rewrite in this session.
            if let wrote = row.rewrote, let at = row.rewrite_at {
                let isNew = lastRewriteAt[row.session] != at
                lastRewriteAt[row.session] = at
                if seeded, isNew, (row.rewrite_age ?? .max) <= 1800, notify {
                    Notifier.shared.post(
                        title: row.display,
                        body: "Rewrote \(kt(wrote)) cached tokens after \(hms(row.rewrite_gap ?? 0)) idle — "
                            + "≈\(String(format: "%.1f", row.rewrite_pct_5h ?? 0))% of the 5h limit.",
                        group: "cachebar-rewrite-\(row.session)")
                }
            }
            let was = lastState[row.session] ?? "warm"
            lastState[row.session] = row.state
            guard seeded, was != row.state, notify else { continue }
            // The chat title is the headline — a "Cache expiring:" prefix pushes
            // long titles out of the banner's single bold line.
            // Same wording as the script's --notify: list prices make a 1h-tier
            // write 2x base input and a 5-minute one 1.25x.
            let ttl = row.ttl ?? 3600
            if row.state == "expiring" {
                let refresh = ttl == 3600 ? "Any message refreshes the hour."
                    : "Any message refreshes its \(hms(ttl)) TTL."
                Notifier.shared.post(
                    title: row.display,
                    body: "Cache expiring — \(hms(row.left)) left on \(kt(row.cached)) cached. \(refresh)",
                    group: "cachebar-\(row.session)")
            } else if row.state == "cold" {
                Notifier.shared.post(
                    title: row.display,
                    body: "Cache went cold — next turn rewrites \(kt(row.cached)) at \(ttl <= 300 ? "1.25x" : "2x") "
                        + "instead of reading at 0.1x."
                        + ((row.idle_compact ?? false) ? " Less if Claude Code's idle compaction ran." : ""),
                    group: "cachebar-\(row.session)")
            }
        }
        if let b = newBudget {
            let tight = b.would_exhaust_5h
            if seeded, tight, !lastBudgetTight, notify {
                let cold = rows.filter { $0.ttl_known && $0.state == "cold" }.map(\.display)
                let who = cold.isEmpty ? b.detail
                    : "Cold: " + cold.prefix(2).joined(separator: " · ")
                      + (cold.count > 2 ? " +\(cold.count - 2) more" : "")
                Notifier.shared.post(
                    title: "Compacting everything would exhaust your 5h limit",
                    body: "\(b.chats) chats ≈ \(String(format: "%.1f", b.compaction_pct_5h))% "
                        + "but only \(b.left_pct_5h.map(pct) ?? "?")% left. \(who)",
                    group: "cachebar-budget")
            }
            lastBudgetTight = tight
        }
        if seeds { seeded = true }
    }

    /// Verifies delivery end to end.
    func sendTestNotification() {
        Notifier.shared.post(
            title: "CacheBar test notification",
            body: "Delivery works.")
    }

    /// The system owns this state; the toggle snaps back to what is registered,
    /// and the menu says why when macOS refused.
    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLoginNote = nil
        } catch {
            launchAtLoginNote = "Launch at login: \(error.localizedDescription)"
        }
        if SMAppService.mainApp.status == .requiresApproval {
            launchAtLoginNote = "Allow CacheBar under Login Items in System Settings"
            SMAppService.openSystemSettingsLoginItems()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Menu text

    var warmCount: Int {
        sessions.filter {
            $0.ttl_known && ["warm", "expiring", "est_warm"].contains($0.state)
        }.count
    }

    var shownSessions: ArraySlice<Session> { sessions.prefix(prefs.rows.value) }

    var title: String {
        switch python {
        case .none, .unusable: return "⚠️ no Python"
        case .locating, .found: break
        }
        if problem != nil { return dataAt == nil ? "⚠️" : "\(dataTitle) ?" }
        return dataAt == nil ? "…" : dataTitle
    }

    /// The menu's line about notifications that can't arrive; nothing to say while
    /// CacheBar's own Notifications setting is off.
    var notificationLine: (text: String, opensSettings: Bool)? {
        prefs.notifies ? notificationNote : nil
    }

    /// What's wrong, for the top of the menu; empty when nothing is.
    var problemLines: [String] {
        var lines: [String] = []
        switch python {
        case .none:
            lines = ["⚠️ No Python 3 found — CacheBar needs one to read your chats",
                     "Install Apple's Command Line Tools: xcode-select --install",
                     "…or pick a python3 in Settings"]
        case .unusable(let path, let source, let why):
            lines = ["⚠️ The python3 \(originPhrase(source)) isn't usable: \(why)",
                     path,
                     "Clear it or pick another in Settings"]
        case .locating, .found:
            if let p = problem { lines = ["⚠️ " + (p.count > 140 ? String(p.prefix(139)) + "…" : p)] }
        }
        if !lines.isEmpty, let at = dataAt {
            lines.append("Showing data as of \(ago(Date().timeIntervalSince(at))) ago")
        }
        return lines
    }
}

// MARK: - CLI

/// `CacheBar --status`: the Python the app would use, and what ai-cache-bar.py
/// --text shows under this run's settings. Non-zero when either half is missing.
func printStatus() -> Int32 {
    func fail(_ msg: String) -> Int32 {
        fflush(stdout)
        FileHandle.standardError.write("CacheBar: \(msg)\n".data(using: .utf8)!)
        return 1
    }
    let prefs = Prefs.load()
    switch Pythons.resolve(remembered: UserDefaults.standard.string(forKey: rememberedPythonKey)) {
    case .found(let py):
        print("python:   \(py.path) (Python \(py.version), \(py.origin))")
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            return fail("ai-cache-bar.py not found at \(scriptPath)")
        }
        print("script:   \(scriptPath)")
        print("settings: \(prefs.summary)")
        print("")
        let r = runTool(py.path, [scriptPath, "--text"], env: prefs.scriptEnv, timeout: scriptTimeout)
        print(String(decoding: r.stdout, as: UTF8.self), terminator: "")
        guard let why = r.failure else { return 0 }
        fflush(stdout)
        if !r.stderr.isEmpty { FileHandle.standardError.write(r.stderr.data(using: .utf8)!) }
        return fail("ai-cache-bar.py --text \(why)")
    case .unusable(let path, let source, let why):
        return fail("the python3 \(originPhrase(source)) (\(path)) isn't usable: \(why)")
    case .none, .locating:
        return fail("no Python 3 found. Install Apple's Command Line Tools (xcode-select --install), "
                    + "or name one with --python PATH, CACHEBAR_PYTHON or Settings.")
    }
}

/// `CacheBar --notifications`: what macOS has on record for this copy's
/// notifications. Only reads the settings, so it never brings up the prompt.
/// Non-zero when macOS doesn't let this copy notify.
func printNotificationStatus() -> Int32 {
    guard let id = Bundle.main.bundleIdentifier else {
        print("No app bundle (a bare binary): notifications go through osascript.")
        return 0
    }
    print("app:           \(Bundle.main.bundlePath) (\(id))")
    let done = DispatchSemaphore(value: 0)
    var code: Int32 = 1
    UNUserNotificationCenter.current().getNotificationSettings { s in
        func name(_ v: UNNotificationSetting) -> String {
            switch v {
            case .enabled: return "on"
            case .disabled: return "off"
            default: return "not supported"
            }
        }
        let status: String
        switch s.authorizationStatus {
        case .authorized: status = "allowed"
        case .provisional: status = "allowed (provisional: delivered quietly)"
        case .denied: status = "off — System Settings → Notifications → CacheBar → Allow notifications"
        case .notDetermined: status = "not asked yet, or macOS refuses this copy (CacheBar asks at launch)"
        default: status = "unknown (\(s.authorizationStatus.rawValue))"
        }
        let style: String
        switch s.alertStyle {
        case .banner: style = "banners"
        case .alert: style = "alerts"
        default: style = "none (Notification Center only)"
        }
        print("notifications: \(status)")
        print("  style:       \(style)")
        print("  on screen:   \(name(s.alertSetting)) · Notification Center: \(name(s.notificationCenterSetting))"
            + " · sound: \(name(s.soundSetting))")
        code = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional ? 0 : 1
        done.signal()
    }
    if done.wait(timeout: .now() + 10) == .timedOut { print("notifications: macOS did not answer") }
    return code
}

/// `CacheBar --compat`: ai-cache-bar.py --compat with the Python the app would use;
/// its exit status (0 fine, 1 a problem, 2 nothing to check).
func printCompat() -> Int32 {
    guard case .found(let py) = Pythons.resolve(
        remembered: UserDefaults.standard.string(forKey: rememberedPythonKey)) else {
        FileHandle.standardError.write("CacheBar: no usable Python 3 (CacheBar --status says why)\n"
            .data(using: .utf8)!)
        return 2
    }
    let r = runTool(py.path, [scriptPath, "--compat"], env: Prefs.load().scriptEnv, timeout: calibrateTimeout)
    print(String(decoding: r.stdout, as: UTF8.self), terminator: "")
    if r.launchError != nil || r.timedOut || r.signaled {
        FileHandle.standardError.write("CacheBar: ai-cache-bar.py --compat \(r.failure ?? "")\n".data(using: .utf8)!)
        return 2
    }
    if !r.stderr.isEmpty { FileHandle.standardError.write(r.stderr.data(using: .utf8)!) }
    return r.status
}

// MARK: - Menu

@main
struct CacheBarApp: App {
    @StateObject private var monitor = Monitor.shared

    init() {
        do {
            launchArguments = try Arguments.parse(CommandLine.arguments)
        } catch let e as Arguments.Invalid {
            FileHandle.standardError.write("CacheBar: \(e.message)\n\n\(Arguments.usage)\n".data(using: .utf8)!)
            exit(2)
        } catch {
            exit(2)
        }
        switch launchArguments.command {
        case .help:
            print(Arguments.usage)
            exit(0)
        case .version:
            print(appVersion)
            exit(0)
        case .status:
            exit(printStatus())
        case .notifications:
            exit(printNotificationStatus())
        case .compat:
            exit(printCompat())
        case .run:
            Monitor.shared.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            Text("Prompt cache · \(monitor.warmCount) warm / \(monitor.sessions.count) recent")
            ForEach(monitor.problemLines, id: \.self) { Text($0) }
            Divider()
            // Rows are information, not actions — nothing is safe to open on
            // click (README.md: deep links), so they are plain text.
            ForEach(monitor.shownSessions) { s in
                Text("\(s.icon)  \(s.display)  ·  \(s.detail)")
            }
            if monitor.sessions.count > monitor.shownSessions.count {
                Text("+\(monitor.sessions.count - monitor.shownSessions.count) more")
            }
            if let b = monitor.budget {
                Divider()
                Text(b.line)
                Text(b.detail)
                if let note = b.calibrationNote { Text(note) }
                if let r = b.reset {
                    Text("\(r.kind ?? "?") limit capping now · resets in \(hms(r.resets_in))")
                }
            }
            if let c = monitor.compat, c.failures > 0 {
                Divider()
                Text("⚠️ \(c.key): \(c.summary) — see Settings")
            }
            Divider()
            if let u = monitor.availableUpdate {
                // Not a chat: a release page is safe to open (AGENTS.md rule 6).
                Button("CacheBar \(u.version) is available…") { Updates.open(u.page) }
            }
            Toggle("Launch at login", isOn: Binding(
                get: { monitor.launchAtLogin },
                set: { monitor.setLaunchAtLogin($0) }))
            if let note = monitor.launchAtLoginNote { Text(note) }
            Button("Refresh now") { monitor.refresh() }
            if let note = monitor.notificationLine {
                if note.opensSettings {
                    // Not a chat: System Settings is safe to open (AGENTS.md rule 6).
                    Button(note.text) { NoteAction.notifications.perform() }
                } else {
                    Text(note.text)
                }
            }
            Button("Send test notification") { monitor.sendTestNotification() }
            Divider()
            Button("Settings…") { SettingsWindow.shared.show() }
                .keyboardShortcut(",")
            Button("Quit CacheBar") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Text(monitor.title)
        }
    }
}
