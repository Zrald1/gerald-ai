import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/models/companion_state.dart';

void main() {
  group('CompanionState defaults', () {
    test('starts spinning, Studio Card, always-on-top, not roaming', () {
      final state = CompanionState();
      addTearDown(state.dispose);

      expect(state.spinning, isTrue);
      expect(state.spinningNotifier.value, isTrue);
      expect(state.roaming, isFalse);
      expect(state.alwaysOnTop, isTrue);
      expect(state.studioBackdrop, isTrue);
      expect(state.backdropChanges, 0);
      expect(state.alwaysOnTopChanges, 0);
    });

    test('accepts explicit initial values', () {
      final state = CompanionState(
        spinning: false,
        roaming: true,
        alwaysOnTop: false,
        studioBackdrop: false,
      );
      addTearDown(state.dispose);

      expect(state.spinning, isFalse);
      expect(state.spinningNotifier.value, isFalse);
      expect(state.roaming, isTrue);
      expect(state.alwaysOnTop, isFalse);
      expect(state.studioBackdrop, isFalse);
    });
  });

  group('spinning toggle', () {
    test('keeps spinningNotifier in sync and notifies listeners', () {
      final state = CompanionState();
      addTearDown(state.dispose);
      var notifications = 0;
      state.addListener(() => notifications++);

      state.toggleSpinning();
      expect(state.spinning, isFalse);
      expect(state.spinningNotifier.value, isFalse);
      expect(notifications, 1);

      state.toggleSpinning();
      expect(state.spinning, isTrue);
      expect(state.spinningNotifier.value, isTrue);
      expect(notifications, 2);
    });

    test('setSpinning with the same value is a no-op', () {
      final state = CompanionState();
      addTearDown(state.dispose);
      var notifications = 0;
      state.addListener(() => notifications++);

      state.setSpinning(true);
      expect(notifications, 0);

      state.setSpinning(false);
      state.setSpinning(false);
      expect(notifications, 1);
      expect(state.spinningNotifier.value, isFalse);
    });

    test('spinningNotifier fires its own listeners', () {
      final state = CompanionState();
      addTearDown(state.dispose);
      final seen = <bool>[];
      state.spinningNotifier.addListener(
        () => seen.add(state.spinningNotifier.value),
      );

      state.setSpinning(false);
      state.setSpinning(true);

      expect(seen, [false, true]);
    });
  });

  group('roaming toggle', () {
    test('flips roaming without touching native change counters', () {
      final state = CompanionState();
      addTearDown(state.dispose);

      state.toggleRoaming();
      expect(state.roaming, isTrue);
      expect(state.backdropChanges, 0);
      expect(state.alwaysOnTopChanges, 0);

      state.setRoaming(false);
      expect(state.roaming, isFalse);
    });
  });

  group('alwaysOnTop toggle', () {
    test('counts real changes only', () {
      final state = CompanionState();
      addTearDown(state.dispose);

      state.toggleAlwaysOnTop();
      expect(state.alwaysOnTop, isFalse);
      expect(state.alwaysOnTopChanges, 1);

      // Same value again: no native reapply, no counter bump.
      state.setAlwaysOnTop(false);
      expect(state.alwaysOnTopChanges, 1);

      state.setAlwaysOnTop(true);
      expect(state.alwaysOnTop, isTrue);
      expect(state.alwaysOnTopChanges, 2);
    });
  });

  group('studioBackdrop toggle', () {
    test('counts real changes so the shell can reconfigure transparency', () {
      final state = CompanionState();
      addTearDown(state.dispose);
      var notifications = 0;
      state.addListener(() => notifications++);

      state.toggleStudioBackdrop();
      expect(state.studioBackdrop, isFalse);
      expect(state.backdropChanges, 1);
      expect(notifications, 1);

      state.setStudioBackdrop(false);
      expect(state.backdropChanges, 1);
      expect(notifications, 1);

      state.setStudioBackdrop(true);
      expect(state.studioBackdrop, isTrue);
      expect(state.backdropChanges, 2);
      expect(notifications, 2);
    });
  });

  test('independent toggles do not interfere', () {
    final state = CompanionState();
    addTearDown(state.dispose);

    state.toggleSpinning();
    state.toggleRoaming();
    state.toggleAlwaysOnTop();
    state.toggleStudioBackdrop();

    expect(state.spinning, isFalse);
    expect(state.spinningNotifier.value, isFalse);
    expect(state.roaming, isTrue);
    expect(state.alwaysOnTop, isFalse);
    expect(state.studioBackdrop, isFalse);
  });
}
