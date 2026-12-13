import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ubique/models/models.dart';

final trafficHistoryProvider = ChangeNotifierProvider<TrafficHistory>(
  (ref) => TrafficHistory(),
);

class TrafficHistory extends ChangeNotifier {
  TrafficHistory() {
    _ready = _load();
  }

  static const _key = 'trafficHistoryV1';
  late final Future<void> _ready;
  Future<void> _writes = Future.value();
  Timer? _pendingSave;
  bool _disposed = false;
  final Map<String, Map<String, Traffic>> _days = {};
  final Map<String, Traffic> _last = {};

  Future<void> _load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_key);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      for (final day in data.entries) {
        final profiles = day.value as Map<String, dynamic>;
        _days[day.key] = {
          for (final entry in profiles.entries)
            entry.key: Traffic.fromJson(
              Map<String, Object?>.from(entry.value as Map),
            ),
        };
      }
      if (!_disposed) notifyListeners();
    } catch (_) {
      // A damaged history does not prevent live traffic from working.
    }
  }

  Future<void> record(
    Map<String, ({String node, Traffic total})> samples,
    DateTime now,
  ) async {
    await _ready;
    var changed = false;
    for (final entry in samples.entries) {
      final total = entry.value.total;
      final previous = _last[entry.key] ?? const Traffic();
      final up = total.up >= previous.up ? total.up - previous.up : total.up;
      final down = total.down >= previous.down
          ? total.down - previous.down
          : total.down;
      _last[entry.key] = total;
      if (up == 0 && down == 0) continue;
      final nodes = _days.putIfAbsent(_day(now), () => {});
      final current = nodes[entry.value.node] ?? const Traffic();
      nodes[entry.value.node] = Traffic(
        up: current.up + up,
        down: current.down + down,
      );
      changed = true;
    }
    if (changed && !_disposed) {
      notifyListeners();
      _pendingSave ??= Timer(const Duration(seconds: 4), () {
        _pendingSave = null;
        unawaited(_save());
      });
    }
  }

  Future<void> close(Set<String> connections) async {
    await _ready;
    for (final id in connections) {
      _last.remove(id);
    }
  }

  Map<String, Traffic> totals({DateTime? since}) {
    final result = <String, Traffic>{};
    final first = since == null ? null : _day(since);
    for (final day in _days.entries) {
      if (first != null && day.key.compareTo(first) < 0) continue;
      for (final entry in day.value.entries) {
        final current = result[entry.key] ?? const Traffic();
        result[entry.key] = Traffic(
          up: current.up + entry.value.up,
          down: current.down + entry.value.down,
        );
      }
    }
    return result;
  }

  Future<void> reset() async {
    await _ready;
    _days.clear();
    if (!_disposed) notifyListeners();
    await flush();
  }

  Future<void> flush() async {
    _pendingSave?.cancel();
    _pendingSave = null;
    await _save();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_pendingSave != null) unawaited(flush());
    super.dispose();
  }

  Future<void> _save() {
    final data = jsonEncode({
      for (final day in _days.entries)
        day.key: {
          for (final entry in day.value.entries)
            entry.key: entry.value.toJson(),
        },
    });
    _writes = _writes
        .then((_) async {
          final preferences = await SharedPreferences.getInstance();
          await preferences.setString(_key, data);
        })
        .catchError((Object _) {});
    return _writes;
  }

  static String _day(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
}
