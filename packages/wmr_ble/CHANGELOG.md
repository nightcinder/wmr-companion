# Changelog

## Unreleased

- Concurrent `connect` calls for the same device coalesce onto one in-flight
  setup; a queued duplicate setup returns without replacing or disconnecting an
  already-ready session. An in-flight attempt is joined before the ready check,
  and disconnect, link loss or radio off stops new callers from joining a doomed
  attempt without changing `subscribe` behaviour during setup.

## 0.3.0

- Version aligned with the v0.3.0 release; `wmr_core` constraint raised to `^0.3.0`.

- Scans also list devices the platform already connected (`getSystemDevices()`), so a bridge that the phone holds, for example as a HID gamepad, is found even though it no longer advertises.

## 0.2.2

- Version aligned with the v0.2.2 release; `wmr_core` constraint raised to `^0.2.2`. No breaking public API change.

## 0.2.1

- Version aligned with the v0.2.1 release; `wmr_core` constraint raised to `^0.2.1`. No breaking public API change.

## 0.2.0

- Version aligned with the v0.2.0 release; no breaking public API change.

## 0.1.0

- Initial release of the `universal_ble` transport package for the WMR Bridge.
- `UniversalBleTransport` implementing the `BleTransport` seam from `wmr_core`.
- Sequenced connection establishment: device connection, MTU negotiation, connection priority requests, service/characteristic discovery, and notification subscription.
- Framework-agnostic host lifecycle integration (`BleAppLifecycle` / `handleAppLifecycle`) for managing scan pauses and resumes across app lifecycle transitions.
- Mutually exclusive stream mode toggling with CCC descriptor zeroing between FF11, FF12, and FF14 characteristics.
- Multi-bridge support managing concurrent connections to dual ESP32 bridges.
- `FakeBleAdapter` in `package:wmr_ble/testing.dart` for adapter-level unit testing without physical Bluetooth hardware.
