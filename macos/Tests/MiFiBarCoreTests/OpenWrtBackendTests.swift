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
}
