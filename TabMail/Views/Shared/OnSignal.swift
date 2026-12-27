/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI

extension View {
    /// Hears the app signal `name` as it is posted. Never `.receive(on:)` on the publisher of an
    /// `.onReceive`: the signal then arrives one step later, and a redraw of the view in between
    /// can replace the subscription and drop it (#2294).
    ///
    /// Posted on the main thread, `perform` runs inside the post. Posted on another thread, SwiftUI
    /// itself brings it to the main one a step later, and a redraw in between doesn't drop it (tried
    /// on iOS 26.0, 26.5 and 27.2; pinned by `SignalNotLostTests`).
    func onSignal(_ name: Notification.Name, perform: @escaping @MainActor (Notification) -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: name), perform: perform)
    }
}
