import 'dart:async';

import 'package:ubique/common/common.dart';
import 'package:ubique/common/service_probe.dart';
import 'package:ubique/core/core.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/plugins/app.dart';
import 'package:ubique/plugins/service.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/providers/auto_switches.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/outbound_ip.dart';
import 'package:ubique/providers/routed_probe.dart';
import 'package:ubique/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/banner.dart';

class AndroidManager extends ConsumerStatefulWidget {
  final Widget child;

  const AndroidManager({super.key, required this.child});

  @override
  ConsumerState<AndroidManager> createState() => _AndroidContainerState();
}

class _AndroidContainerState extends ConsumerState<AndroidManager>
    with ServiceListener {
  late final OutboundIpProbe _outbound;
  bool _watchingOutbound = false;
  String _activeNode = '';
  String _country = '';

  @override
  void initState() {
    super.initState();
    _outbound = ref.read(outboundIpProbeProvider.notifier);
    ref.listenManual(
      autoSwitchesProvider,
      (_, _) => _updateNotificationRoute(),
    );
    ref.listenManual(canRequestAutoSwitchProvider, (_, available) {
      _updateNotificationRoute();
      if (available) unawaited(_drainAutoSwitchRequest());
    }, fireImmediately: true);
    ref.listenManual(
      autoSwitchRequestProvider.select((state) => state.busy),
      (_, busy) => _updateNotificationRoute(),
    );
    ref.listenManual(isStartProvider, (_, running) {
      if (_watchingOutbound == running) return;
      _watchingOutbound = running;
      if (running) {
        _outbound.watch(routedOutbound);
      } else {
        _outbound.unwatch(routedOutbound);
        _activeNode = '';
        _country = '';
        _updateNotificationRoute();
      }
    }, fireImmediately: true);
    ref.listenManual(
      outboundIpProbeProvider.select((state) => state.entryOf(routedOutbound)),
      (_, entry) {
        final stamp = entry.stamp;
        final value = entry.value;
        if (!_watchingOutbound ||
            entry.phase != ProbePhase.fresh ||
            stamp?.proxied != true ||
            value == null)
          return;
        final country = value.countryCode.toUpperCase();
        if (_country != country) {
          _country = country;
          _updateNotificationRoute();
        }
      },
    );
    ref.listenManual(groupsProvider, (_, groups) {
      if (!_watchingOutbound) return;
      final selected = groups.getGroup(configPoolGroup)?.realNow;
      final node = selected == configPoolAutoGroup
          ? groups.getGroup(configPoolAutoGroup)?.realNow
          : selected;
      if (node != null && node.isNotEmpty && node != 'REJECT')
        _setActiveNode(node);
    });
    ref.listenManual(appSettingProvider.select((state) => state.hidden), (
      prev,
      next,
    ) {
      app?.updateExcludeFromRecents(next);
    }, fireImmediately: true);
    ref.listenManual(loadedLocaleProvider, (prev, next) {
      if (prev != null && prev != next && !safeModeBuild) {
        app?.initShortcuts();
        _updateNotificationRoute();
      }
    });
    ref.listenManual(sharedStateProvider, (prev, next) {
      if (prev != next) {
        debouncer.call(FunctionTag.saveSharedFile, () async {
          await preferences.saveShareState(next);
        }, duration: const Duration(seconds: 1));
        if (prev?.needSyncSharedState != next.needSyncSharedState) {
          service?.syncState(next.needSyncSharedState);
        }
      }
    });
    service?.addListener(this);
    app?.onPackagesChanged = _reloadPackages;
  }

  void _setActiveNode(String node) {
    if (_activeNode == node) return;
    _activeNode = node;
    _country = ref.read(configCountriesProvider)[node] ?? '';
    _updateNotificationRoute();
  }

  void _updateNotificationRoute() {
    final target = service;
    if (target != null) {
      unawaited(
        globalState.safeRun(
          () => target.updateNotificationRoute(
            switches: ref.read(autoSwitchesProvider),
            country: _country,
            switchText:
                ref.read(canRequestAutoSwitchProvider) &&
                    !ref.read(autoSwitchRequestProvider).busy
                ? currentAppLocalizations.configSwitchRoute
                : null,
          ),
          silence: true,
        ),
      );
    }
  }

  Future<void> _drainAutoSwitchRequest() async {
    final target = service;
    if (target == null ||
        !ref.read(canRequestAutoSwitchProvider) ||
        ref.read(autoSwitchRequestProvider).busy)
      return;
    final requested = await globalState.safeRun(target.takeAutoSwitchRequest);
    if (mounted && requested == true) {
      await ref.read(autoSwitchRequestProvider.notifier).request();
    }
  }

  @override
  void onAutoSwitchRequested() => unawaited(_drainAutoSwitchRequest());

  /// A reload reads every installed app's label, and a round of store updates
  /// reports each app on its own.
  void _reloadPackages() {
    if (ref.read(packagesProvider).isEmpty) {
      return;
    }
    debouncer.call(FunctionTag.reloadPackages, () async {
      if (mounted) {
        await ref.read(systemActionProvider.notifier).getPackages();
      }
    }, duration: const Duration(seconds: 2));
  }

  @override
  void dispose() {
    if (_watchingOutbound) _outbound.unwatch(routedOutbound);
    debouncer.cancel(FunctionTag.reloadPackages);
    if (app?.onPackagesChanged == _reloadPackages) {
      app?.onPackagesChanged = null;
    }
    service?.removeListener(this);
    super.dispose();
  }

  @override
  void onServiceEvent(CoreEvent event) {
    coreEventManager.sendEvent(event);
    super.onServiceEvent(event);
  }

  @override
  void onServiceStopped([ServiceStartFailure? failure]) {
    unawaited(ref.read(setupActionProvider.notifier).setRunning(false));
    if (failure != null) {
      dialogs.showBanner(failure.label, level: BannerLevel.error);
    }
    super.onServiceStopped(failure);
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
