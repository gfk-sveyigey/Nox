import NoxCore
import UIKit

struct PiPDownloadSummary {
    let speed: String
    let active: Int
    let downloading: Int
    let queued: Int
    let size: String
    let progress: String
    let filename: String?

    static let empty = Self(speed: "—", active: 0, downloading: 0, queued: 0,
                            size: "—", progress: "—", filename: nil)
}

/// The PiP system owns hit testing and the actual window size. Changing the
/// presentation is best-effort and never restarts the keep-alive session.
@MainActor
final class PiPDownloadPanel: UIView {
    var onToggle: (() -> Void)?

    private let compact = UIButton(type: .system)
    private let collapse = UIButton(type: .system)
    private let title = UILabel()
    private let filename = UILabel()
    private let details = UILabel()
    private let expanded = UIStackView()
    private let header = UIStackView()

    init() {
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        clipsToBounds = true

        compact.setImage(UIImage(systemName: "arrow.down.circle"), for: .normal)
        compact.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        compact.titleLabel?.adjustsFontSizeToFitWidth = true
        compact.addTarget(self, action: #selector(toggle), for: .touchUpInside)

        collapse.setImage(UIImage(systemName: "arrow.down.right.and.arrow.up.left"), for: .normal)
        collapse.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        collapse.widthAnchor.constraint(equalToConstant: 44).isActive = true
        header.alignment = .center
        header.addArrangedSubview(title)
        header.addArrangedSubview(collapse)
        title.font = .preferredFont(forTextStyle: .headline)
        filename.font = .preferredFont(forTextStyle: .subheadline)
        filename.lineBreakMode = .byTruncatingMiddle
        details.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        details.numberOfLines = 0

        expanded.axis = .vertical
        expanded.spacing = 5
        expanded.addArrangedSubview(header)
        expanded.addArrangedSubview(filename)
        expanded.addArrangedSubview(details)
        for view in [compact as UIView, expanded as UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
            ])
        }
        compact.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8).isActive = true
        header.heightAnchor.constraint(equalToConstant: 44).isActive = true
        collapse.heightAnchor.constraint(equalTo: header.heightAnchor).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func render(_ summary: PiPDownloadSummary, expanded isExpanded: Bool) {
        let active = "\(L("进行中")): \(summary.active.formatted(.number.locale(AppLocale.current)))"
        compact.setTitle("  \(summary.speed) · \(active)", for: .normal)
        compact.accessibilityHint = L("展开下载信息")
        collapse.accessibilityLabel = L("收起下载信息")
        title.text = L("任务总览")
        filename.text = summary.filename
        filename.isHidden = summary.filename == nil
        details.text = [
            active,
            "\(L("下载中")): \(summary.downloading.formatted(.number.locale(AppLocale.current))) · \(L("排队中")): \(summary.queued.formatted(.number.locale(AppLocale.current)))",
            "\(L("总速度")): \(summary.speed)",
            "\(L("已下载")): \(summary.size)",
            "\(L("总进度")): \(summary.progress)"
        ].joined(separator: "\n")
        compact.isHidden = isExpanded
        expanded.isHidden = !isExpanded
    }

    @objc private func toggle() { onToggle?() }
}
