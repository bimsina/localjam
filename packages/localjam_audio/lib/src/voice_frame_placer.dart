import 'dart:typed_data';

/// A run of contiguous Talk frames to start at [whenSec] (context time):
/// one `AudioBufferSourceNode` on the web.
class VoiceRun {
  VoiceRun(this.whenSec, this.frames);

  final double whenSec;
  final List<Uint8List> frames;

  /// PCM16 samples in the run.
  int get samples => frames.fold(0, (n, f) => n + f.length ~/ 2);
}

/// Places Talk frames for the web voice playout, by the same rules as the
/// Android mixer (VoicePlayoutMixer.kt), in context seconds:
///
///  * a frame within [snapSec] of the end of its stream's previous frame
///    starts exactly there (capture jitter must not open gaps or overlaps);
///  * a frame that would start before `earliestSec` — the first instant
///    the renderer still honours exactly — is shifted there when it is at
///    most [snapSec] late, else dropped whole;
///  * gaps stay silence; streams and overlapping frames sum.
///
/// Contiguous frames of one call come out as one [VoiceRun].
class VoiceFramePlacer {
  VoiceFramePlacer({this.sampleRate = 16000, this.snapSec = 0.002});

  final int sampleRate;
  final double snapSec;

  final Map<int, double> _streamEnd = {};

  int placed = 0;
  int lateDropped = 0;

  /// Frames [pcm] of [streamId] meant to start at [whenSec] (parallel
  /// lists), given that nothing may start before [earliestSec].
  List<VoiceRun> place(
    int streamId,
    List<double> whenSec,
    List<Uint8List> pcm, {
    required double earliestSec,
  }) {
    final order = List<int>.generate(whenSec.length, (i) => i)
      ..sort((a, b) => whenSec[a].compareTo(whenSec[b]));
    final runs = <VoiceRun>[];
    VoiceRun? run;
    var runEnd = 0.0;
    for (final i in order) {
      final frame = pcm[i];
      final samples = frame.length ~/ 2;
      if (samples == 0) continue;
      var when = whenSec[i];
      final end = _streamEnd[streamId];
      if (end != null && end >= earliestSec && (when - end).abs() <= snapSec) {
        when = end;
      }
      if (when < earliestSec) {
        if (earliestSec - when > snapSec) {
          lateDropped++;
          continue;
        }
        when = earliestSec;
      }
      final frameEnd = when + samples / sampleRate;
      if (run != null && when == runEnd) {
        run.frames.add(frame);
      } else {
        run = VoiceRun(when, [frame]);
        runs.add(run);
      }
      runEnd = frameEnd;
      placed++;
      if (end == null || frameEnd > end) _streamEnd[streamId] = frameEnd;
    }
    return runs;
  }

  void stopStream(int streamId) => _streamEnd.remove(streamId);

  void reset() {
    _streamEnd.clear();
    placed = 0;
    lateDropped = 0;
  }

  /// PCM16 little-endian [frames] as float samples in [-1, 1).
  static Float32List toFloat(List<Uint8List> frames) {
    final total = frames.fold(0, (n, f) => n + f.length ~/ 2);
    final out = Float32List(total);
    var o = 0;
    for (final f in frames) {
      final data = ByteData.sublistView(f);
      for (var i = 0; i + 1 < f.length; i += 2) {
        out[o++] = data.getInt16(i, Endian.little) / 32768.0;
      }
    }
    return out;
  }
}
