import SwiftUI
import AppKit
import Darwin

// MARK: - Models

struct GGUFModel: Identifiable, Hashable {
    let id: String // full path
    let name: String
    let alias: String
    let folder: String
    let sizeBytes: Int64

    var sizeFormatted: String {
        let gb = Double(sizeBytes) / 1_000_000_000.0
        return String(format: "%.2f GB", gb)
    }
}

enum ServerState: Equatable {
    case stopped
    case loading
    case running
    case error(String)

    var label: String {
        switch self {
        case .stopped: return "已停止"
        case .loading: return "載入中..."
        case .running: return "運行中"
        case .error(let msg): return "錯誤: \(msg)"
        }
    }

    var color: Color {
        switch self {
        case .stopped: return .secondary
        case .loading: return .orange
        case .running: return .green
        case .error: return .red
        }
    }
}

struct MemoryStats {
    var totalGB: Double = 24.0
    var usedGB: Double = 0.0
    var freeGB: Double = 0.0
    var usedRatio: Double = 0.0
}

struct OllamaModelInfo: Identifiable {
    let id: String
    let name: String
    let size: String
    let isLoaded: Bool
}

// MARK: - Manager

@MainActor
final class LocalModelController: ObservableObject {
    @Published var ggufModels: [GGUFModel] = []
    @Published var selectedModelPath: String = ""
    @Published var serverState: ServerState = .stopped
    @Published var activeModelAlias: String = ""
    @Published var serverPID: Int32? = nil
    @Published var serverRSSMB: Double = 0

    // Configurable llama-server options
    @Published var reasoningEffort: String = "low"
    @Published var contextSize: Int = 65536
    @Published var port: Int = 8088

    // System & integrations
    @Published var memory = MemoryStats()
    @Published var hermesDefaultModel: String = "—"
    @Published var hermesDefaultProvider: String = "—"
    @Published var ollamaRunning: Bool = false
    @Published var ollamaModels: [OllamaModelInfo] = []
    @Published var logTail: String = ""
    @Published var statusBanner: String? = nil

    private var serverProcess: Process?
    private var pollTimer: Timer?
    private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path

    var logFilePath: String { "\(homeDir)/models/inkling-2-mini/llama-server.log" }
    var llamaBinPath: String {
        let custom = "\(homeDir)/models/llama-inkling/llama-server"
        if FileManager.default.isExecutableFile(atPath: custom) { return custom }
        return "/opt/homebrew/bin/llama-server"
    }

    init() {
        refreshAll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollLiveStatus()
            }
        }
    }

    func refreshAll() {
        scanGGUFModels()
        readHermesConfig()
        pollLiveStatus()
    }

    func pollLiveStatus() {
        updateMemoryStats()
        checkLlamaServerHealth()
        checkOllamaStatus()
        readLogTail()
    }

    // MARK: - Scan GGUF models

    func scanGGUFModels() {
        let modelsRoot = "\(homeDir)/models"
        var found: [GGUFModel] = []
        let fm = FileManager.default

        if let enumerator = fm.enumerator(atPath: modelsRoot) {
            while let rel = enumerator.nextObject() as? String {
                guard rel.lowercased().hasSuffix(".gguf") else { continue }
                let fileName = (rel as NSString).lastPathComponent
                let lower = fileName.lowercased()
                // Skip helper files (drafters / vision projectors)
                if lower.hasPrefix("dspark-") || lower.hasPrefix("mmproj-") || lower.contains("imatrix") {
                    continue
                }
                let fullPath = "\(modelsRoot)/\(rel)"
                let attrs = try? fm.attributesOfItem(atPath: fullPath)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let folder = ((rel as NSString).deletingLastPathComponent)
                let alias = folder.isEmpty
                    ? (fileName as NSString).deletingPathExtension.lowercased()
                    : folder.lowercased()
                found.append(GGUFModel(
                    id: fullPath,
                    name: fileName,
                    alias: alias,
                    folder: folder.isEmpty ? "models" : folder,
                    sizeBytes: size
                ))
            }
        }

        found.sort { $0.sizeBytes > $1.sizeBytes }
        self.ggufModels = found
        if selectedModelPath.isEmpty || !found.contains(where: { $0.id == selectedModelPath }) {
            selectedModelPath = found.first?.id ?? ""
        }
    }

    var selectedModel: GGUFModel? {
        ggufModels.first(where: { $0.id == selectedModelPath })
    }

    // MARK: - Start / Stop llama-server

    func startModel(_ model: GGUFModel) {
        guard serverState == .stopped || {
            if case .error = serverState { return true }
            return false
        }() else { return }

        guard FileManager.default.isExecutableFile(atPath: llamaBinPath) else {
            serverState = .error("搵唔到 llama-server")
            return
        }

        // Make sure no stale server is occupying the port
        stopLlamaProcessesOnly()

        serverState = .loading
        activeModelAlias = model.alias
        statusBanner = "正在載入 \(model.alias)（\(reasoningEffort) 思考 / \(contextSize/1024)K ctx）..."

        let logDir = (logFilePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logFilePath, contents: nil)
        let logHandle = FileHandle(forWritingAtPath: logFilePath)
        logHandle?.truncateFile(atOffset: 0)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: llamaBinPath)
        proc.arguments = [
            "--model", model.id,
            "--alias", model.alias,
            "--host", "127.0.0.1",
            "--port", "\(port)",
            "-ngl", "99",
            "-fa", "on",
            "-ctk", "q8_0",
            "-ctv", "q8_0",
            "-c", "\(contextSize)",
            "-b", "512",
            "-ub", "256",
            "-np", "1",
            "--cache-ram", "2048",
            "--jinja",
            "--reasoning-effort", reasoningEffort,
            "--no-reasoning-preserve",
            "--temp", "1.0",
            "--top-p", "1.0",
            "--top-k", "0",
            "--min-p", "0.0"
        ]
        if let lh = logHandle {
            proc.standardOutput = lh
            proc.standardError = lh
        }

        proc.terminationHandler = { [weak self] p in
            Task { @MainActor in
                guard let self else { return }
                if self.serverProcess?.processIdentifier == p.processIdentifier {
                    self.serverProcess = nil
                    self.serverPID = nil
                    if self.serverState != .stopped {
                        if p.terminationStatus == 0 || p.terminationReason == .uncaughtSignal {
                            self.serverState = .stopped
                        } else {
                            self.serverState = .error("退出碼 \(p.terminationStatus)")
                        }
                    }
                }
            }
        }

        do {
            try proc.run()
            self.serverProcess = proc
            self.serverPID = proc.processIdentifier
        } catch {
            self.serverState = .error(error.localizedDescription)
        }
    }

    func stopModel() {
        statusBanner = "正在停止本地模型並釋放 RAM..."
        stopLlamaProcessesOnly()
        serverState = .stopped
        activeModelAlias = ""
        serverPID = nil
        serverRSSMB = 0
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            updateMemoryStats()
            statusBanner = "已停止本地模型，記憶體已釋放"
        }
    }

    private func stopLlamaProcessesOnly() {
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
        serverProcess = nil
        _ = runShell("/bin/launchctl bootout gui/$(id -u)/ai.local.inkling2-llama 2>/dev/null || true")
        _ = runShell("/usr/bin/pkill -f 'llama-inkling/llama-server' 2>/dev/null || true")
        _ = runShell("/usr/bin/pkill -f 'llama-server.*--port \(port)' 2>/dev/null || true")
    }

    func stopAllModels() {
        stopLlamaProcessesOnly()
        serverState = .stopped
        activeModelAlias = ""
        serverPID = nil
        serverRSSMB = 0

        // Unload any loaded Ollama models too
        for m in ollamaModels where m.isLoaded {
            _ = runShell("/usr/local/bin/ollama stop '\(m.name)' 2>/dev/null || true")
        }
        statusBanner = "已停止所有運行中嘅本地模型"
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            pollLiveStatus()
        }
    }

    // MARK: - Health check

    private func checkLlamaServerHealth() {
        let portNow = self.port
        Task.detached { [weak self] in
            // Check PID via pgrep
            let pidStr = Self.runShellSync("/usr/bin/pgrep -f 'llama-server.*--port \(portNow)' | head -n 1")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let pid = Int32(pidStr)
            var rssMB: Double = 0
            if let p = pid {
                let rssStr = Self.runShellSync("/bin/ps -o rss= -p \(p)").trimmingCharacters(in: .whitespacesAndNewlines)
                if let kb = Double(rssStr) { rssMB = kb / 1024.0 }
            }

            // Check /health HTTP
            var httpStatus: Int = 0
            var healthBody = ""
            if let url = URL(string: "http://127.0.0.1:\(portNow)/health") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 1.2
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse {
                    httpStatus = http.statusCode
                    healthBody = String(data: data, encoding: .utf8) ?? ""
                }
            }

            var modelId = ""
            if httpStatus == 200, let url = URL(string: "http://127.0.0.1:\(portNow)/v1/models") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 1.2
                if let (data, _) = try? await URLSession.shared.data(for: req),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = obj["data"] as? [[String: Any]],
                   let first = arr.first?["id"] as? String {
                    modelId = first
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.serverPID = pid
                self.serverRSSMB = rssMB
                if httpStatus == 200 && healthBody.contains("ok") {
                    self.serverState = .running
                    if !modelId.isEmpty { self.activeModelAlias = modelId }
                    if self.statusBanner?.contains("正在載入") == true {
                        self.statusBanner = "已就緒：\(self.activeModelAlias) 運行喺 127.0.0.1:\(portNow)"
                    }
                } else if httpStatus == 503 || pid != nil {
                    self.serverState = .loading
                } else {
                    if case .error = self.serverState {
                        // keep error until user dismisses or starts
                    } else {
                        self.serverState = .stopped
                    }
                }
            }
        }
    }

    // MARK: - Memory Stats

    private func updateMemoryStats() {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let hostPort = mach_host_self()
        let result = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let pageSize = Double(vm_kernel_page_size)
        let active = Double(vmStats.active_count) * pageSize
        let wired = Double(vmStats.wire_count) * pageSize
        let compressed = Double(vmStats.compressor_page_count) * pageSize
        let usedBytes = active + wired + compressed
        let freeBytes = max(0, totalBytes - usedBytes)

        let gbDiv = 1024.0 * 1024.0 * 1024.0
        memory = MemoryStats(
            totalGB: totalBytes / gbDiv,
            usedGB: usedBytes / gbDiv,
            freeGB: freeBytes / gbDiv,
            usedRatio: min(1.0, usedBytes / totalBytes)
        )
    }

    // MARK: - Ollama

    private func checkOllamaStatus() {
        Task.detached { [weak self] in
            var running = false
            if let url = URL(string: "http://127.0.0.1:11434/api/tags") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 1.0
                if let (_, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    running = true
                }
            }

            var models: [OllamaModelInfo] = []
            if running {
                let psOut = Self.runShellSync("/usr/local/bin/ollama ps 2>/dev/null")
                let loadedNames = Set(psOut.split(separator: "\n").dropFirst().compactMap {
                    $0.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
                })
                let listOut = Self.runShellSync("/usr/local/bin/ollama list 2>/dev/null")
                for line in listOut.split(separator: "\n").dropFirst() {
                    let parts = line.split(whereSeparator: { $0.isWhitespace })
                    if parts.count >= 4 {
                        let name = String(parts[0])
                        let size = "\(parts[2]) \(parts[3])"
                        models.append(OllamaModelInfo(
                            id: name,
                            name: name,
                            size: size,
                            isLoaded: loadedNames.contains(name)
                        ))
                    }
                }
            }

            await MainActor.run { [weak self] in
                self?.ollamaRunning = running
                self?.ollamaModels = models
            }
        }
    }

    func toggleOllama() {
        if ollamaRunning {
            _ = runShell("/usr/bin/osascript -e 'quit app \"Ollama\"' 2>/dev/null || true")
            _ = runShell("/usr/bin/pkill -x ollama 2>/dev/null || true")
            statusBanner = "已停止 Ollama"
        } else {
            _ = runShell("/usr/bin/open -a Ollama 2>/dev/null || /usr/local/bin/ollama serve >/dev/null 2>&1 &")
            statusBanner = "正在啟動 Ollama..."
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            checkOllamaStatus()
        }
    }

    func unloadOllamaModel(_ name: String) {
        _ = runShell("/usr/local/bin/ollama stop '\(name)' 2>/dev/null || true")
        statusBanner = "已卸載 Ollama 模型 \(name)"
        checkOllamaStatus()
    }

    // MARK: - Hermes Integration

    func readHermesConfig() {
        let cfgPath = "\(homeDir)/.hermes/config.yaml"
        guard let content = try? String(contentsOfFile: cfgPath, encoding: .utf8) else { return }
        var inModelBlock = false
        var defModel = "—"
        var defProv = "—"
        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(line)
            if s.hasPrefix("model:") { inModelBlock = true; continue }
            if inModelBlock {
                if !s.hasPrefix(" ") && !s.isEmpty { break }
                let trimmed = s.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("default:") {
                    defModel = trimmed.replacingOccurrences(of: "default:", with: "").trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("provider:") {
                    defProv = trimmed.replacingOccurrences(of: "provider:", with: "").trimmingCharacters(in: .whitespaces)
                }
            }
        }
        hermesDefaultModel = defModel
        hermesDefaultProvider = defProv
    }

    func setHermesDefaultToSelected() {
        guard let model = selectedModel else { return }
        let script = """
        import pathlib, re
        p = pathlib.Path.home() / ".hermes" / "config.yaml"
        txt = p.read_text(encoding="utf-8")
        new_block = '''model:
          default: \(model.alias)
          provider: custom:llama-local
          base_url: http://127.0.0.1:\(port)/v1
          context_length: \(max(contextSize, 65536))'''
        txt2 = re.sub(r'^model:\\n(?:  .*\\n)+', new_block + '\\n', txt, count=1, flags=re.M)
        p.write_text(txt2, encoding="utf-8")
        """
        _ = runShell("/usr/bin/python3 -c \(shellEscape(script))")
        readHermesConfig()
        statusBanner = "已將 Hermes 預設模型設為 \(model.alias)"
    }

    func openHermesCLILite() {
        let cmd = "hermes chat -t terminal,file"
        let appleScript = """
        tell application "Terminal"
            activate
            do script "\(cmd)"
        end tell
        """
        _ = runShell("/usr/bin/osascript -e \(shellEscape(appleScript))")
    }

    func openHermesDesktop() {
        let desktopApp = "\(homeDir)/.hermes/hermes-agent/apps/desktop/release/mac-arm64/Hermes.app"
        if FileManager.default.fileExists(atPath: desktopApp) {
            _ = runShell("/usr/bin/open \(shellEscape(desktopApp))")
        } else {
            _ = runShell("/usr/bin/open -a Hermes 2>/dev/null || true")
        }
    }

    // MARK: - Logs & Shell

    func readLogTail() {
        guard let content = try? String(contentsOfFile: logFilePath, encoding: .utf8) else {
            logTail = "(尚無日誌)"
            return
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        logTail = lines.suffix(60).joined(separator: "\n")
    }

    func clearLog() {
        try? "".write(toFile: logFilePath, atomically: true, encoding: .utf8)
        logTail = ""
    }

    @discardableResult
    private func runShell(_ cmd: String) -> String {
        Self.runShellSync(cmd)
    }

    nonisolated private static func runShellSync(_ cmd: String) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", cmd]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private func shellEscape(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Views

struct ContentView: View {
    @ObservedObject var ctrl: LocalModelController
    @State private var showLogs = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(spacing: 14) {
                    if let banner = ctrl.statusBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.blue)
                            Text(banner)
                                .font(.caption)
                                .lineLimit(2)
                            Spacer()
                            Button { ctrl.statusBanner = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }

                    ggufSection
                    hermesSection
                    ollamaSection
                    logsSection
                }
                .padding(16)
            }
        }
        .frame(minWidth: 600, minHeight: 540)
    }

    private var headerBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                    Text("本地模型控制台")
                        .font(.headline)
                }
                HStack(spacing: 10) {
                    Text(String(format: "記憶體: %.1f / %.0f GB (剩餘 %.1f GB)", ctrl.memory.usedGB, ctrl.memory.totalGB, ctrl.memory.freeGB))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: ctrl.memory.usedRatio)
                        .frame(width: 90)
                        .tint(ctrl.memory.usedRatio > 0.85 ? .red : (ctrl.memory.usedRatio > 0.70 ? .orange : .green))
                }
            }

            Spacer()

            Button {
                ctrl.refreshAll()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("重新掃描模型與狀態")

            Button(role: .destructive) {
                ctrl.stopAllModels()
            } label: {
                Label("全部停止 (釋放 RAM)", systemImage: "stop.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private var ggufSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("本地 GGUF 模型（llama-server）", systemImage: "internaldrive.fill")
                        .font(.subheadline.bold())
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(ctrl.serverState.color)
                            .frame(width: 8, height: 8)
                        Text(ctrl.serverState.label)
                            .font(.caption.bold())
                            .foregroundStyle(ctrl.serverState.color)
                        if ctrl.serverState == .running, let pid = ctrl.serverPID {
                            Text(String(format: "· PID %d", pid))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if ctrl.ggufModels.isEmpty {
                    Text("喺 ~/models 搵唔到任何 .gguf 檔案")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(ctrl.ggufModels) { model in
                        let isThisActive = (ctrl.serverState == .running || ctrl.serverState == .loading) && ctrl.activeModelAlias == model.alias
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(model.alias)
                                        .font(.system(.body, design: .rounded).bold())
                                    Text(model.sizeFormatted)
                                        .font(.caption)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                                Text(model.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            if isThisActive {
                                Button(role: .destructive) {
                                    ctrl.stopModel()
                                } label: {
                                    Label(ctrl.serverState == .loading ? "取消載入" : "停止模型", systemImage: "stop.fill")
                                        .frame(minWidth: 88)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                            } else {
                                Button {
                                    ctrl.selectedModelPath = model.id
                                    ctrl.startModel(model)
                                } label: {
                                    Label("啟動模型", systemImage: "play.fill")
                                        .frame(minWidth: 88)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                                .disabled(ctrl.serverState == .loading || ctrl.serverState == .running)
                            }
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    }
                }

                Divider()

                // Settings row
                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Text("思考強度:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $ctrl.reasoningEffort) {
                            Text("Low（涼爽快）").tag("low")
                            Text("Medium").tag("medium")
                            Text("High").tag("high")
                            Text("None").tag("none")
                        }
                        .labelsHidden()
                        .frame(width: 130)
                        .disabled(ctrl.serverState != .stopped)
                    }

                    HStack(spacing: 6) {
                        Text("Context:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $ctrl.contextSize) {
                            Text("64K（Hermes）").tag(65536)
                            Text("48K").tag(49152)
                            Text("32K").tag(32768)
                        }
                        .labelsHidden()
                        .frame(width: 120)
                        .disabled(ctrl.serverState != .stopped)
                    }

                    Spacer()

                    Button {
                        let urlStr = "http://127.0.0.1:\(String(ctrl.port))/v1"
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(urlStr, forType: .string)
                        ctrl.statusBanner = "已複製 API 網址：\(urlStr)"
                    } label: {
                        Label("127.0.0.1:\(String(ctrl.port))", systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(6)
        }
    }

    private var hermesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Hermes 快捷連動（離線可用）", systemImage: "bolt.shield.fill")
                        .font(.subheadline.bold())
                    Spacer()
                    Text("目前預設：\(ctrl.hermesDefaultModel) (\(ctrl.hermesDefaultProvider))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button {
                        ctrl.openHermesDesktop()
                    } label: {
                        Label("打開 Hermes Desktop", systemImage: "macwindow")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        ctrl.openHermesCLILite()
                    } label: {
                        Label("開 Hermes CLI（涼爽精簡版）", systemImage: "terminal.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .help("只載入 terminal + file 工具，首句由 20K 減到 ~5K，大幅降溫提速")

                    Spacer()

                    Button {
                        ctrl.setHermesDefaultToSelected()
                    } label: {
                        Text("設為預設")
                    }
                    .buttonStyle(.bordered)
                    .disabled(ctrl.selectedModel == nil)
                }
            }
            .padding(6)
        }
    }

    private var ollamaSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Ollama 服務", systemImage: "shippingbox.fill")
                        .font(.subheadline.bold())
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(ctrl.ollamaRunning ? .green : .secondary)
                            .frame(width: 8, height: 8)
                        Text(ctrl.ollamaRunning ? "運行中" : "已停止")
                            .font(.caption.bold())
                            .foregroundStyle(ctrl.ollamaRunning ? .green : .secondary)
                    }
                    Button(ctrl.ollamaRunning ? "停止 Ollama" : "啟動 Ollama") {
                        ctrl.toggleOllama()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if ctrl.ollamaRunning {
                    if ctrl.ollamaModels.isEmpty {
                        Text("目前 Ollama 未安裝模型")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(ctrl.ollamaModels) { m in
                            HStack {
                                Text(m.name)
                                    .font(.caption.bold())
                                Text(m.size)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if m.isLoaded {
                                    Text("載入中")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                    Button("卸載") {
                                        ctrl.unloadOllamaModel(m.name)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private var logsSection: some View {
        DisclosureGroup(isExpanded: $showLogs) {
            VStack(alignment: .trailing, spacing: 6) {
                ScrollView {
                    Text(ctrl.logTail.isEmpty ? "(無日誌)" : ctrl.logTail)
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(height: 150)
                .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.green.opacity(0.9))

                HStack {
                    Button("刷新日誌") { ctrl.readLogTail() }
                        .controlSize(.small)
                    Button("清空") { ctrl.clearLog() }
                        .controlSize(.small)
                }
            }
            .padding(.top, 6)
        } label: {
            Label("即時伺服器日誌（llama-server.log）", systemImage: "doc.text.magnifyingglass")
                .font(.caption.bold())
        }
        .padding(10)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - App Entry

@main
struct LocalModelManagerApp: App {
    @StateObject private var ctrl = LocalModelController()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("本地模型控制台", id: "main") {
            ContentView(ctrl: ctrl)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 660, height: 600)

        MenuBarExtra {
            Text(ctrl.serverState == .running
                 ? "🟢 運行中：\(ctrl.activeModelAlias)"
                 : (ctrl.serverState == .loading ? "🟠 載入中..." : "⚪ 本地模型已停止"))
            Text(String(format: "RAM 剩餘：%.1f / %.0f GB", ctrl.memory.freeGB, ctrl.memory.totalGB))
            Divider()
            if ctrl.serverState == .running || ctrl.serverState == .loading {
                Button("停止本地模型（釋放 RAM）") {
                    ctrl.stopModel()
                }
            } else if let first = ctrl.selectedModel ?? ctrl.ggufModels.first {
                Button("啟動 \(first.alias)") {
                    ctrl.startModel(first)
                }
            }
            Button("開 Hermes CLI（涼爽精簡版）") {
                ctrl.openHermesCLILite()
            }
            Divider()
            Button("打開主視窗") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
            Button("退出控制台") {
                NSApp.terminate(nil)
            }
        } label: {
            Image(systemName: ctrl.serverState == .running ? "cpu.fill" : "cpu")
        }
    }
}
