/// Voice through the engines (protocol 1.5, docs/design/VOICE.md): a real
/// [JamHostEngine] and [JamGuestEngine]s over loopback exchanging a voice
/// message and Talk frames, reports reaching the host, the host's
/// switches, and a block that follows a person across a rejoin. Each
/// engine's audio is a [FakeVoiceAudio] (through [JamEngine.audioFactory]);
/// music calls it does not override reach the mocked channel.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_client/src/voice_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engine_test_utils.dart';
import 'voice_test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  late List<FakeVoiceAudio> audios;
  late Directory voiceDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    mockAudioChannel();
    JamEngine.historyStoreProvider = () async => null;
    audios = [];
    JamEngine.audioFactory = () {
      final audio = FakeVoiceAudio()..recordedBytes = helloM4a();
      audios.add(audio);
      return audio;
    };
    voiceDir = await makeTempDir();
    JamVoiceController.tempDirProvider = () async => voiceDir;
  });

  tearDown(() => JamEngine.audioFactory = LocaljamAudio.new);

  final fastBackoff = JamBackoff(
    initialDelay: const Duration(milliseconds: 50),
    maxDelay: const Duration(milliseconds: 200),
    jitterRatio: 0,
  );

  Future<(JamHostEngine, FakeVoiceAudio)> startHost() async {
    final engine = await JamHostEngine.start(
      sessionName: 'VoiceJam',
      hostName: 'Silky Puffin',
      discoverable: false,
      address: InternetAddress.loopbackIPv4,
    );
    addTearDown(engine.close);
    final audio = audios.last;
    await waitFor(() => engine.talk.value.supported, reason: 'voice start');
    return (engine, audio);
  }

  var devices = 0;
  Future<(JamGuestEngine, FakeVoiceAudio)> join(
    JamHostEngine host, {
    String name = 'Mia',
    String? clientId,
  }) async {
    final engine = await JamGuestEngine.join(
      host.joinUriFor(InternetAddress.loopbackIPv4),
      clientName: name,
      clientId: clientId ?? 'voice-device-${++devices}',
      mediaCacheDir: await makeTempDir(),
      backoff: fastBackoff,
    );
    addTearDown(engine.close);
    final audio = audios.last;
    await waitFor(
      () =>
          engine.talk.value.canTalk &&
          engine.chat.value.canSendVoice &&
          engine.sessionNowUsOrNull != null,
      reason: '$name ready to talk',
    );
    return (engine, audio);
  }

  test('a guest\'s voice message: uploaded, posted, and played by another '
      'guest from memory', () async {
    final (host, hostAudio) = await startHost();
    final (mia, _) = await join(host);
    final (ben, benAudio) = await join(host, name: 'Ben');

    expect(mia.chat.value.voiceSupported, isTrue);
    expect(await mia.startVoiceRecording(), JamVoiceStartResult.started);
    final entry = (await mia.finishVoiceRecording())!;
    expect(entry.delivery, JamChatDelivery.sending);
    expect(voiceDir.listSync(), isEmpty, reason: 'V19');

    await waitFor(
      () => mia.chat.value.entries.any(
        (e) => e.key == entry.key && e.delivery == JamChatDelivery.sent,
      ),
      reason: 'the echo',
    );
    final sent = mia.chat.value.entries.firstWhere((e) => e.key == entry.key);
    expect(sent.isVoice, isTrue);
    expect(sent.media!.id, startsWith('cm_'));
    expect(sent.text, 'Voice message (0:01)', reason: 'the host writes it');

    await waitFor(() => ben.chat.value.entries.isNotEmpty, reason: 'Ben');
    final onBen = ben.chat.value.entries.single;
    expect(onBen.isVoice, isTrue);
    expect(onBen.media!.playable, isTrue);
    expect(onBen.media!.durationUs, sent.media!.durationUs);
    await ben.playVoice(onBen);
    expect(ben.voicePlayback.value.phase, JamVoicePlaybackPhase.playing);
    expect(benAudio.clips.single.bytes, helloM4a());
    expect(benAudio.ducked, isTrue);

    // The host holds it too, and plays it from its own store.
    final onHost = host.chat.value.entries.single;
    await host.playVoice(onHost);
    expect(hostAudio.clips.single.bytes, helloM4a());
  });

  test('the host records and posts its own voice message', () async {
    final (host, _) = await startHost();
    final (mia, _) = await join(host);
    expect(await host.startVoiceRecording(), JamVoiceStartResult.started);
    final entry = (await host.finishVoiceRecording())!;
    await waitFor(
      () => host.chat.value.entries.any(
        (e) => e.key == entry.key && e.delivery == JamChatDelivery.sent,
      ),
      reason: 'posted',
    );
    await waitFor(() => mia.chat.value.entries.isNotEmpty, reason: 'relayed');
    expect(mia.chat.value.entries.single.from, JamPermissions.hostPeerId);
    expect(mia.chat.value.entries.single.isVoice, isTrue);
  });

  test(
    'Talk: a guest\'s frames reach the host and the other guest, '
    'scheduled for the same session instant; the talker hears nothing',
    () async {
      final (host, hostAudio) = await startHost();
      final (mia, miaAudio) = await join(host);
      final (ben, benAudio) = await join(host, name: 'Ben');
      await waitFor(
        () => audios.every((a) => true) && mia.talk.value.supported,
        reason: 'talk offered',
      );

      final result = mia.startTalking();
      await waitFor(() => miaAudio.capturing, reason: 'capture from the press');
      final start = monotonicNowUs();
      for (var i = 0; i < 4; i++) {
        miaAudio.pushFrame(i, start + i * 20000, value: 1000);
      }
      expect(await result, JamTalkResult.talking);
      expect(mia.talk.value.phase, JamTalkPhase.talking);
      for (var i = 4; i < 10; i++) {
        miaAudio.pushFrame(i, start + i * 20000, value: 1000);
      }
      await waitFor(
        () => ben.talk.value.audible.isNotEmpty,
        reason: 'Ben sees the floor',
      );
      final streamId = ben.talk.value.audible.single.streamId;
      expect(ben.talk.value.audible.single.name, 'Mia');
      expect(benAudio.ducked, isTrue);
      await waitFor(
        () => benAudio.framesOf(streamId).length >= 3,
        reason: 'Ben schedules Mia',
      );
      await waitFor(
        () => hostAudio.framesOf(streamId).length >= 3,
        reason: 'the host schedules Mia',
      );
      expect(miaAudio.framesOf(streamId), isEmpty, reason: 'V29');
      // Same instant: native = local here (calibration 0, latency 0), and
      // every side's local clock is this machine's monotonic clock — so each
      // frame k is heard at start + 40 ms·k + 400 ms on all of them.
      void sameInstant(FakeVoiceAudio audio) {
        for (final f in audio.framesOf(streamId)) {
          final k = ((f.playAtNativeUs - start - 400000) / 40000).round();
          expect(k, greaterThanOrEqualTo(0));
          expect(
            (f.playAtNativeUs - (start + 400000 + 40000 * k)).abs(),
            lessThan(3000),
          );
        }
      }

      sameInstant(hostAudio);
      sameInstant(benAudio);
      await mia.stopTalking();
      await waitFor(
        () => ben.talk.value.talkers.isEmpty && host.talk.value.talkers.isEmpty,
        reason: 'the floor freed',
      );
      expect(mia.talk.value.phase, JamTalkPhase.idle);
    },
  );

  test('the host talks through its own server', () async {
    final (host, hostAudio) = await startHost();
    final (mia, miaAudio) = await join(host);
    final result = host.startTalking();
    await waitFor(() => hostAudio.capturing, reason: 'capture');
    expect(await result, JamTalkResult.talking);
    final start = monotonicNowUs();
    for (var i = 0; i < 6; i++) {
      hostAudio.pushFrame(i, start + i * 20000);
    }
    await waitFor(() => mia.talk.value.audible.isNotEmpty, reason: 'floor');
    final streamId = mia.talk.value.audible.single.streamId;
    await waitFor(
      () => miaAudio.framesOf(streamId).isNotEmpty,
      reason: 'Mia hears the host',
    );
    await host.stopTalking();
    await waitFor(() => mia.talk.value.talkers.isEmpty, reason: 'released');
  });

  test(
    'let go and press again before the floor broadcast: the second hold '
    'talks on the stream the host granted it (heard), not the stale one',
    () async {
      final (host, hostAudio) = await startHost();
      final (mia, miaAudio) = await join(host);
      final ends = <JamTalkEnd>[];
      mia.talkEnds.listen(ends.add);
      final first = mia.startTalking();
      await waitFor(() => miaAudio.capturing, reason: 'capture');
      expect(await first, JamTalkResult.talking);
      final firstStream = mia.talk.value.talkers.single.streamId;
      await mia.stopTalking();
      // At once: the floor Mia sees still lists her first hold.
      expect(mia.talk.value.talkers.single.streamId, firstStream);
      expect(await mia.startTalking(), JamTalkResult.talking);
      await waitFor(
        () =>
            host.talk.value.talkers.length == 1 &&
            host.talk.value.talkers.single.streamId != firstStream,
        reason: 'the host grants a new hold',
      );
      final secondStream = host.talk.value.talkers.single.streamId;
      final start = monotonicNowUs();
      for (var i = 0; i < 6; i++) {
        miaAudio.pushFrame(i, start + i * 20000, value: 1000);
      }
      await waitFor(
        () => hostAudio.framesOf(secondStream).length >= 2,
        reason: 'the host hears the second hold',
      );
      expect(ends, isEmpty, reason: 'nothing took the floor from her');
      expect(mia.talk.value.phase, JamTalkPhase.talking);
      await mia.stopTalking();
    },
  );

  test('a floor request no answer reaches lets go of its listeners when the '
      'timeout fires', () async {
    final (host, _) = await startHost();
    // Every `talk` broadcast is kept from Mia: her grant never arrives.
    final proxy = await PongMutingProxy.start(host.port, mutedType: 'talk');
    final mia = await JamGuestEngine.join(
      proxy.joinUriFor(host.joinUriFor(InternetAddress.loopbackIPv4)),
      clientName: 'Mia',
      clientId: 'voice-device-${++devices}',
      mediaCacheDir: await makeTempDir(),
      backoff: fastBackoff,
    );
    addTearDown(mia.close);
    await waitFor(
      () =>
          mia.talk.value.canTalk &&
          mia.sessionNowUsOrNull != null &&
          mia.voiceController.side.voiceChannelReady,
      reason: 'Mia ready to talk',
    );
    JamVoiceController.floorTimeout = const Duration(milliseconds: 300);
    addTearDown(
      () => JamVoiceController.floorTimeout = const Duration(seconds: 2),
    );
    expect(await mia.startTalking(), JamTalkResult.unavailable);
    await waitFor(
      () => mia.voiceController.floorRequestsPending == 0,
      timeout: const Duration(seconds: 1),
      reason: 'the request let go',
    );
  });

  test('closing a guest stops its voice before the player is disposed '
      '(a voice call after dispose wakes the plugin)', () async {
    final (host, hostAudio) = await startHost();
    final (mia, miaAudio) = await join(host);
    final result = host.startTalking();
    await waitFor(() => hostAudio.capturing, reason: 'capture');
    expect(await result, JamTalkResult.talking);
    final start = monotonicNowUs();
    for (var i = 0; i < 6; i++) {
      hostAudio.pushFrame(i, start + i * 20000);
    }
    await waitFor(() => mia.talk.value.audible.isNotEmpty, reason: 'floor');
    final streamId = mia.talk.value.audible.single.streamId;
    await waitFor(
      () => miaAudio.framesOf(streamId).isNotEmpty,
      reason: 'Mia hears the host',
    );
    expect(miaAudio.ducked, isTrue);
    await mia.close();
    final disposedAt = miaAudio.calls.lastIndexOf('dispose');
    expect(disposedAt, isNonNegative);
    expect(miaAudio.calls.sublist(disposedAt + 1), isEmpty);
    expect(miaAudio.ducked, isFalse);
    await host.stopTalking();
  });

  test('reports reach the host: state, seen, dismissed', () async {
    final (host, _) = await startHost();
    final (mia, _) = await join(host);
    final (ben, _) = await join(host, name: 'Ben');
    expect(ben.reportsSupported, isTrue);
    expect(ben.canReport(mia.selfPeerId), isTrue);
    expect(ben.canReport(JamPermissions.hostPeerId), isFalse);
    expect(host.reportsSupported, isFalse);
    expect(host.canReport(mia.selfPeerId), isFalse);

    mia.sendChat('buy my stuff');
    await waitFor(() => ben.chat.value.entries.isNotEmpty, reason: 'chat');
    final arrivals = <JamReport>[];
    host.reportArrivals.listen(arrivals.add);
    expect(
      await ben.reportMessage(
        ben.chat.value.entries.single,
        JamReportReason.spam,
      ),
      JamReportResult.sent,
    );
    expect(
      await ben.reportPeer(mia.selfPeerId, JamReportReason.abuse),
      JamReportResult.sent,
    );
    await waitFor(() => host.reports.value.reports.length == 2);
    final state = host.reports.value;
    expect(state.unseen, 2);
    final newest = state.reports.first;
    expect(newest.reason, JamReportReason.abuse);
    expect(newest.reporterName, 'Ben');
    expect(newest.targetPeerId, mia.selfPeerId);
    expect(newest.targetPresent, isTrue);
    expect(newest.message, isNull);
    final ofMessage = state.reports.last;
    expect(ofMessage.message!.text, 'buy my stuff');
    expect(ofMessage.messageStillPosted, isTrue);
    expect(arrivals, hasLength(2));

    host.markReportsSeen();
    expect(host.reports.value.unseen, 0);
    expect(host.reports.value.reports.every((r) => r.seen), isTrue);
    await host.removeChat(host.chat.value.entries.single);
    expect(host.reports.value.reports.last.messageStillPosted, isFalse);
    host.dismissReport(newest.id);
    expect(host.reports.value.reports.single.id, ofMessage.id);
  });

  test(
    'the host\'s four switches write the policy and the overrides',
    () async {
      final (host, _) = await startHost();
      final (mia, _) = await join(host);
      host.setVoiceEnabled(false);
      expect(host.permissions.policy.sendVoice, isFalse);
      await waitFor(
        () => mia.chat.value.voiceBlock == JamVoiceBlock.voiceOff,
        reason: 'voice off',
      );
      expect(await mia.startVoiceRecording(), JamVoiceStartResult.notAllowed);
      host.setVoiceEnabled(true);
      host.setTalkEnabled(false);
      expect(host.permissions.policy.talk, isFalse);
      await waitFor(
        () => mia.talk.value.block == JamTalkBlock.talkOff,
        reason: 'talk off',
      );
      host.setTalkEnabled(true);
      host.setPeerCanSendVoice(mia.selfPeerId, false);
      host.setPeerCanTalk(mia.selfPeerId, false);
      expect(host.permissions.overrides[mia.selfPeerId], {
        JamCapability.sendVoice: false,
        JamCapability.talk: false,
      });
      await waitFor(
        () =>
            mia.chat.value.voiceBlock == JamVoiceBlock.muted &&
            mia.talk.value.block == JamTalkBlock.muted,
        reason: 'muted',
      );
      host.setPeerCanSendVoice(mia.selfPeerId, null);
      host.setPeerCanTalk(mia.selfPeerId, null);
      expect(host.permissions.overrides[mia.selfPeerId] ?? const {}, isEmpty);
      await waitFor(
        () => mia.chat.value.canSendVoice && mia.talk.value.canTalk,
        reason: 'back on',
      );
      expect(host.canBlock(mia.selfPeerId), isFalse, reason: 'V8');
    },
  );

  test('a block follows the person across a rejoin (formerPeerIds)', () async {
    final (host, _) = await startHost();
    final (mia, _) = await join(host, clientId: 'mia-phone');
    final (ben, _) = await join(host, name: 'Ben');
    mia.sendChat('first');
    await waitFor(() => ben.chat.value.entries.isNotEmpty, reason: 'chat');
    final before = mia.selfPeerId;
    ben.blockPeer(before);
    expect(ben.chat.value.entries, isEmpty);
    expect(ben.blockedPeople.value.single.name, 'Mia');

    await mia.close();
    final (mia2, _) = await join(host, clientId: 'mia-phone');
    expect(mia2.selfPeerId, isNot(before));
    await waitFor(
      () => ben.isBlocked(mia2.selfPeerId),
      reason: 'the block follows',
    );
    expect(ben.blockedPeople.value.single.peerId, mia2.selfPeerId);
    mia2.sendChat('second');
    await waitFor(() => host.chat.value.entries.length == 2, reason: 'posted');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(ben.chat.value.entries, isEmpty);
    expect(ben.chat.value.unread, 0);
    ben.unblockPeer(mia2.selfPeerId);
    expect(ben.chat.value.entries, hasLength(2));
  });
}
