/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The coloured rows above the inbox's list: as the top row, each colours only itself, never the
/// navigation and status bars above it (#376).
@Suite("Colour of the inbox's top rows", .serialized)
@MainActor
struct InboxTopRowTintTests {
    enum Row: CaseIterable {
        case usage, signIn, refusedChange, waitingChange, failedChange, madeChange, trial

        @MainActor var view: AnyView {
            switch self {
            case .usage: AnyView(UsageThrottleBanner(kind: .upgradeToPro) {})
            case .signIn: AnyView(SignInAgainBanner(emailAddress: "ann@example.com") {})
            case .refusedChange:
                AnyView(RefusedMailChangeBanner(
                    entry: RefusedMailChanges(
                        id: "acc", changes: [RefusedMailChange(action: "archive", subject: "Planning", emailCount: 1)]),
                    email: "ann@example.com") {})
            case .waitingChange:
                AnyView(WaitingCalendarChangeBanner(
                    change: WaitingCalendarChange(id: "op", title: "Planning", reason: .mailboxFull)))
            case .failedChange: AnyView(Self.late(.refused))
            case .madeChange: AnyView(Self.late(.made))
            case .trial: AnyView(InboxTrialReminder(text: "Your trial ends soon"))
            }
        }

        @MainActor private static func late(_ kind: CalendarFailureKind) -> LateCalendarFailureBanner {
            LateCalendarFailureBanner(
                failure: LateCalendarFailure(id: "op", title: "Planning", kind: kind), onDismiss: {}, onExport: { [] })
        }
    }

    /// The bars' height above the row, and the page behind it: a colour no row has.
    private static let bars: CGFloat = 80
    private static let page = Color(red: 0, green: 1, blue: 0)

    @Test("As the top row it colours itself and not the bars above it", arguments: Row.allCases)
    func coloursOnlyItself(_ row: Row) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 400)
        window.overrideUserInterfaceStyle = .light
        let controller = UIHostingController(rootView: ZStack {
            Self.page.ignoresSafeArea()
            VStack(spacing: 0) {
                row.view
                Spacer()
            }
        })
        controller.additionalSafeAreaInsets.top = Self.bars
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        let top = controller.view.safeAreaInsets.top
        #expect(top >= Self.bars, "control: there are bars above the row")

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        // At the left edge, where no row has text or a symbol.
        let page = try Self.pixel(of: image, y: 395)
        let bar = try Self.pixel(of: image, y: Int(top) - 4)
        let own = try Self.pixel(of: image, y: Int(top) + 6)
        #expect(own != page, "control: the row has a colour of its own")
        #expect(bar == page, "the row's colour runs into the bars")
    }

    @Test("The inbox's error row, written in the inbox itself, does the same")
    func errorRow() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TabMail/Views/Inbox/InboxView.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        #expect(source.contains(".background(Theme.errorBg, ignoresSafeAreaEdges: [])"))
        #expect(!source.contains(".background(Theme.errorBg)"))
    }

    /// The colour of one pixel near the left edge.
    private static func pixel(of image: UIImage, y: Int) throws -> [UInt8] {
        let one = try #require(image.cgImage?.cropping(to: CGRect(x: 3, y: y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try #require(drawn)
        return bytes
    }
}
