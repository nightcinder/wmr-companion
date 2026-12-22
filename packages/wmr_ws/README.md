# wmr_ws

WebSocket (Wi-Fi) transport for the [WMR Bridge](https://github.com/nightcinder/WMR_Bridge)
Linux/Raspberry Pi daemon, behind the `BleTransport` seam from
`wmr_core`.

The daemon ([WMR_Bridge PR #47](https://github.com/nightcinder/WMR_Bridge/pull/47))
keeps the controller-facing Bluetooth Classic link and sends the **same FF11
fragments, FF12 records and FF14 batches** over a WebSocket instead of BLE
GATT. This package only replaces the link: `ControllerService`, the FF11
reassembler, the FF12 parser, the FF14 parser and `EchoClient` are reused
unchanged.

Status: **protocol 1 client, host-tested.** It has been run end to end against
`wmr_bridge --replay` on a loopback socket. No Raspberry Pi and no controllers
were involved, and nothing here is a hardware claim. Whether a Pi's Classic
radio beats the ESP32's is an open measurement question in WMR_Bridge
`docs/PI_BRIDGE.md`.

## Use

```yaml
dependencies:
  wmr_ws:
    path: packages/wmr_ws
```

```dart
import 'package:wmr_companion/wmr_companion.dart';
import 'package:wmr_ws/wmr_ws.dart';

final transport = WmrWsTransport(
  endpoints: [
    WmrWsEndpoint(host: 'wmr-pi.local', token: 'shared-secret'),
  ]);
final wmr = WmrCompanion(ble: transport);
final id = 'wmr-pi.local:8765';
await transport.connect(id);
final controller = ControllerService(transport, id, mode: StreamMode.batched);
await controller.start();
```

Discovery is opt-in and needs no plugin:

```dart
final transport = WmrWsTransport(
  endpoints: const [],
  enableDiscovery: true, // or inject WmrWsDiscovery(timeout:...)
);
```

`WmrWsDiscovery` runs two paths in parallel. It sends a
`WMR_DISCOVER_V1 <nonce>` UDP probe to port 8765 and a
`_wmr-bridge._tcp.local` DNS-SD query from an ephemeral port with the QU bit
set; it never binds port 5353, so a unicast mDNS reply works on Android without
a `MulticastLock`. Both replies are hints: they never carry the token. A
discovered `WmrWsEndpoint` records the reply's stable `bridgeId`, and
`connect()` checks that the WebSocket `hello` reports the same `bridge_id` to
bind the challenge transcript to the intended device. Because `bridge_id` is
public, matching it alone does not authenticate the bridge: `connect()` uses
mutual HMAC-SHA256 challenge-response (`version: 2`, keeping the token off the
wire) when offered and refuses silent downgrade to the legacy plaintext token
over non-loopback `ws://` without explicit one-shot user consent (host-tested
only). `scan()` yields the configured endpoints first, then one entry
per discovered bridge: replies that share a `bridgeId` collapse into a single
`WmrWsEndpoint` whose `hosts` list holds every interface address, and
`connect()` tries those hosts in order. Static `WmrWsEndpoint` host/port entries
remain supported as an override.

## The seam, and where it leaks

| `BleTransport` | Wi-Fi |
| --- | --- |
| endpoint | `ws://<host>:8765/wmr`, `Sec-WebSocket-Protocol: wmr-wifi-v1` |
| `connect` | socket, then the daemon's `hello`; if `authRequired`, mutual HMAC-SHA256 `version: 2` challenge-response (or legacy token only on loopback, `wss://`, or explicit one-shot consent) within five seconds or it closes with 4401 |
| `discoverServices` | FF10 synthesized from `hello.streams` (`raw`→FF11, `decoded`→FF12, `batched`→FF14), plus FF15 and FF16 |
| `subscribe` | `subscribe` with the stream name; `stream_active` becomes `BleStreamException` / `BleStreamFaultKind.otherStreamActive` |
| `unsubscribe` | `{"type":"unsubscribe"}`; switching streams unsubscribes first, like zeroing the old CCC |
| `read(FF16)` | `hello.version`, no round trip |
| FF15 | JSON `ping` / `pong`; the 20-byte FF15 answer is synthesized for `EchoClient` |
| `connectionInfo().mtu` | `hello.fragmentCapacity` (raw fragment value size) |
| `connectionInfo().rssi`, `.connectionIntervalUs`, `.phy` | **null**: a WebSocket has no link-layer measurements |
| `scan` | configured endpoints, then UDP/mDNS discoveries when enabled |
| FF11 status read | not synthesized; use `WmrWsTransport.status()` |
| FF13 calibration | **not implemented by the daemon**; absent from `discoverServices`, and `read`/`write` throw `WmrWsUnsupportedException` |

`ConfigClient` already treats an absent FF13 characteristic as
`ConfigReadFailure.unsupported`, so no new error path is needed.

### Null means not observable

 established that a null link parameter means "this transport cannot see
it", not "use a placeholder". Wi-Fi has no RSSI, connection interval or PHY, so
all three stay null. `mtu` is filled because the daemon really does report a
fragment capacity; it is a payload size, not an ATT MTU.

### Clocks

- `BleNotification.receivedAtUs` is stamped from the transport's
  `MonotonicClock` at the first statement of the socket callback, before JSON
  typing, stream lookup, queueing or any consumer callback. A frame that waits
  in the client queue keeps its arrival time.
- `hello.version` is the bridge software version (FF16 equivalent), not
  controller firmware.
- The daemon's `serverTimeUs` (and FF12 `rx_time_us`) is its monotonic clock
  since *its* start. It is not comparable with the phone clock or with ESP32
  `esp_timer` values; only differences within one clock are meaningful.
- The FF15 answer's `rxTimeUs` is `serverTimeUs`; `turnaroundUs` and
  `queueDepth` are 0 because protocol 1's `pong` carries neither. `EchoSample`
  still reports the observable end-to-end round trip. `EchoSample.offsetUs`
  means "daemon clock minus phone clock", not "ESP32 minus phone clock"; it is
  a different quantity from the BLE bridge's offset, so do not compare the two
  bridges' offsets.

### Reconnect and sequence reset

There is no hidden auto-reconnect. Call `connect()` again and then
`ControllerService.start()` again, exactly as with BLE. The daemon resets its
per-hand sequence numbers only on daemon start; a controller reconnect does
not. `ControllerService.start()` rebaselines sequence and loss windows, so a
daemon restart after reconnect is not reported as catastrophic loss. The
reconnect tests in `test/reconnect_test.dart` pin that.

### Half-open links

A TCP peer that disappears without closing the socket (Wi-Fi lost, phone
asleep) leaves it writable and silent: `dart:io` reports neither an error nor
`done`. While a session is ready, `WmrWsTransport` sends a JSON `ping` every
`livenessInterval` (500 ms by default) and requires its `pong` within
`livenessTimeout` (1000 ms). A missed deadline closes the socket and reports
`disconnected` with `WmrWsLivenessException`, so `CompositeBleTransport` can
fall back to BLE instead of showing a connected link that carries nothing. When
`silenceProbeDelay` is positive (default `Duration.zero`, disabled), an active
payload stream that goes silent for `silenceProbeDelay` triggers an immediate
liveness `ping` if no probe is already in flight, without extending any
already-armed deadline. Because any incoming text frame (including `pong`)
re-arms the silence timer while subscribed, a quiet but healthy stream probes
roughly every `silenceProbeDelay` plus round-trip time. The probe ids start at `wmrWsLivenessPingIdBase`
(0x10000), above the 16-bit FF15 id range, so a probe answer never reaches the
echo sink. A non-positive `livenessInterval` disables the probes.

### Queue behaviour

The daemon has a 512-message queue per client and drops the **newest** message
when full. The client does the same with `WmrWsTransport.queueSize` and counts
the losses in `statsFor(deviceId).droppedByQueue`, so a slow consumer is
visible rather than an unbounded heap. Every frame passes through that queue
and is paced into the stream one at a time, so a synchronous consumer that is
slow, unpaused or not yet attached cannot grow the stream controller's internal
buffer. An asynchronous `onData` that returns before it has consumed a frame
can still hold already-delivered events in the controller; `ControllerService`
is synchronous, which is the contract this transport is written for. `WmrWsTransport.status()` exposes the
daemon's own `dropped`/`delivered` counters.

### Bridge upgrades

`WmrWsTransport.requestUpgrade(deviceId, preRelease: true)` asks the daemon to
install its latest build and restart. The `channel` field is sent only when the
`hello` advertised both `upgradeCapable` and `upgradePreReleaseCapable`; a
bridge that omits either gets a plain `{"type":"upgrade"}` and installs its
stable release, so a pre-release request never puts an unknown field in front of
an older daemon. The reply is a `WmrWsUpgradeStatus` (`started`, `busy`, or
`error` with a code). An accepted request restarts the daemon, so the socket is
expected to drop and `connect()` must be called again.

## Tests

```sh
dart test
```

The tests speak to an in-process WebSocket server on a real loopback socket
(`test/fake_pi_server.dart`), covering the handshake, auth success, rejection
and timeout, `stream_active`, stream switching, queue drops, arrival-time
stamps, FF11 reassembly, FF12/FF14 decoding through `ControllerService`, FF15
echo, FF16/FF13 reads and reconnect/rebaseline.

## Real loopback run

The optional, hardware-free end-to-end check starts the Pi daemon in replay
mode and drives it with `WmrWsTransport`:

```sh
WMR_BRIDGE_DIR=/path/to/WMR_Bridge./tool/loopback_check.sh
```

It needs a WMR_Bridge checkout (for `samples/controller_frames.txt` and the
daemon) and Python 3.10+. It is not part of Dart CI because it is cross-repo;
the output is pasted into the pull request instead. See the PR for the actual
counters from the run used for this change.

## BLE fallback

The Pi daemon can also serve the same payloads over BlueZ BLE GATT when the
Wi-Fi path is unreachable. A host app can prefer TCP and fall back to BLE with
`CompositeBleTransport` from `wmr_companion`:

```dart
final transport = CompositeBleTransport(tcp: tcp, ble: bleTransport);
```

The composite keeps one logical connection across the switch. It turns its own
BLE notifications off when TCP becomes active. It does not ask the bridge to
silence other clients.

## Host permissions

A host app that uses discovery or BLE fallback needs these Android permissions:

- `android.permission.INTERNET`
- `android.permission.BLUETOOTH_SCAN`
- `android.permission.BLUETOOTH_CONNECT`
- On Android 11 (API 30) and older: `android.permission.ACCESS_FINE_LOCATION`,
  `android.permission.BLUETOOTH` and `android.permission.BLUETOOTH_ADMIN`,
  all with `maxSdkVersion=30`.

See `docs/LIBRARY.md` §15 for the full manifest example. iOS needs
`NSBluetoothAlwaysUsageDescription`.
