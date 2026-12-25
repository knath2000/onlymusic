import UIKit

/// Shown when YouTube Music could not be loaded at all.
final class OfflineView: UIView {
    var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        let label = UILabel()
        label.text = "Can't reach YouTube Music"
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .headline)
        label.textAlignment = .center
        label.numberOfLines = 0

        var configuration = UIButton.Configuration.filled()
        configuration.title = "Retry"
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.onRetry?()
        })

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48)
        ])
    }

    required init?(coder: NSCoder) { nil }
}
