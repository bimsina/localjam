/// CHAT.md C10: clients never persist chat — no files, no `localStorage`.
/// The page's chat code is checked for naming any storage at all (the live
/// page is checked by hand in the browser: CHAT.md E2E step 9).
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('nothing about the chat goes to browser storage', () {
    // The page's chat code names no storage at all: the draft is a
    // controller, the messages the engine's (CHAT.md C10).
    for (final path in [
      'lib/src/chat_section.dart',
      'lib/src/copy_text.dart',
      'lib/src/copy_text_io.dart',
      'lib/src/copy_text_web.dart',
      'lib/src/room_page.dart',
    ]) {
      final source = File(path).readAsStringSync();
      for (final word in [
        'localStorage',
        'sessionStorage',
        'indexedDB',
        'SharedPreferences',
        'JamIdentity',
        'document.cookie',
      ]) {
        expect(source, isNot(contains(word)), reason: '$path: $word');
      }
    }
  });
}
