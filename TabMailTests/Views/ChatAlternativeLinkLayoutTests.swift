/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// ADR-IOS-114 decision 10 (amended 2026-12-03, owner's simulator smoke): the line under the AI
/// Suggestion that offers the other reply (`ChatAlternativeLink`), drawn for real.
///
/// THE SYSTEM PROPERTIES pinned here:
///  1. A reply that wraps keeps its lines aligned with its own start: the second line begins where
///     the reply's first word begins, after the gray "or", not under "or" and not hung at the
///     trailing edge.
///  2. The block stays at the trailing edge of its row: a short reply ends at the row's right edge,
///     with the gray "or" before it on the same line.
@Suite("The other reply's line under the AI Suggestion, drawn")
@MainActor
struct ChatAlternativeLinkLayoutTests {
    /// The row's width, in points: narrow enough that `wrapping` takes two lines.
    private static let width: CGFloat = 240
    private static let scale: CGFloat = 2
    /// About a line and a half at the link's font in `width`; no descenders, so the lines' ink
    /// never touches and each line is its own band of rows.
    private static let wrapping = "Thanks Sam that works for me and I will be there at noon"
    private static let short = "Sounds fine"
    /// How far two edges may differ, in points: anti-aliasing and glyph side bearings.
    private static let tolerance: CGFloat = 2

    /// A rendered bitmap, read as straight sRGB.
    private struct Bitmap {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        func rgba(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            let i = (y * width + x) * 4
            let a = Double(bytes[i + 3]) / 255
            guard a > 0 else { return (0, 0, 0, 0) }
            return (Double(bytes[i]) / 255 / a, Double(bytes[i + 1]) / 255 / a, Double(bytes[i + 2]) / 255 / a, a)
        }

        /// Ink of the link's blue (`Theme.accent`, light mode): clearly more blue than red.
        func isBlue(_ x: Int, _ y: Int) -> Bool {
            let p = rgba(x, y)
            return p.a > 0.35 && p.b - p.r > 0.3
        }

        /// Ink of the gray "or" (`Theme.textSecondary`): no hue.
        func isGray(_ x: Int, _ y: Int) -> Bool {
            let p = rgba(x, y)
            return p.a > 0.35 && abs(p.b - p.r) < 0.1 && abs(p.g - p.r) < 0.1
        }

        /// The runs of rows that hold any ink, top to bottom: one per text line.
        func lineBands() -> [ClosedRange<Int>] {
            var bands: [ClosedRange<Int>] = []
            var start: Int?
            for y in 0..<height {
                let inked = (0..<width).contains { rgba($0, y).a > 0.35 }
                if inked, start == nil { start = y }
                if !inked, let s = start { bands.append(s...(y - 1)); start = nil }
            }
            if let s = start { bands.append(s...(height - 1)) }
            return bands
        }

        /// The leftmost column in `rows` where `test` holds, in points; nil when it never does.
        func leftmost(in rows: ClosedRange<Int>, scale: CGFloat, where test: (Int, Int) -> Bool) -> CGFloat? {
            for x in 0..<width where rows.contains(where: { test(x, $0) }) { return CGFloat(x) / scale }
            return nil
        }

        /// The rightmost column with any ink, in points.
        func rightmostInk(scale: CGFloat) -> CGFloat? {
            for x in stride(from: width - 1, through: 0, by: -1) where (0..<height).contains(where: { rgba(x, $0).a > 0.35 }) {
                return CGFloat(x + 1) / scale
            }
            return nil
        }
    }

    /// The link for `reply` in a row `width` wide, at the row's trailing edge as in
    /// `ChatSuggestionBubble`, in light mode.
    private static func render(_ reply: String) throws -> Bitmap {
        let link = ChatAlternativeLink(reply: reply, wordsKey: "alt-layout-\(UUID().uuidString)", put: {})
        let renderer = ImageRenderer(content: link
            .frame(width: width, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, .large))
        renderer.scale = scale
        let image = try #require(renderer.cgImage, "rendered")
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Bitmap(width: w, height: h, bytes: bytes)
    }

    @Test("A wrapped reply's second line starts where the reply's first word starts, after the gray or")
    func wrappedLineAlignsWithTheReply() throws {
        let bitmap = try Self.render(Self.wrapping)
        let bands = bitmap.lineBands()
        #expect(bands.count == 2, "control: the reply wraps onto exactly two lines (bands \(bands))")
        guard bands.count == 2 else { return }
        let first = bands[0], second = bands[1]
        let firstGray = bitmap.leftmost(in: first, scale: Self.scale, where: bitmap.isGray)
        let firstBlue = bitmap.leftmost(in: first, scale: Self.scale, where: bitmap.isBlue)
        let secondBlue = bitmap.leftmost(in: second, scale: Self.scale, where: bitmap.isBlue)
        let secondGray = bitmap.leftmost(in: second, scale: Self.scale, where: bitmap.isGray)
        let orStart = try #require(firstGray, "the gray or is on the first line")
        let replyStart = try #require(firstBlue, "the reply starts on the first line")
        let wrappedStart = try #require(secondBlue, "the reply goes on in the second line")
        #expect(orStart < replyStart, "or comes before the reply")
        #expect(secondGray == nil, "no gray on the second line")
        let gap = abs(wrappedStart - replyStart)
        #expect(gap <= Self.tolerance,
                "the second line starts under the reply's first word: reply at \(replyStart), wrapped line at \(wrappedStart)")
    }

    @Test("A short reply stays at the row's trailing edge, with the gray or before it on one line")
    func shortReplyStaysTrailing() throws {
        let bitmap = try Self.render(Self.short)
        let bands = bitmap.lineBands()
        #expect(bands.count == 1, "one line (bands \(bands))")
        guard let line = bands.first else { return }
        let rightmost = bitmap.rightmostInk(scale: Self.scale)
        let right = try #require(rightmost, "ink drawn")
        #expect(right >= Self.width - Self.tolerance, "the line ends at the row's right edge: \(right) of \(Self.width)")
        let lineGray = bitmap.leftmost(in: line, scale: Self.scale, where: bitmap.isGray)
        let lineBlue = bitmap.leftmost(in: line, scale: Self.scale, where: bitmap.isBlue)
        let orStart = try #require(lineGray, "the gray or is drawn")
        let replyStart = try #require(lineBlue, "the reply is drawn")
        #expect(orStart < replyStart, "or comes before the reply")
        #expect(orStart > Self.width / 2, "the short line sits at the trailing side, not the leading edge: or at \(orStart)")
    }
}
