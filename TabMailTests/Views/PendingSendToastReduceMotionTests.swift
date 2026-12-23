/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import SwiftUI
import Testing
import UIKit
@testable import TabMail

/// The undo-send toast under the system's Reduce Motion (#1075): nothing in it moves on its own between
/// two whole seconds, it arrives where it stays, and its Undo ends at the same instant as with motion.
@Suite("Undo-send toast under Reduce Motion", .serialized, .processGlobalState)
@MainActor
struct PendingSendToastReduceMotionTests {
    private struct Probe: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View { Text("probe").accessibilityLabel(Self.label(reduceMotion)) }
        static func label(_ on: Bool) -> String { on ? "probe: on" : "probe: off" }
    }

    /// The presenter as RootView mounts it, with RootView's animation on the toast.
    private struct Root: View {
        var body: some View {
            Color.white.ignoresSafeArea()
                .modifier(PendingSendToastPresenter())
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: PendingSendService.shared.visibleToast?.id)
        }
    }

    /// Runs `body` in a window whose views read Reduce Motion as `on`.
    private static func withWindow(reduceMotion on: Bool, _ body: @MainActor (UIWindow) async throws -> Void) async throws {
        #expect(HostedAccessibility.isAvailable && HostedAccessibility.canSetReduceMotion, "control: the test can set Reduce Motion")
        try await HostedAccessibility.withAutomation { @MainActor in
            try await HostedAccessibility.withReduceMotion(on) { @MainActor in
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: 393, height: 300)
                window.overrideUserInterfaceStyle = .light
                window.backgroundColor = .white
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }
                let probe = UIHostingController(rootView: Probe())
                window.rootViewController = probe
                window.makeKeyAndVisible()
                try await ChatReplyRecoveryTests.waitUntil { HostedAccessibility.labels(in: probe.view).contains(Probe.label(on)) }
                #expect(HostedAccessibility.labels(in: probe.view).contains(Probe.label(on)), "control: a hosted view reads the setting")
                try await body(window)
            }
        }
    }

    private static func pending(undoFor seconds: TimeInterval) -> PendingSendService.Pending {
        PendingSendService.Pending(
            id: "toast-motion", draftId: "d", instanceEpoch: "E1", toSummary: "To: someone@example.com",
            presentedAt: Date(), holdUntil: Date().addingTimeInterval(SyncConfig.outboxClaimBufferSeconds + seconds))
    }

    private static func pixels(of view: UIView) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        let cg = try #require(image.cgImage)
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        #expect(drawn, "control: the picture was read")
        return (bytes, width, height)
    }

    @Test("The bar steps at most once in most of a second under Reduce Motion, and drains all the time with motion; both reach Message queued",
          arguments: [true, false])
    func barDoesNotDrainContinuously(reduceMotion: Bool) async throws {
        try await Self.withWindow(reduceMotion: reduceMotion) { window in
            let toast = Self.pending(undoFor: 3)
            let controller = UIHostingController(rootView: PendingSendToast(pending: toast, onUndo: {}, onDismiss: {}))
            controller.view.backgroundColor = .white
            window.rootViewController = controller
            try await Task.sleep(for: .milliseconds(300))
            #expect(HostedAccessibility.labels(in: controller.view).contains("Undo"), "control: Undo is offered")

            var looks: [[UInt8]] = []
            let end = Date().addingTimeInterval(0.8)
            while Date() < end {
                let look = try Self.pixels(of: controller.view).bytes
                if looks.last != look { looks.append(look) }
                try await Task.sleep(for: .milliseconds(50))
            }
            if reduceMotion {
                #expect(looks.count <= 2, "the toast changed \(looks.count - 1) times in 0.8 s")
            } else {
                #expect(looks.count >= 4, "control: with motion the bar drains continuously, \(looks.count) looks")
            }
            // The bar still tells the time: two seconds on, it is shorter.
            try await Task.sleep(for: .seconds(max(0, toast.undoDeadline.timeIntervalSinceNow - 0.5)))
            let later = try Self.pixels(of: controller.view).bytes
            #expect(later != looks.first, "the bar stepped down")
            try await Task.sleep(for: .seconds(max(0, toast.undoDeadline.timeIntervalSinceNow) + 0.5))
            let labels = HostedAccessibility.labels(in: controller.view)
            #expect(labels.contains("Message queued") && !labels.contains("Undo"), "Undo ends at its deadline: \(labels)")
        }
    }

    @Test("The toast fades in where it stays under Reduce Motion, and slides in with motion", arguments: [true, false])
    func toastArrivesInPlace(reduceMotion: Bool) async throws {
        try await Self.withWindow(reduceMotion: reduceMotion) { window in
            let service = PendingSendService.shared
            service.dismiss()
            defer {
                service.dismiss()
                service.resetUndoOwnersForTesting()
            }
            let controller = UIHostingController(rootView: Root())
            window.rootViewController = controller
            try await Task.sleep(for: .milliseconds(300))
            /// The highest row with ink in the middle column of the screen; nil while the toast is not drawn.
            @MainActor func top() throws -> Int? {
                let picture = try Self.pixels(of: controller.view)
                return (0..<picture.height).first { row in
                    picture.bytes[(row * picture.width + picture.width / 2) * 4] < 250
                }
            }
            let before = try top()
            #expect(before == nil, "control: nothing is drawn before the send")
            service.present(outboxId: "toast-motion", draftId: "d", instanceEpoch: "E1", toSummary: "To: someone@example.com",
                            holdUntil: Date().addingTimeInterval(SyncConfig.outboxClaimBufferSeconds + 5))
            var tops: [Int] = []
            let end = Date().addingTimeInterval(1)
            while Date() < end {
                if let row = try top() { tops.append(row) }
                try await Task.sleep(for: .milliseconds(10))
            }
            let final = try #require(tops.last, "control: the toast is drawn")
            let farthest = tops.map { abs($0 - final) }.max() ?? 0
            // Its soft shadow darkens as it fades in, which moves the first inked row by a few points.
            if reduceMotion {
                #expect(farthest <= 12, "the toast moved \(farthest) points: \(tops)")
            } else {
                #expect(farthest > 20, "control: with motion it slides in: \(tops)")
            }
        }
    }
}
