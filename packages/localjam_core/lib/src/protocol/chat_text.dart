/// The room chat's text rules (PROTOCOL.md §6.7, protocol 1.4): how a
/// message is normalized and cut, and what a nonce looks like — and the
/// fallback text of a voice message (§6.8, protocol 1.5).
///
/// A protocol rule, not host policy: the host applies [ChatText.normalize]
/// to every message, its own too, and a client applies the same before it
/// sends, so a composer can show exactly what the room will see.
library;

import 'dart:convert';
import 'dart:math';

import 'package:characters/characters.dart';

/// §6.7 text normalization, limits and nonces.
abstract final class ChatText {
  /// The most extended grapheme clusters (UAX #29) one message keeps.
  static const int maxCharacters = 500;

  /// The most UTF-8 bytes one message keeps.
  static const int maxBytes = 2000;

  /// The most lines one message keeps; past it, line breaks become spaces.
  static const int maxLines = 20;

  /// The most extended grapheme clusters of a sender's name a message
  /// carries (§6.7 `name`).
  static const int maxNameCharacters = 64;

  /// The most UTF-8 bytes of a sender's name a message carries.
  static const int maxNameBytes = 256;

  /// The longest nonce (§6.7).
  static const int maxNonceLength = 64;

  static final RegExp _nonce = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static final RegExp _blankLines = RegExp(r'\n{3,}');

  /// [raw] normalized as §6.7 says, in order:
  ///
  /// 1. each CR LF, and each lone CR, becomes LF;
  /// 2. TAB becomes a space; every other C0 control except LF, DEL, the C1
  ///    controls (U+0080–U+009F), the bidirectional embedding, override and
  ///    isolate controls (U+202A–U+202E, U+2066–U+2069) and U+FEFF are
  ///    removed; a lone surrogate becomes U+FFFD;
  /// 3. a line of only whitespace (what [String.trim] removes) becomes
  ///    empty, and three or more LFs in a row become two;
  /// 4. leading and trailing whitespace is trimmed;
  /// 5. past [maxLines] lines, every further LF becomes a space;
  /// 6. past [maxCharacters] clusters or [maxBytes] UTF-8 bytes, the text is
  ///    cut after the last whole cluster that fits both, and trimmed again.
  ///
  /// Empty means there is nothing to send: a host ignores such a message.
  static String normalize(String raw) =>
      _cut(_clean(raw), maxCharacters, maxBytes);

  /// A sender's name as a message carries it (§6.7 `name`): trimmed, then
  /// past [maxNameCharacters] clusters or [maxNameBytes] UTF-8 bytes cut
  /// after the last whole cluster that fits both, and trimmed again.
  /// Nothing else about it changes.
  static String normalizeName(String raw) =>
      _cut(raw.trim(), maxNameCharacters, maxNameBytes);

  /// How many more characters fit in [draft] once normalized: positive
  /// while there is room, zero or less at (or past) the cap. Counted
  /// before the cut, so an over-long draft reads negative. Where the byte
  /// cap is nearer than the character cap (long emoji sequences) the
  /// answer is the 4-byte characters that still fit, a lower bound.
  static int charactersLeft(String draft) {
    final text = _clean(draft);
    final byCharacters = maxCharacters - text.characters.length;
    final bytesLeft = maxBytes - _utf8Length(text);
    final byBytes = bytesLeft <= 0 ? bytesLeft : bytesLeft ~/ 4;
    return min(byCharacters, byBytes);
  }

  /// Whether [nonce] is one a host remembers: 1 to [maxNonceLength]
  /// characters of `A–Z a–z 0–9 _ -`. Anything else counts as no nonce.
  static bool isValidNonce(String nonce) => _nonce.hasMatch(nonce);

  /// A fresh nonce: 128 random bits as 22 characters of base64url, the
  /// reference clients' choice (§6.7). [random] defaults to
  /// [Random.secure].
  static String newNonce([Random? random]) {
    final rng = random ?? Random.secure();
    final bytes = [for (var i = 0; i < 16; i++) rng.nextInt(256)];
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// A recording's length in whole seconds as a voice message shows it
  /// (§6.8): [durationUs] rounded to the nearest second (halves up), and at
  /// least one second.
  static int clipSeconds(int durationUs) {
    if (durationUs <= 0) return 1;
    return max(1, (durationUs + 500000) ~/ 1000000);
  }

  /// [clipSeconds] as `M:SS` ("0:12", "2:00", "61:05").
  static String clipDuration(int durationUs) {
    final seconds = clipSeconds(durationUs);
    final ss = (seconds % 60).toString().padLeft(2, '0');
    return '${seconds ~/ 60}:$ss';
  }

  /// The fallback text a host writes for a voice message (§6.8), fixed
  /// English: `Voice message (M:SS)`.
  static String voiceFallback(int durationUs) =>
      'Voice message (${clipDuration(durationUs)})';

  /// Steps 1 to 5.
  static String _clean(String raw) {
    final out = StringBuffer();
    final length = raw.length;
    for (var i = 0; i < length; i++) {
      final unit = raw.codeUnitAt(i);
      if (unit == 0x0d) {
        // CR LF and a lone CR are both one line break.
        out.writeCharCode(0x0a);
        if (i + 1 < length && raw.codeUnitAt(i + 1) == 0x0a) i++;
      } else if (unit == 0x09) {
        out.writeCharCode(0x20);
      } else if (unit == 0x0a) {
        out.writeCharCode(0x0a);
      } else if (unit < 0x20 ||
          (unit >= 0x7f && unit <= 0x9f) ||
          (unit >= 0x202a && unit <= 0x202e) ||
          (unit >= 0x2066 && unit <= 0x2069) ||
          unit == 0xfeff) {
        continue;
      } else if (unit >= 0xd800 && unit <= 0xdbff) {
        if (i + 1 < length) {
          final next = raw.codeUnitAt(i + 1);
          if (next >= 0xdc00 && next <= 0xdfff) {
            out
              ..writeCharCode(unit)
              ..writeCharCode(next);
            i++;
            continue;
          }
        }
        out.writeCharCode(0xfffd);
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        out.writeCharCode(0xfffd);
      } else {
        out.writeCharCode(unit);
      }
    }
    var text = out.toString();
    // A line of nothing but whitespace is a blank line.
    if (text.contains('\n')) {
      text = [
        for (final line in text.split('\n')) line.trim().isEmpty ? '' : line,
      ].join('\n');
    }
    text = text.replaceAll(_blankLines, '\n\n').trim();
    // Past the 20th line, a line break is just a space.
    var breaks = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) != 0x0a) continue;
      if (++breaks >= maxLines) {
        final head = text.substring(0, i);
        final tail = text.substring(i).replaceAll('\n', ' ');
        text = head + tail;
        break;
      }
    }
    return text;
  }

  /// Step 6, with the caps [maxClusters] and [maxUtf8].
  static String _cut(String text, int maxClusters, int maxUtf8) {
    // Cheap exits: under both caps however it clusters.
    if (text.length <= maxClusters && text.length * 3 <= maxUtf8) {
      return text;
    }
    final out = StringBuffer();
    var clusters = 0;
    var bytes = 0;
    var cut = false;
    for (final cluster in text.characters) {
      final size = _utf8Length(cluster);
      if (clusters + 1 > maxClusters || bytes + size > maxUtf8) {
        cut = true;
        break;
      }
      clusters++;
      bytes += size;
      out.write(cluster);
    }
    return cut ? out.toString().trim() : text;
  }

  /// UTF-8 length of [text], counted without encoding it (a lone surrogate
  /// is three bytes: what U+FFFD encodes to).
  static int _utf8Length(String text) {
    var bytes = 0;
    final length = text.length;
    for (var i = 0; i < length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit < 0x80) {
        bytes += 1;
      } else if (unit < 0x800) {
        bytes += 2;
      } else if (unit >= 0xd800 &&
          unit <= 0xdbff &&
          i + 1 < length &&
          (text.codeUnitAt(i + 1) & 0xfc00) == 0xdc00) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }
}
