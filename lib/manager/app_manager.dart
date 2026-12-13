import 'dart:async';
import 'dart:io';

import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/common/system_dns.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/auto_switches.dart';
import 'package:ubique/providers/mitm.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/ui.dart';
import 'package:ubique/widgets/control_ads.dart';
import 'package:ubique/widgets/icon.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class AppStateManager extends ConsumerStatefulWidget {
  final Widget child;

  const AppStateManager({super.key, required this.child});

  @override
  ConsumerState<AppStateManager> createState() => _AppStateManagerState();
}

class _AppStateManagerState extends ConsumerState<AppStateManager>
    with WidgetsBindingObserver {
  bool _syncingManagedSources = false;
  Set<String> _activeManagedSources = const {};

  @override
  void initState() {
    super.initState();
    ref.read(autoSwitchesProvider);
    WidgetsBinding.instance.addObserver(this);
    control.addListener(_scheduleManagedSubscriptionSync);
    // A desktop build started to the tray mounts while hidden, and a paused
    // render never runs a post-frame callback.
    scheduleMicrotask(() {
      if (mounted) {
        _updateVisible(WidgetsBinding.instance.lifecycleState);
      }
    });
    ref.listenManual(configProvider, (prev, next) {
      if (prev != next) {
        ref.read(storeActionProvider.notifier).savePreferencesDebounce();
      }
    });
    ref.listenManual(groupsProvider, (prev, next) {
      if (prev != next) {
        unawaited(precacheTargetIcons(next.map((group) => group.icon)));
      }
    }, fireImmediately: true);
    ref.listenManual(iconSetsProvider, (_, next) {
      if (next.value case final iconSets?) {
        unawaited(
          precacheTargetIcons(iconSets.map((iconSet) => iconSet.cover)),
        );
      }
    }, fireImmediately: true);
    ref.listenManual(needUpdateGroupsProvider, (prev, next) {
      if (prev != next) {
        ref.read(proxiesActionProvider.notifier).updateGroupsDebounce();
      }
    });
    ref.listenManual(suspendProvider, (prev, next) {
      if (prev != next) {
        ref.read(setupActionProvider.notifier).syncSuspend();
      }
    });
    ref.listenManual(isStartProvider, (prev, next) {
      if (next && prev != true) control.retryOnConnection();
    });
    if (system.isDesktop) {
      ref.listenManual(coreStatusProvider, (previous, next) {
        if (next == CoreStatus.connected && previous != next) {
          _scheduleManagedSubscriptionSync();
        }
      });
    }
    if (system.isMacOS && !safeModeBuild) {
      unawaited(restoreLegacySystemDns());
    }
    _scheduleManagedSubscriptionSync();
  }

  void _scheduleManagedSubscriptionSync() {
    scheduleMicrotask(() => unawaited(_syncManagedSubscriptions()));
  }

  Future<void> _syncManagedSubscriptions() async {
    if (_syncingManagedSources || !mounted) return;
    if (system.isDesktop &&
        ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    final revision = control.manifest?.revision;
    final consent = control.managedConsent;
    final subscriptions = consent
        ? control.availableManagedSubscriptions
        : const <ManagedSubscription>[];
    final active = subscriptions.map((item) => item.id).toSet();
    final retiredSource = !_activeManagedSources.every(active.contains);
    var changed =
        retiredSource || active.length != _activeManagedSources.length;
    _activeManagedSources = active;
    final action = ref.read(profilesActionProvider.notifier);
    _syncingManagedSources = true;
    try {
      for (final item in subscriptions) {
        if (!mounted || !control.managedConsent) return;
        final url = item.url.toString();
        final profileId = control.managedProfileId(item.id);
        final profiles = ref.read(profilesProvider);
        if (profileId != null) {
          final profile = profiles.getProfile(profileId);
          if (profile != null && profile.url != url) {
            try {
              await action.updateProfile(
                profile.copyWith(url: url, label: item.name),
              );
              changed = true;
            } on Object {
              ref.read(profilesProvider.notifier).put(profile);
              commonPrint.log(
                'Managed Subscription update failed',
                logLevel: LogLevel.warning,
              );
            }
          } else if (profile != null && profile.label != item.name) {
            changed = true;
            ref
                .read(profilesProvider.notifier)
                .put(profile.copyWith(label: item.name));
          }
          if (profile != null || system.isDesktop) continue;
        }
        if (item.mode != 'automatic') continue;
        try {
          await action.activateManagedSource(item);
          changed = true;
        } on Object {
          commonPrint.log(
            'Managed Subscription sync failed',
            logLevel: LogLevel.warning,
          );
        }
      }
      if (changed && mounted) {
        await globalState.safeRun(
          () =>
              action.refreshActiveConfigPool(stopIfUnavailable: retiredSource),
          silence: true,
        );
      }
    } finally {
      _syncingManagedSources = false;
      if (mounted &&
          (control.manifest?.revision != revision ||
              control.managedConsent != consent)) {
        _scheduleManagedSubscriptionSync();
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    control.removeListener(_scheduleManagedSubscriptionSync);
    super.dispose();
  }

  void _updateVisible(AppLifecycleState? state) {
    ref.read(appVisibleProvider.notifier).shown = switch (state) {
      null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
    };
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    _updateVisible(state);
    if (state == AppLifecycleState.resumed) {
      unawaited(control.onForeground());
      _scheduleManagedSubscriptionSync();
      unawaited(ref.read(locationPermissionsProvider.notifier).refresh());
      // A certificate removed meanwhile stops decryption before the next start.
      if (rsFeature && ref.read(patchClashConfigProvider).mitm.enable) {
        unawaited(ref.read(mitmTrustStateProvider.notifier).refresh());
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        ref.read(routeTrackerProvider.notifier).markResumed();
      });
    }
  }

  @override
  void didChangePlatformBrightness() {
    ref.read(themeActionProvider.notifier).updateBrightness();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}

class AppEnvManager extends ConsumerWidget {
  final Widget child;

  const AppEnvManager({super.key, required this.child});

  String? _bannerMessage({required bool safeMode}) {
    if (safeMode) {
      return 'SAFE MODE';
    }
    return null;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final message = _bannerMessage(safeMode: ref.watch(safeModeProvider));
    if (message == null) {
      return child;
    }
    return Banner(
      message: message,
      location: BannerLocation.topEnd,
      child: child,
    );
  }
}

class _Sidebar extends ConsumerWidget {
  const _Sidebar({
    required this.items,
    required this.currentIndex,
    required this.viewMode,
    required this.onSelected,
  });

  final List<NavigationItem> items;
  final int currentIndex;
  final ViewMode viewMode;
  final void Function(int index) onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canExpand = canExpandSidebar(viewMode);
    final sidebarExpanded = ref.watch(
      appSettingProvider.select((state) => state.sidebarExpanded),
    );
    final version = ref.watch(versionProvider);
    final expanded = canExpand && sidebarExpanded;
    final sidebar = NavigationSidebar(
      destinations: [
        for (final item in items)
          SidebarDestination(glyph: item.glyph, label: item.label.label),
      ],
      selectedIndex: currentIndex,
      expanded: expanded,
      onSelected: onSelected,
      onToggle: canExpand
          ? () {
              ref
                  .read(appSettingProvider.notifier)
                  .update(
                    (state) =>
                        state.copyWith(sidebarExpanded: !state.sidebarExpanded),
                  );
            }
          : null,
      windowControls: windowControlsOverSidebar(
        isMacOS: system.isMacOS,
        version: version,
      ),
    );
    if (!expanded || Platform.isAndroid) return sidebar;
    return Column(
      children: [
        Expanded(child: sidebar),
        const ControlBanner(AdPlacement.desktopSidebar),
      ],
    );
  }
}

class AppSidebarContainer extends ConsumerWidget {
  final Widget child;

  const AppSidebarContainer({super.key, required this.child});

  void _updateSideBarWidth(WidgetRef ref, double contentWidth) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(sideWidthProvider.notifier).value =
          ref.read(viewSizeProvider.select((state) => state.width)) -
          contentWidth;
    });
  }

  void _handleToPage(WidgetRef ref, PageLabel pageLabel) {
    final focusNode = FocusManager.instance.primaryFocus;
    final focusContext = focusNode?.context;
    final preserveNavigationFocus =
        focusContext?.findAncestorWidgetOfExactType<NavigationSidebar>() !=
        null;
    ref.read(currentPageLabelProvider.notifier).toPage(pageLabel);
    if (!preserveNavigationFocus || focusNode == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (focusNode.context != null && focusNode.canRequestFocus) {
        focusNode.requestFocus();
      }
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final navigationState = ref.watch(navigationStateProvider);
    final navigationItems = navigationState.navigationItems;
    final viewMode = navigationState.viewMode;
    final currentIndex = navigationState.currentIndex;
    final backdropOpacity = ref.watch(windowBlurProvider);
    final page = SurfaceLevel.page.colorOf(context.colorScheme);
    final chrome = context.colorScheme.chromeSurface;
    void onSelected(int index) {
      _handleToPage(ref, navigationItems[index].label);
    }

    final hasSidebar = viewMode != ViewMode.mobile;
    final isLtr = Directionality.of(context) == TextDirection.ltr;
    return Container(
      color: backdropOpacity != null ? Colors.transparent : page,
      child: Row(
        children: [
          AnimatedVisibility.sidebar(
            visible: hasSidebar,
            child: Surface(
              color: backdropOpacity != null
                  ? chrome.withValues(alpha: backdropOpacity)
                  : chrome,
              shape: BorderDirectional(end: Divider.createBorderSide(context)),
              child: MediaQuery.removePadding(
                context: context,
                removeLeft: !isLtr,
                removeRight: isLtr,
                child: _Sidebar(
                  items: navigationItems,
                  currentIndex: currentIndex,
                  viewMode: viewMode,
                  onSelected: onSelected,
                ),
              ),
            ),
          ),
          Expanded(
            flex: 1,
            child: ClipRect(
              child: LayoutBuilder(
                builder: (_, constraints) {
                  _updateSideBarWidth(ref, constraints.maxWidth);
                  return MediaQuery.removePadding(
                    context: context,
                    removeLeft: hasSidebar && isLtr,
                    removeRight: hasSidebar && !isLtr,
                    child: child,
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
