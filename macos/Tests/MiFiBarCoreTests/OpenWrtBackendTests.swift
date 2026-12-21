import Foundation
import Testing
@testable import MiFiBarCore

@Suite("OpenWrt Backend Discovery & Parsing")
struct OpenWrtBackendTests {

    @Test("Discovery picks modem object and maps sms/sim methods")
    func discoveryMapping() {
        let api = OpenWrtDiscoveredAPI.discover(methodsByObject: [
            "session": ["login", "access"],
            "system": ["board", "info"],
            "network.interface": ["dump", "status"],
            "iwinfo": ["devices", "assoclist"],
            "modem": ["status", "list_sms", "send_sms", "delete_sms",
                      "mark_read", "switch_sim", "sim_info"]
        ])
        #expect(api.modemObject == "modem")
        #expect(api.statusMethod == "status")
        #expect(api.smsListMethod == "list_sms")
        #expect(api.smsSendMethod == "send_sms")
        #expect(api.smsDeleteMethod == "delete_sms")
        #expect(api.smsMarkReadMethod == "mark_read")
        #expect(api.simSwitchMethod == "switch_sim")
        #expect(api.hasModemWrites)
    }

    @Test("Discovery maps the source-verified mu300dash API")
    func mu300Discovery() {
        let api = OpenWrtDiscoveredAPI.discover(methodsByObject: [
            "session": ["login", "access"],
            "system": ["board", "info"],
            "mu300status": ["status", "cells", "sysinfo", "sms_head"],
            "mu300.modem": ["signal", "collect"],
            "mu300dash": ["status", "cells", "signal", "sim_get", "data_sim_get",
                          "physical_sim_get", "data_sim_set", "data_sim_status",
                          "sms_list", "sms_show", "sms_send", "sms_job",
                          "sms_delete", "sms_sync", "lock_get", "lock_set"]
        ])
        #expect(api.modemObject == "mu300dash")
        #expect(api.smsListMethod == "sms_list")
        #expect(api.smsSendMethod == "sms_send")
        #expect(api.smsDeleteMethod == "sms_delete")
        #expect(api.smsMarkReadMethod == "sms_show")
        #expect(api.smsJobMethod == "sms_job")
        #expect(api.simSwitchMethod == "data_sim_set")
        #expect(api.simSwitchStatusMethod == "data_sim_status")
        #expect(api.simInfoMethod == "sim_get")
        #expect(api.physicalSimMethod == "physical_sim_get")
        #expect(api.hasModemWrites)
    }

    @Test("mu300 SMS list rows parse preview, peer, dir and status")
    func mu300SmsParsing() throws {
        let json = """
        {"total": 2, "unread": 1, "page": 1, "pages": 1,
         "sim_used": 3, "sim_total": 50, "msgs": [
          {"id": "9", "status": "unread", "dir": "mt", "peer": "10086",
           "time": "2026-12-20 21:00:00", "preview": "验证码 654321"},
          {"id": "8", "status": "read", "dir": "mo", "peer": "10086",
           "time": "2026-12-20 20:00:00", "preview": "hello"}
        ]}
        """
        let payload = OpenWrtJSONValue(any: try JSONSerialization.jsonObject(with: Data(json.utf8)))
        let items = OpenWrtPayloadParser.parseSmsItems(from: payload)
        #expect(items.count == 2)
        #expect(items[0].otpCode == "654321")
        #expect(items[0].tag == .unread)
        #expect(items[1].tag == .sent)
    }

    @Test("mu300 data_sim_set targets follow the F50 Pro card mapping")
    func mu300Targets() {
        #expect(OpenWrtRouterClient.mu300Target(for: .esimCM, physicalModel: "f50pro") == "f50pro-card-0")
        #expect(OpenWrtRouterClient.mu300Target(for: .esimCT, physicalModel: "f50pro") == "f50pro-card-1")
        #expect(OpenWrtRouterClient.mu300Target(for: .esimCU, physicalModel: "f50pro") == "f50pro-card-2")
        #expect(OpenWrtRouterClient.mu300Target(for: .sim1, physicalModel: "f50pro") == "f50pro-card-4")
        #expect(OpenWrtRouterClient.mu300Target(for: .sim2, physicalModel: "f50pro") == "f50pro-card-3")
        #expect(OpenWrtRouterClient.mu300Target(for: .sim1, physicalModel: nil) == "0")
        #expect(OpenWrtRouterClient.mu300Target(for: .sim2, physicalModel: nil) == "1")
        #expect(OpenWrtRouterClient.mu300Target(for: .esimCT, physicalModel: nil) == nil)
    }

    @Test("Discovery ignores standard objects and tolerates unknown names")
    func discoveryUnknown() {
        let api = OpenWrtDiscoveredAPI.discover(methodsByObject: [
            "session": ["login"],
            "system": ["board"],
            "network.interface": ["dump"]
        ])
        #expect(api.modemObject == nil)
        #expect(!api.hasModemWrites)
    }

    @Test("Object list parsing handles name arrays and signature maps")
    func objectListParsing() {
        let names = OpenWrtJSONValue.array([.string("modem"), .string("system")])
        #expect(OpenWrtRouterClient.parseObjectList(names)["modem"] == [])

        let signatures = OpenWrtJSONValue.object([
            "modem": .object([
                "status": .object([:]),
                "send_sms": .object(["number": .string("String")])
            ])
        ])
        let parsed = OpenWrtRouterClient.parseObjectList(signatures)
        #expect(parsed["modem"]?.contains("send_sms") == true)
    }

    @Test("SMS list parsing with wrapped array and alias fields")
    func smsParsing() throws {
        let json = """
        {"result": [0, {"messages": [
          {"id": 7, "sender": "10086", "content": "您的验证码是 123456，请勿泄露",
           "time": "2026-12-20 21:00:00", "read": false},
          {"index": "8", "phone": "+8613800000000", "text": "hello",
           "timestamp": 1766278800, "tag": 2}
        ], "total": 150, "used": 2}]}
        """
        let data = Data(json.utf8)
        let raw = try JSONSerialization.jsonObject(with: data)
        let payload = OpenWrtJSONValue(any: raw)
        let items = OpenWrtPayloadParser.parseSmsItems(from: payload)
        #expect(items.count == 2)
        #expect(items[0].id == "7")
        #expect(items[0].number == "10086")
        #expect(items[0].otpCode == "123456")
        #expect(items[0].tag == .unread)
        #expect(items[1].tag == .sent)
    }

    @Test("Active SIM parsing covers names and stock wire values")
    func activeSimParsing() {
        func payload(_ value: String) -> OpenWrtJSONValue {
            .object(["active_sim": .string(value)])
        }
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("11")) == .sim1)
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("12")) == .sim2)
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("psim")) == .sim1)
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("esim_ct")) == .esimCT)
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("电信 eSIM")) == .esimCT)
        #expect(OpenWrtPayloadParser.parseActiveSim(from: payload("")) == nil)
    }

    @Test("WAN interface selection prefers cellular over LAN")
    func wanSelection() {
        let dump = OpenWrtJSONValue.object([
            "interface": .array([
                .object([
                    "interface": .string("lan"),
                    "up": .bool(true),
                    "statistics": .object(["rx_bytes": .int(100), "tx_bytes": .int(50)])
                ]),
                .object([
                    "interface": .string("wwan"),
                    "up": .bool(true),
                    "statistics": .object(["rx_bytes": .int(200), "tx_bytes": .int(80)])
                ])
            ])
        ])
        let wan = OpenWrtRouterClient.pickWanInterface(from: dump)
        #expect(wan?.field(["interface"])?.stringValue == "wwan")
    }

    @Test("Signal bars and grades from RSRP")
    func signalMapping() {
        #expect(OpenWrtPayloadParser.signalBars(rsrp: nil) == 0)
        #expect(OpenWrtPayloadParser.signalBars(rsrp: -120) == 1)
        #expect(OpenWrtPayloadParser.signalBars(rsrp: -90) == 4)
        #expect(OpenWrtPayloadParser.grade(rsrp: -90) == .excellent)
        #expect(OpenWrtPayloadParser.grade(rsrp: -120) == .poor)
    }

    @Test("Online devices follow Wi-Fi association, not DHCP leases")
    func onlineDevicesFiltering() {
        func device(_ mac: String, name: String, ip: String, isSelf: Bool = false) -> ConnectedDevice {
            ConnectedDevice(
                id: mac, displayMac: mac.uppercased(), wireMac: mac,
                name: name, ip: ip, isSelf: isSelf
            )
        }
        let leases = [
            device("aa:aa:aa:aa:aa:01", name: "Mac", ip: "192.168.77.110", isSelf: true),
            device("aa:aa:aa:aa:aa:02", name: "Ghost", ip: "192.168.77.104"),
            device("aa:aa:aa:aa:aa:03", name: "iPhone", ip: "192.168.77.103")
        ]
        // Ghost (.104) has a lease but is no longer associated.
        let associated = [
            device("aa:aa:aa:aa:aa:01", name: "AA:AA:AA:AA:AA:01", ip: "", isSelf: true),
            device("aa:aa:aa:aa:aa:03", name: "AA:AA:AA:AA:AA:03", ip: "")
        ]
        let online = OpenWrtRouterClient.onlineDevices(leases: leases, associated: associated)
        #expect(Set(online.map(\.wireMac)) == ["aa:aa:aa:aa:aa:01", "aa:aa:aa:aa:aa:03"])
        // Lease data enriches the associated station's name/IP.
        #expect(online.first { $0.wireMac.hasSuffix("03") }?.name == "iPhone")
        #expect(online.first { $0.wireMac.hasSuffix("03") }?.ip == "192.168.77.103")
        // Wired self device stays even when not associated.
        let wired = OpenWrtRouterClient.onlineDevices(leases: leases, associated: [])
        #expect(wired.map(\.wireMac) == ["aa:aa:aa:aa:aa:01"])
        // No association data at all: fall back to leases.
        let fallback = OpenWrtRouterClient.onlineDevices(leases: leases, associated: nil)
        #expect(fallback.count == 3)
    }

    @Test("hostapd get_clients MAC keys parse")
    func hostapdClients() {
        let payload = OpenWrtJSONValue.object([
            "clients": .object([
                "aa:aa:aa:aa:aa:01": .object(["signal": .int(-50)]),
                "aa:aa:aa:aa:aa:03": .object(["signal": .int(-60)])
            ])
        ])
        #expect(Set(OpenWrtRouterClient.hostapdClientMacs(from: payload))
            == ["aa:aa:aa:aa:aa:01", "aa:aa:aa:aa:aa:03"])
        #expect(OpenWrtRouterClient.hostapdClientMacs(from: .object([:])).isEmpty)
    }

    @Test("mu300 status wifi.clients parse; missing wifi is nil")
    func wifiClients() {
        let status = OpenWrtJSONValue.object([
            "wifi": .object([
                "up": .int(1),
                "clients_n": .int(2),
                "clients": .array([
                    .object(["mac": .string("aa:aa:aa:aa:aa:01"), "host": .string("iphone"),
                             "ip": .string("192.168.77.103")]),
                    .object(["mac": .string("aa:aa:aa:aa:aa:03"), "host": .string(""),
                             "ip": .string("192.168.77.105")])
                ])
            ])
        ])
        #expect(OpenWrtRouterClient.wifiClients(from: status)?.count == 2)
        #expect(OpenWrtRouterClient.wifiClients(from: .object([:])) == nil)
        let empty = OpenWrtJSONValue.object(["wifi": .object(["clients": .array([])])])
        #expect(OpenWrtRouterClient.wifiClients(from: empty)?.count == 0)
    }

    @Test("assoc walker finds station rows, ignores lease rows")
    func assocWalker() {
        let payload = OpenWrtJSONValue.object([
            "wlan0": .object([
                "interfaces": .array([
                    .object(["assoclist": .array([
                        .object(["mac": .string("aa:aa:aa:aa:aa:01"), "signal": .int(-50)]),
                        .object(["mac": .string("aa:aa:aa:aa:aa:03"), "inactive": .int(120)])
                    ])])
                ]),
                "leases": .array([
                    .object(["macaddr": .string("aa:aa:aa:aa:aa:02"), "ipaddr": .string("192.168.77.104")])
                ])
            ])
        ])
        #expect(Set(OpenWrtRouterClient.assocMacs(from: payload))
            == ["aa:aa:aa:aa:aa:01", "aa:aa:aa:aa:aa:03"])
    }
}
