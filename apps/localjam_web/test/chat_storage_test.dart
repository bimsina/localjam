/// CHAT.md C10, VOICE.md V34: clients never persist chat, voice messages,
/// Talk, reports or blocks — no files, no `localStorage`. The page's code
/// for all of them is checked for naming any storage at all (the live page
/// is checked in a browser by voice_storage_web_test.dart, and by hand:
/// CHAT.md E2E step 9, VOICE.md E2E step 11).
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('nothing about the chat, voice, Talk, reports or blocks goes to '
      'browser storage', () {
    // The page's chat code names no storage at all: the draft is a
    // controller, the messages the engine's (CHAT.md C10); voice clips are
    // the engine's, in memory, and blocks the engine's too (VOICE.md V34).
    // The tab claim (tab_claim_web.dart) is the one entry the page adds.
    for (final path in [
      'lib/src/chat_section.dart',
      'lib/src/copy_text.dart',
      'lib/src/copy_text_io.dart',
      'lib/src/copy_text_web.dart',
      'lib/src/room_page.dart',
      'lib/src/room.dart',
      'lib/src/engine_room.dart',
      'lib/src/voice_bubble.dart',
      'lib/src/talk_line.dart',
      'lib/src/moderation.dart',
      'lib/src/widgets.dart',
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
