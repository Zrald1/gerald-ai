/// Pure-Dart decision table for Gerald's *idle-only* screen roaming.
///
/// The companion window must stay exactly where the user puts it while they
/// are using the machine; automatic screen roaming is only allowed once the
/// Windows session has been idle for [idleThreshold] (30 minutes). This class
/// holds no timers, no Win32 and no window handles, so every state transition
/// can be unit-tested without a native window.
class IdleRoamPolicy {
  factory IdleRoamPolicy({Duration idleThreshold = defaultIdleThreshold}) {
    assert(idleThreshold > Duration.zero);
    return IdleRoamPolicy._(idleThreshold);
  }

  const IdleRoamPolicy._(this.idleThreshold);

  /// Exactly how long the session must be idle before the window is allowed
  /// to start roaming on its own.
  static const Duration defaultIdleThreshold = Duration(minutes: 30);

  /// Idle time required before automatic roaming may start.
  final Duration idleThreshold;

  /// Whether the fast movement ticker should be running right now.
  ///
  /// Fails closed: a zero/negative/unavailable idle reading (which is what the
  /// Win32 probe returns when it cannot answer) never starts roaming, a drag
  /// always pauses it, and the permission flag ([roamingEnabled], the overlay's
  /// `roaming` state) must be on.
  bool shouldRoam({
    required Duration idleDuration,
    required bool roamingEnabled,
    required bool dragging,
  }) {
    if (dragging) return false;
    if (!roamingEnabled) return false;
    if (idleDuration <= Duration.zero) return false;
    return idleDuration >= idleThreshold;
  }

  /// Whether the window has to be snapped back to the user's home position
  /// after automatic roaming stops.
  ///
  /// Only applies when roaming actually displaced the window ([roamedAway]) and
  /// the user is not currently dragging it — a drag owns the window position.
  bool shouldRestoreHome({
    required bool roamedAway,
    required bool dragging,
  }) {
    if (dragging) return false;
    return roamedAway;
  }
}
