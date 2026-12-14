import UIKit

/// Opens a URL (Free Flow's own `freeflow://` links) from the keyboard extension.
///
/// From Hex's `HEXKeyboard/ContainingAppOpener.swift` (github.com/anomalyco/hex at 052ae25, MIT, Copyright (c)
/// 2026 Christopher Langton), unchanged but for the name: keyboard extensions get no working URL opener (SwiftUI `Link`, the
/// `openURL` action and `extensionContext.open` silently do nothing), but the process still has a
/// `UIApplication` at the end of its responder chain whose `open(_:options:completionHandler:)` works. That
/// method is unavailable to extensions at compile time, so it is called through the Objective-C runtime
/// (`openURL:` alone is a no-op since iOS 18). When the responder chain doesn't reach it (a view not in a
/// window yet), `sharedApplication` is asked instead.
@MainActor
enum KBAppOpener {
    private typealias OpenFunction = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void

    @discardableResult
    static func open(_ url: URL, from responder: UIResponder) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard let application = application(from: responder), application.responds(to: selector) else {
            return false
        }
        let implementation = application.method(for: selector)
        let open = unsafeBitCast(implementation, to: OpenFunction.self)
        open(application, selector, url as NSURL, NSDictionary(), nil)
        return true
    }

    private static func application(from responder: UIResponder) -> UIResponder? {
        var current: UIResponder? = responder
        while let candidate = current {
            if candidate.isKind(of: UIApplication.self) { return candidate }
            current = candidate.next
        }
        return (UIApplication.self as AnyObject).value(forKey: "sharedApplication") as? UIResponder
    }
}
