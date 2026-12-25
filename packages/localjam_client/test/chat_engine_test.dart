/// The room chat through the engines (PROTOCOL.md §6.7, protocol 1.4): the
/// `JamEngine` chat contract on a real [JamHostEngine] and [JamGuestEngine]s
/// over loopback, plus a scripted host for what a real one never does on
/// cue (sit on a send, nap, vanish, speak 1.3).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engine_test_utils.dart';

const _codec = MessageCodec();

/// A scripted host: answers `hello` with [welcome], every ping with a pong,
/// records every request, and never posts a chat unless told to.
class _ScriptedHost {
  _ScriptedHost._(this._server);

  static Future<_ScriptedHost> start({
    ChatBacklog? chat = const ChatBacklog(),
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _ScriptedHost._(server)..chat = chat;
    addTearDown(host.close);
    server.listen((req) async {
      if (!host.answering) {
        // Not back yet: every reconnect attempt fails at once.
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }
      if (!WebSocketTransformer.isUpgradeRequest(req)) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      host.sockets.add(ws);
      ws.listen((data) {
        if (data is! String) return;
        final message = _codec.decode(data).message;
        switch (message) {
          case HelloMessage():
            host.hellos++;
            host.send(
              ws,
              WelcomeMessage(
                sessionId: 's_script',
                sessionName: 'Scripted',
                selfPeerId: 'p_1',
                snapshot: PlaybackSnapshot.initial,
                permissions: const JamPermissions.initial(),
                hostAway: host.away,
                chat: host.chat,
              ),
            );
          case ClockPingMessage(:final t0):
            final now = monotonicNowUs();
            host.send(ws, ClockPongMessage(t0: t0, t1: now, t2: now));
          case RequestMessage():
            host.requests.add(message);
          default:
            break;
        }
      }, onError: (Object _) {});
    });
    return host;
  }

  final HttpServer _server;
  final List<WebSocket> sockets = [];
  final List<RequestMessage> requests = [];
  ChatBacklog? chat;
  bool away = false;
  bool answering = true;
  int hellos = 0;
  int _seq = 0;

  List<RequestMessage> get chatSends => [
    for (final r in requests)
      if (r.action == RequestAction.chatSend) r,
  ];

  void send(WebSocket ws, Message message) {
    try {
      ws.add(_codec.encode(message, seq: _seq++));
    } catch (_) {}
  }

  void broadcast(Message message) {
    for (final ws in sockets) {
      if (ws.readyState == WebSocket.open) send(ws, message);
    }
  }

  Future<void> dropAll() async {
    for (final ws in List.of(sockets)) {
      await ws.close().catchError((Object _) {});
    }
    sockets.clear();
  }

  Uri get joinUri => Uri(
    scheme: 'localjam',
    host: 'join',
    queryParameters: {
      'v': '1',
      'host': '127.0.0.1',
      'port': '${_server.port}',
      'token': 't',
      'name': 'Scripted',
    },
  );

  Future<void> close() async {
    for (final ws in sockets) {
      unawaited(ws.close().catchError((Object _) {}));
    }
    await _server.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    mockAudioChannel();
    JamEngine.historyStoreProvider = () async => null;
    JamGuestEngine.debugChatSendTimeout = null;
  });
  tearDown(() => JamGuestEngine.debugChatSendTimeout = null);

  final fastBackoff = JamBackoff(
    initialDelay: const Duration(milliseconds: 50),
    maxDelay: const Duration(milliseconds: 200),
    jitterRatio: 0,
  );

  Future<JamHostEngine> startHost({JamPolicy policy = JamPolicy.jam}) async {
    final engine = await JamHostEngine.start(
      sessionName: 'ChatJam',
      hostName: 'Silky Puffin',
      policy: policy,
      discoverable: false,
      address: InternetAddress.loopbackIPv4,
    );
    addTearDown(engine.close);
    return engine;
  }

  var devices = 0;
  Future<JamGuestEngine> join(
    Uri joinUri, {
    String name = 'Mia',
    String? clientId,
    JamBackoff? backoff,
  }) async {
    final engine = await JamGuestEngine.join(
      joinUri,
      clientName: name,
      clientId: clientId ?? 'chat-device-${++devices}',
      mediaCacheDir: await makeTempDir(),
      backoff: backoff ?? fastBackoff,
    );
    addTearDown(engine.close);
    return engine;
  }

  Uri joinOf(JamHostEngine host) =>
      host.joinUriFor(InternetAddress.loopbackIPv4);

  group('sending', () {
    test('a guest message is sending, then sent with the same key; the '
        'host holds it as someone else\'s and hears it arrive', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final hostArrivals = <JamChatEntry>[];
      final guestArrivals = <JamChatEntry>[];
      host.chatArrivals.listen(hostArrivals.add);
      guest.chatArrivals.listen(guestArrivals.add);

      expect(guest.chat.value.supported, isTrue);
      expect(guest.chat.value.canSend, isTrue);
      final entry = guest.sendChat('  hello\r\n  ');
      expect(entry, isNotNull);
      expect(entry!.delivery, JamChatDelivery.sending);
      expect(entry.key, startsWith('n:'));
      expect(entry.id, isNull);
      expect(entry.mine, isTrue);
      expect(entry.text, 'hello');
      expect(entry.name, 'Mia');
      expect(entry.at, isNotNull);
      expect(guest.chat.value.entries.single, entry);

      await waitFor(
        () => guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
      );
      final sent = guest.chat.value.entries.single;
      expect(sent.key, entry.key);
      expect(sent.id, 1);
      expect(sent.mine, isTrue);
      expect(sent.from, guest.selfPeerId);

      await waitFor(() => hostArrivals.isNotEmpty);
      final onHost = host.chat.value.entries.single;
      expect(onHost.key, 'm:1');
      expect(onHost.mine, isFalse);
      expect(onHost.name, 'Mia');
      expect(hostArrivals.single.text, 'hello');
      expect(guestArrivals, isEmpty, reason: 'never this side\'s own');
      expect(guest.sendChat(' \n\t'), isNull);
    });

    test('a guest masks offensive words in what it sends', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final entry = guest.sendChat('oh shit')!;
      expect(entry.delivery, JamChatDelivery.sending);
      expect(entry.text, 'oh s***');
      await waitFor(() => host.chat.value.entries.isNotEmpty);
      expect(host.chat.value.entries.single.text, 'oh s***');
    });

    test('the host posts at once; guests see it arrive', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final arrivals = <JamChatEntry>[];
      guest.chatArrivals.listen(arrivals.add);
      final entry = host.sendChat('welcome all');
      expect(entry!.delivery, JamChatDelivery.sent);
      expect(entry.mine, isTrue);
      expect(entry.from, JamPermissions.hostPeerId);
      expect(entry.key, 'm:${entry.id}');
      expect(host.chat.value.entries.single, entry);
      expect(host.chat.value.unread, 0);
      expect(host.sendChat(''), isNull);
      expect(host.retryChat(entry.key), isFalse);
      await waitFor(() => arrivals.isNotEmpty);
      expect(arrivals.single.text, 'welcome all');
      expect(arrivals.single.name, 'Silky Puffin');
      expect(arrivals.single.mine, isFalse);
      // The arrival fires after [chat] already holds it.
      expect(guest.chat.value.entries.single.id, entry.id);
    });
  });

  group('unread', () {
    test('a first join\'s backlog is read; later arrivals count while '
        'hidden, never while visible; removal and own never count', () async {
      final host = await startHost();
      host.sendChat('one');
      host.sendChat('two');
      final guest = await join(joinOf(host));
      expect(guest.chat.value.entries, hasLength(2));
      expect(guest.chat.value.unread, 0);

      final third = host.sendChat('three')!;
      await waitFor(() => guest.chat.value.unread == 1);
      guest.sendChat('mine');
      await waitFor(
        () => guest.chat.value.entries.last.delivery == JamChatDelivery.sent,
      );
      expect(guest.chat.value.unread, 1);

      await host.removeChat(
        host.chat.value.entries.firstWhere((e) => e.id == third.id),
      );
      await waitFor(() => guest.chat.value.unread == 0);

      host.sendChat('four');
      await waitFor(() => guest.chat.value.unread == 1);
      guest.setChatVisible(true);
      expect(guest.chat.value.unread, 0);
      host.sendChat('five');
      await waitFor(() => guest.chat.value.entries.length == 5);
      expect(guest.chat.value.unread, 0);
      guest.setChatVisible(false);
      expect(guest.chat.value.unread, 0, reason: 'seen while visible');
      host.sendChat('six');
      await waitFor(() => guest.chat.value.unread == 1);

      // The host counts guests' messages the same way.
      expect(host.chat.value.unread, 1, reason: 'the guest\'s "mine"');
      host.setChatVisible(true);
      expect(host.chat.value.unread, 0);
    });

    test(
      'a rejoin keeps "last seen": what arrived while away counts',
      () async {
        final server = JamHostServer(
          sessionName: 'Away',
          reconnectGrace: const Duration(seconds: 30),
        );
        await server.start(address: InternetAddress.loopbackIPv4);
        addTearDown(server.close);
        server.postChat('before');
        final guest = await join(
          server.joinUriFor(InternetAddress.loopbackIPv4),
          backoff: JamBackoff(
            initialDelay: const Duration(milliseconds: 400),
            maxDelay: const Duration(milliseconds: 400),
            jitterRatio: 0,
          ),
        );
        expect(guest.chat.value.unread, 0);
        server.kickPeer(guest.selfPeerId, allowResume: true);
        await waitFor(
          () => guest.connectionState == JamConnectionState.reconnecting,
        );
        server.postChat('while away 1');
        server.postChat('while away 2');
        await waitFor(
          () =>
              guest.connectionState == JamConnectionState.connected &&
              guest.chat.value.entries.length == 3,
        );
        expect(guest.chat.value.unread, 2);
      },
    );
  });

  group('refusals, retries and timeouts', () {
    test('a refusal (error.nonce) fails the entry, stays off errors; retry '
        'keeps the nonce and posts once', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final errors = <ErrorMessage>[];
      guest.errors.listen(errors.add);
      // Muted on the host, but the guest has not heard yet: it sends.
      host.setPeerCanChat(guest.selfPeerId, false);
      final entry = guest.sendChat('too soon')!;
      await waitFor(
        () =>
            guest.chat.value.entries.single.delivery == JamChatDelivery.failed,
      );
      expect(guest.chat.value.sendBlock, JamChatSendBlock.muted);
      expect(guest.chat.value.canSend, isFalse);
      expect(guest.retryChat(entry.key), isFalse, reason: 'still muted');
      expect(guest.sendChat('nope'), isNull);

      host.setPeerCanChat(guest.selfPeerId, null);
      await waitFor(() => guest.chat.value.canSend);
      expect(guest.retryChat(entry.key), isTrue);
      expect(guest.chat.value.entries.single.delivery, JamChatDelivery.sending);
      await waitFor(
        () => guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
      );
      expect(guest.chat.value.entries.single.key, entry.key);
      expect(host.chat.value.entries, hasLength(1));
      expect(guest.retryChat(entry.key), isFalse, reason: 'sent already');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(errors, isEmpty);

      // Someone else's message is not this guest's to remove.
      host.sendChat('host line');
      await waitFor(() => guest.chat.value.entries.length == 2);
      final other = guest.chat.value.entries.last;
      expect(guest.canRemoveChat(other), isFalse);
      expect(await guest.removeChat(other), isFalse);
    });

    test('no echo within the timeout: failed; discard drops it', () async {
      JamGuestEngine.debugChatSendTimeout = const Duration(milliseconds: 300);
      final scripted = await _ScriptedHost.start();
      final guest = await join(scripted.joinUri);
      final entry = guest.sendChat('into the void')!;
      await waitFor(() => scripted.chatSends.length == 1);
      expect(scripted.chatSends.single.nonce, entry.key.substring(2));
      await waitFor(
        () =>
            guest.chat.value.entries.single.delivery == JamChatDelivery.failed,
      );
      guest.discardChat(entry.key);
      expect(guest.chat.value.entries, isEmpty);
    });

    test('the timeout pauses while the host is away', () async {
      JamGuestEngine.debugChatSendTimeout = const Duration(milliseconds: 300);
      final scripted = await _ScriptedHost.start();
      final guest = await join(scripted.joinUri);
      scripted.broadcast(const HostStatusMessage(away: true));
      await waitFor(() => guest.hostAway.value);
      final entry = guest.sendChat('wake up')!;
      await waitFor(() => scripted.chatSends.length == 1);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(guest.chat.value.entries.single.delivery, JamChatDelivery.sending);
      // Back: the echo lands, and it is sent.
      scripted.broadcast(const HostStatusMessage(away: false));
      scripted.broadcast(
        ChatPostedMessage(
          message: ChatMessage(
            id: 1,
            from: 'p_1',
            name: 'Mia',
            text: 'wake up',
            nonce: entry.key.substring(2),
          ),
        ),
      );
      await waitFor(
        () => guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
      );
      expect(guest.chat.value.entries.single.key, entry.key);
    });

    test('the timeout pauses while reconnecting, and a resend after the '
        'welcome starts it over', () async {
      JamGuestEngine.debugChatSendTimeout = const Duration(milliseconds: 400);
      final scripted = await _ScriptedHost.start();
      final guest = await join(scripted.joinUri);
      final entry = guest.sendChat('across a blip')!;
      await waitFor(() => scripted.chatSends.length == 1);
      scripted.answering = false;
      await scripted.dropAll();
      await waitFor(
        () => guest.connectionState == JamConnectionState.reconnecting,
      );
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(guest.chat.value.entries.single.delivery, JamChatDelivery.sending);
      // Queued meanwhile: sent after the reconnect.
      final queued = guest.sendChat('queued')!;
      scripted.answering = true;
      await waitFor(() => scripted.chatSends.length == 3);
      expect(scripted.chatSends.map((r) => r.nonce), [
        entry.key.substring(2),
        entry.key.substring(2),
        queued.key.substring(2),
      ]);
      expect(
        guest.chat.value.entries.map((e) => e.delivery),
        everyElement(JamChatDelivery.sending),
      );
      await waitFor(
        () => guest.chat.value.entries.every(
          (e) => e.delivery == JamChatDelivery.failed,
        ),
      );
    });

    test('the unsent outbox is capped', () async {
      final scripted = await _ScriptedHost.start();
      final guest = await join(scripted.joinUri);
      for (var i = 0; i < JamGuestEngine.maxUnsentChats; i++) {
        expect(guest.sendChat('m$i'), isNotNull);
      }
      expect(guest.sendChat('one too many'), isNull);
      guest.discardChat(guest.chat.value.entries.first.key);
      expect(guest.sendChat('room again'), isNotNull);
    });
  });

  group('support and blocks', () {
    test('a host before 1.4: no chat, nothing sent', () async {
      final scripted = await _ScriptedHost.start(chat: null);
      final guest = await join(scripted.joinUri);
      expect(guest.chat.value.supported, isFalse);
      expect(guest.chat.value.canSend, isFalse);
      expect(guest.sendChat('hello?'), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(scripted.chatSends, isEmpty);
    });

    test('the room switch and a per-person mute; a co-host is never '
        'blocked', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final cohost = await join(joinOf(host), name: 'Co');
      host.promotePeer(cohost.selfPeerId);
      host.setPeerCanChat(cohost.selfPeerId, false);
      host.setChatEnabled(false);
      expect(host.permissions.policy.sendMessages, isFalse);
      expect(host.chat.value.canSend, isTrue, reason: 'the host always can');
      await waitFor(
        () => guest.chat.value.sendBlock == JamChatSendBlock.chatOff,
      );
      expect(cohost.chat.value.sendBlock, JamChatSendBlock.none);
      expect(cohost.sendChat('co-host here'), isNotNull);
      host.setChatEnabled(true);
      host.setPeerCanChat(guest.selfPeerId, false);
      await waitFor(() => guest.chat.value.sendBlock == JamChatSendBlock.muted);
      host.setPeerCanChat(guest.selfPeerId, true);
      await waitFor(() => guest.chat.value.sendBlock == JamChatSendBlock.none);
      // Demoted, the co-host's mute applies again.
      host.demotePeer(cohost.selfPeerId);
      await waitFor(
        () => cohost.chat.value.sendBlock == JamChatSendBlock.muted,
      );
    });

    test('canRemoveChat by role; removal is not optimistic', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      final other = await join(joinOf(host), name: 'Sam');
      guest.sendChat('mine');
      other.sendChat('theirs');
      await waitFor(
        () =>
            guest.chat.value.entries.length == 2 &&
            guest.chat.value.entries.every(
              (e) => e.delivery == JamChatDelivery.sent,
            ),
      );
      final mine = guest.chat.value.entries.firstWhere((e) => e.mine);
      final theirs = guest.chat.value.entries.firstWhere((e) => !e.mine);
      expect(guest.canRemoveChat(mine), isTrue);
      expect(guest.canRemoveChat(theirs), isFalse);
      final pending = guest.sendChat('pending')!;
      expect(guest.canRemoveChat(pending), isFalse);
      await waitFor(
        () =>
            host.chat.value.entries.length == 3 &&
            other.chat.value.entries.length == 3,
      );
      for (final entry in host.chat.value.entries) {
        expect(host.canRemoveChat(entry), isTrue);
      }

      expect(await guest.removeChat(mine), isTrue);
      expect(
        guest.chat.value.entries.any((e) => e.key == mine.key),
        isTrue,
        reason: 'gone only when chat_removed arrives',
      );
      await waitFor(
        () => !guest.chat.value.entries.any((e) => e.key == mine.key),
      );

      host.promotePeer(guest.selfPeerId);
      await waitFor(
        () => guest.permissions.roleOf(guest.selfPeerId) == JamRole.cohost,
      );
      expect(guest.canRemoveChat(theirs), isTrue);
      expect(await guest.removeChat(theirs), isTrue);
      await waitFor(
        () =>
            other.chat.value.entries.length == 1 &&
            host.chat.value.entries.length == 1,
      );

      final hostEntry = host.chat.value.entries.single;
      expect(await host.removeChat(hostEntry), isTrue);
      expect(host.chat.value.entries, isEmpty, reason: 'host: at once');
    });

    test(
      'kicked: ended, unsent failed; the messages stay for the others',
      () async {
        final host = await startHost();
        final guest = await join(joinOf(host));
        final other = await join(joinOf(host), name: 'Sam');
        guest.sendChat('before the kick');
        await waitFor(() => other.chat.value.entries.length == 1);
        host.kickPeer(guest.selfPeerId);
        await waitFor(() => guest.sessionEnded.value != null);
        expect(guest.sessionEnded.value, JamSessionEndReason.kicked);
        expect(guest.chat.value.sendBlock, JamChatSendBlock.ended);
        expect(guest.sendChat('after'), isNull);
        expect(guest.canRemoveChat(guest.chat.value.entries.single), isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(other.chat.value.entries.single.text, 'before the kick');
        expect(host.chat.value.entries, hasLength(1));
      },
    );

    test('session end fails what was unsent; close drops the state', () async {
      final scripted = await _ScriptedHost.start();
      final guest = await join(scripted.joinUri);
      guest.sendChat('last words');
      await waitFor(() => scripted.chatSends.isNotEmpty);
      scripted.broadcast(const SessionEndedMessage());
      await scripted.dropAll();
      await waitFor(() => guest.sessionEnded.value != null);
      expect(guest.sessionEnded.value, JamSessionEndReason.hostEnded);
      expect(guest.chat.value.sendBlock, JamChatSendBlock.ended);
      expect(guest.chat.value.entries.single.delivery, JamChatDelivery.failed);
      expect(guest.retryChat(guest.chat.value.entries.single.key), isFalse);
      await guest.close();
      expect(guest.chat.value.entries, isEmpty);
      expect(guest.chat.value.sendBlock, JamChatSendBlock.ended);
    });

    test('a host that ends: ended on both sides', () async {
      final host = await startHost();
      final guest = await join(joinOf(host));
      await host.close();
      expect(host.chat.value.sendBlock, JamChatSendBlock.ended);
      expect(host.sendChat('gone'), isNull);
      await waitFor(() => guest.sessionEnded.value != null);
      expect(guest.chat.value.sendBlock, JamChatSendBlock.ended);
    });
  });

  test('a fresh rejoin keeps "mine" and the key (re-credit)', () async {
    final server = JamHostServer(
      sessionName: 'Recredit',
      reconnectGrace: const Duration(milliseconds: 100),
    );
    await server.start(address: InternetAddress.loopbackIPv4);
    addTearDown(server.close);
    final guest = await join(
      server.joinUriFor(InternetAddress.loopbackIPv4),
      clientId: 'recredit-phone',
      backoff: JamBackoff(
        initialDelay: const Duration(milliseconds: 400),
        maxDelay: const Duration(milliseconds: 400),
        jitterRatio: 0,
      ),
    );
    final entry = guest.sendChat('still mine')!;
    await waitFor(
      () => guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
    );
    final before = guest.selfPeerId;
    server.kickPeer(before, allowResume: true);
    await waitFor(
      () =>
          guest.connectionState == JamConnectionState.connected &&
          guest.selfPeerId != before,
    );
    final after = guest.chat.value.entries.single;
    expect(after.mine, isTrue);
    expect(after.key, entry.key);
    expect(after.from, guest.selfPeerId);
    expect(guest.canRemoveChat(after), isTrue);
  });

  test('after a fresh rejoin, my messages the host let go are still mine '
      'and never unread', () async {
    final server = JamHostServer(
      sessionName: 'Floor',
      reconnectGrace: const Duration(milliseconds: 100),
      maxChatBacklog: 1,
    );
    await server.start(address: InternetAddress.loopbackIPv4);
    addTearDown(server.close);
    final guest = await join(
      server.joinUriFor(InternetAddress.loopbackIPv4),
      clientId: 'floor-phone',
      backoff: JamBackoff(
        initialDelay: const Duration(milliseconds: 400),
        maxDelay: const Duration(milliseconds: 400),
        jitterRatio: 0,
      ),
    );
    guest.sendChat('mine, then let go');
    await waitFor(
      () => guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
    );
    server.postChat('newer'); // #1 leaves the host's backlog.
    await waitFor(() => guest.chat.value.entries.length == 2);
    final before = guest.selfPeerId;
    server.kickPeer(before, allowResume: true);
    await waitFor(
      () =>
          guest.connectionState == JamConnectionState.connected &&
          guest.selfPeerId != before,
    );
    // #1 is below the new backlog: kept, under the peerId it was written by.
    final old = guest.chat.value.entries.first;
    expect(old.id, 1);
    expect(old.from, before);
    expect(old.mine, isTrue);
    expect(guest.chat.value.unread, 1); // Only the host's.
    // Gone from the host: not removable by its author (it is not the
    // author's current peerId, and the host could not remove it anyway).
    expect(guest.canRemoveChat(old), isFalse);
  });

  test('what the host let go: the host cannot remove it, a guest\'s '
      'removal drops it from that guest\'s view', () async {
    final host = await startHost();
    final guest = await join(joinOf(host));
    final other = await join(joinOf(host), name: 'Sam');
    guest.sendChat('first');
    await waitFor(
      () =>
          other.chat.value.entries.length == 1 &&
          guest.chat.value.entries.single.delivery == JamChatDelivery.sent,
    );
    // Past the host's 200-message backlog; every side keeps 500.
    for (var i = 0; i < JamHostServer.defaultMaxChatBacklog; i++) {
      host.sendChat('push $i');
    }
    await waitFor(
      () =>
          guest.chat.value.entries.length == 201 &&
          other.chat.value.entries.length == 201,
    );
    final hostFirst = host.chat.value.entries.first;
    expect(hostFirst.id, 1);
    expect(host.canRemoveChat(hostFirst), isFalse);
    expect(await host.removeChat(hostFirst), isFalse);
    expect(host.canRemoveChat(host.chat.value.entries.last), isTrue);

    final mine = guest.chat.value.entries.first;
    expect(guest.canRemoveChat(mine), isTrue);
    expect(await guest.removeChat(mine), isTrue);
    await waitFor(() => guest.chat.value.entries.length == 200);
    expect(guest.chat.value.entries.first.id, 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(other.chat.value.entries, hasLength(201));
  });

  test('nothing about the chat is kept on disk or in preferences', () async {
    final host = await startHost();
    final cache = await makeTempDir();
    final guest = await JamGuestEngine.join(
      joinOf(host),
      clientName: 'Mia',
      clientId: 'disk-check',
      mediaCacheDir: cache,
    );
    addTearDown(guest.close);
    guest.sendChat('secret zebra phrase');
    await waitFor(() => host.chat.value.entries.isNotEmpty);
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      expect('${prefs.get(key)}', isNot(contains('zebra')));
    }
    for (final file in cache.listSync(recursive: true).whereType<File>()) {
      expect(
        utf8.decode(file.readAsBytesSync(), allowMalformed: true),
        isNot(contains('zebra')),
      );
    }
  });
}
