import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_ble/testing.dart';
import 'package:wmr_ble/wmr_ble.dart';
import 'package:wmr_companion_app/services/imu_recording.dart';
import 'package:wmr_companion_app/services/test_bundle_export.dart';
import 'package:wmr_companion_app/ui/capture/capture_providers.dart';
import 'package:wmr_companion_app/ui/connect/connect_providers.dart';
import 'package:wmr_companion_app/ui/connect/connect_screen.dart';
import 'package:wmr_companion_app/ui/latency/latency_providers.dart';
import 'package:wmr_core/ble/ble_transport.dart';
import 'package:wmr_core/ble/fake_wmr_bridge.dart';
import 'package:wmr_core/protocol/controller_control.dart';
import 'package:wmr_core/protocol/decoded_batch.dart';
import 'package:wmr_core/protocol/decoded_record.dart';
import 'package:wmr_core/protocol/gatt.dart';
import 'package:wmr_core/protocol/wmr_fragment.dart';
import 'package:wmr_core/services/capture_files.dart';
import 'package:wmr_core/services/imu_log_files.dart';
import 'package:wmr_core/services/imu_log_format.dart';
import 'package:wmr_core/services/imu_log_reader.dart';
import 'package:wmr_core/services/imu_log_recorder.dart';
import 'package:wmr_core/services/latency_files.dart';
import 'package:wmr_tracking_dispatch/wmr_tracking_dispatch.dart';
import 'package:wmr_ws/wmr_ws.dart';

class _FakeEnvironmentProbe implements DeviceEnvironmentProbe {
  const _FakeEnvironmentProbe();

  @override
  Future<DeviceEnvironmentSnapshot> probe() async =>
      DeviceEnvironmentSnapshot(capturedAt: DateTime.utc(2026, 11, 28, 12));
}

class _FirmwareAdapter extends FakeBleAdapter {
  @override
  Future<Uint8List> read(
    String deviceId,
    String serviceUuid,
    String characteristicUuid, {
    Duration? timeout,
  }) async {
    if (characteristicUuid == wmrBridgeVersionCharUuid) {
      return Uint8List.fromList(utf8.encode('0.3.27'));
    }
    return super.read(
      deviceId,
      serviceUuid,
      characteristicUuid,
      timeout: timeout,
    );
  }
}

class _StalledSink implements ImuLogSink {
  int addCalls = 0;
  bool closed = false;

  @override
  bool add(Uint8List chunk) {
    addCalls++;
    return false;
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

Uint8List _batch({
  required int leftSeq,
  required int rightSeq,
  int baseTick = 1000,
}) {
  final left = encodeDecodedRecord(
    DecodedRecord(
      hand: wmrHandLeft,
      sequence: leftSeq,
      rxTimeUs: leftSeq * 5000,
      deviceTicks: baseTick,
      gyro: const [0.1, -0.2, 0.3],
      accel: const [0.0, 9.8, 0.0],
    ),
  );
  final right = encodeDecodedRecord(
    DecodedRecord(
      hand: wmrHandRight,
      sequence: rightSeq,
      rxTimeUs: rightSeq * 5000,
      deviceTicks: baseTick + 58800,
      gyro: const [-0.1, 0.2, -0.3],
      accel: const [0.0, 9.8, 0.0],
    ),
  );
  return encodeDecodedBatch([left, right]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('imu_recording_test');
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  Future<ProviderContainer> createConnectedContainer(
    FakeBleAdapter adapter, {
    required Directory imuDir,
    ImuLogSinkFactory? sinkFactory,
    DateTime Function()? clock,
  }) async {
    final transport = UniversalBleTransport(
      adapter: adapter,
      scanTimeout: const Duration(minutes: 5),
    );
    final container = ProviderContainer(
      overrides: [
        realTransportProvider.overrideWithValue(transport),
        lanDiscoveryProvider.overrideWithValue(
          () async => const <WmrWsEndpoint>[],
        ),
        launchAutoConnectEnabledProvider.overrideWithValue(false),
        imuLogStoreProvider.overrideWith((ref) => ImuLogStore(imuDir)),
        if (sinkFactory != null)
          imuLogSinkFactoryProvider.overrideWithValue(sinkFactory),
        if (clock != null) imuRecordingClockProvider.overrideWithValue(clock),
      ],
    );
    // Keep providers alive for the duration of the test.
    container.listen(realDeviceProvider, (_, _) {});
    container.listen(imuRecordingProvider, (_, _) {});

    final deviceNotifier = container.read(realDeviceProvider.notifier);
    await deviceNotifier.connect(fakeBridgeDeviceId);
    for (
      var i = 0;
      i < 100 && !container.read(realDeviceProvider).connected;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(container.read(realDeviceProvider).connected, isTrue);
    return container;
  }

  test(
    'recording on/off does not change per-hand counters on identical streams',
    () async {
      Future<List<int>> runSession({required bool record}) async {
        final adapter = _FirmwareAdapter();
        final imuDir = Directory('${dir.path}/imu_${record ? 'on' : 'off'}');
        final container = await createConnectedContainer(
          adapter,
          imuDir: imuDir,
          clock: () => DateTime(2026, 11, 28, 12, 0, 0),
        );
        try {
          if (record) {
            await container.read(imuRecordingProvider.notifier).start();
            expect(container.read(imuRecordingProvider).recording, isTrue);
          }

          for (final pair in const [(1, 10), (3, 11), (4, 12), (5, 14)]) {
            adapter.emitNotification(
              wmrBridgeBatchedCharUuid,
              _batch(leftSeq: pair.$1, rightSeq: pair.$2),
              deviceId: fakeBridgeDeviceId,
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));

          if (record) {
            await container.read(imuRecordingProvider.notifier).stop();
            expect(container.read(imuRecordingProvider).recording, isFalse);
          }

          final service = container.read(realDeviceProvider.notifier).service!;
          final stats = service.decodedStats;
          return <int>[
            stats.hands[0].records,
            stats.hands[0].sequenceGaps,
            stats.hands[0].outOfOrder,
            stats.hands[0].lastSequence ?? -1,
            stats.hands[1].records,
            stats.hands[1].sequenceGaps,
            stats.hands[1].outOfOrder,
            stats.hands[1].lastSequence ?? -1,
          ];
        } finally {
          container.dispose();
        }
      }

      final offCounters = await runSession(record: false);
      final onCounters = await runSession(record: true);
      expect(onCounters, offCounters);
      expect(onCounters, [4, 1, 0, 5, 4, 1, 0, 14]);
    },
  );

  test('a stalled sink drops and counts instead of blocking', () async {
    final adapter = _FirmwareAdapter();
    final stalledSink = _StalledSink();
    final container = await createConnectedContainer(
      adapter,
      imuDir: Directory('${dir.path}/imu_stalled'),
      sinkFactory: (_) => stalledSink,
    );
    addTearDown(container.dispose);

    await container.read(imuRecordingProvider.notifier).start();

    for (var i = 1; i <= 130; i++) {
      adapter.emitNotification(
        wmrBridgeBatchedCharUuid,
        _batch(leftSeq: i, rightSeq: i),
        deviceId: fakeBridgeDeviceId,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final service = container.read(realDeviceProvider.notifier).service!;
    expect(service.decodedStats.hands[0].records, 130);
    expect(service.decodedStats.hands[1].records, 130);

    await container.read(imuRecordingProvider.notifier).stop();

    final imuState = container.read(imuRecordingProvider);
    expect(stalledSink.addCalls, greaterThan(0));
    expect(stalledSink.closed, isTrue);
    expect(imuState.chunksRefused, greaterThan(0));
    expect(imuState.recordsDropped, greaterThan(0));
    expect(imuState.recordsWritten, 0);
  });

  test(
    'records transport switches and controller connect/disconnect events',
    () async {
      final adapter = _FirmwareAdapter();
      final imuDir = Directory('${dir.path}/imu_events');
      final container = await createConnectedContainer(
        adapter,
        imuDir: imuDir,
        clock: () => DateTime(2026, 11, 28, 12, 15, 0),
      );
      addTearDown(container.dispose);

      final imuNotifier = container.read(imuRecordingProvider.notifier);
      await imuNotifier.start();

      ControllerStatusV2 makeStatus({required bool leftConnected}) =>
          ControllerStatusV2(
            version: ControllerStatusV2.version1,
            hands: [
              HandControllerStatus(
                connected: leftConnected,
                connecting: false,
                descriptorReceived: leftConnected,
                addressSource: ControllerAddressSource.none,
                model: ControllerModel.wmr,
                addressTail: Uint8List(3),
              ),
              HandControllerStatus(
                connected: false,
                connecting: false,
                descriptorReceived: false,
                addressSource: ControllerAddressSource.none,
                model: ControllerModel.wmr,
                addressTail: Uint8List(3),
              ),
            ],
            discoveryState: ControllerDiscoveryState.idle,
            discoveryRound: 0,
            lastCommand: null,
            lastResult: ControllerResult.ok,
          );

      imuNotifier.recordControllerStatus(
        fakeBridgeDeviceId,
        makeStatus(leftConnected: false),
      );
      imuNotifier.recordControllerStatus(
        fakeBridgeDeviceId,
        makeStatus(leftConnected: true),
      );
      imuNotifier.recordControllerStatus(
        fakeBridgeDeviceId,
        makeStatus(leftConnected: false),
      );

      final deviceNotifier = container.read(realDeviceProvider.notifier);
      final cur = deviceNotifier.state;
      deviceNotifier.state = RealDeviceState(
        status: cur.status,
        deviceId: cur.deviceId,
        connectedDeviceIds: cur.connectedDeviceIds,
        deviceStatuses: cur.deviceStatuses,
        activeTransport: cur.activeTransport,
        wifiFallback: true,
        wifiLeg: WifiLinkLeg.tcp,
      );
      deviceNotifier.state = RealDeviceState(
        status: cur.status,
        deviceId: cur.deviceId,
        connectedDeviceIds: cur.connectedDeviceIds,
        deviceStatuses: cur.deviceStatuses,
        activeTransport: cur.activeTransport,
        wifiFallback: true,
        wifiLeg: WifiLinkLeg.ble,
      );

      await imuNotifier.stop();

      final saved = ImuLogStore(imuDir).list();
      expect(saved, hasLength(1));
      final reader = WmrImuReader.open(
        File(saved.single.path).readAsBytesSync(),
      );
      expect(reader.corrupt, isFalse);
      final events = reader.entries.whereType<ImuLogEvent>().toList();
      expect(
        events.map((e) => e.code),
        containsAllInOrder([
          imuLogEventControllerConnected,
          imuLogEventControllerDisconnected,
          imuLogEventTransportSwitch,
        ]),
      );
      expect(events[0].hand, wmrHandLeft);
      expect(events[1].hand, wmrHandLeft);
      expect(events[2].hand, imuLogHandNone);
    },
  );

  testWidgets(
    'UI toggle records .wmrimu, TestBundle exports it, and metadata hygiene holds',
    (tester) async {
      const secretToken = 'secret-pairing-token-998877';
      final secretConfigKey = List.generate(
        16,
        (i) => (i * 0x11).toRadixString(16).padLeft(2, '0'),
      ).join();
      const secretConfigBlob = 'monado-config-block-secret';
      const bleMac = 'AA:BB:CC:DD:EE:FF';

      final adapter = _FirmwareAdapter();
      final transport = UniversalBleTransport(
        adapter: adapter,
        scanTimeout: const Duration(minutes: 5),
      );
      final latencyDir = Directory('${dir.path}/latency')..createSync();
      final captureDir = Directory('${dir.path}/documents')..createSync();
      final imuDir = Directory('${dir.path}/imu')..createSync();
      final outDir = Directory('${dir.path}/out');
      final shared = <String>[];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            realTransportProvider.overrideWithValue(transport),
            lanDiscoveryProvider.overrideWithValue(
              () async => const <WmrWsEndpoint>[],
            ),
            launchAutoConnectEnabledProvider.overrideWithValue(false),
            latencyStoreProvider.overrideWith(
              (ref) => LatencyStore(latencyDir),
            ),
            captureStoreProvider.overrideWith(
              (ref) => CaptureStore(captureDir),
            ),
            imuLogStoreProvider.overrideWith((ref) => ImuLogStore(imuDir)),
            imuRecordingClockProvider.overrideWithValue(
              () => DateTime(2026, 11, 28, 12, 30, 0),
            ),
            bundleOutputDirectoryProvider.overrideWith((ref) async => outDir),
            bundleClockProvider.overrideWithValue(
              () => DateTime(2026, 11, 28, 12, 31, 0),
            ),
            bundleDeviceInfoProvider.overrideWithValue(
              () async => const BundleDeviceInfo(
                appVersion: '0.3.27+35',
                phone: 'Test Phone',
                androidVersion: 'Android 14 (API 34)',
              ),
            ),
            shareTestBundleProvider.overrideWithValue((path) async {
              shared.add(path);
            }),
            deviceEnvironmentProbeProvider.overrideWithValue(
              const _FakeEnvironmentProbe(),
            ),
          ],
          child: const MaterialApp(home: ConnectScreen()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Scan'));
      await tester.pump();
      await tester.pump();
      adapter.emitScanResult(
        const BleScanResult(deviceId: bleMac, name: 'WMR Bridge', rssi: -48),
      );
      await tester.pump();
      await tester.tap(find.text('Connect'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(find.text('State: connected, streaming'), findsOneWidget);

      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('imu-record-toggle')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text('Stop IMU log'), findsOneWidget);

      for (var i = 1; i <= 3; i++) {
        adapter.emitNotification(
          wmrBridgeBatchedCharUuid,
          _batch(leftSeq: i, rightSeq: i + 10),
          deviceId: bleMac,
        );
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('imu-record-toggle')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text('Record raw IMU'), findsOneWidget);
      expect(find.byKey(const Key('imu-record-status')), findsOneWidget);

      final zip = File('${outDir.path}/wmr-ext-20261128.zip');
      late List<int> zipBytes;
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('export-test-bundle')));
        for (var i = 0; i < 200 && shared.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        zipBytes = await zip.readAsBytes();
      });
      await tester.pump();

      final archive = ZipDecoder().decodeBytes(zipBytes);
      final imuEntries = archive.files
          .where((f) => f.name.startsWith('imu/') && f.name.endsWith('.wmrimu'))
          .toList();
      expect(imuEntries, hasLength(1));

      final imuBytes = Uint8List.fromList(imuEntries.single.content);
      final reader = WmrImuReader.open(imuBytes);
      expect(reader.header.stream, 14);
      expect(reader.corrupt, isFalse);
      expect(reader.truncatedTail, isFalse);
      expect(reader.entries.whereType<ImuLogSample>(), hasLength(6));
      expect(reader.entries.whereType<ImuLogStats>(), isNotEmpty);

      final forbidden = [
        utf8.encode(secretToken),
        utf8.encode(secretConfigKey),
        utf8.encode(secretConfigBlob),
        utf8.encode(bleMac),
        utf8.encode(bleMac.toLowerCase()),
      ];
      bool containsBytes(List<int> haystack, List<int> needle) {
        for (var i = 0; i <= haystack.length - needle.length; i++) {
          var match = true;
          for (var j = 0; j < needle.length; j++) {
            if (haystack[i + j] != needle[j]) {
              match = false;
              break;
            }
          }
          if (match) return true;
        }
        return false;
      }

      for (final file in ImuLogStore(imuDir).list()) {
        final bytes = File(file.path).readAsBytesSync();
        for (final needle in forbidden) {
          expect(
            containsBytes(bytes, needle),
            isFalse,
            reason: 'forbidden metadata found in ${file.name}',
          );
        }
      }
      for (final entry in imuEntries) {
        final bytes = entry.content as List<int>;
        for (final needle in forbidden) {
          expect(
            containsBytes(bytes, needle),
            isFalse,
            reason: 'forbidden metadata found in zip ${entry.name}',
          );
        }
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
