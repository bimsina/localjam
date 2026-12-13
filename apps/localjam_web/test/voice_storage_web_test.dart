/// VOICE.md V34 in a real browser: playing a voice message, hearing Talk,
/// reporting and blocking leave `localStorage` and `sessionStorage` exactly
/// as they were (the page's own half; the engine keeps its blocks and clips
/// in memory). chat_storage_test.dart checks the source for the same.
/// `flutter test --platform chrome test/voice_storage_web_test.dart`.
@TestOn('browser')
library;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_web/src/join_target.dart';
import 'package:localjam_web/src/listener_app.dart';
import 'package:localjam_web/src/moderation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

import 'fake_room.dart';

/// Every entry of [storage], as it stands.
Map<String, String?> entriesOf(web.Storage storage) => {
  for (var i = 0; i < storage.length; i++)
    storage.key(i)!: storage.getItem(storage.key(i)!),
};

void main() {
  testWidgets('voice, Talk, a report and a block store nothing', (
    tester,
  ) async {
    web.window.localStorage.setItem('localjam.test.marker', 'before');
    addTearDown(
      () => web.window.localStorage.removeItem('localjam.test.marker'),
    );
    final local = entriesOf(web.window.localStorage);
    final session = entriesOf(web.window.sessionStorage);

    final room = FakeRoom(
      snapshot: const PlaybackSnapshot(
        rev: 3,
        status: PlaybackStatus.paused,
        mediaId: 'm_a',
        anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
      ),
    )..chat = voiceChat([message(1, 'hello'), voiceMessage(2)]);
    room.talk.value = floor([talker('p_2', 'Mia')]);
    tester.view.physicalSize = const Size(390 * 3, 1800 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ListenerApp(
        target: JoinTarget.fromPageUrl(
          Uri.parse('http://192.168.1.7:44100/join#v=1&token=t&name=Jam'),
        ),
        joiner: (_, _) async => room,
        defaultName: () async => 'Neon Walrus',
        saveName: (_) async {},
        unlockAudio: () {},
        openUrl: (_) {},
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Tap to listen'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Mia is talking'), findsOneWidget);

    await tester.ensureVisible(find.byIcon(CupertinoIcons.play_fill));
    await tester.tap(find.byIcon(CupertinoIcons.play_fill));
    await tester.pump();
    await tester.tap(find.text('hello'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ModerationCopy.report));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ModerationCopy.spam));
    await tester.pumpAndSettle();
    await tester.tap(find.text('hello'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Block Mia'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(ModerationCopy.blockAction));
    await tester.pumpAndSettle();
    expect(room.calls, containsAll(['play voice m:2', 'block p_2']));
    expect(room.calls, contains('report message 1 spam'));

    expect(entriesOf(web.window.localStorage), local);
    expect(entriesOf(web.window.sessionStorage), session);
    await tester.pumpWidget(const SizedBox());
  });
}
