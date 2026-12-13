/// The CLI's Talk (PROTOCOL.md §6.9): turning PCM into 40 ms IMA-ADPCM
/// frames sent in real time on the session clock, and — on the receiving
/// side — following each relayed stream the way a player would (the < 100
/// ms lateness rule, the late fallback), without playing anything, so E2E
/// runs can check the timing and, with `--talk-out`, the audio itself.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:localjam_net/localjam_net.dart';

/// Samples in one 1.5 Talk frame (§6.9): 40 ms at 16 kHz.
const int talkFrameSamples = 640;

/// One frame's duration (µs).
const int talkFrameUs = 40000;

/// A frame that would start less than this long after it arrived is late:
/// a player drops it whole (§6.9; B schedules ≥ ~100 ms ahead).
const int talkLateLeadUs = 100000;

/// The reference late fallback (§6.9): judged over a stream's first frames,
/// engaged at this many late ones, capped at [talkMaxExtraDelayUs].
const int talkFallbackWindow = 10;
const int talkFallbackLate = 3;
const int talkMaxExtraDelayUs = 300000;

/// The most frames of one stream kept for `--talk-out` (two maximum holds);
/// later frames are still counted, not kept.
const int talkMaxKeptFrames = 3000;

/// [pcm] as the payloads of consecutive frames of one stream, encoded by
/// one [ImaAdpcmEncoder] (its step index carries across blocks); the last
/// block is padded with silence to a whole frame (the host relays only
/// whole frames, §6.9).
List<Uint8List> encodeTalkPayloads(Int16List pcm) {
  final encoder = ImaAdpcmEncoder();
  final count = math.max(
    1,
    (pcm.length + talkFrameSamples - 1) ~/ talkFrameSamples,
  );
  return [
    for (var i = 0; i < count; i++)
      encoder.encodeBlock(
        Int16List(talkFrameSamples)..setRange(
          0,
          math.min(talkFrameSamples, pcm.length - i * talkFrameSamples),
          pcm,
          i * talkFrameSamples,
        ),
      ),
  ];
}

/// Why a [sendTalk] run ended.
enum TalkEnd {
  /// Every frame went out, the last flagged.
  finished,

  /// The floor was taken back (the 60 s hold, 3 s idle, a policy change).
  released,

  /// The voice socket would not take a frame.
  socketClosed,

  /// This side stopped (quitting).
  stopped,
}

/// What a [sendTalk] run did.
class TalkSendResult {
  const TalkSendResult(this.framesSent, this.end);

  final int framesSent;
  final TalkEnd end;
}

/// Sends [payloads] as stream [streamId] in real time: frame `i` carries
/// `seq` i and `captureTimeUs` = the session clock at the start plus `i` ×
/// 40 ms (when its first sample was "captured"), and goes out once it has
/// been — 40 ms later, as a microphone's would. The last frame carries the
/// end flag. Stops early when [stopped] or [released] says so (checked
/// before every frame) or when [send] refuses a frame.
Future<TalkSendResult> sendTalk({
  required List<Uint8List> payloads,
  required int streamId,
  required int Function() sessionNowUs,
  required bool Function(TalkFrame frame) send,
  bool Function()? released,
  bool Function()? stopped,
  int frameUs = talkFrameUs,
}) async {
  final clock = Stopwatch()..start();
  final firstCaptureUs = sessionNowUs();
  var sent = 0;
  for (var i = 0; i < payloads.length; i++) {
    final waitUs = (i + 1) * frameUs - clock.elapsedMicroseconds;
    if (waitUs > 0) await Future<void>.delayed(Duration(microseconds: waitUs));
    if (stopped?.call() ?? false) return TalkSendResult(sent, TalkEnd.stopped);
    if (released?.call() ?? false) {
      return TalkSendResult(sent, TalkEnd.released);
    }
    final frame = TalkFrame(
      codec: TalkCodec.imaAdpcm,
      streamId: streamId,
      seq: i,
      captureTimeUs: firstCaptureUs + i * frameUs,
      sampleRate: TalkInfo.defaultSampleRate,
      sampleCount: talkFrameSamples,
      payload: payloads[i],
      last: i == payloads.length - 1,
    );
    if (!send(frame)) return TalkSendResult(sent, TalkEnd.socketClosed);
    sent++;
  }
  return TalkSendResult(sent, TalkEnd.finished);
}

/// One received stream as it ended: what arrived, and when relative to
/// when it plays.
class TalkStreamSummary {
  const TalkStreamSummary({
    required this.streamId,
    required this.peerId,
    required this.name,
    required this.frames,
    required this.late,
    required this.missing,
    required this.duplicates,
    required this.delayUs,
    required this.extraDelayUs,
    required this.firstSeq,
    required this.lastSeq,
    required this.firstCaptureUs,
    required this.lastCaptureUs,
    required this.minLeadUs,
    required this.avgLeadUs,
    required this.maxLeadUs,
    required this.sawLast,
  });

  final int streamId;
  final String peerId;
  final String name;

  /// Distinct frames received.
  final int frames;

  /// Frames that would have started less than [talkLateLeadUs] after they
  /// arrived (a player drops them whole).
  final int late;

  /// Frames of the stream that never arrived (gaps in `seq`, from 0 — or
  /// from the first one seen when the stream was already live at bind).
  final int missing;

  /// Frames received again (a `seq` already seen); not counted in [frames].
  final int duplicates;

  /// `welcome.talk.delayMs`, in µs.
  final int delayUs;

  /// The fixed extra delay the late fallback gave this stream (0 if none).
  final int extraDelayUs;

  /// Where the stream plays: `captureTimeUs` + this.
  int get playoutOffsetUs => delayUs + extraDelayUs;

  final int? firstSeq;
  final int? lastSeq;
  final int? firstCaptureUs;
  final int? lastCaptureUs;

  /// How long before its playout instant each frame arrived (session
  /// clock): null when the clock could not tell.
  final int? minLeadUs;
  final int? avgLeadUs;
  final int? maxLeadUs;

  /// Whether the frame with the end flag arrived.
  final bool sawLast;
}

/// Follows one received stream (§6.9) as a player would — the same
/// lateness rule and the reference late fallback — and keeps its decoded
/// audio when asked.
class TalkStreamTracker {
  TalkStreamTracker({
    required this.streamId,
    required this.peerId,
    required int delayMs,
    this.liveAtBind = false,
    this.keepAudio = false,
  }) : delayUs = delayMs * 1000;

  final int streamId;
  final String peerId;
  final int delayUs;

  /// The stream was live when this side's voice socket was bound
  /// (`voice_ready` listed it): frames before the first seen are not
  /// missing, just before our time.
  final bool liveAtBind;
  final bool keepAudio;

  final Set<int> _seqs = {};
  final Map<int, Int16List> _audio = {};
  int _received = 0;
  int _late = 0;
  int _duplicates = 0;
  int _earlyLate = 0;
  int _worstEarlyLatenessUs = 0;
  int _extraUs = 0;
  int? _minSeq;
  int? _maxSeq;
  int? _firstCaptureUs;
  int? _lastCaptureUs;
  int? _minLeadUs;
  int? _maxLeadUs;
  int _leadSumUs = 0;
  int _leadCount = 0;
  bool _sawLast = false;

  /// The fixed extra delay the late fallback gave this stream so far.
  int get extraDelayUs => _extraUs;

  /// Takes one frame, which arrived at [arrivalSessionUs] on the session
  /// clock (null when this side's clock is not synchronized: then it is
  /// counted, never judged late).
  void add(TalkFrame frame, int? arrivalSessionUs) {
    if (!_seqs.add(frame.seq)) {
      _duplicates++;
      return;
    }
    final index = _received++;
    _minSeq = math.min(_minSeq ?? frame.seq, frame.seq);
    _maxSeq = math.max(_maxSeq ?? frame.seq, frame.seq);
    if (_maxSeq == frame.seq) _lastCaptureUs = frame.captureTimeUs;
    if (_minSeq == frame.seq) _firstCaptureUs = frame.captureTimeUs;
    if (frame.last) _sawLast = true;
    if (arrivalSessionUs != null) {
      final leadUs =
          frame.captureTimeUs + delayUs + _extraUs - arrivalSessionUs;
      _minLeadUs = math.min(_minLeadUs ?? leadUs, leadUs);
      _maxLeadUs = math.max(_maxLeadUs ?? leadUs, leadUs);
      _leadSumUs += leadUs;
      _leadCount++;
      final late = leadUs < talkLateLeadUs;
      if (late) _late++;
      // §6.9's reference fallback: 3 of the first 10 frames late → a fixed
      // extra delay of the worst lateness plus one frame, at most 300 ms;
      // set once, never shrunk within the stream.
      if (_extraUs == 0 && index < talkFallbackWindow && late) {
        _earlyLate++;
        _worstEarlyLatenessUs = math.max(
          _worstEarlyLatenessUs,
          talkLateLeadUs - leadUs,
        );
        if (_earlyLate >= talkFallbackLate) {
          _extraUs = math.min(
            talkMaxExtraDelayUs,
            _worstEarlyLatenessUs + frame.durationUs,
          );
        }
      }
    }
    if (keepAudio &&
        frame.codec == TalkCodec.imaAdpcm &&
        _audio.length < talkMaxKeptFrames) {
      final pcm = ImaAdpcm.decodeBlock(frame.payload, frame.sampleCount);
      if (pcm != null) _audio[frame.seq] = pcm;
    }
  }

  /// The stream as it stands, with [name] for its talker.
  TalkStreamSummary summary({String name = ''}) {
    final base = liveAtBind ? _minSeq : 0;
    final expected = _maxSeq == null ? 0 : _maxSeq! - base! + 1;
    return TalkStreamSummary(
      streamId: streamId,
      peerId: peerId,
      name: name,
      frames: _received,
      late: _late,
      missing: math.max(0, expected - _received),
      duplicates: _duplicates,
      delayUs: delayUs,
      extraDelayUs: _extraUs,
      firstSeq: _minSeq,
      lastSeq: _maxSeq,
      firstCaptureUs: _firstCaptureUs,
      lastCaptureUs: _lastCaptureUs,
      minLeadUs: _minLeadUs,
      avgLeadUs: _leadCount == 0 ? null : _leadSumUs ~/ _leadCount,
      maxLeadUs: _maxLeadUs,
      sawLast: _sawLast,
    );
  }

  /// The decoded stream, frame `seq` at sample `(seq − first) × 640`, a
  /// missing frame as silence; null unless [keepAudio] and a frame was
  /// kept. Starts at seq 0, or at the first seen when [liveAtBind].
  Int16List? decodedPcm() {
    if (_audio.isEmpty) return null;
    final base = liveAtBind ? _audio.keys.reduce(math.min) : 0;
    final top = _audio.keys.reduce(math.max);
    final frameSamples = _audio.values.first.length;
    final out = Int16List((top - base + 1) * frameSamples);
    _audio.forEach((seq, pcm) {
      out.setRange(
        (seq - base) * frameSamples,
        (seq - base) * frameSamples + math.min(pcm.length, frameSamples),
        pcm,
      );
    });
    return out;
  }
}

/// Every Talk stream this side receives (§6.9), from the voice socket (a
/// guest) or the host's relay: one [TalkStreamTracker] per streamId,
/// ended by its end-flag frame, by its talker leaving the floor (after
/// [endGrace], since the floor and the voice travel on different sockets),
/// or by [idleEnd] without a frame. Each end goes to [onEnded] exactly once.
class TalkListener {
  TalkListener({
    required this.delayMs,
    required this.onEnded,
    this.keepAudio = false,
    this.endGrace = const Duration(milliseconds: 750),
    this.idleEnd = const Duration(seconds: 4),
  });

  /// The playout delay in force (`welcome.talk.delayMs`).
  int Function() delayMs;

  final void Function(TalkStreamTracker stream) onEnded;
  final bool keepAudio;
  final Duration endGrace;
  final Duration idleEnd;

  final Map<int, TalkStreamTracker> _open = {};
  final Map<int, Timer> _timers = {};
  final Set<int> _ended = {};
  final Set<int> _liveAtBind = {};
  bool _closed = false;

  /// The streams being received now.
  Iterable<TalkStreamTracker> get open => _open.values;

  /// The streams a just-bound voice socket's `voice_ready` listed: already
  /// live, so their earlier frames are not missing.
  void markLive(Iterable<Talker> streams) {
    for (final s in streams) {
      if (!_open.containsKey(s.streamId)) _liveAtBind.add(s.streamId);
    }
  }

  /// One relayed frame of [peerId]'s stream.
  void onFrame(String peerId, TalkFrame frame, int? arrivalSessionUs) {
    if (_closed || _ended.contains(frame.streamId)) return;
    final stream = _open.putIfAbsent(
      frame.streamId,
      () => TalkStreamTracker(
        streamId: frame.streamId,
        peerId: peerId,
        delayMs: delayMs(),
        liveAtBind: _liveAtBind.remove(frame.streamId),
        keepAudio: keepAudio,
      ),
    );
    stream.add(frame, arrivalSessionUs);
    if (frame.last) {
      _end(frame.streamId);
    } else {
      _arm(frame.streamId, idleEnd);
    }
  }

  /// The floor as broadcast: a stream no longer on it ends after
  /// [endGrace] (its last frames may still be on their way).
  void onFloor(List<Talker> talkers) {
    final onFloor = {for (final t in talkers) t.streamId};
    for (final id in _open.keys.toList()) {
      if (!onFloor.contains(id)) _arm(id, endGrace);
    }
  }

  /// Ends every open stream now (quitting).
  void endAll() {
    for (final id in _open.keys.toList()) {
      _end(id);
    }
  }

  /// Ends every open stream and takes nothing more.
  void close() {
    endAll();
    _closed = true;
  }

  void _arm(int streamId, Duration after) {
    _timers.remove(streamId)?.cancel();
    _timers[streamId] = Timer(after, () => _end(streamId));
  }

  void _end(int streamId) {
    _timers.remove(streamId)?.cancel();
    final stream = _open.remove(streamId);
    if (stream == null) return;
    _ended.add(streamId);
    onEnded(stream);
  }
}

/// Signal-to-noise ratio (dB) of [decoded] against [reference], over their
/// common length — how `--talk-out` audio is judged against its source.
/// Infinite for an exact match.
double snrDb(Int16List reference, Int16List decoded) {
  final n = math.min(reference.length, decoded.length);
  var signal = 0.0;
  var noise = 0.0;
  for (var i = 0; i < n; i++) {
    final s = reference[i].toDouble();
    final e = s - decoded[i];
    signal += s * s;
    noise += e * e;
  }
  if (noise == 0) return double.infinity;
  return 10 * math.log(signal / noise) / math.ln10;
}
