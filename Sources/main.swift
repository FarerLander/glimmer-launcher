// Glimmer Launcher – load, unload and configure Meta's Muse Glimmer models on Apple silicon.
// Unofficial, not affiliated with Meta. Runs Meta's muse-inference runtime from ~/Muse-Glimmer.
//
// Memory hygiene: no log kept in RAM (file only), no growing collections,
// status polling via kernel calls (no subprocesses), networking without cache.

import AppKit
import Combine
import SwiftUI
import ServiceManagement
import Darwin
import Security

// MARK: - Paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let root = home.appendingPathComponent("Muse-Glimmer")
    static let config = root.appendingPathComponent("glimmer.toml")
    static let startScript = root.appendingPathComponent("start.sh")
    static let log = root.appendingPathComponent("serve.log")
    static let venvMarker = root.path + "/.venv/"
    static let selection = home.appendingPathComponent("Library/Application Support/muse-inference/default-model")
}

// MARK: - Configuration (glimmer.toml stays the single source of truth)

struct Settings: Equatable {
    var host = "127.0.0.1"
    var port = 8000
    var context = 131072
    var maxTokens = 16384
    var concurrency = 1
    var prefixCache = 8
    var draft = 7
    var kv4bit = true
    var dflash = true
}

enum ConfigFile {
    static func read() -> Settings {
        var s = Settings()
        guard let text = try? String(contentsOf: Paths.config, encoding: .utf8) else { return s }
        var kvSeen = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("kv_storage") { kvSeen = true }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let hash = val.firstIndex(of: "#") { val = val[..<hash].trimmingCharacters(in: .whitespaces) }
            switch key {
            case "host": s.host = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            case "port": s.port = Int(val) ?? s.port
            case "context": s.context = Int(val) ?? s.context
            case "default_max_tokens": s.maxTokens = Int(val) ?? s.maxTokens
            case "concurrency": s.concurrency = Int(val) ?? s.concurrency
            case "prefix_cache_entries": s.prefixCache = Int(val) ?? s.prefixCache
            case "dflash_n_draft": s.draft = Int(val) ?? s.draft
            case "dflash": s.dflash = (val == "true")
            default: break
            }
        }
        // kv_storage is active only if an uncommented line exists
        s.kv4bit = kvSeen && text.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("kv_storage")
        }
        return s
    }

    /// Changes values only; comments and order are preserved.
    static func write(_ s: Settings) throws {
        let text = try String(contentsOf: Paths.config, encoding: .utf8)
        let values: [String: String] = [
            "host": "\"\(s.host)\"",
            "port": "\(s.port)",
            "context": "\(s.context)",
            "default_max_tokens": "\(s.maxTokens)",
            "concurrency": "\(s.concurrency)",
            "prefix_cache_entries": "\(s.prefixCache)",
            "dflash_n_draft": "\(s.draft)",
            "dflash": s.dflash ? "true" : "false",
        ]
        var out: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isKv = trimmed.hasPrefix("kv_storage") || trimmed.hasPrefix("# kv_storage")
            if isKv {
                line = s.kv4bit ? "kv_storage = \"q4_gs32_zpf16\"" : "# kv_storage = \"q4_gs32_zpf16\""
            } else if !trimmed.hasPrefix("#"), let eq = line.firstIndex(of: "=") {
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                if let v = values[key] {
                    let rest = line[line.index(after: eq)...]
                    let comment = rest.firstIndex(of: "#").map { "   " + String(rest[$0...]) } ?? ""
                    line = "\(key) = \(v)\(comment)"
                }
            }
            out.append(line)
        }
        try out.joined(separator: "\n").write(to: Paths.config, atomically: true, encoding: .utf8)
    }
}

// MARK: - API key in the Keychain (not in plain-text preferences)

enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.farerlander.glimmer-launcher",
        kSecAttrAccount as String: "api-key",
    ]
    static func read() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func write(_ value: String) {
        let data = Data(value.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = base; q[kSecValueData as String] = data
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

// MARK: - Find processes and measure memory (no subprocesses)

enum Procs {
    /// All processes whose executable path or arguments live in ~/Muse-Glimmer/.venv.
    static func serverPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var result: [pid_t] = []
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(max(n, 0))) where pid > 0 {
            if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
                let path = String(cString: pathBuf)
                if path.hasPrefix(Paths.venvMarker) { result.append(pid); continue }
            }
            if let args = arguments(of: pid), args.contains(Paths.venvMarker),
               args.contains("muse-inference") || args.contains("muse_glimmer") {
                result.append(pid)
            }
        }
        return result
    }

    private static func arguments(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0, size < 1 << 20 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix(size).map { $0 == 0 ? 32 : $0 }, as: UTF8.self)
    }

    /// RAM used by all server processes in bytes: max of resident size (includes mapped
    /// weights) and physical footprint (includes GPU buffers).
    static func footprint(_ pids: [pid_t]) -> UInt64 {
        var total: UInt64 = 0
        for pid in pids {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            if ok == 0 { total += max(info.ri_resident_size, info.ri_phys_footprint) }
        }
        return total
    }
}

// MARK: - Model catalog (from `muse-inference pull --list`)

struct CatalogEntry: Identifiable, Hashable {
    let model: String      // e.g. glimmer_1_5
    let variant: String    // checkpoint folder
    let recommended: Bool
    let downloaded: Bool
    let selected: Bool
    var id: String { model + "/" + variant }

    var displayModel: String {
        model.replacingOccurrences(of: "glimmer_", with: "Glimmer ").replacingOccurrences(of: "_", with: ".")
    }
    /// Maximum context of the Mac export.
    var maxContext: Int { CatalogEntry.maxContext(variantOrPath: variant) }
    static func maxContext(variantOrPath: String) -> Int {
        variantOrPath.contains("128K") ? 131056 : 838848
    }
}

enum CLI {
    static let binary = Paths.root.appendingPathComponent(".venv/bin/muse-inference")

    /// Short blocking call – use from a background thread only.
    static func run(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func parseList(_ text: String) -> [CatalogEntry] {
        var out: [CatalogEntry] = []
        var current: String?
        var inList = false
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Available models") { inList = true; continue }
            guard inList else { continue }
            if line.hasPrefix("    ") {
                guard let model = current else { continue }
                let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
                guard let v = parts.first else { continue }
                out.append(CatalogEntry(model: model, variant: String(v),
                                        recommended: line.contains("[recommended]"),
                                        downloaded: line.contains("[downloaded]"),
                                        selected: line.contains("[selected]")))
            } else if line.hasPrefix("  ") {
                current = line.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)
            }
        }
        return out
    }

    /// Size of all Glimmer downloads in the Hugging Face cache (incl. incomplete files).
    static func cacheBytes() -> UInt64 {
        let hub = Paths.home.appendingPathComponent(".cache/huggingface/hub")
        guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: hub.path) else { return 0 }
        var total: UInt64 = 0
        for d in dirs where d.contains("Glimmer") {
            let blobs = hub.appendingPathComponent(d).appendingPathComponent("blobs")
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: blobs.path) else { continue }
            for f in files {
                let attr = try? FileManager.default.attributesOfItem(atPath: blobs.appendingPathComponent(f).path)
                total += (attr?[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
        return total
    }
}

// MARK: - Server control

enum ServerState: Equatable { case off, loading, running, stopping, failed(String) }

@MainActor
final class Server: ObservableObject {
    @Published var state: ServerState = .off
    @Published var memoryGB: Double = 0
    @Published var settings = ConfigFile.read()
    @Published var saved = ConfigFile.read()
    @Published var loginItem = SMAppService.mainApp.status == .enabled
    @Published var urlText = ""
    @Published var urlError: String?
    @Published var apiKey = Keychain.read() ?? "local" {
        didSet { Keychain.write(apiKey) }
    }
    @Published var showKey = false
    /// Live from the server (/v1/models), only while it runs.
    @Published var loadedModel: String?
    @Published var loadedContext: Int?
    /// Model selected in muse-inference (used on next load).
    @Published var selectedModel = Server.readSelection()
    @Published var catalog: [CatalogEntry] = []
    @Published var pickedID = ""
    @Published var busyText: String?          // selection/download in progress
    @Published var downloadedGB: Double = 0
    private var pullProcess: Process?
    private var downloadStartBytes: UInt64 = 0
    private var downloadTimer: Timer?

    private var process: Process?
    private var timer: Timer?
    private var fastPolling = false
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 2
        return URLSession(configuration: c)
    }()

    init() { urlText = Server.url(for: saved); schedule(interval: 10); refresh() }

    static func url(for s: Settings) -> String { "http://\(s.host):\(s.port)/v1" }
    /// Always probe via loopback, even if the server listens on 0.0.0.0.
    private var probeURL: URL? { URL(string: "http://127.0.0.1:\(saved.port)/v1/models") }
    var dirty: Bool { settings != saved || urlText != Server.url(for: saved) }

    static func readSelection() -> String {
        guard let data = try? Data(contentsOf: Paths.selection),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "none selected" }
        let id = obj["model_id"] as? String ?? "?"
        let variant = (obj["path"] as? String).map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? ""
        return variant.isEmpty ? id : "\(id) · \(variant)"
    }

    // Poll fast while the window is visible, rarely otherwise.
    func setVisible(_ visible: Bool) {
        fastPolling = visible
        schedule(interval: visible ? 2 : 10)
        if visible {
            settings = ConfigFile.read(); saved = settings
            urlText = Server.url(for: saved); urlError = nil
            selectedModel = Server.readSelection()
            refresh()
            loadCatalog()
        }
    }

    // MARK: Models

    var picked: CatalogEntry? { catalog.first { $0.id == pickedID } }
    var activeEntry: CatalogEntry? { catalog.first { $0.selected } }
    /// Context limit of the selected model.
    var contextCap: Int {
        guard let path = Server.selectionPath() else { return 838848 }
        return CatalogEntry.maxContext(variantOrPath: path)
    }

    static func selectionPath() -> String? {
        guard let data = try? Data(contentsOf: Paths.selection),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["path"] as? String
    }

    func loadCatalog() {
        guard busyText == nil || pullProcess != nil else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let (_, text) = CLI.run(["pull", "--list"])
            let entries = CLI.parseList(text)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.catalog = entries
                    if self.picked == nil {
                        self.pickedID = entries.first { $0.selected }?.id ?? entries.first?.id ?? ""
                    }
                    self.selectedModel = Server.readSelection()
                }
            }
        }
    }

    /// Select a downloaded model (offline, seconds) and reload if running.
    func usePicked() {
        guard let e = picked, e.downloaded, busyText == nil else { return }
        busyText = "Switching to \(e.displayModel) …"
        let wasRunning = state == .running || state == .loading
        DispatchQueue.global(qos: .userInitiated).async {
            let (code, _) = CLI.run(["pull", e.model, "--variant", e.variant])
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.busyText = nil
                    if code != 0 { self.state = .failed("Could not select model") }
                    self.loadCatalog()
                    self.selectedModel = Server.readSelection()
                    if wasRunning && code == 0 { self.restart() }
                }
            }
        }
    }

    /// Download a missing model (selects it afterwards).
    func downloadPicked() {
        guard let e = picked, !e.downloaded, pullProcess == nil else { return }
        let logURL = Paths.root.appendingPathComponent("pull.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        let p = Process()
        p.executableURL = CLI.binary
        p.arguments = ["pull", e.model, "--variant", e.variant]
        p.standardOutput = handle
        p.standardError = handle
        p.terminationHandler = { proc in
            try? handle.close()
            let code = proc.terminationStatus
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.downloadEnded(code) }
            }
        }
        downloadStartBytes = CLI.cacheBytes()
        downloadedGB = 0
        do { try p.run() } catch { try? handle.close(); return }
        pullProcess = p
        busyText = "Downloading \(e.displayModel) …"
        let t = Timer(timeInterval: 2, repeats: true) { _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = CLI.cacheBytes()
                    self.downloadedGB = Double(now > self.downloadStartBytes ? now - self.downloadStartBytes : 0) / 1_000_000_000
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        downloadTimer = t
    }

    func cancelDownload() { pullProcess?.terminate() }

    private func downloadEnded(_ code: Int32) {
        downloadTimer?.invalidate(); downloadTimer = nil
        let cancelled = pullProcess?.terminationReason == .uncaughtSignal || code == 15
        pullProcess = nil
        busyText = nil
        if code != 0 && !cancelled { state = .failed("Download failed – see pull.log") }
        loadCatalog()
    }

    private func schedule(interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
        }
        t.tolerance = interval * 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        let pids = Procs.serverPIDs()
        memoryGB = Double(Procs.footprint(pids)) / 1_073_741_824
        if pids.isEmpty { loadedModel = nil; loadedContext = nil }
        if state == .stopping, pids.isEmpty { state = .off; return }
        if pids.isEmpty {
            if case .failed = state { return }
            if state != .loading { state = .off }
            return
        }
        guard let url = probeURL else { return }
        session.dataTask(with: url) { [weak self] data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            var id: String?, ctx: Int?
            if ok, let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let first = (obj["data"] as? [[String: Any]])?.first {
                id = first["id"] as? String
                ctx = first["context_length"] as? Int
            }
            let (fid, fctx) = (id, ctx)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.healthResult(ok, id: fid, context: fctx) }
            }
        }.resume()
    }

    private func healthResult(_ ok: Bool, id: String?, context: Int?) {
        if ok { state = .running; loadedModel = id; loadedContext = context }
        else if state != .stopping { state = .loading }
    }

    private func processEnded(_ code: Int32) {
        process = nil
        if state == .stopping || code == 0 || code == 15 { state = .off }
        else { state = .failed("Server exited (code \(code)) – see log") }
    }

    var runtimeInstalled: Bool { FileManager.default.isExecutableFile(atPath: CLI.binary.path) }

    func start() {
        guard runtimeInstalled else {
            state = .failed("Runtime not found in ~/Muse-Glimmer – run runtime/install-runtime.sh"); return
        }
        guard Procs.serverPIDs().isEmpty else { refresh(); return }
        FileManager.default.createFile(atPath: Paths.log.path, contents: nil) // truncate log on every start
        guard let handle = try? FileHandle(forWritingTo: Paths.log) else { state = .failed("Cannot write log file"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        var args = [Paths.startScript.path]
        if saved.context > contextCap { args += ["--context", "\(contextCap)"] }
        p.arguments = args
        p.currentDirectoryURL = Paths.root
        p.standardOutput = handle
        p.standardError = handle
        p.terminationHandler = { [weak self] proc in
            try? handle.close()
            let code = proc.terminationStatus
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.processEnded(code) }
            }
        }
        do {
            try p.run()
            process = p
            state = .loading
            schedule(interval: 2)
        } catch {
            try? handle.close()
            state = .failed("Failed to start")
        }
    }

    /// Stops server and worker. Waits up to `timeout` seconds, then kills.
    func stop(timeout: TimeInterval = 10, then: (() -> Void)? = nil) {
        state = .stopping
        let pids = Procs.serverPIDs()
        pids.forEach { kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(timeout)
        func check() {
            let left = Procs.serverPIDs()
            if left.isEmpty || Date() > deadline {
                left.forEach { kill($0, SIGKILL) }
                self.process = nil
                self.state = .off
                self.memoryGB = 0
                if !self.fastPolling { self.schedule(interval: 10) }
                then?()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { check() }
        }
        check()
    }

    func restart() { stop { self.start() } }

    func apply() {
        // validate base URL and split into host/port
        guard let c = URLComponents(string: urlText.trimmingCharacters(in: .whitespaces)),
              c.scheme == "http", let host = c.host, !host.isEmpty,
              let port = c.port, (1...65535).contains(port) else {
            urlError = "Format: http://HOST:PORT/v1"; return
        }
        urlError = nil
        settings.host = host
        settings.port = port
        do {
            try ConfigFile.write(settings)
            saved = ConfigFile.read()
            settings = saved
            urlText = Server.url(for: saved)
            if state == .running || state == .loading { restart() }
        } catch {
            state = .failed("Could not save settings")
        }
    }

    func toggleLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {}
        loginItem = SMAppService.mainApp.status == .enabled
    }

    /// Synchronous stop used when the app quits.
    func stopBlocking() {
        pullProcess?.terminate()
        let pids = Procs.serverPIDs()
        guard !pids.isEmpty else { return }
        pids.forEach { kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(8)
        while !Procs.serverPIDs().isEmpty && Date() < deadline { usleep(200_000) }
        Procs.serverPIDs().forEach { kill($0, SIGKILL) }
    }
}

// MARK: - UI

struct ContentView: View {
    @ObservedObject var server: Server

    // 838848 = max of the Mac export (rc5): 4 GB sequence-storage limit in the Metal executor.
    private let contexts = [32768, 65536, 131072, 262144, 524288, 838848]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            modelPicker
            Divider()
            connection
            Divider()
            settings
            Divider()
            footer
        }
        .padding(16)
        .frame(width: 420)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "sparkles").foregroundStyle(.purple)
                Text(server.activeEntry?.displayModel ?? "Glimmer Launcher").font(.headline)
                Spacer()
                Circle().fill(statusColor).frame(width: 8, height: 8)
                Text(statusText).font(.callout).foregroundStyle(.secondary)
            }
            if case .failed(let msg) = server.state {
                Text(msg).font(.caption).foregroundStyle(.red)
            }
            Text(server.memoryGB > 0.05
                 ? String(format: "RAM %.1f GB  ·  Port %d", server.memoryGB, server.saved.port)
                 : "RAM free  ·  Port \(server.saved.port)")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack {
                if server.state == .off || isFailed {
                    Button("Load") { server.start() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Unload") { server.stop() }.disabled(server.state == .stopping)
                }
                Spacer()
                Button("Restart") { server.restart() }
                    .disabled(server.state != .running)
            }
        }
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Model").font(.subheadline).bold()
            if !server.runtimeInstalled {
                Text("Runtime not installed. Run runtime/install-runtime.sh (see README).")
                    .font(.caption).foregroundStyle(.orange)
            } else if server.catalog.isEmpty {
                Text("Reading model catalog …").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("", selection: $server.pickedID) {
                    ForEach(server.catalog) { e in
                        Text("\(e.displayModel) · \(e.variant)"
                             + (e.selected ? "  ● active" : e.downloaded ? "  ✓" : "")
                             + (e.recommended ? "  (recommended)" : ""))
                            .tag(e.id)
                    }
                }
                .labelsHidden()
                .disabled(server.busyText != nil)
            }
            if let busy = server.busyText {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(busy + (server.downloadedGB > 0 ? String(format: " %.1f GB", server.downloadedGB) : ""))
                        .font(.caption).monospacedDigit()
                    Spacer()
                    if busy.hasPrefix("Downloading") {
                        Button("Cancel") { server.cancelDownload() }
                    }
                }
            } else if let e = server.picked {
                HStack {
                    Text(e.selected ? "Active model · max \(e.maxContext / 1024)K context"
                         : e.downloaded ? "Downloaded · max \(e.maxContext / 1024)K context"
                         : "Not downloaded · approx. 16–17 GB")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !e.selected {
                        if e.downloaded {
                            Button(server.state == .running ? "Use & reload" : "Use") { server.usePicked() }
                        } else {
                            Button("Download") { server.downloadPicked() }
                        }
                    }
                }
            }
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("OpenAI Compatible").font(.subheadline).bold()
            HStack {
                Text("Base URL").frame(width: 70, alignment: .leading).foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8000/v1", text: $server.urlText)
                    .textFieldStyle(.roundedBorder).font(.system(.caption, design: .monospaced))
                copyButton(server.urlText)
            }
            if let err = server.urlError {
                Text(err).font(.caption).foregroundStyle(.red).padding(.leading, 78)
            } else if server.urlText.contains("0.0.0.0") {
                Text("Reachable from your whole network – the server does not check API keys.")
                    .font(.caption).foregroundStyle(.orange).padding(.leading, 78)
            }
            HStack {
                Text("API Key").frame(width: 70, alignment: .leading).foregroundStyle(.secondary)
                Group {
                    if server.showKey { TextField("local", text: $server.apiKey) }
                    else { SecureField("local", text: $server.apiKey) }
                }
                .textFieldStyle(.roundedBorder).font(.system(.caption, design: .monospaced))
                Button { server.showKey.toggle() } label: {
                    Image(systemName: server.showKey ? "eye.slash" : "eye")
                }.buttonStyle(.borderless).help(server.showKey ? "Hide" : "Show")
                copyButton(server.apiKey)
            }
            Text("Not checked by the server.")
                .font(.caption2).foregroundStyle(.secondary).padding(.leading, 78)
            HStack(alignment: .top) {
                Text("Model ID").frame(width: 70, alignment: .leading).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    if let id = server.loadedModel {
                        Text(id).font(.system(.caption, design: .monospaced)).bold()
                        Text("loaded · \(server.selectedModel.components(separatedBy: " · ").last ?? "")"
                             + (server.loadedContext.map { " · \($0 / 1024)K context" } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text(server.selectedModel.components(separatedBy: " · ").first ?? "")
                            .font(.system(.caption, design: .monospaced))
                        Text("not loaded").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let id = server.loadedModel { copyButton(id) }
            }
        }.font(.callout)
    }

    private func copyButton(_ value: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        } label: { Image(systemName: "doc.on.doc") }
        .buttonStyle(.borderless).help("Copy")
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Settings").font(.subheadline).bold()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Context")
                    Picker("", selection: $server.settings.context) {
                        ForEach(contexts, id: \.self) { Text($0 == 838848 ? "819K (max)" : "\($0 / 1024)K").tag($0) }
                    }.labelsHidden()
                }
                if server.settings.context > server.contextCap {
                    GridRow {
                        Text("")
                        Text("Active model supports max \(server.contextCap / 1024)K – loads with that.")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                GridRow {
                    Text("Max. reply tokens")
                    Picker("", selection: $server.settings.maxTokens) {
                        ForEach([4096, 8192, 16384, 32768, 65536], id: \.self) { Text("\($0)").tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Concurrent requests")
                    Picker("", selection: $server.settings.concurrency) {
                        ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Prompt cache")
                    Picker("", selection: $server.settings.prefixCache) {
                        ForEach([0, 2, 4, 8, 16], id: \.self) { Text($0 == 0 ? "off" : "\($0)").tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("DFlash drafts")
                    Picker("", selection: $server.settings.draft) {
                        ForEach([3, 5, 7], id: \.self) { Text("\($0)").tag($0) }
                    }.labelsHidden()
                }
            }
            Toggle("DFlash-2 (faster)", isOn: $server.settings.dflash)
            Toggle("4-bit KV cache (less RAM)", isOn: $server.settings.kv4bit)
            HStack {
                Spacer()
                Button(server.state == .running ? "Apply & restart" : "Apply") { server.apply() }
                    .disabled(!server.dirty)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Show log") { NSWorkspace.shared.open(Paths.log) }.buttonStyle(.link)
                Text("·").foregroundStyle(.secondary)
                Button("glimmer.toml") { NSWorkspace.shared.open(Paths.config) }.buttonStyle(.link)
                Spacer()
                Toggle("Open at login", isOn: Binding(get: { server.loginItem }, set: { server.toggleLogin($0) }))
                    .toggleStyle(.checkbox)
            }.font(.callout)
            Button("Quit Glimmer Launcher (unloads model)") { NSApp.terminate(nil) }
        }
    }

    private var isFailed: Bool { if case .failed = server.state { return true }; return false }

    private var statusText: String {
        switch server.state {
        case .off: return "off"
        case .loading: return "loading …"
        case .running: return "running"
        case .stopping: return "unloading …"
        case .failed: return "error"
        }
    }

    private var statusColor: Color {
        switch server.state {
        case .running: return .green
        case .loading, .stopping: return .orange
        case .failed: return .red
        case .off: return .gray
        }
    }
}

// MARK: - App (regular window + Dock icon; ⌘Q quits and unloads)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let server = Server()
    var window: NSWindow!

    func applicationDidFinishLaunching(_ note: Notification) {
        let host = NSHostingController(rootView: ContentView(server: server))
        window = NSWindow(contentViewController: host)
        window.title = "Glimmer Launcher"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("GlimmerMain")
        if !window.setFrameUsingName("GlimmerMain") { window.center() }
        buildMenu()
        show()
        // Auto-load on launch: open -a "Glimmer Launcher" --args --load
        if CommandLine.arguments.contains("--load") { server.start() }
    }

    // Double-click in Applications / Dock click while the app runs
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show(); return false
    }

    // Closing the window does not quit – the model keeps running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        server.stopBlocking()
        return .terminateNow
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Do not pre-focus a text field – stray keystrokes would land in the base URL.
        DispatchQueue.main.async { self.window.makeFirstResponder(nil) }
        server.setVisible(true)
    }

    func windowWillClose(_ notification: Notification) { server.setVisible(false) }
    func windowDidMiniaturize(_ notification: Notification) { server.setVisible(false) }
    func windowDidDeminiaturize(_ notification: Notification) { server.setVisible(true) }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Show Window", action: #selector(showFromMenu), keyEquivalent: "0").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Glimmer Launcher (unloads model)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func showFromMenu() { show() }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
