/// What the chat tracker shows of messages a host posted unmasked.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_client/src/chat_tracker.dart';
import 'package:localjam_client/src/jam_chat.dart';
import 'package:localjam_net/guest.dart';

void main() {
  test('a host from before the filter: offensive words are masked where '
      'they are shown, a voice fallback is not touched', () async {
    final tracker = JamChatTracker();
    addTearDown(() => tracker.dispose(supported: true));
    final arrivals = <JamChatEntry>[];
    tracker.arrivals.listen(arrivals.add);
    const messages = [
      ChatMessage(id: 1, from: 'host', name: 'Mia', atMs: 1, text: 'oh shit'),
      ChatMessage(
        id: 2,
        kind: ChatMessage.voiceKind,
        from: 'host',
        name: 'Mia',
        atMs: 2,
        text: 'Voice message (0:12)',
      ),
    ];
    tracker.update(
      supported: true,
      messages: messages,
      outbox: const [],
      isOwnSend: (_) => false,
      selfPeerId: 'p_1',
      ownPeerIds: const {'p_1'},
      selfName: 'Sam',
      sendBlock: JamChatSendBlock.none,
      arrived: messages,
    );
    await pumpEventQueue();
    expect(tracker.state.value.entries.map((e) => e.text), [
      'oh s***',
      'Voice message (0:12)',
    ]);
    expect(arrivals.first.text, 'oh s***');
  });
}
