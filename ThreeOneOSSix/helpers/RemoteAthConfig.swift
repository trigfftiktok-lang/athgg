import Foundation
import Combine

/// Live remote config polled from the ATH External control panel.
/// While the app is in the foreground the config is refreshed every few seconds
/// so maintenance, button visibility, names and package versions apply without restart.
@MainActor
final class RemoteAthConfig: ObservableObject {
    static let shared = RemoteAthConfig()

    struct Maintenance: Codable, Equatable {
        var enabled: Bool
        var message: String
    }

    struct Button: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var visible: Bool
        var package: String
        var version: Int
        var url: String?
        var sha256: String?
    }

    struct Mode: Codable, Equatable {
        var visible: Bool
        var title: String
        var buttons: [Button]
    }

    struct Payload: Codable, Equatable {
        var maintenance: Maintenance
        var modes: [String: Mode]
        var updated_at: String?
    }

    @Published private(set) var payload: Payload?
    @Published private(set) var lastError: String?
    @Published private(set) var isPolling = false

    /// Override this if the panel is hosted elsewhere. Must end without trailing slash.
    /// Example: https://your-worker.example.com
    static var baseURL: String = {
        // Prefer a compile-time override via Info.plist key ATHExternalBaseURL
        if let raw = Bundle.main.object(forInfoDictionaryKey: "ATHExternalBaseURL") as? String,
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        // Fallback — change this to your deployed control panel origin
        return "https://athcheat.shop"
    }()

    private var timer: Timer?
    private var lastETag: String?
    private let pollInterval: TimeInterval = 4.0
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private init() {}

    func startPolling() {
        guard !isPolling else { return }
        isPolling = true
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
    }

    func stopPolling() {
        isPolling = false
        timer?.invalidate()
        timer = nil
    }

    func refresh() async {
        guard let url = URL(string: "\(Self.baseURL)/api/ath-external/config") else {
            lastError = "bad_base_url"
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let etag = lastETag {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 304 { return }
                if let etag = http.value(forHTTPHeaderField: "ETag") { lastETag = etag }
                guard (200..<300).contains(http.statusCode) else {
                    lastError = "http_\(http.statusCode)"
                    return
                }
            }
            struct Envelope: Codable {
                var ok: Bool?
                var maintenance: Maintenance
                var modes: [String: Mode]
                var updated_at: String?
            }
            let decoded = try JSONDecoder().decode(Envelope.self, from: data)
            let next = Payload(maintenance: decoded.maintenance, modes: decoded.modes, updated_at: decoded.updated_at)
            if next != payload {
                payload = next
            }
            lastError = nil
            // Kick package downloads for any version bumps
            await ensurePackages(for: next)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Package cache

    private var packageDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("ATHExternalPackages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Local path for a package filename (downloaded remote or nil if missing).
    func localPackageURL(filename: String) -> URL? {
        let url = packageDir.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func ensurePackages(for payload: Payload) async {
        for mode in payload.modes.values {
            for btn in mode.buttons where btn.visible {
                await downloadIfNeeded(button: btn)
            }
        }
    }

    private func downloadIfNeeded(button: Button) async {
        let dest = packageDir.appendingPathComponent(button.package)
        let metaKey = "ath.pkg.ver.\(button.package)"
        let known = UserDefaults.standard.integer(forKey: metaKey)
        if known == button.version, FileManager.default.fileExists(atPath: dest.path) {
            return
        }
        // Prefer relative URL from config, else construct
        let urlString: String
        if let u = button.url, u.hasPrefix("http") {
            urlString = u
        } else if let u = button.url, u.hasPrefix("/") {
            urlString = Self.baseURL + u
        } else {
            urlString = "\(Self.baseURL)/api/ath-external/packages/\(button.package)"
        }
        guard let url = URL(string: urlString) else { return }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            try data.write(to: dest, options: .atomic)
            UserDefaults.standard.set(button.version, forKey: metaKey)
            log("ath-external: package \(button.package) v\(button.version) cached (\(data.count) bytes)")
        } catch {
            log("ath-external: package download failed \(button.package) — \(error)")
        }
    }

    // MARK: - Convenience accessors

    var isMaintenance: Bool {
        payload?.maintenance.enabled == true
    }

    var maintenanceMessage: String {
        payload?.maintenance.message ?? "System under maintenance."
    }

    func mode(for key: String) -> Mode? {
        payload?.modes[key]
    }

    func visibleButtons(for key: String) -> [Button] {
        guard let mode = mode(for: key), mode.visible else { return [] }
        return mode.buttons.filter { $0.visible }
    }
}
