import DSHRuntime
import UIKit

@MainActor
final class ShareViewController: UIViewController {
    private let status = UILabel()
    private let confirm = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private var capture: Task<Void, Never>?
    private let configuration = Bundle(for: ShareViewController.self)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 320, height: 136)
        status.text = configuration.object(forInfoDictionaryKey: "DSHShareTitle") as? String ?? "Save to DSH Inbox"
        status.textAlignment = .center
        status.numberOfLines = 0

        cancel.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancel.accessibilityLabel = "Cancel"
        cancel.accessibilityIdentifier = "share-inbox-cancel"
        cancel.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
        confirm.setImage(UIImage(systemName: "tray.and.arrow.down"), for: .normal)
        confirm.accessibilityLabel = "Save to Inbox"
        confirm.accessibilityIdentifier = "share-inbox-save"
        confirm.addTarget(self, action: #selector(saveShare), for: .touchUpInside)
        for button in [cancel, confirm] {
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }

        let buttons = UIStackView(arrangedSubviews: [cancel, confirm])
        buttons.spacing = 24
        let column = UIStackView(arrangedSubviews: [status, buttons])
        column.axis = .vertical
        column.alignment = .center
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            column.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            column.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        capture?.cancel()
    }

    @objc private func saveShare() {
        guard let context = extensionContext, capture == nil else { return }
        confirm.isEnabled = false
        status.text = "Saving…"
        capture = Task {
            defer { capture = nil; confirm.isEnabled = true; cancel.isEnabled = true }
            do {
                guard let group = configuration.object(forInfoDictionaryKey: "DSHShareAppGroup") as? String else {
                    throw DSHShareInboxError.appGroupUnavailable
                }
                let inbox = try DSHShareInbox(appGroup: group)
                let providers = context.inputItems.compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }
                let attachments = try await DSHShareCapture.capture(from: providers)
                try Task.checkCancellation()
                cancel.isEnabled = false
                try await inbox.append(attachments)
                context.completeRequest(returningItems: nil)
            } catch is CancellationError {
                return
            } catch {
                status.text = error.localizedDescription
            }
        }
    }

    @objc private func cancelShare() {
        capture?.cancel()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}
