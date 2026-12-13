/// Routes, and the shell that floats the mini player over everything you can
/// reach while a jam is running (DESIGN_SPEC v3 §6.11).
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:go_router/go_router.dart';
import 'package:localjam_client/localjam_client.dart';

import 'design/breakpoints.dart';
import 'design/motion.dart';
import 'design/tokens.dart';
import 'screens/history_screen.dart';
import 'screens/home_screen.dart';
import 'screens/host_setup_screen.dart';
import 'screens/onboarding_screen.dart';
import 'screens/room_screen.dart';
import 'screens/scan_screen.dart';
import 'screens/settings_screen.dart';
import 'state/onboarding_prefs.dart';
import 'state/session_controller.dart';
import 'util/format.dart' show kJamUnnamedPeer;
import 'widgets/app_sidebar.dart';
import 'widgets/chat_sheet.dart';
import 'widgets/live_jam_back.dart';
import 'widgets/notice.dart';
import 'widgets/rename_dialog.dart';
import 'widgets/report_block.dart' show JamReportStrings;
import 'widgets/reports_sheet.dart' show jamReportsShowing;
import 'widgets/room_bar.dart';
import 'widgets/room_sheet.dart' show jamRosterNamesById;
import 'widgets/scaffold.dart';
import 'widgets/sheet.dart';

/// Arguments for re-hosting a past jam ("Host it again").
class HostSetupArgs {
  const HostSetupArgs({required this.paths, required this.name});

  final List<String> paths;
  final String name;
}

/// Where the intro lives. Its own route, so the gate is a redirect rather
/// than a branch inside the home screen.
const String kOnboardingPath = '/welcome';

/// The room's route, named so the shell can tell when it is on top.
const String kRoomPath = '/room';

/// The off-room chat toast comes at most this often; a newer message waits
/// for the gap and replaces whatever was showing (CHAT.md).
const Duration kJamChatToastGap = Duration(seconds: 5);

/// How much of the room screen's bottom edge the people strip occupies — a
/// 44 dp row over a 12 dp inset.
const double kJamRoomPeopleStrip = 56;

/// How far a notice at the top keeps from the window's sides: clear of the
/// header buttons under it (a 44 pt target 12 from the edge).
const double _kTopNoticeSide = 64;

/// Builds the app's router.
///
/// [onboarding] gates the first launch: while the flag says the intro has
/// not been seen, every route redirects to [kOnboardingPath]. Omit it — as
/// a widget test that is not exercising the gate does — and there is no
/// gate at all.
GoRouter buildRouter(
  JamSessionController session, {
  JamOnboardingPrefs? onboarding,
}) {
  final router = _buildRouter(session, onboarding);
  // Held by the router, which lives as long as the app does.
  _TerminalModalDismisser(session, router.routerDelegate.navigatorKey);
  return router;
}

/// Unwinds sheets, dialogs and menus when the jam under them ends.
///
/// A guest kicked while the queue sheet was open kept the sheet: a live-
/// looking queue sitting on top of a session that no longer exists, with the
/// screen explaining what happened hidden behind it. Centralised here rather
/// than fixed per sheet — the room can raise any number of modals and none of
/// them should have to know about session lifecycle.
class _TerminalModalDismisser {
  _TerminalModalDismisser(this._session, this._navigatorKey)
    : _hadEngine = _session.engine != null,
      _wasEnded = _session.phase == JamSessionPhase.ended {
    _session.addListener(_onSession);
  }

  final JamSessionController _session;
  final GlobalKey<NavigatorState> _navigatorKey;
  bool _hadEngine;
  bool _wasEnded;

  void _onSession() {
    final hasEngine = _session.engine != null;
    final ended = _session.phase == JamSessionPhase.ended;
    // Either half of a session going away: the phase turning terminal, or the
    // engine being torn down under a screen that never saw the phase change.
    final terminal = (ended && !_wasEnded) || (_hadEngine && !hasEngine);
    _hadEngine = hasEngine;
    _wasEnded = ended;
    if (!terminal) return;
    // Next frame: this notification can arrive mid-build (a sheet rebuilding
    // on the same change), and a route cannot be popped from inside one.
    WidgetsBinding.instance.addPostFrameCallback((_) => _popModals());
  }

  void _popModals() {
    // GoRouter's routes are Page-backed; everything above them was pushed
    // imperatively by a `show*` call, which is exactly the set to unwind.
    _navigatorKey.currentState?.popUntil((route) => route.settings is Page);
  }
}

GoRouter _buildRouter(
  JamSessionController session,
  JamOnboardingPrefs? onboarding,
) => GoRouter(
  // Rebuild routes when the session starts or ends — and when the intro is
  // finished — so the redirects below and the room bar all react without a
  // screen having to push anything.
  refreshListenable: onboarding == null
      ? session
      : Listenable.merge([session, onboarding]),
  initialLocation: '/',
  redirect: (context, state) {
    final atOnboarding = state.matchedLocation == kOnboardingPath;
    if (onboarding != null) {
      // Not loaded yet: hold whatever is showing rather than flashing the
      // intro at somebody who has already seen it.
      if (!onboarding.loaded) return atOnboarding ? '/' : null;
      if (!onboarding.seen) return atOnboarding ? null : kOnboardingPath;
      // Seen, and standing on the intro: the deep link or the nearby room
      // that was aimed at home still gets there.
      if (atOnboarding) return '/';
    } else if (atOnboarding) {
      return '/';
    }
    final goingToRoom = state.matchedLocation == '/room';
    if (goingToRoom && !session.hasRoom) return '/';
    return null;
  },
  routes: [
    // Outside the shell: the intro is full-bleed and has no room bar under
    // it — there cannot be a jam running before the first launch finishes.
    GoRoute(
      path: kOnboardingPath,
      builder: (context, state) =>
          OnboardingScreen(prefs: onboarding, onDone: () => context.go('/')),
    ),
    ShellRoute(
      // pageBuilder, not builder: the shell owns a page of its own in the
      // ROOT navigator, and that is the page that animates when the room is
      // dismissed. Left to the default it fades-and-shifts horizontally,
      // which is what made minimising the player slide sideways — a
      // NoTransitionPage on the inner '/' route cannot reach it, because
      // that one lives in the shell's nested navigator.
      // The ground floor: pushed routes animate over it, it never moves.
      pageBuilder: (context, state, child) => NoTransitionPage<void>(
        key: state.pageKey,
        child: _RoomBarShell(child: child),
      ),
      routes: [
        GoRoute(path: '/', builder: (context, state) => const HomeScreen()),
        GoRoute(
          path: '/history',
          builder: (context, state) => const HistoryScreen(),
        ),
        GoRoute(
          path: '/settings',
          builder: (context, state) => const SettingsScreen(),
        ),
      ],
    ),
    GoRoute(
      path: '/room',
      // The room rises from the bottom and dismisses back down — the
      // now-playing gesture from Apple Music and Spotify.
      //
      // It must be PUSHED and POPPED, never `go`-ed to and from: `go`
      // replaces the whole stack, and a replacement removes the outgoing
      // route without running its reverse transition, so the room would
      // vanish instantly while the incoming page slid in horizontally.
      pageBuilder: (context, state) => CustomTransitionPage<void>(
        key: state.pageKey,
        child: const RoomScreen(),
        // Not opaque: Flutter stops building the routes behind an opaque
        // route once its entrance transition finishes, so dragging the
        // player down revealed bare black instead of home. The cost is that
        // home keeps rendering underneath — cheap, and required for both the
        // slide and the dismiss gesture to show anything.
        opaque: false,
        // The mini player opens into the player along iOS's sheet curve:
        // quick off the mark, a long soft landing, no overshoot (a spring
        // would lift the player past the top and flash home under it).
        transitionDuration: const Duration(milliseconds: 450),
        reverseTransitionDuration: JamDuration.slow,
        transitionsBuilder: (context, animation, secondary, child) =>
            jamReducedMotion(context)
            ? FadeTransition(opacity: animation, child: child)
            : SlideTransition(
                // Driven off the animation rather than a CurvedAnimation,
                // which would be rebuilt (and leak its listener) every frame
                // here.
                position: animation.drive(
                  Tween<Offset>(
                    begin: const Offset(0, 1),
                    end: Offset.zero,
                  ).chain(CurveTween(curve: Curves.fastEaseInToSlowEaseOut)),
                ),
                child: child,
              ),
      ),
    ),
    GoRoute(
      path: '/host',
      // Start a Jam is a task flow (§10.4): on a phone a page sheet that
      // rises over home, dimmed and still behind it, with Cancel and Start
      // in its own header; on a wide window (iPad, desktop) a centred form
      // sheet over the dimmed app — never a full-window page with Cancel
      // and Start a thousand points apart.
      pageBuilder: (context, state) {
        // `extra` when the router still has it; the controller's draft when
        // a rebuild dropped it — the same args either way.
        final args = state.extra as HostSetupArgs?;
        final draft = session.hostSetupDraft;
        Widget screen([ScrollController? controller]) => HostSetupScreen(
          initialPaths: args?.paths ?? draft?.paths,
          initialName: args?.name ?? draft?.name,
          scrollController: controller,
        );
        if (jamUsesFormSheet(context)) {
          return JamFormSheetPage<void>(
            key: state.pageKey,
            builder: (context, controller) => screen(controller),
          );
        }
        return _JamSheetPage<void>(
          key: state.pageKey,
          builder: (context, controller) => screen(controller),
        );
      },
    ),
    GoRoute(
      path: '/scan',
      // A full-screen cover that slides up and closes with its xmark
      // (§10.4) — not a sideways push wearing a modal's close button.
      pageBuilder: (context, state) => CupertinoPage<void>(
        key: state.pageKey,
        fullscreenDialog: true,
        child: const ScanScreen(),
      ),
    ),
  ],
);

/// A go_router page that presents its route as a page sheet: the sheet
/// keeps a gap at the top, and a downward drag — on the sheet or on its
/// scroll view at rest — dismisses it ([CupertinoSheetRoute]'s). The page
/// under it stays where it is, dimmed by the `scrim` like under every other
/// sheet ([_JamPageSheetRoute]).
class _JamSheetPage<T> extends Page<T> {
  const _JamSheetPage({super.key, required this.builder});

  /// Builds the sheet's content; hand the controller to its scroll view so
  /// the drag-to-dismiss can take over at the top of the scroll.
  final Widget Function(BuildContext context, ScrollController controller)
  builder;

  @override
  Route<T> createRoute(BuildContext context) => _JamPageSheetRoute<T>(
    settings: this,
    scrollableBuilder: builder,
    scrim: context.jamColors.scrim,
  );
}

/// [CupertinoSheetRoute] without iOS's card stack: the page behind is not
/// scaled back onto a black band (black in light mode too) but stays put
/// under the app's `scrim`.
class _JamPageSheetRoute<T> extends CupertinoSheetRoute<T> {
  _JamPageSheetRoute({
    super.settings,
    required super.scrollableBuilder,
    required this.scrim,
  });

  final Color scrim;

  @override
  Color? get barrierColor => scrim;

  @override
  DelegatedTransitionBuilder? get delegatedTransition => null;
}

/// The gap between the mini player and a notice floating above it.
const double _kNoticeAboveBar = JamSpace.md;

/// The gap between Home's Start a Jam and a notice above it.
const double _kNoticeAboveHomeButton = JamSpace.xxl;

/// Navigation chrome, per breakpoint.
///
/// Wide windows get a sidebar holding identity, destinations and the live
/// jam; compact and medium ones float the mini player over the bottom of
/// whatever screen is showing. Both are the same information — a 1400px
/// window just has somewhere better to put it.
class _RoomBarShell extends StatefulWidget {
  const _RoomBarShell({required this.child});

  final Widget child;

  @override
  State<_RoomBarShell> createState() => _RoomBarShellState();
}

class _RoomBarShellState extends State<_RoomBarShell> {
  String _identity = '';
  StreamSubscription<JamNotice>? _noticeSub;
  StreamSubscription<JamChatEntry>? _chatSub;
  StreamSubscription<JamReport>? _reportSub;
  JamSessionController? _boundSession;

  /// The off-room chat toast's coalescing: when the last one went up, and
  /// the newest message waiting for the gap to pass.
  DateTime? _lastChatToast;
  JamChatEntry? _pendingChat;
  Timer? _chatTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    // A name changed in Settings (or adopted after a prefs timeout) has to
    // reach the sidebar's identity row too.
    JamIdentity.changes.addListener(_onIdentityChanged);
  }

  void _onIdentityChanged() => unawaited(_load());

  /// The single place notices are shown.
  ///
  /// The shell sits above every screen, so one subscription here covers the
  /// whole app and no screen has to grow error plumbing of its own.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final session = JamSession.of(context);
    if (identical(session, _boundSession)) return;
    unawaited(_noticeSub?.cancel());
    unawaited(_chatSub?.cancel());
    unawaited(_reportSub?.cancel());
    _boundSession = session;
    _noticeSub = session.notices.listen(_show);
    _chatSub = session.chatArrivals.listen(_onChatArrival);
    _reportSub = session.reportArrivals.listen(_onReportArrival);
  }

  /// A report reaching this host (§6.10): "Sam sent a report." with View,
  /// which opens the Reports sheet — in the room, from wherever you are.
  void _onReportArrival(JamReport report) {
    if (!mounted) return;
    final session = JamSession.read(context);
    // Open on the Reports sheet already, it is there to read.
    if (_reportsShowing(session)) return;
    final engine = session.engine;
    final names = engine == null
        ? const <String, String>{}
        : jamRosterNamesById(engine, selfName: _identity);
    final live = names[report.reporterPeerId];
    final given = report.reporterName.trim();
    final name = live != null && live != kJamUnnamedPeer
        ? live
        : given.isNotEmpty
        ? given
        : JamChatStrings.someone;
    session.notify(
      JamReportStrings.arrived(name),
      tone: JamNoticeTone.people,
      actionLabel: JamReportStrings.view,
      onAction: () {
        // A toast from before the sheet was opened: nothing to open, now or
        // once it closes.
        if (!mounted || _reportsShowing(session)) return;
        session.requestReports();
        if (!_onRoom()) unawaited(GoRouter.of(context).push(kRoomPath));
      },
    );
  }

  static bool _reportsShowing(JamSessionController session) {
    final host = session.hostEngine;
    return host != null && jamReportsShowing(host);
  }

  /// Whether the room is the page on top: there the footer's count says a
  /// message came, and a toast would only repeat it.
  bool _onRoom() => GoRouter.of(context).state.matchedLocation == kRoomPath;

  /// Whether the app is in front: a toast for a phone in a pocket would
  /// only be found later, stale.
  static bool _inFront() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  /// Someone else's message, live, while you are in the app but not in the
  /// room (Home, Settings, a sheet elsewhere): one quiet toast — at most one
  /// per [kJamChatToastGap], the newest replacing the last.
  void _onChatArrival(JamChatEntry entry) {
    if (!mounted || entry.mine) return;
    if (!_inFront()) return;
    if (_onRoom()) return;
    final last = _lastChatToast;
    final now = DateTime.now();
    if (last != null && now.difference(last) < kJamChatToastGap) {
      _pendingChat = entry;
      _chatTimer ??= Timer(kJamChatToastGap - now.difference(last), () {
        _chatTimer = null;
        final pending = _pendingChat;
        _pendingChat = null;
        // Rechecked now, not when it was held: the app may have gone to
        // the background (or you to the room) meanwhile.
        if (pending == null || !mounted || !_inFront() || _onRoom()) return;
        _toastChat(pending);
      });
      return;
    }
    _toastChat(entry);
  }

  void _toastChat(JamChatEntry entry) {
    final session = JamSession.read(context);
    final engine = session.engine;
    if (engine == null || !engine.chat.value.supported) return;
    _lastChatToast = DateTime.now();
    final names = jamRosterNamesById(engine, selfName: _identity);
    session.notify(
      JamChatStrings.toast(
        jamChatSenderName(entry, names),
        jamChatPreview(entry),
      ),
      tone: JamNoticeTone.people,
      singleLine: true,
      onTap: () {
        if (!mounted) return;
        session.requestChat();
        if (!_onRoom()) unawaited(GoRouter.of(context).push(kRoomPath));
      },
    );
  }

  void _show(JamNotice notice) {
    if (!mounted) return;
    final top = _noticeAtTop();
    showJamNotice(
      context,
      // Its glyph is its own [JamNotice.tone]: the sender says.
      notice,
      position: top ? JamNoticePosition.top : JamNoticePosition.bottom,
      margin: top ? _topNoticeMargin : _noticeMargin(),
    );
  }

  /// Whether a notice goes to the top of the window (§10.5): on Now
  /// Playing, whose bottom is all scrubber, transport and footer; in Start
  /// a Jam; and whenever a sheet is open, whose bottom is its content.
  bool _noticeAtTop() {
    final location = GoRouter.of(context).state.matchedLocation;
    return location == kRoomPath ||
        location == '/host' ||
        jamOpenSheets.value > 0;
  }

  static const EdgeInsets _topNoticeMargin = EdgeInsets.fromLTRB(
    _kTopNoticeSide,
    JamSpace.xs,
    _kTopNoticeSide,
    JamSpace.lg,
  );

  /// Where a notice at the bottom sits, so it never lands on a control.
  ///
  /// The notice host is the app's root overlay, so it floats at the bottom of
  /// the *window* regardless of which route is on top. Everything it has to
  /// clear is known here, in the one place that knows both the breakpoint and
  /// the current route.
  ///
  /// The safe area is *not* added here: the host applies it, so what these
  /// numbers describe is the chrome sitting above the home indicator.
  EdgeInsets _noticeMargin() {
    const base = JamSpace.lg;
    final hasBar = JamSession.of(context).hasRoom;
    if (!hasBar) {
      // Home pins Start a Jam to the bottom while no jam runs; a notice
      // floats above it rather than over the button — far enough above
      // that its blur samples the page, not the raspberry button.
      final onHome = GoRouter.of(context).state.matchedLocation == '/';
      if (onHome) {
        final bottom = MediaQuery.paddingOf(context).bottom;
        // Where JamBottomBar puts the button, less the safe area the
        // notice host adds itself.
        final floor = jamBottomBarInset(bottom) - bottom;
        return const EdgeInsets.all(base).copyWith(
          bottom: floor + JamMetrics.buttonHeight + _kNoticeAboveHomeButton,
        );
      }
      return kJamNoticeMargin;
    }
    // Above the floating capsule, never on it.
    return const EdgeInsets.all(base).copyWith(
      bottom:
          jamRoomBarReach(MediaQuery.paddingOf(context).bottom) +
          _kNoticeAboveBar,
    );
  }

  @override
  void dispose() {
    JamIdentity.changes.removeListener(_onIdentityChanged);
    unawaited(_noticeSub?.cancel());
    unawaited(_chatSub?.cancel());
    unawaited(_reportSub?.cancel());
    _chatTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final name = await JamIdentity.displayName();
    if (mounted && name != _identity) setState(() => _identity = name);
  }

  Future<void> _rename() async {
    final name = await promptForName(context, current: _identity);
    if (name == null) return;
    await JamIdentity.setDisplayName(name);
    if (mounted) setState(() => _identity = name);
  }

  @override
  Widget build(BuildContext context) {
    final session = JamSession.of(context);
    // This page is the bottom of the root navigator: a back that gets here
    // has nothing left to pop, and while a jam is live it must not close the
    // app — the jam would go with it (see [JamLiveJamBackScope]).
    return JamLiveJamBackScope(
      live: session.isLive || session.rejoining,
      child: _chrome(context, session.hasRoom),
    );
  }

  /// The sidebar, or the floating mini player, around [widget.child].
  Widget _chrome(BuildContext context, bool hasRoom) {
    if (context.jamBreakpoint.hasSidebar) {
      // The mini player is the content pane's bottom accessory (iPadOS 26
      // Music), not a capsule squeezed into the 260 pt sidebar, where the
      // song's name was cut to "Sunday Morni…" and Next did not fit.
      return ColoredBox(
        color: context.jamColors.background,
        child: Row(
          children: [
            AppSidebar(
              identity: _identity,
              onRename: () => unawaited(_rename()),
            ),
            Expanded(
              child: hasRoom
                  ? _withFloatingBar(context, widget.child)
                  : widget.child,
            ),
          ],
        ),
      );
    }

    // The bar stays up through the terminal `ended` phase too. Hiding it
    // there was the whole soft lock: an end that arrived while the user was
    // on home left a session nothing on screen could reach or dismiss.
    if (!hasRoom) return widget.child;
    return _withFloatingBar(context, widget.child);
  }

  /// [child] with the mini player floating over its bottom edge.
  Widget _withFloatingBar(BuildContext context, Widget child) {
    // The mini player floats over the screen (D1): it paints its own capsule,
    // margins and bottom inset, so nothing here frames it. The screen
    // underneath sees the capsule as bottom padding ([jamRoomBarReach]) —
    // its content scrolls under the blur and its last row comes to rest
    // above it.
    final media = MediaQuery.of(context);
    return Stack(
      children: [
        MediaQuery(
          data: media.copyWith(
            padding: media.padding.copyWith(
              bottom:
                  media.padding.bottom + jamRoomBarReach(media.padding.bottom),
            ),
          ),
          child: child,
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Center(
            // A capsule stretched across a tablet carries a 40 pt cover a
            // long way from its controls; past a phone's width it centres.
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: JamContentWidth.floatingRoomBar,
              ),
              child: const RoomBar(),
            ),
          ),
        ),
      ],
    );
  }
}
