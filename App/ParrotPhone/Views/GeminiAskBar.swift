import ParrotCore
import SwiftUI

struct GeminiAskBar: View {
    @Bindable var conversation: GeminiConversation
    let height: CGFloat
    let isAtSearchHeight: Bool
    let canStart: Bool
    let canUndo: Bool
    let onFocus: () -> Void
    let onAsk: () -> Void
    let onStart: () -> Void
    let onUndo: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Circle()
                    .fill(ParrotPalette.accent)
                    .overlay {
                        GeminiSparkle().fill(.white)
                            .frame(width: height * 0.54, height: height * 0.54)
                    }
                    .frame(width: height, height: height)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Gemini")
                    .accessibilityIdentifier("assistant.circle")
                HStack(spacing: 9) {
                    TextField("Ask Gemini", text: $conversation.input,
                              prompt: Text("Ask Gemini").foregroundStyle(.secondary))
                        .focused($focused)
                        .submitLabel(.go)
                        .accessibilityIdentifier("assistant.field")
                        .onSubmit {
                            focused = false
                            onAsk()
                        }
                    if conversation.isThinking { GeminiThinkingDots() }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .modifier(PhoneSearchFieldBackground())
                .disabled(conversation.isThinking)
            }
            if let reply = conversation.reply { result(reply) }
        }
        .onChange(of: isAtSearchHeight) { _, expanded in
            if !expanded { focused = false }
        }
        .onChange(of: focused) { _, active in
            if active { onFocus() }
        }
    }

    private func result(_ reply: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(reply).lineLimit(1)
                    .accessibilityLabel(reply)
                Spacer(minLength: 4)
                Button("Dismiss Gemini result", systemImage: "xmark") { conversation.dismissResult() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
            if !conversation.steps.isEmpty {
                ViewThatFits(in: .vertical) {
                    steps
                    ScrollView { steps }.frame(maxHeight: 110)
                }
                .frame(maxHeight: 110)
                Button("Start", action: onStart)
                    .buttonStyle(.borderedProminent)
                    .tint(ParrotPalette.accent)
                    .disabled(!canStart)
            }
            if !conversation.changes.isEmpty {
                HStack {
                    Text(conversation.changeSummary).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Undo", action: onUndo)
                        .buttonStyle(.borderless)
                        .disabled(!canUndo)
                }
            }
            if let issue = conversation.startIssue {
                Text(issue).foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(conversation.steps.indices, id: \.self) { index in
                let step = conversation.steps[index]
                if case .route = step.setup {
                    Text("\(index + 1). \(step.setup.title) · Est. \(step.minutes) min, ends on arrival")
                } else {
                    Text("\(index + 1). \(step.setup.title) · \(step.minutes) min")
                }
            }
        }
    }
}

private struct GeminiSparkle: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.midY), control: center)
            path.addQuadCurve(to: CGPoint(x: rect.midX, y: rect.maxY), control: center)
            path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.midY), control: center)
            path.addQuadCurve(to: CGPoint(x: rect.midX, y: rect.minY), control: center)
            path.closeSubpath()
        }
    }
}

private struct GeminiThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            HStack(spacing: 3) {
                ForEach(0..<3) { index in
                    let phase = context.date.timeIntervalSinceReferenceDate * 1.4 - Double(index) * 0.18
                    Circle()
                        .fill(.secondary)
                        .frame(width: 4, height: 4)
                        .offset(y: reduceMotion ? 0 : -4 * max(0, sin(phase * 2 * .pi)))
                }
            }
            .padding(.vertical, 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Gemini is thinking")
        .accessibilityIdentifier("assistant.thinking")
    }
}
