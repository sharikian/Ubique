enum AutoTrafficKind { idle, interactive, bulk, realtime }

class AutoQualityPolicy {
  AutoTrafficKind _kind = AutoTrafficKind.idle;
  DateTime? _lastTraffic;
  DateTime? _lastRealtime;
  DateTime? _lastBulk;
  DateTime? _lastDownHeavy;
  int _downHeavyRounds = 0;
  DateTime? _lastSwitch;
  DateTime? _lastGoodput;
  DateTime? _lastPoolRefresh;
  final _goodput = <String, ({DateTime at, int? bytesPerSecond})>{};
  String? _candidate;
  int _confirmations = 0;

  AutoTrafficKind activity(DateTime now) {
    if (_recent(_lastRealtime, now, const Duration(seconds: 25))) {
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
    if (download + upload > 0) _lastTraffic = now;
    if (realtime) _lastRealtime = now;
    final downHeavy = download >= 16 * 1024 && download >= upload * 3;
    if (downHeavy) {
      _downHeavyRounds = _recent(_lastDownHeavy, now, const Duration(seconds: 5))
          ? _downHeavyRounds + 1 : 1;
      _lastDownHeavy = now;
    } else {
      _downHeavyRounds = 0;
    }
    if (download >= 96 * 1024 || upload >= 96 * 1024 || _downHeavyRounds >= 3) _lastBulk = now;
    final next = activity(now);
    if (next == _kind && next == previous) return false;
    _kind = next;
    _candidate = null;
    _confirmations = 0;
    return true;
  }

  Duration interval(DateTime now) => switch (activity(now)) {
    AutoTrafficKind.idle => const Duration(minutes: 8),
    AutoTrafficKind.interactive => const Duration(seconds: 55),
    AutoTrafficKind.bulk => const Duration(seconds: 45),
    AutoTrafficKind.realtime => const Duration(seconds: 100),
  };

  bool maySampleGoodput(DateTime now) {
    if (activity(now) != AutoTrafficKind.bulk ||
        _recent(_lastGoodput, now, const Duration(minutes: 3)))
      return false;
    _lastGoodput = now;
    return true;
  }

  bool mayRefreshPool(DateTime now) {
    final kind = activity(now);
    if ((kind != AutoTrafficKind.interactive && kind != AutoTrafficKind.bulk) ||
        _recent(_lastPoolRefresh, now, const Duration(minutes: 5)))
      return false;
    _lastPoolRefresh = now;
    return true;
  }

  DateTime goodputSampledAt(String node) =>
      _goodput[node]?.at ?? DateTime.fromMillisecondsSinceEpoch(0);

  void recordGoodput(String node, DateTime now, int? bytesPerSecond) {
    _goodput[node] = (at: now, bytesPerSecond: bytesPerSecond);
  }

  int? recentGoodput(String node, DateTime now) {
    final sample = _goodput[node];
    return sample != null && _recent(sample.at, now, const Duration(minutes: 4))
        ? sample.bytesPerSecond
        : null;
  }

  bool prefer({
    required DateTime now,
    required String node,
    required int activeDelay,
    required int candidateDelay,
    required int activeScore,
    required int candidateScore,
    int? activeGoodput,
    int? candidateGoodput,
    bool degraded = false,
  }) {
    final kind = activity(now);
    final realtime = kind == AutoTrafficKind.realtime;
    final bulk = kind == AutoTrafficKind.bulk;
    final cooldown = realtime
        ? const Duration(minutes: 3)
        : const Duration(seconds: 75);
    if (_recent(_lastSwitch, now, cooldown) && !degraded) return false;
    final faster =
        activeDelay - candidateDelay >= (realtime ? 35 : 25) &&
        candidateDelay <= activeDelay * (realtime ? 0.75 : 0.82) &&
        candidateScore + (realtime ? 45 : 25) < activeScore;
    final healthier =
        candidateScore + (realtime ? 80 : 65) < activeScore &&
        candidateDelay <= activeDelay + (realtime ? 10 : 35);
    final muchFasterDownload =
        bulk &&
        activeGoodput != null &&
        activeGoodput > 0 &&
        candidateGoodput != null &&
        candidateGoodput > 0 &&
        candidateGoodput >= activeGoodput * 1.6 &&
        candidateGoodput - activeGoodput >= 64 * 1024 &&
        candidateDelay <= activeDelay + 180 &&
        candidateScore <= activeScore + 200;
    final slowerDownload =
        bulk &&
        activeGoodput != null &&
        activeGoodput > 0 &&
        candidateGoodput != null &&
        candidateGoodput > 0 &&
        candidateGoodput < activeGoodput * 0.8;
    final better =
        muchFasterDownload || (!slowerDownload && (faster || healthier));
    if (!better) {
      _candidate = null;
      _confirmations = 0;
      return false;
    }
    if (_candidate == node) {
      _confirmations++;
    } else {
      _candidate = node;
      _confirmations = 1;
    }
    return muchFasterDownload || (degraded && !realtime) || _confirmations >= 2;
  }

  void switched(DateTime now) {
    _lastSwitch = now;
    _candidate = null;
    _confirmations = 0;
  }

  void reset() {
    _kind = AutoTrafficKind.idle;
    _lastTraffic = _lastRealtime = _lastBulk = _lastSwitch = null;
    _lastPoolRefresh = null;
    _lastDownHeavy = null;
    _downHeavyRounds = 0;
    _goodput.clear();
    _candidate = null;
    _confirmations = 0;
  }

  bool _recent(DateTime? at, DateTime now, Duration duration) =>
      at != null && !now.isBefore(at) && now.difference(at) < duration;
}
