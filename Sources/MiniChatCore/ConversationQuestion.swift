import Foundation

package struct ConversationQuestion: Identifiable {
    package struct Prompt: Identifiable {
        package let id: String
        package let header: String
        package let question: String
        package let options: [Option]
        package let allowsOther: Bool
        package let secret: Bool
    }

    package struct Option: Identifiable {
        package var id: String { label }
        package let label: String
        package let description: String
    }

    package let requestID: JSON
    package let threadID: String
    package let prompts: [Prompt]
    package var id: String { requestID.display }

    package init?(id: JSON, method: String, payload: JSON) {
        guard method == "item/tool/requestUserInput", let thread = payload["threadId"].string,
              let questions = payload["questions"].array, !questions.isEmpty else { return nil }
        let prompts = questions.compactMap { entry -> Prompt? in
            guard let id = entry["id"].string, let question = entry["question"].string else { return nil }
            let options = (entry["options"].array ?? []).compactMap { option -> Option? in
                guard let label = option["label"].string else { return nil }
                return Option(label: label, description: option["description"].string ?? "")
            }
            return Prompt(id: id, header: entry["header"].string ?? "", question: question, options: options,
                          allowsOther: entry["isOther"].bool == true, secret: entry["isSecret"].bool == true)
        }
        guard prompts.count == questions.count, Set(prompts.map(\.id)).count == prompts.count else { return nil }
        self.requestID = id
        self.threadID = thread
        self.prompts = prompts
    }

    package func response(_ answers: [String: String]) -> JSON? {
        var fields: [String: JSON] = [:]
        for prompt in prompts {
            guard let text = answers[prompt.id], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  prompt.options.isEmpty || prompt.allowsOther || prompt.options.contains(where: { $0.label == text })
            else { return nil }
            fields[prompt.id] = ["answers": [.string(text)]]
        }
        return ["answers": .object(fields)]
    }
}
