import AppKit
import Foundation

// MARK: - Data Models (herdr-app ls JSON)

struct HerdrLsResponse: Decodable {
    let spaces: [HerdrSpace]
}

struct HerdrSpace: Decodable {
    let id: String
    let name: String
    let machine: String?
    let active: Bool?
    let tabs: [HerdrTab]
}

struct HerdrTab: Decodable {
    let id: String
    let name: String
    let active: Bool?
    let settled: Bool?
    let terminals: [HerdrTerminal]
}

struct HerdrTerminal: Decodable {
    let terminal: String
    let pane: String?
    let status: String?
    let app: String?
    let name: String?
    let sub_agents: [HerdrSubAgent]?
}

struct HerdrSubAgent: Decodable {
    let terminal: String
    let status: String?
    let app: String?
    let name: String?
}

enum AgentStatus: String, CaseIterable {
    case blocked
    case done
    case working
    case idle

    var priority: Int {
        switch self {
        case .blocked: return 0
        case .done: return 1
        case .working: return 2
        case .idle: return 3
        }
    }

    var symbol: String {
        switch self {
        case .blocked: return "⚠"
        case .done: return "✓"
        case .working: return "▶"
        case .idle: return "○"
        }
    }

    var label: String {
        switch self {
        case .blocked: return "blocked"
        case .done: return "done"
        case .working: return "working"
        case .idle: return "idle"
        }
    }

    var color: NSColor {
        switch self {
        case .blocked: return NSColor.systemOrange
        case .done: return NSColor.systemBlue
        case .working: return NSColor.systemGreen
        case .idle: return NSColor.secondaryLabelColor
        }
    }
}

struct AgentItem {
    let terminal: String
    let spaceName: String
    let tabName: String
    let machine: String?
    let appName: String
    let status: AgentStatus
    let isSubAgent: Bool
}

// MARK: - Herdr CLI Bridge

final class HerdrClient {
    private let binaryPath: String

    init() {
        let envBin = ProcessInfo.processInfo.environment["HERDR_APP_BIN"]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            envBin,
            "\(home)/.local/bin/herdr-app",
            "/opt/homebrew/bin/herdr-app",
            "/usr/local/bin/herdr-app"
        ].compactMap { $0 }.filter { !$0.isEmpty }

        self.binaryPath = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? "\(home)/.local/bin/herdr-app"
    }

    func fetchAgents() -> Result<[AgentItem], Error> {
        let output: Data
        do {
            output = try run(arguments: ["ls"])
        } catch {
            return .failure(error)
        }

        do {
            let decoded = try JSONDecoder().decode(HerdrLsResponse.self, from: output)
            var items: [AgentItem] = []

            for space in decoded.spaces {
                for tab in space.tabs {
                    for term in tab.terminals {
                        if let rawStatus = term.status,
                           let status = AgentStatus(rawValue: rawStatus) {
                            items.append(AgentItem(
                                terminal: term.terminal,
                                spaceName: space.name,
                                tabName: tab.name,
                                machine: space.machine,
                                appName: term.app ?? term.name ?? "agent",
                                status: status,
                                isSubAgent: false
                            ))
                        }

                        if let subs = term.sub_agents {
                            for sub in subs {
                                if let rawStatus = sub.status,
                                   let status = AgentStatus(rawValue: rawStatus) {
                                    items.append(AgentItem(
                                        terminal: sub.terminal,
                                        spaceName: space.name,
                                        tabName: tab.name,
                                        machine: space.machine,
                                        appName: sub.app ?? sub.name ?? "sub-agent",
                                        status: status,
                                        isSubAgent: true
                                    ))
                                }
                            }
                        }
                    }
                }
            }

            items.sort { lhs, rhs in
                if lhs.status.priority != rhs.status.priority {
                    return lhs.status.priority < rhs.status.priority
                }
                let spaceOrder = lhs.spaceName.localizedCaseInsensitiveCompare(rhs.spaceName)
                if spaceOrder != .orderedSame {
                    return spaceOrder == .orderedAscending
                }
                return lhs.terminal < rhs.terminal
            }

            return .success(items)
        } catch {
            return .failure(error)
        }
    }

    func focusAgent(terminal: String) {
        let payload = "{\"terminal\":\"\(escapeJSON(terminal))\"}"
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? self.run(arguments: ["do", "agent.focus", payload])
            DispatchQueue.main.async {
                self.activateHerdrApp()
            }
        }
    }

    func activateHerdrApp() {
        let running = NSWorkspace.shared.runningApplications.first { app in
            if let url = app.bundleURL, url.lastPathComponent == "Herdr.app" {
                return true
            }
            return app.localizedName == "Herdr"
        }
        if let app = running {
            app.unhide()
            app.activate(options: [.activateAllWindows])
            return
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let appURLs = [
            URL(fileURLWithPath: "\(home)/Applications/Herdr.app"),
            URL(fileURLWithPath: "/Applications/Herdr.app")
        ]
        if let url = appURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func run(arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
        process.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "HerdrBar",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errText.trimmingCharacters(in: .whitespacesAndNewlines)]
            )
        }
        return data
    }

    private func escapeJSON(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let client = HerdrClient()
    private let pollQueue = DispatchQueue(label: "com.francescobos.herdr-app-bar.poll", qos: .utility)

    private var timer: Timer?
    private var isFetching = false
    private var agents: [AgentItem] = []
    private var isOffline = false
    private var lastError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        updateBarTitle()
        refresh()

        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    @objc private func handleRefresh(_ sender: Any?) {
        refresh()
    }

    @objc private func handleOpenHerdr(_ sender: Any?) {
        client.activateHerdrApp()
    }

    @objc private func handleSelectAgent(_ sender: NSMenuItem) {
        guard let terminal = sender.representedObject as? String else { return }
        client.focusAgent(terminal: terminal)
    }

    @objc private func handleQuit(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    private func refresh() {
        guard !isFetching else { return }
        isFetching = true

        pollQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.client.fetchAgents()

            DispatchQueue.main.async {
                self.isFetching = false
                switch result {
                case .success(let items):
                    self.agents = items
                    self.isOffline = false
                    self.lastError = nil
                case .failure(let error):
                    self.isOffline = true
                    self.lastError = error.localizedDescription
                }
                self.updateBarTitle()
            }
        }
    }

    private func updateBarTitle() {
        guard let button = statusItem.button else { return }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        if isOffline {
            let attr = NSAttributedString(
                string: "○ —",
                attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
            )
            button.attributedTitle = attr
            button.toolTip = "Herdr is not reachable"
            return
        }

        let blocked = agents.filter { $0.status == .blocked }.count
        let done = agents.filter { $0.status == .done }.count
        let working = agents.filter { $0.status == .working }.count
        let idle = agents.filter { $0.status == .idle }.count

        let result = NSMutableAttributedString()

        func appendSegment(symbol: String, count: Int, color: NSColor) {
            if result.length > 0 {
                result.append(NSAttributedString(string: "  ", attributes: [.font: font]))
            }
            result.append(NSAttributedString(
                string: "\(symbol)\(count)",
                attributes: [.font: font, .foregroundColor: color]
            ))
        }

        if blocked > 0 { appendSegment(symbol: AgentStatus.blocked.symbol, count: blocked, color: AgentStatus.blocked.color) }
        if done > 0 { appendSegment(symbol: AgentStatus.done.symbol, count: done, color: AgentStatus.done.color) }
        if working > 0 { appendSegment(symbol: AgentStatus.working.symbol, count: working, color: AgentStatus.working.color) }

        if result.length == 0 {
            appendSegment(symbol: AgentStatus.idle.symbol, count: idle, color: AgentStatus.idle.color)
        }

        button.attributedTitle = result
        button.toolTip = "Herdr · \(agents.count) agents (blocked: \(blocked), done: \(done), working: \(working), idle: \(idle))"
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        if isOffline {
            let item = NSMenuItem(title: "Herdr not reachable", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            if let err = lastError, !err.isEmpty {
                let detail = NSMenuItem(title: String(err.prefix(80)), action: nil, keyEquivalent: "")
                detail.isEnabled = false
                menu.addItem(detail)
            }
        } else if agents.isEmpty {
            let item = NSMenuItem(title: "No active agents", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            let noun = agents.count == 1 ? "agent" : "agents"
            let header = NSMenuItem(title: "Herdr (\(agents.count) \(noun))", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            let baseFont = NSFont.menuFont(ofSize: 13)
            let metaFont = NSFont.menuFont(ofSize: 11)

            for agent in agents {
                let item = NSMenuItem(title: "", action: #selector(handleSelectAgent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = agent.terminal

                let title = NSMutableAttributedString()
                title.append(NSAttributedString(
                    string: "\(agent.status.symbol) ",
                    attributes: [.font: baseFont, .foregroundColor: agent.status.color]
                ))

                let prefix = agent.isSubAgent ? "↳ " : ""
                let machineSuffix = agent.machine.map { " [\($0)]" } ?? ""
                title.append(NSAttributedString(
                    string: "\(prefix)\(agent.spaceName)\(machineSuffix)",
                    attributes: [.font: baseFont, .foregroundColor: NSColor.labelColor]
                ))

                title.append(NSAttributedString(
                    string: "   \(agent.appName) · \(agent.status.label)",
                    attributes: [.font: metaFont, .foregroundColor: NSColor.secondaryLabelColor]
                ))

                item.attributedTitle = title
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open Herdr", action: #selector(handleOpenHerdr(_:)), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(handleRefresh(_:)), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit HerdrBar", action: #selector(handleQuit(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
