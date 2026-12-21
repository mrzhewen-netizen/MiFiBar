# OpenWrt Backend Notes

Adds an OpenWrt (ubus JSON-RPC) backend to MiFiBar so a ZTE F50 Pro reflashed
with OpenWrt (target: tanjiu90/f50pro-dualboot-kit firmware, OpenWrt 25.12.6,
LuCI at `192.168.77.1`, modem pages under `/cgi-bin/luci/admin/modem/*`) can be
managed from the menu bar, including SMS and SIM switching. The stock
`/goform/` path is unchanged.

**Status: written on a Linux VM with no Swift toolchain — not compiled, not
run against a real device.** Treat first build + first device contact as
verification steps, not formalities.

## What was added

- `macos/Sources/MiFiBarCore/OpenWrtBackend.swift` (new)
  - `GatewayBackendMode` (`.auto` / `.stock` / `.openWrt`)
  - `OpenWrtJSONValue` — defensive JSON value + alias/deep field lookup
  - `OpenWrtDiscoveredAPI.discover(...)` — pure discovery mapping
  - `OpenWrtPayloadParser` — SMS list / active-SIM / signal parsing (pure)
  - `OpenWrtRouterClient` (actor) — ubus login, discovery, overview,
    devices, SMS list/send/delete/mark-read, SIM switch
- `macos/Sources/MiFiBarCore/RouterClient.swift` — delegation + auto-detection
  in `fetchOverview`, `fetchDevicesAndAcl`, `fetchSmsAndCapacity`,
  `verifyGatewayAndOptionalAuth`, SMS writes, `switchSim`,
  `fetchRedactedDiagnosticJSON`; rename/block/unblock return a clear
  "not supported on OpenWrt yet" error.
- `macos/Sources/MiFiBarCore/MiFiViewModel.swift` — persisted backend mode,
  OpenWrt host, OpenWrt username; pushed into `RouterClient` on init/change.
- `macos/Sources/MiFiBar/SettingsView.swift` — backend segmented picker
  （自动/原厂/OpenWrt), OpenWrt host + username fields in the connection card.
  Applied when tapping 保存并测试.
- `macos/Tests/MiFiBarCoreTests/OpenWrtBackendTests.swift` — discovery and
  parsing unit tests (pure functions only).

## How it works

- **Detection (auto mode):** stock overview first. If it fails, probe
  `POST http://<host>/ubus` with a JSON-RPC `list`; any JSON-RPC-shaped reply
  (result or error) counts as rpcd/OpenWrt. Resolution is cached per gateway
  IP, re-probed at most once a minute, cleared on session reset — dual-boot
  system switches on the same IP are picked up.
- **Host:** settings OpenWrt host overrides the gateway IP (dual-boot devices
  commonly use `192.168.0.1` stock / `192.168.77.1` OpenWrt). The root
  password is the existing Keychain entry keyed by gateway IP — note: if the
  OpenWrt host differs from the gateway IP, the password is still read/saved
  under the gateway IP the user typed in Settings. Username defaults to
  `root`.
- **Login:** ubus `session login`, token cached until shortly before the
  rpcd timeout, one transparent re-login on permission-denied. No password
  saved → locked snapshot (`isLockedAwaitingReadPassword`) so Settings
  prompts, mirroring the F40 flow.
- **Discovery:** after login, `list` ubus objects (several rpcd reply shapes
  handled), score modem-looking objects (name hints + sms/sim/signal method
  names; standard objects excluded), map methods by keyword candidates:
  status/info/signal…, list_sms/sms_list/…, send_sms/…, delete_sms/…,
  mark_read/…, switch_sim/sim_switch/…, sim_info/….
- **Overview:** `system board/info`, `network.interface dump` (cellular WAN
  preferred; rates from rx/tx counter deltas between polls), modem status
  payload parsed by field aliases (rsrp/sinr/rsrq, operator, band, pci,
  temperature, unread SMS, battery, active SIM). ICCID is never surfaced.
- **Devices:** DHCP leases (`luci-rpc getDHCPLeases`, fallback
  `dhcp ipv4leases`) merged with `iwinfo assoclist`. No ACL/blacklist.
- **SMS:** list with argument-shape fallbacks (only advancing on ubus-level
  rejection); send tries `{number,body}` then `{phone,text}` etc., again only
  advancing when rpcd rejects the call before execution — ambiguous outcomes
  are never retried, to avoid duplicate sends. Delete/mark-read similar.
- **SIM switch:** explicit user action only. Sends all plausible keys at once
  (`slot`/`index` guessed 0=SIM1,1=SIM2,2=eSIM CM,3=eSIM CT,4=eSIM CU;
  `sim_slot` stock wire value; `card_index` MU3353 value), then best-effort
  polls modem status for the new active SIM (~30 s, timeout is not an error).
- **Write gating:** if SMS-send + SIM-switch methods were not both
  discovered, the snapshot reports `.unverifiedReadOnly` and writes require
  the existing experimental-writes toggle, same as unverified stock models.

## Build (macOS)

```bash
cd macos
swift build            # or: swift test
bash scripts/package_app.sh   # produces dist/MiFiBar.app (universal)
```

First launch of the locally built app may need right-click → Open or
System Settings → Privacy & Security → Open Anyway (not notarized).
In Settings: backend 自动 (or OpenWrt), gateway IP = the address you use for
the panel (e.g. `192.168.77.1`), OpenWrt host left blank (or set it if the
gateway IP field holds the stock address), username `root`, password = panel
root password, then 保存并测试.

## Still needed from the device to verify SMS/SIM

The firmware's modem panel code is not public, so these are guesses until
checked against the real device:

1. `ubus list` output (object + method names). Easiest: in the app, use the
   existing diagnostic-snapshot copy action while connected via OpenWrt —
   it now exports discovered object/method names only. Or in LuCI terminal /
   SSH: `ubus list`, then `ubus -v list <modem-object>`.
2. One sample modem status reply: `ubus call <modem-object> <status-method>`
   with ICCID/IMSI/IMEI/phone numbers redacted — to confirm field names for
   signal/operator/active SIM.
3. SMS list reply shape (redact bodies/numbers) and the send/delete argument
   names the panel uses.
4. SIM slot numbering the firmware expects (is physical SIM1 slot 0 or 1?
   how are eSIM channels numbered?).

With (1) alone, the discovery candidate lists in `OpenWrtDiscoveredAPI`
can be corrected in minutes.

## Known risks / unverified

- Not compiled: possible Swift compile errors, especially around actor
  isolation, capture lists, and SwiftUI `Picker` tagging. Fix on first build.
- ubus `list` parameter/ACL behavior varies by rpcd version; three shapes
  are tried, but a build that requires a session-scoped list with different
  params would yield no modem discovery (overview still works from standard
  objects; SMS/SIM would report "未发现接口").
- Modem method/field/slot guesses as above. A wrong SIM slot index could
  switch to an unintended card — first switch test should be deliberate,
  with the panel open to switch back.
- SMS send argument fallbacks: if the firmware accepts unknown fields and
  returns success without sending, the app will report success. Verify with
  a test message to your own number.
- Traffic ledger: OpenWrt counters are interface totals since boot, not
  monthly counters; the ledger's reset/gap handling should absorb reboots,
  but monthly figures will differ from the panel's own accounting.
- Rename/block/unblock, ACL, and traffic-quota-per-SIM are not implemented
  for OpenWrt.
- Password keying: Keychain entry is keyed by gateway IP, not OpenWrt host
  (see above). Stock and OpenWrt passwords for the same typed IP share one
  entry — if they differ, re-save after switching systems.

## Update 2026-12-20: mu300 API source-verified

Panel source checked (dikeckaan/mu300-linux + kanoqwq/u30pro_openwrt):
object `mu300dash`, all-String params, logical `slot` "0"/"1",
sms_list(page,slot) preview rows, sms_show marks read, sms_send(num,text,slot)
async via sms_job, sms_delete(id,sim,slot), sim_get(actual_sim/saved_sim/
physical), data_sim_set(target) async via data_sim_status, F50 Pro physical
targets `f50pro-card-<id>` (built-in 0/1/2, external SIM1=4, SIM2=3).
Replies carry `ok` and must be checked. Backend now uses this verified path
for mu300dash and keeps the guessed fallback for other firmware. Full
record: `~/workspace/research/github-repos/2026-12-20-mu300-panel-api-alignment.md`.
Still unverified on device: built-in card ↔ carrier eSIM ordering.
