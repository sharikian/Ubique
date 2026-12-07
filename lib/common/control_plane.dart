import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _baseUrl = 'https://ubique.sharik.dev';
const _publicKey = String.fromEnvironment('UBIQUE_MANIFEST_PUBLIC_KEY');
const _aesKey = String.fromEnvironment('UBIQUE_MANIFEST_AES_KEY');
const _cache = 'control.manifest';
const _nextFetch = 'control.nextFetch';
const _consent = 'control.telemetryConsent';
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
    : title = json['title'] as String,
      message = json['message'] as String,
      expires = DateTime.parse(json['endsAt'] as String);

  final String title;
  final String message;
  final DateTime expires;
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
      sampleRate = (_map(json['monitoring'])['sampleRate'] as num).toDouble(),
      support = _map(
        json['supportLinks'],
      ).map((key, value) => MapEntry(key, controlHttps(value as String)!)) {
    if (json['schemaVersion'] != 1 ||
        revision < 1 ||
        ads.length != AdPlacement.values.length ||
        campaigns.length > 24 ||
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
  final Map<String, Uri> support;
}

class _ControlHttp extends HttpOverrides {}

class ControlPlane extends ChangeNotifier {
  final _random = Random.secure();
  final _events = <Map<String, String>>[];
  final _crashes = <String>{};
  SharedPreferences? _preferences;
  ControlManifest? _manifest;
  bool _started = false;
  bool _sessionReported = false;
  bool _sending = false;
  Timer? _refreshTimer;
  Timer? _eventsTimer;
  Timer? _campaignTimer;
  String _version = '';
  late final double _sample = _random.nextDouble();

  ControlManifest? get manifest => _manifest;
  bool get consent => _preferences?.getBool(_consent) ?? false;
  bool get _enabled => _publicKey.isNotEmpty && _aesKey.isNotEmpty;
  bool get _canSend =>
      consent &&
      _manifest?.monitoring == true &&
      _sample < _manifest!.sampleRate;

  Future<void> start(String version) async {
    if (_started ||
        !_enabled ||
        !(Platform.isAndroid ||
            Platform.isLinux ||
            Platform.isWindows ||
            Platform.isMacOS))
      return;
    _started = true;
    _version = version;
    try {
      final preferences = _preferences = await SharedPreferences.getInstance();
      final cached = preferences.getString(_cache);
      if (cached != null) {
        try {
          _manifest = await _decode(cached);
        } on Object {
          await preferences.remove(_cache);
          await preferences.remove(_nextFetch);
        }
      }
      _scheduleCampaigns();
      notifyListeners();
      _session();
      _eventsTimer = Timer.periodic(
        const Duration(minutes: 5),
        (_) => unawaited(_flush()),
      );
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
    if (preferences == null) return;
    var delay = Duration(minutes: 25 + _random.nextInt(11));
    try {
      final response = await _request('/manifest.json');
      final next = await _decode(response);
      final previous = _manifest;
      if (previous != null &&
          (next.revision < previous.revision ||
              (next.revision == previous.revision &&
                  next.publishedAt != previous.publishedAt))) {
        throw const FormatException('Stale manifest');
      }
      await preferences.setString(_cache, response);
      if (previous?.revision != next.revision) {
        _manifest = next;
        _scheduleCampaigns();
        if (!_canSend) _events.clear();
        notifyListeners();
        _session();
      }
      delay = Duration(minutes: 270 + _random.nextInt(181));
    } on Object {
      // Retain the last verified configuration until a fresh request succeeds.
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

  Future<String> _request(String path, {Map<String, Object?>? data}) async {
    final client = _ControlHttp().createHttpClient(null)
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse('$_baseUrl$path');
      final request = await client
          .openUrl(data == null ? 'GET' : 'POST', uri)
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      if (data != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(data));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw const HttpException('Control request failed');
      }
      return await (() async {
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          if (bytes.length + chunk.length > _maxEnvelope)
            throw const FormatException('Oversized response');
          bytes.add(chunk);
        }
        return utf8.decode(bytes.takeBytes());
      })().timeout(const Duration(seconds: 8));
    } finally {
      client.close(force: true);
    }
  }

  Future<void> setConsent(bool value) async {
    await _preferences?.setBool(_consent, value);
    if (!value) {
      _events.clear();
      _crashes.clear();
    }
    notifyListeners();
    _session();
  }

  void _session() {
    if (!_sessionReported && _canSend) {
      _sessionReported = true;
      _add({'name': 'session'});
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

  void _add(Map<String, String> event) {
    if (_canSend && _events.length < 20) _events.add(event);
  }

  Future<void> _flush() async {
    if (_sending || !_canSend || _events.isEmpty) return;
    _sending = true;
    final events = List<Map<String, String>>.of(_events);
    _events.clear();
    final batch = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    try {
      await _request(
        '/api/events',
        data: {
          'consent': true,
          'batch': batch,
          'version': _version,
          'platform': Platform.operatingSystem,
          'events': events,
        },
      );
    } on Object {
      // Metrics are best effort and must never hold up the app.
    } finally {
      _sending = false;
    }
  }

  Future<bool> feedback(String text) async {
    if (_manifest?.feedback != true) return false;
    try {
      await _request(
        '/api/feedback',
        data: {
          'platform': Platform.operatingSystem,
          'version': _version,
          'message': text.trim(),
        },
      );
      return true;
    } on Object {
      return false;
    }
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _eventsTimer?.cancel();
    _campaignTimer?.cancel();
    super.dispose();
  }
}

final control = ControlPlane();
