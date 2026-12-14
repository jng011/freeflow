import UIKit

/// The host field as Hex's typing engine reads it (`KeyboardTextTarget`): the keyboard's `textDocumentProxy`,
/// looked up on every call because UIKit may hand the controller a new one.
@MainActor
final class KBProxyTextTarget: KeyboardTextTarget {
    private let proxy: () -> UITextDocumentProxy?

    init(_ proxy: @escaping () -> UITextDocumentProxy?) { self.proxy = proxy }

    var documentContextBeforeInput: String? { proxy()?.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy()?.documentContextAfterInput }
    var hasText: Bool { proxy()?.hasText ?? false }
    var autocapitalizationType: UITextAutocapitalizationType? { proxy()?.autocapitalizationType ?? nil }
    var autocorrectionType: UITextAutocorrectionType? { proxy()?.autocorrectionType ?? nil }
    var keyboardType: UIKeyboardType? { proxy()?.keyboardType ?? nil }
    var returnKeyType: UIReturnKeyType? { proxy()?.returnKeyType ?? nil }
    var enablesReturnKeyAutomatically: Bool? { proxy()?.enablesReturnKeyAutomatically ?? nil }
    var keyboardAppearance: UIKeyboardAppearance? { proxy()?.keyboardAppearance ?? nil }
    var textContentType: UITextContentType? { proxy()?.textContentType ?? nil }
    var isSecureTextEntry: Bool? { proxy()?.isSecureTextEntry ?? nil }
    var smartQuotesType: UITextSmartQuotesType? { proxy()?.smartQuotesType ?? nil }
    var smartDashesType: UITextSmartDashesType? { proxy()?.smartDashesType ?? nil }
    var selectedText: String? { proxy()?.selectedText }
    var documentIdentifier: UUID? { proxy()?.documentIdentifier }
    func insertText(_ text: String) { proxy()?.insertText(text) }
    func deleteBackward() { proxy()?.deleteBackward() }
    func adjustTextPosition(byCharacterOffset offset: Int) { proxy()?.adjustTextPosition(byCharacterOffset: offset) }

    /// The field kind Hex's rules read: URL, email and number fields type addresses and digits, not words.
    static func fieldKind(_ proxy: UITextDocumentProxy?) -> KeyboardFieldKind {
        guard let proxy else { return .text }
        switch proxy.keyboardType ?? .default {
        case .URL: return .url
        case .emailAddress: return .email
        case .webSearch: return .webSearch
        case .numberPad, .asciiCapableNumberPad, .phonePad, .namePhonePad: return .numberPad
        case .decimalPad: return .decimalPad
        default: break
        }
        if let content = proxy.textContentType ?? nil {
            switch content {
            case .URL: return .url
            case .emailAddress, .username: return .email
            case .oneTimeCode, .telephoneNumber, .creditCardNumber, .postalCode: return .numberPad
            default: break
            }
        }
        return .text
    }
}
