part of '../action.dart';

typedef StagedConfigSource = ({
  Profile original,
  Profile staged,
  List<int> baseline,
});

typedef ConfigNode = ({
  String id,
  String name,
  Profile source,
  bool local,
  Map<String, dynamic> definition,
});

typedef _ProbeHealth = ({
  int delay,
  int time,
  int failures,
  double mean,
  double deviation,
  double successRate,
  int samples,
});

class _ConfigProbeCache {
  static const _ttl = Duration(hours: 2);
  static const _historyTtl = Duration(days: 1);
  static final _ConfigProbeCache instance = _ConfigProbeCache();
  final Map<String, _ProbeHealth> _entries = {};
  final Map<String, Future<({Delay delay, String? country})>> _inFlight = {};
  Future<void>? _loading;
  Future<void> _writing = Future.value();
  String _network = 'unknown';
  int _generation = 0;
  bool _dirty = false;

  void setNetwork(String key) {
    _network = key.toMd5();
    _generation++;
  }

  Future<void> load() => _loading ??= _read();

  Future<File> _file() async =>
      File(join(await appPath.homeDirPath, 'config-probe-cache.json'));

  Future<void> _read() async {
    try {
      final decoded = jsonDecode(await (await _file()).readAsString());
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (entry.key is! String ||
            value is! List ||
            value.length < 2 ||
            value[0] is! int ||
            value[1] is! int)
          continue;
        final delay = value[0] as int;
        final time = value[1] as int;
        double numberAt(int index, double fallback) =>
            value.length > index && value[index] is num
            ? (value[index] as num).toDouble()
            : fallback;
        final health = (
          delay: delay,
          time: time,
          failures: numberAt(2, 0).round().clamp(0, 6),
          mean: numberAt(3, delay > 0 ? delay.toDouble() : 0),
          deviation: numberAt(4, 0).clamp(0, 30000).toDouble(),
          successRate: numberAt(5, delay > 0 ? 1 : 0).clamp(0, 1).toDouble(),
          samples: numberAt(6, 1).round().clamp(1, 1000),
        );
        if (health.mean.isFinite &&
            health.deviation.isFinite &&
            health.successRate.isFinite)
          _entries[entry.key as String] = health;
      }
    } on Exception {
      return;
    }
  }

  String _legacyKey(String url, String id) => '${url.toMd5()}:$id';
  String _key(String url, String id) => '$_network:${_legacyKey(url, id)}';
  String _flightKey(String key) => '$_generation:$key';

  bool _within(int time, Duration duration) {
    final age = DateTime.now().millisecondsSinceEpoch - time;
    return age >= 0 && age < duration.inMilliseconds;
  }

  _ProbeHealth? recent(String url, String id) {
    final entry = _entries[_key(url, id)];
    return entry != null && _within(entry.time, _historyTtl) ? entry : null;
  }

  int? delay(String url, String id) {
    final entry = recent(url, id);
    if (entry == null || entry.delay <= 0 || !_within(entry.time, _ttl))
      return null;
    return entry.delay;
  }

  int score(String url, String id) {
    final entry = recent(url, id);
    if (entry == null) {
      final hint = _entries[_legacyKey(url, id)];
      return hint != null && hint.delay > 0 && _within(hint.time, _historyTtl)
          ? 20000 + hint.delay
          : 100000;
    }
    if (isDead(url, id)) return 300000;
    if (entry.delay <= 0) return 200000 + entry.failures;
    return (entry.mean +
            entry.deviation * 1.5 +
            (1 - entry.successRate) * 500 +
            (entry.samples < 3 ? 30 : 0))
        .round();
  }

  Duration _retry(_ProbeHealth entry) {
    const minutes = [0, 2, 5, 20, 60, 360, 1440];
    return Duration(
      minutes: minutes[entry.failures.clamp(1, 6)],
      seconds: entry.time % 47,
    );
  }

  void recordFailure(String url, String id, int delay) {
    if (delay < 0) _put(_key(url, id), delay);
  }

  bool isDead(String url, String id) {
    final entry = recent(url, id);
    return entry != null &&
        entry.failures >= 3 &&
        _within(entry.time, _retry(entry));
  }

  bool needsBackgroundProbe(String url, String id) {
    final key = _key(url, id);
    final entry = recent(url, id);
    final stable =
        entry != null &&
        entry.samples >= 3 &&
        entry.successRate >= 0.9 &&
        entry.deviation < 60;
    return !_inFlight.containsKey(_flightKey(key)) &&
        (entry == null ||
            !_within(
              entry.time,
              entry.delay <= 0
                  ? _retry(entry)
                  : stable
                  ? _ttl
                  : const Duration(minutes: 30),
            ));
  }

  int fastTimeout(String url, String id, int maximum) {
    final entry = recent(url, id);
    if (entry == null || entry.delay <= 0 || entry.mean > 650) return maximum;
    return (entry.mean * 2 + entry.deviation * 4 + 500)
        .round()
        .clamp(800, 2400)
        .clamp(1, maximum);
  }

  Future<({Delay delay, String? country})> measure(
    String url,
    String id,
    Future<({Delay delay, String? country})> Function() test, {
    required bool Function() accept,
    bool recordFailure = true,
  }) {
    final key = _key(url, id);
    final flight = _flightKey(key);
    return _inFlight.putIfAbsent(flight, () async {
      try {
        final result = await test();
        final value = result.delay.value;
        if (accept() && value != null && (value > 0 || recordFailure)) {
          _put(key, value);
        }
        return result;
      } finally {
        _inFlight.remove(flight);
      }
    });
  }

  void _put(String key, int delay) {
    final previous = _entries[key];
    final old = previous != null && _within(previous.time, _historyTtl)
        ? previous
        : null;
    final successful = delay > 0;
    final sample = successful ? delay.toDouble() : 0.0;
    final oldMean = old?.mean ?? sample;
    final mean = successful
        ? (oldMean <= 0 ? sample : oldMean * 0.75 + sample * 0.25)
        : oldMean;
    final deviation = successful && oldMean > 0
        ? (old?.deviation ?? 0) * 0.75 + (sample - oldMean).abs() * 0.25
        : (old?.deviation ?? 0.0);
    final successRate = old == null
        ? (successful ? 1.0 : 0.0)
        : old.successRate * 0.8 + (successful ? 0.2 : 0);
    _entries.remove(key);
    _entries[key] = (
      delay: delay,
      time: DateTime.now().millisecondsSinceEpoch,
      failures: successful ? 0 : ((old?.failures ?? 0) + 1).clamp(1, 6),
      mean: mean,
      deviation: deviation,
      successRate: successRate,
      samples: ((old?.samples ?? 0) + 1).clamp(1, 1000),
    );
    _dirty = true;
    while (_entries.length > 4096) {
      _entries.remove(_entries.keys.first);
    }
  }

  Future<void> save() {
    if (!_dirty) return _writing;
    _dirty = false;
    _writing = _writing.then((_) async {
      try {
        await (await _file()).writeAsStringAtomically(
          jsonEncode({
            for (final entry in _entries.entries)
              entry.key: [
                entry.value.delay,
                entry.value.time,
                entry.value.failures,
                entry.value.mean,
                entry.value.deviation,
                entry.value.successRate,
                entry.value.samples,
              ],
          }),
        );
      } on Exception {
        _dirty = true;
      }
    });
    return _writing;
  }
}

String _configNodeId(Map<String, dynamic> definition) {
  final keys = definition.keys.where((key) => key != 'name').toList()..sort();
  return 'ubq-${jsonEncode({for (final key in keys) key: definition[key]}).toMd5()}';
}

bool _standaloneConfig(Map<String, dynamic> definition) =>
    !const {
      'direct',
      'reject',
      'reject-drop',
      'pass',
      'dns',
      'compatible',
      'rematch',
    }.contains(definition['type']?.toString().toLowerCase()) &&
    !definition.entries.any(
      (item) =>
          item.key.toLowerCase().replaceAll('_', '-') == 'dialer-proxy' &&
          item.value != null &&
          item.value != '',
    );

extension ConfigPoolAction on ProfilesAction {
  Future<
    ({
      List<ConfigNode> nodes,
      Set<int> local,
      Set<int> managed,
      List<Profile> subscriptions,
    })
  >
  readConfigPool({
    Map<int, Profile> replacements = const {},
    bool includeExcluded = false,
    bool includePersonalSubscriptions = false,
  }) async {
    final notifier = _configRef.read(configSelectionProvider.notifier);
    await notifier.ensureLoaded();
    final selection = _configRef.read(configSelectionProvider);
    final managed = control.knownManagedProfileIds;
    final liveManaged = {
      if (control.managedConsent)
        for (final item in control.availableManagedSubscriptions)
          if (control.managedProfileId(item.id) case final id?) id,
    };
    final local = <int>{};
    final nodes = <String, ConfigNode>{};
    final subscriptions = <Profile>[];
    for (final profile in _configRef.read(profilesProvider)) {
      if (profile.id == selection.poolId ||
          profile.type == ProfileType.custom) {
        continue;
      }
      final remote = profile.type == ProfileType.url;
      if (managed.contains(profile.id) && !liveManaged.contains(profile.id)) {
        continue;
      }
      final selected = remote || selection.sources.contains(profile.id);
      if (!selected &&
          (profile.type != ProfileType.file || profile.scriptId != null)) {
        continue;
      }
      if (remote) {
        subscriptions.add(profile);
        if (!includePersonalSubscriptions && selection.promotedNodes.isEmpty) {
          continue;
        }
      }
      final file = await (replacements[profile.id] ?? profile).file;
      final Object? raw;
      try {
        raw = await compute(loadPlainYaml, await file.readAsString());
      } on Exception {
        continue;
      }
      if (raw is! Map<String, Object?> || raw['proxies'] is! List) continue;
      final groupName = profile.currentGroupName;
      final imported =
          profile.type == ProfileType.file &&
          profile.scriptId == null &&
          (raw[configPoolMarker] == 'import' ||
              raw.keys.every((key) => key == 'proxies') ||
              (groupName?.startsWith(defaultAutoProfileGroupName) == true &&
                  raw.keys.every(
                    (key) => const {
                      'proxies',
                      'proxy-groups',
                      'rules',
                    }.contains(key),
                  )));
      if (imported) local.add(profile.id);
      if (!selected && !imported) continue;
      for (final item in (raw['proxies']! as List).whereType<Map>()) {
        final definition = Map<String, dynamic>.from(item);
        final name = definition.remove('name');
        if (name is! String || name.isEmpty || !_standaloneConfig(definition)) {
          continue;
        }
        final id = _configNodeId(definition);
        if (!includeExcluded && selection.excludedNodes.contains(id)) continue;
        if (remote &&
            !includePersonalSubscriptions &&
            !selection.promotedNodes.contains(id)) {
          continue;
        }
        final previous = nodes[id];
        if (previous == null ||
            (!remote && previous.source.type == ProfileType.url)) {
          nodes[id] = (
            id: id,
            name: name,
            source: profile,
            local: imported,
            definition: {...definition, 'name': id},
          );
        }
      }
    }
    return (
      nodes: nodes.values.toList(),
      local: local,
      managed: managed,
      subscriptions: subscriptions,
    );
  }

  Future<StagedConfigSource> stageConfigSource(Profile source) async {
    final baseline = await (await source.file).readAsBytes();
    final temporary = source.copyWith(id: snowflake.id);
    try {
      final staged = await temporary.update(
        validate: (path, key) => _core.validateProfile(path, key),
      );
      return (original: source, staged: staged, baseline: baseline);
    } catch (_) {
      await (await temporary.file).safeDelete();
      rethrow;
    }
  }

  Future<void> discardStagedConfigSources(
    List<StagedConfigSource> stages,
  ) async {
    for (final stage in stages) {
      await (await stage.staged.file).safeDelete();
    }
  }

  Future<void> applyStagedConfigSources(
    List<StagedConfigSource> stages, {
    required Map<String, bool> inclusions,
    required List<ConfigNode> retained,
  }) async {
    for (final stage in stages) {
      final current = _configRef
          .read(profilesProvider)
          .getProfile(stage.original.id);
      if (current != stage.original ||
          !listEquals(
            await (await stage.original.file).readAsBytes(),
            stage.baseline,
          )) {
        throw MessageException(currentAppLocalizations.profileHasUpdate);
      }
    }
    for (final stage in stages) {
      final current = _configRef
          .read(profilesProvider)
          .getProfile(stage.original.id);
      if (current != stage.original ||
          !listEquals(
            await (await stage.original.file).readAsBytes(),
            stage.baseline,
          )) {
        throw MessageException(currentAppLocalizations.profileHasUpdate);
      }
      final bytes = await (await stage.staged.file).readAsBytes();
      final saved = await stage.original.saveFile(
        bytes,
        validate: (path, key) => _core.validateProfile(path, key),
      );
      final updated = saved.copyWith(
        label: saved.label.takeFirstValid([stage.staged.label]),
        subscriptionInfo: stage.staged.subscriptionInfo,
      );
      _configRef.read(profilesProvider.notifier).put(updated);
      if (updated.id == _configRef.read(currentProfileIdProvider)) {
        _configRef
            .read(setupActionProvider.notifier)
            .applyProfileDebounce(silence: true);
      } else {
        final label = _configRef
            .read(profilesProvider.notifier)
            .labeled(updated)
            .realLabel;
        unawaited(
          _configRef
              .read(clashProvidersActionProvider.notifier)
              .applyIfReferenced(ProviderKind.proxy, {label}, force: true),
        );
      }
    }
    if (retained.isNotEmpty) {
      await _savePoolImport(
        Profile.normal(label: currentAppLocalizations.configs),
        [
          for (final node in retained) {...node.definition, 'name': node.name},
        ],
      );
    }
    if (inclusions.isNotEmpty) {
      await _configRef
          .read(configSelectionProvider.notifier)
          .setNodeInclusions(inclusions);
    }
    if (stages.isNotEmpty || inclusions.isNotEmpty) {
      await refreshActiveConfigPool(stopIfUnavailable: true);
    }
  }

  Future<Profile> _ensurePoolProfile() async {
    final selection = _configRef.read(configSelectionProvider);
    final existing = _configRef
        .read(profilesProvider)
        .getProfile(selection.poolId);
    if (existing != null) return existing;
    final profile = Profile.normal(label: 'Ubique');
    final content = utf8.encode(
      await encodeYamlTask({
        configPoolMarker: true,
        'rules': ['MATCH,REJECT'],
      }),
    );
    final saved = await profile.saveFile(
      content,
      validate: (path, _) => _core.validateConfig(path),
    );
    await _configRef.read(configSelectionProvider.notifier).setPoolId(saved.id);
    _configRef.read(profilesProvider.notifier).put(saved);
    return saved;
  }

  Future<bool> selectConfigPool() async {
    final nodes = (await readConfigPool()).nodes;
    if (nodes.isEmpty &&
        (await readConfigPool(
          includePersonalSubscriptions: true,
        )).nodes.isEmpty) {
      return false;
    }
    final profile = await _ensurePoolProfile();
    final current = _configRef.read(currentProfileIdProvider);
    if (current != profile.id) {
      await buildConfigPool(nodes: nodes, test: false);
      _configRef.read(currentProfileIdProvider.notifier).value = profile.id;
    }
    return true;
  }

  Future<void> selectPoolForNewImport() async {
    if (_configRef.read(isStartProvider)) return;
    final current = _configRef.read(currentProfileIdProvider);
    final pool = await readConfigPool();
    if (current == null || pool.local.contains(current)) {
      await selectConfigPool();
    }
  }

  Future<List<Delay>> probeConfigNodes(
    List<ConfigNode> nodes, {
    int? timeout,
    int parallel = 20,
    int? stopAfterSuccesses,
    bool background = false,
    bool startup = false,
    bool Function()? stillCurrent,
    void Function(ConfigNode, Delay)? onResult,
  }) async {
    final url = _configProbeUrl;
    final budget =
        timeout ?? _configRef.read(appSettingProvider).delayTestTimeout;
    final fullBudget = budget <= 0 ? 5000 : budget.clamp(1, 30000);
    final cache = _ConfigProbeCache.instance;
    final networkEpoch = _configNetworkEpoch;
    await cache.load();
    bool current() =>
        _configRef.mounted &&
        _configNetworkOnline &&
        _configNetworkEpoch == networkEpoch &&
        stillCurrent?.call() != false;
    if (!current()) return [];
    if (!background) _foregroundProbeRuns++;
    final queue = nodes.iterator;
    final results = <Delay>[];
    final countries = <String, String>{};
    final reached = Completer<List<Delay>>();
    var succeeded = 0;
    var pending = 0;
    final known = nodes
        .map((node) => cache.recent(url, node.id))
        .nonNulls
        .toList();
    final unstable = known
        .where((health) => health.deviation > 120 || health.successRate < 0.7)
        .length;
    final capacity = background
        ? 3
        : known.isEmpty
        ? 8
        : unstable * 2 > known.length
        ? 6
        : 12;
    final workers = parallel.clamp(1, capacity);
    final spare = stopAfterSuccesses == null
        ? 0
        : (workers - stopAfterSuccesses).clamp(0, 3);
    Future<void> worker() async {
      while (!reached.isCompleted &&
          current() &&
          (stopAfterSuccesses == null ||
              succeeded + pending < stopAfterSuccesses + spare) &&
          queue.moveNext()) {
        final node = queue.current;
        if ((!startup && cache.isDead(url, node.id)) ||
            (background && !cache.needsBackgroundProbe(url, node.id))) {
          continue;
        }
        ({Delay delay, String? country}) tested;
        pending++;
        try {
          tested = await cache.measure(
            url,
            node.id,
            () async {
              final fastBudget = cache.fastTimeout(url, node.id, fullBudget);
              final result = await _core.testProxyDefinition(
                node.definition,
                url,
                fastBudget,
              );
              if (current() &&
                  (result.delay.value ?? 0) <= 0 &&
                  fastBudget < fullBudget) {
                return _core.testProxyDefinition(
                  node.definition,
                  url,
                  fullBudget,
                );
              }
              return result;
            },
            accept: current,
            recordFailure: !startup,
          );
        } on Exception {
          // A disconnected Core cannot measure a timeout for the node.
          return;
        } finally {
          pending--;
        }
        if (!current() || reached.isCompleted) return;
        final result = tested.delay;
        if (tested.country case final country?) countries[node.id] = country;
        if (!background) {
          _configRef.read(delayDataSourceProvider.notifier).setDelay(result);
        }
        results.add(result);
        onResult?.call(node, result);
        if ((result.value ?? 0) > 0 && ++succeeded == stopAfterSuccesses) {
          reached.complete(List.of(results));
        }
      }
    }

    final completed =
        Future.wait([
              for (
                var index = 0;
                index < workers && index < nodes.length;
                index++
              )
                worker(),
            ])
            .whenComplete(() {
              if (!background && --_foregroundProbeRuns == 0)
                queueSubscriptionProbes();
            })
            .then((_) async {
              await cache.save();
              if (_configRef.mounted) {
                unawaited(
                  _configRef
                      .read(configCountriesProvider.notifier)
                      .putAll(countries),
                );
              }
              return results;
            });
    return stopAfterSuccesses == null
        ? completed
        : Future.any([reached.future, completed]);
  }

  String get _configProbeUrl =>
      configProbeUrlOf(_configRef.read(realTestUrlProvider()));

  Future<Map<String, int>> recentSubscriptionDelays(
    List<ConfigNode> nodes,
  ) async {
    final cache = _ConfigProbeCache.instance;
    final url = _configProbeUrl;
    await cache.load();
    return {
      for (final node in nodes)
        if (node.source.type == ProfileType.url)
          if (cache.delay(url, node.id) case final delay?) node.id: delay,
    };
  }

  bool get _canProbeSubscriptions =>
      _configRef.mounted &&
      _configNetworkOnline &&
      !_configRef.read(safeModeProvider) &&
      _configRef.read(coreStatusProvider) == CoreStatus.connected &&
      !_configRef.read(configConnectingProvider);

  bool get _usesRunningAutoPool =>
      _canProbeSubscriptions &&
      _configRef.read(isStartProvider) &&
      !_configRef.read(suspendProvider) &&
      _configRef.read(patchClashConfigProvider).mode != Mode.direct &&
      !_configRef.read(configSelectionProvider).manual &&
      _configRef.read(configSelectionProvider).poolId ==
          _configRef.read(currentProfileIdProvider) &&
      _configRef.read(currentProfileIdProvider) != null;

  void queueSubscriptionProbes({Duration after = const Duration(seconds: 8)}) {
    if (!_canProbeSubscriptions ||
        _subscriptionProbeRunning ||
        !_configRef
            .read(profilesProvider)
            .any(
              (profile) =>
                  profile.type != ProfileType.custom &&
                  profile.id != _configRef.read(configSelectionProvider).poolId,
            )) {
      return;
    }
    _subscriptionProbeTimer?.cancel();
    _subscriptionProbeTimer = Timer(after, () {
      unawaited(globalState.safeRun(_probeSubscriptions, silence: true));
    });
  }

  Future<void> _probeSubscriptions() async {
    if (!_canProbeSubscriptions ||
        _subscriptionProbeRunning ||
        _foregroundProbeRuns != 0) {
      return;
    }
    bool canScan() =>
        _canProbeSubscriptions &&
        _foregroundProbeRuns == 0 &&
        (!_runningConfigPool ||
            _autoQuality.activity(DateTime.now()) == AutoTrafficKind.idle);
    if (!canScan()) {
      queueSubscriptionProbes(after: const Duration(minutes: 2));
      return;
    }
    _subscriptionProbeRunning = true;
    var pending = false;
    try {
      final url = _configProbeUrl;
      final cache = _ConfigProbeCache.instance;
      await cache.load();
      final snapshot = await readConfigPool(includePersonalSubscriptions: true);
      if (!_canProbeSubscriptions || snapshot.nodes.isEmpty) return;
      final candidates = snapshot.nodes.where(
        (node) => cache.needsBackgroundProbe(url, node.id),
      );
      final remote = candidates
          .where((node) => node.source.type == ProfileType.url)
          .take(7)
          .toList();
      final local = candidates.where(
        (node) => node.source.type != ProfileType.url,
      );
      final queue = [...remote.take(6), ...local].take(13).toList();
      pending = remote.length > 6 || queue.length > 12;
      await probeConfigNodes(
        queue.take(12).toList(),
        parallel: _runningConfigPool ? 1 : 3,
        background: true,
        stillCurrent: canScan,
      );
    } finally {
      _subscriptionProbeRunning = false;
      if (_canProbeSubscriptions) {
        queueSubscriptionProbes(
          after: pending
              ? Duration(seconds: _runningConfigPool ? 90 : 12)
              : const Duration(minutes: 15),
        );
      }
    }
  }

  Future<bool?> recoverConfigAuto({
    String? failingNode,
    bool requested = false,
    bool skipLive = false,
    bool Function()? stillCurrent,
  }) async {
    final epoch = _configNetworkEpoch;
    final runEpoch = _autoRunEpoch;
    bool current() =>
        _usesRunningAutoPool &&
        _configNetworkEpoch == epoch &&
        _autoRunEpoch == runEpoch &&
        stillCurrent?.call() != false;
    if (!current() || _recoveringConfigAuto) return null;
    final now = DateTime.now();
    final previous = _lastAutoRecovery;
    if (!requested &&
        previous != null &&
        now.difference(previous) < const Duration(seconds: 30)) {
      return null;
    }
    if (requested && failingNode != null) {
      control.routeMetric(RouteMetric.userSkip);
      _autoQuality.rejected(failingNode, now);
    }
    if (!requested) _lastAutoRecovery = now;
    _recoveringConfigAuto = true;
    try {
      if (failingNode != null && !skipLive) {
        final backup = await _verifyLiveBackup(
          failingNode,
          current,
          fast: true,
        );
        if (backup != null &&
            current() &&
            await _applyLiveAutoPick(
              backup.name,
              current,
              requested: requested && failingNode != null,
            ))
          return true;
        if (!current()) return null;
      }
      if (!requested && _autoQuality.receiving(DateTime.now())) return null;
      if (!await buildConfigPool(
        test: true,
        failingNode: failingNode,
        preferredNode: failingNode == null ? _activeConfigNode : null,
        fastRecovery: failingNode != null,
        stillCurrent: () =>
            current() && (requested || !_autoQuality.receiving(DateTime.now())),
      ))
        return current() ? false : null;
      if (!current() || !requested && _autoQuality.receiving(DateTime.now()))
        return null;
      return await _configRef.read(setupActionProvider.notifier).applyProfile();
    } finally {
      await _ConfigProbeCache.instance.save();
      _recoveringConfigAuto = false;
    }
  }

  Future<bool> buildConfigPool({
    List<ConfigNode>? nodes,
    required bool test,
    String? failingNode,
    String? preferredNode,
    bool fastRecovery = false,
    bool Function()? stillCurrent,
  }) async {
    final epoch = _configNetworkEpoch;
    final requestedCurrent = stillCurrent;
    stillCurrent = () =>
        _configRef.mounted &&
        (!test || _configNetworkOnline && epoch == _configNetworkEpoch) &&
        requestedCurrent?.call() != false;
    await _configRef.read(configSelectionProvider.notifier).ensureLoaded();
    final selection = _configRef.read(configSelectionProvider);
    final profile = await _ensurePoolProfile();
    final iran = await _prepareIranRules(profile.id);
    var defaults = nodes ?? (await readConfigPool()).nodes;
    final url = _configProbeUrl;
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    final needsRemote =
        !selection.manual || !defaults.any((node) => node.id == selection.node);
    final subscriptions = needsRemote
        ? (await readConfigPool(
            includePersonalSubscriptions: true,
          )).nodes.where((node) => node.source.type == ProfileType.url).toList()
        : const <ConfigNode>[];
    if (selection.manual && needsRemote) {
      final pinned = subscriptions.where((node) => node.id == selection.node);
      if (pinned.isEmpty) return false;
      defaults = [...defaults, pinned.first];
    }
    final defaultIds = defaults.map((node) => node.id).toSet();
    final delays =
        _configRef.read(delayDataSourceProvider)[url] ?? const <String, int>{};
    final rankingTime = DateTime.now();
    int rank(ConfigNode node) {
      final penalty = selection.manual
          ? 0
          : _autoQuality.penalty(node.id, rankingTime);
      final score = cache.score(url, node.id);
      final previous = delays[node.id];
      if (score == 100000 && previous != null && previous > 0) {
        return 20000 + previous + penalty;
      }
      return score + penalty;
    }

    final sorted = defaults.toList()
      ..sort((a, b) => rank(a).compareTo(rank(b)));
    final remote =
        subscriptions
            .where(
              (node) =>
                  !selection.manual &&
                  node.id != failingNode &&
                  !defaultIds.contains(node.id) &&
                  !cache.isDead(url, node.id),
            )
            .toList()
          ..sort((a, b) {
            return rank(a).compareTo(rank(b));
          });
    final measured = <Delay>[];
    if (test) {
      final selected = sorted.where((node) => node.id == selection.node);
      final local = sorted
          .where(
            (node) => node.id != failingNode && !cache.isDead(url, node.id),
          )
          .toList();
      final candidates = selection.manual
          ? selected.toList()
          : [
              ...local.take(8),
              ...remote.take(8),
              ...local.skip(8).take(16),
              ...remote.skip(8).take(16),
            ];
      if (candidates.isEmpty && !selection.manual) {
        candidates.addAll(
          sorted.where((item) => item.id != failingNode).take(3),
        );
      }
      const batchSize = 16;
      for (var start = 0; start < candidates.length; start += batchSize) {
        if (stillCurrent?.call() == false) return false;
        measured.addAll(
          await probeConfigNodes(
            candidates.skip(start).take(batchSize).toList(),
            startup: true,
            stopAfterSuccesses: selection.manual
                ? null
                : fastRecovery
                ? 2
                : 3,
            stillCurrent: stillCurrent,
          ),
        );
        if (measured.any((delay) => (delay.value ?? 0) > 0)) break;
        if (start + batchSize < candidates.length &&
            !await _internetReachable()) {
          return false;
        }
      }
      if (selection.manual && measured.any((delay) => (delay.value ?? 0) > 0)) {
        measured.addAll(
          await probeConfigNodes(
            sorted.where((node) => node.id != selection.node).take(4).toList(),
            stillCurrent: stillCurrent,
          ),
        );
      }
    }
    if (stillCurrent?.call() == false) return false;
    int measuredRank(Delay item) =>
        cache.score(url, item.name) +
        (selection.manual ? 0 : _autoQuality.penalty(item.name, rankingTime));
    measured.sort((a, b) => measuredRank(a).compareTo(measuredRank(b)));
    final winner = measured
        .where(
          (item) =>
              (item.value ?? 0) > 0 &&
              (!selection.manual || item.name == selection.node),
        )
        .firstOrNull
        ?.name;
    if (test && winner == null) return false;

    final reserve = [
      for (final node in remote)
        if (node.id == winner) node,
      ...remote
          .where(
            (node) => node.id != winner && cache.delay(url, node.id) != null,
          )
          .take(8),
    ];
    final pool = [...defaults, ...reserve];
    final definitions = [for (final node in pool) node.definition];
    final invalid = await _core.validateProxies(definitions);
    if (stillCurrent?.call() == false) return false;
    final validNames = {
      for (final (index, node) in pool.indexed)
        if (!invalid.containsKey(index)) node.id,
    };
    final allowed = [
      for (final node in [...sorted, ...reserve])
        if (validNames.contains(node.id)) node.id,
    ];
    final autoCandidates = <String>{
      if (preferredNode != null &&
          preferredNode != failingNode &&
          validNames.contains(preferredNode))
        preferredNode,
      if (winner != null && validNames.contains(winner)) winner,
      for (final node in reserve.take(3))
        if (validNames.contains(node.id)) node.id,
      ...measured
          .where(
            (item) => (item.value ?? 0) > 0 && validNames.contains(item.name),
          )
          .map((item) => item.name),
      for (final node in [...sorted, ...reserve])
        if (node.id != failingNode &&
            validNames.contains(node.id) &&
            cache.delay(url, node.id) != null)
          node.id,
    }.take(8).toList();
    final main = selection.manual
        ? (validNames.contains(selection.node) ? selection.node : 'REJECT')
        : configPoolAutoGroup;
    String appTarget(String node) => node.isEmpty
        ? configPoolAutoGroup
        : validNames.contains(node)
        ? node
        : 'REJECT';
    final apps = system.isAndroid
        ? selection.appChoices.entries
              .where(
                (app) => RegExp(
                  r'^[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+$',
                ).hasMatch(app.key),
              )
              .toList()
        : const <MapEntry<String, String>>[];
    Map<String, Object?> selector(String name, String target) => {
      'name': name,
      'type': 'select',
      'proxies': {target, 'REJECT', ...allowed}.toList(),
    };
    final config = {
      configPoolMarker: true,
      'find-process-mode': 'always',
      if (iran.providers.isNotEmpty) 'rule-providers': iran.providers,
      'proxies': [
        for (final node in pool)
          if (validNames.contains(node.id)) node.definition,
      ],
      'proxy-groups': [
        if (autoCandidates.isEmpty)
          selector(configPoolAutoGroup, 'REJECT')
        else
          {
            'name': configPoolAutoGroup,
            'type': 'select',
            'proxies': autoCandidates,
          },
        {
          'name': configPoolGroup,
          'type': 'select',
          'proxies': {main, configPoolAutoGroup, 'REJECT', ...allowed}.toList(),
        },
        for (final app in apps)
          {
            'name': configAppGroup(app.key),
            'type': 'select',
            'proxies': {
              appTarget(app.value),
              configPoolAutoGroup,
              'REJECT',
              ...allowed,
            }.toList(),
          },
      ],
      'rules': [
        ...iran.rules,
        for (final app in apps)
          'PROCESS-NAME,${app.key},${configAppGroup(app.key)}',
        'MATCH,$configPoolGroup',
      ],
    };
    if (test && !validNames.contains(winner)) return false;
    final data = utf8.encode(await encodeYamlTask(config));
    if (stillCurrent?.call() == false) return false;
    final saved = await profile.saveFile(
      data,
      validate: (path, _) => _core.validateConfig(path),
    );
    _configRef
        .read(profilesProvider.notifier)
        .put(
          saved.copyWith(
            currentGroupName: configPoolGroup,
            selectedMap: {
              'GLOBAL': configPoolGroup,
              configPoolGroup: main,
              if (!selection.manual && autoCandidates.isNotEmpty)
                configPoolAutoGroup: autoCandidates.first,
              for (final app in apps)
                configAppGroup(app.key): appTarget(app.value),
            },
          ),
        );
    return stillCurrent?.call() != false;
  }

  Future<void> setConfigApp(String package, String? node) async {
    final notifier = _configRef.read(configSelectionProvider.notifier);
    await notifier.ensureLoaded();
    final previous = _configRef.read(configSelectionProvider);
    if (!previous.appChoices.containsKey(package) &&
        previous.appChoices.length >= 3 &&
        node != null) {
      throw MessageException(currentAppLocalizations.configAppLimit);
    }
    await notifier.setApp(package, node);
    if (_configRef.read(currentProfileIdProvider) != previous.poolId ||
        !_configRef.read(isStartProvider)) {
      return;
    }
    if (previous.appChoices.containsKey(package) && node != null) {
      final group = configAppGroup(package);
      final target = node.isEmpty ? configPoolAutoGroup : node;
      final result = await _core.changeProxy(
        ChangeProxyParams(groupName: group, proxyName: target),
      );
      if (result.message.isNotEmpty) {
        await notifier.setApp(package, previous.appChoices[package]);
        throw MessageException(currentAppLocalizations.serviceFailed);
      }
      updateCurrentSelectedMap(group, target);
      _configRef.read(routeTrackerProvider.notifier).markPicked();
      return;
    }
    if (await buildConfigPool(test: true)) {
      await _configRef
          .read(setupActionProvider.notifier)
          .applyProfile(force: true);
    } else {
      await notifier.setApp(package, previous.appChoices[package]);
      throw MessageException(currentAppLocalizations.serviceFailed);
    }
  }

  Future<bool> pinActiveConfig() async {
    if (!_usesRunningAutoPool) return false;
    final node = _activeConfigNode;
    if (node == null || !node.startsWith('ubq-')) return false;
    await setConfigMode(true, node: node);
    return true;
  }

  Future<List<({ConfigNode node, int delay})>> bestManualRoutes({
    required bool onlyRanked,
  }) async {
    final epoch = _configNetworkEpoch;
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    final pool = await readConfigPool(includePersonalSubscriptions: onlyRanked);
    if (!_configRef.mounted || epoch != _configNetworkEpoch) return [];
    final url = _configProbeUrl;
    final connected = _runningConfigPool;
    final members = connected && onlyRanked
        ? _configRef
              .read(groupsProvider)
              .getGroup(configPoolGroup)
              ?.all
              .map((proxy) => proxy.name)
              .toSet()
        : null;
    final eligible = pool.nodes
        .where(
          (node) =>
              (members == null || members.contains(node.id)) &&
              !cache.isDead(url, node.id),
        )
        .toList();
    List<({ConfigNode node, int delay})> ranked() {
      final delays = _configRef.read(delayDataSourceProvider)[url];
      final results = [
        for (final node in eligible)
          if ((delays?[node.id] ?? cache.delay(url, node.id))
              case final int delay when delay > 0)
            (node: node, delay: delay),
      ]..sort((a, b) => a.delay.compareTo(b.delay));
      return onlyRanked ? results.take(8).toList() : results;
    }

    final known = ranked();
    if (!onlyRanked && known.isEmpty) {
      return [for (final node in pool.nodes) (node: node, delay: 0)];
    }
    if (known.isNotEmpty || eligible.isEmpty || !_configNetworkOnline)
      return known;
    await probeConfigNodes(
      eligible.take(8).toList(),
      timeout: 2400,
      parallel: 4,
      stopAfterSuccesses: 4,
    );
    if (!_configRef.mounted || epoch != _configNetworkEpoch) return [];
    return ranked();
  }

  Future<void> setConfigMode(bool manual, {String? node}) async {
    final notifier = _configRef.read(configSelectionProvider.notifier);
    await notifier.ensureLoaded();
    final previous = _configRef.read(configSelectionProvider);
    final keepActive =
        manual &&
        node != null &&
        _usesRunningAutoPool &&
        node == _activeConfigNode;
    if (node != null) {
      await notifier.setNode(node);
    } else {
      await notifier.setManual(manual);
    }
    if (_configRef.read(currentProfileIdProvider) != previous.poolId ||
        !_configRef.read(isStartProvider)) {
      return;
    }
    final current = _configRef.read(configSelectionProvider);
    final resumeInPlace =
        !current.manual &&
        previous.manual &&
        _configRef
                .read(groupsProvider)
                .getGroup(configPoolAutoGroup)
                ?.realNow ==
            previous.node &&
        previous.node.startsWith('ubq-');
    if (!current.manual && previous.manual && !resumeInPlace) {
      bool stillAuto() {
        final selection = _configRef.read(configSelectionProvider);
        return _configRef.read(isStartProvider) &&
            _configRef.read(currentProfileIdProvider) == previous.poolId &&
            !selection.manual;
      }

      if (await buildConfigPool(test: true, stillCurrent: stillAuto) &&
          stillAuto() &&
          await _configRef.read(setupActionProvider.notifier).applyProfile()) {
        return;
      }
      if (stillAuto()) {
        await notifier.setNode(previous.node);
        throw MessageException(await configFailureMessage());
      }
      return;
    }
    final target = current.manual ? current.node : configPoolAutoGroup;
    if (target.isNotEmpty) {
      if (current.manual && !keepActive) {
        final pool = await readConfigPool(includePersonalSubscriptions: true);
        final candidate = pool.nodes
            .where((entry) => entry.id == target)
            .toList();
        final measured = await probeConfigNodes(candidate);
        if (_configRef.read(configSelectionProvider) != current) return;
        if (!measured.any((delay) => (delay.value ?? 0) > 0)) {
          await notifier.setNode(previous.node);
          await notifier.setManual(previous.manual);
          throw MessageException(await configFailureMessage());
        }
      }
      final latest = _configRef.read(configSelectionProvider);
      if (latest.manual != current.manual ||
          latest.node != current.node ||
          !_configRef.read(isStartProvider) ||
          _configRef.read(currentProfileIdProvider) != current.poolId)
        return;
      final result = await _core.changeProxy(
        ChangeProxyParams(groupName: configPoolGroup, proxyName: target),
      );
      if (result.message.isEmpty) {
        updateCurrentSelectedMap(configPoolGroup, target);
        await _configRef.read(proxiesActionProvider.notifier).updateGroups();
        if (!keepActive && !resumeInPlace)
          _configRef.read(routeTrackerProvider.notifier).markPicked();
        return;
      }
    }
    await notifier.setNode(previous.node);
    await notifier.setManual(previous.manual);
    throw MessageException(await configFailureMessage());
  }

  Future<void> removePoolNodes(Set<String> ids, {bool all = false}) async {
    final pool = await readConfigPool();
    var changed = false;
    for (final sourceId in pool.local) {
      final source = _configRef.read(profilesProvider).getProfile(sourceId);
      if (source == null) continue;
      if (all) {
        await deleteProfile(sourceId);
        changed = true;
        continue;
      }
      final definitions = await _localDefinitions(source);
      if (definitions == null) continue;
      final keep = definitions
          .where((item) => !ids.contains(_configNodeId(item)))
          .toList();
      if (keep.length == definitions.length) continue;
      if (keep.isEmpty) {
        await deleteProfile(sourceId);
      } else {
        await _savePoolImport(source, keep);
      }
      changed = true;
    }
    final removedRemote = pool.nodes.where(
      (node) =>
          node.source.type == ProfileType.url && (all || ids.contains(node.id)),
    );
    if (removedRemote.isNotEmpty) {
      await _configRef.read(configSelectionProvider.notifier).setNodeInclusions(
        {for (final node in removedRemote) node.id: false},
      );
      changed = true;
    }
    if (!changed) return;
    final selection = _configRef.read(configSelectionProvider);
    if (selection.manual && ids.contains(selection.node)) {
      await _configRef.read(configSelectionProvider.notifier).setManual(false);
    }
    await refreshActiveConfigPool(stopIfUnavailable: true);
  }

  Future<List<Map<String, dynamic>>?> _localDefinitions(Profile profile) async {
    final yaml = loadPlainYaml(await (await profile.file).readAsString());
    if (yaml is! Map || yaml['proxies'] is! List) return null;
    return (yaml['proxies'] as List)
        .whereType<Map>()
        .map(Map<String, dynamic>.from)
        .toList();
  }

  Future<void> _savePoolImport(
    Profile source,
    List<Map<String, dynamic>> definitions,
  ) async {
    final taken = {...reservedCustomProxyNames};
    final group = _automaticGroupName(definitions);
    final content = _automaticProfileConfig([
      for (final definition in definitions)
        {
          ...definition,
          'name': freeProxyName(linkProxyName(definition), taken),
        },
    ], group);
    final saved = await source.saveFile(
      utf8.encode(await encodeYamlTask(content)),
      validate: (path, _) => _core.validateConfig(path),
    );
    _configRef
        .read(profilesProvider.notifier)
        .put(_selectAutomaticProfileGroup(saved, group));
    _configRef.read(configCatalogRevisionProvider.notifier).markChanged();
  }

  Future<void> editConfigNode(
    ConfigNode node,
    Map<String, dynamic> definition,
  ) async {
    if (!node.local) return;
    final source = _configRef.read(profilesProvider).getProfile(node.source.id);
    if (source == null) return;
    final definitions = await _localDefinitions(source);
    if (definitions == null) return;
    final index = definitions.indexWhere(
      (item) => _configNodeId(item) == node.id,
    );
    if (index < 0) return;
    if ((await _core.validateProxies([definition])).isNotEmpty) {
      throw MessageException(currentAppLocalizations.importConfigInvalid);
    }
    definitions[index] = definition;
    await _savePoolImport(source, definitions);
    final selection = _configRef.read(configSelectionProvider);
    if (selection.manual && selection.node == node.id) {
      await _configRef
          .read(configSelectionProvider.notifier)
          .setNode(_configNodeId(definition));
    }
    await refreshActiveConfigPool(stopIfUnavailable: true);
  }

  Future<void> retryConfigApp(String package, String previous) async {
    final selection = _configRef.read(configSelectionProvider);
    final profileId = _configRef.read(currentProfileIdProvider);
    if (profileId == null ||
        profileId != selection.poolId ||
        selection.appChoices[package] != '' ||
        !_configRef.read(isStartProvider)) {
      return;
    }
    final pool = await readConfigPool();
    final group = _configRef
        .read(groupsProvider)
        .getGroup(configAppGroup(package));
    if (group == null) return;
    final allowed = group.all.map((node) => node.name).toSet();
    final url = configProbeUrlOf(_configRef.read(realTestUrlProvider()));
    final delays =
        _configRef.read(delayDataSourceProvider)[url] ?? const <String, int>{};
    final candidates =
        pool.nodes
            .where((node) => node.id != previous && allowed.contains(node.id))
            .toList()
          ..sort(
            (a, b) =>
                (delays[a.id] ?? 100000).compareTo(delays[b.id] ?? 100000),
          );
    final results = await probeConfigNodes(
      candidates.take(3).toList(),
      parallel: 3,
    );
    results.sort(
      (a, b) => (a.value ?? 2147483647).compareTo(b.value ?? 2147483647),
    );
    final winner = results
        .where((result) => (result.value ?? 0) > 0)
        .firstOrNull;
    if (winner == null ||
        !_configRef.read(isStartProvider) ||
        _configRef.read(currentProfileIdProvider) != profileId ||
        _configRef.read(configSelectionProvider).appChoices[package] != '') {
      return;
    }
    final result = await _core.changeProxy(
      ChangeProxyParams(groupName: group.name, proxyName: winner.name),
    );
    if (result.message.isEmpty) {
      updateCurrentSelectedMap(group.name, winner.name);
      _configRef.read(routeTrackerProvider.notifier).markPicked();
    }
  }

  Future<void> refreshActiveConfigPool({bool stopIfUnavailable = false}) async {
    final id = _configRef.read(configSelectionProvider).poolId;
    if (id == null) return;
    bool stillSelected() => _configRef.read(currentProfileIdProvider) == id;
    if (!stillSelected()) return;
    final setup = _configRef.read(setupActionProvider.notifier);
    final running = _configRef.read(isStartProvider);
    if (running &&
        !await buildConfigPool(test: true, stillCurrent: stillSelected)) {
      if (!stopIfUnavailable || !stillSelected()) return;
      await setup.setRunning(false);
    }
    if (!stillSelected()) return;
    if (!_configRef.read(isStartProvider)) {
      await buildConfigPool(test: false, stillCurrent: stillSelected);
    }
    if (stillSelected()) await setup.applyProfile(force: true);
  }
}
