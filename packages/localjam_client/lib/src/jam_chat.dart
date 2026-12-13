/// The room chat as a UI sees it (PROTOCOL.md §6.7, protocol 1.4): one
/// [JamChatState] per engine, the same shape on host and guest, so one chat
/// UI serves both sides. See `JamEngine.chat`.
library;

import 'package:flutter/foundation.dart';
import 'package:localjam_net/guest.dart';

/// Where one of this side's messages is.
enum JamChatDelivery {
  /// Not posted yet: on its way, or waiting for a connection.
  sending,

  /// Posted by the host: it has an id, and everyone has it.
  sent,

  /// Given up on: refused, timed out, or the session ended. Try it again
  /// (`JamEngine.retryChat`) or drop it (`JamEngine.discardChat`).
  failed,
}

/// Why this side cannot send right now — the composer's copy. Not a reason
/// to hide the chat: that is [JamChatState.supported].
enum JamChatSendBlock {
  /// Nothing stops it.
  none,

  /// The host turned the chat off for guests (`policy.sendMessages` false).
  chatOff,

  /// The host turned this person's messages off (a `send_messages: false`
  /// override).
  muted,

  /// The session ended for this side.
  ended,
}

/// One line of the chat: a posted message, or one of this side's on its
/// way.
@immutable
class JamChatEntry {
  const JamChatEntry({
    required this.key,
    this.id,
    this.kind = ChatMessage.textKind,
    required this.from,
    this.name = '',
    this.at,
    this.text,
    required this.delivery,
    required this.mine,
  });

  /// Stable for the entry's whole life: this side's own entries keep their
  /// nonce-based key after the echo (`n:<nonce>`), everyone else's are
  /// `m:<id>`. Use it as the widget key.
  final String key;

  /// The host's id; null while sending or failed.
  final int? id;

  /// `"text"`, or a kind this version does not know ([isKnownKind] false):
  /// show a placeholder — [text] when it carries a fallback.
  final String kind;

  /// The sender's peerId, or [JamPermissions.hostPeerId]; re-credited when
  /// a device rejoins under a new one (§6.7).
  final String from;

  /// The sender's name when it wrote (a snapshot; `""` when it shared none).
  /// Prefer the live roster name for a sender still in the room.
  final String name;

  /// When it was posted, in local time (the host's clock); local now-ish
  /// while unsent. Null when the host sent no time.
  final DateTime? at;

  /// The normalized text; for an unknown kind its fallback, if any. Plain
  /// text: never render it as markup.
  final String? text;

  final JamChatDelivery delivery;

  /// Whether this device wrote it (follows re-credit).
  final bool mine;

  /// Whether this version knows how to show [kind].
  bool get isKnownKind => kind == ChatMessage.textKind;

  @override
  bool operator ==(Object other) =>
      other is JamChatEntry &&
      other.key == key &&
      other.id == id &&
      other.kind == kind &&
      other.from == from &&
      other.name == name &&
      other.at == at &&
      other.text == text &&
      other.delivery == delivery &&
      other.mine == mine;

  @override
  int get hashCode =>
      Object.hash(key, id, kind, from, name, at, text, delivery, mine);

  @override
  String toString() =>
      'JamChatEntry($key, ${delivery.name}${mine ? ', mine' : ''})';
}

/// The chat as it stands for this side.
@immutable
class JamChatState {
  const JamChatState({
    required this.supported,
    this.entries = const [],
    this.unread = 0,
    this.sendBlock = JamChatSendBlock.none,
  });

  /// No chat: a guest of a host before 1.4. Show nothing about the chat.
  static const JamChatState unsupported = JamChatState(supported: false);

  /// Whether there is a chat at all: always on a host; on a guest, whether
  /// the host's welcome carried one (§6.7).
  final bool supported;

  /// Sent entries in id order, then this side's unsent ones in send order;
  /// at most 500 (the oldest go first).
  final List<JamChatEntry> entries;

  /// Others' sent messages newer than what was last seen
  /// (`JamEngine.setChatVisible`). A first join's backlog counts as seen.
  final int unread;

  final JamChatSendBlock sendBlock;

  /// Whether the composer may send.
  bool get canSend => supported && sendBlock == JamChatSendBlock.none;

  @override
  String toString() =>
      'JamChatState(${supported ? '${entries.length} entries, '
                '$unread unread, ${sendBlock.name}' : 'unsupported'})';
}
