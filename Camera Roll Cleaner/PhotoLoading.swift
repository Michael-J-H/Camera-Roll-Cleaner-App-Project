//
//  PhotoLoading.swift
//  Camera Roll Cleaner
//
//  The one place the app asks Photos for a picture of a photo — so every
//  part of the app handles photos stored in iCloud the same way.
//
//  Background (see the brief: "Scanning must work from the copies on the
//  phone"): with "Optimise iPhone Storage" on, full photos live in iCloud and
//  the phone keeps smaller copies, sometimes only a 120px thumbnail. On a
//  weak connection (it happened on a train's Wi-Fi) downloads fail or hang —
//  and one hung download held up others behind it. So:
//  - `onPhone` never downloads: it hands back the best copy already on the
//    phone, however small, straight away. The scan, the review grid and the
//    first moment of the full-size viewer use it.
//  - `download` fetches from iCloud, at most two at a time across the whole
//    app, and gives up after a time limit — actively cancelling the request,
//    so nothing waits forever.
//

import Photos
import UIKit

nonisolated enum PhotoLoading {
    /// What one request to Photos came back with.
    struct Answer {
        var image: UIImage?
        var error: String?
        /// It needed iCloud and the download failed, timed out, or wasn't
        /// allowed — the sign of a weak connection.
        var networkFailure = false
        /// iOS marked the result as a lower-quality stand-in.
        var degraded = false
    }

    static let downloadTimeout: TimeInterval = 15

    /// The best copy already on the phone — no download, works offline.
    /// `small` = less than half the size asked for (for example the 120px
    /// thumbnail when 512px was asked for): fine for spotting duplicates, not
    /// for judging faces or sharpness.
    static func onPhone(_ asset: PHAsset, targetSize: CGSize, contentMode: PHImageContentMode = .aspectFit) async -> (image: UIImage?, small: Bool, degraded: Bool) {
        let wanted = max(targetSize.width, targetSize.height)
        // "High quality" mode only answers if a decent copy is on the phone;
        // "fast" mode settles for whatever there is, however small.
        let best = await request(asset, targetSize: targetSize, allowNetwork: false, fast: false, contentMode: contentMode)
        if let image = best.image, pixels(image) >= wanted / 2 {
            return (image, false, best.degraded)
        }
        let fallback = best.image != nil ? best : await request(asset, targetSize: targetSize, allowNetwork: false, fast: true, contentMode: contentMode)
        return (fallback.image, fallback.image != nil, fallback.degraded)
    }

    /// Downloads from iCloud if needed — at most two at a time across the
    /// app, each given up after `timeout`.
    static func download(_ asset: PHAsset, targetSize: CGSize, timeout: TimeInterval = downloadTimeout) async -> Answer {
        await DownloadSlots.shared.acquire()
        let answer = await request(asset, targetSize: targetSize, allowNetwork: true, timeout: timeout)
        await DownloadSlots.shared.release()
        return answer
    }

    /// One request to Photos, optionally given up after `timeout` seconds.
    /// Both modes give exactly one answer per request.
    static func request(_ asset: PHAsset, targetSize: CGSize, allowNetwork: Bool,
                        timeout: TimeInterval? = nil, fast: Bool = false,
                        contentMode: PHImageContentMode = .aspectFit,
                        manager: PHImageManager = .default()) async -> Answer {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = allowNetwork
        options.deliveryMode = fast ? .fastFormat : .highQualityFormat
        return await withCheckedContinuation { continuation in
            let once = AnswerOnce(continuation)
            let requestID = manager.requestImage(for: asset, targetSize: targetSize, contentMode: contentMode, options: options) { image, info in
                if let image {
                    once.resume(Answer(image: image, degraded: (info?[PHImageResultIsDegradedKey] as? Bool) == true))
                    return
                }
                let error = info?[PHImageErrorKey] as? NSError
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true
                let networkFailure = inCloud
                    || (error?.domain == PHPhotosErrorDomain
                        && [PHPhotosError.networkError.rawValue, PHPhotosError.networkAccessRequired.rawValue].contains(error?.code ?? 0))
                let reason = error?.localizedDescription
                    ?? ((info?[PHImageCancelledKey] as? Bool) == true ? "request cancelled" : inCloud ? "only in iCloud" : nil)
                once.resume(Answer(error: reason, networkFailure: networkFailure))
            }
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    manager.cancelImageRequest(requestID)
                    once.resume(Answer(error: "download timed out after \(Int(timeout))s", networkFailure: true))
                }
            }
        }
    }

    /// Longest side in pixels.
    static func pixels(_ image: UIImage) -> CGFloat {
        max(image.size.width, image.size.height) * image.scale
    }
}

/// Hands a request's answer back exactly once — whichever comes first, the
/// answer or the timeout.
nonisolated private final class AnswerOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PhotoLoading.Answer, Never>?

    init(_ continuation: CheckedContinuation<PhotoLoading.Answer, Never>) {
        self.continuation = continuation
    }

    func resume(_ answer: PhotoLoading.Answer) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: answer)
    }
}

/// At most two iCloud downloads at a time, app-wide. Bursts of parallel
/// downloads (the AI judging ran five sets at once) made a weak connection
/// worse.
private actor DownloadSlots {
    static let shared = DownloadSlots()
    private var free = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if free > 0 {
            free -= 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
