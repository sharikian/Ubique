import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ubique/common/constant.dart' show defaultTestUrl;
import 'package:ubique/models/models.dart';

class ConfigSelection {
  const ConfigSelection({
    this.poolId,
    this.manual = false,
    this.node = '',
    this.appChoices = const {},
    this.sources = const {},
    this.excludedNodes = const {},
    this.promotedNodes = const {},
  });

  final int? poolId;
  final bool manual;
  final String node;
  final Map<String, String> appChoices;
  final Set<int> sources;
  final Set<String> excludedNodes;
  final Set<String> promotedNodes;

  ConfigSelection copyWith({
    int? poolId,
    bool? manual,
    String? node,
    Map<String, String>? appChoices,
    Set<int>? sources,
    Set<String>? excludedNodes,
    Set<String>? promotedNodes,
  }) => ConfigSelection(
    poolId: poolId ?? this.poolId,
    manual: manual ?? this.manual,
    node: node ?? this.node,
    appChoices: appChoices ?? this.appChoices,
    sources: sources ?? this.sources,
    excludedNodes: excludedNodes ?? this.excludedNodes,
    promotedNodes: promotedNodes ?? this.promotedNodes,
  );
}

final configSelectionProvider =
    NotifierProvider<ConfigSelectionNotifier, ConfigSelection>(
      ConfigSelectionNotifier.new,
    );

typedef RouteHealthSample = ({
  String node,
  int delay,
  bool offline,
  bool uncertain,
});

final routeHealthProvider = NotifierProvider<RouteHealth, RouteHealthSample?>(
  RouteHealth.new,
);

class RouteHealth extends Notifier<RouteHealthSample?> {
  @override
  RouteHealthSample? build() => null;

  void reset({bool offline = false}) {
    state = offline
        ? (node: '', delay: 0, offline: true, uncertain: false)
        : null;
  }

  void sample(String node, int delay, {required bool uncertain}) {
    state = (node: node, delay: delay, offline: false, uncertain: uncertain);
  }
}

final configConnectingProvider = NotifierProvider<ConfigConnecting, bool>(
  ConfigConnecting.new,
);

final configCatalogRevisionProvider =
    NotifierProvider<ConfigCatalogRevision, int>(ConfigCatalogRevision.new);

class ConfigCatalogRevision extends Notifier<int> {
  @override
  int build() => 0;

  void markChanged() => state++;
}

final configCountriesProvider =
    NotifierProvider<ConfigCountries, Map<String, String>>(ConfigCountries.new);

class ConfigCountries extends Notifier<Map<String, String>> {
  static const _key = 'ubique.configCountries';
  Future<SharedPreferences>? _loading;

  @override
  Map<String, String> build() {
    Future.microtask(_preferences);
    return const {};
  }

  Future<SharedPreferences> _preferences() => _loading ??= _load();

  Future<SharedPreferences> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final entries = prefs.getStringList(_key) ?? const [];
    if (ref.mounted) {
      state = {
        for (final entry in entries)
          if (entry.length > 3 && entry[2] == ':')
            entry.substring(3): entry.substring(0, 2),
      };
    }
    return prefs;
  }

  Future<void> putAll(Map<String, String> countries) async {
    if (countries.isEmpty) return;
    final prefs = await _preferences();
    if (!ref.mounted) return;
    final next = {...state};
    for (final entry in countries.entries) {
      if (next[entry.key] == entry.value) continue;
      next.remove(entry.key);
      next[entry.key] = entry.value;
    }
    if (next.length > 2048) {
      final old = next.keys.take(next.length - 2048).toList();
      old.forEach(next.remove);
    }
    state = next;
    await prefs.setStringList(_key, [
      for (final entry in next.entries) '${entry.value}:${entry.key}',
    ]);
  }
}

class ConfigConnecting extends Notifier<bool> {
  @override
  bool build() => false;

  set active(bool value) => state = value;
}

class ConfigSelectionNotifier extends Notifier<ConfigSelection> {
  static const _key = 'ubique.configSelection';
  Future<void>? _loading;

  @override
  ConfigSelection build() => const ConfigSelection();

  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      state = ConfigSelection(
        poolId: data['poolId'] as int?,
        manual: data['manual'] == true,
        node: data['node'] as String? ?? '',
        sources: (data['sources'] as List? ?? []).whereType<int>().toSet(),
        excludedNodes: (data['excludedNodes'] as List? ?? [])
            .whereType<String>()
            .toSet(),
        promotedNodes:
            (data['promotedNodes'] as List?)?.whereType<String>().toSet() ??
            {
              if (data['node'] case final String id
                  when data['manual'] == true && id.isNotEmpty)
                id,
              for (final id
                  in (data['apps'] as Map? ?? {}).values.whereType<String>())
                if (id.isNotEmpty) id,
            },
        appChoices: Map<String, String>.from(data['apps'] as Map? ?? {}),
      );
    } on FormatException {
      return;
    } on TypeError {
      return;
    }
  }

  Future<void> _update(ConfigSelection Function(ConfigSelection) update) async {
    await ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    final next = update(state);
    state = next;
    await prefs.setString(
      _key,
      jsonEncode({
        'poolId': next.poolId,
        'manual': next.manual,
        'node': next.node,
        'sources': next.sources.toList(),
        'excludedNodes': next.excludedNodes.toList(),
        'promotedNodes': next.promotedNodes.toList(),
        'apps': next.appChoices,
      }),
    );
  }

  Future<void> setManual(bool value) =>
      _update((current) => current.copyWith(manual: value));

  Future<void> setPoolId(int id) =>
      _update((current) => current.copyWith(poolId: id));

  Future<void> setNode(String id) =>
      _update((current) => current.copyWith(node: id, manual: true));

  Future<void> setSources(Set<int> ids) =>
      _update((current) => current.copyWith(sources: ids));

  Future<void> setNodeInclusions(Map<String, bool> inclusions) =>
      _update((current) {
        final excluded = {...current.excludedNodes};
        final promoted = {...current.promotedNodes};
        for (final entry in inclusions.entries) {
          if (entry.value) {
            excluded.remove(entry.key);
            promoted.add(entry.key);
          } else {
            excluded.add(entry.key);
            promoted.remove(entry.key);
          }
        }
        final keepManual = !excluded.contains(current.node);
        return current.copyWith(
          excludedNodes: excluded,
          promotedNodes: promoted,
          manual: current.manual && keepManual,
        );
      });

  Future<void> setApp(String package, String? node) => _update((current) {
    final apps = {...current.appChoices};
    if (node == null) {
      apps.remove(package);
    } else if (apps.containsKey(package) || apps.length < 3) {
      apps[package] = node;
    }
    return current.copyWith(appChoices: apps);
  });
}

const configPoolGroup = 'Ubique Default';
const configPoolAutoGroup = 'Ubique Auto';
const configPoolMarker = 'x-ubique-config-pool';

String configAppGroup(String package) => 'Ubique App $package';

String configProbeUrlOf(String configured) =>
    configured.isEmpty || configured == defaultTestUrl
    ? 'https://cp.cloudflare.com/generate_204'
    : configured;

final appSessionTrafficProvider =
    NotifierProvider<AppSessionTraffic, Map<String, Traffic>>(
      AppSessionTraffic.new,
    );

class AppSessionTraffic extends Notifier<Map<String, Traffic>> {
  @override
  Map<String, Traffic> build() => const {};

  void clear() => state = const {};

  void add(ConnectionLog log, Map<String, RequestTraffic> traffic) {
    final next = {...state};
    var changed = false;
    for (final entry in traffic.entries) {
      final previous = log.lastOf(entry.key);
      if (previous == null || previous.metadata.process.isEmpty) continue;
      final up = entry.value.upload - previous.upload;
      final down = entry.value.download - previous.download;
      if (up <= 0 && down <= 0) continue;
      final owner = previous.metadata.process;
      if (next.length >= 512 && !next.containsKey(owner)) continue;
      final total = next[owner] ?? const Traffic();
      next[owner] = Traffic(
        up: total.up + (up > 0 ? up : 0),
        down: total.down + (down > 0 ? down : 0),
      );
      changed = true;
    }
    if (changed) state = next;
  }
}
