/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/. */

import Darwin
import UIKit

/// Reads and presses a hosted SwiftUI view from a unit test, the way VoiceOver does.
///
/// SwiftUI gives a hosted view accessibility elements only while an accessibility client runs:
/// without one the hosting view has none, and a button cannot be reached. `withAutomation` turns
/// accessibility automation on for the test, as in-process UI test drivers do (libAccessibility's
/// `_AXSSetAutomationEnabled`; test code only), and puts the previous setting back after, because
/// the simulator keeps it across launches.
@MainActor
enum HostedAccessibility {
    private typealias Get = @convention(c) () -> Int32
    private typealias Set = @convention(c) (Int32) -> Void

    private static let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        guard let library, let symbol = dlsym(library, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    /// The automation switch and the application accessibility switch it turns on with it.
    private static let switches: [(get: Get, set: Set)] = [
        ("_AXSAutomationEnabled", "_AXSSetAutomationEnabled"),
        ("_AXSApplicationAccessibilityEnabled", "_AXSApplicationAccessibilitySetEnabled"),
    ].compactMap { names in
        guard let get = function(names.0, as: Get.self), let set = function(names.1, as: Set.self) else { return nil }
        return (get, set)
    }

    /// Whether automation can be turned on here; a test checks it as its first control.
    static var isAvailable: Bool { switches.count == 2 }

    /// Runs `body` with accessibility automation on, then restores both switches.
    static func withAutomation<T>(_ body: () async throws -> T) async rethrows -> T {
        let before = switches.map { $0.get() }
        if let automation = switches.first { automation.set(1) }
        defer { for (index, entry) in switches.enumerated() { entry.set(before[index]) } }
        return try await body()
    }

    /// The system Reduce Motion switch (libAccessibility's `_AXSReduceMotionEnabled`; test code only).
    private static let reduceMotionSwitch: (get: Get, set: Set)? = {
        guard let get = function("_AXSReduceMotionEnabled", as: Get.self),
              let set = function("_AXSSetReduceMotionEnabled", as: Set.self) else { return nil }
        return (get, set)
    }()

    /// Whether the test can turn Reduce Motion on; a test using `withReduceMotion` checks it first.
    static var canSetReduceMotion: Bool { reduceMotionSwitch != nil }

    /// Runs `body` with the system's Reduce Motion set to `on` (as `UIAccessibility` reports it,
    /// and so SwiftUI's `accessibilityReduceMotion`), then restores it, because the simulator keeps it.
    static func withReduceMotion<T>(_ on: Bool, _ body: () async throws -> T) async rethrows -> T {
        guard let reduceMotionSwitch else { return try await body() }
        let before = reduceMotionSwitch.get()
        reduceMotionSwitch.set(on ? 1 : 0)
        defer { reduceMotionSwitch.set(before) }
        return try await body()
    }

    /// The label and value of every element `identifier` under `view`.
    static func labelsAndValues(of identifier: String, in view: UIView) -> [(label: String?, value: String?)] {
        elements(under: view).filter { Self.identifier(of: $0) == identifier }
            .map { ($0.accessibilityLabel, $0.accessibilityValue) }
    }

    /// Every accessibility element and view under `root`, depth first.
    static func elements(under root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var seen = Swift.Set<ObjectIdentifier>()
        func walk(_ element: NSObject, depth: Int) {
            guard depth < 60, seen.insert(ObjectIdentifier(element)).inserted else { return }
            found.append(element)
            var children = (element.accessibilityElements as? [NSObject]) ?? []
            let count = element.accessibilityElementCount()
            if children.isEmpty, count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            }
            if let view = element as? UIView { children += view.subviews }
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    /// The labels VoiceOver can read under `view`: the label of each element `spokenElements(under:)` finds.
    /// A view that is not an accessibility element is never read, even when it has a label: a system image view
    /// inside the chat carried the text of an old picture of the screen ("Sending ·, Summarizing" after the bubble
    /// said "Sent"), and reading it made the chat tests fail in some builds only.
    static func labels(in view: UIView) -> [String] {
        spokenElements(under: view).compactMap { $0.accessibilityLabel }.filter { !$0.isEmpty }
    }

    /// The accessibility elements VoiceOver traverses under `root`, depth first, by its rules:
    /// - an accessibility element is read, and VoiceOver does not go into it;
    /// - a container's children are its accessibility elements when it lists any, else its subviews;
    /// - a subtree is skipped when it sets `accessibilityElementsHidden`, or its view is hidden or fully
    ///   transparent (alpha under 0.01, the cut-off UIKit's hit testing also uses);
    /// - a visible subview that sets `accessibilityViewIsModal` hides its siblings (the last such one wins).
    static func spokenElements(under root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var seen = Swift.Set<ObjectIdentifier>()
        func skipped(_ element: NSObject) -> Bool {
            if element.accessibilityElementsHidden { return true }
            guard let view = element as? UIView else { return false }
            return view.isHidden || view.alpha < 0.01
        }
        func walk(_ element: NSObject, depth: Int) {
            guard depth < 60, seen.insert(ObjectIdentifier(element)).inserted, !skipped(element) else { return }
            if element.isAccessibilityElement {
                found.append(element)
                return
            }
            var children = (element.accessibilityElements as? [NSObject]) ?? []
            let count = element.accessibilityElementCount()
            if children.isEmpty, count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            }
            if children.isEmpty, let view = element as? UIView {
                let modal = view.subviews.last { $0.accessibilityViewIsModal && !skipped($0) }
                children = modal.map { [$0] } ?? view.subviews
            }
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    /// An element's identifier. SwiftUI's elements answer `accessibilityIdentifier` without
    /// declaring `UIAccessibilityIdentification`, so a protocol cast misses them: ask by selector.
    static func identifier(of element: NSObject) -> String? {
        let getter = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        guard element.responds(to: getter) else { return nil }
        return element.perform(getter)?.takeUnretainedValue() as? String
    }

    /// The identifiers under `view`, for a failure message.
    static func identifiers(in view: UIView) -> [String] {
        elements(under: view).compactMap { identifier(of: $0) }.filter { !$0.isEmpty }
    }

    /// Activates the element `identifier` under `view`, as a VoiceOver double tap does: a SwiftUI
    /// button runs its action. Returns whether the element was found and took the activation.
    static func activate(_ identifier: String, in view: UIView) -> Bool {
        guard let element = elements(under: view).first(where: { Self.identifier(of: $0) == identifier })
        else { return false }
        return element.accessibilityActivate()
    }

    /// The first element that reads as `label`. On iOS 26 a bar button's container has the label too,
    /// but isn't an element and takes no activation.
    static func element(labelled label: String, in view: UIView) -> NSObject? {
        elements(under: view).first { $0.isAccessibilityElement && $0.accessibilityLabel == label }
    }

    /// `activate`, of the first element that reads as `label`.
    static func activate(labelled label: String, in view: UIView) -> Bool {
        element(labelled: label, in: view)?.accessibilityActivate() ?? false
    }

    /// Performs the named action of the element `identifier` under `view`, as VoiceOver's actions
    /// rotor does. Returns whether the element and its action were found and the action ran.
    static func perform(_ action: String, on identifier: String, in view: UIView) -> Bool {
        guard let element = elements(under: view).first(where: { Self.identifier(of: $0) == identifier }),
              let custom = element.accessibilityCustomActions?.first(where: { $0.name == action })
        else { return false }
        return run(custom)
    }

    /// The names of the actions every element under `view` offers VoiceOver, in element order.
    static func actionNames(in view: UIView) -> [String] {
        elements(under: view).flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
    }

    /// Performs the named action of the first element under `view` that offers it, as VoiceOver's
    /// actions rotor does. Returns whether an element offered it and the action ran.
    static func perform(_ action: String, in view: UIView) -> Bool {
        for element in elements(under: view) {
            if let custom = element.accessibilityCustomActions?.first(where: { $0.name == action }) {
                return run(custom)
            }
        }
        return false
    }

    private static func run(_ custom: UIAccessibilityCustomAction) -> Bool {
        if let handler = custom.actionHandler { return handler(custom) }
        guard let target = custom.target as? NSObject, target.responds(to: custom.selector) else { return false }
        _ = target.perform(custom.selector, with: custom)
        return true
    }
}
