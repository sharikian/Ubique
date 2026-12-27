enum AutoTrafficKind { idle, interactive, bulk, realtime }

class AutoQualityPolicy {
  AutoTrafficKind _kind = AutoTrafficKind.idle;
  DateTime? _lastTraffic;
  DateTime? _lastRealtime;
  DateTime? _lastBulk;
  DateTime? _lastDownHeavy;
  int _downHeavyRounds = 0;
  DateTime? _lastSwitch;
  DateTime? _lastReply;
  DateTime? _rateAt;
  double _normalRate = 0;
  int _lowRateRounds = 0;
  final _skipped = <String, DateTime>{};
  DateTime? _confirmedAt;
  String? _candidate;
  int _confirmations = 0;

  AutoTrafficKind activity(DateTime now) {
    if (_recent(_lastRealtime, now, const Duration(seconds: 60))) {
      return AutoTrafficKind.realtime;
    }
    if (_recent(_lastBulk, now, const Duration(seconds: 35))) {
      return AutoTrafficKind.bulk;
    }
    if (_recent(_lastTraffic, now, const Duration(seconds: 45))) {
      return AutoTrafficKind.interactive;
    }
    return AutoTrafficKind.idle;
  }

  bool record(
    DateTime now, {
    required int download,
    required int upload,
    required bool realtime,
  }) {
    final previous = activity(now);
    final elapsed = _rateAt == null
        ? 0
        : now.difference(_rateAt!).inMilliseconds;
    _rateAt = now;
    if (elapsed < 250 ||
        elapsed > 4000 ||
        previous != AutoTrafficKind.bulk ||
        download < 4096 ||
        upload == 0 ||
        realtime) {
      _lowRateRounds = 0;
    } else {
      final rate = download * 1000 / elapsed;
      final falling = _normalRate >= 128 * 1024 && rate < _normalRate * 0.35;
      _lowRateRounds = falling ? _lowRateRounds + 1 : 0;
      _normalRate = _normalRate == 0 ? rate : _normalRate * 0.9 + rate * 0.1;
    }
    if (download + upload > 0) _lastTraffic = now;
    if (download > 0) _lastReply = now;
    if (realtime) _lastRealtime = now;
    final downHeavy = download >= 16 * 1024 && download >= upload * 3;
    if (downHeavy) {
      _downHeavyRounds =
          _recent(_lastDownHeavy, now, const Duration(seconds: 5))
          ? _downHeavyRounds + 1
          : 1;
      _lastDownHeavy = now;
    } else {
      _downHeavyRounds = 0;
    }
    if (download >= 96 * 1024 || upload >= 96 * 1024 || _downHeavyRounds >= 3)
      _lastBulk = now;
    final next = activity(now);
    if (next == _kind && next == previous) return _lowRateRounds == 4;
    _normalRate = 0;
    _lowRateRounds = 0;
    _kind = next;
    _candidate = null;
    _confirmations = 0;
    return true;
  }

  bool slowing(DateTime now) =>
      _lowRateRounds >= 4 && _recent(_rateAt, now, const Duration(seconds: 5));

  bool receiving(DateTime now) =>
      _recent(_lastReply, now, const Duration(seconds: 6));

  bool protected(DateTime now) => activity(now) == AutoTrafficKind.realtime;

  Duration interval(DateTime now) => switch (activity(now)) {
    AutoTrafficKind.idle => const Duration(minutes: 4),
    AutoTrafficKind.interactive => const Duration(seconds: 45),
    AutoTrafficKind.bulk => const Duration(seconds: 35),
    AutoTrafficKind.realtime => const Duration(seconds: 55),
  };

  void failed(String node, DateTime now) {
    if (penalty(node, now) == 0) {
      rejected(node, now.subtract(const Duration(minutes: 13)));
    }
  }

  void rejected(String node, DateTime now) {
    _skipped.remove(node);
    _skipped[node] = now;
    if (_skipped.length > 32) _skipped.remove(_skipped.keys.first);
    _candidate = null;
    _confirmations = 0;
  }

  int penalty(String node, DateTime now) {
    final at = _skipped[node];
    if (at == null) return 0;
    final age = now.difference(at).inMinutes;
    return age < 0 || age >= 15 ? 0 : (15 - age) * 100;
  }

  bool prefer({
    required DateTime now,
    required String node,
    required int activeDelay,
    required int candidateDelay,
    required int activeScore,
    required int candidateScore,
    bool degraded = false,
  }) {
    final kind = activity(now);
    final bulk = kind == AutoTrafficKind.bulk;
    final cooldown = degraded
        ? const Duration(seconds: 35)
        : const Duration(minutes: 2);
    final margin = degraded
        ? 35
        : bulk
        ? 50
        : 40;
    final better =
        kind != AutoTrafficKind.realtime &&
        kind != AutoTrafficKind.idle &&
        !_recent(_lastSwitch, now, cooldown) &&
        candidateDelay > 0 &&
        activeDelay - candidateDelay >= margin &&
        candidateDelay <= activeDelay * (degraded ? 0.85 : 0.75) &&
        candidateScore + penalty(node, now) + margin < activeScore;
    if (!better) {
      _candidate = null;
      _confirmations = 0;
      return false;
    }
    if (_candidate == node &&
        _recent(_confirmedAt, now, const Duration(seconds: 90))) {
      _confirmations++;
    } else {
      _candidate = node;
      _confirmations = 1;
    }
    _confirmedAt = now;
    return _confirmations >= 2;
  }

  void switched(DateTime now) {
    _lastSwitch = now;
    _lastReply = _rateAt = null;
    _normalRate = 0;
    _lowRateRounds = 0;
    _candidate = null;
    _confirmations = 0;
  }

  void reset() {
    _kind = AutoTrafficKind.idle;
    _lastTraffic = _lastRealtime = _lastBulk = _lastSwitch = null;
    _lastReply = _confirmedAt = _rateAt = null;
    _normalRate = 0;
    _lowRateRounds = 0;
    _lastDownHeavy = null;
    _downHeavyRounds = 0;
    _skipped.clear();
    _candidate = null;
    _confirmations = 0;
  }

  bool _recent(DateTime? at, DateTime now, Duration duration) =>
      at != null && !now.isBefore(at) && now.difference(at) < duration;
}
