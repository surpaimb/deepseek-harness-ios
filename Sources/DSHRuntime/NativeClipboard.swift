import Foundation

public enum NativeClipboardError: Error, Equatable, LocalizedError, Sendable {
    case noText
    case textTooLarge

    public var errorDescription: String? {
        switch self {
        case .noText: return "There is no text to paste or copy."
        case .textTooLarge: return "Clipboard text exceeds 64 KiB."
        }
    }
}

public struct NativeClipboardText: Equatable, Sendable {
    public static let maximumUTF8Bytes = 64 * 1024
    public let value: String

    public init(_ value: String) throws {
        guard !value.isEmpty else { throw NativeClipboardError.noText }
        guard value.utf8.count <= Self.maximumUTF8Bytes else { throw NativeClipboardError.textTooLarge }
        self.value = value
    }
}

#if os(iOS)
import SwiftUI
import UIKit

@MainActor
public enum NativeClipboard {
    /// Copies a selected value after the user requests Copy in the host UI.
    public static func copy(_ text: NativeClipboardText) {
        copy(text, to: .general)
    }

    static func copy(_ text: NativeClipboardText, to pasteboard: UIPasteboard) {
        pasteboard.setObjects([text.value as NSString], localOnly: true, expirationDate: Date().addingTimeInterval(300))
    }
}

/// Imports plain text only after the system paste button is tapped.
@available(iOS 16.0, *)
public struct NativeClipboardPasteButton: View {
    private let onPaste: @MainActor (Result<NativeClipboardText, NativeClipboardError>) -> Void

    public init(onPaste: @escaping @MainActor (Result<NativeClipboardText, NativeClipboardError>) -> Void) {
        self.onPaste = onPaste
    }

    public var body: some View {
        PasteButton(payloadType: String.self) { strings in
            do {
                onPaste(.success(try NativeClipboardText(strings.first ?? "")))
            } catch let error as NativeClipboardError {
                onPaste(.failure(error))
            } catch {
                onPaste(.failure(.noText))
            }
        }
    }
}
#endif
