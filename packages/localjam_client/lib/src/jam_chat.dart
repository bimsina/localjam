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

/// Why this side cannot send a voice message right now (protocol 1.5,
/// §6.8) — the mic button's copy. `JamChatState.canSendVoice` is
/// [JamVoiceBlock.none].
enum JamVoiceBlock {
  /// Nothing stops it.
  none,

  /// The host accepts no voice messages (`"voice"` not in its chat kinds; a
  /// host before 1.5, or one with voice messages off): hide the mic.
  unsupported,

  /// This device cannot record (a browser; iOS/macOS for now): hide the mic.
  cannotRecord,

  /// The chat itself is blocked ([JamChatState.sendBlock] is not none).
  chatBlocked,

  /// The host turned voice messages off for guests (`policy.sendVoice`
  /// false).
  voiceOff,

  /// The host turned this person's voice messages off (a `send_voice: false`
  /// override).
  muted,

  /// The session ended for this side.
  ended,
}

/// A chat entry's attachment (protocol 1.5, §6.8): a voice message's clip.
@immutable
class JamChatMedia {
  const JamChatMedia({
    this.id,
    this.mime = ChatAttachment.voiceMime,
    this.sizeBytes = 0,
    this.durationUs = 0,
    this.unavailable = false,
  });

  /// The host's attachment id (`cm_…`); null on this side's own voice
  /// message until its upload landed.
  final String? id;

  final String mime;
  final int sizeBytes;

  /// The clip's duration (µs) as the host read it (or the recorder, before
  /// the upload).
  final int durationUs;

  /// The host answered 404: the clip is gone for good ("No longer
  /// available"); nothing fetches it again.
  final bool unavailable;

  /// Whether this side can try to play it.
  bool get playable =>
      id != null && !unavailable && mime == ChatAttachment.voiceMime;

  JamChatMedia copyWith({bool? unavailable}) => JamChatMedia(
    id: id,
    mime: mime,
    sizeBytes: sizeBytes,
    durationUs: durationUs,
    unavailable: unavailable ?? this.unavailable,
  );

  @override
  bool operator ==(Object other) =>
      other is JamChatMedia &&
      other.id == id &&
      other.mime == mime &&
      other.sizeBytes == sizeBytes &&
      other.durationUs == durationUs &&
      other.unavailable == unavailable;

  @override
  int get hashCode => Object.hash(id, mime, sizeBytes, durationUs, unavailable);

  @override
  String toString() =>
      'JamChatMedia(${id ?? 'unsent'}, ${durationUs}us'
      '${unavailable ? ', unavailable' : ''})';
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
    this.media,
  });

  /// Stable for the entry's whole life: this side's own entries keep their
  /// nonce-based key after the echo (`n:<nonce>`), everyone else's are
  /// `m:<id>`. Use it as the widget key.
  final String key;

  /// The host's id; null while sending or failed.
  final int? id;

  /// `"text"`, `"voice"` (1.5: [media] holds the clip, [text] the host's
  /// fallback "Voice message (0:12)"), or a kind this version does not know
  /// ([isKnownKind] false): show a placeholder — [text] when it carries a
  /// fallback.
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

  /// A voice message's clip; null for text, and for a voice message whose
  /// `media` did not parse (show [text]).
  final JamChatMedia? media;

  /// Whether this version knows how to show [kind].
  bool get isKnownKind =>
      kind == ChatMessage.textKind || kind == ChatMessage.voiceKind;

  /// Whether this is a voice message.
  bool get isVoice => kind == ChatMessage.voiceKind;

  /// This entry with [media] replaced.
  JamChatEntry withMedia(JamChatMedia? media) => JamChatEntry(
    key: key,
    id: id,
    kind: kind,
    from: from,
    name: name,
    at: at,
    text: text,
    delivery: delivery,
    mine: mine,
    media: media,
  );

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
      other.mine == mine &&
      other.media == media;

  @override
  int get hashCode =>
      Object.hash(key, id, kind, from, name, at, text, delivery, mine, media);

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
    this.voiceSupported = false,
    this.canPlayVoice = false,
    this.voiceBlock = JamVoiceBlock.unsupported,
  });

  /// No chat: a guest of a host before 1.4. Show nothing about the chat.
  static const JamChatState unsupported = JamChatState(supported: false);

  /// Whether there is a chat at all: always on a host; on a guest, whether
  /// the host's welcome carried one (§6.7).
  final bool supported;

  /// Sent entries in id order, then this side's unsent ones in send order;
  /// at most 500 (the oldest go first). Entries of people this side blocked
  /// are absent (and never counted in [unread]).
  final List<JamChatEntry> entries;

  /// Others' sent messages newer than what was last seen
  /// (`JamEngine.setChatVisible`). A first join's backlog counts as seen.
  final int unread;

  final JamChatSendBlock sendBlock;

  /// Whether the host accepts voice messages (`"voice"` in its chat kinds,
  /// protocol 1.5).
  final bool voiceSupported;

  /// Whether this platform plays voice clips (Android and browsers; not
  /// iOS/macOS for now: show the fallback text there).
  final bool canPlayVoice;

  /// What stops this side recording a voice message.
  final JamVoiceBlock voiceBlock;

  /// Whether the composer may send.
  bool get canSend => supported && sendBlock == JamChatSendBlock.none;

  /// Whether the mic may record and send a voice message.
  bool get canSendVoice => voiceBlock == JamVoiceBlock.none;

  @override
  String toString() =>
      'JamChatState(${supported ? '${entries.length} entries, '
                '$unread unread, ${sendBlock.name}' : 'unsupported'})';
}
