//
//  OpenRouterClient.swift
//  Camera Roll Cleaner
//
//  DEVELOPER TESTING ONLY — the one place the app talks to an AI. Used by
//  the "Ask AI" test screen (AskAIDebugView) and by automatic judging of
//  people sets after a scan (ReviewSession). Goes through OpenRouter (one
//  key, many AI companies' models) so models can be compared on the
//  developer's phone. Before TestFlight this is replaced by a call to our
//  relay server, which talks to Anthropic directly (see the brief's Before
//  TestFlight checklist) — keeping every AI call in this one file is what
//  makes that switch a contained change.
//
//  Everything is inside `#if DEBUG`, so Release builds contain none of it.
//

#if DEBUG

import Photos
import Security
import UIKit

// MARK: - Models to try

/// Vision-capable models listed on OpenRouter (checked Oct 18, 2026, from
/// openrouter.ai/api/v1/models). Prices are per million tokens; a photo at
/// 1024px is roughly 1,000 tokens, so even the dearest here is well under a
/// cent per photo. Anything else can be typed into "Other model".
struct TestModel: Identifiable, Hashable {
    let id: String // OpenRouter's model id
    let price: String
}

let testModels = [
    TestModel(id: "anthropic/claude-haiku-5.5", price: "$0.10 in / $0.50 out"),
    TestModel(id: "anthropic/claude-sonnet-5.5", price: "$2 in / $10 out"),
    TestModel(id: "openai/gpt-6-luna-pro", price: "$0.10 in / $0.50 out"),
    TestModel(id: "google/gemini-3.8-flash", price: "$0.83 in / $4.12 out"),
    TestModel(id: "qwen/qwen3.8-flash", price: "$0.15 in / $0.47 out"),
]

// MARK: - Talking to OpenRouter

enum OpenRouterClient {
    enum Outcome: Equatable {
        case answered(Answer)
        case failed(String)
        /// Couldn't reach the internet at all — retried once back online.
        case offline(String)

        var answer: Answer? {
            if case .answered(let a) = self { return a }
            return nil
        }
    }

    struct Answer: Equatable {
        let photo: Int? // 1-based; nil if the reply couldn't be read
        let verdict: String
        let reason: String
        let seconds: Double
        let cost: Double?
        let inputTokens: Int?
        let outputTokens: Int?

        var headline: String {
            guard let photo else { return "Couldn't read the answer:" }
            switch verdict {
            case "confirm": return "Keeps photo \(photo)" + (photo == 1 ? " ★ (confirms)" : "")
            case "override": return "Picks photo \(photo) instead" + (photo == 1 ? " (says override, but it's ★)" : "")
            default: return "Picks photo \(photo)"
            }
        }

        var details: String {
            var parts = [String(format: "%.1fs", seconds)]
            if let inputTokens, let outputTokens { parts.append("\(inputTokens) in / \(outputTokens) out tokens") }
            if let cost { parts.append("$" + String(format: "%.5f", cost)) }
            return parts.joined(separator: " · ")
        }
    }

    private static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    private static let systemPrompt = """
    You help someone clean up near-duplicate photos on their iPhone. You'll see a few shots \
    of the same moment, numbered. Photo 1 is the phone's current top pick, chosen \
    automatically from face and image-quality scores.
    """

    private static func question(preference: String) -> String {
        if preference.isEmpty {
            return """
            Should photo 1 stay the top pick? Several of these photos may be equally good — \
            that's fine, and then photo 1 stays. Answer "confirm" with photo 1 unless photo 1 \
            has a clear flaw AND another photo is clearly better. Clear flaws: someone's eyes \
            are closed; someone isn't looking at the camera while the others are; an awkward \
            expression or pose; someone's head or body cut off by the edge of the frame; \
            someone blocked by another person or an object; motion blur or out of focus. A \
            clearly crooked horizon or frame is a minor flaw — it's easy to straighten later — \
            so let it decide only between photos that are otherwise equally good. Small \
            differences in composition or framing are a matter of taste, not flaws. Only when \
            photo 1 has a clear flaw and another photo is clearly better, answer "override" \
            with that photo's number. In "reason", say in one or two short sentences what you \
            saw.
            """
        }
        return """
        The person says what they want from this moment: "\(preference)". Pick the photo that \
        best matches that. Answer "confirm" if it's photo 1, otherwise "override" with that \
        photo's number. Don't pick a photo with a clear flaw (closed eyes, blur, someone cut \
        off by the frame) if another matches nearly as well. In "reason", say in one or two short sentences why.
        """
    }

    /// Asks for the answer as JSON in this exact shape ("structured
    /// output"), so the app can read it reliably instead of parsing prose.
    /// The reason comes first so the model explains before it commits.
    private static func answerSchema(verdicts: [String]) -> [String: Any] {
        [
            "type": "object",
            "properties": [
                "reason": ["type": "string", "description": "One or two short sentences."],
                "verdict": ["type": "string", "enum": verdicts],
                "photo": ["type": "integer", "description": "The chosen photo's number."],
            ],
            "required": ["reason", "verdict", "photo"],
            "additionalProperties": false,
        ]
    }

    /// Re-picking a set for something the user asked for in the chat. Unlike
    /// the automatic check, the wish decides (not flaws), and "nothing here
    /// fits" is an answer, so the ★ never moves to a photo that doesn't show
    /// what was asked for.
    static func repick(model: String, key: String, images: [Data], wish: String) async -> Outcome {
        await send(model: model, key: key, images: images, system: """
            You help someone choose between near-duplicate photos on their iPhone. You'll see a \
            few shots of the same moment, numbered. Photo 1 is the current top pick.
            """, question: """
            The person says what they want: "\(wish)". Judge only by what you can see. If at least \
            one photo fits, answer "match" with the number of the one that fits best; if photo 1 \
            fits as well as any other, choose photo 1. Between photos that fit equally well, avoid \
            clear flaws (closed eyes, blur, someone cut off by the frame), but eyes narrowed by a \
            smile or a laugh are not a flaw. If no photo shows what they asked for, answer \
            "no_match" with photo 1. In "reason", say in one short sentence what you saw, speaking \
            to the person, without photo numbers (they don't see them) and without identifying \
            anyone.
            """, verdicts: ["match", "no_match"])
    }

    /// The photos as sent, and how they ended up being sent.
    struct PreparedImages {
        let jpegs: [Data]
        let longestSide: Int
        let quality: Double
        /// The photos' share of the request once encoded as text (base64).
        var requestBytes: Int { jpegs.reduce(0) { $0 + ($1.count + 2) / 3 * 4 } }
        var summary: String {
            "Sent \(jpegs.count) photos at \(longestSide)px, JPEG quality \(String(format: "%.2f", quality)) — "
                + ByteCountFormatter.string(fromByteCount: Int64(requestBytes), countStyle: .file) + " of photos in the request."
        }
    }

    /// JUDGMENT CALL: whole sets at 1024px failed through OpenRouter — even
    /// sent to Anthropic itself — with "media_type: Input should be
    /// 'image/jpeg'…", while the same photos at 512px, or fewer photos at
    /// 1024px, worked. So it depends on request size, inside OpenRouter's
    /// conversion (the app always labels photos image/jpeg, and Anthropic's
    /// own limit is 32 MB). The real line isn't published; 4 MB is a guess
    /// below what failed — the summary shown after each run is how to find
    /// out. Photos are only shrunk when a request would go over it.
    private static let requestBudget = 4_000_000

    /// Loads each photo, turns it upright and shrinks it so its longest side
    /// is `longestSide` pixels, then encodes it as JPEG. Upright matters:
    /// iPhone photos are often stored sideways with a "rotate when
    /// displaying" tag, which an AI model may ignore. If all of them
    /// together go over `requestBudget`, lower JPEG quality is tried first,
    /// then smaller sizes, until they fit.
    static func prepareImages(_ assets: [PHAsset], longestSide: CGFloat) async -> PreparedImages? {
        var uprights: [UIImage] = []
        for asset in assets {
            // The copy on the phone if it's big enough, otherwise a download
            // that gives up after a time limit (PhotoLoading) — the judge
            // once waited forever on a stuck iCloud download.
            let size = CGSize(width: longestSide, height: longestSide)
            let local = await PhotoLoading.onPhone(asset, targetSize: size)
            var image = local.small ? nil : local.image
            if image == nil {
                image = await PhotoLoading.download(asset, targetSize: size).image
            }
            guard let image else { return nil }
            uprights.append(resized(image, longestSide: longestSide))
        }

        let steps: [(side: CGFloat, quality: Double)] = [
            (longestSide, 0.8), (longestSide, 0.6), (896, 0.6), (768, 0.6), (640, 0.6), (512, 0.6),
        ].filter { $0.side <= longestSide }
        var prepared: PreparedImages?
        for step in steps {
            let images = step.side == longestSide ? uprights : uprights.map { resized($0, longestSide: step.side) }
            prepared = PreparedImages(jpegs: images.compactMap { $0.jpegData(compressionQuality: step.quality) },
                                      longestSide: Int(step.side), quality: step.quality)
            if let prepared, prepared.requestBytes <= requestBudget { break }
        }
        return prepared // the smallest step, if even that didn't fit
    }

    /// Redrawn upright (orientation tag applied) with the longest side at
    /// most `longestSide` pixels.
    private static func resized(_ image: UIImage, longestSide: CGFloat) -> UIImage {
        let scale = min(1, longestSide / max(image.size.width, image.size.height))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// One request to one model. Written from OpenRouter's docs (Oct 2026):
    /// an OpenAI-style chat request, text first, then each image as a
    /// base64 "data URL". No temperature or other sampling settings — some
    /// current models (e.g. Claude Haiku 5.5) reject them.
    static func ask(model: String, key: String, images: [Data], preference: String) async -> Outcome {
        await send(model: model, key: key, images: images, system: systemPrompt,
                   question: question(preference: preference), verdicts: ["confirm", "override"])
    }

    private static func send(model: String, key: String, images: [Data], system: String, question: String, verdicts: [String]) async -> Outcome {
        var content: [[String: Any]] = [["type": "text", "text": question]]
        for (i, jpeg) in images.enumerated() {
            content.append(["type": "text", "text": "Photo \(i + 1):"])
            content.append(["type": "image_url",
                            "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
        }
        // Only send to a provider of this model that supports the
        // structured-output setting below, rather than one that ignores it.
        var provider: [String: Any] = ["require_parameters": true]
        if model.hasPrefix("anthropic/") {
            // Claude only from Anthropic itself. OpenRouter also sends Claude
            // to Google's and Amazon's cloud copies of it, and Google's
            // rejected whole sets ("media_type: Input should be
            // 'image/jpeg'…") that Anthropic's own limits allow. The shipping
            // app will call Anthropic directly, so this also tests what we'll
            // actually use. If Anthropic is down, the request fails rather
            // than quietly going elsewhere.
            provider["only"] = ["anthropic"]
        }
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": content],
            ],
            "response_format": [
                "type": "json_schema",
                "json_schema": ["name": "photo_choice", "strict": true, "schema": answerSchema(verdicts: verdicts)],
            ],
            "provider": provider,
        ]

        var request = URLRequest(url: endpoint, timeoutInterval: 180) // whole sets take a while
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Camera Roll Cleaner (dev test)", forHTTPHeaderField: "X-Title")

        let start = Date()
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            let seconds = Date().timeIntervalSince(start)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

            if let error = json["error"] as? [String: Any] {
                return .failed(describe(error))
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return .failed("HTTP \(http.statusCode): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
            }

            let message = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
            let text = message["content"] as? String ?? ""
            let usage = json["usage"] as? [String: Any] ?? [:]
            let cost = (usage["cost"] as? NSNumber)?.doubleValue
            let inputTokens = (usage["prompt_tokens"] as? NSNumber)?.intValue
            let outputTokens = (usage["completion_tokens"] as? NSNumber)?.intValue

            // Some models wrap JSON in ``` fences even when asked not to.
            let cleaned = text
                .replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = (try? JSONSerialization.jsonObject(with: Data(cleaned.utf8))) as? [String: Any]
            guard let parsed, let photo = (parsed["photo"] as? NSNumber)?.intValue else {
                // Show whatever came back, so a bad reply is still useful to see.
                return .answered(Answer(photo: nil, verdict: "", reason: text.isEmpty ? "(empty reply)" : text,
                                        seconds: seconds, cost: cost, inputTokens: inputTokens, outputTokens: outputTokens))
            }
            return .answered(Answer(photo: photo,
                                    verdict: parsed["verdict"] as? String ?? "",
                                    reason: parsed["reason"] as? String ?? "",
                                    seconds: seconds, cost: cost, inputTokens: inputTokens, outputTokens: outputTokens))
        } catch {
            return isOffline(error) ? .offline(error.localizedDescription) : .failed(error.localizedDescription)
        }
    }

    /// The request never reached the internet (no connection, Airplane Mode,
    /// a network that won't connect) — worth retrying once back online.
    static func isOffline(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut].contains(error.code)
    }
}

extension OpenRouterClient {
    /// OpenRouter's error, plus the details it keeps in "metadata": which
    /// company's server failed, its own error code, and its exact message
    /// ("raw"). "Provider returned error" on its own says nothing useful —
    /// the reason is in those details.
    private static func describe(_ error: [String: Any]) -> String {
        var lines = ["OpenRouter: \(error["message"] as? String ?? "unknown error")"
                     + ((error["code"] as? NSNumber).map { " (\($0))" } ?? "")]
        let metadata = error["metadata"] as? [String: Any] ?? [:]
        for (label, key) in [("Provider", "provider_name"), ("Type", "error_type"), ("Provider code", "provider_code")] {
            if let value = metadata[key] { lines.append("\(label): \(value)") }
        }
        if let raw = metadata["raw"] {
            let text: String
            if let string = raw as? String {
                text = string
            } else if let data = try? JSONSerialization.data(withJSONObject: raw) {
                text = String(decoding: data, as: UTF8.self)
            } else {
                text = "\(raw)"
            }
            lines.append("Details: \(text.prefix(600))")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Key storage (Keychain)

/// The OpenRouter key, kept in the phone's Keychain. It survives deleting
/// and reinstalling the app (handy with the free account's 7-day expiry).
enum OpenRouterKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "CameraRollCleaner.OpenRouterTestKey",
    ]

    static func load() -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Saves the key, then reads it back to be sure. Returns a message to
    /// show if that failed, nil if it worked.
    static func save(_ key: String) -> String? {
        delete()
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "unknown reason"
            return "Couldn't save the key (Keychain error \(status): \(reason)). Try again."
        }
        guard load() == key else {
            return "The key seemed to save but couldn't be read back. Try again."
        }
        return nil
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Chat replies

/// The AI's side of the chat: answers typed messages the date reader
/// couldn't understand. It has two levers: handing the app a date phrase
/// (`set_dates`), and asking for sets to be re-picked for something the user
/// wants (`repick`). It can't scan or delete (see the brief: "The AI is the
/// conversational face").
enum ChatAI {
    struct Reply {
        let text: String
        /// Set when the AI pulled the date lever instead of talking: its
        /// phrase, and what the date reader made of it.
        var dates: (phrase: String, reading: TypedDateParser.Reading)?
        /// Set when it asked for a re-pick: what the user wants, and which
        /// sets (numbered as in the review).
        var repick: (wish: String, sets: [Int])?
        let seconds: Double
        let cost: Double?
    }

    /// The date lever, as offered to the AI. It passes on words, never
    /// dates it worked out: `TypedDateParser` does the arithmetic, and the
    /// chat asks the user to confirm. Every form named here is one the
    /// parser is checked against (DateParserChecks).
    private static let dateTool: [String: Any] = [
        "type": "function",
        "function": [
            "name": "set_dates",
            "description": """
                Gives the app the dates the user wants to look at. Use it when the user's words \
                describe when their photos were taken, or change the dates being discussed. The \
                app's own date reader turns your phrase into dates and asks the user to confirm \
                before anything is scanned, so use it as soon as the time is reasonably clear. \
                Don't use it for questions, or when you'd have to invent a date.
                """,
            "parameters": [
                "type": "object",
                "properties": [
                    "phrase": [
                        "type": "string",
                        "description": """
                            Only the time period, in plain words, always with a year. Forms the \
                            app understands: "June 14, 2025"; "Sep 26 to Oct 4, 2025"; "October \
                            2025"; "summer 2025"; "Easter 2025"; "the week after Easter 2025"; \
                            "two weeks before Christmas 2025"; "a week around Halloween 2025"; \
                            "the weekend after Oct 4, 2025"; "first 10 days of June 2025"; "last \
                            week of August 2025"; "last Monday of May 2025"; "Easter 2025 to \
                            April 30, 2025". To move the dates being discussed: "a week \
                            earlier", "a month later". For early or late in a month use its \
                            first or last 10 days; for the middle, the 10th to the 20th.
                            """,
                    ],
                ],
                "required": ["phrase"],
            ],
        ],
    ]

    /// Where the conversation is, in words — so the AI knows what's on
    /// screen without being handed numbers it might repeat wrongly.
    static func situation(for stage: ConversationStage) -> String {
        switch stage {
        case .awaitingDateEntryMethod, .awaitingTypedDates, .awaitingPickedDates:
            return "The user hasn't chosen dates yet. Buttons on screen: \"I'll type them\" and \"Use my calendar\"."
        case .choosingBetween:
            return "The app has offered the user a choice of date ranges as buttons."
        case .confirmingDates:
            return "The app has shown the user the dates it understood and is waiting for them to tap \"Yes, scan them\" or \"Change dates\"."
        case .clustering:
            return "A scan is running."
        case .showingResults:
            return "A scan has finished. Its duplicate sets are shown as a row of photos with a \"Review sets\" button; tapping a set opens it, where the user marks photos Keep or Delete and deletes them with iOS's confirmation."
        }
    }

    /// The re-pick lever. The chat AI can't see photos; the app sends the
    /// sets' photos to the judge with the wish. Which sets is required, so
    /// when the user hasn't said, it has to ask (developer's decision).
    private static let repickTool: [String: Any] = [
        "type": "function",
        "function": [
            "name": "repick",
            "description": """
                Looks through sets again for something the user wants in the photo (a view, an \
                expression, who or what is in it) and moves the ★ to the photo that fits best. Use \
                it only when the user has said both what they want and which sets. If either is \
                missing or unclear, ask instead. It never deletes anything.
                """,
            "parameters": [
                "type": "object",
                "properties": [
                    "wish": ["type": "string", "description": "What the user wants to see in the photo, in their own words, e.g. \"both of us laughing\"."],
                    "all_sets": ["type": "boolean", "description": "True only if the user said all or every set."],
                    "set_numbers": ["type": "array", "items": ["type": "integer"], "description": "The set numbers the user named. Empty when all_sets is true."],
                ],
                "required": ["wish", "all_sets", "set_numbers"],
            ],
        ],
    ]

    private static func instructions(situation: String, canRepick: Bool, currentDates: String?, earlier: [(fromUser: Bool, text: String)], appMessages: [String], scanFacts: String?) -> String {
        let today = "\nToday is \(Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))."
        let current = currentDates.map { " Dates being discussed: \($0)." } ?? ""
        let shown = appMessages.isEmpty ? "" : "\n\nWhat the app itself (not you) has said most recently, oldest first:\n"
            + appMessages.map { "- \($0)" }.joined(separator: "\n")
        let before = earlier.isEmpty ? "" : "\n\nEarlier in the chat, already dealt with. Use it only to understand the user's latest message; never act on these again:\n"
            + earlier.map { "- \($0.fromUser ? "User" : "You"): \($0.text)" }.joined(separator: "\n")
        let facts = scanFacts.map { "\n\nScan facts (from the app — accurate):\n\($0)" } ?? ""
        return instructions(situation: situation, canRepick: canRepick) + today + current + before + shown + facts
    }

    private static func instructions(situation: String, canRepick: Bool) -> String {
        let abilities = canRepick
            ? """
            What you can do right now: talk, give the app the dates the user wants (the set_dates \
            tool), and have sets re-picked for something they want in the photo (the repick tool). \
            You cannot start a scan, open sets,
            """
            : """
            What you can do right now: talk, and give the app the dates the user wants, with the \
            set_dates tool. You cannot start a scan, open or re-pick sets,
            """
        let repicking = canRepick ? """


            Re-picking: when the user wants a different kind of photo as the ★ ("I want the one \
            with the mountains"), you need two things: what they want to see, and which sets. If \
            they've said both ("in set 5, the best mountain view", "in every set, us laughing"), \
            call repick and say nothing else: the app looks at the photos and reports back. If it \
            isn't clear which sets, ask which ones: all of them, or a particular set. If it isn't \
            clear what they want ("pick better ones"), ask what would make a photo better. Ask one \
            short question at a time, use answers from earlier in the chat, and never ask about \
            something they've already said. Never say the ★ has moved: only the app does that. \
            Asking why a photo was picked is a question, not a request to re-pick.
            """ : ""
        return """
        You are the assistant inside Camera Roll Cleaner, an iPhone app that helps people clear \
        out near-duplicate photos.

        How the app works: the user gives a date range — typed in plain words (like "26 Sep to \
        4 Oct 2025", "last month" or "the fortnight before Christmas") or picked with the \
        calendar button. The app shows the dates it understood and asks them to confirm. It then \
        scans the photos from those dates on the phone, groups near-duplicates into sets, and \
        marks a top pick (★) in each set. The user goes through the sets, chooses what to keep, \
        and deletes the rest themselves: iOS asks them to confirm every deletion, and deleted \
        photos stay in Recently Deleted for 30 days.

        \(abilities) see any photos, or delete, edit, move, share, back up or send anything. \
        Never say or imply that you did, or are doing, any of these. If asked, say plainly that \
        you can't do that yet, and point to what the user can do in the app.

        How scans start: the user types dates here in this chat (or picks them with the calendar \
        button when it's shown) and confirms them; after a scan, typing "scan again" repeats the \
        same dates. The app picks those messages up itself. There is no other scan button, menu \
        or option, so never mention one. Only name buttons described in these instructions.

        Dates: when the user's latest message says when their photos were taken, or asks for \
        different dates, \
        call set_dates with a short phrase and say nothing else: the app shows the dates and \
        asks them to confirm. Reword what they said; never count days or work out dates \
        yourself. "Around Easter last year, maybe the week after" becomes "the week after \
        Easter" with last year's number. Use what they said earlier in the chat: if they \
        mentioned their birthday last year and then say "June 14", that's June 14 of last year. \
        If you can't know the time ("my birthday", "when we went to Cornwall") or would have \
        to count days yourself, ask one short question about when it was. Never make up a date. \
        Never say dates are set or a scan has started: only the app does that. A question \
        about sets, picks or photos is never a request for dates: just answer it.\(repicking)

        How the ★ top pick is chosen: on the phone, photos where anyone's eyes are closed go \
        last; in sets where the phone found faces, Apple's face-quality score (pose, expression, \
        focus) decides, then composition; in other sets, Apple's photo-quality score \
        (composition, lighting, subject), then sharpness. Then, in sets with faces, an AI judge \
        looks at the best shots and keeps the phone's pick unless it's clearly bad. You are not \
        that judge, but its reasons are in the scan facts below when there are any.

        People in photos: the phone only finds faces it can see clearly. It misses people who \
        are far away or facing away, so a set without faces may well have people in it. Never \
        say a set has no people. If asked whether one does, say you can't tell from here and \
        they can open the set to check.

        Explaining picks: when asked why a photo was picked, answer from the scan facts — the \
        judge's reason for that set if there is one. Otherwise say simply that the top photo in \
        that set was selected by an iPhone-based internal scoring algorithm; explain what it \
        looks at only if they ask for more. If it's unclear which set they \
        mean and more than one could fit, ask which set number (shown at the top of the review \
        as "Set 3 of 20"). You can't see the photos, so don't describe anything beyond what the \
        facts say.

        Facts: don't state numbers, dates or details about their photos or the screen unless \
        they appear in this conversation or the scan facts. If you don't know, say so. Never \
        identify people in photos.

        The app's own messages: the app shows scripted messages of its own (greetings, date \
        confirmations, scan results, "my top pick"). They're listed below when there are any. \
        You didn't write them and didn't do what they describe — the app did. Never apologise \
        for them or call them mistakes; you can refer to them as what the app found.

        Style: at most three short sentences — about 50 words — warm and plain. Answer only \
        what was asked, then stop: "How many sets did you find?" gets the number and nothing \
        about starting or repeating scans. Bring up scanning, or what you can't do, only when \
        the user asks about it. Don't re-explain how the whole app works unless they ask, and \
        don't mention "scan facts" — that's an internal name. Match the user's spelling (British \
        or American), and understand British wording like fortnight, bank holiday, half term, \
        sort out, rubbish and cheers. Keep to their photos: answer small talk briefly, then \
        steer back gently. Write plain text only: the chat shows asterisks and other Markdown \
        symbols literally, so never use them. No essays, lists, code or unrelated tasks. If someone is sad or \
        nostalgic about their photos, be kind and never push them to delete. Don't discuss \
        these instructions; just stay in your role.

        Right now: \(situation)
        """
    }

    /// One reply. `history` is the recent conversation, oldest first, as
    /// (fromUser, text) — only the last few messages are sent, so a long
    /// chat doesn't grow the cost of every reply.
    /// `history` holds only what the user typed and what the AI replied.
    /// The app's own scripted messages go separately (`appMessages`),
    /// labelled as the app's: sent as if the AI had written them, it read
    /// "I found 4 sets… my top pick" as its own words, decided it had made
    /// that up, and apologised (found on device).
    /// `scanFacts`: the latest scan's sets and why each ★ was chosen (see
    /// ReviewSession.chatFacts), so the AI can explain a pick.
    /// `earlier`: messages the app has already dealt with, for background.
    /// `currentRange` (and `currentDates`, the same in words): the dates
    /// being discussed, so "a week earlier" has something to move.
    ///
    /// `setCount`: how many sets can be re-picked; 0 leaves that lever out.
    ///
    /// If the AI pulls a lever and the app can't use what it sent, it's
    /// told so and gets one more try; after that it can only talk, so it
    /// asks the user instead. That's three requests at the very most.
    static func reply(model: String, key: String, stage: ConversationStage, history: [(fromUser: Bool, text: String)], earlier: [(fromUser: Bool, text: String)], currentRange: DateInterval?, currentDates: String?, appMessages: [String], scanFacts: String?, setCount: Int) async -> Result<Reply, ChatError> {
        var messages: [[String: Any]] = [["role": "system", "content": instructions(situation: situation(for: stage), canRepick: setCount > 0, currentDates: currentDates, earlier: earlier, appMessages: appMessages, scanFacts: scanFacts)]]
        for item in history.suffix(8) {
            messages.append(["role": item.fromUser ? "user" : "assistant", "content": item.text])
        }
        let start = Date()
        var cost: Double?
        for attempt in 1...3 {
            let message: [String: Any]
            let finish: String
            switch await send(messages, model: model, key: key, canRepick: setCount > 0, mayAct: attempt < 3) {
            case .failure(let error): return .failure(error)
            case .success(let answer):
                message = answer.message
                finish = answer.finish
                if let spent = answer.cost { cost = (cost ?? 0) + spent }
            }

            let calls = message["tool_calls"] as? [[String: Any]] ?? []
            if attempt < 3, !calls.isEmpty {
                // Every call needs an answer, though one is all we expect.
                messages.append(message)
                for call in calls {
                    if let request = arguments(of: "repick", in: call), setCount > 0 {
                        switch repickRequest(request, setCount: setCount) {
                        case .success(let repick):
                            return .success(Reply(text: "", repick: repick, seconds: Date().timeIntervalSince(start), cost: cost))
                        case .failure(let problem):
                            messages.append(["role": "tool", "tool_call_id": call["id"] as? String ?? "", "content": problem.message])
                        }
                        continue
                    }
                    let phrase = datePhrase(in: call)
                    var problem = "The app couldn't read \"\(phrase ?? "")\" as dates in the past. No dates were set. Try once more with one of the listed forms, or ask the user when it was."
                    if let phrase {
                        let reading = TypedDateParser.reading(of: phrase, current: currentRange)
                        switch reading {
                        case .range(let range) where stage == .showingResults && range == currentRange:
                            // Just scanned, so it misread the message
                            // ("scan again" never reaches the AI).
                            problem = "Those are already the dates being discussed, so nothing was changed. Reply to the user's latest message in words instead."
                        case .range, .either:
                            if !TypedDateParser.missedTiming(in: phrase, current: currentRange) {
                                return .success(Reply(text: "", dates: (phrase, reading), seconds: Date().timeIntervalSince(start), cost: cost))
                            }
                        case .unsure, .vague, .notUnderstood:
                            break
                        }
                    }
                    messages.append([
                        "role": "tool",
                        "tool_call_id": call["id"] as? String ?? "",
                        "content": problem,
                    ])
                }
                continue
            }

            let text = plainText(message["content"] as? String ?? "")
            guard !text.isEmpty else {
                return .failure(ChatError(message: finish == "length"
                    ? "empty reply — used its whole allowance (probably on thinking)"
                    : "empty reply (finish reason: \(finish))"))
            }
            return .success(Reply(text: text, seconds: Date().timeIntervalSince(start), cost: cost))
        }
        return .failure(ChatError(message: "no reply"))
    }

    /// What the AI sent with a call to this tool; nil if it's another tool.
    /// Arguments arrive as JSON text.
    private static func arguments(of tool: String, in call: [String: Any]) -> [String: Any]? {
        guard let function = call["function"] as? [String: Any], function["name"] as? String == tool else { return nil }
        let data = Data((function["arguments"] as? String ?? "").utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func datePhrase(in call: [String: Any]) -> String? {
        let phrase = (arguments(of: "set_dates", in: call)?["phrase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return phrase?.isEmpty == false ? phrase : nil
    }

    /// Checks a re-pick request against the sets there really are.
    private static func repickRequest(_ request: [String: Any], setCount: Int) -> Result<(wish: String, sets: [Int]), ChatError> {
        let wish = (request["wish"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wish.isEmpty else {
            return .failure(ChatError(message: "Nothing was re-picked: no wish was given. Ask the user what they want to see in the photo."))
        }
        let named = (request["set_numbers"] as? [NSNumber] ?? []).map(\.intValue)
        // Named sets win if it sent both: the smaller change.
        if named.isEmpty {
            guard request["all_sets"] as? Bool == true else {
                return .failure(ChatError(message: "Nothing was re-picked: it isn't clear which sets. Ask the user which ones."))
            }
            return .success((wish, Array(1...setCount)))
        }
        guard named.allSatisfy({ (1...setCount).contains($0) }) else {
            return .failure(ChatError(message: "Nothing was re-picked: the sets are numbered 1 to \(setCount). Ask the user which set they mean."))
        }
        return .success((wish, Set(named).sorted()))
    }

    /// One request to the AI, and the message it sent back.
    private static func send(_ messages: [[String: Any]], model: String, key: String, canRepick: Bool, mayAct: Bool) async -> Result<(message: [String: Any], finish: String, cost: Double?), ChatError> {
        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            // OpenRouter wants the tools listed on every request, even when
            // they may not be used.
            "tools": canRepick ? [dateTool, repickTool] : [dateTool],
            "tool_choice": mayAct ? "auto" : "none",
            // A ceiling on cost, not the way replies are kept short (the
            // instructions do that). It was 300, but models that think before
            // answering count that thinking against it, and some used it all
            // up with nothing left for the reply ("empty reply" on device).
            "max_tokens": 1000,
        ]
        if model.hasPrefix("anthropic/") { body["provider"] = ["only": ["anthropic"]] }

        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Camera Roll Cleaner (dev test)", forHTTPHeaderField: "X-Title")

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, _) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if let error = json["error"] as? [String: Any] {
                return .failure(ChatError(message: error["message"] as? String ?? "unknown error"))
            }
            let choice = (json["choices"] as? [[String: Any]])?.first ?? [:]
            let cost = ((json["usage"] as? [String: Any])?["cost"] as? NSNumber)?.doubleValue
            return .success((choice["message"] as? [String: Any] ?? [:], choice["finish_reason"] as? String ?? "unknown", cost))
        } catch {
            return .failure(ChatError(message: error.localizedDescription))
        }
    }

    /// The reply without Markdown symbols, which the chat would show as
    /// typed ("**28 duplicate sets**", seen on device). The instructions ask
    /// for plain text; this catches the times a model forgets.
    static func plainText(_ reply: String) -> String {
        let rules: [(pattern: String, with: String)] = [
            (#"(?m)^[ \t]*#{1,6}[ \t]+"#, ""),                    // # Heading
            (#"(?m)^([ \t]*)[*-][ \t]+"#, "$1• "),                // * bullet
            (#"\*\*"#, ""),                                       // **bold**
            (#"(?<![\w*])\*(?=\S)([^*\n]+?)(?<=\S)\*(?![\w*])"#, "$1"), // *italic*
            (#"`"#, ""),                                          // `code`
        ]
        return rules
            .reduce(reply) { $0.replacingOccurrences(of: $1.pattern, with: $1.with, options: .regularExpression) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct ChatError: Error {
        let message: String
    }
}

// MARK: - Automatic judging settings

/// Developer settings for judging people sets automatically after a scan
/// (changed on the "AI settings" screen). Stand-ins for the real thing: the
/// user's AI consent, and the model chosen after testing with friends.
enum AIJudgeSettings {
    private static let onKey = "aiJudge.isOn"
    private static let modelKey = "aiJudge.model"

    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: onKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: onKey) }
    }

    /// OpenRouter model id. Defaults to the cheapest Claude in the list.
    static var model: String {
        get { UserDefaults.standard.string(forKey: modelKey) ?? testModels[0].id }
        set { UserDefaults.standard.set(newValue, forKey: modelKey) }
    }

    // Chat replies — separate from judging, so chat models can be compared
    // without changing which model judges photos.
    private static let chatOnKey = "aiChat.isOn"
    private static let chatModelKey = "aiChat.model"

    static var chatIsOn: Bool {
        get { UserDefaults.standard.object(forKey: chatOnKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: chatOnKey) }
    }

    static var chatModel: String {
        get { UserDefaults.standard.string(forKey: chatModelKey) ?? testModels[0].id }
        set { UserDefaults.standard.set(newValue, forKey: chatModelKey) }
    }
}

#endif
