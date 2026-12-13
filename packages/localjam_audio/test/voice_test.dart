import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_audio/localjam_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('localjam_audio');
  final log = <MethodCall>[];

  void mockChannel(Map<String, Object? Function(MethodCall call)> responses) {
    log.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          log.add(call);
          final response = responses[call.method];
          if (response == null) {
            throw MissingPluginException('no ${call.method}');
          }
          return response(call);
        });
  }

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Matcher unsupported() => throwsA(
    isA<PlatformException>().having((e) => e.code, 'code', 'unsupported'),
  );

  group('capabilities', () {
    test('ask the platform', () async {
      mockChannel({'canRecordVoice': (_) => true, 'canPlayVoice': (_) => true});
      final audio = LocaljamAudio();
      expect(await audio.canRecordVoice(), isTrue);
      expect(await audio.canPlayVoice(), isTrue);
    });

    test('are false where the platform has no voice methods', () async {
      mockChannel({});
      final audio = LocaljamAudio();
      expect(await audio.canRecordVoice(), isFalse);
      expect(await audio.canPlayVoice(), isFalse);
      expect(await audio.debugVoiceStats(), isEmpty);
    });
  });

  test('every voice method is `unsupported` where the platform lacks it', () {
    mockChannel({});
    final audio = LocaljamAudio();
    expect(audio.startVoiceRecording(path: '/x.m4a'), unsupported());
    expect(audio.stopVoiceRecording(), unsupported());
    expect(audio.cancelVoiceRecording(), unsupported());
    expect(audio.playVoiceClip(clipId: 'c', path: '/x.m4a'), unsupported());
    expect(audio.stopVoiceClip(), unsupported());
    expect(audio.stopVoiceCapture(), unsupported());
    expect(audio.scheduleVoiceFrames(1, const []), unsupported());
    expect(audio.stopVoiceStream(1), unsupported());
    expect(audio.setMusicDucked(true), unsupported());
    expect(audio.debugSetVoiceCaptureSource(null), unsupported());
  });

  group('recording', () {
    test('start sends the path and limit', () async {
      mockChannel({'startVoiceRecording': (_) => null});
      final audio = LocaljamAudio();
      await audio.startVoiceRecording(path: '/notes/a.m4a');
      await audio.startVoiceRecording(path: '/b.m4a', maxDurationMs: 5000);
      expect(log, [
        isMethodCall(
          'startVoiceRecording',
          arguments: {'path': '/notes/a.m4a', 'maxDurationMs': 120000},
        ),
        isMethodCall(
          'startVoiceRecording',
          arguments: {'path': '/b.m4a', 'maxDurationMs': 5000},
        ),
      ]);
    });

    test('stop decodes the recording; null and malformed are null', () async {
      final answers = <Object?>[
        {'path': '/a.m4a', 'durationUs': 4020000, 'sizeBytes': 20066},
        null,
        {'path': '/a.m4a', 'durationUs': '4020000', 'sizeBytes': 1},
      ];
      mockChannel({'stopVoiceRecording': (_) => answers.removeAt(0)});
      final audio = LocaljamAudio();
      final rec = await audio.stopVoiceRecording();
      expect(rec!.path, '/a.m4a');
      expect(rec.durationUs, 4020000);
      expect(rec.sizeBytes, 20066);
      expect(await audio.stopVoiceRecording(), isNull);
      expect(await audio.stopVoiceRecording(), isNull);
    });

    test('platform errors pass through with their code', () {
      mockChannel({
        'startVoiceRecording': (_) => throw PlatformException(
          code: 'permission_denied',
          message: 'RECORD_AUDIO is not granted',
        ),
      });
      expect(
        LocaljamAudio().startVoiceRecording(path: '/a.m4a'),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'permission_denied',
          ),
        ),
      );
    });
  });

  group('clips', () {
    test('play sends the id with exactly one of path and bytes', () async {
      mockChannel({'playVoiceClip': (_) => null, 'stopVoiceClip': (_) => null});
      final audio = LocaljamAudio();
      final bytes = Uint8List.fromList([1, 2, 3]);
      await audio.playVoiceClip(clipId: 'a', path: '/a.m4a');
      await audio.playVoiceClip(clipId: 'b', bytes: bytes);
      await audio.stopVoiceClip();
      expect(log, [
        isMethodCall(
          'playVoiceClip',
          arguments: {'clipId': 'a', 'path': '/a.m4a'},
        ),
        isMethodCall(
          'playVoiceClip',
          arguments: {'clipId': 'b', 'bytes': bytes},
        ),
        isMethodCall('stopVoiceClip', arguments: null),
      ]);
      expect(() => audio.playVoiceClip(clipId: 'c'), throwsArgumentError);
      expect(
        () => audio.playVoiceClip(clipId: 'c', path: '/a', bytes: bytes),
        throwsArgumentError,
      );
    });
  });

  group('playout and duck', () {
    test('scheduleVoiceFrames sends parallel lists', () async {
      mockChannel({
        'scheduleVoiceFrames': (_) => null,
        'stopVoiceStream': (_) => null,
        'setMusicDucked': (_) => null,
      });
      final audio = LocaljamAudio();
      final a = Uint8List(640);
      final b = Uint8List(640)..[0] = 7;
      await audio.scheduleVoiceFrames(3, [
        ScheduledVoiceFrame(playAtNativeUs: 1000000, pcm16: a),
        ScheduledVoiceFrame(playAtNativeUs: 1020000, pcm16: b),
      ]);
      await audio.scheduleVoiceFrames(3, const []); // warm-up
      await audio.stopVoiceStream(3);
      await audio.setMusicDucked(true);
      await audio.setMusicDucked(false);
      expect(log, [
        isMethodCall(
          'scheduleVoiceFrames',
          arguments: {
            'streamId': 3,
            'playAtUs': [1000000, 1020000],
            'pcm': [a, b],
          },
        ),
        isMethodCall(
          'scheduleVoiceFrames',
          arguments: {'streamId': 3, 'playAtUs': <int>[], 'pcm': <Uint8List>[]},
        ),
        isMethodCall('stopVoiceStream', arguments: {'streamId': 3}),
        isMethodCall('setMusicDucked', arguments: {'ducked': true}),
        isMethodCall('setMusicDucked', arguments: {'ducked': false}),
      ]);
    });

    test('debug source sends the path or null', () async {
      mockChannel({'debugSetVoiceCaptureSource': (_) => null});
      final audio = LocaljamAudio();
      await audio.debugSetVoiceCaptureSource('/v.wav');
      await audio.debugSetVoiceCaptureSource(null);
      expect(log, [
        isMethodCall(
          'debugSetVoiceCaptureSource',
          arguments: {'path': '/v.wav'},
        ),
        isMethodCall('debugSetVoiceCaptureSource', arguments: {'path': null}),
      ]);
    });
  });

  group('capture', () {
    Map<String, Object?> frame(int session, int seq, {int? t}) => {
      'session': session,
      'seq': seq,
      't': t ?? 1000000 + seq * 20000,
      'pcm': Uint8List(640)..[0] = seq,
    };

    test(
      'starts on listen, keeps its own session, ends on the marker',
      () async {
        final raw = StreamController<Object?>.broadcast();
        mockChannel({
          'canRecordVoice': (_) => true,
          'startVoiceCapture': (_) => 5,
        });
        final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
        final stream = audio.startVoiceCapture();
        expect(log, isEmpty); // nothing until listened to
        final frames = <VoiceFrame>[];
        final done = Completer<void>();
        stream.listen(frames.add, onDone: done.complete);
        await pumpEventQueue();
        expect(log.map((c) => c.method), [
          'canRecordVoice',
          'startVoiceCapture',
        ]);
        raw
          ..add(frame(5, 0))
          ..add(frame(4, 0)) // an older session: ignored
          ..add('junk')
          ..add({'session': 5, 'seq': 1}) // malformed: dropped
          ..add(frame(5, 1))
          ..add({'session': 5, 'end': true, 'reason': 'silenced'})
          ..add(frame(5, 2)); // after the end: ignored
        await done.future;
        expect([for (final f in frames) f.seq], [0, 1]);
        expect(frames[1].nativeTimeUs, 1020000);
        expect(frames[1].pcm16[0], 1);
        expect(frames[0].pcm16.length, VoiceFrame.bytesPerFrame);
        // Ended natively: no stop call.
        expect(log.map((c) => c.method), [
          'canRecordVoice',
          'startVoiceCapture',
        ]);
        await raw.close();
      },
    );

    test('frames that beat the session id are kept', () async {
      final raw = StreamController<Object?>.broadcast(sync: true);
      final started = Completer<int>();
      mockChannel({
        'canRecordVoice': (_) => true,
        'startVoiceCapture': (_) => started.future,
      });
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      final frames = <VoiceFrame>[];
      final sub = audio.startVoiceCapture().listen(frames.add);
      await pumpEventQueue();
      raw
        ..add(frame(9, 0))
        ..add(frame(8, 0));
      started.complete(9);
      await pumpEventQueue();
      raw.add(frame(9, 1));
      await pumpEventQueue();
      expect([for (final f in frames) f.seq], [0, 1]);
      await sub.cancel();
      await raw.close();
    });

    test('cancel stops its session natively', () async {
      final raw = StreamController<Object?>.broadcast();
      mockChannel({
        'canRecordVoice': (_) => true,
        'startVoiceCapture': (_) => 2,
        'stopVoiceCapture': (_) => null,
      });
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      final sub = audio.startVoiceCapture().listen((_) {});
      await pumpEventQueue();
      await sub.cancel();
      expect(log, [
        isMethodCall('canRecordVoice', arguments: null),
        isMethodCall('startVoiceCapture', arguments: null),
        isMethodCall('stopVoiceCapture', arguments: {'session': 2}),
      ]);
      await raw.close();
    });

    test('a cancel before the start never leaves the mic open', () async {
      final raw = StreamController<Object?>.broadcast();
      mockChannel({
        'canRecordVoice': (_) => true,
        'startVoiceCapture': (_) => 3,
        'stopVoiceCapture': (_) => null,
      });
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      final sub = audio.startVoiceCapture().listen((_) {});
      // Cancelled while the capability query is still in flight.
      await sub.cancel();
      await pumpEventQueue();
      final methods = log.map((c) => c.method).toList();
      if (methods.contains('startVoiceCapture')) {
        expect(
          log.last,
          isMethodCall('stopVoiceCapture', arguments: {'session': 3}),
        );
      }
      expect(raw.hasListener, isFalse);
      await raw.close();
    });

    test('a cancel while the start is in flight stops that session', () async {
      final raw = StreamController<Object?>.broadcast();
      final started = Completer<int>();
      mockChannel({
        'canRecordVoice': (_) => true,
        'startVoiceCapture': (_) => started.future,
        'stopVoiceCapture': (_) => null,
      });
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      final sub = audio.startVoiceCapture().listen((_) {});
      await pumpEventQueue();
      await sub.cancel();
      started.complete(7);
      await pumpEventQueue();
      expect(
        log.last,
        isMethodCall('stopVoiceCapture', arguments: {'session': 7}),
      );
      await raw.close();
    });

    test('a refused start is an error, then the stream completes', () async {
      final raw = StreamController<Object?>.broadcast();
      mockChannel({
        'canRecordVoice': (_) => true,
        'startVoiceCapture': (_) =>
            throw PlatformException(code: 'busy', message: 'recording'),
      });
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      final errors = <Object>[];
      final done = Completer<void>();
      audio.startVoiceCapture().listen(
        (_) {},
        onError: errors.add,
        onDone: done.complete,
      );
      await done.future;
      expect(errors.single, isA<PlatformException>());
      expect((errors.single as PlatformException).code, 'busy');
      await raw.close();
    });

    test('unsupported platform: error `unsupported`', () async {
      final raw = StreamController<Object?>.broadcast();
      mockChannel({});
      final audio = LocaljamAudio(rawVoiceFrames: raw.stream);
      await expectLater(
        audio.startVoiceCapture(),
        emitsError(
          isA<PlatformException>().having((e) => e.code, 'code', 'unsupported'),
        ),
      );
      await raw.close();
    });
  });

  group('voice events', () {
    Future<LocaljamAudioEvent> decode(Map<String, Object?> raw) async {
      final events = StreamController<Object?>();
      final audio = LocaljamAudio(rawEvents: events.stream);
      final first = audio.events.first;
      events.add(raw);
      final event = await first;
      await events.close();
      return event;
    }

    test('decode clip, level, limit and interruption events', () async {
      final started = await decode({
        'type': 'voiceClipStarted',
        'clipId': 'n1',
      });
      expect(started.kind, LocaljamAudioEventKind.voiceClipStarted);
      expect(started.clipId, 'n1');

      final ended = await decode({
        'type': 'voiceClipEnded',
        'clipId': 'n1',
        'reason': 'completed',
      });
      expect(ended.kind, LocaljamAudioEventKind.voiceClipEnded);
      expect(ended.reason, 'completed');

      final level = await decode({'type': 'voiceRecordingLevel', 'level': 0.5});
      expect(level.level, 0.5);
      final intLevel = await decode({
        'type': 'voiceRecordingLevel',
        'level': 1,
      });
      expect(intLevel.level, 1.0);

      final limit = await decode({'type': 'voiceRecordingLimitReached'});
      expect(limit.kind, LocaljamAudioEventKind.voiceRecordingLimitReached);

      final interrupted = await decode({
        'type': 'voiceCaptureInterrupted',
        'reason': 'call',
        'recording': true,
      });
      expect(interrupted.kind, LocaljamAudioEventKind.voiceCaptureInterrupted);
      expect(interrupted.reason, 'call');
      expect(interrupted.recording, isTrue);
      expect(interrupted.toString(), contains('recording: true'));

      final bare = await decode({'type': 'voiceCaptureInterrupted'});
      expect(bare.recording, isFalse);
      expect(bare.reason, isNull);
    });
  });
}
