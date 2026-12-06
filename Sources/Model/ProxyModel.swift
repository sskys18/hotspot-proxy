import Network
import SwiftUI
import UIKit
import WidgetKit
#if os(iOS)
import ActivityKit
#endif

@MainActor
final class ProxyModel: ObservableObject {
    @AppStorage("port") var port: Int = 8080
    @AppStorage("autoStart") var autoStart: Bool = true
    @Published var running = false
    @Published private(set) var requested = false
    @Published private(set) var starting = false
    @Published var connections = 0
    @Published var bytes: UInt64 = 0
    @Published var error: String?
    @Published var addresses: [Hotspot.InterfaceAddress] = []
    @Published var startedAt: Date?
    /// Nil only when the Keychain failed; the proxy refuses to start without a password.
    @Published private(set) var password: String?

    private let server = ProxyServer()
    private let keepAlive = KeepAlive()
    private var timer: Timer?
    private var heartbeat: Timer?
    private var generation: UUID?
    private var boundHosts: [String] = []
    private let pathMonitor = NWPathMonitor()
    private var lastWidgetReload = Date.distantPast
    private var lastPublished: ProxySnapshot?
    #if os(iOS)
    private var liveActivity: Any?
    #endif
    /// -uiDemo / -uiDemoNoHotspot: screenshot QA mode, never starts the real server.
    let demo: Bool

    init() {
        let args = ProcessInfo.processInfo.arguments
        demo = args.contains("-uiDemo") || args.contains("-uiDemoNoHotspot")
        server.onStats = { [weak self] n, b in Task { @MainActor in if let self { self.connections = self.running ? n : 0; self.bytes = b } } }
        server.onState = { [weak self] generation, error in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                if let error { self.fail(error); return }
                self.starting = false
                self.running = true
                self.startedAt = .now
                self.publishSnapshot(force: true)
            }
        }
        keepAlive.onFailure = { [weak self] in self?.fail("Background audio could not resume. Start the proxy again.") }
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.refreshNetwork() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "proxy.path"))
        if args.contains("-uiDemoNoHotspot") {
            running = true; startedAt = .now.addingTimeInterval(-412)
            addresses = [Self.demo("pdp_ip0", "10.44.1.7")]
        } else if args.contains("-uiDemo") {
            running = true; connections = 3; bytes = 48_300_000
            startedAt = .now.addingTimeInterval(-3725)
            addresses = [Self.demo("bridge100", "172.20.10.1"), Self.demo("en0", "192.168.0.12"), Self.demo("pdp_ip0", "10.44.1.7")]
        } else {
            do { password = try Credentials.loadOrCreate() } catch { self.error = "Could not load the proxy password: \(error)" }
            refreshAddresses()
            if autoStart { start() }
        }
        publishSnapshot()
    }

    private var hotspotHosts: [String] {
        ProxySnapshot.uniqueHosts(addresses.filter(\.isHotspot).map { "\($0.host)" })
    }
    var hotspotIP: String? { Hotspot.preferredAddress(addresses) }
    var endpoint: String? { snapshot.endpoint }

    private static func demo(_ interface: String, _ ip: String) -> Hotspot.InterfaceAddress {
        Hotspot.InterfaceAddress(interface: interface, host: NWEndpoint.Host(ip), text: ip)
    }
    var status: ProxySnapshot.Status {
        if error != nil { return .error }
        if !requested && !running { return .stopped }
        if hotspotIP == nil { return .noHotspot }
        if starting { return .starting }
        return .running
    }

    var snapshot: ProxySnapshot {
        ProxySnapshot(status: status, hotspotIP: hotspotIP, port: port, connections: connections,
                      bytes: bytes, errorMessage: error, updatedAt: .now)
    }

    func setVisible(_ visible: Bool) {
        timer?.invalidate(); timer = nil
        guard visible else { publishSnapshot(force: true); return }
        guard !demo else { return }
        refreshNetwork(); server.pollStats()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNetwork(); self?.server.pollStats(); self?.publishSnapshot() }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func start() {
        guard !requested else { return }
        guard demo || password != nil else { publishSnapshot(); return }
        error = nil
        requested = true
        if demo {
            running = true; startedAt = .now
        } else {
            // Arm the keep-alive before any hotspot exists: the app must survive in the
            // background to notice the hotspot appearing, and to keep the widget snapshot fresh.
            if !armKeepAlive() { return }
            refreshNetwork()
            guard requested else { return }
            let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNetwork()
                    self?.server.pollStats()
                    self?.publishSnapshot()
                }
            }
            t.tolerance = 5
            RunLoop.main.add(t, forMode: .common)
            heartbeat = t
        }
        publishSnapshot(force: true)
    }

    /// Address changes retire the entire previous generation before binding a new hotspot endpoint.
    private func refreshNetwork() {
        guard !demo else { return }
        refreshAddresses()
        guard requested else { return }
        let hosts = hotspotHosts
        guard hosts != boundHosts || (!hosts.isEmpty && generation == nil) else { return }
        generation = nil
        boundHosts = []
        server.stop()
        // The keep-alive deliberately survives losing the hotspot: the app must stay
        // awake to detect it coming back and to keep publishing widget state.
        running = false; starting = false; startedAt = nil
        guard !hosts.isEmpty else { publishSnapshot(force: true); return }
        guard let port = UInt16(exactly: port), port >= 1024 else { fail("Port must be between 1024 and 65535."); return }
        guard armKeepAlive() else { return }
        let id = UUID()
        generation = id
        boundHosts = hosts
        starting = true
        guard let password else { fail("Proxy password is unavailable."); return }
        server.start(port: port, hosts: hosts, generation: id, auth: ProxyAuth(password: password))
        publishSnapshot(force: true)
    }

    /// Keeps the process alive while the proxy is requested. Idempotent; the silent loop
    /// survives hotspot changes so the heartbeat and widget updates never stop.
    @discardableResult
    private func armKeepAlive() -> Bool {
        guard !demo else { return true }
        do { try keepAlive.start() } catch {
            fail("Could not start background audio: \(error)")
            return false
        }
        return true
    }

    private func fail(_ message: String) {
        stop()
        error = message
        publishSnapshot(force: true)
    }

    func stop() {
        requested = false
        generation = nil
        boundHosts = []
        heartbeat?.invalidate(); heartbeat = nil
        if !demo { server.stop(); keepAlive.stop() }
        running = false; starting = false
        connections = 0
        startedAt = nil
        publishSnapshot(force: true)
    }

    func toggle() { requested || running ? stop() : start() }

    /// New password; every connected device and the Mac must be updated afterwards.
    func regeneratePassword() {
        guard !requested, !running, !demo else { return }
        do { password = try Credentials.regenerate(); error = nil } catch { self.error = "Could not save the proxy password: \(error)" }
    }

    @discardableResult
    func setPort(_ value: Int) -> Bool {
        guard !requested && !running, (1024...65535).contains(value) else { return false }
        port = value
        publishSnapshot()
        return true
    }

    func copyEndpoint() -> Bool {
        guard let endpoint else { return false }
        UIPasteboard.general.string = endpoint
        return true
    }

    func handle(_ link: DeepLink) {
        switch link {
        case .open: break
        case .start: if !requested { start() }
        case .stop: stop()
        case .toggle: toggle()
        case .copy: _ = copyEndpoint()
        }
    }

    /// Status changes reload immediately; a bounded heartbeat renews the widget observation lease.
    func publishSnapshot(force: Bool = false) {
        let s = snapshot
        SharedStore.save(s)
        let changed = lastPublished.map { $0.status != s.status || $0.endpoint != s.endpoint || $0.port != s.port } ?? true
        if changed || force || (requested && Date().timeIntervalSince(lastWidgetReload) >= 60) {
            lastWidgetReload = .now
            WidgetCenter.shared.reloadTimelines(ofKind: SharedStore.widgetKind)
        }
        lastPublished = s
        #if os(iOS)
        syncLiveActivity(s)
        #endif
    }

    #if os(iOS)
    private func syncLiveActivity(_ s: ProxySnapshot) {
        guard !demo, #available(iOS 16.2, *) else { return }
        let wantsActivity = requested && s.status != .stopped && s.status != .error
        guard wantsActivity else {
            if let activity = liveActivity as? Activity<ProxyActivityAttributes> {
                let final = activity
                liveActivity = nil
                let last = ProxyActivityAttributes.ContentState(
                    status: s.status, endpoint: s.endpoint,
                    connections: s.connections, bytes: s.bytes)
                Task { await final.end(ActivityContent(state: last, staleDate: nil), dismissalPolicy: .immediate) }
            }
            return
        }
        let state = ProxyActivityAttributes.ContentState(
            status: s.status, endpoint: s.endpoint, connections: s.connections, bytes: s.bytes)
        if let activity = liveActivity as? Activity<ProxyActivityAttributes> {
            Task { await activity.update(ActivityContent(state: state, staleDate: s.expiresAt)) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            liveActivity = try Activity.request(
                attributes: ProxyActivityAttributes(startedAt: startedAt ?? .now),
                content: ActivityContent(state: state, staleDate: s.expiresAt),
                pushType: nil)
        } catch {
            liveActivity = nil
        }
    }
    #endif

    func refreshAddresses() {
        addresses = Hotspot.addresses().sorted { ($0.isHotspot ? 0 : 1) < ($1.isHotspot ? 0 : 1) }
    }
}
