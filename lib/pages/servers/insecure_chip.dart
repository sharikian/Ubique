import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:onexray/l10n/localizations/app_localizations.dart';
import 'package:onexray/pages/theme/color.dart';
import 'package:onexray/pages/theme/font.dart';
import 'package:onexray/service/servers/outbound/map.dart';

/// Reads the same encoded outbound stored in the database and import preview.
bool hasInsecureTls(String? data) {
  if (data == null || data.isEmpty) return false;
  try {
    final outbound = decodeSingleOutbound(utf8.decode(base64Decode(data)));
    final stream = outbound['streamSettings'];
    if (stream is! Map || stream['security'] != 'tls') return false;
    final tls = stream['tlsSettings'];
    return tls is Map && tls['allowInsecure'] == true;
  } catch (_) {
    return false;
  }
}

class InsecureTlsChip extends StatelessWidget {
  const InsecureTlsChip({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = ColorManager.palette(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: palette.destructiveSurface,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        AppLocalizations.of(context)!.insecureTlsChip,
        style: AppTypography.metadata.copyWith(color: palette.destructive),
      ),
    );
  }
}
