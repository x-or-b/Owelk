import Foundation

/// A model a service offers, as the desktop lists it (`AiService::listModels`): its name, and the reasoning efforts
/// it takes (none for a model without them).
struct AiModel: Codable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    var efforts: [String] = []
    var defaultEffort = ""

    /// Anthropic's and OpenAI's efforts, as the desktop names them.
    static func effortName(_ effort: String) -> String {
        ["minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra High", "max": "Max"][effort]
            ?? effort.capitalized
    }

    /// The name on the chat's model button, short enough for a narrow window ("Sonnet 5.5").
    var shortName: String { name.hasPrefix("Claude ") ? String(name.dropFirst(7)) : name }

    static let levels = ["low", "medium", "high", "xhigh", "max"]
    /// Anthropic's current models; the first is the default. Haiku has no effort levels.
    static let claude = [
        AiModel(id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: levels, defaultEffort: "medium"),
        AiModel(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", efforts: levels, defaultEffort: "medium"),
        AiModel(id: "claude-haiku-5-5", name: "Claude Haiku 5.5"),
        AiModel(id: "claude-fable-5-1", name: "Claude Fable 5.1", efforts: levels, defaultEffort: "medium"),
    ]
}

/// The models each service offers, for choosing in the chat: Anthropic's current ones (the desktop's list), the
/// OpenAI account's own (asked of OpenAI with the key, chat models only, newest first, kept for the next time), and
/// Apple's model on this iPad.
@MainActor
final class AiModels: ObservableObject {
    static let shared = AiModels()

    @Published private(set) var lists: [AiService: [AiModel]] = [:]
    @Published private(set) var loading: Set<AiService> = []
    /// Why a service's list could not be had (its last list, if any, is still shown).
    @Published private(set) var failures: [AiService: String] = [:]

    func models(for service: AiService) -> [AiModel] {
        switch service {
        case .apple: [AiModel(id: AppleModel.id, name: "Apple Intelligence")]
        case .claude: AiModel.claude
        case .openai: lists[.openai] ?? Self.kept(.openai)
        }
    }

    /// A model's details: from the list, or (a model no longer listed, or not yet loaded) as the desktop treats it.
    func model(_ id: String, of service: AiService) -> AiModel {
        models(for: service).first { $0.id == id } ?? Self.guessed(id, service: service)
    }

    /// The service's list asked again (OpenAI's, with its key); the others are fixed.
    func load(_ service: AiService) async {
        guard service == .openai, !loading.contains(service) else { return }
        let key = AiSettings.key(for: service)
        guard !key.isEmpty else { return }
        loading.insert(service)
        defer { loading.remove(service) }
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, timeoutInterval: 10)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                failures[service] = status == 401 ? "OpenAI refused the key." : "OpenAI did not list its models (\(status))."
                return
            }
            let models = Self.openAi(data)
            lists[service] = models
            failures[service] = nil
            UserDefaults.standard.set(try? JSONEncoder().encode(models), forKey: "ai.models." + service.rawValue)
        } catch {
            failures[service] = "Cannot reach OpenAI: \(error.localizedDescription)"
        }
    }

    /// The chat models in OpenAI's list, newest first, as the desktop keeps them: embeddings, audio, image and
    /// moderation models cannot answer here.
    nonisolated static func openAi(_ data: Data) -> [AiModel] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["data"] as? [[String: Any]] else { return [] }
        let other = try! NSRegularExpression(pattern: "embed|whisper|tts|audio|dall-e|image|moderation|realtime|transcribe|search")
        let ids = entries.compactMap { $0["id"] as? String }.filter { id in
            !id.isEmpty && (id.hasPrefix("gpt") || id.hasPrefix("o"))
                && other.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) == nil
        }
        return Set(ids).sorted(by: >).map { guessed($0, service: .openai) }
    }

    /// OpenAI's reasoning models take an effort; any Claude model not in the list is taken as the newest are.
    nonisolated static func guessed(_ id: String, service: AiService) -> AiModel {
        switch service {
        case .openai:
            let reasoning = id.hasPrefix("gpt-5") || id.hasPrefix("gpt-6") || id.hasPrefix("o")
            return AiModel(id: id, name: id, efforts: reasoning ? ["low", "medium", "high"] : [],
                           defaultEffort: reasoning ? "medium" : "")
        case .claude:
            let levels = id.hasPrefix("claude-opus-5") || id.hasPrefix("claude-sonnet-5") || id.hasPrefix("claude-fable")
            return AiModel(id: id, name: id, efforts: levels ? AiModel.levels : [], defaultEffort: levels ? "medium" : "")
        case .apple:
            return AiModel(id: id, name: "Apple Intelligence")
        }
    }

    private static func kept(_ service: AiService) -> [AiModel] {
        guard let data = UserDefaults.standard.data(forKey: "ai.models." + service.rawValue) else { return [] }
        return (try? JSONDecoder().decode([AiModel].self, from: data)) ?? []
    }
}
