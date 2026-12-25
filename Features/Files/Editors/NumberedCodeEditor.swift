import SwiftUI
import UIKit

/// Shared syntax colours produced by `DocumentCodec.tokenizeSyntax`.
public enum SyntaxPalette {
    public static func color(for kind: SyntaxTokenKind) -> UIColor {
        switch kind {
        case .comment: return .secondaryLabel
        case .string: return .systemGreen
        case .key: return .systemTeal
        case .keyword: return .systemPink
        case .number: return .systemOrange
        case .tag: return .systemBlue
        case .attribute: return .systemIndigo
        case .preprocessor: return .systemPurple
        }
    }

    /// Tokenizes through `DocumentCodec` and applies the token colours. Returns the plain
    /// attributed string when tokenization is over budget or unavailable.
    public static func attributed(
        text: String,
        language: String?,
        baseFont: UIFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    ) -> NSAttributedString {
        let nsText = text as NSString
        let base = NSMutableAttributedString(string: text)
        base.addAttributes(
            [.font: baseFont, .foregroundColor: UIColor.label],
            range: NSRange(location: 0, length: nsText.length)
        )
        guard let language, nsText.length <= DocumentCodec.maxSyntaxLength else { return base }
        guard let tokens = DocumentCodec().tokenizeSyntax(text: text, language: language) else { return base }
        for token in tokens where token.utf16Length > 0 {
            let range = token.nsRange
            guard range.location >= 0, range.location + range.length <= nsText.length else { continue }
            base.addAttribute(.foregroundColor, value: color(for: token.kind), range: range)
        }
        return base
    }
}

/// Read-only syntax-highlighted source view used by the preview panes.
public struct SyntaxHighlightedText: UIViewRepresentable {
    public let text: String
    public let language: String?
    public let baseFont: UIFont

    public init(
        text: String,
        language: String?,
        baseFont: UIFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    ) {
        self.text = text
        self.language = language
        self.baseFont = baseFont
    }

    public func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byCharWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    public func updateUIView(_ uiView: UILabel, context: Context) {
        uiView.attributedText = SyntaxPalette.attributed(text: text, language: language, baseFont: baseFont)
    }
}

/// Editable text with a gutter of real line numbers rebuilt from the current draft.
public struct NumberedCodeEditor: UIViewRepresentable {
    @Binding public var text: String
    public let isEditable: Bool
    public let minHeight: CGFloat
    public let onTextChange: @MainActor (String) -> Void
    /// One-shot selection request (e.g. Find Next): applied once per
    /// `highlightToken` change so later cursor moves are never overridden.
    public let highlightRange: NSRange?
    public let highlightToken: Int

    public init(
        text: Binding<String>,
        isEditable: Bool,
        minHeight: CGFloat = 260,
        highlightRange: NSRange? = nil,
        highlightToken: Int = 0,
        onTextChange: @escaping @MainActor (String) -> Void
    ) {
        self._text = text
        self.isEditable = isEditable
        self.minHeight = minHeight
        self.highlightRange = highlightRange
        self.highlightToken = highlightToken
        self.onTextChange = onTextChange
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear

        let gutter = UILabel()
        gutter.translatesAutoresizingMaskIntoConstraints = false
        gutter.numberOfLines = 0
        gutter.textAlignment = .right
        gutter.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        gutter.textColor = .secondaryLabel
        gutter.isAccessibilityElement = false
        gutter.accessibilityIdentifier = "files.editor.lineNumbers"
        container.addSubview(gutter)

        let textView = UITextView()
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.spellCheckingType = .no
        textView.backgroundColor = .clear
        textView.accessibilityIdentifier = "files.editor.textView"
        textView.delegate = context.coordinator
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        container.addSubview(textView)

        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            gutter.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            gutter.widthAnchor.constraint(equalToConstant: 38),
            textView.leadingAnchor.constraint(equalTo: gutter.trailingAnchor, constant: 4),
            textView.topAnchor.constraint(equalTo: container.topAnchor),
            textView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            textView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        context.coordinator.gutter = gutter
        context.coordinator.textView = textView
        textView.text = text
        context.coordinator.refreshGutter(text: text)
        return container
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        textView.isEditable = isEditable
        if textView.text != text {
            let selection = textView.selectedRange
            textView.text = text
            let length = (text as NSString).length
            textView.selectedRange = NSRange(
                location: min(selection.location, length),
                length: min(selection.length, max(0, length - selection.location))
            )
        }
        if highlightToken != context.coordinator.appliedHighlightToken {
            context.coordinator.appliedHighlightToken = highlightToken
            if let highlightRange {
                let length = (text as NSString).length
                if highlightRange.location >= 0,
                   highlightRange.location + highlightRange.length <= length {
                    textView.selectedRange = highlightRange
                    textView.scrollRangeToVisible(highlightRange)
                    textView.becomeFirstResponder()
                }
            }
        }
        context.coordinator.refreshGutter(text: text)
    }

    public final class Coordinator: NSObject, UITextViewDelegate {
        private let parent: NumberedCodeEditor
        weak var gutter: UILabel?
        weak var textView: UITextView?
        var appliedHighlightToken = 0

        init(_ parent: NumberedCodeEditor) {
            self.parent = parent
        }

        public func textViewDidChange(_ textView: UITextView) {
            let updated = textView.text ?? ""
            // UIKit delivers this on the main thread; hop explicitly so the page's
            // main-actor model update stays isolated.
            MainActor.assumeIsolated {
                parent.text = updated
                parent.onTextChange(updated)
                refreshGutter(text: updated)
            }
        }

        @MainActor
        func refreshGutter(text: String) {
            guard let gutter else { return }
            let index = TextLineIndex(text: text)
            let width = max(2, String(index.lineCount).count)
            var numbers = ""
            numbers.reserveCapacity(index.lineCount * (width + 1))
            for line in 1...max(1, index.lineCount) {
                numbers += String(format: "%\(width)d", line)
                if line < index.lineCount { numbers += "\n" }
            }
            gutter.text = numbers
        }
    }
}
