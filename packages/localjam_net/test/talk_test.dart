/// Talk on the wire (PROTOCOL.md §6.9, protocol 1.5): the floor
/// (`talk_start`, `talk_stop`, the `talk` broadcast, every release), the
/// `/voice` socket (binding, every close code, its bounds) and the relay
/// (what is relayed, to whom, what is dropped, the per-socket backlog) — a
/// real [JamHostServer] on loopback against raw sockets.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';
import 'voice_helpers.dart';

Future<JamHostServer> _host({
  JamPolicy policy = JamPolicy.jam,
  bool offerTalk = true,
  int maxTalkers = 2,
  Duration maxTalkHold = const Duration(seconds: 60),
  Duration talkIdleRelease = const Duration(seconds: 3),
  double talkStartsPerSecond = 1,
  int talkStartBurst = 3,
  int relayFramesPerSecond = 30,
  int relayFrameBurst = 15,
  int voiceSocketBacklogBytes = 64 << 10,
  Duration helloTimeout = const Duration(seconds: 10),
  Duration livenessCheckInterval = const Duration(seconds: 1),
  Duration reconnectGrace = const Duration(seconds: 30),
}) async {
  final host = JamHostServer(
    sessionName: 'TalkJam',
    policy: policy,
    offerTalk: offerTalk,
    maxTalkers: maxTalkers,
    maxTalkHold: maxTalkHold,
    talkIdleRelease: talkIdleRelease,
    talkStartsPerSecond: talkStartsPerSecond,
    talkStartBurst: talkStartBurst,
    relayFramesPerSecond: relayFramesPerSecond,
    relayFrameBurst: relayFrameBurst,
    voiceSocketBacklogBytes: voiceSocketBacklogBytes,
    helloTimeout: helloTimeout,
    livenessCheckInterval: livenessCheckInterval,
    reconnectGrace: reconnectGrace,
  );
  await host.start(address: InternetAddress.loopbackIPv4);
  addTearDown(host.close);
  return host;
}

/// A joined raw peer with its voice socket bound.
class _Peer {
  _Peer(this.ws, this.frames, this.voice);
  final WebSocket ws;
  final List<Map<String, Object?>> frames;
  final RawVoice voice;

  String get peerId => peerIdOf(frames);
  List<Map<String, Object?>> get talks => ofType(frames, 'talk');
  List<Map<String, Object?>> get errors => ofType(frames, 'error');

  void start(String nonce) => rawRequest(ws, 'talk_start', {'nonce': nonce});
  void stop() => rawRequest(ws, 'talk_stop');
}

Future<_Peer> _join(JamHostServer host, {String? clientId}) async {
  final (ws, frames) = await rawJoin(host, clientId: clientId);
  final voice = await RawVoice.bind(host, voiceKeyOf(frames));
  return _Peer(ws, frames, voice);
}

List<Map<String, Object?>> _talkers(Map<String, Object?> talk) => [
  for (final t in talk['talkers']! as List) (t as Map).cast<String, Object?>(),
];

/// Grants [peer] the floor and returns its streamId.
Future<int> _grant(_Peer peer, String nonce) async {
  final before = peer.talks.length;
  peer.start(nonce);
  await waitFor(
    () =>
        peer.talks.length > before &&
        _talkers(peer.talks.last).any((t) => t['peerId'] == peer.peerId),
    reason: 'the grant',
  );
  return _talkers(
        peer.talks.last,
      ).firstWhere((t) => t['peerId'] == peer.peerId)['streamId']!
      as int;
}

/// A voice socket over a raw TCP socket that, once bound, reads nothing:
/// a phone whose radio stopped taking bytes.
class _StuckVoice {
  _StuckVoice._(this.socket);
  final Socket socket;
  final List<int> received = [];
  late final StreamSubscription<List<int>> sub;

  static Future<_StuckVoice> bind(JamHostServer host, String key) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      host.port,
    );
    addTearDown(socket.destroy);
    final stuck = _StuckVoice._(socket);
    stuck.sub = socket.listen(stuck.received.addAll, onError: (Object _) {});
    final nonce = base64.encode(List.generate(16, (i) => i * 7));
    socket.add(
      ascii.encode(
        'GET /voice HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n'
        'Connection: Upgrade\r\nSec-WebSocket-Key: $nonce\r\n'
        'Sec-WebSocket-Version: 13\r\n\r\n',
      ),
    );
    socket.add(
      _maskedText(
        jsonEncode({
          'v': 1,
          'type': 'voice_hello',
          'seq': 1,
          'payload': {'key': key},
        }),
      ),
    );
    await waitFor(
      () => latin1.decode(stuck.received).contains('voice_ready'),
      reason: 'the stuck socket bound',
    );
    stuck.sub.pause();
    return stuck;
  }

  static List<int> _maskedText(String text) {
    final payload = utf8.encode(text);
    final mask = [1, 2, 3, 4];
    return [
      0x81,
      0x80 | payload.length, // < 126 bytes
      ...mask,
      for (var i = 0; i < payload.length; i++) payload[i] ^ mask[i % 4],
    ];
  }
}

void main() {
  group('the floor', () {
    test('a grant is broadcast to every joined peer, the requester '
        'included; the host sees it too', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'a');
      final b = await _join(host, clientId: 'b');
      final changes = <List<Talker>>[];
      host.talkChanges.listen(changes.add);
      final streamId = await _grant(a, 'n1');
      expect(streamId, 1);
      await waitFor(() => b.talks.isNotEmpty);
      expect(_talkers(b.talks.single), [
        {'peerId': a.peerId, 'streamId': 1},
      ]);
      expect(host.talkers, [Talker(peerId: a.peerId, streamId: 1)]);
      await waitFor(() => changes.isNotEmpty);
      expect(a.errors, isEmpty);
    });

    test('a repeat while holding the floor changes nothing', () async {
      final host = await _host();
      final a = await _join(host);
      await _grant(a, 'n1');
      a.start('n2');
      await settle();
      expect(a.talks, hasLength(1));
      expect(a.errors, isEmpty);
    });

    test('a full floor is busy with the nonce; the host counts against it; '
        'talk lists the floor in grant order', () async {
      final host = await _host();
      final a = await _join(host);
      final b = await _join(host);
      expect(host.startHostTalk(), 1);
      expect(host.startHostTalk(), 1, reason: 'already held');
      expect(await _grant(a, 'n1'), 2);
      expect(_talkers(a.talks.last), [
        {'peerId': 'host', 'streamId': 1},
        {'peerId': a.peerId, 'streamId': 2},
      ]);
      b.start('n2');
      await waitFor(() => b.errors.isNotEmpty);
      expect(b.errors.single, containsPair('code', 'busy'));
      expect(b.errors.single, containsPair('nonce', 'n2'));
      expect(host.startHostTalk(), 1);
      host.stopHostTalk();
      expect(await _grant(b, 'n3'), 3);
      expect(host.startHostTalk(), isNull, reason: 'the floor is full');
    });

    test('not_allowed with the nonce without the talk capability, and '
        'without a bound voice socket', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'a');
      host.setCapabilityOverride(a.peerId, JamCapability.talk, allowed: false);
      a.start('n1');
      await waitFor(() => a.errors.isNotEmpty);
      expect(a.errors.single, containsPair('code', 'not_allowed'));
      expect(a.errors.single, containsPair('nonce', 'n1'));

      final (ws, frames) = await rawJoin(host); // No voice socket.
      rawRequest(ws, 'talk_start', {'nonce': 'n2'});
      await waitFor(() => ofType(frames, 'error').isNotEmpty);
      expect(ofType(frames, 'error').single['code'], 'not_allowed');
      expect(ofType(frames, 'error').single['nonce'], 'n2');
      expect(host.talkers, isEmpty);
    });

    test('a host that offers no Talk: no welcome.talk, no voice key, no '
        '/voice, talk_start not_allowed', () async {
      final host = await _host(offerTalk: false);
      final (ws, frames) = await rawJoin(host);
      final welcome = ofType(frames, 'welcome').single;
      expect(welcome.containsKey('talk'), isFalse);
      expect((welcome['you']! as Map).containsKey('voiceKey'), isFalse);
      await expectLater(
        WebSocket.connect('ws://127.0.0.1:${host.port}/voice'),
        throwsA(isA<WebSocketException>()),
      );
      rawRequest(ws, 'talk_start', {'nonce': 'n1'});
      await waitFor(() => ofType(frames, 'error').isNotEmpty);
      expect(ofType(frames, 'error').single['code'], 'not_allowed');
      expect(host.startHostTalk(), isNull);
    });

    test('welcome.talk carries the shape, the bounds and the floor', () async {
      final host = await _host(maxTalkers: 3);
      host.startHostTalk();
      final (_, frames) = await rawJoin(host);
      expect(ofType(frames, 'welcome').single['talk'], {
        'codecs': [1],
        'sampleRate': 16000,
        'frameSamples': 640,
        'delayMs': 400,
        'maxTalkers': 3,
        'maxHoldMs': 60000,
        'talkers': [
          {'peerId': 'host', 'streamId': 1},
        ],
      });
    });

    test('over the talk-start rate is busy with the nonce', () async {
      final host = await _host(talkStartBurst: 3);
      final a = await _join(host);
      for (var i = 0; i < 3; i++) {
        await _grant(a, 'g$i');
        a.stop();
        await waitFor(() => _talkers(a.talks.last).isEmpty);
      }
      a.start('g3');
      await waitFor(() => a.errors.isNotEmpty);
      expect(a.errors.single, containsPair('code', 'busy'));
      expect(a.errors.single, containsPair('nonce', 'g3'));
      expect(host.talkers, isEmpty, reason: 'the floor was not full');
    });

    test('streamIds are never reused', () async {
      final host = await _host();
      final a = await _join(host);
      expect(await _grant(a, 'n1'), 1);
      a.stop();
      await waitFor(() => host.talkers.isEmpty);
      expect(await _grant(a, 'n2'), 2);
      expect(host.startHostTalk(), 3);
    });

    test(
      'a co-host talks when the room does not; the host talks always',
      () async {
        final host = await _host(policy: JamPolicy.jam.copyWith(talk: false));
        final a = await _join(host, clientId: 'a');
        a.start('n1');
        await waitFor(() => a.errors.isNotEmpty);
        expect(a.errors.single['code'], 'not_allowed');
        host.promotePeer(a.peerId);
        expect(await _grant(a, 'n2'), 1);
        expect(host.startHostTalk(), 2);
      },
    );
  });

  group('releases', () {
    test('talk_stop', () async {
      final host = await _host();
      final a = await _join(host);
      final b = await _join(host);
      await _grant(a, 'n1');
      a.stop();
      await waitFor(() => b.talks.length == 2);
      expect(_talkers(b.talks.last), isEmpty);
      b.stop(); // Holds nothing: nothing happens.
      await settle();
      expect(b.talks, hasLength(2));
    });

    test('the hold runs out', () async {
      final host = await _host(
        maxTalkHold: const Duration(milliseconds: 300),
        talkIdleRelease: const Duration(seconds: 10),
      );
      final a = await _join(host);
      await _grant(a, 'n1');
      await waitFor(() => host.talkers.isEmpty, reason: 'the hold released');
      // The broadcast is on its way to the peer when the host's floor
      // empties: wait for it rather than race it.
      await waitFor(
        () => _talkers(a.talks.last).isEmpty,
        reason: 'the release broadcast',
      );
    });

    test('no frame relayed for the idle window; frames keep it', () async {
      final host = await _host(
        talkIdleRelease: const Duration(milliseconds: 400),
      );
      final a = await _join(host);
      await _join(host);
      final streamId = await _grant(a, 'n1');
      for (var seq = 0; seq < 12; seq++) {
        a.voice.ws.add(talkFrame(streamId, seq));
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      expect(host.talkers, isNotEmpty, reason: 'frames keep the floor');
      await waitFor(() => host.talkers.isEmpty, reason: 'idle release');
    });

    test(
      'the control connection drops: floor released, voice closed 4003',
      () async {
        final host = await _host();
        final a = await _join(host);
        final b = await _join(host);
        await _grant(a, 'n1');
        await a.ws.close();
        expect(await a.voice.closed(), 4003);
        await waitFor(
          () => b.talks.isNotEmpty && _talkers(b.talks.last).isEmpty,
          reason: 'the release broadcast',
        );
      },
    );

    test('the voice socket closes', () async {
      final host = await _host();
      final a = await _join(host);
      await _grant(a, 'n1');
      await a.voice.ws.close();
      await waitFor(() => host.talkers.isEmpty);
      await waitFor(
        () => _talkers(a.talks.last).isEmpty,
        reason: 'the release broadcast',
      );
    });

    test('the host closes the talker\'s voice socket (1008): the floor goes '
        'with it, at once', () async {
      // An idle window far past the test's own: only the close releases.
      final host = await _host(talkIdleRelease: const Duration(seconds: 60));
      final a = await _join(host);
      final b = await _join(host);
      await _grant(a, 'n1');
      a.voice.ws.add(Uint8List(3000)); // Over the 2 KB message cap.
      expect(await a.voice.closed(), 1008);
      await waitFor(() => host.talkers.isEmpty, reason: 'the floor released');
      await waitFor(
        () => b.talks.isNotEmpty && _talkers(b.talks.last).isEmpty,
        reason: 'the release broadcast',
      );
    });

    test('the capability is taken away, from the person or the room', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'a');
      final b = await _join(host, clientId: 'b');
      await _grant(a, 'n1');
      host.setCapabilityOverride(a.peerId, JamCapability.talk, allowed: false);
      expect(host.talkers, isEmpty);
      await _grant(b, 'n2');
      host.startHostTalk();
      host.setPolicy(JamPolicy.jam.copyWith(talk: false));
      expect(host.talkers, [const Talker(peerId: 'host', streamId: 3)]);
    });

    test('a kick', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'a');
      final b = await _join(host);
      await _grant(a, 'n1');
      host.kickPeer(a.peerId);
      expect(host.talkers, isEmpty);
      expect(await a.voice.closed(), 4003);
      await waitFor(() => b.talks.length == 2);
    });

    test('session end: voice sockets close 1000 after session_ended', () async {
      final host = await _host();
      final a = await _join(host);
      await _grant(a, 'n1');
      await host.close();
      expect(await a.voice.closed(), 1000);
      expect(ofType(a.frames, 'session_ended'), hasLength(1));
    });
  });

  group('the voice socket', () {
    test('binding: voice_ready lists the live streams, never the peer\'s '
        'own', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'a');
      expect(a.voice.ofType('voice_ready').single, {'streams': <Object?>[]});
      host.startHostTalk();
      await _grant(a, 'n1');
      final again = await RawVoice.bind(host, voiceKeyOf(a.frames));
      expect(again.ofType('voice_ready').single['streams'], [
        {'peerId': 'host', 'streamId': 1},
      ]);
      final (_, other) = await rawJoin(host);
      final third = await RawVoice.bind(host, voiceKeyOf(other));
      expect(third.ofType('voice_ready').single['streams'], [
        {'peerId': 'host', 'streamId': 1},
        {'peerId': a.peerId, 'streamId': 2},
      ]);
    });

    test('4001 for a bad key, a first frame that is no voice_hello (text '
        'or binary), and silence past the hello window', () async {
      final host = await _host(
        helloTimeout: const Duration(milliseconds: 300),
        livenessCheckInterval: const Duration(milliseconds: 100),
      );
      final bad = await RawVoice.open(host);
      bad.hello('f' * 32);
      expect(await bad.closed(), 4001);
      final text = await RawVoice.open(host);
      rawSend(text.ws, 'clock_ping', {'t0': 1});
      expect(await text.closed(), 4001);
      final binary = await RawVoice.open(host);
      binary.ws.add(talkFrame(1, 0));
      expect(await binary.closed(), 4001);
      final silent = await RawVoice.open(host);
      expect(await silent.closed(), 4001);
    });

    test('a second socket with the same key replaces the first: 4002; the '
        'talker keeps the floor', () async {
      final host = await _host();
      final a = await _join(host);
      await _grant(a, 'n1');
      final second = await RawVoice.bind(host, voiceKeyOf(a.frames));
      expect(await a.voice.closed(), 4002);
      expect(host.talkers, hasLength(1));
      expect(second.done.isCompleted, isFalse);
    });

    test('4003 when the control connection is superseded by a resume, '
        'which comes with a new key', () async {
      final host = await _host();
      final a = await _join(host, clientId: 'dev');
      final (_, again) = await rawJoin(
        host,
        clientId: 'dev',
        extraHello: {'resumePeerId': a.peerId},
      );
      expect(await a.voice.closed(), 4003);
      expect(peerIdOf(again), a.peerId);
      expect(voiceKeyOf(again), isNot(voiceKeyOf(a.frames)));
      final old = await RawVoice.open(host);
      old.hello(voiceKeyOf(a.frames));
      expect(await old.closed(), 4001, reason: 'the old key is dead');
      await RawVoice.bind(host, voiceKeyOf(again));
    });

    test('half-open voice sockets are capped apart from the control '
        'plane: 503 past 8, and a join still goes through', () async {
      final host = await _host();
      for (var i = 0; i < 8; i++) {
        await RawVoice.open(host);
      }
      await expectLater(
        WebSocket.connect('ws://127.0.0.1:${host.port}/voice'),
        throwsA(isA<WebSocketException>()),
      );
      final (ws, _) = await rawJoin(host);
      expect(ws.readyState, WebSocket.open);
    });

    test('1008 for a binary message over 2 KB, a text message over 1 KB, '
        'and over 1 KB before voice_hello', () async {
      final host = await _host();
      final a = await _join(host);
      a.voice.ws.add(Uint8List(3000));
      expect(await a.voice.closed(), 1008);
      final b = await _join(host);
      b.voice.ws.add('x' * 1500);
      expect(await b.voice.closed(), 1008);
      final early = await RawVoice.open(host);
      early.ws.add('y' * 2000);
      expect(await early.closed(), 1008);
    });

    test('1008 for a socket sending past its frame rate', () async {
      final host = await _host();
      final a = await _join(host);
      for (var i = 0; i < 200; i++) {
        a.voice.ws.add(Uint8List(16));
      }
      expect(await a.voice.closed(), 1008);
    });
  });

  group('relaying', () {
    test('byte for byte to every other bound socket and the host, '
        'voice_stream first, never back to the talker', () async {
      final host = await _host();
      final a = await _join(host);
      final b = await _join(host);
      final c = await _join(host);
      final relayed = <JamRelayedTalkFrame>[];
      host.talkFrames.listen(relayed.add);
      final streamId = await _grant(a, 'n1');
      final frames = [
        for (var seq = 0; seq < 5; seq++)
          talkFrame(streamId, seq, fill: seq + 1),
      ];
      frames.forEach(a.voice.ws.add);
      for (final listener in [b, c]) {
        await waitFor(() => listener.voice.binaries.length == 5);
        expect(listener.voice.binaries, frames);
        expect(listener.voice.ofType('voice_stream'), [
          {'peerId': a.peerId, 'streamId': streamId},
        ]);
        expect(listener.voice.order.sublist(1, 3), ['text', 'binary']);
      }
      await waitFor(() => relayed.length == 5);
      expect(relayed.first.peerId, a.peerId);
      expect(relayed.map((r) => r.frame.encode()), frames);
      await settle();
      expect(a.voice.binaries, isEmpty, reason: 'never back to the talker');
      // A second stream gets its own voice_stream.
      final second = await _grant(b, 'n2');
      b.voice.ws.add(talkFrame(second, 0));
      await waitFor(() => c.voice.ofType('voice_stream').length == 2);
      expect(c.voice.ofType('voice_stream').last, {
        'peerId': b.peerId,
        'streamId': second,
      });
    });

    test('the host\'s own frames go to every bound socket', () async {
      final host = await _host();
      final a = await _join(host);
      final streamId = host.startHostTalk()!;
      final frame = TalkFrame.tryDecode(talkFrame(streamId, 0))!;
      host
        ..sendHostTalkFrame(frame)
        ..sendHostTalkFrame(TalkFrame.tryDecode(talkFrame(99, 1))!);
      await waitFor(() => a.voice.binaries.isNotEmpty);
      await settle();
      expect(a.voice.binaries.single, frame.encode());
      expect(a.voice.ofType('voice_stream').single['peerId'], 'host');
    });

    test('dropped: no floor, a wrong streamId, an old seq, a capture time '
        'out of its window, a bad shape', () async {
      final host = await _host();
      final a = await _join(host);
      final b = await _join(host);
      final now = monotonicNowUs();
      a.voice.ws.add(talkFrame(1, 0)); // No floor yet.
      final streamId = await _grant(a, 'n1');
      final drops = [
        talkFrame(streamId + 1, 0),
        talkFrame(streamId, 0, captureTimeUs: now - 2000000),
        talkFrame(streamId, 0, captureTimeUs: now + 1000000),
        talkFrame(streamId, 0, sampleRate: 8000),
        talkFrame(streamId, 0, sampleCount: 320),
        talkFrame(streamId, 0, codec: 2),
        Uint8List(348)..[0] = 1,
      ];
      drops.forEach(a.voice.ws.add);
      a.voice.ws.add(talkFrame(streamId, 5, fill: 5));
      a.voice.ws.add(talkFrame(streamId, 5, fill: 6)); // Not past 5.
      a.voice.ws.add(talkFrame(streamId, 3, fill: 7));
      a.voice.ws.add(talkFrame(streamId, 6, fill: 8));
      await waitFor(() => b.voice.binaries.length >= 2);
      await settle();
      expect(b.voice.binaries.map((f) => f[8]), [5, 6], reason: 'seqs');
      expect(b.voice.binaries.map((f) => f[28]), [5, 8], reason: 'fills');
    });

    test('a talker past its relay rate has the rest dropped', () async {
      final host = await _host(relayFrameBurst: 15);
      final a = await _join(host);
      final b = await _join(host);
      final streamId = await _grant(a, 'n1');
      final clock = Stopwatch()..start();
      final relayedAtUs = <int>[];
      host.talkFrames.listen((_) => relayedAtUs.add(clock.elapsedMicroseconds));
      for (var seq = 0; seq < 40; seq++) {
        a.voice.ws.add(talkFrame(streamId, seq));
      }
      await waitFor(() => b.voice.binaries.length >= 15);
      await settle(300);
      // The burst (full at the grant, never more than 15), plus what 30/s
      // refills while the host works through the 40: measured rather than
      // assumed, since a host stalled under load refills more.
      final windowUs = relayedAtUs.last - relayedAtUs.first;
      final refilled = (windowUs * 30 / 1e6).ceil();
      expect(
        b.voice.binaries.length,
        inInclusiveRange(15, max(20, 16 + refilled)),
      );
      expect(b.voice.binaries.length, relayedAtUs.length);
      expect(a.voice.done.isCompleted, isFalse, reason: 'not a 1008');
    });

    test('a socket that stops reading has frames dropped past its backlog '
        'while the others keep receiving, and stays open', () async {
      final host = await _host();
      final reader = await _join(host);
      final (_, stuckFrames) = await rawJoin(host);
      final stuck = await _StuckVoice.bind(host, voiceKeyOf(stuckFrames));
      final streamId = host.startHostTalk()!;
      const total = 6000;
      final rng = Random(3);
      for (var seq = 0; seq < total; seq++) {
        host.sendHostTalkFrame(
          TalkFrame(
            codec: TalkCodec.imaAdpcm,
            streamId: streamId,
            seq: seq,
            captureTimeUs: monotonicNowUs(),
            sampleRate: 16000,
            sampleCount: 640,
            payload: Uint8List.fromList(
              List.generate(324, (_) => rng.nextInt(256)),
            ),
          ),
        );
        if (seq % 10 == 9) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
      await waitFor(
        () => reader.voice.binaries.length >= total * 0.95,
        timeout: const Duration(seconds: 20),
        reason: 'the reader keeps receiving',
      );
      // Whatever the stuck socket can still read: what the kernel holds
      // plus at most the host's 64 KB, far from all of it.
      final held = stuck.received.length;
      stuck.sub.resume();
      await settle(500);
      final got = stuck.received.length - held;
      expect(got + held, lessThan(total * 352 ~/ 2));
      expect(stuck.socket.remotePort, host.port, reason: 'still connected');
    });
  });
}
