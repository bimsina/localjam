/// IMA/DVI ADPCM for Talk frames (PROTOCOL.md §6.9, codec 1): pure Dart,
/// mono, four bits a sample.
///
/// The coding is IMA ADPCM as in RIFF WAVE format 0x11 — its step table,
/// index table, encoder and decoder. The block layout is LocalJam's: an i16
/// predictor (the block's first sample, as PCM), a u8 step index (0–88), a
/// reserved u8 (0), then the block's other `sampleCount − 1` samples as
/// 4-bit codes, two to a byte, the earlier in the low nibble, the last byte
/// padded with 0 — `4 + sampleCount ~/ 2` bytes. Every block decodes on its
/// own; only the step index carries from one block to the next on the
/// encoder's side.
library;

import 'dart:typed_data';

/// The IMA ADPCM tables and the block decoder (§6.9).
abstract final class ImaAdpcm {
  /// The 89 quantizer step sizes.
  static const List<int> stepTable = [
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, //
    34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, //
    157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, //
    598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, //
    1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, //
    5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, //
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
  ];

  /// How each 4-bit code moves the step index (the sign bit, 8, aside).
  static const List<int> indexTable = [
    -1, -1, -1, -1, 2, 4, 6, 8, //
    -1, -1, -1, -1, 2, 4, 6, 8,
  ];

  /// The largest step index.
  static const int maxStepIndex = 88;

  /// The bytes of the block header: predictor, step index, reserved.
  static const int headerBytes = 4;

  /// The payload bytes of a block of [sampleCount] samples:
  /// `4 + sampleCount ~/ 2` (324 for the 640 samples of a 1.5 frame).
  static int payloadBytes(int sampleCount) => headerBytes + sampleCount ~/ 2;

  /// Decodes one block of [sampleCount] samples. Null when [payload] is
  /// not [payloadBytes] long, [sampleCount] is not positive, or the step
  /// index is past [maxStepIndex]; the reserved byte and the last pad
  /// nibble are ignored. Never throws.
  static Int16List? decodeBlock(Uint8List payload, int sampleCount) {
    if (sampleCount <= 0 || payload.length != payloadBytes(sampleCount)) {
      return null;
    }
    var index = payload[2];
    if (index > maxStepIndex) return null;
    var predictor = (payload[0] | payload[1] << 8).toSigned(16);
    final out = Int16List(sampleCount);
    out[0] = predictor;
    for (var i = 1; i < sampleCount; i++) {
      final byte = payload[headerBytes + ((i - 1) >> 1)];
      final code = (i - 1).isEven ? byte & 0x0f : byte >> 4;
      predictor = _step(predictor, index, code);
      index = _nextIndex(index, code);
      out[i] = predictor;
    }
    return out;
  }

  /// The sample [code] decodes to from [predictor] at step index [index]:
  /// the reference decoder's arithmetic, clamped to 16 bits.
  static int _step(int predictor, int index, int code) {
    final step = stepTable[index];
    var diff = step >> 3;
    if (code & 4 != 0) diff += step;
    if (code & 2 != 0) diff += step >> 1;
    if (code & 1 != 0) diff += step >> 2;
    final next = code & 8 != 0 ? predictor - diff : predictor + diff;
    return next < -32768 ? -32768 : (next > 32767 ? 32767 : next);
  }

  static int _nextIndex(int index, int code) {
    final next = index + indexTable[code];
    return next < 0 ? 0 : (next > maxStepIndex ? maxStepIndex : next);
  }
}

/// The IMA ADPCM encoder of one Talk stream (§6.9): stateful across the
/// blocks of that stream — the step index one block ends at is the next
/// block's start. Each block's predictor is its own first sample, so every
/// block still decodes alone. One encoder per stream; not for sharing.
class ImaAdpcmEncoder {
  /// An encoder starting at step index [stepIndex] (0 by default).
  ImaAdpcmEncoder({int stepIndex = 0})
    : _index = RangeError.checkValueInInterval(
        stepIndex,
        0,
        ImaAdpcm.maxStepIndex,
        'stepIndex',
      );

  int _index;

  /// The step index the next block starts at.
  int get stepIndex => _index;

  /// Encodes [pcm] — one block, `pcm.length` samples (the frame's
  /// `sampleCount`, at least 1) — and returns its payload,
  /// [ImaAdpcm.payloadBytes] long. Each code is the reference encoder's
  /// (RIFF IMA ADPCM), and its reconstruction is exactly what
  /// [ImaAdpcm.decodeBlock] computes.
  Uint8List encodeBlock(Int16List pcm) {
    if (pcm.isEmpty) {
      throw ArgumentError.value(pcm.length, 'pcm', 'an empty block');
    }
    final out = Uint8List(ImaAdpcm.payloadBytes(pcm.length));
    var predictor = pcm[0];
    var index = _index;
    out
      ..[0] = predictor & 0xff
      ..[1] = (predictor >> 8) & 0xff
      ..[2] = index
      ..[3] = 0;
    for (var i = 1; i < pcm.length; i++) {
      final step = ImaAdpcm.stepTable[index];
      var diff = pcm[i] - predictor;
      var code = 0;
      if (diff < 0) {
        code = 8;
        diff = -diff;
      }
      var threshold = step;
      if (diff >= threshold) {
        code |= 4;
        diff -= threshold;
      }
      threshold >>= 1;
      if (diff >= threshold) {
        code |= 2;
        diff -= threshold;
      }
      threshold >>= 1;
      if (diff >= threshold) code |= 1;
      predictor = ImaAdpcm._step(predictor, index, code);
      index = ImaAdpcm._nextIndex(index, code);
      final at = ImaAdpcm.headerBytes + ((i - 1) >> 1);
      out[at] |= (i - 1).isEven ? code : code << 4;
    }
    _index = index;
    return out;
  }

  /// Starts over at step index [stepIndex] (a new stream).
  void reset({int stepIndex = 0}) {
    _index = RangeError.checkValueInInterval(
      stepIndex,
      0,
      ImaAdpcm.maxStepIndex,
      'stepIndex',
    );
  }
}
