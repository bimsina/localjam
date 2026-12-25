/// The room chat on the wire (PROTOCOL.md §6.7, protocol 1.4): a real
/// [JamHostServer] on loopback against [JamGuestClient]s, raw sockets that
/// skip the client library (to forge what an honest client never sends),
/// [JamGuestSession] across reconnects, and a scripted 1.3 host.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';

Future<JamHostServer> _host({
  JamPolicy policy = JamPolicy.jam,
  int maxChatBacklog = JamHostServer.defaultMaxChatBacklog,
  int maxChatBacklogBytes = JamHostServer.defaultMaxChatBacklogBytes,
  int chatPerSecond = JamHostServer.defaultChatPerSecond,
  int chatBurst = JamHostServer.defaultChatBurst,
  int chatNoncesPerDevice = JamHostServer.defaultChatNoncesPerDevice,
  int? maxRequestsPerSecond = JamHostServer.defaultMaxRequestsPerSecond,
  Duration reconnectGrace = const Duration(seconds: 30),
  Directory? uploadDir,
  String hostName = 'Silky Puffin',
}) async {
  final host = JamHostServer(
    sessionName: 'ChatJam',
    hostName: hostName,
    policy: policy,
    maxChatBacklog: maxChatBacklog,
    maxChatBacklogBytes: maxChatBacklogBytes,
    chatPerSecond: chatPerSecond,
    chatBurst: chatBurst,
    chatNoncesPerDevice: chatNoncesPerDevice,
    maxRequestsPerSecond: maxRequestsPerSecond,
    reconnectGrace: reconnectGrace,
    uploadDir: uploadDir,
    wallClockMs: () => 1732800000000,
  );
  await host.start(address: InternetAddress.loopbackIPv4);
  addTearDown(host.close);
  return host;
}

var _seq = 100;

void _rawSend(WebSocket ws, String type, Map<String, Object?> payload) {
  ws.add(jsonEncode({'v': 1, 'type': type, 'seq': _seq++, 'payload': payload}));
}

void _rawChat(
  WebSocket ws,
  String text, {
  String? nonce,
  Map<String, Object?> extra = const {},
}) => _rawSend(ws, 'request', {
  'action': 'chat_send',
  'text': text,
  'nonce': ?nonce,
  ...extra,
});

List<Map<String, Object?>> _ofType(
  List<Map<String, Object?>> frames,
  String type,
) => [
  for (final f in frames)
    if (f['type'] == type) (f['payload']! as Map).cast<String, Object?>(),
];

/// Lets frames already on the wire land (for asserting that nothing came).
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 150));

void main() {
  group('posting', () {
    test('a send is posted to everyone, the sender included, with its '
        'nonce; ids rise; from and name come from the connection', () async {
      final host = await _host();
      final events = <JamHostEvent>[];
      host.events.listen(events.add);
      final mia = await joinGuest(host, clientName: 'Mia');
      final sam = await joinGuest(host, clientName: 'Sam');
      final miaGot = <JamChatEvent>[];
      final samGot = <JamChatEvent>[];
      mia.chatEvents.listen(miaGot.add);
      sam.chatEvents.listen(samGot.add);

      await mia.requestChatSend(text: 'hello', nonce: 'n-1');
      await mia.requestChatSend(text: 'again', nonce: 'n-2');
      await waitFor(() => samGot.length == 2 && miaGot.length == 2);

      final first = samGot.first.message!;
      expect(first.id, 1);
      expect(first.from, mia.selfPeerId);
      expect(first.name, 'Mia');
      expect(first.text, 'hello');
      expect(first.nonce, 'n-1');
      expect(first.atMs, 1732800000000);
      expect(samGot.last.message!.id, 2);
      expect(miaGot.first.message, first);
      expect(miaGot.first.isNew, isTrue);
      expect(mia.chat!.messages.map((m) => m.id), [1, 2]);
      expect(host.chatMessages.map((m) => m.text), ['hello', 'again']);
      final posted = events.where((e) => e.kind == JamHostEventKind.chatPosted);
      expect(posted.map((e) => e.chat!.id), [1, 2]);
      expect(posted.first.peerId, mia.selfPeerId);
    });

    test('offensive words are masked before anyone gets them, the host\'s '
        'own too', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host);
      _rawChat(ws, 'well shit', nonce: 'w1');
      await waitFor(() => _ofType(frames, 'chat').isNotEmpty);
      expect(_ofType(frames, 'chat').single['text'], 'well s***');
      expect(host.postChat('oh shit!')!.text, 'oh s***!');
      expect(host.chatMessages.map((m) => m.text), ['well s***', 'oh s***!']);
    });

    test('a forged from (or one claiming to be the host) is ignored', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host);
      final self = (_ofType(frames, 'welcome').single['you']! as Map)['peerId'];
      _rawChat(ws, 'it is me', nonce: 'f1', extra: {'from': 'host'});
      _rawSend(ws, 'chat', {
        'id': 99,
        'from': 'host',
        'name': 'Host',
        'text': 'a chat frame from a guest',
      });
      await waitFor(() => _ofType(frames, 'chat').isNotEmpty);
      await _settle();
      final chats = _ofType(frames, 'chat');
      expect(chats, hasLength(1));
      expect(chats.single['from'], self);
      expect(host.chatMessages.single.from, self);
      expect(host.chatMessages.single.id, 1);
    });

    test('the host posts as "host" under its name; normalized; empty is '
        'nothing', () async {
      final host = await _host();
      final guest = await joinGuest(host);
      final got = <JamChatEvent>[];
      guest.chatEvents.listen(got.add);
      expect(host.postChat('  \n\t '), isNull);
      final posted = host.postChat('  hi\r\nthere  ');
      expect(posted!.from, JamPermissions.hostPeerId);
      expect(posted.name, 'Silky Puffin');
      expect(posted.text, 'hi\nthere');
      expect(posted.nonce, isNull);
      await waitFor(() => got.isNotEmpty);
      expect(got.single.message, posted);
    });

    test('a guest send is normalized and cut; an empty one is ignored '
        'silently', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host);
      final bell = String.fromCharCode(7);
      _rawChat(ws, '$bell  \r\n ', nonce: 'e1');
      _rawChat(ws, '  ${'x' * 600}', nonce: 'e2');
      await waitFor(() => _ofType(frames, 'chat').isNotEmpty);
      await _settle();
      expect(_ofType(frames, 'error'), isEmpty);
      final chat = _ofType(frames, 'chat').single;
      expect(chat['text'], 'x' * 500);
      expect(chat['nonce'], 'e2');
    });

    test('a nonce that is not valid counts as none', () async {
      final host = await _host(
        policy: JamPolicy.jam.copyWith(sendMessages: false),
      );
      final (ws, frames) = await rawJoin(host);
      _rawChat(ws, 'x', nonce: 'not valid!');
      _rawChat(ws, 'y', nonce: 'a' * 65);
      await waitFor(() => _ofType(frames, 'error').length == 2);
      expect(
        _ofType(frames, 'error').every((e) => !e.containsKey('nonce')),
        isTrue,
      );
    });

    test('welcome.chat is always there, as an object, and carries the '
        'backlog in order', () async {
      final host = await _host();
      final (_, first) = await rawJoin(host);
      // 1.5: a host that takes voice messages (the default) says so.
      expect(_ofType(first, 'welcome').single['chat'], {
        'kinds': ['text', 'voice'],
        'messages': <Object?>[],
      });
      host.postChat('one');
      host.postChat('two');
      final late = await joinGuest(host);
      expect(late.chat!.kinds, {'text', 'voice'});
      expect(late.chat!.messages.map((m) => m.text), ['one', 'two']);
    });

    test('the name snapshot outlives the sender', () async {
      final host = await _host();
      final mia = await joinGuest(host, clientName: 'Mia');
      await mia.requestChatSend(text: 'bye', nonce: 'b1');
      await waitFor(() => host.chatMessages.isNotEmpty);
      await mia.close();
      await waitFor(() => host.peers.isEmpty);
      final late = await joinGuest(host);
      expect(late.chat!.messages.single.name, 'Mia');
      expect(late.peers, isEmpty);
    });

    test(
      'the name a message carries is capped; the hello name is not',
      () async {
        final host = await _host(hostName: '  ${'h' * 300}');
        final (ws, frames) = await rawJoin(
          host,
          extraHello: {'clientName': 'x' * 15000},
        );
        expect(host.peers.single.clientName, 'x' * 15000);
        _rawChat(ws, 'hi', nonce: 'nm');
        await waitFor(() => _ofType(frames, 'chat').isNotEmpty);
        expect(_ofType(frames, 'chat').single['name'], 'x' * 64);
        expect(host.postChat('from the host')!.name, 'h' * 64);
        expect(host.chatMessages.map((m) => m.name), ['x' * 64, 'h' * 64]);
      },
    );
  });

  group('permission', () {
    test('room switch off: not_allowed with the nonce, nothing posted; a '
        'co-host still sends, whatever its override', () async {
      final host = await _host(
        policy: JamPolicy.jam.copyWith(sendMessages: false),
      );
      final denied = <JamHostEvent>[];
      host.events
          .where((e) => e.kind == JamHostEventKind.requestDenied)
          .listen(denied.add);
      final guest = await joinGuest(host, clientName: 'G');
      final errors = <ErrorMessage>[];
      guest.errors.listen(errors.add);
      await guest.requestChatSend(text: 'hi', nonce: 'd1');
      await waitFor(() => errors.isNotEmpty);
      expect(errors.single.code, ErrorCode.notAllowed);
      expect(errors.single.nonce, 'd1');
      expect(errors.single.fatal, isFalse);
      expect(host.chatMessages, isEmpty);
      await waitFor(() => denied.isNotEmpty);
      expect(denied.single.deniedAction, RequestAction.chatSend);

      final cohost = await joinGuest(host, clientName: 'C');
      host.setCapabilityOverride(
        cohost.selfPeerId,
        JamCapability.sendMessages,
        allowed: false,
      );
      host.promotePeer(cohost.selfPeerId);
      await waitFor(
        () => cohost.permissions.cohosts.contains(cohost.selfPeerId),
      );
      await cohost.requestChatSend(text: 'co', nonce: 'c1');
      await waitFor(() => host.chatMessages.isNotEmpty);
      expect(host.chatMessages.single.from, cohost.selfPeerId);
    });

    test('a muted guest is refused; the others are not', () async {
      final host = await _host();
      final muted = await joinGuest(host);
      final other = await joinGuest(host);
      host.setCapabilityOverride(
        muted.selfPeerId,
        JamCapability.sendMessages,
        allowed: false,
      );
      await waitFor(
        () => !muted.myCapabilities.contains(JamCapability.sendMessages),
      );
      final errors = <ErrorMessage>[];
      muted.errors.listen(errors.add);
      await muted.requestChatSend(text: 'x', nonce: 'm1');
      await other.requestChatSend(text: 'y', nonce: 'o1');
      await waitFor(() => errors.isNotEmpty && host.chatMessages.isNotEmpty);
      expect(errors.single.nonce, 'm1');
      expect(host.chatMessages.single.text, 'y');
    });

    test('frames still on the way from a kicked guest are not acted on: a '
        'mute holds through the kick', () async {
      final host = await _host(chatBurst: 20);
      final (ws, frames) = await rawJoin(host, clientId: 'dev-kicked');
      final self =
          (_ofType(frames, 'welcome').single['you']! as Map)['peerId']!
              as String;
      host.setCapabilityOverride(
        self,
        JamCapability.sendMessages,
        allowed: false,
      );
      await waitFor(() => _ofType(frames, 'permissions').isNotEmpty);
      final events = <JamHostEvent>[];
      host.events.listen(events.add);
      // Sent, and still on the wire when the host kicks (which forgets the
      // peer's overrides): none of it may land.
      for (var i = 0; i < 10; i++) {
        _rawChat(ws, 'sneak $i', nonce: 's$i');
      }
      _rawSend(ws, 'request', {'action': 'pause'});
      host.kickPeer(self);
      await _settle();
      await _settle();
      expect(host.chatMessages, isEmpty);
      expect(
        events.where(
          (e) =>
              e.kind == JamHostEventKind.chatPosted ||
              e.kind == JamHostEventKind.requestDenied ||
              e.kind == JamHostEventKind.stateBroadcast,
        ),
        isEmpty,
      );
    });

    test(
      'a kind the host did not announce is refused with the nonce',
      () async {
        final host = await _host();
        final guest = await joinGuest(host);
        final errors = <ErrorMessage>[];
        guest.errors.listen(errors.add);
        // 1.5 announces "voice" too (§6.8); "sticker" is announced by no
        // host.
        await guest.requestChatSend(text: 'beep', nonce: 'k1', kind: 'sticker');
        await waitFor(() => errors.isNotEmpty);
        expect(errors.single.code, ErrorCode.notAllowed);
        expect(errors.single.nonce, 'k1');
        expect(host.chatMessages, isEmpty);
      },
    );
  });

  group('rate', () {
    test('5 at once, then busy with the nonce; the bucket refills', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host);
      for (var i = 0; i < 7; i++) {
        _rawChat(ws, 'm$i', nonce: 'r$i');
      }
      await waitFor(
        () =>
            _ofType(frames, 'chat').length == 5 &&
            _ofType(frames, 'error').length == 2,
      );
      final errors = _ofType(frames, 'error');
      expect(errors.map((e) => e['code']), ['busy', 'busy']);
      expect(errors.map((e) => e['nonce']), ['r5', 'r6']);
      expect(errors.first['message'], kChatRateLimitedBusyMessage);
      expect(errors.first['fatal'], isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      _rawChat(ws, 'later', nonce: 'r7');
      await waitFor(() => _ofType(frames, 'chat').length == 6);
      expect(_ofType(frames, 'chat').last['text'], 'later');
    });

    test('the chat rate is the device\'s: a fresh rejoin or a second socket '
        'starts no new burst', () async {
      final host = await _host();
      final (first, firstFrames) = await rawJoin(host, clientId: 'dev-r');
      for (var i = 0; i < 5; i++) {
        _rawChat(first, 'm$i', nonce: 'r$i');
      }
      await waitFor(() => _ofType(firstFrames, 'chat').length == 5);
      await first.close();
      await waitFor(() => host.peers.isEmpty);

      // The same device, joining fresh under a new peerId.
      final (again, frames) = await rawJoin(host, clientId: 'dev-r');
      _rawChat(again, 'one more', nonce: 'r5');
      await waitFor(() => _ofType(frames, 'error').isNotEmpty);
      expect(_ofType(frames, 'error').single['code'], 'busy');
      expect(_ofType(frames, 'error').single['nonce'], 'r5');
      expect(host.chatMessages, hasLength(5));

      // Another device has a burst of its own.
      final (other, otherFrames) = await rawJoin(host, clientId: 'dev-o');
      _rawChat(other, 'mine', nonce: 'o1');
      await waitFor(() => _ofType(otherFrames, 'chat').isNotEmpty);
      expect(_ofType(otherFrames, 'error'), isEmpty);
    });

    test('the request limiter comes first, and says busy with the nonce '
        'too', () async {
      final host = await _host(maxRequestsPerSecond: 1); // 3 at once.
      final (ws, frames) = await rawJoin(host);
      for (var i = 0; i < 4; i++) {
        _rawChat(ws, 'm$i', nonce: 'q$i');
      }
      await waitFor(() => _ofType(frames, 'error').isNotEmpty);
      await _settle();
      expect(_ofType(frames, 'chat'), hasLength(3));
      final error = _ofType(frames, 'error').single;
      expect(error['code'], 'busy');
      expect(error['nonce'], 'q3');
      expect(error['message'], kRateLimitedBusyMessage);
    });

    test('a chat_remove counts against the request rate only', () async {
      final host = await _host(chatBurst: 1);
      final (ws, frames) = await rawJoin(host);
      _rawChat(ws, 'keep', nonce: 'k');
      await waitFor(() => _ofType(frames, 'chat').isNotEmpty);
      for (var i = 0; i < 3; i++) {
        _rawSend(ws, 'request', {'action': 'chat_remove', 'chatId': 77});
      }
      _rawSend(ws, 'request', {'action': 'chat_remove', 'chatId': 1});
      await waitFor(() => _ofType(frames, 'chat_removed').isNotEmpty);
      expect(_ofType(frames, 'error'), isEmpty);
    });

    test('a flood of maximum-size sends stays within the bounds', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host);
      final big = 'x' * (200 * 1024);
      final closed = Completer<void>();
      unawaited(ws.done.then((_) => closed.complete()));
      for (var i = 0; i < 60; i++) {
        _rawChat(ws, big, nonce: 'f$i');
      }
      await closed.future.timeout(const Duration(seconds: 10));
      expect(host.chatMessages.length, lessThanOrEqualTo(5));
      for (final m in host.chatMessages) {
        expect(utf8.encode(m.text!).length, lessThanOrEqualTo(2000));
      }
      expect(_ofType(frames, 'chat').length, host.chatMessages.length);
      // The room still works.
      final guest = await joinGuest(host);
      expect(guest.chat!.messages.length, host.chatMessages.length);
    });
  });

  group('nonce dedup', () {
    test('a repeat on the same connection posts nothing; the answer goes to '
        'the sender alone', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host, clientId: 'dev-a');
      final other = await joinGuest(host);
      final otherGot = <JamChatEvent>[];
      other.chatEvents.listen(otherGot.add);
      _rawChat(ws, 'once', nonce: 'same');
      await waitFor(() => _ofType(frames, 'chat').length == 1);
      _rawChat(ws, 'once', nonce: 'same');
      await waitFor(() => _ofType(frames, 'chat').length == 2);
      await _settle();
      expect(host.chatMessages, hasLength(1));
      expect(otherGot, hasLength(1));
      expect(_ofType(frames, 'chat').last['id'], 1);
    });

    test(
      'across a resume and across a fresh rejoin of the same device',
      () async {
        final host = await _host();
        final first = await JamGuestClient.connect(
          host.joinUriFor(InternetAddress.loopbackIPv4),
          clientId: 'dev-b',
        );
        await first.requestChatSend(text: 'sticky', nonce: 'dup');
        await waitFor(() => host.chatMessages.length == 1);
        final peerId = first.selfPeerId;
        host.kickPeer(peerId, allowResume: true);
        await first.done;
        await first.close();

        // Resume (same peerId) and repeat: nothing new.
        final resumed = await JamGuestClient.connect(
          host.joinUriFor(InternetAddress.loopbackIPv4),
          clientId: 'dev-b',
          resumePeerId: peerId,
        );
        addTearDown(resumed.close);
        expect(resumed.selfPeerId, peerId);
        final got = <JamChatEvent>[];
        resumed.chatEvents.listen(got.add);
        await resumed.requestChatSend(text: 'sticky', nonce: 'dup');
        await waitFor(() => got.isNotEmpty);
        expect(got.single.isNew, isFalse);
        expect(host.chatMessages, hasLength(1));
        await resumed.close();
        await waitFor(() => host.peers.isEmpty);

        // A fresh join (new peerId), same device: still nothing new.
        final fresh = await JamGuestClient.connect(
          host.joinUriFor(InternetAddress.loopbackIPv4),
          clientId: 'dev-b',
        );
        addTearDown(fresh.close);
        expect(fresh.selfPeerId, isNot(peerId));
        final freshGot = <JamChatEvent>[];
        fresh.chatEvents.listen(freshGot.add);
        await fresh.requestChatSend(text: 'sticky', nonce: 'dup');
        await waitFor(() => freshGot.isNotEmpty);
        expect(host.chatMessages, hasLength(1));
        // Re-credited to the new id before its welcome.
        expect(host.chatMessages.single.from, fresh.selfPeerId);
        expect(freshGot.single.message!.from, fresh.selfPeerId);
      },
    );

    test('a repeat whose message is gone: the sender alone hears so, with '
        'its nonce; nothing is posted', () async {
      final host = await _host(maxChatBacklog: 2);
      final (ws, frames) = await rawJoin(host, clientId: 'dev-gone');
      final other = await joinGuest(host);
      final otherGot = <JamChatEvent>[];
      other.chatEvents.listen(otherGot.add);
      _rawChat(ws, 'removed later', nonce: 'g1');
      _rawChat(ws, 'evicted later', nonce: 'g2');
      await waitFor(() => _ofType(frames, 'chat').length == 2);
      expect(host.removeChat([1]), isTrue);
      host.postChat('push');
      host.postChat('push'); // #2 leaves the backlog.
      expect(host.chatMessages.map((m) => m.id), [3, 4]);
      await waitFor(() => otherGot.length == 5);
      final before = _ofType(frames, 'chat_removed').length;

      _rawChat(ws, 'removed later', nonce: 'g1');
      _rawChat(ws, 'evicted later', nonce: 'g2');
      await waitFor(() => _ofType(frames, 'chat_removed').length == before + 2);
      expect(_ofType(frames, 'chat_removed').skip(before), [
        {
          'ids': [1],
          'nonces': ['g1'],
        },
        {
          'ids': [2],
          'nonces': ['g2'],
        },
      ]);
      await _settle();
      expect(host.chatMessages.map((m) => m.id), [3, 4]);
      expect(otherGot, hasLength(5)); // Nothing reached anyone else.
      expect(_ofType(frames, 'error'), isEmpty);
    });

    test('a device remembers only its newest nonces', () async {
      final host = await _host(chatNoncesPerDevice: 2, chatBurst: 10);
      final (ws, frames) = await rawJoin(host, clientId: 'dev-c');
      for (final n in ['a', 'b', 'c']) {
        _rawChat(ws, n, nonce: n);
      }
      await waitFor(() => _ofType(frames, 'chat').length == 3);
      _rawChat(ws, 'a', nonce: 'a'); // Forgotten: posts again.
      _rawChat(ws, 'c', nonce: 'c'); // Remembered: answered, not posted.
      await waitFor(() => _ofType(frames, 'chat').length == 5);
      await _settle();
      expect(host.chatMessages.map((m) => m.text), ['a', 'b', 'c', 'a']);
    });
  });

  group('backlog', () {
    test('evicted by count, oldest first', () async {
      final host = await _host(maxChatBacklog: 3);
      for (var i = 1; i <= 5; i++) {
        host.postChat('m$i');
      }
      expect(host.chatMessages.map((m) => m.id), [3, 4, 5]);
      final guest = await joinGuest(host);
      expect(guest.chat!.messages.map((m) => m.id), [3, 4, 5]);
    });

    int encoded(ChatMessage m) => utf8.encode(jsonEncode(m.toJson())).length;

    test('evicted by bytes, never the newest', () async {
      // Each of these encodes to the same size (one-digit ids).
      final probe = await _host();
      final size = encoded(probe.postChat('aaaa')!);
      final host = await _host(maxChatBacklogBytes: 2 * size + 1);
      host.postChat('aaaa');
      host.postChat('bbbb');
      host.postChat('cccc'); // Three over the cap: the first goes.
      expect(host.chatMessages.map((m) => m.text), ['bbbb', 'cccc']);
      host.postChat('x' * 500); // Alone over the cap: kept anyway.
      expect(host.chatMessages.map((m) => m.text), ['x' * 500]);
    });

    test('the bound counts the whole message, its name too', () async {
      // Short texts, long names: a text-only count would keep all three.
      final probe = await _host(hostName: 'n' * 64);
      final size = encoded(probe.postChat('a')!);
      expect(size, greaterThan(64));
      final host = await _host(
        hostName: 'n' * 64,
        maxChatBacklogBytes: 2 * size + 1,
      );
      for (final t in ['a', 'b', 'c']) {
        host.postChat(t);
      }
      expect(host.chatMessages.map((m) => m.text), ['b', 'c']);
    });

    test('long names cannot take a welcome past the bound', () async {
      final host = await _host(chatBurst: 400, maxRequestsPerSecond: null);
      final (ws, frames) = await rawJoin(
        host,
        extraHello: {'clientName': '\u{1F600}' * 3000},
      );
      for (var i = 0; i < 250; i++) {
        _rawChat(ws, 'x', nonce: 'w$i');
      }
      await waitFor(() => _ofType(frames, 'chat').length == 250);
      final late = await joinGuest(host);
      final welcomeChat = utf8
          .encode(jsonEncode([for (final m in late.chat!.messages) m.toJson()]))
          .length;
      expect(
        welcomeChat,
        lessThanOrEqualTo(JamHostServer.defaultMaxChatBacklogBytes + 4096),
      );
      expect(host.chatMessages.first.name, '\u{1F600}' * 64);
    });
  });

  group('removal', () {
    test('author (even muted), co-host and host may; another guest may '
        'not; an unknown id says nothing', () async {
      final host = await _host();
      final author = await joinGuest(host, clientName: 'A');
      final other = await joinGuest(host, clientName: 'B');
      final cohost = await joinGuest(host, clientName: 'C');
      final removedSeen = <List<int>>[];
      other.chatEvents
          .where((e) => e.kind == JamChatEventKind.removed)
          .listen((e) => removedSeen.add(e.ids));
      final otherErrors = <ErrorMessage>[];
      other.errors.listen(otherErrors.add);

      for (var i = 0; i < 4; i++) {
        await author.requestChatSend(text: 'a$i', nonce: 'a$i');
      }
      await waitFor(() => other.chat!.messages.length == 4);

      // Another guest: refused, no nonce.
      await other.requestChatRemove(1);
      await waitFor(() => otherErrors.isNotEmpty);
      expect(otherErrors.single.code, ErrorCode.notAllowed);
      expect(otherErrors.single.nonce, isNull);
      expect(host.chatMessages, hasLength(4));

      // The author, muted meanwhile.
      host.setCapabilityOverride(
        author.selfPeerId,
        JamCapability.sendMessages,
        allowed: false,
      );
      await author.requestChatRemove(1);
      await waitFor(() => removedSeen.length == 1);
      expect(removedSeen.single, [1]);

      // A co-host.
      host.promotePeer(cohost.selfPeerId);
      await waitFor(
        () => cohost.permissions.cohosts.contains(cohost.selfPeerId),
      );
      await cohost.requestChatRemove(2);
      await waitFor(() => removedSeen.length == 2);

      // The host, several at once and an unknown one.
      expect(host.removeChat([3, 4, 99]), isTrue);
      await waitFor(() => removedSeen.length == 3);
      expect(removedSeen.last, [3, 4]);
      expect(host.removeChat([99]), isFalse);
      await author.requestChatRemove(42);
      await _settle();
      expect(removedSeen, hasLength(3));
      expect(other.chat!.messages, isEmpty);
      expect(host.chatMessages, isEmpty);
    });
  });

  group('removal of what the host no longer holds', () {
    test('a chat_remove of an id the host does not hold is answered to the '
        'requester alone', () async {
      final host = await _host(maxChatBacklog: 1);
      final author = await joinGuest(host, clientName: 'A');
      final other = await joinGuest(host, clientName: 'B');
      final authorRemoved = <List<int>>[];
      author.chatEvents
          .where((e) => e.kind == JamChatEventKind.removed)
          .listen((e) => authorRemoved.add(e.ids));
      final otherRemoved = <List<int>>[];
      other.chatEvents
          .where((e) => e.kind == JamChatEventKind.removed)
          .listen((e) => otherRemoved.add(e.ids));
      final events = <JamHostEvent>[];
      host.events.listen(events.add);
      await author.requestChatSend(text: 'old', nonce: 'o');
      await waitFor(() => other.chat!.messages.isNotEmpty);
      host.postChat('newer'); // #1 leaves the backlog.
      expect(host.holdsChat(1), isFalse);
      expect(host.holdsChat(2), isTrue);
      await author.requestChatRemove(1);
      await waitFor(() => authorRemoved.isNotEmpty);
      expect(authorRemoved.single, [1]);
      await _settle();
      expect(otherRemoved, isEmpty);
      expect(
        events.where((e) => e.kind == JamHostEventKind.chatRemoved),
        isEmpty,
      );
      expect(host.chatMessages.single.text, 'newer');
    });
  });

  group('attribution follows the device', () {
    test('a fresh rejoin re-credits: the joiner\'s welcome already says '
        'so, the others hear chat_recredit after peer_joined', () async {
      final host = await _host();
      final events = <JamHostEvent>[];
      host.events.listen(events.add);
      final (watcher, frames) = await rawJoin(host);
      final mia = await JamGuestClient.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientName: 'Mia',
        clientId: 'mia-phone',
      );
      await mia.requestChatSend(text: 'mine', nonce: 'mn');
      await waitFor(() => host.chatMessages.isNotEmpty);
      final oldId = mia.selfPeerId;
      await mia.close();
      await waitFor(() => host.peers.length == 1);

      final back = await joinGuest(
        host,
        clientName: 'Mia',
        clientId: 'mia-phone',
      );
      expect(back.selfPeerId, isNot(oldId));
      expect(back.chat!.messages.single.from, back.selfPeerId);
      expect(host.chatMessages.single.from, back.selfPeerId);

      await waitFor(() => _ofType(frames, 'chat_recredit').isNotEmpty);
      final types = [for (final f in frames) f['type']];
      expect(
        types.lastIndexOf('peer_joined'),
        lessThan(types.indexOf('chat_recredit')),
      );
      expect(_ofType(frames, 'chat_recredit').single, {
        'from': [oldId],
        'to': back.selfPeerId,
      });
      final recredit = events.singleWhere(
        (e) => e.kind == JamHostEventKind.chatRecredited,
      );
      expect(recredit.peerId, back.selfPeerId);
      expect(recredit.recreditedFrom, [oldId]);
      // The author can still remove it under the new id.
      await back.requestChatRemove(1);
      await waitFor(() => host.chatMessages.isEmpty);
      expect(watcher.readyState, WebSocket.open);
    });

    test('a supersede re-credits; a resume needs none', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host);
      final first = await joinGuest(host, clientId: 'dev-s');
      await first.requestChatSend(text: 'x', nonce: 'sx');
      await waitFor(() => host.chatMessages.isNotEmpty);
      // Back from the dead before the silence timeout: a new socket, same
      // device, no resume.
      final second = await joinGuest(host, clientId: 'dev-s');
      expect(second.selfPeerId, isNot(first.selfPeerId));
      expect(host.chatMessages.single.from, second.selfPeerId);
      await waitFor(() => _ofType(frames, 'chat_recredit').length == 1);

      host.kickPeer(second.selfPeerId, allowResume: true);
      final resumed = await JamGuestClient.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientId: 'dev-s',
        resumePeerId: second.selfPeerId,
      );
      addTearDown(resumed.close);
      expect(resumed.selfPeerId, second.selfPeerId);
      await _settle();
      expect(_ofType(frames, 'chat_recredit'), hasLength(1));
    });

    test('a kicked device\'s messages stay', () async {
      final host = await _host();
      final kicked = await joinGuest(host, clientId: 'dev-k');
      final other = await joinGuest(host);
      await kicked.requestChatSend(text: 'still here', nonce: 'k');
      await waitFor(() => other.chat!.messages.isNotEmpty);
      host.kickPeer(kicked.selfPeerId);
      await waitFor(() => other.peers.isEmpty);
      await _settle();
      expect(other.chat!.messages.single.text, 'still here');
      expect(host.chatMessages.single.text, 'still here');
    });
  });

  test('nothing about the chat is written to disk', () async {
    final dir = await Directory.systemTemp.createTemp('localjam_chat_disk');
    addTearDown(() => dir.delete(recursive: true));
    final host = await _host(uploadDir: dir);
    final before = dir.listSync(recursive: true).map((e) => e.path).toSet();
    final guest = await joinGuest(host);
    await guest.requestChatSend(text: 'secret phrase zebra', nonce: 's');
    host.postChat('another secret');
    await waitFor(() => host.chatMessages.length == 2);
    final after = dir.listSync(recursive: true);
    expect(after.map((e) => e.path).toSet(), before);
    for (final file in after.whereType<File>()) {
      expect(file.readAsStringSync(), isNot(contains('zebra')));
    }
  });

  group('compatibility', () {
    test('a guest that predates chat plays on; chat frames are just types '
        'it does not know', () async {
      final host = await _host(policy: JamPolicy.open);
      await addTrack(host);
      host.setMedia(host.playlist.single.mediaId);
      final (ws, frames) = await rawJoin(host);
      host.postChat('hi');
      _rawSend(ws, 'request', {'action': 'play'});
      await waitFor(
        () => _ofType(frames, 'state').any((s) => s['status'] == 'playing'),
      );
      expect(_ofType(frames, 'chat'), hasLength(1));
      // Its document says sendMessages; a 1.3 decoder ignores the field.
      final welcome = _ofType(frames, 'welcome').single;
      final policy = ((welcome['permissions']! as Map)['policy']! as Map);
      expect(policy['sendMessages'], isTrue);
    });

    test('against a 1.3 host (no welcome.chat) there is no chat, and a '
        'session sends none', () async {
      final fake = await FakeHost.start(
        onHello: (ws, hello) {
          ws.add(const MessageCodec().encode(fakeWelcome(), seq: 0));
        },
      );
      final client = await JamGuestClient.connect(
        joinUriForPort(fake.port),
        connectTimeout: const Duration(seconds: 2),
      );
      addTearDown(client.close);
      expect(client.chat, isNull);
      // A stray chat frame from such a host is not held.
      fake.sockets.single.add(
        const MessageCodec().encode(
          const ChatPostedMessage(
            message: ChatMessage(id: 1, from: 'host', text: 'x'),
          ),
          seq: 1,
        ),
      );
      await _settle();
      expect(client.chat, isNull);

      final session = await JamGuestSession.connect(
        joinUriForPort(fake.port),
        connectTimeout: const Duration(seconds: 2),
        clientId: 'old-host-guest',
      );
      addTearDown(session.close);
      expect(session.chat, isNull);
      await session.requestChatSend(text: 'anyone?', nonce: 'nope');
      expect(session.chatOutbox.single.failed, isTrue);
      await _settle();
      expect(
        fake.received.where(
          (f) => (f['payload'] as Map?)?['action'] == 'chat_send',
        ),
        isEmpty,
      );
    });
  });

  group('guest session', () {
    JamBackoff fast() => JamBackoff(
      initialDelay: const Duration(milliseconds: 20),
      maxDelay: const Duration(milliseconds: 100),
      jitterRatio: 0,
    );

    test('holds the chat and its outbox; a send settles on its echo', () async {
      final host = await _host();
      host.postChat('welcome');
      final session = await JamGuestSession.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientName: 'Mia',
        clientId: 'sess-1',
        backoff: fast(),
      );
      addTearDown(session.close);
      expect(session.chat!.messages.single.text, 'welcome');
      expect(session.clientName, 'Mia');
      final changes = <JamChatChange>[];
      session.chatChanges.listen(changes.add);
      await session.requestChatSend(text: 'hey', nonce: 'h1');
      expect(session.chatOutbox.single.nonce, 'h1');
      await waitFor(() => session.chatOutbox.isEmpty);
      final mine = session.chat!.messages.last;
      expect(mine.nonce, 'h1');
      expect(session.isOwnChatSend(mine), isTrue);
      expect(session.isOwnChatSend(session.chat!.messages.first), isFalse);
      // Own echo arrives as a change; a host message as an arrival.
      host.postChat('from the host');
      await waitFor(
        () => changes.any(
          (c) =>
              c.arrived.isNotEmpty && c.arrived.single.text == 'from the host',
        ),
      );
      await expectLater(
        session.requestChatSend(text: 'x', nonce: 'bad nonce'),
        throwsArgumentError,
      );
    });

    test('a refusal with its nonce marks that send failed; sending it again '
        'keeps the nonce', () async {
      final host = await _host(
        policy: JamPolicy.jam.copyWith(sendMessages: false),
      );
      final session = await JamGuestSession.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientId: 'sess-2',
        backoff: fast(),
      );
      addTearDown(session.close);
      final errors = <ErrorMessage>[];
      session.errors.listen(errors.add);
      await session.requestChatSend(text: 'no', nonce: 'nn');
      await waitFor(() => session.chatOutbox.single.failed);
      expect(errors.single.nonce, 'nn');
      host.setPolicy(JamPolicy.jam);
      await waitFor(
        () => session.myCapabilities.contains(JamCapability.sendMessages),
      );
      await session.requestChatSend(text: 'ignored', nonce: 'nn');
      await waitFor(() => session.chatOutbox.isEmpty);
      expect(host.chatMessages.single.text, 'no');
      expect(host.chatMessages.single.nonce, 'nn');
      expect(session.discardChatSend('nn'), isFalse);
    });

    test(
      'a send queued while reconnecting goes out once after the resume',
      () async {
        final host = await _host();
        final session = await JamGuestSession.connect(
          host.joinUriFor(InternetAddress.loopbackIPv4),
          clientId: 'sess-3',
          backoff: JamBackoff(
            initialDelay: const Duration(milliseconds: 300),
            maxDelay: const Duration(milliseconds: 300),
            jitterRatio: 0,
          ),
        );
        addTearDown(session.close);
        host.kickPeer(session.selfPeerId, allowResume: true);
        await waitFor(
          () => session.connectionState == JamConnectionState.reconnecting,
        );
        await session.requestChatSend(text: 'queued', nonce: 'q1');
        expect(session.chatOutbox.single.transmissions, 0);
        await waitFor(
          () =>
              session.connectionState == JamConnectionState.connected &&
              session.chatOutbox.isEmpty,
        );
        await _settle();
        expect(host.chatMessages, hasLength(1));
        expect(host.chatMessages.single.nonce, 'q1');
      },
    );

    test('an echo lost on the way back: the rejoin backlog settles it, '
        'nothing is posted twice', () async {
      final host = await _host();
      final proxy = await BlackholeProxy.start(host.port);
      final session = await JamGuestSession.connect(
        joinUriForPort(proxy.port, token: host.token),
        clientId: 'sess-4',
        backoff: fast(),
        pingInterval: const Duration(milliseconds: 100),
        livenessTimeout: const Duration(milliseconds: 600),
      );
      addTearDown(session.close);
      proxy.blackholeDownstream();
      await session.requestChatSend(text: 'lost echo', nonce: 'le');
      await waitFor(() => host.chatMessages.isNotEmpty);
      await waitFor(
        () => session.connectionState == JamConnectionState.reconnecting,
      );
      await waitFor(
        () =>
            session.connectionState == JamConnectionState.connected &&
            session.chatOutbox.isEmpty,
      );
      await _settle();
      expect(host.chatMessages, hasLength(1));
      expect(session.chat!.messages.single.nonce, 'le');
      expect(session.isOwnChatSend(session.chat!.messages.single), isTrue);
    });

    test('an echo lost, the message removed meanwhile: the resend is '
        'answered, the send settles, nothing is posted again', () async {
      final host = await _host();
      final proxy = await BlackholeProxy.start(host.port);
      final session = await JamGuestSession.connect(
        joinUriForPort(proxy.port, token: host.token),
        clientId: 'sess-gone',
        backoff: fast(),
        pingInterval: const Duration(milliseconds: 100),
        livenessTimeout: const Duration(milliseconds: 600),
      );
      addTearDown(session.close);
      proxy.blackholeDownstream();
      await session.requestChatSend(text: 'gone soon', nonce: 'gs');
      await waitFor(() => host.chatMessages.isNotEmpty);
      expect(host.removeChat([host.chatMessages.single.id]), isTrue);
      await waitFor(
        () => session.connectionState == JamConnectionState.reconnecting,
      );
      await waitFor(
        () =>
            session.connectionState == JamConnectionState.connected &&
            session.chatOutbox.isEmpty,
      );
      await _settle();
      expect(host.chatMessages, isEmpty);
      expect(session.chat!.messages, isEmpty);
    });

    test(
      'a rejoin welcome without the message: sent again, same nonce',
      () async {
        var connection = 0;
        final fake = await FakeHost.start(
          onHello: (ws, hello) {
            connection++;
            final welcome = WelcomeMessage(
              sessionId: 's_fake',
              sessionName: 'Fake',
              selfPeerId: 'p_1',
              snapshot: PlaybackSnapshot.initial,
              permissions: const JamPermissions.initial(),
              chat: const ChatBacklog(),
            );
            ws.add(const MessageCodec().encode(welcome, seq: 0));
          },
          onFrame: (ws, envelope) {
            final payload = envelope['payload'] as Map?;
            // The first connection swallows the send and dies.
            if (payload?['action'] == 'chat_send' && connection == 1) {
              unawaited(ws.close());
            }
          },
        );
        final session = await JamGuestSession.connect(
          joinUriForPort(fake.port),
          clientId: 'sess-5',
          backoff: fast(),
          connectTimeout: const Duration(seconds: 2),
        );
        addTearDown(session.close);
        await session.requestChatSend(text: 'again', nonce: 'ag');
        await waitFor(() => connection == 2);
        List<Map<String, Object?>> sends() => [
          for (final f in fake.received)
            if ((f['payload'] as Map?)?['action'] == 'chat_send')
              (f['payload']! as Map).cast<String, Object?>(),
        ];
        await waitFor(() => sends().length == 2);
        expect(sends().map((p) => p['nonce']), ['ag', 'ag']);
        expect(sends().map((p) => p['text']), ['again', 'again']);
        expect(session.chatOutbox.single.transmissions, 2);
      },
    );

    test(
      'paced under the host\'s rate: a burst is never answered busy',
      () async {
        final host = await _host();
        final session = await JamGuestSession.connect(
          host.joinUriFor(InternetAddress.loopbackIPv4),
          clientId: 'sess-6',
          backoff: fast(),
        );
        addTearDown(session.close);
        final errors = <ErrorMessage>[];
        session.errors.listen(errors.add);
        for (var i = 0; i < 6; i++) {
          await session.requestChatSend(text: 'b$i', nonce: 'b$i');
        }
        expect(
          session.chatOutbox.where((p) => p.transmissions > 0),
          hasLength(4),
        );
        await waitFor(
          () => host.chatMessages.length == 6,
          timeout: const Duration(seconds: 6),
        );
        expect(errors, isEmpty);
        expect(host.chatMessages.map((m) => m.text), [
          for (var i = 0; i < 6; i++) 'b$i',
        ]);
      },
    );
  });
}
