import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wmr_companion_app/ui/bench/bench_controller.dart';
import 'package:wmr_companion_app/ui/bench/bench_run.dart';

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
}
