/// The room chat in the app (CHAT.md): the footer's chat button and its
/// unread count, the Chat sheet and the docked panel's Chat segment, a
/// guest's send landing, the off-room toast, and nothing at all against a
/// host from before chat (1.3). Real engines over loopback.
library;

import 'dart:async';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/router.dart' show kJamChatToastGap;
import 'package:localjam_app/src/screens/room_screen.dart';
import 'package:localjam_app/src/state/session_controller.dart';
import 'package:localjam_app/src/widgets/chat_sheet.dart';
import 'package:localjam_app/src/widgets/guests_can.dart';
import 'package:localjam_app/src/widgets/notice.dart';
import 'package:localjam_app/src/widgets/report_block.dart';
import 'package:localjam_app/src/widgets/reports_sheet.dart';
import 'package:localjam_app/src/widgets/sheet.dart';
import 'package:localjam_app/src/widgets/text_field.dart';
import 'package:localjam_client/localjam_client.dart';

import '../harness.dart';

Future<bool> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return condition();
}

Directory _tempCache() {
  final dir = Directory.systemTemp.createTempSync('localjam_chat_test');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

/// [host] hosts "Van Jam" and a guest called [name] joins over loopback.
Future<JamSessionController> _hostWithGuest(
  WidgetTester tester,
  JamSessionController host, {
  String name = 'Ana',
}) async {
  final guest = testSession();
  await tester.runAsync(() async {
    await host.startHost(sessionName: 'Van Jam', discoverable: false);
    final shared = host.hostEngine!.joinLink;
    final link = JoinLink(
      v: shared.v,
      token: shared.token,
      name: shared.name,
      hosts: [InternetAddress.loopbackIPv4.address],
      port: shared.port,
    ).toHttpUri();
    expect(
      await guest.join(link, clientName: name, mediaCacheDir: _tempCache()),
      isTrue,
    );
    expect(await _waitFor(() => host.engine!.peers.isNotEmpty), isTrue);
  });
  await tester.pump();
  return guest;
}

/// One more guest called [name] joins [host]'s jam.
Future<JamSessionController> _joinAnother(
  WidgetTester tester,
  JamSessionController host,
  String name,
) async {
  final guest = testSession();
  // A second phone: its own clientId, or the host would take this join for
  // the first guest coming back (§3.3) and drop it.
  JamIdentity.resetCacheForTesting();
  await tester.runAsync(() async {
    final shared = host.hostEngine!.joinLink;
    final link = JoinLink(
      v: shared.v,
      token: shared.token,
      name: shared.name,
      hosts: [InternetAddress.loopbackIPv4.address],
      port: shared.port,
    ).toHttpUri();
    final before = host.engine!.peers.length;
    expect(
      await guest.join(link, clientName: name, mediaCacheDir: _tempCache()),
      isTrue,
    );
    expect(await _waitFor(() => host.engine!.peers.length > before), isTrue);
  });
  await tester.pump();
  return guest;
}

/// [from] reports the guest called [name]; returns once the host holds it.
Future<void> _reports(
  WidgetTester tester,
  JamSessionController host,
  JamSessionController from,
  String name,
) async {
  final reports = host.hostEngine!.reports;
  final before = reports.value.reports.length;
  await tester.runAsync(() async {
    expect(
      await _waitFor(() => from.engine!.peers.any((p) => p.clientName == name)),
      isTrue,
    );
    final id = from.engine!.peers
        .firstWhere((p) => p.clientName == name)
        .peerId;
    expect(
      await from.engine!.reportPeer(id, JamReportReason.spam),
      JamReportResult.sent,
    );
    expect(await _waitFor(() => reports.value.reports.length > before), isTrue);
  });
  await tester.pump();
}

/// The guest says [text]; returns once the host holds it.
Future<void> _guestSays(
  WidgetTester tester,
  JamSessionController host,
  JamSessionController guest,
  String text,
) async {
  final before = host.engine!.chat.value.entries.length;
  await tester.runAsync(() async {
    expect(guest.engine!.sendChat(text), isNotNull);
    expect(
      await _waitFor(() => host.engine!.chat.value.entries.length > before),
      isTrue,
    );
  });
  await tester.pump();
}

/// A host from before chat: answers `hello` with a 1.3 welcome — no
/// `welcome.chat` — and pings with pongs.
class _PreChatHost {
  _PreChatHost._(this._server);

  static Future<_PreChatHost> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _PreChatHost._(server);
    addTearDown(host.close);
    const codec = MessageCodec();
    var seq = 0;
    server.listen((req) async {
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      host._sockets.add(ws);
      void send(Message m) {
        try {
          ws.add(codec.encode(m, seq: seq++));
        } catch (_) {}
      }

      ws.listen((data) {
        if (data is! String) return;
        switch (codec.decode(data).message) {
          case HelloMessage():
            send(
              const WelcomeMessage(
                sessionId: 's_old',
                sessionName: 'Old Jam',
                selfPeerId: 'p_1',
                snapshot: PlaybackSnapshot.initial,
                permissions: JamPermissions.initial(),
              ),
            );
          case ClockPingMessage(:final t0):
            final now = DateTime.now().microsecondsSinceEpoch;
            send(ClockPongMessage(t0: t0, t1: now, t2: now));
          default:
            break;
        }
      }, onError: (Object _) {});
    });
    return host;
  }

  final HttpServer _server;
  final List<WebSocket> _sockets = [];

  Uri get joinUri => Uri(
    scheme: 'localjam',
    host: 'join',
    queryParameters: {
      'v': '1',
      'host': '127.0.0.1',
      'port': '${_server.port}',
      'token': 't',
      'name': 'Old Jam',
    },
  );

  Future<void> close() async {
    for (final ws in _sockets) {
      unawaited(ws.close().catchError((Object _) {}));
    }
    await _server.close(force: true);
  }
}

Finder get _chatButton => find.byKey(kJamRoomChatKey);

/// A phone's window.
void _phone(WidgetTester tester) {
  tester.view.physicalSize =
      const Size(402, 874) * tester.view.devicePixelRatio;
  addTearDown(tester.view.resetPhysicalSize);
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  testWidgets('the footer counts others’ messages as text, the sheet shows '
      'them and clears the count', (tester) async {
    _phone(tester);
    final host = testSession();
    final router = await pumpApp(tester, host);
    final guest = await _hostWithGuest(tester, host);
    router.push('/room');
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel(JamChatStrings.button), findsOneWidget);
    await _guestSays(tester, host, guest, 'see you at the chorus');
    await tester.pump();
    // A count is text after the glyph: no badge, no dot.
    expect(
      find.bySemanticsLabel(JamChatStrings.buttonLabel(1)),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.bySemanticsLabel(JamChatStrings.buttonLabel(1)),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    // On the room screen the count says it: no toast.
    expect(find.text('Ana: see you at the chorus'), findsNothing);

    await tester.tap(_chatButton);
    await tester.pumpAndSettle();
    expect(find.text(JamChatStrings.title), findsOneWidget);
    expect(find.text('see you at the chorus'), findsOneWidget);
    expect(find.text('Ana'), findsWidgets);
    expect(host.engine!.chat.value.unread, 0);

    // The host writes back: posted at once, on the trailing side.
    await tester.enterText(find.byType(CupertinoTextField), 'on my way');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(JamChatStrings.send));
    await tester.pumpAndSettle();
    expect(find.text('on my way'), findsOneWidget);
    expect(find.text(JamChatStrings.sending), findsNothing);
    await tester.runAsync(
      () => _waitFor(
        () =>
            guest.engine!.chat.value.entries.any((e) => e.text == 'on my way'),
      ),
    );

    await tester.tap(find.text(JamSheetStrings.done));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(JamChatStrings.button), findsOneWidget);
    expect(find.text('1'), findsNothing);

    await leaveTestSession(tester, guest);
    await leaveTestSession(tester, host);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(guest.stopBrowsing);
    await tester.runAsync(host.stopBrowsing);
  });

  testWidgets('a guest’s message goes Sending… then lands', (tester) async {
    _phone(tester);
    final host = testSession();
    final guest = await _hostWithGuest(tester, host);
    final router = await pumpApp(tester, guest);
    router.push('/room');
    await tester.pumpAndSettle();
    await tester.tap(_chatButton);
    await tester.pumpAndSettle();
    expect(find.text(JamChatStrings.emptyTitle), findsOneWidget);

    await tester.enterText(find.byType(CupertinoTextField), 'hello');
    // Focusing the composer takes the sheet to its large detent.
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(JamChatStrings.send));
    await tester.pump();
    expect(find.text('hello'), findsOneWidget);
    await tester.runAsync(
      () => _waitFor(
        () =>
            guest.engine!.chat.value.entries.single.delivery ==
            JamChatDelivery.sent,
      ),
    );
    await tester.pump();
    expect(find.text(JamChatStrings.sending), findsNothing);
    expect(host.engine!.chat.value.entries.single.text, 'hello');

    // The host turns chat off: the composer says so.
    host.hostEngine!.setChatEnabled(false);
    await tester.runAsync(
      () => _waitFor(
        () => guest.engine!.chat.value.sendBlock == JamChatSendBlock.chatOff,
      ),
    );
    await tester.pump();
    expect(find.text(JamChatStrings.chatOff), findsOneWidget);
    expect(find.byType(JamTextField), findsNothing);

    await leaveTestSession(tester, guest);
    await leaveTestSession(tester, host);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(guest.stopBrowsing);
    await tester.runAsync(host.stopBrowsing);
  });

  testWidgets('off the room, one quiet toast at a time; its tap opens the '
      'chat', (tester) async {
    _phone(tester);
    final host = testSession();
    await pumpApp(tester, host);
    final guest = await _hostWithGuest(tester, host);
    // On Home, with the jam running.
    await _guestSays(tester, host, guest, 'first');
    await tester.pump();
    expect(find.text('Ana: first'), findsOneWidget);
    expect(
      tester.widget<JamNoticeBody>(find.byType(JamNoticeBody)).singleLine,
      isTrue,
    );

    // Within the gap: held, then the newest replaces it.
    await _guestSays(tester, host, guest, 'second');
    await _guestSays(tester, host, guest, 'third');
    await tester.pump();
    expect(find.text('Ana: second'), findsNothing);
    expect(find.text('Ana: third'), findsNothing);
    await tester.pump(kJamChatToastGap);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Ana: third'), findsOneWidget);
    expect(find.text('Ana: second'), findsNothing);

    await tester.tap(find.text('Ana: third'));
    await tester.pumpAndSettle();
    expect(find.byType(RoomScreen), findsOneWidget);
    expect(find.byType(ChatPanel), findsOneWidget);
    expect(find.text('third'), findsOneWidget);

    await leaveTestSession(tester, guest);
    await leaveTestSession(tester, host);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(guest.stopBrowsing);
    await tester.runAsync(host.stopBrowsing);
  });

  testWidgets('a toast held for the gap is dropped if the app went to the '
      'background meanwhile', (tester) async {
    _phone(tester);
    final host = testSession();
    await pumpApp(tester, host);
    final guest = await _hostWithGuest(tester, host);
    await _guestSays(tester, host, guest, 'first');
    await tester.pump();
    expect(find.text('Ana: first'), findsOneWidget);
    await _guestSays(tester, host, guest, 'second');
    await tester.pump();
    // Out of front within the gap (inactive: the app switcher, a call).
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(kJamChatToastGap);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Ana: second'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.text('Ana: second'), findsNothing);

    await leaveTestSession(tester, guest);
    await leaveTestSession(tester, host);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(guest.stopBrowsing);
    await tester.runAsync(host.stopBrowsing);
  });

  testWidgets('with the Reports sheet open, a report brings no toast, and '
      'an older toast’s View opens no second sheet', (tester) async {
    _phone(tester);
    final host = testSession();
    final router = await pumpApp(tester, host);
    final ana = await _hostWithGuest(tester, host);
    final mia = await _joinAnother(tester, host, 'Mia');
    router.push('/room');
    await tester.pumpAndSettle();

    // A report on the room: the toast, with View.
    await _reports(tester, host, ana, 'Mia');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(JamReportStrings.arrived('Ana')), findsOneWidget);

    // The host opens Reports from People while that toast is still up.
    unawaited(
      showReportsSheet(
        tester.element(find.byType(RoomScreen)),
        host.hostEngine!,
        selfName: 'Silky Puffin',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReportsPanel), findsOneWidget);

    // A second report lands in the open sheet: no toast over it.
    await _reports(tester, host, mia, 'Ana');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(JamReportStrings.arrived('Mia')), findsNothing);
    expect(find.text('Mia reported Ana'), findsOneWidget);

    // The older toast's View: the sheet is open already.
    await tester.tap(find.text(JamReportStrings.view));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(ReportsPanel), findsOneWidget);

    // Done: back to the room, and no second Reports sheet after it.
    await tester.tap(find.text(JamSheetStrings.done));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.byType(ReportsPanel), findsNothing);
    expect(host.reportsRequested, isFalse);

    await leaveTestSession(tester, mia);
    await leaveTestSession(tester, ana);
    await leaveTestSession(tester, host);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(mia.stopBrowsing);
    await tester.runAsync(ana.stopBrowsing);
    await tester.runAsync(host.stopBrowsing);
  });

  testWidgets('wide: the docked panel gains a Chat segment, and the footer '
      'button picks it', (tester) async {
    tester.view.physicalSize =
        const Size(1280, 800) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final host = testSession();
    final router = await pumpApp(tester, host);
    await startTestHost(tester, host, 'Van Jam');
    router.push('/room');
    await tester.pumpAndSettle();
    expect(find.text(JamRoomStrings.panelChat), findsOneWidget);
    expect(find.byType(ChatPanel), findsNothing);
    await tester.tap(_chatButton);
    await tester.pumpAndSettle();
    expect(find.byType(ChatPanel), findsOneWidget);
    // Not a sheet: the room stays the page.
    expect(find.text(JamSheetStrings.done), findsNothing);
    expect(find.text(JamChatStrings.emptyTitle), findsOneWidget);
    await leaveTestSession(tester, host);
  });

  testWidgets('a host from before chat: no chat anywhere', (tester) async {
    _phone(tester);
    final old = await tester.runAsync(_PreChatHost.start);
    final guest = testSession();
    final router = await pumpApp(tester, guest);
    await tester.runAsync(() async {
      expect(
        await guest.join(
          old!.joinUri,
          clientName: 'Ana',
          mediaCacheDir: _tempCache(),
        ),
        isTrue,
      );
    });
    await tester.pump();
    expect(guest.engine!.chat.value.supported, isFalse);
    router.push('/room');
    await tester.pumpAndSettle();
    expect(find.byType(RoomScreen), findsOneWidget);
    expect(_chatButton, findsNothing);
    expect(find.byIcon(CupertinoIcons.chat_bubble_2), findsNothing);
    // And nothing was sent its way.
    expect(guest.engine!.sendChat('hello'), isNull);
    await leaveTestSession(tester, guest);
  });

  group('presets ignore the chat switch', () {
    test('a 1.3 document decodes chat off and is still its preset', () {
      final old = JamPolicy.fromJson(const {
        'addTracks': true,
        'controlPlayback': false,
        'editQueue': true,
      });
      expect(old.sendMessages, isFalse);
      expect(JamPresetStrings.name(old), JamPresetStrings.songsOnly);
      expect(JamPresetStrings.detail(old), JamPresetStrings.songsOnlyDetail);
    });

    test('a room with chat off is still named by its music', () {
      for (final preset in kJamPresets) {
        final off = preset.copyWith(sendMessages: false);
        expect(JamPresetStrings.name(off), JamPresetStrings.name(preset));
      }
      expect(
        JamPresetStrings.name(JamPolicy.jam.copyWith(editQueue: false)),
        JamPresetStrings.custom,
      );
    });

    test('choosing a preset keeps the room’s chat switch', () {
      final off = JamPolicy.open.copyWith(sendMessages: false);
      expect(
        JamPresetStrings.choose(JamPolicy.listenOnly, off),
        JamPolicy.listenOnly.copyWith(sendMessages: false),
      );
      expect(
        JamPresetStrings.choose(JamPolicy.listenOnly, JamPolicy.open),
        JamPolicy.listenOnly,
      );
    });
  });
}
