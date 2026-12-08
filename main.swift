import AppKit
import Foundation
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

            contentView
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

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let client = HerdrClient()
    private let store = HerdrStore()
    private let pollQueue = DispatchQueue(label: "com.francescobos.herdr-app-bar.poll", qos: .utility)

    private var timer: Timer?
    private var isFetching = false
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let contentView = HerdrPopoverView(
            store: store,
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

        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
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
        refresh()
        NSApplication.shared.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        updateBarButton()
        installKeyMonitor()
    }

    private func closePopover() {
        popover.performClose(nil)
        removeKeyMonitor()
        updateBarButton()
    }

    func popoverDidClose(_ notification: Notification) {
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
                self.store.isRefreshing = false
                switch result {
                case .success(let items):
                    self.store.agents = items
                    self.store.isOffline = false
                    self.store.lastError = nil
                case .failure(let error):
                    self.store.isOffline = true
                    self.store.lastError = error.localizedDescription
                }
                self.updateBarButton()
            }
        }
    }

    private func updateBarButton() {
        guard let button = statusItem.button else { return }

        let image = MenuBarPillRenderer.render(
            store: store,
            isHighlighted: popover?.isShown ?? false
        )
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly

        if store.isOffline {
            button.toolTip = "Herdr is not reachable"
        } else {
            let blocked = store.count(for: .blocked)
            let done = store.count(for: .done)
            let working = store.count(for: .working)
            let idle = store.count(for: .idle)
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
