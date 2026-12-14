import AVFoundation
import UIKit

/// A view whose backing layer is the video display layer.
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// Live stats shared between the stream queue and the UI.
struct Telemetry {
    var auTemp: Int?
    var auVolts: Double?
    var fcVariant = ""
    var gogglesTemp: Int?
    var gogglesVolts: Double?
    var fps = 0.0
    var mbps = 0.0
    var framesTotal = 0
    var delayMs: Int?        // goggles -> iPhone screen, average over the last second
    var delayMaxMs: Int?
}

final class PlayerViewController: UIViewController, StreamClientDelegate {
    private let settings = Settings.shared
    private let client = StreamClient(host: Settings.shared.host, port: Settings.shared.port)

    private let screenView = UIView()          // 16:9 (or stretched) area: video + OSD
    private let videoView = VideoView()
    private let osdView = UIImageView()
    private let waitingView = UIStackView()
    private let waitingTitle = UILabel()
    private let waitingDetail = UILabel()
    private let hudLabel = UILabel()
    private let hudContainer = UIView()
    private let settingsButton = UIButton(type: .system)

    // stream-queue state
    private var decoder: H264Decoder!
    private let osd = OSDRenderer()
    private var telemetry = Telemetry()
    private var fcFontLoaded: String?
    private var lastGpsCheck = Date.distantPast
    private var lastFix: GpsCoordinate?
    private var statFrames = 0
    private var statBytes = 0
    private var statStart = Date()
    private var videoActive = false

    private var hideTimer: Timer?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        buildUI()
        decoder = H264Decoder(layer: videoView.displayLayer)
        client.queue.sync { loadFont(fc: "BTFL") }
        client.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appInactive), name: UIApplication.didEnterBackgroundNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        connect()
        poke()
    }

    @objc private func appActive() { connect() }
    @objc private func appInactive() { client.stop() }

    private func connect() {
        client.start(host: settings.host, port: settings.port)
    }

    // MARK: UI

    private func buildUI() {
        view.addSubview(screenView)
        screenView.addSubview(videoView)
        screenView.addSubview(osdView)
        videoView.displayLayer.videoGravity = .resize
        videoView.displayLayer.backgroundColor = UIColor.black.cgColor
        osdView.contentMode = .scaleToFill
        osdView.isHidden = !settings.osdEnabled

        let logo = UIImageView(image: UIImage(named: "Logo"))
        logo.contentMode = .scaleAspectFit
        logo.layer.cornerRadius = 18
        logo.clipsToBounds = true
        logo.widthAnchor.constraint(equalToConstant: 88).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 88).isActive = true
        waitingTitle.text = "Waiting for DJI Goggles..."
        waitingTitle.font = .systemFont(ofSize: 20, weight: .semibold)
        waitingTitle.textColor = .white
        waitingDetail.font = .systemFont(ofSize: 14)
        waitingDetail.textColor = UIColor(white: 1, alpha: 0.6)
        waitingDetail.numberOfLines = 0
        waitingDetail.textAlignment = .center
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .white
        spinner.startAnimating()
        ([logo, waitingTitle, spinner, waitingDetail] as [UIView]).forEach(waitingView.addArrangedSubview)
        waitingView.axis = .vertical
        waitingView.alignment = .center
        waitingView.spacing = 12
        view.addSubview(waitingView)

        hudContainer.backgroundColor = UIColor(white: 0, alpha: 0.45)
        hudContainer.layer.cornerRadius = 8
        hudLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hudLabel.textColor = .white
        hudContainer.addSubview(hudLabel)
        hudContainer.isHidden = true
        view.addSubview(hudContainer)

        settingsButton.setImage(UIImage(systemName: "gearshape.fill"), for: .normal)
        settingsButton.tintColor = .white
        settingsButton.backgroundColor = UIColor(white: 0, alpha: 0.45)
        settingsButton.layer.cornerRadius = 20
        settingsButton.addTarget(self, action: #selector(openSettings), for: .touchUpInside)
        view.addSubview(settingsButton)

        ([waitingView, hudContainer, hudLabel, settingsButton] as [UIView]).forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            waitingView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            waitingView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            waitingView.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            hudContainer.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -8),
            hudContainer.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 8),
            hudLabel.topAnchor.constraint(equalTo: hudContainer.topAnchor, constant: 5),
            hudLabel.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor, constant: -5),
            hudLabel.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 10),
            hudLabel.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -10),
            settingsButton.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
            settingsButton.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -8),
            settingsButton.widthAnchor.constraint(equalToConstant: 40),
            settingsButton.heightAnchor.constraint(equalToConstant: 40),
        ])

        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(poke)))
        setWaiting(true, detail: "Connecting to \(settings.host):\(settings.port)")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutScreen()
    }

    private func layoutScreen() {
        let b = view.bounds
        var frame = b
        if !settings.stretch {
            let aspect: CGFloat = 16.0 / 9.0
            if b.width / b.height > aspect {
                frame.size.width = b.height * aspect
            } else {
                frame.size.height = b.width / aspect
            }
            frame.origin = CGPoint(x: (b.width - frame.width) / 2, y: (b.height - frame.height) / 2)
        }
        screenView.frame = frame
        videoView.frame = screenView.bounds
        osdView.frame = screenView.bounds
    }

    /// Shows the settings button, then dims it again (like the Android app).
    @objc private func poke() {
        settingsButton.alpha = 1
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: false) { [weak self] _ in
            guard let self = self, self.videoActive else { return }
            UIView.animate(withDuration: 1) { self.settingsButton.alpha = 0.3 }
        }
    }

    private func setWaiting(_ waiting: Bool, detail: String? = nil) {
        if let detail = detail { waitingDetail.text = detail }
        waitingView.isHidden = !waiting
        hudContainer.isHidden = waiting || !settings.auHudEnabled
    }

    @objc private func openSettings() {
        let vc = SettingsViewController(stats: { [weak self] in self?.currentTelemetry() ?? Telemetry() })
        vc.onChange = { [weak self] reconnect in self?.settingsChanged(reconnect: reconnect) }
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private func settingsChanged(reconnect: Bool) {
        osdView.isHidden = !settings.osdEnabled
        hudContainer.isHidden = !waitingView.isHidden || !settings.auHudEnabled
        view.setNeedsLayout()
        client.queue.async {
            self.fcFontLoaded = nil
            self.loadFont(fc: self.telemetry.fcVariant.isEmpty ? "BTFL" : self.telemetry.fcVariant)
        }
        if reconnect { connect() }
    }

    private func currentTelemetry() -> Telemetry {
        client.queue.sync { telemetry }
    }

    // 1 Hz: fps / bitrate, HUD, stall detection
    private func tick() {
        let (t, active) = client.queue.sync { () -> (Telemetry, Bool) in
            let dt = Date().timeIntervalSince(statStart)
            telemetry.fps = Double(statFrames) / dt
            telemetry.mbps = Double(statBytes) * 8 / dt / 1e6
            if statFrames == 0 { videoActive = false }   // stalled (air unit out of range / off)
            let d = decoder.takeDelay()
            telemetry.delayMs = d?.avg
            telemetry.delayMaxMs = d?.max
            statFrames = 0
            statBytes = 0
            statStart = Date()
            return (telemetry, videoActive)
        }
        if active && !waitingView.isHidden { setWaiting(false); poke() }
        if !active && waitingView.isHidden {
            setWaiting(true, detail: "Connected, but no video. Is the air unit powered and linked?")
        }
        let au = "AU: \(t.auTemp.map { "\($0)°C" } ?? "--°C")  \(t.auVolts.map { String(format: "%.1fV", $0) } ?? "--.-V")"
        let gls = "GLS: \(t.gogglesTemp.map { "\($0)°C" } ?? "--°C")  \(t.gogglesVolts.map { String(format: "%.1fV", $0) } ?? "--.-V")"
        let delay = "DELAY: \(t.delayMs.map { "\($0)" } ?? "--")ms"
        hudLabel.text = "\(au)  |  \(gls)  |  \(Int(t.fps.rounded())) FPS  |  \(delay)"
    }

    // MARK: StreamClientDelegate (stream queue)

    func streamClient(_ client: StreamClient, didChange state: StreamClient.State) {
        let text: String
        switch state {
        case .stopped: return
        case .connecting: text = "Connecting to \(settings.host):\(settings.port)"
        case .connected:
            decoder.reset()
            text = "Connected, waiting for video (is the drone linked?)"
        case .failed(let why):
            text = why + "\nCheck the USB cable and that the iPhone link is started on the goggles."
        }
        let wasActive = videoActive
        if state != .connected { videoActive = false }
        DispatchQueue.main.async {
            if state != .connected || !wasActive { self.setWaiting(true, detail: text) }
        }
    }

    func streamClient(_ client: StreamClient, didReceiveFrame frame: [UInt8], sentAt: UInt64?) {
        decoder.decode(frame: frame, sentAt: sentAt)
        statFrames += 1
        statBytes += frame.count
        telemetry.framesTotal += 1
        if decoder.framesDecoded > 0 { videoActive = true }
    }

    func streamClient(_ client: StreamClient, didReceive port: UInt16, payload: ArraySlice<UInt8>) {
        let p = Array(payload)
        switch port {
        case WTFVPort.osd:
            guard let osd = osd, settings.osdEnabled, let image = osd.render(packet: payload) else { return }
            DispatchQueue.main.async { self.osdView.image = UIImage(cgImage: image) }
            if Date().timeIntervalSince(lastGpsCheck) > 1 {
                lastGpsCheck = Date()
                if let fix = GpsParser.parse(osd.text()),
                   fix.latitude != lastFix?.latitude || fix.longitude != lastFix?.longitude {
                    lastFix = fix
                    settings.lastGps = fix
                }
            }
        case WTFVPort.airTelemetry where p.count >= 6:
            telemetry.auTemp = Int(Self.le16(p, 0))
            telemetry.auVolts = Double(Self.le16(p, 4)) / 64
            if p.count >= 10 {
                let fc = String(decoding: p[6..<10], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
                if !fc.isEmpty && fc != telemetry.fcVariant {
                    telemetry.fcVariant = fc
                    loadFont(fc: fc)
                }
            }
        case WTFVPort.goggles where p.count >= 4:
            let mv = Self.le32(p, 0)
            if mv > 0 { telemetry.gogglesVolts = Double(mv) / 1000 }
            if p.count >= 8 { telemetry.gogglesTemp = Int(Self.le32(p, 4)) }
        default:
            break
        }
    }

    private static func le16(_ p: [UInt8], _ i: Int) -> UInt16 {
        UInt16(p[i]) | (UInt16(p[i + 1]) << 8)
    }

    private static func le32(_ p: [UInt8], _ i: Int) -> Int32 {
        var v: UInt32 = 0
        for k in (0..<4).reversed() { v = (v << 8) | UInt32(p[i + k]) }
        return Int32(bitPattern: v)
    }

    /// Stream queue only.
    private func loadFont(fc: String) {
        let key = fc + (settings.hdOsdFont ? "_hd" : "")
        guard fcFontLoaded != key, let osd = osd else { return }
        if let font = FontAtlas.bundled(forFC: fc, hd: settings.hdOsdFont) {
            osd.font = font
            fcFontLoaded = key
        }
    }
}
