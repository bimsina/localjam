/// Voice messages and their attachments on the wire (PROTOCOL.md §6.8,
/// protocol 1.5): `POST /chat/media` and every refusal, the in-memory
/// store (pending, freeing, eviction), `GET|HEAD /chat/media/{id}`, the
/// voice `chat_send`, and the host's own `postVoice` — a real
/// [JamHostServer] on loopback, raw sockets and [JamGuestClient]s.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';
import 'voice_helpers.dart';

Future<JamHostServer> _host({
  JamPolicy policy = JamPolicy.jam,
  bool acceptVoiceMessages = true,
  int maxChatMediaBytes = 1 << 20,
  int chatMediaStoreBytes = 32 << 20,
  Duration chatMediaPendingTtl = const Duration(seconds: 60),
  int maxPendingChatMediaPerDevice = 2,
  double voiceUploadsPerSecond = 0.2,
  int voiceUploadBurst = 3,
  int maxChatBacklog = JamHostServer.defaultMaxChatBacklog,
  int chatPerSecond = JamHostServer.defaultChatPerSecond,
  int chatBurst = JamHostServer.defaultChatBurst,
  Duration uploadStallTimeout = const Duration(seconds: 30),
  int minUploadBytesPerSecond = 32 * 1024,
  Duration livenessCheckInterval = const Duration(seconds: 1),
}) async {
  final host = JamHostServer(
    sessionName: 'VoiceJam',
    hostName: 'Silky Puffin',
    policy: policy,
    acceptVoiceMessages: acceptVoiceMessages,
    maxChatMediaBytes: maxChatMediaBytes,
    chatMediaStoreBytes: chatMediaStoreBytes,
    chatMediaPendingTtl: chatMediaPendingTtl,
    maxPendingChatMediaPerDevice: maxPendingChatMediaPerDevice,
    voiceUploadsPerSecond: voiceUploadsPerSecond,
    voiceUploadBurst: voiceUploadBurst,
    maxChatBacklog: maxChatBacklog,
    chatPerSecond: chatPerSecond,
    chatBurst: chatBurst,
    uploadStallTimeout: uploadStallTimeout,
    minUploadBytesPerSecond: minUploadBytesPerSecond,
    livenessCheckInterval: livenessCheckInterval,
    wallClockMs: () => 1732800000000,
  );
  await host.start(address: InternetAddress.loopbackIPv4);
  addTearDown(host.close);
  return host;
}

String _idOf(Uint8List bytes) =>
    'cm_${sha256.convert(bytes).toString().substring(0, 12)}';

/// Uploads [bytes] for the raw peer [frames] and returns the attachment.
Future<Map<String, Object?>> _upload(
  JamHostServer host,
  List<Map<String, Object?>> frames,
  Uint8List bytes,
) async {
  final res = await postChatMedia(host, bytes, uploadKey: uploadKeyOf(frames));
  expect(res.status, anyOf(HttpStatus.created, HttpStatus.ok));
  return res.json;
}

void _voiceSend(WebSocket ws, String mediaId, String nonce, {String? text}) =>
    rawRequest(ws, 'chat_send', {
      'kind': 'voice',
      'media': mediaId,
      'nonce': nonce,
      'text': ?text,
    });

void main() {
  group('POST /chat/media', () {
    test('201 with the attachment the host derived, then 200 for the same '
        'bytes; nothing new is stored', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host, clientId: 'c1');
      final bytes = m4a(durationMs: 12400);
      final first = await postChatMedia(
        host,
        bytes,
        uploadKey: uploadKeyOf(frames),
      );
      expect(first.status, HttpStatus.created);
      expect(first.json, {
        'id': _idOf(bytes),
        'mime': 'audio/mp4',
        'sizeBytes': bytes.length,
        'durationUs': 12400000,
      });
      expect(host.chatMediaStoreUsedBytes, bytes.length);
      final again = await postChatMedia(
        host,
        bytes,
        uploadKey: uploadKeyOf(frames),
      );
      expect(again.status, HttpStatus.ok);
      expect(again.json, first.json);
      expect(host.chatMediaStoreUsedBytes, bytes.length);
    });

    test('a real AAC M4A is taken, its duration from mdhd', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host);
      final attachment = await _upload(host, frames, helloM4a());
      // mdhd counts the encoder's priming and padding (core's probe notes).
      expect(attachment['durationUs'], closeTo(836000, 5000));
    });

    test('400 for a missing or wrong X-LocalJam-Mime and for every probe '
        'failure', () async {
      // Refused bodies spend the upload rate too: off here.
      final host = await _host(voiceUploadsPerSecond: 0);
      final (_, frames) = await rawJoin(host);
      final key = uploadKeyOf(frames);
      final good = m4a();
      Future<int> post(Uint8List bytes, {String? mime = 'audio/mp4'}) async =>
          (await postChatMedia(host, bytes, uploadKey: key, mime: mime)).status;
      expect(await post(good, mime: null), HttpStatus.badRequest);
      expect(await post(good, mime: 'audio/mpeg'), HttpStatus.badRequest);
      expect(await post(m4a(firstBox: 'moov')), HttpStatus.badRequest);
      expect(await post(m4a(audio: false)), HttpStatus.badRequest);
      expect(await post(m4a(video: true)), HttpStatus.badRequest);
      expect(await post(m4a(durationMs: 0)), HttpStatus.badRequest);
      // Truncated: the last box runs past the end.
      expect(
        await post(Uint8List.sublistView(good, 0, good.length - 3)),
        HttpStatus.badRequest,
      );
      expect(
        await post(makeMediaBytes(2000)), // An MP3's worth of noise.
        HttpStatus.badRequest,
      );
      expect(host.chatMediaStoreUsedBytes, 0);
    });

    test('401 for a bad token; 405 for another method', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host);
      final key = uploadKeyOf(frames);
      expect(
        (await postChatMedia(
          host,
          m4a(),
          uploadKey: key,
          token: 'nope',
        )).status,
        HttpStatus.unauthorized,
      );
      expect(
        (await postChatMedia(
          host,
          m4a(),
          uploadKey: key,
          method: 'PUT',
        )).status,
        HttpStatus.methodNotAllowed,
      );
    });

    test('403 without a key, with a key of nobody, without send_voice, '
        'without send_messages', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host, clientId: 'c1');
      final key = uploadKeyOf(frames);
      final peerId = peerIdOf(frames);
      expect((await postChatMedia(host, m4a())).status, HttpStatus.forbidden);
      expect(
        (await postChatMedia(host, m4a(), uploadKey: 'f' * 32)).status,
        HttpStatus.forbidden,
      );
      host.setCapabilityOverride(
        peerId,
        JamCapability.sendVoice,
        allowed: false,
      );
      expect(
        (await postChatMedia(host, m4a(), uploadKey: key)).status,
        HttpStatus.forbidden,
      );
      host
        ..setCapabilityOverride(peerId, JamCapability.sendVoice, allowed: null)
        ..setCapabilityOverride(
          peerId,
          JamCapability.sendMessages,
          allowed: false,
        );
      expect(
        (await postChatMedia(host, m4a(), uploadKey: key)).status,
        HttpStatus.forbidden,
      );
      host.setCapabilityOverride(
        peerId,
        JamCapability.sendMessages,
        allowed: null,
      );
      expect(
        (await postChatMedia(host, m4a(), uploadKey: key)).status,
        HttpStatus.created,
      );
    });

    test('403 when the uploader is kicked, or loses send_voice, while the '
        'body is on its way', () async {
      final host = await _host();
      final (_, a) = await rawJoin(host, clientId: 'ca');
      final (_, b) = await rawJoin(host, clientId: 'cb');
      final kicked = await RawChatUpload.start(host, uploadKeyOf(a), m4a());
      final revoked = await RawChatUpload.start(
        host,
        uploadKeyOf(b),
        m4a(seed: 2),
      );
      await settle();
      host
        ..kickPeer(peerIdOf(a))
        ..setCapabilityOverride(
          peerIdOf(b),
          JamCapability.sendVoice,
          allowed: false,
        );
      await kicked.finish();
      await revoked.finish();
      expect(await kicked.status(), HttpStatus.forbidden);
      expect(await revoked.status(), HttpStatus.forbidden);
      expect(host.chatMediaStoreUsedBytes, 0);
    });

    test('404 for both routes when the host takes no voice messages, and '
        '"voice" is not announced', () async {
      final host = await _host(acceptVoiceMessages: false);
      final (_, frames) = await rawJoin(host);
      expect(
        (await postChatMedia(
          host,
          m4a(),
          uploadKey: uploadKeyOf(frames),
        )).status,
        HttpStatus.notFound,
      );
      expect(
        (await getChatMedia(host, _idOf(m4a()))).status,
        HttpStatus.notFound,
      );
      final chat = (ofType(frames, 'welcome').single['chat']! as Map);
      expect(chat['kinds'], ['text']);
    });

    test('408 for a body that stalls; its reservation is released', () async {
      final host = await _host(
        uploadStallTimeout: const Duration(milliseconds: 300),
        minUploadBytesPerSecond: 0,
        chatMediaStoreBytes: 64 * 1024,
      );
      final (_, frames) = await rawJoin(host);
      final big = m4a(pad: 40 * 1024);
      final stalled = await RawChatUpload.start(host, uploadKeyOf(frames), big);
      expect(await stalled.status(), HttpStatus.requestTimeout);
      // The 40 KB it reserved are back: another 40 KB fits.
      expect(
        (await postChatMedia(
          host,
          m4a(pad: 40 * 1024, seed: 9),
          uploadKey: uploadKeyOf(frames),
        )).status,
        HttpStatus.created,
      );
    });

    test('411 without a Content-Length', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host);
      final upload = await RawChatUpload.start(
        host,
        uploadKeyOf(frames),
        m4a(),
        first: 0,
        lengthHeader: false,
      );
      expect(await upload.status(), HttpStatus.lengthRequired);
    });

    test('413 over the size cap by Content-Length, and for a recording '
        'longer than 121 s', () async {
      final host = await _host(maxChatMediaBytes: 4096);
      final (_, frames) = await rawJoin(host);
      final key = uploadKeyOf(frames);
      // The refusal is read to the body's end first (§6.4), so send it.
      final big = m4a(pad: 5000);
      final tooBig = await RawChatUpload.start(
        host,
        key,
        big,
        first: big.length,
      );
      expect(await tooBig.status(), HttpStatus.requestEntityTooLarge);
      expect(
        (await postChatMedia(
          host,
          m4a(durationMs: 121001),
          uploadKey: key,
        )).status,
        HttpStatus.requestEntityTooLarge,
      );
      expect(
        (await postChatMedia(
          host,
          m4a(durationMs: 121000),
          uploadKey: key,
        )).status,
        HttpStatus.created,
      );
    });

    test(
      '429 while an attachment upload of the same peer is in flight',
      () async {
        final host = await _host();
        final (_, frames) = await rawJoin(host);
        final key = uploadKeyOf(frames);
        final slow = await RawChatUpload.start(host, key, m4a());
        await settle();
        expect(
          (await postChatMedia(host, m4a(seed: 3), uploadKey: key)).status,
          HttpStatus.tooManyRequests,
        );
        await slow.finish();
        expect(await slow.status(), HttpStatus.created);
        expect(
          (await postChatMedia(host, m4a(seed: 3), uploadKey: key)).status,
          HttpStatus.created,
        );
      },
    );

    test('429 past the pending attachments one device may hold', () async {
      final host = await _host();
      final (_, frames) = await rawJoin(host, clientId: 'c1');
      final key = uploadKeyOf(frames);
      await _upload(host, frames, m4a(seed: 1));
      await _upload(host, frames, m4a(seed: 2));
      expect(
        (await postChatMedia(host, m4a(seed: 3), uploadKey: key)).status,
        HttpStatus.tooManyRequests,
      );
    });

    test('429 with Retry-After past the voice-upload rate', () async {
      final host = await _host(maxPendingChatMediaPerDevice: 20);
      final (_, frames) = await rawJoin(host, clientId: 'c1');
      for (var i = 0; i < 3; i++) {
        await _upload(host, frames, m4a(seed: i));
      }
      final res = await postChatMedia(
        host,
        m4a(seed: 9),
        uploadKey: uploadKeyOf(frames),
      );
      expect(res.status, HttpStatus.tooManyRequests);
      final retry = int.parse(res.headers.value('retry-after')!);
      expect(retry, inInclusiveRange(1, 5));
    });

    test('507 when pending attachments fill the store; uploads in flight '
        'count against it', () async {
      final host = await _host(
        chatMediaStoreBytes: 24 * 1024,
        maxPendingChatMediaPerDevice: 20,
        voiceUploadsPerSecond: 0,
      );
      final (_, a) = await rawJoin(host, clientId: 'ca');
      final (_, b) = await rawJoin(host, clientId: 'cb');
      await _upload(host, a, m4a(pad: 10 * 1024, seed: 1));
      final inFlight = await RawChatUpload.start(
        host,
        uploadKeyOf(a),
        m4a(pad: 10 * 1024, seed: 2),
      );
      await settle();
      expect(
        (await postChatMedia(
          host,
          m4a(pad: 6 * 1024, seed: 3),
          uploadKey: uploadKeyOf(b),
        )).status,
        HttpStatus.insufficientStorage,
      );
      await inFlight.finish();
      expect(await inFlight.status(), HttpStatus.created);
    });
  });

  group('store', () {
    test('an attachment no chat_send refers to is dropped after its TTL; '
        'a send then is media_gone', () async {
      final host = await _host(
        chatMediaPendingTtl: const Duration(milliseconds: 300),
        livenessCheckInterval: const Duration(milliseconds: 100),
      );
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final attachment = await _upload(host, frames, m4a());
      expect(host.chatMediaStoreUsedBytes, greaterThan(0));
      await waitFor(
        () => host.chatMediaStoreUsedBytes == 0,
        reason: 'the pending attachment dropped',
      );
      _voiceSend(ws, attachment['id']! as String, 'n1');
      await waitFor(() => ofType(frames, 'error').isNotEmpty);
      expect(
        ofType(frames, 'error').single,
        containsPair('code', 'media_gone'),
      );
      expect(ofType(frames, 'error').single, containsPair('nonce', 'n1'));
    });

    test('freed with its message on chat_remove', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final id = (await _upload(host, frames, m4a()))['id']! as String;
      _voiceSend(ws, id, 'n1');
      await waitFor(() => host.chatMessages.isNotEmpty);
      expect((await getChatMedia(host, id)).status, HttpStatus.ok);
      rawRequest(ws, 'chat_remove', {'chatId': host.chatMessages.single.id});
      await waitFor(() => host.chatMessages.isEmpty);
      expect((await getChatMedia(host, id)).status, HttpStatus.notFound);
      expect(host.chatMediaStoreUsedBytes, 0);
      expect(host.holdsChatMedia(id), isFalse);
    });

    test('freed when its message leaves the backlog', () async {
      final host = await _host(maxChatBacklog: 2);
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final id = (await _upload(host, frames, m4a()))['id']! as String;
      _voiceSend(ws, id, 'n1');
      await waitFor(() => host.chatMessages.length == 1);
      host
        ..postChat('one')
        ..postChat('two');
      expect(host.chatMessages.map((m) => m.text), ['one', 'two']);
      expect((await getChatMedia(host, id)).status, HttpStatus.notFound);
      expect(host.chatMediaStoreUsedBytes, 0);
    });

    test('one attachment under two messages is freed with the last', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final id = (await _upload(host, frames, m4a()))['id']! as String;
      _voiceSend(ws, id, 'n1');
      await waitFor(() => host.chatMessages.length == 1);
      // The same device may post bytes it uploaded again (§6.8).
      _voiceSend(ws, id, 'n2');
      await waitFor(() => host.chatMessages.length == 2);
      final [first, second] = host.chatMessages;
      host.removeChat([first.id]);
      expect((await getChatMedia(host, id)).status, HttpStatus.ok);
      host.removeChat([second.id]);
      expect((await getChatMedia(host, id)).status, HttpStatus.notFound);
      expect(host.chatMediaStoreUsedBytes, 0);
    });

    test('a full store evicts the oldest messages\' attachments; their '
        'messages stay, their fetch is 404', () async {
      final host = await _host(
        chatMediaStoreBytes: 34 * 1024,
        voiceUploadsPerSecond: 0,
        chatPerSecond: 0,
      );
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final ids = <String>[];
      for (var i = 0; i < 3; i++) {
        final id =
            (await _upload(host, frames, m4a(pad: 10 * 1024, seed: i)))['id']!
                as String;
        _voiceSend(ws, id, 'n$i');
        await waitFor(() => host.chatMessages.length == i + 1);
        ids.add(id);
      }
      // A fourth 10 KB needs room: the oldest message's attachment goes.
      final fourth = await _upload(host, frames, m4a(pad: 10 * 1024, seed: 7));
      expect(fourth['id'], isNotNull);
      expect((await getChatMedia(host, ids[0])).status, HttpStatus.notFound);
      expect((await getChatMedia(host, ids[1])).status, HttpStatus.ok);
      expect((await getChatMedia(host, ids[2])).status, HttpStatus.ok);
      expect(host.chatMessages, hasLength(3), reason: 'the messages stay');
      expect(host.chatMessages.first.media!.id, ids[0]);
      expect(host.chatMediaStoreUsedBytes, lessThanOrEqualTo(34 * 1024));
    });
  });

  group('GET|HEAD /chat/media/{id}', () {
    late JamHostServer host;
    late Uint8List bytes;
    late String id;

    setUp(() async {
      host = await _host();
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      bytes = m4a(pad: 3000);
      id = (await _upload(host, frames, bytes))['id']! as String;
      _voiceSend(ws, id, 'n1');
      await waitFor(() => host.chatMessages.isNotEmpty);
    });

    test('200 with its mime, length, Accept-Ranges and no-store', () async {
      final res = await getChatMedia(host, id);
      expect(res.status, HttpStatus.ok);
      expect(res.body, bytes);
      expect(res.headers.contentType?.mimeType, 'audio/mp4');
      expect(res.headers.contentLength, bytes.length);
      expect(res.headers.value('accept-ranges'), 'bytes');
      expect(res.headers.value('cache-control'), 'no-store');
      expect(host.chatMediaBytes(id), bytes);
    });

    test('206 for a satisfiable Range, 416 for one that is not, HEAD '
        'without a body', () async {
      final part = await getChatMedia(
        host,
        id,
        headers: {'range': 'bytes=10-19'},
      );
      expect(part.status, HttpStatus.partialContent);
      expect(part.body, bytes.sublist(10, 20));
      expect(
        part.headers.value('content-range'),
        'bytes 10-19/${bytes.length}',
      );
      final none = await getChatMedia(
        host,
        id,
        headers: {'range': 'bytes=${bytes.length}-'},
      );
      expect(none.status, HttpStatus.requestedRangeNotSatisfiable);
      final head = await getChatMedia(host, id, method: 'HEAD');
      expect(head.status, HttpStatus.ok);
      expect(head.body, isEmpty);
      expect(head.headers.contentLength, bytes.length);
      expect(head.headers.value('cache-control'), 'no-store');
    });

    test('404 for a pending attachment, an id never uploaded, a malformed '
        'id; 401 bad token; 405 another method', () async {
      final (_, frames) = await rawJoin(host, clientId: 'c2');
      final pending = (await _upload(host, frames, m4a(seed: 5)))['id']!;
      expect(
        (await getChatMedia(host, pending as String)).status,
        HttpStatus.notFound,
      );
      expect(
        (await getChatMedia(host, 'cm_${'0' * 12}')).status,
        HttpStatus.notFound,
      );
      expect((await getChatMedia(host, '../etc')).status, HttpStatus.notFound);
      expect(
        (await getChatMedia(host, id, token: 'nope')).status,
        HttpStatus.unauthorized,
      );
      expect(
        (await getChatMedia(host, id, method: 'DELETE')).status,
        HttpStatus.methodNotAllowed,
      );
    });
  });

  group('voice chat_send', () {
    test(
      'posted with the host\'s fallback text, the request text ignored, '
      'media echoed; a client that does not know "voice" reads the text',
      () async {
        final host = await _host();
        final (ws, frames) = await rawJoin(host, clientId: 'c1');
        final (_, other) = await rawJoin(host, clientId: 'c2');
        final bytes = m4a(durationMs: 12400);
        final attachment = await _upload(host, frames, bytes);
        _voiceSend(ws, attachment['id']! as String, 'n1', text: 'forged');
        await waitFor(() => ofType(other, 'chat').isNotEmpty);
        final posted = ofType(other, 'chat').single;
        expect(posted['kind'], 'voice');
        expect(posted['text'], 'Voice message (0:12)');
        expect(posted['media'], attachment);
        expect(posted['nonce'], 'n1');
        expect(posted['from'], peerIdOf(frames));
        // The sender gets it too: its acknowledgement.
        await waitFor(() => ofType(frames, 'chat').isNotEmpty);
      },
    );

    test('check order: not_allowed, then media_gone, then busy — each with '
        'the nonce — then posted', () async {
      final host = await _host(chatPerSecond: 1, chatBurst: 1);
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final peerId = peerIdOf(frames);
      final id = (await _upload(host, frames, m4a()))['id']! as String;
      List<Map<String, Object?>> errors() => ofType(frames, 'error');

      host.setCapabilityOverride(
        peerId,
        JamCapability.sendVoice,
        allowed: false,
      );
      // No right AND no attachment: the rights come first.
      _voiceSend(ws, 'cm_${'0' * 12}', 'a1');
      await waitFor(() => errors().length == 1);
      expect(errors()[0], containsPair('code', 'not_allowed'));
      expect(errors()[0], containsPair('nonce', 'a1'));
      host.setCapabilityOverride(
        peerId,
        JamCapability.sendVoice,
        allowed: null,
      );

      _voiceSend(ws, 'cm_${'0' * 12}', 'a2');
      await waitFor(() => errors().length == 2);
      expect(errors()[1], containsPair('code', 'media_gone'));
      expect(errors()[1], containsPair('nonce', 'a2'));

      host.postChat('spend nothing'); // The host is not rate-limited.
      rawRequest(ws, 'chat_send', {'text': 'spends the one token'});
      await waitFor(() => host.chatMessages.length == 2);
      _voiceSend(ws, id, 'a3');
      await waitFor(() => errors().length == 3);
      expect(errors()[2], containsPair('code', 'busy'));
      expect(errors()[2], containsPair('nonce', 'a3'));

      await Future<void>.delayed(const Duration(milliseconds: 1100));
      _voiceSend(ws, id, 'a3');
      await waitFor(() => host.chatMessages.length == 3);
      expect(host.chatMessages.last.isVoice, isTrue);
    });

    test('media_gone, then the same bytes again and the same nonce: posted '
        'once; a repeat of the nonce posts nothing', () async {
      final host = await _host(
        chatMediaPendingTtl: const Duration(milliseconds: 200),
        livenessCheckInterval: const Duration(milliseconds: 50),
      );
      final (ws, frames) = await rawJoin(host, clientId: 'c1');
      final bytes = m4a();
      final id = (await _upload(host, frames, bytes))['id']! as String;
      await waitFor(() => host.chatMediaStoreUsedBytes == 0);
      _voiceSend(ws, id, 'n1');
      await waitFor(() => ofType(frames, 'error').isNotEmpty);
      expect(ofType(frames, 'error').single['code'], 'media_gone');
      expect((await _upload(host, frames, bytes))['id'], id);
      _voiceSend(ws, id, 'n1');
      await waitFor(() => host.chatMessages.length == 1);
      _voiceSend(ws, id, 'n1');
      await settle();
      expect(host.chatMessages, hasLength(1));
      expect(ofType(frames, 'chat'), hasLength(2), reason: 'echo + resend');
    });

    test('an attachment another device uploaded is media_gone', () async {
      final host = await _host();
      final (_, a) = await rawJoin(host, clientId: 'ca');
      final (wsB, b) = await rawJoin(host, clientId: 'cb');
      final id = (await _upload(host, a, m4a()))['id']! as String;
      _voiceSend(wsB, id, 'n1');
      await waitFor(() => ofType(b, 'error').isNotEmpty);
      expect(ofType(b, 'error').single['code'], 'media_gone');
      expect(host.chatMessages, isEmpty);
    });

    test('a device is not remembered as an uploader past its claim: once it '
        'lapses unposted, a send is media_gone even while another device\'s '
        'message keeps the bytes held', () async {
      // Every device that ever uploaded held bytes stayed on record for as
      // long as any message referred to them: one entry (a copy of its
      // `clientId`, up to the 16 KB of a hello) per rejoin, without bound.
      final host = await _host(
        chatMediaPendingTtl: const Duration(milliseconds: 300),
        livenessCheckInterval: const Duration(milliseconds: 100),
        voiceUploadsPerSecond: 0,
      );
      final bytes = m4a();
      final (wsA, a) = await rawJoin(host, clientId: 'ca');
      final id = (await _upload(host, a, bytes))['id']! as String;
      _voiceSend(wsA, id, 'a1');
      await waitFor(() => host.chatMessages.length == 1);
      final (wsB, b) = await rawJoin(host, clientId: 'cb');
      expect((await _upload(host, b, bytes))['id'], id);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(host.holdsChatMedia(id), isTrue, reason: "a's message holds it");
      _voiceSend(wsB, id, 'b1');
      await waitFor(() => ofType(b, 'error').isNotEmpty);
      expect(ofType(b, 'error').single['code'], 'media_gone');
      // Uploading again (the same id) is the way back, as for any lapse.
      expect((await _upload(host, b, bytes))['id'], id);
      _voiceSend(wsB, id, 'b1');
      await waitFor(() => host.chatMessages.length == 2);
      // A device that posted the bytes may post them again (§6.8).
      _voiceSend(wsA, id, 'a2');
      await waitFor(() => host.chatMessages.length == 3);
    });

    test('the uploader is its device: a rejoin within the TTL posts what '
        'the old connection uploaded', () async {
      final host = await _host();
      final (ws, a) = await rawJoin(host, clientId: 'c1');
      final id = (await _upload(host, a, m4a()))['id']! as String;
      await ws.close();
      await waitFor(() => host.peers.isEmpty);
      final (ws2, a2) = await rawJoin(host, clientId: 'c1');
      _voiceSend(ws2, id, 'n1');
      await waitFor(() => host.chatMessages.isNotEmpty);
      expect(host.chatMessages.single.from, peerIdOf(a2));
    });

    test(
      'a host that takes no voice messages refuses one not_allowed',
      () async {
        final host = await _host(acceptVoiceMessages: false);
        final (ws, frames) = await rawJoin(host);
        _voiceSend(ws, 'cm_${'0' * 12}', 'n1');
        await waitFor(() => ofType(frames, 'error').isNotEmpty);
        expect(ofType(frames, 'error').single['code'], 'not_allowed');
        expect(ofType(frames, 'error').single['nonce'], 'n1');
      },
    );

    test('JamGuestClient: upload, send, fetch; JamChatMediaRefused and '
        'JamChatMediaGone', () async {
      final host = await _host();
      final guest = await joinGuest(host, clientId: 'g1');
      final listener = await joinGuest(host, clientId: 'g2');
      expect(guest.chat!.kinds, contains('voice'));
      final bytes = helloM4a();
      final attachment = await guest.uploadChatMedia(bytes);
      expect(attachment.id, _idOf(bytes));
      final posted = Completer<ChatMessage>();
      listener.chatEvents.listen((e) {
        if (e.message?.isVoice ?? false) posted.complete(e.message);
      });
      guest.requestChatSendVoice(nonce: 'n1', mediaId: attachment.id);
      final message = await posted.future.timeout(const Duration(seconds: 5));
      expect(message.media, attachment);
      expect(await listener.fetchChatMedia(message.media!), bytes);

      await expectLater(
        guest.uploadChatMedia(makeMediaBytes(100)),
        throwsA(
          isA<JamChatMediaRefused>().having(
            (e) => e.status,
            'status',
            HttpStatus.badRequest,
          ),
        ),
      );
      host.removeChat([message.id]);
      await expectLater(
        listener.fetchChatMedia(message.media!),
        throwsA(isA<JamChatMediaGone>()),
      );
    });
  });

  group('host postVoice', () {
    test(
      'posts from the host with its attachment, served and readable',
      () async {
        final host = await _host();
        final (_, frames) = await rawJoin(host);
        final bytes = m4a(durationMs: 2500);
        final message = await host.postVoice(bytes);
        expect(message, isNotNull);
        expect(message!.from, 'host');
        expect(message.text, 'Voice message (0:03)');
        expect(message.media!.id, _idOf(bytes));
        expect(host.holdsChatMedia(message.media!.id), isTrue);
        expect(host.chatMediaBytes(message.media!.id), bytes);
        await waitFor(() => ofType(frames, 'chat').isNotEmpty);
        expect((await getChatMedia(host, message.media!.id)).body, bytes);
      },
    );

    test('null for bytes that fail the check, too big or too long, or with '
        'voice messages off', () async {
      final host = await _host(maxChatMediaBytes: 4096);
      expect(await host.postVoice(makeMediaBytes(300)), isNull);
      expect(await host.postVoice(m4a(pad: 5000)), isNull);
      expect(await host.postVoice(m4a(durationMs: 130000)), isNull);
      expect(host.chatMessages, isEmpty);
      final off = await _host(acceptVoiceMessages: false);
      expect(await off.postVoice(m4a()), isNull);
    });
  });
}
