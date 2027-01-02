import MiniChatCore
import SwiftUI

struct QuestionCard: View {
    let request: ConversationQuestion
    let responding: Bool
    let submit: ([String: String]) -> Void
    @StateObject private var inputs = Answers()

    private final class Answers: ObservableObject {
        @Published var selections: [String: Int] = [:]
        @Published var written: [String: String] = [:]
    }

    private var answers: [String: String] {
        request.prompts.reduce(into: [:]) { result, prompt in
            if let index = inputs.selections[prompt.id], prompt.options.indices.contains(index) {
                result[prompt.id] = prompt.options[index].label
            } else if prompt.options.isEmpty || (prompt.allowsOther && inputs.selections[prompt.id] == -1) {
                result[prompt.id] = inputs.written[prompt.id]
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Codex 等待你的回答", systemImage: "questionmark.bubble")
                .font(.subheadline.weight(.semibold))
            ForEach(request.prompts) { prompt in
                VStack(alignment: .leading, spacing: 5) {
                    if !prompt.header.isEmpty { Text(prompt.header).font(.caption.weight(.semibold)) }
                    Text(prompt.question).font(.callout).textSelection(.enabled)
                    if !prompt.options.isEmpty {
                        Picker("选择", selection: Binding(
                            get: { inputs.selections[prompt.id] ?? -2 },
                            set: { inputs.selections[prompt.id] = $0 }
                        )) {
                            Text("请选择").tag(-2)
                            ForEach(prompt.options.indices, id: \.self) { index in
                                Text(prompt.options[index].label).tag(index)
                            }
                            if prompt.allowsOther { Text("其他答案").tag(-1) }
                        }
                        .labelsHidden()
                        if let index = inputs.selections[prompt.id], prompt.options.indices.contains(index),
                           !prompt.options[index].description.isEmpty {
                            Text(prompt.options[index].description).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if prompt.options.isEmpty || inputs.selections[prompt.id] == -1 {
                        let value = Binding(get: { inputs.written[prompt.id, default: ""] }, set: { inputs.written[prompt.id] = $0 })
                        if prompt.secret { SecureField("回答", text: value) }
                        else { TextField("回答", text: value, axis: .vertical).lineLimit(1...4) }
                    }
                }
            }
            Button(responding ? "等待确认…" : "提交回答") { submit(answers) }
                .disabled(responding || request.response(answers) == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
    }
}
