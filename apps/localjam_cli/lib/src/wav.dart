/// Reading and writing the one audio shape Talk carries (PROTOCOL.md §6.9):
/// 16 kHz mono 16-bit PCM — a RIFF WAVE file, or raw little-endian samples
/// (`.pcm` / `.raw`). Pure Dart over bytes; the CLI never decodes anything
/// else.
library;

import 'dart:io';
import 'dart:typed_data';

/// The sample rate Talk frames carry in 1.5 (§6.9).
const int talkSampleRate = 16000;

/// What a WAV file's `fmt ` chunk says, as far as Talk cares.
class WavFormat {
  const WavFormat({
    required this.formatTag,
    required this.channels,
    required this.sampleRate,
    required this.bitsPerSample,
  });

  /// 1 = PCM; 0xFFFE = WAVE_FORMAT_EXTENSIBLE (its sub-format decides).
  final int formatTag;
  final int channels;
  final int sampleRate;
  final int bitsPerSample;

  bool get isPcm => formatTag == 1;

  /// `16000 Hz, 1 ch, 16-bit PCM` — for error messages.
  String describe() =>
      '$sampleRate Hz, $channels ch, $bitsPerSample-bit'
      '${isPcm ? ' PCM' : ' (format 0x${formatTag.toRadixString(16)})'}';
}

/// A WAV file, parsed: its format and its sample bytes (`data` chunk).
class WavFile {
  const WavFile(this.format, this.data);

  final WavFormat format;
  final Uint8List data;
}

/// Parses a RIFF WAVE file: walks its chunks (skipping any it does not
/// know, `LIST` and Apple's `FLLR` padding included) for `fmt ` and
/// `data`. Throws [FormatException] for anything that is not a WAVE file or
/// lacks either chunk. A `data` chunk that claims more than the file holds
/// is cut at the end of the file (recorders that never patch the size
/// write such files).
WavFile parseWav(Uint8List bytes) {
  if (bytes.length < 12 ||
      _fourCc(bytes, 0) != 'RIFF' ||
      _fourCc(bytes, 8) != 'WAVE') {
    throw const FormatException('not a RIFF WAVE file');
  }
  final view = ByteData.sublistView(bytes);
  WavFormat? format;
  Uint8List? data;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = _fourCc(bytes, offset);
    final size = view.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    final end = start + size > bytes.length ? bytes.length : start + size;
    if (id == 'fmt ') {
      if (end - start < 16) throw const FormatException('short fmt chunk');
      var tag = view.getUint16(start, Endian.little);
      final bits = view.getUint16(start + 14, Endian.little);
      // WAVE_FORMAT_EXTENSIBLE: the sub-format GUID's first two bytes are
      // the real format tag.
      if (tag == 0xFFFE && end - start >= 26) {
        tag = view.getUint16(start + 24, Endian.little);
      }
      format = WavFormat(
        formatTag: tag,
        channels: view.getUint16(start + 2, Endian.little),
        sampleRate: view.getUint32(start + 4, Endian.little),
        bitsPerSample: bits,
      );
    } else if (id == 'data') {
      data = Uint8List.sublistView(bytes, start, end);
    }
    if (format != null && data != null) break;
    // Chunks are word-aligned: an odd size is followed by a pad byte.
    offset = start + size + (size.isOdd ? 1 : 0);
  }
  if (format == null) throw const FormatException('no fmt chunk');
  if (data == null) throw const FormatException('no data chunk');
  return WavFile(format, data);
}

/// The samples of [bytes] — a WAV file, or raw 16-bit little-endian PCM
/// when [raw] — if they are 16 kHz mono 16-bit PCM, the only shape Talk
/// takes (§6.9). Throws [FormatException] saying what was found otherwise.
Int16List talkPcmFromBytes(Uint8List bytes, {bool raw = false}) {
  final Uint8List data;
  if (raw) {
    data = bytes;
  } else {
    final wav = parseWav(bytes);
    final f = wav.format;
    if (!f.isPcm ||
        f.channels != 1 ||
        f.sampleRate != talkSampleRate ||
        f.bitsPerSample != 16) {
      throw FormatException(
        'not 16 kHz mono 16-bit PCM (found ${f.describe()})',
      );
    }
    data = wav.data;
  }
  final count = data.length ~/ 2;
  if (count == 0) throw const FormatException('no samples');
  final view = ByteData.sublistView(data);
  final pcm = Int16List(count);
  for (var i = 0; i < count; i++) {
    pcm[i] = view.getInt16(i * 2, Endian.little);
  }
  return pcm;
}

/// Whether [path] names raw PCM (`.pcm`, `.raw`) rather than a WAV file.
bool isRawPcmPath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.pcm') || lower.endsWith('.raw');
}

/// Reads [path] as Talk audio ([talkPcmFromBytes]). Throws
/// [FormatException] for the wrong shape and [FileSystemException] when it
/// cannot be read.
Future<Int16List> readTalkPcm(String path) async =>
    talkPcmFromBytes(await File(path).readAsBytes(), raw: isRawPcmPath(path));

/// [pcm] as a 44-byte-header WAV file: mono 16-bit PCM at [sampleRate].
Uint8List encodeWav(Int16List pcm, {int sampleRate = talkSampleRate}) {
  final dataBytes = pcm.length * 2;
  final out = Uint8List(44 + dataBytes);
  final view = ByteData.sublistView(out);
  void fourCc(int at, String s) {
    for (var i = 0; i < 4; i++) {
      out[at + i] = s.codeUnitAt(i);
    }
  }

  fourCc(0, 'RIFF');
  view.setUint32(4, 36 + dataBytes, Endian.little);
  fourCc(8, 'WAVE');
  fourCc(12, 'fmt ');
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little); // PCM
  view.setUint16(22, 1, Endian.little); // mono
  view.setUint32(24, sampleRate, Endian.little);
  view.setUint32(28, sampleRate * 2, Endian.little); // byte rate
  view.setUint16(32, 2, Endian.little); // block align
  view.setUint16(34, 16, Endian.little); // bits
  fourCc(36, 'data');
  view.setUint32(40, dataBytes, Endian.little);
  for (var i = 0; i < pcm.length; i++) {
    view.setInt16(44 + i * 2, pcm[i], Endian.little);
  }
  return out;
}

/// [pcm] repeated (or cut) to exactly [samples] samples — `--talk-for`,
/// which turns a short fixture into a long hold.
Int16List loopPcm(Int16List pcm, int samples) {
  if (pcm.isEmpty || samples <= 0) return Int16List(0);
  final out = Int16List(samples);
  for (var at = 0; at < samples; at += pcm.length) {
    final n = samples - at < pcm.length ? samples - at : pcm.length;
    out.setRange(at, at + n, pcm);
  }
  return out;
}

String _fourCc(Uint8List bytes, int at) =>
    String.fromCharCodes(bytes.sublist(at, at + 4));
