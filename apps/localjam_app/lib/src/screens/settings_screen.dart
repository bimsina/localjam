/// Settings: who you are, how the app looks, and where it came from
/// (DESIGN_SPEC v3 §6.8, in v4's warm system).
///
/// The same paper and bordered blocks as Nearby — not iOS Settings' grouped
/// grey — no icon tiles, and the look picked with one segmented control
/// rather than a section of checkmark rows. Room behaviour (who may do
/// what, the sound offset, diagnostics) belongs where you can see its
/// effect — in the jam — not in a global list.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/breakpoints.dart';
import '../design/tokens.dart';
import '../state/app_settings.dart';
import '../widgets/avatar.dart';
import '../widgets/buttons.dart';
import '../widgets/list.dart';
import '../widgets/rename_dialog.dart';
import '../widgets/scaffold.dart';
import '../widgets/section.dart';
import '../widgets/switch.dart';
import 'licenses_screen.dart';

/// Every user-facing string on this screen, in one place.
abstract final class SettingsStrings {
  static const String title = 'Settings';

  static const String you = 'You';
  static const String howYouAppear = 'How you appear in jams';
  static const String loading = 'Loading…';
  static const String rename = 'Change your name';

  static const String appearance = 'Appearance';
  static const String system = 'System';
  static const String light = 'Light';
  static const String dark = 'Dark';
  static const String appearanceFooter =
      'System follows your device’s light or dark setting.';

  static const String about = 'About';
  static const String version = 'Version';
  static const String openSource = 'Source code';
  static const String openSourceDetail = 'GitHub';
  static const String help = 'Help and contact';
  static const String helpDetail = 'Website';
  static const String linkCopied = JamConfirmationStrings.copied;

  /// American spelling, like the page's own title.
  static const String licences = 'Licenses';
  static const String aboutFooter =
      'LocalJam is free and open source. It works over local Wi‑Fi, with no '
      'internet and no accounts.';
  static const String appName = 'LocalJam';

  /// Kept short: the About footer already says what the app is.
  static const String legalese = 'Listen together over local Wi‑Fi.';
}

/// The version to show before [PackageInfo] answers, and on a platform where
/// it cannot. Keep it in step with `pubspec.yaml`'s `version:` field.
const String kAppVersion = '1.1.1';

/// The shipped version, read from the build rather than from a constant
/// somebody has to remember to bump.
///
/// Falls back to [kAppVersion] on any platform that cannot answer, so the
/// About row never shows a blank or an error.
Future<String> jamAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    return info.version.isEmpty ? kAppVersion : info.version;
  } catch (e) {
    debugPrint('localjam: could not read the package version: $e');
    return kAppVersion;
  }
}

/// Where the source lives.
const String kRepositoryUrl = 'https://github.com/bimsina/localjam';

/// Help, and how to reach the developer.
const String kSupportUrl = 'https://localjam.bimsina.dev/support';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  String _identity = '';
  String _version = kAppVersion;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    unawaited(_loadVersion());
    JamIdentity.changes.addListener(_onIdentityChanged);
  }

  @override
  void dispose() {
    JamIdentity.changes.removeListener(_onIdentityChanged);
    super.dispose();
  }

  /// A stored name adopted after a prefs timeout, replacing the ephemeral
  /// one this row is showing (see [JamIdentity.changes]).
  void _onIdentityChanged() => unawaited(_load());

  Future<void> _load() async {
    final name = await JamIdentity.displayName();
    if (mounted && name != _identity) setState(() => _identity = name);
  }

  Future<void> _loadVersion() async {
    final version = await jamAppVersion();
    if (mounted) setState(() => _version = version);
  }

  Future<void> _rename() async {
    // The prompt owns its own controller (see [promptForName]).
    final name = await promptForName(context, current: _identity);
    if (name == null) return;
    await JamIdentity.setDisplayName(name);
    if (mounted) setState(() => _identity = name);
  }

  /// Opens [url] in a browser, and falls back to the clipboard.
  /// True when it fell back (the row then confirms the copy in place).
  ///
  /// A device with no browser to hand the URL to is rare but real (a locked
  /// down Android build, a desktop with no default handler), and the address
  /// is short enough to paste — so the failure has an answer rather than a
  /// dead row.
  Future<bool> _openLink(String url) async {
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      debugPrint('localjam: could not open $url: $e');
    }
    if (opened) return false;
    await Clipboard.setData(ClipboardData(text: url));
    return true;
  }

  /// A row that leaves the app: the external arrow, not a chevron. When
  /// nothing can open [url], the link is copied and the row says so in
  /// place (§10.5).
  Widget _linkRow({
    required String title,
    required String detail,
    required String url,
  }) => JamInPlaceConfirmation(
    builder: (context, copied, confirm) => Semantics(
      liveRegion: copied,
      child: JamRow(
        title: title,
        value: copied ? SettingsStrings.linkCopied : detail,
        external: true,
        // The section draws the line under this one: the row sits inside a
        // confirmation, so the section cannot tell it separates itself.
        separator: false,
        onTap: () => confirm(() => _openLink(url)),
      ),
    ),
  );

  /// The licence list: the app's own rows, no Material chrome.
  void _showLicences() => unawaited(
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (context) => JamLicensesScreen(
          applicationName: SettingsStrings.appName,
          applicationVersion: _version,
          applicationIcon: const _AppIcon(),
          applicationLegalese: SettingsStrings.legalese,
        ),
      ),
    ),
  );

  static String _modeLabel(ThemeMode mode) => switch (mode) {
    ThemeMode.system => SettingsStrings.system,
    ThemeMode.light => SettingsStrings.light,
    ThemeMode.dark => SettingsStrings.dark,
  };

  @override
  Widget build(BuildContext context) {
    final settings = JamSettings.of(context);
    final name = _identity.isEmpty ? SettingsStrings.loading : _identity;

    return JamScaffold(
      title: SettingsStrings.title,
      // A reading column sized from the pane this page sits in — not the
      // window, which beside an iPad sidebar is 260 wider — with the large
      // title on its edge. Sections bring their own side margins.
      maxContentWidth: JamContentWidth.reading,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.only(top: JamSpace.sm),
          sliver: SliverToBoxAdapter(
            child: JamSectionList(
              children: [
                JamSection(
                  bordered: true,
                  children: [
                    JamRow(
                      leading: _identity.isEmpty
                          ? const SizedBox.square(
                              dimension: JamAvatarSize.profile,
                            )
                          : JamAvatar(
                              name: _identity,
                              size: JamAvatarSize.profile,
                            ),
                      leadingWidth: JamAvatarSize.profile,
                      title: name,
                      subtitle: SettingsStrings.howYouAppear,
                      chevron: true,
                      onTap: () => unawaited(_rename()),
                      semanticLabel:
                          '${SettingsStrings.you}: $name. '
                          '${SettingsStrings.rename}',
                    ),
                  ],
                ),
                // One control for one choice: its edges on the blocks'
                // edges, its header and footer on their text.
                JamSection.plain(
                  header: SettingsStrings.appearance,
                  prominentHeader: false,
                  footer: SettingsStrings.appearanceFooter,
                  margin: EdgeInsets.symmetric(
                    horizontal: JamSpace.pageFor(
                      MediaQuery.sizeOf(context).width,
                    ),
                  ),
                  child: Semantics(
                    container: true,
                    label: SettingsStrings.appearance,
                    child: JamSegmentedControl<ThemeMode>(
                      segments: {
                        for (final mode in ThemeMode.values)
                          mode: _modeLabel(mode),
                      },
                      groupValue: settings.themeMode,
                      onValueChanged: (mode) {
                        if (settings.themeMode == mode) return;
                        unawaited(settings.setThemeMode(mode));
                      },
                    ),
                  ),
                ),
                JamSection(
                  header: SettingsStrings.about,
                  footer: SettingsStrings.aboutFooter,
                  bordered: true,
                  children: [
                    JamRow(title: SettingsStrings.version, value: _version),
                    _linkRow(
                      title: SettingsStrings.help,
                      detail: SettingsStrings.helpDetail,
                      url: kSupportUrl,
                    ),
                    _linkRow(
                      title: SettingsStrings.openSource,
                      detail: SettingsStrings.openSourceDetail,
                      url: kRepositoryUrl,
                    ),
                    JamRow(
                      title: SettingsStrings.licences,
                      chevron: true,
                      onTap: _showLicences,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// The app's own icon, for the licence page.
class _AppIcon extends StatelessWidget {
  const _AppIcon();

  static const double _size = 64;
  static const String _asset = 'assets/brand/icon_1024.png';

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(JamSpace.sm),
    child: ClipRRect(
      // The iOS icon squircle's radius at 64 pt.
      borderRadius: BorderRadius.circular(14),
      child: Image.asset(
        _asset,
        width: _size,
        height: _size,
        cacheWidth: 192,
        excludeFromSemantics: true,
      ),
    ),
  );
}
