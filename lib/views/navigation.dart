import 'package:ubique/common/app_ports.dart';
import 'package:ubique/common/system.dart';
import 'package:ubique/enum/enum.dart';
import 'package:ubique/models/models.dart';
import 'package:ubique/ui/icons/app_glyphs.dart';
import 'package:ubique/views/views.dart';

class Navigation implements NavigationPort {
  static Navigation? _instance;

  @override
  List<NavigationItem> getItems({
    bool openLogs = false,
    bool hasProxies = false,
    bool capturing = false,
  }) {
    return [
      NavigationItem(
        glyph: AppGlyphs.dashboard,
        label: PageLabel.dashboard,
        builder: (_) => const DashboardView(),
      ),
      if (system.isDesktop)
        NavigationItem(
          glyph: AppGlyphs.profiles,
          label: PageLabel.profiles,
          builder: (_) => const ProfilesView(),
        ),
      NavigationItem(
        glyph: AppGlyphs.proxies,
        label: PageLabel.proxies,
        builder: (_) => const ProxiesView(),
        modes: system.isDesktop
            ? [NavigationItemMode.desktop, NavigationItemMode.mobile]
            : hasProxies
            ? [NavigationItemMode.desktop, NavigationItemMode.more]
            : [],
      ),
      NavigationItem(
        glyph: AppGlyphs.requests,
        label: PageLabel.requests,
        builder: (_) => const RequestsView(),
        modes: system.isDesktop
            ? [NavigationItemMode.moreFull]
            : [NavigationItemMode.desktop, NavigationItemMode.moreFull],
      ),
      if (!system.isDesktop)
        NavigationItem(
          glyph: AppGlyphs.profiles,
          label: PageLabel.profiles,
          builder: (_) => const ProfilesView(),
        ),
      NavigationItem(
        glyph: AppGlyphs.resources,
        label: PageLabel.resources,
        builder: (_) => const ResourcesView(),
        modes: [NavigationItemMode.more],
      ),
      NavigationItem(
        glyph: AppGlyphs.logs,
        label: PageLabel.logs,
        builder: (_) => const LogsView(),
        modes: openLogs ? [NavigationItemMode.more] : [],
      ),
      NavigationItem(
        glyph: AppGlyphs.tools,
        label: PageLabel.tools,
        builder: (_) => const ToolsView(),
        modes: [NavigationItemMode.desktop, NavigationItemMode.mobile],
      ),
    ];
  }

  Navigation._internal();

  factory Navigation() {
    _instance ??= Navigation._internal();
    return _instance!;
  }
}

final navigation = Navigation();
