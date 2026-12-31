import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/window/idle_roam_policy.dart';

void main() {
  final policy = IdleRoamPolicy();

  group('IdleRoamPolicy.threshold', () {
    test('defaults to exactly thirty minutes', () {
      expect(policy.idleThreshold, const Duration(minutes: 30));
      expect(policy.idleThreshold, const Duration(seconds: 1800));
    });

    test('rejects a non-positive threshold', () {
      expect(
        () => IdleRoamPolicy(idleThreshold: Duration.zero),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('IdleRoamPolicy.shouldRoam', () {
    test('does not roam while the user is active', () {
      expect(
        policy.shouldRoam(
          idleDuration: Duration.zero,
          roamingEnabled: true,
          dragging: false,
        ),
        isFalse,
      );
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(minutes: 29),
          roamingEnabled: true,
          dragging: false,
        ),
        isFalse,
      );
    });

    test('starts roaming exactly at the threshold', () {
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(minutes: 29, seconds: 59),
          roamingEnabled: true,
          dragging: false,
        ),
        isFalse,
      );
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(minutes: 30),
          roamingEnabled: true,
          dragging: false,
        ),
        isTrue,
      );
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(hours: 3),
          roamingEnabled: true,
          dragging: false,
        ),
        isTrue,
      );
    });

    test('stops promptly once input resumes', () {
      // One second of idle after 30+ minutes of idle: activity came back.
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(seconds: 1),
          roamingEnabled: true,
          dragging: false,
        ),
        isFalse,
      );
    });

    test('requires roaming permission', () {
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(hours: 1),
          roamingEnabled: false,
          dragging: false,
        ),
        isFalse,
      );
    });

    test('is always paused while dragging', () {
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(hours: 1),
          roamingEnabled: true,
          dragging: true,
        ),
        isFalse,
      );
    });

    test('fails closed on a zero or negative idle reading', () {
      for (final idle in const [
        Duration.zero,
        Duration(milliseconds: -1),
        Duration(seconds: -1800),
      ]) {
        expect(
          policy.shouldRoam(
            idleDuration: idle,
            roamingEnabled: true,
            dragging: false,
          ),
          isFalse,
          reason: 'idle=$idle must be treated as active',
        );
      }
    });
  });

  group('IdleRoamPolicy.shouldRestoreHome', () {
    test('restores only when roaming displaced the window', () {
      expect(
        policy.shouldRestoreHome(roamedAway: true, dragging: false),
        isTrue,
      );
      expect(
        policy.shouldRestoreHome(roamedAway: false, dragging: false),
        isFalse,
      );
    });

    test('never restores while the user is dragging', () {
      expect(
        policy.shouldRestoreHome(roamedAway: true, dragging: true),
        isFalse,
      );
    });
  });

  group('IdleRoamPolicy — simulated session', () {
    /// Mirrors the shell's state machine: idle poll every second, drag flag,
    /// permission flag, and a `roamedAway` latch that a restore clears.
    test('stays put while active, roams after 30 min idle, restores on input',
        () {
      var roamedAway = false;
      var roamTicks = 0;
      var restores = 0;

      void evaluate(Duration idle, {bool enabled = true, bool dragging = false}) {
        final roam = policy.shouldRoam(
          idleDuration: idle,
          roamingEnabled: enabled,
          dragging: dragging,
        );
        if (roam) {
          roamTicks++;
          roamedAway = true;
          return;
        }
        if (policy.shouldRestoreHome(
          roamedAway: roamedAway,
          dragging: dragging,
        )) {
          restores++;
        }
        roamedAway = false;
      }

      // 1. User is working: 29 minutes of activity, one poll per second.
      for (var second = 1; second <= 29 * 60; second++) {
        evaluate(Duration(seconds: second));
      }
      expect(roamTicks, 0, reason: 'never moves while the user is active');
      expect(restores, 0);

      // 2. Idle crosses the threshold: roaming begins and keeps ticking.
      evaluate(const Duration(minutes: 30));
      evaluate(const Duration(minutes: 30, seconds: 1));
      expect(roamTicks, 2);
      expect(roamedAway, isTrue);

      // 3. The user comes back: the very next poll stops it and goes home.
      evaluate(const Duration(seconds: 1));
      expect(roamTicks, 2, reason: 'no coasting after input returns');
      expect(restores, 1, reason: 'window snapped back to home');
      expect(roamedAway, isFalse);

      // 4. Back to work: nothing else happens.
      evaluate(Duration.zero);
      evaluate(const Duration(seconds: 5));
      expect(roamTicks, 2);
      expect(restores, 1);
    });

    test('a drag pauses roaming and does not trigger a home restore', () {
      var restores = 0;
      var roamedAway = true; // roaming had displaced the window

      final dragging = policy.shouldRoam(
        idleDuration: const Duration(hours: 1),
        roamingEnabled: true,
        dragging: true,
      );
      expect(dragging, isFalse);
      if (policy.shouldRestoreHome(roamedAway: roamedAway, dragging: true)) {
        restores++;
      }
      expect(restores, 0, reason: 'the drag owns the window position');
    });

    test('turning permission off mid-roam stops movement', () {
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(minutes: 45),
          roamingEnabled: true,
          dragging: false,
        ),
        isTrue,
      );
      expect(
        policy.shouldRoam(
          idleDuration: const Duration(minutes: 45),
          roamingEnabled: false,
          dragging: false,
        ),
        isFalse,
      );
    });
  });
}
