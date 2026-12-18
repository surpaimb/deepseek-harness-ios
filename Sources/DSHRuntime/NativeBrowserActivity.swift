#if os(iOS)
import UIKit

public struct NativeBrowserActivity: Equatable, Sendable {
    public enum Operation: Equatable, Sendable { case read, fill, press, select, scroll, download, upload }
    public enum Phase: Equatable, Sendable { case awaitingApproval, performing, completed, declined, cancelled, failed }

    public let operation: Operation
    public let phase: Phase
    public let targetLabel: String?
}

/// Native decoration. The page has no access to its state, and touches pass through it.
@MainActor
final class NativeBrowserActivityOverlay: UIView {
    private let badge = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let badgeIcon = UIImageView()
    private let badgeLabel = UILabel()
    private let outline = UIView()
    private let pointer = UIImageView(image: UIImage(systemName: "cursorarrow.rays"))
    private var hideTask: Task<Void, Never>?
    private var target: CGRect?
    private var webEffects: NativeBrowserWebEffects?

    private(set) var activity: NativeBrowserActivity?
    private(set) var token: UUID?
    var enabled = true {
        didSet { if !enabled { clear() } }
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityIdentifier = "dsh.browser.activity"
        alpha = 0

        outline.layer.borderWidth = 2
        outline.layer.cornerRadius = 8
        outline.accessibilityIdentifier = "dsh.browser.target"
        pointer.contentMode = .scaleAspectFit
        pointer.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
        pointer.accessibilityIdentifier = "dsh.browser.pointer"

        badge.layer.cornerRadius = 15
        badge.clipsToBounds = true
        badge.isAccessibilityElement = true
        badge.accessibilityIdentifier = "dsh.browser.status"
        badgeLabel.font = .preferredFont(forTextStyle: .footnote)
        badgeLabel.adjustsFontForContentSizeCategory = true
        badgeLabel.numberOfLines = 1
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeIcon.contentMode = .scaleAspectFit
        let stack = UIStackView(arrangedSubviews: [badgeIcon, badgeLabel])
        stack.alignment = .center
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        badge.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            badgeIcon.widthAnchor.constraint(equalToConstant: 17),
            badgeIcon.heightAnchor.constraint(equalToConstant: 17),
            stack.leadingAnchor.constraint(equalTo: badge.contentView.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: badge.contentView.trailingAnchor, constant: -11),
            stack.topAnchor.constraint(equalTo: badge.contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: badge.contentView.bottomAnchor, constant: -8)
        ])
        addSubview(outline)
        addSubview(pointer)
        addSubview(badge)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = badgeLabel.sizeThatFits(CGSize(width: max(0, bounds.width - 70), height: 60))
        let badgeWidth = min(max(0, bounds.width - 24), size.width.rounded(.up) + 46)
        badge.frame = CGRect(x: bounds.maxX - badgeWidth - 12, y: bounds.minY + 12,
                             width: badgeWidth, height: max(33, size.height.rounded(.up) + 16))
        outline.isHidden = true
        pointer.isHidden = true
        guard let target else { return }
        let rect = CGRect(x: target.minX * bounds.width, y: target.minY * bounds.height,
                          width: target.width * bounds.width, height: target.height * bounds.height)
        let visible = rect.insetBy(dx: -3, dy: -3).intersection(bounds.insetBy(dx: 3, dy: 3))
        guard !visible.isNull, visible.width >= 4, visible.height >= 4 else { return }
        outline.frame = visible
        outline.isHidden = false
        pointer.frame = CGRect(x: max(bounds.minX, min(visible.maxX - 10, bounds.maxX - 28)),
                               y: max(bounds.minY, min(visible.maxY - 10, bounds.maxY - 28)), width: 26, height: 26)
        pointer.isHidden = false
        let marker = visible.union(pointer.frame).insetBy(dx: -8, dy: -8)
        let lowerBadge = badge.frame.offsetBy(dx: 0, dy: max(0, bounds.height - badge.frame.height - 24))
        if marker.intersects(badge.frame), !marker.intersects(lowerBadge) {
            badge.frame = lowerBadge
        }
    }

    func begin(_ operation: NativeBrowserActivity.Operation, label: String?) -> UUID {
        let id = UUID()
        guard enabled else { return id }
        token = id
        update(id, .init(operation: operation, phase: .awaitingApproval, targetLabel: label))
        return id
    }

    func advance(_ id: UUID, to phase: NativeBrowserActivity.Phase, target: CGRect? = nil) {
        guard let activity, token == id else { return }
        update(id, .init(operation: activity.operation, phase: phase, targetLabel: activity.targetLabel), target: target)
    }

    func clearTarget() {
        guard target != nil else { return }
        target = nil
        setNeedsLayout()
    }

    func clear() {
        token = nil
        activity = nil
        hideTask?.cancel()
        hideTask = nil
        target = nil
        layer.removeAllAnimations()
        outline.layer.removeAllAnimations()
        pointer.layer.removeAllAnimations()
        webEffects?.update(nil, dark: traitCollection.userInterfaceStyle == .dark)
        alpha = 0
        setNeedsLayout()
    }

    private func update(_ id: UUID, _ next: NativeBrowserActivity, target: CGRect? = nil) {
        hideTask?.cancel()
        hideTask = nil
        activity = next
        self.target = target
        let presentation = Self.presentation(next)
        let tint: UIColor = next.phase == .completed ? .systemGreen : .systemBlue
        badgeLabel.text = presentation.title
        badgeIcon.image = UIImage(systemName: presentation.symbol)
        badgeIcon.tintColor = tint
        badge.accessibilityLabel = [presentation.title, next.targetLabel].compactMap { $0 }.joined(separator: ", ")
        outline.layer.borderColor = tint.cgColor
        outline.backgroundColor = tint.withAlphaComponent(0.10)
        pointer.tintColor = tint
        setNeedsLayout()
        layoutIfNeeded()
        let animated = !UIAccessibility.isReduceMotionEnabled
        updateWebEffects(animated ? next.phase : nil)
        if animated {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = 1
            }
            if target != nil {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 0.25
                pulse.toValue = 1.0
                pulse.duration = 0.26
                outline.layer.add(pulse, forKey: "dsh.activity.pulse")
                pointer.layer.add(pulse, forKey: "dsh.activity.pulse")
            }
        } else {
            alpha = 1
        }
        if UIAccessibility.isVoiceOverRunning, next.phase != .performing {
            UIAccessibility.post(notification: .announcement, argument: badge.accessibilityLabel)
        }
        guard next.phase != .awaitingApproval && next.phase != .performing else { return }
        hideTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_700_000_000) }
            catch { return }
            guard let self, token == id else { return }
            if !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.alpha = 0
                }
                do { try await Task.sleep(nanoseconds: 200_000_000) }
                catch { return }
            }
            if token == id { clear() }
        }
    }

    private func updateWebEffects(_ phase: NativeBrowserActivity.Phase?) {
        if webEffects == nil, phase == .performing || phase == .completed {
            let effects = NativeBrowserWebEffects()
            effects.view.translatesAutoresizingMaskIntoConstraints = false
            insertSubview(effects.view, belowSubview: outline)
            NSLayoutConstraint.activate([
                effects.view.leadingAnchor.constraint(equalTo: leadingAnchor), effects.view.trailingAnchor.constraint(equalTo: trailingAnchor),
                effects.view.topAnchor.constraint(equalTo: topAnchor), effects.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            webEffects = effects
        }
        webEffects?.update(phase, dark: traitCollection.userInterfaceStyle == .dark)
    }

    private static func presentation(_ activity: NativeBrowserActivity) -> (title: String, symbol: String) {
        switch activity.phase {
        case .awaitingApproval: return (NSLocalizedString("等待网页操作确认", comment: "Browser activity"), "hand.raised")
        case .performing:
            switch activity.operation {
            case .read: return (NSLocalizedString("读取网页", comment: "Browser activity"), "doc.text.magnifyingglass")
            case .fill: return (NSLocalizedString("填写网页", comment: "Browser activity"), "keyboard")
            case .press: return (NSLocalizedString("点击网页", comment: "Browser activity"), "cursorarrow.click")
            case .select: return (NSLocalizedString("选择网页选项", comment: "Browser activity"), "list.bullet.rectangle")
            case .scroll: return (NSLocalizedString("滚动网页", comment: "Browser activity"), "arrow.up.arrow.down")
            case .download: return (NSLocalizedString("下载网页文件", comment: "Browser activity"), "arrow.down.to.line")
            case .upload: return (NSLocalizedString("选择上传文件", comment: "Browser activity"), "arrow.up.to.line")
            }
        case .completed: return (NSLocalizedString("网页操作完成", comment: "Browser activity"), "checkmark.circle.fill")
        case .declined: return (NSLocalizedString("网页操作已拒绝", comment: "Browser activity"), "hand.raised.slash")
        case .cancelled: return (NSLocalizedString("网页操作已取消", comment: "Browser activity"), "stop.circle")
        case .failed: return (NSLocalizedString("网页操作未完成", comment: "Browser activity"), "exclamationmark.circle")
        }
    }
}
#endif
