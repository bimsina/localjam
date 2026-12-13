/// Voice in the browser guest engine (protocol 1.5, docs/design/VOICE.md),
/// against a real host and the real web audio plugin: a browser plays
/// voice messages and listens to Talk, but never records or talks (V12);
/// the host's voice message plays through Web Audio, and the host's Talk
/// frames arrive over the browser's voice socket and are scheduled.
///
/// Run it through the wrapper, which starts the host helper:
///
///     tool/web_engine_test.sh test/web/voice_web_test.dart
@TestOn('browser')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';

import 'web_test_support.dart';

/// The real plugin, with a note of what the engine asked of it.
class _NotingAudio extends LocaljamAudio {
  final List<int> clipBytes = [];
  final Map<int, int> scheduled = {};
  final List<bool> ducks = [];

  @override
  Future<void> playVoiceClip({
    required String clipId,
    String? path,
    Uint8List? bytes,
  }) {
    clipBytes.add(bytes?.length ?? -1);
    return super.playVoiceClip(clipId: clipId, path: path, bytes: bytes);
  }

  @override
  Future<void> scheduleVoiceFrames(
    int streamId,
    List<ScheduledVoiceFrame> frames,
  ) {
    scheduled[streamId] = (scheduled[streamId] ?? 0) + frames.length;
    return super.scheduleVoiceFrames(streamId, frames);
  }

  @override
  Future<void> setMusicDucked(bool ducked) {
    ducks.add(ducked);
    return super.setMusicDucked(ducked);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (webTestHostInfo.isEmpty) {
    test('voice in a browser', () {
      markTestSkipped('needs a host: run tool/web_engine_test.sh');
    });
    return;
  }
  final info = (jsonDecode(webTestHostInfo) as Map).cast<String, Object?>();
  final control = info['control']! as String;

  setUpAll(routeChannelsLikeThePage);

  tearDownAll(() async {
    try {
      await webTestControl('$control/quit');
    } catch (_) {}
  });

  test(
    'plays a voice message and hears Talk; never records or talks',
    () async {
      final audio = _NotingAudio();
      JamEngine.audioFactory = () => audio;
      addTearDown(() => JamEngine.audioFactory = LocaljamAudio.new);
      final engine = await JamGuestEngine.join(
        Uri.parse(info['joinUri']! as String),
        clientName: 'Browser Voice',
        clientKind: 'web',
        clientId: 'c_web_voice_test',
      );
      addTearDown(engine.close);

      await waitFor(
        () => engine.chat.value.canPlayVoice && engine.talk.value.canHear,
        reason: 'voice ready',
      );
      final chat = engine.chat.value;
      expect(chat.voiceSupported, isTrue);
      expect(chat.voiceBlock, JamVoiceBlock.cannotRecord);
      expect(chat.canSendVoice, isFalse);
      expect(
        await engine.startVoiceRecording(),
        JamVoiceStartResult.notAllowed,
      );
      final talk = engine.talk.value;
      expect(talk.supported, isTrue);
      expect(talk.block, JamTalkBlock.cannotCapture);
      expect(talk.canTalk, isFalse);
      expect(await engine.startTalking(), JamTalkResult.notAllowed);
      expect(engine.reportsSupported, isTrue);
      expect(engine.canReport(JamPermissions.hostPeerId), isFalse);

      // The host's voice message: fetched over HTTP, played by Web Audio.
      final posted = await webTestControl('$control/voice', method: 'POST');
      expect(posted['media'], startsWith('cm_'));
      await waitFor(
        () => engine.chat.value.entries.any((e) => e.isVoice),
        reason: 'the voice message',
      );
      final entry = engine.chat.value.entries.firstWhere((e) => e.isVoice);
      expect(entry.media!.playable, isTrue);
      expect(entry.from, JamPermissions.hostPeerId);
      await engine.playVoice(entry);
      await waitFor(
        () => engine.voicePlayback.value.phase == JamVoicePlaybackPhase.playing,
        reason: 'the clip playing',
      );
      expect(audio.clipBytes.single, entry.media!.sizeBytes);
      expect(audio.ducks.last, isTrue);
      await waitFor(
        () => engine.voicePlayback.value.phase == JamVoicePlaybackPhase.idle,
        reason: 'the clip ending',
      );

      // The host's Talk: one second over the browser's voice socket.
      final started = await webTestControl('$control/talk/25', method: 'POST');
      final streamId = started['streamId']! as int;
      await waitFor(
        () => engine.talk.value.audible.any((t) => t.streamId == streamId),
        reason: 'the floor',
      );
      expect(
        engine.talk.value.audible.single.peerId,
        JamPermissions.hostPeerId,
      );
      await waitFor(
        () => (audio.scheduled[streamId] ?? 0) >= 15,
        reason: 'frames scheduled',
      );
      await waitFor(
        () => engine.talk.value.talkers.isEmpty,
        reason: 'the floor given back',
      );
      await waitFor(() => audio.ducks.last == false, reason: 'the unduck');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
