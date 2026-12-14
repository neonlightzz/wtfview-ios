import Foundation
import Network

/// WTFV stream ports, as sent by `wtfview_srv` on the goggles.
enum WTFVPort {
    static let videoEnd: UInt16 = 7660      // last (or only) chunk of an H.264 frame
    static let videoMore: UInt16 = 7661     // H.264 frame continues in the next chunk
    static let airTelemetry: UInt16 = 7655  // msp-osd DATA packet (temp, voltage, FC variant)
    static let osd: UInt16 = 7656           // LZ4 compressed MSP DisplayPort grid
    static let goggles: UInt16 = 7650       // goggles battery mV + temperature
}

protocol StreamClientDelegate: AnyObject {
    /// Called on the client's queue.
    func streamClient(_ client: StreamClient, didChange state: StreamClient.State)
    /// A complete Annex-B H.264 frame. Called on the client's queue.
    func streamClient(_ client: StreamClient, didReceiveFrame frame: [UInt8])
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
        connection?.cancel()
        connection = nil
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.running, gen == self.generation else { return }
            self.connect()
        }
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
            delegate?.streamClient(self, didReceiveFrame: frame)
            frame.removeAll(keepingCapacity: true)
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
