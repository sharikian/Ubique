part of '../action.dart';

@Riverpod(keepAlive: true)
class ProfilesAction extends _$ProfilesAction {
  final _managedImports = <String, Future<void>>{};
  Timer? _subscriptionProbeTimer;
  bool _subscriptionProbeRunning = false;
  int _foregroundProbeRuns = 0;
  bool _recoveringConfigAuto = false;
  DateTime? _lastAutoRecovery;
  Timer? _autoHealthTimer;
  DateTime? _autoHealthAt;
  bool _autoHealthRunning = false;
  bool _autoHealthPending = false;
  bool _handoverPending = false;
  bool _configNetworkOnline = true;
  int _configNetworkEpoch = 0;
  int _autoRunEpoch = 0;
  String? _configNetworkKey;
  String? _healthNode;
  int _slowHealthRounds = 0;
  DateTime? _lastHealthSignal;
  final _autoQuality = AutoQualityPolicy();
  IranRulesCache? _iranRules;
  int? _iranRulesProfileId;
  Timer? _iranRulesApplyTimer;

  CoreController get _core => ref.read(coreHandlerProvider);
  Ref get _configRef => ref;

  @override
  void build() {
    ref.onDispose(() {
      _subscriptionProbeTimer?.cancel();
      _autoHealthTimer?.cancel();
      _iranRules?.dispose();
      _iranRulesApplyTimer?.cancel();
    });
    ref.listen(coreStatusProvider, (_, next) {
      if (next == CoreStatus.connected) {
        queueSubscriptionProbes();
        queueAutoHealth();
      }
    });
    ref.listen(configConnectingProvider, (previous, next) {
      if (previous == true && !next) {
        queueSubscriptionProbes();
        queueAutoHealth();
      }
    });
    ref.listen(isStartProvider, (_, running) {
      _autoRunEpoch++;
      if (running) {
        queueAutoHealth();
      } else {
        _autoHealthTimer?.cancel();
        _autoHealthAt = null;
        _healthNode = null;
        _slowHealthRounds = 0;
        _autoQuality.reset();
        ref
            .read(routeHealthProvider.notifier)
            .reset(offline: !_configNetworkOnline);
        _lastHealthSignal = null;
        _handoverPending = false;
      }
    });
    ref.listen(
      configSelectionProvider.select(
        (state) => (state.poolId, state.manual, state.node),
      ),
      (_, _) {
        _autoRunEpoch++;
        _autoQuality.reset();
        ref
            .read(routeHealthProvider.notifier)
            .reset(offline: !_configNetworkOnline);
        queueAutoHealth();
      },
    );
    ref.listen(currentProfileIdProvider, (_, _) {
      _autoRunEpoch++;
      _autoQuality.reset();
      ref
          .read(routeHealthProvider.notifier)
          .reset(offline: !_configNetworkOnline);
      queueAutoHealth();
    });
    ref.listen(autoSwitchPausedProvider, (_, paused) {
      _autoRunEpoch++;
      _slowHealthRounds = 0;
      _autoQuality.resetCandidate();
      _lastHealthSignal = null;
      queueAutoHealth(
        after: paused ? const Duration(seconds: 30) : Duration.zero,
      );
    });
    ref.listen(suspendProvider, (_, _) => queueAutoHealth());
    ref.listen(
      patchClashConfigProvider.select((state) => state.mode),
      (_, _) => queueAutoHealth(),
    );
    ref.listen(profilesProvider, (previous, next) {
      List<(int, DateTime?)> subscriptions(List<Profile> profiles) => [
        for (final profile in profiles)
          if (profile.type == ProfileType.url)
            (profile.id, profile.lastUpdateDate),
      ];
      if (!listEquals(
        subscriptions(previous ?? const []),
        subscriptions(next),
      )) {
        queueSubscriptionProbes();
      }
    });
    queueSubscriptionProbes();
    queueAutoHealth();
  }

  void updateCurrentSelectedMap(String groupName, String proxyName) {
    final currentProfile = ref.read(currentProfileProvider);
    if (currentProfile != null &&
        currentProfile.selectedMap[groupName] != proxyName) {
      final selectedMap = Map<String, String>.from(currentProfile.selectedMap)
        ..[groupName] = proxyName;
      ref
          .read(profilesProvider.notifier)
          .put(currentProfile.copyWith(selectedMap: selectedMap));
    }
  }

  /// An empty [proxyName] forgets the group's pick.
  void setSelection(int profileId, String groupName, String proxyName) {
    final profile = ref.read(profilesProvider).getProfile(profileId);
    if (profile == null ||
        (profile.selectedMap[groupName] ?? '') == proxyName) {
      return;
    }
    final selectedMap = Map<String, String>.from(profile.selectedMap);
    if (proxyName.isEmpty) {
      selectedMap.remove(groupName);
    } else {
      selectedMap[groupName] = proxyName;
    }
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(selectedMap: selectedMap));
  }

  Future<void> deleteProfile(int id) async {
    final managedSource = control.knownManagedProfileIds.contains(id);
    await ref.read(profilesProvider.notifier).del(id);
    await clearEffect(id);
    final currentProfileId = ref.read(currentProfileIdProvider);
    if (currentProfileId == id) {
      final profiles = ref.read(profilesProvider);
      if (profiles.isNotEmpty) {
        final updateId = profiles.first.id;
        ref.read(currentProfileIdProvider.notifier).value = updateId;
      } else {
        ref.read(currentProfileIdProvider.notifier).value = null;
        unawaited(ref.read(setupActionProvider.notifier).setRunning(false));
      }
    }
    if (managedSource) await refreshActiveConfigPool(stopIfUnavailable: true);
  }

  Future<void> removeImportedProxy(String proxyName) async {
    final profile = ref.read(currentProfileProvider);
    if (profile == null || profile.type != ProfileType.file) return;
    final content = loadPlainYaml(await (await profile.file).readAsString());
    if (content is! Map<String, Object?> ||
        content['proxies'] is! List<Object?> ||
        content['proxy-groups'] is! List<Object?>) {
      throw MessageException(currentAppLocalizations.importConfigInvalid);
    }
    final proxies = content['proxies']! as List<Object?>;
    final groups = content['proxy-groups']! as List<Object?>;
    final group = groups.whereType<Map<String, Object?>>().firstWhereOrNull(
      (item) =>
          item['name'] is String &&
          (item['name'] as String).startsWith(defaultAutoProfileGroupName) &&
          item['type'] == GroupType.URLTest.value,
    );
    final index = proxies.indexWhere(
      (item) => item is Map && item['name'] == proxyName,
    );
    final members = group?['proxies'];
    if (group == null || members is! List<Object?> || index == -1) {
      throw MessageException(currentAppLocalizations.importConfigInvalid);
    }
    if (proxies.length == 1) {
      await deleteProfile(profile.id);
      return;
    }
    proxies.removeAt(index);
    members.remove(proxyName);
    final updated = await profile.saveFile(
      Uint8List.fromList(utf8.encode(await encodeYamlTask(content))),
      validate: (path, key) => _core.validateProfile(path, key),
    );
    final selectedMap = Map<String, String>.from(updated.selectedMap)
      ..remove(group['name']);
    ref
        .read(profilesProvider.notifier)
        .put(updated.copyWith(selectedMap: selectedMap));
    if (ref.read(currentProfileIdProvider) == profile.id &&
        ref.read(isStartProvider)) {
      await ref.read(setupActionProvider.notifier).applyProfile(force: true);
    }
  }

  Future<String?> validateConfigWithData(List<int> data) async {
    return _core.validateConfigWithData(data);
  }

  Future<void> autoUpdateProfiles() async {
    for (final id in [
      for (final profile in ref.read(profilesProvider)) profile.id,
    ]) {
      final profile = ref.read(profilesProvider).getProfile(id);
      if (profile == null || !profile.autoUpdate) continue;
      final isNotNeedUpdate = profile.lastUpdateDate
          ?.add(profile.autoUpdateDuration)
          .isBeforeNow;
      if (isNotNeedUpdate == false || profile.type != ProfileType.url) {
        continue;
      }
      try {
        await updateProfile(profile);
      } catch (e) {
        commonPrint.log(compactError(e), logLevel: LogLevel.warning);
      }
    }
  }

  void putProfile(Profile profile) {
    ref.read(profilesProvider.notifier).put(profile);
    ref.read(configCatalogRevisionProvider.notifier).markChanged();
    if (ref.read(currentProfileIdProvider) != null) return;
    ref.read(currentProfileIdProvider.notifier).value = profile.id;
  }

  Future<List<Profile>> providerUsers(Profile profile) async {
    if (profile.type == ProfileType.custom) {
      return const [];
    }
    final users = await ref
        .read(clashProvidersActionProvider.notifier)
        .profilesReferencing(ProviderKind.proxy, profile.realLabel);
    return [
      for (final user in users)
        if (user.id != profile.id) user,
    ];
  }

  /// Where a profile's own group takes a name, the name stands for that group.
  Future<List<Profile>> proxyUsers(Set<String> names) async {
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    final users = <Profile>[];
    for (final profile in ref.read(profilesProvider)) {
      if (profile.type != ProfileType.custom) {
        continue;
      }
      final groups = await database.proxyGroupsDao.query(profile.id).get();
      final inUse = proxyNamesInUse(
        names.difference({for (final group in groups) group.name}),
        groups: groups,
        ruleTargets: ruleTargets[profile.id] ?? const {},
        dialerTargets: dialerTargets[profile.id] ?? const {},
        overrides: profile.overrides,
      );
      if (inUse.isNotEmpty) {
        users.add(profile);
      }
    }
    return users;
  }

  Future<Set<String>> groupsInUse(int profileId, Set<int> groupIds) async {
    final groups = await database.proxyGroupsDao.query(profileId).get();
    final names = {
      for (final group in groups)
        if (groupIds.contains(group.id)) group.name,
    };
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    return proxyNamesInUse(
      names,
      groups: groups.where((group) => !groupIds.contains(group.id)),
      ruleTargets: ruleTargets[profileId] ?? const {},
      dialerTargets: dialerTargets[profileId] ?? const {},
      overrides:
          ref.read(profilesProvider).getProfile(profileId)?.overrides ??
          const ProfileOverrides(),
    );
  }

  Future<void> updateProfiles() async {
    for (final id in [
      for (final profile in ref.read(profilesProvider)) profile.id,
    ]) {
      final profile = ref.read(profilesProvider).getProfile(id);
      if (profile == null || profile.type != ProfileType.url) continue;
      await updateProfile(profile, showLoading: true);
    }
  }

  Future<void> updateProfile(
    Profile profile, {
    bool showLoading = false,
  }) async {
    final operation = showLoading
        ? ref.read(updatingKeysProvider.notifier).start(profile.updatingKey)
        : null;
    try {
      ref.read(profilesProvider.notifier).put(profile);
      final updated = await profile.update(
        validate: (path, key) => _core.validateProfile(path, key),
      );
      // The download can take minutes; edits and deletes made meanwhile win.
      final latest = ref.read(profilesProvider).getProfile(profile.id);
      if (latest == null) {
        await clearEffect(profile.id);
        return;
      }
      final newProfile = latest.copyWith(
        label: latest.label.takeFirstValid([updated.label]),
        subscriptionInfo: updated.subscriptionInfo,
        lastUpdateDate: updated.lastUpdateDate,
      );
      ref.read(profilesProvider.notifier).put(newProfile);
      if (profile.id == ref.read(currentProfileIdProvider)) {
        ref
            .read(setupActionProvider.notifier)
            .applyProfileDebounce(silence: true);
      } else {
        final label = ref
            .read(profilesProvider.notifier)
            .labeled(newProfile)
            .realLabel;
        unawaited(
          ref.read(clashProvidersActionProvider.notifier).applyIfReferenced(
            ProviderKind.proxy,
            {label},
            force: true,
          ),
        );
      }
    } finally {
      if (operation != null) {
        ref
            .read(updatingKeysProvider.notifier)
            .stop(profile.updatingKey, operation);
      }
    }
  }

  Future<NpvImportResult> decodeNpvFile({
    required List<int> bytes,
    required String extension,
    String password = '',
  }) async {
    final links = await _core.importNpvFile(
      bytes,
      extension: extension,
      password: password,
    );
    return _decodeShareLinks(links);
  }

  Future<NpvImportResult> decodeClipboardLinks(List<String> links) {
    return _decodeShareLinks(links);
  }

  Future<NpvImportResult> _decodeShareLinks(List<String> links) async {
    final decoded = await _core.decodeShareLinks(links);
    final items = <NpvImportItem>[];
    var skippedCount = 0;
    for (final definitions in decoded) {
      if (definitions.isEmpty) {
        skippedCount++;
        continue;
      }
      final names = [
        for (final definition in definitions)
          if (definition['name'] case final String name when name.isNotEmpty)
            name,
      ];
      final details = [
        for (final definition in definitions)
          [
            definition['type'],
            definition['server'],
          ].where((value) => value is String && value.isNotEmpty).join(' · '),
      ].where((value) => value.isNotEmpty).toSet().join(', ');
      items.add((
        name: names.isEmpty
            ? currentAppLocalizations.profile
            : names.join(', '),
        detail: details,
        proxies: definitions,
      ));
    }
    return (items: items, skippedCount: skippedCount);
  }

  Future<void> addProfileFromFile({
    required String fileName,
    required List<int> bytes,
  }) async {
    globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    ref.read(currentPageLabelProvider.notifier).toProfiles();
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => _withAgeSecretKey(
        Profile.normal(label: fileName),
        (profile) => profile.saveFile(
          Uint8List.fromList(bytes),
          validate: (path, key) => _core.validateProfile(path, key),
        ),
      ),
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
    }
  }

  Future<void> addNpvProfile({
    required String fileName,
    required List<NpvImportItem> selected,
  }) async {
    if (selected.isEmpty) return;
    _showProfiles();
    final label = fileName.replaceFirst(
      RegExp(r'\.(npvt|npvs)$', caseSensitive: false),
      '',
    );
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () async {
        final taken = {...reservedCustomProxyNames};
        final definitions = [
          for (final item in selected)
            for (final definition in item.proxies)
              {
                ...definition,
                'name': freeProxyName(linkProxyName(definition), taken),
              },
        ];
        final invalid = await _core.validateProxies(definitions);
        final proxies = [
          for (final (index, definition) in definitions.indexed)
            if (!invalid.containsKey(index)) definition,
        ];
        if (proxies.isEmpty) {
          throw MessageException(currentAppLocalizations.npvImportNoProfiles);
        }
        final groupName = _automaticGroupName(proxies);
        final config = await encodeYamlTask(
          _automaticProfileConfig(proxies, groupName),
        );
        final saved = await Profile.normal(label: label).saveFile(
          Uint8List.fromList(utf8.encode(config)),
          validate: (path, _) => _core.validateConfig(path),
        );
        return _selectAutomaticProfileGroup(saved, groupName);
      },
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
      await selectPoolForNewImport();
    }
  }

  int addCustomProfile(String label) {
    final profile = Profile.custom(label: label);
    putProfile(profile);
    return profile.id;
  }

  void touchProfile(int id) {
    final profile = ref.read(profilesProvider).getProfile(id);
    if (profile == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(lastUpdateDate: DateTime.now()));
  }

  Future<CustomProfileImport> readCustomImport(
    int profileId,
    Uint8List bytes,
  ) async {
    final profiles = ref.read(profilesProvider);
    final (ruleProviders, proxies, groupNames) = await (
      database.clashProvidersDao.query().get(),
      database.customProxiesDao.query().get(),
      database.proxyGroupsDao.names(except: profileId).get(),
    ).wait;
    final CustomImportApp app = (
      profileLabels: {
        for (final profile in profiles) ...[profile.label, profile.realLabel],
      },
      profileSources: {
        for (final profile in profiles)
          if (profile.type == ProfileType.url)
            (url: profile.url, ageSecretKey: profile.ageSecretKey):
                profile.realLabel,
      },
      ruleProviderLabels: {
        for (final provider in ruleProviders) provider.label,
      },
      ruleProviderSources: {
        for (final provider in ruleProviders)
          if (provider.isRemote)
            (url: provider.url, ageSecretKey: ''): provider.label,
      },
      proxies: [for (final proxy in proxies) proxy.definition],
      groupNames: groupNames.toSet(),
    );
    try {
      return await compute(readCustomProfileImport, (bytes: bytes, app: app));
    } on CustomImportException catch (error) {
      final appLocalizations = currentAppLocalizations;
      throw MessageException(switch (error.issue) {
        CustomImportIssue.unreadable => appLocalizations.importConfigInvalid,
        CustomImportIssue.ruleType => appLocalizations.failedItem(
          error.item,
          appLocalizations.ruleTextInvalid,
        ),
        CustomImportIssue.entry => appLocalizations.failedItem(
          error.item,
          error.detail,
        ),
      });
    }
  }

  /// [config] replaces what [profileId] holds. The providers it adds are saved
  /// before the groups and rules naming them, and loaded afterwards; the
  /// future completes once they have loaded.
  Future<void> importCustomProfile(int profileId, CustomProfileImport config) {
    final profiles = ref.read(profilesProvider.notifier);
    final clashProviders = ref.read(clashProvidersProvider.notifier);
    final loads = <({String label, Future<void> Function() load})>[];
    for (final (:label, :url, :ageSecretKey, :content)
        in config.proxyProviders) {
      final profile = Profile.normal(
        label: label,
        url: url,
      ).copyWith(ageSecretKey: ageSecretKey);
      profiles.put(profile);
      loads.add((
        label: label,
        load: url.isNotEmpty
            ? () => updateProfile(profile, showLoading: true)
            : () async => profiles.put(
                await profile.saveFile(
                  utf8.encode(content),
                  validate: (path, key) => _core.validateProfile(path, key),
                ),
              ),
      ));
    }
    for (final (:label, :url, ageSecretKey: _, :content)
        in config.ruleProviders) {
      final provider = ClashProvider.create(label: label, url: url);
      clashProviders.put(provider);
      loads.add((
        label: label,
        load: url.isNotEmpty
            ? () => ref
                  .read(resourcesActionProvider.notifier)
                  .updateRuleProvider(provider)
            : () => ref
                  .read(clashProvidersActionProvider.notifier)
                  .putProvider(provider, content: utf8.encode(content)),
      ));
    }
    final customProxies = ref.read(customProxiesProvider.notifier);
    customProxies.putAll([
      for (final definition in config.proxies)
        CustomProxy.fromDefinition(definition),
    ]);
    final proxyIds = {
      for (final proxy in customProxies.value) proxy.name: proxy.id,
    };
    ref.read(proxyGroupsProvider(profileId).notifier).setAll([
      for (final group in config.proxyGroups) group.copyWith(id: snowflake.id),
    ]);
    ref.read(profileRulesProvider(profileId).notifier).setAll([
      for (final rule in config.rules) rule.copyWith(id: snowflake.id),
    ]);
    ref.read(proxyDialersProvider(profileId).notifier).setAll({
      for (final MapEntry(:key, :value) in config.dialers.entries)
        ?proxyIds[key]: value,
    });
    profiles.updateProfile(
      profileId,
      (profile) => profile.copyWith(overrides: config.overrides),
    );
    return globalState.batchRun(
      loads,
      (item) => item.load(),
      label: (item) => item.label,
      concurrency: maxConcurrentImports,
      tag: null,
    );
  }

  void _showProfiles() {
    if (globalState.navigatorKey.currentState?.canPop() ?? false) {
      globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    ref.read(currentPageLabelProvider.notifier).value = PageLabel.profiles;
  }

  Future<void> addProfileFromLink(
    String link, {
    String? label,
    String ageSecretKey = '',
  }) async {
    _showProfiles();
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => link.isShareLink
          ? _fromShareLinks(Profile.normal(label: label), [link])
          : _withAgeSecretKey(
              Profile.normal(
                label: label,
                url: link,
              ).copyWith(ageSecretKey: ageSecretKey),
              _download,
            ),
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
      if (link.isShareLink) await selectPoolForNewImport();
    }
  }

  /// Ids are taken up front so the list keeps the order of [links]; the share
  /// links among them make up one profile, in the place of the first.
  Future<void> addProfilesFromLinks(List<String> links) async {
    _showProfiles();
    final shareLinks = [
      for (final link in links)
        if (link.isShareLink) link,
    ];
    await globalState.batchRun(
      [
        for (final link in links)
          if (!link.isShareLink)
            (profile: Profile.normal(url: link), shareLinks: const <String>[])
          else if (link == shareLinks.first)
            (profile: Profile.normal(), shareLinks: shareLinks),
      ],
      (item) async => putProfile(
        await (item.shareLinks.isEmpty
            ? _download(item.profile)
            : _fromShareLinks(item.profile, item.shareLinks)),
      ),
      label: (item) => item.shareLinks.firstOrNull ?? item.profile.url,
      concurrency: maxConcurrentImports,
      tag: LoadingTag.profiles,
    );
  }

  Future<Profile> _download(Profile profile) {
    return profile.update(
      validate: (path, key) => _core.validateProfile(path, key),
    );
  }

  Future<void> activateManagedSource(ManagedSubscription source) {
    return _managedImports.putIfAbsent(
      source.id,
      () => _activateManagedSource(source).whenComplete(() {
        _managedImports.remove(source.id);
      }),
    );
  }

  Future<void> _activateManagedSource(ManagedSubscription source) async {
    final id = control.managedProfileId(source.id);
    final profiles = ref.read(profilesProvider);
    if (id != null && profiles.getProfile(id) != null) return;
    final profile = await _download(
      Profile.normal(label: source.name, url: source.url.toString()),
    );
    await control.setManagedProfileId(source.id, profile.id);
    ref.read(profilesProvider.notifier).put(profile);
    ref.read(configCatalogRevisionProvider.notifier).markChanged();
  }

  Future<Profile> _withAgeSecretKey(
    Profile profile,
    Future<Profile> Function(Profile profile) save,
  ) async {
    try {
      return await save(profile);
    } on AgeSecretKeyRequiredException {
      final key = (await dialogs.showAgeSecretKeyInput())?.trim();
      if (key == null || key.isEmpty) {
        rethrow;
      }
      return save(profile.copyWith(ageSecretKey: key));
    }
  }

  Future<Profile> _fromShareLinks(Profile profile, List<String> links) async {
    final appLocalizations = currentAppLocalizations;
    final decoded = await _core.decodeShareLinks(links);
    final taken = {...reservedCustomProxyNames};
    final proxies = <Map<String, dynamic>>[];
    for (final definitions in decoded) {
      if (definitions.isEmpty) {
        throw MessageException(appLocalizations.shareLinksInvalid);
      }
      for (final definition in definitions) {
        final name = freeProxyName(linkProxyName(definition), taken);
        proxies.add({...definition, 'name': name});
      }
    }
    final first = proxies.first['name'] as String;
    final label = proxies.length == 1
        ? first
        : appLocalizations.proxiesProfileLabel(first, proxies.length);
    final groupName = _automaticGroupName(proxies);
    final config = await encodeYamlTask(
      _automaticProfileConfig(proxies, groupName),
    );
    final saved = await profile
        .copyWith(label: profile.label.takeFirstValid([label]))
        .saveFile(
          utf8.encode(config),
          validate: (path, _) => _core.validateConfig(path),
        );
    return _selectAutomaticProfileGroup(saved, groupName);
  }

  Future<void> addProfileFormQrCode() async {
    final url = await globalState.safeRun(picker.pickerConfigQRCode);
    if (url == null) return;
    unawaited(addProfileFromLink(url));
  }

  Future<void> clearEffect(int profileId) async {
    final profilePath = await appPath.getProfilePath(profileId.toString());
    final profileFile = File(profilePath);
    final isExists = await profileFile.exists();
    if (isExists) {
      await profileFile.safeDelete(recursive: true);
    }
    try {
      await _core.clearEffect(profileId);
    } catch (error) {
      commonPrint.log(
        'clearEffect($profileId) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }
}

String _automaticGroupName(List<Map<String, dynamic>> proxies) {
  final names = {
    for (final proxy in proxies)
      if (proxy['name'] is String) proxy['name'] as String,
  };
  var name = defaultAutoProfileGroupName;
  var suffix = 2;
  while (names.contains(name)) {
    name = '$defaultAutoProfileGroupName $suffix';
    suffix++;
  }
  return name;
}

Map<String, Object?> _automaticProfileConfig(
  List<Map<String, dynamic>> proxies,
  String groupName,
) {
  return {
    configPoolMarker: 'import',
    'proxies': proxies,
    'proxy-groups': [
      {
        'name': groupName,
        'type': GroupType.URLTest.value,
        'proxies': [for (final proxy in proxies) proxy['name']],
        'url': 'https://www.gstatic.com/generate_204',
        'interval': 300,
        'timeout': 5000,
        'lazy': false,
      },
    ],
    'rules': ['MATCH,$groupName'],
  };
}

Profile _selectAutomaticProfileGroup(Profile profile, String groupName) {
  return profile.copyWith(
    currentGroupName: groupName,
    selectedMap: {...profile.selectedMap, 'GLOBAL': groupName},
    unfoldSet: {...profile.unfoldSet, groupName},
  );
}
