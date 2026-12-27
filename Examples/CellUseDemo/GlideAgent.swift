import SkydiveLocalization
import Foundation
import CellUse

enum GlideCommand {
    static func local(_ command: String) -> PhoneAction? {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = raw.lowercased().trimmingCharacters(in: .punctuationCharacters)
        switch words {
        case "scroll down", "scroll up":
            let start = words == "scroll down" ? 0.73 : 0.32
            return .swipe(fromX: 0.5, fromY: start, toX: 0.5, toY: 1.05-start, duration: 0.5)
        default:
            guard raw.lowercased().hasPrefix("type ") else { return nil }
            let action = PhoneAction.typeText(String(raw.dropFirst(5)))
            return action.inputValidationError == nil ? action : nil
        }
    }
}

actor GlideAgent: PhoneAgent {
    let key: String
    let goal: String
    let update: @Sendable (String) async -> Void
    private var history = [String]()
    init(key: String, goal: String, update: @escaping @Sendable (String) async -> Void) {
        self.key = key
        self.goal = goal
        self.update = update
    }

    struct Reply: Decodable {
        let action: String
        let x, y: Double?
        let text: String?
        func validated() throws -> PhoneAction {
            let result: PhoneAction
            switch action {
            case "tap":
                guard let x, let y, x.isFinite, y.isFinite else { throw Failure.invalid }
                result = .tap(x: min(max(x, 0), 0.999), y: min(max(y, 0), 0.999))
            case "type": result = .typeText(text ?? "")
            case "scroll_down": return GlideCommand.local("scroll down")!
            case "scroll_up": return GlideCommand.local("scroll up")!
            case "finish": return .finish
            default: throw Failure.invalid
            }
            guard result.inputValidationError == nil else { throw Failure.invalid }
            return result
        }
    }
    enum Failure: Error { case invalid, http(Int) }

    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        do {
            guard observation.acceptedInputCount < 100 else {
                await update(String(localized: "Action limit reached. Check the result.", bundle: .skydive, locale: .skydive))
                return PhoneDecision(observation: observation, action: .finish)
            }
            let prompt = """
            Operate a portrait iPhone to complete the user's request. Follow the user's instructions
            directly, including sending messages, submitting forms, placing orders, deleting, tapping Allow/OK,
            changing permissions or settings when asked. Finish when the task is done or impossible.
            Return one JSON object. Choose one of
            {"action":"tap","x":0.5,"y":0.5} using normalized coordinates from top left,
            {"action":"type","text":"any Chinese or English text"} in a focused field,
            {"action":"scroll_down"}, {"action":"scroll_up"}, {"action":"finish"}.
            Previously executed in order: \(history)
            """
            let content: [[String: String]] = [
                ["type":"input_text","text":goal],
                ["type":"input_image","image_url":"data:image/png;base64," + observation.screenshotPNG.base64EncodedString()]
            ]
            let body: [String: Any] = ["model":"gpt-4.1-mini","store":false,"instructions":prompt,
                "input":[["role":"user","content":content]],"text":["format":["type":"json_object"]]]
            var request = URLRequest(url: URL(string:"https://api.openai.com/v1/responses")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 9
            request.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
                throw Failure.http((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            guard let root = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  root["status"] as? String == "completed",
                  let output = root["output"] as? [[String:Any]],
                  let message = output.first(where: { $0["type"] as? String == "message" }),
                  let parts = message["content"] as? [[String:Any]],
                  let json = parts.first?["text"] as? String else { throw Failure.invalid }
            let action = try JSONDecoder().decode(Reply.self, from: Data(json.utf8)).validated()
            history.append(json)
            if action == .finish {
                await update(String(localized: "Model stopped. Check the result.", bundle: .skydive, locale: .skydive))
            } else {
                let label: String = switch action {
                case .tap: String(localized: "Tap", bundle: .skydive, locale: .skydive)
                case .multiTap: String(localized: "Multi-tap", bundle: .skydive, locale: .skydive)
                case .longPress: String(localized: "Long press", bundle: .skydive, locale: .skydive)
                case .swipe: String(localized: "Swipe", bundle: .skydive, locale: .skydive)
                case .typeText: String(localized: "Type text", bundle: .skydive, locale: .skydive)
                case .key: String(localized: "Key press", bundle: .skydive, locale: .skydive)
                case .shortcut: String(localized: "Shortcut", bundle: .skydive, locale: .skydive)
                case .button: String(localized: "Hardware button", bundle: .skydive, locale: .skydive)
                case .wait: String(localized: "Wait", bundle: .skydive, locale: .skydive)
                case .finish: String(localized: "Finish", bundle: .skydive, locale: .skydive)
                }
                await update(String(localized: "Requested \(label)", bundle: .skydive, locale: .skydive))
            }
            return PhoneDecision(observation: observation, action: action)
        } catch {
            if case Failure.http(let code) = error { await update(String(localized: "API error \(code). Check key and billing.", bundle: .skydive, locale: .skydive)) }
            else { await update(String(localized: "Vision stopped. Check the connection or try a simpler task.", bundle: .skydive, locale: .skydive)) }
            throw error
        }
    }
}

import Vision

struct LabelAgent: PhoneAgent {
    let target: String
    static func label(_ command: String) -> String? {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("tap ") else { return nil }
        let name = raw.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        return name.isEmpty ? nil : name
    }

    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        if observation.acceptedInputCount > 0 { return PhoneDecision(observation: observation, action: .finish) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: observation.screenshotPNG, options: [:]).perform([request])
        try Task.checkCancellation()
        let matches = (request.results ?? []).filter { item in
            guard let candidate = item.topCandidates(1).first else { return false }
            return candidate.confidence >= 0.75 && candidate.string.lowercased() == target
        }
        guard matches.count == 1, let box = matches.first?.boundingBox else {
            return PhoneDecision(observation: observation, action: .finish)
        }
        return PhoneDecision(observation: observation, action: .tap(x: box.midX, y: 1 - box.midY))
    }
}
