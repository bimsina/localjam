/// Voice messages, report and block in the room chat (VOICE.md, "UI brief
/// — app"): the mic and Send swap, holding to record through the engine,
/// every toast for a start result and an end, the microphone ask, voice
/// bubbles as the engine plays them, and the long-press menu's Report and
/// Block. Against a fake engine, so every state is on cue.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/design/theme.dart';
import 'package:localjam_app/src/state/session_controller.dart';
import 'package:localjam_app/src/util/permissions.dart';
import 'package:localjam_app/src/widgets/chat_sheet.dart';
import 'package:localjam_app/src/widgets/dialogs.dart';
import 'package:localjam_app/src/widgets/menu.dart';
import 'package:localjam_app/src/widgets/report_block.dart';
import 'package:localjam_app/src/widgets/voice_bubble.dart';
import 'package:localjam_app/src/widgets/voice_recorder.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

import '../harness.dart';

/// A guest's engine, `p_me`, with the host Theo and Mia: chat, voice,
/// report and block on cue, and what it was asked to do.
class _FakeGuest implements JamGuestEngine {
  _FakeGuest(JamChatState initial) : state = ValueNotifier(initial);

  final ValueNotifier<JamChatState> state;
  final ValueNotifier<JamVoiceRecordingState> recording = ValueNotifier(
    JamVoiceRecordingState.idle,
  );
  final ValueNotifier<JamVoicePlayback> playback = ValueNotifier(
    JamVoicePlayback.idle,
  );
  final StreamController<JamVoiceRecordingEnd> ends =
      StreamController<JamVoiceRecordingEnd>.broadcast();
  final ValueNotifier<List<JamBlockedPerson>> blocked = ValueNotifier(const []);

  JamVoiceStartResult startAnswer = JamVoiceStartResult.started;
  JamReportResult reportAnswer = JamReportResult.sent;
  int starts = 0;
  int finishes = 0;
  int cancels = 0;
  int stops = 0;
  final List<String> played = [];
  final List<(int?, JamReportReason)> reported = [];
  final List<String> blockedIds = [];

  @override
  String get selfPeerId => 'p_me';

  @override
  PeerInfo? get hostPeer => const PeerInfo(
    peerId: JamPermissions.hostPeerId,
    clientName: 'Theo',
    clientKind: 'flutter',
  );

  @override
  List<PeerInfo> get peers => const [
    PeerInfo(peerId: 'p_mia', clientName: 'Mia', clientKind: 'flutter'),
  ];

  @override
  JamPermissions get permissions => const JamPermissions.initial();

  @override
  Stream<JamPermissions> get permissionUpdates => const Stream.empty();

  @override
  Stream<JamPeerEvent> get peerEvents => const Stream.empty();

  @override
  ValueListenable<JamChatState> get chat => state;

  @override
  void setChatVisible(bool visible) {}

  @override
  bool canRemoveChat(JamChatEntry entry) =>
      entry.mine && entry.delivery == JamChatDelivery.sent;

  @override
  ValueListenable<JamVoiceRecordingState> get voiceRecording => recording;

  @override
  Stream<JamVoiceRecordingEnd> get voiceRecordingEnds => ends.stream;

  @override
  Future<JamVoiceStartResult> startVoiceRecording() async {
    starts++;
    if (startAnswer == JamVoiceStartResult.started) {
      recording.value = const JamVoiceRecordingState(
        phase: JamVoiceRecordingPhase.recording,
      );
    }
    return startAnswer;
  }

  @override
  Future<JamChatEntry?> finishVoiceRecording() async {
    finishes++;
    recording.value = JamVoiceRecordingState.idle;
    return null;
  }

  @override
  Future<void> cancelVoiceRecording() async {
    cancels++;
    recording.value = JamVoiceRecordingState.idle;
  }

  @override
  ValueListenable<JamVoicePlayback> get voicePlayback => playback;

  @override
  Future<void> playVoice(JamChatEntry entry) async => played.add(entry.key);

  @override
  Future<void> stopVoice() async => stops++;

  @override
  ValueListenable<List<JamBlockedPerson>> get blockedPeople => blocked;

  @override
  bool canBlock(String peerId) =>
      peerId != JamPermissions.hostPeerId &&
      peerId != selfPeerId &&
      !blockedIds.contains(peerId);

  @override
  bool isBlocked(String peerId) => blockedIds.contains(peerId);

  @override
  void blockPeer(String peerId) => blockedIds.add(peerId);

  @override
  bool get reportsSupported => true;

  @override
  bool canReport(String peerId) =>
      peerId != JamPermissions.hostPeerId && peerId != selfPeerId;

  @override
  Future<JamReportResult> reportMessage(
    JamChatEntry entry,
    JamReportReason reason,
  ) async {
    reported.add((entry.id, reason));
    return reportAnswer;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final DateTime _t0 = DateTime(2026, 11, 28, 21, 41);

JamChatEntry _text(int id, String from, String text, {String name = ''}) =>
    JamChatEntry(
      key: 'm:$id',
      id: id,
      from: from,
      name: name,
      at: _t0,
      text: text,
      delivery: JamChatDelivery.sent,
      mine: false,
    );

JamChatEntry _voice(
  int id,
  String from, {
  String name = '',
  bool mine = false,
  bool unavailable = false,
  int durationUs = 12000000,
}) => JamChatEntry(
  key: mine ? 'n:$id' : 'm:$id',
  id: id,
  kind: ChatMessage.voiceKind,
  from: from,
  name: name,
  at: _t0,
  text: ChatText.voiceFallback(durationUs),
  delivery: JamChatDelivery.sent,
  mine: mine,
  media: JamChatMedia(
    id: 'v$id',
    mime: 'audio/mp4',
    sizeBytes: 24000,
    durationUs: durationUs,
    unavailable: unavailable,
  ),
);

JamChatState _state(
  List<JamChatEntry> entries, {
  JamVoiceBlock voiceBlock = JamVoiceBlock.none,
  bool canPlayVoice = true,
}) => JamChatState(
  supported: true,
  entries: entries,
  voiceSupported: true,
  canPlayVoice: canPlayVoice,
  voiceBlock: voiceBlock,
);

/// The toasts the session raised.
List<String> _toasts(JamSessionController session) {
  final shown = <String>[];
  final sub = session.notices.listen((n) => shown.add(n.message));
  addTearDown(sub.cancel);
  return shown;
}

Future<JamSessionController> _pump(
  WidgetTester tester,
  JamEngine engine, {
  bool screenReader = false,
  double textScale = 1,
}) async {
  final session = testSession();
  tester.view.physicalSize =
      const Size(402, 874) * tester.view.devicePixelRatio;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    JamSession(
      controller: session,
      child: MaterialApp(
        theme: jamDarkTheme(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              accessibleNavigation: screenReader,
              textScaler: TextScaler.linear(textScale),
            ),
            child: Scaffold(
              body: ChatPanel(engine: engine, selfName: 'Bibek'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  return session;
}

Finder get _mic => find.byType(JamVoiceMicButton);

/// Holds the mic past the 250 ms threshold; returns the gesture, still down.
Future<TestGesture> _hold(WidgetTester tester) async {
  final gesture = await tester.startGesture(tester.getCenter(_mic));
  await tester.pump(const Duration(milliseconds: 260));
  await tester.pump();
  await tester.pump();
  return gesture;
}

void main() {
  setUp(() {
    JamMicrophone.granted = () async => true;
    JamMicrophone.request = () async => JamPermissionOutcome.granted;
  });
  tearDown(JamMicrophone.reset);

  group('the composer', () {
    testWidgets('an empty draft holds the mic; typing swaps it for Send', (
      tester,
    ) async {
      await _pump(tester, _FakeGuest(_state(const [])));
      expect(_mic, findsOneWidget);
      expect(find.bySemanticsLabel(JamChatStrings.recordVoice), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'hi');
      await tester.pump();
      expect(_mic, findsNothing);
      expect(find.bySemanticsLabel(JamChatStrings.send), findsOneWidget);
      await tester.enterText(find.byType(EditableText), '');
      await tester.pump();
      expect(_mic, findsOneWidget);
    });

    for (final block in [
      JamVoiceBlock.voiceOff,
      JamVoiceBlock.muted,
      JamVoiceBlock.cannotRecord,
      JamVoiceBlock.unsupported,
    ]) {
      testWidgets('no mic while ${block.name}', (tester) async {
        await _pump(tester, _FakeGuest(_state(const [], voiceBlock: block)));
        expect(_mic, findsNothing);
      });
    }

    testWidgets('hold to record: the recording row, then release sends', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final gesture = await _hold(tester);
      expect(engine.starts, 1);
      expect(find.byType(JamVoiceRecordingStrip), findsOneWidget);
      expect(find.text(JamChatStrings.slideToCancel), findsOneWidget);
      engine.recording.value = const JamVoiceRecordingState(
        phase: JamVoiceRecordingPhase.recording,
        elapsed: Duration(seconds: 12),
        level: 0.4,
      );
      await tester.pump();
      expect(find.text('0:12'), findsOneWidget);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(engine.finishes, 1);
      expect(engine.cancels, 0);
      expect(find.byType(JamVoiceRecordingStrip), findsNothing);
    });

    testWidgets('slide left to cancel', (tester) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final gesture = await _hold(tester);
      await gesture.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(find.text(JamChatStrings.releaseToCancel), findsOneWidget);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(engine.cancels, 1);
      expect(engine.finishes, 0);
    });

    testWidgets('a tap says to hold', (tester) async {
      final engine = _FakeGuest(_state(const []));
      final session = await _pump(tester, engine);
      final toasts = _toasts(session);
      await tester.tap(_mic);
      await tester.pump();
      expect(engine.starts, 0);
      expect(toasts, [JamChatStrings.holdToRecord]);
    });

    testWidgets('with a screen reader: tap starts, tap sends, Cancel cancels', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine, screenReader: true);
      await tester.tap(_mic);
      await tester.pump();
      await tester.pump();
      expect(engine.starts, 1);
      expect(
        find.bySemanticsLabel(JamChatStrings.recordingSpoken),
        findsOneWidget,
      );
      await tester.tap(_mic);
      await tester.pump();
      await tester.pump();
      expect(engine.finishes, 1);

      await tester.tap(_mic);
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text(JamChatStrings.cancelRecording));
      await tester.pump();
      await tester.pump();
      expect(engine.cancels, 1);
    });

    for (final (result, copy) in [
      (JamVoiceStartResult.busy, JamChatStrings.outboxFull),
      (JamVoiceStartResult.inCall, JamChatStrings.recordInCall),
      (JamVoiceStartResult.failed, JamChatStrings.recordFailed),
    ]) {
      testWidgets('a start answered ${result.name} says so', (tester) async {
        final engine = _FakeGuest(_state(const []))..startAnswer = result;
        final session = await _pump(tester, engine);
        final toasts = _toasts(session);
        final gesture = await _hold(tester);
        expect(toasts, [copy]);
        expect(find.byType(JamVoiceRecordingStrip), findsNothing);
        await gesture.up();
        await tester.pump();
        expect(engine.finishes, 0);
        expect(engine.cancels, 0);
      });
    }

    for (final (end, copy) in [
      (JamVoiceRecordingEnd.tooShort, JamChatStrings.holdToRecord),
      (JamVoiceRecordingEnd.limitSent, JamChatStrings.voiceLimit),
      (JamVoiceRecordingEnd.interrupted, JamChatStrings.recordingStopped),
      (JamVoiceRecordingEnd.revoked, JamChatStrings.voiceRevoked),
      (JamVoiceRecordingEnd.failed, JamChatStrings.recordFailed),
      (JamVoiceRecordingEnd.backgrounded, null),
    ]) {
      testWidgets('a recording that ends ${end.name} '
          '${copy == null ? 'says nothing' : 'says so'}', (tester) async {
        final engine = _FakeGuest(_state(const []));
        final session = await _pump(tester, engine);
        final toasts = _toasts(session);
        final gesture = await _hold(tester);
        engine.recording.value = JamVoiceRecordingState.idle;
        engine.ends.add(end);
        await tester.pump();
        await tester.pump();
        expect(toasts, [?copy]);
        expect(find.byType(JamVoiceRecordingStrip), findsNothing);
        // Letting go afterwards sends nothing more.
        await gesture.up();
        await tester.pump();
        await tester.pump();
        expect(engine.finishes, 0);
      });
    }

    testWidgets('the panel going away under the finger throws the note away', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final gesture = await _hold(tester);
      expect(engine.starts, 1);
      // The sheet closes while the mic is held (Back, a second finger on
      // Done): nothing may go on recording with nothing on screen.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(engine.cancels, 1);
      expect(engine.finishes, 0);
      await gesture.up();
      await tester.pump();
      expect(engine.finishes, 0);
    });

    testWidgets('a screen reader’s recording is thrown away with its panel', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine, screenReader: true);
      await tester.tap(_mic);
      await tester.pump();
      await tester.pump();
      expect(engine.starts, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(engine.cancels, 1);
      expect(engine.finishes, 0);
    });

    testWidgets('a second finger on the mic leaves the first one’s hold', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final first = await _hold(tester);
      final second = await tester.startGesture(
        tester.getCenter(_mic),
        pointer: 7,
      );
      await tester.pump();
      // The system takes the first touch away: that hold is a cancel.
      await first.cancel();
      await tester.pump();
      await tester.pump();
      expect(engine.cancels, 1);
      expect(engine.finishes, 0);
      await second.up();
      await tester.pump();
    });

    testWidgets('at 2× text the hint wraps rather than being cut short', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine, textScale: 2);
      final gesture = await _hold(tester);
      for (final hint in [
        JamChatStrings.slideToCancel,
        JamChatStrings.releaseToCancel,
      ]) {
        if (hint == JamChatStrings.releaseToCancel) {
          await gesture.moveBy(const Offset(-120, 0));
          await tester.pump();
        }
        final paragraph = tester.renderObject<RenderParagraph>(find.text(hint));
        expect(paragraph.didExceedMaxLines, isFalse, reason: hint);
      }
      expect(tester.takeException(), isNull);
      await gesture.up();
      await tester.pump();
      await tester.pump();
    });

    testWidgets('an end this panel did not start says nothing', (tester) async {
      final engine = _FakeGuest(_state(const []));
      final session = await _pump(tester, engine);
      final toasts = _toasts(session);
      engine.ends.add(JamVoiceRecordingEnd.interrupted);
      await tester.pump();
      expect(toasts, isEmpty);
    });
  });

  group('the microphone', () {
    testWidgets('not allowed yet: the ask instead of recording', (
      tester,
    ) async {
      var asked = 0;
      JamMicrophone.granted = () async => false;
      JamMicrophone.request = () async {
        asked++;
        return JamPermissionOutcome.granted;
      };
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final gesture = await _hold(tester);
      await gesture.up();
      await tester.pump();
      expect(asked, 1);
      expect(engine.starts, 0);
      expect(find.byType(JamVoiceRecordingStrip), findsNothing);
    });

    testWidgets('refused: says so', (tester) async {
      JamMicrophone.granted = () async => false;
      JamMicrophone.request = () async => JamPermissionOutcome.denied;
      final session = await _pump(tester, _FakeGuest(_state(const [])));
      final toasts = _toasts(session);
      final gesture = await _hold(tester);
      await gesture.up();
      await tester.pump();
      expect(toasts, [JamPermissionCopy.microphoneDenied]);
    });

    testWidgets('refused for good: Open Settings', (tester) async {
      JamMicrophone.granted = () async => false;
      JamMicrophone.request = () async =>
          JamPermissionOutcome.permanentlyDenied;
      await _pump(tester, _FakeGuest(_state(const [])));
      final gesture = await _hold(tester);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text(JamPermissionCopy.microphoneBlockedTitle), findsOne);
      expect(find.text(JamPermissionCopy.microphoneBlockedBody), findsOne);
      expect(find.text(JamPermissionCopy.openSettings), findsOne);
      await tester.tap(find.text(JamDialogStrings.cancel));
      await tester.pumpAndSettle();
    });

    testWidgets('the engine says the OS refused: the same flow', (
      tester,
    ) async {
      var asked = 0;
      JamMicrophone.request = () async {
        asked++;
        return JamPermissionOutcome.denied;
      };
      final engine = _FakeGuest(_state(const []))
        ..startAnswer = JamVoiceStartResult.micDenied;
      await _pump(tester, engine);
      final gesture = await _hold(tester);
      await gesture.up();
      await tester.pump();
      expect(asked, 1);
    });
  });

  group('voice bubbles', () {
    testWidgets('play and stop through the engine; said as a voice message', (
      tester,
    ) async {
      final mia = _voice(1, 'p_mia', name: 'Mia');
      final engine = _FakeGuest(_state([mia]));
      await _pump(tester, engine);
      expect(find.byType(JamVoiceBubble), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('^Voice message from Mia, 12 seconds')),
        findsOneWidget,
      );
      await tester.tap(find.byIcon(CupertinoIcons.play_fill));
      expect(engine.played, [mia.key]);

      engine.playback.value = JamVoicePlayback(
        key: mia.key,
        phase: JamVoicePlaybackPhase.loading,
        durationUs: 12000000,
      );
      await tester.pump();
      expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);

      engine.playback.value = JamVoicePlayback(
        key: mia.key,
        phase: JamVoicePlaybackPhase.playing,
        positionUs: 3000000,
        durationUs: 12000000,
      );
      await tester.pump();
      expect(find.text('0:03'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.stop_fill));
      expect(engine.stops, 1);

      engine.playback.value = JamVoicePlayback(
        key: mia.key,
        phase: JamVoicePlaybackPhase.failed,
      );
      await tester.pump();
      expect(find.text(JamChatStrings.voicePlayFailed), findsOneWidget);
    });

    testWidgets('one no longer held: no button, not tappable', (tester) async {
      final engine = _FakeGuest(
        _state([_voice(1, 'p_mia', name: 'Mia', unavailable: true)]),
      );
      await _pump(tester, engine);
      expect(find.text(JamChatStrings.voiceUnavailable), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);
    });

    testWidgets('a phone that cannot play: the fallback, and why', (
      tester,
    ) async {
      final engine = _FakeGuest(
        _state([_voice(1, 'p_mia', name: 'Mia')], canPlayVoice: false),
      );
      await _pump(tester, engine);
      expect(find.text('Voice message (0:12)'), findsOneWidget);
      expect(find.text(JamChatStrings.voiceCannotPlayHere), findsOneWidget);
    });

    testWidgets('a voice message has no Copy', (tester) async {
      final engine = _FakeGuest(_state([_voice(1, 'p_mia', name: 'Mia')]));
      await _pump(tester, engine);
      await tester.longPress(find.byType(JamVoiceBubble));
      await tester.pumpAndSettle();
      expect(find.text(JamChatStrings.copy), findsNothing);
      expect(find.text(JamReportStrings.report), findsOneWidget);
      expect(find.text(JamReportStrings.block('Mia')), findsOneWidget);
    });
  });

  group('report and block', () {
    testWidgets('Report asks why, then sends and says so', (tester) async {
      final engine = _FakeGuest(
        _state([_text(7, 'p_mia', 'buy followers now', name: 'Mia')]),
      );
      final session = await _pump(tester, engine);
      final toasts = _toasts(session);
      await tester.longPress(find.text('buy followers now'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamReportStrings.report));
      await tester.pumpAndSettle();
      expect(find.text(JamReportStrings.reasonTitle), findsOneWidget);
      expect(find.text(JamReportStrings.abuse), findsOneWidget);
      expect(find.text(JamReportStrings.other), findsOneWidget);
      await tester.tap(find.text(JamReportStrings.spam));
      await tester.pumpAndSettle();
      expect(engine.reported, [(7, JamReportReason.spam)]);
      expect(toasts, [JamReportStrings.sent]);
    });

    for (final (result, copy) in [
      (JamReportResult.busy, JamReportStrings.busy),
      (JamReportResult.notConnected, JamReportStrings.failed),
      (JamReportResult.timeout, JamReportStrings.failed),
    ]) {
      test('a report answered ${result.name}', () {
        expect(jamReportResultCopy(result), copy);
      });
    }

    testWidgets('neither on the host’s messages nor on mine', (tester) async {
      final engine = _FakeGuest(
        _state([_text(1, JamPermissions.hostPeerId, 'welcome', name: 'Theo')]),
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('welcome'));
      await tester.pumpAndSettle();
      expect(find.text(JamReportStrings.report), findsNothing);
      expect(find.textContaining('Block'), findsNothing);
    });

    testWidgets('Block asks first, says what it means, then blocks', (
      tester,
    ) async {
      final engine = _FakeGuest(
        _state([_text(3, 'p_mia', 'hey', name: 'Mia')]),
      );
      final session = await _pump(tester, engine);
      final toasts = _toasts(session);
      await tester.longPress(find.text('hey'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamReportStrings.block('Mia')));
      await tester.pumpAndSettle();
      expect(find.text(JamReportStrings.blockTitle('Mia')), findsOneWidget);
      expect(find.text(JamReportStrings.blockBody('Mia')), findsOneWidget);
      expect(
        JamReportStrings.blockBody('Mia'),
        'You won’t see Mia’s messages or hear them talk until you leave this '
        'jam. Mia won’t be told.',
      );
      await tester.tap(find.text(JamReportStrings.blockConfirm));
      await tester.pumpAndSettle();
      expect(engine.blockedIds, ['p_mia']);
      expect(toasts, ['Mia is blocked.']);
    });

    testWidgets('Cancel blocks no one', (tester) async {
      final engine = _FakeGuest(
        _state([_text(3, 'p_mia', 'hey', name: 'Mia')]),
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('hey'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamReportStrings.block('Mia')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamReportStrings.cancel));
      await tester.pumpAndSettle();
      expect(engine.blockedIds, isEmpty);
    });

    testWidgets('the menu item names the person', (tester) async {
      final engine = _FakeGuest(
        _state([_text(3, 'p_mia', 'hey', name: 'Mia')]),
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('hey'));
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(JamMenuRow, JamReportStrings.block('Mia')),
        findsOneWidget,
      );
    });
  });

  test('the off-room toast says what a voice message is', () {
    expect(
      jamChatPreview(_voice(1, 'p_mia', durationUs: 12000000)),
      'Voice message (0:12)',
    );
  });
}
