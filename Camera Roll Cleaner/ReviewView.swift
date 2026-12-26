//
//  ReviewView.swift
//  Camera Roll Cleaner
//
//  Going through duplicate sets one at a time, choosing what to keep, and
//  deleting the rest. In each set the top pick starts as Keep and every
//  other photo as Delete (trimming duplicates is the point of the app);
//  tapping a photo switches it.
//
//  Delete only ever affects the set on screen. Deleting everything marked
//  across many sets at once was considered and rejected: it's hard to
//  remember what was marked in sets you're no longer looking at, and users
//  may only have time for a few sets anyway. Next simply leaves a set as it
//  is.
//
//  Deleting goes through iOS's own confirmation dialog — the app can't
//  skip or fake it — and deleted photos go to the Photos app's Recently
//  Deleted album for 30 days, where they can still be recovered.
//

import Combine
import Photos
import SwiftUI

/// Keep/Delete choices and what's been deleted, for one scan. Lives as long
/// as the scan's results in the chat, so closing and reopening the review
/// keeps everything.
@MainActor
final class ReviewSession: ObservableObject {
    let sets: [PhotoCluster]

    /// Photos the user switched away from the default (asset id → keep?).
    @Published private var choices: [String: Bool] = [:]
    /// Photos already deleted — no longer shown anywhere in the review.
    @Published private(set) var deletedIDs: Set<String> = []
    @Published private(set) var deletedBytes: Int64 = 0

    private var sizeCache: [String: Int64] = [:]

    /// The AI's pick per set (set id → photo id), for sets it judged. See
    /// topPick(in:).
    @Published private var aiPicks: [UUID: String] = [:]

    /// Each set's ranking after its preview-only photos were judged again on
    /// their full versions (see settle). Until then, the scan's ranking.
    @Published private var rankedOverride: [UUID: [ClusterCandidate]] = [:]
    private var upgradedSets: Set<UUID> = []
    /// Sets still judged on small previews because the full photos wouldn't
    /// download — their picks may change once the connection improves.
    @Published private(set) var waitingForConnection: Set<UUID> = []
    /// A download just failed: stop trying the rest until the connection
    /// recovers, rather than waiting on every photo in turn.
    private var connectionTrouble = false
    /// True while the after-scan steps (upgrading, judging) are still running.
    @Published private(set) var isSettling = true
    /// Posts a message into the chat (set by ChatViewModel).
    var onNotice: ((String) -> Void)?

    init(sets: [PhotoCluster]) {
        self.sets = sets
        #if DEBUG
        configureJudging()
        #endif
        // Sets the AI will judge wait until it has; everything else shows now.
        readyOrder = sets.filter { !waitsForJudging($0) }.map(\.id)
        Task { await settleAll() }
    }

    /// The set's photos, best first — the scan's ranking, or the one made
    /// after its previews were replaced by full photos.
    func ranked(_ set: PhotoCluster) -> [ClusterCandidate] {
        rankedOverride[set.id] ?? set.ranked
    }

    private func hasPeople(_ set: PhotoCluster) -> Bool {
        ranked(set).contains { !$0.faceQualities.isEmpty }
    }

    private func waitsForJudging(_ set: PhotoCluster) -> Bool {
        #if DEBUG
        return judgeKey != nil && hasPeople(set)
        #else
        return false // no AI in Release builds yet
        #endif
    }

    // MARK: After the scan: previews → full photos, then the ★

    /// Runs right after the scan, a few sets at a time; sets that wait for
    /// the AI go first so they appear sooner. Then, if any set is still on
    /// previews because downloads failed, says so once in the chat and keeps
    /// checking for a better connection.
    private func settleAll() async {
        settleQueue = sets.sorted { waitsForJudging($0) && !waitsForJudging($1) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(5, settleQueue.count) {
                group.addTask { @MainActor in
                    while let next = self.nextToSettle() {
                        await self.settle(next)
                    }
                }
            }
        }
        isSettling = false
        if !waitingForConnection.isEmpty {
            let n = waitingForConnection.count
            onNotice?("Your connection isn't strong enough to reach iCloud right now, so some photos may not be available to the app or may appear in low quality. Picks in \(n) set\(n == 1 ? "" : "s") may change once your connection improves — I'll update them automatically when it does.")
        }
        #if DEBUG
        if !aiOffline.isEmpty {
            let n = aiOffline.count
            onNotice?("You're offline right now, so the picks in \(Self.spelled(n)) set\(n == 1 ? " were" : "s were") made on the phone. I'll update them automatically once you're back online.")
        }
        #endif
        if somethingWaitsForConnection {
            await waitForBetterConnection()
        }
    }

    /// Sets still waiting on the connection: photos that wouldn't download,
    /// or (testing builds) AI judgments that couldn't reach the internet.
    private var somethingWaitsForConnection: Bool {
        #if DEBUG
        return !waitingForConnection.isEmpty || !aiOffline.isEmpty
        #else
        return !waitingForConnection.isEmpty
        #endif
    }

    /// "two", not "2", in chat messages — words up to nine, digits after.
    static func spelled(_ n: Int) -> String {
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        return words.indices.contains(n) ? words[n] : "\(n)"
    }

    private var settleQueue: [PhotoCluster] = []

    private func nextToSettle() -> PhotoCluster? {
        settleQueue.isEmpty ? nil : settleQueue.removeFirst()
    }

    /// One set: re-judge its preview-only photos on their full versions
    /// (downloading them if needed), then — in testing builds, for sets with
    /// people — the AI's judgment, then show it.
    private func settle(_ set: PhotoCluster) async {
        if !upgradedSets.contains(set.id), set.members.contains(where: \.isPreviewOnly) {
            await upgrade(set)
        }
        #if DEBUG
        await judgeIfNeeded(set)
        #endif
        if !readyOrder.contains(set.id) { readyOrder.append(set.id) }
    }

    private func upgrade(_ set: PhotoCluster) async {
        guard !connectionTrouble else {
            waitingForConnection.insert(set.id)
            return
        }
        var members: [ClusterCandidate] = []
        for candidate in set.members {
            if !candidate.isPreviewOnly {
                members.append(candidate)
            } else if let full = await PhotoClusterEngine.upgraded(candidate) {
                members.append(full)
            } else {
                connectionTrouble = true
                waitingForConnection.insert(set.id)
                return
            }
        }
        upgradedSets.insert(set.id)
        waitingForConnection.remove(set.id)
        // All photos now compared at full detail. Never move the ★ under
        // someone who has already started on this set.
        if isUntouched(set) {
            rankedOverride[set.id] = PhotoClusterEngine.rank(members)
        }
    }

    /// Once a minute, tries one download; when it works, re-checks every set
    /// still on previews and says what changed. Gives up after an hour.
    private func waitForBetterConnection() async {
        for _ in 0..<60 where somethingWaitsForConnection {
            try? await Task.sleep(for: .seconds(60))
            await recheckPhotosIfOnline()
            #if DEBUG
            await rejudgeIfOnline()
            #endif
        }
    }

    /// Tries one download; if it works, re-checks every set still on
    /// previews and says what changed.
    private func recheckPhotosIfOnline() async {
        guard let waiting = sets.first(where: { waitingForConnection.contains($0.id) }),
              let probe = waiting.members.first(where: \.isPreviewOnly) else { return }
        guard await PhotoLoading.download(probe.asset, targetSize: CGSize(width: 512, height: 512)).image != nil else { return }
        connectionTrouble = false
        let pending = sets.filter { waitingForConnection.contains($0.id) }
        let before = Dictionary(uniqueKeysWithValues: pending.map { ($0.id, topPick(in: $0)?.localIdentifier) })
        for set in pending {
            await settle(set)
        }
        if waitingForConnection.isEmpty {
            let changed = pending.filter { topPick(in: $0)?.localIdentifier != before[$0.id] ?? nil }.count
            let which = pending.count == 1 ? "that set" : "those \(pending.count) sets"
            let outcome = changed == 0 ? " — the picks stayed the same."
                : pending.count == 1 ? " and updated its pick."
                : " and updated the pick\(changed == 1 ? "" : "s") in \(changed) of them."
            onNotice?("Your connection's better now, so I've rechecked \(which) with the full photos" + outcome)
        }
    }

    /// Sets ready to show, in the order they became ready. Sets with people
    /// wait for the AI's judgment, so the user never sees an unjudged set;
    /// everything else is ready at once. Ready sets are only ever added at
    /// the end, so nothing already on screen shifts position (the review
    /// counts sets by position).
    @Published private var readyOrder: [UUID] = []

    /// Sets that are ready and still have photos. A set whose photos were
    /// all deleted drops out of the review and the chat's row.
    var visibleSets: [PhotoCluster] {
        readyOrder.compactMap { id in sets.first { $0.id == id } }
            .filter { !photos(in: $0).isEmpty }
    }

    /// Sets the user has marked as done. Only the user marks a set done —
    /// the app never infers it: someone partway through a big set (some
    /// deleted, some still to decide) would otherwise see it marked done
    /// before they'd finished.
    @Published private var doneIDs: Set<UUID> = []

    func isDone(_ set: PhotoCluster) -> Bool { doneIDs.contains(set.id) }

    func setDone(_ set: PhotoCluster, _ done: Bool) {
        if done { doneIDs.insert(set.id) } else { doneIDs.remove(set.id) }
    }

    /// When "Mark as done" is worth nudging: something's been deleted and
    /// nothing left is marked for deletion. A hint only — never applied
    /// automatically.
    func looksFinished(_ set: PhotoCluster) -> Bool {
        deletedCount(in: set) > 0 && marked(in: set).isEmpty
    }

    /// The set's current top pick: the AI's pick if it judged the set,
    /// otherwise the phone's best-ranked photo — either way, only if not
    /// yet deleted. If the top pick is deleted, the ★ moves to the next best
    /// in the phone's ranking. It moves only on an actual delete — not while
    /// photos are merely marked — so it doesn't jump around while the user
    /// is still deciding.
    func topPick(in set: PhotoCluster) -> PHAsset? {
        if let id = aiPicks[set.id], !deletedIDs.contains(id),
           let pick = set.members.first(where: { $0.asset.localIdentifier == id }) {
            return pick.asset
        }
        return ranked(set).map(\.asset).first { !deletedIDs.contains($0.localIdentifier) }
    }

    /// The set's photos still in the library: top pick first, then the rest
    /// in the order they were taken.
    func photos(in set: PhotoCluster) -> [PHAsset] {
        guard let pick = topPick(in: set) else { return [] }
        let rest = set.members.map(\.asset).filter {
            $0.localIdentifier != pick.localIdentifier && !deletedIDs.contains($0.localIdentifier)
        }
        return [pick] + rest
    }

    /// The current top pick starts as Keep, everything else as Delete,
    /// unless the user switched it.
    func isKept(_ asset: PHAsset, in set: PhotoCluster) -> Bool {
        choices[asset.localIdentifier] ?? (asset.localIdentifier == topPick(in: set)?.localIdentifier)
    }

    func toggle(_ asset: PHAsset, in set: PhotoCluster) {
        choices[asset.localIdentifier] = !isKept(asset, in: set)
    }

    func marked(in set: PhotoCluster) -> [PHAsset] {
        photos(in: set).filter { !isKept($0, in: set) }
    }

    func markedBytes(in set: PhotoCluster) -> Int64 {
        marked(in: set).reduce(0) { $0 + bytes(for: $1) }
    }

    func deletedCount(in set: PhotoCluster) -> Int {
        set.members.filter { deletedIDs.contains($0.asset.localIdentifier) }.count
    }

    /// Asks iOS to delete this set's marked photos. iOS shows its own
    /// confirmation; if the user cancels there, nothing changes. Returns
    /// a message to show if something went wrong, nil otherwise.
    func deleteMarked(in set: PhotoCluster) async -> String? {
        let assets = marked(in: set)
        guard !assets.isEmpty else { return nil }
        let bytes = assets.reduce(Int64(0)) { $0 + self.bytes(for: $1) }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
            deletedIDs.formUnion(assets.map(\.localIdentifier))
            deletedBytes += bytes
            return nil
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return nil // they tapped Don't Allow in iOS's dialog — fine, nothing happens
        } catch {
            return "Couldn't delete those photos: \(error.localizedDescription)"
        }
    }

    /// Never move the ★ under someone who has already started on a set: a
    /// choice, a delete or "done" means they're deciding.
    private func isUntouched(_ set: PhotoCluster) -> Bool {
        deletedCount(in: set) == 0 && !isDone(set)
            && !set.members.contains { choices[$0.asset.localIdentifier] != nil }
    }

    #if DEBUG
    // MARK: Automatic AI judging (testing through OpenRouter)

    /// What the AI said about each set it judged — shown in the review so
    /// the developer can see its reasoning while testing.
    @Published private(set) var aiNotes: [UUID: String] = [:]
    /// The judge's reason for each ★ it set (only where its pick was
    /// applied) — what the chat AI uses to explain a pick.
    private(set) var aiReasons: [UUID: String] = [:]
    /// Sets with people the AI has dealt with (judged, failed, or waiting
    /// for the connection), and how many of each.
    @Published private(set) var aiTotal = 0
    @Published private(set) var aiFinished = 0
    @Published private(set) var aiSpent: Double = 0
    /// Sets the AI couldn't judge (error) — the phone's pick stands.
    @Published private(set) var aiFailed = 0
    /// Sets the AI is holding off on until the full photos can download.
    @Published private(set) var aiWaitingForConnection: Set<UUID> = []
    /// Why judging didn't run at all (switched off, no key), if it didn't.
    @Published private(set) var aiSkippedReason: String?
    private var judgeKey: String?
    private let judgeModel = AIJudgeSettings.model
    private var aiSeen: Set<UUID> = []

    private func configureJudging() {
        guard AIJudgeSettings.isOn, let key = OpenRouterKey.load() else {
            aiSkippedReason = AIJudgeSettings.isOn
                ? "No OpenRouter key saved — add it in Ask AI."
                : "AI judging is off (AI settings)."
            return
        }
        judgeKey = key
    }

    /// Sends a set with people to the AI (see the brief: "Which sets the AI
    /// judges, and how many photos") — after its previews were replaced by
    /// full photos, since judging a 120px thumbnail is pointless. If the full
    /// photos couldn't download, the phone's pick stands for now and the AI
    /// looks once they can. Only photos that pass the phone's checks go —
    /// nobody's eyes closed — at most the phone's top 10, in its ranking
    /// order, so photo 1 is always the phone's ★. Fewer than 2 → no AI call.
    private func judgeIfNeeded(_ set: PhotoCluster) async {
        guard let key = judgeKey, hasPeople(set), repickWishes[set.id] == nil else { return }
        if !aiSeen.contains(set.id) {
            aiSeen.insert(set.id)
            aiTotal += 1
        }
        if waitingForConnection.contains(set.id) {
            aiWaitingForConnection.insert(set.id)
            aiNotes[set.id] = "Picked on the phone, from previews — the full photos couldn't download yet. The AI will look once they can."
            return
        }
        let photos = ranked(set).filter { ($0.blinkCheck?.blinking ?? 0) == 0 }.prefix(10).map(\.asset)
        guard photos.count >= 2 else { return }
        aiWaitingForConnection.remove(set.id)
        aiOffline.remove(set.id)
        await judge(set, photos: Array(photos), model: judgeModel, key: key)
        if !aiOffline.contains(set.id) { aiFinished += 1 }
    }

    /// Sets whose AI judgment couldn't reach the internet — re-run once it
    /// can (see waitForBetterConnection).
    @Published private(set) var aiOffline: Set<UUID> = []

    /// Tries the first waiting judgment; if it gets through, runs the rest
    /// and says what changed.
    private func rejudgeIfOnline() async {
        let pending = sets.filter { aiOffline.contains($0.id) }
        guard let first = pending.first else { return }
        let before = Dictionary(uniqueKeysWithValues: pending.map { ($0.id, topPick(in: $0)?.localIdentifier) })
        await judgeIfNeeded(first)
        guard !aiOffline.contains(first.id) else { return } // still offline
        for set in pending.dropFirst() {
            await judgeIfNeeded(set)
        }
        guard aiOffline.isEmpty else { return }
        let changed = pending.filter { topPick(in: $0)?.localIdentifier != before[$0.id] ?? nil }.count
        let which = pending.count == 1 ? "that set" : "those \(Self.spelled(pending.count)) sets"
        let outcome = changed == 0 ? " — the picks stayed the same."
            : pending.count == 1 ? " and updated its pick."
            : " and updated the pick\(changed == 1 ? "" : "s") in \(Self.spelled(changed)) of them."
        onNotice?("You're back online, so I've rechecked \(which)" + outcome)
    }

    private func judge(_ set: PhotoCluster, photos: [PHAsset], model: String, key: String) async {
        guard let prepared = await OpenRouterClient.prepareImages(photos, longestSide: 1024),
              prepared.jpegs.count == photos.count else {
            aiNotes[set.id] = "AI: couldn't load the photos (iCloud?) — phone's pick kept."
            aiFailed += 1
            return
        }
        let outcome = await OpenRouterClient.ask(model: model, key: key, images: prepared.jpegs, preference: "")
        switch outcome {
        case .offline:
            aiOffline.insert(set.id)
            aiNotes[set.id] = "AI couldn't run — you're offline. Phone's pick for now; the AI will look once you're back online."
        case .failed(let message):
            aiNotes[set.id] = "AI failed — phone's pick kept. \(message)"
            aiFailed += 1
        case .answered(let answer):
            aiSpent += answer.cost ?? 0
            guard let number = answer.photo, (1...photos.count).contains(number) else {
                aiNotes[set.id] = "AI's answer couldn't be read — phone's pick kept. \(answer.reason)"
                aiFailed += 1
                return
            }
            let name = model.split(separator: "/").last.map(String.init) ?? model
            let verdict = number == 1 ? "kept the phone's ★" : "picked photo \(number) of \(photos.count) sent"
            if isUntouched(set), repickWishes[set.id] == nil {
                aiPicks[set.id] = photos[number - 1].localIdentifier
                aiReasons[set.id] = answer.reason
                aiNotes[set.id] = "AI (\(name)) \(verdict): \(answer.reason)"
            } else {
                aiNotes[set.id] = "AI (\(name)) \(verdict), not applied — you'd already started on this set. \(answer.reason)"
            }
        }
    }

    // MARK: Re-picking for something the user asked for

    /// What the user asked for, per set whose ★ was chosen that way. The
    /// automatic judging leaves these sets alone from then on.
    private(set) var repickWishes: [UUID: String] = [:]

    /// Whether photos may be sent to the AI (judging on, key saved).
    var canRepick: Bool { judgeKey != nil && !visibleSets.isEmpty }

    /// Looks through these sets for what the user wants, a few at a time,
    /// moving the ★ where a photo fits better. Results in the same order.
    func repick(_ targets: [PhotoCluster], wish: String) async -> [RepickOutcome] {
        var outcomes = [RepickOutcome](repeating: .offline, count: targets.count)
        var next = 0
        var isOffline = false
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(5, targets.count) {
                group.addTask { @MainActor in
                    // Once one can't get online, don't make the rest wait too.
                    while next < targets.count, !isOffline {
                        let i = next
                        next += 1
                        outcomes[i] = await self.repick(targets[i], wish: wish)
                        if outcomes[i] == .offline { isOffline = true }
                    }
                }
            }
        }
        return outcomes
    }

    /// One set. Unlike automatic judging, this works on any set (the phone
    /// misses distant people) and includes photos the phone saw a blink in:
    /// laughing eyes often read as closed, and the user may want just that
    /// shot. Photos the user marked Delete are left out — they've been
    /// turned down already. At most 20, current ★ first, blinks last.
    private func repick(_ set: PhotoCluster, wish: String) async -> RepickOutcome {
        guard let key = judgeKey else { return .failed }
        let current = topPick(in: set)
        let left = ranked(set).filter {
            !deletedIDs.contains($0.asset.localIdentifier) && choices[$0.asset.localIdentifier] != false
        }
        let byBlink = left.filter { ($0.blinkCheck?.blinking ?? 0) == 0 } + left.filter { ($0.blinkCheck?.blinking ?? 0) > 0 }
        var photos = byBlink.map(\.asset)
        if let i = photos.firstIndex(where: { $0.localIdentifier == current?.localIdentifier }) {
            photos.insert(photos.remove(at: i), at: 0)
        }
        photos = Array(photos.prefix(20))
        guard photos.count >= 2 else { return .nothingToCompare }

        // The user can open the review meanwhile: if they change anything
        // in this set, theirs wins.
        func state() -> [String] {
            set.members.map(\.asset.localIdentifier).map { "\(choices[$0].map(String.init) ?? "-")\(deletedIDs.contains($0))" } + ["\(isDone(set))"]
        }
        let before = state()
        guard let prepared = await OpenRouterClient.prepareImages(photos, longestSide: 1024),
              prepared.jpegs.count == photos.count else { return .failed }
        switch await OpenRouterClient.repick(model: judgeModel, key: key, images: prepared.jpegs, wish: wish) {
        case .offline: return .offline
        case .failed(let message):
            aiNotes[set.id] = "AI couldn't re-pick for \"\(wish)\". \(message)"
            return .failed
        case .answered(let answer):
            aiSpent += answer.cost ?? 0
            guard let number = answer.photo, (1...photos.count).contains(number) else {
                aiNotes[set.id] = "AI's re-pick answer couldn't be read. \(answer.reason)"
                return .failed
            }
            guard state() == before else { return .userStarted }
            if answer.verdict == "no_match" {
                aiNotes[set.id] = "Asked for \"\(wish)\": nothing fitted, ★ kept. \(answer.reason)"
                return .noMatch(reason: answer.reason)
            }
            let pick = photos[number - 1].localIdentifier
            let moved = pick != current?.localIdentifier
            let earlierNowDelete = moved && current.map { choices[$0.localIdentifier] == nil } ?? false
            aiPicks[set.id] = pick
            aiReasons[set.id] = answer.reason
            repickWishes[set.id] = wish
            if aiOffline.remove(set.id) != nil { aiFinished += 1 }
            aiNotes[set.id] = "Asked for \"\(wish)\": \(moved ? "★ moved" : "★ kept") (\(photos.count) photos sent). \(answer.reason)"
            return moved ? .moved(reason: answer.reason, earlierNowDelete: earlierNowDelete) : .alreadyBest(reason: answer.reason)
        }
    }

    /// The facts the chat AI is given about this scan, in words. Sets are
    /// numbered as the review shows them ("Set 3 of 20"), so the user and
    /// the AI can talk about the same set. Only what the app knows: which
    /// sets have faces, why each ★ was chosen — the judge's own reason
    /// where it chose, otherwise that the phone chose — and whether a weak
    /// connection left some sets on previews. It says "no clear faces", never
    /// "no people": the phone misses people who are far off or facing away,
    /// and the AI passed "no people" on as fact (found on device).
    func chatFacts(dateRange: String) -> String {
        let shown = visibleSets
        var lines = ["Latest scan: \(dateRange). \(shown.count) duplicate set\(shown.count == 1 ? "" : "s") on screen, numbered as in the review (\"Set 1 of \(shown.count)\")."]
        var others = 0
        for (index, set) in shown.enumerated() {
            if let wish = repickWishes[set.id] {
                lines.append("- Set \(index + 1): \(photos(in: set).count) photos. ★ chosen by the AI judge because the user asked for \"\(wish)\"; it said: \(aiReasons[set.id] ?? "")")
                continue
            }
            guard hasPeople(set) else { others += 1; continue }
            let why = aiReasons[set.id].map { "★ confirmed or chosen by the AI judge, who said: \($0)" }
                ?? "★ chosen on the phone (the AI judge didn't change it, or didn't look at this set)."
            lines.append("- Set \(index + 1): faces found, \(photos(in: set).count) photos. \(why)")
        }
        if others > 0 {
            lines.append("- The other \(others) set\(others == 1 ? "" : "s") had no clear faces for the phone to find (there may still be people, far off or facing away): ★ selected by an iPhone-based internal scoring algorithm.")
        }
        if !waitingForConnection.isEmpty {
            lines.append("Connection: \(waitingForConnection.count) set\(waitingForConnection.count == 1 ? " was" : "s were") picked from low-quality previews because the full photos couldn't be downloaded from iCloud yet (weak connection). Their picks may change automatically once the connection improves; photos may look low quality until then. This is the connection, not the app.")
        }
        if isSettling {
            lines.append("Some sets are still being worked on and may not be on screen yet.")
        }
        return lines.joined(separator: "\n")
    }
    #endif

    /// JUDGMENT CALL: Apple has no documented way to read a photo's file
    /// size. This reads the "fileSize" value Photos keeps on each of a
    /// photo's underlying files (including the video half of a Live Photo
    /// and any saved edits) — widely used and reliable, but not officially
    /// documented, so App Store review could in principle flag it. If it's
    /// ever unavailable, the photo counts as 0 bytes rather than crashing; a
    /// fallback would be an estimate from pixel dimensions.
    private func bytes(for asset: PHAsset) -> Int64 {
        if let cached = sizeCache[asset.localIdentifier] { return cached }
        let total = PHAssetResource.assetResources(for: asset).reduce(Int64(0)) { sum, resource in
            sum + ((resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0)
        }
        sizeCache[asset.localIdentifier] = total
        return total
    }
}

struct ReviewView: View {
    @ObservedObject var session: ReviewSession
    @State var index: Int
    let onClose: () -> Void

    @State private var viewerStart: ViewerStart?
    @State private var isDeleting = false
    @State private var confirmingDeleteAll = false
    @State private var errorMessage: String?
    #if DEBUG
    @State private var askingAI = false
    #endif
    @Environment(\.displayScale) private var displayScale

    private struct ViewerStart: Identifiable, Hashable {
        let index: Int
        var id: Int { index }
    }

    // Index into the sets that still have photos, so a set emptied by a
    // delete drops out and the next one moves into its place.
    private var sets: [PhotoCluster] { session.visibleSets }
    private var set: PhotoCluster { sets[min(index, sets.count - 1)] }
    private var photos: [PHAsset] { session.photos(in: set) }

    var body: some View {
        if sets.isEmpty {
            // Every set emptied — nothing left to review.
            Color.clear.onAppear(perform: onClose)
        } else {
            review
        }
    }

    private var review: some View {
        NavigationStack {
            grid
                .navigationTitle("Set \(min(index, sets.count - 1) + 1) of \(sets.count)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark", action: onClose)
                    }
                    #if DEBUG
                    // Developer test tool only — see AskAIDebugView.swift.
                    // Not in Release (TestFlight / App Store) builds.
                    ToolbarItem(placement: .primaryAction) {
                        Button("Ask AI", systemImage: "sparkles") { askingAI = true }
                    }
                    #endif
                }
                #if DEBUG
                .sheet(isPresented: $askingAI) {
                    AskAIDebugView(
                        rankedPhotos: set.ranked.map(\.asset).filter { !session.deletedIDs.contains($0.localIdentifier) },
                        blinkChecks: Dictionary(uniqueKeysWithValues: set.ranked.compactMap { c in
                            c.blinkCheck.map { (c.asset.localIdentifier, $0) }
                        }),
                        hasPeople: set.ranked.contains { !$0.faceQualities.isEmpty }
                    )
                }
                #endif
                .safeAreaInset(edge: .bottom) { bottomBar }
                .navigationDestination(item: $viewerStart) { start in
                    AssetDetailView(
                        assets: photos,
                        selectedIndex: start.index,
                        topPickID: session.topPick(in: set)?.localIdentifier,
                        accessory: { asset in AnyView(ReviewToggle(session: session, set: set, asset: asset)) }
                    )
                }
                .alert("Something went wrong", isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(errorMessage ?? "")
                }
        }
    }

    // MARK: Photos

    private var grid: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 2
            let side = (geometry.size.width - spacing * 2) / 3
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(headline)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.top, 8)
                    #if DEBUG
                    // Testing only: what the AI said about this set.
                    if let note = session.aiNotes[set.id] {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    #endif

                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: spacing), count: 3), spacing: spacing) {
                        ForEach(Array(photos.enumerated()), id: \.element.localIdentifier) { offset, asset in
                            cell(asset, offset: offset, side: side)
                        }
                    }
                }
            }
        }
    }

    private var headline: String {
        let deleted = session.deletedCount(in: set)
        if deleted > 0 {
            return "Deleted \(deleted) photo\(deleted == 1 ? "" : "s") from this set. Tap a photo to keep or delete it."
        }
        return "Tap a photo to keep or delete it. Tap ⤢ to see it full size."
    }

    private func cell(_ asset: PHAsset, offset: Int, side: CGFloat) -> some View {
        let kept = session.isKept(asset, in: set)
        return PhotoThumbnailView(asset: asset, targetSize: CGSize(width: side * displayScale, height: side * displayScale))
            .frame(width: side, height: side)
            .clipped()
            .overlay { if !kept { Color.black.opacity(0.45) } }
            .overlay(alignment: .topLeading) {
                if asset.localIdentifier == session.topPick(in: set)?.localIdentifier {
                    Image(systemName: "star.fill")
                        .font(.caption.bold())
                        .padding(5)
                        .background(.yellow, in: Circle())
                        .foregroundStyle(.black)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Label(kept ? "Keep" : "Delete", systemImage: kept ? "checkmark.circle.fill" : "trash.fill")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(kept ? Color.green : Color.red, in: Capsule())
                    .foregroundStyle(.white)
                    .padding(5)
            }
            .overlay(alignment: .bottomTrailing) {
                Button {
                    viewerStart = ViewerStart(index: offset)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.bold())
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(5)
                .accessibilityLabel("See full size")
            }
            .contentShape(Rectangle())
            .onTapGesture { session.toggle(asset, in: set) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(kept ? "Photo, keep" : "Photo, delete")
            .accessibilityHint("Double-tap to switch between keep and delete")
    }

    // MARK: Bottom bar

    /// The user — not the app — marks a set done. Marking it moves on to
    /// the next set; tapping again on a done set undoes it.
    @ViewBuilder
    private var doneButton: some View {
        if session.isDone(set) {
            Button("✓ Done · Undo") { session.setDone(set, false) }
                .tint(.green)
        } else {
            let mark = Button("Mark as done") {
                session.setDone(set, true)
                if min(index, sets.count - 1) < sets.count - 1 { index = min(index, sets.count - 1) + 1 }
            }
            if session.looksFinished(set) {
                mark.buttonStyle(.borderedProminent)
            } else {
                mark
            }
        }
    }

    private var bottomBar: some View {
        let marked = session.marked(in: set).count
        return VStack(spacing: 10) {
            HStack {
                Button("Back", systemImage: "chevron.left") { index = min(index, sets.count - 1) - 1 }
                    .disabled(min(index, sets.count - 1) == 0)
                Spacer()
                doneButton
                Spacer()
                if min(index, sets.count - 1) < sets.count - 1 {
                    Button("Next", systemImage: "chevron.right") { index = min(index, sets.count - 1) + 1 }
                        .labelStyle(TrailingIconLabelStyle())
                } else {
                    // "Finish", not "Done": "done" only ever means a set is finished.
                    Button("Finish", action: onClose)
                }
            }
            .buttonStyle(.bordered)

            Divider()

            VStack(spacing: 4) {
                Text(marked == 0
                     ? "This set: nothing marked for deletion"
                     : "This set: \(marked) of \(photos.count) photos marked for deletion · about \(size(session.markedBytes(in: set)))")
                    .font(.subheadline.bold())
                if marked > 0 && marked == photos.count {
                    Text("None of this moment will be kept.")
                        .font(.footnote.bold())
                        .foregroundStyle(.red)
                }
                if !session.deletedIDs.isEmpty {
                    Text("Deleted so far: \(session.deletedIDs.count) photo\(session.deletedIDs.count == 1 ? "" : "s") · about \(size(session.deletedBytes))")
                        .font(.footnote)
                }
                Text("Deleted photos stay in Recently Deleted for 30 days before the space is freed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Centered, so wrapped lines line up.
            .multilineTextAlignment(.center)

            Button {
                // Deleting every photo of a moment gets one extra question
                // first; otherwise straight to iOS's own confirmation.
                if marked == photos.count {
                    confirmingDeleteAll = true
                } else {
                    deleteMarked()
                }
            } label: {
                Text(marked == 0 ? "Delete" : "Delete \(marked) photo\(marked == 1 ? "" : "s") from this set")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(marked == 0 || isDeleting)
            .confirmationDialog("Delete every photo of this moment?", isPresented: $confirmingDeleteAll, titleVisibility: .visible) {
                Button("Delete all \(marked)", role: .destructive) { deleteMarked() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("None of the \(marked) photos in this set will be kept.")
            }
        }
        .padding()
        .background(.bar)
    }

    private func deleteMarked() {
        isDeleting = true
        Task {
            errorMessage = await session.deleteMarked(in: set)
            isDeleting = false
        }
    }
}

private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// Keep / Delete button shown under a full-size photo in review.
private struct ReviewToggle: View {
    @ObservedObject var session: ReviewSession
    let set: PhotoCluster
    let asset: PHAsset

    var body: some View {
        let kept = session.isKept(asset, in: set)
        Button {
            session.toggle(asset, in: set)
        } label: {
            Label(kept ? "Keep — tap to delete" : "Delete — tap to keep",
                  systemImage: kept ? "checkmark.circle.fill" : "trash.fill")
                .font(.subheadline.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(kept ? Color.green : Color.red, in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

/// "Next ›" with the arrow after the text.
private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}
