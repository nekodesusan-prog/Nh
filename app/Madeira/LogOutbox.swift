// (log-outbox, Dec 10 2026, Cameron: "i want every log"). Every log the app would send (crash reports, Get Help reports,
// Get Help zips, the auto-sent logs after a crash) goes through this outbox to the server's POST /logs, which has no
// limits and no Sentry. A log is saved on disk FIRST, uploaded by a background URLSession (it keeps going after Madeira
// is closed), and deleted only when the server answers {"ok":true} (the bytes are in R2). Anything else keeps it and
// tries again later (30 s, 2 min, 10 min, 1 h, 6 h, then every 6 h) and at every launch, network change and every 5 min.
// Nothing expires by age; the only cap is 2 GB on disk (oldest dropped, logged). On in test builds, off in public ones; env.MADEIRA_LOG_OUTBOX = 0 / 1 decides
// (when off, the old routes alone run, as before).
import Foundation
import Network
import SwiftUI

final class LogOutbox: NSObject, ObservableObject, URLSessionDataDelegate {
    static let shared = LogOutbox()
    // Off unless set: test builds set it (TestDefaults), public builds do not.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_LOG_OUTBOX", fallback: false) }

    struct Item: Codable {
        var id: String
        var kind: String          // crash-report, help-report, help-zip, auto-logs, share-logs
        var game: String
        var file: String          // name of the body file in the folder
        var contentType: String
        var created: Date
        var attempts: Int
        var nextTry: Date
        var lastStatus: Int
        var truncated: Bool
    }

    /// How many logs are still waiting to reach the server (for the "Logs sent" note).
    @Published private(set) var waiting = 0
    @Published private(set) var lastSent: Date?

    private let lock = NSLock()
    private var inFlight = Set<String>()
    private var answers = [Int: Data]()
    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "madeira.log-outbox")
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.waitsForConnectivity = true
        c.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    static let maxBody = 80 * 1024 * 1024        // the server takes 90 MB; a bigger log keeps its END
    static let maxDisk: UInt64 = 2 * 1024 * 1024 * 1024
    static let backoff: [TimeInterval] = [30, 120, 600, 3600, 21600]

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let f = base.appendingPathComponent("log-outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    /// Call once at launch (after LogTrail.install()).
    func start() {
        guard Self.enabled else { LogStore.shared.log("[log-outbox] off (env.MADEIRA_LOG_OUTBOX = 0)"); return }
        monitor.pathUpdateHandler = { [weak self] path in if path.status == .satisfied { self?.kick() } }
        monitor.start(queue: DispatchQueue(label: "madeira.log-outbox.path"))
        DispatchQueue.main.async {
            self.timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.kick() }
        }
        _ = session  // reattaches to uploads a closed Madeira left running
        kick()
    }

    // MARK: Adding a log

    /// Saves `data` (never nil, never skipped) and starts sending. Returns the log's id.
    @discardableResult
    func enqueue(kind: String, data: Data, game: String = "", contentType: String = "application/octet-stream", id: String = UUID().uuidString) -> String? {
        guard Self.enabled else { return nil }
        var body = data
        var truncated = false
        if body.count > Self.maxBody { body = body.suffix(Self.maxBody); truncated = true }
        let file = id + ".bin"
        do { try body.write(to: Self.folder.appendingPathComponent(file), options: .atomic) }
        catch { LogStore.shared.log("[log-outbox] could not save \(kind): \(error.localizedDescription)", level: .error); return nil }
        save(Item(id: id, kind: kind, game: game, file: file, contentType: contentType, created: Date(), attempts: 0,
                  nextTry: Date(), lastStatus: 0, truncated: truncated))
        LogStore.shared.log("[log-outbox] saved \(kind) \(id.prefix(8)) (\(body.count) bytes\(truncated ? ", end only" : ""))")
        kick()
        return id
    }

    /// Same for a file already on disk (a zip): copied, so the caller can delete its own.
    @discardableResult
    func enqueue(kind: String, fileAt url: URL, game: String = "", contentType: String = "application/zip", id: String = UUID().uuidString) -> String? {
        guard Self.enabled, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return enqueue(kind: kind, data: data, game: game, contentType: contentType, id: id)
    }

    // MARK: Sending

    func kick() {
        guard Self.enabled else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            trimDisk()
            let items = all().sorted { $0.created < $1.created }
            DispatchQueue.main.async { self.waiting = items.count }
            for item in items where item.nextTry <= Date() {
                lock.lock(); let fresh = inFlight.insert(item.id).inserted; lock.unlock()
                guard fresh else { continue }
                send(item)
            }
        }
    }

    private func send(_ item: Item) {
        guard let key = GetHelp.key else { release(item.id); return }
        var r = URLRequest(url: GetHelpCore.server.appendingPathComponent("logs"))
        r.httpMethod = "POST"
        r.setValue(key, forHTTPHeaderField: "x-madeira-key")
        r.setValue(item.id, forHTTPHeaderField: "x-log-id")
        r.setValue(item.kind, forHTTPHeaderField: "x-log-kind")
        r.setValue(item.contentType, forHTTPHeaderField: "content-type")
        r.setValue(BuildStamp.text, forHTTPHeaderField: "x-app-version")
        r.setValue(GetHelp.playerID ?? "", forHTTPHeaderField: "x-player-id")
        r.setValue(ascii(item.game), forHTTPHeaderField: "x-game")
        r.setValue(ClaudeHelp.deviceLine().components(separatedBy: "\n").first.map(ascii) ?? "", forHTTPHeaderField: "x-device")
        let task = session.uploadTask(with: r, fromFile: Self.folder.appendingPathComponent(item.file))
        task.taskDescription = item.id
        task.resume()
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); answers[dataTask.taskIdentifier, default: Data()].append(data); lock.unlock()
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        lock.lock(); let body = answers.removeValue(forKey: task.taskIdentifier) ?? Data(); lock.unlock()
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let ok = error == nil && status == 200
            && ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["ok"] as? Bool == true
        release(id)
        guard var item = all().first(where: { $0.id == id }) else { return }
        if ok {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(item.file))
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(id + ".json"))
            LogStore.shared.log("[log-outbox] sent \(item.kind) \(id.prefix(8)) after \(item.attempts + 1) try(ies)")
            DispatchQueue.main.async { self.lastSent = Date() }
        } else {
            item.attempts += 1
            item.lastStatus = status
            item.nextTry = Date().addingTimeInterval(Self.backoff[min(item.attempts - 1, Self.backoff.count - 1)])
            save(item)
            LogStore.shared.log("[log-outbox] \(item.kind) \(id.prefix(8)) not stored yet (HTTP \(status), \(error.map { String(describing: $0) } ?? "no error")), kept, try \(item.attempts)",
                                level: .error)
        }
        kick()
    }

    // MARK: Disk

    private func save(_ item: Item) {
        guard let data = try? JSONEncoder().encode(item) else { return }
        try? data.write(to: Self.folder.appendingPathComponent(item.id + ".json"), options: .atomic)
    }

    private func all() -> [Item] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap {
            (try? Data(contentsOf: Self.folder.appendingPathComponent($0))).flatMap { try? JSONDecoder().decode(Item.self, from: $0) }
        }
    }

    /// Over 2 GB: the oldest go (and the log says so). Normally never reached.
    private func trimDisk() {
        var items = all().sorted { $0.created < $1.created }
        func size(_ i: Item) -> UInt64 {
            ((try? FileManager.default.attributesOfItem(atPath: Self.folder.appendingPathComponent(i.file).path))?[.size] as? UInt64) ?? 0
        }
        var total = items.reduce(0) { $0 + size($1) }
        while total > Self.maxDisk, let oldest = items.first {
            total -= size(oldest); items.removeFirst()
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(oldest.file))
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(oldest.id + ".json"))
            LogStore.shared.log("[log-outbox] disk cap: dropped the oldest log \(oldest.id.prefix(8))", level: .error)
        }
    }

    private func release(_ id: String) { lock.lock(); inFlight.remove(id); lock.unlock() }
    private func ascii(_ s: String) -> String { String(s.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }.prefix(80).map(Character.init)) }
}

/// "Logs sent" note with a Share button (Cameron Dec 10): shown after a crash or after the player shares logs.
/// `zip` is the zip the app made (the same one the outbox sent); Share hands it to the system share sheet.
struct LogsSentNote: View {
    @ObservedObject var outbox = LogOutbox.shared
    var zip: URL?
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: outbox.waiting == 0 ? "checkmark.circle.fill" : "arrow.up.circle")
            VStack(alignment: .leading, spacing: 2) {
                Text(outbox.waiting == 0 ? L("Logs sent") : L("Logs will be sent")).font(.headline)
                Text(outbox.waiting == 0 ? L("The Madeira team has them. You don't need to do anything.")
                                         : L("Saved on this device. They send by themselves when there is a connection."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if let zip { ShareLink(item: zip) { Text("Share") } }
        }
        .padding(12)
    }
}

// MARK: A game run's logs

extension LogOutbox {
    /// Logs of a game that stopped by itself go without a tap only while Settings > Logs > Send crash reports is on.
    static var autoSend: Bool { enabled && CrashReports.on && GetHelp.key != nil }

    /// The same scrubbed zip Get Help sends, queued. title "": the last log with a game in it.
    static func sendRun(kind: String, title: String, windowsPath: String, done: (@Sendable (URL?) -> Void)? = nil) {
        let device = ClaudeHelp.deviceLine() + "\nMadeira " + BuildStamp.text
        DispatchQueue.global(qos: .utility).async {
            let report = GetHelp.report(game: nil, title: title.isEmpty ? nil : title, device: device)
            let zip = GetHelpUpload.make(title: title, windowsPath: windowsPath, report: report, gameText: nil, device: device)
            if let zip { shared.enqueue(kind: kind, fileAt: zip, game: title) }
            DispatchQueue.main.async { done?(zip) }
        }
    }
}

/// Settings > Logs: send the last game's logs to the team, then say so.
struct SendLogsToTeamSection: View {
    @State private var zip: URL?
    @State private var busy = false
    private func send() {
        guard !busy else { return }
        busy = true
        LogOutbox.sendRun(kind: "share-logs", title: "", windowsPath: "") { made in
            Task { @MainActor in zip = made; busy = false }
        }
    }
    var body: some View {
        Section {
            Button(action: send) { Text(busy ? L("Getting the logs ready…") : L("Send Logs to the Team")) }
                .disabled(busy)
                .padRow("logs-send-team") { send() }
            if let zip { LogsSentNote(zip: zip) }
        } footer: {
            Text("Sends the last game's log and your settings to the Madeira team, with personal details taken out.")
        }
    }
}
