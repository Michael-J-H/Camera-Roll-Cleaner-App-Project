//
//  ChatConversationFlow.swift
//  Camera Roll Cleaner
//
//  Supporting pieces for the guided date-range conversation in
//  ChatShellView.swift: what stage the chat is in, and recognizing "yes".
//  Reading typed dates lives in TypedDateParser.swift.
//

import Foundation

/// The stages of the guided conversation. Keeping this as an explicit list
/// (rather than scattered if-statements) makes it obvious what the chat is
/// waiting for, and lets `sendDraft()` decide how to interpret whatever the
/// user just typed based on where they are — and makes new stages easy to
/// add later without untangling existing conditionals.
enum ConversationStage: Equatable {
    case awaitingDateEntryMethod   // greeting shown; waiting for type-vs-calendar, or a typed date
    case awaitingTypedDates        // user chose to type
    case awaitingPickedDates       // user chose the calendar
    case choosingBetween([DateInterval])  // "last Tuesday" — which one? (buttons)
    case confirmingDates(DateInterval)
    case clustering
    case showingResults
}

/// Recognizes asking to pick different dates ("new dates", "start over")
/// at any point in the conversation — so the chat never leaves the user
/// stuck answering a question they no longer care about.
enum ChangeDatesRequest {
    private static let phrases: Set<String> = [
        "new dates", "change dates", "change the dates", "different dates", "other dates",
        "start over", "restart", "never mind", "nevermind", "go back", "change date", "new date",
    ]

    static func matches(_ input: String) -> Bool {
        let cleaned = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return phrases.contains(cleaned)
    }
}

/// Asking to run the last scan again ("scan again", "try again", "let's do
/// the same scan again") — re-runs the dates already confirmed, e.g. after
/// coming back online. On device, "Let's do the same scan again" only got
/// a redirect, because nothing understood it.
enum RescanRequest {
    private static let pattern =
        #"\b(re-?scan|re-?run|redo|scan (it |that |this |them )?again|try (it |that )?again|run (it|that|the scan|this) again|(the )?same scan|do (it|the scan|the same scan) again)\b"#

    /// "Try again, but a sunnier one for set 5" is about picks, not the scan.
    private static let aboutPicks =
        #"\b(re-?pick|picks?|picked|star|sets? (\d+|one|two|three|four|five|six|seven|eight|nine|ten))\b"#

    static func matches(_ input: String) -> Bool {
        let text = input.lowercased()
        return text.range(of: pattern, options: .regularExpression) != nil
            && text.range(of: aboutPicks, options: .regularExpression) == nil
    }
}

/// What came of re-picking one set for something the user asked for.
enum RepickOutcome: Equatable {
    /// The ★ moved. `earlierNowDelete`: the old pick was Keep only because
    /// it was the ★, so it's now marked Delete.
    case moved(reason: String, earlierNowDelete: Bool)
    case alreadyBest(reason: String)
    /// No photo in the set shows what was asked for — the ★ stays.
    case noMatch(reason: String)
    /// Fewer than two photos to choose from.
    case nothingToCompare
    /// The user changed something in the set while the AI was looking.
    case userStarted
    case failed
    case offline
}

/// The chat message after a re-pick. Written by the app, not the AI, so it
/// says exactly what happened.
enum RepickMessage {
    static func text(_ results: [(number: Int, outcome: RepickOutcome)], doneSkipped: Int = 0) -> String {
        if results.isEmpty {
            return doneSkipped > 0
                ? "You've marked every set as done, so I've left the picks alone. Name a set if you'd like me to look at it again."
                : "There aren't any sets to look through."
        }
        if results.count == 1, doneSkipped == 0 { return single(results[0].number, results[0].outcome) }

        var moved: [Int] = [], deleteNote = false, best: [Int] = [], none: [Int] = [], left: [Int] = [], missed: [Int] = []
        for (number, outcome) in results {
            switch outcome {
            case .moved(_, let earlierNowDelete):
                moved.append(number)
                deleteNote = deleteNote || earlierNowDelete
            case .alreadyBest: best.append(number)
            case .noMatch: none.append(number)
            case .nothingToCompare, .userStarted: left.append(number)
            case .failed, .offline: missed.append(number)
            }
        }
        var lines: [String] = []
        if moved.isEmpty {
            lines.append("I didn't move any ★.")
        } else {
            lines.append("I've moved the ★ in \(sets(moved, listAll: true)).")
            if deleteNote { lines.append("The earlier picks there are now marked Delete, so check them before you delete anything.") }
        }
        if !best.isEmpty { lines.append("The ★ already fitted best in \(sets(best)).") }
        if !none.isEmpty { lines.append("Nothing really fitted in \(sets(none)), so I left \(none.count == 1 ? "it" : "those") alone.") }
        if !left.isEmpty { lines.append("I also left \(sets(left)) as \(left.count == 1 ? "it was" : "they were").") }
        if !missed.isEmpty { lines.append("I couldn't check \(sets(missed)) — ask me again in a moment.") }
        if doneSkipped > 0 { lines.append("I skipped the sets you've marked as done.") }
        return lines.joined(separator: " ")
    }

    private static func single(_ number: Int, _ outcome: RepickOutcome) -> String {
        switch outcome {
        case .moved(let reason, let earlierNowDelete):
            return joined("I've moved the ★ in set \(number).", reason,
                          earlierNowDelete ? "The earlier pick is now marked Delete — tap it in the set if you'd like to keep both." : "")
        case .alreadyBest(let reason): return joined("The ★ in set \(number) already fits that best.", reason)
        case .noMatch(let reason): return joined("Nothing in set \(number) really fits that, so I've left the ★ where it was.", reason)
        case .nothingToCompare: return "There's only one photo to choose from in set \(number), so I've left it as it was."
        case .userStarted: return "You changed something in set \(number) while I was looking, so I've left the ★ where it was."
        case .failed: return "I couldn't check set \(number) just now, so the ★ hasn't moved. Ask me again in a moment."
        case .offline: return "I can't get online right now, so the ★ in set \(number) hasn't moved. Ask me again once you're connected."
        }
    }

    private static func joined(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "set 3", "sets 3 and 5", "sets 3, 5 and 9" — or a count for a long
    /// list, except where the user needs to know which ones to check.
    private static func sets(_ numbers: [Int], listAll: Bool = false) -> String {
        if numbers.count > 8, !listAll { return "\(numbers.count) sets" }
        guard let last = numbers.last, numbers.count > 1 else { return "set \(numbers.first ?? 0)" }
        return "sets " + numbers.dropLast().map(String.init).joined(separator: ", ") + " and \(last)"
    }
}

/// Loose match on common ways of typing "yes". Only used as a convenience at
/// the confirm-before-scanning step — the primary path there is a tappable
/// button, since parsing free text is too unreliable to be the only way to
/// greenlight an actual scan.
enum AffirmativeReply {
    private static let phrases: Set<String> = [
        "yes", "y", "yea", "yeah", "yep", "yup", "sure", "ok", "okay",
        "go", "go ahead", "do it", "confirm", "sounds good", "correct"
    ]

    static func matches(_ input: String) -> Bool {
        phrases.contains(input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}
