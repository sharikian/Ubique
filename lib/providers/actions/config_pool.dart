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

class _ConfigProbeCache {
  static const _ttl = Duration(hours: 2);
  static final _ConfigProbeCache instance = _ConfigProbeCache();
  final Map<String, ({int delay, int time})> _entries = {};
  Future<void>? _loading;
  Future<void> _writing = Future.value();

  Future<void> load() => _loading ??= _read();

  Future<File> _file() async =>
      File(join(await appPath.homeDirPath, 'config-probe-cache.json'));

  Future<void> _read() async {
    try {
      final decoded = jsonDecode(await (await _file()).readAsString());
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (entry.key is String &&
            value is List &&
            value.length == 2 &&
            value[0] is int &&
            value[1] is int) {
          _entries[entry.key as String] = (
            delay: value[0] as int,
            time: value[1] as int,
          );
        }
      }
    } on Exception {
      return;
    }
  }

  String _key(String url, String id) => '${url.toMd5()}:$id';

  int? delay(String url, String id) {
    final entry = _entries[_key(url, id)];
    if (entry == null || entry.delay <= 0) return null;
    final age = DateTime.now().millisecondsSinceEpoch - entry.time;
    if (age < 0 || age > _ttl.inMilliseconds) return null;
    return entry.delay;
  }

  void put(String url, String id, int delay) {
    final key = _key(url, id);
    _entries.remove(key);
    _entries[key] = (delay: delay, time: DateTime.now().millisecondsSinceEpoch);
    while (_entries.length > 2048) {
      _entries.remove(_entries.keys.first);
    }
  }

  Future<void> save() {
    _writing = _writing.then((_) async {
      try {
        await (await _file()).writeAsString(
          jsonEncode({
            for (final entry in _entries.entries)
              entry.key: [entry.value.delay, entry.value.time],
          }),
        );
      } on Exception {
        return;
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
      final selected = managed.contains(profile.id)
          ? liveManaged.contains(profile.id)
          : selection.sources.contains(profile.id) ||
                (includePersonalSubscriptions &&
                    profile.type == ProfileType.url);
      if (!selected &&
          (profile.type != ProfileType.file || profile.scriptId != null)) {
        continue;
      }
      if (profile.type == ProfileType.url) subscriptions.add(profile);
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
        nodes.putIfAbsent(
          id,
          () => (
            id: id,
            name: name,
            source: profile,
            local: imported,
            definition: {...definition, 'name': id},
          ),
        );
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
    if (nodes.isEmpty) return false;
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
    bool Function()? stillCurrent,
    void Function(ConfigNode, Delay)? onResult,
  }) async {
    final url = configProbeUrlOf(_configRef.read(realTestUrlProvider()));
    final budget =
        timeout ?? _configRef.read(appSettingProvider).delayTestTimeout;
    final fullBudget = budget <= 0 ? 5000 : budget.clamp(1, 30000);
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    final queue = nodes.iterator;
    final results = <Delay>[];
    final countries = <String, String>{};
    Future<void> worker() async {
      while (stillCurrent?.call() != false && queue.moveNext()) {
        final node = queue.current;
        ({Delay delay, String? country}) tested;
        try {
          final previous = cache.delay(url, node.id);
          final fastBudget = previous == null
              ? fullBudget
              : (previous <= 600
                    ? (previous * 3).clamp(900, 1800).clamp(1, fullBudget)
                    : fullBudget);
          tested = await _core.testProxyDefinition(
            node.definition,
            url,
            fastBudget,
          );
          if ((tested.delay.value ?? 0) <= 0 && fastBudget < fullBudget) {
            if (stillCurrent?.call() == false) return;
            tested = await _core.testProxyDefinition(
              node.definition,
              url,
              fullBudget,
            );
          }
        } on Exception {
          // A disconnected Core cannot measure a timeout for the node.
          return;
        }
        if (stillCurrent?.call() == false) return;
        final result = tested.delay;
        if ((result.value ?? 0) > 0) cache.put(url, node.id, result.value!);
        if (tested.country case final country?) countries[node.id] = country;
        _configRef.read(delayDataSourceProvider.notifier).setDelay(result);
        results.add(result);
        onResult?.call(node, result);
      }
    }

    await Future.wait([
      for (
        var index = 0;
        index < parallel.clamp(1, 20) && index < nodes.length;
        index++
      )
        worker(),
    ]);
    await cache.save();
    unawaited(
      _configRef.read(configCountriesProvider.notifier).putAll(countries),
    );
    return results;
  }

  Future<bool> buildConfigPool({
    List<ConfigNode>? nodes,
    required bool test,
    bool Function()? stillCurrent,
  }) async {
    await _configRef.read(configSelectionProvider.notifier).ensureLoaded();
    final selection = _configRef.read(configSelectionProvider);
    final profile = await _ensurePoolProfile();
    final pool = nodes ?? (await readConfigPool()).nodes;
    final url = configProbeUrlOf(_configRef.read(realTestUrlProvider()));
    final delays =
        _configRef.read(delayDataSourceProvider)[url] ?? const <String, int>{};
    final sorted = pool.toList()
      ..sort((a, b) {
        int rank(int? value) => value == null
            ? 100000
            : value > 0
            ? value
            : 200000;
        return rank(delays[a.id]).compareTo(rank(delays[b.id]));
      });
    final measured = <Delay>[];
    if (test) {
      final selected = sorted.where((node) => node.id == selection.node);
      final candidates = selection.manual ? selected.toList() : sorted;
      const batchSize = 20;
      for (var start = 0; start < candidates.length; start += batchSize) {
        if (stillCurrent?.call() == false) return false;
        measured.addAll(
          await probeConfigNodes(
            candidates.skip(start).take(batchSize).toList(),
            stillCurrent: stillCurrent,
          ),
        );
        if (measured.any((delay) => (delay.value ?? 0) > 0)) break;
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
    measured.sort(
      (a, b) => (a.value ?? 2147483647).compareTo(b.value ?? 2147483647),
    );
    final winner = measured
        .where(
          (item) =>
              (item.value ?? 0) > 0 &&
              (!selection.manual || item.name == selection.node),
        )
        .firstOrNull
        ?.name;
    if (test && winner == null) return false;

    final definitions = [for (final node in pool) node.definition];
    final invalid = await _core.validateProxies(definitions);
    if (stillCurrent?.call() == false) return false;
    final validNames = {
      for (final (index, node) in pool.indexed)
        if (!invalid.containsKey(index)) node.id,
    };
    final allowed = [
      for (final node in sorted)
        if (validNames.contains(node.id)) node.id,
    ];
    final fallback = test ? winner! : 'REJECT';
    final autoCandidates = [
      if (fallback != 'REJECT' && validNames.contains(fallback)) fallback,
      ...measured
          .where(
            (item) =>
                (item.value ?? 0) > 0 &&
                item.name != fallback &&
                validNames.contains(item.name),
          )
          .map((item) => item.name),
    ];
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
            'type': 'url-test',
            'url': url,
            'interval': 300,
            'timeout': _configRef.read(appSettingProvider).delayTestTimeout,
            'expected-status': '200-299',
            'empty-fallback': 'REJECT',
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

  Future<void> setConfigMode(bool manual, {String? node}) async {
    final notifier = _configRef.read(configSelectionProvider.notifier);
    await notifier.ensureLoaded();
    final previous = _configRef.read(configSelectionProvider);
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
    final target = current.manual ? current.node : configPoolAutoGroup;
    if (target.isNotEmpty) {
      if (current.manual) {
        final pool = await readConfigPool();
        final candidate = pool.nodes
            .where((entry) => entry.id == target)
            .toList();
        final measured = await probeConfigNodes(candidate);
        if (!measured.any((delay) => (delay.value ?? 0) > 0)) {
          await notifier.setNode(previous.node);
          await notifier.setManual(previous.manual);
          throw MessageException(currentAppLocalizations.configNoWorking);
        }
      }
      final result = await _core.changeProxy(
        ChangeProxyParams(groupName: configPoolGroup, proxyName: target),
      );
      if (result.message.isEmpty) {
        updateCurrentSelectedMap(configPoolGroup, target);
        _configRef.read(routeTrackerProvider.notifier).markPicked();
        return;
      }
    }
    await notifier.setNode(previous.node);
    await notifier.setManual(previous.manual);
    throw MessageException(currentAppLocalizations.configNoWorking);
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
