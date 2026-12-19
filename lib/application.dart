import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ubique/bootstrap.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/common/window.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/l10n/l10n.dart';
import 'package:ubique/manager/hotkey_manager.dart';
import 'package:ubique/manager/manager.dart';
import 'package:ubique/plugins/app.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/ui.dart';
import 'package:ubique/views/profiles/import_file.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:rust_api/rust_api.dart' show NetworkState;
import 'package:url_launcher/url_launcher.dart';

import 'pages/pages.dart';

Widget buildManagerStack({
  required bool isDesktop,
  required Future<void> Function(NetworkState state) onConnectivityChanged,
  Stream<ProcessSignal>? terminateSignals,
  required Widget child,
}) {
  final platformApp = isDesktop
      ? WindowHeaderContainer(child: child)
      : VpnManager(child: child);
  final state = AppStateManager(
    child: CoreManager(
      child: ConnectivityManager(
        onConnectivityChanged: onConnectivityChanged,
        child: platformApp,
      ),
    ),
  );
  final platformState = isDesktop
      ? WindowManager(
          terminateSignals: terminateSignals,
          child: TrayManager(
            child: HotKeyManager(child: ProxyManager(child: state)),
          ),
        )
      : AndroidManager(child: TileManager(child: state));
  return AppEnvManager(
    child: LocaleManager(child: ThemeManager(child: platformState)),
  );
}

class Application extends ConsumerStatefulWidget {
  const Application({super.key});

  @override
  ConsumerState<Application> createState() => ApplicationState();
}

class ApplicationState extends ConsumerState<Application>
    with WidgetsBindingObserver {
  Timer? _autoUpdateProfilesTaskTimer;
  StreamSubscription<String?>? _underlyingNetworkSubscription;
  bool _preHasVpn = false;
  bool _presentingAnnouncements = false;
  String? _lastMaintenanceMessage;
  Future<void>? _notificationInitialization;
  final _notifications = FlutterLocalNotificationsPlugin();
  // Windows can only watch SIGINT and SIGHUP.
  final _terminateSignals = system.isDesktop && !system.isWindows
      ? ProcessSignal.sigterm.watch()
      : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (system.isAndroid) {
      _underlyingNetworkSubscription = app?.underlyingNetworkChanges.listen((
        key,
      ) {
        unawaited(
          ref
              .read(profilesActionProvider.notifier)
              .handleConfigNetworkChanged(
                networkKey: key == null ? null : 'android:$key',
                online: key != null,
              ),
        );
      });
    }
    control.addListener(_scheduleControlNotices);
    SystemNavigator.setFrameworkHandlesBack(true);
    unawaited(_initializeNotifications());
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scheduleControlNotices(),
    );
    WidgetsBinding.instance.addPostFrameCallback((timeStamp) async {
      if (globalState.navigatorKey.currentContext != null) {
        await bootstrap.attach();
        _scheduleControlNotices();
      } else {
        exit(0);
      }
      _autoUpdateProfilesTask();
      _initLink();
      if (!safeModeBuild) {
        unawaited(app?.initShortcuts());
      }
    });
  }

  void _scheduleControlNotices() {
    scheduleMicrotask(() => unawaited(_presentControlNotices()));
  }

  Future<void> _presentControlNotices() async {
    if (!mounted ||
        (system.isDesktop && !globalState.isAttach) ||
        _presentingAnnouncements) {
      return;
    }
    final manifest = control.manifest;
    if (manifest == null) return;
    _presentingAnnouncements = true;
    try {
      final maintenance = manifest.maintenance;
      if (maintenance.isEmpty) {
        _lastMaintenanceMessage = null;
      } else if (_announcementsVisible &&
          _lastMaintenanceMessage != maintenance) {
        _lastMaintenanceMessage = maintenance;
        dialogs.showBanner(maintenance);
      }
      for (final notice in manifest.notices) {
        if (control.shouldShowNotice(notice, 'notification')) {
          final delivered = await _showNativeNotification(
            notice,
            requestPermission: _announcementsVisible,
          );
          if (delivered) {
            control.recordNoticeView(notice.id, 'notification');
            await control.markNoticeShown(notice, 'notification');
          }
        }
        if (!mounted ||
            !_announcementsVisible ||
            !control.shouldShowNotice(notice, 'popup'))
          continue;
        final timed = notice.restrictClose && notice.waitSeconds > 0;
        final completed = await dialogs.showCommonDialog<bool>(
          dismissible: !timed,
          child: _ControlAnnouncementDialog(notice: notice),
        );
        if (!timed || completed == true) {
          await control.markNoticeShown(notice, 'popup');
        }
      }
    } on Object {
      // Control Plane failures must never interrupt the VPN application.
    } finally {
      _presentingAnnouncements = false;
      if (mounted && control.manifest?.revision != manifest.revision) {
        _scheduleControlNotices();
      }
    }
  }

  bool get _announcementsVisible =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  Future<bool> _showNativeNotification(
    ControlNotice notice, {
    required bool requestPermission,
  }) async {
    try {
      await _initializeNotifications();
      if (system.isAndroid) {
        final platform = _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        if (platform == null) return false;
        final granted = requestPermission
            ? await platform.requestNotificationsPermission()
            : await platform.areNotificationsEnabled();
        if (granted != true) return false;
      } else if (system.isMacOS) {
        if (!requestPermission) return false;
        final granted = await _notifications
            .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin
            >()
            ?.requestPermissions(alert: true, badge: false, sound: false);
        if (granted == false) return false;
      }
      await _notifications.show(
        id: _noticeNotificationId(notice.id),
        title: notice.title,
        body: notice.message,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'ubique_announcements',
            'Ubique announcements',
            channelDescription: 'Announcements from Ubique',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
          ),
          iOS: DarwinNotificationDetails(),
          macOS: DarwinNotificationDetails(),
          linux: LinuxNotificationDetails(),
          windows: WindowsNotificationDetails(),
        ),
        payload: jsonEncode({
          'noticeId': notice.id,
          'url': notice.link?.toString(),
        }),
      );
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _initializeNotifications() {
    return _notificationInitialization ??= () async {
      try {
        await _notifications.initialize(
          settings: const InitializationSettings(
            android: AndroidInitializationSettings('ic_notification'),
            iOS: DarwinInitializationSettings(
              requestAlertPermission: false,
              requestBadgePermission: false,
              requestSoundPermission: false,
            ),
            macOS: DarwinInitializationSettings(
              requestAlertPermission: false,
              requestBadgePermission: false,
              requestSoundPermission: false,
            ),
            linux: LinuxInitializationSettings(
              defaultActionName: 'Open Ubique',
            ),
            windows: WindowsInitializationSettings(
              appName: 'Ubique',
              appUserModelId: 'dev.sharik.ubique',
              guid: '8d7ddbea-375f-4f60-ae63-25d40acb4561',
            ),
          ),
          onDidReceiveNotificationResponse: (response) {
            unawaited(_openNotificationLink(response.payload));
          },
        );
        final launch = await _notifications.getNotificationAppLaunchDetails();
        if (launch?.didNotificationLaunchApp == true) {
          await _openNotificationLink(launch?.notificationResponse?.payload);
        }
      } on Object {
        // Local notification support is optional for VPN operation.
      }
    }();
  }

  Future<void> _openNotificationLink(String? payload) async {
    try {
      var url = payload;
      if (payload?.startsWith('{') == true) {
        final data = jsonDecode(payload!) as Map<String, dynamic>;
        if (data['noticeId'] case final String id) {
          control.recordNoticeView(id, 'opened');
        }
        url = data['url'] as String?;
      }
      final link = controlHttps(url);
      if (link != null)
        await launchUrl(link, mode: LaunchMode.externalApplication);
    } on Object {
      // The app remains usable when the external link handler is unavailable.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(control.onForeground().then((_) => _presentControlNotices()));
    }
  }

  void _initLink() {
    linkManager.initAppLinksListen(
      (url) async {
        unawaited(window?.show());
        final message = currentAppLocalizations.createProfileFromUrlTip(url);
        final parts = message.split(url);
        final res = await dialogs.showMessage(
          title: currentAppLocalizations.addProfile,
          message: TextSpan(
            children: [
              TextSpan(text: parts.first),
              TextSpan(
                text: url,
                style: TextStyle(
                  color: context.colorScheme.primary,
                  decoration: TextDecoration.underline,
                  decorationColor: context.colorScheme.primary,
                ),
              ),
              if (parts.length > 1) TextSpan(text: parts.last),
            ],
          ),
        );
        if (res != true) return;
        unawaited(
          ref.read(profilesActionProvider.notifier).addProfileFromLink(url),
        );
      },
      fileCallBack: (path) async {
        unawaited(window?.show());
        final file = File(path);
        try {
          if (await file.length() > 64 * 1024 * 1024) {
            throw const FileSystemException('File is too large');
          }
          final bytes = await file.readAsBytes();
          final currentContext = globalState.navigatorKey.currentContext;
          if (currentContext == null || !mounted) return;
          await importProfileFileBytes(
            currentContext,
            ref,
            fileName: path.split(Platform.pathSeparator).last,
            bytes: bytes,
          );
        } on Exception {
          final currentContext = globalState.navigatorKey.currentContext;
          if (currentContext != null && mounted) {
            await dialogs.showMessage(
              context: currentContext,
              message: TextSpan(
                text: currentAppLocalizations.importConfigInvalid,
              ),
            );
          }
        } finally {
          if (system.isAndroid &&
              file.parent.path.endsWith('/imports') &&
              file.uri.pathSegments.last.startsWith('ubique-import-')) {
            await file.safeDelete();
          }
        }
      },
    );
  }

  void _autoUpdateProfilesTask() {
    _autoUpdateProfilesTaskTimer = Timer(const Duration(minutes: 20), () async {
      await ref.read(profilesActionProvider.notifier).autoUpdateProfiles();
      await ref.read(resourcesActionProvider.notifier).autoUpdate();
      await ref.read(mitmModulesActionProvider.notifier).autoUpdate();
      if (!mounted) {
        return;
      }
      _autoUpdateProfilesTask();
    });
  }

  Future<void> _handleConnectivityChanged(NetworkState state) async {
    commonPrint.log(
      'connectivityChanged wifi: ${state.wifi} vpn: ${state.vpn}',
    );
    unawaited(ref.read(systemActionProvider.notifier).updateLocalIp());
    final hasVpn = state.vpn;
    if (_preHasVpn == hasVpn) {
      ref.read(routeTrackerProvider.notifier).bumpHostEpoch();
      // Android's NetworkObserver tells the Core about a new network itself.
      if (system.isDesktop) {
        debouncer.call(FunctionTag.networkChange, () async {
          await ref.read(coreActionProvider.notifier).reportNetworkChange();
          await ref
              .read(profilesActionProvider.notifier)
              .handleConfigNetworkChanged();
        }, duration: const Duration(milliseconds: 200));
      }
    }
    _preHasVpn = hasVpn;
  }

  @override
  Widget build(context) {
    return Consumer(
      builder: (_, ref, child) {
        final locale = ref.watch(
          appSettingProvider.select((state) => state.locale),
        );
        final themeProps = ref.watch(themeSettingProvider);
        final textScale = themeProps.textScale;
        final prismApp = PrismApp(
          debugShowCheckedModeBanner: false,
          navigatorKey: globalState.navigatorKey,
          onNavigationNotification: (_) => true,
          localizationsDelegates: const [
            appLocalizationsDelegate,
            AppUiLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          builder: (context, child) {
            return buildManagerStack(
              isDesktop: system.isDesktop,
              onConnectivityChanged: _handleConnectivityChanged,
              terminateSignals: _terminateSignals,
              child: child!,
            );
          },
          title: appDisplayName,
          locale: resolveAppLocale(locale, isDesktop: system.isDesktop),
          supportedLocales: AppLocalizations.supportedLocales,
          themeMode: themeProps.themeMode,
          theme: watchAppTheme(ref, Brightness.light),
          darkTheme: watchAppTheme(ref, Brightness.dark),
          textScale: textScale.enable ? textScale.scale : null,
          minTextScale: minTextScale,
          maxTextScale: maxTextScale,
          liquidGlass: switch (themeProps.liquidGlass) {
            LiquidGlassMode.none => null,
            LiquidGlassMode.ultra => LiquidGlassQuality.ultra,
            LiquidGlassMode.standard => LiquidGlassQuality.standard,
          },
          emojiFont: (family: FontFamily.twEmoji.value, pattern: emojiPattern),
          stackedBanners: !ref.watch(isMobileViewProvider),
          bannerTopInset: ref.watch(overlayTopOffsetProvider),
          remoteFocus: system.isTV,
          floatingKeyboard: app?.floatingKeyboard,
          onGenerateRoute: (settings) => HomeRoute(
            settings: settings,
            builder: (_) => KeyboardInsetHold(child: child!),
          ),
        );
        final desktopWindow = window;
        return desktopWindow == null
            ? prismApp
            : HiddenWindowFocusGuard(
                shown: desktopWindow.shown,
                child: prismApp,
              );
      },
      child: const HomePage(),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    control.removeListener(_scheduleControlNotices);
    linkManager.destroy();
    _autoUpdateProfilesTaskTimer?.cancel();
    unawaited(_underlyingNetworkSubscription?.cancel());
    super.dispose();
  }
}

int _noticeNotificationId(String value) {
  var hash = 0x811c9dc5;
  for (final unit in value.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
  }
  return hash;
}

class _ControlAnnouncementDialog extends StatefulWidget {
  const _ControlAnnouncementDialog({required this.notice});

  final ControlNotice notice;

  @override
  State<_ControlAnnouncementDialog> createState() =>
      _ControlAnnouncementDialogState();
}

class _ControlAnnouncementDialogState extends State<_ControlAnnouncementDialog>
    with WidgetsBindingObserver {
  Timer? _timer;
  final _exposure = Stopwatch();
  Duration get _wait => Duration(
    seconds: widget.notice.restrictClose ? widget.notice.waitSeconds : 0,
  );

  bool get _locked => _exposure.elapsed < _wait;

  int get _secondsLeft =>
      _locked ? ((_wait - _exposure.elapsed).inMilliseconds / 1000).ceil() : 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) control.recordNoticeView(widget.notice.id, 'popup');
    });
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _resumeCountdown();
    }
  }

  void _resumeCountdown() {
    if (!_locked || _exposure.isRunning) return;
    _exposure.start();
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!_locked) _timer?.cancel();
      if (mounted) setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resumeCountdown();
    } else {
      _exposure.stop();
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final persian = Localizations.localeOf(context).languageCode == 'fa';
    final close = persian ? 'بستن' : 'Close';
    final remaining = _secondsLeft;
    return PopScope(
      canPop: _wait == Duration.zero,
      child: AlertDialog(
        title: widget.notice.title,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: _locked
                    ? null
                    : () => Navigator.of(context).pop(true),
                child: const Text('×'),
              ),
            ),
            SelectableText(widget.notice.message),
            if (_locked) ...[
              const SizedBox(height: 12),
              Text(
                persian
                    ? '$remaining ثانیه تا فعال‌شدن بستن'
                    : 'Close available in $remaining seconds',
              ),
            ],
          ],
        ),
        actions: [
          if (widget.notice.link != null)
            TextButton(
              onPressed: () =>
                  unawaited(dialogs.openUrl(widget.notice.link.toString())),
              child: Text(persian ? 'باز کردن لینک' : 'Open link'),
            ),
          TextButton(
            onPressed: _locked ? null : () => Navigator.of(context).pop(true),
            child: Text(_locked ? '$close ($remaining)' : close),
          ),
        ],
      ),
    );
  }
}
