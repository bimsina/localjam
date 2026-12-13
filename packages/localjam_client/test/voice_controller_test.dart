/// The voice machinery both engines share (protocol 1.5, docs/design/
/// VOICE.md "Tests" for the client): recording, delivery, clip playback,
/// Talk capture and playout timing, ducking, block and report — against a
/// fake audio facade and a scripted side, on scripted clocks.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_client/src/voice_controller.dart';

import 'voice_test_fakes.dart';

class _Harness {
  _Harness({bool host = false, bool canRecord = true, bool canPlay = true})
    : audio = FakeVoiceAudio(canRecord: canRecord, canPlay: canPlay),
      side = FakeVoiceSide(isHost: host) {
    sync = AudioSyncController(
      player: audio,
      sessionNowUs: clock.sessionNowUs,
      localNowUs: clock.localNowUs,
      sessionToLocalUs: clock.sessionToLocalUs,
      resolveMediaPath: (_) async => null,
      events: audio.events,
    );
    voice = JamVoiceController(audio: audio, sync: sync, side: side);
    side.controller = voice;
  }

  final FakeVoiceAudio audio;
  final FakeVoiceSide side;
  final VoiceClock clock = VoiceClock();
  late final AudioSyncController sync;
  late final JamVoiceController voice;

  final List<JamVoiceRecordingEnd> recordingEnds = [];
  final List<JamTalkEnd> talkEnds = [];

  Future<void> start() async {
    voice.recordingEnds.listen(recordingEnds.add);
    voice.talkEnds.listen(talkEnds.add);
    await voice.start();
    await settle();
  }

  Future<void> dispose() async {
    await voice.dispose();
    await sync.dispose();
  }

  JamChatState get chat => side.tracker.state.value;
}

Future<void> settle([int ms = 5]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// Polls [condition] until it holds (5 s at most).
Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('condition never held');
    await settle(2);
  }
}

ChatMessage _voiceMessage(
  int id,
  String from, {
  String? nonce,
  required ChatAttachment media,
  String name = 'Mia',
}) => ChatMessage(
  id: id,
  kind: ChatMessage.voiceKind,
  from: from,
  name: name,
  atMs: DateTime.now().millisecondsSinceEpoch,
  text: ChatText.voiceFallback(media.durationUs),
  nonce: nonce,
  media: media,
);

ChatAttachment _attachment(int n, {int size = 4000}) => ChatAttachment(
  id: 'cm_${n.toRadixString(16).padLeft(12, '0')}',
  mime: ChatAttachment.voiceMime,
  sizeBytes: size,
  durationUs: 3000000,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _Harness h;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('localjam_voice_test');
    JamVoiceController.tempDirProvider = () async => tempDir;
    JamVoiceController.clipCacheBytes = 16 << 20;
    JamVoiceController.floorTimeout = const Duration(seconds: 2);
    JamVoiceController.clipEndGrace = const Duration(seconds: 3);
    JamVoiceController.clipUnknownDurationLimit = const Duration(seconds: 10);
  });

  tearDown(() async {
    await h.dispose();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  Future<_Harness> harness({
    bool host = false,
    bool canRecord = true,
    bool canPlay = true,
  }) async {
    h = _Harness(host: host, canRecord: canRecord, canPlay: canPlay);
    await h.start();
    return h;
  }

  List<FileSystemEntity> tempFiles() =>
      tempDir.existsSync() ? tempDir.listSync() : const [];

  group('recording', () {
    test(
      'each block answers notAllowed, with the block the UI shows',
      () async {
        await harness();
        final side = h.side;
        expect(h.voice.voiceBlock(), JamVoiceBlock.none);
        expect(h.chat.canSendVoice, isTrue);

        side.voiceAccepted = false;
        expect(h.voice.voiceBlock(), JamVoiceBlock.unsupported);
        expect(await h.voice.startRecording(), JamVoiceStartResult.notAllowed);
        side.voiceAccepted = true;

        side.chatSendBlock = JamChatSendBlock.chatOff;
        expect(h.voice.voiceBlock(), JamVoiceBlock.chatBlocked);
        expect(await h.voice.startRecording(), JamVoiceStartResult.notAllowed);
        side.chatSendBlock = JamChatSendBlock.none;

        side.permissions = JamPermissions.initial(
          policy: JamPolicy.jam.copyWith(sendVoice: false),
        );
        expect(h.voice.voiceBlock(), JamVoiceBlock.voiceOff);
        expect(await h.voice.startRecording(), JamVoiceStartResult.notAllowed);

        side.permissions = const JamPermissions(
          rev: 1,
          policy: JamPolicy.jam,
          overrides: {
            'p_me': {JamCapability.sendVoice: false},
          },
        );
        expect(h.voice.voiceBlock(), JamVoiceBlock.muted);
        side.permissions = const JamPermissions.initial();

        side.ended = true;
        expect(h.voice.voiceBlock(), JamVoiceBlock.ended);
        side.ended = false;
        expect(h.audio.countOf('startVoiceRecording'), 0);
      },
    );

    test('a device that cannot record (a browser, iOS for now)', () async {
      await harness(canRecord: false);
      expect(h.voice.voiceBlock(), JamVoiceBlock.cannotRecord);
      expect(h.chat.voiceBlock, JamVoiceBlock.cannotRecord);
      expect(h.chat.canPlayVoice, isTrue);
      expect(await h.voice.startRecording(), JamVoiceStartResult.notAllowed);
    });

    test('the platform\'s refusals map to results and leave no file', () async {
      await harness();
      for (final (code, result) in [
        ('permission_denied', JamVoiceStartResult.micDenied),
        ('in_call', JamVoiceStartResult.inCall),
        ('busy', JamVoiceStartResult.busy),
        ('record_failed', JamVoiceStartResult.failed),
        ('mic_unavailable', JamVoiceStartResult.failed),
      ]) {
        h.audio.startRecordingError = PlatformException(code: code);
        expect(await h.voice.startRecording(), result, reason: code);
        expect(h.voice.recording.value, JamVoiceRecordingState.idle);
      }
      await settle(400);
      expect(tempFiles(), isEmpty);
      expect(h.audio.ducked, isFalse);
    });

    test('record → finish: an optimistic entry, the file read and deleted at '
        'once, the music ducked while recording', () async {
      await harness();
      expect(await h.voice.startRecording(), JamVoiceStartResult.started);
      expect(h.voice.recording.value.phase, JamVoiceRecordingPhase.recording);
      expect(h.audio.recordingPath, startsWith(tempDir.path));
      expect(h.audio.recordingPath, endsWith('.m4a'));
      expect(File(h.audio.recordingPath!).existsSync(), isTrue);
      expect(h.audio.ducked, isTrue, reason: 'V20: ducked while recording');
      expect(await h.voice.startRecording(), JamVoiceStartResult.busy);

      h.audio.emit(
        const LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.voiceRecordingLevel,
          level: 0.6,
        ),
      );
      await settle();
      expect(h.voice.recording.value.level, closeTo(0.6, 1e-9));

      final completer = Completer<ChatAttachment>();
      h.side.onUpload = (_) => completer.future;
      final entry = await h.voice.finishRecording();
      expect(entry, isNotNull);
      expect(entry!.delivery, JamChatDelivery.sending);
      expect(entry.isVoice, isTrue);
      expect(entry.mine, isTrue);
      expect(entry.media!.id, isNull);
      expect(entry.media!.durationUs, 5000000);
      expect(entry.text, 'Voice message (0:05)');
      expect(h.voice.recording.value, JamVoiceRecordingState.idle);
      expect(tempFiles(), isEmpty, reason: 'V19: deleted on stop');
      expect(h.side.uploads.single, h.audio.recordedBytes);

      final media = FakeVoiceSide.attachmentOf(h.audio.recordedBytes);
      completer.complete(media);
      await until(() => h.side.sends.isNotEmpty);
      expect(h.side.sends.single.nonce, entry.key.substring(2));
      final pending = h.chat.entries.single;
      expect(pending.key, entry.key);
      expect(pending.media!.id, media.id);
      expect(pending.media!.playable, isTrue);

      // The echo: sent under the same key; the bytes stay for playing it.
      h.side.post(
        _voiceMessage(1, 'p_me', nonce: entry.key.substring(2), media: media),
      );
      expect(h.chat.entries.single.delivery, JamChatDelivery.sent);
      expect(h.chat.entries.single.key, entry.key);
      expect(h.voice.unsentVoiceCount, 0);
      expect(h.voice.cachedClip(media.id), h.audio.recordedBytes);

      await settle(400);
      expect(h.audio.ducked, isFalse, reason: 'unducked 300 ms after');
    });

    test('under a second is discarded (tooShort), file and all', () async {
      await harness();
      await h.voice.startRecording();
      h.audio.recordedDurationUs = 600000;
      expect(await h.voice.finishRecording(), isNull);
      await settle();
      expect(h.recordingEnds, [JamVoiceRecordingEnd.tooShort]);
      expect(tempFiles(), isEmpty);
      expect(h.side.uploads, isEmpty);
      expect(h.chat.entries, isEmpty);
    });

    test('two minutes reached sends by itself (limitSent)', () async {
      await harness();
      h.side.onUpload = (_) => Completer<ChatAttachment>().future;
      await h.voice.startRecording();
      h.audio.recordedDurationUs = 120000000;
      h.audio.emit(
        const LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.voiceRecordingLimitReached,
        ),
      );
      await until(() => h.recordingEnds.isNotEmpty);
      expect(h.recordingEnds, [JamVoiceRecordingEnd.limitSent]);
      expect(h.chat.entries.single.media!.durationUs, 120000000);
      expect(tempFiles(), isEmpty);
      expect(h.side.uploads, hasLength(1));
    });

    test(
      'interrupted, backgrounded and revoked cancel and delete the file',
      () async {
        await harness();
        Future<void> check(
          Future<void> Function() cause,
          JamVoiceRecordingEnd end,
        ) async {
          h.recordingEnds.clear();
          expect(await h.voice.startRecording(), JamVoiceStartResult.started);
          final path = h.audio.recordingPath!;
          await cause();
          await until(() => h.recordingEnds.isNotEmpty);
          expect(h.recordingEnds, [end]);
          expect(File(path).existsSync(), isFalse);
          expect(h.voice.recording.value, JamVoiceRecordingState.idle);
        }

        await check(() async {
          h.audio.emit(
            const LocaljamAudioEvent(
              kind: LocaljamAudioEventKind.voiceCaptureInterrupted,
              reason: 'call',
              recording: true,
            ),
          );
        }, JamVoiceRecordingEnd.interrupted);
        await check(h.voice.onBackgrounded, JamVoiceRecordingEnd.backgrounded);
        await check(() async {
          h.side.permissions = JamPermissions.initial(
            policy: JamPolicy.jam.copyWith(sendVoice: false),
          );
          h.voice.onPermissionsChanged();
        }, JamVoiceRecordingEnd.revoked);
        expect(h.audio.countOf('cancelVoiceRecording'), 3);
        expect(h.side.uploads, isEmpty);
      },
    );

    test('cancel (slide away) deletes the file and sends nothing', () async {
      await harness();
      await h.voice.startRecording();
      await h.voice.cancelRecording();
      expect(tempFiles(), isEmpty);
      expect(h.recordingEnds, isEmpty);
      expect(h.chat.entries, isEmpty);
    });

    test('the temp directory is swept at start and at close', () async {
      File('${tempDir.path}/old.m4a').writeAsBytesSync([1, 2, 3]);
      await harness();
      expect(tempFiles(), isEmpty);
      File('${tempDir.path}/left.m4a').writeAsBytesSync([1, 2, 3]);
      await h.voice.dispose();
      expect(tempFiles(), isEmpty);
    });

    test('at most three voice messages wait unsent', () async {
      await harness();
      h.side.onUpload = (_) => Completer<ChatAttachment>().future;
      for (var i = 0; i < 3; i++) {
        expect(await h.voice.startRecording(), JamVoiceStartResult.started);
        expect(await h.voice.finishRecording(), isNotNull);
      }
      expect(h.voice.unsentVoiceCount, 3);
      expect(await h.voice.startRecording(), JamVoiceStartResult.busy);
      expect(h.chat.entries, hasLength(3));
    });
  });

  group('sending', () {
    Future<JamChatEntry> record() async {
      expect(await h.voice.startRecording(), JamVoiceStartResult.started);
      return (await h.voice.finishRecording())!;
    }

    test('429 waits Retry-After, at most three tries', () async {
      await harness();
      var calls = 0;
      h.side.onUpload = (bytes) async {
        if (++calls < 3) {
          throw const JamVoiceUploadRefused(
            429,
            retryAfter: Duration(milliseconds: 20),
          );
        }
        return FakeVoiceSide.attachmentOf(bytes);
      };
      await record();
      await until(() => h.side.sends.isNotEmpty);
      expect(calls, 3);

      calls = -10;
      final entry = await record();
      await until(
        () => h.chat.entries.any(
          (e) => e.key == entry.key && e.delivery == JamChatDelivery.failed,
        ),
      );
      expect(calls, -7, reason: 'three tries, then failed');
    });

    test(
      '413 fails for good; 507 fails retryable, and retry re-uploads',
      () async {
        await harness();
        h.side.onUpload = (_) async => throw const JamVoiceUploadRefused(413);
        final big = await record();
        await until(
          () => h.side.chatEntry(big.key)?.delivery == JamChatDelivery.failed,
        );
        expect(h.voice.retry(big.key.substring(2)), isFalse);

        h.side.onUpload = (_) async => throw const JamVoiceUploadRefused(507);
        final full = await record();
        await until(
          () => h.side.chatEntry(full.key)?.delivery == JamChatDelivery.failed,
        );
        h.side.onUpload = null;
        expect(h.voice.retry(full.key.substring(2)), isTrue);
        await until(() => h.side.sends.isNotEmpty);
        expect(h.side.sends.single.nonce, full.key.substring(2));
      },
    );

    test(
      'recorded while disconnected: waits, then goes out on reconnect',
      () async {
        await harness();
        h.side.canSendNow = false;
        final entry = await record();
        await settle();
        expect(h.side.uploads, isEmpty);
        expect(h.side.chatEntry(entry.key)!.delivery, JamChatDelivery.sending);
        h.side.canSendNow = true;
        h.voice.onConnectionChanged();
        await until(() => h.side.sends.isNotEmpty);
        expect(h.side.sends.single.nonce, entry.key.substring(2));
      },
    );

    test(
      'media_gone: one silent re-upload, the same nonce attached again',
      () async {
        await harness();
        final entry = await record();
        await until(() => h.side.sends.isNotEmpty);
        final nonce = entry.key.substring(2);
        await h.voice.onVoiceMediaNeeded(nonce);
        expect(h.side.uploads, hasLength(2));
        expect(h.side.attaches.single.nonce, nonce);
        expect(h.side.attaches.single.media.id, h.side.sends.single.media.id);
        // A media_gone for a message whose bytes were discarded fails it.
        h.voice.discard(nonce);
        await h.voice.onVoiceMediaNeeded(nonce);
        expect(h.side.failedOutbox, [nonce]);
      },
    );

    test('a failed send after the hand-off: retry uploads again and resends '
        'with the same nonce', () async {
      await harness();
      final entry = await record();
      await until(() => h.side.sends.isNotEmpty);
      final nonce = entry.key.substring(2);
      h.side.failOutbox(nonce);
      expect(h.side.chatEntry(entry.key)!.delivery, JamChatDelivery.failed);
      expect(h.voice.retry(nonce), isTrue);
      await until(() => h.side.sends.length == 2);
      expect(h.side.sends.last.nonce, nonce);
      expect(h.side.uploads, hasLength(2));
    });

    test('a send the outbox settles without an echo (it reached the host and '
        'was removed since: chat_removed with its nonce) leaves nothing '
        'behind', () async {
      await harness();
      final entry = await record();
      await until(() => h.side.sends.isNotEmpty);
      final nonce = entry.key.substring(2);
      expect(h.side.outboxHolds(nonce), isTrue);
      // The outbox lets the nonce go; no message carries it.
      h.side.outbox.removeWhere((p) => p.nonce == nonce);
      h.side.chatChanged();
      expect(h.chat.entries.where((e) => e.key == entry.key), isEmpty);
      expect(h.voice.unsentVoiceCount, 0);
    });

    test('discard drops the bytes', () async {
      await harness();
      h.side.onUpload = (_) async => throw const JamVoiceUploadRefused(507);
      final entry = await record();
      await until(
        () => h.side.chatEntry(entry.key)?.delivery == JamChatDelivery.failed,
      );
      h.voice.discard(entry.key.substring(2));
      expect(h.voice.unsentVoiceCount, 0);
      expect(h.chat.entries, isEmpty);
      expect(h.voice.retry(entry.key.substring(2)), isFalse);
    });

    test('the host posts directly and its entry keeps its key', () async {
      await harness(host: true);
      h.side.selfPeerId = JamPermissions.hostPeerId;
      h.side.ownPeerIds = {JamPermissions.hostPeerId};
      final media = _attachment(9);
      final post = Completer<ChatMessage?>();
      h.side.onPost = (_) => post.future;
      final entry = await record();
      expect(h.side.chatEntry(entry.key)!.delivery, JamChatDelivery.sending);
      final message = _voiceMessage(4, JamPermissions.hostPeerId, media: media);
      post.complete(message);
      await until(() => h.voice.unsentVoiceCount == 0);
      h.side.post(message);
      final sent = h.chat.entries.single;
      expect(sent.key, entry.key);
      expect(sent.delivery, JamChatDelivery.sent);
      expect(h.voice.cachedClip(media.id), isNotNull);
      expect(h.side.uploads, isEmpty);
    });
  });

  group('playing', () {
    test('fetch once, then from the in-memory cache, least recently played '
        'evicted', () async {
      await harness();
      JamVoiceController.clipCacheBytes = 10000;
      for (var i = 1; i <= 3; i++) {
        final media = _attachment(i);
        h.side.held[media.id] = Uint8List(4000);
        h.side.post(_voiceMessage(i, 'p_mia', media: media));
      }
      final entries = h.chat.entries;
      await h.voice.play(entries[0]);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
      expect(h.voice.playback.value.key, entries[0].key);
      expect(h.audio.ducked, isTrue);
      await h.voice.play(entries[0]);
      expect(h.side.fetches, [_attachment(1).id], reason: 'cached');
      await h.voice.play(entries[1]);
      await h.voice.play(entries[2]);
      expect(h.voice.cachedClipBytes, lessThanOrEqualTo(10000));
      expect(h.voice.cachedClip(_attachment(1).id), isNull);
      await h.voice.play(entries[0]);
      expect(
        h.side.fetches.where((id) => id == _attachment(1).id),
        hasLength(2),
      );
      expect(h.audio.clips.last.bytes, hasLength(4000));
    });

    test(
      'a 404 marks the media unavailable and is never fetched again',
      () async {
        await harness();
        final media = _attachment(1);
        h.side.post(_voiceMessage(1, 'p_mia', media: media));
        await h.voice.play(h.chat.entries.single);
        expect(h.chat.entries.single.media!.unavailable, isTrue);
        expect(h.chat.entries.single.media!.playable, isFalse);
        expect(h.voice.playback.value, JamVoicePlayback.idle);
        await h.voice.play(h.chat.entries.single);
        expect(h.side.fetches, hasLength(1));
        expect(h.audio.clips, isEmpty);
      },
    );

    test('a failed fetch or play sets failed for that key until the next '
        'play', () async {
      await harness();
      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_mia', media: media));
      final entry = h.chat.entries.single;
      h.side.fetchError = const SocketException('gone');
      await h.voice.play(entry);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.failed);
      expect(h.voice.playback.value.key, entry.key);
      h.side.fetchError = null;
      h.audio.playError = PlatformException(code: 'clip_failed');
      await h.voice.play(entry);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.failed);
      await settle(400);
      expect(h.audio.ducked, isFalse);
      h.audio.playError = null;
      await h.voice.play(entry);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
    });

    test('one clip at a time; it ends, the duck lifts 300 ms later', () async {
      await harness();
      for (var i = 1; i <= 2; i++) {
        final media = _attachment(i, size: 100 + i);
        h.side.held[media.id] = Uint8List(100 + i);
        h.side.post(_voiceMessage(i, 'p_mia', media: media));
      }
      await h.voice.play(h.chat.entries[0]);
      await h.voice.play(h.chat.entries[1]);
      expect(h.audio.countOf('stopVoiceClip'), 1);
      expect(h.voice.playback.value.key, h.chat.entries[1].key);
      await settle(150);
      expect(h.voice.playback.value.positionUs, greaterThan(0));
      h.audio.endClip();
      await settle();
      expect(h.voice.playback.value, JamVoicePlayback.idle);
      expect(h.audio.ducked, isTrue);
      await settle(400);
      expect(h.audio.ducked, isFalse);
    });

    test(
      'a clip stops when its message is removed or its sender blocked',
      () async {
        await harness();
        final media = _attachment(1);
        h.side.held[media.id] = Uint8List(100);
        h.side.post(_voiceMessage(1, 'p_mia', media: media));
        await h.voice.play(h.chat.entries.single);
        h.side.messages.clear();
        h.side.chatChanged();
        await settle();
        expect(h.voice.playback.value, JamVoicePlayback.idle);
        expect(h.audio.countOf('stopVoiceClip'), 1);

        h.side.post(_voiceMessage(2, 'p_mia', media: media));
        await h.voice.play(h.chat.entries.single);
        h.voice.blockPeer('p_mia');
        await settle();
        expect(h.voice.playback.value, JamVoicePlayback.idle);
        expect(h.audio.countOf('stopVoiceClip'), 2);
      },
    );

    test(
      'a clip whose end never comes is ended at its duration + 3 s (10 s '
      'when the duration is unknown): stopped, idle, the duck lifted',
      () async {
        JamVoiceController.clipEndGrace = const Duration(milliseconds: 100);
        JamVoiceController.clipUnknownDurationLimit = const Duration(
          milliseconds: 200,
        );
        await harness();
        const media = ChatAttachment(
          id: 'cm_00000000beef',
          mime: ChatAttachment.voiceMime,
          sizeBytes: 100,
          durationUs: 100000,
        );
        h.side.held[media.id] = Uint8List(100);
        h.side.post(_voiceMessage(1, 'p_mia', media: media));
        final entry = h.chat.entries.single;
        await h.voice.play(entry);
        await settle();
        expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
        expect(h.audio.ducked, isTrue);
        await settle(120);
        expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
        await until(() => h.voice.playback.value == JamVoicePlayback.idle);
        expect(h.audio.countOf('stopVoiceClip'), 1);
        await settle(350);
        expect(h.audio.ducked, isFalse);

        // No duration: 10 s after it started.
        final unknown = entry.withMedia(
          const JamChatMedia(id: 'cm_00000000beef', sizeBytes: 100),
        );
        final started = DateTime.now();
        await h.voice.play(unknown);
        await settle();
        expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
        await until(() => h.voice.playback.value == JamVoicePlayback.idle);
        expect(
          DateTime.now().difference(started),
          greaterThanOrEqualTo(const Duration(milliseconds: 190)),
        );
        expect(h.audio.countOf('stopVoiceClip'), 2);
      },
    );

    test('output lost: a clip ended with output_lost goes idle, one refused '
        'with it fails; the duck lifts and nothing retries', () async {
      await harness();
      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_mia', media: media));
      final entry = h.chat.entries.single;
      await h.voice.play(entry);
      await settle();
      expect(h.audio.ducked, isTrue);
      h.audio.endClip(reason: 'output_lost');
      await settle();
      expect(h.voice.playback.value, JamVoicePlayback.idle);
      await settle(350);
      expect(h.audio.ducked, isFalse);

      h.audio.playError = PlatformException(code: 'output_lost');
      await h.voice.play(entry);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.failed);
      expect(h.voice.playback.value.key, entry.key);
      await settle(350);
      expect(h.audio.ducked, isFalse);
      expect(h.audio.countOf('playVoiceClip'), 2, reason: 'no retry');
    });

    test('a platform that cannot play (iOS for now) plays nothing', () async {
      await harness(canPlay: false);
      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_mia', media: media));
      expect(h.chat.canPlayVoice, isFalse);
      await h.voice.play(h.chat.entries.single);
      expect(h.side.fetches, isEmpty);
      expect(h.audio.clips, isEmpty);
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.failed);
    });
  });

  group('Talk out', () {
    // native = local + 3 s; session = local + 0.5 s.
    Future<void> clocks() async {
      h.audio.calibrationOffsetUs = 3000000;
      h.clock.sessionOffsetUs = 500000;
      expect(await h.sync.prepareVoiceClock(), isTrue);
    }

    int nativeNow() => h.clock.localUs + 3000000;
    int sessionOfNative(int nativeUs) => nativeUs - 3000000 + 500000;

    test('capture from the press, held until the grant, then 40 ms frames: '
        'paired, numbered, stamped on the session clock', () async {
      await harness();
      await clocks();
      final result = h.voice.startTalking();
      await settle();
      expect(h.voice.talk.value.phase, JamTalkPhase.requesting);
      expect(h.audio.capturing, isTrue);
      expect(h.audio.ducked, isTrue);
      final t0 = nativeNow() - 60000;
      for (var i = 0; i < 3; i++) {
        h.audio.pushFrame(i, t0 + i * 20000, value: 100 * (i + 1));
      }
      await settle();
      expect(h.side.sentFrames, isEmpty, reason: 'V32: held until the grant');
      h.side.talkers = [const Talker(peerId: 'p_me', streamId: 7)];
      h.side.floor!.complete((JamTalkResult.talking, 7));
      expect(await result, JamTalkResult.talking);
      expect(h.voice.talk.value.phase, JamTalkPhase.talking);
      expect(h.voice.talk.value.talkingSince, isNotNull);
      final first = h.side.sentFrames.single;
      expect(first.streamId, 7);
      expect(first.seq, 0);
      expect(first.codec, TalkCodec.imaAdpcm);
      expect(first.sampleRate, 16000);
      expect(first.sampleCount, 640);
      expect(first.payload, hasLength(ImaAdpcm.payloadBytes(640)));
      expect(first.captureTimeUs, sessionOfNative(t0));
      expect(first.last, isFalse);
      final pcm = ImaAdpcm.decodeBlock(first.payload, 640)!;
      expect(pcm.first, 100);
      expect(pcm[400], closeTo(200, 40));

      // Frame 2 waits for its partner; a lost partner is silence.
      h.audio.pushFrame(5, t0 + 5 * 20000, value: 500);
      await settle();
      expect(h.side.sentFrames, hasLength(2));
      final gap = h.side.sentFrames.last;
      expect(gap.seq, 1);
      expect(gap.captureTimeUs, sessionOfNative(t0 + 40000));
      final gapPcm = ImaAdpcm.decodeBlock(gap.payload, 640)!;
      expect(gapPcm[600].abs(), lessThan(60), reason: 'silence for seq 3');

      // Release: the pending half goes out flagged last, then talk_stop.
      await h.voice.stopTalking();
      final last = h.side.sentFrames.last;
      expect(last.seq, 2);
      expect(last.last, isTrue);
      expect(last.captureTimeUs, sessionOfNative(t0 + 100000));
      expect(h.side.floorReleases, 1);
      expect(h.audio.calls, contains('stopVoiceCapture'));
      expect(h.voice.talk.value.phase, JamTalkPhase.idle);
      expect(h.talkEnds, isEmpty, reason: 'the UI let go');
    });

    test(
      'at the grant, frames older than delayMs − 100 ms are dropped',
      () async {
        await harness();
        await clocks();
        final result = h.voice.startTalking();
        await settle();
        final now = nativeNow();
        // 400 − 100 = 300 ms: the first pair is older, the second is not.
        h.audio.pushFrame(0, now - 340000);
        h.audio.pushFrame(1, now - 320000);
        h.audio.pushFrame(2, now - 280000);
        h.audio.pushFrame(3, now - 260000);
        await settle();
        h.side.talkers = [const Talker(peerId: 'p_me', streamId: 2)];
        h.side.floor!.complete((JamTalkResult.talking, 2));
        expect(await result, JamTalkResult.talking);
        expect(h.side.sentFrames, hasLength(1));
        expect(h.side.sentFrames.single.seq, 0);
        expect(
          h.side.sentFrames.single.captureTimeUs,
          sessionOfNative(now - 280000),
        );
      },
    );

    test('refused: held frames discarded, capture stopped', () async {
      await harness();
      await clocks();
      final result = h.voice.startTalking();
      await settle();
      h.audio.pushFrame(0, nativeNow());
      h.audio.pushFrame(1, nativeNow() + 20000);
      h.side.floor!.complete((JamTalkResult.floorFull, null));
      expect(await result, JamTalkResult.floorFull);
      await settle();
      expect(h.side.sentFrames, isEmpty);
      expect(h.audio.calls, contains('stopVoiceCapture'));
      expect(h.voice.talk.value.phase, JamTalkPhase.idle);
      await settle(400);
      expect(h.audio.ducked, isFalse);
    });

    test(
      'no answer within 2 s: unavailable; a late grant is given back',
      () async {
        await harness();
        await clocks();
        JamVoiceController.floorTimeout = const Duration(milliseconds: 50);
        expect(await h.voice.startTalking(), JamTalkResult.unavailable);
        h.side.talkers = [const Talker(peerId: 'p_me', streamId: 3)];
        h.voice.onTalkChanged();
        expect(h.side.floorReleases, 1);
      },
    );

    test('a microphone refusal answers micDenied', () async {
      await harness();
      await clocks();
      h.audio.captureError = PlatformException(code: 'permission_denied');
      expect(await h.voice.startTalking(), JamTalkResult.micDenied);
      expect(h.voice.talk.value.phase, JamTalkPhase.idle);
    });

    test(
      'let go before the grant: what was said goes out at the grant',
      () async {
        await harness();
        await clocks();
        final result = h.voice.startTalking();
        await settle();
        h.audio.pushFrame(0, nativeNow() - 40000);
        h.audio.pushFrame(1, nativeNow() - 20000);
        await settle();
        await h.voice.stopTalking();
        h.side.talkers = [const Talker(peerId: 'p_me', streamId: 4)];
        h.side.floor!.complete((JamTalkResult.talking, 4));
        expect(await result, JamTalkResult.talking);
        expect(h.side.sentFrames.map((f) => f.last), [false, true]);
        expect(h.side.floorReleases, 1);
      },
    );

    test(
      'the 60 s hold ends by itself (timeLimit) with the end flag',
      () async {
        await harness();
        await clocks();
        h.side.talkInfo = const TalkInfo(maxHoldMs: 100);
        final result = h.voice.startTalking();
        await settle();
        h.side.talkers = [const Talker(peerId: 'p_me', streamId: 5)];
        h.side.floor!.complete((JamTalkResult.talking, 5));
        expect(await result, JamTalkResult.talking);
        await until(() => h.talkEnds.isNotEmpty);
        expect(h.talkEnds, [JamTalkEnd.timeLimit]);
        expect(h.side.sentFrames.last.last, isTrue);
        expect(h.side.floorReleases, 1);
      },
    );

    test('the host freeing the floor at the hold limit (its own timer, started '
        'at the grant, fires first) is timeLimit, not revoked', () async {
      await harness();
      await clocks();
      h.side.talkInfo = const TalkInfo(maxHoldMs: 1500);
      final result = h.voice.startTalking();
      await settle();
      h.side.talkers = [const Talker(peerId: 'p_me', streamId: 5)];
      h.side.floor!.complete((JamTalkResult.talking, 5));
      expect(await result, JamTalkResult.talking);
      await settle(1450);
      expect(h.talkEnds, isEmpty);
      h.side.talkers = [];
      h.voice.onTalkChanged();
      await settle();
      expect(h.talkEnds, [JamTalkEnd.timeLimit]);
      expect(h.side.floorReleases, 0, reason: 'the floor is already gone');
      await settle(100);
      expect(h.talkEnds, [JamTalkEnd.timeLimit], reason: 'reported once');
    });

    test('backgrounded ends Talk; the host revoking it ends it too', () async {
      await harness();
      await clocks();
      Future<void> talkNow(int streamId) async {
        h.side.floor = null;
        final result = h.voice.startTalking();
        await settle();
        h.side.talkers = [Talker(peerId: 'p_me', streamId: streamId)];
        h.side.floor!.complete((JamTalkResult.talking, streamId));
        expect(await result, JamTalkResult.talking);
      }

      await talkNow(1);
      await h.voice.onBackgrounded();
      expect(h.talkEnds, [JamTalkEnd.backgrounded]);
      expect(h.side.floorReleases, 1);

      await talkNow(2);
      // The host takes `talk` away (its permissions say so) and the floor
      // with it.
      h.side.permissions = JamPermissions.initial(
        policy: JamPolicy.jam.copyWith(talk: false),
      );
      h.side.talkers = [];
      h.voice.onTalkChanged();
      await settle();
      expect(h.talkEnds.last, JamTalkEnd.revoked);
      expect(h.side.floorReleases, 1, reason: 'the floor is already gone');
    });

    test('recording or pressing Talk stops a playing clip first (no echo '
        'cancellation: it would go into the room)', () async {
      await harness();
      await clocks();
      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_mia', media: media));
      final entry = h.chat.entries.single;
      await h.voice.play(entry);
      await settle();
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
      expect(await h.voice.startRecording(), JamVoiceStartResult.started);
      expect(h.voice.playback.value, JamVoicePlayback.idle);
      expect(
        h.audio.calls.lastIndexOf('stopVoiceClip'),
        lessThan(h.audio.calls.lastIndexOf('startVoiceRecording')),
      );
      await h.voice.cancelRecording();

      await h.voice.play(entry);
      await settle();
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
      final result = h.voice.startTalking();
      await settle();
      expect(h.voice.playback.value, JamVoicePlayback.idle);
      expect(
        h.audio.calls.lastIndexOf('stopVoiceClip'),
        lessThan(h.audio.calls.lastIndexOf('startVoiceCapture')),
      );
      h.side.floor!.complete((JamTalkResult.floorFull, null));
      expect(await result, JamTalkResult.floorFull);
    });

    test(
      'the host freeing the floor for no reason of this side\'s (3 s '
      'without a relayed frame, its voice socket gone) is disconnected',
      () async {
        await harness();
        await clocks();
        Future<void> talkNow(int streamId) async {
          h.side.floor = null;
          final result = h.voice.startTalking();
          await settle();
          h.side.talkers = [Talker(peerId: 'p_me', streamId: streamId)];
          h.side.floor!.complete((JamTalkResult.talking, streamId));
          expect(await result, JamTalkResult.talking);
        }

        await talkNow(1);
        h.side.talkers = [];
        h.voice.onTalkChanged();
        await settle();
        expect(h.talkEnds, [JamTalkEnd.disconnected]);

        await talkNow(2);
        h.side.voiceChannelReady = false;
        h.side.talkers = [];
        h.voice.onTalkChanged();
        await settle();
        expect(h.talkEnds, [JamTalkEnd.disconnected, JamTalkEnd.disconnected]);
        expect(h.side.floorReleases, 0);
      },
    );

    test('each Talk block answers notAllowed', () async {
      await harness(canRecord: false);
      expect(h.voice.talkBlock(), JamTalkBlock.cannotCapture);
      expect(await h.voice.startTalking(), JamTalkResult.notAllowed);
      await h.dispose();
      await harness();
      h.side.talkInfo = null;
      expect(h.voice.talkBlock(), JamTalkBlock.unsupported);
      h.side.talkInfo = const TalkInfo();
      h.side.permissions = JamPermissions.initial(
        policy: JamPolicy.jam.copyWith(talk: false),
      );
      expect(h.voice.talkBlock(), JamTalkBlock.talkOff);
      h.side.permissions = const JamPermissions(
        rev: 2,
        policy: JamPolicy.jam,
        overrides: {
          'p_me': {JamCapability.talk: false},
        },
      );
      expect(h.voice.talkBlock(), JamTalkBlock.muted);
      expect(await h.voice.startTalking(), JamTalkResult.notAllowed);
      h.side.permissions = const JamPermissions.initial();
      h.side.canSendNow = false;
      expect(await h.voice.startTalking(), JamTalkResult.notConnected);
      h.side.canSendNow = true;
      h.side.voiceChannelReady = false;
      expect(await h.voice.startTalking(), JamTalkResult.unavailable);
    });
  });

  group('Talk in', () {
    // native = local + 3 s; session = local + 0.5 s; output latency 20 ms.
    Future<void> clocks() async {
      h.audio.calibrationOffsetUs = 3000000;
      h.audio.outputLatency = 20000;
      h.clock.sessionOffsetUs = 500000;
      expect(await h.sync.prepareVoiceClock(), isTrue);
    }

    final encoder = ImaAdpcmEncoder();
    TalkFrame frame(int streamId, int seq, int captureTimeUs) => TalkFrame(
      codec: TalkCodec.imaAdpcm,
      streamId: streamId,
      seq: seq,
      captureTimeUs: captureTimeUs,
      sampleRate: 16000,
      sampleCount: 640,
      payload: encoder.encodeBlock(Int16List(640)),
    );

    int sessionNow() => h.clock.sessionNowUs();

    test('scheduled at captureTimeUs + delayMs, mapped like a music anchor '
        '(calibration, output latency, nudge)', () async {
      await harness();
      await clocks();
      h.side.talkers = [const Talker(peerId: 'p_mia', streamId: 9)];
      h.voice.onTalkChanged();
      final capture = sessionNow() - 50000;
      h.voice.onTalkFrame('p_mia', frame(9, 0, capture));
      await settle();
      final scheduled = h.audio.framesOf(9).single;
      // session → local (−0.5 s) → native (+3 s) − latency.
      expect(
        scheduled.playAtNativeUs,
        capture + 400000 - 500000 + 3000000 - 20000,
      );
      expect(scheduled.pcm16, hasLength(1280));

      await h.sync.setManualOffsetUs(15000);
      h.voice.onTalkFrame('p_mia', frame(9, 1, capture + 40000));
      await settle();
      expect(
        h.audio.framesOf(9).last.playAtNativeUs,
        capture + 40000 + 400000 - 500000 + 3000000 - 20000 - 15000,
      );
    });

    test(
      'a frame that would start less than 100 ms from now is dropped',
      () async {
        await harness();
        await clocks();
        // Heard at +0.38 s minus 20 ms latency... captured 330 ms ago: lead
        // = 400 − 330 − 20 = 50 ms.
        h.voice.onTalkFrame('p_mia', frame(3, 0, sessionNow() - 330000));
        await settle();
        expect(h.audio.framesOf(3), isEmpty);
        expect(h.voice.lateDroppedOf(3), 1);
        // Lead 110 ms: scheduled.
        h.voice.onTalkFrame('p_mia', frame(3, 1, sessionNow() - 270000));
        await settle();
        expect(h.audio.framesOf(3), hasLength(1));
      },
    );

    test('V28: 3 of the first 10 late → extra delay of the largest lateness '
        'plus a frame, capped at 300 ms, never shrunk', () async {
      await harness();
      await clocks();
      // Lateness = 100 ms − lead; lead = 380 ms − age.
      void at(int seq, int ageUs) =>
          h.voice.onTalkFrame('p_mia', frame(5, seq, sessionNow() - ageUs));
      at(0, 290000); // lead 90: late by 10
      at(1, 100000); // fine
      at(2, 330000); // lead 50: late by 50
      expect(h.voice.extraDelayUsOf(5), 0);
      at(3, 300000); // lead 80: late by 20 → third late
      expect(h.voice.extraDelayUsOf(5), 50000 + 40000);
      // The same age now plays, 90 ms later.
      at(4, 300000);
      await settle();
      final scheduled = h.audio.framesOf(5).last;
      expect(
        scheduled.playAtNativeUs - (h.clock.localUs + 3000000),
        80000 + 90000,
      );
      // More lateness inside the window can grow it; the cap holds.
      at(5, 1000000);
      expect(h.voice.extraDelayUsOf(5), 300000);
      at(6, 0);
      expect(h.voice.extraDelayUsOf(5), 300000, reason: 'never shrinks');

      // Another stream starts from nothing.
      h.voice.onTalkFrame('p_mia', frame(6, 0, sessionNow() - 290000));
      expect(h.voice.extraDelayUsOf(6), 0);
    });

    test('lateness after the first 10 frames never adds delay', () async {
      await harness();
      await clocks();
      for (var i = 0; i < 10; i++) {
        h.voice.onTalkFrame('p_mia', frame(8, i, sessionNow() - 100000));
      }
      for (var i = 10; i < 20; i++) {
        h.voice.onTalkFrame('p_mia', frame(8, i, sessionNow() - 350000));
      }
      expect(h.voice.extraDelayUsOf(8), 0);
      expect(h.voice.lateDroppedOf(8), 10);
    });

    test('a blocked talker, this side\'s own stream and anything while '
        'talking are never scheduled', () async {
      await harness();
      await clocks();
      h.voice.blockPeer('p_bob');
      h.voice.onTalkFrame('p_bob', frame(1, 0, sessionNow()));
      h.voice.onTalkFrame('p_me', frame(2, 0, sessionNow()));
      await settle();
      expect(h.audio.framesOf(1), isEmpty);
      expect(h.audio.framesOf(2), isEmpty);

      // V29: half duplex.
      final result = h.voice.startTalking();
      await settle();
      h.voice.onTalkFrame('p_mia', frame(3, 0, sessionNow()));
      await settle();
      expect(h.audio.framesOf(3), isEmpty);
      h.side.floor!.complete((JamTalkResult.floorFull, null));
      await result;
      h.voice.onTalkFrame('p_mia', frame(3, 1, sessionNow()));
      await settle();
      expect(h.audio.framesOf(3), hasLength(1));
    });

    test('not before the native clock is calibrated', () async {
      await harness();
      h.voice.onTalkFrame('p_mia', frame(4, 0, sessionNow()));
      await settle();
      expect(h.audio.framesOf(4), isEmpty);
      expect(h.audio.countOf('calibrate'), 1, reason: 'it asks for one');
    });

    test(
      'duck: at once when the floor names an audible talker, held '
      'delayMs + 300 ms after they leave; a blocked talker ducks nothing',
      () async {
        await harness();
        await clocks();
        h.side.talkers = [const Talker(peerId: 'p_bob', streamId: 1)];
        h.voice.blockPeer('p_bob');
        h.voice.onTalkChanged();
        expect(h.audio.ducked, isFalse);
        expect(h.voice.talk.value.talkers.single.blocked, isTrue);
        expect(h.voice.talk.value.audible, isEmpty);

        h.side.talkers = [const Talker(peerId: 'p_mia', streamId: 2)];
        h.voice.onTalkChanged();
        expect(h.audio.ducked, isTrue);
        expect(
          h.audio.scheduled.any((s) => s.streamId == 2 && s.frames.isEmpty),
          isTrue,
          reason: 'the output warms up for a new voice',
        );
        h.side.talkers = [];
        h.voice.onTalkChanged();
        await settle(550);
        expect(h.audio.ducked, isTrue, reason: 'their voice is still due');
        await settle(300);
        expect(h.audio.ducked, isFalse);
      },
    );

    test('while the OS holds the music output (a call): received Talk is '
        'dropped, not queued, and ducks nothing; a tapped clip still plays; '
        'the next frames after it play again', () async {
      await harness();
      await clocks();
      h.side.talkers = [const Talker(peerId: 'p_mia', streamId: 2)];
      h.voice.onTalkChanged();
      expect(h.audio.ducked, isTrue);
      h.voice.onTalkFrame('p_mia', frame(2, 0, sessionNow() - 50000));
      await settle();
      expect(h.audio.framesOf(2), hasLength(1));

      h.audio.emit(
        const LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.interruptionBegan,
        ),
      );
      await settle();
      expect(h.sync.isOutputSuspended, isTrue);
      expect(h.audio.stoppedStreams, contains(2));
      h.voice.onTalkFrame('p_mia', frame(2, 1, sessionNow() - 40000));
      await settle(350);
      expect(h.audio.framesOf(2), hasLength(1), reason: 'dropped');
      expect(h.audio.ducked, isFalse);

      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_bob', media: media));
      await h.voice.play(h.chat.entries.single);
      await settle();
      expect(h.voice.playback.value.phase, JamVoicePlaybackPhase.playing);
      expect(h.audio.ducked, isTrue);
      await h.voice.stop();

      h.audio.emit(
        const LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.interruptionEnded,
          shouldResume: true,
        ),
      );
      await settle();
      expect(h.sync.isOutputSuspended, isFalse);
      expect(h.audio.ducked, isTrue);
      h.voice.onTalkFrame('p_mia', frame(2, 2, sessionNow() - 30000));
      await settle();
      expect(h.audio.framesOf(2), hasLength(2));
    });

    test('a connection drop mid-Talk lifts the duck: the floor it saw last '
        'is stale and no voice can reach it; back, it ducks again', () async {
      await harness();
      await clocks();
      h.side.talkers = [const Talker(peerId: 'p_mia', streamId: 2)];
      h.voice.onTalkChanged();
      expect(h.audio.ducked, isTrue);
      // The control connection drops; the voice channel goes with it. The
      // session still holds the floor of its last welcome or broadcast.
      h.side.canSendNow = false;
      h.side.voiceChannelReady = false;
      h.voice.onConnectionChanged();
      h.voice.onTalkChanged();
      await settle(800);
      expect(h.audio.ducked, isFalse, reason: 'not for a whole reconnect');
      h.side.canSendNow = true;
      h.side.voiceChannelReady = true;
      h.voice.onConnectionChanged();
      h.voice.onTalkChanged();
      expect(h.audio.ducked, isTrue);
    });

    test('the floor in JamTalkState: names, me, full', () async {
      await harness();
      h.side.peers = [
        const PeerInfo(peerId: 'p_mia', clientName: 'Mia', clientKind: 'web'),
      ];
      h.side.talkers = [
        const Talker(peerId: 'host', streamId: 1),
        const Talker(peerId: 'p_mia', streamId: 2),
      ];
      h.voice.onTalkChanged();
      final state = h.voice.talk.value;
      expect(state.supported, isTrue);
      expect(state.canHear, isTrue);
      expect(state.talkers.map((t) => t.name), ['Host', 'Mia']);
      expect(state.floorFull, isTrue);
      expect(state.audible, hasLength(2));
      expect(state.canTalk, isTrue);
    });
  });

  group('block', () {
    test('hides entries (no unread, no arrival) and follows formerPeerIds and '
        'chat_recredit; unblock restores', () async {
      await harness();
      final arrivals = <JamChatEntry>[];
      h.side.tracker.arrivals.listen(arrivals.add);
      h.side.peers = [
        const PeerInfo(peerId: 'p_bob', clientName: 'Bob', clientKind: 'x'),
      ];
      h.side.post(
        const ChatMessage(id: 1, from: 'p_bob', name: 'Bob', text: 'hi'),
      );
      expect(h.chat.unread, 1);
      expect(h.voice.canBlock('p_bob'), isTrue);
      h.voice.blockPeer('p_bob');
      expect(h.voice.isBlocked('p_bob'), isTrue);
      expect(h.voice.canBlock('p_bob'), isFalse);
      expect(h.voice.blockedPeople.value.single.name, 'Bob');
      expect(h.chat.entries, isEmpty);
      expect(h.chat.unread, 0);

      // Back under a new peerId: still blocked.
      h.side.peers = [
        const PeerInfo(
          peerId: 'p_bob2',
          clientName: 'Bob',
          clientKind: 'x',
          formerPeerIds: ['p_bob'],
        ),
      ];
      h.voice.onRosterChanged();
      expect(h.voice.isBlocked('p_bob2'), isTrue);
      expect(h.voice.blockedPeople.value.single.peerId, 'p_bob2');
      h.side.messages.add(
        const ChatMessage(id: 2, from: 'p_bob2', name: 'Bob', text: 'again'),
      );
      h.side.tracker.update(
        supported: true,
        messages: h.side.messages,
        outbox: const [],
        isOwnSend: (_) => false,
        selfPeerId: 'p_me',
        ownPeerIds: const {'p_me'},
        selfName: 'Me',
        sendBlock: JamChatSendBlock.none,
        arrived: [h.side.messages.last],
        hidden: h.voice.hides,
      );
      expect(arrivals, isEmpty, reason: 'no toast');
      expect(h.chat.entries, isEmpty);
      h.side.chatChanged();

      // A re-credit carries it to a third id.
      h.side.messages[1] = const ChatMessage(
        id: 2,
        from: 'p_bob3',
        name: 'Bob',
        text: 'again',
      );
      h.side.chatChanged();
      expect(h.voice.isBlocked('p_bob3'), isTrue);

      h.voice.unblockPeer('p_bob3');
      expect(h.voice.isBlocked('p_bob'), isFalse);
      expect(h.voice.isBlocked('p_bob2'), isFalse);
      expect(h.voice.blockedPeople.value, isEmpty);
      expect(h.chat.entries, hasLength(2));
    });

    test('never the host, never oneself, never on the host engine', () async {
      await harness();
      expect(h.voice.canBlock(JamPermissions.hostPeerId), isFalse);
      expect(h.voice.canBlock('p_me'), isFalse);
      expect(h.voice.canBlock(''), isFalse);
      h.voice.blockPeer(JamPermissions.hostPeerId);
      expect(h.voice.blockedPeople.value, isEmpty);
      await h.dispose();
      await harness(host: true);
      expect(h.voice.canBlock('p_bob'), isFalse);
    });

    test('blocking a talker stops their stream at once', () async {
      await harness();
      h.side.talkers = [const Talker(peerId: 'p_bob', streamId: 4)];
      h.voice.onTalkChanged();
      h.voice.blockPeer('p_bob');
      await settle();
      expect(h.audio.stoppedStreams, contains(4));
      expect(h.voice.talk.value.audible, isEmpty);
    });
  });

  group('report', () {
    test('results map from the side; canReport rules', () async {
      await harness();
      expect(h.voice.reportsSupported, isTrue);
      expect(h.voice.canReport('p_bob'), isTrue);
      expect(h.voice.canReport(JamPermissions.hostPeerId), isFalse);
      expect(h.voice.canReport('p_me'), isFalse);
      h.side.post(
        const ChatMessage(id: 3, from: 'p_bob', name: 'Bob', text: 'x'),
      );
      final entry = h.chat.entries.single;
      expect(
        await h.voice.reportMessage(entry, JamReportReason.spam),
        JamReportResult.sent,
      );
      expect(h.side.reports.single.chatId, 3);
      expect(h.side.reports.single.reason, JamReportReason.spam);
      for (final answer in JamReportResult.values) {
        h.side.reportAnswer = answer;
        expect(
          await h.voice.reportPeer('p_bob', JamReportReason.abuse),
          answer,
        );
      }
      expect(h.side.reports.last.peerId, 'p_bob');
      h.side.canSendNow = false;
      expect(
        await h.voice.reportPeer('p_bob', JamReportReason.other),
        JamReportResult.notConnected,
      );
      h.side.canSendNow = true;
      // An unsent entry has no id to report.
      expect(
        await h.voice.reportMessage(
          const JamChatEntry(
            key: 'n:x',
            from: 'p_bob',
            delivery: JamChatDelivery.sending,
            mine: false,
          ),
          JamReportReason.spam,
        ),
        JamReportResult.unsupported,
      );
      h.side.reportsSupported = false;
      expect(h.voice.canReport('p_bob'), isFalse);
      expect(
        await h.voice.reportPeer('p_bob', JamReportReason.spam),
        JamReportResult.unsupported,
      );
    });

    test('the host engine reports nothing', () async {
      await harness(host: true);
      expect(h.voice.reportsSupported, isFalse);
      expect(h.voice.canReport('p_bob'), isFalse);
    });
  });

  group('session end', () {
    test('everything stops and nothing is kept', () async {
      await harness();
      final media = _attachment(1);
      h.side.held[media.id] = Uint8List(100);
      h.side.post(_voiceMessage(1, 'p_mia', media: media));
      await h.voice.play(h.chat.entries.single);
      await h.voice.startRecording();
      final path = h.audio.recordingPath!;
      h.side.ended = true;
      await h.voice.onEnded();
      expect(File(path).existsSync(), isFalse);
      expect(h.voice.recording.value, JamVoiceRecordingState.idle);
      expect(h.voice.playback.value, JamVoicePlayback.idle);
      expect(h.voice.cachedClipBytes, 0);
      expect(h.audio.ducked, isFalse);
      expect(h.voice.talk.value.block, JamTalkBlock.ended);
      expect(h.voice.voiceBlock(), JamVoiceBlock.ended);
    });

    test(
      'debugSetVoiceCaptureSource reaches the plugin (debug builds)',
      () async {
        await harness();
        await h.voice.debugSetCaptureSource('/sdcard/hello.wav');
        expect(h.audio.captureSource, '/sdcard/hello.wav');
      },
    );
  });
}
