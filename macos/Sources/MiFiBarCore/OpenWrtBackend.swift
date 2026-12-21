import Foundation

// MARK: - OpenWrt Backend (ubus JSON-RPC)
//
// Alternative backend for ZTE pocket Wi-Fi devices reflashed with OpenWrt
// (verified target shape: F50 Pro + tanjiu90/f50pro-dualboot-kit firmware,
// OpenWrt 25.12.6, LuCI at 192.168.77.1, custom modem pages under
// /cgi-bin/luci/admin/modem/*). Stock firmware keeps using the /goform/ path
// in RouterClient; this file only speaks to rpcd's /ubus endpoint.
//
// Modem object/method names are DISCOVERED at runtime: after session login
// we `list` ubus objects, pick modem-looking objects, and map method names
// by keyword with fallbacks. The mu300 family is now source-verified
// (2026-12-20, dikeckaan/mu300-linux luci-app-mu300 and its kanoqwq
// u30pro_openwrt fork that the F50 Pro firmware derives from): object
// `mu300dash` with sms_list/sms_show/sms_send/sms_job/sms_delete,
// sim_get, data_sim_get/data_sim_set/data_sim_status and
// physical_sim_get. All params are Strings; `slot` is the logical stack
// "0"/"1" (not a physical card id), sms_send is async (poll sms_job),
// data_sim_set is async (poll data_sim_status), and replies carry an
// `ok` flag that must be checked — a rejected send still returns ubus
// success. Standard objects (session, system, network.interface,
// iwinfo, dhcp/luci-rpc leases) follow stock OpenWrt.
//
// Credentials: the root password is read from the same Keychain store as the
// stock admin password (keyed by gateway IP) and is only ever sent to the
// gateway's /ubus login. Nothing here logs SMS bodies or SIM identifiers.

/// Which backend RouterClient should use for a gateway.
public enum GatewayBackendMode: String, CaseIterable, Codable, Sendable {
    case auto
    case stock
    case openWrt

    public var title: String {
        switch self {
        case .auto: return "自动"
        case .stock: return "原厂"
        case .openWrt: return "OpenWrt"
        }
    }
}

/// Minimal JSON value used for defensive ubus payload parsing.
public enum OpenWrtJSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([OpenWrtJSONValue])
    case object([String: OpenWrtJSONValue])

    public init(any value: Any) {
        switch value {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            // JSONSerialization bridges booleans as NSNumber with objCType "c".
            if String(cString: number.objCType) == "c" {
                self = .bool(number.boolValue)
            } else if number.doubleValue == Double(number.int64Value),
                      abs(number.doubleValue) < 9.0e15 {
                self = .int(number.int64Value)
            } else {
                self = .double(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.map { OpenWrtJSONValue(any: $0) })
        case let dict as [String: Any]:
            self = .object(dict.mapValues { OpenWrtJSONValue(any: $0) })
        default:
            self = .null
        }
    }

    public var objectValue: [String: OpenWrtJSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public var arrayValue: [OpenWrtJSONValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    public var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value):
            return value == value.rounded() ? String(Int64(value)) : String(value)
        case .bool(let value): return value ? "1" : "0"
        default: return nil
        }
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(exactly: value.rounded())
        case .string(let value): return Int64(value.trimmingCharacters(in: .whitespaces))
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        case .string(let value): return Double(value.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .int(let value): return value != 0
        case .string(let value):
            switch value.trimmingCharacters(in: .whitespaces).lowercased() {
            case "1", "true", "yes", "on", "up", "online", "connected": return true
            case "0", "false", "no", "off", "down", "offline", "disconnected": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// First value whose key matches any alias (case-insensitive, `_`/`-` ignored).
    public func field(_ aliases: [String]) -> OpenWrtJSONValue? {
        guard let dict = objectValue else { return nil }
        let wanted = Set(aliases.map(Self.normalizedKey))
        for (key, value) in dict where wanted.contains(Self.normalizedKey(key)) {
            if value != .null { return value }
        }
        return nil
    }

    /// Depth-first search for the first field matching any alias, anywhere below.
    public func deepField(_ aliases: [String]) -> OpenWrtJSONValue? {
        if let direct = field(aliases) { return direct }
        switch self {
        case .object(let dict):
            for value in dict.values {
                if let found = value.deepField(aliases) { return found }
            }
        case .array(let array):
            for value in array {
                if let found = value.deepField(aliases) { return found }
            }
        default:
            break
        }
        return nil
    }

    /// All arrays of objects found anywhere below (SMS / lease / station lists).
    public func objectArrays() -> [[[String: OpenWrtJSONValue]]] {
        var out: [[[String: OpenWrtJSONValue]]] = []
        switch self {
        case .array(let array):
            let dicts = array.compactMap { $0.objectValue }
            if !dicts.isEmpty, dicts.count == array.count {
                out.append(dicts)
            }
            for value in array { out.append(contentsOf: value.objectArrays()) }
        case .object(let dict):
            for value in dict.values { out.append(contentsOf: value.objectArrays()) }
        default:
            break
        }
        return out
    }

    public static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

// MARK: - Discovery mapping (pure, unit-tested)

public struct OpenWrtDiscoveredAPI: Equatable, Sendable {
    public var objects: [String]
    public var methodsByObject: [String: [String]]
    public var modemObject: String?
    public var statusMethod: String?
    public var smsListMethod: String?
    public var smsSendMethod: String?
    public var smsDeleteMethod: String?
    public var smsMarkReadMethod: String?
    public var smsJobMethod: String?
    public var simSwitchMethod: String?
    public var simSwitchStatusMethod: String?
    public var simInfoMethod: String?
    public var physicalSimMethod: String?

    public var hasModemWrites: Bool {
        smsSendMethod != nil && simSwitchMethod != nil
    }

    /// Object-name fragments that suggest a cellular modem service.
    static let modemObjectHints = [
        "modem", "cellular", "wwan", "unisoc", "mu300", "u30", "f50",
        "zte", "qmi", "mbim", "sim", "sms", "mifi", "5g", "lte", "nr"
    ]

    public static func discover(methodsByObject: [String: [String]]) -> OpenWrtDiscoveredAPI {
        let objects = methodsByObject.keys.sorted()
        // Prefer objects whose name looks modem-ish AND that expose sms/sim methods.
        func score(_ object: String) -> Int {
            let name = object.lowercased()
            var value = 0
            for hint in modemObjectHints where name.contains(hint) { value += 2 }
            let methods = (methodsByObject[object] ?? []).map { $0.lowercased() }
            if methods.contains(where: { $0.contains("sms") || $0.contains("message") }) { value += 4 }
            if methods.contains(where: { $0.contains("sim") || $0.contains("slot") }) { value += 4 }
            if methods.contains(where: { $0.contains("signal") || $0.contains("rsrp") }) { value += 2 }
            // Standard OpenWrt objects are never the modem service.
            if ["session", "system", "network", "network.interface", "network.device",
                "iwinfo", "dhcp", "uci", "service", "file", "log", "hostapd",
                "wpa_supplicant", "luci", "luci-rpc", "rc", "firewall"].contains(name)
                || name.hasPrefix("network.") || name.hasPrefix("hostapd.") {
                value = -100
            }
            return value
        }
        let modemObject = objects
            .map { ($0, score($0)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .first?.0

        func pick(_ object: String?, _ candidates: [String]) -> String? {
            guard let object, let methods = methodsByObject[object] else { return nil }
            let lowered = methods.map { ($0, OpenWrtJSONValue.normalizedKey($0)) }
            for candidate in candidates {
                let wanted = OpenWrtJSONValue.normalizedKey(candidate)
                if let hit = lowered.first(where: { $0.1 == wanted }) { return hit.0 }
            }
            for candidate in candidates {
                let wanted = OpenWrtJSONValue.normalizedKey(candidate)
                if let hit = lowered.first(where: { $0.1.contains(wanted) }) { return hit.0 }
            }
            return nil
        }

        return OpenWrtDiscoveredAPI(
            objects: objects,
            methodsByObject: methodsByObject,
            modemObject: modemObject,
            statusMethod: pick(modemObject, ["status", "get_status", "info", "get_info",
                                             "overview", "signal", "get_signal", "state",
                                             "query", "get", "cellular_status", "modem_status"]),
            smsListMethod: pick(modemObject, ["list_sms", "sms_list", "get_sms", "list_messages",
                                              "messages", "sms", "inbox", "get_messages",
                                              "list", "read_sms"]),
            smsSendMethod: pick(modemObject, ["send_sms", "sms_send", "send_message",
                                              "send", "sms_send_message"]),
            smsDeleteMethod: pick(modemObject, ["delete_sms", "sms_delete", "delete_message",
                                                "delete", "remove_sms", "del_sms"]),
            // mu300 has no mark-read method: sms_show returns the full text
            // and marks the message read as a side effect.
            smsMarkReadMethod: pick(modemObject, ["mark_read", "mark_sms_read", "set_read",
                                                  "sms_mark_read", "sms_show", "read_message",
                                                  "set_msg_read"]),
            smsJobMethod: pick(modemObject, ["sms_job"]),
            simSwitchMethod: pick(modemObject, ["data_sim_set", "switch_sim", "sim_switch",
                                                "set_sim", "switch_slot", "set_slot",
                                                "select_sim", "change_sim", "sim_select",
                                                "switch_card"]),
            simSwitchStatusMethod: pick(modemObject, ["data_sim_status"]),
            simInfoMethod: pick(modemObject, ["sim_get", "data_sim_get", "sim_info",
                                              "get_sim", "sim_status", "list_sim",
                                              "slots", "cards", "sim_list"]),
            physicalSimMethod: pick(modemObject, ["physical_sim_get"])
        )
    }
}

// MARK: - Defensive payload parsing (pure, unit-tested)

public enum OpenWrtPayloadParser {
    /// Parses an SMS list payload of unknown shape into existing SmsItem models.
    /// Accepts a bare array, or an object wrapping one under any key.
    public static func parseSmsItems(from payload: OpenWrtJSONValue) -> [SmsItem] {
        let candidateArrays = payload.objectArrays()
        // Prefer the array whose entries look most like SMS records.
        func smsScore(_ dicts: [[String: OpenWrtJSONValue]]) -> Int {
            dicts.reduce(0) { sum, dict in
                let keys = Set(dict.keys.map(OpenWrtJSONValue.normalizedKey))
                var score = 0
                if !keys.isDisjoint(with: ["number", "phone", "sender", "address", "from", "msisdn"]) { score += 2 }
                if !keys.isDisjoint(with: ["body", "content", "text", "message", "msg"]) { score += 2 }
                if !keys.isDisjoint(with: ["id", "index", "msgid"]) { score += 1 }
                return sum + score
            }
        }
        guard let best = candidateArrays.max(by: { smsScore($0) < smsScore($1) }),
              smsScore(best) > 0 else {
            return []
        }
        var items: [SmsItem] = []
        for (offset, dict) in best.enumerated() {
            let value = OpenWrtJSONValue.object(dict)
            let number = value.field(["number", "phone", "sender", "address", "from", "msisdn", "peer"])?.stringValue ?? ""
            // mu300 sms_list rows carry only a truncated `preview`; the full
            // body needs sms_show, which also marks the message read, so
            // listing deliberately stays with the preview.
            let body = value.field(["body", "content", "text", "message", "msg", "preview"])?.stringValue ?? ""
            guard !number.isEmpty || !body.isEmpty else { continue }
            let id = value.field(["id", "index", "msg_id", "message_id"])?.stringValue ?? "owrt-\(offset)"
            let rawDate = value.field(["date", "time", "timestamp", "datetime", "received_at", "created_at"])?.stringValue ?? ""
            var tag: SmsTag
            if let readFlag = value.field(["read", "is_read"])?.boolValue {
                // Boolean read flag: false means unread (bool stringValue
                // is "0"/"1", which would invert this in parseSmsTag).
                tag = readFlag ? .read : .unread
            } else if let unreadFlag = value.field(["unread"])?.boolValue {
                tag = unreadFlag ? .unread : .read
            } else {
                tag = parseSmsTag(value.field(["tag", "status", "state"]))
            }
            if value.field(["dir"])?.stringValue?.lowercased() == "mo" { tag = .sent }
            items.append(SmsItem(
                id: id,
                number: number,
                body: body,
                displayTime: displayTime(rawDate: rawDate),
                rawDate: rawDate,
                tag: tag,
                otpCode: extractOtpCode(from: body)
            ))
        }
        return items
    }

    static func parseSmsTag(_ value: OpenWrtJSONValue?) -> SmsTag {
        guard let value else { return .unknown }
        if let flag = value.boolValue, value.objectValue == nil, value.arrayValue == nil {
            // Ambiguous alone; only trust explicit read/unread strings below.
            _ = flag
        }
        let raw = (value.stringValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch raw {
        case "0", "read", "seen": return .read
        case "1", "unread", "new": return .unread
        case "2", "sent", "out", "outgoing": return .sent
        case "3", "failed", "error": return .failed
        case "4", "draft": return .draft
        case "true": return .read
        case "false": return .unread
        default: return .unknown
        }
    }

    static func displayTime(rawDate: String) -> String {
        let trimmed = rawDate.trimmingCharacters(in: .whitespaces)
        if let epoch = Double(trimmed), epoch > 1_000_000_000 {
            let seconds = epoch > 10_000_000_000 ? epoch / 1000 : epoch
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm"
            return formatter.string(from: Date(timeIntervalSince1970: seconds))
        }
        // Trim ISO-like timestamps to "MM-dd HH:mm" when possible.
        if trimmed.count >= 16, trimmed.contains("-") {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 5)
            let end = trimmed.index(trimmed.startIndex, offsetBy: 16)
            return String(trimmed[start..<end]).replacingOccurrences(of: "T", with: " ")
        }
        return trimmed
    }

    static func extractOtpCode(from body: String) -> String? {
        // 4-8 digit standalone code, mirroring the stock path's intent.
        var current = ""
        var best: String?
        for character in body + " " {
            if character.isNumber {
                current.append(character)
            } else {
                if (4...8).contains(current.count) { best = best ?? current }
                current = ""
            }
        }
        return best
    }

    /// Maps a free-form active-SIM descriptor onto the existing card model.
    /// mu300 reports the logical data stack as `actual_sim`/`data_sim`
    /// (0 or 1); those win over any nested per-slot `slot` fields, so
    /// aliases are probed in priority order, one at a time. Stock wire
    /// values 11/12 keep their meaning.
    public static func parseActiveSim(from payload: OpenWrtJSONValue) -> SimCardOption? {
        var raw = ""
        for alias in ["actual_sim", "data_sim", "active_sim", "current_sim",
                      "saved_sim", "active_slot", "sim_slot",
                      "active_card", "sim_index", "card_index", "selected_sim"] {
            if let value = payload.deepField([alias])?.stringValue?
                .trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty {
                raw = value
                break
            }
        }
        guard !raw.isEmpty else { return nil }
        if raw == "11" { return .sim1 }
        if raw == "12" { return .sim2 }
        if raw.contains("esim") || raw.contains("built") {
            if raw.contains("ct") || raw.contains("telecom") || raw.contains("电信") { return .esimCT }
            if raw.contains("cu") || raw.contains("unicom") || raw.contains("联通") { return .esimCU }
            if raw.contains("cm") || raw.contains("mobile") || raw.contains("移动") { return .esimCM }
            return .esimCT
        }
        if raw.contains("sim2") || raw.contains("slot2") || raw.contains("second") || raw == "1" || raw == "2" {
            return raw == "2" ? .esimCM : .sim2
        }
        if raw.contains("sim1") || raw.contains("slot1") || raw.contains("psim")
            || raw.contains("physical") || raw.contains("primary") || raw == "0" {
            return .sim1
        }
        return nil
    }

    public static func signalBars(rsrp: Double?) -> Int {
        guard let rsrp else { return 0 }
        switch rsrp {
        case ..<(-115): return 1
        case ..<(-105): return 2
        case ..<(-95): return 3
        default: return 4
        }
    }

    public static func grade(rsrp: Double?) -> SignalGrade? {
        guard let rsrp else { return nil }
        switch rsrp {
        case ..<(-115): return .poor
        case ..<(-105): return .fair
        case ..<(-95): return .good
        default: return .excellent
        }
    }
}

// MARK: - ubus JSON-RPC client

public actor OpenWrtRouterClient {
    private let transport: RouterHTTPTransport
    private let credentials: CredentialStoring
    private var username: String = "root"
    private var sessionByHost: [String: (token: String, expiresAt: Date)] = [:]
    private var apiByHost: [String: OpenWrtDiscoveredAPI] = [:]
    private var lastCountersByHost: [String: (rx: UInt64, tx: UInt64, at: Date)] = [:]
    private var requestSeq: Int = 0
    private let nowProvider: @Sendable () -> Date

    private static let zeroSession = "00000000000000000000000000000000"

    public init(
        transport: RouterHTTPTransport,
        credentials: CredentialStoring,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.credentials = credentials
        self.nowProvider = nowProvider
    }

    public func configure(username: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { self.username = trimmed }
    }

    public func resetSession() {
        sessionByHost.removeAll()
        apiByHost.removeAll()
        lastCountersByHost.removeAll()
    }

    // MARK: Transport

    private func postUbus(host: String, body: [String: Any], isWrite: Bool) async throws -> OpenWrtJSONValue {
        guard let url = URL(string: "http://\(host)/ubus") else {
            throw RouterClientError.invalidGatewayIP
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await transport.send(request, isWrite: isWrite)
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
            throw RouterClientError.networkFailure("OpenWrt 网关返回了无法解析的响应")
        }
        return OpenWrtJSONValue(any: parsed)
    }

    /// Raw JSON-RPC round trip. Returns the `result` value; throws on RPC error.
    private func rpc(host: String, method: String, params: [Any], isWrite: Bool = false) async throws -> OpenWrtJSONValue {
        requestSeq += 1
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestSeq,
            "method": method,
            "params": params
        ]
        let response = try await postUbus(host: host, body: body, isWrite: isWrite)
        if let error = response.field(["error"]), error != .null {
            let message = error.field(["message"])?.stringValue ?? "ubus RPC 错误"
            throw RouterClientError.networkFailure(message)
        }
        return response.field(["result"]) ?? .null
    }

    /// ubus `call`: result is `[code, payload?]`, code 0 = success.
    private func ubusCall(
        host: String,
        session: String,
        object: String,
        method: String,
        args: [String: Any] = [:],
        isWrite: Bool = false
    ) async throws -> OpenWrtJSONValue {
        let result = try await rpc(
            host: host,
            method: "call",
            params: [session, object, method, args],
            isWrite: isWrite
        )
        guard let parts = result.arrayValue, let code = parts.first?.intValue else {
            // Some rpcd builds return the payload directly.
            return result
        }
        guard code == 0 else {
            throw UbusCallError(code: Int(code), object: object, method: method)
        }
        return parts.count > 1 ? parts[1] : .null
    }

    struct UbusCallError: Error, Equatable {
        var code: Int
        var object: String
        var method: String
        // rpcd codes: 1 invalid command, 2 invalid argument, 3 method not found,
        // 4 not found, 5 no data, 6 permission denied, 7 timeout, 8 not supported.
        var isMethodMissing: Bool { code == 1 || code == 3 || code == 4 || code == 8 }
        var isPermissionDenied: Bool { code == 6 }
    }

    // MARK: Detection & login

    /// True when something answering like rpcd lives at `host/ubus`.
    /// An unauthenticated `list` may be refused, but a JSON-RPC shaped
    /// reply (result or error) still proves OpenWrt.
    public func probe(host: String) async -> Bool {
        // Strict shape check: only a JSON-RPC reply (jsonrpc/result/error
        // keys) counts. Stock ZTE JSON must never look like rpcd.
        let body: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "list", "params": [Any]()
        ]
        guard let response = try? await postUbus(host: host, body: body, isWrite: false),
              response.objectValue != nil else {
            return false
        }
        // rpcd always echoes jsonrpc; stock ZTE replies never carry it
        // (they do carry a bare "result" field, which must not match).
        return response.field(["jsonrpc"])?.stringValue == "2.0"
    }

    private func login(host: String, explicitPassword: String? = nil) async throws -> String {
        if explicitPassword == nil,
           let cached = sessionByHost[host],
           cached.expiresAt > nowProvider() {
            return cached.token
        }
        guard let password = explicitPassword ?? credentials.readPassword(for: host),
              !password.isEmpty else {
            throw RouterClientError.missingPassword
        }
        let payload: OpenWrtJSONValue
        do {
            payload = try await ubusCall(
                host: host,
                session: Self.zeroSession,
                object: "session",
                method: "login",
                args: ["username": username, "password": password],
                isWrite: true
            )
        } catch let error as UbusCallError where error.isPermissionDenied {
            sessionByHost.removeValue(forKey: host)
            throw RouterClientError.badPassword(remainingAttempts: nil)
        }
        guard let token = payload.field(["ubus_rpc_session"])?.stringValue, !token.isEmpty else {
            throw RouterClientError.loginFailed
        }
        let timeout = payload.field(["timeout"])?.intValue ?? 300
        // Refresh a little early; rpcd default session timeout is 300s.
        let ttl = max(30, Int(timeout) - 30)
        sessionByHost[host] = (token, nowProvider().addingTimeInterval(TimeInterval(ttl)))
        return token
    }

    /// Authenticated call with one transparent re-login on session expiry.
    private func authedCall(
        host: String,
        object: String,
        method: String,
        args: [String: Any] = [:],
        isWrite: Bool = false,
        explicitPassword: String? = nil
    ) async throws -> OpenWrtJSONValue {
        let session = try await login(host: host, explicitPassword: explicitPassword)
        do {
            return try await ubusCall(host: host, session: session, object: object,
                                      method: method, args: args, isWrite: isWrite)
        } catch let error as UbusCallError where error.isPermissionDenied {
            sessionByHost.removeValue(forKey: host)
            let fresh = try await login(host: host, explicitPassword: explicitPassword)
            return try await ubusCall(host: host, session: fresh, object: object,
                                      method: method, args: args, isWrite: isWrite)
        }
    }

    private func optionalAuthedCall(
        host: String,
        object: String,
        method: String,
        args: [String: Any] = [:]
    ) async -> OpenWrtJSONValue? {
        try? await authedCall(host: host, object: object, method: method, args: args)
    }

    // MARK: Discovery

    public func discoveredAPI(host: String, explicitPassword: String? = nil) async throws -> OpenWrtDiscoveredAPI {
        if explicitPassword == nil, let cached = apiByHost[host] {
            return cached
        }
        let session = try await login(host: host, explicitPassword: explicitPassword)
        var methodsByObject: [String: [String]] = [:]

        // `list` with no params: rpcd returns either object names or a
        // name -> signature map depending on version/ACL. Handle both,
        // then fetch signatures per modem-looking object if needed.
        if let listed = try? await rpc(host: host, method: "list", params: [session]) {
            methodsByObject = Self.parseObjectList(listed)
        }
        if methodsByObject.isEmpty,
           let listed = try? await rpc(host: host, method: "list", params: []) {
            methodsByObject = Self.parseObjectList(listed)
        }
        let needsSignatures = methodsByObject.values.allSatisfy { $0.isEmpty }
        if needsSignatures {
            for object in methodsByObject.keys.sorted() {
                let lowered = object.lowercased()
                guard OpenWrtDiscoveredAPI.modemObjectHints.contains(where: { lowered.contains($0) })
                else { continue }
                var listed = try? await rpc(host: host, method: "list", params: [session, object])
                if listed == nil {
                    listed = try? await rpc(host: host, method: "list", params: [object])
                }
                if let listed {
                    let parsed = Self.parseObjectList(listed)
                    if let methods = parsed[object], !methods.isEmpty {
                        methodsByObject[object] = methods
                    } else if let first = parsed.values.first, !first.isEmpty {
                        methodsByObject[object] = first
                    }
                }
            }
        }
        var api = OpenWrtDiscoveredAPI.discover(methodsByObject: methodsByObject)
        if api.modemObject == nil {
            // Some firmware ACLs refuse ubus `list` entirely (empty result)
            // while still answering direct calls. Probe the known mu300
            // panel object instead of relying on enumeration.
            let knownMethods = ["status", "sim_get", "physical_sim_get",
                                "sms_list", "sms_show", "sms_send", "sms_job",
                                "sms_delete", "data_sim_set", "data_sim_status"]
            for candidate in ["mu300dash", "mu300.dash", "modem"] {
                if let payload = await optionalAuthedCall(
                    host: host, object: candidate, method: "sim_get"
                ), payload != .null {
                    methodsByObject[candidate] = knownMethods
                    api = OpenWrtDiscoveredAPI.discover(methodsByObject: methodsByObject)
                    break
                }
            }
        }
        apiByHost[host] = api
        return api
    }

    static func parseObjectList(_ value: OpenWrtJSONValue) -> [String: [String]] {
        var out: [String: [String]] = [:]
        // result may be wrapped: [ {object: {...}}, ... ] or a bare map/array.
        let root: OpenWrtJSONValue = {
            if let array = value.arrayValue, array.count == 1, array[0].objectValue != nil {
                return array[0]
            }
            return value
        }()
        if let array = root.arrayValue {
            for entry in array {
                if let name = entry.stringValue {
                    out[name] = []
                } else if let dict = entry.objectValue {
                    for (name, signature) in dict {
                        out[name] = methodNames(from: signature)
                    }
                }
            }
        } else if let dict = root.objectValue {
            for (name, signature) in dict {
                out[name] = methodNames(from: signature)
            }
        }
        return out
    }

    private static func methodNames(from signature: OpenWrtJSONValue) -> [String] {
        if let dict = signature.objectValue {
            // Signature shape: {method: {param: type, ...}, ...}
            // Some builds nest under "methods".
            if let nested = dict["methods"]?.objectValue {
                return nested.keys.sorted()
            }
            return dict.keys.sorted()
        }
        if let array = signature.arrayValue {
            return array.compactMap { $0.stringValue }
        }
        return []
    }
}

// MARK: - Overview / devices / SMS / SIM operations

extension OpenWrtRouterClient {
    public func verify(host: String, explicitPassword: String?) async throws -> ParsedOverviewResult {
        // Login first so a wrong password fails here, not on first poll.
        _ = try await login(host: host, explicitPassword: explicitPassword)
        return try await fetchOverview(host: host, allowSessionAuth: true, explicitPassword: explicitPassword)
    }

    public func fetchOverview(
        host: String,
        allowSessionAuth: Bool = true,
        explicitPassword: String? = nil
    ) async throws -> ParsedOverviewResult {
        let hasPassword = explicitPassword?.isEmpty == false
            || credentials.hasPassword(for: host)
        guard hasPassword else {
            // Mirror the F40 locked state so Settings prompts for a password.
            var snapshot = OverviewSnapshot()
            snapshot.deviceTitle = "F50 Pro · OpenWrt"
            snapshot.deviceDisplayName = "F50 Pro (OpenWrt)"
            snapshot.modelName = "OpenWrt"
            snapshot.requiresAuthForRead = true
            snapshot.isLockedAwaitingReadPassword = true
            snapshot.readAuthErrorMessage = "OpenWrt 后端需要 root 密码，请在设置页填写"
            snapshot.writeSupportTier = .unverifiedReadOnly
            return ParsedOverviewResult(
                snapshot: snapshot,
                modemMainState: "",
                simIccid: "",
                rxBytes: nil,
                txBytes: nil,
                monthlyTimeSeconds: nil,
                userIpAddr: "",
                rawStations: []
            )
        }
        _ = allowSessionAuth // OpenWrt reads always need a session; password presence is the gate.

        let api = try await discoveredAPI(host: host, explicitPassword: explicitPassword)
        let board = await optionalAuthedCall(host: host, object: "system", method: "board")
        let sysInfo = await optionalAuthedCall(host: host, object: "system", method: "info")
        var interfaces = await optionalAuthedCall(host: host, object: "network.interface", method: "dump")
        if interfaces == nil {
            interfaces = await optionalAuthedCall(host: host, object: "luci-rpc", method: "getNetworkDevices")
        }

        var simInfo: OpenWrtJSONValue?
        if let object = api.modemObject, let method = api.simInfoMethod, method != api.statusMethod {
            simInfo = await optionalAuthedCall(host: host, object: object, method: method)
        }
        var modem: OpenWrtJSONValue?
        if let object = api.modemObject, let method = api.statusMethod {
            // mu300 status is scoped by logical slot ("0"/"1" as String);
            // follow the actual data stack from sim_get.
            var args: [String: Any] = [:]
            if object == "mu300dash" {
                args["slot"] = Self.logicalSlot(from: simInfo) ?? "0"
            }
            modem = await optionalAuthedCall(host: host, object: object, method: method, args: args)
        }
        let modemPayload = modem ?? simInfo ?? .null

        // WAN/cellular interface: prefer up interfaces with statistics whose
        // name looks cellular, then any up interface with an IPv4 address.
        let wan = Self.pickWanInterface(from: interfaces)
        let stats = wan?.field(["statistics"])
        var rxBytes = stats?.field(["rx_bytes"])?.intValue.map { UInt64(max(0, $0)) }
        var txBytes = stats?.field(["tx_bytes"])?.intValue.map { UInt64(max(0, $0)) }
        if rxBytes == nil || txBytes == nil {
            // mu300 panel firmware: cumulative counters live on mu300rates.
            if let rates = await optionalAuthedCall(host: host, object: "mu300rates", method: "rates"),
               rates.field(["available"])?.boolValue != false {
                rxBytes = rates.field(["rx"])?.intValue.map { UInt64(max(0, $0)) } ?? rxBytes
                txBytes = rates.field(["tx"])?.intValue.map { UInt64(max(0, $0)) } ?? txBytes
            }
        }
        let isUp = wan?.field(["up"])?.boolValue ?? false
        let userIp = wan?.field(["ipv4-address"])?.arrayValue?.first?
            .field(["address"])?.stringValue ?? ""

        var downloadMbps: Double?
        var uploadMbps: Double?
        if let rxBytes, let txBytes {
            let now = nowProvider()
            if let last = lastCountersByHost[host] {
                let elapsed = now.timeIntervalSince(last.at)
                if elapsed > 0.5, rxBytes >= last.rx, txBytes >= last.tx {
                    downloadMbps = Double(rxBytes - last.rx) * 8 / elapsed / 1_000_000
                    uploadMbps = Double(txBytes - last.tx) * 8 / elapsed / 1_000_000
                }
            }
            lastCountersByHost[host] = (rxBytes, txBytes, now)
        }

        let rsrp = modemPayload.deepField(["rsrp", "nr_rsrp", "lte_rsrp", "signal_rsrp"])?.doubleValue
        let sinr = modemPayload.deepField(["sinr", "snr", "nr_snr", "lte_snr"])?.doubleValue
        let rsrq = modemPayload.deepField(["rsrq", "nr_rsrq", "lte_rsrq"])?.doubleValue
        let networkType = modemPayload.deepField([
            "network_type", "rat", "mode", "access_technology", "network_mode", "type"
        ])?.stringValue ?? ""
        let badge = Self.networkBadge(networkType: networkType, isUp: isUp, hasModem: modem != nil)
        // mu300 status: cell.operator is {name, plmn, act}, not a string.
        let operatorInfo = modemPayload.field(["cell"])?.field(["operator"])
        let plmnNames = ["46000": "中国移动", "46002": "中国移动", "46007": "中国移动",
                         "46001": "中国联通", "46006": "中国联通", "46009": "中国联通",
                         "46003": "中国电信", "46005": "中国电信", "46011": "中国电信",
                         "46015": "中国广电"]
        let carrier = operatorInfo?.field(["name"])?.stringValue
            ?? operatorInfo?.field(["plmn"])?.stringValue.flatMap { plmnNames[$0] ?? $0 }
            ?? modemPayload.deepField([
                "carrier", "network_provider", "provider", "plmn_name", "operator_name"
            ])?.stringValue ?? "未知运营商"
        let band = modemPayload.deepField(["band", "bands", "nr_band", "lte_band", "current_band"])?.stringValue
        let pci = modemPayload.deepField(["pci", "nr_pci", "lte_pci", "cell_id"])?.stringValue
        // mu300 status: info.temps = {soc, cpu, modem, board} in °C.
        let temps = modemPayload.field(["info"])?.field(["temps"])
        let cpuTemp = temps?.field(["cpu"])?.doubleValue
            ?? temps?.field(["soc"])?.doubleValue
            ?? modemPayload.deepField(["cpu_temperature", "temperature", "temp"])?.doubleValue
            ?? sysInfo?.deepField(["temperature", "temp"])?.doubleValue
        let unread = modemPayload.deepField(["sms_unread_num", "unread_sms", "unread", "unread_count"])?.intValue ?? 0
        let release = board?.field(["release"])
        let firmware = release?.field(["description"])?.stringValue
            ?? release?.field(["version"])?.stringValue
            ?? "OpenWrt"
        let model = board?.field(["model"])?.stringValue ?? "F50 Pro"

        var snapshot = OverviewSnapshot()
        snapshot.deviceTitle = "F50 Pro · OpenWrt"
        snapshot.networkBadge = badge
        snapshot.primaryBand = band.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.allSatisfy(\.isNumber) ? "n\(trimmed)" : trimmed
        }
        snapshot.isConnected = isUp
        snapshot.pppStatusText = isUp ? "已连接" : "未连接"
        snapshot.carrierName = carrier.isEmpty ? "未知运营商" : carrier
        // mu300 physical mapping (panel-verified): logical_cards[slot] is
        // the physical card id — 3 = external SIM2, 4 = external SIM1,
        // 0/1/2 = built-in eSIM 1/2/3. actual_sim alone is just the
        // logical stack and must not be read as SIM1/SIM2.
        snapshot.activeSim = Self.physicalActiveCard(from: simInfo)
            ?? OpenWrtPayloadParser.parseActiveSim(from: modemPayload)
            ?? simInfo.flatMap { OpenWrtPayloadParser.parseActiveSim(from: $0) }
        if let cards = Self.physicalSupportedCards(from: simInfo), !cards.isEmpty {
            snapshot.supportedCards = cards
        }
        snapshot.signalBars4 = OpenWrtPayloadParser.signalBars(rsrp: rsrp)
        snapshot.downloadMbps = downloadMbps
        snapshot.uploadMbps = uploadMbps
        snapshot.cpuTempC = cpuTemp.map { Int($0.rounded()) }
        snapshot.thermalLevel = cpuTemp.map { $0 >= 75 ? .hot : ($0 >= 60 ? .warm : .normal) } ?? .unknown
        snapshot.bandSummary = band.map { "频段 \($0)" } ?? "—"
        snapshot.rsrp = rsrp
        snapshot.rsrpGrade = OpenWrtPayloadParser.grade(rsrp: rsrp)
        snapshot.sinr = sinr
        snapshot.sinrGrade = sinr.map { $0 >= 13 ? .excellent : ($0 >= 5 ? .good : ($0 >= 0 ? .fair : .poor)) }
        snapshot.rsrq = rsrq
        snapshot.rsrqGrade = rsrq.map { $0 >= -10 ? .excellent : ($0 >= -15 ? .good : ($0 >= -20 ? .fair : .poor)) }
        snapshot.pciText = pci.map { "PCI \($0)" } ?? "PCI —"
        snapshot.deviceRawUsedBytes = (rxBytes ?? 0) + (txBytes ?? 0)
        snapshot.hasValidDeviceRawBytes = rxBytes != nil && txBytes != nil
        snapshot.unreadSmsCount = Int(max(0, unread))
        snapshot.firmwareVersion = firmware
        snapshot.modelName = model
        snapshot.deviceFamily = .f50Pro
        snapshot.deviceDisplayName = "F50 Pro (OpenWrt)"
        snapshot.simSlotScheme = .f50ProDualPhysicalAndEsim
        // Writes stay behind the experimental toggle until the modem method
        // names are verified on a real device (see OPENWRT_BACKEND_NOTES.md).
        snapshot.writeSupportTier = api.hasModemWrites ? .verified : .unverifiedReadOnly
        snapshot.requiresAuthForRead = true
        if let battery = modemPayload.deepField(["battery_percent", "battery", "battery_level"])?.intValue {
            snapshot.batteryPercent = Int(min(100, max(0, battery)))
        }

        return ParsedOverviewResult(
            snapshot: snapshot,
            modemMainState: isUp ? "modem_init_complete" : "",
            // Never surface ICCID from the OpenWrt path; the ledger falls back
            // to slot-scoped accounting without it.
            simIccid: "",
            rxBytes: rxBytes,
            txBytes: txBytes,
            monthlyTimeSeconds: wan?.field(["uptime"])?.intValue.map { UInt64(max(0, $0)) },
            userIpAddr: userIp,
            rawStations: []
        )
    }


    static func cardOption(forPhysicalID id: Int) -> SimCardOption? {
        switch id {
        case 4: return .sim1
        case 3: return .sim2
        case 0: return .esimCT
        case 1: return .esimCU
        case 2: return .esimCM
        default: return nil
        }
    }

    static func physicalActiveCard(from simInfo: OpenWrtJSONValue?) -> SimCardOption? {
        guard let simInfo,
              let physical = simInfo.field(["physical"]),
              physical.field(["model"])?.stringValue == "f50pro",
              let slot = logicalSlot(from: simInfo).flatMap(Int.init),
              let logical = physical.field(["logical_cards"])?.arrayValue,
              logical.indices.contains(slot),
              let id = logical[slot].intValue else { return nil }
        return cardOption(forPhysicalID: Int(id))
    }

    static func physicalSupportedCards(from simInfo: OpenWrtJSONValue?) -> [SimCardOption]? {
        guard let physical = simInfo?.field(["physical"]),
              physical.field(["model"])?.stringValue == "f50pro",
              let ids = physical.field(["cards"])?.arrayValue else { return nil }
        let cards = ids.compactMap { $0.intValue.flatMap { cardOption(forPhysicalID: Int($0)) } }
        // Keep the UI order: external SIM1, SIM2, then built-in eSIMs.
        let order: [SimCardOption] = [.sim1, .sim2, .esimCT, .esimCU, .esimCM]
        return order.filter { cards.contains($0) }
    }

    static func pickWanInterface(from dump: OpenWrtJSONValue?) -> OpenWrtJSONValue? {
        // network.interface dump: {interface: [...]}
        // luci-rpc getNetworkDevices: {deviceName: {up, statistics, ...}}
        var interfaces = dump?.field(["interface"])?.arrayValue ?? []
        if interfaces.isEmpty, let devices = dump?.objectValue {
            interfaces = devices.compactMap { name, value in
                guard var dict = value.objectValue, dict["statistics"] != nil else { return nil }
                if dict["interface"] == nil { dict["interface"] = .string(name) }
                if dict["up"] == nil { dict["up"] = .bool(true) }
                return OpenWrtJSONValue.object(dict)
            }
        }
        guard !interfaces.isEmpty else { return nil }
        func score(_ iface: OpenWrtJSONValue) -> Int {
            let name = (iface.field(["interface"])?.stringValue ?? "").lowercased()
            var value = 0
            if iface.field(["up"])?.boolValue == true { value += 4 }
            if iface.field(["statistics"]) != nil { value += 2 }
            if ["wwan", "cellular", "modem", "5g", "lte", "nr", "usb"].contains(where: { name.contains($0) }) {
                value += 4
            }
            if name.contains("wan") { value += 2 }
            if name == "lan" || name == "loopback" { value -= 10 }
            return value
        }
        return interfaces.max(by: { score($0) < score($1) })
    }

    static func networkBadge(networkType: String, isUp: Bool, hasModem: Bool) -> String {
        let type = networkType.uppercased()
        if type.contains("NR") || type.contains("5G") { return "5G" }
        if type.contains("LTE") || type.contains("4G") { return "4G" }
        if type.contains("WCDMA") || type.contains("3G") { return "3G" }
        if isUp { return hasModem ? "蜂窝" : "OpenWrt" }
        return "无服务"
    }

    /// Merge DHCP leases with Wi-Fi association data. When association
    /// data is available (`associated != nil`), only currently-associated
    /// stations count as online — leases alone would keep disconnected
    /// devices listed until expiry. Lease entries enrich name/IP, and the
    /// local device is kept even when wired/USB-tethered (not associated).
    /// When association data is unavailable, fall back to the lease list.
    static func onlineDevices(
        leases: [ConnectedDevice],
        associated: [ConnectedDevice]?
    ) -> [ConnectedDevice] {
        guard let associated else { return leases }
        let leasesByMac = Dictionary(
            leases.map { ($0.wireMac, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var online: [String: ConnectedDevice] = [:]
        for station in associated {
            online[station.wireMac] = leasesByMac[station.wireMac] ?? station
        }
        for lease in leases where lease.isSelf && online[lease.wireMac] == nil {
            online[lease.wireMac] = lease
        }
        return Array(online.values)
    }

    static let hostapdObjectCandidates = [
        "hostapd.wlan0", "hostapd.wlan1",
        "hostapd.phy0-ap0", "hostapd.phy1-ap0",
        "hostapd.phy0-ap1", "hostapd.phy1-ap1",
        "hostapd.ap0", "hostapd.ap1"
    ]

    /// MAC keys from a hostapd `get_clients` payload:
    /// `{"clients": {"aa:bb:cc:dd:ee:ff": {...}, ...}}`.
    static func hostapdClientMacs(from payload: OpenWrtJSONValue) -> [String] {
        guard let clients = payload.field(["clients"])?.objectValue else { return [] }
        return Array(clients.keys)
    }

    /// Client rows from a mu300 `status` payload's `wifi.clients`
    /// (driver station table). Nil when the payload has no wifi section,
    /// so callers can tell "no data" from "nobody associated".
    static func wifiClients(from status: OpenWrtJSONValue) -> [OpenWrtJSONValue]? {
        guard let wifi = status.field(["wifi"]), wifi.objectValue != nil else { return nil }
        return wifi.field(["clients"])?.arrayValue ?? []
    }

    /// MACs of association-table rows anywhere in a payload: dicts that
    /// carry a MAC plus a radio metric (signal/inactive/rates), which
    /// distinguishes station rows from DHCP lease rows.
    static func assocMacs(from payload: OpenWrtJSONValue) -> [String] {
        var macs: [String] = []
        func walk(_ value: OpenWrtJSONValue) {
            switch value {
            case .object(let dict):
                let v = OpenWrtJSONValue.object(dict)
                if let mac = v.field(["mac", "macaddr"])?.stringValue,
                   v.field(["signal", "inactive", "rx_rate", "tx_rate", "noise"]) != nil {
                    macs.append(mac)
                }
                for child in dict.values { walk(child) }
            case .array(let array):
                for child in array { walk(child) }
            default:
                break
            }
        }
        walk(payload)
        return macs
    }

    /// Key names only (top level + one nested level), for diagnostics.
    static func keyShape(of payload: OpenWrtJSONValue) -> [String: Any] {
        guard let dict = payload.objectValue else { return [:] }
        var out: [String: Any] = [:]
        for (key, value) in dict {
            if let nested = value.objectValue {
                out[key] = nested.keys.sorted()
            } else if let array = value.arrayValue {
                out[key] = "array(\(array.count))"
            } else {
                out[key] = "scalar"
            }
        }
        return out
    }

    /// Counts-only probe of the device-list sources, for the redacted
    /// diagnostic export. No MACs, IPs, or hostnames leave the device.
    public func deviceSourceDiagnostic(host: String) async -> [String: Any] {
        var out: [String: Any] = [:]
        if let leases = await optionalAuthedCall(host: host, object: "luci-rpc", method: "getDHCPLeases") {
            out["dhcpLeases"] = leases.objectArrays().flatMap { $0 }.count
        } else {
            out["dhcpLeases"] = "unavailable"
        }
        if let devices = await optionalAuthedCall(host: host, object: "iwinfo", method: "devices"),
           let names = devices.field(["devices"])?.arrayValue?.compactMap({ $0.stringValue }) {
            var perInterface: [String: Any] = [:]
            for name in names {
                if let assoc = await optionalAuthedCall(
                    host: host, object: "iwinfo", method: "assoclist",
                    args: ["device": name]
                ) {
                    perInterface[name] = assoc.objectArrays().flatMap { $0 }.count
                } else {
                    perInterface[name] = "unavailable"
                }
            }
            out["iwinfoAssoclist"] = perInterface
        } else {
            out["iwinfoAssoclist"] = "unavailable"
        }
        var hostapd: [String: Any] = [:]
        for object in Self.hostapdObjectCandidates {
            if let payload = await optionalAuthedCall(host: host, object: object, method: "get_clients") {
                hostapd[object] = Self.hostapdClientMacs(from: payload).count
            }
        }
        out["hostapdClients"] = hostapd.isEmpty ? "unavailable" : hostapd
        if let api = try? await discoveredAPI(host: host),
           let object = api.modemObject, let method = api.statusMethod {
            var args: [String: Any] = [:]
            if object == "mu300dash" { args["slot"] = "0" }
            if let status = await optionalAuthedCall(host: host, object: object, method: method, args: args) {
                out["mu300WifiClients"] = Self.wifiClients(from: status)?.count ?? "unavailable"
                out["statusKeys"] = Self.keyShape(of: status)
            } else {
                out["mu300WifiClients"] = "unavailable"
            }
        } else {
            out["mu300WifiClients"] = "unavailable"
        }
        if let wireless = await optionalAuthedCall(host: host, object: "luci-rpc", method: "getWirelessDevices") {
            out["luciWirelessAssoc"] = Self.assocMacs(from: wireless).count
            out["luciWirelessKeys"] = Self.keyShape(of: wireless)
        } else {
            out["luciWirelessAssoc"] = "unavailable"
        }
        if let hints = await optionalAuthedCall(host: host, object: "luci-rpc", method: "getHostHints") {
            out["luciHostHints"] = hints.objectValue?.count ?? "unavailable"
        } else {
            out["luciHostHints"] = "unavailable"
        }
        return out
    }

    public func fetchDevices(
        host: String,
        localIdentity: LocalNetworkIdentity
    ) async throws -> (online: [ConnectedDevice], blocked: [BlockedDevice], acl: TelemetryParser.AclWireResponse) {
        var byMac: [String: ConnectedDevice] = [:]

        // DHCP leases (luci-rpc on LuCI installs, dhcp object on some builds).
        for (object, method) in [("luci-rpc", "getDHCPLeases"), ("dhcp", "ipv4leases")] {
            guard let payload = await optionalAuthedCall(host: host, object: object, method: method)
            else { continue }
            for dict in payload.objectArrays().flatMap({ $0 }) {
                let value = OpenWrtJSONValue.object(dict)
                guard let macRaw = value.field(["macaddr", "mac", "mac_addr"])?.stringValue,
                      let norm = MacAddressHelper.normalize(macRaw) else { continue }
                let ip = value.field(["ipaddr", "ip", "ip_addr"])?.stringValue ?? ""
                let name = value.field(["hostname", "name", "host"])?.stringValue ?? ""
                byMac[norm.wireLower] = ConnectedDevice(
                    id: norm.wireLower,
                    displayMac: norm.displayUpper,
                    wireMac: norm.wireLower,
                    name: name.isEmpty ? norm.displayUpper : name,
                    ip: ip,
                    isSelf: localIdentity.macAddressesLower.contains(norm.wireLower)
                        || localIdentity.ipv4Addresses.contains(ip)
                )
            }
            if !byMac.isEmpty { break }
        }

        // Wi-Fi association lists are the source of truth for "online":
        // DHCP leases persist for hours after a device disconnects, so a
        // lease-only list looks frozen. Leases only enrich name/IP.
        var associatedByMac: [String: ConnectedDevice] = [:]
        var associationAvailable = false
        if let devices = await optionalAuthedCall(host: host, object: "iwinfo", method: "devices"),
           let names = devices.field(["devices"])?.arrayValue?.compactMap({ $0.stringValue }) {
            for device in names {
                guard let assoc = await optionalAuthedCall(
                    host: host, object: "iwinfo", method: "assoclist",
                    args: ["device": device]
                ) else { continue }
                associationAvailable = true
                for dict in assoc.objectArrays().flatMap({ $0 }) {
                    let value = OpenWrtJSONValue.object(dict)
                    guard let macRaw = value.field(["mac", "macaddr", "mac_addr"])?.stringValue,
                          let norm = MacAddressHelper.normalize(macRaw) else { continue }
                    associatedByMac[norm.wireLower] = ConnectedDevice(
                        id: norm.wireLower,
                        displayMac: norm.displayUpper,
                        wireMac: norm.wireLower,
                        name: norm.displayUpper,
                        ip: "",
                        isSelf: localIdentity.macAddressesLower.contains(norm.wireLower)
                    )
                }
            }
        }

        // Some firmware ACLs refuse iwinfo; hostapd's per-interface
        // get_clients is the other association source. Object names vary
        // by radio layout and ubus list may be ACL-denied, so probe the
        // common candidates directly.
        if !associationAvailable {
            for object in Self.hostapdObjectCandidates {
                guard let payload = await optionalAuthedCall(
                    host: host, object: object, method: "get_clients"
                ) else { continue }
                associationAvailable = true
                for macRaw in Self.hostapdClientMacs(from: payload) {
                    guard let norm = MacAddressHelper.normalize(macRaw) else { continue }
                    associatedByMac[norm.wireLower] = ConnectedDevice(
                        id: norm.wireLower,
                        displayMac: norm.displayUpper,
                        wireMac: norm.wireLower,
                        name: norm.displayUpper,
                        ip: "",
                        isSelf: localIdentity.macAddressesLower.contains(norm.wireLower)
                    )
                }
            }
        }

        // mu300 panel firmware ACLs refuse iwinfo/hostapd, but its own
        // status payload carries wifi.clients from the driver's station
        // table — the same association truth the LuCI panel shows.
        if !associationAvailable,
           let api = try? await discoveredAPI(host: host),
           let object = api.modemObject, let method = api.statusMethod {
            var args: [String: Any] = [:]
            if object == "mu300dash" { args["slot"] = "0" }
            if let status = await optionalAuthedCall(host: host, object: object, method: method, args: args),
               let clients = Self.wifiClients(from: status) {
                associationAvailable = true
                for client in clients {
                    guard let macRaw = client.field(["mac", "macaddr"])?.stringValue,
                          let norm = MacAddressHelper.normalize(macRaw) else { continue }
                    let hostName = client.field(["host", "hostname", "name"])?.stringValue ?? ""
                    associatedByMac[norm.wireLower] = ConnectedDevice(
                        id: norm.wireLower,
                        displayMac: norm.displayUpper,
                        wireMac: norm.wireLower,
                        name: hostName.isEmpty ? norm.displayUpper : hostName,
                        ip: client.field(["ip", "ipaddr"])?.stringValue ?? "",
                        isSelf: localIdentity.macAddressesLower.contains(norm.wireLower)
                    )
                }
            }
        }

        // Last association source: luci-rpc getWirelessDevices, whose
        // payload may embed per-interface assoclist rows.
        if !associationAvailable,
           let wireless = await optionalAuthedCall(host: host, object: "luci-rpc", method: "getWirelessDevices") {
            let macs = Self.assocMacs(from: wireless)
            if !macs.isEmpty {
                associationAvailable = true
                for macRaw in macs {
                    guard let norm = MacAddressHelper.normalize(macRaw) else { continue }
                    associatedByMac[norm.wireLower] = ConnectedDevice(
                        id: norm.wireLower,
                        displayMac: norm.displayUpper,
                        wireMac: norm.wireLower,
                        name: norm.displayUpper,
                        ip: "",
                        isSelf: localIdentity.macAddressesLower.contains(norm.wireLower)
                    )
                }
            }
        }

        let online = Self.onlineDevices(
            leases: Array(byMac.values),
            associated: associationAvailable ? Array(associatedByMac.values) : nil
        ).sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        // No ACL/blacklist equivalent is wired up for OpenWrt yet.
        return (online, [], TelemetryParser.AclWireResponse(aclMode: "0", hasCompleteFields: false))
    }

    // MARK: SMS

    /// Logical mu300 stack ("0"/"1") from a sim_get payload, if present.
    static func logicalSlot(from simInfo: OpenWrtJSONValue?) -> String? {
        guard let simInfo else { return nil }
        for alias in ["actual_sim", "data_sim", "saved_sim"] {
            if let value = simInfo.field([alias])?.stringValue,
               value == "0" || value == "1" {
                return value
            }
        }
        return nil
    }

    /// Current logical slot for slot-scoped mu300 calls; defaults to "0"
    /// when sim_get is unavailable (single-SIM devices).
    private func currentLogicalSlot(host: String, api: OpenWrtDiscoveredAPI) async -> String {
        guard let object = api.modemObject, let method = api.simInfoMethod,
              let info = await optionalAuthedCall(host: host, object: object, method: method)
        else { return "0" }
        return Self.logicalSlot(from: info) ?? "0"
    }

    /// mu300 replies carry `ok` (1/0) inside a successful ubus result;
    /// a rejected operation must not read as success.
    static func requireOk(_ payload: OpenWrtJSONValue) throws {
        if let ok = payload.field(["ok"])?.intValue, ok == 0 {
            let message = payload.field(["error"])?.stringValue ?? "设备拒绝了操作"
            throw RouterClientError.writeRejected(message)
        }
    }

    private func requireModemMethod(
        host: String,
        _ pick: (OpenWrtDiscoveredAPI) -> String?,
        allowUnverifiedWrites: Bool,
        write: Bool
    ) async throws -> (object: String, method: String) {
        let api = try await discoveredAPI(host: host)
        guard let object = api.modemObject, let method = pick(api) else {
            throw RouterClientError.writeRejected(
                "未在 OpenWrt 设备上发现短信/切卡接口（modem 对象：\(api.modemObject ?? "无")），请提供 ubus list 输出以便适配"
            )
        }
        if write, !api.hasModemWrites, !allowUnverifiedWrites {
            throw RouterClientError.unverifiedModelWriteBlocked("F50 Pro (OpenWrt)")
        }
        return (object, method)
    }

    public func fetchSms(host: String) async throws -> (items: [SmsItem], used: Int, total: Int) {
        let api = try await discoveredAPI(host: host)
        let (object, method) = try await requireModemMethod(
            host: host, { $0.smsListMethod }, allowUnverifiedWrites: true, write: false
        )
        if object == "mu300dash" {
            // Source-verified shape: sms_list {page: String, slot: String},
            // 10 messages per page, reply {total, unread, page, pages,
            // sim_used, sim_total, msgs:[{id,status,dir,peer,time,preview}]}.
            let slot = await currentLogicalSlot(host: host, api: api)
            var items: [SmsItem] = []
            var total = 0
            var simUsed = 0
            var simTotal = 0
            var page = 1
            while page <= 5 {
                let payload = try await authedCall(
                    host: host, object: object, method: method,
                    args: ["page": String(page), "slot": slot]
                )
                if let error = payload.field(["error"])?.stringValue {
                    throw RouterClientError.networkFailure(error)
                }
                items.append(contentsOf: OpenWrtPayloadParser.parseSmsItems(from: payload))
                total = Int(payload.field(["total"])?.intValue ?? Int64(items.count))
                simUsed = Int(payload.field(["sim_used"])?.intValue ?? 0)
                simTotal = Int(payload.field(["sim_total"])?.intValue ?? 0)
                let pages = Int(payload.field(["pages"])?.intValue ?? 1)
                if page >= pages { break }
                page += 1
            }
            // Capacity is the SIM storage when reported, else the pool size.
            return (items, simTotal > 0 ? simUsed : items.count,
                    simTotal > 0 ? simTotal : max(total, items.count))
        }
        // Generic fallback: try common argument shapes; only advance on
        // ubus-level rejection.
        let argVariants: [[String: Any]] = [
            [:],
            ["page": 0, "count": 500],
            ["limit": 500],
            ["mem_store": 1, "tags": 10]
        ]
        var lastError: Error?
        for args in argVariants {
            do {
                let payload = try await authedCall(host: host, object: object, method: method, args: args)
                let items = OpenWrtPayloadParser.parseSmsItems(from: payload)
                let total = payload.deepField(["total", "capacity", "sms_total", "max"])?.intValue
                let used = payload.deepField(["used", "sms_used", "count"])?.intValue
                return (items, max(Int(used ?? Int64(items.count)), items.count),
                        Int(total ?? 150))
            } catch let error as UbusCallError where error.isMethodMissing || error.code == 2 {
                lastError = error
                continue
            }
        }
        throw lastError ?? RouterClientError.networkFailure("短信列表读取失败")
    }

    public func sendSms(
        host: String,
        recipient: String,
        body: String,
        activeSim: SimCardOption?,
        allowUnverifiedWrites: Bool
    ) async throws {
        let cleanTo = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SmsComposerHelper.isValidRecipient(cleanTo) else {
            throw RouterClientError.invalidRecipient
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RouterClientError.smsBodyInvalid("短信内容不能为空")
        }
        guard !SmsComposerHelper.counterInfo(for: body).isOverLimit else {
            throw RouterClientError.smsBodyInvalid("短信内容超出 5 条长短信上限（最多 335 字符）")
        }
        let api = try await discoveredAPI(host: host)
        let (object, method) = try await requireModemMethod(
            host: host, { $0.smsSendMethod },
            allowUnverifiedWrites: allowUnverifiedWrites, write: true
        )
        if object == "mu300dash" {
            // Source-verified shape: sms_send {num, text, slot} (all
            // Strings) starts an async job; sms_job {slot} reports
            // {running:1} then {done:1, ok, error?, busy?}. The send
            // goes out on the current data stack, so slot follows
            // sim_get, not the caller's card guess.
            let slot = await currentLogicalSlot(host: host, api: api)
            let started = try await authedCall(
                host: host, object: object, method: method,
                args: ["num": cleanTo, "text": body, "slot": slot],
                isWrite: true
            )
            try Self.requireOk(started)
            guard let jobMethod = api.smsJobMethod else { return }
            // Backend job limit is 110 s; poll a little past it. A
            // timeout is ambiguous (the SMS may still go out), so the
            // error tells the user to check instead of resending.
            for _ in 0..<115 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard let job = await optionalAuthedCall(
                    host: host, object: object, method: jobMethod,
                    args: ["slot": slot]
                ) else { continue }
                if job.field(["running"])?.intValue == 1 { continue }
                if job.field(["done"])?.intValue == 1 {
                    try Self.requireOk(job)
                    return
                }
                if job.field(["none"])?.intValue == 1 { return }
            }
            throw RouterClientError.writeRejected(
                "短信发送结果未确认，请在面板短信中心核对，不要重复发送"
            )
        }
        var base: [String: Any] = ["number": cleanTo, "body": body]
        if let activeSim {
            base["sim_slot"] = activeSim.rawValue
            base["slot"] = Self.slotIndex(for: activeSim)
        }
        let variants: [[String: Any]] = [
            base,
            ["phone": cleanTo, "text": body],
            ["recipient": cleanTo, "message": body],
            ["number": cleanTo, "text": body]
        ]
        var lastError: Error?
        for args in variants {
            do {
                let payload = try await authedCall(host: host, object: object, method: method,
                                                   args: args, isWrite: true)
                try Self.requireOk(payload)
                return
            } catch let error as UbusCallError where error.isMethodMissing || error.code == 2 {
                // Rejected before execution; safe to try the next shape.
                // Any other outcome is ambiguous and must not be retried
                // (the SMS might already have been sent).
                lastError = error
                continue
            }
        }
        throw lastError ?? RouterClientError.writeRejected("短信发送失败")
    }

    public func deleteSms(host: String, ids: [String], allowUnverifiedWrites: Bool) async throws {
        let api = try await discoveredAPI(host: host)
        let (object, method) = try await requireModemMethod(
            host: host, { $0.smsDeleteMethod },
            allowUnverifiedWrites: allowUnverifiedWrites, write: true
        )
        if object == "mu300dash" {
            // sms_delete {id: String, sim: String, slot: String};
            // sim "1" would also erase from SIM storage — MiFiBar
            // deletes the local pool copy only, like the panel default.
            let slot = await currentLogicalSlot(host: host, api: api)
            for id in ids {
                let payload = try await authedCall(
                    host: host, object: object, method: method,
                    args: ["id": id, "sim": "0", "slot": slot],
                    isWrite: true
                )
                try Self.requireOk(payload)
            }
            return
        }
        for id in ids {
            let idValue: Any = Int(id) ?? id
            let variants: [[String: Any]] = [
                ["id": idValue],
                ["ids": [idValue]],
                ["index": idValue],
                ["msg_id": id]
            ]
            var done = false
            var lastError: Error?
            for args in variants where !done {
                do {
                    let payload = try await authedCall(host: host, object: object, method: method,
                                                       args: args, isWrite: true)
                    try Self.requireOk(payload)
                    done = true
                } catch let error as UbusCallError where error.isMethodMissing || error.code == 2 {
                    lastError = error
                }
            }
            if !done { throw lastError ?? RouterClientError.writeRejected("短信删除失败") }
        }
    }

    public func markSmsRead(host: String, ids: [String], allowUnverifiedWrites: Bool) async throws {
        let api = try await discoveredAPI(host: host)
        // Marking read is cosmetic; if the firmware exposes no method, no-op
        // instead of failing the whole SMS tab. On mu300 this maps to
        // sms_show {id: String, slot: String}, which marks read as a
        // side effect of returning the full text.
        guard let object = api.modemObject, let method = api.smsMarkReadMethod else { return }
        if !api.hasModemWrites, !allowUnverifiedWrites {
            throw RouterClientError.unverifiedModelWriteBlocked("F50 Pro (OpenWrt)")
        }
        let slot = object == "mu300dash" ? await currentLogicalSlot(host: host, api: api) : nil
        for id in ids {
            var args: [String: Any] = [:]
            if object == "mu300dash" {
                args["id"] = id
            } else if let numeric = Int(id) {
                args["id"] = numeric
            } else {
                args["id"] = id
            }
            if let slot { args["slot"] = slot }
            _ = try? await authedCall(
                host: host, object: object, method: method,
                args: args, isWrite: true
            )
        }
    }

    // MARK: SIM switching (explicit user action only; never called from polling)

    static func slotIndex(for card: SimCardOption) -> Int {
        // Generic-fallback numbering only; mu300 uses mu300Target below.
        switch card {
        case .sim1: return 0
        case .sim2: return 1
        case .esimCM: return 2
        case .esimCT: return 3
        case .esimCU: return 4
        }
    }

    /// mu300 data_sim_set target string for a card option.
    /// F50 Pro physical cards (source-verified): built-in 1/2/3 are ids
    /// 0/1/2, external SIM1 is id 4 (logical stack 1) and external SIM2
    /// is id 3 (logical stack 0) — the board's reversed pSIM mapping.
    /// The stock scheme's eSIM raw values 0/1/2 line up with built-in
    /// ids; physical SIM1/2 map to the external ids. Without physical
    /// card support, only the logical stacks "0"/"1" are addressable.
    static func mu300Target(for card: SimCardOption, physicalModel: String?) -> String? {
        if physicalModel == "f50pro" {
            switch card {
            case .esimCM: return "f50pro-card-0"
            case .esimCT: return "f50pro-card-1"
            case .esimCU: return "f50pro-card-2"
            case .sim1: return "f50pro-card-4"
            case .sim2: return "f50pro-card-3"
            }
        }
        switch card {
        case .sim1: return "0"
        case .sim2: return "1"
        case .esimCM, .esimCT, .esimCU: return nil
        }
    }

    public func switchSim(
        host: String,
        target: SimCardOption,
        allowUnverifiedWrites: Bool
    ) async throws {
        let api = try await discoveredAPI(host: host)
        let (object, method) = try await requireModemMethod(
            host: host, { $0.simSwitchMethod },
            allowUnverifiedWrites: allowUnverifiedWrites, write: true
        )
        if object == "mu300dash", method == "data_sim_set" {
            // Source-verified: data_sim_set {target: String} starts an
            // async job {ok, id}; data_sim_status {id: String} reports
            // {state: queued|running|done|error, ok, error?}. The panel
            // polls for up to 240 s.
            var physicalModel: String?
            if let physicalMethod = api.physicalSimMethod,
               let physical = await optionalAuthedCall(
                   host: host, object: object, method: physicalMethod
               ), physical.field(["supported"])?.boolValue == true {
                physicalModel = physical.field(["model"])?.stringValue
            }
            guard let targetValue = Self.mu300Target(for: target, physicalModel: physicalModel)
            else {
                throw RouterClientError.writeRejected(
                    "当前固件不支持按此卡源切换，请在面板 SIM 管理页操作"
                )
            }
            let started = try await authedCall(
                host: host, object: object, method: method,
                args: ["target": targetValue], isWrite: true
            )
            try Self.requireOk(started)
            guard let jobId = started.field(["id"])?.stringValue,
                  let statusMethod = api.simSwitchStatusMethod else { return }
            for _ in 0..<240 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard let job = await optionalAuthedCall(
                    host: host, object: object, method: statusMethod,
                    args: ["id": jobId]
                ) else { continue }
                switch job.field(["state"])?.stringValue {
                case "done":
                    try Self.requireOk(job)
                    return
                case "error":
                    try Self.requireOk(job)
                    throw RouterClientError.writeRejected("切卡失败，请在面板确认 SIM 状态")
                default:
                    continue
                }
            }
            throw RouterClientError.writeRejected(
                "切卡结果未确认，请在面板 SIM 管理页核对当前上网卡"
            )
        }
        // Generic fallback: send every plausible key at once; firmware
        // picks the one it knows.
        let args: [String: Any] = [
            "slot": Self.slotIndex(for: target),
            "index": Self.slotIndex(for: target),
            "sim_slot": target.rawValue,
            "card_index": target.activeSlotTempWebCardIndex,
            "sim": target.rawValue
        ]
        let payload = try await authedCall(host: host, object: object, method: method,
                                           args: args, isWrite: true)
        try Self.requireOk(payload)
        // Best-effort confirmation: poll modem status for the new active SIM.
        guard let statusMethod = api.statusMethod else { return }
        for _ in 0..<15 {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            if let payload = await optionalAuthedCall(host: host, object: object, method: statusMethod),
               OpenWrtPayloadParser.parseActiveSim(from: payload) == target {
                return
            }
        }
    }
}
