import SwiftUI

// What the MCP pages are made of (docs/mcp.md), in Home's look.

/// A server's tile: its first letter on a colour of its own from the icon's family, faded when it's off.
struct McpTile: View {
    let name: String
    var symbol: String?
    var tint: Color?
    var size: CGFloat = 44
    var faded = false

    /// Always the same for a name.
    static func colour(_ name: String) -> Int { name.unicodeScalars.reduce(0) { $0 + Int($1.value) } % colours.count }
    private static let colours = [LK.Palette.accent, KanbanBoard.sand, KanbanBoard.ocean, KanbanBoard.plum, KanbanBoard.slate]

    var body: some View {
        let tint = tint ?? Self.colours[Self.colour(name.lowercased())]
        Group {
            if let symbol {
                Image(systemName: symbol).font(.system(size: size * 0.42, weight: .semibold))
            } else {
                Text(name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "?")
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .background(tint.opacity(0.17), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .opacity(faded ? 0.5 : 1)
        .accessibilityHidden(true)
    }
}

/// The public registry isn't checked by Nous (owner, 2026-11-22: show it clearly).
struct LKNotVettedBadge: View {
    var body: some View {
        LKTag("Not vetted", symbol: "exclamationmark.shield.fill", tint: LK.Palette.warning)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Not vetted: from the public registry")
    }
}

extension View {
    /// Tags, chips and small buttons keep to one line: at the very largest text they stop growing, so none is cut off.
    func mcpOneLine() -> some View { dynamicTypeSize(...DynamicTypeSize.accessibility2) }
}

/// Where it came from; from the registry, that nobody checked it.
struct McpOrigin: View {
    let source: String

    var body: some View {
        LKTag(LKMcpText.origin(source), symbol: LKMcpText.originSymbol(source),
              tint: source == "catalog" ? LK.Palette.accent : source == "registry" ? LK.Palette.warning : KanbanBoard.slate)
        if source == "registry" { LKNotVettedBadge() }
    }
}

/// A warning in a card, before something that needs trust.
struct McpCaution: View {
    let title: String
    let words: String
    var symbol = "exclamationmark.shield.fill"

    static var notVetted: McpCaution {
        McpCaution(title: "Not Vetted", words: "This is from the public registry. Nous hasn't checked it, so only use it if you trust who made it.")
    }

    static var registry: McpCaution {
        McpCaution(title: "Not Vetted", words: "Anyone can put a server here, and Nous hasn't checked them. Only add servers from people you trust.")
    }

    static var runsProgram: McpCaution {
        McpCaution(title: "Runs on Your Hermes Instance",
                   words: "This starts a program there that can do what Hermes can, such as reading files and going online. Hermes refuses commands it knows are risky, but it can't catch everything. Only add it if you trust who made it.",
                   symbol: "terminal.fill")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(LK.Palette.warning) }
                .font(LK.Typography.subheadline.weight(.semibold))
            Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
        }
        .lkSoftCard(tint: LK.Palette.warning)
        .accessibilityElement(children: .combine)
    }
}

/// The tile beside what it's about; above it at the largest text.
struct McpHead<Words: View>: View {
    let tile: McpTile
    @ViewBuilder let words: Words
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.sm))
            : AnyLayout(HStackLayout(alignment: .top, spacing: LK.Spacing.md))
        layout {
            tile
            VStack(alignment: .leading, spacing: 5) { words }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The top of a server's own page, and of the page that adds it.
struct McpTitle<Tags: View>: View {
    let tile: McpTile
    let title: String
    let words: String
    @ViewBuilder let tags: Tags

    var body: some View {
        McpHead(tile: tile) {
            Text(title).font(LK.Typography.title).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                .accessibilityLabel(spoken(title))
            if !words.isEmpty {
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).accessibilityLabel(spoken(words))
            }
            LKFlow(spacing: 6, lineSpacing: 6) { tags }.mcpOneLine().padding(.top, 2)
        }
        .padding(.horizontal, 4)
        .padding(.top, LK.Spacing.sm)
    }

    /// Without the invisible breaks that only say where a long name may wrap.
    private func spoken(_ text: String) -> String { text.replacingOccurrences(of: "\u{200B}", with: "") }
}

/// Something folded away behind its title.
struct McpFold<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Button { withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { open.toggle() } } label: {
                HStack {
                    Text(title).font(LK.Typography.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                        .rotationEffect(.degrees(open ? 180 : 0)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Open" : "Closed")
            if open { content }
        }
    }
}

/// What a test found: its tools, or why it failed, with Hermes' own words a tap away.
struct McpTestReport: View {
    let test: McpTestResult

    var body: some View {
        let tools = test.tools ?? []
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Label {
                Text(test.ok ? "It works: \(LKMcpText.tools(tools.count))" : LKMcpText.failure(test))
            } icon: {
                Image(systemName: test.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(test.ok ? LK.Palette.success : LK.Palette.warning)
            }
            .font(LK.Typography.headline)
            if test.ok, !tools.isEmpty {
                McpFold("See its tools") {
                    VStack(alignment: .leading, spacing: LK.Spacing.md) {
                        ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.name).font(LK.Typography.subheadline.weight(.semibold))
                                if !tool.description.isEmpty {
                                    Text(tool.description).font(LK.Typography.footnote).foregroundStyle(.secondary).lineLimit(4)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !test.ok, let error = test.error, !error.isEmpty {
                McpFold("What Hermes said") {
                    Text(error).font(LK.Typography.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Something to type, with what it's for above it.
struct McpField: View {
    let title: String
    var words: String?
    let prompt: String
    var secret = false
    var problem: String?
    var keyboard: UIKeyboardType = .default
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(LK.Typography.subheadline.weight(.semibold))
            if let words { Text(words).font(LK.Typography.footnote).foregroundStyle(.secondary) }
            HStack(spacing: LK.Spacing.sm) {
                if secret { Image(systemName: "key.fill").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true) }
                Group {
                    if secret { SecureField(prompt, text: $text) } else { TextField(prompt, text: $text) }
                }
                .focused($focused)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel(title)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle.fill").font(LK.Typography.footnote).foregroundStyle(LK.Palette.warning)
            }
        }
        .padding(.vertical, 12)
    }
}
