import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/providers/config_pool.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/widgets/widgets.dart';

Future<bool> importManagedSelection(
  ProfilesAction action,
  Set<String> selected,
) async {
  var imported = false;
  for (final source in control.availableManagedSubscriptions) {
    if (!control.managedConsent) return false;
    if (!selected.contains(source.id)) continue;
    final added = await globalState.safeRun(() async {
      await action.activateManagedSource(source);
      return true;
    });
    if (added == true) imported = true;
  }
  return imported && control.managedConsent;
}

Future<void> _waitForInitialManifest() async {
  if (control.manifest != null || !control.refreshing) return;
  final ready = Completer<void>();
  void check() {
    if (!ready.isCompleted &&
        (control.manifest != null || !control.refreshing)) {
      ready.complete();
    }
  }

  control.addListener(check);
  try {
    await ready.future.timeout(const Duration(seconds: 6), onTimeout: () {});
  } finally {
    control.removeListener(check);
  }
}

Future<bool> prepareDashboardStart(BuildContext context, WidgetRef ref) async {
  bool idle() =>
      context.mounted &&
      !ref.read(isStartProvider) &&
      !ref.read(configConnectingProvider);
  final action = ref.read(profilesActionProvider.notifier);
  await ref.read(configSelectionProvider.notifier).ensureLoaded();
  if (!idle()) return false;
  bool hasSources() {
    final poolId = ref.read(configSelectionProvider).poolId;
    final profiles = ref.read(profilesProvider);
    if (profiles.isEmpty) return false;
    final managed = control.knownManagedProfileIds;
    if (profiles.any((p) => p.id != poolId && !managed.contains(p.id))) {
      return true;
    }
    return control.managedConsent &&
        control.availableManagedSubscriptions.any((source) {
          final id = control.managedProfileId(source.id);
          return id != null && profiles.any((profile) => profile.id == id);
        });
  }

  if (hasSources()) return true;
  if (control.managedConsent) await _waitForInitialManifest();
  if (!context.mounted || !idle()) return false;
  if (hasSources()) return true;
  final unavailable = context.appLocalizations.noConfigsAvailable;
  final sources = control.managedConsent
      ? control.availableManagedSubscriptions
      : const <ManagedSubscription>[];
  if (sources.isEmpty) {
    dialogs.showBanner(unavailable);
    return false;
  }
  final selected = await dialogs.showCommonDialog<Set<String>>(
    context: context,
    child: ConnectManagedDialog(sources: sources, starting: true),
  );
  if (selected == null || selected.isEmpty || !idle()) return false;
  if (!await importManagedSelection(action, selected) || !idle()) return false;
  await action.setConfigMode(false);
  if (!idle()) return false;
  if (!await action.selectConfigPool()) {
    if (idle()) dialogs.showBanner(unavailable);
    return false;
  }
  return idle();
}

class ConnectManagedDialog extends StatefulWidget {
  const ConnectManagedDialog({
    super.key,
    required this.sources,
    this.starting = false,
  });

  final bool starting;

  final List<ManagedSubscription> sources;

  @override
  State<ConnectManagedDialog> createState() => _ConnectManagedDialogState();
}

class _ConnectManagedDialogState extends State<ConnectManagedDialog> {
  late final _selected = widget.sources.map((source) => source.id).toSet();

  void _toggle(String id) {
    setState(() {
      if (!_selected.add(id)) _selected.remove(id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    return AlertDialog(
      title: widget.starting
          ? l10n.startManagedPrompt
          : l10n.connectManagedConfigs,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(_selected.toSet()),
          child: Text(widget.starting ? l10n.continueAction : l10n.add),
        ),
      ],
      child: SizedBox(
        width: 380,
        height: math.min(300.0, widget.sources.length * 64.0),
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: widget.sources.length,
          itemBuilder: (_, index) {
            final source = widget.sources[index];
            return DecorationListItem(
              onPressed: () => _toggle(source.id),
              title: Text(
                source.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                source.url.host,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Checkbox(
                value: _selected.contains(source.id),
                onChanged: (_) => _toggle(source.id),
              ),
            );
          },
        ),
      ),
    );
  }
}
