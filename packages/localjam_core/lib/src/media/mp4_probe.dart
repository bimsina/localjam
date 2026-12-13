/// What a host needs to know about a voice-message upload (PROTOCOL.md
/// §6.8, protocol 1.5), read from the MP4 container itself: pure Dart over
/// the bytes, no I/O, no audio decoding.
library;

import 'dart:typed_data';

import 'package:meta/meta.dart';

/// What [Mp4AudioProbe.probe] found in an MP4 file.
@immutable
class Mp4AudioInfo {
  const Mp4AudioInfo({
    required this.durationUs,
    required this.hasAacTrack,
    required this.hasVideoTrack,
  });

  /// The duration in µs: the AAC sound track's `mdhd` duration over its
  /// timescale (rounded to the nearest µs), else — no such track, or its
  /// `mdhd` absent, of a zero timescale or the all-ones "unknown" duration —
  /// the movie's (`mvhd`). 0 when neither says.
  final int durationUs;

  /// Whether a track's handler (`hdlr`) is `soun` and its sample
  /// description (`stsd`) holds an `mp4a` entry.
  final bool hasAacTrack;

  /// Whether any track's handler is `vide`.
  final bool hasVideoTrack;

  @override
  bool operator ==(Object other) =>
      other is Mp4AudioInfo &&
      other.durationUs == durationUs &&
      other.hasAacTrack == hasAacTrack &&
      other.hasVideoTrack == hasVideoTrack;

  @override
  int get hashCode => Object.hash(durationUs, hasAacTrack, hasVideoTrack);

  @override
  String toString() =>
      'Mp4AudioInfo(${durationUs}us, aac: $hasAacTrack, '
      'video: $hasVideoTrack)';
}

/// Reads an MP4/M4A file's tracks and duration from its boxes (§6.8).
abstract final class Mp4AudioProbe {
  /// The deepest box nesting walked (the top level is 1).
  static const int maxDepth = 8;

  /// The most boxes walked in one file.
  static const int maxBoxes = 4096;

  /// Null unless the first box is ftyp and a moov box parses. Walks ≤ 8
  /// levels and ≤ 4,096 boxes, honours 64-bit and to-end sizes, never reads
  /// past the buffer. Duration from the sound track's mdhd, else mvhd.
  ///
  /// Any box whose size does not fit its container — shorter than its own
  /// header, or running past the container's end (a truncated file) —
  /// makes the whole file malformed (null), as does a box nested deeper
  /// than [maxDepth] levels (the top level is 1) or more than [maxBoxes]
  /// boxes. Only the first top-level `moov` counts. Containers walked: `moov`,
  /// `trak`, `mdia`, `minf`, `stbl` (and the entries of `stsd`). Never
  /// throws.
  static Mp4AudioInfo? probe(Uint8List bytes) {
    try {
      return _Probe(bytes).run();
    } on _Malformed {
      return null;
    } on RangeError {
      return null; // Defensive: every read is bounds-checked first.
    }
  }
}

class _Malformed implements Exception {
  const _Malformed();
}

/// One track's findings.
class _Track {
  String? handler;
  bool hasMp4a = false;
  int? durationUs;
}

class _Probe {
  _Probe(this.bytes) : data = ByteData.sublistView(bytes);

  final Uint8List bytes;
  final ByteData data;
  final List<_Track> tracks = [];
  int boxes = 0;
  bool sawMoov = false;
  int? movieDurationUs;

  static const _containers = {'moov', 'trak', 'mdia', 'minf', 'stbl'};

  Mp4AudioInfo? run() {
    if (bytes.length < 8) return null;
    // The first box must be ftyp, with at least its major brand and minor
    // version.
    final first = _box(0, bytes.length);
    if (first.type != 'ftyp' || first.end - first.payload < 8) return null;
    _walk(0, bytes.length, 1, null, null);
    if (!sawMoov) return null;
    final sound = tracks.where((t) => t.handler == 'soun' && t.hasMp4a);
    final soundDuration = sound.isEmpty ? null : sound.first.durationUs;
    return Mp4AudioInfo(
      durationUs: soundDuration != null && soundDuration > 0
          ? soundDuration
          : movieDurationUs ?? 0,
      hasAacTrack: sound.isNotEmpty,
      hasVideoTrack: tracks.any((t) => t.handler == 'vide'),
    );
  }

  /// Walks the boxes of [start]…[end] at [depth], inside [parent] (null at
  /// the top level) and [track] (the innermost `trak`, if any).
  void _walk(int start, int end, int depth, String? parent, _Track? track) {
    var at = start;
    while (at < end) {
      if (depth > Mp4AudioProbe.maxDepth) throw const _Malformed();
      if (++boxes > Mp4AudioProbe.maxBoxes) throw const _Malformed();
      final box = _box(at, end);
      switch (box.type) {
        case 'moov':
          if (parent == null) {
            if (sawMoov) break; // Only the first moov counts.
            sawMoov = true;
          }
          _walk(box.payload, box.end, depth + 1, box.type, track);
        case 'trak':
          final t = _Track();
          tracks.add(t);
          _walk(box.payload, box.end, depth + 1, box.type, t);
        case 'mvhd':
          if (parent == 'moov' && track == null) {
            movieDurationUs ??= _headerDuration(box);
          }
        case 'mdhd':
          if (parent == 'mdia' && track != null) {
            track.durationUs ??= _headerDuration(box);
          }
        case 'hdlr':
          // Only the media handler (QuickTime also puts a data handler in
          // minf).
          if (parent == 'mdia' && track != null) {
            track.handler ??= _handlerType(box);
          }
        case 'stsd':
          if (parent == 'stbl' && track != null) {
            _sampleEntries(box, depth, track);
          }
        default:
          if (_containers.contains(box.type)) {
            _walk(box.payload, box.end, depth + 1, box.type, track);
          }
      }
      at = box.end;
    }
  }

  /// The entries of an `stsd` (version/flags, entry count, then one box per
  /// sample description), counted and bounded like any box.
  void _sampleEntries(_Box box, int depth, _Track track) {
    if (box.end - box.payload < 8) return;
    var at = box.payload + 8;
    while (at < box.end) {
      if (depth + 1 > Mp4AudioProbe.maxDepth) throw const _Malformed();
      if (++boxes > Mp4AudioProbe.maxBoxes) throw const _Malformed();
      final entry = _box(at, box.end);
      if (entry.type == 'mp4a') track.hasMp4a = true;
      at = entry.end;
    }
  }

  /// The box header at [at], inside a container ending at [end]. Throws
  /// [_Malformed] when it does not fit.
  _Box _box(int at, int end) {
    if (end - at < 8) throw const _Malformed();
    final size32 = data.getUint32(at);
    final type = String.fromCharCodes(bytes, at + 4, at + 8);
    int size;
    var header = 8;
    if (size32 == 1) {
      // 64-bit size follows the type.
      if (end - at < 16) throw const _Malformed();
      final high = data.getUint32(at + 8);
      final low = data.getUint32(at + 12);
      if (high != 0) throw const _Malformed(); // ≥ 4 GiB: past any buffer.
      size = low;
      header = 16;
    } else if (size32 == 0) {
      size = end - at; // To the end of the container.
    } else {
      size = size32;
    }
    if (size < header || size > end - at) throw const _Malformed();
    return _Box(type, at + header, at + size);
  }

  /// The duration of an `mvhd` or `mdhd` in µs: version 0 (32-bit times)
  /// or 1 (64-bit). Null when the box is too short, of another version, or
  /// its timescale is 0; 0 for the all-ones "unknown" duration.
  int? _headerDuration(_Box box) {
    final p = box.payload;
    final length = box.end - p;
    if (length < 4) return null;
    final version = bytes[p];
    int timescale;
    int duration;
    if (version == 0) {
      if (length < 20) return null;
      timescale = data.getUint32(p + 12);
      final d = data.getUint32(p + 16);
      if (d == 0xFFFFFFFF) return 0;
      duration = d;
    } else if (version == 1) {
      if (length < 32) return null;
      timescale = data.getUint32(p + 20);
      final high = data.getUint32(p + 24);
      final low = data.getUint32(p + 28);
      if (high == 0xFFFFFFFF && low == 0xFFFFFFFF) return 0;
      // Over 2^21 high: centuries at any timescale; say "very long".
      if (high > 0x1FFFFF) return _veryLongUs;
      duration = high * 0x100000000 + low;
    } else {
      return null;
    }
    if (timescale == 0) return null;
    final seconds = duration ~/ timescale;
    if (seconds > _maxSeconds) return _veryLongUs;
    final rest = duration % timescale;
    return seconds * 1000000 + (rest * 1000000 + timescale ~/ 2) ~/ timescale;
  }

  /// A cap on what a duration reads as: past it, "far too long" is all that
  /// matters (about 136 years).
  static const int _maxSeconds = 0xFFFFFFFF;
  static const int _veryLongUs = _maxSeconds * 1000000;

  /// The handler type of an `hdlr` (version/flags, pre-defined, then the
  /// four-character type), or null when the box is too short.
  String? _handlerType(_Box box) {
    final p = box.payload;
    if (box.end - p < 12) return null;
    return String.fromCharCodes(bytes, p + 8, p + 12);
  }
}

/// A box: its four-character [type], where its [payload] starts and where
/// it [end]s (exclusive).
class _Box {
  const _Box(this.type, this.payload, this.end);

  final String type;
  final int payload;
  final int end;
}
