/// What both engines share of the room chat (§6.7): turning the held
/// messages and unsent ones into a [JamChatState], unread counting, and the
/// arrivals stream. Engine-internal; not exported.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show mergeSort;
import 'package:localjam_net/guest.dart';

import 'engine_notifier.dart';
import 'jam_chat.dart';

/// One engine's chat surface: the listenable [state], [arrivals], and the
/// "last seen" mark unread counts from.
class JamChatTracker {
  final EngineValueNotifier<JamChatState> state =
      EngineValueNotifier<JamChatState>(JamChatState.unsupported);

  final StreamController<JamChatEntry> _arrivals =
      StreamController<JamChatEntry>.broadcast();

  /// Others' messages as they arrive live (see `JamEngine.chatArrivals`).
  Stream<JamChatEntry> get arrivals => _arrivals.stream;

  /// The highest id seen ([setVisible], or a first join's backlog).
  int _lastSeenId = 0;
  bool _seeded = false;

  /// A first join's backlog counts as read: called with the highest id the
  /// first welcome held. Later calls (rejoins) change nothing, so what
  /// arrived while away still counts.
  void seed(int lastId) {
    if (_seeded) return;
    _seeded = true;
    if (lastId > _lastSeenId) _lastSeenId = lastId;
  }

  /// Whether the chat is on screen: while it is, unread stays 0.
  bool visible = false;

  /// Rebuilds [state] from what the engine holds. [arrived] are messages
  /// that arrived live with this change; others' among them go out on
  /// [arrivals] once [state] holds them. [ownPeerIds] are every peerId this
  /// side has had this session ([selfPeerId] among them): a message from
  /// any of them is this side's, re-credited or not (a message the host
  /// let go before a fresh rejoin keeps the peerId it was written under).
  ///
  /// Protocol 1.5: [ownNonceOf] names the nonce an own message keeps its
  /// key under when the message itself carries none (the host's own voice
  /// messages); [extraPending] are unsent entries the engine holds itself
  /// (voice messages still uploading), merged with [outbox] by time;
  /// [hidden] senders (blocked, §6.10) are left out entirely — no entry,
  /// no unread, no arrival; [mediaOf] turns an attachment (or, for an
  /// unsent one without its attachment yet, its nonce) into the entry's
  /// [JamChatMedia].
  void update({
    required bool supported,
    required List<ChatMessage> messages,
    required List<JamChatPending> outbox,
    required bool Function(ChatMessage message) isOwnSend,
    required String selfPeerId,
    required Set<String> ownPeerIds,
    required String selfName,
    required JamChatSendBlock sendBlock,
    List<ChatMessage> arrived = const [],
    String? Function(ChatMessage message)? ownNonceOf,
    List<JamChatEntry> extraPending = const [],
    bool Function(String from)? hidden,
    JamChatMedia? Function(ChatAttachment? media, String? nonce)? mediaOf,
    bool voiceSupported = false,
    bool canPlayVoice = false,
    JamVoiceBlock voiceBlock = JamVoiceBlock.unsupported,
  }) {
    if (state.isReleased) return;
    if (!supported) {
      state.value = JamChatState(
        supported: false,
        sendBlock: sendBlock,
        canPlayVoice: canPlayVoice,
        voiceBlock: voiceBlock,
      );
      return;
    }
    final media = mediaOf ?? _defaultMedia;
    bool isHidden(String from) =>
        hidden != null && !ownPeerIds.contains(from) && hidden(from);
    final pending = <(int, JamChatEntry)>[
      for (final p in outbox)
        (
          p.createdAtMs,
          JamChatEntry(
            key: 'n:${p.nonce}',
            kind: p.kind,
            from: selfPeerId,
            name: selfName,
            at: DateTime.fromMillisecondsSinceEpoch(p.createdAtMs),
            text: p.kind == ChatMessage.voiceKind && p.text.isEmpty
                ? null
                : p.text,
            delivery: p.failed
                ? JamChatDelivery.failed
                : JamChatDelivery.sending,
            mine: true,
            media: p.kind == ChatMessage.textKind
                ? null
                : media(p.media, p.nonce),
          ),
        ),
      for (final e in extraPending) (e.at?.millisecondsSinceEpoch ?? 0, e),
    ];
    if (extraPending.isNotEmpty) {
      // Stable by time: the outbox keeps its order, an engine-held entry
      // goes where its time puts it.
      mergeSort(pending, compare: (a, b) => a.$1.compareTo(b.$1));
    }
    final entries = <JamChatEntry>[
      for (final m in messages)
        if (!isHidden(m.from))
          _entryOf(m, isOwnSend(m), ownPeerIds, media, ownNonceOf),
      for (final p in pending) p.$2,
    ];
    // Unsent ones are this side's own and never count; the cap is the
    // log's (500), so only the outbox can take it past — trim the oldest.
    final excess = entries.length - 500;
    if (excess > 0) entries.removeRange(0, excess);
    if (visible && messages.isNotEmpty && messages.last.id > _lastSeenId) {
      _lastSeenId = messages.last.id;
    }
    var unread = 0;
    if (!visible) {
      for (final m in messages) {
        if (m.id > _lastSeenId &&
            !ownPeerIds.contains(m.from) &&
            !isHidden(m.from)) {
          unread++;
        }
      }
    }
    state.value = JamChatState(
      supported: true,
      entries: List.unmodifiable(entries),
      unread: unread,
      sendBlock: sendBlock,
      voiceSupported: voiceSupported,
      canPlayVoice: canPlayVoice,
      voiceBlock: voiceBlock,
    );
    if (_arrivals.isClosed) return;
    for (final m in arrived) {
      if (ownPeerIds.contains(m.from) || isHidden(m.from)) continue;
      _arrivals.add(_entryOf(m, false, ownPeerIds, media, null));
    }
  }

  static JamChatMedia? _defaultMedia(ChatAttachment? media, String? nonce) =>
      media == null
      ? null
      : JamChatMedia(
          id: media.id,
          mime: media.mime,
          sizeBytes: media.sizeBytes,
          durationUs: media.durationUs,
        );

  /// The entry [key] names in the current state, or null.
  JamChatEntry? entryByKey(String key) {
    for (final entry in state.value.entries) {
      if (entry.key == key) return entry;
    }
    return null;
  }

  static JamChatEntry _entryOf(
    ChatMessage m,
    bool ownSend,
    Set<String> ownPeerIds,
    JamChatMedia? Function(ChatAttachment? media, String? nonce) mediaOf,
    String? Function(ChatMessage message)? ownNonceOf,
  ) {
    final nonce = ownSend ? (m.nonce ?? ownNonceOf?.call(m)) : null;
    return JamChatEntry(
      key: nonce != null ? 'n:$nonce' : 'm:${m.id}',
      id: m.id,
      kind: m.kind,
      from: m.from,
      name: m.name,
      at: m.atMs == null ? null : DateTime.fromMillisecondsSinceEpoch(m.atMs!),
      // A host from before the filter posts text as it came.
      text: switch (m.text) {
        final text? when m.kind == ChatMessage.textKind => ChatFilter.mask(
          text,
        ),
        final text => text,
      },
      delivery: JamChatDelivery.sent,
      mine: ownPeerIds.contains(m.from),
      media: m.kind == ChatMessage.textKind ? null : mediaOf(m.media, nonce),
    );
  }

  /// Drops the conversation (the session is over) and releases [state]
  /// and [arrivals]; [state] keeps an empty, ended value readable.
  Future<void> dispose({required bool supported}) async {
    if (!state.isReleased) {
      state.value = JamChatState(
        supported: supported,
        sendBlock: JamChatSendBlock.ended,
        voiceSupported: state.value.voiceSupported,
        canPlayVoice: state.value.canPlayVoice,
        voiceBlock: JamVoiceBlock.ended,
      );
      state.dispose();
    }
    await _arrivals.close();
  }
}
