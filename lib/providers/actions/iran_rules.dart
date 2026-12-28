import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:yaml/yaml.dart';

class IranRulesCache {
  IranRulesCache(this.directory, {required this.onChanged});

  // This is the pool profile's confined rule-provider directory.
  final String directory;
  final void Function() onChanged;
  static const _interval = Duration(hours: 24);
  static const _retry = Duration(minutes: 15);
  static const _maxBytes = 4 * 1024 * 1024;
  final _domains = _IranRuleSet('ir-lite', 'domain', 'ubique-iran-domains');
  final _ips = _IranRuleSet('ircidr', 'ipcidr', 'ubique-iran-ips');
  Future<void>? _loading;
  bool _refreshing = false;
  bool _disposed = false;
  Timer? _timer;
  HttpClient? _client;

  Future<void> prepare() async {
    await (_loading ??= _load());
    if (!_disposed) _schedule();
  }

  Map<String, Map<String, Object>> get providers => {
    if (_domains.available) _domains.id: _provider(_domains),
    if (_ips.available) _ips.id: _provider(_ips),
  };

  static const directSuffixes = [
    'DOMAIN-SUFFIX,ir,DIRECT',
    'DOMAIN-SUFFIX,xn--mgba3a4f16a,DIRECT',
  ];

  List<String> get rules => [
    ...directSuffixes,
    if (_domains.available) 'RULE-SET,${_domains.id},DIRECT',
    if (_ips.available) 'RULE-SET,${_ips.id},DIRECT',
  ];

  File _file(_IranRuleSet set) => File(
    path.join(
      directory,
      md5.convert(utf8.encode('rule-providers/${set.id}')).toString(),
    ),
  );

  File _metadata(_IranRuleSet set) => File('${_file(set).path}.metadata');

  Map<String, Object> _provider(_IranRuleSet set) => {
    'type': 'file',
    'behavior': set.behavior,
    'format': 'yaml',
    'path': _file(set).path,
  };

  Future<void> _load() async {
    for (final set in [_domains, _ips]) {
      try {
        final bytes = await _file(set).readAsBytes();
        if (bytes.length > _maxBytes) continue;
        await Isolate.run(() => _validatePayload(bytes, set.behavior));
        set.available = true;
        final data = jsonDecode(await _metadata(set).readAsString());
        if (data is! Map) continue;
        set.etag = data['etag'] is String ? data['etag'] as String : null;
        set.checked = DateTime.tryParse(data['checked']?.toString() ?? '');
      } on Exception {
        continue;
      }
    }
  }

  void _schedule() {
    if (_disposed || _refreshing) return;
    _timer?.cancel();
    final now = DateTime.now();
    final next = [_domains, _ips]
        .map((set) {
          final checked = set.checked;
          if (checked == null || checked.isAfter(now)) return Duration.zero;
          final remaining = _interval - now.difference(checked);
          return remaining.isNegative ? Duration.zero : remaining;
        })
        .reduce((a, b) => a < b ? a : b);
    _timer = Timer(next, _refresh);
  }

  Future<void> _refresh() async {
    if (_disposed || _refreshing) return;
    _refreshing = true;
    var failed = false;
    var changed = false;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    _client = client;
    try {
      for (final set in [_domains, _ips]) {
        if (_disposed) break;
        final checked = set.checked;
        if (checked != null &&
            !checked.isAfter(DateTime.now()) &&
            DateTime.now().difference(checked) < _interval)
          continue;
        try {
          final request = await client
              .getUrl(
                Uri.https(
                  'raw.githubusercontent.com',
                  '/Chocolate4U/Iran-clash-rules/release/${set.name}.yaml',
                ),
              )
              .timeout(const Duration(seconds: 15));
          if (set.etag != null && set.available)
            request.headers.set('If-None-Match', set.etag!);
          final response = await request.close().timeout(
            const Duration(seconds: 15),
          );
          var etag = set.etag;
          if (response.statusCode == HttpStatus.notModified && set.available) {
            await response.drain<void>();
          } else if (response.statusCode == HttpStatus.ok) {
            if (response.contentLength > _maxBytes)
              throw const FormatException();
            final bytes = <int>[];
            await for (final chunk in response.timeout(
              const Duration(seconds: 15),
            )) {
              bytes.addAll(chunk);
              if (bytes.length > _maxBytes) throw const FormatException();
            }
            await Isolate.run(() => _validatePayload(bytes, set.behavior));
            if (_disposed) break;
            final file = _file(set);
            final previous = set.available ? await file.readAsBytes() : <int>[];
            final differs = !_same(previous, bytes);
            if (differs) {
              await Directory(directory).create(recursive: true);
              final temporary = File('${file.path}.tmp');
              await temporary.writeAsBytes(bytes, flush: true);
              if (_disposed) break;
              await temporary.rename(file.path);
              set.available = true;
              changed = true;
            }
            etag = response.headers.value('etag');
          } else {
            await response.drain<void>();
            throw const HttpException('Iran rule refresh failed');
          }
          if (_disposed) break;
          final checkedAt = DateTime.now();
          await Directory(directory).create(recursive: true);
          final metadata = _metadata(set);
          final temporary = File('${metadata.path}.tmp');
          await temporary.writeAsString(
            jsonEncode({'etag': etag, 'checked': checkedAt.toIso8601String()}),
            flush: true,
          );
          if (_disposed) break;
          await temporary.rename(metadata.path);
          set.etag = etag;
          set.checked = checkedAt;
        } on Exception {
          failed = true;
        }
      }
    } finally {
      client.close(force: true);
      _client = null;
      _refreshing = false;
      if (!_disposed) {
        if (changed) onChanged();
        if (failed) {
          _timer = Timer(_retry, _refresh);
        } else {
          _schedule();
        }
      }
    }
  }

  bool _same(List<int> first, List<int> second) {
    if (first.length != second.length) return false;
    for (var i = 0; i < first.length; i++) {
      if (first[i] != second[i]) return false;
    }
    return true;
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _client?.close(force: true);
  }
}

class _IranRuleSet {
  _IranRuleSet(this.name, this.behavior, this.id);
  final String name;
  final String behavior;
  final String id;
  bool available = false;
  String? etag;
  DateTime? checked;
}

void _validatePayload(List<int> bytes, String behavior) {
  final raw = loadYaml(utf8.decode(bytes));
  if (raw is! Map || raw['payload'] is! List) throw const FormatException();
  final items = raw['payload'] as List;
  if (items.isEmpty) throw const FormatException();
  final domain = RegExp(r'^(?:\+\.)?[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)*$');
  for (final value in items) {
    if (value is! String) throw const FormatException();
    if (behavior == 'domain') {
      if (!domain.hasMatch(value)) throw const FormatException();
    } else {
      final parts = value.split('/');
      if (parts.length != 2) throw const FormatException();
      final address = InternetAddress.tryParse(parts[0]);
      final prefix = int.tryParse(parts[1]);
      if (address == null ||
          prefix == null ||
          prefix < 0 ||
          prefix > (address.type == InternetAddressType.IPv4 ? 32 : 128))
        throw const FormatException();
    }
  }
}
