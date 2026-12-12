import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/widgets/widgets.dart';

String lanEndpoint(String ip, int port) =>
    ip.contains(':') ? '[$ip]:$port' : '$ip:$port';

Future<void> changeLanAccess(
  BuildContext context,
  WidgetRef ref,
  bool enabled,
) async {
  final settings = ref.read(patchClashConfigProvider);
  if (settings.allowLan == enabled) return;
  ref
      .read(patchClashConfigProvider.notifier)
      .update((state) => state.copyWith(allowLan: enabled));
  if (!enabled) return;

  final ip = await _localAddress();
  if (!context.mounted) return;
  final current = ref.read(patchClashConfigProvider);
  if (!current.allowLan) return;
  final l10n = context.appLocalizations;
  final address = ip.isEmpty ? null : lanEndpoint(ip, current.mixedPort);
  final copied = await dialogs.showCommonDialog<bool>(
    context: context,
    child: Builder(
      builder: (context) => AlertDialog(
        title: l10n.allowLan,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.close),
          ),
          if (address != null)
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.copy),
            ),
        ],
        child: address == null
            ? Text('${l10n.noNetwork}\n${l10n.portValue(current.mixedPort)}')
            : Text(address, textDirection: TextDirection.ltr),
      ),
    ),
  );
  if (copied != true || address == null) return;
  await dialogs.copy(address);
}

Future<String> _localAddress() async {
  try {
    return await getLocalIpAddress() ?? '';
  } on Exception {
    return '';
  }
}
