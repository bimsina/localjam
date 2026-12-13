/// The host's Reports sheet (VOICE.md, "Host: switches and reports"):
/// newest first, who reported what, why and when, the message as it was,
/// and a "•••" with only what applies, then Dismiss. Opening it marks the
/// reports seen. Against a fake host, so every report is on cue.
library;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/design/theme.dart';
import 'package:localjam_app/src/state/session_controller.dart';
import 'package:localjam_app/src/widgets/chat_sheet.dart' show JamChatStrings;
import 'package:localjam_app/src/widgets/menu.dart';
import 'package:localjam_app/src/widgets/report_block.dart';
import 'package:localjam_app/src/widgets/reports_sheet.dart';
import 'package:localjam_app/src/widgets/voice_bubble.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart'
    show ElevatedButton, MaterialApp, Scaffold;

import '../harness.dart';

class _FakeHost implements JamHostEngine {
  _FakeHost(List<JamReport> reports, {this.entries = const []})
    : state = ValueNotifier(
        JamReportsState(
          reports: reports,
          unseen: reports.where((r) => !r.seen).length,
        ),
      );

  final ValueNotifier<JamReportsState> state;
  final List<JamChatEntry> entries;
  int seenCalls = 0;
  final List<int> dismissed = [];
  final List<(String, String, bool?)> overrides = [];
  final List<JamChatEntry> removed = [];
  final List<String> played = [];

  @override
  final List<PeerInfo> peers = const [
    PeerInfo(peerId: 'p_mia', clientName: 'Mia', clientKind: 'flutter'),
    PeerInfo(peerId: 'p_sam', clientName: 'Sam', clientKind: 'flutter'),
  ];

  @override
  String get selfPeerId => JamPermissions.hostPeerId;

  @override
  JamPermissions get permissions => const JamPermissions.initial();

  @override
  ValueListenable<JamSessionEndReason?> get sessionEnded => ValueNotifier(null);

  @override
  Stream<JamHostEvent> get events => const Stream.empty();

  @override
  Stream<JamPermissions> get permissionUpdates => const Stream.empty();

  @override
  ValueListenable<JamChatState> get chat => ValueNotifier(
    JamChatState(
      supported: true,
      entries: entries,
      voiceSupported: true,
      canPlayVoice: true,
    ),
  );

  @override
  ValueListenable<JamTalkState> get talk => ValueNotifier(
    const JamTalkState(
      supported: true,
      canHear: true,
      block: JamTalkBlock.none,
    ),
  );

  @override
  ValueListenable<JamVoicePlayback> get voicePlayback =>
      ValueNotifier(JamVoicePlayback.idle);

  @override
  Future<void> playVoice(JamChatEntry entry) async => played.add(entry.key);

  @override
  ValueListenable<JamReportsState> get reports => state;

  @override
  void markReportsSeen() {
    seenCalls++;
    state.value = JamReportsState(
      reports: [
        for (final r in state.value.reports)
          JamReport(
            id: r.id,
            at: r.at,
            reporterPeerId: r.reporterPeerId,
            reporterName: r.reporterName,
            targetPeerId: r.targetPeerId,
            targetName: r.targetName,
            targetPresent: r.targetPresent,
            message: r.message,
            chatId: r.chatId,
            messageStillPosted: r.messageStillPosted,
            reason: r.reason,
            seen: true,
          ),
      ],
    );
  }

  @override
  void dismissReport(int id) {
    dismissed.add(id);
    state.value = JamReportsState(
      reports: [
        for (final r in state.value.reports)
          if (r.id != id) r,
      ],
    );
  }

  @override
  void setPeerCanChat(String peerId, bool? allowed) =>
      overrides.add(('messages', peerId, allowed));

  @override
  void setPeerCanSendVoice(String peerId, bool? allowed) =>
      overrides.add(('voice', peerId, allowed));

  @override
  void setPeerCanTalk(String peerId, bool? allowed) =>
      overrides.add(('talk', peerId, allowed));

  @override
  Future<bool> removeChat(JamChatEntry entry) async {
    removed.add(entry);
    return true;
  }

  @override
  bool kickKeepsOut(String peerId) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final DateTime _at = DateTime(2026, 11, 28, 21, 41);

JamChatEntry _textEntry(int id, String text) => JamChatEntry(
  key: 'm:$id',
  id: id,
  from: 'p_mia',
  name: 'Mia',
  at: _at,
  text: text,
  delivery: JamChatDelivery.sent,
  mine: false,
);

JamChatEntry _voiceEntry(int id) => JamChatEntry(
  key: 'm:$id',
  id: id,
  kind: ChatMessage.voiceKind,
  from: 'p_mia',
  name: 'Mia',
  at: _at,
  text: ChatText.voiceFallback(8000000),
  delivery: JamChatDelivery.sent,
  mine: false,
  media: const JamChatMedia(
    id: 'v1',
    mime: 'audio/mp4',
    sizeBytes: 16000,
    durationUs: 8000000,
  ),
);

JamReport _report(
  int id, {
  JamChatEntry? message,
  bool stillPosted = true,
  bool present = true,
  JamReportReason reason = JamReportReason.spam,
  bool seen = false,
}) => JamReport(
  id: id,
  at: _at.add(Duration(minutes: id)),
  reporterPeerId: 'p_sam',
  reporterName: 'Sam',
  targetPeerId: 'p_mia',
  targetName: 'Mia',
  targetPresent: present,
  message: message,
  chatId: message?.id,
  messageStillPosted: message != null && stillPosted,
  reason: reason,
  seen: seen,
);

Future<void> _open(WidgetTester tester, _FakeHost host) async {
  final session = testSession();
  tester.view.physicalSize =
      const Size(402, 874) * tester.view.devicePixelRatio;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    JamSession(
      controller: session,
      child: MaterialApp(
        theme: jamDarkTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () =>
                  showReportsSheet(context, host, selfName: 'Bibek'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  test('the Reports row says how many, and how many are new, as text', () {
    expect(JamReportStrings.reportsValue(3, 0), '3');
    expect(JamReportStrings.reportsValue(3, 2), '2 new');
  });

  testWidgets('newest first: who, what, why and when; opening marks them '
      'seen', (tester) async {
    final message = _textEntry(9, 'buy followers now');
    final host = _FakeHost(
      [_report(2, reason: JamReportReason.abuse), _report(1, message: message)],
      entries: [message],
    );
    await _open(tester, host);
    expect(host.seenCalls, 1);
    expect(host.state.value.unseen, 0);
    final person = find.text('Sam reported Mia');
    final about = find.text('Sam reported a message from Mia');
    expect(person, findsOneWidget);
    expect(about, findsOneWidget);
    expect(tester.getTopLeft(person).dy, lessThan(tester.getTopLeft(about).dy));
    expect(find.textContaining(JamReportStrings.abuse), findsOneWidget);
    expect(find.textContaining(JamReportStrings.spam), findsOneWidget);
    expect(find.textContaining('9:43 PM'), findsOneWidget);
    // The message as it was.
    expect(find.text('buy followers now'), findsOneWidget);
  });

  testWidgets('a reported voice message plays while it is still posted', (
    tester,
  ) async {
    final voice = _voiceEntry(4);
    final host = _FakeHost([_report(1, message: voice)], entries: [voice]);
    await _open(tester, host);
    expect(find.byType(JamVoiceBubble), findsOneWidget);
    await tester.tap(find.byIcon(CupertinoIcons.play_fill));
    expect(host.played, [voice.key]);
  });

  testWidgets('a reported voice message is said as one, with its length', (
    tester,
  ) async {
    final voice = _voiceEntry(4);
    final host = _FakeHost([_report(1, message: voice)], entries: [voice]);
    await _open(tester, host);
    expect(
      find.bySemanticsLabel(RegExp(r'^Voice message from Mia, 8 seconds')),
      findsOneWidget,
    );
    expect(
      tester.getSemantics(
        find.bySemanticsLabel(RegExp(r'^Voice message from Mia')),
      ),
      isSemantics(hint: JamChatStrings.voicePlayHint, hasTapAction: true),
    );
  });

  testWidgets('one since deleted: no longer available', (tester) async {
    final voice = _voiceEntry(4);
    final host = _FakeHost([_report(1, message: voice, stillPosted: false)]);
    await _open(tester, host);
    expect(find.text(JamChatStrings.voiceUnavailable), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);
  });

  testWidgets('the menu: only what applies, then Dismiss', (tester) async {
    final message = _textEntry(9, 'buy followers now');
    final host = _FakeHost([_report(1, message: message)], entries: [message]);
    await _open(tester, host);
    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    for (final title in [
      JamReportStrings.deleteMessage,
      JamReportStrings.turnOffMessages('Mia'),
      JamReportStrings.turnOffVoice('Mia'),
      JamReportStrings.turnOffTalk('Mia'),
      JamReportStrings.remove('Mia'),
      JamReportStrings.dismiss,
    ]) {
      expect(find.widgetWithText(JamMenuRow, title), findsOneWidget);
    }
    await tester.tap(find.text(JamReportStrings.turnOffVoice('Mia')));
    await tester.pumpAndSettle();
    expect(host.overrides, [('voice', 'p_mia', false)]);

    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    await tester.tap(find.text(JamReportStrings.deleteMessage));
    await tester.pumpAndSettle();
    expect(host.removed, [message]);

    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    // A long menu in a half-height sheet scrolls within its band.
    await tester.ensureVisible(find.text(JamReportStrings.dismiss));
    await tester.pumpAndSettle();
    await tester.tap(find.text(JamReportStrings.dismiss));
    await tester.pumpAndSettle();
    expect(host.dismissed, [1]);
    expect(find.text(JamReportStrings.noReports), findsOneWidget);
  });

  testWidgets('someone who left: Dismiss alone', (tester) async {
    final host = _FakeHost([_report(1, present: false)]);
    await _open(tester, host);
    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    expect(find.text(JamReportStrings.remove('Mia')), findsNothing);
    expect(find.text(JamReportStrings.turnOffMessages('Mia')), findsNothing);
    expect(find.text(JamReportStrings.deleteMessage), findsNothing);
    expect(find.text(JamReportStrings.dismiss), findsOneWidget);
  });

  testWidgets('Remove asks first', (tester) async {
    final host = _FakeHost([_report(1)]);
    await _open(tester, host);
    await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
    await tester.pumpAndSettle();
    await tester.tap(find.text(JamReportStrings.remove('Mia')));
    await tester.pumpAndSettle();
    expect(find.text('Remove Mia?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });
}
