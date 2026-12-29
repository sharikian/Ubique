import 'dart:convert';

enum RouteMetric {
  probes,
  replies,
  totalDelayMs,
  maxDelayMs,
  realtime,
  failures,
  secondarySuccess,
  slow,
  downloadDrop,
  protectedRounds,
  betterRoute,
  failover,
  userSkip,
  routeErrors,
  unreachable,
  networkChanges,
  autoConnected,
  autoFailed,
  manualConnected,
  manualFailed,
  noCandidate,
  internetUnconfirmed,
  profileFailure,
  coreFailure,
  liveSwitched,
  liveSwitchFailed,
  requestedSwitched,
  requestedSwitchFailed,
}

class DailyRouteReport {
  final _days = <String, Map<int, List<int>>>{};
  static const _offset = Duration(hours: 3, minutes: 30);

  String dayOf(DateTime now) =>
      now.toUtc().add(_offset).toIso8601String().substring(0, 10);

  void add(DateTime now, RouteMetric metric, [int value = 1]) {
    final local = now.toUtc().add(_offset);
    final day = dayOf(now);
    final slot = local.hour * 2 + local.minute ~/ 30;
    final rows = _days.putIfAbsent(day, () => {});
    final row = rows.putIfAbsent(
      slot,
      () => List.filled(RouteMetric.values.length, 0),
    );
    final index = metric.index;
    if (metric == RouteMetric.maxDelayMs && value < row[index]) return;
    if (metric != RouteMetric.maxDelayMs) value += row[index];
    row[index] = value.clamp(0, index < 16 ? 99999999 : 65535);
    if (_days.length > 8) _days.remove(_days.keys.first);
  }

  List<int> _compact(int slot, List<int> values) {
    final row = [slot, 0];
    for (var i = 0; i < values.length; i++) {
      if (values[i] == 0) continue;
      row[1] |= 1 << i;
      row.add(values[i]);
    }
    return row;
  }

  Map<String, Object> _payload(String day, {bool compact = false}) => {
    if (compact) 'v': 2,
    'day': day,
    'rows': [
      for (final entry in _days[day]!.entries)
        compact
            ? _compact(entry.key, entry.value)
            : [entry.key, ...entry.value],
    ],
  };

  String serialize() =>
      jsonEncode([for (final day in _days.keys) _payload(day)]);

  void restore(String? raw) {
    if (raw == null || raw.length > 96000) return;
    try {
      final entries = jsonDecode(raw) as List;
      for (final item in entries.take(8)) {
        final day = item['day'] as String;
        final rows = item['rows'] as List;
        if (day.length != 10 || rows.length > 48) continue;
        final slots = <int, List<int>>{};
        for (final data in rows) {
          final row = List<int>.from(data as List);
          if (row.length == 17) {
            row.addAll(List.filled(RouteMetric.values.length - 16, 0));
          }
          if (row.length != RouteMetric.values.length + 1 ||
              row.first < 0 ||
              row.first >= 48 ||
              row.any((n) => n < 0 || n > 99999999) ||
              row.skip(17).any((n) => n > 65535))
            continue;
          slots[row.first] = row.sublist(1);
        }
        if (slots.isNotEmpty) _days[day] = slots;
      }
    } on Object {
      _days.clear();
    }
  }

  Map<String, Object>? completed(DateTime now) {
    final today = dayOf(now);
    final oldest = dayOf(now.subtract(const Duration(days: 7)));
    _days.removeWhere(
      (day, _) => day.compareTo(oldest) < 0 || day.compareTo(today) > 0,
    );
    for (final day in _days.keys) {
      if (day != today) return _payload(day, compact: true);
    }
    return null;
  }

  void acknowledge(String day) => _days.remove(day);

  void clear() => _days.clear();
}
