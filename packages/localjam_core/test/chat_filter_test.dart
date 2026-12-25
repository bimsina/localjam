/// The room chat's offensive-word filter (PROTOCOL.md §6.7).
library;

import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

void main() {
  group('ChatFilter.mask', () {
    final cases = <String, (String, String)>{
      'a word keeps its first character': ('shit', 's***'),
      'case is kept': ('What the FUCK is this', 'What the F*** is this'),
      'punctuation around it stays': ('"shit", (shit)!!', '"s***", (s***)!!'),
      'several in one message, over lines': (
        'shit\nno bitches',
        's***\nno b******',
      ),
      'digits for letters': ('sh1t b1tch', 's*** b****'),
      'symbols for letters': (r'$hit sh!t', r'$*** s***'),
      'stretched letters': ('fuuuuck', 'f******'),
      'a stretched double letter': ('assshole', 'a*******'),
      'a leading exclamation mark is punctuation': ('!shit', '!s***'),
    };
    cases.forEach((name, c) {
      test(name, () => expect(ChatFilter.mask(c.$1), c.$2));
    });

    test('leaves ordinary text alone', () {
      for (final text in [
        '',
        '!!!',
        'play this next!',
        'Scunthorpe, Essex',
        'class assignment, cockpit, grape, therapist',
        'Dick Dale at 455 Main',
        'नमस्ते साथी 🎶👍🏽',
        'https://example.com/a?b=c@d',
        r'$$$ 100!!!',
      ]) {
        expect(ChatFilter.mask(text), text);
      }
    });

    test('keeps the length, and masking twice changes nothing', () {
      const text = 'oh shit!! fuuuck, sh1t happens\nbitch';
      final once = ChatFilter.mask(text);
      expect(once.length, text.length);
      expect(once, isNot(text));
      expect(ChatFilter.mask(once), once);
    });
  });
}
