/// The guest in a browser: `package:localjam_net/guest.dart` compiles for
/// the web, and its `package:web` transport (WebSocket + fetch) does what
/// the `dart:io` one does against a real host (PROTOCOL.md §1, §3.1, §4,
/// §6.2–§6.5). The host runs in the VM next to the browser
/// (`web_smoke_host.dart`, via `spawnHybridUri`).
///
/// Browser only:
///
///     dart test -p chrome test/web_smoke_test.dart
///
/// The page the test runner serves is not the host's origin, as the real
/// listener page is (docs/design/WEB_GUEST.md D2), so `dart_test.yaml`
/// launches Chrome with `--disable-web-security`: the host sends no CORS
/// headers and needs none for its own page.
@TestOn('browser')
@Tags(['web'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:localjam_net/guest.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

void main() {
  test('an unreachable host fails with JamTransportException, '
      'within the connect bound', () async {
    final watch = Stopwatch()..start();
    await expectLater(
      JamGuestClient.connect(
        Uri.parse('localjam://join?v=1&token=t&host=127.0.0.1&port=1'),
        connectTimeout: const Duration(seconds: 5),
      ),
      throwsA(isA<JamTransportException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
  });

  group('against a real host', () {
    late _HostChannel channel;
    late Map<String, Object?> info;

    setUpAll(() async {
      channel = _HostChannel(spawnHybridUri('web_smoke_host.dart'));
      info = ((await channel.next())! as Map).cast<String, Object?>();
    });

    test('a host that never answers the upgrade fails the join after '
        'connectTimeout, as a JamTransportException', () async {
      final watch = Stopwatch()..start();
      await expectLater(
        JamGuestClient.connect(
          Uri.parse(
            'localjam://join?v=1&token=t&host=127.0.0.1'
            // Numbers cross the hybrid channel as JSON (doubles under wasm).
            '&port=${(info['silentPort']! as num).toInt()}',
          ),
          connectTimeout: const Duration(seconds: 1),
        ),
        throwsA(
          isA<JamTransportException>().having(
            (e) => e.cause,
            'cause',
            isA<TimeoutException>(),
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    });

    test('joins, syncs its clock, fetches media and artwork, uploads, '
        'and sees refusals as JamHttpStatusException', () async {
      final guest = await JamGuestClient.connect(
        Uri.parse(info['joinUri']! as String),
        clientName: 'browser',
        clientKind: 'web',
      );
      addTearDown(guest.close);
      expect(guest.sessionName, 'WebSmoke');
      final mediaId = info['mediaId']! as String;
      expect(guest.playlist.map((i) => i.mediaId), [mediaId]);

      // §4: the join burst lands within a second on loopback.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!guest.clock.isSynchronized) {
        if (DateTime.now().isAfter(deadline)) fail('clock never synced');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // §6.2: the whole body, verified, with progress; §6.3: `ready`.
      final progress = <double>[];
      final bytes = await guest.fetchMedia(mediaId, onProgress: progress.add);
      expect(bytes.length, info['sizeBytes']);
      expect(sha256.convert(bytes).toString(), info['sha256']);
      expect(progress.length, greaterThan(2));
      expect(progress.last, 1.0);
      var ready = false;
      for (var i = 0; i < 50 && !ready; i++) {
        channel.send(['ready', mediaId]);
        ready = (await channel.next())! as bool;
        if (!ready) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(ready, isTrue, reason: 'host recorded media_status ready');

      // §6.5: artwork, and a refused request's status.
      final art = await guest.fetchArtwork(info['artworkId']! as String);
      expect(art.length, info['artworkBytes']);
      await expectLater(
        guest.fetchArtwork('a_000000000000'),
        throwsA(
          isA<JamHttpStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );

      // Several fetches at once share the connection bound (§6.2) and all
      // complete.
      final many = await Future.wait([
        for (var i = 0; i < JamGuestClient.maxConnectionsToHost * 2; i++)
          guest.fetchArtwork(info['artworkId']! as String),
      ]);
      expect(many.every((a) => a.length == info['artworkBytes']), isTrue);

      // §6.4: an upload from bytes (the browser's file picker case).
      final upload = List<int>.generate(48 * 1024, (i) => (i * 31) & 0xff);
      final uploadProgress = <double>[];
      final added = await guest.uploadMediaStream(
        Stream.value(upload),
        length: upload.length,
        name: 'from the browser.bin',
        kind: MediaKind.audio,
        onProgress: uploadProgress.add,
      );
      expect(added.sha256, sha256.convert(upload).toString());
      expect(added.name, 'from the browser.bin');
      expect(uploadProgress.last, 1.0);
      channel.send(['playlist']);
      expect(await channel.next(), contains(added.mediaId));

      // An id that is not in the playlist never reaches the network.
      await expectLater(
        guest.fetchMedia('m_nope'),
        throwsA(isA<ArgumentError>()),
      );

      await guest.close();
      await guest.done.timeout(const Duration(seconds: 2));
    });

    test('the ping schedule and the liveness watchdog tick from the '
        'worker, not from page timers a hidden tab throttles (§3.3)', () async {
      expect(JamTicker.usesWorker, isTrue);
      // Every Timer.periodic the guest makes goes through this zone: none
      // may, or a background tab would ping once a minute.
      var pagePeriodic = 0;
      var clockReads = 0;
      final guest = await runZoned(
        () => JamGuestClient.connect(
          Uri.parse(info['joinUri']! as String),
          clientName: 'browser ticker',
          clientKind: 'web',
          pingInterval: const Duration(milliseconds: 200),
          // t0 of every ping and t3 of every frame (§4): counts the pings.
          localClockUs: () {
            clockReads++;
            return monotonicNowUs();
          },
        ),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, f) {
            pagePeriodic++;
            return parent.createPeriodicTimer(zone, period, f);
          },
        ),
      );
      addTearDown(guest.close);
      // Past the join burst (8 pings over 0.7 s): only the steady schedule.
      await Future<void>.delayed(const Duration(seconds: 1));
      final before = clockReads;
      await Future<void>.delayed(const Duration(seconds: 1));
      // ~5 pings and their pongs, two reads each.
      expect(clockReads - before, greaterThanOrEqualTo(6));
      expect(pagePeriodic, 0, reason: 'no page-timer schedule');
      expect(guest.hostSilent, isFalse);
    });

    test('voice: an attachment up and back, the voice socket bound, Talk '
        'frames both ways as bytes (§6.8, §6.9)', () async {
      final guest = await JamGuestClient.connect(
        Uri.parse(info['joinUri']! as String),
        clientName: 'browser voice',
        clientKind: 'web',
      );
      addTearDown(guest.close);
      expect(guest.chat!.kinds, contains('voice'));
      expect(guest.talk, isNotNull);
      expect(guest.voiceKey, isNotNull);

      channel.send(['m4a']);
      final bytes = Uint8List.fromList(
        ((await channel.next())! as List)
            .cast<num>()
            .map((n) => n.toInt())
            .toList(),
      );
      final media = await guest.uploadChatMedia(bytes);
      expect(media.sizeBytes, bytes.length);
      final posted = Completer<ChatMessage>();
      guest.chatEvents.listen((e) {
        final m = e.message;
        if (m != null && m.isVoice && !posted.isCompleted) posted.complete(m);
      });
      guest.requestChatSendVoice(nonce: ChatText.newNonce(), mediaId: media.id);
      final message = await posted.future.timeout(const Duration(seconds: 5));
      expect(await guest.fetchChatMedia(message.media!), bytes);

      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!guest.clock.isSynchronized) {
        if (DateTime.now().isAfter(deadline)) fail('clock never synced');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final voice = await guest.openVoiceChannel();
      final events = <JamVoiceEvent>[];
      voice.events.listen(events.add);

      // The host talks: frames arrive as bytes, its stream announced.
      channel.send(['talk', '5']);
      final hostStream = ((await channel.next())! as num).toInt();
      final frameDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (events.whereType<JamVoiceFrame>().length < 5) {
        if (DateTime.now().isAfter(frameDeadline)) fail('no host frames');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(events.first, isA<JamVoiceReady>());
      final heardFrames = events.whereType<JamVoiceFrame>().toList();
      expect(heardFrames.every((f) => f.peerId == 'host'), isTrue);
      expect(heardFrames.map((f) => f.frame.streamId).toSet(), {hostStream});
      expect(heardFrames.map((f) => f.frame.payload[4]), [0, 1, 2, 3, 4]);

      // The browser talks: its frames reach the host's player.
      final granted = Completer<int>();
      guest.talkChanges.listen((talkers) {
        for (final t in talkers) {
          if (t.peerId == guest.selfPeerId && !granted.isCompleted) {
            granted.complete(t.streamId);
          }
        }
      });
      guest.requestTalkStart(nonce: ChatText.newNonce());
      final streamId = await granted.future.timeout(const Duration(seconds: 5));
      for (var seq = 0; seq < 3; seq++) {
        expect(
          voice.send(
            TalkFrame(
              codec: TalkCodec.imaAdpcm,
              streamId: streamId,
              seq: seq,
              captureTimeUs: guest.sessionNowUs,
              sampleRate: 16000,
              sampleCount: 640,
              payload: Uint8List(324),
            ),
          ),
          isTrue,
        );
      }
      List<Object?> heard = const [];
      for (var i = 0; i < 100 && heard.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        channel.send(['heard']);
        heard = (await channel.next())! as List;
      }
      expect(heard, [guest.selfPeerId, guest.selfPeerId, guest.selfPeerId]);
      guest.requestTalkStop();
      await voice.close();
      expect(await voice.done, isNotNull);
    });

    test('the self-healing session joins too', () async {
      final session = await JamGuestSession.connect(
        Uri.parse(info['joinUri']! as String),
        clientName: 'browser session',
        clientKind: 'web',
      );
      addTearDown(session.close);
      expect(session.connectionState, JamConnectionState.connected);
      final bytes = await session.fetchMedia(info['mediaId']! as String);
      expect(sha256.convert(bytes).toString(), info['sha256']);
      await session.close();
      expect(session.connectionState, JamConnectionState.closed);
    });
  });
}

/// Request/response over the hybrid channel, one message at a time.
class _HostChannel {
  _HostChannel(this._channel) : _incoming = StreamIterator(_channel.stream);

  final StreamChannel<Object?> _channel;
  final StreamIterator<Object?> _incoming;

  void send(Object? message) => _channel.sink.add(message);

  Future<Object?> next() async {
    if (!await _incoming.moveNext()) throw StateError('hybrid host exited');
    return _incoming.current;
  }
}
