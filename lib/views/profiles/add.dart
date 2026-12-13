import 'dart:async';

import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/features/form/form.dart';
import 'package:ubique/models/profile.dart' show ProfilesExt;
import 'package:ubique/pages/scan.dart';
import 'package:ubique/plugins/app.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/views/profiles/custom/custom.dart';
import 'package:ubique/views/profiles/import_file.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The ways to add a profile, in a menu out of the control [builder] makes.
class AddProfileMenu extends ConsumerWidget {
  const AddProfileMenu({super.key, required this.builder});

  final Widget Function(PopupOpen open) builder;

  Future<void> _handleAddProfileFormFile(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final file = await picker.pickerFile();
    if (file == null || !context.mounted) return;
    try {
      final bytes = await file.readBytes();
      if (context.mounted) {
        await importProfileFileBytes(
          context,
          ref,
          fileName: file.name,
          bytes: bytes,
        );
      }
    } on Exception {
      if (context.mounted) {
        await dialogs.showMessage(
          context: context,
          message: TextSpan(text: context.appLocalizations.importConfigInvalid),
        );
      }
    }
  }

  Future<void> _toScan(BuildContext context, WidgetRef ref) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    if (system.isDesktop) {
      unawaited(profilesAction.addProfileFormQrCode());
      return;
    }
    final url = await BaseNavigator.push(context, const ScanPage());
    if (url == null) {
      return;
    }
    if (context.mounted) {
      await whenRouteUncovered(context);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(profilesAction.addProfileFromLink(url));
    });
  }

  Future<void> _toAdd(BuildContext context, WidgetRef ref) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    final appLocalizations = context.appLocalizations;
    final res = await showNamedUrlsForm(
      context,
      title: appLocalizations.importFromLink,
      urlLabel: appLocalizations.link,
      batchTip: appLocalizations.batchLinkInputTip,
      urlValidator: (value) {
        if (value == null || value.isEmpty) {
          return appLocalizations.emptyTip(appLocalizations.link);
        }
        if (!value.isUrl && !value.isShareLink) {
          return appLocalizations.invalidLinkTip;
        }
        return null;
      },
      existingUrls: {
        for (final profile in ref.read(profilesProvider))
          if (profile.url.isNotEmpty) profile.url,
      },
      withAgeSecretKey: true,
    );
    switch (res) {
      case null:
        return;
      case [final single]:
        unawaited(
          profilesAction.addProfileFromLink(
            single.url,
            label: single.label,
            ageSecretKey: single.ageSecretKey,
          ),
        );
      default:
        unawaited(
          profilesAction.addProfilesFromLinks([
            for (final item in res) item.url,
          ]),
        );
    }
  }

  Future<void> _toSendFromPhone(WidgetRef ref) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    if (!(await app?.requestLocalNetworkPermission() ?? true)) {
      final appLocalizations = currentAppLocalizations;
      final res = await dialogs.showMessage(
        message: TextSpan(text: appLocalizations.sendFromPhonePermissionDenied),
        confirmText: appLocalizations.settings,
      );
      if (res == true) {
        await app?.openAppSettings();
      }
      return;
    }
    final link = await dialogs.showCommonDialog<String>(
      child: const _SendFromPhoneDialog(),
    );
    if (link == null) {
      return;
    }
    final appLocalizations = currentAppLocalizations;
    final confirmed = await dialogs.showMessage(
      title: appLocalizations.sendFromPhoneConfirmTitle,
      message: TextSpan(text: link),
      confirmText: appLocalizations.import,
    );
    if (confirmed == true) {
      unawaited(profilesAction.addProfileFromLink(link));
    }
  }

  Future<void> _addManagedSubscription(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final sources = control.availableManagedSubscriptions;
    if (sources.isEmpty) {
      dialogs.showBanner(
        Localizations.localeOf(context).languageCode == 'fa'
            ? 'Subscription مدیریتی فعالی در دسترس نیست.'
            : 'No managed subscriptions are available.',
      );
      return;
    }
    final source = await dialogs.showCommonDialog<ManagedSubscription>(
      child: _ManagedSubscriptionPicker(sources: sources),
    );
    if (source == null || !context.mounted) return;
    final profiles = ref.read(profilesProvider);
    final mappedId = control.managedProfileId(source.id);
    final mapped = mappedId == null ? null : profiles.getProfile(mappedId);
    if (mapped != null) {
      try {
        await ref.read(profilesActionProvider.notifier).updateProfile(
          mapped.copyWith(url: source.url.toString(), label: source.name),
        );
        dialogs.showBanner(
          Localizations.localeOf(context).languageCode == 'fa'
              ? 'Subscription به‌روز شد.'
              : 'Subscription updated.',
        );
      } on Object {
        ref.read(profilesProvider.notifier).put(mapped);
        dialogs.showBanner(
          Localizations.localeOf(context).languageCode == 'fa'
              ? 'به‌روزرسانی Subscription انجام نشد؛ نسخهٔ قبلی حفظ شد.'
              : 'Subscription update failed; the previous profile was kept.',
          level: BannerLevel.error,
        );
      }
      return;
    }
    final oldIds = profiles.map((profile) => profile.id).toSet();
    try {
      await ref.read(profilesActionProvider.notifier).addProfileFromLink(
        source.url.toString(),
        label: source.name,
      );
      final added = ref.read(profilesProvider).where(
        (profile) =>
            !oldIds.contains(profile.id) &&
            profile.url == source.url.toString(),
      ).firstOrNull;
      if (added != null) await control.setManagedProfileId(source.id, added.id);
    } on Object {
      dialogs.showBanner(
        Localizations.localeOf(context).languageCode == 'fa'
            ? 'افزودن Subscription انجام نشد.'
            : 'Subscription could not be added.',
        level: BannerLevel.error,
      );
    }
  }

  void _toAddCustom(BuildContext context, WidgetRef ref) {
    final profileId = ref
        .read(profilesActionProvider.notifier)
        .addCustomProfile(context.appLocalizations.unnamed);
    unawaited(
      BaseNavigator.push(
        context,
        CustomProfileView(profileId: profileId, isNew: true),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    return PopupAnchor(
      targetBuilder: builder,
      popupBuilder: (_) => PopupMenu(
        items: [
          PopupMenuItem(
            glyph: AppGlyphs.paste,
            label: appLocalizations.clipboardImport,
            onPressed: () => unawaited(importClipboardProfiles(context, ref)),
          ),
          PopupMenuItem(
            glyph: AppGlyphs.qrCode,
            label: appLocalizations.qrcode,
            onPressed: () => _toScan(context, ref),
          ),
          PopupMenuItem(
            glyph: AppGlyphs.importFile,
            label: appLocalizations.file,
            onPressed: () => _handleAddProfileFormFile(context, ref),
          ),
          PopupMenuItem(
            glyph: AppGlyphs.cloudDownload,
            label: appLocalizations.link,
            onPressed: () => _toAdd(context, ref),
          ),
          if (!system.isDesktop &&
              control.availableManagedSubscriptions.isNotEmpty)
            PopupMenuItem(
              glyph: AppGlyphs.cloudDownload,
              label: Localizations.localeOf(context).languageCode == 'fa'
                  ? 'Subscriptionهای مدیریتی'
                  : 'Managed subscriptions',
              onPressed: () => unawaited(_addManagedSubscription(context, ref)),
            ),
          if (system.isTV)
            PopupMenuItem(
              glyph: AppGlyphs.devices,
              label: appLocalizations.sendFromPhone,
              onPressed: () => _toSendFromPhone(ref),
            ),
          PopupMenuItem(
            section: const PopupMenuSection(),
            glyph: AppGlyphs.customize,
            label: appLocalizations.customProfile,
            onPressed: () => _toAddCustom(context, ref),
          ),
        ],
      ),
    );
  }
}

class _ManagedSubscriptionPicker extends StatelessWidget {
  const _ManagedSubscriptionPicker({required this.sources});

  final List<ManagedSubscription> sources;

  @override
  Widget build(BuildContext context) {
    final persian = Localizations.localeOf(context).languageCode == 'fa';
    return AlertDialog(
      title: persian ? 'Managed Subscription' : 'Managed subscriptions',
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final source in sources)
                SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: () => Navigator.of(context).pop(source),
                    child: Text(
                      '${source.name} · ${source.mode == 'automatic' ? 'Automatic' : 'Optional'}',
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(persian ? 'بستن' : 'Close'),
        ),
      ],
    );
  }
}

class _SendFromPhoneDialog extends StatefulWidget {
  const _SendFromPhoneDialog();

  @override
  State<_SendFromPhoneDialog> createState() => _SendFromPhoneDialogState();
}

class _SendFromPhoneDialogState extends State<_SendFromPhoneDialog> {
  LinkReceiver? _receiver;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    final appLocalizations = currentAppLocalizations;
    final receiver = await LinkReceiver.start((
      title: appLocalizations.sendFromPhonePageTitle,
      hint: appLocalizations.sendFromPhonePageHint,
      send: appLocalizations.send,
      sent: appLocalizations.sendFromPhonePageSent,
      invalid: appLocalizations.invalidLinkTip,
    )).catchError((Object _) => null);
    if (!mounted) {
      unawaited(receiver?.close());
      return;
    }
    setState(() {
      _receiver = receiver;
      _failed = receiver == null;
    });
    final link = await receiver?.link;
    if (link != null && mounted) {
      Navigator.of(context).pop(link);
    }
  }

  @override
  void dispose() {
    unawaited(_receiver?.close());
    super.dispose();
  }

  Widget _buildContent(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    if (_failed) {
      return Text(
        appLocalizations.sendFromPhoneNoNetwork,
        textAlign: TextAlign.center,
      );
    }
    final address = _receiver?.address.toString();
    if (address == null) {
      return const SizedBox.square(
        dimension: 96,
        child: Center(child: ActivityIndicator()),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 16,
      children: [
        QrCodeView(data: address, size: 200),
        SelectableText(address, textAlign: TextAlign.center),
        Text(appLocalizations.sendFromPhoneTip, textAlign: TextAlign.center),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: context.appLocalizations.sendFromPhone,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.appLocalizations.cancel),
        ),
      ],
      child: _buildContent(context),
    );
  }
}
