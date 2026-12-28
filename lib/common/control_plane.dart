import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ubique/common/route_report.dart';

const _baseUrl = 'https://ubique.sharik.dev';
const _publicKey = String.fromEnvironment('UBIQUE_MANIFEST_PUBLIC_KEY');
const _aesKey = String.fromEnvironment('UBIQUE_MANIFEST_AES_KEY');
const _cache = 'control.manifest';
const _nextFetch = 'control.nextFetch';
const _consent = 'control.telemetryConsent';
const _managedConsent = 'control.managedSubscriptionsConsent';
const _deviceAck = 'control.androidDeviceVersion';
const _joined = 'control.presenceAcknowledgedAt';
const _lastSync = 'control.lastSync';
const _installIdKey = 'control.installId';
const _etagKey = 'control.manifestEtag';
const _privateReports = bool.fromEnvironment('UBIQUE_ROUTE_REPORT');
const _routeKey = 'control.routeDays.v1';
const _routeBudget = 'control.routeAttempts';
const _eventsKey = 'control.pendingEvents';
const _batchKey = 'control.pendingBatch';
const _batchCountKey = 'control.pendingBatchCount';
const _pendingNoticeViewsKey = 'control.pendingNoticeViews';
const _sentNoticeViewsKey = 'control.sentNoticeViews';
const _maxEnvelope = 128000;

enum AdProvider { aads, adivery, direct, none }

enum AdPlacement {
  androidBanner(320, 50, '/ads'),
  androidInterstitial(0, 0, ''),
  desktopSidebar(125, 125, '/ads/sidebar'),
  desktopDashboard(468, 60, '/ads/dashboard'),
  desktopInterstitial(0, 0, '');

  const AdPlacement(this.width, this.height, this.path);

  final double width;
  final double height;
  final String path;

  bool get interstitial => height == 0;
  bool get android => name.startsWith('android');
}

Map<String, dynamic> _map(Object? value) => value as Map<String, dynamic>;

int _compareVersion(String left, String right) {
  List<int> parts(String value) => value
      .split(RegExp(r'[.+-]'))
      .take(3)
      .map((part) => int.tryParse(part) ?? 0)
      .toList(growable: false);
  final a = parts(left);
  final b = parts(right);
  for (var index = 0; index < 3; index++) {
    final comparison = a[index].compareTo(b[index]);
    if (comparison != 0) return comparison;
  }
  return 0;
}

Uri? controlHttps(String? value) {
  final uri = Uri.tryParse(value ?? '');
  return uri != null &&
          uri.scheme == 'https' &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

class AdRule {
  AdRule(Map<String, dynamic> json)
    : enabled = json['enabled'] as bool,
      priority = (json['priority'] as List<dynamic>)
          .map((value) => AdProvider.values.byName(value as String))
          .toList(growable: false),
      cooldown = Duration(seconds: json['cooldownSeconds'] as int),
      dailyLimit = json['dailyLimit'] as int,
      campaign = json['campaign'] as String {
    if (priority.isEmpty ||
        priority.length > 3 ||
        priority.toSet().length != priority.length ||
        dailyLimit < 0 ||
        dailyLimit > 100 ||
        cooldown.isNegative ||
        cooldown.inDays > 1) {
      throw const FormatException('Invalid placement');
    }
  }

  final bool enabled;
  final List<AdProvider> priority;
  final Duration cooldown;
  final int dailyLimit;
  final String campaign;
}

class DirectCampaign {
  DirectCampaign(Map<String, dynamic> json)
    : title = json['title'] as String,
      description = json['description'] as String,
      image = controlHttps(json['imageUrl'] as String),
      target = controlHttps(json['targetUrl'] as String)!,
      button = json['buttonText'] as String,
      platform = json['platform'] as String,
      placement = AdPlacement.values.byName(json['placement'] as String),
      start = DateTime.parse(json['startAt'] as String),
      end = DateTime.parse(json['endAt'] as String),
      enabled = json['enabled'] as bool {
    if (!start.isBefore(end) ||
        (platform != 'android' && platform != 'desktop') ||
        placement.android != (platform == 'android')) {
      throw const FormatException('Invalid campaign');
    }
  }

  final String title;
  final String description;
  final Uri? image;
  final Uri target;
  final String button;
  final String platform;
  final AdPlacement placement;
  final DateTime start;
  final DateTime end;
  final bool enabled;

  bool get active {
    final now = DateTime.now();
    return enabled && !now.isBefore(start) && now.isBefore(end);
  }
}

class ControlNotice {
  ControlNotice(Map<String, dynamic> json)
    : id = json['id'] as String,
      title = json['title'] as String,
      message = json['message'] as String,
      expires = (json['endsAt'] as String).isEmpty
          ? null
          : DateTime.parse(json['endsAt'] as String),
      enabled = json['enabled'] as bool,
      display = json['display'] as String,
      restrictClose = json['restrictClose'] as bool,
      waitSeconds = json['waitSeconds'] as int,
      audience = json['audience'] as String,
      minimumVersion = json['minimumVersion'] as String,
      maximumVersion = json['maximumVersion'] as String,
      frequency = json['frequency'] as String,
      maxDisplays =
          json['maxDisplays'] as int? ?? (json['frequency'] == 'once' ? 1 : 0),
      link = controlHttps(json['link'] as String);

  final String id;
  final String title;
  final String message;
  final DateTime? expires;
  final bool enabled;
  final String display;
  final bool restrictClose;
  final int waitSeconds;
  final String audience;
  final String minimumVersion;
  final String maximumVersion;
  final String frequency;
  final int maxDisplays;
  final Uri? link;
}

class ManagedSubscription {
  ManagedSubscription(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String,
      url = controlHttps(json['url'] as String)!,
      enabled = json['enabled'] as bool,
      mode = json['mode'] as String,
      audience = json['audience'] as String;

  final String id;
  final String name;
  final Uri url;
  final bool enabled;
  final String mode;
  final String audience;
}

class ControlManifest {
  ControlManifest(Map<String, dynamic> json)
    : revision = json['revision'] as int,
      publishedAt = DateTime.parse(json['publishedAt'] as String),
      adsEnabled = _map(json['ads'])['enabled'] as bool,
      ads = _map(_map(json['ads'])['placements']).map(
        (name, value) =>
            MapEntry(AdPlacement.values.byName(name), AdRule(_map(value))),
      ),
      campaigns = _map(
        json['campaigns'],
      ).map((key, value) => MapEntry(key, DirectCampaign(_map(value)))),
      aads = _map(_map(json['providers'])['aads']).cast<String, bool>(),
      adivery = _map(_map(json['providers'])['adivery']).cast<String, String>(),
      flags = _map(json['featureFlags']).cast<String, bool>(),
      notices = (json['announcements'] as List<dynamic>)
          .map((value) => ControlNotice(_map(value)))
          .toList(growable: false),
      recommended = _map(json['update'])['recommended'] as String,
      minimum = _map(json['update'])['minimum'] as String,
      maintenance = _map(json['maintenance'])['enabled'] as bool
          ? _map(json['maintenance'])['message'] as String
          : '',
      feedback = _map(json['feedback'])['enabled'] as bool,
      monitoring = _map(json['monitoring'])['enabled'] as bool,
      sampleRate = ((_map(json['monitoring'])['sampleRate'] as num?) ?? 1)
          .toDouble(),
      syncIntervalMinutes = json['syncIntervalMinutes'] as int,
      subscriptions = (json['subscriptions'] as List<dynamic>)
          .map((value) => ManagedSubscription(_map(value)))
          .toList(growable: false),
      support = _map(
        json['supportLinks'],
      ).map((key, value) => MapEntry(key, controlHttps(value as String)!)) {
    if (json['schemaVersion'] != 1 ||
        revision < 1 ||
        ads.length != AdPlacement.values.length ||
        campaigns.length > 24 ||
        syncIntervalMinutes < 5 ||
        syncIntervalMinutes > 360 ||
        !sampleRate.isFinite ||
        sampleRate < 0.01 ||
        sampleRate > 1) {
      throw const FormatException('Invalid manifest');
    }
    for (final entry in ads.entries) {
      final placement = entry.key;
      final rule = entry.value;
      if ((placement.interstitial &&
              (rule.dailyLimit < 1 || rule.cooldown.inSeconds < 60)) ||
          (rule.campaign.isNotEmpty &&
              campaigns[rule.campaign]?.placement != placement)) {
        throw const FormatException('Invalid manifest placement');
      }
    }
  }

  final int revision;
  final DateTime publishedAt;
  final bool adsEnabled;
  final Map<AdPlacement, AdRule> ads;
  final Map<String, DirectCampaign> campaigns;
  final Map<String, bool> aads;
  final Map<String, String> adivery;
  final Map<String, bool> flags;
  final List<ControlNotice> notices;
  final String recommended;
  final String minimum;
  final String maintenance;
  final bool feedback;
  final bool monitoring;
  final double sampleRate;
  final int syncIntervalMinutes;
  final List<ManagedSubscription> subscriptions;
  final Map<String, Uri> support;
}

class _ControlHttp extends HttpOverrides {}

class _ControlResponse {
  const _ControlResponse(this.statusCode, this.body, this.etag);

  final int statusCode;
  final String body;
  final String? etag;
}

class ControlPlane extends ChangeNotifier {
  final _random = Random.secure();
  final _routes = DailyRouteReport();
  bool _sendingRoutes = false;
  Timer? _routeSave;
  final _events = <Map<String, Object?>>[];
  final _crashes = <String>{};
  final _shownThisRun = <String>{};
  SharedPreferences? _preferences;
  ControlManifest? _manifest;
  bool _started = false;
  bool _policyAccepted = false;
  bool _sending = false;
  bool _refreshing = false;
  bool _registering = false;
  String? _installId;
  String? _pendingBatchId;
  int _pendingBatchCount = 0;
  Future<void> _queueWrite = Future<void>.value();
  int _failedRefreshes = 0;
  Timer? _refreshTimer;
  Timer? _eventsTimer;
  Timer? _noticeViewsTimer;
  bool _sendingNoticeViews = false;
  final _pendingNoticeViews = <String>{};
  final _sentNoticeViews = <String>{};
  Timer? _campaignTimer;
  String _version = '';
  Map<String, Object?>? _androidDevice;
  String Function(Uri)? _findProxy;
  bool _retryAfterRoute = false;
  bool _retryJoinAfterRoute = false;
  DateTime? _presenceRetryAt;
  DateTime? _lastRouteRetryAt;
  DateTime? _lastSessionFlush;

  ControlManifest? get manifest => _manifest;
  bool get consent => _preferences?.getBool(_consent) ?? true;
  bool get canChooseConsent => _preferences != null;
  bool get registrationConfirmed =>
      _policyAccepted && _preferences?.getInt(_joined) != null;
  bool get refreshing => _refreshing;
  DateTime? get lastSync {
    final value = _preferences?.getInt(_lastSync);
    return value == null ? null : DateTime.fromMillisecondsSinceEpoch(value);
  }

  Future<bool> refresh() async {
    if (_preferences == null || _refreshing) return false;
    await _refresh();
    unawaited(_registerJoin(routeChanged: true));
    return _failedRefreshes == 0;
  }

  void retryOnConnection() {
    if (_preferences == null) return;
    if (_manifest == null || _failedRefreshes > 0) {
      if (_refreshing) {
        _retryAfterRoute = true;
      } else {
        unawaited(_refresh());
      }
    }
    if (_registering) {
      _retryJoinAfterRoute = true;
    } else {
      unawaited(_registerJoin(routeChanged: true));
    }
  }

  void acceptPolicy() {
    if (_policyAccepted) return;
    _policyAccepted = true;
    unawaited(_flushRoutes());
    notifyListeners();
    unawaited(_registerJoin());
  }

  bool get managedConsent =>
      _policyAccepted && (_preferences?.getBool(_managedConsent) ?? true);
  bool get _enabled => _publicKey.isNotEmpty && _aesKey.isNotEmpty;
  bool get _canSend =>
      _policyAccepted &&
      consent &&
      _manifest?.monitoring == true &&
      _installId != null;
  bool get canRecordSession =>
      _policyAccepted &&
      consent &&
      _preferences != null &&
      _manifest?.monitoring != false;

  Future<void> start(
    String version, {
    Map<String, Object?>? androidDevice,
    String Function(Uri)? findProxy,
  }) async {
    if (_started ||
        !_enabled ||
        !(Platform.isAndroid ||
            Platform.isLinux ||
            Platform.isWindows ||
            Platform.isMacOS))
      return;
    _started = true;
    _version = version;
    if (_privateReports && Platform.isAndroid) _androidDevice = androidDevice;
    _findProxy = findProxy;
    try {
      final preferences = _preferences = await SharedPreferences.getInstance();
      _sentNoticeViews.addAll(
        preferences.getStringList(_sentNoticeViewsKey) ?? const [],
      );
      _pendingNoticeViews.addAll(
        preferences.getStringList(_pendingNoticeViewsKey) ?? const [],
      );
      _pendingNoticeViews.removeAll(_sentNoticeViews);
      _installId = preferences.getString(_installIdKey);
      if (_installId == null) {
        _installId = _uuid();
        await preferences.setString(_installIdKey, _installId!);
      }
      if (_privateReports && consent) {
        _routes.restore(preferences.getString(_routeKey));
      } else if (preferences.containsKey(_routeKey)) {
        await preferences.remove(_routeKey);
      }
      _pendingBatchId = preferences.getString(_batchKey);
      _pendingBatchCount = preferences.getInt(_batchCountKey) ?? 0;
      final pending = preferences.getString(_eventsKey);
      if (pending != null) {
        try {
          final decoded = jsonDecode(pending) as List<dynamic>;
          _events.addAll(
            decoded.map((event) => Map<String, Object?>.from(event as Map)),
          );
        } on Object {
          await preferences.remove(_eventsKey);
          await preferences.remove(_batchKey);
          await preferences.remove(_batchCountKey);
          _pendingBatchId = null;
          _pendingBatchCount = 0;
        }
      }
      final cached = preferences.getString(_cache);
      if (cached != null) {
        try {
          _manifest = await _decode(cached);
        } on Object {
          await preferences.remove(_cache);
          await preferences.remove(_etagKey);
          await preferences.remove(_nextFetch);
        }
      }
      _scheduleCampaigns();
      notifyListeners();
      unawaited(_registerJoin());
      if (!consent || _manifest?.monitoring == false) await _discardRoutes();
      unawaited(_flushRoutes());
      _eventsTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        unawaited(_flush());
        unawaited(_registerJoin());
        unawaited(_flushNoticeViews());
      });
      final now = DateTime.now().millisecondsSinceEpoch;
      final next = _manifest == null
          ? 0
          : (preferences.getInt(_nextFetch) ?? 0);
      if (next <= now) {
        await _refresh();
      } else {
        _schedule(Duration(milliseconds: next - now));
      }
    } on Object {
      _schedule(const Duration(minutes: 30));
    }
  }

  void _schedule(Duration delay) {
    _refreshTimer?.cancel();
    _refreshTimer = Timer(delay, () => unawaited(_refresh()));
  }

  Future<void> _refresh() async {
    final preferences = _preferences;
    if (preferences == null || _refreshing) return;
    _refreshing = true;
    notifyListeners();
    final syncMinutes = _manifest?.syncIntervalMinutes ?? 30;
    var delay = _syncDelay(syncMinutes);
    try {
      final response = await _request(
        '/manifest.json',
        ifNoneMatch: _manifest == null ? null : preferences.getString(_etagKey),
        allowNotModified: true,
      );
      if (response.statusCode == HttpStatus.notModified) {
        _failedRefreshes = 0;
        delay = _syncDelay(syncMinutes);
      } else {
        final next = await _decode(response.body);
        final previous = _manifest;
        if (previous != null &&
            (next.revision < previous.revision ||
                (next.revision == previous.revision &&
                    next.publishedAt != previous.publishedAt))) {
          throw const FormatException('Stale manifest');
        }
        await preferences.setString(_cache, response.body);
        final etag = response.etag;
        if (etag != null) await preferences.setString(_etagKey, etag);
        if (previous?.revision != next.revision) {
          _manifest = next;
          _scheduleCampaigns();
          if (!consent || !next.monitoring) {
            await _discardQueuedEvents();
          } else {
            unawaited(_flushRoutes());
            unawaited(_registerJoin());
          }
          notifyListeners();
        }
        _failedRefreshes = 0;
        delay = _syncDelay(next.syncIntervalMinutes);
      }
      await preferences.setInt(
        _lastSync,
        DateTime.now().millisecondsSinceEpoch,
      );
    } on Object {
      _failedRefreshes++;
      delay = _syncDelay(syncMinutes, backoff: _failedRefreshes);
    } finally {
      _refreshing = false;
      notifyListeners();
    }
    _schedule(delay);
    try {
      await preferences.setInt(
        _nextFetch,
        DateTime.now().add(delay).millisecondsSinceEpoch,
      );
    } on Object {
      // The in-memory refresh timer remains active.
    }
    if (_retryAfterRoute) {
      _retryAfterRoute = false;
      if (_manifest == null || _failedRefreshes > 0) unawaited(_refresh());
    }
  }

  Duration _syncDelay(int minutes, {int backoff = 0}) {
    final multiplier = 1 << backoff.clamp(0, 4).toInt();
    final base = (minutes * multiplier).clamp(5, 360).toInt();
    final jitter = 0.75 + (_random.nextDouble() * 0.5);
    return Duration(minutes: (base * jitter).round().clamp(5, 360).toInt());
  }

  Future<void> onForeground() async {
    unawaited(_registerJoin());
    unawaited(_flushNoticeViews());
    final next = _preferences?.getInt(_nextFetch) ?? 0;
    if (DateTime.now().millisecondsSinceEpoch >= next) await _refresh();
  }

  void _scheduleCampaigns() {
    _campaignTimer?.cancel();
    final now = DateTime.now();
    DateTime? next;
    for (final campaign
        in _manifest?.campaigns.values ?? const <DirectCampaign>[]) {
      if (!campaign.enabled) continue;
      for (final time in [campaign.start, campaign.end]) {
        if (time.isAfter(now) && (next == null || time.isBefore(next)))
          next = time;
      }
    }
    if (next != null) {
      _campaignTimer = Timer(next.difference(now), () {
        notifyListeners();
        _scheduleCampaigns();
      });
    }
  }

  Future<ControlManifest> _decode(String body) async {
    if (body.length > _maxEnvelope)
      throw const FormatException('Oversized manifest');
    final envelope = _map(jsonDecode(body));
    if (envelope.length != 4 || envelope['v'] != 1)
      throw const FormatException('Invalid envelope');
    final nonceText = envelope['nonce'] as String;
    final ciphertext = envelope['ciphertext'] as String;
    final signature = base64Decode(envelope['signature'] as String);
    final public = base64Decode(_publicKey);
    final nonce = base64Decode(nonceText);
    final aes = base64Decode(_aesKey);
    if (public.length != 44 ||
        base64Encode(public.sublist(0, 12)) != 'MCowBQYDK2VwAyEA' ||
        aes.length != 32 ||
        nonce.length != 12 ||
        signature.length != 64) {
      throw const FormatException('Invalid envelope keys');
    }
    final signed = utf8.encode('ubique-manifest\n1\n$nonceText\n$ciphertext');
    final ok = await Ed25519().verify(
      signed,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(
          public.sublist(12),
          type: KeyPairType.ed25519,
        ),
      ),
    );
    if (!ok) throw const FormatException('Invalid signature');
    final encrypted = base64Decode(ciphertext);
    if (encrypted.length <= 16)
      throw const FormatException('Invalid ciphertext');
    final end = encrypted.length - 16;
    final clear = await AesGcm.with256bits().decrypt(
      SecretBox(
        encrypted.sublist(0, end),
        nonce: nonce,
        mac: Mac(encrypted.sublist(end)),
      ),
      secretKey: SecretKey(aes),
    );
    return ControlManifest(_map(jsonDecode(utf8.decode(clear))));
  }

  Future<_ControlResponse> _request(
    String path, {
    Map<String, Object?>? data,
    String? ifNoneMatch,
    bool allowNotModified = false,
  }) async {
    final client = _ControlHttp().createHttpClient(null)
      ..connectionTimeout = const Duration(seconds: 8);
    if (_findProxy case final findProxy?) {
      client.findProxy = (uri) {
        final route = findProxy(uri);
        return route.startsWith('PROXY ') ? '$route; DIRECT' : route;
      };
    }
    try {
      final uri = Uri.parse('$_baseUrl$path');
      final request = await client
          .openUrl(data == null ? 'GET' : 'POST', uri)
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      if (ifNoneMatch != null)
        request.headers.set(HttpHeaders.ifNoneMatchHeader, ifNoneMatch);
      if (data != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(data));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode == HttpStatus.notModified && allowNotModified) {
        return _ControlResponse(
          response.statusCode,
          '',
          response.headers.value(HttpHeaders.etagHeader),
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw const HttpException('Control request failed');
      }
      final body = await (() async {
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          if (bytes.length + chunk.length > _maxEnvelope)
            throw const FormatException('Oversized response');
          bytes.add(chunk);
        }
        return utf8.decode(bytes.takeBytes());
      })().timeout(const Duration(seconds: 8));
      return _ControlResponse(
        response.statusCode,
        body,
        response.headers.value(HttpHeaders.etagHeader),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> setConsent(bool value) async {
    await _preferences?.setBool(_consent, value);
    if (!value) {
      await _discardQueuedEvents();
      _crashes.clear();
    }
    notifyListeners();
    if (value) {
      unawaited(_flush());
      unawaited(_registerJoin());
    }
  }

  Future<void> _registerJoin({bool routeChanged = false}) async {
    final preferences = _preferences;
    final now = DateTime.now();
    final previous = preferences?.getInt(_joined);
    final device = _canSend ? _androidDevice : null;
    final deviceVersion = device == null
        ? null
        : '$_version/${device['sdk']}/${device['release']}';
    final changed =
        deviceVersion != null &&
        preferences?.getString(_deviceAck) != deviceVersion;
    if (!_policyAccepted ||
        _installId == null ||
        preferences == null ||
        _registering ||
        (!changed &&
            previous != null &&
            now.difference(DateTime.fromMillisecondsSinceEpoch(previous)) <
                const Duration(days: 3))) {
      return;
    }
    if (routeChanged) {
      final last = _lastRouteRetryAt;
      if (last != null && now.difference(last) < const Duration(minutes: 5))
        return;
      _lastRouteRetryAt = now;
    } else if (_presenceRetryAt?.isAfter(now) == true) {
      return;
    }
    _registering = true;
    try {
      await _request(
        '/api/presence',
        data: {
          'policyAccepted': true,
          if (device != null) ...{'consent': true, 'device': device},
          'installId': _installId,
          'version': _version,
          'platform': Platform.operatingSystem,
        },
      );
      if (deviceVersion != null)
        await preferences.setString(_deviceAck, deviceVersion);
      await preferences.setInt(_joined, now.millisecondsSinceEpoch);
      _presenceRetryAt = null;
      unawaited(_flushNoticeViews());
      notifyListeners();
    } on Object {
      _presenceRetryAt = now.add(const Duration(minutes: 15));
    } finally {
      _registering = false;
      if (device == null &&
          _androidDevice != null &&
          _canSend &&
          _presenceRetryAt == null) {
        unawaited(_registerJoin());
      } else if (_retryJoinAfterRoute) {
        _retryJoinAfterRoute = false;
        unawaited(_registerJoin(routeChanged: true));
      }
    }
  }

  Future<void> setManagedConsent(bool value) async {
    await _preferences?.setBool(_managedConsent, value);
    notifyListeners();
  }

  void recordVpnSession({
    required int seconds,
    required int upload,
    required int download,
    int? delay,
  }) {
    if (!canRecordSession || seconds <= 0) return;
    final now = DateTime.now();
    _add({
      'name': 'vpnSession',
      'id': _uuid(),
      'durationSeconds': seconds.clamp(1, 2678400),
      'endedAt': now.millisecondsSinceEpoch,
      'uploadBytes': upload.clamp(0, 1 << 50),
      'downloadBytes': download.clamp(0, 1 << 50),
      if (delay != null && delay > 0) 'delayMs': delay.clamp(1, 30000),
    }, session: true);
    final last = _lastSessionFlush;
    if (last == null || now.difference(last) >= const Duration(minutes: 1)) {
      _lastSessionFlush = now;
      unawaited(_flush());
    }
  }

  void adEvent(String name, AdPlacement placement, AdProvider provider) => _add(
    {'name': name, 'placement': placement.name, 'provider': provider.name},
  );

  void crash(Object error, StackTrace? stack) {
    if (!_canSend || stack == null || _crashes.length >= 8) return;
    final frames = stack
        .toString()
        .split('\n')
        .map((line) => line.replaceAll(RegExp(r'\s+'), ' '));
    final sanitized = frames
        .where(
          RegExp(
            r'^#\d+ [\w.<>]+ \(package:ubique/[\w/.]+\.dart:\d+:\d+\)$',
          ).hasMatch,
        )
        .take(8)
        .join('\n');
    if (sanitized.isEmpty ||
        !_crashes.add(sanitized) ||
        sanitized.length > 1800)
      return;
    _add({
      'name': 'crash',
      'type': error.runtimeType.toString(),
      'stack': sanitized,
    });
  }

  void _add(Map<String, Object?> event, {bool session = false}) {
    if ((!session && !_canSend) || _events.length >= 50) return;
    _events.add(event);
    unawaited(_persistQueue());
  }

  Future<void> _persistQueue() {
    final preferences = _preferences;
    if (preferences == null) return Future<void>.value();
    final events = jsonEncode(_events);
    final batch = _pendingBatchId;
    _queueWrite = _queueWrite.then((_) async {
      if (events == '[]') {
        await preferences.remove(_eventsKey);
        await preferences.remove(_batchKey);
        await preferences.remove(_batchCountKey);
      } else {
        await preferences.setString(_eventsKey, events);
        if (batch == null) {
          await preferences.remove(_batchKey);
        } else {
          await preferences.setString(_batchKey, batch);
        }
        await preferences.setInt(_batchCountKey, _pendingBatchCount);
      }
    });
    return _queueWrite;
  }

  void routeMetric(RouteMetric metric, [int value = 1]) {
    if (!_privateReports || !_canSend) return;
    _routes.add(DateTime.now(), metric, value);
    _routeSave ??= Timer(const Duration(seconds: 15), () {
      _routeSave = null;
      unawaited(_saveRoutes());
    });
  }

  Future<void> _saveRoutes() async {
    try {
      if (_privateReports && _canSend) {
        await _preferences?.setString(_routeKey, _routes.serialize());
      }
    } on Object {
      // A diagnostics write must never interrupt the tunnel.
    }
  }

  Future<void> _discardRoutes() async {
    _routeSave?.cancel();
    _routeSave = null;
    _routes.clear();
    if (_preferences?.containsKey(_routeKey) == true) {
      await _preferences?.remove(_routeKey);
    }
  }

  Future<void> _flushRoutes() async {
    if (!_privateReports || _sendingRoutes || !_canSend) return;
    final preferences = _preferences;
    if (preferences == null) return;
    _sendingRoutes = true;
    try {
      final now = DateTime.now();
      final report = _routes.completed(now);
      if (report == null) return;
      final day = _routes.dayOf(now);
      final previous = preferences.getStringList(_routeBudget);
      final attempts = previous?.firstOrNull == day
          ? int.tryParse(previous!.last) ?? 0
          : 0;
      if (attempts >= 8) return;
      final data = <String, Object?>{
        'consent': true,
        'installId': _installId,
        'version': _version,
        'platform': Platform.operatingSystem,
        'routeDay': report,
      };
      if (utf8.encode(jsonEncode(data)).length > 12000) return;
      final persisted = await preferences.setStringList(_routeBudget, [
        day,
        '${attempts + 1}',
      ]);
      if (!persisted || !_canSend) return;
      final result = await _request('/api/events', data: data);
      if (result.statusCode == HttpStatus.noContent && _canSend) {
        _routes.acknowledge(report['day']! as String);
        await _saveRoutes();
      }
    } on Object {
      // Keep completed days for the next scheduled sync.
    } finally {
      _sendingRoutes = false;
    }
  }

  Future<void> _discardQueuedEvents() async {
    await _discardRoutes();
    _events.clear();
    _pendingBatchId = null;
    _pendingBatchCount = 0;
    await _persistQueue();
  }

  Future<void> _flush() async {
    unawaited(_flushRoutes());
    if (_sending || !_canSend || _events.isEmpty) return;
    _sending = true;
    try {
      await _queueWrite;
      if (_events.isEmpty) return;
      if (_pendingBatchCount <= 0 || _pendingBatchCount > _events.length) {
        _pendingBatchCount = _events.length.clamp(1, 20);
      }
      final events = List<Map<String, Object?>>.of(
        _events.take(_pendingBatchCount),
      );
      final batch = _pendingBatchId ?? _uuid().replaceAll('-', '');
      _pendingBatchId = batch;
      await _persistQueue();
      final response = await _request(
        '/api/events',
        data: {
          'consent': true,
          'batch': batch,
          'installId': _installId,
          'version': _version,
          'platform': Platform.operatingSystem,
          'events': events,
        },
      );
      if (!_canSend) {
        await _discardQueuedEvents();
      } else if (_pendingBatchId == batch &&
          (response.statusCode == HttpStatus.noContent ||
              response.statusCode == HttpStatus.ok)) {
        _events.removeRange(0, events.length);
        _pendingBatchCount = 0;
        _pendingBatchId = null;
        await _persistQueue();
      }
    } on Object {
      // The persisted batch remains available for a later retry.
    } finally {
      _sending = false;
    }
  }

  Future<bool> feedback(String text) async {
    if (_manifest?.feedback != true) return false;
    try {
      final response = await _request(
        '/api/feedback',
        data: {
          'platform': Platform.operatingSystem,
          'version': _version,
          'message': text.trim(),
        },
      );
      return response.statusCode == HttpStatus.noContent ||
          response.statusCode == HttpStatus.ok;
    } on Object {
      return false;
    }
  }

  List<ManagedSubscription> get availableManagedSubscriptions => [
    for (final item
        in _manifest?.subscriptions ?? const <ManagedSubscription>[])
      if (item.enabled && _matchesAudience(item.audience)) item,
  ];

  int? managedProfileId(String sourceId) =>
      _preferences?.getInt('control.managedProfile.$sourceId');

  Set<int> get knownManagedProfileIds {
    final preferences = _preferences;
    if (preferences == null) return const {};
    return {
      for (final key in preferences.getKeys())
        if (key.startsWith('control.managedProfile.'))
          if (preferences.getInt(key) case final id?) id,
    };
  }

  Future<void> setManagedProfileId(String sourceId, int profileId) async {
    await _preferences?.setInt('control.managedProfile.$sourceId', profileId);
  }

  bool shouldShowNotice(ControlNotice notice, String channel) {
    if (!_policyAccepted ||
        !notice.enabled ||
        _manifest?.flags['announcements'] == false ||
        !_matchesAudience(notice.audience))
      return false;
    final expiry = notice.expires;
    if (expiry != null && !expiry.isAfter(DateTime.now())) return false;
    if (notice.minimumVersion.isNotEmpty &&
        _compareVersion(_version, notice.minimumVersion) < 0)
      return false;
    if (notice.maximumVersion.isNotEmpty &&
        _compareVersion(_version, notice.maximumVersion) > 0)
      return false;
    if (channel == 'popup' && notice.display == 'notification') return false;
    if (channel == 'notification' && notice.display == 'popup') return false;
    final key = '${notice.id}:$channel';
    if (_shownThisRun.contains(key)) return false;
    if (notice.maxDisplays <= 0) return true;
    return _noticeDisplayCount(key) < notice.maxDisplays;
  }

  int _noticeDisplayCount(String key) =>
      _preferences?.getInt('control.notice.count.$key') ??
      (_preferences?.getBool('control.notice.$key') == true ? 1 : 0);

  Future<void> markNoticeShown(ControlNotice notice, String channel) async {
    final key = '${notice.id}:$channel';
    if (!_shownThisRun.add(key)) return;
    await _preferences?.setInt(
      'control.notice.count.$key',
      _noticeDisplayCount(key) + 1,
    );
  }

  void recordNoticeView(String id, String channel) {
    if (id.isEmpty || id.length > 80) return;
    final key = '$channel:$id';
    if (_sentNoticeViews.contains(key) || !_pendingNoticeViews.add(key)) return;
    if (_pendingNoticeViews.length > 96)
      _pendingNoticeViews.remove(_pendingNoticeViews.first);
    if (_preferences case final prefs?) {
      unawaited(
        prefs.setStringList(
          _pendingNoticeViewsKey,
          _pendingNoticeViews.toList(),
        ),
      );
    }
    _noticeViewsTimer ??= Timer(const Duration(seconds: 5), () {
      _noticeViewsTimer = null;
      unawaited(_flushNoticeViews());
    });
  }

  Future<void> _flushNoticeViews() async {
    final prefs = _preferences;
    if (prefs == null ||
        !registrationConfirmed ||
        _sendingNoticeViews ||
        _pendingNoticeViews.isEmpty)
      return;
    _sendingNoticeViews = true;
    try {
      final sent = _pendingNoticeViews.take(32).toList();
      await _request(
        '/api/notice-reach',
        data: {
          'installId': _installId,
          'views': [
            for (final item in sent)
              if (item.indexOf(':') case final split when split > 0)
                {
                  'channel': item.substring(0, split),
                  'id': item.substring(split + 1),
                },
          ],
        },
      );
      _pendingNoticeViews.removeAll(sent);
      _sentNoticeViews.addAll(sent);
      while (_sentNoticeViews.length > 192) {
        _sentNoticeViews.remove(_sentNoticeViews.first);
      }
      await prefs.setStringList(_sentNoticeViewsKey, _sentNoticeViews.toList());
      await prefs.setStringList(
        _pendingNoticeViewsKey,
        _pendingNoticeViews.toList(),
      );
    } on Object {
      // The next control-plane tick retries the pending receipts.
    } finally {
      _sendingNoticeViews = false;
    }
  }

  bool _matchesAudience(String audience) =>
      audience == 'all' || audience == Platform.operatingSystem;

  String _uuid() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _routeSave?.cancel();
    _eventsTimer?.cancel();
    _noticeViewsTimer?.cancel();
    _campaignTimer?.cancel();
    super.dispose();
  }
}

final control = ControlPlane();
