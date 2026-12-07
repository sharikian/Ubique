import 'dart:io';

import 'package:rust_api/rust_api.dart' as rust_api;

import 'constant.dart';
import 'print.dart';

const protocolSchemes = ['clash', 'clashmeta', 'flclash'];
const profileMimeTypes = {
  'application/vnd.ubique.npvt': 'npvt',
  'application/vnd.ubique.npvs': 'npvs',
};

/// A user-level desktop entry that claims the schemes for the running binary,
/// so an AppImage or a development build is reachable without a packaged
/// .desktop file. Rewritten on every launch, like the Windows registry keys.
class LinuxProtocolRegistrationPlan {
  final List<String> schemes;
  final String executable;
  final String applicationsDir;
  final String dataDir;

  const LinuxProtocolRegistrationPlan({
    required this.schemes,
    required this.executable,
    required this.applicationsDir,
    required this.dataDir,
  });

  String get desktopId => 'ubique-file-handler.desktop';

  String get desktopPath => '$applicationsDir/$desktopId';

  String get mimeDatabaseDir => '$dataDir/mime';

  String get mimePackagePath => '$mimeDatabaseDir/packages/ubique.xml';

  List<String> get mimeTypes =>
      schemes.map((scheme) => 'x-scheme-handler/$scheme').toList() +
      profileMimeTypes.keys.toList();

  String get mimePackage => [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">',
    for (final entry in profileMimeTypes.entries) ...[
      '  <mime-type type="${entry.key}">',
      '    <comment>Ubique ${entry.value.toUpperCase()} profile</comment>',
      '    <glob pattern="*.${entry.value}"/>',
      '  </mime-type>',
    ],
    '</mime-info>',
    '',
  ].join('\n');

  String get exec => '"${_quoteExecArgument(executable)}" %u';

  String get desktopEntry => [
    '[Desktop Entry]',
    'Type=Application',
    'Name=$appName',
    'NoDisplay=true',
    'Exec=$exec',
    'MimeType=${mimeTypes.join(';')};',
    '',
  ].join('\n');

  List<String> get xdgMimeArguments => [
    'default',
    desktopId,
    ...schemes.map((scheme) => 'x-scheme-handler/$scheme'),
  ];

  static String _quoteExecArgument(String value) {
    return value
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll(r'$', r'\$')
        .replaceAll('`', r'\`')
        .replaceAll('%', '%%');
  }
}

class Protocol {
  static Protocol? _instance;

  Protocol._internal();

  factory Protocol() {
    _instance ??= Protocol._internal();
    return _instance!;
  }

  Future<void> registerWindows(List<String> schemes) async {
    for (final scheme in schemes) {
      final registered = await rust_api.registerUrlScheme(
        scheme: scheme,
        executable: Platform.resolvedExecutable,
      );
      if (!registered) {
        commonPrint.log('windows protocol registration failed: $scheme');
      }
    }
  }

  Future<void> registerLinux(List<String> schemes) async {
    final env = Platform.environment;
    final home = env['HOME'];
    if (home == null || home.isEmpty) {
      return;
    }
    final dataHome = env['XDG_DATA_HOME'];
    final dataDir =
        dataHome?.isNotEmpty == true ? dataHome! : '$home/.local/share';
    final plan = LinuxProtocolRegistrationPlan(
      schemes: schemes,
      executable: env['APPIMAGE'] ?? Platform.resolvedExecutable,
      applicationsDir: '$dataDir/applications',
      dataDir: dataDir,
    );
    try {
      final file = File(plan.desktopPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(plan.desktopEntry);
      final mimePackage = File(plan.mimePackagePath);
      await mimePackage.parent.create(recursive: true);
      await mimePackage.writeAsString(plan.mimePackage);
      await Process.run('update-mime-database', [plan.mimeDatabaseDir]);
      final result = await Process.run('xdg-mime', plan.xdgMimeArguments);
      if (result.exitCode != 0) {
        commonPrint.log('xdg-mime default failed: ${result.stderr}'.trim());
      }
    } catch (e) {
      commonPrint.log('linux protocol registration failed: $e');
    }
  }
}

final protocol = Protocol();
