import UIKit

final class SaveButton: UIButton {
    private let flawed: Bool

    init(flawed: Bool) {
        self.flawed = flawed
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = UIColor(hex: 0x3A6DF0)
        setTitle("Save", for: .normal)
        setTitleColor(.white, for: .normal)
        titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        layer.cornerRadius = 14
        accessibilityLabel = "Save"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var height: CGFloat { flawed ? 30 : Metrics.saveHeight }
    private var width: CGFloat { flawed ? 76 : Metrics.saveWidth }
    private var spansContainer: Bool { !flawed && Metrics.saveFullWidth }

    func install(in container: UIView) {
        container.addSubview(self)
        var constraints = [
            topAnchor.constraint(equalTo: container.topAnchor),
            bottomAnchor.constraint(equalTo: container.bottomAnchor),
            leadingAnchor.constraint(equalTo: container.leadingAnchor),
            heightAnchor.constraint(equalToConstant: height),
        ]
        if spansContainer {
            constraints.append(trailingAnchor.constraint(equalTo: container.trailingAnchor))
        } else {
            constraints.append(widthAnchor.constraint(equalToConstant: width))
        }
        NSLayoutConstraint.activate(constraints)
    }
}
