import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_audio/src/voice_frame_placer.dart';

Uint8List frame([int value = 0, int samples = 320]) {
  final b = ByteData(samples * 2);
  for (var i = 0; i < samples; i++) {
    b.setInt16(2 * i, value, Endian.little);
  }
  return b.buffer.asUint8List();
}

void main() {
  test('frames on time start exactly at their time', () {
    final p = VoiceFramePlacer();
    final runs = p.place(1, [1.0], [frame()], earliestSec: 0.5);
    expect(runs.single.whenSec, 1.0);
    expect(runs.single.samples, 320);
    expect(p.placed, 1);
  });

  test('jittered frames of a stream join seamlessly into one run', () {
    final p = VoiceFramePlacer();
    final runs = p.place(
      1,
      [1.0, 1.0215, 1.0385],
      [frame(), frame(), frame()],
      earliestSec: 0.5,
    );
    expect(runs, hasLength(1));
    expect(runs.single.whenSec, 1.0);
    expect(runs.single.frames, hasLength(3));
    // A later call snaps to the stream's end too, as its own run.
    final next = p.place(1, [1.0590], [frame()], earliestSec: 0.5);
    expect(next.single.whenSec, closeTo(1.06, 1e-9));
  });

  test('a gap beyond the snap stays silence: a new run', () {
    final p = VoiceFramePlacer();
    final runs = p.place(1, [1.0, 1.1], [frame(), frame()], earliestSec: 0.5);
    expect([for (final r in runs) r.whenSec], [1.0, 1.1]);
  });

  test('late frames are dropped whole; hair-late ones shifted', () {
    final p = VoiceFramePlacer();
    final runs = p.place(
      1,
      [0.9, 0.999, 1.02],
      [frame(1), frame(2), frame(3)],
      earliestSec: 1.0,
    );
    expect(p.lateDropped, 1);
    expect(runs.first.whenSec, 1.0);
    expect(runs.first.frames.first[0], 2);
    expect(p.placed, 2);
  });

  test('a stale stream end in the past does not pull frames back', () {
    final p = VoiceFramePlacer()..place(1, [1.0], [frame()], earliestSec: 0.5);
    // Much later, the old end (1.02) is before earliest: no snap to it.
    final runs = p.place(1, [5.0], [frame()], earliestSec: 4.9);
    expect(runs.single.whenSec, 5.0);
  });

  test('out-of-order frames are sorted; streams are independent', () {
    final p = VoiceFramePlacer();
    final runs = p.place(
      1,
      [1.02, 1.0],
      [frame(2), frame(1)],
      earliestSec: 0.5,
    );
    expect(runs.single.frames.map((f) => f[0]), [1, 2]);
    final other = p.place(2, [1.0], [frame()], earliestSec: 0.5);
    expect(other.single.whenSec, 1.0);
  });

  test('stopStream forgets the end; reset zeroes counters', () {
    final p = VoiceFramePlacer()..place(1, [1.0], [frame()], earliestSec: 0.5);
    p.stopStream(1);
    final runs = p.place(1, [1.0215], [frame()], earliestSec: 0.5);
    expect(runs.single.whenSec, 1.0215);
    p.reset();
    expect(p.placed, 0);
    expect(p.lateDropped, 0);
  });

  test('toFloat converts PCM16 little-endian', () {
    final f = VoiceFramePlacer.toFloat([frame(16384, 2), frame(-32768, 1)]);
    expect(f, [0.5, 0.5, -1.0]);
  });
}
