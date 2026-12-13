/// Talk in the room (VOICE.md, "Talk"): when the footer shows the button
/// and how it looks, from the engine's state; and the Diagnostics sheet's
/// Voice figures.
library;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/design/theme.dart';
import 'package:localjam_app/src/screens/room_screen.dart';
import 'package:localjam_app/src/state/session_controller.dart';
import 'package:localjam_app/src/util/permissions.dart';
import 'package:localjam_app/src/widgets/diagnostics_sheet.dart';
import 'package:localjam_app/src/widgets/report_block.dart';
import 'package:localjam_app/src/widgets/talk.dart';
import 'package:localjam_app/src/widgets/talk_hold.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

import '../harness.dart';

/// Talk on cue, and what the room asked of it.
mixin _FakeTalk {
  final ValueNotifier<JamTalkState> state = ValueNotifier(
    const JamTalkState(
      supported: true,
      canHear: true,
      block: JamTalkBlock.none,
    ),
  );
  JamTalkResult answer = JamTalkResult.talking;
  int starts = 0;
  int stops = 0;
  final List<String> blockedIds = [];
  final List<(String, JamReportReason)> reported = [];

  ValueListenable<JamTalkState> get talk => state;

  Future<JamTalkResult> startTalking() async {
    starts++;
    if (answer == JamTalkResult.talking) {
      state.value = JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        phase: JamTalkPhase.talking,
        talkingSince: DateTime.now(),
      );
    }
    return answer;
  }

  Future<void> stopTalking() async {
    stops++;
    state.value = const JamTalkState(
      supported: true,
      canHear: true,
      block: JamTalkBlock.none,
    );
  }

  List<PeerInfo> get peers => const [
    PeerInfo(peerId: 'p_mia', clientName: 'Mia', clientKind: 'flutter'),
    PeerInfo(peerId: 'p_theo', clientName: 'Theo', clientKind: 'web'),
  ];
}

class _FakeGuest with _FakeTalk implements JamGuestEngine {
  @override
  String get selfPeerId => 'p_me';

  @override
  PeerInfo? get hostPeer => const PeerInfo(
    peerId: JamPermissions.hostPeerId,
    clientName: 'Sam',
    clientKind: 'flutter',
  );

  @override
  JamPermissions get permissions => const JamPermissions.initial();

  @override
  bool canBlock(String peerId) =>
      peerId != JamPermissions.hostPeerId && !blockedIds.contains(peerId);

  @override
  bool canReport(String peerId) => peerId != JamPermissions.hostPeerId;

  @override
  void blockPeer(String peerId) => blockedIds.add(peerId);

  @override
  Future<JamReportResult> reportPeer(
    String peerId,
    JamReportReason reason,
  ) async {
    reported.add((peerId, reason));
    return JamReportResult.sent;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHost with _FakeTalk implements JamHostEngine {
  final List<(String, bool?)> talkOverrides = [];

  @override
  String get selfPeerId => JamPermissions.hostPeerId;

  @override
  JamPermissions get permissions =>
      const JamPermissions(rev: 1, policy: JamPolicy.jam);

  @override
  void setPeerCanTalk(String peerId, bool? allowed) =>
      talkOverrides.add((peerId, allowed));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _theo = JamTalker(peerId: 'p_theo', name: 'Theo', streamId: 4);

Future<JamSessionController> _pump(WidgetTester tester, Widget child) async {
  final session = testSession();
  await tester.pumpWidget(
    JamSession(
      controller: session,
      child: MaterialApp(
        theme: jamDarkTheme(),
        home: Scaffold(body: Center(child: child)),
      ),
    ),
  );
  await tester.pump();
  return session;
}

List<String> _toasts(JamSessionController session) {
  final shown = <String>[];
  final sub = session.notices.listen((n) => shown.add(n.message));
  addTearDown(sub.cancel);
  return shown;
}

/// The footer's button wired the way the room wires it.
class _Button extends StatefulWidget {
  const _Button(this.engine);

  final JamEngine engine;

  @override
  State<_Button> createState() => _ButtonState();
}

class _ButtonState extends State<_Button> {
  late final JamTalkHold hold = JamTalkHold(context);

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<JamTalkState>(
    valueListenable: widget.engine.talk,
    builder: (context, talk, _) => JamTalkButton(
      look: jamTalkButtonLook(talk) ?? JamTalkButtonLook.idle,
      toggle: MediaQuery.accessibleNavigationOf(context),
      onHoldStart: () => hold.start(widget.engine),
      onHoldEnd: () => hold.end(widget.engine),
      onTooShort: hold.tooShort,
      onUnavailable: () => hold.unavailable(widget.engine),
    ),
  );
}

const _mia = JamTalker(peerId: 'p_mia', name: 'Mia', streamId: 1);
const _me = JamTalker(peerId: 'p_me', name: 'Bibek', streamId: 2, me: true);

JamTalkState _talk({
  bool supported = true,
  bool canHear = true,
  JamTalkBlock block = JamTalkBlock.none,
  JamTalkPhase phase = JamTalkPhase.idle,
  List<JamTalker> talkers = const [],
  int maxTalkers = 2,
}) => JamTalkState(
  supported: supported,
  canHear: canHear,
  block: block,
  phase: phase,
  talkers: talkers,
  maxTalkers: maxTalkers,
);

void main() {
  group('the footer’s Talk button', () {
    test('absent where the room has no Talk, the phone cannot hear or '
        'capture it, or the jam ended', () {
      expect(jamTalkButtonLook(_talk(supported: false)), isNull);
      expect(jamTalkButtonLook(_talk(canHear: false)), isNull);
      for (final block in [
        JamTalkBlock.unsupported,
        JamTalkBlock.cannotCapture,
        JamTalkBlock.ended,
      ]) {
        expect(
          jamTalkButtonLook(_talk(block: block)),
          isNull,
          reason: '$block',
        );
      }
    });

    test('drawn disabled, and still pressable, when off or the floor is '
        'full', () {
      expect(
        jamTalkButtonLook(_talk(block: JamTalkBlock.talkOff)),
        JamTalkButtonLook.unavailable,
      );
      expect(
        jamTalkButtonLook(_talk(block: JamTalkBlock.muted)),
        JamTalkButtonLook.unavailable,
      );
      expect(
        jamTalkButtonLook(_talk(talkers: [_mia], maxTalkers: 1)),
        JamTalkButtonLook.unavailable,
      );
    });

    test('ready, asking, talking', () {
      expect(jamTalkButtonLook(_talk()), JamTalkButtonLook.idle);
      expect(jamTalkButtonLook(_talk(talkers: [_mia])), JamTalkButtonLook.idle);
      expect(
        jamTalkButtonLook(_talk(phase: JamTalkPhase.requesting)),
        JamTalkButtonLook.requesting,
      );
      expect(
        jamTalkButtonLook(
          _talk(phase: JamTalkPhase.talking, talkers: [_me], maxTalkers: 1),
        ),
        JamTalkButtonLook.talking,
      );
    });

    test('blocked talkers are never named; only-blocked is no banner', () {
      final state = _talk(
        talkers: const [
          JamTalker(peerId: 'p_sam', name: 'Sam', streamId: 3, blocked: true),
        ],
      );
      expect(state.audible, isEmpty);
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: null,
          audible: [for (final t in state.audible) t.name],
        ),
        isNull,
      );
    });
  });

  group('toasts', () {
    test('for every start result', () {
      expect(
        jamTalkResultCopy(JamTalkResult.talking, JamTalkBlock.none),
        isNull,
      );
      expect(
        jamTalkResultCopy(JamTalkResult.micDenied, JamTalkBlock.none),
        isNull,
      );
      expect(
        jamTalkResultCopy(JamTalkResult.floorFull, JamTalkBlock.none),
        'Someone else is talking.',
      );
      expect(
        jamTalkResultCopy(JamTalkResult.notAllowed, JamTalkBlock.talkOff),
        'The host turned off Talk.',
      );
      expect(
        jamTalkResultCopy(JamTalkResult.notAllowed, JamTalkBlock.muted),
        'The host turned off Talk for you.',
      );
      expect(
        jamTalkResultCopy(JamTalkResult.inCall, JamTalkBlock.none),
        'You can’t talk during a call.',
      );
      for (final r in [JamTalkResult.unavailable, JamTalkResult.notConnected]) {
        expect(
          jamTalkResultCopy(r, JamTalkBlock.none),
          'Couldn’t start Talk. Try again.',
        );
      }
    });

    test('for every end', () {
      expect(jamTalkEndCopy(JamTalkEnd.released), isNull);
      expect(jamTalkEndCopy(JamTalkEnd.backgrounded), isNull);
      expect(
        jamTalkEndCopy(JamTalkEnd.timeLimit),
        'You can talk for up to a minute at a time.',
      );
      expect(jamTalkEndCopy(JamTalkEnd.revoked), 'The host turned off Talk.');
      expect(
        jamTalkEndCopy(JamTalkEnd.disconnected),
        'Talk stopped: connection lost.',
      );
      expect(jamTalkEndCopy(JamTalkEnd.captureFailed), 'Talk stopped.');
      expect(jamTalkEndCopy(JamTalkEnd.interrupted), 'Talk stopped.');
    });
  });

  group('the hold', () {
    setUp(() => JamMicrophone.granted = () async => true);
    tearDown(JamMicrophone.reset);

    testWidgets('held: talks; released: stops', (tester) async {
      final engine = _FakeGuest();
      await _pump(tester, _Button(engine));
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JamTalkButton)),
      );
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      expect(engine.starts, 1);
      expect(
        tester.widget<JamTalkButton>(find.byType(JamTalkButton)).look,
        JamTalkButtonLook.talking,
      );
      await gesture.up();
      await tester.pump();
      expect(engine.stops, 1);
    });

    testWidgets('a full floor says so, and a tap says to hold', (tester) async {
      final engine = _FakeGuest()..answer = JamTalkResult.floorFull;
      final session = await _pump(tester, _Button(engine));
      final toasts = _toasts(session);
      await tester.tap(find.byType(JamTalkButton));
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JamTalkButton)),
      );
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(toasts, [JamTalkStrings.holdToTalk, JamTalkStrings.floorFull]);
      expect(engine.stops, 0);
    });

    testWidgets('turned off: drawn disabled, and a press says why', (
      tester,
    ) async {
      final engine = _FakeGuest();
      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.muted,
      );
      final session = await _pump(tester, _Button(engine));
      final toasts = _toasts(session);
      await tester.tap(find.byType(JamTalkButton));
      await tester.pump();
      expect(toasts, [JamTalkStrings.talkMuted]);
      expect(engine.starts, 0);
    });

    testWidgets('the button going away mid-hold stops talking', (tester) async {
      final engine = _FakeGuest();
      await _pump(tester, _Button(engine));
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JamTalkButton)),
      );
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      expect(engine.starts, 1);
      // The room goes (Back with the other hand) while Talk is held: the
      // microphone must not stay live with nothing on screen.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(engine.stops, 1);
      await gesture.up();
      await tester.pump();
      expect(engine.stops, 1);
    });

    testWidgets('with a screen reader on, a toggle: activate to talk, '
        'activate again to stop', (tester) async {
      final semantics = tester.ensureSemantics();
      final engine = _FakeGuest();
      final session = await _pump(
        tester,
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(accessibleNavigation: true),
            child: _Button(engine),
          ),
        ),
      );
      final toasts = _toasts(session);
      final button = find.byType(JamTalkButton);
      final talk = find.semantics.byLabel(JamTalkStrings.buttonLabel);
      JamTalkButtonLook look() => tester.widget<JamTalkButton>(button).look;

      expect(
        tester.getSemantics(button),
        isSemantics(
          label: JamTalkStrings.buttonLabel,
          hint: JamTalkStrings.toggleHint,
          isButton: true,
          hasToggledState: true,
          isToggled: false,
          hasTapAction: true,
        ),
      );

      tester.semantics.tap(talk);
      await tester.pump();
      await tester.pump();
      expect(engine.starts, 1);
      expect(look(), JamTalkButtonLook.talking);
      expect(
        tester.getSemantics(button),
        isSemantics(
          hint: JamTalkStrings.toggleStopHint,
          hasToggledState: true,
          isToggled: true,
        ),
      );

      tester.semantics.tap(talk);
      await tester.pump();
      expect(engine.stops, 1);
      expect(look(), JamTalkButtonLook.idle);

      // The minute ran out by itself: the next activation talks again.
      await tester.tap(button);
      await tester.pump();
      await tester.pump();
      expect(engine.starts, 2);
      engine.state.value = _talk();
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      expect(engine.starts, 3);
      expect(engine.stops, 1);

      // A full floor and a turned-off Talk say so, as a hold does.
      engine.state.value = _talk();
      engine.answer = JamTalkResult.floorFull;
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      engine.state.value = _talk(block: JamTalkBlock.muted);
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      expect(toasts, [JamTalkStrings.floorFull, JamTalkStrings.talkMuted]);
      expect(engine.starts, 4);
      semantics.dispose();
    });

    testWidgets('no microphone yet: the ask, and no Talk', (tester) async {
      var asked = 0;
      JamMicrophone.granted = () async => false;
      JamMicrophone.request = () async {
        asked++;
        return JamPermissionOutcome.dismissed;
      };
      final engine = _FakeGuest();
      await _pump(tester, _Button(engine));
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JamTalkButton)),
      );
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(asked, 1);
      expect(engine.starts, 0);
    });
  });

  group('the banner', () {
    testWidgets('one, two, or only blocked people talking', (tester) async {
      final engine = _FakeGuest();
      await _pump(tester, JamTalkNotice(engine: engine, selfName: 'Bibek'));
      expect(find.byType(JamTalkBanner), findsNothing);

      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        talkers: [JamTalker(peerId: 'p_mia', name: 'Mia', streamId: 1)],
      );
      await tester.pumpAndSettle();
      expect(find.text('Mia is talking'), findsOneWidget);

      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        talkers: [
          JamTalker(peerId: 'p_mia', name: 'Mia', streamId: 1),
          _theo,
        ],
      );
      await tester.pumpAndSettle();
      expect(find.text('Mia and Theo are talking'), findsOneWidget);

      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        talkers: [
          JamTalker(peerId: 'p_mia', name: 'Mia', streamId: 1, blocked: true),
        ],
      );
      await tester.pumpAndSettle();
      expect(find.byType(JamTalkBanner), findsNothing);
      expect(find.textContaining('Mia'), findsNothing);
    });

    testWidgets('your own turn: waiting, then the time', (tester) async {
      final engine = _FakeGuest();
      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        phase: JamTalkPhase.requesting,
      );
      await _pump(tester, JamTalkNotice(engine: engine, selfName: 'Bibek'));
      await tester.pumpAndSettle();
      expect(find.text(JamTalkStrings.waiting), findsOneWidget);
      engine.state.value = JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        phase: JamTalkPhase.talking,
        talkingSince: DateTime.now().subtract(const Duration(seconds: 12)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Talking… 0:1'), findsOneWidget);
      // Announced once, politely, without the clock: a live region that
      // changed every second would talk over you, into your own Talk.
      expect(find.bySemanticsLabel(RegExp(r'\d:\d\d')), findsNothing);
      expect(
        tester.getSemantics(find.byKey(kJamRoomTalkBannerKey)),
        isSemantics(label: JamTalkStrings.talkingSpoken, isLiveRegion: true),
      );
      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('a guest’s tap: Block and Report for who is talking', (
      tester,
    ) async {
      final engine = _FakeGuest();
      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        talkers: [_theo],
      );
      final session = await _pump(
        tester,
        JamTalkNotice(engine: engine, selfName: 'Bibek'),
      );
      final toasts = _toasts(session);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Theo is talking'));
      await tester.pumpAndSettle();
      expect(find.text(JamReportStrings.reportPerson('Theo')), findsOneWidget);
      await tester.tap(find.text(JamReportStrings.block('Theo')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamReportStrings.blockConfirm));
      await tester.pumpAndSettle();
      expect(engine.blockedIds, ['p_theo']);
      expect(toasts, ['Theo is blocked.']);
    });

    testWidgets('the host’s tap: turn off their Talk, or remove them', (
      tester,
    ) async {
      final engine = _FakeHost();
      engine.state.value = const JamTalkState(
        supported: true,
        canHear: true,
        block: JamTalkBlock.none,
        talkers: [_theo],
      );
      await _pump(tester, JamTalkNotice(engine: engine, selfName: 'Sam'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Theo is talking'));
      await tester.pumpAndSettle();
      expect(find.text(JamTalkStrings.remove('Theo')), findsOneWidget);
      await tester.tap(find.text(JamTalkStrings.turnOffFor('Theo')));
      await tester.pumpAndSettle();
      expect(engine.talkOverrides, [('p_theo', false)]);
    });
  });

  group('Diagnostics: Voice', () {
    test('the figures the player reported, in order, labelled', () {
      final rows = diagnosticsVoiceRows(const {
        'captureTimeSource': 'timestamp',
        'playoutErrorUsMeanAbs': 1830,
        'playoutErrorUsMaxAbs': 6200,
        'playoutLateDropped': 2,
        'musicVolume': 0.25,
      }, talkers: 1);
      expect(rows, [
        (JamDiagnosticsStrings.captureSource, 'timestamp'),
        (JamDiagnosticsStrings.playoutError, '1.8 ms · max 6.2 ms'),
        (JamDiagnosticsStrings.lateDrops, '2'),
        (JamDiagnosticsStrings.musicVolume, '25%'),
        (JamDiagnosticsStrings.talkStreams, '1'),
      ]);
    });

    test('nothing reported, nothing shown', () {
      expect(diagnosticsVoiceRows(const {}), isEmpty);
    });
  });
}
