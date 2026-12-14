import UIKit

/// Settings sheet, laid out like WTFView-Android's settings dialog.
final class SettingsViewController: UITableViewController, UITextFieldDelegate {
    var onChange: ((_ reconnect: Bool) -> Void)?
    private let settings = Settings.shared
    private let stats: () -> Telemetry
    private var timer: Timer?

    private enum Section: Int, CaseIterable { case connection, display, gps, stream, about }

    private lazy var hostField = makeField(settings.host, keyboard: .numbersAndPunctuation)
    private lazy var portField = makeField(String(settings.port), keyboard: .numberPad)

    init(stats: @escaping () -> Telemetry) {
        self.stats = stats
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Settings"
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tableView.reloadSections(IndexSet(integer: Section.stream.rawValue), with: .none)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate()
        commitAddress()
    }

    @objc private func done() {
        commitAddress()
        dismiss(animated: true)
    }

    private func commitAddress() {
        let host = (hostField.text ?? "").trimmingCharacters(in: .whitespaces)
        let port = UInt16(portField.text ?? "") ?? settings.port
        guard !host.isEmpty, host != settings.host || port != settings.port else { return }
        settings.host = host
        settings.port = port
        onChange?(true)
    }

    private func makeField(_ text: String, keyboard: UIKeyboardType) -> UITextField {
        let f = UITextField()
        f.text = text
        f.textAlignment = .right
        f.keyboardType = keyboard
        f.autocorrectionType = .no
        f.autocapitalizationType = .none
        f.returnKeyType = .done
        f.delegate = self
        f.frame = CGRect(x: 0, y: 0, width: 170, height: 30)
        return f
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        commitAddress()
        return true
    }

    // MARK: table

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .connection: return "Goggles"
        case .display: return "Display"
        case .gps: return "Last Known Flight"
        case .stream: return "Stream"
        case .about: return "About"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .connection:
            return "Connect the goggles' USB-C to the iPhone through a Lightning camera adapter and start the iPhone link on the goggles (wtfnet.sh). The goggles appear as a wired network; Wi-Fi and cellular keep working."
        case .gps:
            return "Saved from GPS coordinates shown in your OSD, to help find a lost quad."
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .connection: return 2
        case .display: return 4
        case .gps: return settings.lastGps == nil ? 1 : 3
        case .stream: return 4
        case .about: return 3
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.selectionStyle = .none
        var c = cell.defaultContentConfiguration()
        switch (Section(rawValue: indexPath.section)!, indexPath.row) {
        case (.connection, 0): c.text = "Address"; cell.accessoryView = hostField
        case (.connection, _): c.text = "Port"; cell.accessoryView = portField
        case (.display, 0): c.text = "OSD"; cell.accessoryView = toggle(settings.osdEnabled, #selector(osdToggled))
        case (.display, 1): c.text = "HD OSD font"; cell.accessoryView = toggle(settings.hdOsdFont, #selector(hdToggled))
        case (.display, 2): c.text = "Goggles / AU HUD"; cell.accessoryView = toggle(settings.auHudEnabled, #selector(hudToggled))
        case (.display, _): c.text = "Stretch video"; cell.accessoryView = toggle(settings.stretch, #selector(stretchToggled))
        case (.gps, 0):
            if let fix = settings.lastGps {
                c.text = String(format: "%.7f, %.7f", fix.latitude, fix.longitude)
                c.secondaryText = DateFormatter.localizedString(from: fix.timestamp, dateStyle: .medium, timeStyle: .short)
                c.prefersSideBySideTextAndSecondaryText = false
            } else {
                c.text = "No GPS data recorded"
                c.textProperties.color = .secondaryLabel
            }
        case (.gps, 1): c.text = "Open in Apple Maps"; c.textProperties.color = view.tintColor; cell.selectionStyle = .default
        case (.gps, _): c.text = "Open in Google Maps"; c.textProperties.color = view.tintColor; cell.selectionStyle = .default
        case (.stream, let row):
            let t = stats()
            switch row {
            case 0: c.text = "Video"; c.secondaryText = String(format: "%.0f fps, %.1f Mbit/s", t.fps, t.mbps)
            case 1: c.text = "Flight controller"; c.secondaryText = t.fcVariant.isEmpty ? "--" : t.fcVariant
            case 2:
                c.text = "Delay (goggles → screen)"
                c.secondaryText = t.delayMs.map { "\($0) ms, max \(t.delayMaxMs ?? $0) ms" } ?? "--"
            default: c.text = "Frames received"; c.secondaryText = "\(t.framesTotal)"
            }
        case (.about, 0):
            c.text = "WTFView for iOS"
            c.secondaryText = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        case (.about, 1):
            c.text = "github.com/jersoncarin/WTFView"; c.textProperties.color = view.tintColor; cell.selectionStyle = .default
        case (.about, _):
            c.text = "Credits"
            c.secondaryText = "FPV.WTF (logo, wtfos, msp-osd), DigiView (fpvout), LZ4 by Yann Collet"
            c.prefersSideBySideTextAndSecondaryText = false
        default: break
        }
        cell.contentConfiguration = c
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        var url: URL?
        switch (Section(rawValue: indexPath.section)!, indexPath.row) {
        case (.gps, 1):
            if let f = settings.lastGps {
                url = URL(string: "https://maps.apple.com/?ll=\(f.latitude),\(f.longitude)&q=Last%20Known%20Flight")
            }
        case (.gps, 2):
            if let f = settings.lastGps {
                let app = URL(string: "comgooglemaps://?q=\(f.latitude),\(f.longitude)")!
                url = UIApplication.shared.canOpenURL(app) ? app
                    : URL(string: "https://www.google.com/maps/search/?api=1&query=\(f.latitude),\(f.longitude)")
            }
        case (.about, 1):
            url = URL(string: "https://github.com/jersoncarin/WTFView")
        default: break
        }
        if let url = url { UIApplication.shared.open(url) }
    }

    private func toggle(_ on: Bool, _ action: Selector) -> UISwitch {
        let s = UISwitch()
        s.isOn = on
        s.addTarget(self, action: action, for: .valueChanged)
        return s
    }

    @objc private func osdToggled(_ s: UISwitch) { settings.osdEnabled = s.isOn; onChange?(false) }
    @objc private func hdToggled(_ s: UISwitch) { settings.hdOsdFont = s.isOn; onChange?(false) }
    @objc private func hudToggled(_ s: UISwitch) { settings.auHudEnabled = s.isOn; onChange?(false) }
    @objc private func stretchToggled(_ s: UISwitch) { settings.stretch = s.isOn; onChange?(false) }
}
