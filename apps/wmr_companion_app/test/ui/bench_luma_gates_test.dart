import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_companion_app/ui/bench/bench_controller.dart';
import 'package:wmr_companion_app/ui/bench/bench_run.dart';
import 'package:wmr_companion_app/ui/debug/debug_providers.dart';
import 'package:wmr_tracking/wmr_tracking.dart';

void main() {
  const lumaOnly = BenchMode.lumaOnlySteps;

  test('non-Luma runtime drops photo and Carina steps in every mode', () {
    for (final mode in BenchMode.values) {
      final steps = mode.stepsFor(lumaGates: false);
      expect(steps.where(lumaOnly.contains), isEmpty, reason: mode.id);
      expect(steps.last, BenchStep.export);
    }
  });

  test('Luma Ultra runtime keeps the original steps', () {
    for (final mode in BenchMode.values) {
      expect(mode.stepsFor(lumaGates: true), mode.steps);
    }
    expect(BenchMode.combined.steps, contains(BenchStep.carinaLeds));
    expect(BenchMode.threeDofOnly.steps, contains(BenchStep.photo));
  });

  for (final gates in [false, true]) {
    test('controller steps follow runtime (lumaGates=$gates)', () {
      final container = ProviderContainer(
        overrides: [benchLumaGatesProvider.overrideWithValue(gates)],
      );
      addTearDown(container.dispose);
      final state = container.read(benchControllerProvider);
      expect(state.lumaGates, gates);
      expect(
        state.steps.any(lumaOnly.contains),
        gates,
        reason: 'photo/Carina steps present only with Luma gates',
      );
    });
  }

  group('benchLumaGatesProvider mapping', () {
    ProviderContainer containerFor(
      DebugTrackingSource choice, {
      TrackingSource? source,
    }) {
      final c = ProviderContainer(
        overrides: [
          debugTrackingSourceProvider.overrideWith(
            () => _FixedTracking(
              DebugTrackingSelection(
                choice: choice,
                attachment: AsyncValue.data(
                  DebugTrackingAttachment(choice: choice, source: source),
                ),
              ),
            ),
          ),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('androidXr and xreal choices drop the gates', () {
      for (final choice in [
        DebugTrackingSource.androidXr,
        DebugTrackingSource.xreal,
      ]) {
        final c = containerFor(choice);
        expect(c.read(benchLumaGatesProvider), isFalse, reason: choice.name);
        expect(
          c.read(benchControllerProvider).steps.any(lumaOnly.contains),
          isFalse,
        );
      }
    });

    test('viture choice keeps the gates', () {
      final c = containerFor(DebugTrackingSource.viture);
      expect(c.read(benchLumaGatesProvider), isTrue);
      expect(c.read(benchControllerProvider).steps, contains(BenchStep.photo));
    });

    test('auto with a non-VITURE source drops, VITURE source keeps', () {
      expect(
        containerFor(
          DebugTrackingSource.auto,
          source: _Fake(TrackingVendor.androidXr),
        ).read(benchLumaGatesProvider),
        isFalse,
      );
      expect(
        containerFor(
          DebugTrackingSource.auto,
          source: _Fake(TrackingVendor.viture),
        ).read(benchLumaGatesProvider),
        isTrue,
      );
      expect(
        containerFor(DebugTrackingSource.auto).read(benchLumaGatesProvider),
        isTrue,
      );
    });
  });
}

class _Fake extends FakeTrackingSource {
  _Fake(this._vendor);
  final TrackingVendor _vendor;

  @override
  TrackingVendor get vendor => _vendor;
}

class _FixedTracking extends DebugTrackingSourceNotifier {
  _FixedTracking(this.selection);
  final DebugTrackingSelection selection;

  @override
  DebugTrackingSelection build() => selection;
}
