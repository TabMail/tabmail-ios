/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

/// The person's photo from the user's Contacts when access is already granted and their contact
/// has one (`ContactPhotoStore`), otherwise initials in a circle of the person's color. The initials
/// show first; the photo swaps in once its lookup, off the main thread, finds it.
struct ChatAvatar: View {
    let person: ChatThread.Person
    let size: CGFloat
    /// The photo last found, with the address it belongs to, so a reused view never shows another
    /// person's photo.
    @State private var loaded: Loaded?

    private struct Loaded {
        let address: String
        let image: UIImage?
    }

    /// Restarts the lookup for another person, or when Contacts change.
    private struct LookupKey: Equatable {
        let address: String
        let generation: Int
    }

    static func color(for person: ChatThread.Person) -> Color {
        Palette.chatPersonColors[person.colorIndex(count: Palette.chatPersonColors.count)]
    }

    private var photo: UIImage? {
        if let loaded, loaded.address == person.address { return loaded.image }
        return ContactPhotoStore.shared.cachedPhoto(for: person.address)
    }

    var body: some View {
        // A ZStack, not a Group: a Group gives its modifiers to each branch, so the swap from the
        // initials to the photo would start the lookup task again.
        ZStack {
            if let photo {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Text(person.initials)
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Self.color(for: person)))
            }
        }
        .accessibilityHidden(true)
        .task(id: LookupKey(address: person.address, generation: ContactPhotoStore.shared.generation)) {
            let address = person.address
            let image = await ContactPhotoStore.shared.photo(for: address)
            // A lookup cancelled by a newer one (another person, or a change in Contacts) may finish
            // last; its answer would put back an old photo.
            guard !Task.isCancelled else { return }
            loaded = Loaded(address: address, image: image)
        }
    }
}
