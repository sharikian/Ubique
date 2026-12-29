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
          _configRef.read(currentProfileIdProvider) != profileId)
        return;
      if (!_configRef.read(isStartProvider) &&
          !_configRef.read(configConnectingProvider))
        return;
      if (_autoQuality.protected(DateTime.now()) ||
          _recoveringConfigAuto ||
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
              !IranRulesCache.directSuffixes.contains(rule),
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
          if (!_autoQuality.protected(DateTime.now())) {
            await _configRef.read(setupActionProvider.notifier).applyProfile();
          }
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
    if (_configRef.read(isStartProvider)) {
      control.routeMetric(RouteMetric.networkChanges);
    }
    _configNetworkOnline = online;
    _configNetworkEpoch++;
    _configNetworkKey = networkKey;
    _slowHealthRounds = 0;
    _autoQuality.reset();
    _configRef.read(routeHealthProvider.notifier).reset(offline: !online);
    _lastHealthSignal = null;
    _healthNode = null;
    _autoHealthTimer?.cancel();
    _autoHealthAt = null;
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

  void protectSensitiveRoute(String node) {
    if (!_usesRunningAutoPool || _activeConfigNode != node) return;
    _autoQuality.protectSensitiveRoute(DateTime.now());
  }

  void signalAutoRouteDegradation(String node) {
    if (!_usesRunningAutoPool || _activeConfigNode != node) return;
    final now = DateTime.now();
    if (_lastHealthSignal != null &&
        now.difference(_lastHealthSignal!) < const Duration(seconds: 15))
      return;
    _lastHealthSignal = now;
    control.routeMetric(RouteMetric.routeErrors);
    if (_autoQuality.protected(now) && _autoQuality.receiving(now)) return;
    queueAutoHealth(after: const Duration(milliseconds: 250));
  }

  void recordAutoTraffic({
    required int download,
    required int upload,
    required bool realtime,
    required bool sensitive,
  }) {
    if (!_usesRunningAutoPool) return;
    final now = DateTime.now();
    if (_autoQuality.record(
          now,
          download: download,
          upload: upload,
          realtime: realtime,
          sensitive: sensitive,
        ) &&
        !_autoQuality.protected(now)) {
      queueAutoHealth(
        after: Duration(seconds: _autoQuality.slowing(now) ? 2 : 8),
      );
    }
  }

  String? get _activeConfigNode {
    final groups = _configRef.read(groupsProvider);
    final selected = groups.getGroup(configPoolGroup)?.realNow;
    return selected == configPoolAutoGroup
        ? groups.getGroup(configPoolAutoGroup)?.realNow
        : selected;
  }

  void queueAutoHealth({Duration after = const Duration(seconds: 5)}) {
    if (!_runningConfigPool) {
      _autoHealthTimer?.cancel();
      _autoHealthAt = null;
      return;
    }
    if (_autoHealthRunning) {
      if (after <= const Duration(seconds: 8)) _autoHealthPending = true;
      return;
    }
    final due = DateTime.now().add(after);
    if (_autoHealthAt != null && !_autoHealthAt!.isAfter(due)) return;
    _autoHealthTimer?.cancel();
    _autoHealthAt = due;
    _autoHealthTimer = Timer(after, () {
      _autoHealthAt = null;
      unawaited(_runAutoHealth());
    });
  }

  Future<Delay?> _testLiveNode(
    String node,
    String url,
    bool Function() current, {
    bool independent = false,
    bool deferFailure = false,
  }) async {
    final cache = _ConfigProbeCache.instance;
    await cache.load();
    if (!current()) return null;
    final configured = _configRef.read(appSettingProvider).delayTestTimeout;
    final budget = configured <= 0 ? 5000 : configured.clamp(1, 30000);
    final timeout = independent ? budget.clamp(1, 4000) : budget;
    try {
      final measured = await cache.measure(
        url,
        node,
        () async {
          final params = TestDelayParams(
            proxyName: node,
            testUrl: url,
            timeout: timeout,
          );
          final delay = await (independent
              ? _core.proxyLatency(params)
              : _core.testDelay(params));
          return (delay: delay, country: null);
        },
        accept: current,
        recordFailure: !deferFailure,
      );
      if (!current()) return null;
      if (url == _configProbeUrl &&
          measured.delay.value != null &&
          (!deferFailure || measured.delay.value! > 0)) {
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
    final now = DateTime.now();
    final group = _configRef.read(groupsProvider).getGroup(configPoolAutoGroup);
    return (group?.all.map((proxy) => proxy.name) ?? const <String>[])
        .where(
          (node) =>
              node != excluded &&
              node.startsWith('ubq-') &&
              !cache.isDead(url, node),
        )
        .toList()
      ..sort((a, b) {
        return (cache.score(url, a) + _autoQuality.penalty(a, now)).compareTo(
          cache.score(url, b) + _autoQuality.penalty(b, now),
        );
      });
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
    final checkedAt = DateTime.now();
    final preferred = candidates.where(
      (id) => _autoQuality.penalty(id, checkedAt) == 0,
    );
    final fallback = candidates.where(
      (id) => _autoQuality.penalty(id, checkedAt) > 0,
    );
    final batches = [preferred.toList(), fallback.toList()];
    for (final batch in batches) {
      for (var start = 0; start < batch.length && current(); start += 3) {
        final first = Completer<Delay?>();
        final tested =
            Future.wait(
              batch.skip(start).take(3).map((node) async {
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
    }
    return null;
  }

  Future<bool> _applyLiveAutoPick(
    String node,
    bool Function() current, {
    bool requested = false,
  }) async {
    if (!current() || !_usesRunningAutoPool) return false;
    final network = _configNetworkEpoch;
    final run = _autoRunEpoch;
    var switched = false;
    try {
      switched = await _changeLiveRoute(node, current);
      return switched;
    } finally {
      if (!requested &&
          network == _configNetworkEpoch &&
          run == _autoRunEpoch &&
          _usesRunningAutoPool &&
          (switched || current())) {
        control.routeMetric(
          switched ? RouteMetric.liveSwitched : RouteMetric.liveSwitchFailed,
        );
      }
    }
  }

  Future<bool> _changeLiveRoute(String node, bool Function() current) async {
    if (!current() || !_usesRunningAutoPool) return false;
    final epoch = _configNetworkEpoch;
    final runEpoch = _autoRunEpoch;
    final profileId = _configRef.read(currentProfileIdProvider);
    final previous = _activeConfigNode;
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
    final now = DateTime.now();
    if (result.changed && previous != null && previous != node) {
      _autoQuality.failed(previous, now);
    }
    _autoQuality.switched(now);
    if (result.changed)
      _configRef.read(routeTrackerProvider.notifier).markPicked();
    return true;
  }

  Future<List<Delay>> _exploreAutoBackups(
    String active,
    bool Function() current,
  ) async {
    final cache = _ConfigProbeCache.instance;
    final url = _configProbeUrl;
    final candidates = _liveBackupNames(active);
    if (candidates.isEmpty || !current()) return [];
    final recent = candidates.toList()
      ..sort(
        (a, b) => (cache.recent(url, a)?.time ?? 0).compareTo(
          cache.recent(url, b)?.time ?? 0,
        ),
      );
    final tested = await Future.wait(
      {
        candidates.first,
        if (_slowHealthRounds > 0) recent.first,
      }.map((node) => _testLiveNode(node, url, current, independent: true)),
    );
    final rankedAt = DateTime.now();
    final good =
        tested
            .whereType<Delay>()
            .where((delay) => (delay.value ?? 0) > 0)
            .toList()
          ..sort(
            (a, b) =>
                (cache.score(url, a.name) +
                        _autoQuality.penalty(a.name, rankedAt))
                    .compareTo(
                      cache.score(url, b.name) +
                          _autoQuality.penalty(b.name, rankedAt),
                    ),
          );
    return good;
  }

  void _reportHealth(String node, int delay, {bool uncertain = false}) {
    if (!_runningConfigPool || _activeConfigNode != node) return;
    if (uncertain) control.routeMetric(RouteMetric.unreachable);
    _configRef
        .read(routeHealthProvider.notifier)
        .sample(node, delay, uncertain: uncertain);
  }

  Future<bool> _internetReachable() async {
    if (!_configRef.mounted || !_configNetworkOnline) return false;
    final epoch = _configNetworkEpoch;
    final core = _core;
    Future<bool> check(String url) async {
      try {
        final result = await core.proxyLatency(
          TestDelayParams(proxyName: 'DIRECT', testUrl: url, timeout: 2400),
        );
        return (result.value ?? 0) > 0;
      } on Exception {
        return false;
      }
    }

    final checks = [
      check('https://cp.cloudflare.com/generate_204'),
      check('https://www.gstatic.com/generate_204'),
    ];
    final success = await Stream.fromFutures(checks).contains(true);
    return epoch == _configNetworkEpoch && _configNetworkOnline && success;
  }

  Future<String> configFailureMessage() async =>
      (await configFailure()).message;

  Future<({String message, RouteMetric cause})> configFailure() async {
    final strings = currentAppLocalizations;
    if (_configNetworkOnline && await _internetReachable()) {
      return (message: strings.configNoWorking, cause: RouteMetric.noCandidate);
    }
    return (
      message: _configNetworkOnline
          ? '${strings.internet} · ${strings.networkTimeoutError.trim()}'
          : strings.noNetwork,
      cause: RouteMetric.internetUnconfirmed,
    );
  }

  Future<void> _runAutoHealth() async {
    if (!_runningConfigPool || _autoHealthRunning) return;
    final selection = _configRef.read(configSelectionProvider);
    final manual = selection.manual;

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
    var next = const Duration(minutes: 1);
    final cache = _ConfigProbeCache.instance;
    try {
      await cache.load();
      if (!current()) return;
      final node = _activeConfigNode;
      if (node == null || node.isEmpty) {
        next = const Duration(seconds: 5);
        return;
      }
      if (!node.startsWith('ubq-')) {
        if (!manual &&
            node == 'REJECT' &&
            !_autoQuality.receiving(DateTime.now())) {
          await recoverConfigAuto(requested: handover, stillCurrent: current);
        }
        next = const Duration(seconds: 20);
        return;
      }
      if (_healthNode != node) {
        if (_healthNode != null) _autoQuality.switched(DateTime.now());
        _healthNode = node;
        _slowHealthRounds = 0;
      }
      final url = _configProbeUrl;
      final previous = cache.recent(url, node);
      bool sameRoute() => current() && _activeConfigNode == node;
      final measured = await _testLiveNode(
        node,
        url,
        sameRoute,
        independent: true,
        deferFailure: true,
      );
      if (!sameRoute()) return;
      final delay = measured?.value ?? 0;
      final now = DateTime.now();
      control.routeMetric(RouteMetric.probes);
      if (_autoQuality.activity(now) == AutoTrafficKind.realtime)
        control.routeMetric(RouteMetric.realtime);
      if (delay > 0) {
        control.routeMetric(RouteMetric.replies);
        control.routeMetric(RouteMetric.totalDelayMs, delay);
        control.routeMetric(RouteMetric.maxDelayMs, delay);
      } else {
        control.routeMetric(RouteMetric.failures);
      }
      next = _autoQuality.interval(now);
      final signaled =
          _lastHealthSignal != null &&
          now.difference(_lastHealthSignal!) < const Duration(seconds: 30);
      if (delay <= 0) {
        _slowHealthRounds = 0;
        _autoQuality.resetCandidate();
        final secondUrl = url.contains('cloudflare.com')
            ? 'https://www.gstatic.com/generate_204'
            : 'https://cp.cloudflare.com/generate_204';
        final secondary = await _testLiveNode(
          node,
          secondUrl,
          sameRoute,
          independent: true,
        );
        if (!sameRoute()) return;
        next = const Duration(seconds: 20);
        if ((secondary?.value ?? 0) > 0) {
          control.routeMetric(RouteMetric.secondarySuccess);
          _reportHealth(node, secondary!.value!);
          return;
        }
        bool stalled() =>
            sameRoute() &&
            !_recoveringConfigAuto &&
            !_autoQuality.receiving(DateTime.now());
        if (!stalled()) {
          _reportHealth(node, delay, uncertain: true);
          return;
        }
        void confirmFailure() {
          if (measured == null || measured.value == null) return;
          cache.recordFailure(url, node, delay);
          _configRef.read(delayDataSourceProvider.notifier).setDelay(measured);
          _reportHealth(node, delay);
        }

        if (manual) {
          final reachable = await _internetReachable();
          if (stalled() && reachable) {
            confirmFailure();
          } else if (sameRoute()) {
            _reportHealth(node, delay, uncertain: true);
          }
          return;
        }
        final backup = await _verifyLiveBackup(node, stalled, fast: true);
        if (!stalled()) return;
        if (backup != null) {
          confirmFailure();
          if (await _applyLiveAutoPick(backup.name, stalled)) {
            control.routeMetric(RouteMetric.failover);
            _healthNode = backup.name;
            _reportHealth(backup.name, backup.value!);
            next = const Duration(seconds: 25);
          }
        } else if (await _internetReachable() && stalled()) {
          confirmFailure();
          await recoverConfigAuto(
            failingNode: node,
            requested: handover,
            stillCurrent: () =>
                sameRoute() && !_autoQuality.receiving(DateTime.now()),
            skipLive: true,
          );
        } else if (sameRoute()) {
          _reportHealth(node, delay, uncertain: true);
        }
        return;
      }

      _reportHealth(node, delay);
      final slow =
          delay >= 450 ||
          signaled ||
          _autoQuality.slowing(now) ||
          (previous != null &&
              previous.samples >= 2 &&
              previous.mean > 0 &&
              delay > previous.mean + 80 &&
              delay > previous.mean * 1.35);
      if (slow) control.routeMetric(RouteMetric.slow);
      if (_autoQuality.slowing(now))
        control.routeMetric(RouteMetric.downloadDrop);
      if (!manual && _autoQuality.protected(now)) {
        control.routeMetric(RouteMetric.protectedRounds);
      }
      _slowHealthRounds = slow ? _slowHealthRounds + 1 : 0;
      if (manual || _autoQuality.protected(now)) return;
      if (slow) next = const Duration(seconds: 12);
      if (_autoQuality.activity(now) == AutoTrafficKind.idle &&
          !handover &&
          !slow)
        return;
      bool canImprove() =>
          sameRoute() &&
          !_recoveringConfigAuto &&
          _foregroundProbeRuns == 0 &&
          !_autoQuality.protected(DateTime.now());
      if (!canImprove()) return;
      final backups = await _exploreAutoBackups(node, canImprove);
      if (!canImprove()) return;
      if (backups.isEmpty) {
        _autoQuality.resetCandidate();
        if (_slowHealthRounds >= 3 && !_autoQuality.receiving(DateTime.now())) {
          await recoverConfigAuto(
            failingNode: node,
            stillCurrent: () =>
                sameRoute() && !_autoQuality.protected(DateTime.now()),
            skipLive: true,
          );
        }
        return;
      }
      final backup = backups.first;
      bool better(int active, int candidate) => _autoQuality.prefer(
        now: DateTime.now(),
        node: backup.name,
        activeDelay: active,
        candidateDelay: candidate,
        activeScore: cache.score(url, node),
        candidateScore: cache.score(url, backup.name),
        degraded: _slowHealthRounds >= 2,
      );
      if (!better(delay, backup.value!)) return;
      final confirmed = await Future.wait([
        for (final name in [node, backup.name])
          _testLiveNode(
            name,
            url,
            canImprove,
            independent: true,
            deferFailure: true,
          ),
      ]);
      if (!canImprove()) return;
      final activeDelay = confirmed.first?.value ?? 0;
      final candidateDelay = confirmed.last?.value ?? 0;
      if (activeDelay <= 0) next = const Duration(seconds: 2);
      if (!better(activeDelay, candidateDelay)) return;
      if (await _applyLiveAutoPick(backup.name, canImprove)) {
        control.routeMetric(RouteMetric.betterRoute);
        _healthNode = backup.name;
        _slowHealthRounds = 0;
        _reportHealth(backup.name, candidateDelay);
        next = _autoQuality.interval(DateTime.now());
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
