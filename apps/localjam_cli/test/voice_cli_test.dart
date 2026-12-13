/// The CLI's voice messages, Talk and reports (PROTOCOL.md §6.8–§6.10): WAV
/// reading, frame pacing, the receiver's timing rules, `/` commands, every
/// log line E2E scripts grep for, and a real host with real guests
/// in-process (byte-exact voice, refusals, Talk timing and audio, the floor
/// limit, reports to the host only, the backlog).
@Timeout(Duration(seconds: 120))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:localjam_cli/localjam_cli.dart';
import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

const _media = '../../test-media/voice';
const _voice = '$_media/voice.m4a';
const _voice2 = '$_media/voice2.m4a';
const _talkWav = '$_media/voice16k.wav';
const _notAudio = '$_media/not-audio.m4a';
const _tooLong = '$_media/too-long.m4a';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 20),
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A WAV header + data of any shape, for the refusals.
Uint8List _wav({
  int format = 1,
  int channels = 1,
  int rate = 16000,
  int bits = 16,
  int samples = 100,
}) {
  final pcm = encodeWav(Int16List(samples), sampleRate: rate);
  final view = ByteData.sublistView(pcm);
  view
    ..setUint16(20, format, Endian.little)
    ..setUint16(22, channels, Endian.little)
    ..setUint16(34, bits, Endian.little);
  return pcm;
}

TalkFrame _frame(int seq, int captureUs, {bool last = false}) => TalkFrame(
  codec: TalkCodec.imaAdpcm,
  streamId: 7,
  seq: seq,
  captureTimeUs: captureUs,
  sampleRate: 16000,
  sampleCount: talkFrameSamples,
  payload: ImaAdpcmEncoder().encodeBlock(
    Int16List.fromList(List.filled(talkFrameSamples, seq * 100)),
  ),
  last: last,
);

void main() {
  group('wav', () {
    test('the Talk fixture reads as 16 kHz mono, skipping unknown chunks', () {
      final bytes = File(_talkWav).readAsBytesSync();
      final wav = parseWav(bytes);
      expect(wav.format.sampleRate, 16000);
      expect(wav.format.channels, 1);
      expect(wav.format.bitsPerSample, 16);
      expect(wav.format.isPcm, isTrue);
      final pcm = talkPcmFromBytes(bytes);
      expect(pcm.length, wav.data.length ~/ 2);
      expect(pcm.length / 16000, closeTo(6.28, 0.05));
    });

    test('anything but 16 kHz mono 16-bit PCM is refused, saying what it '
        'is', () {
      void refused(Uint8List bytes, Object says) => expect(
        () => talkPcmFromBytes(bytes),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'message', says),
        ),
      );
      refused(
        _wav(rate: 44100, channels: 2),
        'not 16 kHz mono 16-bit PCM (found 44100 Hz, 2 ch, 16-bit PCM)',
      );
      refused(_wav(bits: 8), contains('8-bit'));
      refused(_wav(format: 3), contains('format 0x3'));
      refused(File(_voice).readAsBytesSync(), 'not a RIFF WAVE file');
      refused(Uint8List.fromList('RIFF....WAVE'.codeUnits), 'no fmt chunk');
    });

    test('raw .pcm, write → read round trip, looping', () {
      final pcm = Int16List.fromList([0, 1, -1, 32767, -32768]);
      final raw = Uint8List.sublistView(pcm);
      expect(talkPcmFromBytes(raw, raw: true), pcm);
      expect(isRawPcmPath('x.PCM'), isTrue);
      expect(isRawPcmPath('x.raw'), isTrue);
      expect(isRawPcmPath('x.wav'), isFalse);
      expect(talkPcmFromBytes(encodeWav(pcm)), pcm);
      expect(loopPcm(pcm, 12), [...pcm, ...pcm, 0, 1]);
      expect(loopPcm(pcm, 3), [0, 1, -1]);
      expect(talkPcmFor(pcm, null), same(pcm));
      expect(
        talkPcmFor(pcm, const Duration(milliseconds: 1)).length,
        16,
        reason: '1 ms at 16 kHz',
      );
    });
  });

  group('sending Talk', () {
    test('payloads: one 40 ms block each, the last padded; decoded they '
        'match the source (SNR ≥ 20 dB)', () {
      final pcm = talkPcmFromBytes(File(_talkWav).readAsBytesSync());
      final payloads = encodeTalkPayloads(pcm);
      expect(payloads.length, (pcm.length + 639) ~/ 640);
      expect(payloads.every((p) => p.length == 324), isTrue);
      final decoded = Int16List(payloads.length * 640);
      for (var i = 0; i < payloads.length; i++) {
        decoded.setRange(
          i * 640,
          i * 640 + 640,
          ImaAdpcm.decodeBlock(payloads[i], 640)!,
        );
      }
      expect(snrDb(pcm, decoded), greaterThan(20));
      expect(encodeTalkPayloads(Int16List(0)), hasLength(1));
    });

    test('paced in real time: one frame per 40 ms, capture times 40 ms '
        'apart on the session clock, seq from 0, the end flag last', () async {
      final sent = <(TalkFrame, int)>[];
      final clock = Stopwatch()..start();
      final payloads = encodeTalkPayloads(Int16List(640 * 25));
      final result = await sendTalk(
        payloads: payloads,
        streamId: 9,
        sessionNowUs: () => 5000000,
        send: (f) {
          sent.add((f, clock.elapsedMicroseconds));
          return true;
        },
      );
      expect(result.framesSent, 25);
      expect(result.end, TalkEnd.finished);
      for (var i = 0; i < sent.length; i++) {
        final (frame, atUs) = sent[i];
        expect(frame.seq, i);
        expect(frame.streamId, 9);
        expect(frame.captureTimeUs, 5000000 + i * 40000);
        expect(frame.last, i == 24);
        expect(frame.sampleCount, 640);
        expect(frame.sampleRate, 16000);
        // Sent once captured: never early, and within scheduler slack.
        expect(atUs, greaterThanOrEqualTo((i + 1) * 40000 - 1000));
        expect(atUs, lessThan((i + 1) * 40000 + 30000));
      }
      final spanUs = sent.last.$2 - sent.first.$2;
      expect(spanUs / 24, closeTo(40000, 3000));
    });

    test('stops when the floor is taken back or the socket refuses', () async {
      final payloads = encodeTalkPayloads(Int16List(640 * 10));
      var sent = 0;
      final released = await sendTalk(
        payloads: payloads,
        streamId: 1,
        sessionNowUs: () => 0,
        send: (_) => ++sent > 0,
        released: () => sent >= 3,
        frameUs: 1000,
      );
      expect(released.framesSent, 3);
      expect(released.end, TalkEnd.released);
      final closed = await sendTalk(
        payloads: payloads,
        streamId: 1,
        sessionNowUs: () => 0,
        send: (_) => false,
        frameUs: 1000,
      );
      expect(closed.framesSent, 0);
      expect(closed.end, TalkEnd.socketClosed);
      final quit = await sendTalk(
        payloads: payloads,
        streamId: 1,
        sessionNowUs: () => 0,
        send: (_) => true,
        stopped: () => true,
        frameUs: 1000,
      );
      expect(quit.end, TalkEnd.stopped);
    });
  });

  group('receiving Talk', () {
    test('frames on time: counted, gaps missing, repeats ignored, audio '
        'placed by seq with silence in the gaps', () {
      final t = TalkStreamTracker(
        streamId: 7,
        peerId: 'p_3',
        delayMs: 400,
        keepAudio: true,
      );
      // Each arrives 50 ms after capture: 350 ms ahead of playout.
      for (final seq in [0, 1, 2, 4, 5]) {
        t.add(_frame(seq, 1000000 + seq * 40000), 1050000 + seq * 40000);
      }
      t.add(_frame(2, 1080000), 1200000); // A repeat.
      final s = t.summary(name: 'Mia');
      expect(s.frames, 5);
      expect(s.missing, 1);
      expect(s.duplicates, 1);
      expect(s.late, 0);
      expect(s.playoutOffsetUs, 400000);
      expect(s.minLeadUs, 350000);
      expect(s.maxLeadUs, 350000);
      expect((s.firstSeq, s.lastSeq), (0, 5));
      expect((s.firstCaptureUs, s.lastCaptureUs), (1000000, 1200000));
      final pcm = t.decodedPcm()!;
      expect(pcm.length, 6 * 640);
      expect(pcm.sublist(3 * 640, 4 * 640).every((v) => v == 0), isTrue);
      expect(pcm[4 * 640 + 10], closeTo(400, 40));
    });

    test('the first frames missing count, unless the stream was live at '
        'bind', () {
      TalkStreamTracker tracker({required bool live}) =>
          TalkStreamTracker(
              streamId: 7,
              peerId: 'p_3',
              delayMs: 400,
              liveAtBind: live,
            )
            ..add(_frame(10, 0), null)
            ..add(_frame(11, 40000), null);
      expect(tracker(live: false).summary().missing, 10);
      expect(tracker(live: true).summary().missing, 0);
      expect(tracker(live: true).summary().minLeadUs, isNull);
    });

    test('late: under 100 ms ahead of playout; 3 of the first 10 late add '
        'the worst lateness plus a frame, once, at most 300 ms', () {
      final t = TalkStreamTracker(streamId: 7, peerId: 'p_3', delayMs: 400);
      // Arrives 350 ms after capture: 50 ms ahead → 50 ms late.
      t.add(_frame(0, 0), 350000);
      t.add(_frame(1, 40000), 40000 + 360000); // 60 ms late.
      expect(t.summary().late, 2);
      expect(t.extraDelayUs, 0);
      t.add(_frame(2, 80000), 80000 + 380000); // 80 ms late: the third.
      expect(t.extraDelayUs, 80000 + 40000);
      expect(t.summary().playoutOffsetUs, 520000);
      // With the extra delay the same path is on time.
      t.add(_frame(3, 120000), 120000 + 380000);
      expect(t.summary().late, 3);
      expect(formatTalkStreamEnded(t.summary(name: 'Mia')), endsWith('+520ms'));

      final capped = TalkStreamTracker(streamId: 8, peerId: 'p_4', delayMs: 400)
        ..add(_frame(0, 0), 900000)
        ..add(_frame(1, 40000), 940000)
        ..add(_frame(2, 80000), 980000);
      expect(capped.extraDelayUs, 300000);

      // Late frames after the first 10 never engage it.
      final lateLater = TalkStreamTracker(
        streamId: 9,
        peerId: 'p_5',
        delayMs: 400,
      );
      for (var i = 0; i < 14; i++) {
        lateLater.add(_frame(i, i * 40000), i * 40000 + (i < 10 ? 0 : 390000));
      }
      expect(lateLater.summary().late, 4);
      expect(lateLater.extraDelayUs, 0);
    });

    test('a stream ends on its end flag, after leaving the floor, after '
        'going quiet, or at quit — once each', () async {
      final ended = <int>[];
      final listener = TalkListener(
        delayMs: () => 400,
        onEnded: (s) => ended.add(s.streamId),
        endGrace: const Duration(milliseconds: 50),
        idleEnd: const Duration(milliseconds: 150),
      );
      TalkFrame f(int stream, int seq, {bool last = false}) => TalkFrame(
        codec: 1,
        streamId: stream,
        seq: seq,
        captureTimeUs: 0,
        sampleRate: 16000,
        sampleCount: 640,
        payload: Uint8List(324),
        last: last,
      );
      listener.onFrame('p_1', f(1, 0), null);
      listener.onFrame('p_1', f(1, 1, last: true), null);
      expect(ended, [1]);
      listener.onFrame('p_1', f(1, 2), null); // After its end: ignored.
      expect(listener.open, isEmpty);

      listener.onFrame('p_2', f(2, 0), null);
      listener.onFrame('p_3', f(3, 0), null);
      listener.onFloor(const [Talker(peerId: 'p_3', streamId: 3)]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ended, [1, 2]);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(ended, [1, 2, 3], reason: 'quiet past idleEnd');

      listener.markLive(const [Talker(peerId: 'p_4', streamId: 4)]);
      listener.onFrame('p_4', f(4, 5), null);
      expect(listener.open.single.liveAtBind, isTrue);
      listener.close();
      expect(ended, [1, 2, 3, 4]);
      listener.onFrame('p_5', f(5, 0), null);
      expect(listener.open, isEmpty);
    });

    test('snrDb', () {
      final a = Int16List.fromList([1000, -1000, 1000, -1000]);
      expect(snrDb(a, a), double.infinity);
      expect(
        snrDb(a, Int16List.fromList([900, -900, 900, -900])),
        closeTo(20, 0.01),
      );
    });
  });

  group('--chat-stdin lines', () {
    test('chat, //, and every command', () {
      expect((parseCliLine('hello') as ChatLine).text, 'hello');
      expect((parseCliLine('//shrug') as ChatLine).text, '/shrug');
      expect(
        (parseCliLine('/voice a dir/x.m4a') as VoiceCommand).path,
        'a dir/x.m4a',
      );
      expect((parseCliLine('/talk  x.wav ') as TalkCommand).path, 'x.wav');
      final m = parseCliLine('/report-message 12 spam') as ReportCommand;
      expect((m.chatId, m.peerId, m.reason), (12, null, JamReportReason.spam));
      final p = parseCliLine('/report-person p_3') as ReportCommand;
      expect((p.chatId, p.peerId, p.reason), (null, 'p_3', null));
      expect(
        (parseCliLine('/report-person p_3 abuse') as ReportCommand).reason,
        JamReportReason.abuse,
      );
      expect(parseCliLine('/reports'), isA<ReportsCommand>());
      final policy = parseCliLine('/policy send_voice off') as PolicyCommand;
      expect(
        (policy.capability, policy.allowed),
        (JamCapability.sendVoice, false),
      );
      final o = parseCliLine('/override p_3 talk clear') as OverrideCommand;
      expect(
        (o.peerId, o.capability, o.allowed),
        ('p_3', JamCapability.talk, null),
      );
      expect(
        (parseCliLine('/override p_3 send_messages on') as OverrideCommand)
            .allowed,
        isTrue,
      );
    });

    test('mistakes are bad commands, never chat', () {
      String bad(String line) =>
          formatBadCommand(parseCliLine(line) as BadCommand);
      expect(bad('/voice'), '! bad command: /voice <file.m4a>');
      expect(bad('/talk'), '! bad command: /talk <file.wav>');
      expect(bad('/report-message x'), contains('"x" is no message id'));
      expect(bad('/report-message 0'), contains('is no message id'));
      expect(bad('/report-message 3 rude'), contains('unknown reason "rude"'));
      expect(bad('/report-person'), contains('/report-person <peerId>'));
      expect(bad('/report-person p_3 spam extra'), contains('too many'));
      expect(bad('/reports now'), contains('no arguments'));
      expect(bad('/policy talk maybe'), contains('/policy'));
      expect(bad('/policy add_tracks on'), contains('/policy'));
      expect(bad('/override p_3 talk'), contains('/override'));
      expect(bad('/frobnicate'), contains('unknown command /frobnicate'));
      expect(parseReportReason(null), isNull);
      expect(parseReportReason('other'), JamReportReason.other);
      expect(() => parseReportReason('x'), throwsFormatException);
    });
  });

  group('log lines', () {
    const media = ChatAttachment(
      id: 'cm_0123456789ab',
      mime: 'audio/mp4',
      sizeBytes: 10234,
      durationUs: 12300000,
    );

    test('voice messages', () {
      expect(
        formatChatMessage(
          ChatMessage(
            id: 12,
            kind: 'voice',
            from: 'p_3',
            name: 'Mia',
            text: ChatText.voiceFallback(media.durationUs),
            media: media,
          ),
        ),
        'chat #12 Mia (p_3) [voice 0:12 cm_0123456789ab]: '
        'Voice message (0:12)',
      );
      expect(
        formatVoiceUploaded(media),
        'voice uploaded cm_0123456789ab 0:12 '
        '10234B',
      );
      expect(formatVoiceNotSent('413'), '! voice not sent (413)');
      expect(formatVoiceNotSent('media_gone'), '! voice not sent (media_gone)');
      expect(formatVoiceFetched(12, 10234), 'voice fetched #12 10234B');
      expect(formatVoiceGone(12, 404), 'voice gone #12 (404)');
      expect(formatVoiceSaved(12, '/o/x.m4a'), 'voice saved #12 /o/x.m4a');
      expect(voiceOutFileName(12, media.id), 'chat-12-cm_0123456789ab.m4a');
    });

    test('Talk', () {
      String name(String id) => id == 'p_3' ? 'Mia' : '';
      expect(
        formatTalkFloor(const [
          Talker(peerId: 'p_3', streamId: 7),
          Talker(peerId: 'host', streamId: 8),
        ], name),
        'talk floor: p_3 Mia (stream 7), host (stream 8)',
      );
      expect(formatTalkFloor(const [], name), 'talk floor: empty');
      expect(formatTalkStarted(7), 'talk started stream 7');
      expect(
        formatTalkStopped(const TalkSendResult(250, TalkEnd.finished), 7),
        'talk stopped stream 7: 250 frames sent',
      );
      expect(
        formatTalkStopped(const TalkSendResult(1500, TalkEnd.released), 7),
        'talk stopped stream 7: 1500 frames sent (released by the host)',
      );
      expect(formatTalkRefused('busy'), '! talk refused (busy)');
      const summary = TalkStreamSummary(
        streamId: 7,
        peerId: 'p_3',
        name: 'Mia',
        frames: 250,
        late: 0,
        missing: 0,
        duplicates: 0,
        delayUs: 400000,
        extraDelayUs: 0,
        firstSeq: 0,
        lastSeq: 249,
        firstCaptureUs: 1200000,
        lastCaptureUs: 11160000,
        minLeadUs: 351600,
        avgLeadUs: 358000,
        maxLeadUs: 361000,
        sawLast: true,
      );
      expect(
        formatTalkStreamEnded(summary),
        'talk stream 7 p_3 Mia ended: 250 frames, 0 late, 0 missing, '
        'plays at +400ms',
      );
      expect(
        formatTalkStreamTiming(summary),
        'talk stream 7 timing: seq 0..249 capture 1200000..11160000us '
        'lead min 352ms avg 358ms max 361ms',
      );
      expect(talkOutFileName(7, 'p_3'), 'stream-7-p_3.wav');
      expect(formatTalkSaved(7, '/o/s.wav'), 'talk saved stream 7 /o/s.wav');
    });

    test('reports, rejoins, what the host offers, switches', () {
      expect(formatReportSent('n1'), 'report sent nonce=n1');
      expect(formatReportNotSent('busy'), '! report not sent (busy)');
      expect(
        formatReportSending(chatId: 12, nonce: 'n1'),
        '> report message #12 reason=other nonce=n1',
      );
      expect(
        formatReportSending(
          peerId: 'p_3',
          reason: JamReportReason.abuse,
          nonce: 'n2',
        ),
        '> report person p_3 reason=abuse nonce=n2',
      );
      const message = JamHostReport(
        id: 1,
        atMs: 0,
        reporterPeerId: 'p_2',
        reporterName: 'Sam',
        targetPeerId: 'p_3',
        targetName: 'Mia',
        message: null,
        chatId: 12,
        reason: JamReportReason.spam,
      );
      expect(
        formatHostReport(message),
        'report #1 Sam (p_2) -> message #12 Mia (p_3) reason=spam',
      );
      expect(
        formatHostReport(
          const JamHostReport(
            id: 2,
            atMs: 0,
            reporterPeerId: 'p_2',
            reporterName: 'Sam',
            targetPeerId: 'p_3',
            targetName: 'Mia',
            message: null,
            chatId: null,
            reason: JamReportReason.abuse,
          ),
        ),
        'report #2 Sam (p_2) -> person Mia (p_3) reason=abuse',
      );
      expect(
        formatHostReport(
          const JamHostReport(
            id: 3,
            atMs: 0,
            reporterPeerId: 'p_2',
            reporterName: '',
            targetPeerId: null,
            targetName: '',
            message: null,
            chatId: 40,
            reason: JamReportReason.other,
          ),
        ),
        'report #3 Someone (p_2) -> message #40 Someone (-) reason=other',
      );
      expect(formatHeldReports(const [message]), [
        'reports: 1 held',
        '  report #1 Sam (p_2) -> message #12 Mia (p_3) reason=spam',
      ]);
      expect(
        formatPeerRejoined(
          const PeerInfo(
            peerId: 'p_7',
            clientName: 'Mia',
            clientKind: 'cli',
            formerPeerIds: ['p_3'],
          ),
        ),
        'peer joined p_7 Mia (was p_3)',
      );
      expect(
        formatPeerRejoined(
          const PeerInfo(peerId: 'p_7', clientName: 'Mia', clientKind: 'cli'),
        ),
        isNull,
      );
      expect(
        formatVoiceSupport(
          messages: true,
          talk: const TalkInfo(),
          reports: true,
        ),
        'voice: messages=on talk=on delay=400ms maxTalkers=2 reports=on',
      );
      expect(
        formatVoiceSupport(messages: false, talk: null, reports: false),
        'voice: messages=off talk=off reports=off',
      );
      expect(
        formatGuestSwitch('voice messages', false),
        '> voice messages off for guests',
      );
      expect(formatGuestSwitch('talk', true), '> talk on for guests');
    });
  });

  group('a real room, in-process', () {
    late Directory tmp;
    late JamHostServer host;
    final hostLog = <String>[];
    late HostVoice hostVoice;

    Future<void> startHost({
      bool voice = true,
      int uploadBurst = 3,
      Duration maxTalkHold = const Duration(seconds: 60),
      Duration reconnectGrace = const Duration(seconds: 30),
    }) async {
      host = JamHostServer(
        sessionName: 'voice',
        acceptVoiceMessages: voice,
        offerTalk: voice,
        voiceUploadBurst: uploadBurst,
        maxTalkHold: maxTalkHold,
        reconnectGrace: reconnectGrace,
      );
      await host.start();
      hostVoice = HostVoice(
        host,
        hostLog.add,
        voiceOutDir: '${tmp.path}/host-voice',
        talkOutDir: '${tmp.path}/host-talk',
      )..start();
      Directory('${tmp.path}/host-voice').createSync();
      Directory('${tmp.path}/host-talk').createSync();
      // The host command logs the chat; the tests read it from here.
      host.events
          .where((e) => e.kind == JamHostEventKind.chatPosted)
          .listen((e) => hostLog.add(formatChatMessage(e.chat!)));
    }

    /// A guest named [name] with its [GuestVoice] and its log.
    Future<(JamGuestClient, GuestVoice, List<String>)> join(
      String name, {
      bool fetchVoice = false,
      bool talkOut = false,
    }) async {
      final client = await JamGuestClient.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientName: name,
        clientId: 'test-$name',
      );
      final log = <String>[];
      final dir = Directory('${tmp.path}/$name')..createSync();
      final voice = GuestVoice(
        client,
        log.add,
        selfName: name,
        fetchVoice: fetchVoice,
        voiceOutDir: fetchVoice ? dir.path : null,
        talkOutDir: talkOut ? dir.path : null,
      )..start();
      addTearDown(() async {
        await voice.close();
        await client.close();
      });
      return (client, voice, log);
    }

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('localjam_cli_voice');
      hostLog.clear();
    });

    tearDown(() async {
      await hostVoice.close();
      await host.close();
      tmp.deleteSync(recursive: true);
    });

    test('a voice message goes up, is posted, and comes down byte for '
        'byte; a late joiner\'s backlog shows it', () async {
      await startHost();
      final (a, aVoice, aLog) = await join('A');
      final (_, _, bLog) = await join('B', fetchVoice: true);
      final source = File(_voice).readAsBytesSync();

      await aVoice.sendVoiceFile(_voice);
      final uploaded = aLog.singleWhere((l) => l.startsWith('voice uploaded'));
      expect(
        uploaded,
        matches(RegExp(r'^voice uploaded cm_[0-9a-f]{12} 0:0[34] 16818B$')),
      );
      final id = uploaded.split(' ')[2];
      final saved = File('${tmp.path}/B/chat-1-$id.m4a');
      // `voice fetched` is logged before the file is written; `voice saved`
      // after, so wait for that before reading the file.
      await _waitFor(
        () => bLog.contains('voice saved #1 ${saved.path}'),
        reason: 'B fetches and saves it',
      );
      expect(bLog, contains('voice fetched #1 16818B'));
      expect(saved.readAsBytesSync(), source);
      expect(
        hostLog,
        contains(
          'chat #1 A (${a.selfPeerId}) [voice ${uploaded.split(' ')[3]} $id]: '
          'Voice message (${uploaded.split(' ')[3]})',
        ),
      );
      expect(
        File('${tmp.path}/host-voice/chat-1-$id.m4a').readAsBytesSync(),
        source,
      );

      // The host's own voice message.
      await hostVoice.postVoiceFile(_voice2);
      final saved2 = File(
        '${tmp.path}/B/${voiceOutFileName(2, host.chatMessages.last.media!.id)}',
      );
      await _waitFor(
        () => bLog.contains('voice saved #2 ${saved2.path}'),
        reason: 'B fetches and saves the host\'s',
      );
      expect(bLog, contains('voice fetched #2 15363B'));
      expect(saved2.readAsBytesSync(), File(_voice2).readAsBytesSync());

      // A late joiner: the backlog lists both, as voice; --fetch-voice
      // fetches the backlog too.
      final (c, _, cLog) = await join('C', fetchVoice: true);
      final backlog = formatChatBacklog(c.chat);
      expect(backlog.first, 'chat backlog: 2 message(s)');
      expect(
        backlog[1],
        startsWith('  chat #1 A (${a.selfPeerId}) [voice 0:0'),
      );
      expect(
        backlog[2],
        matches(
          RegExp(
            r'^  chat #2 Host \(host\) \[voice 0:0\d cm_[0-9a-f]{12}\]: '
            r'Voice message \(0:0\d\)$',
          ),
        ),
      );
      await _waitFor(
        () => cLog.contains('voice fetched #2 15363B'),
        reason: 'C fetches the backlog',
      );
      expect(cLog, contains('voice fetched #1 16818B'));
    });

    test('refusals: not audio 400, too long 413, switched off 403, '
        'unreadable, the host\'s own refused', () async {
      await startHost(uploadBurst: 10);
      final (a, aVoice, aLog) = await join('A');
      await aVoice.sendVoiceFile(_notAudio);
      await aVoice.sendVoiceFile(_tooLong);
      await aVoice.sendVoiceFile('${tmp.path}/nope.m4a');
      expect(aLog.where((l) => l.startsWith('! voice')), [
        '! voice not sent (400)',
        '! voice not sent (413)',
        '! voice not sent (cannot read ${tmp.path}/nope.m4a)',
      ]);
      hostVoice.setGuestSwitch(JamCapability.sendVoice, false);
      expect(hostLog, contains('> voice messages off for guests'));
      await _waitFor(
        () => !a.permissions.allows(a.selfPeerId, JamCapability.sendVoice),
        reason: 'A sees the switch',
      );
      await aVoice.sendVoiceFile(_voice);
      expect(aLog.last, '! voice not sent (403)');

      await hostVoice.postVoiceFile(_notAudio);
      await hostVoice.postVoiceFile(_tooLong);
      expect(hostLog.where((l) => l.startsWith('! voice not sent')), [
        '! voice not sent (refused)',
        '! voice not sent (refused)',
      ]);
      expect(host.chatMessages, isEmpty);
    });

    test('a host that takes no voice: 404, and no Talk', () async {
      await startHost(voice: false);
      final (_, aVoice, aLog) = await join('A');
      expect(aLog.first, 'voice: messages=off talk=off reports=on');
      await aVoice.sendVoiceFile(_voice);
      expect(aLog.last, '! voice not sent (404)');
      await aVoice.talk(encodeTalkPayloads(Int16List(640)));
      expect(aLog.last, '! talk refused (not_allowed)');
      await hostVoice.postVoiceFile(_voice);
      expect(hostLog.last, '! voice not sent (off)');
    });

    test('Talk: frames arrive in order, on time, and decode to the source; '
        'the floor is broadcast', () async {
      await startHost();
      final (a, aVoice, aLog) = await join('A');
      final (_, bVoice, bLog) = await join('B', talkOut: true);
      await _waitFor(
        () => aVoice.voiceReady && bVoice.voiceReady,
        reason: 'both voice sockets bound',
      );
      final pcm = talkPcmFor(
        await readTalkPcm(_talkWav),
        const Duration(seconds: 2),
      );
      await aVoice.talk(encodeTalkPayloads(pcm));
      expect(
        aLog,
        containsAllInOrder([
          'talk started stream 1',
          'talk stopped stream 1: 50 frames sent',
        ]),
      );
      final a1 = a.selfPeerId;
      final ended =
          'talk stream 1 $a1 A ended: 50 frames, 0 late, '
          '0 missing, plays at +400ms';
      await _waitFor(() => bLog.contains(ended), reason: 'B: stream ended');
      await _waitFor(() => hostLog.contains(ended), reason: 'host too');
      expect(
        bLog,
        containsAllInOrder([
          'talk floor: $a1 A (stream 1)',
          ended,
          'talk saved stream 1 ${tmp.path}/B/stream-1-$a1.wav',
        ]),
      );
      await _waitFor(
        () => bLog.contains('talk floor: empty'),
        reason: 'the floor freed',
      );
      expect(aLog, contains('talk floor: $a1 A (stream 1)'));
      final timing = bLog.singleWhere(
        (l) => l.startsWith('talk stream 1 timing:'),
      );
      final lead = RegExp(
        r'lead min (\d+)ms avg (\d+)ms max (\d+)ms$',
      ).firstMatch(timing)!;
      // Same machine: arrives within a few ms of capture + 40 ms framing.
      expect(int.parse(lead[1]!), inInclusiveRange(250, 400));
      expect(int.parse(lead[3]!), lessThanOrEqualTo(400));
      expect(timing, contains('seq 0..49 '));
      final capture = RegExp(r'capture (\d+)\.\.(\d+)us').firstMatch(timing)!;
      expect(int.parse(capture[2]!) - int.parse(capture[1]!), 49 * 40000);

      final heard = talkPcmFromBytes(
        File('${tmp.path}/B/stream-1-$a1.wav').readAsBytesSync(),
      );
      expect(heard.length, 50 * 640);
      expect(snrDb(pcm, heard), greaterThan(20));
      final hostHeard = talkPcmFromBytes(
        File('${tmp.path}/host-talk/stream-1-$a1.wav').readAsBytesSync(),
      );
      expect(hostHeard, heard);
      // A talker never hears itself.
      expect(aLog.where((l) => l.contains('ended:')), isEmpty);
    });

    test('the floor holds two: a third talker is refused busy; the host '
        'talks once there is room', () async {
      await startHost();
      final (_, aVoice, aLog) = await join('A');
      final (_, bVoice, bLog) = await join('B');
      final (_, cVoice, cLog) = await join('C');
      await _waitFor(
        () => aVoice.voiceReady && bVoice.voiceReady && cVoice.voiceReady,
        reason: 'three voice sockets bound',
      );
      final payloads = encodeTalkPayloads(Int16List(640 * 30));
      final a = aVoice.talk(payloads);
      await _waitFor(
        () => aLog.contains('talk started stream 1'),
        reason: 'A granted',
      );
      final b = bVoice.talk(payloads);
      await _waitFor(
        () => bLog.contains('talk started stream 2'),
        reason: 'B granted',
      );
      await cVoice.talk(payloads);
      expect(cLog.last, '! talk refused (busy)');
      await hostVoice.talk(payloads);
      expect(hostLog.last, '! talk refused (busy)');
      expect(
        hostLog.where((l) => l.startsWith('talk floor:')),
        contains(
          matches(
            RegExp(
              r'^talk floor: p_\d+ A \(stream 1\), '
              r'p_\d+ B \(stream 2\)$',
            ),
          ),
        ),
      );
      await Future.wait([a, b]);
      await _waitFor(
        () => hostLog.contains('talk floor: empty'),
        reason: 'the floor freed',
      );
      await hostVoice.talk(encodeTalkPayloads(Int16List(640 * 25)));
      expect(
        hostLog,
        containsAllInOrder([
          'talk started stream 3',
          'talk stopped stream 3: 25 frames sent',
        ]),
      );
      await _waitFor(
        () => cLog.contains(
          'talk stream 3 host ended: 25 frames, 0 late, 0 missing, '
          'plays at +400ms',
        ),
        reason: 'C hears the host',
      );
      expect(
        cLog,
        contains(
          matches(RegExp(r'^talk stream 1 p_\d+ A ended: 30 frames, 0 late')),
        ),
      );
    });

    test('a hold past the limit is cut by the host, and said so', () async {
      await startHost(maxTalkHold: const Duration(seconds: 1));
      final (a, aVoice, aLog) = await join('A');
      final (_, bVoice, bLog) = await join('B');
      await _waitFor(
        () => aVoice.voiceReady && bVoice.voiceReady,
        reason: 'both voice sockets bound',
      );
      await aVoice.talk(encodeTalkPayloads(Int16List(640 * 75)));
      final stopped = aLog.singleWhere((l) => l.startsWith('talk stopped'));
      expect(
        stopped,
        matches(
          RegExp(
            r'^talk stopped stream 1: 2\d frames sent '
            r'\(released by the host\)$',
          ),
        ),
      );
      await _waitFor(
        () => bLog.any((l) => l.startsWith('talk stream 1 timing:')),
        reason: 'B ends the stream',
      );
      expect(
        bLog.singleWhere((l) => l.startsWith('talk stream 1 timing:')),
        endsWith(', no end flag'),
      );
      expect(
        hostLog,
        containsAllInOrder([
          'talk floor: ${a.selfPeerId} A (stream 1)',
          'talk floor: empty',
        ]),
      );
    });

    test('a returning device is named with its former peerId', () async {
      await startHost(reconnectGrace: const Duration(milliseconds: 200));
      final (b, _, _) = await join('B');
      final seen = <String>[];
      b.peerEvents.listen((e) {
        final line = e.peer == null ? null : formatPeerRejoined(e.peer!);
        if (line != null) seen.add(line);
      });
      final first = await JamGuestClient.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientName: 'Mia',
        clientId: 'same-device',
      );
      final oldId = first.selfPeerId;
      await first.close();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final again = await JamGuestClient.connect(
        host.joinUriFor(InternetAddress.loopbackIPv4),
        clientName: 'Mia',
        clientId: 'same-device',
      );
      addTearDown(again.close);
      await _waitFor(() => seen.isNotEmpty, reason: 'the rejoin');
      expect(seen.single, 'peer joined ${again.selfPeerId} Mia (was $oldId)');
    });

    test('Talk switched off for guests: not_allowed', () async {
      await startHost();
      final (a, aVoice, aLog) = await join('A');
      await _waitFor(() => aVoice.voiceReady, reason: 'voice socket bound');
      hostVoice.setGuestSwitch(JamCapability.talk, false);
      expect(hostLog.last, '> talk off for guests');
      await _waitFor(
        () => !a.permissions.allows(a.selfPeerId, JamCapability.talk),
        reason: 'A sees it',
      );
      await aVoice.talk(encodeTalkPayloads(Int16List(640)));
      expect(aLog.last, '! talk refused (not_allowed)');
      hostVoice.setGuestSwitch(JamCapability.talk, true);
      hostVoice.setOverride(a.selfPeerId, JamCapability.talk, false);
      expect(hostLog.last, '> override ${a.selfPeerId} talk off');
      await _waitFor(
        () => !a.permissions.allows(a.selfPeerId, JamCapability.talk),
        reason: 'A sees the override',
      );
      await aVoice.talk(encodeTalkPayloads(Int16List(640)));
      expect(aLog.last, '! talk refused (not_allowed)');
    });

    test('reports reach the host and nobody else; the host refuses its own '
        'and a burst', () async {
      await startHost();
      final (a, _, aLog) = await join('A');
      final (b, bVoice, bLog) = await join('B');
      final acksToA = <String>[];
      a.reportAcks.listen(acksToA.add);
      sendChatLine(a, 'rude words');
      await _waitFor(
        () => bLog.isNotEmpty && host.chatMessages.isNotEmpty,
        reason: 'the message is posted',
      );
      bVoice.report(chatId: 1, reason: JamReportReason.spam);
      await _waitFor(
        () => bLog.any((l) => l.startsWith('report sent nonce=')),
        reason: 'B\'s report acknowledged',
      );
      final sending = bLog.singleWhere((l) => l.startsWith('> report'));
      final nonce = sending.split('nonce=').last;
      expect(sending, '> report message #1 reason=spam nonce=$nonce');
      expect(bLog, contains('report sent nonce=$nonce'));
      final aId = a.selfPeerId;
      final bId = b.selfPeerId;
      expect(
        hostLog,
        contains('report #1 B ($bId) -> message #1 A ($aId) reason=spam'),
      );

      bVoice.report(peerId: aId, reason: JamReportReason.abuse);
      await _waitFor(
        () => hostLog.contains(
          'report #2 B ($bId) -> person A ($aId) reason=abuse',
        ),
        reason: 'the person report',
      );
      hostVoice.printReports();
      expect(
        hostLog,
        containsAllInOrder([
          'reports: 2 held',
          '  report #1 B ($bId) -> message #1 A ($aId) reason=spam',
          '  report #2 B ($bId) -> person A ($aId) reason=abuse',
        ]),
      );

      bVoice.report(peerId: 'host');
      await _waitFor(
        () => bLog.last == '! report not sent (not_allowed)',
        reason: 'the host cannot be reported',
      );
      // The report burst is 3: the next ones are over the rate.
      for (var i = 0; i < 2; i++) {
        bVoice.report(chatId: 1, reason: JamReportReason.other);
      }
      await _waitFor(
        () => bLog.contains('! report not sent (busy)'),
        reason: 'a burst is refused busy',
      );
      // Nobody but the host, and the reporter's ack, saw any of it.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(acksToA, isEmpty);
      expect(
        aLog.where((l) => l.contains(RegExp(r'^(> |! )?report '))),
        isEmpty,
      );
    });
  });

  test('pacing drift stays bounded over a long run', () async {
    // 100 frames at 4 ms: a run's frames never fall behind by a growing
    // amount (each is scheduled from the run's start, not the previous).
    final at = <int>[];
    final clock = Stopwatch()..start();
    await sendTalk(
      payloads: List.filled(100, Uint8List(324)),
      streamId: 1,
      sessionNowUs: () => 0,
      send: (_) {
        at.add(clock.elapsedMicroseconds);
        return true;
      },
      frameUs: 4000,
    );
    expect(at.last, lessThan(100 * 4000 + 30000));
    expect(at.last, greaterThanOrEqualTo(100 * 4000 - 1000));
    expect(at, hasLength(100));
  });
}
