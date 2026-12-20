//
//  PhotoThumbnailView.swift
//  Camera Roll Cleaner
//
//  Loads and displays a single thumbnail image for a photo library asset.
//
//  Only ever uses the copy already on the phone (PhotoLoading.onPhone) —
//  never waits on an iCloud download, so a weak connection can't leave
//  thumbnails blank. On a train's Wi-Fi they once went grey while a stuck
//  download held up the requests behind it.
//

import Photos
import SwiftUI

struct PhotoThumbnailView: View {
    let asset: PHAsset
    let targetSize: CGSize

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.2))
            }
        }
        .task(id: asset.localIdentifier) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        image = await PhotoLoading.onPhone(asset, targetSize: targetSize, contentMode: .aspectFill).image
    }
}
