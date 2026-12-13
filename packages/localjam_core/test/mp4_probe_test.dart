/// The MP4 probe a host runs on a voice-message upload (PROTOCOL.md §6.8,
/// protocol 1.5).
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

// --- A tiny MP4 writer ------------------------------------------------------

List<int> _u32(int v) => [
  v >> 24 & 0xff,
  v >> 16 & 0xff,
  v >> 8 & 0xff,
  v & 0xff,
];

List<int> _u64(int v) => [..._u32(v ~/ 0x100000000), ..._u32(v % 0x100000000)];

List<int> _box(String type, [List<int> payload = const []]) => [
  ..._u32(8 + payload.length),
  ...type.codeUnits,
  ...payload,
];

/// A box with a 64-bit size field ([size] overrides the true size).
List<int> _box64(String type, List<int> payload, {int? size}) => [
  ..._u32(1),
  ...type.codeUnits,
  ..._u64(size ?? 16 + payload.length),
  ...payload,
];

List<int> _full(String type, int version, List<int> payload) =>
    _box(type, [version, 0, 0, 0, ...payload]);

List<int> _ftyp() =>
    _box('ftyp', [...'M4A '.codeUnits, ..._u32(0), ...'isomM4A '.codeUnits]);

List<int> _mvhd(int timescale, int duration) => _full('mvhd', 0, [
  ..._u32(0), // creation
  ..._u32(0), // modification
  ..._u32(timescale),
  ..._u32(duration),
  ...List.filled(80, 0),
]);

List<int> _mdhd(int timescale, int duration, {int version = 0}) => version == 0
    ? _full('mdhd', 0, [
        ..._u32(0),
        ..._u32(0),
        ..._u32(timescale),
        ..._u32(duration),
        0x55, 0xc4, 0, 0, //
      ])
    : _full('mdhd', 1, [
        ..._u64(0),
        ..._u64(0),
        ..._u32(timescale),
        ..._u64(duration),
        0x55, 0xc4, 0, 0, //
      ]);

List<int> _hdlr(String handler) => _full('hdlr', 0, [
  ..._u32(0),
  ...handler.codeUnits,
  ...List.filled(12, 0),
  0,
]);

List<int> _stsd(List<String> entries) => _full('stsd', 0, [
  ..._u32(entries.length),
  for (final e in entries) ..._box(e, List.filled(28, 0)),
]);

List<int> _trak({
  required String handler,
  List<String> entries = const ['mp4a'],
  int timescale = 24000,
  int duration = 24000 * 3,
  int mdhdVersion = 0,
  List<int> minfExtra = const [],
}) => _box('trak', [
  ..._full('tkhd', 0, List.filled(80, 0)),
  ..._box('mdia', [
    ..._mdhd(timescale, duration, version: mdhdVersion),
    ..._hdlr(handler),
    ..._box('minf', [
      ...minfExtra,
      ..._box('stbl', [..._stsd(entries), ..._full('stts', 0, _u32(0))]),
    ]),
  ]),
]);

Uint8List _file(List<List<int>> boxes) =>
    Uint8List.fromList([for (final b in boxes) ...b]);

/// ftyp, moov (mvhd + [traks]), mdat.
Uint8List _m4a({
  List<List<int>> traks = const [],
  int movieTimescale = 1000,
  int movieDuration = 5000,
}) => _file([
  _ftyp(),
  _box('moov', [
    ..._mvhd(movieTimescale, movieDuration),
    for (final t in traks) ...t,
  ]),
  _box('mdat', List.filled(64, 0xaa)),
]);

Uint8List _audioOnly() => _m4a(traks: [_trak(handler: 'soun')]);

void main() {
  group('real files', () {
    test('an AAC M4A from afconvert: its mdhd duration', () {
      // 15,800 samples of synthetic speech-like audio at 22,050 Hz
      // (test-media/voice/synth.py), then `afconvert -f m4af -d aac -b 32000
      // x.wav x.m4a`: mono, mdhd 18,432 / 22,050 s (2,112 priming and 520
      // remainder frames included, as the container says).
      final bytes = File('test/fixtures/hello.m4a').readAsBytesSync();
      final info = Mp4AudioProbe.probe(bytes);
      expect(info, isNotNull);
      expect(info!.hasAacTrack, isTrue);
      expect(info.hasVideoTrack, isFalse);
      expect(info.durationUs, closeTo(835918, 1000));
      expect(info.durationUs, 835918);
    });

    final track1 = File('../../test-media/track1.m4a');
    test(
      'test-media/track1.m4a: 941,056 / 22,050 s',
      () {
        final info = Mp4AudioProbe.probe(track1.readAsBytesSync());
        expect(info?.hasAacTrack, isTrue);
        expect(info?.hasVideoTrack, isFalse);
        expect(info!.durationUs, closeTo(42678277, 1000));
      },
      skip: track1.existsSync()
          ? false
          : 'test-media/ is local device-testing material (gitignored)',
    );

    test('every truncation of the real file is refused', () {
      final bytes = File('test/fixtures/hello.m4a').readAsBytesSync();
      for (var cut = 0; cut < bytes.length; cut += 37) {
        expect(
          Mp4AudioProbe.probe(Uint8List.sublistView(bytes, 0, cut)),
          isNull,
          reason: 'cut at $cut',
        );
      }
      expect(
        Mp4AudioProbe.probe(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        isNull,
      );
    });
  });

  group('tracks and durations', () {
    test('an audio-only AAC file: the sound track mdhd wins over mvhd', () {
      final info = Mp4AudioProbe.probe(
        _m4a(
          traks: [_trak(handler: 'soun', timescale: 24000, duration: 300000)],
          movieDuration: 99000,
        ),
      );
      expect(
        info,
        const Mp4AudioInfo(
          durationUs: 12500000,
          hasAacTrack: true,
          hasVideoTrack: false,
        ),
      );
    });

    test('a 64-bit (version 1) mdhd', () {
      final info = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _trak(
              handler: 'soun',
              timescale: 48000,
              duration: 48000 * 90 + 24,
              mdhdVersion: 1,
            ),
          ],
        ),
      );
      expect(info?.durationUs, 90000500);
    });

    test('rounds to the nearest µs', () {
      int? duration(int timescale, int d) => Mp4AudioProbe.probe(
        _m4a(
          traks: [_trak(handler: 'soun', timescale: timescale, duration: d)],
        ),
      )?.durationUs;
      expect(duration(3, 1), 333333);
      expect(duration(3, 2), 666667);
      expect(duration(22050, 18432), 835918);
    });

    test('no AAC track: mvhd duration, hasAacTrack false', () {
      final info = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _trak(handler: 'soun', entries: ['alac']),
          ],
          movieTimescale: 600,
          movieDuration: 1500,
        ),
      );
      expect(info?.hasAacTrack, isFalse);
      expect(info?.durationUs, 2500000);
      final none = Mp4AudioProbe.probe(_m4a(movieDuration: 2000));
      expect(none?.hasAacTrack, isFalse);
      expect(none?.durationUs, 2000000);
    });

    test('mdhd with a zero timescale or an unknown duration falls back to '
        'mvhd; neither saying gives 0', () {
      expect(
        Mp4AudioProbe.probe(
          _m4a(
            traks: [_trak(handler: 'soun', timescale: 0)],
            movieDuration: 7000,
          ),
        )?.durationUs,
        7000000,
      );
      expect(
        Mp4AudioProbe.probe(
          _m4a(
            traks: [_trak(handler: 'soun', duration: 0xFFFFFFFF)],
            movieDuration: 7000,
          ),
        )?.durationUs,
        7000000,
      );
      final unknown = Mp4AudioProbe.probe(
        _m4a(
          traks: [_trak(handler: 'soun', duration: 0xFFFFFFFF)],
          movieTimescale: 0,
        ),
      );
      expect(unknown?.durationUs, 0);
      expect(unknown?.hasAacTrack, isTrue);
    });

    test('an absurd 64-bit duration reads as very long, never negative', () {
      final info = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _trak(
              handler: 'soun',
              timescale: 1,
              duration: 0x7fffffffffffffff,
              mdhdVersion: 1,
            ),
          ],
        ),
      );
      expect(info!.durationUs, greaterThan(121000000));
    });

    test('a video track is found, alone or beside audio', () {
      final video = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _trak(handler: 'vide', entries: ['avc1']),
          ],
        ),
      );
      expect(video?.hasVideoTrack, isTrue);
      expect(video?.hasAacTrack, isFalse);
      final both = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _trak(
              handler: 'vide',
              entries: ['avc1'],
              timescale: 90000,
              duration: 90000,
            ),
            _trak(handler: 'soun', timescale: 44100, duration: 44100 * 2),
          ],
        ),
      );
      expect(both?.hasVideoTrack, isTrue);
      expect(both?.hasAacTrack, isTrue);
      expect(both?.durationUs, 2000000);
    });

    test('an mp4a entry under a non-sound handler is no AAC track', () {
      final info = Mp4AudioProbe.probe(_m4a(traks: [_trak(handler: 'vide')]));
      expect(info?.hasAacTrack, isFalse);
      expect(info?.hasVideoTrack, isTrue);
    });

    test(
      "QuickTime's data handler in minf does not hide the media handler",
      () {
        final info = Mp4AudioProbe.probe(
          _m4a(
            traks: [
              _trak(
                handler: 'soun',
                minfExtra: _full('hdlr', 0, [
                  ...'dhlr'.codeUnits,
                  ...'alis'.codeUnits,
                  ...List.filled(12, 0),
                ]),
              ),
            ],
          ),
        );
        expect(info?.hasAacTrack, isTrue);
      },
    );

    test('moov after mdat (no fast start) and a second moov ignored', () {
      final late = _file([
        _ftyp(),
        _box('free'),
        _box('mdat', List.filled(100, 1)),
        _box('moov', [
          ..._mvhd(1000, 1000),
          ..._trak(handler: 'soun', timescale: 10, duration: 40),
        ]),
        _box('moov', [..._mvhd(1000, 9000), ..._trak(handler: 'vide')]),
      ]);
      final info = Mp4AudioProbe.probe(late);
      expect(info?.durationUs, 4000000);
      expect(info?.hasVideoTrack, isFalse);
    });

    test('64-bit and to-end box sizes are honoured', () {
      final big = _file([
        _ftyp(),
        _box64('moov', [
          ..._mvhd(1000, 1000),
          ..._trak(handler: 'soun', timescale: 10, duration: 20),
        ]),
        _box64('mdat', List.filled(32, 0)),
      ]);
      expect(Mp4AudioProbe.probe(big)?.durationUs, 2000000);
      // mdat with size 0 runs to the end of the file.
      final toEnd = _file([
        _ftyp(),
        _box('moov', [
          ..._mvhd(1000, 1000),
          ..._trak(handler: 'soun', timescale: 10, duration: 20),
        ]),
        [..._u32(0), ...'mdat'.codeUnits, ...List.filled(50, 0)],
      ]);
      expect(Mp4AudioProbe.probe(toEnd)?.hasAacTrack, isTrue);
      // moov itself to-end, last in the file.
      final moovToEnd = _file([
        _ftyp(),
        [
          ..._u32(0),
          ...'moov'.codeUnits,
          ..._mvhd(1000, 3000),
          ..._trak(handler: 'soun', timescale: 1, duration: 3),
        ],
      ]);
      expect(Mp4AudioProbe.probe(moovToEnd)?.durationUs, 3000000);
    });

    test('8 levels of boxes are walked', () {
      // moov > trak > mdia > minf > stbl > trak > mdia > minf: the 8th box
      // is an (empty) container.
      List<int> nest(List<String> types) =>
          types.isEmpty ? const [] : _box(types.first, nest(types.sublist(1)));
      final eight = _file([
        _ftyp(),
        nest(['moov', 'trak', 'mdia', 'minf', 'stbl', 'trak', 'mdia', 'minf']),
      ]);
      expect(Mp4AudioProbe.probe(eight), isNotNull);
    });
  });

  group('refusals (null, never a throw)', () {
    test('the first box must be ftyp', () {
      final audio = _audioOnly();
      final moovFirst = _file([audio.sublist(_ftyp().length)]);
      expect(Mp4AudioProbe.probe(moovFirst), isNull);
      expect(Mp4AudioProbe.probe(_file([_box('free'), audio])), isNull);
      // An ftyp too short to hold its brand.
      expect(
        Mp4AudioProbe.probe(
          _file([
            _box('ftyp', [1, 2, 3]),
            audio.sublist(_ftyp().length),
          ]),
        ),
        isNull,
      );
    });

    test('empty, tiny, and not MP4 at all', () {
      expect(Mp4AudioProbe.probe(Uint8List(0)), isNull);
      expect(Mp4AudioProbe.probe(Uint8List(7)), isNull);
      expect(Mp4AudioProbe.probe(Uint8List(64)), isNull);
      // An MP3: an ID3v2 tag, then frame sync.
      final mp3 = Uint8List.fromList([
        ...'ID3'.codeUnits, 3, 0, 0, 0, 0, 0, 10, //
        ...List.filled(10, 0),
        0xff, 0xfb, 0x90, 0x64, ...List.filled(400, 0x55),
      ]);
      expect(Mp4AudioProbe.probe(mp3), isNull);
      // A bare MP3 frame.
      expect(
        Mp4AudioProbe.probe(
          Uint8List.fromList([0xff, 0xfb, 0x90, 0x64, ...List.filled(400, 0)]),
        ),
        isNull,
      );
      // A WAV.
      expect(
        Mp4AudioProbe.probe(
          Uint8List.fromList([
            ...'RIFF'.codeUnits,
            36,
            0,
            0,
            0,
            ...'WAVEfmt '.codeUnits,
            ...List.filled(40, 0),
          ]),
        ),
        isNull,
      );
    });

    test('ftyp without moov', () {
      expect(Mp4AudioProbe.probe(_file([_ftyp()])), isNull);
      expect(
        Mp4AudioProbe.probe(
          _file([
            _ftyp(),
            _box('mdat', [1, 2, 3]),
          ]),
        ),
        isNull,
      );
    });

    test('a truncated moov', () {
      final audio = _audioOnly();
      final moovEnd = audio.length - _box('mdat', List.filled(64, 0)).length;
      for (var cut = _ftyp().length + 1; cut < moovEnd; cut++) {
        expect(
          Mp4AudioProbe.probe(Uint8List.sublistView(audio, 0, cut)),
          isNull,
          reason: 'cut at $cut',
        );
      }
    });

    test('a box larger than its container', () {
      // A trak whose declared size runs past moov's end.
      final trak = _trak(handler: 'soun');
      final lying = [..._u32(trak.length + 40), ...trak.sublist(4)];
      expect(
        Mp4AudioProbe.probe(
          _file([
            _ftyp(),
            _box('moov', [..._mvhd(1000, 1000), ...lying]),
            _box('mdat', List.filled(80, 0)),
          ]),
        ),
        isNull,
      );
      // A box shorter than its own header.
      expect(
        Mp4AudioProbe.probe(
          _file([
            _ftyp(),
            [..._u32(4), ...'free'.codeUnits],
            _audioOnly().sublist(_ftyp().length),
          ]),
        ),
        isNull,
      );
    });

    test('64-bit box sizes that overrun or do not fit', () {
      final moovPayload = [..._mvhd(1000, 1000), ..._trak(handler: 'soun')];
      Uint8List withMdat(List<int> mdat) =>
          _file([_ftyp(), _box('moov', moovPayload), mdat]);
      // Past the end of the file.
      expect(
        Mp4AudioProbe.probe(
          withMdat(_box64('mdat', List.filled(8, 0), size: 1000)),
        ),
        isNull,
      );
      // ≥ 4 GiB.
      expect(
        Mp4AudioProbe.probe(
          withMdat(_box64('mdat', List.filled(8, 0), size: 0x100000018)),
        ),
        isNull,
      );
      // The top bit set (negative as a signed 64-bit integer).
      expect(
        Mp4AudioProbe.probe(
          withMdat([
            ..._u32(1),
            ...'mdat'.codeUnits,
            ...List.filled(8, 0xff),
            ...List.filled(8, 0),
          ]),
        ),
        isNull,
      );
      // Smaller than its own 16-byte header.
      expect(
        Mp4AudioProbe.probe(
          withMdat(_box64('mdat', List.filled(8, 0), size: 12)),
        ),
        isNull,
      );
      // The 64-bit size field itself cut off.
      expect(
        Mp4AudioProbe.probe(
          withMdat([..._u32(1), ...'mdat'.codeUnits, 0, 0, 0]),
        ),
        isNull,
      );
      // Inside moov.
      expect(
        Mp4AudioProbe.probe(
          _file([
            _ftyp(),
            _box('moov', [
              ..._box64('trak', [1, 2, 3], size: 500),
            ]),
          ]),
        ),
        isNull,
      );
      // And a well-formed one is fine.
      expect(
        Mp4AudioProbe.probe(withMdat(_box64('mdat', List.filled(8, 0)))),
        isNotNull,
      );
    });

    test('a box nest 9 deep', () {
      List<int> nest(List<String> types) =>
          types.isEmpty ? const [] : _box(types.first, nest(types.sublist(1)));
      final nine = _file([
        _ftyp(),
        nest([
          'moov',
          'trak',
          'mdia',
          'minf',
          'stbl',
          'trak',
          'mdia',
          'minf',
          'stbl',
        ]),
      ]);
      expect(Mp4AudioProbe.probe(nine), isNull);
      // trak inside trak, as deep as you like.
      final deep = _file([
        _ftyp(),
        nest(['moov', ...List.filled(30, 'trak')]),
      ]);
      expect(Mp4AudioProbe.probe(deep), isNull);
    });

    test('5,000 empty boxes; 4,000 are still walked', () {
      final audio = _audioOnly().sublist(_ftyp().length);
      final five = _file([
        _ftyp(),
        for (var i = 0; i < 5000; i++) _box('free'),
        audio,
      ]);
      expect(Mp4AudioProbe.probe(five), isNull);
      final four = _file([
        _ftyp(),
        for (var i = 0; i < 4000; i++) _box('free'),
        audio,
      ]);
      expect(Mp4AudioProbe.probe(four)?.hasAacTrack, isTrue);
      // Inside moov too, and inside stsd.
      final inMoov = _file([
        _ftyp(),
        _box('moov', [for (var i = 0; i < 5000; i++) ..._box('free')]),
      ]);
      expect(Mp4AudioProbe.probe(inMoov), isNull);
      final inStsd = _m4a(
        traks: [_trak(handler: 'soun', entries: List.filled(5000, 'mp4a'))],
      );
      expect(Mp4AudioProbe.probe(inStsd), isNull);
    });

    test('short header boxes are skipped, not read past', () {
      final info = Mp4AudioProbe.probe(
        _m4a(
          traks: [
            _box('trak', [
              ..._box('mdia', [
                ..._box('mdhd', [
                  0,
                  0,
                  0,
                  0,
                  1,
                ]), // too short to hold a duration
                ..._box('hdlr', [0, 0]), // too short to hold a handler
                ..._box('minf', [
                  ..._box('stbl', [
                    ..._box('stsd', [0, 0]),
                  ]),
                ]),
              ]),
            ]),
          ],
          movieDuration: 1234,
        ),
      );
      expect(
        info,
        const Mp4AudioInfo(
          durationUs: 1234000,
          hasAacTrack: false,
          hasVideoTrack: false,
        ),
      );
      // An mvhd/mdhd of an unknown version says nothing.
      final v2 = _file([
        _ftyp(),
        _box('moov', [..._full('mvhd', 2, List.filled(96, 0))]),
      ]);
      expect(Mp4AudioProbe.probe(v2)?.durationUs, 0);
    });

    test('never throws on random bytes or mutations of a real file', () {
      final rng = Random(1515);
      final real = File('test/fixtures/hello.m4a').readAsBytesSync();
      for (var i = 0; i < 1500; i++) {
        final Uint8List input;
        switch (i % 3) {
          case 0:
            input = Uint8List.fromList(
              List.generate(rng.nextInt(600), (_) => rng.nextInt(256)),
            );
          case 1:
            input = Uint8List.fromList(real);
            for (var k = 0; k < 1 + rng.nextInt(8); k++) {
              // Mostly inside ftyp and moov, where the sizes live.
              input[rng.nextInt(1000)] = rng.nextInt(256);
            }
          default:
            input = Uint8List.fromList([
              ..._ftyp(),
              for (var k = 0; k < rng.nextInt(20); k++) ...[
                ..._u32(rng.nextInt(64)),
                ...[
                  'moov',
                  'trak',
                  'mdia',
                  'minf',
                  'stbl',
                  'stsd',
                  'mdhd',
                  'hdlr',
                ][rng.nextInt(8)].codeUnits,
                ...List.generate(rng.nextInt(40), (_) => rng.nextInt(256)),
              ],
            ]);
        }
        expect(
          () => Mp4AudioProbe.probe(input),
          returnsNormally,
          reason: 'case $i',
        );
      }
    });
  });
}
