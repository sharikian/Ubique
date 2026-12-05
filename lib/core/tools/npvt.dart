import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

typedef NpvtPreview = ({
  List<Map<String, dynamic>> outbounds,
  int profileCount,
  bool restrictionsIgnored,
  bool legacyTls,
});

class NpvsUnsupportedException extends FormatException {
  const NpvsUnsupportedException()
    : super('NPVS files are not supported by this importer yet');
}

/// Local transport for the packaged decoder. Its stdout contains credentials.
abstract final class NpvtDecoder {
  static bool isNpvFile(String name) => const {
    '.npv',
    '.npvt',
    '.npvs',
  }.contains(p.extension(name).toLowerCase());
  static const _maxBytes = 16 * 1024 * 1024;
  static const _deadline = Duration(seconds: 45);

  static bool get supported => Platform.isLinux || Platform.isWindows;

  static File? fileFromOpenArgument(String argument) {
    if (!supported) return null;
    var path = argument;
    if (argument.toLowerCase().startsWith('file:')) {
      final uri = Uri.tryParse(argument);
      if (uri == null ||
          uri.host.isNotEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasPort ||
          uri.hasQuery ||
          uri.hasFragment) {
        return null;
      }
      try {
        path = uri.toFilePath();
      } on UnsupportedError {
        return null;
      } on FormatException {
        return null;
      }
    }
    final absolute = Platform.isWindows
        ? RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)
        : p.isAbsolute(path);
    if (!absolute || path.contains('\x00') || !isNpvFile(path)) {
      return null;
    }
    return File(path);
  }

  static Future<NpvtPreview> preview(File file) async {
    final helper = File(
      p.join(
        p.dirname(Platform.resolvedExecutable),
        Platform.isWindows ? 'npv-closed-import.exe' : 'npv-closed-import',
      ),
    );
    if (!supported || !await helper.exists()) {
      throw const FormatException('The NPVT importer is unavailable');
    }

    Process? process;
    try {
      if (await FileSystemEntity.type(file.path) != FileSystemEntityType.file) {
        throw const FormatException('Invalid NPVT file');
      }
      final source = await file.open();
      final List<int> input;
      try {
        input = await source.read(_maxBytes + 1);
      } finally {
        await source.close();
      }
      if (input.length > _maxBytes) {
        throw const FormatException('Invalid NPVT file size');
      }

      final child = process = await Process.start(helper.path, [
        'onexray-preview',
      ]);
      child.stdin.add(input);
      final results = await Future.wait<Object?>([
        _readResponse(child.stdout),
        child.stderr.drain<void>().then((_) => null),
        child.stdin.close(),
        child.exitCode,
      ], eagerError: true).timeout(_deadline);
      if (results[3] != 0) {
        if (input.length >= 4 &&
            input[0] == 0x4e &&
            input[1] == 0x50 &&
            input[2] == 0x56 &&
            input[3] == 0x53) {
          throw const NpvsUnsupportedException();
        }
        throw const FormatException(
          'The selected NPVT file could not be decoded',
        );
      }
      final response = jsonDecode(utf8.decode(results[0] as List<int>));
      if (response
          case {
            'version': 1,
            'profile_count': int count,
            'restrictions_ignored': bool restricted,
            'legacy_tls': bool legacyTls,
            'outbounds': List<dynamic> outbounds,
          }
          when count >= outbounds.length &&
              outbounds.every((outbound) => outbound is Map<String, dynamic>)) {
        return (
          outbounds: outbounds.cast<Map<String, dynamic>>(),
          profileCount: count,
          restrictionsIgnored: restricted,
          legacyTls: legacyTls,
        );
      }
    } on NpvsUnsupportedException {
      rethrow;
    } on Exception {
      // Process and JSON exceptions may contain a private path or decoded data.
      process?.kill();
    }
    throw const FormatException('The selected NPVT file could not be decoded');
  }

  static Future<List<int>> _readResponse(Stream<List<int>> stream) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (bytes.length + chunk.length > _maxBytes) {
        throw const FormatException('Invalid NPVT decoder response size');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }
}
