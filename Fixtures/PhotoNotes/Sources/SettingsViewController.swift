import UIKit

final class SettingsViewController: UITableViewController {
    private let rows = ["Sync", "Notifications", "Dark tiles"]

    init() {
        super.init(style: .insetGrouped)
        title = "Settings"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .systemGroupedBackground
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.textLabel?.text = rows[indexPath.row]
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.textLabel?.numberOfLines = 0
        let toggle = UISwitch()
        toggle.isOn = indexPath.row != 2
        toggle.accessibilityLabel = rows[indexPath.row]
        cell.accessoryView = toggle
        return cell
    }
}
