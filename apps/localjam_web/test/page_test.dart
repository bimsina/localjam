/// The listener page's states against a faked room (docs/design/
/// WEB_GUEST.md "Web page behaviour"): landing, joining, the joined room
/// and its sync copy for every §3 state, controls only with
/// `control_playback` (§5.6), songs this browser cannot play, the nudge and
/// mute, and the ended and rejected screens — copy, never a spinner.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoActivityIndicator, CupertinoIcons;
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, kIsWeb;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_web/src/chat_section.dart';
import 'package:localjam_web/src/join_target.dart';
import 'package:localjam_web/src/listener_app.dart';
import 'package:localjam_web/src/moderation.dart';
import 'package:localjam_web/src/room.dart';
import 'package:localjam_web/src/room_page.dart';
import 'package:localjam_web/src/tab_claim.dart';
import 'package:localjam_web/src/talk_line.dart';
import 'package:localjam_web/src/voice_bubble.dart';
import 'package:localjam_web/src/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_room.dart';

final Uri pageUrl = Uri.parse(
  'http://192.168.1.7:44100/join#v=1&token=t0k3n&name=Road+Trip'
  '&host=192.168.1.7,192.168.43.1',
);

/// Pumps the page joined (on tap) to [room], or failing with [joinError].
class Harness {
  Harness({this.room, this.joinError, Uri? url, FakeTab? tab})
    : target = JoinTarget.fromPageUrl(url ?? pageUrl),
      tab = tab {
    tab?.log = events;
  }

  final FakeRoom? room;
  final Object? joinError;
  final JoinTarget target;

  /// This page's tab of a faked browser; none: no other tabs.
  final FakeTab? tab;
  final List<String> events = [];
  final List<Uri> opened = [];
  Completer<void>? holdJoin;

  Widget build() => ListenerApp(
    target: target,
    joiner: (joinUri, name) async {
      events.add('join $joinUri as $name');
      await holdJoin?.future;
      final error = joinError;
      if (error != null) throw error;
      return room!;
    },
    defaultName: () async => 'Neon Walrus',
    saveName: (name) async => events.add('save $name'),
    unlockAudio: () => events.add('unlock'),
    openUrl: opened.add,
    tabs: tab ?? TabClaim.none,
  );
}

Future<void> pumpPage(WidgetTester tester, Harness h) async {
  tester.view.physicalSize = const Size(390 * 3, 1800 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(h.build());
  await tester.pump();
}

Future<void> listen(WidgetTester tester) async {
  await tester.ensureVisible(find.text('Tap to listen'));
  await tester.pump();
  await tester.tap(find.text('Tap to listen'));
  await tester.pump();
  await tester.pump();
}

/// Ends the test cleanly: unmounts the room page and its ticker.
Future<void> unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
}

void main() {
  test('a face\'s colour is the app\'s: the same names in the same slots', () {
    // Pinned on both sides (apps/localjam_app test/widgets/avatar_test.dart
    // pins these exact names to these exact slots), so a person is one
    // colour on the page and on every phone in the jam. The page runs as
    // JavaScript, where the hash once came out wrong while the VM had it
    // right: `flutter test --platform chrome test/page_test.dart` checks
    // the compiled arithmetic too.
    const slots = {
      'Priya': 0,
      'Theo': 1,
      'Bibek': 2,
      'Sam': 4,
      'Maya': 5,
      'Mia': 6,
      'Zoë': 7,
    };
    for (final MapEntry(key: name, value: slot) in slots.entries) {
      expect(avatarColorIndex(name), slot, reason: name);
    }
  });

  group('JoinTarget', () {
    test('joins its own origin with the fragment\'s token and keeps every '
        'candidate for Open in app', () {
      final t = JoinTarget.fromPageUrl(pageUrl);
      expect(t.canJoin, isTrue);
      expect(t.jamName, 'Road Trip');
      expect(t.link!.hosts, ['192.168.1.7']);
      expect(t.link!.port, 44100);
      expect(t.link!.token, 't0k3n');
      expect(
        t.joinUri.toString(),
        startsWith('http://192.168.1.7:44100/join#'),
      );
      final app = JoinLink.fromUri(t.appLink!)!;
      expect(t.appLink!.scheme, 'localjam');
      expect(app.hosts, ['192.168.1.7', '192.168.43.1']);
      expect(app.port, 44100);
      expect(app.token, 't0k3n');
    });

    test('a page served at / reads the same fragment; the origin wins over '
        'a fragment that names other hosts', () {
      final t = JoinTarget.fromPageUrl(
        Uri.parse('http://10.0.0.2:5000/#v=1&token=abc&host=10.0.0.9'),
      );
      expect(t.link!.hosts, ['10.0.0.2']);
      expect(t.link!.port, 5000);
    });

    test('startup remembers the invitation and drops it from the address; a '
        'reload without it reads the remembered one', () {
      final opened = InviteStartup.resolve(pageUrl, null);
      expect(opened.page, pageUrl);
      expect(opened.remember, pageUrl.fragment);
      expect(
        opened.cleanAddress.toString(),
        'http://192.168.1.7:44100/join',
        reason: 'same path, no token',
      );

      final reloaded = InviteStartup.resolve(
        opened.cleanAddress!,
        opened.remember,
      );
      expect(reloaded.remember, isNull);
      expect(reloaded.cleanAddress, isNull);
      final target = JoinTarget.fromPageUrl(reloaded.page);
      expect(target.link!.token, 't0k3n');
      expect(target.jamName, 'Road Trip');
      expect(JoinLink.fromUri(target.appLink!)!.hosts, [
        '192.168.1.7',
        '192.168.43.1',
      ], reason: 'Open in app keeps every candidate after a reload');

      // A new link in the same tab replaces the remembered one.
      final other = Uri.parse('http://192.168.1.7:44100/join#v=1&token=n3w');
      final replaced = InviteStartup.resolve(other, opened.remember);
      expect(replaced.remember, other.fragment);
      expect(JoinTarget.fromPageUrl(replaced.page).link!.token, 'n3w');

      // A fragment that is no invitation is read as it is, never mixed
      // with a remembered one; nothing remembered is nothing to join.
      final junk = Uri.parse('http://192.168.1.7:44100/join#v=1&name=x');
      final kept = InviteStartup.resolve(junk, opened.remember);
      expect(kept.page, junk);
      expect(kept.cleanAddress, isNull);
      expect(
        JoinTarget.fromPageUrl(
          InviteStartup.resolve(opened.cleanAddress!, null).page,
        ).canJoin,
        isFalse,
      );
    });

    test('no token, or not http, is no invitation', () {
      for (final url in [
        'http://192.168.1.7:44100/join',
        'http://192.168.1.7:44100/join#v=1&name=x',
        'https://192.168.1.7/join#token=t',
        'file:///join#token=t',
      ]) {
        expect(
          JoinTarget.fromPageUrl(Uri.parse(url)).canJoin,
          isFalse,
          reason: url,
        );
      }
    });
  });

  testWidgets('landing: brand, the jam from the link, a generated name and '
      'one button; the tap unlocks audio before joining', (tester) async {
    final h = Harness(room: FakeRoom());
    h.holdJoin = Completer<void>();
    await pumpPage(tester, h);
    expect(find.text('LocalJam'), findsOneWidget);
    expect(find.text('Road Trip'), findsOneWidget);
    expect(find.text('Tap to listen'), findsOneWidget);
    expect(find.text('Open in app'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'Neon Walrus');

    await tester.enterText(find.byType(TextField), '  Bibek ');
    await listen(tester);
    expect(h.events.first, 'unlock', reason: 'inside the gesture');
    expect(h.events, contains('save Bibek'));
    expect(
      h.events.firstWhere((e) => e.startsWith('join')),
      'join http://192.168.1.7:44100/join#v=1&token=t0k3n&name=Road+Trip as '
      'Bibek',
    );
    // Joining: the button spins, nothing else to do.
    expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
    h.holdJoin!.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('Playing in sync'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('Open in app opens the localjam:// link with every candidate', (
    tester,
  ) async {
    final h = Harness(room: FakeRoom());
    await pumpPage(tester, h);
    await tester.tap(find.text('Open in app'));
    expect(h.opened.single.scheme, 'localjam');
    expect(h.opened.single.queryParameters['host'], '192.168.1.7,192.168.43.1');
  });

  testWidgets('a link without an invitation says so, with nothing to tap', (
    tester,
  ) async {
    final h = Harness(url: Uri.parse('http://192.168.1.7:44100/join'));
    await pumpPage(tester, h);
    expect(find.text('No invite in this link'), findsOneWidget);
    expect(find.text('Tap to listen'), findsNothing);
  });

  testWidgets('joined and synced: cover, title, artist, the sync line, '
      "who's here named after welcome.host", (tester) async {
    final h = Harness(room: FakeRoom());
    await pumpPage(tester, h);
    await listen(tester);
    expect(find.text('Road Trip'), findsOneWidget);
    expect(find.text('Hosted by Silky Puffin'), findsOneWidget);
    expect(find.text('Night Drive'), findsWidgets);
    expect(find.text('Kai'), findsOneWidget);
    expect(find.text('Playing in sync'), findsOneWidget);
    expect(find.text('0:42'), findsOneWidget);
    // Who's here: the host by name, you, the others.
    expect(find.text('Silky Puffin'), findsOneWidget);
    expect(find.text('Host'), findsOneWidget);
    expect(find.text('Neon Walrus'), findsOneWidget);
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Mia'), findsOneWidget);
    expect(find.text('Keep this page open', findRichText: true), findsNothing);
    expect(find.textContaining('Keep this page open'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('the generated name is selected on first tap, so typing '
      'replaces it', (tester) async {
    // It used to append: "Polka Yak" + "Web Tester" = "Polka YakWeb Tester".
    final h = Harness(room: FakeRoom());
    await pumpPage(tester, h);
    final field = tester.widget<TextField>(find.byType(TextField));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(
      field.controller!.selection,
      const TextSelection(baseOffset: 0, extentOffset: 'Neon Walrus'.length),
    );
    // Only the first time: a second tap places the caret as usual.
    await tester.tapAt(
      tester.getTopLeft(find.byType(TextField)) + const Offset(20, 20),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(field.controller!.selection.isCollapsed, isTrue);
  });

  testWidgets('an untagged song is its file name without the extension; a '
      'real title is never touched', (tester) async {
    final room = FakeRoom(
      queue: [
        track('m_a'),
        // A host that filled the title from the file name.
        track('m_b', title: 'm_b.mp3'),
        track('m_c', title: "Pappu Can't Dance.mp3 remix"),
      ],
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.text('m_a'), findsWidgets);
    expect(find.text('m_a.mp3'), findsNothing);
    expect(find.text('m_b'), findsWidgets);
    expect(find.text("Pappu Can't Dance.mp3 remix"), findsWidgets);
    expect(stripAudioExtension('Road.FLAC'), 'Road');
    expect(stripAudioExtension('notes.txt'), 'notes.txt');
    await unmount(tester);
  });

  testWidgets('a host that shares no name is "Host"', (tester) async {
    final room = FakeRoom()..hostPeer = null;
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.text('Hosted by Host'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('controls are hidden without control_playback (§5.6)', (
    tester,
  ) async {
    final room = FakeRoom(
      queue: [
        track('m_a', title: 'One'),
        track('m_b', title: 'Two'),
      ],
      prefetch: {'m_a': readyState, 'm_b': readyState},
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.bySemanticsLabel('Pause'), findsNothing);
    expect(find.bySemanticsLabel('Next'), findsNothing);
    expect(find.bySemanticsLabel('Previous'), findsNothing);
    await tester.tap(find.text('Two'));
    await tester.pump();
    expect(room.calls, isNot(contains('select m_b')));
    await unmount(tester);
  });

  testWidgets('…and shown with it: play/pause, skip and tap-to-select send '
      'requests', (tester) async {
    final room = FakeRoom(
      canControl: true,
      queue: [
        track('m_a', title: 'One'),
        track('m_b', title: 'Two'),
      ],
      prefetch: {'m_a': readyState, 'm_b': readyState},
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    await tester.tap(find.bySemanticsLabel('Pause'));
    await tester.tap(find.bySemanticsLabel('Next'));
    await tester.tap(find.bySemanticsLabel('Previous'));
    await tester.tap(find.text('Two'));
    await tester.pump();
    expect(room.calls, ['pause', 'next', 'previous', 'select m_b']);

    // A permissions change mid-jam takes them away again.
    room
      ..canControl = false
      ..changed();
    await tester.pump();
    expect(find.bySemanticsLabel('Next'), findsNothing);
    await unmount(tester);
  });

  testWidgets('a song this browser cannot decode is marked in the queue and '
      'said plainly when it is the current one', (tester) async {
    final room = FakeRoom(
      queue: [
        track('m_a', title: 'Ogg Song'),
        track('m_b', title: 'Fine'),
      ],
      prefetch: {
        'm_a': const JamPrefetchState(phase: JamPrefetchPhase.unplayable),
        'm_b': readyState,
      },
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.text("Can't play in this browser"), findsOneWidget);
    expect(find.text("Can't play this song in this browser"), findsOneWidget);
    // The next song is fine, and the room is not blocked by this one.
    room
      ..snapshot = const PlaybackSnapshot(
        rev: 4,
        status: PlaybackStatus.playing,
        mediaId: 'm_b',
        anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
      )
      ..changed();
    await tester.pump();
    expect(find.text('Playing in sync'), findsOneWidget);
    expect(find.text("Can't play in this browser"), findsOneWidget);
    await unmount(tester);
  });

  group('the sync line says every §3 state', () {
    Future<void> expectLine(
      WidgetTester tester,
      void Function(FakeRoom room) setUp,
      String line,
    ) async {
      final room = FakeRoom();
      setUp(room);
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      expect(find.text(line), findsOneWidget, reason: line);
      expect(find.byType(CupertinoActivityIndicator), findsNothing);
      await unmount(tester);
    }

    testWidgets('fetching, with progress', (tester) async {
      await expectLine(
        tester,
        (r) => r.prefetch = {
          'm_a': const JamPrefetchState(
            phase: JamPrefetchPhase.fetching,
            progress: 0.42,
          ),
        },
        'Getting this song… 42%',
      );
    });

    testWidgets('waiting for the host', (tester) async {
      await expectLine(
        tester,
        (r) => r.snapshot = const PlaybackSnapshot(
          rev: 1,
          status: PlaybackStatus.loading,
          mediaId: 'm_a',
        ),
        'Waiting for the host to play',
      );
      await expectLine(
        tester,
        (r) => r.snapshot = const PlaybackSnapshot(
          rev: 1,
          status: PlaybackStatus.paused,
          mediaId: 'm_a',
        ),
        'Paused by the host',
      );
      await expectLine(
        tester,
        (r) => r
          ..queue = []
          ..snapshot = PlaybackSnapshot.initial,
        'Waiting for the host to add music',
      );
    });

    testWidgets("the host's phone is asleep (§3.5)", (tester) async {
      await expectLine(
        tester,
        (r) => r
          ..hostAway = true
          ..connection = JamConnectionState.reconnecting,
        "The host's phone is asleep",
      );
    });

    testWidgets('reconnecting (§3.3)', (tester) async {
      await expectLine(
        tester,
        (r) => r.connection = JamConnectionState.reconnecting,
        'Reconnecting…',
      );
    });

    testWidgets('syncing (§4)', (tester) async {
      await expectLine(
        tester,
        (r) => r.clockSynced = false,
        'Syncing with the room…',
      );
    });

    testWidgets('the browser held the sound: one tap resumes it', (
      tester,
    ) async {
      final room = FakeRoom()
        ..outputSuspension = const JamOutputSuspension(
          JamOutputSuspendReason.interruption,
        );
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      expect(find.text('Sound paused on this page'), findsOneWidget);
      await tester.tap(find.text('Tap to resume'));
      expect(room.calls, ['resume']);
      await unmount(tester);
    });
  });

  testWidgets('the sync nudge moves in 10 ms steps within ±500 ms, and mute '
      'toggles this page only', (tester) async {
    final room = FakeRoom();
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.text('0 ms'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Earlier'));
    await tester.pump();
    expect(find.text('10 ms earlier'), findsOneWidget, reason: 'shown at once');
    expect(room.calls, isEmpty, reason: 'sent once the taps settle');
    await tester.pump(RoomPage.nudgeTapSettle);
    expect(room.calls.last, 'nudge 10000');
    expect(find.text('10 ms earlier'), findsOneWidget);
    room
      ..nudgeUs = -500000
      ..changed();
    await tester.pump();
    expect(find.text('500 ms later'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Later'));
    await tester.pump(RoomPage.nudgeTapSettle);
    expect(room.calls.last, 'nudge 10000', reason: 'at the bound: disabled');
    await tester.tap(find.text('Reset'));
    expect(room.calls.last, 'nudge 0', reason: 'a reset is sent at once');
    await tester.pump();

    await tester.tap(find.bySemanticsLabel('Mute'));
    await tester.pump();
    expect(room.calls.last, 'muted true');
    expect(find.bySemanticsLabel('Unmute'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('a run of nudge taps re-anchors once, and a slider drag at '
      'most a few times a second plus where it ends', (tester) async {
    final room = FakeRoom();
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    final earlier = find.bySemanticsLabel('Earlier');
    await tester.ensureVisible(earlier);
    for (var i = 0; i < 5; i++) {
      await tester.tap(earlier);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('50 ms earlier'), findsOneWidget);
    expect(room.calls, isEmpty);
    await tester.pump(RoomPage.nudgeTapSettle);
    expect(room.calls, ['nudge 50000']);

    room.calls.clear();
    final slider = find.byType(Slider);
    await tester.ensureVisible(slider);
    await tester.pump();
    final gesture = await tester.startGesture(tester.getCenter(slider));
    // 30 moves over 1.5 s: each one is a new value on screen.
    for (var i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(3, 0));
      await tester.pump(const Duration(milliseconds: 50));
    }
    final live = room.calls.where((c) => c.endsWith('(live)')).length;
    expect(live, inInclusiveRange(1, 6), reason: '${room.calls}');
    await gesture.up();
    await tester.pump();
    expect(room.calls.last, isNot(endsWith('(live)')), reason: 'stored');
    expect(room.calls.where((c) => !c.endsWith('(live)')), hasLength(1));
    await tester.pump(RoomPage.nudgeTapSettle);
    await unmount(tester);
  });

  testWidgets('buttons expose a tap action that assistive tech can press', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final room = FakeRoom();
    final h = Harness(room: room);
    await pumpPage(tester, h);
    final listenButton = find.bySemanticsLabel('Tap to listen');
    expect(
      tester
          .getSemantics(listenButton)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    tester.semantics.tap(find.semantics.byLabel('Tap to listen'));
    await tester.pump();
    await tester.pump();
    expect(h.events.first, 'unlock');
    expect(find.byType(RoomPage), findsOneWidget);

    final mute = find.bySemanticsLabel('Mute');
    expect(
      tester
          .getSemantics(mute)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    tester.semantics.tap(find.semantics.byLabel('Mute'));
    await tester.pump();
    expect(room.calls.last, 'muted true');
    await unmount(tester);
    semantics.dispose();
  });

  testWidgets('a double tap on Tap to listen starts one join', (tester) async {
    final h = Harness(room: FakeRoom())..holdJoin = Completer<void>();
    await pumpPage(tester, h);
    // An empty name: the join first asks for the generated one (an await).
    await tester.enterText(find.byType(TextField), '');
    await tester.ensureVisible(find.text('Tap to listen'));
    await tester.pump();
    await tester.tap(find.text('Tap to listen'));
    await tester.tap(find.text('Tap to listen'));
    await tester.pump();
    await tester.pump();
    expect(h.events.where((e) => e == 'unlock'), hasLength(1));
    expect(h.events.where((e) => e.startsWith('join')), hasLength(1));
    h.holdJoin!.complete();
    await tester.pump();
    await unmount(tester);
  });

  testWidgets('the sync line is announced when its state changes, not at '
      'every percent', (tester) async {
    final semantics = tester.ensureSemantics();
    final room = FakeRoom(
      prefetch: {
        'm_a': const JamPrefetchState(
          phase: JamPrefetchPhase.fetching,
          progress: 0.42,
        ),
      },
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    final line = find.bySemanticsLabel('Getting this song…');
    final data = tester.getSemantics(line).getSemanticsData();
    expect(data.flagsCollection.isLiveRegion, isTrue);
    room
      ..prefetch = {
        'm_a': const JamPrefetchState(
          phase: JamPrefetchPhase.fetching,
          progress: 0.43,
        ),
      }
      ..changed();
    await tester.pump();
    expect(find.text('Getting this song… 43%'), findsOneWidget);
    expect(tester.getSemantics(line).label, 'Getting this song…');
    await unmount(tester);
    semantics.dispose();
  });

  testWidgets('a failed song says "trying again" only while it is, then '
      'offers Try again', (tester) async {
    final room = FakeRoom(
      prefetch: {
        'm_a': const JamPrefetchState(
          phase: JamPrefetchPhase.failed,
          failures: 2,
          willRetry: true,
        ),
      },
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(find.text("Couldn't get this song. Trying again…"), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    room
      ..prefetch = {
        'm_a': const JamPrefetchState(
          phase: JamPrefetchPhase.failed,
          failures: 6,
        ),
      }
      ..changed();
    await tester.pump();
    expect(find.text("Couldn't get this song"), findsOneWidget);
    await tester.tap(find.text('Try again'));
    expect(room.calls, ['retry m_a']);
    await unmount(tester);
  });

  testWidgets('a song too long or too big for a browser says which', (
    tester,
  ) async {
    final room = FakeRoom(
      queue: [
        track('m_a', title: 'Two-Hour Mix'),
        track('m_b', title: 'Huge'),
      ],
      prefetch: {
        'm_a': const JamPrefetchState(
          phase: JamPrefetchPhase.unplayable,
          error: JamMediaStore.tooLong,
        ),
        'm_b': const JamPrefetchState(
          phase: JamPrefetchPhase.unplayable,
          error: JamMediaStore.tooLarge,
        ),
      },
    );
    await pumpPage(tester, Harness(room: room));
    await listen(tester);
    expect(
      find.text('This song is too long to play in a browser'),
      findsOneWidget,
    );
    expect(find.text('Too long to play in a browser'), findsOneWidget);
    expect(find.text('Too big to play in a browser'), findsOneWidget);
    await unmount(tester);
  });

  group('ended (§3.4, §5.6): copy, never a spinner', () {
    Future<void> expectEnded(
      WidgetTester tester,
      JamSessionEndReason reason,
      String title, {
      bool tryAgain = false,
      RejectReason? reject,
    }) async {
      final room = FakeRoom();
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      room
        ..endReason = reason
        ..rejectReason = reject
        ..changed();
      await tester.pump();
      expect(find.text(title), findsOneWidget, reason: '$reason');
      expect(find.byType(CupertinoActivityIndicator), findsNothing);
      expect(find.text('Try again'), tryAgain ? findsOneWidget : findsNothing);
      expect(find.byType(RoomPage), findsNothing);
      await unmount(tester);
    }

    testWidgets('the host ended the jam', (tester) async {
      await expectEnded(
        tester,
        JamSessionEndReason.hostEnded,
        'The jam has ended',
      );
    });

    testWidgets('a reason that is not the host ending it never says so', (
      tester,
    ) async {
      await expectEnded(
        tester,
        JamSessionEndReason.listenerFailed,
        'Listening stopped',
      );
      expect(
        find.text('The host ended the jam. Thanks for listening.'),
        findsNothing,
      );
    });

    testWidgets('the host disappeared: worth another try', (tester) async {
      await expectEnded(
        tester,
        JamSessionEndReason.hostGone,
        'The host disappeared',
        tryAgain: true,
      );
    });

    testWidgets('removed by the host', (tester) async {
      await expectEnded(tester, JamSessionEndReason.kicked, 'You were removed');
    });

    testWidgets('a reconnect refused (the room restarted)', (tester) async {
      await expectEnded(
        tester,
        JamSessionEndReason.rejected,
        'This jam has ended',
        reject: RejectReason.badToken,
      );
    });
  });

  group('rejected joins (§3.1): final, said plainly', () {
    Future<void> expectRejected(
      WidgetTester tester,
      RejectReason reason,
      String title, {
      bool tryAgain = false,
    }) async {
      final h = Harness(joinError: JamRejectedException(reason));
      await pumpPage(tester, h);
      await listen(tester);
      expect(find.text(title), findsOneWidget, reason: reason.wire);
      expect(find.byType(CupertinoActivityIndicator), findsNothing);
      expect(find.text('Try again'), tryAgain ? findsOneWidget : findsNothing);
      await unmount(tester);
    }

    testWidgets('bad token', (tester) async {
      await expectRejected(tester, RejectReason.badToken, 'This jam has ended');
    });

    testWidgets('full: the one reason worth another try', (tester) async {
      await expectRejected(
        tester,
        RejectReason.full,
        'This jam is full',
        tryAgain: true,
      );
    });

    testWidgets('version', (tester) async {
      await expectRejected(tester, RejectReason.version, "Can't join this jam");
    });

    testWidgets('kicked', (tester) async {
      await expectRejected(tester, RejectReason.kicked, 'You were removed');
    });

    testWidgets('a reason from a later version', (tester) async {
      await expectRejected(tester, RejectReason.unknown, "Couldn't join");
    });
  });

  testWidgets('an unreachable host offers Try again, which joins again', (
    tester,
  ) async {
    final h = Harness(joinError: TimeoutException('no host'));
    await pumpPage(tester, h);
    await listen(tester);
    expect(find.text("Couldn't reach the jam"), findsOneWidget);
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(h.events.where((e) => e == 'unlock'), hasLength(2));
    expect(h.events.where((e) => e.startsWith('join')), hasLength(2));
  });

  group('one listening tab: tabs share the clientId (§3.3 supersede)', () {
    Iterable<String> joins(Harness h) =>
        h.events.where((e) => e.startsWith('join'));

    testWidgets('another tab joining makes this one let go — it leaves, '
        'never reconnects, and Listen here takes the jam back', (tester) async {
      final browser = FakeBrowser();
      final other = browser.tab();
      final room = FakeRoom();
      final h = Harness(room: room, tab: browser.tab());
      await pumpPage(tester, h);
      await listen(tester);
      expect(find.byType(RoomPage), findsOneWidget);
      // Claimed in the tap, before connecting: a tab holding the jam lets
      // go before this one's hello reaches the host.
      expect(
        h.events.indexOf('claim'),
        lessThan(h.events.indexOf(joins(h).first)),
      );
      expect(other.heldElsewhere, isFalse);

      // The second tab claims it as it joins; the host drops this tab's
      // socket (same clientId). Before: this tab reconnected 0.5 s later
      // and dropped that one, forever.
      other.claim();
      await tester.pump();
      expect(room.calls, contains('leave'));
      expect(find.byType(RoomPage), findsNothing);
      expect(find.text(Copy.otherTabTitle), findsOneWidget);
      expect(find.text(Copy.otherTabMessage), findsOneWidget);
      room
        ..connection = JamConnectionState.reconnecting
        ..changed();
      await tester.pump();
      expect(joins(h), hasLength(1));
      expect(find.text(Copy.otherTabTitle), findsOneWidget);

      // Listen here: the audio unlocked in the tap, the jam claimed back
      // (the other tab lets go), joined again.
      room.connection = JamConnectionState.connected;
      await tester.tap(find.text(Copy.listenHere));
      await tester.pump();
      await tester.pump();
      expect(h.events.where((e) => e == 'unlock'), hasLength(2));
      expect(h.events.where((e) => e == 'claim'), hasLength(2));
      expect(joins(h), hasLength(2));
      expect(other.heldElsewhere, isTrue);
      expect(find.byType(RoomPage), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('a dropped connection lets go when another tab holds the '
        'jam (a frozen tab that missed the claim), and reconnects when '
        'none does', (tester) async {
      final browser = FakeBrowser();
      final room = FakeRoom();
      final h = Harness(room: room, tab: browser.tab());
      await pumpPage(tester, h);
      await listen(tester);
      // A plain drop: reconnecting, as before.
      room
        ..connection = JamConnectionState.reconnecting
        ..changed();
      await tester.pump();
      expect(find.text('Reconnecting…'), findsOneWidget);
      expect(room.calls, isNot(contains('leave')));
      room
        ..connection = JamConnectionState.connected
        ..changed();
      await tester.pump();
      // Another tab took the jam while this one was not listening.
      browser.claimUnheard();
      await tester.pump();
      expect(find.byType(RoomPage), findsOneWidget);
      room
        ..connection = JamConnectionState.reconnecting
        ..changed();
      await tester.pump();
      expect(room.calls, contains('leave'));
      expect(find.text(Copy.otherTabTitle), findsOneWidget);
      expect(joins(h), hasLength(1));
      await unmount(tester);
    });

    testWidgets('a claim while this tab is still joining: the join is left '
        'as it lands; on the landing page a claim changes nothing', (
      tester,
    ) async {
      final browser = FakeBrowser();
      final other = browser.tab();
      final room = FakeRoom();
      final h = Harness(room: room, tab: browser.tab())
        ..holdJoin = Completer<void>();
      await pumpPage(tester, h);
      other.claim();
      await tester.pump();
      expect(find.text('Tap to listen'), findsOneWidget);
      await listen(tester);
      expect(joins(h), hasLength(1));
      other.claim();
      await tester.pump();
      expect(find.text(Copy.otherTabTitle), findsOneWidget);
      h.holdJoin!.complete();
      await tester.pump();
      await tester.pump();
      expect(room.calls, contains('leave'));
      expect(find.byType(RoomPage), findsNothing);
      expect(find.text(Copy.otherTabTitle), findsOneWidget);
      await unmount(tester);
    });
  });

  testWidgets('the room survives the largest text sizes and a laptop width', (
    tester,
  ) async {
    final room = FakeRoom(
      canControl: true,
      queue: [
        for (var i = 0; i < 6; i++)
          track(
            'm_$i',
            title: 'A rather long song title number $i that wraps',
            artist: 'Somebody With A Long Name',
          ),
      ],
      prefetch: {'m_0': readyState},
      snapshot: const PlaybackSnapshot(
        rev: 1,
        status: PlaybackStatus.playing,
        mediaId: 'm_0',
        anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
      ),
    );
    for (final (size, scale) in [
      (const Size(320, 640), 2.0),
      (const Size(1440, 900), 1.0),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final h = Harness(room: room);
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(scale),
          ),
          child: h.build(),
        ),
      );
      await tester.pump();
      await listen(tester);
      expect(tester.takeException(), isNull, reason: '$size × $scale');
      expect(find.byType(RoomPage), findsOneWidget);
      await unmount(tester);
    }
  });

  test('RoomStatus.isProblem is false only when all is well or waiting', () {
    final room = FakeRoom();
    expect(RoomStatus.of(room).isProblem, isFalse);
    room.connection = JamConnectionState.reconnecting;
    expect(RoomStatus.of(room).isProblem, isTrue);
  });

  group('room chat (§6.7, CHAT.md "UI brief — web guest")', () {
    const paused = PlaybackSnapshot(
      rev: 3,
      status: PlaybackStatus.paused,
      mediaId: 'm_a',
      anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
    );

    /// A room with [chat], paused (no progress ticker), [songs] long.
    FakeRoom chatRoom(JamChatState chat, {int songs = 1}) => FakeRoom(
      snapshot: paused,
      queue: [
        for (var i = 0; i < songs; i++)
          track(i == 0 ? 'm_a' : 'm_$i', title: 'Song $i'),
      ],
    )..chat = chat;

    Future<FakeRoom> open(
      WidgetTester tester,
      JamChatState chat, {
      int songs = 1,
    }) async {
      final room = chatRoom(chat, songs: songs);
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      await tester.pump();
      return room;
    }

    Finder composer() => find.byType(TextField);

    testWidgets('a host before 1.4: no section, no button, nothing told', (
      tester,
    ) async {
      final room = await open(tester, JamChatState.unsupported);
      expect(find.text(ChatCopy.header), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^Chat')), findsNothing);
      expect(composer(), findsNothing);
      expect(room.visibility, isEmpty);
      await unmount(tester);
    });

    testWidgets('empty: the honest line, and the composer', (tester) async {
      await open(tester, const JamChatState(supported: true));
      expect(find.text(ChatCopy.header), findsOneWidget);
      expect(find.text(ChatCopy.emptyTitle), findsOneWidget);
      expect(find.text(ChatCopy.emptyMessage), findsOneWidget);
      expect(composer(), findsOneWidget);
      expect(find.text(ChatCopy.placeholder), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('bubbles: names by roster and role, runs, time lines, '
        'mine without a name, an unknown kind as a placeholder', (
      tester,
    ) async {
      final t = DateTime(2026, 11, 28, 21, 41);
      final room = chatRoom(
        JamChatState(
          supported: true,
          entries: [
            message(1, 'hey all', from: 'host', name: 'Old Host Name', at: t),
            message(2, 'first', at: t.add(const Duration(minutes: 1))),
            message(3, 'second', at: t.add(const Duration(minutes: 2))),
            message(4, 'cohost here', from: 'p_9', name: 'Sam', at: t),
            message(
              5,
              'mine',
              from: 'p_me',
              name: 'Neon Walrus',
              mine: true,
              at: t,
            ),
            message(6, 'later', at: t.add(const Duration(minutes: 20))),
            message(
              7,
              'gone',
              from: 'p_8',
              name: 'Theo',
              at: t.add(const Duration(minutes: 20)),
            ),
            message(
              8,
              'nameless',
              from: 'p_7',
              name: '',
              at: t.add(const Duration(minutes: 20)),
            ),
            message(
              9,
              'Voice message',
              kind: 'voice',
              at: t.add(const Duration(minutes: 21)),
            ),
            JamChatEntry(
              key: 'm:10',
              id: 10,
              kind: 'sticker',
              from: 'p_2',
              name: 'Mia',
              at: t.add(const Duration(minutes: 21)),
              delivery: JamChatDelivery.sent,
              mine: false,
            ),
          ],
        ),
      )..roles = {'p_9': JamRole.cohost};
      room.peers = const [
        PeerInfo(peerId: 'p_2', clientName: 'Mia', clientKind: 'flutter'),
        PeerInfo(peerId: 'p_9', clientName: 'Sam', clientKind: 'web'),
      ];
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      await tester.pump();

      // The live host name, with its role; a co-host by the document.
      expect(find.text('Silky Puffin · Host'), findsOneWidget);
      expect(find.text('Sam · Co-host'), findsOneWidget);
      // Mia's two messages within 5 minutes are one run: one name line…
      expect(find.text('first'), findsOneWidget);
      expect(find.text('second'), findsOneWidget);
      // …and "Mia" again only after the 20-minute gap and after Theo's
      // and Someone's (three name lines), plus the people list's row.
      expect(find.text('Mia'), findsNWidgets(4));
      // Mine: no name line ("Neon Walrus" is the people list's row only).
      expect(find.text('Neon Walrus'), findsOneWidget);
      // A sender who left: the snapshot; one with no name: "Someone".
      expect(find.text('Theo'), findsOneWidget);
      expect(find.text('Someone'), findsOneWidget);
      // Time lines: before the first, and after the 20-minute gap only.
      expect(find.text('9:41 PM'), findsOneWidget);
      expect(find.text('10:01 PM'), findsOneWidget);
      // Unknown kinds: the fallback, else the placeholder.
      expect(find.text('Voice message'), findsOneWidget);
      expect(find.text(ChatCopy.unknownKind), findsOneWidget);
      // Each bubble is one node: who, when, what.
      expect(find.bySemanticsLabel('Mia, 9:42 PM: first'), findsOneWidget);
      expect(find.bySemanticsLabel('You, 9:41 PM: mine'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('the composer: Send sends and clears, Shift+Enter is a new '
        'line, a blank draft sends nothing', (tester) async {
      final room = await open(tester, const JamChatState(supported: true));
      await tester.ensureVisible(composer());
      await tester.enterText(composer(), '   ');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel(ChatCopy.send));
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(room.calls.where((c) => c.startsWith('chat')), isEmpty);

      await tester.enterText(composer(), 'see you at');
      await tester.pump();
      // Shift+Enter: the browser hands Enter over as the Send action.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(room.calls.where((c) => c.startsWith('chat')), isEmpty);
      final field = tester.widget<TextField>(composer());
      expect(field.controller!.text, 'see you at\n');
      await tester.enterText(composer(), 'see you at\nthe chorus');

      // Enter: sent, the draft cleared, the bubble on its way.
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(room.calls, contains(r'chat see you at\nthe chorus'));
      expect(field.controller!.text, isEmpty);
      expect(find.text('see you at\nthe chorus'), findsOneWidget);
      expect(find.text(ChatCopy.sending), findsOneWidget);

      // The button too.
      await tester.enterText(composer(), 'and the bridge');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel(ChatCopy.send));
      await tester.pump();
      expect(room.calls, contains('chat and the bridge'));
      await unmount(tester);
    });

    testWidgets('a desktop Enter that commits an IME composition sends '
        'nothing', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final room = await open(tester, const JamChatState(supported: true));
      await tester.ensureVisible(composer());
      await tester.showKeyboard(composer());
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'にほん',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange(start: 0, end: 3),
        ),
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(room.calls.where((c) => c.startsWith('chat')), isEmpty);
      await unmount(tester);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('a phone keyboard\'s Send sends at once, the last word still '
        'composing (Gboard)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final room = await open(tester, const JamChatState(supported: true));
      await tester.ensureVisible(composer());
      await tester.showKeyboard(composer());
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'see you there',
          selection: TextSelection.collapsed(offset: 13),
          composing: TextRange(start: 8, end: 13),
        ),
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(room.calls, contains('chat see you there'));
      expect(tester.widget<TextField>(composer()).controller!.text, isEmpty);
      await unmount(tester);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('the counter shows at 50 left, and input stops at the cap', (
      tester,
    ) async {
      await open(tester, const JamChatState(supported: true));
      await tester.ensureVisible(composer());
      await tester.enterText(composer(), 'a' * 400);
      await tester.pump();
      expect(find.textContaining(' left'), findsNothing);
      await tester.enterText(composer(), 'a' * 460);
      await tester.pump();
      expect(find.text('40 left'), findsOneWidget);
      // A paste past the cap is cut to what fits.
      await tester.enterText(composer(), '${'a' * 460}${'😀' * 100}');
      await tester.pump();
      final text = tester.widget<TextField>(composer()).controller!.text;
      expect(ChatText.charactersLeft(text), 0);
      expect(text, '${'a' * 460}${'😀' * 40}');
      expect(find.text('0 left'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('blocked: the line instead of the composer, by reason', (
      tester,
    ) async {
      final room = await open(
        tester,
        const JamChatState(
          supported: true,
          sendBlock: JamChatSendBlock.chatOff,
        ),
      );
      expect(composer(), findsNothing);
      expect(find.text(ChatCopy.chatOff), findsOneWidget);
      room
        ..chat = const JamChatState(
          supported: true,
          sendBlock: JamChatSendBlock.muted,
        )
        ..changed();
      await tester.pump();
      expect(find.text(ChatCopy.muted), findsOneWidget);
      room
        ..chat = const JamChatState(
          supported: true,
          sendBlock: JamChatSendBlock.ended,
        )
        ..changed();
      await tester.pump();
      expect(composer(), findsNothing);
      expect(find.text(ChatCopy.muted), findsNothing);
      expect(find.text(ChatCopy.chatOff), findsNothing);
      // Unblocked again: the composer is back.
      room
        ..chat = const JamChatState(supported: true)
        ..changed();
      await tester.pump();
      expect(composer(), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('the unread count is text on the header button; the button '
        'scrolls to the chat, which then counts as seen', (tester) async {
      final room = await open(
        tester,
        JamChatState(supported: true, entries: [message(1, 'hi')], unread: 3),
        songs: 30,
      );
      // Below the fold: not visible, so the count stands.
      expect(room.chatVisible, isNot(isTrue));
      final button = find.byType(ChatButton);
      final count = find.descendant(of: button, matching: find.text('3'));
      expect(count, findsOneWidget);
      expect(find.bySemanticsLabel('Chat, 3 unread'), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(room.chatVisible, isTrue);
      expect(count, findsNothing);
      expect(find.bySemanticsLabel('Chat, 3 unread'), findsNothing);
      expect(
        tester.getRect(composer()).bottom,
        lessThanOrEqualTo(tester.view.physicalSize.height / 3),
      );
      // A hidden tab is not reading, nor a locked phone.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(room.chatVisible, isTrue, reason: 'a blurred window is visible');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(room.chatVisible, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(room.chatVisible, isTrue);
      // Scrolled away again: not visible.
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, 4000),
      );
      await tester.pumpAndSettle();
      expect(room.chatVisible, isFalse);
      await unmount(tester);
      await tester.pump();
    });

    testWidgets('blank padding above the chat is not the chat: the count '
        'stands until the newest message and the composer are on screen', (
      tester,
    ) async {
      // Seen in Chrome: a 2-song queue, the page at the top, and only the
      // section's empty top padding inside the viewport — yet the page
      // counted the chat as read, so no unread count ever showed.
      final room = chatRoom(
        JamChatState(
          supported: true,
          entries: [for (var i = 1; i <= 4; i++) message(i, 'm$i')],
          unread: 2,
        ),
        songs: 2,
      );
      await pumpPage(tester, Harness(room: room));
      tester.view.physicalSize = const Size(390 * 3, 400 * 3);
      await tester.pump();
      await listen(tester);
      await tester.pumpAndSettle();
      expect(room.chatVisible, isNot(isTrue));
      // The viewport ends 12 px into the section: its padding, nothing else.
      final sectionTop = tester.getTopLeft(find.byType(ChatSection)).dy;
      tester.view.physicalSize = Size(390 * 3, (sectionTop + 12) * 3);
      await tester.pumpAndSettle();
      final bottom = tester.view.physicalSize.height / 3;
      expect(tester.getTopLeft(find.byType(ChatSection)).dy, lessThan(bottom));
      expect(
        tester.getTopLeft(find.text(ChatCopy.header)).dy,
        greaterThanOrEqualTo(bottom),
      );
      expect(room.visibility, isNot(contains(true)));
      final count = find.descendant(
        of: find.byType(ChatButton),
        matching: find.text('2'),
      );
      expect(count, findsOneWidget);
      // The label and the oldest message on screen, the newest and the
      // composer not: where the next message lands is still out of sight.
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      final composerTop = tester.getTopLeft(composer()).dy;
      position.jumpTo(tester.getBottomLeft(find.text('m1')).dy - bottom + 4);
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(find.text('m1')).dy, lessThan(bottom));
      expect(tester.getTopLeft(find.text('m4')).dy, greaterThan(bottom));
      expect(room.visibility, isNot(contains(true)));
      expect(count, findsOneWidget);
      // The newest message and the top of the composer on screen: read.
      position.jumpTo(composerTop - bottom + 30);
      await tester.pumpAndSettle();
      expect(room.chatVisible, isTrue);
      expect(count, findsNothing);
      await unmount(tester);
      await tester.pump();
    });

    testWidgets('a new message keeps the end in view while it was', (
      tester,
    ) async {
      final room = await open(
        tester,
        JamChatState(supported: true, entries: [message(1, 'hi')]),
        songs: 30,
      );
      await tester.tap(find.byType(ChatButton));
      await tester.pumpAndSettle();
      final height = tester.view.physicalSize.height / 3;
      room
        ..chat = JamChatState(
          supported: true,
          entries: [
            message(1, 'hi'),
            for (var i = 2; i < 12; i++) message(i, 'line $i\nmore\nmore'),
          ],
        )
        ..changed();
      await tester.pumpAndSettle();
      expect(tester.getRect(composer()).bottom, lessThanOrEqualTo(height));
      await unmount(tester);
    });

    testWidgets('a new message keeps the end in view behind a failed one '
        'of yours', (tester) async {
      // Sent messages come in id order, unsent ones after them: the new
      // ones land before the failed one, so the last row never changes.
      const failed = JamChatEntry(
        key: 'n:lost',
        from: 'p_me',
        text: 'lost one',
        delivery: JamChatDelivery.failed,
        mine: true,
      );
      final room = await open(
        tester,
        JamChatState(supported: true, entries: [message(1, 'hi'), failed]),
        songs: 30,
      );
      await tester.tap(find.byType(ChatButton));
      await tester.pumpAndSettle();
      final height = tester.view.physicalSize.height / 3;
      room
        ..chat = JamChatState(
          supported: true,
          entries: [
            message(1, 'hi'),
            for (var i = 2; i < 12; i++) message(i, 'line $i\nmore\nmore'),
            failed,
          ],
        )
        ..changed();
      await tester.pumpAndSettle();
      expect(tester.getRect(composer()).bottom, lessThanOrEqualTo(height));
      await unmount(tester);
    });

    testWidgets('reading mid-chat, nothing slides out from above what you '
        'read', (tester) async {
      List<JamChatEntry> lines(int from, int to) => [
        for (var i = from; i <= to; i++) message(i, 'message $i'),
      ];
      final room = await open(
        tester,
        JamChatState(supported: true, entries: lines(1, 60)),
        songs: 30,
      );
      await tester.tap(find.byType(ChatButton));
      await tester.pumpAndSettle();
      // Up a little: the composer below the fold, the messages in view.
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, 400),
      );
      await tester.pumpAndSettle();
      final height = tester.view.physicalSize.height / 3;
      expect(tester.getRect(composer()).top, greaterThan(height));
      final reading = find.text('message 50');
      final before = tester.getTopLeft(reading);
      expect(before.dy, inInclusiveRange(0, height));
      room
        ..chat = JamChatState(supported: true, entries: lines(1, 61))
        ..changed();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(reading), before);
      // The engine letting the oldest go (its cap) moves nothing either.
      room
        ..chat = JamChatState(supported: true, entries: lines(2, 62))
        ..changed();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(reading), before);
      await unmount(tester);
    });

    testWidgets('reading with everything shown, the cap letting the oldest '
        'go moves nothing', (tester) async {
      List<JamChatEntry> lines(int from, int to) => [
        for (var i = from; i <= to; i++) message(i, 'message $i'),
      ];
      final room = await open(
        tester,
        JamChatState(supported: true, entries: lines(1, 60)),
      );
      await tester.ensureVisible(find.text(ChatCopy.showEarlier));
      await tester.tap(find.text(ChatCopy.showEarlier));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('message 20'));
      await tester.pumpAndSettle();
      final height = tester.view.physicalSize.height / 3;
      expect(tester.getRect(composer()).top, greaterThan(height));
      final reading = find.text('message 20');
      final before = tester.getTopLeft(reading);
      room
        ..chat = JamChatState(supported: true, entries: lines(2, 61))
        ..changed();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(reading), before);
      await unmount(tester);
    });

    testWidgets('two people with one name: the second is "Sam 2", as in the '
        'app', (tester) async {
      final room = chatRoom(
        JamChatState(
          supported: true,
          entries: [
            message(1, 'from the first', from: 'p_3', name: 'Sam'),
            message(
              2,
              'from the second',
              from: 'p_4',
              name: 'Sam',
              at: DateTime(2026, 11, 28, 21, 42),
            ),
          ],
        ),
      );
      room.peers = const [
        PeerInfo(peerId: 'p_4', clientName: 'Sam', clientKind: 'web'),
        PeerInfo(peerId: 'p_3', clientName: 'Sam', clientKind: 'flutter'),
      ];
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      await tester.pump();
      // By peer id, not list order: p_3 is Sam, p_4 is Sam 2.
      expect(find.text('Sam 2'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Sam 2, 9:42 PM: from the second'),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('Sam, 9:41 PM: from the first'),
        findsOneWidget,
      );
      final names = chatRosterNames(room);
      expect(names['host'], 'Silky Puffin');
      expect(names['p_me'], 'Neon Walrus');
      await unmount(tester);
    });

    testWidgets('a bubble reads in its own direction', (tester) async {
      await open(
        tester,
        JamChatState(
          supported: true,
          entries: [
            message(1, 'مرحبا بالجميع'),
            message(2, '12 — hello'),
            message(3, '👍'),
          ],
        ),
      );
      TextDirection? of(String text) =>
          tester.widget<Text>(find.text(text)).textDirection;
      expect(of('مرحبا بالجميع'), TextDirection.rtl);
      expect(of('12 — hello'), TextDirection.ltr);
      expect(of('👍'), isNull);
      await unmount(tester);
    });

    testWidgets('Send is gray while there is nothing to send, raspberry when '
        'there is', (tester) async {
      await open(tester, const JamChatState(supported: true));
      await tester.ensureVisible(composer());
      final c = colorsOf(tester.element(composer()));
      Color plate() {
        final box = tester.widget<AnimatedContainer>(
          find.descendant(
            of: find.bySemanticsLabel(ChatCopy.send),
            matching: find.byType(AnimatedContainer),
          ),
        );
        return (box.decoration! as BoxDecoration).color!;
      }

      expect(plate(), c.fill);
      await tester.enterText(composer(), 'hi');
      await tester.pumpAndSettle();
      expect(plate(), c.tintFilled);
      await unmount(tester);
    });

    testWidgets('muted, a failed message cannot be tried again', (
      tester,
    ) async {
      final room = await open(
        tester,
        const JamChatState(
          supported: true,
          sendBlock: JamChatSendBlock.muted,
          entries: [
            JamChatEntry(
              key: 'n:abc',
              from: 'p_me',
              text: 'lost one',
              delivery: JamChatDelivery.failed,
              mine: true,
            ),
          ],
        ),
      );
      await tester.ensureVisible(find.text('lost one'));
      await tester.tap(find.text('lost one'));
      await tester.pumpAndSettle();
      final item = find.ancestor(
        of: find.text(ChatCopy.tryAgain),
        matching: find.byType(PopupMenuItem<void>),
      );
      expect(tester.widget<PopupMenuItem<void>>(item).enabled, isFalse);
      await tester.tap(find.text(ChatCopy.tryAgain), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(room.calls, isNot(contains('retry chat n:abc')));
      await unmount(tester);
    });

    testWidgets('a failed message: tap for Try again or Delete', (
      tester,
    ) async {
      final room = await open(
        tester,
        const JamChatState(
          supported: true,
          entries: [
            JamChatEntry(
              key: 'n:abc',
              from: 'p_me',
              text: 'lost one',
              delivery: JamChatDelivery.failed,
              mine: true,
            ),
          ],
        ),
      );
      expect(find.text(ChatCopy.notSent), findsOneWidget);
      await tester.ensureVisible(find.text('lost one'));
      await tester.tap(find.text(ChatCopy.notSent));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ChatCopy.tryAgain));
      await tester.pumpAndSettle();
      expect(room.calls, contains('retry chat n:abc'));
      await tester.tap(find.text('lost one'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ChatCopy.delete));
      await tester.pumpAndSettle();
      expect(room.calls, contains('discard chat n:abc'));
      await unmount(tester);
    });

    testWidgets('a sent message: Copy for anyone\'s, Delete (confirmed) for '
        'one this page may remove', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final room = await open(
        tester,
        JamChatState(
          supported: true,
          entries: [
            message(6, 'from Mia'),
            message(7, 'my own', from: 'p_me', mine: true),
          ],
        ),
      );
      await tester.ensureVisible(find.text('my own'));
      await tester.tap(find.text('from Mia'));
      await tester.pumpAndSettle();
      expect(find.text(ChatCopy.delete), findsNothing);
      await tester.tap(find.text(ChatCopy.copy));
      await tester.pump();
      await tester.pump();
      // In a browser (`--platform chrome`) the page copies through the
      // DOM instead (copy_text_web.dart), not the platform channel.
      if (!kIsWeb) {
        expect(copied, ['from Mia']);
        // Said, for a moment.
        expect(find.text(ChatCopy.copied), findsOneWidget);
      }
      await tester.pumpAndSettle(const Duration(seconds: 2));
      expect(find.text(ChatCopy.copied), findsNothing);

      await tester.tap(find.text('my own'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ChatCopy.delete));
      await tester.pumpAndSettle();
      expect(find.text(ChatCopy.deleteTitle), findsOneWidget);
      expect(find.text(ChatCopy.deleteMessage), findsOneWidget);
      // Cancel first: nothing removed.
      await tester.tap(find.text(ChatCopy.cancel));
      await tester.pumpAndSettle();
      expect(room.calls.where((c) => c.startsWith('remove')), isEmpty);
      await tester.tap(find.text('my own'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ChatCopy.delete));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ChatCopy.delete).last);
      await tester.pumpAndSettle();
      expect(room.calls, contains('remove chat 7'));
      await unmount(tester);
    });

    testWidgets('the newest 50 show; "Show earlier" reveals the rest', (
      tester,
    ) async {
      await open(
        tester,
        JamChatState(
          supported: true,
          entries: [for (var i = 1; i <= 60; i++) message(i, 'message $i')],
        ),
      );
      expect(find.text('message 10'), findsNothing);
      expect(find.text('message 11'), findsOneWidget);
      await tester.ensureVisible(find.text(ChatCopy.showEarlier));
      await tester.tap(find.text(ChatCopy.showEarlier));
      await tester.pump();
      expect(find.text('message 1'), findsOneWidget);
      expect(find.text(ChatCopy.showEarlier), findsNothing);
      await unmount(tester);
    });

    testWidgets('large text: bubbles and the composer wrap, nothing clips', (
      tester,
    ) async {
      final room = chatRoom(
        JamChatState(
          supported: true,
          entries: [
            message(1, 'a fairly long message that has to wrap ' * 4),
            message(2, 'mine too', from: 'p_me', mine: true),
          ],
          unread: 120,
        ),
      );
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.2),
          ),
          child: Harness(room: room).build(),
        ),
      );
      await tester.pump();
      await listen(tester);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('99+'), findsOneWidget);
      await unmount(tester);
    });
  });
  group('voice messages, Talk, report and block (protocol 1.5, VOICE.md '
      '"UI brief — web guest")', () {
    const paused = PlaybackSnapshot(
      rev: 3,
      status: PlaybackStatus.paused,
      mediaId: 'm_a',
      anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
    );

    /// A paused room (no progress ticker) with [chat].
    Future<FakeRoom> open(
      WidgetTester tester,
      JamChatState chat, {
      JamTalkState? talk,
      void Function(FakeRoom room)? setUp,
    }) async {
      final room = FakeRoom(snapshot: paused)..chat = chat;
      if (talk != null) room.talk.value = talk;
      setUp?.call(room);
      await pumpPage(tester, Harness(room: room));
      await listen(tester);
      await tester.pump();
      return room;
    }

    Finder inChat(Finder finder) =>
        find.descendant(of: find.byType(ChatSection), matching: finder);
    Finder voiceBubble() => find.byType(VoiceBubble);
    Finder playButton() => find.bySemanticsLabel(VoiceCopy.play);
    Finder stopButton() => find.bySemanticsLabel(VoiceCopy.stop);
    Finder menuItem(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(PopupMenuItem<void>),
    );

    /// The played part of the bubble's track, as a fraction of it.
    double played(WidgetTester tester) => tester
        .widget<FractionallySizedBox>(
          find.descendant(
            of: voiceBubble(),
            matching: find.byType(FractionallySizedBox),
          ),
        )
        .widthFactor!;

    testWidgets('a voice bubble: play, its length counting up and the track '
        'filling, stop', (tester) async {
      final room = await open(tester, voiceChat([voiceMessage(1)]));
      await tester.ensureVisible(voiceBubble());
      // Idle: the play button, the whole length, an empty track.
      expect(voiceBubble(), findsOneWidget);
      expect(find.text('0:12'), findsOneWidget);
      expect(played(tester), 0);
      expect(find.byIcon(CupertinoIcons.play_fill), findsOneWidget);
      // Two nodes: the message (its menu) and its play button.
      expect(
        find.bySemanticsLabel('Mia, 9:41 PM: Voice message, 12 seconds'),
        findsOneWidget,
      );
      expect(playButton(), findsOneWidget);
      // The fallback text is for older clients, not shown here.
      expect(find.text('Voice message (0:12)'), findsNothing);

      await tester.tap(find.byIcon(CupertinoIcons.play_fill));
      await tester.pump();
      expect(room.calls, contains('play voice m:1'));
      expect(stopButton(), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.stop_fill), findsOneWidget);
      // The engine reports where it is: the length counts up, the track
      // fills.
      room.voicePlayback.value = const JamVoicePlayback(
        key: 'm:1',
        phase: JamVoicePlaybackPhase.playing,
        positionUs: 3400000,
        durationUs: 12000000,
      );
      await tester.pump();
      expect(find.text('0:03'), findsOneWidget);
      expect(played(tester), closeTo(3.4 / 12, 0.001));

      await tester.tap(find.byIcon(CupertinoIcons.stop_fill));
      await tester.pump();
      expect(room.calls, contains('stop voice'));
      expect(find.text('0:12'), findsOneWidget);
      expect(played(tester), 0);
      expect(playButton(), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('a voice bubble loading, failed, another one playing', (
      tester,
    ) async {
      final room = await open(
        tester,
        voiceChat([
          voiceMessage(1),
          voiceMessage(2, seconds: 75.4, at: DateTime(2026, 11, 28, 21, 42)),
        ]),
      );
      await tester.ensureVisible(voiceBubble().last);
      expect(find.text('0:12'), findsOneWidget);
      expect(find.text('1:15'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Mia, 9:42 PM: Voice message, 75 seconds'),
        findsOneWidget,
      );

      // Loading: a spinner in the button's place; tapping it stops.
      room.voicePlayback.value = const JamVoicePlayback(
        key: 'm:1',
        phase: JamVoicePlaybackPhase.loading,
      );
      await tester.pump();
      expect(
        find.descendant(
          of: voiceBubble().first,
          matching: find.byType(CupertinoActivityIndicator),
        ),
        findsOneWidget,
      );
      expect(stopButton(), findsOneWidget);
      // One clip at a time: the other bubble is idle.
      expect(playButton(), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: voiceBubble().first,
          matching: find.byType(CupertinoActivityIndicator),
        ),
      );
      await tester.pump();
      expect(room.calls, contains('stop voice'));

      // Failed: said under the track; tapping it (or play) tries again.
      room.voicePlayback.value = const JamVoicePlayback(
        key: 'm:1',
        phase: JamVoicePlaybackPhase.failed,
      );
      await tester.pump();
      expect(find.text(VoiceCopy.failed), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          "Mia, 9:41 PM: Voice message, 12 seconds, couldn't play",
        ),
        findsOneWidget,
      );
      expect(playButton(), findsNWidgets(2));
      await tester.tap(find.text(VoiceCopy.failed));
      await tester.pump();
      expect(room.calls.last, 'play voice m:1');

      // Playing the other one: this one is idle again, its line gone.
      room.voicePlayback.value = const JamVoicePlayback(
        key: 'm:2',
        phase: JamVoicePlaybackPhase.playing,
        positionUs: 61000000,
        durationUs: 75400000,
      );
      await tester.pump();
      expect(find.text(VoiceCopy.failed), findsNothing);
      expect(find.text('0:12'), findsOneWidget);
      expect(find.text('1:01'), findsOneWidget);
      expect(stopButton(), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('a voice message the host let go is "No longer available"; '
        'one this browser cannot play says so', (tester) async {
      final room = await open(
        tester,
        voiceChat([voiceMessage(1, unavailable: true)]),
      );
      await tester.ensureVisible(find.text(VoiceCopy.unavailable));
      expect(find.text(VoiceCopy.unavailable), findsOneWidget);
      expect(voiceBubble(), findsNothing);
      expect(playButton(), findsNothing);
      expect(find.text('0:12'), findsNothing);
      expect(
        find.bySemanticsLabel(
          'Mia, 9:41 PM: Voice message, no longer available',
        ),
        findsOneWidget,
      );
      // Nothing to play: a tap opens the menu (report, block) instead.
      await tester.tap(find.text(VoiceCopy.unavailable));
      await tester.pumpAndSettle();
      expect(room.calls.where((c) => c.startsWith('play')), isEmpty);
      expect(find.text(ModerationCopy.report), findsOneWidget);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      room
        ..chat = voiceChat([voiceMessage(1)], canPlay: false)
        ..changed();
      await tester.pump();
      expect(find.text('Voice message (0:12)'), findsOneWidget);
      expect(find.text(VoiceCopy.cantPlayHere), findsOneWidget);
      expect(playButton(), findsNothing);
      await unmount(tester);
    });

    testWidgets('a voice message whose media did not parse shows its '
        'fallback text', (tester) async {
      await open(
        tester,
        voiceChat([message(1, 'Voice message (0:12)', kind: 'voice')]),
      );
      expect(find.text('Voice message (0:12)'), findsOneWidget);
      expect(voiceBubble(), findsNothing);
      expect(
        find.bySemanticsLabel('Mia, 9:41 PM: Voice message (0:12)'),
        findsOneWidget,
      );
      await unmount(tester);
    });

    testWidgets('the talk line: who is talking, in grant order, named as in '
        'the chat, a polite live region; nothing for nobody, for this page '
        'or for blocked people', (tester) async {
      final room = await open(tester, voiceChat(const []));
      Finder line() => find.byType(TalkLine);
      SemanticsNode node(String label) =>
          tester.getSemantics(find.bySemanticsLabel(label));

      // Talk not offered (a host before 1.5): nothing.
      expect(find.textContaining('talking'), findsNothing);

      room.talk.value = floor([talker('p_2', 'Mia')]);
      await tester.pumpAndSettle();
      expect(find.text('Mia is talking'), findsOneWidget);
      // aria-live="polite" in the browser.
      expect(node('Mia is talking').flagsCollection.isLiveRegion, isTrue);
      // Right under the header, above the cover.
      expect(
        tester.getTopLeft(find.text('Mia is talking')).dy,
        lessThan(tester.getTopLeft(find.byType(AsyncCover).first).dy),
      );

      // Two, in grant order; the host by its name; someone not in the
      // roster (yet) by the name the floor carries.
      room.talk.value = floor([
        talker(JamPermissions.hostPeerId, 'Host', streamId: 4),
        talker('p_9', 'Theo', streamId: 5),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Silky Puffin and Theo are talking'), findsOneWidget);
      expect(
        node('Silky Puffin and Theo are talking').flagsCollection.isLiveRegion,
        isTrue,
      );

      // A blocked talker is never named; only blocked people: nothing.
      room.talk.value = floor([
        talker('p_2', 'Mia', blocked: true),
        talker('p_9', 'Theo', streamId: 5),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Theo is talking'), findsOneWidget);
      room.talk.value = floor([talker('p_2', 'Mia', blocked: true)]);
      await tester.pumpAndSettle();
      expect(find.textContaining('talking'), findsNothing);
      expect(
        find.descendant(of: line(), matching: find.byType(Text)),
        findsNothing,
      );

      // Nobody: hidden again.
      room.talk.value = floor(const []);
      await tester.pumpAndSettle();
      expect(find.textContaining('talking'), findsNothing);
      expect(TalkCopy.line(['A', 'B', 'C']), 'A, B and C are talking');
      await unmount(tester);
    });

    testWidgets('no microphone and no Talk control anywhere; the hint says '
        'voice messages can be recorded in the app', (tester) async {
      final room = await open(
        tester,
        voiceChat([voiceMessage(1)]),
        talk: floor([talker('p_2', 'Mia')]),
      );
      for (final icon in [
        CupertinoIcons.mic,
        CupertinoIcons.mic_fill,
        CupertinoIcons.mic_solid,
        CupertinoIcons.mic_circle,
        CupertinoIcons.mic_circle_fill,
      ]) {
        expect(find.byIcon(icon), findsNothing);
      }
      expect(find.text('Talk'), findsNothing);
      expect(
        find.bySemanticsLabel(
          RegExp(r'^(Talk|Hold|Record)', caseSensitive: false),
        ),
        findsNothing,
      );
      await tester.ensureVisible(find.text(VoiceCopy.recordInApp));
      expect(find.text(VoiceCopy.recordInApp), findsOneWidget);
      // Where recording happens, not a notice that messages get recorded
      // (VOICE_RESEARCH A.2's wording).
      expect(
        VoiceCopy.recordInApp,
        'Voice messages can be recorded in the LocalJam app.',
      );
      // Under the composer, which is still where the chat counts as read.
      expect(
        tester.getTopLeft(find.text(VoiceCopy.recordInApp)).dy,
        greaterThan(tester.getBottomLeft(find.byType(TextField)).dy),
      );
      // A host that takes no voice messages: no hint.
      room
        ..chat = const JamChatState(supported: true)
        ..changed();
      await tester.pump();
      expect(find.text(VoiceCopy.recordInApp), findsNothing);
      // Chat off: the line instead of the composer, and no hint.
      room
        ..chat = voiceChat(const [], sendBlock: JamChatSendBlock.chatOff)
        ..changed();
      await tester.pump();
      expect(find.text(ChatCopy.chatOff), findsOneWidget);
      expect(find.text(VoiceCopy.recordInApp), findsNothing);
      await unmount(tester);
    });

    testWidgets('voice messages turned off for this guest or the room: no '
        '"recorded in the app" hint, and it comes back when turned on', (
      tester,
    ) async {
      final room = await open(tester, voiceChat([voiceMessage(1)]));
      expect(room.voiceMessagesAllowed, isTrue);
      await tester.ensureVisible(find.text(VoiceCopy.recordInApp));
      room
        ..sendVoice = false
        ..changed();
      await tester.pump();
      expect(room.voiceMessagesAllowed, isFalse);
      expect(find.text(VoiceCopy.recordInApp), findsNothing);
      // The composer itself stays: text messages are still on.
      expect(find.byType(TextField), findsOneWidget);
      room
        ..sendVoice = true
        ..changed();
      await tester.pump();
      expect(find.text(VoiceCopy.recordInApp), findsOneWidget);
      await unmount(tester);
    });

    test('whether this guest may send voice messages, from the chat state '
        'and the host’s switch', () {
      JamChatState state(
        JamVoiceBlock block, {
        bool voice = true,
        JamChatSendBlock send = JamChatSendBlock.none,
      }) => JamChatState(
        supported: true,
        sendBlock: send,
        voiceSupported: voice,
        canPlayVoice: true,
        voiceBlock: block,
      );
      // A browser: "cannot record" comes before the host's switches, so
      // they are read from the permissions.
      expect(
        guestMaySendVoice(state(JamVoiceBlock.cannotRecord), sendVoice: true),
        isTrue,
      );
      expect(
        guestMaySendVoice(state(JamVoiceBlock.cannotRecord), sendVoice: false),
        isFalse,
      );
      expect(
        guestMaySendVoice(state(JamVoiceBlock.none), sendVoice: true),
        isTrue,
      );
      for (final block in [
        JamVoiceBlock.voiceOff,
        JamVoiceBlock.muted,
        JamVoiceBlock.chatBlocked,
        JamVoiceBlock.unsupported,
        JamVoiceBlock.ended,
      ]) {
        expect(
          guestMaySendVoice(state(block), sendVoice: true),
          isFalse,
          reason: '$block',
        );
      }
      expect(
        guestMaySendVoice(
          state(JamVoiceBlock.cannotRecord, voice: false),
          sendVoice: true,
        ),
        isFalse,
      );
      expect(
        guestMaySendVoice(
          state(JamVoiceBlock.cannotRecord, send: JamChatSendBlock.muted),
          sendVoice: true,
        ),
        isFalse,
      );
    });

    testWidgets('"•••" on a bubble: Report asks why and sends it to the '
        'host, saying how it went; Cancel sends nothing', (tester) async {
      final room = await open(
        tester,
        voiceChat([message(1, 'buy my mixtape'), voiceMessage(2)]),
      );
      await tester.ensureVisible(voiceBubble());

      // A mouse over the bubble shows "•••"; it opens the menu.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.text('buy my mixtape')));
      await tester.pumpAndSettle();
      final more = inChat(find.byIcon(CupertinoIcons.ellipsis));
      final shown = find.ancestor(
        of: more.first,
        matching: find.byType(AnimatedOpacity),
      );
      expect(tester.widget<AnimatedOpacity>(shown.first).opacity, 1);
      await tester.tap(more.first);
      await tester.pumpAndSettle();
      expect(find.text(ChatCopy.copy), findsOneWidget);
      expect(find.text(ModerationCopy.report), findsOneWidget);
      expect(find.text(ModerationCopy.block('Mia')), findsOneWidget);
      await tester.tap(find.text(ModerationCopy.report));
      await tester.pumpAndSettle();
      expect(find.text(ModerationCopy.reasonTitle), findsOneWidget);
      expect(find.text(ModerationCopy.spam), findsOneWidget);
      expect(find.text(ModerationCopy.abuse), findsOneWidget);
      expect(find.text(ModerationCopy.other), findsOneWidget);
      await tester.tap(find.text(ModerationCopy.spam));
      await tester.pumpAndSettle();
      expect(room.calls, contains('report message 1 spam'));
      expect(find.text(ModerationCopy.reportSent), findsOneWidget);
      await mouse.moveTo(Offset.zero);

      // A voice message: long-press opens its menu too; no Copy.
      room.reportResult = JamReportResult.busy;
      await tester.longPress(find.text('0:12'));
      await tester.pumpAndSettle();
      expect(find.text(ChatCopy.copy), findsNothing);
      await tester.tap(find.text(ModerationCopy.report));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.abuse));
      await tester.pumpAndSettle();
      expect(room.calls, contains('report message 2 abuse'));
      expect(find.text(ModerationCopy.reportBusy), findsOneWidget);

      // A tap on the voice message (not its button) opens the menu too.
      room.reportResult = JamReportResult.timeout;
      await tester.tap(find.text('0:12'));
      await tester.pumpAndSettle();
      expect(room.calls.where((c) => c.startsWith('play')), isEmpty);
      await tester.tap(find.text(ModerationCopy.report));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.other));
      await tester.pumpAndSettle();
      expect(room.calls, contains('report message 2 other'));
      expect(find.text(ModerationCopy.reportFailed), findsOneWidget);

      // Cancel: nothing sent.
      final before = room.calls.length;
      await tester.tap(find.text('buy my mixtape'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.report));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.cancel));
      await tester.pumpAndSettle();
      expect(room.calls.length, before);
      expect(find.text(ModerationCopy.reasonTitle), findsNothing);
      await unmount(tester);
    });

    testWidgets('"•••" on a bubble: Block asks first, then hides their '
        'messages and says so', (tester) async {
      final room = await open(
        tester,
        voiceChat([
          message(1, 'hello from Mia'),
          voiceMessage(2),
          message(3, 'and from Theo', from: 'p_9', name: 'Theo'),
        ]),
      );
      await tester.ensureVisible(find.text('hello from Mia'));
      await tester.tap(find.text('hello from Mia'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<PopupMenuItem<void>>(menuItem('Block Mia')).enabled,
        isTrue,
      );
      await tester.tap(find.text('Block Mia'));
      await tester.pumpAndSettle();
      expect(find.text('Block Mia?'), findsOneWidget);
      expect(find.text(ModerationCopy.blockMessage('Mia')), findsOneWidget);
      expect(
        ModerationCopy.blockMessage('Mia'),
        "You won't see Mia's messages or hear them talk until you leave "
        "this jam. Mia won't be told.",
      );
      // Cancel first: nothing blocked.
      await tester.tap(find.text(ModerationCopy.cancel));
      await tester.pumpAndSettle();
      expect(room.calls.where((c) => c.startsWith('block')), isEmpty);
      expect(find.text('hello from Mia'), findsOneWidget);

      await tester.tap(find.text('hello from Mia'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Block Mia'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.blockAction));
      await tester.pumpAndSettle();
      expect(room.calls, contains('block p_2'));
      // Gone, both of them, with no placeholder; Theo's stays.
      expect(find.text('hello from Mia'), findsNothing);
      expect(voiceBubble(), findsNothing);
      expect(find.text('and from Theo'), findsOneWidget);
      expect(find.text(ModerationCopy.blocked('Mia')), findsOneWidget);
      // Who's here says so.
      expect(find.text(ModerationCopy.blockedState), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('no Report or Block for the host\'s messages or this page\'s '
        'own; no Report when the host takes none', (tester) async {
      final room = await open(
        tester,
        voiceChat([
          message(1, 'from the host', from: 'host', name: 'Silky Puffin'),
          message(2, 'my own', from: 'p_me', mine: true),
          message(3, 'from Mia'),
        ]),
      );
      Future<List<String>> itemsOf(String text) async {
        await tester.ensureVisible(find.text(text));
        await tester.tap(find.text(text));
        await tester.pumpAndSettle();
        final labels = [
          for (final item in tester.widgetList<PopupMenuItem<void>>(
            find.byType(PopupMenuItem<void>),
          ))
            ((item.child! as Text).data!),
        ];
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
        return labels;
      }

      expect(await itemsOf('from the host'), [ChatCopy.copy]);
      expect(await itemsOf('my own'), [ChatCopy.copy, ChatCopy.delete]);
      expect(await itemsOf('from Mia'), [
        ChatCopy.copy,
        ModerationCopy.report,
        'Block Mia',
      ]);
      room.reportsSupported = false;
      expect(await itemsOf('from Mia'), [ChatCopy.copy, 'Block Mia']);
      // A co-host may delete it: Delete comes before them.
      room.removeAny = true;
      expect(await itemsOf('from Mia'), [
        ChatCopy.copy,
        ChatCopy.delete,
        'Block Mia',
      ]);
      await unmount(tester);
    });

    testWidgets('Who\'s here: "•••" on a guest reports or blocks them; a '
        'blocked guest says "Blocked" and can be unblocked; nothing for the '
        'host or this page', (tester) async {
      final room = await open(tester, voiceChat(const []));
      Finder row(String name) =>
          find.ancestor(of: find.text(name), matching: find.byType(PersonRow));
      final mia = row('Mia');
      await tester.ensureVisible(mia);
      // Only guests have a menu.
      expect(find.byType(PersonRow), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PersonRow),
          matching: find.byIcon(CupertinoIcons.ellipsis),
        ),
        findsOneWidget,
      );

      await tester.tap(
        find.descendant(
          of: mia,
          matching: find.byIcon(CupertinoIcons.ellipsis),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Report Mia'), findsOneWidget);
      expect(find.text('Block Mia'), findsOneWidget);
      await tester.tap(find.text('Report Mia'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(ModerationCopy.abuse));
      await tester.pumpAndSettle();
      expect(room.calls, contains('report person p_2 abuse'));
      expect(find.text(ModerationCopy.reportSent), findsOneWidget);

      // The row itself opens the menu too.
      await tester.tap(find.descendant(of: mia, matching: find.text('Mia')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Block Mia'));
      await tester.pumpAndSettle();
      expect(find.text('Block Mia?'), findsOneWidget);
      await tester.tap(find.text(ModerationCopy.blockAction));
      await tester.pumpAndSettle();
      expect(room.calls, contains('block p_2'));
      expect(
        find.descendant(
          of: mia,
          matching: find.text(ModerationCopy.blockedState),
        ),
        findsOneWidget,
      );
      expect(find.text(ModerationCopy.blocked('Mia')), findsOneWidget);

      // Blocked: Unblock, at once.
      await tester.longPress(
        find.descendant(of: mia, matching: find.text('Mia')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Block Mia'), findsNothing);
      await tester.tap(find.text('Unblock Mia'));
      await tester.pumpAndSettle();
      expect(room.calls, contains('unblock p_2'));
      expect(find.text(ModerationCopy.blockedState), findsNothing);
      expect(find.text(ModerationCopy.unblocked('Mia')), findsOneWidget);
      await unmount(tester);
    });

    testWidgets('large text: voice bubbles, the talk line and the hint wrap, '
        'nothing clips', (tester) async {
      final room = FakeRoom(snapshot: paused)
        ..chat = voiceChat([
          voiceMessage(1),
          voiceMessage(2, seconds: 119.6, unavailable: true),
          voiceMessage(3, from: 'p_9', name: 'Theo'),
        ]);
      room.talk.value = floor([
        talker('p_2', 'Mia'),
        talker('p_9', 'Theo with a much longer name', streamId: 2),
      ]);
      room.voicePlayback.value = const JamVoicePlayback(
        key: 'm:3',
        phase: JamVoicePlaybackPhase.failed,
      );
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.2),
          ),
          child: Harness(room: room).build(),
        ),
      );
      await tester.pump();
      await listen(tester);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(VoiceBubble), findsNWidgets(2));
      await unmount(tester);
    });
  });
}
