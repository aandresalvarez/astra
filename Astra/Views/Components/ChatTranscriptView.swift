import SwiftUI

enum ChatTranscriptRole {
    case user
    case assistant
    case status
}

enum ChatTranscriptUserBubbleStyle {
    case workspace
    case task

    var fill: Color {
        switch self {
        case .workspace:
            Stanford.sky.opacity(0.055)
        case .task:
            Color.primary.opacity(0.028)
        }
    }

    var stroke: Color {
        switch self {
        case .workspace:
            Stanford.sky.opacity(Stanford.strokeRest)
        case .task:
            Stanford.borderSubtle
        }
    }
}

struct ChatTranscriptUserBubble: View {
    let text: Text
    let timestamp: Date?
    let style: ChatTranscriptUserBubbleStyle
    /// The message as typed. When given, a copy button shows beside the
    /// bubble while the pointer is over the message's row, or while the
    /// keyboard is on the button.
    let copyText: String?
    @State private var isHovering = false

    /// The copy button's room is taken from the space beside the bubble, so
    /// the bubble is as wide with it as without.
    private static let oppositeSpacing: CGFloat = 120
    private static let copyButtonRoom: CGFloat = 26

    init(text: String, timestamp: Date? = nil, style: ChatTranscriptUserBubbleStyle) {
        self.text = Text(text)
        self.timestamp = timestamp
        self.style = style
        copyText = nil
    }

    init(
        attributedText: AttributedString,
        timestamp: Date? = nil,
        style: ChatTranscriptUserBubbleStyle,
        copyText: String? = nil
    ) {
        self.text = Text(attributedText)
        self.timestamp = timestamp
        self.style = style
        self.copyText = copyText
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Spacer(minLength: Self.oppositeSpacing - (copyText == nil ? 0 : Self.copyButtonRoom))
            if let copyText {
                ChatCopyButton(text: copyText, help: "Copy message", showsWhile: isHovering)
                    .frame(width: Self.copyButtonRoom - 10)
                    .padding(.bottom, 6)
            }
            VStack(alignment: .trailing, spacing: 4) {
                text
                    .font(Stanford.chatBody())
                    .lineSpacing(Stanford.chatBodyLineSpacing)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(style.fill)
                    .foregroundStyle(Stanford.readingText)
                    .tint(Stanford.link)
                    .clipShape(bubbleShape)
                    .overlay(bubbleShape.stroke(style.stroke, lineWidth: 1))
                    .textSelection(.enabled)

                if let timestamp {
                    Text(timestamp, style: .time)
                        .font(Stanford.chatMeta())
                        .foregroundStyle(Stanford.textTertiary)
                        .padding(.trailing, 4)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            if copyText != nil { isHovering = hovering }
        }
    }

    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 16,
            bottomLeadingRadius: 16,
            bottomTrailingRadius: 4,
            topTrailingRadius: 16
        )
    }
}

struct ChatTranscriptCompactBubble: View {
    let text: String
    let role: ChatTranscriptRole
    /// Behind a text that is not from the person, whose bubble is the one of a task.
    let background: Color
    var maxWidth: CGFloat = 404
    var minOppositeSpacing: CGFloat = 56

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let task = ChatTranscriptUserBubbleStyle.task
        HStack(spacing: 0) {
            if role == .user { Spacer(minLength: minOppositeSpacing) }
            Text(text)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.readingText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(role == .user ? task.fill : background, in: shape)
                .overlay { if role == .user { shape.stroke(task.stroke, lineWidth: 1) } }
                // Outside of the bubble, which is as wide as its text.
                .frame(maxWidth: maxWidth, alignment: role == .user ? .trailing : .leading)
            if role != .user { Spacer(minLength: minOppositeSpacing) }
        }
        .frame(maxWidth: .infinity, alignment: role == .user ? .trailing : .leading)
    }
}
