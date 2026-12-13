/// The guest's side of voice (PROTOCOL.md §6.8–§6.10, protocol 1.5)
/// through [JamGuestSession]: the voice channel's life (opened per welcome,
/// reopened after a socket drop, closed with the control connection),
/// `chatMediaNeeded`, nonce routing for talk and report refusals — and a
/// real end-to-end run, a host and two sessions over sockets exchanging a
/// voice message and Talk frames, beside a 1.4-style guest that knows
/// none of it.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';
import 'voice_helpers.dart';

Future<JamHostServer> _host({
  bool offerTalk = true,
  bool takeReports = true,
  JamPolicy policy = JamPolicy.jam,
  Duration chatMediaPendingTtl = const Duration(seconds: 60),
  Duration livenessCheckInterval = const Duration(seconds: 1),
  double reportsPerSecond = 0.1,
}) async {
  final host = JamHostServer(
    sessionName: 'VoiceSession',
    hostName: 'Silky Puffin',
    policy: policy,
    offerTalk: offerTalk,
    takeReports: takeReports,
    chatMediaPendingTtl: chatMediaPendingTtl,
    livenessCheckInterval: livenessCheckInterval,
    reportsPerSecond: reportsPerSecond,
  );
  await host.start(address: InternetAddress.loopbackIPv4);
  addTearDown(host.close);
  return host;
}

var _device = 0;

Future<JamGuestSession> _session(JamHostServer host, {String? name}) async {
  final session = await JamGuestSession.connect(
    host.joinUriFor(InternetAddress.loopbackIPv4),
    clientName: name ?? 'guest',
    clientId: 'voice-device-${++_device}',
    backoff: JamBackoff(
      initialDelay: const Duration(milliseconds: 20),
      maxDelay: const Duration(milliseconds: 100),
      jitterRatio: 0,
    ),
    connectTimeout: const Duration(seconds: 2),
  );
  addTearDown(session.close);
  return session;
}

Future<void> _ready(JamGuestSession session) =>
    waitFor(() => session.voiceReady, reason: 'the voice channel bound');

void main() {
  group('end to end', () {
    test('a host and two sessions over sockets: a voice message and Talk '
        'frames, played at the same instant everywhere', () async {
      final host = await _host();
      final alice = await _session(host, name: 'Alice');
      final bob = await _session(host, name: 'Bob');
      await _ready(alice);
      await _ready(bob);
      expect(alice.talk!.delayMs, 400);
      expect(bob.talk!.delayMs, 400);
      expect(alice.reportsSupported, isTrue);
      expect(alice.chat!.kinds, containsAll(['text', 'voice']));

      // A voice message: upload, post, fetch.
      final bytes = helloM4a();
      final media = await alice.uploadChatMedia(bytes);
      final nonce = ChatText.newNonce();
      final arrived = Completer<ChatMessage>();
      bob.chatChanges.listen((change) {
        for (final m in change.arrived) {
          if (m.isVoice && !arrived.isCompleted) arrived.complete(m);
        }
      });
      await alice.requestChatSend(
        text: '',
        nonce: nonce,
        kind: ChatMessage.voiceKind,
        media: media,
      );
      final message = await arrived.future.timeout(const Duration(seconds: 5));
      expect(message.from, alice.selfPeerId);
      expect(message.media, media);
      expect(message.text, 'Voice message (0:01)');
      expect(await bob.fetchChatMedia(message.media!), bytes);
      await waitFor(() => alice.chatOutbox.isEmpty, reason: 'settled');

      // Talk: the floor, then frames.
      await waitFor(
        () => alice.clock.isSynchronized && bob.clock.isSynchronized,
        reason: 'clocks synchronized',
      );
      final hostFrames = <JamRelayedTalkFrame>[];
      host.talkFrames.listen(hostFrames.add);
      final bobFrames = <JamVoiceInFrame>[];
      bob.talkFrames.listen(bobFrames.add);
      final aliceFrames = <JamVoiceInFrame>[];
      alice.talkFrames.listen(aliceFrames.add);
      var talkEvents = 0;
      bob.talkChanges.listen((_) => talkEvents++);
      alice.requestTalkStart(nonce: ChatText.newNonce());
      await waitFor(
        () => alice.talk!.talkers.any((t) => t.peerId == alice.selfPeerId),
        reason: 'the grant',
      );
      final streamId = alice.talk!.talkers.single.streamId;
      await waitFor(() => bob.talk!.talkers.isNotEmpty);
      expect(talkEvents, greaterThan(0));

      final encoder = ImaAdpcmEncoder();
      final sent = <TalkFrame>[];
      for (var seq = 0; seq < 10; seq++) {
        final frame = TalkFrame(
          codec: TalkCodec.imaAdpcm,
          streamId: streamId,
          seq: seq,
          captureTimeUs: alice.sessionNowUs,
          sampleRate: 16000,
          sampleCount: 640,
          payload: encoder.encodeBlock(
            Int16List(640)..fillRange(0, 640, seq * 50),
          ),
          last: seq == 9,
        );
        sent.add(frame);
        expect(alice.sendTalkFrame(frame), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await waitFor(() => bobFrames.length == 10, reason: 'Bob hears it');
      await waitFor(() => hostFrames.length == 10, reason: 'the host too');
      for (var i = 0; i < 10; i++) {
        // The same instant for every receiver: the talker's capture time
        // on the session clock, untouched by the relay.
        expect(bobFrames[i].peerId, alice.selfPeerId);
        expect(bobFrames[i].frame, sent[i]);
        expect(hostFrames[i].frame.captureTimeUs, sent[i].captureTimeUs);
        expect(hostFrames[i].peerId, alice.selfPeerId);
      }
      expect(bobFrames.last.frame.last, isTrue);
      await settle();
      expect(aliceFrames, isEmpty, reason: 'a talker never hears itself');

      alice.requestTalkStop();
      await waitFor(() => bob.talk!.talkers.isEmpty, reason: 'the release');

      // The host talks back.
      final hostStream = host.startHostTalk()!;
      host.sendHostTalkFrame(
        TalkFrame(
          codec: TalkCodec.imaAdpcm,
          streamId: hostStream,
          seq: 0,
          captureTimeUs: monotonicNowUs(),
          sampleRate: 16000,
          sampleCount: 640,
          payload: Uint8List(324),
        ),
      );
      await waitFor(() => aliceFrames.isNotEmpty && bobFrames.length == 11);
      expect(aliceFrames.single.peerId, 'host');
    });

    test('a 1.4-style guest is unaffected: it never opens /voice, chats as '
        'before, and reads a voice message as its text', () async {
      final host = await _host();
      final (old, oldFrames) = await rawJoin(host, clientId: 'old');
      final alice = await _session(host);
      await _ready(alice);
      alice.requestTalkStart(nonce: ChatText.newNonce());
      await waitFor(() => host.talkers.isNotEmpty);
      final media = await alice.uploadChatMedia(m4a(durationMs: 61000));
      await alice.requestChatSend(
        text: '',
        nonce: ChatText.newNonce(),
        kind: ChatMessage.voiceKind,
        media: media,
      );
      rawRequest(old, 'chat_send', {'text': 'hi all', 'nonce': 'o1'});
      await waitFor(() => host.chatMessages.length == 2);
      await waitFor(() => ofType(oldFrames, 'chat').length == 2);
      final texts = ofType(oldFrames, 'chat').map((m) => m['text']).toSet();
      expect(texts, {'Voice message (1:01)', 'hi all'});
      // What it does not know arrived and was harmless; it was told
      // nothing it must act on, and was never refused.
      expect(ofType(oldFrames, 'error'), isEmpty);
      expect(old.readyState, WebSocket.open);
      final frame = TalkFrame.tryDecode(
        talkFrame(host.talkers.single.streamId, 0),
      )!;
      expect(alice.sendTalkFrame(frame), isTrue);
      await settle();
      expect(old.readyState, WebSocket.open);
    });
  });

  group('the voice channel', () {
    test('none without welcome.talk', () async {
      final host = await _host(offerTalk: false);
      final s = await _session(host);
      await settle(300);
      expect(s.talk, isNull);
      expect(s.voiceReady, isFalse);
      expect(s.sendTalkFrame(TalkFrame.tryDecode(talkFrame(1, 0))!), isFalse);
    });

    test('reopened after its socket drops while the control connection '
        'stands', () async {
      final host = await _host();
      final s = await _session(host);
      await _ready(s);
      final changes = <bool>[];
      s.voiceReadyChanges.listen(changes.add);
      // A second socket with the session's key replaces its own (4002).
      final intruder = await RawVoice.bind(host, s.voiceKey!);
      await waitFor(() => changes.contains(false), reason: 'the drop seen');
      await waitFor(() => s.voiceReady, reason: 'reopened');
      // Its reopen replaced the intruder in turn.
      expect(await intruder.closed(), 4002);
      expect(s.connectionState, JamConnectionState.connected);
    });

    test('closed with the control connection, opened again after the '
        'reconnect with the new key', () async {
      final host = await _host();
      final s = await _session(host);
      await _ready(s);
      final firstKey = s.voiceKey;
      final changes = <bool>[];
      s.voiceReadyChanges.listen(changes.add);
      host.kickPeer(s.selfPeerId, allowResume: true);
      await waitFor(() => changes.isNotEmpty && !changes.first);
      await waitFor(
        () =>
            s.connectionState == JamConnectionState.connected &&
            s.voiceReady &&
            s.voiceKey != firstKey,
        reason: 'reconnected and bound again',
      );
    });

    test('closed with the session', () async {
      final host = await _host();
      final s = await _session(host);
      await _ready(s);
      final key = s.voiceKey!;
      await s.close();
      expect(s.voiceReady, isFalse);
      // The host dropped the key with the connection.
      final probe = await RawVoice.open(host);
      probe.hello(key);
      expect(await probe.closed(), 4001);
    });
  });

  group('routing', () {
    test('chatMediaNeeded on the first media_gone; attaching the same gone '
        'attachment fails the send the second time', () async {
      final host = await _host(
        chatMediaPendingTtl: const Duration(milliseconds: 200),
        livenessCheckInterval: const Duration(milliseconds: 50),
      );
      final s = await _session(host);
      final media = await s.uploadChatMedia(m4a());
      await waitFor(() => host.chatMediaStoreUsedBytes == 0);
      final needed = <String>[];
      s.chatMediaNeeded.listen(needed.add);
      final nonce = ChatText.newNonce();
      await s.requestChatSend(
        text: '',
        nonce: nonce,
        kind: ChatMessage.voiceKind,
        media: media,
      );
      await waitFor(() => needed.isNotEmpty, reason: 'media needed');
      expect(needed, [nonce]);
      expect(s.chatOutbox.single.failed, isFalse);
      // Without uploading it again: gone again, and now it fails.
      expect(s.attachChatMedia(nonce, media), isTrue);
      await waitFor(() => s.chatOutbox.single.failed, reason: 'failed');
      expect(needed, hasLength(1));
    });

    test('media_gone, upload again, attach: posted once', () async {
      final host = await _host(
        chatMediaPendingTtl: const Duration(milliseconds: 200),
        livenessCheckInterval: const Duration(milliseconds: 50),
      );
      final s = await _session(host);
      final bytes = m4a(seed: 4);
      final media = await s.uploadChatMedia(bytes);
      await waitFor(() => host.chatMediaStoreUsedBytes == 0);
      s.chatMediaNeeded.listen((nonce) async {
        final again = await s.uploadChatMedia(bytes);
        s.attachChatMedia(nonce, again);
      });
      await s.requestChatSend(
        text: '',
        nonce: ChatText.newNonce(),
        kind: ChatMessage.voiceKind,
        media: media,
      );
      await waitFor(() => host.chatMessages.length == 1, reason: 'posted');
      await waitFor(() => s.chatOutbox.isEmpty);
      await settle();
      expect(host.chatMessages, hasLength(1));
    });

    test(
      'a voice send without its attachment waits for attachChatMedia',
      () async {
        final host = await _host();
        final s = await _session(host);
        final nonce = ChatText.newNonce();
        await s.requestChatSend(
          text: '',
          nonce: nonce,
          kind: ChatMessage.voiceKind,
        );
        await settle();
        expect(host.chatMessages, isEmpty);
        expect(s.chatOutbox.single.failed, isFalse);
        s.attachChatMedia(nonce, await s.uploadChatMedia(m4a()));
        await waitFor(() => host.chatMessages.length == 1);
      },
    );

    test('a talk_start refusal reaches errors with its nonce and fails no '
        'chat send', () async {
      final host = await _host(policy: JamPolicy.jam.copyWith(talk: false));
      final s = await _session(host);
      await _ready(s);
      final waiting = ChatText.newNonce();
      await s.requestChatSend(
        text: '',
        nonce: waiting,
        kind: ChatMessage.voiceKind,
      );
      final errors = <ErrorMessage>[];
      s.errors.listen(errors.add);
      final nonce = ChatText.newNonce();
      s.requestTalkStart(nonce: nonce);
      await waitFor(() => errors.isNotEmpty);
      expect(errors.single.code, ErrorCode.notAllowed);
      expect(errors.single.nonce, nonce);
      expect(s.chatOutbox.single.nonce, waiting);
      expect(s.chatOutbox.single.failed, isFalse);
    });

    test(
      'requestReport answers received, notAllowed, busy, notConnected',
      () async {
        final host = await _host();
        final s = await _session(host);
        final other = await _session(host);
        expect(
          await s.requestReport(peerId: other.selfPeerId),
          JamReportAck.received,
        );
        expect(
          await s.requestReport(peerId: s.selfPeerId),
          JamReportAck.notAllowed,
        );
        expect(await s.requestReport(chatId: 1), JamReportAck.notAllowed);
        await s.requestReport(peerId: other.selfPeerId);
        await s.requestReport(peerId: other.selfPeerId);
        expect(
          await s.requestReport(peerId: other.selfPeerId),
          JamReportAck.busy,
        );
        expect(host.heldReports, hasLength(1), reason: 'one target, once');
        await s.close();
        expect(
          await s.requestReport(peerId: other.selfPeerId),
          JamReportAck.notConnected,
        );
      },
    );

    test('requestReport against a host that takes none is notAllowed at '
        'once', () async {
      final host = await _host(takeReports: false);
      final s = await _session(host);
      expect(s.reportsSupported, isFalse);
      expect(await s.requestReport(peerId: 'p_1'), JamReportAck.notAllowed);
    });
  });
}
