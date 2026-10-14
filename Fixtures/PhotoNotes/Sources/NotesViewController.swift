import UIKit

final class TileView: UIView {
    init(index: Int, color: UIColor) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = color
        layer.cornerRadius = 12
        isAccessibilityElement = true
        accessibilityLabel = "Tile \(index)"
        heightAnchor.constraint(equalToConstant: Metrics.tileHeight).isActive = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

final class NoteCell: UITableViewCell {
    let noteLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .secondarySystemGroupedBackground
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.font = .preferredFont(forTextStyle: .body)
        noteLabel.adjustsFontForContentSizeCategory = true
        noteLabel.textColor = .label
        contentView.addSubview(noteLabel)
        NSLayoutConstraint.activate([
            noteLabel.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            noteLabel.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            noteLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            noteLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

final class NotesViewController: UIViewController, UITableViewDataSource {
    private let flawed: Bool
    private let notes = ["Grocery list", "Trip to Oulu: flights and the very long hotel list", "Call Mikko"]
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let header = UIView()

    init(flawed: Bool) {
        self.flawed = flawed
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Settings", style: .plain, target: self, action: #selector(openSettings)
        )
        configureTable()
        buildHeader()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: NotesViewController, _) in
            self.view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        fitHeader()
    }

    private func configureTable() {
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .systemGroupedBackground
        tableView.dataSource = self
        tableView.register(NoteCell.self, forCellReuseIdentifier: "note")
        tableView.rowHeight = flawed ? 28 : UITableView.automaticDimension
        tableView.estimatedRowHeight = 44
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func buildHeader() {
        let titleLabel = UILabel()
        titleLabel.text = "Photo Notes"
        titleLabel.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .bold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.textColor = .label

        let stack = UIStackView(arrangedSubviews: [
            titleLabel, makeHintLabel(), makeGrid(), makeField(), makeSaveRow(),
        ])
        stack.axis = .vertical
        stack.spacing = Metrics.gap * 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 20, bottom: 16, trailing: 20)
        header.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: header.layoutMarginsGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: header.layoutMarginsGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: header.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: header.layoutMarginsGuide.trailingAnchor),
        ])
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 300)
        tableView.tableHeaderView = header
    }

    private func makeHintLabel() -> UILabel {
        let hint = UILabel()
        hint.text = "Notes you jot down next to your photos"
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.adjustsFontForContentSizeCategory = true
        hint.numberOfLines = 0
        if flawed {
            hint.textColor = UIColor(hex: 0xC3C1CB)
            hint.backgroundColor = .white
        } else {
            hint.textColor = .secondaryLabel
        }
        return hint
    }

    private func makeGrid() -> UIStackView {
        let palette: [(UInt32, UInt32)] = [
            (0xD9E4F5, 0x2A3446), (0xF3E0D2, 0x43362B), (0xD6EEDF, 0x2B4034), (0xECDCF2, 0x3F3248),
        ]
        let tiles = palette.enumerated().map { index, pair in
            TileView(index: index + 1, color: UIColor { trait in
                UIColor(hex: trait.userInterfaceStyle == .dark ? pair.1 : pair.0)
            })
        }
        let rows = [Array(tiles[0..<2]), Array(tiles[2..<4])].map { pair -> UIStackView in
            let row = UIStackView(arrangedSubviews: pair)
            row.distribution = .fillEqually
            row.spacing = Metrics.gap
            return row
        }
        let grid = UIStackView(arrangedSubviews: rows)
        grid.axis = .vertical
        grid.spacing = Metrics.gap
        return grid
    }

    private func makeField() -> UITextField {
        let field = UITextField()
        field.placeholder = "Add a note…"
        field.borderStyle = .roundedRect
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return field
    }

    private func makeSaveRow() -> UIView {
        let container = UIView()
        SaveButton(flawed: flawed).install(in: container)
        return container
    }

    private func fitHeader() {
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let size = header.systemLayoutSizeFitting(
            target, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        guard header.frame.size != CGSize(width: width, height: size.height) else { return }
        header.frame = CGRect(x: 0, y: 0, width: width, height: size.height)
        tableView.tableHeaderView = header
    }

    @objc private func openSettings() {
        navigationController?.pushViewController(SettingsViewController(), animated: true)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        notes.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "note", for: indexPath)
        guard let noteCell = cell as? NoteCell else { return cell }
        noteCell.noteLabel.text = notes[indexPath.row]
        noteCell.noteLabel.numberOfLines = flawed ? 1 : 0
        noteCell.noteLabel.lineBreakMode = flawed ? .byClipping : .byWordWrapping
        noteCell.clipsToBounds = flawed
        return noteCell
    }
}
