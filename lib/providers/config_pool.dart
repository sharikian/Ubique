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
  });

  final int? poolId;
  final bool manual;
  final String node;
  final Map<String, String> appChoices;
  final Set<int> sources;
  final Set<String> excludedNodes;

  ConfigSelection copyWith({
    int? poolId,
    bool? manual,
    String? node,
    Map<String, String>? appChoices,
    Set<int>? sources,
    Set<String>? excludedNodes,
  }) => ConfigSelection(
    poolId: poolId ?? this.poolId,
    manual: manual ?? this.manual,
    node: node ?? this.node,
    appChoices: appChoices ?? this.appChoices,
    sources: sources ?? this.sources,
    excludedNodes: excludedNodes ?? this.excludedNodes,
  );
}

final configSelectionProvider =
    NotifierProvider<ConfigSelectionNotifier, ConfigSelection>(
      ConfigSelectionNotifier.new,
    );

final configConnectingProvider = NotifierProvider<ConfigConnecting, bool>(
  ConfigConnecting.new,
);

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
        for (final entry in inclusions.entries) {
          if (entry.value) {
            excluded.remove(entry.key);
          } else {
            excluded.add(entry.key);
          }
        }
        final keepManual = !excluded.contains(current.node);
        return current.copyWith(
          excludedNodes: excluded,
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
