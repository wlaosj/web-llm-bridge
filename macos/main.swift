import AppKit
import SwiftUI
import Foundation

// MARK: - Single Instance Lock

final class InstanceLock {
    private var fd: Int32 = -1

    func acquire() -> Bool {
        let cacheDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let lockPath = cacheDir.appendingPathComponent("WebLLMBridge.lock").path
        fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        if fd < 0 { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            fd = -1
            return false
        }
        return true
    }

    func release() {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }
}

// MARK: - Health Model

struct GeminiUsage: Decodable {
    let plan: String?
    let used_pct: Int?
    let remaining_pct: Int?
    let reset_ts: Double?
    let weekly_used_pct: Int?
    let weekly_remaining_pct: Int?
    let weekly_reset_ts: Double?
    let updated_at: Double?

    private static func formatTimestamp(_ ts: Double?) -> String {
        guard let ts = ts, ts > 0 else { return "--:--" }
        let date = Date(timeIntervalSince1970: ts)
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            fmt.dateFormat = "HH:mm"
        } else {
            fmt.dateFormat = "M月d日 HH:mm"
        }
        return fmt.string(from: date)
    }

    var formattedResetTime: String { Self.formatTimestamp(reset_ts) }
    var formattedWeeklyResetTime: String { Self.formatTimestamp(weekly_reset_ts) }
}

struct BridgeHealth: Decodable {
    let status: String
    let port: Int
    let extension_connected: Bool
    let extension_info: ExtInfo?
    let total_requests: Int
    let usage: GeminiUsage?

    struct ExtInfo: Decodable {
        let version: String?
        let gemini_tabs: Int?
    }
}

enum BridgePhase {
    case stopped
    case waitingExtension
    case connected

    var title: String {
        switch self {
        case .stopped: return "已停止"
        case .waitingExtension: return "等待插件"
        case .connected: return "已连接"
        }
    }

    var dotColor: Color {
        switch self {
        case .stopped: return Color(red: 0.55, green: 0.58, blue: 0.62)
        case .waitingExtension: return Color(red: 0.85, green: 0.53, blue: 0.05)
        case .connected: return Color(red: 0.10, green: 0.50, blue: 0.22)
        }
    }

    var badgeBg: Color {
        switch self {
        case .stopped: return Color(red: 0.93, green: 0.94, blue: 0.96)
        case .waitingExtension: return Color(red: 1.00, green: 0.96, blue: 0.88)
        case .connected: return Color(red: 0.90, green: 0.97, blue: 0.92)
        }
    }
}

// MARK: - Bridge Controller

@MainActor
final class BridgeController: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var extensionConnected: Bool = false
    @Published var geminiTabs: Int = 0
    @Published var totalRequests: Int = 0
    @Published var usage: GeminiUsage? = nil
    @Published var isRefreshingUsage: Bool = false
    @Published var lastError: String? = nil
    @Published var launchAtLogin: Bool = false
    @Published var copiedToast: Bool = false

    let port: Int = 8799
    var apiBaseURL: String { "http://127.0.0.1:\(port)/v1" }

    var phase: BridgePhase {
        if !isRunning { return .stopped }
        return extensionConnected ? .connected : .waitingExtension
    }

    var onPhaseChanged: ((BridgePhase) -> Void)?

    private var serverProcess: Process?
    private var pollTimer: Timer?
    private var logHandle: FileHandle?

    let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/WebLLMBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("server.log")
    }()

    let launchAgentURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.github.wlaosj.webllmbridge.plist")
    }()

    init() {
        launchAtLogin = FileManager.default.fileExists(atPath: launchAgentURL.path)
        startPolling()
        startServerIfNeeded()
    }

    private func resolvePythonPath() -> String {
        let envPython = ProcessInfo.processInfo.environment["WEB_LLM_BRIDGE_PYTHON"]
        let cwd = FileManager.default.currentDirectoryPath
        let candidates = [
            envPython,
            cwd + "/.venv/bin/python",
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".web_llm_bridge/.venv/bin/python").path,
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ].compactMap { $0 }
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return "/usr/bin/python3"
    }

    private func resolveServerScriptPath() -> String {
        if let envServer = ProcessInfo.processInfo.environment["WEB_LLM_BRIDGE_SERVER"],
           FileManager.default.fileExists(atPath: envServer) {
            return envServer
        }
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("server.py"),
           FileManager.default.fileExists(atPath: resURL.path) {
            return resURL.path
        }
        return FileManager.default.currentDirectoryPath + "/server.py"
    }

    func resolveExtensionDir() -> URL {
        if let envExt = ProcessInfo.processInfo.environment["WEB_LLM_BRIDGE_EXTENSION"] {
            let envURL = URL(fileURLWithPath: envExt)
            if FileManager.default.fileExists(atPath: envURL.path) {
                return envURL
            }
        }
        if let resExt = Bundle.main.resourceURL?.appendingPathComponent("extension"),
           FileManager.default.fileExists(atPath: resExt.path) {
            return resExt
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/extension")
    }

    func startServerIfNeeded() {
        Task {
            if await probeHealthOnce() {
                return
            }
            launchChildServer()
        }
    }

    func launchChildServer() {
        stopChildServer()
        lastError = nil

        let pythonPath = resolvePythonPath()
        let scriptPath = resolveServerScriptPath()

        guard FileManager.default.fileExists(atPath: scriptPath) else {
            lastError = "未找到 server.py"
            return
        }

        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            let stamp = ISO8601DateFormatter().string(from: Date())
            if let banner = "\n--- [WebLLMBridge App] Starting server at \(stamp) ---\n".data(using: .utf8) {
                handle.write(banner)
            }
            self.logHandle = handle
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-u", scriptPath]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env
        if let h = logHandle {
            proc.standardOutput = h
            proc.standardError = h
        }
        proc.terminationHandler = { [weak self] p in
            Task { @MainActor in
                guard let self = self else { return }
                if self.serverProcess === p {
                    self.serverProcess = nil
                }
                _ = await self.probeHealthOnce()
            }
        }

        do {
            try proc.run()
            self.serverProcess = proc
            Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                _ = await self.probeHealthOnce()
            }
        } catch {
            lastError = "启动失败: \(error.localizedDescription)"
        }
    }

    func stopChildServer() {
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.2)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        serverProcess = nil
        try? logHandle?.close()
        logHandle = nil
    }

    func stopServerAndExternal() {
        stopChildServer()
        // 如端口 8799 由外部旧进程占用，也一并清理
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/bin/zsh")
        killer.arguments = ["-c", "lsof -tiTCP:\(port) -sTCP:LISTEN | xargs -r kill -TERM 2>/dev/null || true"]
        try? killer.run()
        killer.waitUntilExit()

        isRunning = false
        extensionConnected = false
        geminiTabs = 0
        onPhaseChanged?(phase)
    }

    func restartServer() {
        stopServerAndExternal()
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            launchChildServer()
        }
    }

    func copyApiURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(apiBaseURL, forType: .string)
        copiedToast = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedToast = false
        }
    }

    func openExtensionFolder() {
        NSWorkspace.shared.open(resolveExtensionDir())
    }

    func openLogFile() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        NSWorkspace.shared.open(logURL)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let dir = launchAgentURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if enabled {
            let appExecPath = Bundle.main.executablePath
                ?? "/Applications/Web LLM Bridge.app/Contents/MacOS/WebLLMBridge"
            let plist: [String: Any] = [
                "Label": "io.github.wlaosj.webllmbridge",
                "ProgramArguments": [appExecPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "StandardOutPath": logURL.path,
                "StandardErrorPath": logURL.path
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: launchAgentURL, options: .atomic)
                launchAtLogin = true
            }
        } else {
            try? FileManager.default.removeItem(at: launchAgentURL)
            launchAtLogin = false
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                _ = await self?.probeHealthOnce()
            }
        }
    }

    @discardableResult
    func probeHealthOnce() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.2
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                updateOffline()
                return false
            }
            let decoded = try JSONDecoder().decode(BridgeHealth.self, from: data)
            isRunning = true
            extensionConnected = decoded.extension_connected
            geminiTabs = decoded.extension_info?.gemini_tabs ?? 0
            totalRequests = decoded.total_requests
            if let u = decoded.usage, u.used_pct != nil {
                usage = u
            }
            lastError = nil
            onPhaseChanged?(phase)
            return true
        } catch {
            updateOffline()
            return false
        }
    }

    func refreshUsageNow() {
        guard isRunning && extensionConnected && !isRefreshingUsage else { return }
        isRefreshingUsage = true
        Task {
            defer { isRefreshingUsage = false }
            guard let url = URL(string: "http://127.0.0.1:\(port)/usage") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12.0
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let decoded = try? JSONDecoder().decode(GeminiUsage.self, from: data),
               decoded.used_pct != nil {
                self.usage = decoded
            }
        }
    }

    private func updateOffline() {
        let prevPhase = phase
        isRunning = false
        extensionConnected = false
        geminiTabs = 0
        if prevPhase != phase {
            onPhaseChanged?(phase)
        }
    }
}

// MARK: - Quota Row Component

struct QuotaBarRow: View {
    let title: String
    let usedPct: Int
    let resetTime: String
    let textSecondary: Color

    var body: some View {
        let clamped = min(100, max(0, usedPct))
        let ratio = Double(clamped) / 100.0
        let barColor: Color = clamped >= 85
            ? Color(red: 0.82, green: 0.18, blue: 0.18)
            : (clamped >= 60 ? Color(red: 0.85, green: 0.53, blue: 0.05) : Color(red: 0.12, green: 0.14, blue: 0.16))

        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundColor(textSecondary)
                Spacer()
                Text("已使用 \(clamped)%")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(barColor)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(red: 0.92, green: 0.94, blue: 0.96))
                        .frame(height: 5)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(clamped > 0 ? 5 : 0, geo.size.width * ratio), height: 5)
                }
            }
            .frame(height: 5)

            HStack {
                Text("重置时间：\(resetTime)")
                    .font(.system(size: 10.5))
                    .foregroundColor(textSecondary)
                Spacer()
                Text("剩余 \(100 - clamped)%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(red: 0.10, green: 0.50, blue: 0.22))
            }
        }
    }
}

// MARK: - Platinum Light Popover UI

struct PopoverView: View {
    @ObservedObject var controller: BridgeController
    var onQuit: () -> Void

    private let bgCanvas = Color(red: 0.965, green: 0.973, blue: 0.980) // #F6F8FA
    private let cardBorder = Color(red: 0.886, green: 0.910, blue: 0.941) // #E2E8F0
    private let textPrimary = Color(red: 0.122, green: 0.137, blue: 0.157) // #1F2328
    private let textSecondary = Color(red: 0.396, green: 0.427, blue: 0.463) // #656D76
    private let accentBlue = Color(red: 0.035, green: 0.412, blue: 0.855) // #0969DA

    var body: some View {
        VStack(spacing: 9) {
            // Header
            HStack(spacing: 9) {
                if let iconPath = Bundle.main.path(forResource: "StatusIcon", ofType: "png"),
                   let nsImg = NSImage(contentsOfFile: iconPath) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(LinearGradient(
                                colors: [Color(red: 0.10, green: 0.44, blue: 0.92), Color(red: 0.25, green: 0.32, blue: 0.85)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                            .frame(width: 28, height: 28)
                        Image(systemName: "network")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("Web LLM Bridge")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(textPrimary)
                    Text("网页大模型本地 API 中转")
                        .font(.system(size: 10.5))
                        .foregroundColor(textSecondary)
                }

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.phase.dotColor)
                        .frame(width: 6.5, height: 6.5)
                    Text(controller.phase.title)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(controller.phase.dotColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(controller.phase.badgeBg)
                .clipShape(Capsule())
            }

            // Metrics Card
            VStack(spacing: 7) {
                HStack {
                    Label("API 端点", systemImage: "link")
                        .font(.system(size: 11.5))
                        .foregroundColor(textSecondary)
                    Spacer()
                    Text("127.0.0.1:\(String(controller.port))/v1")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundColor(textPrimary)
                    Button(action: { controller.copyApiURL() }) {
                        Image(systemName: controller.copiedToast ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(controller.copiedToast ? Color(red: 0.10, green: 0.50, blue: 0.22) : accentBlue)
                    }
                    .buttonStyle(.plain)
                    .help("复制 API 地址")
                }

                Divider().opacity(0.6)

                HStack {
                    Label("浏览器插件", systemImage: "puzzlepiece.extension")
                        .font(.system(size: 11.5))
                        .foregroundColor(textSecondary)
                    Spacer()
                    Text(controller.extensionConnected ? "已连接" : "未连接")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(controller.extensionConnected ? Color(red: 0.10, green: 0.50, blue: 0.22) : textSecondary)
                }

                HStack {
                    Label("Gemini 会话", systemImage: "globe")
                        .font(.system(size: 11.5))
                        .foregroundColor(textSecondary)
                    Spacer()
                    Text(controller.geminiTabs > 0 ? "在线就绪 (\(controller.geminiTabs))" : "按需后台自动拉起")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(textPrimary)
                }

                HStack {
                    Label("累计中转请求", systemImage: "arrow.left.arrow.right")
                        .font(.system(size: 11.5))
                        .foregroundColor(textSecondary)
                    Spacer()
                    Text("\(controller.totalRequests) 次")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(textPrimary)
                }
            }
            .padding(10)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(cardBorder, lineWidth: 1)
            )

            // Gemini Usage Quota Card
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Label("用量限额", systemImage: "gauge.with.dots.needle.33percent")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(textPrimary)
                    if let plan = controller.usage?.plan, !plan.isEmpty {
                        Text(plan)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundColor(Color(red: 0.28, green: 0.34, blue: 0.42))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color(red: 0.93, green: 0.95, blue: 0.97))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    Spacer()
                    Button(action: { controller.refreshUsageNow() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(controller.isRefreshingUsage ? textSecondary : accentBlue)
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isRefreshingUsage || !controller.extensionConnected)
                    .help("刷新 Gemini 用量额度")
                }

                if let u = controller.usage, let used = u.used_pct {
                    QuotaBarRow(
                        title: "当前用量（5小时窗口）",
                        usedPct: used,
                        resetTime: u.formattedResetTime,
                        textSecondary: textSecondary
                    )

                    if let wkUsed = u.weekly_used_pct {
                        Divider().opacity(0.5).padding(.vertical, 1)
                        QuotaBarRow(
                            title: "每周限额",
                            usedPct: wkUsed,
                            resetTime: u.formattedWeeklyResetTime,
                            textSecondary: textSecondary
                        )
                    }
                } else {
                    HStack {
                        Text(controller.extensionConnected ? "点击右上角刷新获取实时额度" : "等待浏览器插件连接后同步额度")
                            .font(.system(size: 11))
                            .foregroundColor(textSecondary)
                        Spacer()
                    }
                    .padding(.vertical, 1)
                }
            }
            .padding(10)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(cardBorder, lineWidth: 1)
            )

            // Launch at Login Card
            HStack {
                Label("开机自动启动", systemImage: "power")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(textPrimary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(cardBorder, lineWidth: 1)
            )

            if let err = controller.lastError {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Primary Controls
            HStack(spacing: 8) {
                Button(action: {
                    if controller.isRunning {
                        controller.restartServer()
                    } else {
                        controller.launchChildServer()
                    }
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: controller.isRunning ? "arrow.clockwise" : "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(controller.isRunning ? "重启服务" : "启动服务")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6.5)
                    .background(textPrimary)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)

                if controller.isRunning {
                    Button(action: { controller.stopServerAndExternal() }) {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("停止")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .frame(width: 76)
                        .padding(.vertical, 6.5)
                        .background(Color.white)
                        .foregroundColor(textPrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(cardBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Footer Utility Bar
            HStack(spacing: 12) {
                Button(action: { controller.openExtensionFolder() }) {
                    Label("插件目录", systemImage: "folder")
                        .font(.system(size: 11))
                        .foregroundColor(textSecondary)
                }
                .buttonStyle(.plain)

                Button(action: { controller.openLogFile() }) {
                    Label("运行日志", systemImage: "doc.text")
                        .font(.system(size: 11))
                        .foregroundColor(textSecondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: onQuit) {
                    Text("退出")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(red: 0.78, green: 0.18, blue: 0.18))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(width: 312)
        .background(bgCanvas)
        .preferredColorScheme(.light)
    }
}

// MARK: - AppDelegate & StatusBar

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let instanceLock = InstanceLock()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: BridgeController!
    private var eventMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !instanceLock.acquire() {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        controller = BridgeController()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(phase: controller.phase)

        if let btn = statusItem.button {
            btn.action = #selector(togglePopover(_:))
            btn.target = self
        }

        controller.onPhaseChanged = { [weak self] phase in
            self?.updateStatusIcon(phase: phase)
        }

        let contentView = PopoverView(controller: controller) { [weak self] in
            self?.quitApp()
        }
        let hosting = NSHostingController(rootView: contentView)
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = [.preferredContentSize]
        }
        popover = NSPopover()
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = hosting.view.fittingSize
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stopChildServer()
        instanceLock.release()
    }

    private func updateStatusIcon(phase: BridgePhase) {
        guard let btn = statusItem.button else { return }
        let image = renderStatusIcon(phase: phase)
        btn.image = image
        btn.toolTip = "Web LLM Bridge · \(phase.title)"
    }

    private func renderStatusIcon(phase: BridgePhase) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            if let iconPath = Bundle.main.path(forResource: "StatusIcon", ofType: "png"),
               let brandImg = NSImage(contentsOfFile: iconPath) {
                // AppIcon_1024 内部留白约 10%，适度放大到 20x20 让微缩图标在菜单栏更饱满清晰
                let drawRect = NSRect(x: -1, y: -1, width: 20, height: 20)
                brandImg.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
                if let base = NSImage(systemSymbolName: "network", accessibilityDescription: "Web LLM Bridge")?
                    .withSymbolConfiguration(symbolConfig) {
                    let isDarkMenu = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    let tint: NSColor = isDarkMenu ? .white : .black
                    let tinted = base.copy() as! NSImage
                    tinted.lockFocus()
                    tint.set()
                    NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                    tinted.unlockFocus()
                    let drawRect = NSRect(
                        x: 1,
                        y: (rect.height - tinted.size.height) / 2,
                        width: tinted.size.width,
                        height: tinted.size.height
                    )
                    tinted.draw(in: drawRect)
                }
            }

            // Status dot at bottom-right with crisp halo border
            let dotColor: NSColor
            switch phase {
            case .connected:
                dotColor = NSColor(calibratedRed: 0.13, green: 0.78, blue: 0.38, alpha: 1.0)
            case .waitingExtension:
                dotColor = NSColor(calibratedRed: 0.96, green: 0.64, blue: 0.10, alpha: 1.0)
            case .stopped:
                dotColor = NSColor(calibratedRed: 0.56, green: 0.59, blue: 0.63, alpha: 1.0)
            }
            let haloRect = NSRect(x: rect.width - 7.5, y: 1.0, width: 7.0, height: 7.0)
            NSColor.white.withAlphaComponent(0.92).setFill()
            NSBezierPath(ovalIn: haloRect).fill()

            let dotRect = NSRect(x: rect.width - 6.75, y: 1.75, width: 5.5, height: 5.5)
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            if let vc = popover.contentViewController {
                vc.view.layoutSubtreeIfNeeded()
                let fit = vc.view.fittingSize
                if fit.height > 100 {
                    popover.contentSize = NSSize(width: 312, height: fit.height)
                }
            }
            Task {
                await controller.probeHealthOnce()
                let stale = (controller.usage?.updated_at ?? 0) < Date().timeIntervalSince1970 - 120
                if controller.usage == nil || stale {
                    controller.refreshUsageNow()
                }
            }
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func quitApp() {
        popover.performClose(nil)
        controller.stopChildServer()
        NSApp.terminate(nil)
    }
}

@main
struct WebLLMBridgeAppMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
