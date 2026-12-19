part of '../action.dart';

extension ConfigHealthAction on ProfilesAction {
  int get configNetworkEpoch => _configNetworkEpoch;

  Future<IranRulesCache> _prepareIranRules(int profileId) async {
    final directory = await appPath.getProviderDirPath(
      profileId,
      rulesProviderDirectoryName,
    );
    if (_iranRulesProfileId != profileId || _iranRules == null) {
      _iranRules?.dispose();
      _iranRules = IranRulesCache(
        directory,
        onChanged: () => _queueIranRulesApply(profileId),
      );
      _iranRulesProfileId = profileId;
    }
    final rules = _iranRules!;
    await rules.prepare();
    return rules;
  }

  void _queueIranRulesApply(int profileId) {
    _iranRulesApplyTimer?.cancel();
    _iranRulesApplyTimer = Timer(const Duration(seconds: 3), () async {
      if (!_configRef.mounted ||
          _iranRulesProfileId != profileId ||
          _configRef.read(currentProfileIdProvider) != profileId ||
          !_configRef.read(isStartProvider))
        return;
      if (_recoveringConfigAuto ||
          _autoHealthRunning ||
          _foregroundProbeRuns > 0 ||
          _configRef.read(configConnectingProvider)) {
        _queueIranRulesApply(profileId);
        return;
      }
      try {
        final iran = _iranRules!;
        final profile = _configRef.read(profilesProvider).getProfile(profileId);
        if (profile == null) return;
        final raw = loadPlainYaml(await (await profile.file).readAsString());
        if (raw is! Map ||
            raw[configPoolMarker] != true ||
            raw['rules'] is! List)
          return;
        final providers = raw['rule-providers'];
        final existing = providers is Map
            ? providers.keys.toSet()
            : <Object?>{};
        if (iran.providers.keys.every(existing.contains)) {
          for (final name in iran.providers.keys) {
            await _core.updateExternalProvider(name);
          }
          return;
        }
        final routes = (raw['rules'] as List).whereType<String>().where(
          (rule) =>
              !rule.startsWith('MATCH,') &&
              !rule.startsWith('RULE-SET,ubique-iran-') &&
              rule != 'DOMAIN-SUFFIX,ir,DIRECT',
        );
        raw['rule-providers'] = {
          if (providers is Map) ...providers,
          ...iran.providers,
        };
        raw['rules'] = [...iran.rules, ...routes, 'MATCH,$configPoolGroup'];
        final data = utf8.encode(await encodeYamlTask(raw));
        if (!_configRef.mounted ||
            _configRef.read(currentProfileIdProvider) != profileId)
          return;
        final saved = await profile.saveFile(
          data,
          validate: (path, _) => _core.validateConfig(path),
        );
        _configRef.read(profilesProvider.notifier).put(saved);
        if (_configRef.read(currentProfileIdProvider) == profileId &&
            _configRef.read(isStartProvider)) {
          await _configRef.read(setupActionProvider.notifier).applyProfile();
        }
      } on Exception catch (error) {
        commonPrint.log(
          'Iran rule refresh: $error',
          logLevel: LogLevel.warning,
        );
      }
    });
  }

  bool get _runningConfigPool =>
      _configRef.mounted &&
      _configNetworkOnline &&
      _configRef.read(isStartProvider) &&
      !_configRef.read(suspendProvider) &&
      !_configRef.read(configConnectingProvider) &&
      _configRef.read(patchClashConfigProvider).mode != Mode.direct &&
      _configRef.read(coreStatusProvider) == CoreStatus.connected &&
      _configRef.read(configSelectionProvider).poolId != null &&
      _configRef.read(configSelectionProvider).poolId ==
          _configRef.read(currentProfileIdProvider);

  Future<void> handleConfigNetworkChanged({
    String? networkKey,
    bool online = true,
  }) async {
    if (networkKey != null &&
        networkKey == _configNetworkKey &&
        online == _configNetworkOnline)
      return;
    if (!online && !_configNetworkOnline) return;
    _configNetworkOnline = online;
    _configNetworkEpoch++;
    _configNetworkKey = networkKey;
    _stableHealthRounds = _slowHealthRounds = 0;
    _lastHealthSignal = null;
    _healthNode = null;
    _autoHealthTimer?.cancel();
    _subscriptionProbeTimer?.cancel();
    if (!online) return;
    final namespace =
        networkKey != null &&
            networkKey.startsWith('android:') &&
            networkKey.split(':').length > 2
        ? networkKey.substring(0, networkKey.lastIndexOf(':'))
        : networkKey;
    _ConfigProbeCache.instance.setNetwork(
      namespace ?? 'host-${DateTime.now().microsecondsSinceEpoch}',
    );
    _configRef.read(delayDataSourceProvider.notifier).value = {};
    _configRef.read(configCatalogRevisionProvider.notifier).markChanged();
    _handoverPending = _configRef.read(isStartProvider);
    queueAutoHealth(after: const Duration(milliseconds: 350));
    queueSubscriptionProbes(after: const Duration(seconds: 15));
  }

  void signalAutoRouteDegradation(String node) {
    if (!_usesRunningAutoPool || _activeConfigNode != node) return;
    final now = DateTime.now();
    if (_lastHealthSignal != null &&
        now.difference(_lastHealthSignal!) < const Duration(seconds: 15))
      return;
    _lastHealthSignal = now;
    queueAutoHealth(after: const Duration(milliseconds: 250));
  }

  String? get _activeConfigNode {
    final groups = _configRef.read(groupsProvider);
    final selected = groups.getGroup(configPoolGroup)?.realNow;
    return selected == configPoolAutoGroup
        ? groups.getGroup(configPoolAutoGroup)?.realNow
        : selected;
  }

  void queueAutoHealth({Duration after = const Duration(minutes: 2)}) {
    if (!_runningConfigPool) {
      _autoHealthTimer?.cancel();
      return;
    }
    if (_configRef.read(configSelectionProvider).manual && !_handoverPending)
      return;
    if (_autoHealthRunning) {
      if (after < const Duration(seconds: 2)) _autoHealthPending = true;
      return;
    }
    _autoHealthTimer?.cancel();
    _autoHealthTimer = Timer(after, () => unawaited(_runAutoHealth()));
  }

  Future<Delay?> _testLiveNode(
    String node,
    String url,
    bool Function() current,
  ) async {
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    if (!current()) return null;
    final configured = _configRef.read(appSettingProvider).delayTestTimeout;
    final timeout = configured <= 0 ? 5000 : configured.clamp(1, 30000);
    try {
      final measured = await cache.measure(url, node, () async {
        final delay = await _core.testDelay(
          TestDelayParams(proxyName: node, testUrl: url, timeout: timeout),
        );
        return (delay: delay, country: null);
      }, accept: current);
      if (!current()) return null;
      if (url == _configProbeUrl && measured.delay.value != null) {
        _configRef
            .read(delayDataSourceProvider.notifier)
            .setDelay(measured.delay);
      }
      return measured.delay;
    } on Exception {
      return null;
    }
  }

  List<String> _liveBackupNames(String? excluded) {
    final cache = _ConfigProbeCache.instance;
    final url = _configProbeUrl;
    final group = _configRef.read(groupsProvider).getGroup(configPoolAutoGroup);
    return (group?.all.map((proxy) => proxy.name) ?? const <String>[])
        .where(
          (node) =>
              node != excluded &&
              node.startsWith('ubq-') &&
              !cache.isDead(url, node),
        )
        .toList()
      ..sort((a, b) => cache.score(url, a).compareTo(cache.score(url, b)));
  }

  Future<Delay?> _verifyLiveBackup(
    String? excluded,
    bool Function() current, {
    bool fast = false,
  }) async {
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    if (!current()) return null;
    final url = _configProbeUrl;
    final candidates = _liveBackupNames(excluded);
    for (var start = 0; start < candidates.length && current(); start += 3) {
      final first = Completer<Delay?>();
      final tested =
          Future.wait(
            candidates.skip(start).take(3).map((node) async {
              final result = await _testLiveNode(node, url, current);
              if (fast &&
                  result != null &&
                  (result.value ?? 0) > 0 &&
                  !first.isCompleted)
                first.complete(result);
              return result;
            }),
          ).then((results) {
            final good =
                results
                    .whereType<Delay>()
                    .where((delay) => (delay.value ?? 0) > 0)
                    .toList()
                  ..sort(
                    (a, b) => cache
                        .score(url, a.name)
                        .compareTo(cache.score(url, b.name)),
                  );
            return good.firstOrNull;
          });
      final best = fast
          ? await Future.any([first.future, tested])
          : await tested;
      if (best != null) return best;
    }
    return null;
  }

  Future<bool> _applyLiveAutoPick(String node, bool Function() current) async {
    if (!current() || !_usesRunningAutoPool) return false;
    final epoch = _configNetworkEpoch;
    final runEpoch = _autoRunEpoch;
    final profileId = _configRef.read(currentProfileIdProvider);
    final result = await _core.changeProxy(
      ChangeProxyParams(groupName: configPoolAutoGroup, proxyName: node),
    );
    if (result.message.isNotEmpty ||
        !_usesRunningAutoPool ||
        epoch != _configNetworkEpoch ||
        runEpoch != _autoRunEpoch ||
        _configRef.read(currentProfileIdProvider) != profileId)
      return false;
    await _configRef.read(proxiesActionProvider.notifier).updateGroups();
    if (!_usesRunningAutoPool ||
        epoch != _configNetworkEpoch ||
        runEpoch != _autoRunEpoch ||
        _activeConfigNode != node)
      return false;
    updateCurrentSelectedMap(configPoolAutoGroup, node);
    if (result.changed)
      _configRef.read(routeTrackerProvider.notifier).markPicked();
    return true;
  }

  Future<void> _runAutoHealth() async {
    if (!_runningConfigPool || _autoHealthRunning) return;
    final selection = _configRef.read(configSelectionProvider);
    final manual = selection.manual;
    if (manual && !_handoverPending) return;
    final epoch = _configNetworkEpoch;
    final runEpoch = _autoRunEpoch;
    bool current() =>
        _runningConfigPool &&
        epoch == _configNetworkEpoch &&
        runEpoch == _autoRunEpoch &&
        _configRef.read(configSelectionProvider).manual == manual &&
        _configRef.read(currentProfileIdProvider) == selection.poolId;
    _autoHealthRunning = true;
    final handover = _handoverPending;
    _handoverPending = false;
    var next = const Duration(minutes: 3);
    final cache = _ConfigProbeCache.instance;
    try {
      await cache.load();
      if (!current()) return;
      final node = _activeConfigNode;
      if (node == null || !node.startsWith('ubq-')) {
        if (!manual)
          await recoverConfigAuto(requested: handover, stillCurrent: current);
        if (manual) _handoverPending = true;
        next = const Duration(seconds: 20);
        return;
      }
      if (_healthNode != node) {
        _healthNode = node;
        _stableHealthRounds = _slowHealthRounds = 0;
      }
      final url = _configProbeUrl;
      final previous = cache.recent(url, node);
      final measured = await _testLiveNode(node, url, current);
      if (!current() || measured == null) return;
      final delay = measured.value ?? 0;
      final slow =
          delay > 0 &&
          previous != null &&
          previous.samples >= 2 &&
          previous.mean > 0 &&
          delay > previous.mean + 80 &&
          delay > previous.mean * 1.35;
      _slowHealthRounds = slow ? _slowHealthRounds + 1 : 0;
      _stableHealthRounds = delay > 0 && !slow ? _stableHealthRounds + 1 : 0;
      if (manual) {
        if (delay <= 0) {
          _handoverPending = true;
          next = const Duration(seconds: 20);
        }
        return;
      }
      if (_activeConfigNode != node) {
        if (handover) _handoverPending = true;
        next = const Duration(seconds: 2);
        return;
      }
      if (handover || delay <= 0 || _slowHealthRounds >= 2) {
        final backup = await _verifyLiveBackup(node, current, fast: delay <= 0);
        if (!current()) return;
        final better =
            backup != null &&
            (delay <= 0 ||
                (_slowHealthRounds >= 2 &&
                    (backup.value ?? 0) + 60 < delay &&
                    cache.score(url, backup.name) + 30 <
                        cache.score(url, node)));
        if (backup != null && better) {
          await _applyLiveAutoPick(backup.name, current);
          _stableHealthRounds = _slowHealthRounds = 0;
          next = const Duration(minutes: 1);
        } else if (delay <= 0) {
          final secondUrl = url.contains('cloudflare.com')
              ? 'https://www.gstatic.com/generate_204'
              : 'https://cp.cloudflare.com/generate_204';
          final secondary = await _testLiveNode(node, secondUrl, current);
          if (current() && (secondary?.value ?? 0) > 0)
            cache.clearFailureStreak(url, node);
          if (current() && (secondary?.value ?? 0) <= 0) {
            await recoverConfigAuto(
              failingNode: node,
              requested: handover,
              stillCurrent: current,
              skipLive: true,
            );
          }
          next = const Duration(seconds: 25);
        }
      } else if (_stableHealthRounds >= 3) {
        final traffic = _configRef.read(totalTrafficProvider);
        final idle =
            _lastHealthTraffic != null &&
            traffic.up == _lastHealthTraffic!.up &&
            traffic.down == _lastHealthTraffic!.down;
        next = Duration(minutes: idle ? 12 : 7);
        _lastHealthTraffic = traffic;
      } else if (slow) {
        next = const Duration(seconds: 20);
      }
    } on Exception catch (error) {
      commonPrint.log('Auto health check: $error', logLevel: LogLevel.warning);
      next = const Duration(seconds: 30);
    } finally {
      await cache.save();
      _autoHealthRunning = false;
      if (_configRef.mounted) {
        final pending = _autoHealthPending || _handoverPending;
        _autoHealthPending = false;
        queueAutoHealth(
          after: pending && epoch != _configNetworkEpoch
              ? const Duration(milliseconds: 350)
              : pending && !manual
              ? const Duration(seconds: 2)
              : next,
        );
      }
    }
  }
}
