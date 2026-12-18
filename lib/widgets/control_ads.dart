import 'dart:async';
import 'dart:io';

import 'package:adivery/adivery.dart';
import 'package:adivery/adivery_ads.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../common/context.dart';
import '../common/control_plane.dart';

const _adOrigin = 'https://ubique.sharik.dev';
final controlAds = AdManager();

class AdManager {
  String? _adiveryApp;
  String? _pendingInterstitial;
  String? _showingInterstitial;
  Completer<bool>? _displayed;
  Completer<bool>? _loadedInterstitial;
  final Set<AdPlacement> _bannerSessions = {};
  bool _presenting = false;
  DateTime? _lastAttempt;

  bool initializeAdivery(String id) {
    if (!Platform.isAndroid || id.isEmpty) return false;
    if (_adiveryApp != null) return _adiveryApp == id;
    try {
      runZonedGuarded(
        () {
          AdiveryPlugin.initialize(id);
          AdiveryPlugin.addListener(
            onInterstitialLoaded: (placement) {
              if (_pendingInterstitial == placement) {
                if (_loadedInterstitial?.isCompleted == false) {
                  _loadedInterstitial!.complete(true);
                }
                control.adEvent(
                  'adLoaded',
                  AdPlacement.androidInterstitial,
                  AdProvider.adivery,
                );
              }
            },
            onInterstitialShown: (placement) {
              if (_showingInterstitial == placement &&
                  _displayed?.isCompleted == false) {
                _displayed!.complete(true);
              }
            },
            onInterstitialClicked: (placement) {
              if (_showingInterstitial == placement) {
                control.adEvent(
                  'adClick',
                  AdPlacement.androidInterstitial,
                  AdProvider.adivery,
                );
              }
            },
            onInterstitialClosed: (placement) {
              if (_showingInterstitial == placement)
                _showingInterstitial = null;
            },
            onError: (placement, _) {
              if (_pendingInterstitial == placement ||
                  _showingInterstitial == placement) {
                control.adEvent(
                  'adError',
                  AdPlacement.androidInterstitial,
                  AdProvider.adivery,
                );
                if (_displayed?.isCompleted == false)
                  _displayed!.complete(false);
                if (_loadedInterstitial?.isCompleted == false)
                  _loadedInterstitial!.complete(false);
              }
            },
          );
        },
        (_, _) {
          if (_displayed?.isCompleted == false) _displayed!.complete(false);
        },
      );
      _adiveryApp = id;
      return true;
    } on Object {
      return false;
    }
  }

  List<AdProvider> options(ControlManifest? manifest, AdPlacement placement) {
    final rule = manifest?.ads[placement];
    if (manifest == null ||
        !manifest.adsEnabled ||
        rule == null ||
        !rule.enabled ||
        Platform.isAndroid != placement.android ||
        !(Platform.isAndroid ||
            Platform.isLinux ||
            Platform.isWindows ||
            Platform.isMacOS)) {
      return const [];
    }
    return rule.priority
        .takeWhile((provider) => provider != AdProvider.none)
        .where((provider) {
          return switch (provider) {
            AdProvider.aads =>
              manifest.flags['aads'] != false &&
                  placement.path.isNotEmpty &&
                  (Platform.isAndroid
                      ? manifest.aads['androidBanner'] == true
                      : Platform.isMacOS && manifest.aads['desktop'] == true),
            AdProvider.adivery =>
              manifest.flags['adivery'] != false &&
                  Platform.isAndroid &&
                  (manifest.adivery['appId']?.isNotEmpty ?? false) &&
                  (manifest
                          .adivery[placement.interstitial
                              ? 'interstitialId'
                              : 'bannerId']
                          ?.isNotEmpty ??
                      false),
            AdProvider.direct =>
              manifest.flags['directAds'] != false &&
                  manifest.campaigns[rule.campaign]?.active == true,
            AdProvider.none => false,
          };
        })
        .toList(growable: false);
  }

  String _day(DateTime now) => now.toUtc().toIso8601String().substring(0, 10);

  bool available(
    SharedPreferences preferences,
    AdPlacement placement,
    AdRule rule,
  ) {
    final now = DateTime.now();
    final prefix = 'control.ads.${placement.name}';
    final last = preferences.getInt('$prefix.last');
    final count = preferences.getString('$prefix.day') == _day(now)
        ? (preferences.getInt('$prefix.count') ?? 0)
        : 0;
    return (last == null ||
            now.millisecondsSinceEpoch - last >=
                rule.cooldown.inMilliseconds) &&
        (rule.dailyLimit == 0 || count < rule.dailyLimit);
  }

  Future<void> impression(AdPlacement placement, AdProvider provider) async {
    control.adEvent('adImpression', placement, provider);
    try {
      await account(placement);
    } on Object {
      // An ad can be displayed without writing to local storage.
    }
  }

  Future<void> account(AdPlacement placement) async {
    final preferences = await SharedPreferences.getInstance();
    final now = DateTime.now();
    final today = _day(now);
    final prefix = 'control.ads.${placement.name}';
    final count = preferences.getString('$prefix.day') == today
        ? (preferences.getInt('$prefix.count') ?? 0)
        : 0;
    await preferences.setString('$prefix.day', today);
    await preferences.setInt('$prefix.count', count + 1);
    await preferences.setInt('$prefix.last', now.millisecondsSinceEpoch);
  }

  Future<void> connected(
    BuildContext context,
    bool Function() isConnected,
  ) async {
    final now = DateTime.now();
    final last = _lastAttempt;
    if (_presenting || (last != null && now.difference(last).inSeconds < 60))
      return;
    final placement = Platform.isAndroid
        ? AdPlacement.androidInterstitial
        : AdPlacement.desktopInterstitial;
    final manifest = control.manifest;
    final providers = options(manifest, placement);
    if (providers.isEmpty ||
        manifest == null ||
        !context.mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed)
      return;
    _lastAttempt = now;
    _presenting = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      final rule = manifest.ads[placement]!;
      if (!available(preferences, placement, rule)) return;
      for (final provider in providers) {
        if (!isConnected() ||
            !context.mounted ||
            ModalRoute.of(context)?.isCurrent != true ||
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed ||
            control.manifest != manifest)
          return;
        control.adEvent('adRequest', placement, provider);
        if (provider == AdProvider.adivery &&
            initializeAdivery(manifest.adivery['appId']!)) {
          final id = manifest.adivery['interstitialId']!;
          try {
            if (await AdiveryPlugin.isLoaded(
                  id,
                ).timeout(const Duration(seconds: 2)) !=
                true) {
              if (_pendingInterstitial != id) {
                _pendingInterstitial = id;
                _loadedInterstitial = Completer<bool>();
                runZonedGuarded(() => AdiveryPlugin.prepareInterstitialAd(id), (
                  _,
                  _,
                ) {
                  _pendingInterstitial = null;
                  if (_loadedInterstitial?.isCompleted == false) {
                    _loadedInterstitial!.complete(false);
                  }
                  control.adEvent('adError', placement, provider);
                });
                Timer(const Duration(minutes: 2), () {
                  if (_pendingInterstitial == id) _pendingInterstitial = null;
                });
              }
              final loaded = _loadedInterstitial;
              if (loaded == null ||
                  !await loaded.future.timeout(
                    const Duration(seconds: 5),
                    onTimeout: () => false,
                  )) {
                continue;
              }
            }
            if (!isConnected() ||
                !context.mounted ||
                ModalRoute.of(context)?.isCurrent != true ||
                WidgetsBinding.instance.lifecycleState !=
                    AppLifecycleState.resumed ||
                control.manifest != manifest)
              return;
            _pendingInterstitial = null;
            _showingInterstitial = id;
            final displayed = _displayed = Completer<bool>();
            runZonedGuarded(() => AdiveryPlugin.show(id), (_, _) {
              if (!displayed.isCompleted) displayed.complete(false);
            });
            if (await displayed.future.timeout(
              const Duration(seconds: 4),
              onTimeout: () => false,
            )) {
              await impression(placement, provider);
            }
            _displayed = null;
            return;
          } on Object {
            control.adEvent('adError', placement, provider);
            _pendingInterstitial = null;
            continue;
          }
        }
        final campaign = manifest.campaigns[rule.campaign];
        if (provider == AdProvider.direct && campaign?.active == true) {
          control.adEvent('adLoaded', placement, provider);
          final route = PageRouteBuilder<void>(
            fullscreenDialog: true,
            pageBuilder: (routeContext, _, _) => Surface(
              color: SurfaceLevel.page.colorOf(routeContext.colorScheme),
              child: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 16,
                        children: [
                          Flexible(
                            child: _DirectAd(
                              campaign: campaign!,
                              placement: placement,
                            ),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(routeContext),
                            child: Text(
                              _localized(routeContext, 'Close', 'بستن'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          final closed = Navigator.of(context, rootNavigator: true).push(route);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (route.isCurrent) unawaited(impression(placement, provider));
          });
          await closed;
          return;
        }
      }
    } on Object {
      // The VPN transition stays independent of ad rendering and callbacks.
    } finally {
      _presenting = false;
    }
  }
}

class ControlBanner extends StatelessWidget {
  const ControlBanner(this.placement, {super.key, this.active = true});

  final AdPlacement placement;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: control,
      builder: (context, _) {
        final manifest = control.manifest;
        if (manifest == null) return const SizedBox.shrink();
        return LayoutBuilder(
          builder: (_, constraints) {
            final placements = [
              placement,
              if (placement == AdPlacement.desktopDashboard)
                AdPlacement.desktopSidebar,
            ];
            for (final slot in placements) {
              final providers = controlAds.options(manifest, slot);
              if (constraints.maxWidth < slot.width || providers.isEmpty)
                continue;
              return AnimatedSize(
                duration: context.motionDuration(commonDuration),
                curve: Easing.standard,
                child: _BannerSlot(
                  key: ValueKey((slot, providers.map((p) => p.name).join(','))),
                  manifest: manifest,
                  placement: slot,
                  providers: providers,
                  active: active,
                ),
              );
            }
            return const SizedBox.shrink();
          },
        );
      },
    );
  }
}

class _BannerSlot extends StatefulWidget {
  const _BannerSlot({
    super.key,
    required this.manifest,
    required this.placement,
    required this.providers,
    required this.active,
  });

  final bool active;
  final ControlManifest manifest;
  final AdPlacement placement;
  final List<AdProvider> providers;

  @override
  State<_BannerSlot> createState() => _BannerSlotState();
}

class _BannerSlotState extends State<_BannerSlot> with WidgetsBindingObserver {
  List<AdProvider> get _providers => widget.providers;
  var _index = 0;
  bool _allowed = false;
  bool _visible = false;
  bool _started = false;
  WebViewController? _web;
  Timer? _timeout;
  Timer? _expiry;
  Timer? _viewTimer;
  final Stopwatch _viewTime = Stopwatch();
  bool _accounted = false;
  bool _dismissed = false;

  AdPlacement get _placement => widget.placement;
  AdRule get _rule => widget.manifest.ads[_placement]!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isCurrent = ModalRoute.isCurrentOf(context) == true;
    if (isCurrent && !_allowed && widget.active) unawaited(_prepare());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncVisibility();
    });
  }

  Future<void> _prepare() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final session = _placement.android
          ? AdPlacement.androidBanner
          : AdPlacement.desktopDashboard;
      if (!mounted ||
          !widget.active ||
          ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          controlAds._bannerSessions.contains(session) ||
          !controlAds.available(preferences, _placement, _rule))
        return;
      controlAds._bannerSessions.add(session);
      _allowed = true;
      _load();
    } on Object {
      return;
    }
  }

  void _load() {
    if (!mounted || _index >= _providers.length) return;
    final index = _index;
    final provider = _providers[index];
    _started = true;
    control.adEvent('adRequest', _placement, provider);
    if (provider == AdProvider.adivery &&
        !controlAds.initializeAdivery(widget.manifest.adivery['appId']!)) {
      _failed(index);
      return;
    }
    if (provider == AdProvider.aads) {
      unawaited(_loadWeb(index));
    } else if (provider == AdProvider.direct) {
      final campaign = widget.manifest.campaigns[_rule.campaign]!;
      if (!campaign.active) {
        _failed(index);
        return;
      }
      _expiry = Timer(campaign.end.difference(DateTime.now()), () {
        if (mounted) setState(() => _allowed = false);
      });
      _loaded(index);
    }
    if (!_visible) {
      _timeout = Timer(const Duration(seconds: 10), () => _failed(index));
    }
    setState(() {});
  }

  Future<void> _loadWeb(int index) async {
    final uri = Uri.parse('$_adOrigin${_placement.path}');
    try {
      final web = WebViewController();
      await web.setJavaScriptMode(JavaScriptMode.unrestricted);
      await web.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final target = controlHttps(request.url);
            if (target == null || (request.isMainFrame && target != uri))
              return NavigationDecision.prevent;
            return NavigationDecision.navigate;
          },
          onPageFinished: (url) {
            if (Uri.tryParse(url) == uri) _loaded(index);
          },
          onHttpError: (error) {
            if (error.request?.uri == uri) _failed(index);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame != false) _failed(index);
          },
        ),
      );
      if (!mounted || index != _index) return;
      setState(() => _web = web);
      await web.loadRequest(uri);
    } on Object {
      _failed(index);
    }
  }

  void _loaded(int index) {
    if (!mounted || index != _index || _visible) return;
    final provider = _providers[index];
    _timeout?.cancel();
    setState(() => _visible = true);
    if (provider != AdProvider.aads)
      control.adEvent('adLoaded', _placement, provider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncVisibility();
    });
  }

  void _syncVisibility() {
    final active =
        _visible &&
        !_dismissed &&
        widget.active &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        ModalRoute.of(context)?.isCurrent == true;
    _viewTimer?.cancel();
    if (!active) {
      _viewTime.stop();
      return;
    }
    if (!_accounted) {
      _accounted = true;
      final provider = _providers[_index];
      if (provider == AdProvider.aads) {
        unawaited(controlAds.account(_placement).catchError((Object _) {}));
      } else {
        unawaited(controlAds.impression(_placement, provider));
      }
    }
    _viewTime.start();
    if (_viewTime.elapsed >= const Duration(seconds: 30)) {
      setState(() => _dismissed = true);
      return;
    }
    _viewTimer = Timer(const Duration(seconds: 1), _syncVisibility);
  }

  @override
  void didUpdateWidget(covariant _BannerSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      if (widget.active && !_allowed) unawaited(_prepare());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncVisibility();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_allowed && widget.active)
      unawaited(_prepare());
    _syncVisibility();
  }

  void _failed(int index) {
    if (!mounted || index != _index) return;
    control.adEvent('adError', _placement, _providers[index]);
    _timeout?.cancel();
    _expiry?.cancel();
    if (_accounted || _dismissed) {
      _viewTimer?.cancel();
      setState(() => _dismissed = true);
      return;
    }
    setState(() {
      _visible = false;
      _started = false;
      _web = null;
      _index++;
    });
    _load();
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _expiry?.cancel();
    _viewTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_allowed || !_started || _dismissed || _index >= _providers.length)
      return const SizedBox.shrink();
    final index = _index;
    final provider = _providers[index];
    final ad = switch (provider) {
      AdProvider.adivery => BannerAd(
        widget.manifest.adivery['bannerId']!,
        BannerAdSize.BANNER,
        key: ValueKey(index),
        onAdLoaded: (_) => _loaded(index),
        onAdClicked: (_) => control.adEvent('adClick', _placement, provider),
        onError: (_, _) => _failed(index),
      ),
      AdProvider.aads => _web == null ? null : WebViewWidget(controller: _web!),
      AdProvider.direct => _DirectAd(
        campaign: widget.manifest.campaigns[_rule.campaign]!,
        placement: _placement,
      ),
      AdProvider.none => null,
    };
    if (ad == null) return const SizedBox.shrink();
    return Offstage(
      offstage: !widget.active,
      child: Center(
        heightFactor: 1,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_visible)
              TextButton(
                onPressed: () => setState(() {
                  _dismissed = true;
                  _viewTimer?.cancel();
                }),
                child: Text(context.appLocalizations.close),
              ),
            SizedBox(
              width: _placement.width,
              height: _placement.height,
              child: ExcludeSemantics(
                excluding: !_visible,
                child: IgnorePointer(ignoring: !_visible, child: ad),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _localized(BuildContext context, String en, String fa) =>
    Localizations.maybeLocaleOf(context)?.languageCode == 'fa' ? fa : en;

class _DirectAd extends StatelessWidget {
  const _DirectAd({required this.campaign, required this.placement});

  final DirectCampaign campaign;
  final AdPlacement placement;

  VoidCallback get _open => () {
    control.adEvent('adClick', placement, AdProvider.direct);
    unawaited(
      launchUrl(
        campaign.target,
        mode: LaunchMode.externalApplication,
      ).then<void>((_) {}).catchError((Object _) {}),
    );
  };

  @override
  Widget build(BuildContext context) {
    final theme = context.colorScheme;
    final square = placement == AdPlacement.desktopSidebar;
    final compact = !placement.interstitial && !square;
    final image = campaign.image;
    final title = Text(
      campaign.title,
      maxLines: compact ? 1 : 2,
      overflow: TextOverflow.ellipsis,
      style: AppTextStyle.headline.of(context),
    );
    final sponsor = Text(
      _localized(context, 'Sponsored', 'تبلیغات'),
      maxLines: 1,
      style: AppTextStyle.caption1
          .of(context)
          .copyWith(color: theme.onSurfaceVariant),
    );
    if (compact) {
      return PressSurface(
        fill: SurfaceLevel.page.colorOf(theme),
        shape: AppShape.all(8),
        onPressed: _open,
        child: Row(
          spacing: 8,
          children: [
            if (image != null)
              Image.network(
                image.toString(),
                width: 40,
                height: 40,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [sponsor, title],
              ),
            ),
            Flexible(
              child: Text(
                campaign.button,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );
    }
    return SingleChildScrollView(
      child: Column(
        spacing: 4,
        children: [
          if (image != null)
            Image.network(
              image.toString(),
              height: square ? 30 : 170,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          sponsor,
          title,
          if (campaign.description.isNotEmpty && !square)
            Text(campaign.description),
          TextButton(
            onPressed: _open,
            child: Text(
              campaign.button,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
