import UIKit

/// The test host runs the app's own `RootView`, in a window of its own. An earlier suite can leave it on
/// its mail screens, and then it hears the app's signals beside the screens under test and takes a mail
/// link before them. The app itself has one window (`UIApplicationSupportsMultipleScenes` is false).
@MainActor
enum TestHostRoot {
    /// `body` with no app screen up but the test's own; the host's root comes back after it. SwiftUI lets
    /// go of a root a moment after it leaves the window: a link opened before that was still taken by it.
    static func setAside(during body: @MainActor () async throws -> Void) async throws {
        let host = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first
        let root = host?.rootViewController
        host?.rootViewController = UIViewController()
        defer { host?.rootViewController = root }
        try await ThreadChatTests.settle()
        try await body()
    }
}
