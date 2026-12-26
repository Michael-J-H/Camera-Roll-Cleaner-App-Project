//
//  DuplicateSetsRow.swift
//  Camera Roll Cleaner
//
//  The scan results shown right in the chat: one photo per duplicate set,
//  in a sideways-scrolling row, so the user can check at a glance that the
//  scan found the right trip. Tapping a photo — or "Review sets" — opens the
//  review (ReviewView) as a sheet over the chat, at that set, where photos
//  are marked Keep or Delete.
//
//  Why a sheet rather than pushing a new screen: the row lives inside the
//  chat's scrolling message list, which only keeps on-screen messages in
//  memory. A navigation link in there left the chat frozen after coming
//  back on device. A sheet never navigates the chat away, so there's
//  nothing to come back to.
//
//  The photo shown for each set is its current top pick — the phone's
//  ranked best, or for sets with people the AI's choice once it has judged
//  them right after the scan (ReviewSession.topPick; see the brief's
//  Decision Log). In the set's
//  review it comes first with a ★ and starts as Keep. Photos with no
//  duplicates aren't shown at all.
//

import Photos
import SwiftUI

struct DuplicateSetsRow: View {
    let result: ClusteringResult

    private let side: CGFloat = 96
    @Environment(\.displayScale) private var displayScale
    /// Keep/Delete choices and the AI's picks for this scan. Owned by the
    /// chat (ChatViewModel), which also reads the picks' reasons for the
    /// chat AI; closing and reopening the review doesn't lose anything.
    @ObservedObject var review: ReviewSession
    @State private var openAt: ReviewStart?

    private struct ReviewStart: Identifiable {
        let index: Int
        var id: Int { index }
    }


    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(summary)
                .font(.subheadline.bold())

            // Lazy: only the thumbnails on (or near) screen are loaded, so a
            // scan with hundreds of sets costs about the same as one with ten.
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    // Only sets that still have photos — emptied ones drop out.
                    ForEach(Array(review.visibleSets.enumerated()), id: \.element.id) { index, cluster in
                        Button {
                            openAt = ReviewStart(index: index)
                        } label: {
                            thumbnail(for: cluster)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Set \(index + 1), \(review.photos(in: cluster).count) photos")
                    }
                }
            }

            Text("Tap a photo to see every shot in that set.")
                .font(.caption)
                .foregroundStyle(.secondary)

            #if DEBUG
            aiStatus
            #endif

            Button {
                openAt = ReviewStart(index: 0)
            } label: {
                Label("Review sets", systemImage: "checkmark.rectangle.stack")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
            .disabled(review.visibleSets.isEmpty) // e.g. every set still being judged
        }
        .sheet(item: $openAt) { start in
            ReviewView(session: review, index: start.index) { openAt = nil }
        }
    }

    // Counts and covers come from the review session, so they reflect
    // anything already deleted there rather than the original scan.
    private func thumbnail(for cluster: PhotoCluster) -> some View {
        let remaining = review.photos(in: cluster) // top pick first, if it's still there
        // Thumbnails are requested in pixels, so scale up from on-screen
        // points to keep them sharp on the phone's high-resolution display.
        return PhotoThumbnailView(asset: remaining.first ?? cluster.representative.asset,
                                  targetSize: CGSize(width: side * displayScale, height: side * displayScale))
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .topLeading) {
                if review.isDone(cluster) {
                    Label("Done", systemImage: "checkmark.circle.fill")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.green, in: Capsule())
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text("\(remaining.count)")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(5)
            }
    }

    #if DEBUG
    /// While the AI judges the sets with people, "Still choosing the best
    /// shots…" (worded as choosing, not double-checking — the brief explains
    /// why), plus a testing-only count.
    /// Sets with people join the row as each one is judged.
    /// After that, a testing-only line: how many it judged, the model and
    /// the cost.
    @ViewBuilder
    private var aiStatus: some View {
        if let reason = review.aiSkippedReason {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if review.isSettling {
            // What a user would see: no counts — "0 of 11" next to "28
            // duplicate sets" raises the question of why only some are
            // being looked at.
            HStack(spacing: 6) {
                ProgressView()
                Text("Still choosing the best shots…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Testing: \(review.aiFinished) of \(review.aiTotal) sets with people judged so far")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        } else if review.aiTotal > 0 {
            let waiting = review.aiWaitingForConnection.count
            let judged = review.aiFinished - review.aiFailed
            let failed = review.aiFailed > 0 ? " · \(review.aiFailed) failed, phone's pick kept" : ""
            let held = waiting > 0 ? " · \(waiting) waiting for a better connection" : ""
            let offline = review.aiOffline.isEmpty ? "" : " · \(review.aiOffline.count) waiting to go online"
            Text("Testing: \(AIJudgeSettings.model) judged \(judged) of \(review.aiTotal) set\(review.aiTotal == 1 ? "" : "s") with people\(failed)\(held)\(offline) · $\(String(format: "%.4f", review.aiSpent))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    #endif

    private var summary: String {
        let sets = review.visibleSets
        let done = sets.filter { review.isDone($0) }.count
        let photos = sets.reduce(0) { $0 + review.photos(in: $1).count }
        let doneText = done > 0 ? " · \(done) done" : ""
        return "\(sets.count) duplicate set\(sets.count == 1 ? "" : "s")\(doneText) · \(photos) photos"
    }
}
