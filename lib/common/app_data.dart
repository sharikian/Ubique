import 'dart:io';

import 'package:ubique/common/common.dart';
import 'package:ubique/database/database.dart';
import 'package:ubique/enum/enum.dart';

Future<void> clearAppData() async {
  await preferences.clearPreferences();
  try {
    await database.close();
  } catch (error) {
    // Drift rethrows a failed open from close; that file still has to go.
    commonPrint.log(
      'close database failed: $error',
      logLevel: LogLevel.warning,
    );
  }
  final databasePath = await appPath.databasePath;
  await File(databasePath).safeDelete(recursive: true);
  await File('$databasePath-wal').safeDelete(recursive: true);
  await File('$databasePath-shm').safeDelete(recursive: true);
  await Directory(await appPath.profilesPath).safeDelete(recursive: true);
}
