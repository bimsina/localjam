/// The client side of the room chat (PROTOCOL.md §6.7, protocol 1.4; voice
/// messages §6.8, protocol 1.5) as a
/// pure state machine: what this side holds of the conversation, what it is
/// still sending, and how a (re)join's backlog and the host's broadcasts
/// change both. No I/O and no timers — the guest session, the engines and
/// the CLI drive it.
library;

import 'package:meta/meta.dart';

import '../protocol/messages.dart';

/// A message this side sent (or is about to send) and has not seen posted
/// yet: one entry of [JamChatLog.outbox], keyed by its [nonce].
@immutable
class JamChatPending {
  const JamChatPending({
    required this.nonce,
    required this.text,
    this.kind = ChatMessage.textKind,
    required this.createdAtMs,
    this.failed = false,
    this.transmissions = 0,
    this.media,
  });

  /// The nonce the send carries, every time it is sent (§6.7).
  final String nonce;

  /// The normalized text (for a voice message, whatever the UI shows until
  /// the host's fallback arrives; the host ignores it, §6.8).
  final String text;

  final String kind;

  /// A voice message's attachment as the host answered its upload (§6.8,
  /// protocol 1.5): null until the upload landed (and for text). Set or
  /// replaced with [JamChatLog.setMedia] after a (re-)upload.
  final ChatAttachment? media;

  /// Local wall clock (epoch ms) when it was first queued: the time a UI
  /// shows while it is unsent.
  final int createdAtMs;

  /// Whether it is given up on (refused, timed out, the session ended)
  /// until it is sent again.
  final bool failed;

  /// How many times it went out on a connection. A transport bumps it
  /// ([JamChatLog.markTransmitted]); an engine's send timeout starts over
  /// on each.
  final int transmissions;

  JamChatPending _with({
    bool? failed,
    int? transmissions,
    ChatAttachment? media,
  }) => JamChatPending(
    nonce: nonce,
    text: text,
    kind: kind,
    createdAtMs: createdAtMs,
    failed: failed ?? this.failed,
    transmissions: transmissions ?? this.transmissions,
    media: media ?? this.media,
  );

  @override
  String toString() =>
      'JamChatPending($nonce${failed ? ', failed' : ''}, '
      'sent $transmissions×)';
}

/// What one side holds of the room chat (§6.7): the messages in id order,
/// capped at [maxMessages] (oldest dropped), and its own unsent ones in
/// send order.
///
/// Feed it every `welcome.chat` ([applyWelcome]) and every `chat`,
/// `chat_removed` and `chat_recredit` ([applyPosted], [applyRemoved],
/// [applyRecredit]); queue sends with [enqueue]. A posted message whose
/// nonce is one of [outbox]'s, from one of this side's peerIds, settles that
/// send.
class JamChatLog {
  JamChatLog({this.maxMessages = 500}) : assert(maxMessages > 0);

  /// The most messages held; past it the oldest go.
  final int maxMessages;

  Set<String>? _kinds;
  final List<ChatMessage> _messages = [];
  final List<JamChatPending> _outbox = [];
  final Set<String> _ownPeerIds = {};

  /// Every nonce [enqueue] ever queued whose message may still be held, so
  /// an own message keeps its own-send identity after its echo.
  final Set<String> _ownNonces = {};

  /// Whether the host speaks chat: the last welcome carried `chat`.
  bool get supported => _kinds != null;

  /// The kinds the host accepts (empty while not [supported]).
  Set<String> get kinds => _kinds ?? const {};

  /// The messages held, in id order.
  List<ChatMessage> get messages => List.unmodifiable(_messages);

  /// This side's unsent messages, in the order they were queued.
  List<JamChatPending> get outbox => List.unmodifiable(_outbox);

  /// Every peerId this side has held this session (its messages may carry
  /// any of them until a re-credit, §6.7).
  Set<String> get ownPeerIds => Set.unmodifiable(_ownPeerIds);

  /// The highest id held, or 0 when none is.
  int get lastId => _messages.isEmpty ? 0 : _messages.last.id;

  /// The held message with [id], or null.
  ChatMessage? messageById(int id) {
    final index = _indexOf(id);
    return index < 0 ? null : _messages[index];
  }

  /// The unsent message with [nonce], or null.
  JamChatPending? pendingByNonce(String nonce) {
    for (final pending in _outbox) {
      if (pending.nonce == nonce) return pending;
    }
    return null;
  }

  /// Whether [message] is one this side sent through [enqueue]: its nonce
  /// is one this log queued, and it comes from one of [ownPeerIds].
  bool isOwnSend(ChatMessage message) {
    final nonce = message.nonce;
    return nonce != null &&
        _ownNonces.contains(nonce) &&
        _ownPeerIds.contains(message.from);
  }

  /// Merges a (re)join's `welcome.chat` (§6.7 "Rejoining") as [selfPeerId]:
  /// held messages with an id below the backlog's first are kept (the host
  /// let them go; that does not make them unsaid), everything from that id
  /// on is replaced by the backlog (an id held there that the backlog lacks
  /// was removed meanwhile), and an empty backlog leaves none. Then the
  /// outbox is settled: a send whose nonce the backlog carries arrived.
  ///
  /// A null [backlog] — a host without chat — leaves the log unsupported
  /// and empty.
  void applyWelcome(ChatBacklog? backlog, {required String selfPeerId}) {
    _ownPeerIds.add(selfPeerId);
    if (backlog == null) {
      _kinds = null;
      _messages.clear();
      _ownNonces.retainAll({for (final p in _outbox) p.nonce});
      return;
    }
    _kinds = Set.unmodifiable(backlog.kinds);
    final incoming = _sortedUnique(backlog.messages);
    if (incoming.isEmpty) {
      _messages.clear();
    } else {
      final first = incoming.first.id;
      _messages
        ..removeWhere((m) => m.id >= first)
        ..addAll(incoming);
    }
    _trim();
    for (final message in _messages) {
      _settle(message);
    }
    _forgetUnheldNonces();
  }

  /// Applies one `chat` broadcast. True when [message] is new to this log;
  /// false for one already held (a re-delivery: the host answering a
  /// repeated nonce, §6.7), which still settles its send.
  bool applyPosted(ChatMessage message) {
    _settle(message);
    final index = _indexOf(message.id);
    if (index >= 0) return false;
    if (_messages.length >= maxMessages && message.id < _messages.first.id) {
      return false; // Older than everything kept, with no room: not held.
    }
    final at = _insertionPoint(message.id);
    _messages.insert(at, message);
    _trim();
    return true;
  }

  /// Applies one `chat_removed`; returns the ids that were held. [nonces]
  /// (the host's answer to a repeated nonce whose message is gone, §6.7)
  /// settles those unsent messages: they were sent, and are gone since.
  List<int> applyRemoved(
    Iterable<int> ids, {
    Iterable<String> nonces = const [],
  }) {
    final settled = nonces.toSet();
    if (settled.isNotEmpty) {
      _outbox.removeWhere((p) => settled.contains(p.nonce));
      _ownNonces.removeAll(settled);
    }
    final removed = <int>[];
    for (final id in ids) {
      final index = _indexOf(id);
      if (index < 0) continue;
      final message = _messages.removeAt(index);
      removed.add(id);
      _forgetNonceOf(message);
    }
    return removed;
  }

  /// Applies one `chat_recredit`: every held message whose `from` is in
  /// [from] now carries [to]. True when anything changed.
  bool applyRecredit(Iterable<String> from, String to) {
    final old = from.toSet()..remove(to);
    if (old.isEmpty) return false;
    var changed = false;
    for (var i = 0; i < _messages.length; i++) {
      if (old.contains(_messages[i].from)) {
        _messages[i] = _messages[i].copyWith(from: to);
        changed = true;
      }
    }
    return changed;
  }

  /// Queues [text] (already normalized) for sending under [nonce] — or, for
  /// a nonce already in the outbox, sends that one again: no longer
  /// failed, its original text and kind kept. A voice message (§6.8) is
  /// queued with `kind: ChatMessage.voiceKind` and its [media] once
  /// uploaded; a [media] given for a nonce already queued replaces the one
  /// held (a re-upload). Returns the entry.
  JamChatPending enqueue({
    required String nonce,
    required String text,
    String kind = ChatMessage.textKind,
    required int createdAtMs,
    ChatAttachment? media,
  }) {
    final index = _outbox.indexWhere((p) => p.nonce == nonce);
    if (index >= 0) {
      return _outbox[index] = _outbox[index]._with(failed: false, media: media);
    }
    final pending = JamChatPending(
      nonce: nonce,
      text: text,
      kind: kind,
      createdAtMs: createdAtMs,
      media: media,
    );
    _outbox.add(pending);
    _ownNonces.add(nonce);
    return pending;
  }

  /// Sets the attachment of [nonce]'s unsent voice message (§6.8): after
  /// its upload, or a re-upload when the host answered `media_gone`.
  /// Nothing else about it changes. False when it is not in the outbox.
  bool setMedia(String nonce, ChatAttachment media) =>
      _update(nonce, (p) => p._with(media: media));

  /// Counts one transmission of [nonce]'s send. False when it is not
  /// in the outbox.
  bool markTransmitted(String nonce) =>
      _update(nonce, (p) => p._with(transmissions: p.transmissions + 1));

  /// Gives [nonce]'s send up (refused, timed out). False when it is not in
  /// the outbox or already failed.
  bool markFailed(String nonce) {
    final pending = pendingByNonce(nonce);
    if (pending == null || pending.failed) return false;
    return _update(nonce, (p) => p._with(failed: true));
  }

  /// Gives every unsent message up (the session ended). True when any
  /// changed.
  bool failAll() {
    var changed = false;
    for (var i = 0; i < _outbox.length; i++) {
      if (_outbox[i].failed) continue;
      _outbox[i] = _outbox[i]._with(failed: true);
      changed = true;
    }
    return changed;
  }

  /// Drops [nonce]'s unsent message. Its nonce stays known, so an echo of
  /// a copy that already reached the host still reads as this side's own.
  bool discard(String nonce) {
    final before = _outbox.length;
    _outbox.removeWhere((p) => p.nonce == nonce);
    return _outbox.length != before;
  }

  /// Forgets everything (the session is over and dropped).
  void clear() {
    _kinds = null;
    _messages.clear();
    _outbox.clear();
    _ownNonces.clear();
  }

  // --- Internals -----------------------------------------------------------

  bool _update(String nonce, JamChatPending Function(JamChatPending) change) {
    final index = _outbox.indexWhere((p) => p.nonce == nonce);
    if (index < 0) return false;
    _outbox[index] = change(_outbox[index]);
    return true;
  }

  /// Settles the send [message] answers, if it is one of this side's.
  void _settle(ChatMessage message) {
    final nonce = message.nonce;
    if (nonce == null || !_ownPeerIds.contains(message.from)) return;
    _outbox.removeWhere((p) => p.nonce == nonce);
  }

  void _trim() {
    final excess = _messages.length - maxMessages;
    if (excess <= 0) return;
    final dropped = _messages.sublist(0, excess);
    _messages.removeRange(0, excess);
    dropped.forEach(_forgetNonceOf);
  }

  void _forgetNonceOf(ChatMessage message) {
    final nonce = message.nonce;
    if (nonce == null) return;
    if (_outbox.any((p) => p.nonce == nonce)) return;
    _ownNonces.remove(nonce);
  }

  void _forgetUnheldNonces() {
    final keep = {
      for (final p in _outbox) p.nonce,
      for (final m in _messages)
        if (m.nonce != null) m.nonce!,
    };
    _ownNonces.retainAll(keep);
  }

  int _indexOf(int id) {
    var lo = 0;
    var hi = _messages.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final midId = _messages[mid].id;
      if (midId == id) return mid;
      if (midId < id) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return -1;
  }

  int _insertionPoint(int id) {
    var lo = 0;
    var hi = _messages.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_messages[mid].id < id) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// [messages] in id order, the last copy of a repeated id kept.
  static List<ChatMessage> _sortedUnique(List<ChatMessage> messages) {
    final byId = <int, ChatMessage>{for (final m in messages) m.id: m};
    return byId.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  }
}
