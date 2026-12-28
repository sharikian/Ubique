import 'dart:async';

import 'package:ubique/common/common.dart';
import 'package:ubique/core/core.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/action.dart';
import 'package:ubique/providers/actions/auto_quality_policy.dart';
import 'package:ubique/providers/app.dart';
import 'package:ubique/providers/config.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/core.dart';
import 'package:ubique/providers/database.dart';
import 'package:ubique/providers/route_state.dart';
import 'package:ubique/providers/state.dart';
import 'package:ubique/views/dashboard/traffic_history.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/banner.dart';

class _TrackedRoute {
  _TrackedRoute(TrackerInfo info)
    : node = info.chains.first,
      automatic = info.chains.contains(configPoolAutoGroup),
      sensitive =
          info.chains.contains(configPoolAutoGroup) &&
          AutoQualityPolicy.sensitiveHost(info.metadata.host),
      udp =
          info.metadata.network.toLowerCase() == 'udp' &&
          !const {'53', '123', '853'}.contains(info.metadata.destinationPort),
      upload = info.upload,
      download = info.download;

  final String node;
  final bool automatic;
  final bool sensitive;
  final bool udp;
  int upload;
  int download;
  int smallRounds = 0;
}

class CoreManager extends ConsumerStatefulWidget {
  final Widget child;

  const CoreManager({super.key, required this.child});

  @override
  ConsumerState<CoreManager> createState() => _CoreContainerState();
}

class _CoreContainerState extends ConsumerState<CoreManager>
    with CoreEventListener {
  CoreController get _core => ref.read(coreHandlerProvider);
  final _trafficNodes = <String, _TrackedRoute>{};

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }

  @override
  void initState() {
    super.initState();
    coreEventManager.addListener(this);
    ref.read(updatingActionProvider.notifier);
    // A rejected profile stays selected on purpose: silently reverting to
    // the previous one hides the error and looks like the switch was lost.
    ref.listenManual(currentProfileIdProvider, (prev, next) {
      if (prev == next) return;
      runAfterFrame(() {
        unawaited(ref.read(setupActionProvider.notifier).fullSetup());
      });
    });
    ref.listenManual(updateParamsProvider, (prev, next) {
      if (prev != next) {
        ref.read(setupActionProvider.notifier).updateConfigDebounce();
      }
    });
    ref.listenManual(setupPatchProvider, (prev, next) {
      if (prev != next) {
        ref
            .read(setupActionProvider.notifier)
            .applyProfileDebounce(silence: true);
      }
    });
    ref.listenManual(globalRulesProvider, (prev, next) {
      if (prev?.value != null && next.hasValue) {
        ref.read(setupActionProvider.notifier).applyIfGlobalRulesUsed();
      }
    });
    ref.listenManual(
      patchClashConfigProvider.select((state) => state.mitm.enable),
      (prev, next) {
        if (prev == false && next) {
          unawaited(ref.read(mitmModulesActionProvider.notifier).autoUpdate());
        }
      },
    );
    ref.listenManual(mitmModulesProvider, (prev, next) {
      if (rsFeature &&
          prev?.value != null &&
          next.hasValue &&
          ref.read(patchClashConfigProvider).mitm.enable) {
        ref
            .read(setupActionProvider.notifier)
            .applyProfileDebounce(silence: true);
      }
    });
    ref.listenManual(appSettingProvider.select((state) => state.openLogs), (
      prev,
      next,
    ) {
      if (prev != next) {
        _syncLogStream();
      }
    });
    // Every Core process starts without a log stream.
    ref.listenManual(coreStatusProvider, (prev, next) {
      if (next == CoreStatus.connected && prev != CoreStatus.connected) {
        _syncLogStream();
      }
      if (prev == CoreStatus.connected && next != CoreStatus.connected) {
        ref.read(requestsProvider.notifier).closeAll();
        final history = ref.read(trafficHistoryProvider);
        unawaited(history.close(_trafficNodes.keys.toSet()));
        unawaited(history.flush());
        _trafficNodes.clear();
      }
    }, fireImmediately: true);
  }

  void _syncLogStream() {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    if (ref.read(appSettingProvider).openLogs) {
      _core.startLog();
    } else {
      _core.stopLog();
    }
  }

  @override
  void dispose() {
    coreEventManager.removeListener(this);
    super.dispose();
  }

  @override
  Future<void> onDelay(Delay delay) async {
    super.onDelay(delay);
    final proxiesAction = ref.read(proxiesActionProvider.notifier);
    proxiesAction.setDelay(delay);
    debouncer.call(FunctionTag.updateDelay, () async {
      proxiesAction.updateGroupsDebounce();
    }, duration: const Duration(milliseconds: 5000));
  }

  @override
  void onLog(Log log) {
    ref.read(logsProvider.notifier).add(log);
    if (log.logLevel == LogLevel.error) {
      throttler.call(
        FunctionTag.coreErrorNotifier,
        () => dialogs.showBanner(log.payload, level: BannerLevel.error),
        duration: const Duration(seconds: 3),
        fire: true,
      );
    }
    super.onLog(log);
  }

  @override
  void onDialerLoop(String proxyName) {
    throttler.call(
      FunctionTag.dialerLoopNotifier,
      () => dialogs.showBanner(
        currentAppLocalizations.dialerProxyLoopStopped(proxyName),
        level: BannerLevel.error,
      ),
      duration: const Duration(seconds: 3),
      fire: true,
    );
    super.onDialerLoop(proxyName);
  }

  @override
  void onRequest(TrackerInfo trackerInfo) async {
    final node = trackerInfo.chains.firstOrNull;
    if (node != null &&
        !const {
          'DIRECT',
          'REJECT',
          'REJECT-DROP',
          'PASS',
          'COMPATIBLE',
        }.contains(node)) {
      final route = _TrackedRoute(trackerInfo);
      _trafficNodes[trackerInfo.id] = route;
      if (route.sensitive) {
        ref.read(profilesActionProvider.notifier).protectSensitiveRoute(node);
      }
    }
    ref.read(requestsProvider.notifier).addRequest(trackerInfo);
    ref.read(requestCountProvider.notifier).update((count) => count + 1);
    super.onRequest(trackerInfo);
  }

  @override
  void onRequestTraffic(Map<String, RequestTraffic> traffic) {
    if (system.isAndroid && ref.read(isStartProvider)) {
      ref
          .read(appSessionTrafficProvider.notifier)
          .add(ref.read(requestsProvider), traffic);
    }
    final history = ref.read(trafficHistoryProvider);
    final samples = <String, ({String node, Traffic total})>{};
    var download = 0;
    var upload = 0;
    var realtime = false;
    var sensitive = false;
    final active = ref
        .read(groupsProvider)
        .getGroup(configPoolAutoGroup)
        ?.realNow;
    for (final entry in traffic.entries) {
      final route = _trafficNodes[entry.key];
      if (route == null) continue;
      final total = entry.value;
      if (route.automatic && route.node == active) {
        final down = total.download > route.download
            ? total.download - route.download
            : 0;
        final up = total.upload > route.upload
            ? total.upload - route.upload
            : 0;
        download += down;
        upload += up;
        sensitive |= route.sensitive && down + up > 0;
        if (route.udp) {
          route.smallRounds = down > 0 && up > 0 && down + up < 96 * 1024
              ? route.smallRounds + 1
              : 0;
          realtime |= route.smallRounds >= 2;
        }
      }
      route.upload = total.upload;
      route.download = total.download;
      samples[entry.key] = (
        node: route.node,
        total: Traffic(up: total.upload, down: total.download),
      );
    }
    if (download + upload > 0) {
      ref
          .read(profilesActionProvider.notifier)
          .recordAutoTraffic(
            download: download,
            upload: upload,
            realtime: realtime,
            sensitive: sensitive,
          );
    }
    if (samples.isNotEmpty) {
      unawaited(history.record(samples, DateTime.now()));
    }
    ref.read(requestsProvider.notifier).updateTraffic(traffic);
    super.onRequestTraffic(traffic);
  }

  @override
  void onRequestsClosed(Set<String> ids) {
    ids.forEach(_trafficNodes.remove);
    unawaited(ref.read(trafficHistoryProvider).close(ids));
    ref.read(requestsProvider.notifier).close(ids);
    super.onRequestsClosed(ids);
  }

  @override
  void onDns(DnsQuery dnsQuery) {
    ref.read(dnsQueriesProvider.notifier).addQuery(dnsQuery);
    ref.read(dnsQueryCountProvider.notifier).update((count) => count + 1);
    super.onDns(dnsQuery);
  }

  @override
  Future<void> onLoaded(String providerName) async {
    final provider = await _core.getExternalProvider(providerName);
    if (!mounted) {
      return;
    }
    ref.read(providersProvider.notifier).setProvider(provider);
    debouncer.call(FunctionTag.loadedProvider, () async {
      if (!mounted) {
        return;
      }
      ref.read(proxiesActionProvider.notifier).updateGroupsDebounce();
    }, duration: const Duration(milliseconds: 5000));
    super.onLoaded(providerName);
  }

  @override
  Future<void> onCrash(String message) async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    ref.read(coreStopReasonProvider.notifier).value = message;
    ref.read(setupActionProvider.notifier).onCoreLost();
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      dialogs.showBanner(message, level: BannerLevel.error);
    }
    super.onCrash(message);
  }

  @override
  void onGeoUpdate(String geoType, bool updating, bool skipped, String? error) {
    ref
        .read(geoResourceActionProvider.notifier)
        .handleCoreUpdate(geoType, updating, skipped, error);
    super.onGeoUpdate(geoType, updating, skipped, error);
  }

  @override
  void onRouteChanged(RouteSnapshot snapshot) {
    ref.read(routeTrackerProvider.notifier).applySnapshot(snapshot);
    super.onRouteChanged(snapshot);
  }
}
