import Foundation

struct RelayConfig: Codable, Equatable {
    // Info
    var name: String = "NostrRelay"
    var description: String = "A fresh nostr-rs-relay"
    var pubkey: String = "" // Admin pubkey
    var contact: String = ""
    var url: String = "ws://localhost:8080"
    var icon: String = ""

    // Network
    var bindAddress: String = "0.0.0.0"
    var port: Int = 8080

    // Limits
    var maxEventSize: Int = 131072 // 128KB
    var maxWSMessageBytes: Int = 131072 // 128KB
    var maxWSFrameBytes: Int = 131072 // 128KB
    // Rate limits. 0 means unlimited (the key is then left out of config.toml,
    // which is how nostr-rs-relay spells "no limit" — both are Option<u32>).
    // messages_per_sec is relay-wide backpressure on the single DB writer, not
    // per client; subscriptions_per_min is per connection.
    var messagesPerSec: Int = 20
    var subscriptionsPerMin: Int = 60

    // Security / Spam
    var spamFilterEnabled: Bool = false
    var blockedPubkeys: [String] = []
    var blockedKeywords: [String] = []
    // Rejects a repeat of the same text note (kind 1/1111) from the same key
    // within the window. The relay only applies it to those kinds.
    var dedupEnabled: Bool = true
    var dedupWindowSeconds: Int = 900
    // Web-of-trust gate: only keys within `wotHops` follow-hops of `wotRoot`
    // may publish notes, reposts, reactions and comments (kinds 1/6/7/1111).
    // DMs (1059), app data (30078) and everything else stay open.
    var wotEnabled: Bool = false
    var wotRoot: String = "" // hex pubkey
    var wotHops: Int = 2
    // Contact lists are fetched from this relay itself plus these.
    var wotSeedRelays: [String] = ["wss://relay.primal.net"]
    var wotRefreshSeconds: Int = 3600

    var appSpecific: AppSpecific = AppSpecific()

    struct AppSpecific: Codable, Equatable {
        var launchAtLogin: Bool = false
        var autoStart: Bool = true // Start relay when app launches
        var useManualConfig: Bool = false // If true, don't overwrite config.toml from UI
        var verboseLogging: Bool = false // Full INFO relay logs (uses more energy)
        // Bumped when a stored value has to be re-defaulted. Files written
        // before this key existed decode as version 0.
        var settingsVersion: Int = 3

        init() {}

        // Tolerate settings.json files written before new keys existed
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
            useManualConfig = try c.decodeIfPresent(Bool.self, forKey: .useManualConfig) ?? false
            verboseLogging = try c.decodeIfPresent(Bool.self, forKey: .verboseLogging) ?? false
            settingsVersion = try c.decodeIfPresent(Int.self, forKey: .settingsVersion) ?? 0

            if settingsVersion < 1 {
                // autoStart was written to disk but never wired up or exposed in
                // the UI, so a stored `false` is a dead default rather than a
                // user's choice. Adopt the new default exactly once.
                autoStart = true
            } else {
                autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? true
            }
            // Version-specific migrations that touch RelayConfig fields run in
            // RelayConfig.init(from:), which reads the stored version itself.
            settingsVersion = 3
        }
    }
}

// Lenient decoding. Swift's synthesized init(from:) throws keyNotFound for any key
// missing from the stored JSON, even when the property has a default value — so
// adding a field to RelayConfig would silently reset every saved setting back to
// its default. Decoding key by key keeps older settings.json files readable.
extension RelayConfig {
    // Keys written by earlier versions that no longer map to a property.
    private enum LegacyKeys: String, CodingKey {
        case maxMessageSize // v1.2: split into maxWSMessageBytes / maxWSFrameBytes
    }

    init(from decoder: Decoder) throws {
        self.init() // start from the defaults above
        let c = try decoder.container(keyedBy: CodingKeys.self)

        if let v = try c.decodeIfPresent(String.self, forKey: .name) { name = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .description) { description = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .pubkey) { pubkey = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .contact) { contact = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .url) { url = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .icon) { icon = v }

        if let v = try c.decodeIfPresent(String.self, forKey: .bindAddress) { bindAddress = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .port) { port = v }

        if let v = try c.decodeIfPresent(Int.self, forKey: .maxEventSize) { maxEventSize = v }

        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let legacyMessageSize = try legacy.decodeIfPresent(Int.self, forKey: .maxMessageSize)
        if let v = try c.decodeIfPresent(Int.self, forKey: .maxWSMessageBytes) ?? legacyMessageSize {
            maxWSMessageBytes = v
        }
        if let v = try c.decodeIfPresent(Int.self, forKey: .maxWSFrameBytes) ?? legacyMessageSize {
            maxWSFrameBytes = v
        }

        if let v = try c.decodeIfPresent(Int.self, forKey: .messagesPerSec) { messagesPerSec = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .subscriptionsPerMin) { subscriptionsPerMin = v }

        if let v = try c.decodeIfPresent(Bool.self, forKey: .spamFilterEnabled) { spamFilterEnabled = v }
        if let v = try c.decodeIfPresent([String].self, forKey: .blockedPubkeys) { blockedPubkeys = v }
        if let v = try c.decodeIfPresent([String].self, forKey: .blockedKeywords) { blockedKeywords = v }

        if let v = try c.decodeIfPresent(Bool.self, forKey: .dedupEnabled) { dedupEnabled = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .dedupWindowSeconds) { dedupWindowSeconds = v }
        if let v = try c.decodeIfPresent(Bool.self, forKey: .wotEnabled) { wotEnabled = v }
        if let v = try c.decodeIfPresent(String.self, forKey: .wotRoot) { wotRoot = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .wotHops) { wotHops = v }
        if let v = try c.decodeIfPresent([String].self, forKey: .wotSeedRelays) { wotSeedRelays = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .wotRefreshSeconds) { wotRefreshSeconds = v }

        // Read the stored version before AppSpecific bumps it.
        let storedVersion = (try? c.nestedContainer(keyedBy: VersionKeys.self, forKey: .appSpecific))
            .flatMap { try? $0.decodeIfPresent(Int.self, forKey: .settingsVersion) } ?? 0
        if let v = try c.decodeIfPresent(AppSpecific.self, forKey: .appSpecific) { appSpecific = v }

        if storedVersion < 2 {
            // v2 (Dec 2026): the keyword list was saved under a key the relay
            // never read, so it never blocked anything. Seed the domain from the
            // ETH-airdrop reply wave of 2026-12-08 so the first fixed build
            // stops it without a manual settings edit.
            if !blockedKeywords.contains(where: { $0.caseInsensitiveCompare("evmnest") == .orderedSame }) {
                blockedKeywords.append("evmnest")
            }
            spamFilterEnabled = true
        }
    }

    private enum VersionKeys: String, CodingKey { case settingsVersion }

    static func isHexPubkey(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The settingsVersion stored in a settings.json blob (0 when absent).
    static func storedSettingsVersion(in data: Data) -> Int {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let app = obj["appSpecific"] as? [String: Any],
              let v = app["settingsVersion"] as? Int else { return 0 }
        return v
    }
}

enum ConfigError: LocalizedError {
    case encodeFailed(underlying: Error)
    case writeFailed(path: String, underlying: Error)
    case readFailed(path: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .encodeFailed(let underlying):
            return "Could not encode settings: \(underlying.localizedDescription)"
        case .writeFailed(let path, let underlying):
            return "Could not write \(path): \(underlying.localizedDescription)"
        case .readFailed(let path, let underlying):
            return "Could not read \(path): \(underlying.localizedDescription)"
        }
    }
}

@MainActor
class ConfigurationService: ObservableObject {
    @Published var config: RelayConfig

    /// Non-nil when the last save or load failed. Surfaced in Settings so that a
    /// failed write is visible instead of being swallowed by `try?`.
    @Published var lastError: String?
    @Published var lastSavedAt: Date?

    private let fileManager = FileManager.default
    private let appSupportDir: URL
    private let configFileURL: URL
    private let tomlFileURL: URL

    init() {
        // Setup paths
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            // Fall back to temp directory if Application Support is inaccessible
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("NostrRelayApp")
            self.appSupportDir = fallback
            self.configFileURL = fallback.appendingPathComponent("settings.json")
            self.tomlFileURL = fallback.appendingPathComponent("config.toml")
            self.config = RelayConfig()
            try? fileManager.createDirectory(at: fallback, withIntermediateDirectories: true)
            return
        }

        self.appSupportDir = appSupport.appendingPathComponent("NostrRelayApp")
        self.configFileURL = self.appSupportDir.appendingPathComponent("settings.json")
        self.tomlFileURL = self.appSupportDir.appendingPathComponent("config.toml")

        // Create directory if needed
        do {
            try fileManager.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        } catch {
            self.lastError = ConfigError.writeFailed(path: appSupportDir.path, underlying: error).localizedDescription
        }

        // Load config
        self.config = RelayConfig()
        var migratedSettings = false
        if fileManager.fileExists(atPath: configFileURL.path) {
            do {
                let data = try Data(contentsOf: configFileURL)
                self.config = try JSONDecoder().decode(RelayConfig.self, from: data)
                migratedSettings = RelayConfig.storedSettingsVersion(in: data) < RelayConfig.AppSpecific().settingsVersion
            } catch {
                // Keep the defaults, but say so rather than pretending the file was empty.
                self.lastError = ConfigError.readFailed(path: configFileURL.path, underlying: error).localizedDescription
            }
        }

        // Materialise config.toml only when it is missing. Regenerating it on every
        // launch silently discarded hand-edited TOML.
        //
        // This writes the TOML directly rather than calling save(), on purpose:
        // save() would also rewrite settings.json with the defaults we just fell
        // back to — destroying a settings.json we failed to read — and would clear
        // the load error before the user ever saw it. An unreadable settings.json
        // now survives until the user explicitly saves over it.
        if migratedSettings {
            // A settings migration changed values the relay must see (v2 fixes
            // the keyword key and seeds the content block). Persist it once:
            // settings.json gets the new version, config.toml is regenerated
            // unless the user runs a hand-edited TOML. Only reached when
            // settings.json decoded, so this never overwrites an unreadable file.
            _ = save()
        } else if !fileManager.fileExists(atPath: tomlFileURL.path) {
            do {
                try generateTOML().write(to: tomlFileURL, atomically: true, encoding: .utf8)
            } catch {
                self.lastError = ConfigError.writeFailed(path: tomlFileURL.path, underlying: error).localizedDescription
            }
        }
    }

    /// Persists settings.json and, unless manual mode is on, regenerates config.toml.
    /// Returns false and populates `lastError` when anything failed to write.
    @discardableResult
    func save() -> Bool {
        do {
            try performSave()
            lastError = nil
            lastSavedAt = Date()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func performSave() throws {
        // 1. Save JSON for App State
        let data: Data
        do {
            data = try JSONEncoder().encode(config)
        } catch {
            throw ConfigError.encodeFailed(underlying: error)
        }

        do {
            try data.write(to: configFileURL, options: .atomic)
        } catch {
            throw ConfigError.writeFailed(path: configFileURL.path, underlying: error)
        }

        // 2. Generate TOML for Relay (ONLY if not using manual config, or if the
        // file is missing entirely — the relay needs something to launch with).
        if !config.appSpecific.useManualConfig || !fileManager.fileExists(atPath: tomlFileURL.path) {
            do {
                try generateTOML().write(to: tomlFileURL, atomically: true, encoding: .utf8)
            } catch {
                throw ConfigError.writeFailed(path: tomlFileURL.path, underlying: error)
            }
        }
    }

    func loadRawTOML() -> String {
        guard fileManager.fileExists(atPath: tomlFileURL.path) else {
            return generateTOML() // Nothing on disk yet: show what we would write
        }
        do {
            let data = try Data(contentsOf: tomlFileURL)
            guard let str = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            lastError = nil
            return str
        } catch {
            lastError = ConfigError.readFailed(path: tomlFileURL.path, underlying: error).localizedDescription
            return generateTOML()
        }
    }

    /// Writes config.toml verbatim. Returns false and populates `lastError` on failure.
    @discardableResult
    func saveRawTOML(_ content: String) -> Bool {
        do {
            try content.write(to: tomlFileURL, atomically: true, encoding: .utf8)
            lastError = nil
            lastSavedAt = Date()
            return true
        } catch {
            lastError = ConfigError.writeFailed(path: tomlFileURL.path, underlying: error).localizedDescription
            return false
        }
    }

    func getConfigPath() -> String {
        return tomlFileURL.path
    }

    func getDataDirectory() -> URL {
        let dataDir = appSupportDir.appendingPathComponent("data")
        try? fileManager.createDirectory(at: dataDir, withIntermediateDirectories: true)
        return dataDir
    }

    /// Escapes a value for a TOML basic string. Without this, a quote or backslash in
    /// a pubkey, keyword or path produces invalid TOML and the relay refuses to start.
    private func tomlEscape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    private func tomlStringArray(_ values: [String]) -> String {
        return values.map { "\"\(tomlEscape($0))\"" }.joined(separator: ", ")
    }

    /// `messages_per_sec` / `subscriptions_per_min` are `Option<u32>` in the
    /// relay (src/config.rs), and an absent key means unlimited. Emitting `0`
    /// would instead be a hard zero, so omit the line entirely at 0.
    private func rateLimitLines() -> String {
        var lines: [String] = []
        if config.messagesPerSec > 0 {
            lines.append("messages_per_sec = \(config.messagesPerSec)")
        }
        if config.subscriptionsPerMin > 0 {
            lines.append("subscriptions_per_min = \(config.subscriptionsPerMin)")
        }
        return lines.joined(separator: "\n        ")
    }

    /// The relay reads `[spam_filter.deduplication]`; without the table dedup is off.
    private func dedupSection() -> String {
        guard config.dedupEnabled, config.dedupWindowSeconds > 0 else { return "" }
        return "\n[spam_filter.deduplication]\nenabled = true\nwindow_seconds = \(config.dedupWindowSeconds)"
    }

    /// `[spam_filter.wot]`, only when enabled with a valid hex root. The relay
    /// fetches contact lists from itself (loopback) plus the seed relays.
    private func wotSection() -> String {
        let root = config.wotRoot.trimmingCharacters(in: .whitespaces).lowercased()
        guard config.wotEnabled, RelayConfig.isHexPubkey(root) else { return "" }
        let seeds = ["ws://127.0.0.1:\(config.port)"] + config.wotSeedRelays.filter { !$0.isEmpty }
        return """

        [spam_filter.wot]
        enabled = true
        root = "\(root)"
        hops = \(min(max(config.wotHops, 1), 2))
        kinds = [1, 6, 7, 1111]
        seed_relays = [\(tomlStringArray(seeds))]
        refresh_seconds = \(max(config.wotRefreshSeconds, 300))
        """
    }

    private func generateTOML() -> String {
        var relayPageLine = ""
        if let landingPage = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "templates") {
            relayPageLine = "relay_page = \"\(landingPage.path)\""
        }

        return """
        # NostrRelayApp Configuration
        # Generated: \(Date())

        [info]
        relay_url = "\(tomlEscape(config.url))"
        name = "\(tomlEscape(config.name))"
        description = "\(tomlEscape(config.description))"
        pubkey = "\(tomlEscape(config.pubkey))"
        contact = "\(tomlEscape(config.contact))"
        relay_icon = "\(tomlEscape(config.icon))"
        \(relayPageLine)

        [network]
        address = "\(tomlEscape(config.bindAddress))"
        port = \(config.port)

        [database]
        engine = "sqlite"
        data_directory = "\(tomlEscape(getDataDirectory().path))"

        [limits]
        max_event_bytes = \(config.maxEventSize)
        max_ws_message_bytes = \(config.maxWSMessageBytes)
        max_ws_frame_bytes = \(config.maxWSFrameBytes)
        \(rateLimitLines())

        [logging]
        # We don't set a folder path here because we capture stdout/stderr directly from the process
        # But we can set log level via env var RUST_LOG

        [options]
        reject_future_seconds = 1800

        [spam_filter]
        enabled = \(config.spamFilterEnabled)
        blocked_pubkeys = [\(tomlStringArray(config.blockedPubkeys))]
        blocked_content = [\(tomlStringArray(config.blockedKeywords))]
        \(dedupSection())
        \(wotSection())
        """
    }
}
