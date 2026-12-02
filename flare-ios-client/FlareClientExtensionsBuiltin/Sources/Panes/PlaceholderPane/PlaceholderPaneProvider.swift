import UIKit
import FlareClient

public final class PlaceholderPaneProvider: FlareNativePaneProvider {
    public static let ID = "placeholder_pane"
    public var id: String { return Self.ID }
    public init() {}

    private final class TapContainerView: UIView {
        var onTap: (() -> Void)?
        @objc func handleTap() { onTap?() }
    }

    public func createView(initialProps: [String: Any], paneContext: FlareNativePaneContext) -> UIView {
        let container = TapContainerView()
        container.backgroundColor = UIColor(red: 45/255, green: 52/255, blue: 54/255, alpha: 1)
        container.layer.cornerRadius = 12
        container.onTap = { [weak paneContext] in
            paneContext?.setVariable(name: "local_placeholder_tapped", value: true)
            paneContext?.fireAction(actionName: "placeholder_pane_click", payload: nil)
        }
        container.addGestureRecognizer(UITapGestureRecognizer(target: container, action: #selector(TapContainerView.handleTap)))

        let label = UILabel()
        label.textColor = .white
        label.font = .systemFont(ofSize: 16, weight: .bold)
        label.textAlignment = .center
        label.tag = 101
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        bindView(container, props: initialProps, paneContext: paneContext)
        return container
    }

    public func bindView(_ view: UIView, props: [String: Any], paneContext: FlareNativePaneContext) {
        if let label = view.viewWithTag(101) as? UILabel {
            label.text = props["title"] as? String ?? "Native Placeholder Pane"
        }
    }

    public func releaseView(_ view: UIView) {
        view.subviews.forEach { $0.removeFromSuperview() }
    }
}