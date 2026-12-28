import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:dio/dio.dart' show CancelToken, DioException;
import 'package:ubique/common/app_data.dart';
import 'package:ubique/common/boot_guard.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/common/macos_update.dart';
import 'package:ubique/common/mitm_module.dart';
import 'package:ubique/common/release_asset.dart';
import 'package:ubique/common/route_report.dart';
import 'package:ubique/core/core.dart';
import 'package:ubique/database/database.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/plugins/app.dart';
import 'package:ubique/plugins/service.dart';
import 'package:ubique/providers/actions/system_exit.dart';
import 'package:ubique/providers/actions/iran_rules.dart';
import 'package:ubique/providers/actions/auto_quality_policy.dart';
import 'package:ubique/providers/mitm.dart';
import 'package:ubique/providers/auto_switches.dart' show autoSwitchPausedProvider;
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart' show compute, listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' show basename, basenameWithoutExtension, join;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'actions/common.dart';
part 'actions/setup.dart';
part 'actions/backup.dart';
part 'actions/core.dart';
part 'actions/system.dart';
part 'actions/store.dart';
part 'actions/theme.dart';
part 'actions/proxies.dart';
part 'actions/profiles.dart';
part 'actions/config_pool.dart';
part 'actions/config_health.dart';
part 'actions/scripts.dart';
part 'actions/mitm_modules.dart';
part 'actions/clash_providers.dart';
part 'actions/icon_sets.dart';
part 'actions/geo_resource.dart';
part 'actions/resources.dart';
part 'actions/updating.dart';
part 'generated/action.g.dart';

typedef NpvImportItem = ({
  String name,
  String detail,
  List<Map<String, dynamic>> proxies,
});

typedef NpvImportResult = ({List<NpvImportItem> items, int skippedCount});
