import AgentMarkdownUI
import RxAgentUISupport
import SwiftUI

/// Colors, fonts and metrics for the chat surface.
///
/// Deliberately small and brand-neutral: the point is that a host app can
/// restyle the chat without forking any views.
public struct AgentTheme: Sendable {
    public var userBubble: Color
    public var userText: Color
    public var assistantText: Color
    public var secondaryText: Color
    public var toolChrome: Color
    public var toolBorder: Color
    public var accent: Color
    /// Foreground on the filled send button.
    public var onAccent: Color = .white
    public var danger: Color
    public var background: Color
    /// Ground behind the transcript itself.
    ///
    /// Separate from ``background`` and **clear by default**: the list already
    /// sits on top of that one, so painting it again buys nothing and costs a
    /// host the ability to put a material, an image, or the window's own
    /// vibrancy behind the conversation. Set it only when the transcript wants
    /// a different ground from the rest of the surface.
    public var listBackground: Color
    public var monoFont: Font
    public var markdown: MarkdownStyle
    public var cornerRadius: CGFloat
    public var rowPadding: EdgeInsets
    /// How tall the composer's field is: it rests at the lower bound and grows
    /// with the draft to the upper bound, then scrolls.
    public var composerLines: ClosedRange<Int>

    public init(
        userBubble: Color,
        userText: Color,
        assistantText: Color,
        secondaryText: Color,
        toolChrome: Color,
        toolBorder: Color,
        accent: Color,
        danger: Color,
        background: Color,
        monoFont: Font,
        markdown: MarkdownStyle,
        cornerRadius: CGFloat,
        rowPadding: EdgeInsets,
        listBackground: Color = .clear,
        composerLines: ClosedRange<Int> = 3 ... 12
    ) {
        self.userBubble = userBubble
        self.userText = userText
        self.assistantText = assistantText
        self.secondaryText = secondaryText
        self.toolChrome = toolChrome
        self.toolBorder = toolBorder
        self.accent = accent
        self.danger = danger
        self.background = background
        self.monoFont = monoFont
        self.markdown = markdown
        self.cornerRadius = cornerRadius
        self.rowPadding = rowPadding
        self.listBackground = listBackground
        self.composerLines = composerLines
    }

    public static let standard: AgentTheme = {
        var markdown = MarkdownStyle()
        markdown.bodyFontSize = 14
        var theme = AgentTheme(
            userBubble: Color(light: .hex(0x3C3929), dark: .hex(0x42423D)),
            userText: Color(light: .hex(0xF5F4EF), dark: .hex(0xE8E5DC)),
            assistantText: Color(light: .hex(0x3C3929), dark: .hex(0xD9D7D0)),
            secondaryText: Color(light: .hex(0x595651), dark: .hex(0xB0B0AA)),
            toolChrome: Color(light: .hex(0xFAF9F6), dark: .hex(0x2A2A27)),
            toolBorder: Color(light: .hex(0xD5D2C8), dark: .hex(0x3B3B36)),
            accent: Color(light: .hex(0xAE482A), dark: .hex(0xD97757)),
            danger: Color(light: .hex(0xB91C1C), dark: .hex(0xF87171)),
            background: Color(light: .hex(0xF5F4EF), dark: .hex(0x21211E)),
            monoFont: .system(size: 12, design: .monospaced),
            markdown: markdown,
            cornerRadius: 10,
            rowPadding: EdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20)
        )
        theme.markdown.bodyColor = theme.assistantText
        theme.onAccent = Color(light: .white, dark: .hex(0x21211E))
        return theme
    }()

    public static let compact: AgentTheme = {
        var theme = AgentTheme.standard
        theme.markdown.bodyFontSize = 13
        theme.markdown.blockSpacing = 8
        theme.cornerRadius = 8
        theme.rowPadding = EdgeInsets(top: 4, leading: 12, bottom: 12, trailing: 12)
        return theme
    }()
}

extension EnvironmentValues {
    @Entry public var agentTheme: AgentTheme = .standard
}

public extension View {
    func agentTheme(_ theme: AgentTheme) -> some View {
        environment(\.agentTheme, theme)
    }
}


// MARK: - Range clamping

extension ClosedRange where Bound == Int {
    /// `value`, brought inside the range.
    func clamping(_ value: Int) -> Int {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
