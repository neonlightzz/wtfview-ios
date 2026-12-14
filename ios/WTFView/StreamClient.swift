import Foundation
import Network

/// WTFV stream ports, as sent by `wtfview_srv` on the goggles.
enum WTFVPort {
    static let videoEnd: UInt16 = 7660      // last (or only) chunk of an H.264 frame
    static let videoMore: UInt16 = 7661     // H.264 frame continues in the next chunk
    static let airTelemetry: UInt16 = 7655  // msp-osd DATA packet (temp, voltage, FC variant)
    static let osd: UInt16 = 7656           // LZ4 compressed MSP DisplayPort grid
    static let goggles: UInt16 = 7650       // goggles battery mV + temperature
    static let stamp: UInt16 = 7662         // u64 µs (goggles clock) when the next frame left dji_gls
    static let ping: UInt16 = 7663          // clock ping: we send u64 our µs, goggles echo it + u64 theirs
}

/// Monotonic microseconds on this device (same clock as `DispatchTime`).
func nowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

protocol StreamClientDelegate: AnyObject {
    /// Called on the client's queue.
    func streamClient(_ client: StreamClient, didChange state: StreamClient.State)
    /// A complete Annex-B H.264 frame. `sentAt` is when it left the goggles' video
    /// pipeline, converted to `nowMicros()` time (nil until the clocks are synced).
    /// Called on the client's queue.
    func streamClient(_ client: StreamClient, didReceiveFrame frame: [UInt8], sentAt: UInt64?)
    /// Any non-video packet. Called on the client's queue.
    func streamClient(_ client: StreamClient, didReceive port: UInt16, payload: ArraySlice<UInt8>)
}

/// TCP client for the goggles' WTFV stream with automatic reconnect.
final class StreamClient {
    enum State: Equatable {
        case stopped
        case connecting
        case connected
        case failed(String)
    }

    weak var delegate: StreamClientDelegate?
    let queue = DispatchQueue(label: "wtfview.stream", qos: .userInteractive)

    private var host: String
    private var port: UInt16
    private var connection: NWConnection?
    private var running = false
    private var generation = 0

    private var buffer: [UInt8] = []
    private var readIndex = 0
    private var frame: [UInt8] = []

    private(set) var bytesReceived = 0

    // Clock sync with the goggles (NTP style): keep the offset from the ping with the
    // shortest round trip among the recent ones, as that one was delayed least.
    private var pingTimer: DispatchSourceTimer?
    private var clockSamples: [(rtt: Int64, offset: Int64)] = []
    private var clockOffset: Int64?          // goggles µs - our µs
    private var pendingStamp: UInt64?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        buffer.reserveCapacity(2 << 20)
        frame.reserveCapacity(512 << 10)
    }

    func start(host: String, port: UInt16) {
        queue.async {
            self.host = host
            self.port = port
            self.running = true
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.generation += 1
            self.stopPings()
            self.connection?.cancel()
            self.connection = nil
            self.report(.stopped)
        }
    }

    private func report(_ state: State) {
        delegate?.streamClient(self, didChange: state)
    }

    private func connect() {
        guard running else { return }
        generation += 1
        let gen = generation
        connection?.cancel()
        buffer.removeAll(keepingCapacity: true)
        readIndex = 0
        frame.removeAll(keepingCapacity: true)
        stopPings()
        clockSamples.removeAll()
        clockOffset = nil
        pendingStamp = nil

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.prohibitedInterfaceTypes = [.cellular]
        params.serviceClass = .interactiveVideo

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            report(.failed("Bad port \(port)"))
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn
        report(.connecting)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self, gen == self.generation else { return }
            switch state {
            case .ready:
                self.report(.connected)
                self.receive(on: conn, gen: gen)
                self.startPings(on: conn, gen: gen)
            case .waiting(let error):
                self.report(.failed(Self.describe(error)))
                self.retry(gen: gen)
            case .failed(let error):
                self.report(.failed(Self.describe(error)))
                self.retry(gen: gen)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func retry(gen: Int) {
        guard gen == generation else { return }
        stopPings()
        connection?.cancel()
        connection = nil
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.running, gen == self.generation else { return }
            self.connect()
        }
    }

    private func startPings(on conn: NWConnection, gen: Int) {
        stopPings()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self, weak conn] in
            guard let self = self, let conn = conn, gen == self.generation else { return }
            var packet: [UInt8] = [0x57, 0x54, 0x46, 0x56,
                                   UInt8(WTFVPort.ping & 0xFF), UInt8(WTFVPort.ping >> 8), 8, 0]
            let t = nowMicros()
            for i in 0..<8 { packet.append(UInt8(truncatingIfNeeded: t >> (8 * UInt64(i)))) }
            conn.send(content: Data(packet), completion: .idempotent)
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPings() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private static func le64(_ p: ArraySlice<UInt8>, _ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(p[p.startIndex + at + i]) << (8 * UInt64(i)) }
        return v
    }

    private func onPong(_ payload: ArraySlice<UInt8>) {
        guard payload.count == 16 else { return }
        let t1 = Int64(nowMicros())
        let t0 = Int64(Self.le64(payload, 0))
        let server = Int64(Self.le64(payload, 8))
        let rtt = t1 - t0
        guard rtt >= 0, rtt < 2_000_000 else { return }
        clockSamples.append((rtt, server - (t0 + t1) / 2))
        if clockSamples.count > 20 { clockSamples.removeFirst() }   // last ~10 s
        clockOffset = clockSamples.min { $0.rtt < $1.rtt }?.offset
    }

    private func receive(on conn: NWConnection, gen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self = self, gen == self.generation else { return }
            if let data = data, !data.isEmpty {
                self.bytesReceived += data.count
                self.consume(data)
            }
            if isComplete || error != nil {
                self.report(.failed(error.map(Self.describe) ?? "Goggles closed the connection"))
                self.retry(gen: gen)
            } else {
                self.receive(on: conn, gen: gen)
            }
        }
    }

    // MARK: WTFV framing: 'W''T''F''V' | u16 port LE | u16 length LE | payload

    private func consume(_ data: Data) {
        if readIndex > 0 && readIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
        }
        buffer.append(contentsOf: data)

        while buffer.count - readIndex >= 8 {
            let i = readIndex
            guard buffer[i] == 0x57, buffer[i + 1] == 0x54, buffer[i + 2] == 0x46, buffer[i + 3] == 0x56 else {
                readIndex += 1          // resync on the next magic
                continue
            }
            let port = UInt16(buffer[i + 4]) | UInt16(buffer[i + 5]) << 8
            let length = Int(buffer[i + 6]) | Int(buffer[i + 7]) << 8
            guard buffer.count - i - 8 >= length else { break }
            let payload = buffer[(i + 8)..<(i + 8 + length)]
            readIndex = i + 8 + length
            dispatch(port: port, payload: payload)
        }

        if readIndex > (1 << 20) {       // compact
            buffer.removeSubrange(0..<readIndex)
            readIndex = 0
        }
    }

    private func dispatch(port: UInt16, payload: ArraySlice<UInt8>) {
        switch port {
        case WTFVPort.videoMore:
            frame.append(contentsOf: payload)
        case WTFVPort.videoEnd:
            frame.append(contentsOf: payload)
            var sentAt: UInt64?
            if let stamp = pendingStamp, let offset = clockOffset {
                sentAt = UInt64(max(0, Int64(stamp) - offset))
            }
            pendingStamp = nil
            delegate?.streamClient(self, didReceiveFrame: frame, sentAt: sentAt)
            frame.removeAll(keepingCapacity: true)
        case WTFVPort.stamp:
            if payload.count == 8 { pendingStamp = Self.le64(payload, 0) }
        case WTFVPort.ping:
            onPong(payload)
        default:
            delegate?.streamClient(self, didReceive: port, payload: payload)
        }
    }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "Goggles reachable, but the stream server is not running"
            case .ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN:
                return "Goggles not reachable (USB link down?)"
            default: return "\(code)"
            }
        case .dns(let e): return "DNS error \(e)"
        default: return error.localizedDescription
        }
    }
}
