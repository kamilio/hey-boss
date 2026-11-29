import SwiftUI

struct AgentRequestView: View {
    let request: AgentRequest
    @Bindable var model: ConversationModel
    private var answers: [String: String] { model.agentAnswers[request.id] ?? [:] }
    @State private var contentHeight: CGFloat = 100
    private var waiting: Bool { model.pending.contains("request:\(request.id)") }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title).font(.system(size: 13, weight: .medium))
            if request.kind != "approval" || !request.detail.isEmpty {
                ScrollView {
                    contents.frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }.frame(height: min(160, max(1, contentHeight)))
            }
            HStack {
                Spacer()
                if request.kind == "approval" {
                    if request.canDecline { Button("Decline") { Task { await model.respond(to: request, allow: false) } } }
                    if request.canAllow { Button("Allow") { Task { await model.respond(to: request, allow: true) } } }
                    if !request.canAllow && !request.canDecline { Button("Stop generation") { Task { await model.stop() } } }
                } else {
                    if request.canCancel { Button("Decline") { Task { await model.respond(to: request) } } }
                    else { Button("Stop generation") { Task { await model.stop() } } }
                    if request.canAnswer {
                        Button("Continue") { Task { await model.respond(to: request, answers: answers) } }
                            .disabled(request.questions.contains { answers[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false })
                    }
                }
            }
        }.padding(12).background(Color(nsColor: CodeColor.canvas), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.1), lineWidth: 1))
            .disabled(waiting || model.opening).accessibilityIdentifier("agent-request-\(request.id)")
    }
    @ViewBuilder private var contents: some View {
        if request.kind == "approval" {
            Text(request.detail).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
        } else if request.canAnswer {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(request.questions) { question in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(question.text).font(.system(size: 13))
                        if !question.options.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                HStack { ForEach(question.options, id: \.self) { option in answerOption(option, question: question) } }
                                VStack(alignment: .leading) { ForEach(question.options, id: \.self) { option in answerOption(option, question: question) } }
                            }
                        }
                        TextField("Your answer", text: Binding(get: { answers[question.id] ?? "" }, set: { model.agentAnswers[request.id, default: [:]][question.id] = $0 })).textFieldStyle(.roundedBorder)
                    }
                }
            }
        } else {
            Text(request.canCancel ? "This request needs a form this client cannot collect. You can decline it and continue the conversation." : "This request is not supported by this client. Stop generation to dismiss it.").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
    private func answerOption(_ option: String, question: AgentQuestion) -> some View {
        Button(option) { model.agentAnswers[request.id, default: [:]][question.id] = option }.buttonStyle(.bordered).tint(answers[question.id] == option ? .accentColor : .secondary)
    }
}
