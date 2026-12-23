/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import TipKit

/// The reply field's drag tip in the space above the field (ADR-IOS-114 decision 22): the whole
/// card, or nothing while it does not fit, still eligible for its one showing.
///
/// `ViewThatFits` measures the card without showing it, but keeps the refused card in the
/// accessibility tree, where VoiceOver reads a tip nobody sees (#1255), and hiding it there did not
/// take. So the card leaves the view once it is refused, and is offered again, and measured again,
/// when what decides whether it fits changes.
struct ChatFieldDragTipPlace: View {
    /// The header's bottom and the field stack's top, in the chat's space.
    let roomTop: CGFloat
    let roomBottom: CGFloat

    /// What decides whether the card fits.
    private struct Space: Hashable {
        let height: CGFloat
        let width: CGFloat
        let typeSize: DynamicTypeSize
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0
    /// The space the card was last refused in.
    @State private var refused: Space?
    /// The tip ended, whatever ended it.
    @State private var ended = false

    /// None until both ends are measured.
    private var room: CGFloat {
        let room = roomBottom - roomTop
        return room.isFinite ? max(0, room) : 0
    }

    private var space: Space { Space(height: room, width: width, typeSize: typeSize) }

    var body: some View {
        // The tip hangs by its bottom from a zero-height anchor, so it grows upward from there
        // whatever its height. A custom top alignment guide on the TipView itself did not take: the
        // tip was drawn from the stack's top down, over the field.
        Color.clear
            .frame(height: 0)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay(alignment: .bottom) {
                Group {
                    if ended || refused == space {
                        Color.clear.frame(height: 0)
                    } else {
                        ViewThatFits(in: .vertical) {
                            TipView(ChatFieldDragTip(), arrowEdge: .bottom)
                                .fixedSize(horizontal: false, vertical: true)
                                // Debug UI tests only: where the whole card is (`ChatFieldDragMarker`).
                                .modifier(ChatFieldDragMarker.TipCard(roomTop: roomTop, roomBottom: roomBottom))
                            // Appears only when the card does not fit, and once per space, as the
                            // space can change again while it shows. Not `onChange(initial:)`: that
                            // also runs for the candidate not picked, and refused every card.
                            Color.clear.frame(height: 0)
                                .onAppear { refused = space }
                                .id(space)
                        }
                    }
                }
                .frame(height: room, alignment: .bottom)
            }
            // The card leaves by this view's own state. Left to `TipView`, it stayed up after a tap on
            // the field (#2092): the tip ends while the keyboard changes the room, and the card on
            // screen missed it.
            .task {
                for await status in ChatFieldDragTip().statusUpdates {
                    if case .invalidated = status { withAnimation { ended = true } }
                }
            }
            // Debug UI tests only: the tip waits for room (`ChatFieldDragMarker`).
            .modifier(ChatFieldDragMarker.TipWait(isWaiting: refused == space))
    }
}
