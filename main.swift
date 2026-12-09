import AppKit
import Foundation
import SQLite3
import SwiftUI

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

    var label: String {
        rawValue
    }

    var nsColor: NSColor {
        switch self {
        case .blocked: return .systemOrange
        case .done: return .systemBlue
        case .working: return .systemGreen
        case .idle: return .secondaryLabelColor
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .blocked: return .orange
        case .done: return .blue
        case .working: return .green
        case .idle: return .secondary
        }
    }
}

struct SubAgentItem: Identifiable, Equatable {
    let terminal: String
    let appName: String
    let status: AgentStatus

    var id: String { terminal }
}

struct AgentItem: Identifiable, Equatable {
    let terminal: String
    let spaceName: String
    let tabName: String
    let machine: String?
    let appName: String
    let status: AgentStatus
    let subAgents: [SubAgentItem]

    var id: String { terminal }

    var effectivePriority: Int {
        let subMin = subAgents.map { $0.status.priority }.min() ?? status.priority
        return min(status.priority, subMin)
    }

    var displayTitle: String {
        if let machine, !machine.isEmpty {
            return "\(spaceName) [\(machine)]"
        }
        return spaceName
    }

    var subtitle: String {
        let trimmedTab = tabName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTab.isEmpty && trimmedTab.caseInsensitiveCompare(spaceName) != .orderedSame {
            return "\(appName) · \(trimmedTab)"
        }
        return appName
    }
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
                        let parsedSubs: [SubAgentItem] = (term.sub_agents ?? []).compactMap { sub in
                            guard let rawStatus = sub.status,
                                  let status = AgentStatus(rawValue: rawStatus) else {
                                return nil
                            }
                            return SubAgentItem(
                                terminal: sub.terminal,
                                appName: sub.app ?? sub.name ?? "sub-agent",
                                status: status
                            )
                        }.sorted { lhs, rhs in
                            if lhs.status.priority != rhs.status.priority {
                                return lhs.status.priority < rhs.status.priority
                            }
                            return lhs.terminal < rhs.terminal
                        }

                        if let rawStatus = term.status,
                           let status = AgentStatus(rawValue: rawStatus) {
                            items.append(AgentItem(
                                terminal: term.terminal,
                                spaceName: space.name,
                                tabName: tab.name,
                                machine: space.machine,
                                appName: term.app ?? term.name ?? "agent",
                                status: status,
                                subAgents: parsedSubs
                            ))
                        } else {
                            for sub in parsedSubs {
                                items.append(AgentItem(
                                    terminal: sub.terminal,
                                    spaceName: space.name,
                                    tabName: tab.name,
                                    machine: space.machine,
                                    appName: sub.appName,
                                    status: sub.status,
                                    subAgents: []
                                ))
                            }
                        }
                    }
                }
            }

            items.sort { lhs, rhs in
                if lhs.effectivePriority != rhs.effectivePriority {
                    return lhs.effectivePriority < rhs.effectivePriority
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

// MARK: - Observable Store

final class HerdrStore: ObservableObject {
    @Published var agents: [AgentItem] = []
    @Published var isOffline: Bool = false
    @Published var lastError: String?
    @Published var isRefreshing: Bool = false

    var allStatuses: [AgentStatus] {
        agents.flatMap { [$0.status] + $0.subAgents.map(\.status) }
    }

    var totalAgentCount: Int {
        allStatuses.count
    }

    func count(for status: AgentStatus) -> Int {
        allStatuses.filter { $0 == status }.count
    }
}

// MARK: - Menu Bar Pill Renderer

enum MenuBarPillRenderer {
    struct Segment {
        let color: NSColor
        let text: String
    }

    static func render(
        store: HerdrStore,
        isHighlighted: Bool
    ) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        // Dynamic colors: resolved against the appearance active at draw time,
        // so each menu bar replica (light or dark) draws with its own colors.
        let labelColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor.black.withAlphaComponent(0.85)
        }
        let mutedColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.50)
                : NSColor.black.withAlphaComponent(0.45)
        }

        var segments: [Segment] = []
        if store.isOffline {
            segments.append(Segment(color: mutedColor, text: "—"))
        } else {
            let blocked = store.count(for: .blocked)
            let working = store.count(for: .working)
            let done = store.count(for: .done)
            let idle = store.count(for: .idle)

            if blocked > 0 { segments.append(Segment(color: .systemOrange, text: "\(blocked)")) }
            if working > 0 { segments.append(Segment(color: .systemGreen, text: "\(working)")) }
            if done > 0 { segments.append(Segment(color: .systemBlue, text: "\(done)")) }
            if segments.isEmpty {
                segments.append(Segment(color: mutedColor, text: "\(idle)"))
            }
        }

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let baseIcon = NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: "Herdr")?
            .withSymbolConfiguration(iconConfig)

        let horizontalPadding: CGFloat = 7.5
        let iconWidth: CGFloat = 13.0
        let iconHeight: CGFloat = 11.0
        let dotDiameter: CGFloat = 6.5
        let dotToTextGap: CGFloat = 3.5
        let segmentGap: CGFloat = 7.0
        let iconToFirstSegmentGap: CGFloat = 7.0

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: labelColor
        ]

        let measuredTexts = segments.map { segment -> NSAttributedString in
            NSAttributedString(string: segment.text, attributes: textAttributes)
        }

        var contentWidth: CGFloat = iconWidth + iconToFirstSegmentGap
        for (index, attr) in measuredTexts.enumerated() {
            if index > 0 { contentWidth += segmentGap }
            contentWidth += dotDiameter + dotToTextGap + ceil(attr.size().width)
        }

        let pillHeight: CGFloat = 18.0
        let pillWidth: CGFloat = ceil(contentWidth + horizontalPadding * 2)
        let canvasSize = NSSize(width: pillWidth, height: pillHeight)

        let image = NSImage(size: canvasSize, flipped: false) { rect in
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let pillRect = NSRect(
                x: 0.5,
                y: 0.5,
                width: rect.width - 1.0,
                height: rect.height - 1.0
            )
            let pillPath = NSBezierPath(
                roundedRect: pillRect,
                xRadius: pillRect.height / 2.0,
                yRadius: pillRect.height / 2.0
            )

            let fillAlpha: CGFloat = isDark
                ? (isHighlighted ? 0.24 : 0.14)
                : (isHighlighted ? 0.16 : 0.08)
            let strokeAlpha: CGFloat = isDark
                ? (isHighlighted ? 0.34 : 0.20)
                : (isHighlighted ? 0.24 : 0.14)

            let baseTint = isDark ? NSColor.white : NSColor.black
            baseTint.withAlphaComponent(fillAlpha).setFill()
            pillPath.fill()

            baseTint.withAlphaComponent(strokeAlpha).setStroke()
            pillPath.lineWidth = 0.75
            pillPath.stroke()

            var cursorX = horizontalPadding

            // Terminal icon
            if let icon = baseIcon {
                let tinted = icon.copy() as! NSImage
                tinted.lockFocus()
                labelColor.set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                tinted.unlockFocus()

                let iconY = (rect.height - iconHeight) / 2.0
                tinted.draw(
                    in: NSRect(x: cursorX, y: iconY, width: iconWidth, height: iconHeight),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
            }
            cursorX += iconWidth + iconToFirstSegmentGap

            // Status dots + counts
            for (index, segment) in segments.enumerated() {
                if index > 0 { cursorX += segmentGap }

                let dotRect = NSRect(
                    x: cursorX,
                    y: (rect.height - dotDiameter) / 2.0,
                    width: dotDiameter,
                    height: dotDiameter
                )
                segment.color.setFill()
                NSBezierPath(ovalIn: dotRect).fill()

                cursorX += dotDiameter + dotToTextGap

                let attr = measuredTexts[index]
                let textSize = attr.size()
                let textY = (rect.height - textSize.height) / 2.0 - 0.25
                attr.draw(at: NSPoint(x: cursorX, y: textY))
                cursorX += ceil(textSize.width)
            }

            return true
        }

        image.isTemplate = false
        return image
    }
}

// MARK: - SwiftUI Popover Views (Option 1: Clean Cards)

struct HerdrPopoverView: View {
    @ObservedObject var store: HerdrStore
    @ObservedObject var flow: FlowLoopController
    let onSelectTerminal: (String) -> Void
    let onRefresh: () -> Void
    let onOpenHerdr: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerView
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            VStack(spacing: 8) {
                if flow.isPlaying && flow.showInfo {
                    FlowInfoDrawer(flow: flow)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                contentView
            }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(height: 1)

            footerView
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
        }
        .frame(width: 326)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(red: 0.11, green: 0.12, blue: 0.14).opacity(0.88))
        .preferredColorScheme(.dark)
    }

    private var headerView: some View {
        HStack(spacing: 8) {
            Text("Herdr")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            FlowLoopHeaderControls(flow: flow)

            headerBadge

            RefreshIconButton(isRefreshing: store.isRefreshing, action: onRefresh)
        }
    }

    @ViewBuilder
    private var headerBadge: some View {
        if store.isOffline {
            Text("Offline")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Color.orange.opacity(0.14))
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
                        )
                )
        } else {
            let count = store.totalAgentCount
            let noun = count == 1 ? "agent" : "agents"
            Text("\(count) \(noun)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                        )
                )
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if store.isOffline {
            EmptyStateCard(
                symbol: "bolt.slash.fill",
                symbolColor: .orange,
                title: "Herdr not reachable",
                subtitle: store.lastError?.isEmpty == false ? store.lastError! : "Start Herdr.app to monitor active agents."
            )
        } else if store.agents.isEmpty {
            EmptyStateCard(
                symbol: "terminal",
                symbolColor: .secondary,
                title: "No active agents",
                subtitle: "Coding agents running in Herdr will appear here."
            )
        } else if store.agents.count > 5 {
            ScrollView(.vertical, showsIndicators: true) {
                cardsStack
            }
            .frame(maxHeight: 380)
        } else {
            cardsStack
        }
    }

    private var cardsStack: some View {
        VStack(spacing: 8) {
            ForEach(store.agents) { agent in
                AgentCardView(
                    agent: agent,
                    onSelectTerminal: onSelectTerminal
                )
            }
        }
    }

    private var footerView: some View {
        HStack {
            FooterActionButton(title: "Open Herdr", shortcut: "⌘O", action: onOpenHerdr)
            Spacer()
            FooterActionButton(title: "Quit", shortcut: "⌘Q", action: onQuit)
        }
    }
}

struct AgentCardView: View {
    let agent: AgentItem
    let onSelectTerminal: (String) -> Void

    @State private var isHoveringCard = false

    private var isBlocked: Bool {
        agent.status == .blocked || agent.subAgents.contains { $0.status == .blocked }
    }

    private var cardFill: Color {
        if isBlocked {
            return Color.orange.opacity(isHoveringCard ? 0.22 : 0.14)
        }
        return Color.white.opacity(isHoveringCard ? 0.10 : 0.055)
    }

    private var cardBorder: Color {
        if isBlocked {
            return Color.orange.opacity(isHoveringCard ? 0.80 : 0.58)
        }
        return Color.white.opacity(isHoveringCard ? 0.24 : 0.12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                onSelectTerminal(agent.terminal)
            } label: {
                HStack(spacing: 10) {
                    StatusGlyphView(status: agent.status)
                        .frame(width: 20, height: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(agent.displayTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(agent.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    StatusPillView(status: agent.status)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !agent.subAgents.isEmpty {
                Divider()
                    .opacity(0.35)
                    .padding(.horizontal, 11)

                VStack(spacing: 2) {
                    ForEach(agent.subAgents) { sub in
                        SubAgentRowView(subAgent: sub) {
                            onSelectTerminal(sub.terminal)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: isBlocked ? 1.1 : 0.85)
        )
        .shadow(
            color: isBlocked ? Color.orange.opacity(0.16) : .clear,
            radius: 6,
            x: 0,
            y: 1
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHoveringCard = hovering
            }
        }
    }
}

struct SubAgentRowView: View {
    let subAgent: SubAgentItem
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text("↳")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(subAgent.appName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Circle()
                    .fill(subAgent.status.swiftUIColor)
                    .frame(width: 6, height: 6)

                Text(subAgent.status.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(.leading, 22)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

struct StatusGlyphView: View {
    let status: AgentStatus

    var body: some View {
        switch status {
        case .blocked:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(.orange)
        case .working:
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.24))
                    .frame(width: 17, height: 17)
                Circle()
                    .fill(Color.green)
                    .frame(width: 9.5, height: 9.5)
                    .shadow(color: .green.opacity(0.65), radius: 3)
            }
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(.blue)
        case .idle:
            Image(systemName: "circle")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

struct StatusPillView: View {
    let status: AgentStatus

    var body: some View {
        Text(status.label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(status == .idle ? Color.secondary : status.swiftUIColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(status.swiftUIColor.opacity(status == .idle ? 0.10 : 0.16))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(status.swiftUIColor.opacity(status == .idle ? 0.22 : 0.36), lineWidth: 0.75)
            )
    }
}

struct RefreshIconButton: View {
    let isRefreshing: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                .animation(
                    isRefreshing ? .linear(duration: 0.65).repeatForever(autoreverses: false) : .default,
                    value: isRefreshing
                )
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(isHovering ? 0.14 : 0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .help("Refresh (⌘R)")
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

struct FooterActionButton: View {
    let title: String
    let shortcut: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.92))
                Text(shortcut)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

struct EmptyStateCard: View {
    let symbol: String
    let symbolColor: Color
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(symbolColor)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.85)
        )
    }
}

// MARK: - FlowLoop (background music player integration)

struct FlowTrackInfo: Equatable {
    let id: Int
    var title: String
    var artist: String?
    var duration: String?
    var moods: String?
    var energy: String?
    var playCount: Int?
}

/// Runs `flowloop.py play` as a child process when flowloop.py is on the user's shell PATH.
final class FlowLoopController: ObservableObject {
    @Published private(set) var isAvailable = false
    @Published private(set) var isPlaying = false
    @Published private(set) var track: FlowTrackInfo?
    @Published var showInfo = false
    @Published var isPopoverShown = false

    private var binPath: String?
    private var shellPath: String?
    private var process: Process?
    private var lineBuffer = ""

    init() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let detected = FlowLoopController.detect()
            DispatchQueue.main.async {
                self?.binPath = detected.bin
                self?.shellPath = detected.path
                self?.isAvailable = detected.bin != nil
            }
        }
    }

    /// GUI apps do not inherit the shell PATH: ask an interactive login zsh
    /// (flowloop is usually added to PATH in ~/.zshrc). `FLOWLOOP_BIN` overrides.
    private static func detect() -> (bin: String?, path: String?) {
        let env = ProcessInfo.processInfo.environment
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-lic", "print -r -- \"__FLPATH__$PATH\"; print -r -- \"__FLBIN__$(command -v flowloop.py)\""]
        task.standardInput = FileHandle.nullDevice
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        var shellPath: String?
        var shellBin: String?
        do {
            try task.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(separator: "\n") {
                if line.hasPrefix("__FLPATH__") { shellPath = String(line.dropFirst(10)) }
                if line.hasPrefix("__FLBIN__") {
                    let value = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                    if value.hasPrefix("/") { shellBin = value }
                }
            }
        } catch {}

        var bin = shellBin
        if let override = env["FLOWLOOP_BIN"], !override.isEmpty { bin = override }
        if let b = bin, !FileManager.default.isExecutableFile(atPath: b) { bin = nil }
        return (bin, shellPath)
    }

    func start() {
        guard !isPlaying, let bin = binPath else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: bin)
        task.arguments = ["play"]
        var env = ProcessInfo.processInfo.environment
        if let shellPath { env["PATH"] = shellPath }
        env["PYTHONUNBUFFERED"] = "1"
        task.environment = env
        task.currentDirectoryURL = URL(fileURLWithPath: bin).resolvingSymlinksInPath().deletingLastPathComponent()
        task.standardInput = FileHandle.nullDevice
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(chunk) }
        }
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.process = nil
                self.isPlaying = false
                self.track = nil
                self.showInfo = false
                self.lineBuffer = ""
            }
        }

        do {
            try task.run()
            process = task
            isPlaying = true
        } catch {
            process = nil
            isPlaying = false
        }
    }

    /// Stops like Ctrl+C: SIGINT to the player child (mpv) so flowloop records the
    /// listening stats, then flowloop exits on EOF (stdin is /dev/null).
    func stop() {
        guard let task = process, task.isRunning else { return }
        let pid = task.processIdentifier
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-INT", "-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if task.isRunning { kill(pid, SIGINT) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if task.isRunning { task.terminate() }
        }
    }

    /// Synchronous stop used when HerdrBar quits.
    func stopForQuit() {
        guard let task = process, task.isRunning else { return }
        stop()
        let deadline = Date().addingTimeInterval(2)
        while task.isRunning && Date() < deadline { usleep(50_000) }
        if task.isRunning { task.terminate() }
    }

    private func consume(_ chunk: String) {
        lineBuffer += chunk
        while let range = lineBuffer.range(of: "\n") {
            let line = String(lineBuffer[..<range.lowerBound])
            lineBuffer.removeSubrange(..<range.upperBound)
            handle(line: line)
        }
        if lineBuffer.count > 4096 {
            lineBuffer.removeFirst(lineBuffer.count - 1024)
        }
    }

    private func handle(line: String) {
        // "▶ [12] Title"
        guard let marker = line.range(of: "▶ [") else { return }
        let rest = line[marker.upperBound...]
        guard let close = rest.firstIndex(of: "]"), let id = Int(rest[..<close]) else { return }
        let title = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
        var info = FlowTrackInfo(id: id, title: title)
        if let row = lookup(id: id) { info = row }
        track = info
    }

    private func lookup(id: Int) -> FlowTrackInfo? {
        guard let bin = binPath else { return nil }
        let dbPath = URL(fileURLWithPath: bin).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("catalog.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT title, artist, duration_formatted, moods, energy_level, play_count FROM tracks WHERE id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(id))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        func text(_ i: Int32) -> String? {
            guard let c = sqlite3_column_text(stmt, i) else { return nil }
            let s = String(cString: c)
            return s.isEmpty ? nil : s
        }
        return FlowTrackInfo(
            id: id,
            title: text(0) ?? "Track \(id)",
            artist: text(1),
            duration: text(2),
            moods: text(3),
            energy: text(4),
            playCount: Int(sqlite3_column_int(stmt, 5))
        )
    }
}

struct FlowPillButton: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "music.note")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("Flow")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(isHovering ? Color.primary : Color.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(isHovering ? 0.14 : 0.06))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            )
        }
        .buttonStyle(.plain)
        .help("Start FlowLoop")
        .onHover { isHovering = $0 }
    }
}

struct FlowSquareButton: View {
    let symbol: String
    var symbolSize: CGFloat = 12
    var active = false
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .medium))
                .foregroundStyle(active ? Color.teal : Color.primary.opacity(0.85))
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(active ? Color.teal.opacity(0.16) : Color.primary.opacity(isHovering ? 0.14 : 0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(active ? Color.teal.opacity(0.35) : Color.primary.opacity(0.14), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
    }
}

struct FlowWaveformIcon: View {
    let isAnimating: Bool

    var body: some View {
        if isAnimating {
            TimelineView(.periodic(from: .now, by: 0.45)) { context in
                let step = Int(context.date.timeIntervalSinceReferenceDate / 0.45) % 3
                let level: Double = step == 0 ? 0.35 : (step == 1 ? 0.70 : 1.0)
                Image(systemName: "waveform", variableValue: level)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.teal)
            }
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.teal)
        }
    }
}

struct FlowLoopHeaderControls: View {
    @ObservedObject var flow: FlowLoopController

    var body: some View {
        if flow.isAvailable {
            if flow.isPlaying {
                HStack(spacing: 4) {
                    FlowWaveformIcon(isAnimating: flow.isPopoverShown)
                        .padding(.trailing, 2)
                        .help(flow.track?.title ?? "FlowLoop")
                    FlowSquareButton(symbol: "stop.fill", symbolSize: 10.5, help: "Stop FlowLoop") {
                        flow.stop()
                    }
                    FlowSquareButton(symbol: "info.circle", active: flow.showInfo, help: "Track info") {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            flow.showInfo.toggle()
                        }
                    }
                }
                .transition(.opacity)
            } else {
                FlowPillButton { flow.start() }
                    .transition(.opacity)
            }
        }
    }
}

struct FlowInfoDrawer: View {
    @ObservedObject var flow: FlowLoopController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.teal)
                Text(flow.track?.title ?? "Starting FlowLoop…")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(2)
            }
            if let track = flow.track {
                if let artist = track.artist {
                    Text(artist)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 5) {
                    infoRow("Duration", track.duration)
                    infoRow("Mood", track.moods)
                    infoRow("Energy", track.energy)
                    infoRow("Plays", track.playCount.map(String.init))
                }
                .padding(.top, 2)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.teal.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.teal.opacity(0.25), lineWidth: 0.85))
    }

    @ViewBuilder
    private func infoRow(_ key: String, _ value: String?) -> some View {
        if let value {
            HStack {
                Text(key).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value).monospacedDigit().lineLimit(1)
            }
            .font(.system(size: 11))
        }
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let client = HerdrClient()
    private let store = HerdrStore()
    private let flow = FlowLoopController()
    private let pollQueue = DispatchQueue(label: "com.francescobos.herdr-app-bar.poll", qos: .utility)

    private struct BarRenderKey: Equatable {
        let isOffline: Bool
        let blocked: Int
        let working: Int
        let done: Int
        let idle: Int
        let isHighlighted: Bool
    }

    private var timer: Timer?
    private var isFetching = false
    private var keyMonitor: Any?
    private var lastBarRenderKey: BarRenderKey?

    func applicationWillTerminate(_ notification: Notification) {
        flow.stopForQuit()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let contentView = HerdrPopoverView(
            store: store,
            flow: flow,
            onSelectTerminal: { [weak self] terminal in
                self?.closePopover()
                self?.client.focusAgent(terminal: terminal)
            },
            onRefresh: { [weak self] in
                self?.refresh(userInitiated: true)
            },
            onOpenHerdr: { [weak self] in
                self?.closePopover()
                self?.client.activateHerdrApp()
            },
            onQuit: {
                NSApplication.shared.terminate(nil)
            }
        )

        let hostingController = NSHostingController(rootView: contentView)
        hostingController.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self
        popover.contentViewController = hostingController

        updateBarButton()
        refresh()

        timer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer?.tolerance = 1.0
        RunLoop.main.add(timer!, forMode: .common)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        flow.isPopoverShown = true
        refresh()
        NSApplication.shared.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        updateBarButton()
        installKeyMonitor()
    }

    private func closePopover() {
        flow.isPopoverShown = false
        popover.performClose(nil)
        removeKeyMonitor()
        updateBarButton()
    }

    func popoverDidClose(_ notification: Notification) {
        flow.isPopoverShown = false
        removeKeyMonitor()
        updateBarButton()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            if event.keyCode == 53 { // Escape
                self.closePopover()
                return nil
            }

            if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
                switch chars {
                case "o":
                    self.closePopover()
                    self.client.activateHerdrApp()
                    return nil
                case "r":
                    self.refresh(userInitiated: true)
                    return nil
                case "q":
                    NSApplication.shared.terminate(nil)
                    return nil
                default:
                    break
                }
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func refresh(userInitiated: Bool = false) {
        guard !isFetching else { return }
        isFetching = true
        if userInitiated {
            store.isRefreshing = true
        }

        pollQueue.async { [weak self] in
            guard let self else { return }
            let result = self.client.fetchAgents()

            DispatchQueue.main.async {
                self.isFetching = false
                if self.store.isRefreshing {
                    self.store.isRefreshing = false
                }
                switch result {
                case .success(let items):
                    if self.store.agents != items {
                        self.store.agents = items
                    }
                    if self.store.isOffline {
                        self.store.isOffline = false
                    }
                    if self.store.lastError != nil {
                        self.store.lastError = nil
                    }
                case .failure(let error):
                    let message = error.localizedDescription
                    if !self.store.isOffline {
                        self.store.isOffline = true
                    }
                    if self.store.lastError != message {
                        self.store.lastError = message
                    }
                }
                self.updateBarButton()
            }
        }
    }

    private func updateBarButton() {
        guard let button = statusItem.button else { return }

        let blocked = store.count(for: .blocked)
        let working = store.count(for: .working)
        let done = store.count(for: .done)
        let idle = store.count(for: .idle)
        let isHighlighted = popover?.isShown ?? false

        let key = BarRenderKey(
            isOffline: store.isOffline,
            blocked: blocked,
            working: working,
            done: done,
            idle: idle,
            isHighlighted: isHighlighted
        )
        guard key != lastBarRenderKey else { return }
        lastBarRenderKey = key

        let image = MenuBarPillRenderer.render(
            store: store,
            isHighlighted: isHighlighted
        )
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly

        if store.isOffline {
            button.toolTip = "Herdr is not reachable"
        } else {
            button.toolTip = "Herdr · \(store.totalAgentCount) agents (blocked: \(blocked), working: \(working), done: \(done), idle: \(idle))"
        }
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
