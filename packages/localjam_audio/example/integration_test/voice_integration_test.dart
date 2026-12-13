// On-device checks of the voice layer (Android), with music playing:
//
//   flutter test integration_test/voice_integration_test.dart -d <android>
//
// No microphone is needed: recording and capture read an injected WAV
// (`debugSetVoiceCaptureSource`). Pass a spoken WAV on the device with
// `--dart-define=VOICE_WAV=/data/user/0/<pkg>/files/voice.wav`; without it
// a synthetic chirp is used. The real-mic check runs only when the app holds
// RECORD_AUDIO (`adb shell pm grant <pkg> android.permission.RECORD_AUDIO`);
// otherwise it checks that the refusal is the documented `permission_denied`.
//
// Lines starting with VOICE_MEASURE are the measurements.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:localjam_audio/localjam_audio.dart';

const String injectedWavArg = String.fromEnvironment('VOICE_WAV');

/// A 16-bit PCM WAV of [samples] (interleaved when [channels] > 1).
Uint8List wavBytes(Int16List samples, {required int rate, int channels = 1}) {
  final data = samples.buffer.asUint8List(
    samples.offsetInBytes,
    samples.lengthInBytes,
  );
  final header = ByteData(44)
    ..setUint32(0, 0x52494646)
    ..setUint32(4, 36 + data.length, Endian.little)
    ..setUint32(8, 0x57415645)
    ..setUint32(12, 0x666d7420)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, channels, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * channels * 2, Endian.little)
    ..setUint16(32, channels * 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(36, 0x64617461)
    ..setUint32(40, data.length, Endian.little);
  return Uint8List(44 + data.length)
    ..setAll(0, header.buffer.asUint8List())
    ..setAll(44, data);
}

/// Music: [seconds] of a quiet 220 Hz stereo tone at 44.1 kHz.
Uint8List musicWav(int seconds) {
  const rate = 44100;
  final s = Int16List(rate * seconds * 2);
  for (var i = 0; i < rate * seconds; i++) {
    final v = (3000 * math.sin(2 * math.pi * 220 * i / rate)).round();
    s[2 * i] = v;
    s[2 * i + 1] = v;
  }
  return wavBytes(s, rate: rate, channels: 2);
}

/// A synthetic "voice": 3 s of chirps (300–3000 Hz) with pauses, 22.05 kHz.
Uint8List chirpWav() {
  const rate = 22050;
  final s = Int16List(rate * 3);
  for (var i = 0; i < s.length; i++) {
    final t = i / rate;
    final phase = t % 0.5;
    if (phase > 0.35) continue; // a pause every half second
    final f = 300 + 2700 * phase / 0.35;
    s[i] = (12000 * math.sin(2 * math.pi * f * phase)).round();
  }
  return wavBytes(s, rate: rate);
}

class Stats {
  final List<double> values = [];
  void add(num v) => values.add(v.toDouble());
  double get mean => values.reduce((a, b) => a + b) / values.length;
  double get maxAbs => values.map((v) => v.abs()).reduce(math.max);
  double get min => values.reduce(math.min);
  double get max => values.reduce(math.max);
  @override
  String toString() =>
      'n=${values.length} mean=${mean.toStringAsFixed(1)} '
      'min=${min.toStringAsFixed(1)} max=${max.toStringAsFixed(1)}';
}

void measure(String line) => debugPrint('VOICE_MEASURE $line');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late LocaljamAudio audio;
  late List<LocaljamAudioEvent> events;
  late StreamSubscription<LocaljamAudioEvent> eventSub;
  late String voiceWav;

  /// Kinds that would mean the music was disturbed.
  const disturbing = {
    LocaljamAudioEventKind.interruptionBegan,
    LocaljamAudioEventKind.interruptionEnded,
    LocaljamAudioEventKind.routeChanged,
    LocaljamAudioEventKind.engineRestarted,
    LocaljamAudioEventKind.playbackFinished,
    LocaljamAudioEventKind.playbackError,
  };

  List<LocaljamAudioEvent> musicEvents() =>
      events.where((e) => disturbing.contains(e.kind)).toList();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('localjam_voice_it');
    audio = LocaljamAudio();
    events = [];
    eventSub = audio.events.listen(events.add);
    if (injectedWavArg.isNotEmpty && File(injectedWavArg).existsSync()) {
      voiceWav = injectedWavArg;
    } else {
      voiceWav = '${dir.path}/chirp.wav';
      await File(voiceWav).writeAsBytes(chirpWav());
    }
  });

  tearDown(() async {
    await audio.debugSetVoiceCaptureSource(null);
    await audio.setMusicDucked(false);
    await eventSub.cancel();
    await audio.dispose();
    await dir.delete(recursive: true);
  });

  /// Loads 60 s of music and starts it 300 ms from now at position 0.
  Future<void> startMusic() async {
    final path = '${dir.path}/music.wav';
    await File(path).writeAsBytes(musicWav(60));
    await audio.load(path);
    final now = await audio.nativeNowUs();
    await audio.playAt(nativeTimeUs: now + 300000, positionUs: 0);
    await Future<void>.delayed(const Duration(milliseconds: 800));
  }

  /// Samples the music position every [everyMs] while [body] runs and
  /// checks it advanced on one straight line (rate 1): no pause, no jump,
  /// no re-anchor. Returns the line's worst deviation (ms).
  Future<double> musicStaysOnTheLine(
    String label,
    Future<void> Function() body, {
    int everyMs = 100,
  }) async {
    final samples = <LocaljamPositionSample>[];
    var sampling = true;
    final sampler = () async {
      while (sampling) {
        final s = await audio.positionSample();
        if (s != null) samples.add(s);
        await Future<void>.delayed(Duration(milliseconds: everyMs));
      }
    }();
    await body();
    sampling = false;
    await sampler;
    expect(samples.length, greaterThan(5), reason: '$label: no positions');
    final first = samples.first;
    final deviations = Stats();
    for (final s in samples) {
      final dPos = s.positionUs - first.positionUs;
      final dT = s.nativeTimeUs! - first.nativeTimeUs!;
      deviations.add((dPos - dT) / 1000);
    }
    measure(
      '$label: music position vs native clock over '
      '${(samples.last.nativeTimeUs! - first.nativeTimeUs!) / 1e6} s, '
      'deviation ms $deviations',
    );
    expect(
      deviations.maxAbs,
      lessThan(15),
      reason: '$label: the music position left its line (pause/re-anchor?)',
    );
    return deviations.maxAbs;
  }

  testWidgets('capabilities', (tester) async {
    expect(await audio.canRecordVoice(), isTrue);
    expect(await audio.canPlayVoice(), isTrue);
  });

  testWidgets('records a voice message (injected WAV) while music plays', (
    tester,
  ) async {
    await startMusic();
    await audio.debugSetVoiceCaptureSource(voiceWav);
    final path = '${dir.path}/note.m4a';
    VoiceRecording? rec;
    final started = DateTime.now();
    await musicStaysOnTheLine('recording', () async {
      await audio.startVoiceRecording(path: path);
      await Future<void>.delayed(const Duration(milliseconds: 4000));
      rec = await audio.stopVoiceRecording();
    });
    final wall = DateTime.now().difference(started);
    expect(rec, isNotNull);
    final file = File(rec!.path);
    final head = file.openSync().readSync(12);
    expect(String.fromCharCodes(head.sublist(4, 8)), 'ftyp');
    final probed = await audio.probeDurationUs(rec!.path);
    final levels = events
        .where((e) => e.kind == LocaljamAudioEventKind.voiceRecordingLevel)
        .map((e) => e.level!)
        .toList();
    measure(
      'recording: $rec, probed ${probed}us, '
      '${(rec!.sizeBytes * 8 / (rec!.durationUs / 1e6) / 1000).toStringAsFixed(1)} kb/s, '
      'wall ${wall.inMilliseconds} ms, ${levels.length} level events '
      '(max ${levels.isEmpty ? '-' : levels.reduce(math.max).toStringAsFixed(2)})',
    );
    expect(rec!.durationUs, inInclusiveRange(3700000, 4400000));
    expect(probed, isNotNull);
    expect((probed! - rec!.durationUs).abs(), lessThan(150000));
    expect(rec!.sizeBytes, greaterThan(4000));
    expect(rec!.sizeBytes, lessThan(40000)); // ~32 kb/s: ~16 KB for 4 s
    expect(levels.length, inInclusiveRange(30, 50));
    expect(levels.every((l) => l >= 0 && l <= 1), isTrue);
    expect(levels.reduce(math.max), greaterThan(0.4));
    expect(musicEvents(), isEmpty);
    // The note plays back: as a clip, over the music.
    final clipEnded = Completer<LocaljamAudioEvent>();
    final sub = audio.events.listen((e) {
      if (e.kind == LocaljamAudioEventKind.voiceClipEnded &&
          !clipEnded.isCompleted) {
        clipEnded.complete(e);
      }
    });
    await musicStaysOnTheLine('clip', () async {
      final t0 = DateTime.now();
      await audio.playVoiceClip(clipId: 'note-1', path: rec!.path);
      final ended = await clipEnded.future.timeout(const Duration(seconds: 8));
      final played = DateTime.now().difference(t0);
      measure(
        'clip: ended ${ended.reason} after ${played.inMilliseconds} ms '
        '(recording ${rec!.durationUs ~/ 1000} ms)',
      );
      expect(ended.clipId, 'note-1');
      expect(ended.reason, 'completed');
      expect(
        played.inMilliseconds,
        inInclusiveRange(
          rec!.durationUs ~/ 1000 - 300,
          rec!.durationUs ~/ 1000 + 1500,
        ),
      );
    });
    await sub.cancel();
    expect(
      events.where((e) => e.kind == LocaljamAudioEventKind.voiceClipStarted),
      hasLength(1),
    );
    expect(musicEvents(), isEmpty);
  });

  testWidgets('clips: bytes, replace, stop; short recordings are dropped', (
    tester,
  ) async {
    await startMusic();
    await audio.debugSetVoiceCaptureSource(voiceWav);
    final path = '${dir.path}/note.m4a';
    await audio.startVoiceRecording(path: path);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final rec = (await audio.stopVoiceRecording())!;
    final bytes = await File(rec.path).readAsBytes();
    await musicStaysOnTheLine('clip-controls', () async {
      await audio.playVoiceClip(clipId: 'a', bytes: bytes);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await audio.playVoiceClip(clipId: 'b', path: rec.path);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await audio.stopVoiceClip();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    final ended = events
        .where((e) => e.kind == LocaljamAudioEventKind.voiceClipEnded)
        .map((e) => '${e.clipId}:${e.reason}')
        .toList();
    expect(ended, ['a:replaced', 'b:stopped']);
    // Under 0.5 s: null, and the file is gone.
    final shortPath = '${dir.path}/short.m4a';
    await audio.startVoiceRecording(path: shortPath);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await audio.stopVoiceRecording(), isNull);
    expect(File(shortPath).existsSync(), isFalse);
    // Cancel deletes.
    final cancelPath = '${dir.path}/cancel.m4a';
    await audio.startVoiceRecording(path: cancelPath);
    await Future<void>.delayed(const Duration(milliseconds: 800));
    await audio.cancelVoiceRecording();
    expect(File(cancelPath).existsSync(), isFalse);
    // The limit stops it by itself, and stop still answers it.
    await audio.startVoiceRecording(
      path: '${dir.path}/limit.m4a',
      maxDurationMs: 1000,
    );
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(
      events.where(
        (e) => e.kind == LocaljamAudioEventKind.voiceRecordingLimitReached,
      ),
      hasLength(1),
    );
    final limited = (await audio.stopVoiceRecording())!;
    expect(limited.durationUs, inInclusiveRange(990000, 1010000));
    expect(musicEvents(), isEmpty);
  });

  testWidgets('capture → scheduleVoiceFrames loopback at a fixed delay', (
    tester,
  ) async {
    await startMusic();
    await audio.debugSetVoiceCaptureSource(voiceWav);
    await audio.scheduleVoiceFrames(1, const []); // warm the voice output
    const delayUs = 250000;
    final frames = <VoiceFrame>[];
    final arrival = Stats(); // native now − first-sample time, at delivery
    final spacing = Stats();
    await musicStaysOnTheLine('loopback', () async {
      final done = Completer<void>();
      final sub = audio.startVoiceCapture().listen((f) async {
        final now = await audio.nativeNowUs();
        arrival.add((now - f.nativeTimeUs) / 1000);
        if (frames.isNotEmpty) {
          spacing.add(f.nativeTimeUs - frames.last.nativeTimeUs);
        }
        frames.add(f);
        await audio.scheduleVoiceFrames(1, [
          ScheduledVoiceFrame(
            playAtNativeUs: f.nativeTimeUs + delayUs,
            pcm16: f.pcm16,
          ),
        ]);
      }, onDone: done.complete);
      await Future<void>.delayed(const Duration(milliseconds: 4000));
      await audio.stopVoiceCapture();
      await done.future.timeout(const Duration(seconds: 2));
      await sub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    final stats = await audio.debugVoiceStats();
    measure(
      'capture: ${frames.length} frames, seq ${frames.first.seq}..${frames.last.seq}, '
      'spacing us $spacing, arrival latency ms $arrival, '
      'source ${stats['captureTimeSource']}',
    );
    measure(
      'playout: placed ${stats['playoutPlaced']} late ${stats['playoutLateDropped']} '
      'warmup ${stats['playoutWarmupMs']} ms buffer ${stats['playoutBufferMs']} ms '
      'mapping ${stats['playoutMapping']} errorUs mean ${stats['playoutErrorUsMean']} '
      'meanAbs ${stats['playoutErrorUsMeanAbs']} maxAbs ${stats['playoutErrorUsMaxAbs']} '
      '(n=${stats['playoutErrorSamples']})',
    );
    expect(frames.length, inInclusiveRange(185, 205));
    for (var i = 0; i < frames.length; i++) {
      expect(frames[i].seq, i);
      expect(frames[i].pcm16.length, VoiceFrame.bytesPerFrame);
    }
    expect(spacing.min, greaterThanOrEqualTo(19999));
    expect(spacing.max, lessThanOrEqualTo(20001));
    expect(stats['playoutLateDropped'], 0);
    expect(stats['playoutPlaced'], frames.length);
    expect((stats['playoutErrorUsMaxAbs'] as int?) ?? 0, lessThan(2000));
    expect(musicEvents(), isEmpty);
  });

  testWidgets('late Talk frames are dropped whole; streams mix', (
    tester,
  ) async {
    await startMusic();
    final now = await audio.nativeNowUs();
    final pcm = Uint8List(VoiceFrame.bytesPerFrame);
    await audio.scheduleVoiceFrames(7, [
      // In the past: late.
      ScheduledVoiceFrame(playAtNativeUs: now - 100000, pcm16: pcm),
      // Two streams at the same instant, 400 ms ahead.
      ScheduledVoiceFrame(playAtNativeUs: now + 400000, pcm16: pcm),
    ]);
    await audio.scheduleVoiceFrames(8, [
      ScheduledVoiceFrame(playAtNativeUs: now + 400000, pcm16: pcm),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    final stats = await audio.debugVoiceStats();
    measure('late/mix: $stats');
    expect(stats['playoutLateDropped'], greaterThanOrEqualTo(1));
    expect(stats['playoutPlaced'], greaterThanOrEqualTo(2));
    await audio.stopVoiceStream(7);
    await audio.stopVoiceStream(8);
    expect(musicEvents(), isEmpty);
  });

  testWidgets('setMusicDucked ramps the music volume, never the schedule', (
    tester,
  ) async {
    await startMusic();
    Future<List<(int, double)>> sampleVolume(int forMs) async {
      final out = <(int, double)>[];
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < forMs) {
        final s = await audio.debugVoiceStats();
        out.add((
          sw.elapsedMicroseconds,
          (s['musicVolumeApplied'] as num).toDouble(),
        ));
      }
      return out;
    }

    String describe(List<(int, double)> curve, double target) {
      final reached = curve.firstWhere(
        (p) => (p.$2 - target).abs() < 0.005,
        orElse: () => (-1, -1),
      );
      final mid = curve.firstWhere(
        (p) => p.$1 > 70000,
        orElse: () => curve.last,
      );
      return 'reached $target after ${reached.$1 ~/ 1000} ms; '
          '${curve.length} samples; at ${mid.$1 ~/ 1000} ms ${mid.$2.toStringAsFixed(3)}';
    }

    await musicStaysOnTheLine('duck', everyMs: 50, () async {
      await audio.setMusicDucked(true);
      final down = await sampleVolume(260);
      measure('duck down: ${describe(down, 0.25)}');
      expect(down.last.$2, closeTo(0.25, 0.001));
      expect(
        down.map((p) => p.$2).reduce(math.min),
        greaterThanOrEqualTo(0.249),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await audio.setMusicDucked(false);
      final up = await sampleVolume(260);
      measure('duck up: ${describe(up, 1.0)}');
      expect(up.last.$2, closeTo(1.0, 0.001));
    });
    // A playAt while ducked starts its new track ducked.
    await audio.setMusicDucked(true);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final now = await audio.nativeNowUs();
    await audio.playAt(nativeTimeUs: now + 300000, positionUs: 5000000);
    final s = await audio.debugVoiceStats();
    expect((s['musicVolume'] as num).toDouble(), closeTo(0.25, 0.001));
    expect(musicEvents(), isEmpty);
  });

  testWidgets('real microphone (silent emulator mic) or permission_denied', (
    tester,
  ) async {
    await startMusic();
    await audio.debugSetVoiceCaptureSource(null);
    final frames = <VoiceFrame>[];
    Object? error;
    await musicStaysOnTheLine('mic', () async {
      final done = Completer<void>();
      final sub = audio.startVoiceCapture().listen(
        frames.add,
        onError: (Object e) => error = e,
        onDone: done.complete,
      );
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      await audio.stopVoiceCapture();
      await done.future.timeout(const Duration(seconds: 2));
      await sub.cancel();
    });
    if (error != null) {
      measure('mic: refused: $error');
      expect(error, isA<PlatformException>());
      expect((error! as PlatformException).code, 'permission_denied');
      expect(
        (error! as PlatformException).message,
        contains('android.permission.RECORD_AUDIO'),
      );
      // Recording says the same.
      await expectLater(
        audio.startVoiceRecording(path: '${dir.path}/x.m4a'),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'permission_denied',
          ),
        ),
      );
      return;
    }
    final stats = await audio.debugVoiceStats();
    final spacing = Stats();
    for (var i = 1; i < frames.length; i++) {
      spacing.add(frames[i].nativeTimeUs - frames[i - 1].nativeTimeUs);
    }
    measure(
      'mic: ${frames.length} frames, rate ${stats['micRate']}, '
      'time source ${stats['captureTimeSource']}, spacing us $spacing, '
      'timestamp − readTime us mean ${stats['timestampMinusReadTimeUsMean']} '
      'min ${stats['timestampMinusReadTimeUsMin']} '
      'max ${stats['timestampMinusReadTimeUsMax']} '
      '(n=${stats['timestampSamples']})',
    );
    expect(frames.length, inInclusiveRange(100, 135));
    expect(musicEvents(), isEmpty);
  });
}
