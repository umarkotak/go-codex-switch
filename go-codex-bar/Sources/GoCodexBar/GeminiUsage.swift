import Foundation

enum GeminiUsageSource: String, CaseIterable, Sendable {
    case auto = "Auto"
    case antigravity = "Antigravity"
    case cli = "agy CLI"
}

struct GeminiUsageWindow: Identifiable, Sendable {
    let id: String
    let title: String
    let remainingPercent: Double?
    let resetDate: Date?
    let resetDescription: String?
    var isBlockedByWeeklyLimit = false

    /// The title without the provider prefix, for the narrow usage columns on a card.
    var shortTitle: String {
        self.title.replacingOccurrences(of: "Gemini ", with: "").replacingOccurrences(of: "Claude/GPT ", with: "Claude ")
    }
}

struct GeminiAccountSnapshot: Identifiable, Sendable {
    let id: String
    let email: String?
    let plan: String?
    let source: String
    let windows: [GeminiUsageWindow]
    let updatedAt: Date
    var isActive = false
    var isSaved = false
    var usageError: String? = nil

    var title: String { self.email ?? self.source }
}

enum GeminiUsageError: LocalizedError {
    case notRunning
    case authentication
    case noQuota
    case server(Int)
    case commandFailed
    case timeout
    case outputLimit
    case unsupportedCLI

    var errorDescription: String? {
        switch self {
        case .notRunning: "Open Antigravity or sign in with `agy`, then refresh."
        case .authentication: "Antigravity authentication is unavailable. Reopen Antigravity or sign in with `agy`, then refresh."
        case .noQuota: "Limits not available. Antigravity did not return measured quota."
        case let .server(status): "Antigravity usage returned HTTP \(status)."
        case .commandFailed: "Antigravity usage check failed. Open Antigravity or sign in with `agy`, then refresh."
        case .timeout: "Antigravity usage check timed out. Try refreshing again."
        case .outputLimit: "Antigravity usage response exceeded the size limit."
        case .unsupportedCLI: "Usage reports require agy 1.1.11 or newer. Update the Antigravity CLI."
        }
    }
}

enum GeminiUsageParser {
    static func parse(_ data: Data, source: String, identity: Data? = nil, cliReport: Bool = false) throws
        -> GeminiAccountSnapshot
    {
        let root = try self.object(data)
        try self.checkCode(root)
        let payload: [String: Any]
        if cliReport {
            if let command = root["command"] as? [String: Any] {
                guard root["status"] as? String == "SUCCESS",
                      command["name"] as? String == "usage",
                      let report = command["data"] as? [String: Any]
                else { throw GeminiUsageError.noQuota }
                payload = report
            } else {
                guard root["status"] == nil else { throw GeminiUsageError.noQuota }
                payload = root["response"] as? [String: Any] ?? root["summary"] as? [String: Any] ?? root
            }
        } else {
            payload = root["response"] as? [String: Any] ?? root["summary"] as? [String: Any] ?? root
        }
        let status = ((identity.flatMap { try? self.object($0) })?["userStatus"] as? [String: Any])
            ?? root["userStatus"] as? [String: Any]
        let email = self.nonEmpty(status?["email"] as? String)
        let tier = status?["userTier"] as? [String: Any]
        let planInfo = (status?["planStatus"] as? [String: Any])?["planInfo"] as? [String: Any]
        let plan = self.nonEmpty(tier?["name"] as? String) ??
            ["planDisplayName", "displayName", "productName", "planName", "planShortName"]
                .compactMap { self.nonEmpty(planInfo?[$0] as? String) }.first
        var windows: [GeminiUsageWindow] = []
        if let groups = payload["groups"] as? [[String: Any]] {
            for group in groups {
                let name = group["displayName"] as? String ?? group["display_name"] as? String
                    ?? group["name"] as? String ?? "Quota"
                let family = self.family(name, description: group["description"] as? String)
                let rawBuckets = group["buckets"] as? [[String: Any]] ?? []
                let parsedBuckets: [(id: String, label: String, cadence: String?, percent: Double?, disabled: Bool,
                                     resetDate: Date?, description: String?)] = rawBuckets.compactMap { bucket in
                    guard let id = bucket["bucketId"] as? String ?? bucket["bucket_id"] as? String
                        ?? bucket["id"] as? String else { return nil }
                    let remaining = bucket["remaining"] as? [String: Any]
                    let fraction = bucket["remainingFraction"] ?? bucket["remaining_fraction"]
                        ?? remaining?["remainingFraction"] ?? remaining?["remaining_fraction"]
                        ?? ((remaining?["case"] as? String == "remainingFraction") ? remaining?["value"] : nil)
                    let disabled = bucket["disabled"] as? Bool == true
                    let label = bucket["displayName"] as? String ?? bucket["display_name"] as? String
                        ?? bucket["name"] as? String ?? id
                    let cadence = self.cadence(bucket["window"] as? String, fallback: [id, label])
                    return (
                        id: id, label: label, cadence: cadence, percent: self.percent(fraction), disabled: disabled,
                        resetDate: self.date(bucket["resetTime"] ?? bucket["reset_time"]),
                        description: bucket["description"] as? String)
                }
                let weeklyLimitReached = parsedBuckets.contains {
                    $0.cadence == "Weekly" && !$0.disabled && $0.percent == 0
                }
                for bucket in parsedBuckets {
                    let blocked = weeklyLimitReached && bucket.cadence == "Session"
                        && bucket.disabled && bucket.percent != nil
                    windows.append(GeminiUsageWindow(
                        id: bucket.id, title: "\(family) \(bucket.cadence ?? bucket.label)",
                        remainingPercent: bucket.disabled ? nil : bucket.percent,
                        resetDate: bucket.resetDate,
                        resetDescription: bucket.description,
                        isBlockedByWeeklyLimit: blocked))
                }
            }
        } else if !cliReport {
            let configs = (status?["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"]
                as? [[String: Any]] ?? root["clientModelConfigs"] as? [[String: Any]] ?? []
            var pools: [String: GeminiUsageWindow] = [:]
            for config in configs {
                let model = (config["modelOrAlias"] as? [String: Any])?["model"] as? String ?? ""
                let label = config["label"] as? String ?? model
                let match = "\(model) \(label)".lowercased()
                guard !["image", "autocomplete", "lite"].contains(where: match.contains),
                      let quota = config["quotaInfo"] as? [String: Any] else { continue }
                let family: String
                if match.contains("gemini") { family = "Gemini" }
                else if match.contains("claude") || match.contains("gpt") { family = "Claude/GPT" }
                else { continue }
                let window = GeminiUsageWindow(
                    id: family, title: "\(family) Session", remainingPercent: self.percent(quota["remainingFraction"]),
                    resetDate: self.date(quota["resetTime"]), resetDescription: nil)
                if pools[family] == nil || (window.remainingPercent != nil &&
                    window.remainingPercent! < (pools[family]?.remainingPercent ?? .infinity))
                { pools[family] = window }
            }
            windows = Array(pools.values)
        }
        guard windows.contains(where: { $0.remainingPercent != nil }) else { throw GeminiUsageError.noQuota }
        var ids = Set<String>()
        windows = windows.filter { ids.insert($0.id).inserted }.sorted {
            func rank(_ window: GeminiUsageWindow) -> Int {
                let familyRank: Int = if window.title.hasPrefix("Gemini") { 0 }
                else if window.title.hasPrefix("Claude") || window.title.hasPrefix("GPT") { 2 }
                else { 4 }
                return familyRank + (window.title.contains("Weekly") ? 1 : 0)
            }
            return rank($0) == rank($1) ? $0.id < $1.id : rank($0) < rank($1)
        }
        return GeminiAccountSnapshot(
            id: email?.lowercased() ?? source, email: email, plan: plan, source: source,
            windows: windows, updatedAt: Date())
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GeminiUsageError.noQuota
        }
        return value
    }

    private static func checkCode(_ value: [String: Any]) throws {
        guard let code = value["code"] else { return }
        guard ["0", "ok", "success"].contains(String(describing: code).lowercased()) else {
            throw GeminiUsageError.noQuota
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func percent(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else { return nil }
        return number.doubleValue * 100
    }

    private static func knownReset(_ date: Date) -> Date? {
        let timestamp = date.timeIntervalSince1970
        return timestamp.isFinite && timestamp > 0 ? date : nil
    }

    private static func date(_ value: Any?) -> Date? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let parsed = ISO8601DateFormatter.codexDate(from: trimmed)
                ?? GeminiOAuthToken.date(trimmed)
                ?? Double(trimmed).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
            return parsed.flatMap(self.knownReset)
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            return self.knownReset(Date(timeIntervalSince1970: number.doubleValue))
        }
        return nil
    }

    private static func family(_ name: String, description: String? = nil) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.contains("gemini") && !trimmed.contains(where: \.isNumber) { return "Gemini" }
        let prefix = "models within this group:"
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           desc.hasPrefix(prefix)
        {
            let roster = desc.dropFirst(prefix.count)
            let models = roster.split(separator: ",")
            if !models.isEmpty,
               models.allSatisfy({ self.thirdPartyFamily(in: String($0)) != nil }),
               let family = self.thirdPartyFamily(in: String(roster))
            {
                return family
            }
        }
        return self.thirdPartyFamily(in: lower) ?? (trimmed.isEmpty ? "Quota" : trimmed)
    }

    private static func thirdPartyFamily(in lowercased: String) -> String? {
        let hasClaude = lowercased.contains("claude")
        let hasGPT = lowercased.contains("gpt") || lowercased.contains("openai")
        switch (hasClaude, hasGPT) {
        case (true, true): return "Claude/GPT"
        case (true, false): return "Claude"
        case (false, true): return "GPT"
        case (false, false): return nil
        }
    }

    private static func cadence(_ explicit: String?, fallback: [String]) -> String? {
        let explicitTrimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawValues = explicitTrimmed.isEmpty ? fallback : [explicitTrimmed]
        let candidates = rawValues.map { value -> String in
            var normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            if normalized.hasSuffix(" limit") { normalized.removeLast(" limit".count) }
            return normalized
        }
        func matches(_ alias: String) -> Bool {
            candidates.contains { $0 == alias || $0.hasSuffix("-\(alias)") || $0.contains(alias) }
        }
        if matches("weekly") { return "Weekly" }
        if ["5h", "5-hour", "five-hour", "five hour", "session"].contains(where: matches) { return "Session" }
        return nil
    }
}
