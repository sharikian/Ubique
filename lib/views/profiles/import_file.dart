import 'dart:convert';
import 'dart:math' as math;

import 'package:ubique/common/common.dart';
import 'package:ubique/core/method.dart';
import 'package:ubique/providers/action.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const npvFileExtensions = ['npvt', 'npvs'];

Future<void> importProfileFileBytes(
  BuildContext context,
  WidgetRef ref, {
  required String fileName,
  required List<int> bytes,
}) async {
  final extension = fileName.split('.').last.toLowerCase();
  final action = ref.read(profilesActionProvider.notifier);
  if (!npvFileExtensions.contains(extension)) {
    try {
      await action.addProfileFromFile(fileName: fileName, bytes: bytes);
    } on Exception {
      if (context.mounted) {
        await dialogs.showMessage(
          context: context,
          message: TextSpan(text: context.appLocalizations.importConfigInvalid),
        );
      }
    }
    return;
  }

  final appLocalizations = context.appLocalizations;
  var password = '';
  NpvImportResult decoded;
  while (true) {
    try {
      decoded = await action.decodeNpvFile(
        bytes: bytes,
        extension: '.$extension',
        password: password,
      );
      break;
    } on CoreMethodException catch (error) {
      if (error.code != 'npv_password_required' &&
          error.code != 'npv_invalid_password') {
        await dialogs.showMessage(
          context: context,
          message: TextSpan(
            text: error.code == 'npv_no_profiles'
                ? appLocalizations.npvImportNoProfiles
                : appLocalizations.importConfigInvalid,
          ),
        );
        return;
      }
      if (error.code == 'npv_invalid_password') {
        await dialogs.showMessage(
          context: context,
          message: TextSpan(text: appLocalizations.npvImportInvalidPassword),
        );
      }
      final entered = await dialogs.showPasswordInput(
        title: appLocalizations.password,
      );
      if (entered == null || entered.isEmpty) return;
      password = entered;
    }
  }

  if (!context.mounted) return;
  await showImportableProfiles(
    context,
    ref,
    fileName: fileName,
    result: decoded,
  );
}

Future<void> importClipboardProfiles(
  BuildContext context,
  WidgetRef ref,
) async {
  final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
  if (text == null || text.isEmpty || !context.mounted) return;
  final action = ref.read(profilesActionProvider.notifier);
  final links = shareLinksFromClipboard(text);
  if (links.length == 1) {
    await action.addProfileFromLink(links.single);
    return;
  }
  if (links.isEmpty) {
    if (text.isUrl) {
      await action.addProfileFromLink(text);
    } else {
      await importProfileFileBytes(
        context,
        ref,
        fileName: 'clipboard.yaml',
        bytes: utf8.encode(text),
      );
    }
    return;
  }
  try {
    final result = await action.decodeClipboardLinks(links);
    if (!context.mounted) return;
    await showImportableProfiles(
      context,
      ref,
      fileName: context.appLocalizations.clipboardImport,
      result: result,
    );
  } on Exception {
    if (context.mounted) {
      await dialogs.showMessage(
        context: context,
        message: TextSpan(text: context.appLocalizations.importConfigInvalid),
      );
    }
  }
}

@visibleForTesting
List<String> shareLinksFromClipboard(String text) {
  return RegExp(
        '(?:${shareLinkSchemes.map(RegExp.escape).join('|')})://[^\\s"<>]+',
        caseSensitive: false,
      )
      .allMatches(text)
      .map((match) {
        return match.group(0)!.replaceFirst(RegExp(r'[,;.)\]}]+$'), '');
      })
      .where((link) => link.isNotEmpty)
      .toSet()
      .toList();
}

Future<void> showImportableProfiles(
  BuildContext context,
  WidgetRef ref, {
  required String fileName,
  required NpvImportResult result,
}) async {
  if (result.items.isEmpty) {
    await dialogs.showMessage(
      context: context,
      message: TextSpan(text: context.appLocalizations.npvImportNoProfiles),
    );
    return;
  }
  final selected = await dialogs.showCommonDialog<List<int>>(
    context: context,
    child: _NpvImportDialog(result: result),
  );
  if (selected == null || selected.isEmpty || !context.mounted) return;
  await ref
      .read(profilesActionProvider.notifier)
      .addNpvProfile(
        fileName: fileName,
        selected: [for (final index in selected) result.items[index]],
      );
}

class _NpvImportDialog extends StatefulWidget {
  const _NpvImportDialog({required this.result});

  final NpvImportResult result;

  @override
  State<_NpvImportDialog> createState() => _NpvImportDialogState();
}

class _NpvImportDialogState extends State<_NpvImportDialog> {
  late final _selected = Set<int>.of(
    List<int>.generate(widget.result.items.length, (index) => index),
  );

  void _toggle(int index) {
    setState(() {
      if (!_selected.add(index)) _selected.remove(index);
    });
  }

  void _toggleAll() {
    setState(() {
      if (_selected.length == widget.result.items.length) {
        _selected.clear();
      } else {
        _selected.addAll(
          List<int>.generate(widget.result.items.length, (index) => index),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final size = MediaQuery.sizeOf(context);
    return AlertDialog(
      title: appLocalizations.npvImportSelectProfiles,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(appLocalizations.cancel),
        ),
        TextButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(_selected.toList()..sort()),
          child: Text(appLocalizations.add),
        ),
      ],
      child: SizedBox(
        width: math.min(520.0, size.width - 40).toDouble(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            DecorationListItem(
              onPressed: _toggleAll,
              title: Text(appLocalizations.selectAll),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  Text('${_selected.length}/${widget.result.items.length}'),
                  Checkbox(
                    value: _selected.length == widget.result.items.length,
                    isCircle: true,
                    onChanged: (_) => _toggleAll(),
                  ),
                ],
              ),
            ),
            if (widget.result.skippedCount > 0)
              Row(
                spacing: 8,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GlyphIcon(
                    AppGlyphs.warning,
                    size: 18,
                    color: context.colorScheme.error,
                  ),
                  Expanded(
                    child: Text(
                      appLocalizations.npvImportSkippedProfiles(
                        widget.result.skippedCount,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            SizedBox(
              height: math.min(size.height * 0.48, 420.0).toDouble(),
              child: ListView.builder(
                itemCount: widget.result.items.length,
                itemBuilder: (context, index) {
                  final item = widget.result.items[index];
                  final selected = _selected.contains(index);
                  return DecorationListItem(
                    isSelected: selected,
                    onPressed: () => _toggle(index),
                    title: Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      item.detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Checkbox(
                      value: selected,
                      isCircle: true,
                      onChanged: (_) => _toggle(index),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
