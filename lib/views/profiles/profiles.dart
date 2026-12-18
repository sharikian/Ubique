import 'dart:async';
import 'dart:math' as math;

import 'package:ubique/common/common.dart';
import 'package:ubique/common/control_plane.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/providers/providers.dart';
import 'package:ubique/state.dart';
import 'package:ubique/ui/icons/icons.dart';
import 'package:ubique/views/profiles/custom/custom.dart';
import 'package:ubique/views/profiles/extend/extend.dart';
import 'package:ubique/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'add.dart';
import 'config_pool_view.dart';
import 'config_refresh_view.dart';
import 'edit.dart';
import 'preview.dart';

double get _profileItemHeight {
  final measure = globalState.measure;
  return listRowExtent(
    titleHeight: measure.textHeight(AppTextStyle.headline),
    subtitleHeight: measure.textHeight(AppTextStyle.footnote),
  );
}

class ProfilesView extends ConsumerStatefulWidget {
  const ProfilesView({super.key, this.picker = false});

  /// Clears the bar and opens at the top, for switching profiles from a sheet.
  final bool picker;

  @override
  ConsumerState<ProfilesView> createState() => _ProfilesViewState();
}

class _ProfilesViewState extends ConsumerState<ProfilesView> {
  bool _isUpdating = false;
  bool _connectingManaged = false;
  final _batchActions = ValueNotifier<Widget?>(null);

  @override
  void dispose() {
    _batchActions.dispose();
    super.dispose();
  }

  Future<void> _updateProfiles(List<Profile> profiles) async {
    if (_isUpdating == true) {
      return;
    }
    _isUpdating = true;
    final appLocalizations = context.appLocalizations;
    final profilesAction = ref.read(profilesActionProvider.notifier);
    final List<UpdatingMessage> messages = [];
    final updateProfiles = profiles.map<Future>((profile) async {
      if (profile.type != ProfileType.url) return;
      try {
        await profilesAction.updateProfile(profile, showLoading: true);
      } catch (e) {
        messages.add(
          UpdatingMessage(
            label: profile.realLabel,
            message: userFacingErrorMessage(e, appLocalizations),
          ),
        );
      }
    });
    await Future.wait(updateProfiles);
    dialogs.showFailures(messages);
    _isUpdating = false;
  }

  List<IconButtonData> _buildActions(List<Profile> profiles) {
    return profiles.isNotEmpty
        ? [
            IconButtonData(
              glyph: AppGlyphs.sync,
              onPressed: () {
                _updateProfiles(profiles);
              },
              tooltip: context.appLocalizations.update,
            ),
            IconButtonData(
              glyph: AppGlyphs.sort,
              onPressed: () {
                showNestedSheet(
                  context,
                  builder: (_) {
                    return ReorderableProfilesSheet(profiles: profiles);
                  },
                );
              },
              tooltip: context.appLocalizations.profilesSort,
            ),
          ]
        : [];
  }

  Future<void> _connectManaged(List<ManagedSubscription> sources) async {
    if (_connectingManaged) return;
    final selected = await dialogs.showCommonDialog<Set<String>>(
      context: context,
      child: _ConnectManagedDialog(sources: sources),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    setState(() => _connectingManaged = true);
    final action = ref.read(profilesActionProvider.notifier);
    try {
      for (final source in control.availableManagedSubscriptions) {
        if (!control.managedConsent) break;
        if (selected.contains(source.id)) {
          await globalState.safeRun(() => action.activateManagedSource(source));
        }
      }
      await globalState.safeRun(action.refreshActiveConfigPool);
    } finally {
      if (mounted) setState(() => _connectingManaged = false);
    }
  }

  @override
  Widget build(BuildContext context) => !widget.picker
      ? ListenableBuilder(listenable: control, builder: (_, _) => _buildView())
      : _buildView();

  Widget _buildView() {
    return Consumer(
      builder: (context, ref, _) {
        final appLocalizations = context.appLocalizations;
        final isLoading = ref.watch(loadingProvider(LoadingTag.profiles));
        final state = ref.watch(profilesStateProvider);
        final spacing = cardSpacingOf(context, ref.watch(viewModeProvider));
        final picker = widget.picker;
        final hidden = picker
            ? const <int>{}
            : ref.watch(poolHiddenProfilesProvider);
        final sources = !picker && control.managedConsent
            ? control.availableManagedSubscriptions
            : const <ManagedSubscription>[];
        final activeManagedIds = {
          for (final source in sources)
            if (control.managedProfileId(source.id) case final id?) id,
        };
        final knownManagedIds = !picker
            ? control.knownManagedProfileIds
            : const <int>{};
        final offered = sources.where((source) {
          final id = control.managedProfileId(source.id);
          return id == null || state.profiles.getProfile(id) == null;
        }).toList();
        final profiles = state.profiles
            .where(
              (profile) =>
                  !hidden.contains(profile.id) &&
                  (!knownManagedIds.contains(profile.id) ||
                      activeManagedIds.contains(profile.id)),
            )
            .toList();
        final pool = ref.watch(configPoolPresenceProvider);
        final showPool = !picker && pool.nodes;
        return Scaffold(
          isLoading: isLoading,
          title: picker ? appLocalizations.profiles : appLocalizations.configs,
          iconActions: picker
              ? const []
              : [
                  if (profiles.any(
                    (profile) =>
                        profile.type == ProfileType.file &&
                        !knownManagedIds.contains(profile.id),
                  ))
                    IconButtonData(
                      glyph: AppGlyphs.listAdd,
                      onPressed: () => showConfigSources(context, ref),
                      tooltip: appLocalizations.configSources,
                    ),
                  ..._buildActions(profiles),
                ],
          actions: picker
              ? null
              : [
                  if (pool.nodes ||
                      pool.subscriptions ||
                      profiles.any(
                        (profile) => profile.type == ProfileType.url,
                      ))
                    const ConfigRefreshButton(),
                  AddProfileMenu(
                    builder: (open) => IconButton(
                      tooltip: appLocalizations.addProfile,
                      onPressed: open,
                      icon: const GlyphIcon(AppGlyphs.addCircle),
                    ),
                  ),
                ],
          body: Stack(
            children: [
              NullStatusSwitcher(
                isEmpty: picker
                    ? state.profiles.isEmpty
                    : !showPool && profiles.isEmpty && offered.isEmpty,
                nullStatus: NullStatus(
                  label: appLocalizations.nullTip(appLocalizations.profiles),
                  description: appLocalizations.nullProfileDesc,
                  illustration: NullStatusIllustration.profile,
                  action: AddProfileMenu(
                    builder: (open) => TonalButton(
                      size: TonalButtonSize.bar,
                      glyph: AppGlyphs.addCircle,
                      label: appLocalizations.addProfile,
                      onPressed: open,
                    ),
                  ),
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final otherHeight =
                        (profiles.isNotEmpty ? 114.0 : 0.0) +
                        (offered.isNotEmpty ? 54.0 : 0.0);
                    final maxListHeight = math.max(
                      0.0,
                      constraints.maxHeight -
                          context.contentTopPadding -
                          context.bottomInset -
                          96 -
                          otherHeight,
                    );
                    return Column(
                      children: [
                        if (showPool)
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              context.listInsets.margin,
                              context.contentTopPadding,
                              context.listInsets.margin,
                              8,
                            ),
                            child: ConfigPoolPanel(
                              batchActions: _batchActions,
                              maxListHeight: maxListHeight,
                            ),
                          ),
                        if (offered.isNotEmpty)
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              context.listInsets.margin,
                              showPool ? 0 : context.contentTopPadding,
                              context.listInsets.margin,
                              8,
                            ),
                            child: SizedBox(
                              width: double.infinity,
                              child: _connectingManaged
                                  ? const Center(
                                      child: ActivityIndicator(size: 24),
                                    )
                                  : TonalButton(
                                      size: TonalButtonSize.bar,
                                      glyph: AppGlyphs.cloudDownload,
                                      label: appLocalizations
                                          .connectManagedConfigs,
                                      onPressed: () =>
                                          unawaited(_connectManaged(offered)),
                                    ),
                            ),
                          ),
                        if (!picker &&
                            profiles.any(
                              (profile) => profile.type == ProfileType.url,
                            ))
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              context.listInsets.margin,
                              showPool || offered.isNotEmpty
                                  ? 0
                                  : context.contentTopPadding,
                              context.listInsets.margin,
                              8,
                            ),
                            child: SizedBox(
                              width: double.infinity,
                              child: Text(
                                appLocalizations.subscriptionsHeading,
                                style: AppTextStyle.footnote
                                    .of(context)
                                    .toLighter,
                              ),
                            ),
                          ),
                        Expanded(
                          child: _ProfilesGrid(
                            profiles: profiles,
                            currentProfileId: state.currentProfileId,
                            spacing: spacing,
                            revealsSelected: !picker,
                            hasPool:
                                !picker &&
                                (showPool ||
                                    offered.isNotEmpty ||
                                    profiles.any(
                                      (profile) =>
                                          profile.type == ProfileType.url,
                                    )),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              PositionedDirectional(
                start: 0,
                end: 0,
                bottom: context.bottomInset + 8,
                child: Center(
                  child: ValueListenableBuilder<Widget?>(
                    valueListenable: _batchActions,
                    builder: (context, actions, _) => AnimatedSwitcher(
                      duration: context.motionDuration(commonDuration),
                      child: actions ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ProfilesGrid extends ConsumerStatefulWidget {
  const _ProfilesGrid({
    required this.profiles,
    required this.currentProfileId,
    required this.spacing,
    required this.revealsSelected,
    this.hasPool = false,
  });

  final List<Profile> profiles;
  final int? currentProfileId;
  final double spacing;
  final bool revealsSelected;
  final bool hasPool;

  @override
  ConsumerState<_ProfilesGrid> createState() => _ProfilesGridState();
}

class _ProfilesGridState extends ConsumerState<_ProfilesGrid> {
  ScrollController? _controller;
  var _revealed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_revealed ||
        !widget.revealsSelected ||
        !PageActivityScope.isActiveOf(context)) {
      return;
    }
    _revealed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  double get _horizontalPadding => context.listInsets.margin;

  EdgeInsets get _padding => EdgeInsets.only(
    left: _horizontalPadding,
    right: _horizontalPadding,
    top: widget.hasPool ? 0 : context.contentTopPadding,
    bottom: 16 + context.bottomInset,
  );

  int _columnsFor(double width) => getProfilesColumns(
    width - _horizontalPadding * 2,
    spacing: widget.spacing,
    minItemWidth: profileItemMinWidth.ap(context),
  );

  double? _revealOffset({
    required double width,
    required double viewport,
    required double pixels,
    required double maxScrollExtent,
  }) {
    final index = widget.profiles.indexWhere(
      (profile) => profile.id == widget.currentProfileId,
    );
    if (index == -1) {
      return null;
    }
    final height = _profileItemHeight;
    final row = index ~/ _columnsFor(width);
    final atTop = row * (height + widget.spacing);
    final atBottom = atTop + _padding.vertical + height - viewport;
    if (pixels >= atBottom && pixels <= atTop) {
      return null;
    }
    return ((atTop + atBottom) / 2).clamp(0.0, maxScrollExtent);
  }

  /// A tab switch draws the page it brings in from a snapshot of its first
  /// frame, so a reveal after that frame would only show once the switch ends.
  double _initialOffset(Size size) {
    if (!_revealed) {
      return 0;
    }
    final rows = (widget.profiles.length / _columnsFor(size.width)).ceil();
    final extent =
        _padding.vertical +
        rows * _profileItemHeight +
        math.max(0, rows - 1) * widget.spacing;
    return _revealOffset(
          width: size.width,
          viewport: size.height,
          pixels: 0,
          maxScrollExtent: math.max(0, extent - size.height),
        ) ??
        0;
  }

  void _revealSelected() {
    final controller = _controller;
    if (!mounted || controller == null || !controller.hasClients) {
      return;
    }
    final position = controller.position;
    final offset = _revealOffset(
      width: context.size!.width,
      viewport: position.viewportDimension,
      pixels: position.pixels,
      maxScrollExtent: position.maxScrollExtent,
    );
    if (offset != null) {
      controller.jumpTo(offset);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profiles = widget.profiles;
    final grid = WidthBuilder(
      builder: (_, width) {
        return GridView.builder(
          key: profilesStoreKey,
          controller: _controller,
          padding: _padding,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: _columnsFor(width),
            mainAxisSpacing: widget.spacing,
            crossAxisSpacing: widget.spacing,
            mainAxisExtent: _profileItemHeight,
          ),
          itemCount: profiles.length,
          itemBuilder: (context, index) {
            final profile = profiles[index];
            return ProfileItem(
              key: ValueKey(profile.id),
              profile: profile,
              showsDetails: widget.revealsSelected,
              groupValue: widget.currentProfileId,
              onChanged: (profileId) {
                ref.read(currentProfileIdProvider.notifier).value = profileId;
              },
            );
          },
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        _controller ??= sheetScrollController(
          context,
          initialScrollOffset: _initialOffset(constraints.biggest),
        );
        return grid;
      },
    );
  }
}

class _ConnectManagedDialog extends StatefulWidget {
  const _ConnectManagedDialog({required this.sources});

  final List<ManagedSubscription> sources;

  @override
  State<_ConnectManagedDialog> createState() => _ConnectManagedDialogState();
}

class _ConnectManagedDialogState extends State<_ConnectManagedDialog> {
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
      title: l10n.connectManagedConfigs,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(_selected.toSet()),
          child: Text(l10n.add),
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

class ProfileItem extends ConsumerWidget {
  final Profile profile;
  final int? groupValue;
  final void Function(int? value) onChanged;
  final bool showsDetails;

  const ProfileItem({
    super.key,
    required this.profile,
    required this.groupValue,
    required this.onChanged,
    this.showsDetails = false,
  });

  Future<void> _handleDeleteProfile(BuildContext context, WidgetRef ref) async {
    final profilesAction = ref.read(profilesActionProvider.notifier);
    final appLocalizations = context.appLocalizations;
    final users = await profilesAction.providerUsers(profile);
    final res = await dialogs.showMessage(
      title: appLocalizations.tip,
      message: TextSpan(
        text: users.isEmpty
            ? appLocalizations.deleteTip(appLocalizations.profile)
            : appLocalizations.providerInUse(
                profile.realLabel,
                users.map((item) => item.realLabel).join(', '),
              ),
      ),
      destructive: true,
      confirmText: appLocalizations.delete,
    );
    if (res != true) {
      return;
    }
    await profilesAction.deleteProfile(profile.id);
  }

  Future<void> _handlePreview(BuildContext context) async {
    unawaited(
      pushNestedPage<void>(context, PreviewProfileView(profile: profile)),
    );
  }

  Future updateProfile(WidgetRef ref) async {
    if (profile.type != ProfileType.url) return;
    await globalState.loadingRun(() async {
      await ref
          .read(profilesActionProvider.notifier)
          .updateProfile(profile, showLoading: true);
    }, tag: LoadingTag.profiles);
  }

  void _handleShowEditExtendPage(BuildContext context) {
    showNestedExtend(
      context,
      builder: (context) => EditProfileView(profile: profile),
    );
  }

  SubscriptionInfo? get _subscriptionInfo =>
      profile.type == ProfileType.url ? profile.subscriptionInfo : null;

  String get _displayName {
    if (profile.type != ProfileType.url) return profile.realLabel;
    final uri = Uri.tryParse(profile.url);
    final filename = uri?.pathSegments.lastOrNull?.replaceFirst(
      RegExp(r'\.[a-zA-Z0-9]{1,6}$'),
      '',
    );
    if (filename == null || filename.isEmpty) return profile.realLabel;
    return profile.realLabel == uri?.host
        ? filename
        : '${profile.realLabel} · $filename';
  }

  String _subtitle(BuildContext context) {
    final info = _subscriptionInfo;
    if (info != null && info.usage != null) {
      final used = info.upload + info.download;
      return '${used.traffic.show} / ${info.total.traffic.show}';
    }
    final appLocalizations = context.appLocalizations;
    return switch (profile.type) {
      ProfileType.url =>
        Uri.tryParse(
              profile.url,
            )?.host.takeFirstValid([appLocalizations.remote]) ??
            appLocalizations.remote,
      ProfileType.file => appLocalizations.local,
      ProfileType.custom => appLocalizations.custom,
    };
  }

  Widget _buildTrailing(BuildContext context, {required bool isUpdating}) {
    return AnimatedSwitcher(
      duration: context.motionDuration(commonDuration),
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: AlignmentDirectional.centerEnd,
        children: [...previousChildren, ?currentChild],
      ),
      child: isUpdating
          ? const ActivityIndicator(key: ValueKey('updating'), size: 24)
          : LastUpdateTimeText(
              key: const ValueKey('lastUpdate'),
              lastUpdateDate: profile.lastUpdateDate,
              style: AppTextStyle.footnote.of(context).toLighter,
              compact: true,
            ),
    );
  }

  Future<void> _handleCopyLink(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: profile.url));
    if (context.mounted) {
      dialogs.showBanner(
        context.appLocalizations.copySuccess,
        level: BannerLevel.success,
      );
    }
  }

  Future<void> _handleExportFile(BuildContext context) async {
    final appLocalizations = context.appLocalizations;
    final res = await globalState.safeRun<bool>(() async {
      final mFile = await profile.file;
      final value = await picker.saveFile(
        profile.exportFileName,
        mFile.readAsBytesSync(),
      );
      if (value == null) return false;
      return true;
    }, title: appLocalizations.tip);
    if (res == true && context.mounted) {
      dialogs.showBanner(
        appLocalizations.exportSuccess,
        level: BannerLevel.success,
      );
    }
  }

  void _handlePushGenProfilePage(BuildContext context, int id) {
    BaseNavigator.push(context, ExtendView(profileId: id));
  }

  void _handlePushCustomProfilePage(BuildContext context, int id) {
    BaseNavigator.push(context, CustomProfileView(profileId: id));
  }

  void _handleEdit(BuildContext context) {
    if (profile.type == ProfileType.custom) {
      _handlePushCustomProfilePage(context, profile.id);
    } else {
      _handleShowEditExtendPage(context);
    }
  }

  List<PopupMenuItem> _menuItems(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final isUrl = profile.type == ProfileType.url;
    final isCustom = profile.type == ProfileType.custom;
    return [
      PopupMenuItem(
        glyph: AppGlyphs.edit,
        label: appLocalizations.edit,
        onPressed: () => _handleEdit(context),
      ),
      if (isCustom) ...[
        PopupMenuItem(
          glyph: AppGlyphs.textShort,
          label: appLocalizations.rename,
          onPressed: () {
            renameProfile(context, ref, profile);
          },
        ),
        PopupMenuItem(
          glyph: AppGlyphs.eye,
          label: appLocalizations.runtimeConfig,
          onPressed: () {
            _handlePreview(context);
          },
        ),
      ] else
        PopupMenuItem(
          glyph: AppGlyphs.puzzle,
          label: appLocalizations.extend,
          onPressed: () {
            _handlePushGenProfilePage(context, profile.id);
          },
        ),
      if (isUrl)
        PopupMenuItem(
          glyph: AppGlyphs.sync,
          label: appLocalizations.sync,
          onPressed: () {
            updateProfile(ref);
          },
        ),
      if (!isCustom)
        PopupMenuItem(
          glyph: AppGlyphs.moreCircle,
          label: appLocalizations.more,
          subItems: [
            PopupMenuItem(
              glyph: AppGlyphs.eye,
              label: appLocalizations.runtimeConfig,
              onPressed: () {
                _handlePreview(context);
              },
            ),
            if (isUrl)
              PopupMenuItem(
                glyph: AppGlyphs.copy,
                label: appLocalizations.copyLink,
                onPressed: () {
                  _handleCopyLink(context);
                },
              ),
            if (isUrl)
              PopupMenuItem(
                glyph: AppGlyphs.qrCode,
                label: appLocalizations.qrcode,
                onPressed: () {
                  dialogs.showQrCode(
                    title: profile.realLabel,
                    data: profile.url,
                    message: appLocalizations.shareQrcodeTip,
                  );
                },
              ),
            PopupMenuItem(
              glyph: AppGlyphs.export,
              label: appLocalizations.exportFile,
              onPressed: () {
                _handleExportFile(context);
              },
            ),
          ],
        ),
      PopupMenuItem(
        danger: true,
        glyph: AppGlyphs.delete,
        label: appLocalizations.delete,
        onPressed: () {
          _handleDeleteProfile(context, ref);
        },
      ),
    ];
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isUpdating = ref.watch(isUpdatingProvider(profile.updatingKey));
    final subscriptionInfo = _subscriptionInfo;
    final isSelected = profile.id == groupValue;
    return ContextMenuRegion(
      menuItems: isUpdating ? null : _menuItems(context, ref),
      child: Card(
        enterActionsOnRight: true,
        radius: AppCorner.xl,
        isSelected: isSelected,
        onPressed: () {
          if (showsDetails && profile.type != ProfileType.custom) {
            unawaited(
              showProfileContents(
                context,
                ref,
                profile,
                onSelect: () {
                  onChanged(profile.id);
                },
              ),
            );
          } else {
            onChanged(profile.id);
          }
        },
        child: ListItem(
          key: Key(profile.id.toString()),
          minTileHeight: _profileItemHeight,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              if (profile.type == ProfileType.custom)
                _GroupsCountChip(profileId: profile.id)
              else
                _buildTrailing(context, isUpdating: isUpdating),
              if (isSelected) const SelectionBadge(size: 24),
            ],
          ),
          title: ChipTitle(
            title: _displayName,
            expire: subscriptionInfo?.expireDate,
            style: AppTextStyle.headline.of(context),
          ),
          subtitle: Text(
            _subtitle(context),
            style: AppTextStyle.footnote.of(context).toLighter,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

/// Square-cornered so a lone digit never reads as a second [SelectionBadge].
class _GroupsCountChip extends ConsumerWidget {
  const _GroupsCountChip({required this.profileId});

  final int profileId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(profileGroupsCountProvider(profileId)).value;
    if (count == null) {
      return const SizedBox.shrink();
    }
    final colorScheme = context.colorScheme;
    return Tooltip(
      message: context.appLocalizations.proxyGroupsCount(count, count.compact),
      child: TonalChip(
        label: count.compact,
        color: colorScheme.primary.opacity15,
        foregroundColor: colorScheme.primary,
      ),
    );
  }
}

class ReorderableProfilesSheet extends ConsumerStatefulWidget {
  final List<Profile> profiles;

  const ReorderableProfilesSheet({super.key, required this.profiles});

  @override
  ConsumerState<ReorderableProfilesSheet> createState() =>
      _ReorderableProfilesSheetState();
}

class _ReorderableProfilesSheetState
    extends ConsumerState<ReorderableProfilesSheet> {
  late List<Profile> profiles;

  @override
  void initState() {
    super.initState();
    profiles = List.from(widget.profiles);
  }

  Widget _buildItem(int index) {
    final position = ItemPosition.get(index, profiles.length);
    final profile = profiles[index];
    return ReorderDragStartListener(
      key: Key(profile.id.toString()),
      index: index,
      child: ItemPositionProvider(
        position: position,
        child: DecorationListItem(
          contentPadding: EdgeInsetsDirectional.only(
            start: context.listInsets.leading,
          ),
          trailing: SortHandle(index: index),
          title: Text(profile.realLabel),
        ),
      ),
    );
  }

  void _handleSave() {
    Navigator.of(context).pop();
    final latest = ref.read(profilesProvider);
    final ids = {for (final profile in profiles) profile.id};
    ref.read(profilesProvider.notifier).reorder([
      for (final profile in profiles) ?latest.getProfile(profile.id),
      for (final profile in latest)
        if (!ids.contains(profile.id)) profile,
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    return Scaffold(
      confirmationAction: IconButtonData(
        glyph: AppGlyphs.check,
        onPressed: _handleSave,
        tooltip: context.appLocalizations.save,
      ),
      body: PrismReorderableListView(
        padding: context.listInsets.page(
          top: context.contentTopPadding,
          bottom: 32 + context.bottomInset,
        ),
        proxyDecorator: (child, index, animation) {
          return commonProxyDecorator(_buildItem(index), index, animation);
        },
        onReorderItem: (oldIndex, newIndex) {
          setState(() {
            profiles = profiles.copyAndReorder(oldIndex, newIndex);
          });
        },
        itemBuilder: (_, index) {
          return _buildItem(index);
        },
        itemCount: profiles.length,
      ),
      title: appLocalizations.profilesSort,
    );
  }
}
