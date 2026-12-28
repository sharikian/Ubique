import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:ubique/common/common.dart';
import 'package:ubique/common/service_probe.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/features/features.dart';
import 'package:ubique/features/ip_quality/labels.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/auto_switches.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/ip_quality.dart';
import 'package:ubique/providers/outbound_ip.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/providers/route_state.dart';
import 'package:ubique/providers/routed_probe.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/views/access.dart';
import 'package:ubique/views/dashboard/layout.dart';
import 'package:ubique/views/dashboard/style.dart';
import 'package:ubique/views/profiles/config_pool_view.dart';
import 'package:ubique/widgets/lan_endpoint.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/shapes/shapes.dart';

import 'card.dart';

const _builtinOutbounds = {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'};

bool isBuiltinOutbound(String name) => _builtinOutbounds.contains(name);

const _ipMask = '*****';

const _decorationGrowth = 0.12;

const _decorationTurn = 2 * math.pi / 12;

class _DirectHttpOverrides extends HttpOverrides {}

/// The address the proxied traffic leaves by, next to the start button.
class CurrentOutboundCard extends ConsumerStatefulWidget {
  const CurrentOutboundCard({super.key});

  @override
  ConsumerState<CurrentOutboundCard> createState() =>
      _CurrentOutboundCardState();
}

final _dashboardOutboundCacheProvider = Provider<_DashboardOutboundCache>((
  ref,
) {
  final cache = _DashboardOutboundCache(ref);
  ref.onDispose(cache.dispose);
  return cache;
});

class _DashboardOutboundCache extends ChangeNotifier {
  _DashboardOutboundCache(this.ref) {
    _probe = ref.read(outboundIpProbeProvider.notifier)..watch(routedOutbound);
    ref.listen(isStartProvider, (_, _) => _syncDirectLookup());
    ref.listen(routeTrackerProvider, (_, _) => _syncDirectLookup());
    ref.listen(coreStatusProvider, (_, _) => _syncDirectLookup());
    ref.listen(appVisibleProvider, (_, visible) {
      if (visible) _syncDirectLookup();
    });
    ref.listen(
      outboundIpProbeProvider.select(
        (state) => state.entryOf(routedOutbound).phase,
      ),
      (_, phase) {
        if (phase == ProbePhase.failed) _syncDirectLookup();
      },
    );
    scheduleMicrotask(_syncDirectLookup);
  }

  final Ref ref;
  bool _disposed = false;
  late final OutboundIpProbe _probe;
  final Map<
    ({bool proxied, int profile, int route, int picks, int host}),
    IpInfo
  >
  _lastKnown = {};
  int _directGeneration = 0;
  HttpClient? _directClient;
  bool _directLoading = false;
  bool _directFailed = false;
  bool _directOffline = false;
  IpInfo? _directResult;
  int? _directHost;
  String? _qualityIp;
  ProviderSubscription<AsyncValue<IpQuality>>? _qualitySubscription;

  void retainQuality(String? ip) {
    if (_qualityIp == ip) return;
    _qualityIp = ip;
    scheduleMicrotask(() {
      if (_disposed || _qualityIp != ip) return;
      _qualitySubscription?.close();
      _qualitySubscription = ip == null
          ? null
          : ref.listen(ipQualityProvider(ip), (_, _) {});
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _directGeneration++;
    _directClient?.close(force: true);
    _probe.unwatch(routedOutbound);
    super.dispose();
  }

  void _refresh(String? ip) {
    if (_canLookUpDirect()) {
      _syncDirectLookup(force: true);
    } else {
      _probe.refresh(const [routedOutbound]);
    }
    if (ip != null && ref.read(ipQualityProvider(ip)).hasError) {
      ref.invalidate(ipQualityProvider(ip));
    }
  }

  bool _canLookUpDirect() {
    final route = ref.read(routeTrackerProvider);
    if (ref.read(isStartProvider) || route.proxied) return false;
    return (!route.live &&
            ref.read(coreStatusProvider) != CoreStatus.connected) ||
        ref.read(outboundIpProbeProvider).entryOf(routedOutbound).phase ==
            ProbePhase.failed;
  }

  void _syncDirectLookup({bool force = false}) {
    if (_disposed || !ref.read(appVisibleProvider)) return;
    final route = ref.read(routeTrackerProvider);
    if (!_canLookUpDirect()) {
      _directGeneration++;
      _directClient?.close(force: true);
      _directClient = null;
      _directHost = null;
      _directLoading = false;
      return;
    }
    if (!force && (_directLoading || _directHost == route.hostEpoch)) return;
    _directClient?.close(force: true);
    final generation = ++_directGeneration;
    _directHost = route.hostEpoch;
    _directLoading = true;
    _directFailed = false;
    _directOffline = false;
    _directResult = null;
    notifyListeners();
    unawaited(_lookupDirect(generation));
  }

  Future<void> _lookupDirect(int generation) async {
    final client = _DirectHttpOverrides().createHttpClient(null)
      ..connectionTimeout = const Duration(seconds: 4);
    client.findProxy = (_) => 'DIRECT';
    _directClient = client;
    IpInfo? found;
    var unreachable = 0;
    try {
      for (final source in ipInfoSources.entries.take(2)) {
        if (generation != _directGeneration) break;
        try {
          final request = await client
              .getUrl(Uri.parse(source.key))
              .timeout(const Duration(seconds: 4));
          request.followRedirects = false;
          final response = await request.close().timeout(
            const Duration(seconds: 4),
          );
          if (response.statusCode != HttpStatus.ok) continue;
          final bytes = await response
              .fold<List<int>>([], (all, part) {
                if (all.length + part.length > 4096) {
                  throw const FormatException('response too large');
                }
                return all..addAll(part);
              })
              .timeout(const Duration(seconds: 4));
          if (bytes.length > 4096) continue;
          final info = source.value(utf8.decode(bytes));
          if (InternetAddress.tryParse(info.ip) != null) {
            found = info;
            break;
          }
        } on SocketException catch (error) {
          if ({51, 65, 101, 10051, 10065}.contains(error.osError?.errorCode)) {
            unreachable++;
          }
          continue;
        } on Exception {
          continue;
        } on TypeError {
          continue;
        }
      }
    } finally {
      client.close(force: true);
      if (identical(_directClient, client)) _directClient = null;
    }
    if (_disposed || generation != _directGeneration || !_canLookUpDirect()) {
      return;
    }
    _directResult = found;
    _directFailed = found == null;
    _directOffline = found == null && unreachable == 2;
    _directLoading = false;
    notifyListeners();
  }
}

class _CurrentOutboundCardState extends ConsumerState<CurrentOutboundCard> {
  @override
  Widget build(BuildContext context) {
    final cache = ref.watch(_dashboardOutboundCacheProvider);
    return ListenableBuilder(
      listenable: cache,
      builder: (context, _) => _buildCard(context, cache),
    );
  }

  Widget _buildCard(BuildContext context, _DashboardOutboundCache cache) {
    final density = DashboardDensityScope.of(context);
    final hasProfile = ref.watch(
      profilesProvider.select((state) => state.isNotEmpty),
    );
    final isStart = ref.watch(isStartProvider);
    final connecting = ref.watch(configConnectingProvider);
    final suspended = isStart && ref.watch(suspendProvider);
    final offline = ref.watch(
      routeHealthProvider.select((value) => value?.offline == true),
    );
    final rootAccess =
        rsFeature && (ref.watch(rootAccessProvider).value ?? false);
    final entry = ref.watch(
      outboundIpProbeProvider.select((state) => state.entryOf(routedOutbound)),
    );
    final profileId = ref.watch(currentProfileIdProvider);
    final (version, picks, host, live) = ref.watch(
      routeTrackerProvider.select(
        (state) =>
            (state.routeVersion, state.picks, state.hostEpoch, state.live),
      ),
    );
    final cacheKey = (
      proxied: isStart && !suspended,
      profile: isStart && !suspended ? profileId ?? 0 : 0,
      route: isStart && !suspended ? version : 0,
      picks: isStart && !suspended ? picks : 0,
      host: host,
    );
    final stamp = entry.stamp;
    final freshIp =
        stamp?.proxied == cacheKey.proxied &&
            stamp?.hostEpoch == host &&
            (!cacheKey.proxied || stamp?.routeVersion == version)
        ? entry.value
        : null;
    if (freshIp != null && entry.phase == ProbePhase.fresh) {
      if (cache._lastKnown.length >= 16 &&
          !cache._lastKnown.containsKey(cacheKey)) {
        cache._lastKnown.remove(cache._lastKnown.keys.first);
      }
      cache._lastKnown[cacheKey] = freshIp;
    }
    if (!cacheKey.proxied &&
        cache._directResult != null &&
        cache._directHost == host) {
      cache._lastKnown[cacheKey] = cache._directResult!;
    }
    final ipInfo = freshIp ?? cache._lastKnown[cacheKey];
    cache.retainQuality(ipInfo?.ip);
    final phase = entry.phase;
    final failed =
        ipInfo == null &&
        !cache._directLoading &&
        (phase == ProbePhase.failed ||
            (!cacheKey.proxied &&
                cache._directHost == host &&
                cache._directFailed));
    final qualityState = ipInfo == null
        ? null
        : ref.watch(ipQualityProvider(ipInfo.ip));
    final quality = qualityState?.value;
    final qualityLoading =
        qualityState != null && quality == null && qualityState.isLoading;
    final loading = ipInfo == null ? !failed : qualityLoading;
    final metrics = _OutboundMetrics.of(density);
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final colors = DashboardColors.of(context);
    final (chipLabel, chipTone) = offline
        ? (appLocalizations.noNetwork, DashboardChipTone.warn)
        : suspended
        ? (appLocalizations.suspended, DashboardChipTone.warn)
        : connecting
        ? (appLocalizations.connecting, DashboardChipTone.warn)
        : isStart
        ? (appLocalizations.running, DashboardChipTone.ok)
        : (appLocalizations.notRunning, DashboardChipTone.idle);
    final statusRow = Row(
      spacing: metrics.gap,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DashboardCardHeader(
                glyph: AppGlyphs.status,
                title: appLocalizations.status,
                leading: [
                  DashboardChip(label: chipLabel, tone: chipTone, dot: isStart),
                ],
              ),
              SizedBox(height: metrics.ipTop),
              AnimatedSwitcher(
                duration: context.motionDuration(commonDuration),
                layoutBuilder: (active, previous) => Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [...previous, if (active != null) active],
                ),
                child: connecting
                    ? SizedBox(
                        height:
                            metrics.ip.leading *
                                DashboardDensityScope.scaleOf(context) +
                            4 +
                            _chipHeight(!density.isDesktop),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(
                            appLocalizations.configTestDelay,
                            style: AppTextStyle.title2
                                .of(context)
                                .copyWith(color: colorScheme.primary),
                          ),
                        ),
                      )
                    : _ExitRow(
                        info: ipInfo,
                        failed: failed,
                        offline:
                            offline ||
                            !isStart &&
                                cache._directHost == host &&
                                cache._directOffline,
                        loading: loading,
                        checking:
                            (live && phase == ProbePhase.probing) ||
                            cache._directLoading ||
                            qualityLoading,
                        onRefresh: () => cache._refresh(ipInfo?.ip),
                        quality: quality,
                        active: isStart,
                        metrics: metrics,
                        large: !density.isDesktop,
                      ),
              ),
              if (density.isDesktop)
                const Spacer()
              else
                const SizedBox(height: 16),
              _Cells(
                quality: quality,
                loading: loading,
                active: isStart && !suspended,
                gap: metrics.cellGap,
              ),
            ],
          ),
        ),
        _StartActions(
          slot: metrics.buttonSlot,
          size: metrics.buttonSize,
          enabled: hasProfile,
          running: isStart,
          suspended: suspended,
          connecting: connecting,
        ),
      ],
    );
    return TweenAnimationBuilder<double>(
      tween: Tween(end: rootAccess ? 1 : 0),
      duration: context.motionDuration(commonDuration),
      builder: (context, root, child) => DashboardCard(
        padding: EdgeInsets.zero,
        semanticLabel: rootAccess
            ? '${appLocalizations.status} ${appLocalizations.root}'
            : appLocalizations.status,
        side: root == 0
            ? BorderSide.none
            : BorderSide(
                color: context.colorScheme.primary.withValues(alpha: root),
                width: 1.5,
              ),
        child: child!,
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: ClipPath(
              clipper: ShapeBorderClipper(
                shape: AppShape.all(dashboardCardRadius(density)),
                textDirection: Directionality.of(context),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  PositionedDirectional(
                    end: metrics.decorationEnd,
                    top: metrics.decorationTop,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(end: isStart ? 1 : 0),
                      duration: context.motionDuration(_morphDuration),
                      curve: Curves.easeOutBack,
                      builder: (_, progress, _) => Transform.rotate(
                        angle: _decorationTurn * progress,
                        child: Transform.scale(
                          scale: 1 + _decorationGrowth * progress,
                          child: ShapeBadge(
                            shape: MaterialShapes.cookie12Sided,
                            color: Color.lerp(
                              colors.tone,
                              Color.alphaBlend(
                                colorScheme.primary.withValues(alpha: 0.1),
                                colors.card,
                              ),
                              progress.clamp(0, 1),
                            )!,
                            size: metrics.decorationSize,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: metrics.padding,
            child: density.isDesktop
                ? statusRow
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      statusRow,
                      const SizedBox(height: 16),
                      const _MobileStatusControls(),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _MobileStatusControls extends ConsumerWidget {
  const _MobileStatusControls();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final allowLan = ref.watch(
      patchClashConfigProvider.select((state) => state.allowLan),
    );
    Future<void> change(bool value) => changeLanAccess(context, ref, value);
    final manual = ref.watch(
      configSelectionProvider.select((state) => state.manual),
    );
    return Column(
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: DashboardSwitchRow(
                glyph: AppGlyphs.shuffle,
                title: context.appLocalizations.manual,
                subtitle: manual ? null : context.appLocalizations.auto,
                value: manual,
                iconSize: 32,
                padding: const EdgeInsets.all(8),
                radius: AppCorner.md,
                showIcon: false,
                onTap: () => showDefaultConfigRoute(context, ref, !manual),
                onChanged: (value) =>
                    showDefaultConfigRoute(context, ref, value),
              ),
            ),
            Expanded(
              child: DashboardSwitchRow(
                glyph: AppGlyphs.wifi,
                title: context.appLocalizations.allowLan,
                value: allowLan,
                iconSize: 32,
                padding: const EdgeInsets.all(8),
                radius: AppCorner.md,
                showIcon: false,
                onTap: () => change(!allowLan),
                onChanged: change,
              ),
            ),
          ],
        ),
        if (system.isAndroid)
          ListItem.open(
            leading: const GlyphIcon(AppGlyphs.appsList),
            title: Text(context.appLocalizations.accessControl),
            widget: const AccessView(),
          ),
      ],
    );
  }
}

class _OutboundMetrics {
  const _OutboundMetrics({
    required this.padding,
    required this.gap,
    required this.ipTop,
    required this.cellGap,
    required this.badgeSize,
    required this.ip,
    required this.buttonSize,
    required this.buttonSlot,
    required this.decorationSize,
    required this.decorationEnd,
    required this.decorationTop,
  });

  factory _OutboundMetrics.of(DashboardDensity density) => switch (density) {
    DashboardDensity.standard => _OutboundMetrics(
      padding: dashboardCardPadding(density),
      gap: 16,
      ipTop: 10,
      cellGap: 28,
      badgeSize: 48,
      ip: AppTextStyle.title1,
      buttonSize: 104,
      buttonSlot: 120,
      decorationSize: 290,
      decorationEnd: -64,
      decorationTop: -87,
    ),
    DashboardDensity.compact => _OutboundMetrics(
      padding: dashboardCardPadding(density),
      gap: 16,
      ipTop: 8,
      cellGap: 22,
      badgeSize: 40,
      ip: AppTextStyle.title2,
      buttonSize: 84,
      buttonSlot: 100,
      decorationSize: 250,
      decorationEnd: -64,
      decorationTop: -75,
    ),
    DashboardDensity.mobile => const _OutboundMetrics(
      padding: EdgeInsetsDirectional.fromSTEB(20, 18, 16, 18),
      gap: 10,
      ipTop: 12,
      cellGap: 24,
      badgeSize: 48,
      ip: AppTextStyle.title2,
      buttonSize: 88,
      buttonSlot: 88,
      decorationSize: 240,
      decorationEnd: -60,
      decorationTop: -66,
    ),
  };

  final EdgeInsetsGeometry padding;
  final double gap;
  final double ipTop;
  final double cellGap;
  final double badgeSize;
  final AppTextStyle ip;
  final double buttonSize;
  final double buttonSlot;
  final double decorationSize;
  final double decorationEnd;
  final double decorationTop;
}

class _ExitRow extends StatelessWidget {
  const _ExitRow({
    required this.info,
    required this.failed,
    required this.offline,
    required this.loading,
    required this.checking,
    required this.onRefresh,
    required this.quality,
    required this.active,
    required this.metrics,
    required this.large,
  });

  final IpInfo? info;
  final bool failed;
  final bool offline;
  final bool loading;
  final bool checking;
  final VoidCallback onRefresh;
  final IpQuality? quality;
  final bool active;
  final _OutboundMetrics metrics;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final style = DashboardText.figure(
      context,
      metrics.ip,
      color: active ? colorScheme.onSurface : colorScheme.onSurfaceVariant,
    ).copyWith(letterSpacing: 0);
    final info = this.info;
    final appLocalizations = context.appLocalizations;
    final Widget ip = info != null
        ? Tooltip(
            message: appLocalizations.details(appLocalizations.outboundIp),
            child: FocusRing(
              shape: AppShape.xs,
              standsOff: true,
              child: PressRegion(
                onTap: () => showIpQualitySheet(context, ip: info.ip),
                shape: AppShape.xs,
                overlay: PressRegion.focusOverlay,
                child: _IpText(ip: info.ip, style: style),
              ),
            ),
          )
        : failed
        ? Text(
            '—',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style.copyWith(color: colorScheme.onSurfaceVariant),
          )
        : SkeletonText(width: 140, style: style);
    return Row(
      spacing: 12,
      children: [
        _CountryBadge(
          countryCode: info?.countryCode,
          size: metrics.badgeSize,
          active: active,
          checking: checking,
          onRefresh: onRefresh,
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                height:
                    metrics.ip.leading * DashboardDensityScope.scaleOf(context),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: ip,
                ),
              ),
              const SizedBox(height: 4),
              if (failed || offline)
                SizedBox(
                  height: _chipHeight(large),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text(
                      offline
                          ? '${appLocalizations.internet} · ${appLocalizations.disconnected}'
                          : appLocalizations.tapIconToRetry,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DashboardText.label(context),
                    ),
                  ),
                )
              else
                _IpChips(quality: quality, loading: loading, large: large),
            ],
          ),
        ),
      ],
    );
  }
}

class _IpText extends ConsumerWidget {
  const _IpText({required this.ip, required this.style});

  final String ip;
  final TextStyle style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hideIp = ref.watch(
      appSettingProvider.select((state) => state.hideIp),
    );
    return DashboardFitText(hideIp ? _ipMask : ip, style: style);
  }
}

double _chipHeight(bool large) => large ? 28 : 24;

const _chipSkeletonWidths = [48.0, 72.0];

class _IpChips extends ConsumerWidget {
  const _IpChips({
    required this.quality,
    required this.loading,
    required this.large,
  });

  final IpQuality? quality;
  final bool loading;
  final bool large;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final pool = ref.watch(
      configSelectionProvider.select((selection) => selection.poolId),
    );
    final running =
        pool != null &&
        ref.watch(isStartProvider) &&
        ref.watch(currentProfileIdProvider) == pool &&
        !ref.watch(suspendProvider);
    final active = running
        ? ref.watch(
            groupsProvider.select((groups) {
              final pick = groups.getGroup(configPoolGroup)?.realNow;
              return pick == configPoolAutoGroup
                  ? groups.getGroup(configPoolAutoGroup)?.realNow
                  : pick;
            }),
          )
        : null;
    final health = running ? ref.watch(routeHealthProvider) : null;
    final delay = health?.node == active ? health?.delay : null;
    final liveChip = DashboardChip(
      label: delay == null
          ? '${l10n.delay} —'
          : health!.uncertain
          ? '${l10n.internet} · ${l10n.timeout}'
          : delay <= 0
          ? '${l10n.delay} · ${l10n.timeout}'
          : '${l10n.delay} $delay ms',
      tone: delay == null
          ? DashboardChipTone.idle
          : delay <= 0 || delay >= 450
          ? DashboardChipTone.warn
          : delay >= 200
          ? DashboardChipTone.idle
          : DashboardChipTone.ok,
      large: large,
    );
    final quality = this.quality;
    final height = _chipHeight(large);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: AlignmentDirectional.centerStart,
          child: Row(
            spacing: 6,
            mainAxisSize: MainAxisSize.min,
            children: running
                ? [
                    if (quality != null)
                      DashboardChip(
                        label: quality.type.label(context),
                        large: large,
                      ),
                    liveChip,
                  ]
                : switch (quality) {
                    final quality? => [
                      DashboardChip(
                        label: quality.type.label(context),
                        large: large,
                      ),
                      DashboardChip(
                        label: 'IP · ${quality.level.label(context)}',
                        tone: switch (quality.level) {
                          IpQualityLevel.good => DashboardChipTone.ok,
                          IpQualityLevel.normal => DashboardChipTone.idle,
                          IpQualityLevel.risky => DashboardChipTone.warn,
                        },
                        large: large,
                      ),
                    ],
                    null when loading => [
                      for (final width in _chipSkeletonWidths)
                        SkeletonPill(width: width, height: height),
                    ],
                    null => [
                      DashboardChip(
                        label: context.appLocalizations.ipTypeUnknown,
                        large: large,
                      ),
                    ],
                  },
          ),
        ),
      ),
    );
  }
}

const _spinPeriod = Duration(milliseconds: 1500);

/// The exit's country on a clover that checks the exit again when tapped and
/// turns while it is being checked.
class _CountryBadge extends StatefulWidget {
  const _CountryBadge({
    required this.countryCode,
    required this.size,
    required this.active,
    required this.checking,
    required this.onRefresh,
  });

  final String? countryCode;
  final double size;
  final bool active;
  final bool checking;
  final VoidCallback onRefresh;

  @override
  State<_CountryBadge> createState() => _CountryBadgeState();
}

class _CountryBadgeState extends State<_CountryBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _turns = AnimationController(
    vsync: this,
    duration: _spinPeriod,
  );
  var _hovered = false;
  var _focused = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _spin();
  }

  @override
  void didUpdateWidget(_CountryBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.checking != widget.checking) {
      _spin();
    }
  }

  @override
  void dispose() {
    _turns.dispose();
    super.dispose();
  }

  void _spin() {
    if (context.disableAnimations) {
      _turns.value = 0;
    } else if (widget.checking) {
      _turns.repeat();
    } else {
      // A clover looks the same every quarter turn, so it stops on the next.
      final rest = (_turns.value * 4).ceil() / 4;
      _turns.animateTo(rest, duration: _spinPeriod * (rest - _turns.value));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final foreground = widget.active
        ? colorScheme.onSurface
        : colorScheme.onSurfaceVariant;
    final enabled = !widget.checking;
    final size = widget.size;
    final code = widget.countryCode;
    final tooltip = context.appLocalizations.retry;
    final color = Color.alphaBlend(
      foreground.withValues(alpha: enabled && _hovered ? 0.08 : 0),
      DashboardColors.of(context).tone2,
    );
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: tooltip,
        child: PressRegion(
          onTap: enabled ? widget.onRefresh : null,
          onHover: (value) => setState(() => _hovered = value),
          onFocusChange: (value) => setState(() => _focused = value),
          child: ElasticPress(
            enabled: enabled,
            child: AnimatedBuilder(
              animation: _turns,
              builder: (_, child) => ShapeBadge(
                shape: MaterialShapes.clover4Leaf,
                color: color,
                size: size,
                rotation: _turns.value * 2 * math.pi,
                ring: _focused ? focusRingSide(colorScheme) : null,
                child: child,
              ),
              child: code == null || code.isEmpty
                  ? GlyphIcon(
                      AppGlyphs.proxies,
                      size: size * 0.42,
                      color: foreground,
                    )
                  : Text(
                      code.toUpperCase(),
                      maxLines: 1,
                      style: AppTextStyle.footnote
                          .of(context, emphasized: true)
                          .copyWith(
                            color: foreground,
                            letterSpacing: 0.04 * AppTextStyle.footnote.size,
                          ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Cells extends ConsumerWidget {
  const _Cells({
    required this.quality,
    required this.loading,
    required this.active,
    required this.gap,
  });

  final IpQuality? quality;
  final bool loading;
  final bool active;
  final double gap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final showSwitches = active && ref.watch(autoConfigPoolProvider);
    final organization = switch (quality) {
      IpQuality(organization: final name?) when name.isNotEmpty => name,
      IpQuality(asn: final asn?) => 'AS$asn',
      _ => null,
    };
    return Row(
      spacing: showSwitches ? math.min(12.0, gap) : gap,
      children: [
        _Cell(
          label: appLocalizations.runTime,
          value: active ? const _RunTimeValue() : const _Placeholder(),
        ),
        Flexible(
          child: _Cell(
            label: appLocalizations.ipOrganization,
            value: organization != null
                ? _CellText(organization)
                : loading
                ? SkeletonText(width: 96, style: _cellStyle(context))
                : const _Placeholder(),
          ),
        ),
        if (showSwitches)
          Flexible(
            child: _Cell(
              label: appLocalizations.autoSwitches,
              value: const _AutoSwitchValue(),
            ),
          ),
      ],
    );
  }
}

class _Cell extends StatelessWidget {
  const _Cell({required this.label, required this.value});

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DashboardText.label(context),
        ),
        const SizedBox(height: 2),
        value,
      ],
    );
  }
}

TextStyle _cellStyle(BuildContext context) =>
    AppTextStyle.subheadline.of(context, emphasized: true).toTabular;

class _CellText extends StatelessWidget {
  const _CellText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _cellStyle(context),
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder();

  @override
  Widget build(BuildContext context) {
    return Text('—', maxLines: 1, style: _cellStyle(context));
  }
}

class _RunTimeValue extends ConsumerWidget {
  const _RunTimeValue();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return _CellText(getTimeText(ref.watch(runTimeProvider)));
  }
}

class _AutoSwitchValue extends ConsumerWidget {
  const _AutoSwitchValue();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(autoSwitchesProvider);
    return AnimatedSwitcher(
      duration: context.motionDuration(commonDuration),
      layoutBuilder: (active, previous) => Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [...previous, if (active != null) active],
      ),
      child: KeyedSubtree(key: ValueKey(value), child: _CellText('$value')),
    );
  }
}

const _morphDuration = Duration(milliseconds: 450);
const _stateDuration = Duration(milliseconds: 150);

final _startMorph = Morph(MaterialShapes.circle, MaterialShapes.cookie9Sided);

Path _morphPath(double progress) => _startMorph.toPath(progress: progress);

double _morphTurn(double progress) => progress * 2 * math.pi / 9;

class _StartActions extends ConsumerWidget {
  const _StartActions({
    required this.slot,
    required this.size,
    required this.enabled,
    required this.running,
    required this.suspended,
    required this.connecting,
  });

  final double slot;
  final double size;
  final bool enabled;
  final bool running;
  final bool suspended;
  final bool connecting;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final paused = ref.watch(autoSwitchPausedProvider);
    final pauseVisible = ref.watch(autoSwitchTargetProvider) != null;
    final visible = ref.watch(canRequestAutoSwitchProvider);
    final busy = ref.watch(
      autoSwitchRequestProvider.select((state) => state.busy),
    );
    const actionSize = 40.0;
    final width = math.max(slot, size + 14);
    final height = size + 28;
    final origin = Offset(
      (size - actionSize) / 2,
      height - (size + actionSize) / 2,
    );
    final destination = Offset(width - actionSize, 0);
    return SizedBox(
      width: width,
      height: height,
      child: Stack(
        children: [
          TweenAnimationBuilder<double>(
            tween: Tween(end: pauseVisible ? 1 : 0),
            duration: context.motionDuration(commonDuration),
            curve: Easing.standard,
            builder: (_, progress, child) {
              final offset = Offset.lerp(origin, Offset.zero, progress)!;
              return Positioned(
                left: offset.dx,
                top: offset.dy,
                child: IgnorePointer(
                  ignoring: !pauseVisible || progress < 0.95,
                  child: ExcludeSemantics(
                    excluding: !pauseVisible,
                    child: Opacity(
                      opacity: progress,
                      child: Transform.scale(scale: progress, child: child),
                    ),
                  ),
                ),
              );
            },
            child: SizedBox.square(
              dimension: actionSize,
              child: IconButton.filled(
                tooltip: paused
                    ? context.appLocalizations.resumeAutoSwitching
                    : context.appLocalizations.pauseAutoSwitching,
                onPressed: busy
                    ? null
                    : () =>
                          ref.read(autoSwitchPausedProvider.notifier).toggle(),
                icon: TweenAnimationBuilder<double>(
                  tween: Tween(end: paused ? 0 : 1),
                  duration: context.motionDuration(commonDuration),
                  builder: (_, progress, _) =>
                      GlyphIcon(AppGlyphs.playPause(progress), size: 20),
                ),
              ),
            ),
          ),
          TweenAnimationBuilder<double>(
            tween: Tween(end: visible ? 1 : 0),
            duration: context.motionDuration(commonDuration),
            curve: Easing.standard,
            builder: (_, progress, child) {
              final offset = Offset.lerp(origin, destination, progress)!;
              return Positioned(
                left: offset.dx,
                top: offset.dy,
                child: IgnorePointer(
                  ignoring: !visible || progress < 0.95,
                  child: ExcludeSemantics(
                    excluding: !visible,
                    child: Opacity(
                      opacity: progress,
                      child: Transform.scale(scale: progress, child: child),
                    ),
                  ),
                ),
              );
            },
            child: SizedBox.square(
              dimension: actionSize,
              child: IconButton.filled(
                tooltip: context.appLocalizations.configSwitchRoute,
                onPressed: busy
                    ? null
                    : () => unawaited(
                        ref.read(autoSwitchRequestProvider.notifier).request(),
                      ),
                icon: busy
                    ? ActivityIndicator(
                        size: 18,
                        color: context.colorScheme.onSurfaceVariant,
                      )
                    : const GlyphIcon(AppGlyphs.shuffle, size: 20),
              ),
            ),
          ),
          Positioned(
            left: 0,
            bottom: 0,
            child: _StartToggle(
              size: size,
              enabled: enabled,
              running: running,
              suspended: suspended,
              connecting: connecting,
            ),
          ),
        ],
      ),
    );
  }
}

/// A circle with a play glyph while stopped that grows the cookie-9 of a
/// running tunnel, the way the M3 Expressive loader morphs between shapes.
class _StartToggle extends ConsumerStatefulWidget {
  const _StartToggle({
    required this.size,
    required this.enabled,
    required this.running,
    required this.suspended,
    required this.connecting,
  });

  final double size;
  final bool enabled;
  final bool running;
  final bool suspended;
  final bool connecting;

  @override
  ConsumerState<_StartToggle> createState() => _StartToggleState();
}

class _StartToggleState extends ConsumerState<_StartToggle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _morphDuration,
    value: widget.running ? 1 : 0,
  );
  late final CurvedAnimation _progress = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutBack,
    reverseCurve: Curves.easeInCubic,
  );
  var _hovered = false;
  var _pressed = false;
  var _focused = false;

  /// The M3 state layer, painted inside the shape: the card's decoration
  /// covers the button, so ink on the card would never show.
  double get _overlay => !widget.enabled
      ? 0
      : _focused
      ? 0.1
      : _hovered
      ? 0.08
      : 0;

  @override
  void didUpdateWidget(_StartToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) {
      widget.running ? _controller.forward() : _controller.reverse();
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _toggle() {
    ref.read(commonActionProvider.notifier).toggleRunning();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final appLocalizations = context.appLocalizations;
    final glass = LiquidGlassScope.of(context);
    final size = widget.size;
    final enabled = widget.enabled;
    final fill = enabled
        ? colorScheme.primary
        : DashboardColors.of(context).tone2;
    final ink = enabled ? colorScheme.onPrimary : colorScheme.onSurfaceVariant;
    final tooltip = widget.connecting
        ? appLocalizations.cancel
        : widget.suspended
        ? appLocalizations.suspended
        : widget.running
        ? appLocalizations.stop
        : appLocalizations.start;
    final stateDuration = context.motionDuration(_stateDuration);
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: tooltip,
        child: PressRegion(
          onTap: enabled ? _toggle : null,
          onHover: (value) => setState(() => _hovered = value),
          onPressedChanged: (value) => setState(() => _pressed = value),
          onFocusChange: (value) => setState(() => _focused = value),
          child: ElasticPress(
            enabled: enabled,
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: _overlay),
              duration: stateDuration,
              builder: (_, overlay, child) => AnimatedBuilder(
                animation: _progress,
                builder: (_, child) {
                  final progress = _progress.value;
                  final color = Color.alphaBlend(
                    ink.withValues(alpha: overlay),
                    fill,
                  );
                  return CustomPaint(
                    painter: _MorphPainter(
                      progress: progress,
                      color: glass ? null : color,
                      shadow: enabled
                          ? colorScheme.primary.withValues(alpha: 0.3)
                          : Colors.transparent,
                      ring: _focused
                          ? focusRingSide(colorScheme, standsOff: true)
                          : null,
                    ),
                    child: glass
                        ? LiquidGlass(
                            style: LiquidGlassStyle.tinted(colorScheme, color),
                            clipper: _MorphClipper(progress),
                            pressed: _pressed,
                            child: child,
                          )
                        : child,
                  );
                },
                child: child,
              ),
              child: SizedBox.square(
                dimension: size,
                child: Center(
                  child: widget.connecting
                      ? SizedBox.square(
                          dimension: size * 0.52,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              ActivityIndicator(color: ink, size: size * 0.52),
                              GlyphIcon(
                                AppGlyphs.close,
                                size: size * 0.22,
                                color: ink,
                              ),
                            ],
                          ),
                        )
                      : widget.suspended
                      ? GlyphIcon(
                          AppGlyphs.wifiOff,
                          size: size * 0.34,
                          color: ink,
                          fill: 1,
                        )
                      : TweenAnimationBuilder<double>(
                          tween: Tween(end: widget.running ? 1 : 0),
                          duration: _morphDuration,
                          curve: Curves.easeOutBack,
                          builder: (_, progress, _) => GlyphIcon(
                            AppGlyphs.playPause(progress),
                            size: size * 0.34,
                            color: ink,
                            fill: 1,
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Fills the morph, or with no [color] leaves its inside to glass and casts
/// [shadow] only outside it, as one under glass would show through.
class _MorphPainter extends CustomPainter {
  const _MorphPainter({
    required this.progress,
    required this.color,
    required this.shadow,
    required this.ring,
  });

  static const _shadowOffset = Offset(0, 6);
  static const _shadowBlur = 14.0;

  final double progress;
  final Color? color;
  final Color shadow;
  final BorderSide? ring;

  @override
  void paint(Canvas canvas, Size size) {
    final path = _morphPath(progress);
    final color = this.color;
    canvas
      ..save()
      ..translate(size.width / 2, size.height / 2)
      ..rotate(_morphTurn(progress))
      ..scale(size.width, size.height)
      ..translate(-0.5, -0.5);
    if (shadow.a > 0) {
      canvas.save();
      if (color == null) {
        canvas.clipPath(
          Path()
            ..fillType = PathFillType.evenOdd
            ..addRect(const Rect.fromLTRB(-1, -1, 2, 2))
            ..addPath(path, Offset.zero),
        );
      }
      canvas
        ..translate(
          _shadowOffset.dx / size.width,
          _shadowOffset.dy / size.height,
        )
        ..drawPath(
          path,
          Paint()
            ..color = shadow
            ..maskFilter = MaskFilter.blur(
              BlurStyle.normal,
              _shadowBlur / 2 / size.width,
            ),
        )
        ..restore();
    }
    if (color != null) {
      canvas.drawPath(path, Paint()..color = color);
    }
    if (ring case final ring?) {
      strokeUnitShape(canvas, path, size.width, ring);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MorphPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.shadow != shadow ||
      oldDelegate.ring != ring;
}

class _MorphClipper extends CustomClipper<Path> {
  const _MorphClipper(this.progress);

  final double progress;

  @override
  Path getClip(Size size) {
    final transform =
        Matrix4.translationValues(size.width / 2, size.height / 2, 0)
          ..rotateZ(_morphTurn(progress))
          ..scaleByDouble(size.width, size.height, 1, 1)
          ..translateByDouble(-0.5, -0.5, 0, 1);
    return _morphPath(progress).transform(transform.storage);
  }

  @override
  bool shouldReclip(_MorphClipper oldClipper) =>
      oldClipper.progress != progress;
}
