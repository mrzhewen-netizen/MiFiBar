import Foundation

// MARK: - HTTP Transport Protocol & Ephemeral No-Redirect Session

public protocol RouterHTTPTransport: Sendable {
    func send(_ request: URLRequest, isWrite: Bool) async throws -> (Data, HTTPURLResponse)
    func resetCookies()
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Strictly block HTTP 30x redirects (captive portal / spoofed gateway defense)
        completionHandler(nil)
    }
}

public final class EphemeralRouterHTTPTransport: RouterHTTPTransport, @unchecked Sendable {
    private let cookieStorage: HTTPCookieStorage
    private let delegate = NoRedirectSessionDelegate()
    private let readSession: URLSession
    private let writeSession: URLSession

    public init() {
        let baseEphemeral = URLSessionConfiguration.ephemeral
        let sharedCookies = baseEphemeral.httpCookieStorage ?? HTTPCookieStorage()
        self.cookieStorage = sharedCookies

        let readCfg = URLSessionConfiguration.ephemeral
        readCfg.connectionProxyDictionary = [:]
        readCfg.httpShouldSetCookies = true
        readCfg.httpCookieAcceptPolicy = .always
        readCfg.httpCookieStorage = sharedCookies
        readCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        readCfg.urlCache = nil
        readCfg.timeoutIntervalForRequest = 4.0
        readCfg.timeoutIntervalForResource = 6.0

        let writeCfg = URLSessionConfiguration.ephemeral
        writeCfg.connectionProxyDictionary = [:]
        writeCfg.httpShouldSetCookies = true
        writeCfg.httpCookieAcceptPolicy = .always
        writeCfg.httpCookieStorage = sharedCookies
        writeCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        writeCfg.urlCache = nil
        writeCfg.timeoutIntervalForRequest = 15.0
        writeCfg.timeoutIntervalForResource = 25.0

        self.readSession = URLSession(configuration: readCfg, delegate: delegate, delegateQueue: nil)
        self.writeSession = URLSession(configuration: writeCfg, delegate: delegate, delegateQueue: nil)
    }

    public func send(_ request: URLRequest, isWrite: Bool) async throws -> (Data, HTTPURLResponse) {
        let session = isWrite ? writeSession : readSession
        let (data, resp) = try await session.data(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw RouterClientError.networkFailure("无效的 HTTP 响应")
        }
        if (300..<400).contains(http.statusCode) {
            throw RouterClientError.redirectBlocked
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RouterClientError.httpStatus(http.statusCode)
        }
        return (data, http)
    }

    public func resetCookies() {
        if let cookies = cookieStorage.cookies {
            for cookie in cookies {
                cookieStorage.deleteCookie(cookie)
            }
        }
    }

    deinit {
        readSession.finishTasksAndInvalidate()
        writeSession.finishTasksAndInvalidate()
    }
}

// MARK: - Router Errors

public enum RouterClientError: LocalizedError, Equatable, Sendable {
    case invalidGatewayIP
    case redirectBlocked
    case httpStatus(Int)
    case networkFailure(String)
    case notF50Pro(found: String)
    case unverifiedModelWriteBlocked(String)
    case missingPassword
    case badPassword(remainingAttempts: Int?)
    case badPasswordRepeated
    case lockedOut(seconds: Int)
    case duplicateUser
    case lcdBusy
    case loginFailed
    case missingNonce
    case whitelistModeActive
    case blacklistFull
    case selfBlockForbidden
    case esimSmsDisabled
    case smsCapacityFull
    case invalidRecipient
    case smsBodyInvalid(String)
    case simSlotEmpty
    case simPinRequired
    case writeRejected(String)
    case operationTimedOut

    public var errorDescription: String? {
        switch self {
        case .invalidGatewayIP:
            return "网关地址必须是合法的局域网私有 IPv4 地址"
        case .redirectBlocked:
            return "检测到异常 HTTP 重定向，已安全拦截"
        case .httpStatus(let code):
            return "网关返回 HTTP \(code)"
        case .networkFailure(let msg):
            return msg
        case .notF50Pro(let found):
            return found.isEmpty ? "未能识别到受支持的中兴随身 Wi-Fi" : "目标设备型号不受支持 (\(found))"
        case .unverifiedModelWriteBlocked(let model):
            return "当前机型 (\(model)) 未经写操作兼容认证，默认处于安全只读模式（可在设置页开启实验性写权限）"
        case .missingPassword:
            return "请先在设置页填写后台管理密码"
        case .badPassword(let rem):
            if let rem {
                return "后台管理密码错误（剩余 \(rem) 次尝试机会）"
            }
            return "后台管理密码错误，请核对后重试"
        case .badPasswordRepeated:
            return "该密码刚才验证未通过，请修改后再试（已自动拦截以防锁定后台）"
        case .lockedOut(let sec):
            return "后台登录已进入保护冷却（约 \(max(1, sec)) 秒后再试）"
        case .duplicateUser:
            return "网页后台正在登录占用中，请先退出网页后台或稍后再试"
        case .lcdBusy:
            return "设备忙，请稍后再试"
        case .loginFailed:
            return "后台登录失败，请稍后重试"
        case .missingNonce:
            return "未能获取安全签名参数"
        case .whitelistModeActive:
            return "路由器当前处于白名单模式，已拦截修改以防误断网"
        case .blacklistFull:
            return "黑名单已达 32 台设备上限"
        case .selfBlockForbidden:
            return "禁止拉黑当前本机，防止断开管理连接"
        case .esimSmsDisabled:
            return "当前内置 eSIM 为纯流量通道，不支持发送短信"
        case .smsCapacityFull:
            return "设备短信存储已满，请先清理旧短信"
        case .invalidRecipient:
            return "请输入合法的收件人号码"
        case .smsBodyInvalid(let msg):
            return msg
        case .simSlotEmpty:
            return "目标卡槽未检测到 SIM 卡，可点选其他卡切回"
        case .simPinRequired:
            return "目标 SIM 卡需解锁 PIN/PUK，请在网页后台处理或切回原卡"
        case .writeRejected(let msg):
            return msg
        case .operationTimedOut:
            return "等待设备响应超时，请刷新确认状态"
        }
    }
}

// MARK: - RFC 3986 Form Encoding

public enum RFC3986FormEncoder {
    private static let unreserved: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    public static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    public static func encodePairs(_ pairs: [(String, String)]) -> Data {
        let body = pairs
            .map { "\(encode($0.0))=\(encode($0.1))" }
            .joined(separator: "&")
        return Data(body.utf8)
    }
}

// MARK: - Single-Flight Router Client & Write Coordinator
//
// Verified ZTE F50 Pro (`MU3356` / `F50ProV1.0.0B28`) write protocol invariants:
// - Unauthenticated GETs when idle; lazy single-flight `LOGIN` (`result`: "0"/"4" ok, "3" wrong password -> latch digest,
//   "2" web UI occupied, "5" LCD busy) + `RD -> AD -> POST` (`AD = SHA256_UPPER(SHA256_UPPER(wa_inner_version + cr_version) + RD)`).
// - Never auto-retry non-idempotent POSTs; send lowercase MACs on wire; block `AclMode == "1"` whitelist; keep `AclMode = "2"`
//   with `""` when removing the last blocked device so `hostapd` does not reload and drop Wi-Fi.
// - SMS writes: `SET_MSG_READ` / `DELETE_SMS` require trailing `;` on `msg_id`; `SEND_SMS` uses UTF-16 4-digit uppercase hex
//   (`encode_type=UNICODE`, `ID=-1`, `sim_slot`, `;`-delimited `YY;MM;DD;HH;mm;ss;+8`) + `sms_cmd_status_info` polling (`4` send / `6` delete).

public actor RouterClient {
    private let transport: RouterHTTPTransport
    private let credentials: CredentialStoring
    private let jsonDecoder = JSONDecoder()
    private var rejectedPasswordDigestByIP: [String: String] = [:]
    private var latchedReadAuthErrorByIP: [String: String] = [:]
    private var lockedOutUntilByIP: [String: Date] = [:]
    private var cachedProfileByIP: [String: ZteDeviceProfile] = [:]
    private var sessionCookieHeaderByIP: [String: String] = [:]
    private var redEncryptKeyByIP: [String: Data] = [:]
    private var lastKnownWaVersionByIP: [String: String] = [:]
    private var lastKnownCrVersionByIP: [String: String] = [:]
    private var hasActiveReadSessionByIP: [String: Bool] = [:]
    private var mu3353PostAuthTelemetryEmptyByIP: [String: Bool] = [:]
    private var redEncryptNegotiationFailedByIP: [String: Bool] = [:]
    private var redEncryptLockedIPs: Set<String> = []
    private var redEncryptWaitersByIP: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var inFlightAuthTaskByIP: [String: Task<(waVersion: String, crVersion: String, isMU3353: Bool), Error>] = [:]
    private var activeAuthBarrierByIP: [String: Task<Void, Never>] = [:]
    private var sessionGeneration: UInt64 = 0
    private let pollSleepNs: UInt64
    private let nowProvider: @Sendable () -> Date

    private struct CachedSmsResult {
        var ip: String
        var listData: Data
        var simListData: Data?
        var capData: Data?
        var redEncryptKey: Data?
        var dayKey: Int
        var tzOffsetSeconds: Int
        var items: [SmsItem]
        var used: Int
        var total: Int
    }
    private var cachedSmsResult: CachedSmsResult?

    // MARK: - OpenWrt backend routing
    //
    // `.auto` (default): stock /goform/ first; if the gateway does not answer
    // like a ZTE stock device but rpcd answers on /ubus, the OpenWrt backend
    // takes over for that IP. The resolution is cached per IP and cleared on
    // resetSession, so dual-boot devices re-detect after switching systems.

    private let openWrtClient: OpenWrtRouterClient
    private var backendMode: GatewayBackendMode = .auto
    private var openWrtHostOverride: String?
    private var resolvedOpenWrtByIP: [String: (isOpenWrt: Bool, at: Date)] = [:]

    public init(
        transport: RouterHTTPTransport = EphemeralRouterHTTPTransport(),
        credentials: CredentialStoring = ClassicKeychainStore(),
        pollSleepNs: UInt64 = 1_000_000_000,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.credentials = credentials
        self.pollSleepNs = pollSleepNs
        self.nowProvider = nowProvider
        self.openWrtClient = OpenWrtRouterClient(
            transport: transport,
            credentials: credentials,
            nowProvider: nowProvider
        )
    }

    public func configureBackend(mode: GatewayBackendMode, openWrtHost: String?, openWrtUsername: String) async {
        backendMode = mode
        let host = openWrtHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        openWrtHostOverride = (host?.isEmpty == false && GatewayIPValidator.isValidRFC1918(host!)) ? host : nil
        resolvedOpenWrtByIP.removeAll()
        await openWrtClient.configure(username: openWrtUsername)
        await openWrtClient.resetSession()
    }

    /// Host to talk ubus to: explicit override wins over the gateway IP
    /// (dual-boot devices often use 192.168.0.1 stock / 192.168.77.1 OpenWrt).
    private func openWrtHost(for ip: String) -> String {
        openWrtHostOverride ?? ip
    }

    private func shouldUseOpenWrt(ip: String) async -> Bool {
        switch backendMode {
        case .stock:
            return false
        case .openWrt:
            return true
        case .auto:
            if let resolved = resolvedOpenWrtByIP[ip] {
                return resolved.isOpenWrt
            }
            return false
        }
    }

    /// Auto-mode fallback probe, called after a stock-path failure.
    private func detectOpenWrt(ip: String) async -> Bool {
        guard backendMode == .auto else { return backendMode == .openWrt }
        // Re-probe at most once a minute so dual-boot system switches on the
        // same IP are picked up without probing on every failed poll.
        if let resolved = resolvedOpenWrtByIP[ip],
           nowProvider().timeIntervalSince(resolved.at) < 60 {
            return resolved.isOpenWrt
        }
        let found = await openWrtClient.probe(host: openWrtHost(for: ip))
        resolvedOpenWrtByIP[ip] = (found, nowProvider())
        return found
    }

    public func clearRejectedLatch(for ip: String) {
        rejectedPasswordDigestByIP.removeValue(forKey: ip)
        clearReadAuthLatch(for: ip)
    }

    public func clearReadAuthLatch(for ip: String, resetKeychainDenial: Bool = true) {
        latchedReadAuthErrorByIP.removeValue(forKey: ip)
        lockedOutUntilByIP.removeValue(forKey: ip)
        redEncryptNegotiationFailedByIP.removeValue(forKey: ip)
        if resetKeychainDenial {
            credentials.resetAccessDenial(for: ip)
        }
    }

    private func withRedEncryptLock<T>(ip: String, _ body: () async throws -> T) async rethrows -> T {
        while redEncryptLockedIPs.contains(ip) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                redEncryptWaitersByIP[ip, default: []].append(continuation)
            }
        }
        redEncryptLockedIPs.insert(ip)
        defer {
            redEncryptLockedIPs.remove(ip)
            if var queue = redEncryptWaitersByIP[ip], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    redEncryptWaitersByIP.removeValue(forKey: ip)
                } else {
                    redEncryptWaitersByIP[ip] = queue
                }
                next.resume()
            }
        }
        return try await body()
    }

    private func recordReadAuthLatch(for ip: String, error: RouterClientError?, message: String) {
        latchedReadAuthErrorByIP[ip] = message
        if case .lockedOut(let sec) = error {
            lockedOutUntilByIP[ip] = nowProvider().addingTimeInterval(TimeInterval(max(1, sec)))
        } else {
            lockedOutUntilByIP.removeValue(forKey: ip)
        }
    }

    /// Returns the active latched read-auth error message, automatically expiring `.lockedOut` once its cooldown finishes
    /// and dynamically updating the remaining countdown seconds while active.
    private func activeLatchedReadAuthMessage(for ip: String) -> String? {
        if let until = lockedOutUntilByIP[ip] {
            let rem = until.timeIntervalSince(nowProvider())
            if rem <= 0 {
                lockedOutUntilByIP.removeValue(forKey: ip)
                latchedReadAuthErrorByIP.removeValue(forKey: ip)
                return nil
            }
            let remSec = max(1, Int(ceil(rem)))
            return RouterClientError.lockedOut(seconds: remSec).errorDescription
        }
        return latchedReadAuthErrorByIP[ip]
    }

    public func resetSession(preservingIP: String? = nil) {
        if preservingIP == nil {
            resolvedOpenWrtByIP.removeAll()
            let client = openWrtClient
            Task { await client.resetSession() }
        }
        if let keepIP = preservingIP {
            if cachedSmsResult?.ip != keepIP {
                cachedSmsResult = nil
            }
            for key in Array(cachedProfileByIP.keys) where key != keepIP {
                cachedProfileByIP.removeValue(forKey: key)
            }
            for key in Array(sessionCookieHeaderByIP.keys) where key != keepIP {
                sessionCookieHeaderByIP.removeValue(forKey: key)
            }
            for key in Array(redEncryptKeyByIP.keys) where key != keepIP {
                redEncryptKeyByIP.removeValue(forKey: key)
            }
            for key in Array(lastKnownWaVersionByIP.keys) where key != keepIP {
                lastKnownWaVersionByIP.removeValue(forKey: key)
            }
            for key in Array(lastKnownCrVersionByIP.keys) where key != keepIP {
                lastKnownCrVersionByIP.removeValue(forKey: key)
            }
            for key in Array(hasActiveReadSessionByIP.keys) where key != keepIP {
                hasActiveReadSessionByIP.removeValue(forKey: key)
            }
            for key in Array(mu3353PostAuthTelemetryEmptyByIP.keys) where key != keepIP {
                mu3353PostAuthTelemetryEmptyByIP.removeValue(forKey: key)
            }
            for key in Array(redEncryptNegotiationFailedByIP.keys) where key != keepIP {
                redEncryptNegotiationFailedByIP.removeValue(forKey: key)
            }
            for key in Array(latchedReadAuthErrorByIP.keys) where key != keepIP {
                latchedReadAuthErrorByIP.removeValue(forKey: key)
            }
            for key in Array(lockedOutUntilByIP.keys) where key != keepIP {
                lockedOutUntilByIP.removeValue(forKey: key)
            }
            for (key, task) in inFlightAuthTaskByIP where key != keepIP {
                task.cancel()
                inFlightAuthTaskByIP.removeValue(forKey: key)
            }
            return
        }

        cachedSmsResult = nil
        sessionGeneration &+= 1
        transport.resetCookies()
        for task in inFlightAuthTaskByIP.values {
            task.cancel()
        }
        inFlightAuthTaskByIP.removeAll()
        cachedProfileByIP.removeAll()
        sessionCookieHeaderByIP.removeAll()
        redEncryptKeyByIP.removeAll()
        lastKnownWaVersionByIP.removeAll()
        lastKnownCrVersionByIP.removeAll()
        hasActiveReadSessionByIP.removeAll()
        mu3353PostAuthTelemetryEmptyByIP.removeAll()
        redEncryptNegotiationFailedByIP.removeAll()
        latchedReadAuthErrorByIP.removeAll()
        lockedOutUntilByIP.removeAll()
    }

    // MARK: - URL Construction

    private func applyMultiModelHeaders(to req: inout URLRequest, ip: String) {
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if cachedProfileByIP[ip]?.family == .f40RedCap {
            req.setValue("close", forHTTPHeaderField: "Connection")
        }
        if let cookie = sessionCookieHeaderByIP[ip], !cookie.isEmpty {
            let existing = req.value(forHTTPHeaderField: "Cookie") ?? ""
            if existing.isEmpty {
                req.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        }
    }

    private static func extractZsidnCookie(from response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            guard let keyStr = key as? String, keyStr.lowercased() == "set-cookie",
                  let valStr = value as? String else {
                continue
            }
            let segments = valStr.split(whereSeparator: { $0 == ";" || $0 == "," }).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for seg in segments where seg.lowercased().hasPrefix("zsidn=") {
                let rawVal = String(seg.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawVal.isEmpty {
                    return "zsidn=\(rawVal)"
                }
            }
        }
        return nil
    }

    private func makeGetRequest(ip: String, query: String) throws -> URLRequest {
        guard GatewayIPValidator.isValidRFC1918(ip) else {
            throw RouterClientError.invalidGatewayIP
        }
        guard let url = URL(string: "http://\(ip)/goform/goform_get_cmd_process?\(query)") else {
            throw RouterClientError.invalidGatewayIP
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("http://\(ip)/index.html", forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        applyMultiModelHeaders(to: &req, ip: ip)
        return req
    }

    private func makePostRequest(ip: String, pairs: [(String, String)]) throws -> URLRequest {
        guard GatewayIPValidator.isValidRFC1918(ip) else {
            throw RouterClientError.invalidGatewayIP
        }
        guard let url = URL(string: "http://\(ip)/goform/goform_set_cmd_process") else {
            throw RouterClientError.invalidGatewayIP
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("http://\(ip)/index.html", forHTTPHeaderField: "Referer")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        applyMultiModelHeaders(to: &req, ip: ip)
        req.httpBody = RFC3986FormEncoder.encodePairs(pairs)
        return req
    }

    private func sendGet(ip: String, query: String, isWriteContext: Bool = false) async throws -> Data {
        for attempt in 0..<2 {
            let req = try makeGetRequest(ip: ip, query: query)
            do {
                let (data, _) = try await transport.send(req, isWrite: isWriteContext)
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch let e as RouterClientError {
                throw e
            } catch let urlErr as URLError where urlErr.code == .networkConnectionLost && attempt == 0 {
                // Retry idempotent GET once when embedded HTTP/1.0 server drops a reused keep-alive socket
                continue
            } catch let urlErr as URLError {
                if urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost || urlErr.code == .cannotConnectToHost {
                    throw RouterClientError.networkFailure("无法连接 \(ip)（请检查网络连接或本地网络权限）")
                }
                throw RouterClientError.networkFailure(urlErr.localizedDescription)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }
        throw RouterClientError.networkFailure("无法连接 \(ip)（请检查网络连接或本地网络权限）")
    }

    private func sendPost(
        ip: String,
        pairs: [(String, String)],
        tolerateDisconnectReset: Bool = false
    ) async throws -> (Data, HTTPURLResponse)? {
        let postReq = try makePostRequest(ip: ip, pairs: pairs)
        do {
            // Never auto-retry non-idempotent POSTs
            return try await transport.send(postReq, isWrite: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch let urlErr as URLError where tolerateDisconnectReset && (urlErr.code == .networkConnectionLost || urlErr.code == .timedOut) {
            // First-time `AclMode: "0" -> "2"` reloads hostapd and briefly resets the Wi-Fi TCP socket
            return nil
        } catch let e as RouterClientError {
            throw e
        } catch let urlErr as URLError {
            if urlErr.code == .timedOut {
                throw RouterClientError.operationTimedOut
            }
            if urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost || urlErr.code == .cannotConnectToHost {
                throw RouterClientError.networkFailure("无法连接 \(ip)（请检查网络连接或本地网络权限）")
            }
            throw RouterClientError.networkFailure(urlErr.localizedDescription)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }
    }

    private func optionalGetPropagatingCancel(ip: String, query: String) async throws -> Data? {
        do {
            return try await sendGet(ip: ip, query: query)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    // MARK: - Read Queries (Unauthenticated on T760; Reactive Session on F40 RedCap)

    private func cmdList(for profile: ZteDeviceProfile) -> String {
        switch profile.family {
        case .f50Pro:
            // Keep `MU3356` strictly on the 1-RTT `overviewCmdList` fast path; route `MU3353`
            // (F50 Pro Refresh / `BD_CNMU3353*`) through `mu3353CmdList` so `simcard_active_slot_temp_web`,
            // `usim_esim_type`, `ThermSensorTemp_0`, `network_Z5g_CELLINFO_band`, and `Z5g_*` are queried.
            if profile.probedModelName?.uppercased() == "MU3353" {
                return TelemetryParser.mu3353CmdList
            }
            return TelemetryParser.overviewCmdList
        case .f40RedCap:
            return TelemetryParser.f40RedCapCmdList
        case .u30Pro, .v50, .u30, .m3, .f50, .genericZte:
            return TelemetryParser.t760GenericCmdList
        }
    }

    private static func isNonFatalReadAuthError(_ error: RouterClientError) -> Bool {
        switch error {
        case .missingPassword, .badPassword, .badPasswordRepeated, .lockedOut, .duplicateUser, .lcdBusy, .loginFailed:
            return true
        default:
            return false
        }
    }

    private func parseOverviewUsingDecoder(
        data: Data,
        expectedProfile: ZteDeviceProfile?
    ) throws -> ParsedOverviewResult {
        let wire = try TelemetryParser.decodeOverviewWire(data: data, decoder: jsonDecoder)
        return try TelemetryParser.parseOverview(wire: wire, expectedProfile: expectedProfile)
    }

    private static func makeUpdatedProfile(
        from parsed: ParsedOverviewResult,
        previous: ZteDeviceProfile
    ) -> ZteDeviceProfile {
        let hw = !parsed.snapshot.hardwareVersion.isEmpty
            ? parsed.snapshot.hardwareVersion
            : previous.hardwareVersion
        return ZteDeviceProfile(
            family: parsed.snapshot.deviceFamily,
            displayName: parsed.snapshot.deviceDisplayName,
            simSlotScheme: parsed.snapshot.simSlotScheme,
            writeSupportTier: parsed.snapshot.writeSupportTier,
            requiresAuthForRead: parsed.snapshot.requiresAuthForRead,
            defaultSupportedCards: parsed.snapshot.supportedCards,
            probedModelName: previous.probedModelName,
            hardwareVersion: hw
        )
    }

    private func fetchF40Overview(
        ip: String,
        profile: ZteDeviceProfile,
        allowSessionAuth: Bool,
        initialRawData: Data? = nil,
        initialWire: TelemetryParser.OverviewWirePayload? = nil
    ) async throws -> ParsedOverviewResult {
        // Background sampling (`allowSessionAuth == false`) MUST NEVER trigger `LOGIN`!
        if !allowSessionAuth {
            if let initialWire,
               let initialParsed = try? TelemetryParser.parseOverview(wire: initialWire, expectedProfile: profile) {
                if initialParsed.snapshot.isLockedAwaitingReadPassword {
                    hasActiveReadSessionByIP[ip] = false
                }
                return initialParsed
            }
            if let initialRawData,
               let initialParsed = try? parseOverviewUsingDecoder(data: initialRawData, expectedProfile: profile) {
                if initialParsed.snapshot.isLockedAwaitingReadPassword {
                    hasActiveReadSessionByIP[ip] = false
                }
                return initialParsed
            }
            let data = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
            do {
                let parsed = try parseOverviewUsingDecoder(data: data, expectedProfile: profile)
                if parsed.snapshot.isLockedAwaitingReadPassword {
                    hasActiveReadSessionByIP[ip] = false
                }
                return parsed
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }

        // Foreground polling (`allowSessionAuth == true`):
        // 1. If we already hold an active F40 read session, directly send `f40RedCapCmdList` (0 `loginfo`, 0 `LOGIN`!).
        if hasActiveReadSessionByIP[ip] == true {
            let data = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
            let parsed: ParsedOverviewResult
            do {
                parsed = try parseOverviewUsingDecoder(data: data, expectedProfile: profile)
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }

            if !parsed.snapshot.isLockedAwaitingReadPassword {
                clearReadAuthLatch(for: ip, resetKeychainDenial: false)
                cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: parsed, previous: profile)
                return parsed
            }

            // Session cookie expired (`wa_inner_version` present while `network_type` & `ppp_status` emptied):
            // Clear stale session & cookie jar and perform a single reactive re-login if a saved password exists.
            hasActiveReadSessionByIP[ip] = false
            sessionCookieHeaderByIP.removeValue(forKey: ip)
            transport.resetCookies()
            let genBeforeReauth = sessionGeneration
            guard let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty else {
                if credentials.wasReadDenied(for: ip) {
                    let msg = Self.keychainAccessDeniedPrompt
                    if genBeforeReauth == sessionGeneration {
                        recordReadAuthLatch(for: ip, error: nil, message: msg)
                    }
                    var lockedWithErr = parsed
                    lockedWithErr.snapshot.readAuthErrorMessage = msg
                    return lockedWithErr
                }
                return parsed
            }
            do {
                _ = try await ensureAuthenticated(ip: ip)
                if genBeforeReauth == sessionGeneration {
                    hasActiveReadSessionByIP[ip] = true
                }
            } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
                let errMsg = authErr.errorDescription ?? authErr.localizedDescription
                if genBeforeReauth == sessionGeneration {
                    recordReadAuthLatch(for: ip, error: authErr, message: errMsg)
                }
                var lockedWithErr = parsed
                lockedWithErr.snapshot.readAuthErrorMessage = errMsg
                return lockedWithErr
            }
            let retryData = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
            var retryParsed: ParsedOverviewResult
            do {
                retryParsed = try parseOverviewUsingDecoder(data: retryData, expectedProfile: profile)
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
            if retryParsed.snapshot.isLockedAwaitingReadPassword {
                // Login returned ok but device still rejected telemetry read: reset active flag, clear stale cookie header, and latch to prevent 2.5s LOGIN loops.
                if genBeforeReauth == sessionGeneration {
                    hasActiveReadSessionByIP[ip] = false
                    sessionCookieHeaderByIP.removeValue(forKey: ip)
                    let msg = "登录成功但设备仍拒绝读取状态，请手动刷新或检查网页后台"
                    recordReadAuthLatch(for: ip, error: nil, message: msg)
                    retryParsed.snapshot.readAuthErrorMessage = msg
                }
            } else if genBeforeReauth == sessionGeneration {
                clearReadAuthLatch(for: ip, resetKeychainDenial: false)
                cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: retryParsed, previous: profile)
            }
            return retryParsed
        }

        // 2. If a previous foreground read-auth attempt already failed (e.g. duplicateUser / lcdBusy / wrong password),
        //    keep showing the original error message WITHOUT hammering `POST LOGIN` every 2.5s until the user refreshes or edits password.
        if let latchedMsg = activeLatchedReadAuthMessage(for: ip) {
            let genAtStart = sessionGeneration
            let data: Data
            if let initialRawData {
                data = (try? await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")) ?? initialRawData
            } else {
                data = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
            }
            do {
                var parsed = try parseOverviewUsingDecoder(data: data, expectedProfile: profile)
                if !parsed.snapshot.isLockedAwaitingReadPassword, genAtStart == sessionGeneration {
                    clearReadAuthLatch(for: ip, resetKeychainDenial: false)
                    hasActiveReadSessionByIP[ip] = true
                    cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: parsed, previous: profile)
                } else {
                    parsed.snapshot.readAuthErrorMessage = latchedMsg
                }
                return parsed
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }

        // 3. No active read session yet:
        //    - If no saved password exists: 0 `LOGIN` POSTs, return locked F40 snapshot immediately.
        guard let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty else {
            let denied = credentials.wasReadDenied(for: ip)
            let genAtStart = sessionGeneration
            let data: Data
            if let initialRawData {
                // Send one F40-header GET (`Connection: close` + `X-Requested-With`) or fall back to initialRawData
                data = (try? await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")) ?? initialRawData
            } else {
                data = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
            }
            do {
                var parsed = try parseOverviewUsingDecoder(data: data, expectedProfile: profile)
                if !parsed.snapshot.isLockedAwaitingReadPassword, genAtStart == sessionGeneration {
                    hasActiveReadSessionByIP[ip] = true
                } else if denied {
                    let msg = Self.keychainAccessDeniedPrompt
                    if genAtStart == sessionGeneration {
                        recordReadAuthLatch(for: ip, error: nil, message: msg)
                    }
                    parsed.snapshot.readAuthErrorMessage = msg
                }
                return parsed
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }

        //    - Saved password exists: acquire `zsidn` session cookie via single-flight `ensureAuthenticated`, then fetch F40 overview.
        let genBeforeAuth = sessionGeneration
        do {
            _ = try await ensureAuthenticated(ip: ip)
            if genBeforeAuth == sessionGeneration {
                hasActiveReadSessionByIP[ip] = true
            }
        } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
            let errMsg = authErr.errorDescription ?? authErr.localizedDescription
            if genBeforeAuth == sessionGeneration {
                recordReadAuthLatch(for: ip, error: authErr, message: errMsg)
            }
            do {
                var locked: ParsedOverviewResult
                if let initialWire {
                    locked = try TelemetryParser.parseOverview(wire: initialWire, expectedProfile: profile)
                } else if let initialRawData {
                    locked = try parseOverviewUsingDecoder(data: initialRawData, expectedProfile: profile)
                } else {
                    let fallbackData = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
                    locked = try parseOverviewUsingDecoder(data: fallbackData, expectedProfile: profile)
                }
                locked.snapshot.isLockedAwaitingReadPassword = true
                locked.snapshot.readAuthErrorMessage = errMsg
                return locked
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }

        let unlockedData = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.f40RedCapCmdList)&multi_data=1")
        do {
            var parsed = try parseOverviewUsingDecoder(data: unlockedData, expectedProfile: profile)
            if parsed.snapshot.isLockedAwaitingReadPassword {
                if genBeforeAuth == sessionGeneration {
                    hasActiveReadSessionByIP[ip] = false
                    sessionCookieHeaderByIP.removeValue(forKey: ip)
                    let msg = "登录成功但设备仍拒绝读取状态，请手动刷新或检查网页后台"
                    recordReadAuthLatch(for: ip, error: nil, message: msg)
                    parsed.snapshot.readAuthErrorMessage = msg
                }
            } else if genBeforeAuth == sessionGeneration {
                clearReadAuthLatch(for: ip, resetKeychainDenial: false)
                cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: parsed, previous: profile)
            }
            return parsed
        } catch TelemetryParser.ParseError.modelMismatch(let found) {
            evictCachedDeviceState(for: ip)
            throw RouterClientError.notF50Pro(found: found)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }
    }

    private func cacheKnownVersions(ip: String, wa: String, cr: String) {
        let trimmedWa = wa.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCr = cr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWa.isEmpty {
            lastKnownWaVersionByIP[ip] = trimmedWa
        }
        if !trimmedCr.isEmpty {
            lastKnownCrVersionByIP[ip] = trimmedCr
        }
    }

    private func evictCachedDeviceState(for ip: String) {
        cachedProfileByIP.removeValue(forKey: ip)
        sessionCookieHeaderByIP.removeValue(forKey: ip)
        redEncryptKeyByIP.removeValue(forKey: ip)
        lastKnownWaVersionByIP.removeValue(forKey: ip)
        lastKnownCrVersionByIP.removeValue(forKey: ip)
        hasActiveReadSessionByIP.removeValue(forKey: ip)
        mu3353PostAuthTelemetryEmptyByIP.removeValue(forKey: ip)
        redEncryptNegotiationFailedByIP.removeValue(forKey: ip)
        latchedReadAuthErrorByIP.removeValue(forKey: ip)
        lockedOutUntilByIP.removeValue(forKey: ip)
        rejectedPasswordDigestByIP.removeValue(forKey: ip)
        if cachedSmsResult?.ip == ip {
            cachedSmsResult = nil
        }
        transport.resetCookies()
    }

    private static let mu3353MissingPasswordPrompt = "焕新版 F50 Pro 需在设置页填写后台管理密码，方可读取流量、设备与短信"
    private static let keychainAccessDeniedPrompt = "钥匙串访问被拒绝，请点击刷新重新授权或在设置页重新保存密码"

    private static func isMU3353Profile(_ profile: ZteDeviceProfile?) -> Bool {
        guard let profile, profile.family == .f50Pro else { return false }
        return profile.probedModelName?.uppercased() == "MU3353"
    }

    private static func isMU3353Model(_ snapshot: OverviewSnapshot, profile: ZteDeviceProfile? = nil) -> Bool {
        guard (profile?.family ?? snapshot.deviceFamily) == .f50Pro else { return false }
        if snapshot.modelName.uppercased() == "MU3353" { return true }
        if profile?.probedModelName?.uppercased() == "MU3353" { return true }
        return snapshot.firmwareVersion.uppercased().contains("MU3353")
    }

    private static func isMU3353PartialReadLocked(
        _ parsed: ParsedOverviewResult,
        profile: ZteDeviceProfile? = nil
    ) -> Bool {
        guard isMU3353Model(parsed.snapshot, profile: profile) else { return false }
        if parsed.loginfo.lowercased() == "ok" {
            return false
        }
        return parsed.rxBytes == nil
            && parsed.txBytes == nil
            && parsed.snapshot.crVersion.isEmpty
    }

    private func fetchMU3353PostAuthOverview(
        ip: String,
        profile: ZteDeviceProfile,
        genBeforeAuth: UInt64
    ) async throws -> ParsedOverviewResult {
        let retryData = try await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.mu3353CmdList)&multi_data=1")
        let retryWire: TelemetryParser.OverviewWirePayload
        do {
            retryWire = try TelemetryParser.decodeOverviewWire(data: retryData, decoder: jsonDecoder)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }
        var refinedProfile = profile
        var retryParsed: ParsedOverviewResult
        do {
            retryParsed = try TelemetryParser.parseOverview(wire: retryWire, expectedProfile: refinedProfile)
        } catch TelemetryParser.ParseError.modelMismatch(let found) {
            evictCachedDeviceState(for: ip)
            throw RouterClientError.notF50Pro(found: found)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }

        let stillEmpty = Self.isMU3353PartialReadLocked(retryParsed, profile: refinedProfile)
        if !stillEmpty {
            // If pre-login responses hid SIM capability flags or hardware_version, do one post-auth probe to recover them.
            if (refinedProfile.hardwareVersion ?? "").isEmpty,
               let probeData = try await optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.probeCmdList)&multi_data=1"),
               let probeWire = try? TelemetryParser.decodeOverviewWire(data: probeData, decoder: jsonDecoder),
               let probed = try? TelemetryParser.identifyProfile(from: probeWire, fallbackProfile: refinedProfile) {
                refinedProfile = probed
                if let reparsed = try? TelemetryParser.parseOverview(wire: retryWire, expectedProfile: refinedProfile) {
                    retryParsed = reparsed
                }
            }
            if genBeforeAuth == sessionGeneration {
                hasActiveReadSessionByIP[ip] = true
                mu3353PostAuthTelemetryEmptyByIP.removeValue(forKey: ip)
                latchedReadAuthErrorByIP.removeValue(forKey: ip)
                lockedOutUntilByIP.removeValue(forKey: ip)
                cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: retryParsed, previous: refinedProfile)
                cacheKnownVersions(ip: ip, wa: retryParsed.snapshot.firmwareVersion, cr: retryParsed.snapshot.crVersion)
            }
        } else if genBeforeAuth == sessionGeneration {
            // Even after LOGIN, MU3353 still returned empty slot/traffic/cr_version: latch for this session to avoid repeated LOGINs.
            hasActiveReadSessionByIP[ip] = false
            mu3353PostAuthTelemetryEmptyByIP[ip] = true
            cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: retryParsed, previous: refinedProfile)
        }
        return retryParsed
    }

    /// Opportunistic single-shot session read strictly scoped to `MU3353` (F50 Pro Refresh).
    /// NEVER triggers on `MU3356`, closed-popover background polling (`allowSessionAuth == false`), or without a saved password.
    private func maybeUnlockMU3353Overview(
        ip: String,
        parsed: ParsedOverviewResult,
        profile: ZteDeviceProfile,
        allowSessionAuth: Bool,
        usedCookieHeader: String?
    ) async throws -> ParsedOverviewResult {
        guard Self.isMU3353PartialReadLocked(parsed, profile: profile) else {
            hasActiveReadSessionByIP[ip] = true
            clearReadAuthLatch(for: ip, resetKeychainDenial: false)
            return parsed
        }
        guard allowSessionAuth else {
            return parsed
        }
        if let latchedMsg = activeLatchedReadAuthMessage(for: ip) {
            var locked = parsed
            locked.snapshot.readAuthErrorMessage = latchedMsg
            return locked
        }
        if mu3353PostAuthTelemetryEmptyByIP[ip] == true {
            return parsed
        }
        guard let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty else {
            var locked = parsed
            if credentials.wasReadDenied(for: ip) {
                let msg = Self.keychainAccessDeniedPrompt
                recordReadAuthLatch(for: ip, error: nil, message: msg)
                locked.snapshot.readAuthErrorMessage = msg
            } else {
                locked.snapshot.readAuthErrorMessage = Self.mu3353MissingPasswordPrompt
            }
            return locked
        }

        let currentCookie = sessionCookieHeaderByIP[ip]
        let authInFlight = (inFlightAuthTaskByIP[ip] != nil || activeAuthBarrierByIP[ip] != nil)

        // If a concurrent task (e.g. a write action or overlapping refresh) already installed a fresh `zsidn`
        // cookie while our `GET` was in flight, reuse it directly without wiping the active write cookie.
        if !authInFlight, let currentCookie, !currentCookie.isEmpty, currentCookie != usedCookieHeader {
            return try await fetchMU3353PostAuthOverview(
                ip: ip,
                profile: profile,
                genBeforeAuth: sessionGeneration
            )
        }

        if !authInFlight, currentCookie == usedCookieHeader,
           (hasActiveReadSessionByIP[ip] == true || currentCookie != nil) {
            hasActiveReadSessionByIP[ip] = false
            sessionCookieHeaderByIP.removeValue(forKey: ip)
            redEncryptKeyByIP.removeValue(forKey: ip)
            transport.resetCookies()
        }

        let genBeforeAuth = sessionGeneration
        do {
            _ = try await ensureAuthenticated(ip: ip)
        } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
            let errMsg = authErr.errorDescription ?? authErr.localizedDescription
            if genBeforeAuth == sessionGeneration {
                recordReadAuthLatch(for: ip, error: authErr, message: errMsg)
            }
            var locked = parsed
            locked.snapshot.readAuthErrorMessage = errMsg
            return locked
        }

        return try await fetchMU3353PostAuthOverview(ip: ip, profile: profile, genBeforeAuth: genBeforeAuth)
    }

    public func fetchOverview(ip: String, allowSessionAuth: Bool = true) async throws -> ParsedOverviewResult {
        if await shouldUseOpenWrt(ip: ip) {
            return try await openWrtClient.fetchOverview(
                host: openWrtHost(for: ip),
                allowSessionAuth: allowSessionAuth
            )
        }
        do {
            return try await fetchStockOverview(ip: ip, allowSessionAuth: allowSessionAuth)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Auto mode: a gateway that is not stock ZTE may be OpenWrt
            // (dual-boot F50 Pro). Probe rpcd once and fall over if present.
            // Only transport/shape failures suggest a non-stock gateway.
            // Auth and login errors prove stock firmware answered, so
            // probing then would only disturb the stock session.
            let probeWorthy: Bool
            if let clientError = error as? RouterClientError {
                switch clientError {
                case .networkFailure, .httpStatus, .notF50Pro, .redirectBlocked:
                    probeWorthy = true
                default:
                    probeWorthy = false
                }
            } else {
                probeWorthy = true
            }
            if probeWorthy, backendMode == .auto, await detectOpenWrt(ip: ip) {
                return try await openWrtClient.fetchOverview(
                    host: openWrtHost(for: ip),
                    allowSessionAuth: allowSessionAuth
                )
            }
            throw error
        }
    }

    private func fetchStockOverview(ip: String, allowSessionAuth: Bool = true) async throws -> ParsedOverviewResult {
        if let cached = cachedProfileByIP[ip] {
            if cached.family == .f40RedCap {
                return try await fetchF40Overview(ip: ip, profile: cached, allowSessionAuth: allowSessionAuth)
            }
            let usedCookieHeader = sessionCookieHeaderByIP[ip]
            let query = "isTest=false&cmd=\(cmdList(for: cached))&multi_data=1"
            let data = try await sendGet(ip: ip, query: query)
            do {
                let parsed = try parseOverviewUsingDecoder(data: data, expectedProfile: cached)
                let sameCmdRoute: Bool = {
                    guard parsed.snapshot.deviceFamily == cached.family else { return false }
                    if cached.family == .f50Pro {
                        let prevIs3353 = (cached.probedModelName?.uppercased() == "MU3353")
                        let curIs3353 = Self.isMU3353Model(parsed.snapshot)
                        if curIs3353 != prevIs3353 { return false }
                    }
                    return true
                }()
                if sameCmdRoute {
                    let updatedProfile = Self.makeUpdatedProfile(from: parsed, previous: cached)
                    cachedProfileByIP[ip] = updatedProfile
                    cacheKnownVersions(ip: ip, wa: parsed.snapshot.firmwareVersion, cr: parsed.snapshot.crVersion)
                    if Self.isMU3353Model(parsed.snapshot, profile: updatedProfile) {
                        return try await maybeUnlockMU3353Overview(
                            ip: ip,
                            parsed: parsed,
                            profile: updatedProfile,
                            allowSessionAuth: allowSessionAuth,
                            usedCookieHeader: usedCookieHeader
                        )
                    }
                    return parsed
                }
                // Device at `ip` changed to a different ZTE family or cmd-list variant: invalidate cache and fall through to re-identify
                evictCachedDeviceState(for: ip)
            } catch TelemetryParser.ParseError.modelMismatch(let found) {
                evictCachedDeviceState(for: ip)
                throw RouterClientError.notF50Pro(found: found)
            } catch {
                throw RouterClientError.networkFailure(error.localizedDescription)
            }
        }

        // Cold-start first GET: ALWAYS send the 37-field `overviewCmdList` (`MU3356` 1-RTT single-decode fast path!)
        let firstQuery = "isTest=false&cmd=\(TelemetryParser.overviewCmdList)&multi_data=1"
        let firstData = try await sendGet(ip: ip, query: firstQuery)

        let firstWire: TelemetryParser.OverviewWirePayload
        do {
            firstWire = try TelemetryParser.decodeOverviewWire(data: firstData, decoder: jsonDecoder)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }
        let coldStartHardwareVersion = firstWire.string("hardware_version")

        let initialProfile: ZteDeviceProfile
        do {
            initialProfile = try TelemetryParser.identifyProfile(from: firstWire)
        } catch TelemetryParser.ParseError.modelMismatch(let found) {
            if found.isEmpty,
               TelemetryParser.hasUnauthenticatedZteHint(wire: firstWire),
               let probeData = try? await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.probeCmdList)&multi_data=1"),
               let probeWire = try? TelemetryParser.decodeOverviewWire(data: probeData, decoder: jsonDecoder),
               var probed = try? TelemetryParser.identifyProfile(from: probeWire) {
                if (probed.hardwareVersion ?? "").isEmpty && !coldStartHardwareVersion.isEmpty {
                    probed.hardwareVersion = coldStartHardwareVersion
                }
                initialProfile = probed
            } else {
                throw RouterClientError.notF50Pro(found: found)
            }
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }

        // Fast-path: `MU3356` (and `.f50Pro` profiles routed to `overviewCmdList`) completes in 1 single GET & 1 JSON decode!
        if cmdList(for: initialProfile) == TelemetryParser.overviewCmdList,
           let fastParsed = try? TelemetryParser.parseOverview(wire: firstWire, expectedProfile: initialProfile) {
            cachedProfileByIP[ip] = Self.makeUpdatedProfile(from: fastParsed, previous: initialProfile)
            return fastParsed
        }

        // Non-`MU3356` ZTE model: refine via `probeCmdList` if family fell back to `.genericZte` (in case `device_market_name` / `battery_exist` distinguishes it)
        var resolvedProfile = initialProfile
        if resolvedProfile.family == .genericZte,
           let probeData = try? await sendGet(ip: ip, query: "isTest=false&cmd=\(TelemetryParser.probeCmdList)&multi_data=1"),
           let probeWire = try? TelemetryParser.decodeOverviewWire(data: probeData, decoder: jsonDecoder),
           let refined = try? TelemetryParser.identifyProfile(from: probeWire, fallbackProfile: resolvedProfile) {
            resolvedProfile = refined
        }
        if (resolvedProfile.hardwareVersion ?? "").isEmpty && !coldStartHardwareVersion.isEmpty {
            resolvedProfile.hardwareVersion = coldStartHardwareVersion
        }
        cachedProfileByIP[ip] = resolvedProfile

        if resolvedProfile.family == .f40RedCap {
            return try await fetchF40Overview(
                ip: ip,
                profile: resolvedProfile,
                allowSessionAuth: allowSessionAuth,
                initialRawData: firstData,
                initialWire: firstWire
            )
        }

        let usedCookieHeader = sessionCookieHeaderByIP[ip]
        let secondQuery = "isTest=false&cmd=\(cmdList(for: resolvedProfile))&multi_data=1"
        let secondData = try await sendGet(ip: ip, query: secondQuery)
        let parsed: ParsedOverviewResult
        do {
            parsed = try parseOverviewUsingDecoder(data: secondData, expectedProfile: resolvedProfile)
        } catch TelemetryParser.ParseError.modelMismatch(let found) {
            evictCachedDeviceState(for: ip)
            throw RouterClientError.notF50Pro(found: found)
        } catch {
            throw RouterClientError.networkFailure(error.localizedDescription)
        }
        let updatedProfile = Self.makeUpdatedProfile(from: parsed, previous: resolvedProfile)
        cachedProfileByIP[ip] = updatedProfile
        cacheKnownVersions(ip: ip, wa: parsed.snapshot.firmwareVersion, cr: parsed.snapshot.crVersion)
        if Self.isMU3353Model(parsed.snapshot, profile: updatedProfile) {
            return try await maybeUnlockMU3353Overview(
                ip: ip,
                parsed: parsed,
                profile: updatedProfile,
                allowSessionAuth: allowSessionAuth,
                usedCookieHeader: usedCookieHeader
            )
        }
        return parsed
    }

    public func fetchDevicesAndAcl(
        ip: String,
        rawStations: [RawStationEntry],
        userIpAddr: String,
        localIdentity: LocalNetworkIdentity
    ) async throws -> (online: [ConnectedDevice], blocked: [BlockedDevice], acl: TelemetryParser.AclWireResponse) {
        if await shouldUseOpenWrt(ip: ip) {
            return try await openWrtClient.fetchDevices(host: openWrtHost(for: ip), localIdentity: localIdentity)
        }
        let isF40 = (cachedProfileByIP[ip]?.family == .f40RedCap)
        let isMU3353 = Self.isMU3353Profile(cachedProfileByIP[ip])
        var effectiveStations = rawStations

        let hData: Data?
        let aData: Data?
        if isF40 {
            // Sequential sub-queries with independent graceful degradation for single-threaded HTTP/1.0 embedded server
            hData = try await optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=hostNameList")
            aData = try await optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=queryDeviceAccessControlList")
        } else if isMU3353 && rawStations.isEmpty {
            // `MU3353` (`USE_NEW_NV: true`) always returns `"station_list": ""` when `multi_data=1` is passed;
            // `/js/service.js` (`b()` / `A()`) queries standalone `cmd=station_list` & `cmd=lan_station_list` without `multi_data=1`.
            if hasActiveReadSessionByIP[ip] != true,
               mu3353PostAuthTelemetryEmptyByIP[ip] != true,
               activeLatchedReadAuthMessage(for: ip) == nil {
                if let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty {
                    let genBeforeAuth = sessionGeneration
                    do {
                        _ = try await ensureAuthenticated(ip: ip)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
                        if genBeforeAuth == sessionGeneration {
                            recordReadAuthLatch(
                                for: ip,
                                error: authErr,
                                message: authErr.errorDescription ?? authErr.localizedDescription
                            )
                        }
                    } catch {}
                } else if credentials.wasReadDenied(for: ip) {
                    recordReadAuthLatch(for: ip, error: nil, message: Self.keychainAccessDeniedPrompt)
                }
            }
            async let hostTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=hostNameList")
            async let aclTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=queryDeviceAccessControlList")
            async let staTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=station_list")
            async let lanStaTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=lan_station_list")
            let (h, a, sData, lsData) = try await (hostTask, aclTask, staTask, lanStaTask)
            hData = h
            aData = a
            var seenMacs = Set<String>()
            var combined: [RawStationEntry] = []
            for blob in [sData, lsData] {
                guard let blob,
                      let wire = try? TelemetryParser.decodeOverviewWire(data: blob, decoder: jsonDecoder) else {
                    continue
                }
                for entry in wire.mergedStations() {
                    if let rawMac = entry.mac_addr?.trimmed,
                       let norm = MacAddressHelper.normalize(rawMac) {
                        if !seenMacs.insert(norm.wireLower).inserted {
                            continue
                        }
                    }
                    combined.append(entry)
                }
            }
            effectiveStations = combined
        } else {
            async let hostTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=hostNameList")
            async let aclTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=queryDeviceAccessControlList")
            (hData, aData) = try await (hostTask, aclTask)
        }

        let hostLookup = hData.map { TelemetryParser.parseHostNameLookup(data: $0, decoder: jsonDecoder) } ?? (exact: [:], lower: [:])
        let acl = aData.flatMap { try? jsonDecoder.decode(TelemetryParser.AclWireResponse.self, from: $0) }
            ?? TelemetryParser.AclWireResponse(aclMode: "0", hasCompleteFields: false)
        let blocked = TelemetryParser.parseBlacklistEntries(acl: acl, hostNameOverrides: hostLookup.lower)
        let activeBlockedMacs = acl.aclMode == "2" ? Set(blocked.map(\.wireMac)) : Set<String>()
        let online = TelemetryParser.parseConnectedDevices(
            stations: effectiveStations,
            hostNameOverrides: hostLookup.lower,
            exactHostNameOverrides: hostLookup.exact,
            userIpAddr: userIpAddr,
            localIPv4s: localIdentity.ipv4Addresses,
            localMacsLower: localIdentity.macAddressesLower
        ).filter { $0.isSelf || !activeBlockedMacs.contains($0.wireMac) }
        return (online, blocked, acl)
    }

    public func fetchSmsAndCapacity(ip: String, now: Date = Date()) async throws -> (items: [SmsItem], used: Int, total: Int) {
        if await shouldUseOpenWrt(ip: ip) {
            return try await openWrtClient.fetchSms(host: openWrtHost(for: ip))
        }
        let isMU3353 = Self.isMU3353Profile(cachedProfileByIP[ip])
        if isMU3353, redEncryptKeyByIP[ip] == nil,
           mu3353PostAuthTelemetryEmptyByIP[ip] != true,
           redEncryptNegotiationFailedByIP[ip] != true,
           activeLatchedReadAuthMessage(for: ip) == nil {
            if let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty {
                let genBeforeAuth = sessionGeneration
                do {
                    _ = try await ensureAuthenticated(ip: ip)
                    if genBeforeAuth == sessionGeneration && redEncryptKeyByIP[ip] == nil {
                        redEncryptNegotiationFailedByIP[ip] = true
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
                    if genBeforeAuth == sessionGeneration {
                        recordReadAuthLatch(
                            for: ip,
                            error: authErr,
                            message: authErr.errorDescription ?? authErr.localizedDescription
                        )
                    }
                } catch {}
            } else if credentials.wasReadDenied(for: ip) {
                recordReadAuthLatch(for: ip, error: nil, message: Self.keychainAccessDeniedPrompt)
            }
        }

        let smsQuery = "isTest=false&cmd=sms_data_total&page=0&data_per_page=500&mem_store=1&tags=10&order_by=order%20by%20id%20desc"
        let simSmsQuery = "isTest=false&cmd=sms_data_total&page=0&data_per_page=200&mem_store=0&tags=10&order_by=order%20by%20id%20desc"
        let isF40 = (cachedProfileByIP[ip]?.family == .f40RedCap)
        var lData: Data
        let cData: Data?
        if isF40 {
            lData = try await sendGet(ip: ip, query: smsQuery)
            cData = try await optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=sms_capacity_info")
        } else {
            async let listTask = sendGet(ip: ip, query: smsQuery)
            async let capTask = optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=sms_capacity_info")
            lData = try await listTask
            cData = try await capTask
        }

        let capDetails = cData.flatMap { TelemetryParser.parseSmsCapacityDetails(data: $0, decoder: jsonDecoder) }
        var simListData: Data? = nil
        if isMU3353, (capDetails?.simUsed ?? 0) > 0 {
            simListData = try await optionalGetPropagatingCancel(ip: ip, query: simSmsQuery)
        }

        var activeRedKey = redEncryptKeyByIP[ip]
        let cal = Calendar.autoupdatingCurrent
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let curDayKey = (comps.year ?? 1970) * 10_000 + (comps.month ?? 1) * 100 + (comps.day ?? 1)
        let tzOffset = cal.timeZone.secondsFromGMT(for: now)
        if let cached = cachedSmsResult,
           cached.ip == ip,
           cached.dayKey == curDayKey,
           cached.tzOffsetSeconds == tzOffset,
           cached.redEncryptKey == activeRedKey,
           cached.listData == lData,
           cached.simListData == simListData,
           cached.capData == cData {
            return (cached.items, cached.used, cached.total)
        }

        var parsedSms = TelemetryParser.parseSmsListWithStatus(
            data: lData,
            now: now,
            redEncryptKey: activeRedKey,
            decoder: jsonDecoder
        )
        var parsedSimSms: (items: [SmsItem], hadDecryptionFailure: Bool) = ([], false)
        if let sData = simListData {
            parsedSimSms = TelemetryParser.parseSmsListWithStatus(
                data: sData,
                now: now,
                redEncryptKey: activeRedKey,
                decoder: jsonDecoder
            )
        }
        // If `MU3353` session key rotated or timed out between overview and SMS fetch, re-negotiate once and retry
        if isMU3353, (parsedSms.hadDecryptionFailure || parsedSimSms.hadDecryptionFailure),
           mu3353PostAuthTelemetryEmptyByIP[ip] != true,
           redEncryptNegotiationFailedByIP[ip] != true,
           activeLatchedReadAuthMessage(for: ip) == nil {
            // Wait for any in-flight `sendSms` RED_ENCRYPT write on this IP to finish before inspecting/clearing the key.
            await withRedEncryptLock(ip: ip) {}
            var refreshedKey: Data? = nil
            if let currentKey = redEncryptKeyByIP[ip], currentKey != activeRedKey {
                refreshedKey = currentKey
            } else if let savedPwd = credentials.readPassword(for: ip), !savedPwd.isEmpty {
                let genBeforeRetry = sessionGeneration
                redEncryptKeyByIP.removeValue(forKey: ip)
                do {
                    _ = try await ensureAuthenticated(ip: ip)
                    if genBeforeRetry == sessionGeneration {
                        refreshedKey = redEncryptKeyByIP[ip]
                        if refreshedKey == nil {
                            redEncryptNegotiationFailedByIP[ip] = true
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let authErr as RouterClientError where Self.isNonFatalReadAuthError(authErr) {
                    if genBeforeRetry == sessionGeneration {
                        recordReadAuthLatch(
                            for: ip,
                            error: authErr,
                            message: authErr.errorDescription ?? authErr.localizedDescription
                        )
                    }
                } catch {}
            } else if credentials.wasReadDenied(for: ip) {
                recordReadAuthLatch(for: ip, error: nil, message: Self.keychainAccessDeniedPrompt)
            }

            if let refreshedKey {
                activeRedKey = refreshedKey
                if let retryList = try? await sendGet(ip: ip, query: smsQuery) {
                    lData = retryList
                }
                parsedSms = TelemetryParser.parseSmsListWithStatus(
                    data: lData,
                    now: now,
                    redEncryptKey: activeRedKey,
                    decoder: jsonDecoder
                )
                if simListData != nil {
                    simListData = try await optionalGetPropagatingCancel(ip: ip, query: simSmsQuery)
                    if let sData = simListData {
                        parsedSimSms = TelemetryParser.parseSmsListWithStatus(
                            data: sData,
                            now: now,
                            redEncryptKey: activeRedKey,
                            decoder: jsonDecoder
                        )
                    }
                }
                if parsedSms.hadDecryptionFailure || parsedSimSms.hadDecryptionFailure {
                    redEncryptNegotiationFailedByIP[ip] = true
                }
            }
        }

        var items = parsedSms.items
        if !parsedSimSms.items.isEmpty {
            var seenIds = Set(items.map(\.id))
            for simItem in parsedSimSms.items where seenIds.insert(simItem.id).inserted {
                items.append(simItem)
            }
            items.sort { a, b in
                if let ia = Int(a.id), let ib = Int(b.id), ia != ib {
                    return ia > ib
                }
                return a.id > b.id
            }
        }
        let totalCap = capDetails?.nvTotal ?? 150
        let reportedUsed = capDetails.map { $0.nvUsed + (isMU3353 ? $0.simUsed : 0) } ?? items.count
        let result = (items: items, used: max(reportedUsed, items.count), total: totalCap)
        cachedSmsResult = CachedSmsResult(
            ip: ip,
            listData: lData,
            simListData: simListData,
            capData: cData,
            redEncryptKey: activeRedKey,
            dayKey: curDayKey,
            tzOffsetSeconds: tzOffset,
            items: result.items,
            used: result.used,
            total: result.total
        )
        return result
    }

    private static func isDiagnosticValueEmpty(_ value: Any) -> Bool {
        if value is NSNull {
            return true
        }
        if let str = value as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let arr = value as? [Any] {
            return arr.isEmpty
        }
        if let dict = value as? [String: Any] {
            return dict.isEmpty
        }
        return false
    }

    private static func mergeDiagnosticJSON(_ incoming: [String: Any], into target: inout [String: Any]) {
        for (k, v) in incoming {
            if let existing = target[k] {
                if isDiagnosticValueEmpty(existing) && !isDiagnosticValueEmpty(v) {
                    target[k] = v
                }
            } else {
                target[k] = v
            }
        }
    }

    public func fetchRedactedDiagnosticJSON(ip: String) async throws -> String {
        if await shouldUseOpenWrt(ip: ip) {
            // Object/method names only — exactly what's needed to verify the
            // modem API mapping, with no device identifiers or SMS content.
            let api = try await openWrtClient.discoveredAPI(host: openWrtHost(for: ip))
            let payload: [String: Any] = [
                "backend": "openwrt-ubus",
                "modemObject": api.modemObject ?? "",
                "objects": api.methodsByObject,
                "deviceSources": await openWrtClient.deviceSourceDiagnostic(host: openWrtHost(for: ip))
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
            return String(decoding: data, as: UTF8.self)
        }
        let targetCmd: String = {
            if let cached = cachedProfileByIP[ip] {
                return cmdList(for: cached)
            }
            return TelemetryParser.t760GenericCmdList
        }()
        let mainData = try await sendGet(ip: ip, query: "isTest=false&cmd=\(targetCmd)&multi_data=1")
        var mergedData = mainData
        if var combined = (try? JSONSerialization.jsonObject(with: mainData)) as? [String: Any] {
            let allCandidates: [String] = [
                TelemetryParser.overviewCmdList,
                TelemetryParser.probeCmdList,
                TelemetryParser.diagnosticRadioTrafficCmdList,
                TelemetryParser.diagnosticSimExtraCmdList,
                TelemetryParser.t760GenericCmdList
            ]
            let supplementaryLists = Array(allCandidates.filter { $0 != targetCmd }.prefix(4))

            for extraCmd in supplementaryLists {
                if let extraData = try await optionalGetPropagatingCancel(ip: ip, query: "isTest=false&cmd=\(extraCmd)&multi_data=1"),
                   let extraObj = (try? JSONSerialization.jsonObject(with: extraData)) as? [String: Any] {
                    Self.mergeDiagnosticJSON(extraObj, into: &combined)
                }
            }

            if let combinedData = try? JSONSerialization.data(withJSONObject: combined) {
                mergedData = combinedData
            }
        }
        guard let redacted = TelemetryParser.redactDiagnosticPayload(data: mergedData) else {
            throw RouterClientError.networkFailure("无法解析设备诊断数据")
        }
        return redacted
    }

    // MARK: - Single-Flight Pre-Write Auth & AD Signing

    private struct PreAuthCheckResponse: Decodable {
        var model_name: FlexibleScalar?
        var device_market_name: FlexibleScalar?
        var wa_inner_version: FlexibleScalar?
        var cr_version: FlexibleScalar?
        var loginfo: FlexibleScalar?
        var login_lock_time: FlexibleScalar?
        var psw_fail_num_str: FlexibleScalar?
    }

    private struct NonceResponse: Decodable {
        var LD: FlexibleScalar?
        var RD: FlexibleScalar?
        var result: FlexibleScalar?
        var web_crt_get: FlexibleScalar?
        var wa_inner_version: FlexibleScalar?
        var cr_version: FlexibleScalar?
    }

    /// Verifies supported ZTE gateway BEFORE touching credentials; optionally tests/authenticates when password is provided.
    /// On F40 (`isLockedAwaitingReadPassword == true`), immediately re-fetches `fetchOverview` after explicit password login to return the unlocked snapshot!
    public func verifyGatewayAndOptionalAuth(
        ip: String,
        explicitPassword: String?,
        allowUnverifiedWrites: Bool = false
    ) async throws -> ParsedOverviewResult {
        clearReadAuthLatch(for: ip)
        // Auto mode verifies stock first (fetchOverview falls over to
        // OpenWrt on stock failure); only a previously resolved OpenWrt
        // gateway or explicit OpenWrt mode goes straight to ubus.
        if await shouldUseOpenWrt(ip: ip) {
            // Explicit password is verified by ubus login inside; the caller
            // saves it to Keychain only after this succeeds.
            return try await openWrtClient.verify(
                host: openWrtHost(for: ip),
                explicitPassword: explicitPassword
            )
        }
        let hasExplicit = !(explicitPassword ?? "").isEmpty
        let overview: ParsedOverviewResult
        do {
            overview = try await fetchOverview(ip: ip, allowSessionAuth: !hasExplicit)
        } catch {
            if backendMode == .auto, await detectOpenWrt(ip: ip) {
                return try await openWrtClient.verify(
                    host: openWrtHost(for: ip),
                    explicitPassword: explicitPassword
                )
            }
            throw error
        }
        if await shouldUseOpenWrt(ip: ip) {
            // fetchOverview fell over to OpenWrt; verify the password there.
            return try await openWrtClient.verify(
                host: openWrtHost(for: ip),
                explicitPassword: explicitPassword
            )
        }
        if let pwd = explicitPassword, !pwd.isEmpty {
            let genBeforeAuth = sessionGeneration
            _ = try await ensureAuthenticated(
                ip: ip,
                overridePassword: pwd,
                allowUnverifiedWrites: allowUnverifiedWrites
            )
            if genBeforeAuth == sessionGeneration {
                clearReadAuthLatch(for: ip)
                mu3353PostAuthTelemetryEmptyByIP.removeValue(forKey: ip)
            }
            if overview.snapshot.isLockedAwaitingReadPassword {
                return try await fetchOverview(ip: ip)
            }
            if Self.isMU3353PartialReadLocked(overview, profile: cachedProfileByIP[ip]),
               let profile = cachedProfileByIP[ip] {
                return try await fetchMU3353PostAuthOverview(
                    ip: ip,
                    profile: profile,
                    genBeforeAuth: genBeforeAuth
                )
            }
        }
        return overview
    }

    private func ensureAuthenticated(
        ip: String,
        overridePassword: String? = nil,
        allowUnverifiedWrites: Bool = false
    ) async throws -> (waVersion: String, crVersion: String, isMU3353: Bool) {
        if overridePassword == nil {
            if let inFlight = inFlightAuthTaskByIP[ip] {
                if let cached = cachedProfileByIP[ip],
                   cached.writeSupportTier == .unverifiedReadOnly,
                   !allowUnverifiedWrites {
                    throw RouterClientError.unverifiedModelWriteBlocked(cached.displayName)
                }
                return try await inFlight.value
            }
            while let barrier = activeAuthBarrierByIP[ip] {
                await barrier.value
                if let inFlight = inFlightAuthTaskByIP[ip] {
                    if let cached = cachedProfileByIP[ip],
                       cached.writeSupportTier == .unverifiedReadOnly,
                       !allowUnverifiedWrites {
                        throw RouterClientError.unverifiedModelWriteBlocked(cached.displayName)
                    }
                    return try await inFlight.value
                }
            }
        } else {
            // Explicit password verification (`overridePassword != nil`) strictly waits for any active `LD -> LOGIN`
            // on the same IP before acquiring its own single-use `LD` nonce!
            while let barrier = activeAuthBarrierByIP[ip] {
                await barrier.value
            }
        }

        let expectedGen = sessionGeneration
        let task = Task<(waVersion: String, crVersion: String, isMU3353: Bool), Error> {
            try await self.performEnsureAuthenticated(
                ip: ip,
                overridePassword: overridePassword,
                allowUnverifiedWrites: allowUnverifiedWrites,
                expectedGen: expectedGen
            )
        }
        let barrier = Task<Void, Never> {
            _ = try? await task.value
        }
        activeAuthBarrierByIP[ip] = barrier
        if overridePassword == nil {
            inFlightAuthTaskByIP[ip] = task
        }
        defer {
            if overridePassword == nil, inFlightAuthTaskByIP[ip] == task {
                inFlightAuthTaskByIP.removeValue(forKey: ip)
            }
            if activeAuthBarrierByIP[ip] == barrier {
                activeAuthBarrierByIP.removeValue(forKey: ip)
            }
        }
        return try await task.value
    }

    /// Escapes raw unescaped LF/CR/TAB control characters inside JSON string literals
    /// (defends against embedded C firmwares printing raw multi-line PEMs into `web_crt_get` JSON).
    private static func sanitizeUnescapedJsonControlChars(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count + 32)
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    out.append(byte)
                    escaped = false
                } else if byte == 0x5C { // '\\'
                    out.append(byte)
                    escaped = true
                } else if byte == 0x22 { // '"'
                    out.append(byte)
                    inString = false
                } else if byte == 0x0A { // '\n'
                    out.append(0x5C)
                    out.append(0x6E)
                } else if byte == 0x0D { // '\r'
                    out.append(0x5C)
                    out.append(0x72)
                } else if byte == 0x09 { // '\t'
                    out.append(0x5C)
                    out.append(0x74)
                } else if byte < 0x20 {
                    continue
                } else {
                    out.append(byte)
                }
            } else {
                if byte == 0x22 {
                    inString = true
                }
                out.append(byte)
            }
        }
        return out
    }

    private func decodeWebCrtResponse(from data: Data) -> NonceResponse? {
        // Always escape raw control chars inside JSON string literals BEFORE decoding `NonceResponse`,
        // because `FlexibleScalar` swallows per-field `String` decode errors into `""` without throwing at the top level!
        let prepared: Data = data.contains(where: { $0 < 0x20 })
            ? Self.sanitizeUnescapedJsonControlChars(data)
            : data
        return try? jsonDecoder.decode(NonceResponse.self, from: prepared)
    }

    private func refreshPostAuthVersionsIfNeeded(ip: String, wa: inout String, cr: inout String) async {
        if (wa.isEmpty || cr.isEmpty),
           let postVerData = try? await sendGet(
               ip: ip,
               query: "isTest=false&cmd=wa_inner_version,cr_version&multi_data=1",
               isWriteContext: true
           ),
           let postVer = try? jsonDecoder.decode(PreAuthCheckResponse.self, from: postVerData) {
            let refreshedWa = postVer.wa_inner_version?.trimmed ?? ""
            let refreshedCr = postVer.cr_version?.trimmed ?? ""
            if !refreshedWa.isEmpty { wa = refreshedWa }
            if !refreshedCr.isEmpty { cr = refreshedCr }
        }
        if wa.isEmpty, let cachedWa = lastKnownWaVersionByIP[ip], !cachedWa.isEmpty {
            wa = cachedWa
        }
        if cr.isEmpty, let cachedCr = lastKnownCrVersionByIP[ip], !cachedCr.isEmpty {
            cr = cachedCr
        }
        cacheKnownVersions(ip: ip, wa: wa, cr: cr)
    }

    private enum RedEncryptNegotiationResult {
        case success(Data)
        case failure(String)
    }

    /// Negotiates `MU3353` `IS_SUPPORT_RED_ENCRYPT` session AES-256-GCM key via `web_crt_get -> RSA PKCS#1 v1.5 -> web_http_enstr_set`.
    /// Returns the negotiated 32-byte AES key on success, or a secret-free diagnostic stage message on failure.
    /// Propagates `CancellationError` instead of swallowing task cancellation.
    @discardableResult
    private func negotiateRedEncryptKeyIfNeeded(
        ip: String,
        wa: inout String,
        cr: inout String,
        expectedGen: UInt64,
        holdingRedLock: Bool = false
    ) async throws -> RedEncryptNegotiationResult {
        var localWa = wa
        var localCr = cr
        let performNegotiation: () async throws -> RedEncryptNegotiationResult = {
            if expectedGen != self.sessionGeneration {
                return .failure("会话已重置")
            }
            if let existing = self.redEncryptKeyByIP[ip] {
                return .success(existing)
            }

            let crtData: Data
            do {
                crtData = try await self.sendGet(ip: ip, query: "isTest=false&cmd=web_crt_get", isWriteContext: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure("web_crt_get 请求失败")
            }
            guard let crtResp = self.decodeWebCrtResponse(from: crtData) else {
                return .failure("web_crt_get 响应解析失败")
            }
            let resultPem = crtResp.result?.trimmed ?? ""
            let fallbackPem = crtResp.web_crt_get?.trimmed ?? ""
            let crtPem = !resultPem.isEmpty ? resultPem : fallbackPem
            guard !crtPem.isEmpty else {
                return .failure("web_crt_get 未返回公钥")
            }
            if let crtWa = crtResp.wa_inner_version?.trimmed, !crtWa.isEmpty {
                localWa = crtWa
            }
            if let crtCr = crtResp.cr_version?.trimmed, !crtCr.isEmpty {
                localCr = crtCr
            }
            if localWa.isEmpty || localCr.isEmpty {
                await self.refreshPostAuthVersionsIfNeeded(ip: ip, wa: &localWa, cr: &localCr)
            } else {
                self.cacheKnownVersions(ip: ip, wa: localWa, cr: localCr)
            }
            guard !localWa.isEmpty else {
                return .failure("缺少固件版本号")
            }

            let (rawKey, lowerHex) = ZteCrypto.generateRedEncryptSessionKey()
            guard let webEnstr = ZteCrypto.rsaEncryptPKCS1Base64(plaintextUTF8: lowerHex, publicKeyPEM: crtPem) else {
                return .failure("RSA 公钥解析或加密失败")
            }
            let rdData: Data
            do {
                rdData = try await self.sendGet(ip: ip, query: "isTest=false&cmd=RD", isWriteContext: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure("获取 RD 签名参数失败")
            }
            guard let rdResp = try? self.jsonDecoder.decode(NonceResponse.self, from: rdData),
                  let rd = rdResp.RD?.trimmed, !rd.isEmpty else {
                return .failure("获取 RD 签名参数失败")
            }
            let ad = ZteCrypto.writeADSignature(waInnerVersion: localWa, crVersion: localCr, rd: rd)
            let setRespData: Data
            do {
                guard let (respData, _) = try await self.sendPost(ip: ip, pairs: [
                    ("isTest", "false"),
                    ("goformId", "web_http_enstr_set"),
                    ("web_enstr", webEnstr),
                    ("AD", ad)
                ]) else {
                    return .failure("web_http_enstr_set 请求失败")
                }
                setRespData = respData
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure("web_http_enstr_set 请求失败")
            }

            // Require a valid JSON object response (`{}` or `{"result":"0"|"success"|"true"|""}`); reject HTML pages or unknown failure codes.
            guard (try? JSONSerialization.jsonObject(with: setRespData)) is [String: Any] else {
                return .failure("web_http_enstr_set 响应格式异常")
            }
            let setResp = try? self.jsonDecoder.decode(NonceResponse.self, from: setRespData)
            let res = setResp?.result?.trimmed.lowercased() ?? ""
            let isAccepted = res.isEmpty || res == "0" || res == "success" || res == "true"
            if !isAccepted {
                return .failure("web_http_enstr_set 被设备拒绝 (\(res))")
            }
            guard expectedGen == self.sessionGeneration else {
                return .failure("会话已重置")
            }
            self.redEncryptKeyByIP[ip] = rawKey
            self.redEncryptNegotiationFailedByIP.removeValue(forKey: ip)
            return .success(rawKey)
        }

        let outcome: RedEncryptNegotiationResult
        if holdingRedLock {
            outcome = try await performNegotiation()
        } else {
            outcome = try await withRedEncryptLock(ip: ip) {
                try await performNegotiation()
            }
        }
        wa = localWa
        cr = localCr
        return outcome
    }

    private static func isAccountLockedOut(lockSeconds: Int, rawRemainingAttempts: String) -> Bool {
        let trimmed = rawRemainingAttempts.trimmingCharacters(in: .whitespacesAndNewlines)
        if let remInt = Int(trimmed) {
            // ZTE `/js/login.js`: account is locked ONLY when remaining attempts reach 0 (`loginCount == MAX_LOGIN_COUNT && leftSeconds != -1`).
            // On `MU3353`, `login_lock_time` runs a 300s countdown even while `psw_fail_num_str` is "5".."1"!
            return remInt <= 0 && lockSeconds != -1
        }
        // Legacy fallback when firmware omits `psw_fail_num_str`
        return lockSeconds > 0
    }

    private func performEnsureAuthenticated(
        ip: String,
        overridePassword: String?,
        allowUnverifiedWrites: Bool,
        expectedGen: UInt64
    ) async throws -> (waVersion: String, crVersion: String, isMU3353: Bool) {
        let preData = try await sendGet(
            ip: ip,
            query: "isTest=false&cmd=model_name,device_market_name,wa_inner_version,cr_version,loginfo,login_lock_time,psw_fail_num_str&multi_data=1",
            isWriteContext: true
        )
        let preWire: TelemetryParser.OverviewWirePayload
        do {
            preWire = try TelemetryParser.decodeOverviewWire(data: preData, decoder: jsonDecoder)
        } catch {
            throw RouterClientError.networkFailure("无法解析鉴权状态")
        }

        let profile: ZteDeviceProfile
        do {
            profile = try TelemetryParser.identifyProfile(
                from: preWire,
                allowAuthSubset: true,
                fallbackProfile: cachedProfileByIP[ip]
            )
        } catch TelemetryParser.ParseError.modelMismatch(let found) {
            throw RouterClientError.notF50Pro(found: found)
        } catch {
            throw RouterClientError.networkFailure("无法解析鉴权状态")
        }

        // Note: Do NOT populate `cachedProfileByIP[ip]` from `preData` (`allowAuthSubset` lacks `dual_sim_support`/`sim_slot`/`is_support_esim_*`!).
        // `fetchOverview` exclusively populates `cachedProfileByIP[ip]` with full capability discovery.

        if profile.writeSupportTier == .unverifiedReadOnly && !allowUnverifiedWrites {
            throw RouterClientError.unverifiedModelWriteBlocked(profile.displayName)
        }

        var wa = preWire.string("wa_inner_version")
        var cr = preWire.string("cr_version")
        cacheKnownVersions(ip: ip, wa: wa, cr: cr)
        let isMU3353 = Self.isMU3353Profile(profile) || preWire.string("model_name").uppercased() == "MU3353" || wa.uppercased().contains("MU3353")

        // If already logged in on this session cookie and no explicit password test was requested, reuse session!
        if overridePassword == nil, preWire.string("loginfo").lowercased() == "ok" {
            if (profile.family == .f40RedCap || isMU3353), expectedGen == sessionGeneration {
                hasActiveReadSessionByIP[ip] = true
            }
            if wa.isEmpty || cr.isEmpty {
                await refreshPostAuthVersionsIfNeeded(ip: ip, wa: &wa, cr: &cr)
            }
            if isMU3353 && redEncryptKeyByIP[ip] == nil {
                _ = try await negotiateRedEncryptKeyIfNeeded(ip: ip, wa: &wa, cr: &cr, expectedGen: expectedGen)
            }
            return (wa, cr, isMU3353)
        }

        guard let password = overridePassword ?? credentials.readPassword(for: ip), !password.isEmpty else {
            if overridePassword == nil && credentials.wasReadDenied(for: ip) {
                throw RouterClientError.writeRejected(Self.keychainAccessDeniedPrompt)
            }
            throw RouterClientError.missingPassword
        }

        let pwdDigest = ZteCrypto.sha256UpperHex(password)
        if rejectedPasswordDigestByIP[ip] == pwdDigest {
            throw RouterClientError.badPasswordRepeated
        }

        let lockSec = preWire.scalar("login_lock_time")?.intValue ?? 0
        let rawRemAttempts = preWire.scalar("psw_fail_num_str")?.trimmed ?? ""
        if Self.isAccountLockedOut(lockSeconds: lockSec, rawRemainingAttempts: rawRemAttempts) {
            throw RouterClientError.lockedOut(seconds: max(lockSec, 60))
        }

        let ldData = try await sendGet(ip: ip, query: "isTest=false&cmd=LD", isWriteContext: true)
        guard let ldResp = try? jsonDecoder.decode(NonceResponse.self, from: ldData),
              let ld = ldResp.LD?.trimmed, !ld.isEmpty else {
            throw RouterClientError.missingNonce
        }

        let digest = ZteCrypto.loginPasswordDigest(password: password, ld: ld)
        guard let (loginData, loginHttpResp) = try await sendPost(ip: ip, pairs: [
            ("isTest", "false"),
            ("goformId", "LOGIN"),
            ("password", digest)
        ]) else {
            throw RouterClientError.loginFailed
        }
        let loginResp = try? jsonDecoder.decode(NonceResponse.self, from: loginData)
        let res = loginResp?.result?.trimmed ?? ""

        switch res {
        case "0", "4":
            rejectedPasswordDigestByIP.removeValue(forKey: ip)
            if expectedGen == sessionGeneration {
                latchedReadAuthErrorByIP.removeValue(forKey: ip)
                lockedOutUntilByIP.removeValue(forKey: ip)
                redEncryptKeyByIP.removeValue(forKey: ip)
                redEncryptNegotiationFailedByIP.removeValue(forKey: ip)
                if let zsidn = Self.extractZsidnCookie(from: loginHttpResp) {
                    sessionCookieHeaderByIP[ip] = zsidn
                }
                if profile.family == .f40RedCap || isMU3353 {
                    hasActiveReadSessionByIP[ip] = true
                }
            }
            if wa.isEmpty || cr.isEmpty {
                await refreshPostAuthVersionsIfNeeded(ip: ip, wa: &wa, cr: &cr)
            }
            if isMU3353 {
                _ = try await negotiateRedEncryptKeyIfNeeded(ip: ip, wa: &wa, cr: &cr, expectedGen: expectedGen)
            }
            return (wa, cr, isMU3353)
        case "3":
            rejectedPasswordDigestByIP[ip] = pwdDigest
            if let postFailData = try? await sendGet(
                ip: ip,
                query: "isTest=false&cmd=psw_fail_num_str,login_lock_time&multi_data=1",
                isWriteContext: true
            ),
            let postFail = try? jsonDecoder.decode(PreAuthCheckResponse.self, from: postFailData) {
                let updatedLockSec = postFail.login_lock_time?.intValue ?? 0
                let rem = postFail.psw_fail_num_str?.trimmed ?? ""
                if Self.isAccountLockedOut(lockSeconds: updatedLockSec, rawRemainingAttempts: rem) {
                    throw RouterClientError.lockedOut(seconds: max(updatedLockSec, 60))
                }
                throw RouterClientError.badPassword(remainingAttempts: Int(rem))
            }
            throw RouterClientError.badPassword(remainingAttempts: nil)
        case "2":
            throw RouterClientError.duplicateUser
        case "5":
            throw RouterClientError.lcdBusy
        default:
            throw RouterClientError.loginFailed
        }
    }

    private func executeSignedWrite(
        ip: String,
        pairs: [(String, String)],
        allowUnverifiedWrites: Bool = false,
        tolerateDisconnectReset: Bool = false,
        preAuth: (waVersion: String, crVersion: String)? = nil
    ) async throws {
        let (wa, cr): (String, String)
        if let preAuth {
            (wa, cr) = preAuth
        } else {
            let authed = try await ensureAuthenticated(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
            (wa, cr) = (authed.waVersion, authed.crVersion)
        }
        guard !wa.isEmpty else {
            throw RouterClientError.missingNonce
        }
        let rdData = try await sendGet(ip: ip, query: "isTest=false&cmd=RD", isWriteContext: true)
        guard let rdResp = try? jsonDecoder.decode(NonceResponse.self, from: rdData),
              let rd = rdResp.RD?.trimmed, !rd.isEmpty else {
            throw RouterClientError.missingNonce
        }

        let ad = ZteCrypto.writeADSignature(waInnerVersion: wa, crVersion: cr, rd: rd)
        var signedPairs = pairs
        signedPairs.append(("AD", ad))

        guard let (respData, _) = try await sendPost(
            ip: ip,
            pairs: signedPairs,
            tolerateDisconnectReset: tolerateDisconnectReset
        ) else {
            return
        }
        let parsed = try? jsonDecoder.decode(NonceResponse.self, from: respData)
        let result = parsed?.result?.trimmed.lowercased() ?? ""
        if result != "success" && result != "0" && result != "true" {
            throw RouterClientError.writeRejected("设备拒绝了该操作 (\(result.isEmpty ? "unknown" : result))")
        }
    }

    // MARK: - Write Operations

    public func renameDevice(
        ip: String,
        wireMac: String,
        rawWireMac: String? = nil,
        newName: String,
        allowUnverifiedWrites: Bool = false
    ) async throws {
        if await shouldUseOpenWrt(ip: ip) {
            throw RouterClientError.writeRejected("OpenWrt 后端暂不支持设备改名，请在 LuCI 面板操作")
        }
        let validatedName: String
        switch DeviceNameValidator.validate(newName) {
        case .success(let v): validatedName = v
        case .failure(let err): throw RouterClientError.writeRejected(err.localizedDescription)
        }
        guard let norm = MacAddressHelper.normalize(wireMac) else {
            throw RouterClientError.writeRejected("无效的设备 MAC 地址")
        }
        // Preserve `station_list` original MAC casing when supplied (`MU3353` Web UI compares `hostNameList.mac == station.mac_addr` case-sensitively);
        // fall back to lowercase for legacy direct callers and `MU3356` lowercase `station_list`.
        let effectiveMac: String = {
            if let rawWireMac,
               let preserved = MacAddressHelper.normalizePreservingCase(rawWireMac),
               preserved.lowercased() == norm.wireLower {
                return preserved
            }
            return norm.wireLower
        }()
        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "EDIT_HOSTNAME"),
                ("mac", effectiveMac),
                ("hostname", validatedName)
            ],
            allowUnverifiedWrites: allowUnverifiedWrites
        )
    }

    private func fetchAclBeforeWrite(
        ip: String,
        allowUnverifiedWrites: Bool
    ) async throws -> (acl: TelemetryParser.AclWireResponse, preAuth: (waVersion: String, crVersion: String)?) {
        // On session-authenticated read models (F40 RedCap & MU3353), ensure valid session before pre-reading ACL;
        // unauthenticated T760 models keep 0-LOGIN ACL pre-check unchanged.
        var preAuth: (waVersion: String, crVersion: String)?
        if cachedProfileByIP[ip]?.requiresAuthForRead == true || Self.isMU3353Profile(cachedProfileByIP[ip]) {
            let authed = try await ensureAuthenticated(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
            preAuth = (authed.waVersion, authed.crVersion)
        }

        // Pre-fetch fresh ACL right before write; on cold cache only probe model read-only before deciding whether auth is needed.
        var aclData = try await sendGet(ip: ip, query: "isTest=false&cmd=queryDeviceAccessControlList", isWriteContext: true)
        var decodedAcl = try? jsonDecoder.decode(TelemetryParser.AclWireResponse.self, from: aclData)
        if preAuth == nil,
           cachedProfileByIP[ip] == nil,
           (decodedAcl == nil || decodedAcl?.hasCompleteFields != true) {
            if let probeData = try? await sendGet(
                ip: ip,
                query: "isTest=false&cmd=model_name,device_market_name,wa_inner_version,cr_version&multi_data=1",
                isWriteContext: true
            ),
            let probeWire = try? TelemetryParser.decodeOverviewWire(data: probeData, decoder: jsonDecoder),
            let probed = try? TelemetryParser.identifyProfile(from: probeWire, allowAuthSubset: true) {
                let isProbeMU3353 = Self.isMU3353Profile(probed)
                    || probeWire.string("model_name").uppercased() == "MU3353"
                    || probeWire.string("wa_inner_version").uppercased().contains("MU3353")
                if probed.requiresAuthForRead || isProbeMU3353 {
                    let authed = try await ensureAuthenticated(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
                    preAuth = (authed.waVersion, authed.crVersion)
                    aclData = try await sendGet(ip: ip, query: "isTest=false&cmd=queryDeviceAccessControlList", isWriteContext: true)
                    decodedAcl = try? jsonDecoder.decode(TelemetryParser.AclWireResponse.self, from: aclData)
                }
            }
        }
        guard let acl = decodedAcl,
              acl.hasCompleteFields,
              ["0", "1", "2"].contains(acl.aclMode) else {
            throw RouterClientError.networkFailure("无法读取完整的访问控制列表，已中止修改")
        }
        return (acl, preAuth)
    }

    public func blockDevice(
        ip: String,
        device: ConnectedDevice,
        userIpAddr: String,
        localIdentity: LocalNetworkIdentity,
        allowUnverifiedWrites: Bool = false
    ) async throws {
        if await shouldUseOpenWrt(ip: ip) {
            throw RouterClientError.writeRejected("OpenWrt 后端暂不支持拉黑设备，请在 LuCI 面板操作")
        }
        guard let norm = MacAddressHelper.normalize(device.wireMac) else {
            throw RouterClientError.writeRejected("无效的设备 MAC 地址")
        }
        // Defense-in-depth self-lockout check inside core service
        if device.isSelf
            || localIdentity.macAddressesLower.contains(norm.wireLower)
            || (!device.ip.isEmpty && localIdentity.ipv4Addresses.contains(device.ip))
            || (!userIpAddr.isEmpty && device.ip == userIpAddr) {
            throw RouterClientError.selfBlockForbidden
        }

        let (acl, preAuth) = try await fetchAclBeforeWrite(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
        if acl.aclMode == "1" {
            throw RouterClientError.whitelistModeActive
        }

        var pairs = parsePairedAcl(macList: acl.blackMacList, nameList: acl.blackNameList)
        let safeName = DeviceNameValidator.sanitizeForBlacklist(device.name)

        if let existingIdx = pairs.firstIndex(where: { $0.mac.lowercased() == norm.wireLower }) {
            pairs[existingIdx] = (norm.wireLower, safeName)
        } else {
            if pairs.count >= 32 {
                throw RouterClientError.blacklistFull
            }
            pairs.append((norm.wireLower, safeName))
        }

        let newMacStr = pairs.isEmpty ? "" : pairs.map { $0.mac.lowercased() }.joined(separator: ";") + ";"
        let newNameStr = pairs.isEmpty ? "" : pairs.map { $0.name }.joined(separator: ";") + ";"
        let switchingFromOff = (acl.aclMode == "0")

        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "setDeviceAccessControlList"),
                ("AclMode", "2"),
                ("WhiteMacList", acl.whiteMacList),
                ("WhiteNameList", acl.whiteNameList),
                ("BlackMacList", newMacStr),
                ("BlackNameList", newNameStr)
            ],
            allowUnverifiedWrites: allowUnverifiedWrites,
            tolerateDisconnectReset: switchingFromOff,
            preAuth: preAuth
        )
    }

    public func unblockDevice(
        ip: String,
        wireMac: String,
        allowUnverifiedWrites: Bool = false
    ) async throws {
        if await shouldUseOpenWrt(ip: ip) {
            throw RouterClientError.writeRejected("OpenWrt 后端暂不支持解除拉黑，请在 LuCI 面板操作")
        }
        guard let norm = MacAddressHelper.normalize(wireMac) else {
            throw RouterClientError.writeRejected("无效的设备 MAC 地址")
        }
        let (acl, preAuth) = try await fetchAclBeforeWrite(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
        if acl.aclMode == "1" {
            throw RouterClientError.whitelistModeActive
        }

        var pairs = parsePairedAcl(macList: acl.blackMacList, nameList: acl.blackNameList)
        pairs.removeAll { $0.mac.lowercased() == norm.wireLower }

        // CRITICAL: Keep `AclMode = "2"` even when emptying the last blocked device so hostapd never reloads!
        let newMacStr = pairs.isEmpty ? "" : pairs.map { $0.mac.lowercased() }.joined(separator: ";") + ";"
        let newNameStr = pairs.isEmpty ? "" : pairs.map { $0.name }.joined(separator: ";") + ";"

        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "setDeviceAccessControlList"),
                ("AclMode", "2"),
                ("WhiteMacList", acl.whiteMacList),
                ("WhiteNameList", acl.whiteNameList),
                ("BlackMacList", newMacStr),
                ("BlackNameList", newNameStr)
            ],
            allowUnverifiedWrites: allowUnverifiedWrites,
            preAuth: preAuth
        )
    }

    private func parsePairedAcl(macList: String, nameList: String) -> [(mac: String, name: String)] {
        guard !macList.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var macs = macList.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        if macs.last?.isEmpty == true { macs.removeLast() }
        let names = nameList.split(separator: ";", omittingEmptySubsequences: false).map(String.init)

        var seen = Set<String>()
        var out: [(String, String)] = []
        out.reserveCapacity(macs.count)
        for (i, m) in macs.enumerated() {
            guard let norm = MacAddressHelper.normalize(m), !seen.contains(norm.wireLower) else {
                continue
            }
            seen.insert(norm.wireLower)
            let rawName = i < names.count ? names[i] : ""
            out.append((norm.wireLower, DeviceNameValidator.sanitizeForBlacklist(rawName)))
        }
        return out
    }

    public func markSmsRead(
        ip: String,
        id: String,
        allowUnverifiedWrites: Bool = false
    ) async throws {
        try await markSmsReadBatch(ip: ip, ids: [id], allowUnverifiedWrites: allowUnverifiedWrites)
    }

    public func markSmsReadBatch(
        ip: String,
        ids: [String],
        allowUnverifiedWrites: Bool = false
    ) async throws {
        var seen = Set<String>()
        var cleanIds: [String] = []
        cleanIds.reserveCapacity(ids.count)
        for raw in ids {
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "; \t\r\n"))
            if !cleaned.isEmpty, !seen.contains(cleaned) {
                seen.insert(cleaned)
                cleanIds.append(cleaned)
            }
        }
        guard !cleanIds.isEmpty else { return }
        if await shouldUseOpenWrt(ip: ip) {
            try await openWrtClient.markSmsRead(
                host: openWrtHost(for: ip), ids: cleanIds,
                allowUnverifiedWrites: allowUnverifiedWrites
            )
            return
        }
        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "SET_MSG_READ"),
                ("msg_id", cleanIds.joined(separator: ";") + ";"),
                ("tag", "0")
            ],
            allowUnverifiedWrites: allowUnverifiedWrites
        )
    }

    public func deleteSms(
        ip: String,
        id: String,
        allowUnverifiedWrites: Bool = false
    ) async throws {
        try await deleteSmsBatch(ip: ip, ids: [id], allowUnverifiedWrites: allowUnverifiedWrites)
    }

    public func deleteSmsBatch(
        ip: String,
        ids: [String],
        allowUnverifiedWrites: Bool = false
    ) async throws {
        var seen = Set<String>()
        var cleanIds: [String] = []
        cleanIds.reserveCapacity(ids.count)
        for raw in ids {
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "; \t\r\n"))
            if !cleaned.isEmpty, !seen.contains(cleaned) {
                seen.insert(cleaned)
                cleanIds.append(cleaned)
            }
        }
        guard !cleanIds.isEmpty else { return }
        if await shouldUseOpenWrt(ip: ip) {
            try await openWrtClient.deleteSms(
                host: openWrtHost(for: ip), ids: cleanIds,
                allowUnverifiedWrites: allowUnverifiedWrites
            )
            return
        }
        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "DELETE_SMS"),
                ("msg_id", cleanIds.joined(separator: ";") + ";"),
                ("notCallback", "true")
            ],
            allowUnverifiedWrites: allowUnverifiedWrites
        )
        let timeoutSec: TimeInterval = cleanIds.count > 20 ? 30 : 15
        try await pollSmsCommandStatus(ip: ip, smsCmd: 6, maxSeconds: timeoutSec)
    }

    public func sendSms(
        ip: String,
        recipient: String,
        body: String,
        activeSim: SimCardOption?,
        scheme: SimSlotScheme = .f50ProDualPhysicalAndEsim,
        smsUsed: Int,
        smsTotal: Int,
        allowUnverifiedWrites: Bool = false,
        now: Date = Date()
    ) async throws {
        if await shouldUseOpenWrt(ip: ip) {
            try await openWrtClient.sendSms(
                host: openWrtHost(for: ip),
                recipient: recipient,
                body: body,
                activeSim: activeSim,
                allowUnverifiedWrites: allowUnverifiedWrites
            )
            return
        }
        let effectiveSim: SimCardOption? = (scheme == .singlePhysical) ? (activeSim ?? .sim1) : activeSim
        if let sim = effectiveSim, sim.isBuiltInESIM(for: scheme) {
            throw RouterClientError.esimSmsDisabled
        }
        let cleanTo = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SmsComposerHelper.isValidRecipient(cleanTo) else {
            throw RouterClientError.invalidRecipient
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RouterClientError.smsBodyInvalid("短信内容不能为空")
        }
        let counter = SmsComposerHelper.counterInfo(for: body)
        guard !counter.isOverLimit else {
            throw RouterClientError.smsBodyInvalid("短信内容超出 5 条长短信上限（最多 335 字符）")
        }
        if smsTotal > 0 && smsUsed >= smsTotal {
            throw RouterClientError.smsCapacityFull
        }

        let authed = try await ensureAuthenticated(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)
        var wa = authed.waVersion
        var cr = authed.crVersion
        let hexBody = SmsComposerHelper.encodeUnicodeHex(body)
        let smsTime = ZteDateFormatter.makeSendSmsTimeString(date: now)

        if authed.isMU3353 {
            try await withRedEncryptLock(ip: ip) {
                let redKey: Data
                if let existing = redEncryptKeyByIP[ip] {
                    redKey = existing
                } else {
                    let gen = sessionGeneration
                    switch try await negotiateRedEncryptKeyIfNeeded(
                        ip: ip,
                        wa: &wa,
                        cr: &cr,
                        expectedGen: gen,
                        holdingRedLock: true
                    ) {
                    case .success(let negotiated):
                        redKey = negotiated
                    case .failure(let reason):
                        // NEVER silently fall back to sending plaintext `Number`/`MessageBody` on `MU3353` (`IS_SUPPORT_RED_ENCRYPT: true`)
                        throw RouterClientError.writeRejected("短信加密通道协商失败：\(reason)")
                    }
                }
                guard let encNum = ZteCrypto.aes256GcmRedEncrypt(cleanTo, key: redKey),
                      let encMsg = ZteCrypto.aes256GcmRedEncrypt(hexBody, key: redKey) else {
                    throw RouterClientError.missingNonce
                }
                let pairs: [(String, String)] = [
                    ("isTest", "false"),
                    ("goformId", "SEND_SMS"),
                    ("notCallback", "true"),
                    ("Number", encNum),
                    ("sms_time", smsTime),
                    ("MessageBody", encMsg),
                    ("ID", "-1"),
                    ("encode_type", "UNICODE")
                ]
                do {
                    try await executeSignedWrite(
                        ip: ip,
                        pairs: pairs,
                        allowUnverifiedWrites: allowUnverifiedWrites,
                        preAuth: (wa, cr)
                    )
                } catch let err as RouterClientError {
                    if case .writeRejected = err {
                        // Evict possibly stale/rotated RED_ENCRYPT key so the next manual retry re-negotiates cleanly (never auto-retry non-idempotent POST).
                        redEncryptKeyByIP.removeValue(forKey: ip)
                    }
                    throw err
                }
            }
        } else {
            var pairs: [(String, String)] = [
                ("isTest", "false"),
                ("goformId", "SEND_SMS"),
                ("notCallback", "true"),
                ("Number", cleanTo),
                ("sms_time", smsTime),
                ("MessageBody", hexBody),
                ("ID", "-1"),
                ("encode_type", "UNICODE")
            ]
            // Single-SIM `.singlePhysical` or firmwares omitting `sim_slot` omit `sim_slot`;
            // other multi-SIM schemes pass the mapped wire slot value (`11`/`12` or `0`/`1`).
            if let wireSlot = effectiveSim?.wireSlotValue(for: scheme) {
                pairs.append(("sim_slot", wireSlot))
            }
            try await executeSignedWrite(
                ip: ip,
                pairs: pairs,
                allowUnverifiedWrites: allowUnverifiedWrites,
                preAuth: (wa, cr)
            )
        }
        try await pollSmsCommandStatus(ip: ip, smsCmd: 4, maxSeconds: 35)
    }

    private struct SmsCmdStatusWire: Decodable {
        var sms_cmd_status_result: FlexibleScalar?
    }

    private func pollSmsCommandStatus(ip: String, smsCmd: Int, maxSeconds: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(maxSeconds)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: pollSleepNs)
            if let data = try? await sendGet(ip: ip, query: "isTest=false&cmd=sms_cmd_status_info&sms_cmd=\(smsCmd)", isWriteContext: true),
               let parsed = try? jsonDecoder.decode(SmsCmdStatusWire.self, from: data) {
                let status = parsed.sms_cmd_status_result?.trimmed ?? ""
                if status == "3" {
                    return
                }
                if status == "2" {
                    throw RouterClientError.writeRejected(smsCmd == 4 ? "短信发送失败" : "短信删除失败")
                }
            }
        }
        throw RouterClientError.operationTimedOut
    }

    private struct SimSwitchPollWire: Decodable {
        var switch_sim_result: FlexibleScalar?
        var is_sim_switching: FlexibleScalar?
        var mc_modem_main_state: FlexibleScalar?
        var modem_main_state: FlexibleScalar?
        var sim_slot: FlexibleScalar?
        var simcard_active_slot_temp_web: FlexibleScalar?
    }

    public func switchSim(
        ip: String,
        target: SimCardOption,
        scheme: SimSlotScheme = .f50ProDualPhysicalAndEsim,
        allowUnverifiedWrites: Bool = false,
        maxSeconds: TimeInterval = 45
    ) async throws {
        if await shouldUseOpenWrt(ip: ip) {
            try await openWrtClient.switchSim(
                host: openWrtHost(for: ip),
                target: target,
                allowUnverifiedWrites: allowUnverifiedWrites
            )
            return
        }
        guard let expectedWireSlot = target.wireSlotValue(for: scheme) else {
            throw RouterClientError.writeRejected("当前单卡机型不支持切换卡槽")
        }
        let authed = try await ensureAuthenticated(ip: ip, allowUnverifiedWrites: allowUnverifiedWrites)

        if authed.isMU3353 {
            let expectedCardIndex = target.activeSlotTempWebCardIndex
            try await executeSignedWrite(
                ip: ip,
                pairs: [
                    ("isTest", "false"),
                    ("goformId", "SIM_SWITCH_SIMCARD"),
                    ("card_index", expectedCardIndex),
                    ("notCallback", "true")
                ],
                allowUnverifiedWrites: allowUnverifiedWrites,
                preAuth: (authed.waVersion, authed.crVersion)
            )

            let switchDeadline = Date().addingTimeInterval(maxSeconds)
            var muxSucceeded = false
            while Date() < switchDeadline {
                try await Task.sleep(nanoseconds: pollSleepNs)
                guard let data = try? await sendGet(ip: ip, query: "isTest=false&cmd=is_sim_switching", isWriteContext: true),
                      let wire = try? jsonDecoder.decode(SimSwitchPollWire.self, from: data) else {
                    continue
                }
                let switching = wire.is_sim_switching?.trimmed ?? ""
                if switching.isEmpty || switching == "0" {
                    muxSucceeded = true
                    break
                }
            }
            guard muxSucceeded else {
                throw RouterClientError.operationTimedOut
            }

            let modemDeadline = Date().addingTimeInterval(min(20, maxSeconds))
            let emptyStates: Set<String> = ["modem_sim_undetected", "modem_undetected", "modem_sim_destroy"]
            let lockedStates: Set<String> = ["modem_waitpin", "modem_waitpuk", "modem_imsi_waitnck"]
            var consecutiveEmptyHits = 0

            while Date() < modemDeadline {
                try await Task.sleep(nanoseconds: pollSleepNs)
                guard let data = try? await sendGet(
                    ip: ip,
                    query: "isTest=false&cmd=mc_modem_main_state,simcard_active_slot_temp_web,modem_main_state&multi_data=1",
                    isWriteContext: true
                ),
                let wire = try? jsonDecoder.decode(SimSwitchPollWire.self, from: data) else {
                    consecutiveEmptyHits = 0
                    continue
                }
                if let slot = wire.simcard_active_slot_temp_web?.trimmed, !slot.isEmpty, slot != expectedCardIndex {
                    consecutiveEmptyHits = 0
                    continue
                }
                let mcState = wire.mc_modem_main_state?.trimmed ?? ""
                let st = (!mcState.isEmpty ? mcState : (wire.modem_main_state?.trimmed ?? "")).lowercased()
                if st == "modem_init_complete" {
                    return
                }
                if emptyStates.contains(st) {
                    consecutiveEmptyHits += 1
                    if consecutiveEmptyHits >= 2 {
                        throw RouterClientError.simSlotEmpty
                    }
                    continue
                }
                consecutiveEmptyHits = 0
                if lockedStates.contains(st) {
                    throw RouterClientError.simPinRequired
                }
            }
            throw RouterClientError.operationTimedOut
        }

        try await executeSignedWrite(
            ip: ip,
            pairs: [
                ("isTest", "false"),
                ("goformId", "SET_SIM_SLOT"),
                ("sim_slot", expectedWireSlot),
                ("notCallback", "true")
            ],
            allowUnverifiedWrites: allowUnverifiedWrites,
            preAuth: (authed.waVersion, authed.crVersion)
        )

        let switchDeadline = Date().addingTimeInterval(maxSeconds)
        var muxSucceeded = false

        while Date() < switchDeadline {
            try await Task.sleep(nanoseconds: pollSleepNs)
            // Tolerate transient socket drops while modem switches
            guard let data = try? await sendGet(ip: ip, query: "isTest=false&cmd=switch_sim_result", isWriteContext: true),
                  let wire = try? jsonDecoder.decode(SimSwitchPollWire.self, from: data) else {
                continue
            }
            let res = wire.switch_sim_result?.trimmed ?? ""
            if res == "0" {
                muxSucceeded = true
                break
            } else if res == "2" {
                throw RouterClientError.writeRejected("切卡指令执行失败")
            }
        }

        guard muxSucceeded else {
            throw RouterClientError.operationTimedOut
        }

        // Verify post-mux modem state (empty SIM or PIN-locked SIM still returns `switch_sim_result == "0"`)
        let modemDeadline = Date().addingTimeInterval(min(20, maxSeconds))
        let emptyStates: Set<String> = ["modem_sim_undetected", "modem_undetected", "modem_sim_destroy"]
        let lockedStates: Set<String> = ["modem_waitpin", "modem_waitpuk", "modem_imsi_waitnck"]
        var consecutiveEmptyHits = 0

        while Date() < modemDeadline {
            try await Task.sleep(nanoseconds: pollSleepNs)
            guard let data = try? await sendGet(ip: ip, query: "isTest=false&cmd=mc_modem_main_state,sim_slot,modem_main_state&multi_data=1", isWriteContext: true),
                  let wire = try? jsonDecoder.decode(SimSwitchPollWire.self, from: data) else {
                consecutiveEmptyHits = 0
                continue
            }
            if let slot = wire.sim_slot?.trimmed, !slot.isEmpty, slot != expectedWireSlot {
                consecutiveEmptyHits = 0
                continue
            }
            let mcState = wire.mc_modem_main_state?.trimmed ?? ""
            let st = (!mcState.isEmpty ? mcState : (wire.modem_main_state?.trimmed ?? "")).lowercased()
            if st == "modem_init_complete" {
                return
            }
            if emptyStates.contains(st) {
                consecutiveEmptyHits += 1
                if consecutiveEmptyHits >= 2 {
                    throw RouterClientError.simSlotEmpty
                }
                continue
            }
            consecutiveEmptyHits = 0
            if lockedStates.contains(st) {
                throw RouterClientError.simPinRequired
            }
        }
        throw RouterClientError.operationTimedOut
    }
}
