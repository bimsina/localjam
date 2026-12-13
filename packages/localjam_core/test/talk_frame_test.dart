/// The Talk frame codec and IMA-ADPCM (PROTOCOL.md §6.9, protocol 1.5).
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

Uint8List _hex(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Int16List _pcm(List<int> samples) => Int16List.fromList(samples);

/// Encodes [signal] in blocks of [blockSize] with one encoder and decodes
/// every block on its own.
Int16List _codecRoundTrip(Int16List signal, {int blockSize = 640}) {
  final encoder = ImaAdpcmEncoder();
  final out = Int16List(signal.length);
  for (var at = 0; at + blockSize <= signal.length; at += blockSize) {
    final block = Int16List.sublistView(signal, at, at + blockSize);
    final payload = encoder.encodeBlock(block);
    expect(payload, hasLength(ImaAdpcm.payloadBytes(blockSize)));
    out.setAll(at, ImaAdpcm.decodeBlock(payload, blockSize)!);
  }
  return out;
}

double _snrDb(Int16List a, Int16List b) {
  var signal = 0.0;
  var noise = 0.0;
  for (var i = 0; i < a.length; i++) {
    signal += a[i] * a[i];
    final d = a[i] - b[i];
    noise += d * d;
  }
  return 10 * log(signal / noise) / ln10;
}

TalkFrame _frame({
  int codec = TalkCodec.imaAdpcm,
  int streamId = 7,
  int seq = 3,
  int captureTimeUs = 123456789,
  int sampleRate = 16000,
  int sampleCount = 640,
  Uint8List? payload,
  bool last = false,
}) => TalkFrame(
  codec: codec,
  streamId: streamId,
  seq: seq,
  captureTimeUs: captureTimeUs,
  sampleRate: sampleRate,
  sampleCount: sampleCount,
  payload:
      payload ??
      Uint8List.fromList(
        List.generate(ImaAdpcm.payloadBytes(sampleCount), (i) => i & 0xff),
      ),
  last: last,
);

Uint8List _fixture(String name) =>
    File('test/fixtures/$name').readAsBytesSync();

Int16List _fixturePcm(String name) =>
    Int16List.sublistView(Uint8List.fromList(_fixture(name)));

/// Decodes Apple IMA4 packets (34 bytes: a big-endian header of a 9-bit
/// predictor and a 7-bit step index, then 64 codes, the earlier in the low
/// nibble) through [ImaAdpcm.decodeBlock]. Apple's decoder keeps its
/// running predictor when a header's step index equals its own and the
/// header's predictor is within 127 of it (as ffmpeg's adpcm_ima_qt does),
/// so each packet is re-wrapped as a LocalJam block of 65 samples whose
/// predictor is that starting value: everything after it is the decoder's
/// own arithmetic. [stepIndices] collects every step index a code is
/// decoded at.
List<int> _decodeAppleIma4(Uint8List packets, {Set<int>? stepIndices}) {
  expect(packets.length % 34, 0);
  final decoded = <int>[];
  int? runningPredictor;
  int? runningIndex;
  for (var at = 0; at < packets.length; at += 34) {
    final header = packets[at] << 8 | packets[at + 1];
    var predictor = (header & 0xff80).toSigned(16);
    final index = header & 0x7f;
    if (runningIndex == index &&
        (predictor - runningPredictor!).abs() <= 0x7f) {
      predictor = runningPredictor;
    }
    final codes = packets.sublist(at + 2, at + 34);
    final block = Uint8List(ImaAdpcm.payloadBytes(65))
      ..[0] = predictor & 0xff
      ..[1] = (predictor >> 8) & 0xff
      ..[2] = index
      ..setRange(4, 36, codes);
    final out = ImaAdpcm.decodeBlock(block, 65)!;
    expect(out[0], predictor);
    decoded.addAll(out.sublist(1));
    runningPredictor = out.last;
    var i = index;
    for (final byte in codes) {
      for (final code in [byte & 0x0f, byte >> 4]) {
        stepIndices?.add(i);
        i = (i + ImaAdpcm.indexTable[code]).clamp(0, ImaAdpcm.maxStepIndex);
      }
    }
    runningIndex = i;
  }
  return decoded;
}

/// [bytes] with the header byte at [offset] set to [value].
Uint8List _patched(Uint8List bytes, int offset, int value) =>
    Uint8List.fromList(bytes)..[offset] = value;

void main() {
  group('TalkFrame', () {
    test('a 1.5 frame is 348 bytes, its header exactly as §6.9 lays out', () {
      final frame = _frame(
        streamId: 0x01020304,
        seq: 0x0a0b0c0d,
        captureTimeUs: 0x0000123456789abc,
        last: true,
      );
      final bytes = frame.encode();
      expect(bytes, hasLength(348));
      expect(
        _toHex(bytes.sublist(0, 24)),
        '01' // version
        '01' // codec
        '01' // flags: last
        '18' // headerLength 24
        '04030201' // streamId LE
        '0d0c0b0a' // seq LE
        'bc9a785634120000' // captureTimeUs i64 LE
        '803e' // 16000 LE
        '8002', // 640 LE
      );
      expect(bytes.sublist(24), frame.payload);
      expect(frame.durationUs, 40000);
    });

    test('round-trips, including negative and large capture times', () {
      for (final t in [
        0,
        1,
        -1,
        40000,
        -40000,
        1 << 40,
        -(1 << 40) + 7,
        (1 << 52) + 3,
        0x7fffffff,
        0x80000000,
        0xffffffff,
        0x100000000,
      ]) {
        final frame = _frame(captureTimeUs: t);
        final back = TalkFrame.tryDecode(frame.encode());
        expect(back, frame, reason: '$t');
        expect(back!.captureTimeUs, t);
      }
      for (final last in [false, true]) {
        final frame = _frame(last: last, seq: 0xffffffff, streamId: 0xffffffff);
        final back = TalkFrame.tryDecode(frame.encode())!;
        expect(back.last, last);
        expect(back.seq, 0xffffffff);
        expect(back.streamId, 0xffffffff);
        expect(back, frame);
        expect(back.hashCode, frame.hashCode);
      }
      expect(_frame().withLast(true).last, isTrue);
      expect(_frame().withLast(true), isNot(_frame()));
    });

    test('tryDecode: null for anything malformed', () {
      final good = _frame().encode();
      expect(TalkFrame.tryDecode(good), isNotNull);
      final cases = <String, Uint8List>{
        'empty': Uint8List(0),
        'one byte': Uint8List(1),
        '23 bytes': Uint8List.sublistView(good, 0, 23),
        'header only': Uint8List.sublistView(good, 0, 24),
        'version 0': _patched(good, 0, 0),
        'version 2': _patched(good, 0, 2),
        'headerLength 23': _patched(good, 3, 23),
        'headerLength 0': _patched(good, 3, 0),
        'codec 0': _patched(good, 1, 0),
        'streamId 0': Uint8List.fromList(good)..setRange(4, 8, [0, 0, 0, 0]),
        'sampleRate 0': Uint8List.fromList(good)..setRange(20, 22, [0, 0]),
        'sampleCount 0': Uint8List.fromList(good)..setRange(22, 24, [0, 0]),
        'payload one short': Uint8List.sublistView(good, 0, good.length - 1),
        'payload one long': Uint8List.fromList([...good, 0]),
        'payload for another sampleCount': Uint8List.fromList(good)
          ..setRange(22, 24, [0x40, 0x01]), // 320 samples: 164 bytes
      };
      cases.forEach((name, bytes) {
        expect(TalkFrame.tryDecode(bytes), isNull, reason: name);
      });
      // headerLength past the end of a short frame.
      final short = _frame(
        sampleCount: 1,
        payload: Uint8List(ImaAdpcm.payloadBytes(1)),
      ).encode();
      expect(short, hasLength(28));
      expect(TalkFrame.tryDecode(_patched(short, 3, 29)), isNull);
      expect(TalkFrame.tryDecode(_patched(short, 3, 255)), isNull);
    });

    test('a longer header (a later minor) is skipped', () {
      final frame = _frame();
      final bytes = frame.encode();
      final longer = Uint8List(bytes.length + 4)
        ..setRange(0, 24, bytes)
        ..setRange(24, 28, [0xde, 0xad, 0xbe, 0xef])
        ..setRange(28, bytes.length + 4, bytes.sublist(24));
      longer[3] = 28;
      final back = TalkFrame.tryDecode(longer);
      expect(back, frame);
      expect(back!.payload, frame.payload);
    });

    test('unknown flag bits are ignored; bit 0 is the end flag', () {
      final bytes = _frame().encode();
      expect(TalkFrame.tryDecode(_patched(bytes, 2, 0xfe))!.last, isFalse);
      expect(TalkFrame.tryDecode(_patched(bytes, 2, 0xff))!.last, isTrue);
    });

    test('an unknown codec decodes with its payload as it is', () {
      final opus = _frame(codec: 2, payload: Uint8List.fromList([1, 2, 3]));
      final back = TalkFrame.tryDecode(opus.encode());
      expect(back?.codec, 2);
      expect(back?.payload, [1, 2, 3]);
    });

    test('the decoded payload is a copy', () {
      final bytes = _frame().encode();
      final back = TalkFrame.tryDecode(bytes)!;
      final before = back.payload[0];
      bytes[24] ^= 0xff;
      expect(back.payload[0], before);
    });

    test('encode refuses fields out of range', () {
      for (final bad in [
        () => _frame(codec: 0),
        () => _frame(codec: 256, payload: Uint8List(1)),
        () => _frame(streamId: 0),
        () => _frame(streamId: 0x100000000),
        () => _frame(seq: -1),
        () => _frame(seq: 0x100000000),
        () => _frame(sampleRate: 0),
        () => _frame(sampleRate: 0x10000),
        () => _frame(sampleCount: 0, payload: Uint8List(4)),
        () => _frame(payload: Uint8List(323)),
      ]) {
        expect(() => bad().encode(), throwsArgumentError);
      }
    });
  });

  group('ImaAdpcm tables and sizes', () {
    test('the standard step and index tables', () {
      expect(ImaAdpcm.stepTable, hasLength(89));
      expect(ImaAdpcm.stepTable.first, 7);
      expect(ImaAdpcm.stepTable[16], 34);
      expect(ImaAdpcm.stepTable[44], 494);
      expect(ImaAdpcm.stepTable[88], 32767);
      for (var i = 1; i < 89; i++) {
        expect(ImaAdpcm.stepTable[i], greaterThan(ImaAdpcm.stepTable[i - 1]));
      }
      expect(ImaAdpcm.stepTable.reduce((a, b) => a + b), 360393);
      expect(ImaAdpcm.indexTable, [
        -1, -1, -1, -1, 2, 4, 6, 8, //
        -1, -1, -1, -1, 2, 4, 6, 8,
      ]);
    });

    test('payloadBytes: 4 + sampleCount ~/ 2', () {
      expect(ImaAdpcm.payloadBytes(640), 324);
      expect(ImaAdpcm.payloadBytes(641), 324);
      expect(ImaAdpcm.payloadBytes(1), 4);
      expect(ImaAdpcm.payloadBytes(2), 5);
      expect(ImaAdpcm.payloadBytes(3), 5);
    });
  });

  group('ImaAdpcm bit-exactness', () {
    // Known vector: Apple's IMA4 encoder (`afconvert -d ima4`) and decoder
    // (`afconvert -d LEI16`) on a 640-sample, 16 kHz test signal — a
    // 440 + 2,900 Hz mix, a full-scale square (75 clipped samples after
    // decoding), a 30,000-peak 1 kHz sine and a decaying 150 Hz tone. The
    // decoder's arithmetic must match Apple's bit for bit
    // ([_decodeAppleIma4]).
    test('decodes Apple IMA4 packets exactly as Apple does', () {
      final expected = _fixturePcm('ima4_decoded.pcm');
      expect(expected, hasLength(640));
      final decoded = _decodeAppleIma4(_fixture('ima4_packets.bin'));
      expect(decoded.sublist(0, 640), expected);
      expect(expected.where((s) => s == 32767 || s == -32768), hasLength(75));
    });

    // Every step-table entry: 89 hand-made IMA4 packets, packet k with
    // header step index k and a first code of 7 or 15 (the largest move at
    // that step), then 63 random codes; decoded by Apple (`afconvert -d
    // LEI16`). Together they decode at all 89 step indices.
    test('matches Apple at all 89 step indices', () {
      final packets = _fixture('ima4_steps_packets.bin');
      expect(packets, hasLength(89 * 34));
      final expected = _fixturePcm('ima4_steps_decoded.pcm');
      expect(expected, hasLength(89 * 64));
      final used = <int>{};
      expect(_decodeAppleIma4(packets, stepIndices: used), expected);
      expect(used, hasLength(89));
    });

    // Vectors from an independent implementation of the RIFF IMA-ADPCM
    // reference encoder and decoder (Python, from the IMA/DVI
    // recommendation), in the LocalJam block layout.
    test('encodes a step-and-clip ramp as the reference does', () {
      final pcm = _pcm([
        0, 100, 300, 700, 1500, 3100, 6300, 12700, 25500, //
        32767, 32767, -32768, -32768, 0, 5, -5, 1,
      ]);
      final encoder = ImaAdpcmEncoder();
      final payload = encoder.encodeBlock(pcm);
      expect(_toHex(payload), '000000007777777777bf8480');
      expect(encoder.stepIndex, 85);
      expect(ImaAdpcm.decodeBlock(payload, pcm.length), [
        0, 11, 41, 104, 240, 533, 1164, 2521, 5431, //
        11667, 25039, -3627, -32296, 1222, -2873, 851, -2534,
      ]);

      // The next block starts at the step index the last one ended at.
      final sine = _pcm([
        0, 6364, 9000, 6364, 0, -6364, -9000, -6364, //
        0, 6364, 9000, 6364, 0, -6364, -9000, -6364,
      ]);
      final second = encoder.encodeBlock(sine);
      expect(_toHex(second), '000055008188991102b89a01');
      expect(second[2], 85);
      expect(encoder.stepIndex, 70);
      expect(ImaAdpcm.decodeBlock(second, 16), [
        0, 9232, 6434, 3891, 1579, -4727, -10460, -5249, //
        -512, 6666, 7971, 6785, -765, -5667, -8341, -5910,
      ]);
    });

    test('the decoder clamps to 16 bits', () {
      // Predictor 32000 at step index 88: code 7 adds 61,436 → 32767, then
      // code 8 subtracts 4,095.
      expect(ImaAdpcm.decodeBlock(_hex('007d580087'), 3), [
        32000,
        32767,
        28672,
      ]);
      // Predictor −32000: code 15 subtracts 61,436 → −32768, then code 7
      // adds it back.
      expect(ImaAdpcm.decodeBlock(_hex('008358007f'), 3), [
        -32000,
        -32768,
        28668,
      ]);
    });

    test('full-scale input encodes and decodes without leaving 16 bits', () {
      final square = _pcm([
        for (var i = 0; i < 640; i++) (i ~/ 8).isEven ? 32767 : -32768,
      ]);
      final out = _codecRoundTrip(square);
      expect(out.every((s) => s >= -32768 && s <= 32767), isTrue);
      expect(out.where((s) => s == 32767 || s == -32768), isNotEmpty);
      expect(out[0], 32767);
    });
  });

  group('ImaAdpcm blocks', () {
    test('a 1 kHz sine at 16 kHz comes back with SNR ≥ 20 dB', () {
      final sine = _pcm([
        for (var i = 0; i < 640 * 16; i++)
          (16000 * sin(2 * pi * 1000 * i / 16000)).round(),
      ]);
      final snr = _snrDb(sine, _codecRoundTrip(sine));
      expect(snr, greaterThanOrEqualTo(20));
      // The reference implementation measures 27.4 dB on this signal.
      expect(snr, closeTo(27.41, 0.01));
    });

    test('a speech-like signal comes back with SNR ≥ 15 dB', () {
      // Voiced harmonics on a gliding 120–220 Hz pitch, a syllable-rate
      // envelope, and a little noise: 2 s at 16 kHz.
      final rng = Random(42);
      var phase = 0.0;
      final speech = _pcm([
        for (var i = 0; i < 640 * 50; i++)
          () {
            final t = i / 16000;
            final f0 = 170 + 50 * sin(2 * pi * 0.7 * t);
            phase += 2 * pi * f0 / 16000;
            final envelope = 0.15 + 0.85 * pow(sin(pi * 4 * t).abs(), 2);
            var v = 0.0;
            for (var h = 1; h <= 12; h++) {
              v += sin(h * phase) / h;
            }
            final noise = (rng.nextDouble() - 0.5) * 600;
            return (9000 * envelope * v + noise).round().clamp(-32768, 32767);
          }(),
      ]);
      expect(_snrDb(speech, _codecRoundTrip(speech)), greaterThanOrEqualTo(15));
    });

    test('each block decodes alone; its first sample is exact', () {
      final rng = Random(7);
      final signal = _pcm([
        for (var i = 0; i < 640 * 4; i++)
          (12000 * sin(2 * pi * 300 * i / 16000) + rng.nextInt(2000) - 1000)
              .round(),
      ]);
      final encoder = ImaAdpcmEncoder();
      final payloads = [
        for (var b = 0; b < 4; b++)
          encoder.encodeBlock(
            Int16List.sublistView(signal, b * 640, b * 640 + 640),
          ),
      ];
      // Block 2 on its own, as a receiver that lost blocks 0 and 1 decodes
      // it.
      final alone = ImaAdpcm.decodeBlock(payloads[2], 640)!;
      final original = Int16List.sublistView(signal, 1280, 1920);
      expect(alone[0], original[0]);
      expect(_snrDb(original, alone), greaterThan(20));
      for (var b = 0; b < 4; b++) {
        expect(ImaAdpcm.decodeBlock(payloads[b], 640)![0], signal[b * 640]);
      }
    });

    test('the encoder carries its step index across blocks', () {
      final loud = _pcm([
        for (var i = 0; i < 1280; i++)
          (20000 * sin(2 * pi * 900 * i / 16000)).round(),
      ]);
      final first = Int16List.sublistView(loud, 0, 640);
      final second = Int16List.sublistView(loud, 640, 1280);
      final encoder = ImaAdpcmEncoder();
      expect(encoder.stepIndex, 0);
      final a = encoder.encodeBlock(first);
      expect(a[2], 0);
      final carried = encoder.stepIndex;
      expect(carried, greaterThan(40));
      final b = encoder.encodeBlock(second);
      expect(b[2], carried);
      // A fresh encoder starts the same block at 0 and needs a few samples
      // to catch up: different bytes, and a worse block.
      final fresh = ImaAdpcmEncoder().encodeBlock(second);
      expect(fresh[2], 0);
      expect(fresh, isNot(b));
      expect(
        _snrDb(second, ImaAdpcm.decodeBlock(b, 640)!),
        greaterThan(_snrDb(second, ImaAdpcm.decodeBlock(fresh, 640)!)),
      );
      // reset starts over.
      encoder.reset();
      expect(encoder.stepIndex, 0);
      expect(ImaAdpcmEncoder(stepIndex: 30).stepIndex, 30);
      expect(() => ImaAdpcmEncoder(stepIndex: 89), throwsRangeError);
    });

    test('decodeBlock: null for a wrong length or step index; reserved '
        'byte and pad nibble ignored', () {
      final payload = ImaAdpcmEncoder().encodeBlock(
        _pcm(List.generate(640, (i) => i * 10)),
      );
      expect(ImaAdpcm.decodeBlock(payload, 640), isNotNull);
      expect(ImaAdpcm.decodeBlock(payload, 642), isNull);
      expect(ImaAdpcm.decodeBlock(payload, 638), isNull);
      expect(ImaAdpcm.decodeBlock(payload, 0), isNull);
      expect(ImaAdpcm.decodeBlock(Uint8List(0), 0), isNull);
      expect(
        ImaAdpcm.decodeBlock(Uint8List.sublistView(payload, 0, 323), 640),
        isNull,
      );
      expect(
        ImaAdpcm.decodeBlock(Uint8List.fromList(payload)..[2] = 89, 640),
        isNull,
      );
      final reference = ImaAdpcm.decodeBlock(payload, 640);
      final odd = Uint8List.fromList(payload)
        ..[3] = 0xaa
        ..[323] |= 0xf0;
      expect(ImaAdpcm.decodeBlock(odd, 640), reference);
      // The last byte holds only the 639th code: its high nibble is 0.
      expect(payload[323] >> 4, 0);
    });

    test('a one-sample block is its header alone; empty is refused', () {
      final encoder = ImaAdpcmEncoder(stepIndex: 12);
      final one = encoder.encodeBlock(_pcm([-1234]));
      expect(one, hasLength(4));
      expect(ImaAdpcm.decodeBlock(one, 1), [-1234]);
      expect(one[2], 12);
      expect(() => encoder.encodeBlock(Int16List(0)), throwsArgumentError);
    });

    test('a whole Talk frame: encode, frame, decode', () {
      final pcm = _pcm([
        for (var i = 0; i < 640; i++)
          (8000 * sin(2 * pi * 500 * i / 16000)).round(),
      ]);
      final frame = TalkFrame(
        codec: TalkCodec.imaAdpcm,
        streamId: 1,
        seq: 0,
        captureTimeUs: 5000000,
        sampleRate: 16000,
        sampleCount: 640,
        payload: ImaAdpcmEncoder().encodeBlock(pcm),
      );
      final bytes = frame.encode();
      expect(bytes, hasLength(348));
      final back = TalkFrame.tryDecode(bytes)!;
      final decoded = ImaAdpcm.decodeBlock(back.payload, back.sampleCount)!;
      expect(_snrDb(pcm, decoded), greaterThan(20));
    });
  });
}
