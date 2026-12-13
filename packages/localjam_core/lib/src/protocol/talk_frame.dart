/// The binary Talk frame of the `/voice` socket (PROTOCOL.md §6.9,
/// protocol 1.5): a 24-byte little-endian header, then the payload.
///
/// | Offset | Size | Field |
/// |---|---|---|
/// | 0 | 1 | `version` (1) |
/// | 1 | 1 | `codec` ([TalkCodec]) |
/// | 2 | 1 | `flags` (bit 0: the stream's last frame) |
/// | 3 | 1 | `headerLength` (24 in version 1; the payload starts here) |
/// | 4 | 4 | `streamId` u32 |
/// | 8 | 4 | `seq` u32 |
/// | 12 | 8 | `captureTimeUs` i64, session clock |
/// | 20 | 2 | `sampleRate` u16 |
/// | 22 | 2 | `sampleCount` u16 |
library;

import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'ima_adpcm.dart';

/// Talk frame codec ids (§6.9). 0 is invalid; 2–255 are reserved for later
/// minors (Opus is the expected next).
abstract final class TalkCodec {
  /// IMA-ADPCM, mono, four bits a sample, one block per frame ([ImaAdpcm]).
  static const int imaAdpcm = 1;
}

/// One Talk frame (§6.9): a header and its payload.
///
/// [encode] and [tryDecode] are exact inverses for every frame [encode]
/// accepts. The 64-bit [captureTimeUs] is read and written as two 32-bit
/// halves, so the codec behaves the same compiled to JavaScript (where
/// `ByteData.getInt64` is unsupported) for any value within ±2^53.
@immutable
class TalkFrame {
  const TalkFrame({
    required this.codec,
    required this.streamId,
    required this.seq,
    required this.captureTimeUs,
    required this.sampleRate,
    required this.sampleCount,
    required this.payload,
    this.last = false,
  });

  /// The header version this side writes and reads.
  static const int version1 = 1;

  /// The header length of version 1; a later minor may append fields (a
  /// longer header), which a reader skips.
  static const int headerLength = 24;

  /// `flags` bit 0: the stream's last frame (its talker let go).
  static const int flagLast = 0x01;

  /// The payload's codec ([TalkCodec]): 1…255.
  final int codec;

  /// The floor grant's stream id (u32, positive).
  final int streamId;

  /// 0 for a stream's first frame, one more for each after (u32).
  final int seq;

  /// Session-clock µs (§4) at which the frame's first sample was captured.
  final int captureTimeUs;

  /// Hz (u16, positive).
  final int sampleRate;

  /// Samples in the frame, mono (u16, positive).
  final int sampleCount;

  /// The codec's bytes. For [TalkCodec.imaAdpcm] exactly
  /// [ImaAdpcm.payloadBytes] of [sampleCount].
  final Uint8List payload;

  /// Whether this is the stream's last frame (`flags` bit 0).
  final bool last;

  /// The frame's duration in µs: [sampleCount] / [sampleRate], rounded down.
  int get durationUs => sampleCount * 1000000 ~/ sampleRate;

  /// The wire bytes: the 24-byte version-1 header, then [payload]. Throws
  /// [ArgumentError] for a field out of its range (a codec outside 1…255,
  /// a stream id outside 1…2^32−1, a seq outside 0…2^32−1, a sample rate or
  /// count outside 1…65535, an IMA-ADPCM payload of the wrong length).
  Uint8List encode() {
    RangeError.checkValueInInterval(codec, 1, 255, 'codec');
    RangeError.checkValueInInterval(streamId, 1, 0xFFFFFFFF, 'streamId');
    RangeError.checkValueInInterval(seq, 0, 0xFFFFFFFF, 'seq');
    RangeError.checkValueInInterval(sampleRate, 1, 0xFFFF, 'sampleRate');
    RangeError.checkValueInInterval(sampleCount, 1, 0xFFFF, 'sampleCount');
    if (codec == TalkCodec.imaAdpcm &&
        payload.length != ImaAdpcm.payloadBytes(sampleCount)) {
      throw ArgumentError.value(
        payload.length,
        'payload',
        'IMA-ADPCM payload for $sampleCount samples must be '
            '${ImaAdpcm.payloadBytes(sampleCount)} bytes',
      );
    }
    final bytes = Uint8List(headerLength + payload.length);
    final header = ByteData.sublistView(bytes, 0, headerLength);
    header
      ..setUint8(0, version1)
      ..setUint8(1, codec)
      ..setUint8(2, last ? flagLast : 0)
      ..setUint8(3, headerLength)
      ..setUint32(4, streamId, Endian.little)
      ..setUint32(8, seq, Endian.little);
    final low = captureTimeUs % 0x100000000;
    final high = (captureTimeUs - low) ~/ 0x100000000;
    header
      ..setUint32(12, low, Endian.little)
      ..setInt32(16, high, Endian.little)
      ..setUint16(20, sampleRate, Endian.little)
      ..setUint16(22, sampleCount, Endian.little);
    bytes.setRange(headerLength, bytes.length, payload);
    return bytes;
  }

  /// Null for anything malformed, too short, or of a version this side does
  /// not know: fewer than 24 bytes, a `version` other than 1, a
  /// `headerLength` under 24 or past the end, codec 0, stream id 0, a
  /// sample rate or count of 0, or — for [TalkCodec.imaAdpcm] — a payload
  /// that is not [ImaAdpcm.payloadBytes] long. A longer header (a later
  /// minor's) is skipped, and unknown `flags` bits are ignored. A frame of
  /// a codec this side does not know decodes (its payload as it is); the
  /// receiver skips it (§2.1). Never throws. The payload is a copy.
  static TalkFrame? tryDecode(Uint8List bytes) {
    if (bytes.length < headerLength) return null;
    final header = ByteData.sublistView(bytes, 0, headerLength);
    if (header.getUint8(0) != version1) return null;
    final codec = header.getUint8(1);
    final flags = header.getUint8(2);
    final length = header.getUint8(3);
    if (length < headerLength || length > bytes.length) return null;
    if (codec == 0) return null;
    final streamId = header.getUint32(4, Endian.little);
    final seq = header.getUint32(8, Endian.little);
    final low = header.getUint32(12, Endian.little);
    final high = header.getInt32(16, Endian.little);
    final sampleRate = header.getUint16(20, Endian.little);
    final sampleCount = header.getUint16(22, Endian.little);
    if (streamId == 0 || sampleRate == 0 || sampleCount == 0) return null;
    final payloadLength = bytes.length - length;
    if (codec == TalkCodec.imaAdpcm &&
        payloadLength != ImaAdpcm.payloadBytes(sampleCount)) {
      return null;
    }
    return TalkFrame(
      codec: codec,
      streamId: streamId,
      seq: seq,
      captureTimeUs: high * 0x100000000 + low,
      sampleRate: sampleRate,
      sampleCount: sampleCount,
      payload: Uint8List.fromList(Uint8List.sublistView(bytes, length)),
      last: flags & flagLast != 0,
    );
  }

  /// This frame with [last] set (or cleared).
  TalkFrame withLast(bool last) => TalkFrame(
    codec: codec,
    streamId: streamId,
    seq: seq,
    captureTimeUs: captureTimeUs,
    sampleRate: sampleRate,
    sampleCount: sampleCount,
    payload: payload,
    last: last,
  );

  @override
  bool operator ==(Object other) {
    if (other is! TalkFrame ||
        other.codec != codec ||
        other.streamId != streamId ||
        other.seq != seq ||
        other.captureTimeUs != captureTimeUs ||
        other.sampleRate != sampleRate ||
        other.sampleCount != sampleCount ||
        other.last != last ||
        other.payload.length != payload.length) {
      return false;
    }
    for (var i = 0; i < payload.length; i++) {
      if (other.payload[i] != payload[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    codec,
    streamId,
    seq,
    captureTimeUs,
    sampleRate,
    sampleCount,
    last,
    payload.length,
  );

  @override
  String toString() =>
      'TalkFrame(#$streamId seq $seq at ${captureTimeUs}us, codec $codec, '
      '$sampleCount @ ${sampleRate}Hz${last ? ', last' : ''})';
}
