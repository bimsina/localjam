/// LocalJam self-healing guest session: owns successive [JamGuestClient]
/// connections and rides the PROTOCOL.md §3.3 reconnect path (`hello` with
/// `resumePeerId`) so consumers see one continuous session across drops.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:localjam_core/localjam_core.dart';
import 'package:meta/meta.dart';

import 'guest_client.dart';
import 'jam_ticker.dart';
import 'media_sink.dart';
import 'monotonic.dart';

/// Connection lifecycle of a [JamGuestSession].
enum JamConnectionState {
  /// A live [JamGuestClient] is connected to the host.
  connected,

  /// The connection dropped without a local close; reconnect attempts are
  /// running (§3.3).
  reconnecting,

  /// [JamGuestSession.close] was called. Terminal.
  closed,

  /// The session is over and no retry can bring it back: the host answered
  /// with `reject` (e.g. `bad_token` after a host restart, `kicked`, or
  /// `version`), kicked this guest, or announced `session_ended` (§3.4).
  /// Terminal — see [JamGuestSession.hostEnded],
  /// [JamGuestSession.lastFatalError] and [JamGuestSession.lastRejectReason]
  /// for which it was.
  failed,
}

/// How the host answered a [JamGuestSession.requestReport] (§6.10).
enum JamReportAck {
  /// `report_received`: the host has it.
  received,

  /// `not_allowed`: the host takes no reports, or the target cannot be
  /// reported (the host, oneself, an id it never assigned, or none).
  notAllowed,

  /// `busy`: over the host's report rate; try again later.
  busy,

  /// No answer within 10 s.
  timeout,

  /// Not connected when asked, or the connection dropped before the
  /// answer.
  notConnected,
}

/// One Talk frame from the voice channel (§6.9), its talker resolved on the
/// socket that carried it (`voice_ready` / `voice_stream`).
@immutable
class JamVoiceInFrame {
  const JamVoiceInFrame(this.peerId, this.frame);

  final String peerId;
  final TalkFrame frame;

  @override
  String toString() =>
      'JamVoiceInFrame($peerId, stream ${frame.streamId} seq ${frame.seq})';
}

/// Exponential backoff schedule for [JamGuestSession] reconnect attempts:
/// `initialDelay * multiplier^attempt`, capped at [maxDelay], with
/// ±[jitterRatio] random jitter.
///
/// Subclass and override [delay] to observe or reshape the schedule (tests
/// use this to count attempts).
class JamBackoff {
  JamBackoff({
    this.initialDelay = const Duration(milliseconds: 500),
    this.multiplier = 2.0,
    this.maxDelay = const Duration(seconds: 10),
    this.jitterRatio = 0.2,
    Random? random,
  }) : assert(multiplier >= 1, 'multiplier must be >= 1'),
       assert(
         jitterRatio >= 0 && jitterRatio < 1,
         'jitterRatio must be in [0, 1)',
       ),
       _random = random ?? Random();

  /// Delay before the first reconnect attempt (default 500 ms).
  final Duration initialDelay;

  /// Growth factor per attempt (default ×2).
  final double multiplier;

  /// Upper bound on any delay (default 10 s).
  final Duration maxDelay;

  /// Uniform jitter as a fraction of the computed delay (default ±20 %).
  final double jitterRatio;

  final Random _random;

  /// The delay to wait before reconnect [attempt] (0-based).
  Duration delay(int attempt) {
    final capUs = maxDelay.inMicroseconds.toDouble();
    var us = initialDelay.inMicroseconds * pow(multiplier, attempt).toDouble();
    if (us > capUs) us = capUs;
    us *= 1 + jitterRatio * (2 * _random.nextDouble() - 1);
    return Duration(microseconds: us.clamp(0, capUs).round());
  }
}

/// A self-healing LocalJam guest session.
///
/// Wraps successive [JamGuestClient] connections behind one stable surface:
/// when the underlying connection drops without a local [close], the session
/// transitions to [JamConnectionState.reconnecting] and retries
/// [JamGuestClient.connect] with `resumePeerId` set to the last peerId
/// (§3.3), backing off per its [JamBackoff]. Retries continue indefinitely
/// until [close] or until the host answers `reject` — a reject means the
/// session is gone (e.g. `bad_token` from a restarted host), so the session
/// transitions to [JamConnectionState.failed] and stops.
///
/// A connection that goes silent is dropped by the client's liveness
/// watchdog (§3.3) and handled exactly like any other drop. Whether the host
/// said it was going away first is [hostAway] — the difference between "the
/// host's phone is asleep" and "the host is gone", which only the layer
/// above can turn into a timeout.
///
/// The streams ([states], [playlistUpdates], [peerEvents]) are continuous
/// across reconnects: each is one broadcast stream re-piped from every new
/// client. On a successful resume the fresh `welcome` snapshot and playlist
/// are re-emitted so consumers converge. The host may hand back the same
/// peerId (resume within grace) or a fresh one (grace expired) — the session
/// adopts whichever the new `welcome` carries.
class JamGuestSession {
  JamGuestSession._(
    this._joinUri,
    this._clientName,
    this._clientKind,
    this._caps,
    this._pingInterval,
    this._connectTimeout,
    this._backoff,
    this._clientId,
    this._livenessTimeout,
    this._mediaTimeout,
    this._localClockUs,
    JamGuestClient client,
  ) {
    _hostAway = client.hostAway;
    _catalog = client.catalog;
    _adopt(client);
    _adoptVoice(client);
  }

  /// Connects a first [JamGuestClient] to [joinUri] (either join form, §1)
  /// and wraps it in a
  /// session. Errors from this initial connect ([JamRejectedException],
  /// `JamTransportException` — natively a `SocketException` — ...)
  /// propagate to the caller unchanged.
  ///
  /// [backoff] shapes the reconnect schedule (defaults: 500 ms, ×2, cap 10 s,
  /// jitter). The remaining parameters (`localClockUs` included) are
  /// forwarded to every [JamGuestClient.connect], initial and reconnect
  /// alike.
  static Future<JamGuestSession> connect(
    Uri joinUri, {
    String clientName = 'guest',
    String clientKind = 'dart',
    List<String> caps = const ['audio'],
    Duration pingInterval = const Duration(seconds: 2),
    Duration connectTimeout = const Duration(seconds: 5),
    JamBackoff? backoff,
    String? clientId,
    Duration? livenessTimeout,
    Duration mediaTimeout = const Duration(seconds: 10),
    int Function()? localClockUs,
  }) async {
    final client = await JamGuestClient.connect(
      joinUri,
      clientName: clientName,
      clientKind: clientKind,
      caps: caps,
      pingInterval: pingInterval,
      connectTimeout: connectTimeout,
      clientId: clientId,
      livenessTimeout: livenessTimeout,
      mediaTimeout: mediaTimeout,
      localClockUs: localClockUs,
    );
    return JamGuestSession._(
      joinUri,
      clientName,
      clientKind,
      caps,
      pingInterval,
      connectTimeout,
      backoff ?? JamBackoff(),
      clientId,
      livenessTimeout,
      mediaTimeout,
      localClockUs,
      client,
    );
  }

  final Uri _joinUri;
  final String _clientName;
  final String _clientKind;
  final List<String> _caps;
  final Duration _pingInterval;
  final Duration _connectTimeout;
  final JamBackoff _backoff;
  final String? _clientId;
  final Duration? _livenessTimeout;
  final Duration _mediaTimeout;
  final int Function()? _localClockUs;

  late JamGuestClient _client;
  List<StreamSubscription<Object?>> _clientSubs = const [];

  bool _hostAway = false;
  RejectReason? _lastRejectReason;

  CatalogSummary? _catalog;

  /// The last catalog listing fetched (§6.6), by the rev it was served at.
  ({int rev, List<CatalogEntry> items})? _catalogCache;

  /// A [fetchCatalog] under way, shared by concurrent callers.
  Future<List<CatalogEntry>>? _catalogFetch;

  /// The [catalog] rev the current round of [_catalogFetch] fetches for.
  int? _catalogFetchRev;

  JamConnectionState _state = JamConnectionState.connected;

  Timer? _retryTimer;
  Completer<void>? _retryWake;

  // --- Chat (§6.7) ---

  /// The room chat across every connection of this session: messages kept
  /// through rejoins (§6.7 merge rule) and this side's unsent ones.
  final JamChatLog _chatLog = JamChatLog();

  /// Nonces sent on the CURRENT connection; cleared on every adopt, so a
  /// reconnect sends again whatever its welcome did not settle.
  final Set<String> _chatSentOn = {};

  /// This side's own pacing of chat sends, kept a little under the host's
  /// chat rate (1/s, bursts of 5, §9.1) so an honest burst — messages
  /// queued while reconnecting, say — is never answered `busy`. Fresh per
  /// connection, like the host's.
  _ChatPacer _chatPacer = _ChatPacer();
  Timer? _chatPumpTimer;

  final StreamController<JamChatChange> _chatChanges =
      StreamController<JamChatChange>.broadcast();

  /// Voice sends whose attachment the host said is gone (`media_gone`)
  /// once already: a second time fails them (§6.8).
  final Set<String> _mediaGoneSeen = {};

  /// Voice sends waiting for [attachChatMedia] after a `media_gone`: not
  /// sent again until then.
  final Set<String> _awaitingMedia = {};

  final StreamController<String> _chatMediaNeeded =
      StreamController<String>.broadcast();

  // --- Voice (§6.9, §6.10) ---

  /// The voice channel of the current connection, once bound.
  JamVoiceChannel? _voice;

  /// Bumped whenever the current connection changes or the session ends:
  /// an open or a retry of an older generation is dropped.
  int _voiceGeneration = 0;
  int _voiceAttempt = 0;
  Timer? _voiceRetryTimer;

  /// The voice channel's reopen schedule (§6.9): 0.5 s up to 5 s.
  final JamBackoff _voiceBackoff = JamBackoff(
    maxDelay: const Duration(seconds: 5),
  );

  final StreamController<void> _talkChanges =
      StreamController<void>.broadcast();
  final StreamController<bool> _voiceReadyChanges =
      StreamController<bool>.broadcast();
  final StreamController<JamVoiceInFrame> _talkFrames =
      StreamController<JamVoiceInFrame>.broadcast();

  /// `talk_start` nonces of the current connection: an error carrying one
  /// is no chat send's.
  final Set<String> _talkNonces = {};

  /// Reports waiting for their answer, by nonce.
  final Map<String, Completer<JamReportAck>> _reportWaiters = {};

  /// How long a report waits for its answer.
  static const Duration reportTimeout = Duration(seconds: 10);

  final StreamController<JamConnectionState> _connStates =
      StreamController<JamConnectionState>.broadcast();
  final StreamController<PlaybackSnapshot> _states =
      StreamController<PlaybackSnapshot>.broadcast();
  final StreamController<List<MediaItem>> _playlists =
      StreamController<List<MediaItem>>.broadcast();
  final StreamController<JamPeerEvent> _peerEvents =
      StreamController<JamPeerEvent>.broadcast();
  final StreamController<JamPermissions> _permissionUpdates =
      StreamController<JamPermissions>.broadcast();
  final StreamController<ErrorMessage> _errors =
      StreamController<ErrorMessage>.broadcast();
  final StreamController<bool> _hostAwayChanges =
      StreamController<bool>.broadcast();
  final StreamController<CatalogSummary?> _catalogChanges =
      StreamController<CatalogSummary?>.broadcast();

  // --- Connection state ------------------------------------------------------

  /// The current connection state.
  JamConnectionState get connectionState => _state;

  /// Every state transition after subscription ([connectionState] is the
  /// current value; the initial [JamConnectionState.connected] is not
  /// replayed).
  Stream<JamConnectionState> get connectionStates => _connStates.stream;

  // --- Mirrored JamGuestClient surface ----------------------------------------
  //
  // Getters delegate to the current (possibly just-dropped) client, whose
  // last-known values remain readable while reconnecting.

  /// This guest's peerId from the latest `welcome` (§3.1). While
  /// reconnecting: the last peerId, which is also what resume attempts carry.
  String get selfPeerId => _client.selfPeerId;

  /// The session id from the latest `welcome` (§3.1).
  String get sessionId => _client.sessionId;

  /// The session name from the latest `welcome` (§3.1).
  String get sessionName => _client.sessionName;

  /// The most recent authoritative playback snapshot (§5.1).
  PlaybackSnapshot get snapshot => _client.snapshot;

  /// Authoritative state broadcasts (§5.1), continuous across reconnects.
  /// After a resume the fresh `welcome` snapshot is re-emitted.
  Stream<PlaybackSnapshot> get states => _states.stream;

  /// The current playlist (§6.1).
  List<MediaItem> get playlist => _client.playlist;

  /// Playlist broadcasts (§6.1), continuous across reconnects. After a
  /// resume the fresh `welcome` playlist is re-emitted.
  Stream<List<MediaItem>> get playlistUpdates => _playlists.stream;

  /// Other peers currently in the session (last known while reconnecting).
  /// Always the CURRENT connection's roster — a resume starts from the fresh
  /// `welcome`, never from a union with what the dead connection remembered.
  List<PeerInfo> get peers => _client.peers;

  /// The host as a person (§3.1 `welcome.host`), or null when the host sent
  /// none.
  PeerInfo? get hostPeer => _client.hostPeer;

  /// Whether the host announced a deliberate end (§3.4) before the current
  /// connection closed — the difference between "the room is over" and "the
  /// host fell off the network", which otherwise costs a long timeout to
  /// tell apart.
  bool get hostEnded => _client.sessionEnded != null;

  /// Presence changes (§3.2), continuous across reconnects.
  Stream<JamPeerEvent> get peerEvents => _peerEvents.stream;

  /// The room's permission document (§5.6; last known while reconnecting).
  JamPermissions get permissions => _client.permissions;

  /// Permission-document broadcasts (§5.6), continuous across reconnects.
  /// After a resume the fresh `welcome` document is re-emitted.
  Stream<JamPermissions> get permissionUpdates => _permissionUpdates.stream;

  /// This guest's own effective capabilities (§5.6).
  Set<JamCapability> get myCapabilities => _client.myCapabilities;

  /// Host error reports (§8), continuous across reconnects.
  Stream<ErrorMessage> get errors => _errors.stream;

  /// The fatal error that ended the session, if any (§5.6/§8) — set when the
  /// session lands in [JamConnectionState.failed] because of one (a kick).
  ErrorMessage? get lastFatalError => _client.lastFatalError;

  /// The reason the host gave when it refused a reconnect (§3.1), if that is
  /// what landed the session in [JamConnectionState.failed]: `bad_token`
  /// after a host restart, `kicked` for a device kicked earlier, `version`,
  /// `full`, or a reason from a later version (`unknown`). Null otherwise.
  RejectReason? get lastRejectReason => _lastRejectReason;

  /// Whether the host last said it is away (§3.5) — kept through a drop and
  /// the reconnect attempts that follow, which is exactly when it matters:
  /// a guest reconnecting to a host that announced a nap should wait for it
  /// far longer than for one that simply vanished. Updated by every
  /// `host_status` and by the `welcome` of each reconnect.
  bool get hostAway => _hostAway;

  /// Changes to [hostAway], continuous across reconnects (§3.5).
  Stream<bool> get hostAwayChanges => _hostAwayChanges.stream;

  /// The host's catalog (§6.6): its `rev` and how many songs it offers, or
  /// null while it offers none. Kept through a drop; every reconnect's
  /// `welcome` says again.
  CatalogSummary? get catalog => _catalog;

  /// Changes to [catalog], continuous across reconnects (§6.6): a newer
  /// `rev` (fetch the listing again — [fetchCatalog] knows), the catalog
  /// appearing, or it going away (null).
  Stream<CatalogSummary?> get catalogChanges => _catalogChanges.stream;

  /// The host's catalog listing (§6.6), fetched over the media plane only
  /// when [catalog]'s rev is newer than the last listing fetched; concurrent
  /// calls share one request. Empty when the host offers no catalog (or
  /// turned it off meanwhile). Search and filtering are the caller's.
  ///
  /// What it returns is never older than the [catalog] rev known when it
  /// was called: a fetch that is overtaken by a newer `catalog` broadcast
  /// while it is under way fetches again (a few rounds at most, for a host
  /// whose library keeps changing), and callers joining it get the newer
  /// listing too.
  ///
  /// Throws [StateError] unless connected, and otherwise as
  /// [JamGuestClient.fetchCatalogListing] does.
  Future<List<CatalogEntry>> fetchCatalog() {
    _ensureConnected();
    final summary = _catalog;
    if (summary == null) {
      _catalogCache = null;
      return Future.value(const []);
    }
    final cached = _catalogCache;
    if (cached != null && cached.rev >= summary.rev) {
      return Future.value(cached.items);
    }
    final inFlight = _catalogFetch;
    if (inFlight != null) {
      final fetchingFor = _catalogFetchRev;
      if (fetchingFor == null || fetchingFor >= summary.rev) return inFlight;
      // Under way for an older rev: it catches up when its round ends,
      // unless that was its last — so ask again once it is done.
      return inFlight.then(
        (_) => fetchCatalog(),
        onError: (Object _) => fetchCatalog(),
      );
    }
    final fetch = _fetchCatalogFresh();
    _catalogFetch = fetch;
    unawaited(
      fetch.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_catalogFetch, fetch)) _catalogFetch = null;
      }),
    );
    return fetch;
  }

  /// Rounds of `GET /catalog` one [fetchCatalog] may spend catching up
  /// with `catalog` broadcasts that arrive while it is under way.
  static const int _maxCatalogFetchRounds = 4;

  Future<List<CatalogEntry>> _fetchCatalogFresh() async {
    for (var round = 1; ; round++) {
      // The rev this round fetches for: a broadcast newer than it, seen by
      // the time the listing arrives, means the listing may be stale.
      final wanted = _catalog?.rev;
      if (wanted == null) {
        _catalogCache = null;
        return const <CatalogEntry>[];
      }
      _catalogFetchRev = wanted;
      final listing = await _client.fetchCatalogListing();
      if (listing == null) {
        _catalogCache = null;
        return const <CatalogEntry>[];
      }
      final held = _catalogCache;
      if (held == null || listing.rev >= held.rev) {
        _catalogCache = (rev: listing.rev, items: listing.items);
      }
      final now = _catalog;
      if (now == null) {
        // Turned off while the listing was on its way.
        _catalogCache = null;
        return const <CatalogEntry>[];
      }
      if (listing.rev >= now.rev || round >= _maxCatalogFetchRounds) {
        return listing.items;
      }
    }
  }

  /// Asks the host to add its catalog entries [catalogIds] to the queue
  /// (§6.6; see [JamGuestClient.requestCatalogAdd]). Throws [StateError]
  /// unless connected.
  Future<void> requestCatalogAdd(List<String> catalogIds) {
    _ensureConnected();
    return _client.requestCatalogAdd(catalogIds);
  }

  /// The cover of catalog entry [catalogId] (§6.6), or null when it has
  /// none; through the same connection bound as every media-plane request
  /// (see [JamGuestClient.fetchCatalogArtwork]). Throws [StateError] unless
  /// connected.
  Future<Uint8List?> fetchCatalogArtwork(String catalogId) {
    _ensureConnected();
    return _client.fetchCatalogArtwork(catalogId);
  }

  // --- Chat (§6.7) -------------------------------------------------------------

  /// The name this session joins under (`hello.clientName`, §3.1): what the
  /// host stamps on this side's chat messages.
  String get clientName => _clientName;

  /// The room chat (§6.7, protocol 1.4): the kinds the host accepts and the
  /// messages this session holds, in id order — kept across reconnects by
  /// the §6.7 merge rule (messages the host let go stay; removed ones go).
  /// Null when the host has no chat (no `welcome.chat`, every host before
  /// 1.4): show none, send none.
  ChatBacklog? get chat => _chatLog.supported
      ? ChatBacklog(kinds: _chatLog.kinds, messages: _chatLog.messages)
      : null;

  /// This side's messages not seen posted yet, in send order: sending, or
  /// [JamChatPending.failed].
  List<JamChatPending> get chatOutbox => _chatLog.outbox;

  /// Every peerId this session has held (§6.7): a chat message from any of
  /// them is this device's, whether or not the host re-credited it.
  Set<String> get chatOwnPeerIds => _chatLog.ownPeerIds;

  /// Whether [message] is one this session sent ([requestChatSend]).
  bool isOwnChatSend(ChatMessage message) => _chatLog.isOwnSend(message);

  /// Every change to [chat] or [chatOutbox], continuous across reconnects.
  Stream<JamChatChange> get chatChanges => _chatChanges.stream;

  /// Sends [text] to the room chat under [nonce] (§6.7) — now when
  /// connected (paced a little under the host's chat rate), otherwise as
  /// soon as a reconnect's welcome is settled. Again with the nonce of a
  /// [JamChatPending.failed] entry it sends that one again (its original
  /// text). Until its own message comes back it stays in [chatOutbox]; a
  /// refusal answering it (an `error` carrying its nonce) marks it failed.
  /// After each reconnect what the welcome's backlog does not carry is sent
  /// again with the same nonce — which the host posts at most once — or,
  /// when this side can no longer send it, marked failed.
  ///
  /// Throws [ArgumentError] for an invalid nonce ([ChatText.isValidNonce])
  /// and [StateError] once the session is [JamConnectionState.closed] or
  /// [JamConnectionState.failed]. [text] should be normalized already.
  ///
  /// A voice message (§6.8) is [kind] `"voice"` with the [media] uploaded
  /// for it ([uploadChatMedia]); without one yet it waits in [chatOutbox]
  /// until [attachChatMedia]. When the host answers `media_gone` the first
  /// time, its nonce comes out on [chatMediaNeeded] (upload again, then
  /// [attachChatMedia]); a second time fails it.
  Future<void> requestChatSend({
    required String text,
    required String nonce,
    String kind = ChatMessage.textKind,
    ChatAttachment? media,
  }) async {
    if (!ChatText.isValidNonce(nonce)) {
      throw ArgumentError.value(nonce, 'nonce', 'not a valid chat nonce');
    }
    if (_state == JamConnectionState.closed ||
        _state == JamConnectionState.failed) {
      throw StateError('Session is ${_state.name}');
    }
    _chatLog.enqueue(
      nonce: nonce,
      text: text,
      kind: kind,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      media: media,
    );
    _chatSentOn.remove(nonce); // Sent again, even on this connection.
    if (media != null) _awaitingMedia.remove(nonce);
    _emitChatChange();
    _pumpChat();
  }

  /// Gives the unsent voice message [nonce] the attachment [media] —
  /// uploaded again after a `media_gone` ([chatMediaNeeded]), or for the
  /// first time — and sends it (again) with the same nonce. False when
  /// [nonce] is not in [chatOutbox].
  bool attachChatMedia(String nonce, ChatAttachment media) {
    if (!_chatLog.setMedia(nonce, media)) return false;
    _awaitingMedia.remove(nonce);
    _chatSentOn.remove(nonce);
    _emitChatChange();
    _pumpChat();
    return true;
  }

  /// The nonce of each unsent voice message the host answered `media_gone`
  /// for the first time (§6.8): upload its recording again and
  /// [attachChatMedia].
  Stream<String> get chatMediaNeeded => _chatMediaNeeded.stream;

  /// Uploads [bytes] as an attachment (§6.8; see
  /// [JamGuestClient.uploadChatMedia]). Throws [StateError] unless
  /// connected.
  Future<ChatAttachment> uploadChatMedia(
    Uint8List bytes, {
    String mime = ChatAttachment.voiceMime,
  }) {
    _ensureConnected();
    return _client.uploadChatMedia(bytes, mime: mime);
  }

  /// Fetches a voice message's recording (§6.8; see
  /// [JamGuestClient.fetchChatMedia]). Throws [StateError] unless
  /// connected.
  Future<Uint8List> fetchChatMedia(ChatAttachment media) {
    _ensureConnected();
    return _client.fetchChatMedia(media);
  }

  /// Asks the host to remove the chat message [chatId] for everyone (§6.7).
  /// Throws [StateError] unless connected.
  Future<void> requestChatRemove(int chatId) {
    _ensureConnected();
    return _client.requestChatRemove(chatId);
  }

  /// Gives up on the unsent message [nonce] (a send timeout): it is not
  /// sent again until [requestChatSend] repeats it. False when unknown or
  /// failed already.
  bool failChatSend(String nonce) {
    if (!_chatLog.markFailed(nonce)) return false;
    _emitChatChange();
    return true;
  }

  /// Gives up on every unsent message (the session ended).
  void failAllChatSends() {
    if (_chatLog.failAll()) _emitChatChange();
  }

  /// Drops the unsent message [nonce]. One that already reached the host
  /// may still be posted; its echo then shows it. False when unknown.
  bool discardChatSend(String nonce) {
    if (!_chatLog.discard(nonce)) return false;
    _emitChatChange();
    return true;
  }

  void _emitChatChange({List<ChatMessage> arrived = const []}) {
    // Voice bookkeeping lives no longer than its unsent message.
    bool settled(String nonce) => _chatLog.pendingByNonce(nonce) == null;
    _mediaGoneSeen.removeWhere(settled);
    _awaitingMedia.removeWhere(settled);
    if (!_chatChanges.isClosed) _chatChanges.add(JamChatChange._(arrived));
  }

  void _onChatEvent(JamChatEvent event) {
    switch (event.kind) {
      case JamChatEventKind.posted:
        final message = event.message!;
        final added = _chatLog.applyPosted(message);
        _emitChatChange(arrived: added ? [message] : const []);
      case JamChatEventKind.removed:
        final outbox = _chatLog.outbox.length;
        final removed = _chatLog.applyRemoved(event.ids, nonces: event.nonces);
        if (removed.isNotEmpty || _chatLog.outbox.length != outbox) {
          _emitChatChange();
        }
      case JamChatEventKind.recredited:
        if (_chatLog.applyRecredit(event.from, event.to!)) _emitChatChange();
    }
  }

  void _onClientError(ErrorMessage error) {
    // §6.7–§6.10/§8: a refusal carrying a nonce answers exactly the request
    // that sent it — a chat send, a talk start, or a report.
    final nonce = error.nonce;
    if (nonce != null) _routeRefusal(nonce, error);
    if (!_errors.isClosed) _errors.add(error);
  }

  void _routeRefusal(String nonce, ErrorMessage error) {
    final report = _reportWaiters.remove(nonce);
    if (report != null) {
      if (!report.isCompleted) {
        report.complete(
          error.code == ErrorCode.busy
              ? JamReportAck.busy
              : JamReportAck.notAllowed,
        );
      }
      return;
    }
    if (_talkNonces.remove(nonce)) return; // On [errors]: the caller's.
    final pending = _chatLog.pendingByNonce(nonce);
    if (error.code == ErrorCode.mediaGone &&
        pending != null &&
        pending.kind == ChatMessage.voiceKind &&
        !pending.failed &&
        _mediaGoneSeen.add(nonce)) {
      // §6.8: the host no longer holds the recording. Held back until it
      // is uploaded again; a second `media_gone` fails it.
      _awaitingMedia.add(nonce);
      if (!_chatMediaNeeded.isClosed) _chatMediaNeeded.add(nonce);
      return;
    }
    failChatSend(nonce);
  }

  /// Whether this side may send a [kind] message now (§5.6, §6.7, §6.8).
  bool _canSendChat(String kind) {
    final self = _client.selfPeerId;
    final permissions = _client.permissions;
    return _chatLog.supported &&
        _chatLog.kinds.contains(kind) &&
        permissions.allows(self, JamCapability.sendMessages) &&
        (kind != ChatMessage.voiceKind ||
            permissions.allows(self, JamCapability.sendVoice));
  }

  /// A welcome arrived on [client] (the first, or a reconnect's): merge its
  /// backlog (§6.7 "Rejoining"), settle what it carries, and give up on
  /// what this side can no longer send. What is left goes out again on
  /// the next [_pumpChat].
  void _adoptChat(JamGuestClient client) {
    _chatPumpTimer?.cancel();
    _chatPumpTimer = null;
    _chatSentOn.clear();
    _chatPacer = _ChatPacer();
    _chatLog.applyWelcome(client.chat, selfPeerId: client.selfPeerId);
    for (final pending in _chatLog.outbox) {
      if (!pending.failed && !_canSendChat(pending.kind)) {
        _chatLog.markFailed(pending.nonce);
      }
    }
    _emitChatChange();
  }

  /// Sends what is waiting, in order, as fast as the pacing allows.
  void _pumpChat() {
    _chatPumpTimer?.cancel();
    _chatPumpTimer = null;
    if (_state != JamConnectionState.connected) return;
    var changed = false;
    for (final pending in _chatLog.outbox) {
      if (pending.failed || _chatSentOn.contains(pending.nonce)) continue;
      final voice = pending.kind == ChatMessage.voiceKind;
      final media = pending.media;
      // A voice message goes once it has its attachment (§6.8).
      if (voice && (media == null || _awaitingMedia.contains(pending.nonce))) {
        continue;
      }
      if (!_chatLog.supported) {
        // A host without chat would ignore it: not sent, and never will be.
        _chatLog.markFailed(pending.nonce);
        changed = true;
        continue;
      }
      final wait = _chatPacer.take();
      if (wait > Duration.zero) {
        _chatPumpTimer = JamTicker.after(wait, _pumpChat);
        break;
      }
      _chatSentOn.add(pending.nonce);
      _chatLog.markTransmitted(pending.nonce);
      changed = true;
      if (voice) {
        _client.requestChatSendVoice(nonce: pending.nonce, mediaId: media!.id);
      } else {
        unawaited(
          _client.requestChatSend(
            text: pending.text,
            nonce: pending.nonce,
            kind: pending.kind,
          ),
        );
      }
    }
    if (changed) _emitChatChange();
  }

  // --- Talk (§6.9) and reports (§6.10) ------------------------------------------

  /// The host's Talk (§6.9) as the current connection knows it — its shape,
  /// bounds and floor — or null when the host offers none.
  TalkInfo? get talk => _client.talk;

  /// Fires when [talk] changes: every welcome, and every `talk` broadcast.
  Stream<void> get talkChanges => _talkChanges.stream;

  /// Whether the host takes reports (§6.10).
  bool get reportsSupported => _client.reportsSupported;

  /// Whether the voice channel (§6.9) is bound now: frames can be sent and
  /// received, and `talk_start` can be granted.
  bool get voiceReady => _voice != null;

  /// Changes to [voiceReady].
  Stream<bool> get voiceReadyChanges => _voiceReadyChanges.stream;

  /// The current connection's voice key (§6.9), for tests that play a
  /// second voice socket.
  @visibleForTesting
  String? get voiceKey => _client.voiceKey;

  /// Others' Talk frames as relayed (§6.9), continuous across voice
  /// sockets and reconnects.
  Stream<JamVoiceInFrame> get talkFrames => _talkFrames.stream;

  /// Sends one frame of this peer's stream (§6.9). False when the voice
  /// channel is not bound.
  bool sendTalkFrame(TalkFrame frame) => _voice?.send(frame) ?? false;

  /// Asks for the floor under [nonce] (§6.9; see
  /// [JamGuestClient.requestTalkStart]). The grant shows in [talk]; a
  /// refusal arrives on [errors] with [nonce] (and fails no chat send).
  /// Throws [StateError] unless connected.
  void requestTalkStart({required String nonce}) {
    _ensureConnected();
    _talkNonces.add(nonce);
    while (_talkNonces.length > 16) {
      _talkNonces.remove(_talkNonces.first);
    }
    _client.requestTalkStart(nonce: nonce);
  }

  /// Gives the floor back (§6.9). Nothing while not connected: the host
  /// releases the floor of a dropped connection itself.
  void requestTalkStop() {
    if (_state != JamConnectionState.connected) return;
    _client.requestTalkStop();
  }

  /// Reports the message [chatId], or the person [peerId] (§6.10), and
  /// answers how the host took it, within [reportTimeout]. Never throws.
  Future<JamReportAck> requestReport({
    int? chatId,
    String? peerId,
    JamReportReason? reason,
  }) {
    if (_state != JamConnectionState.connected) {
      return Future.value(JamReportAck.notConnected);
    }
    if (!_client.reportsSupported) {
      return Future.value(JamReportAck.notAllowed);
    }
    final nonce = ChatText.newNonce();
    final waiter = Completer<JamReportAck>();
    _reportWaiters[nonce] = waiter;
    final timer = JamTicker.after(reportTimeout, () {
      if (_reportWaiters.remove(nonce) != null && !waiter.isCompleted) {
        waiter.complete(JamReportAck.timeout);
      }
    });
    _client.requestReport(
      nonce: nonce,
      chatId: chatId,
      peerId: peerId,
      reason: reason,
    );
    return waiter.future.whenComplete(timer.cancel);
  }

  void _onReportAck(String nonce) {
    final waiter = _reportWaiters.remove(nonce);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(JamReportAck.received);
    }
  }

  /// The connection is gone: what waited for its answer gets none.
  void _failReportWaiters() {
    final waiters = List.of(_reportWaiters.values);
    _reportWaiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete(JamReportAck.notConnected);
    }
  }

  void _emitTalkChange() {
    if (!_talkChanges.isClosed) _talkChanges.add(null);
  }

  /// A new connection (or none): the old voice channel goes, and one is
  /// opened for [client] when its welcome offers Talk (§6.9).
  void _adoptVoice(JamGuestClient? client) {
    _voiceGeneration++;
    _voiceRetryTimer?.cancel();
    _voiceRetryTimer = null;
    _voiceAttempt = 0;
    _talkNonces.clear();
    _setVoice(null);
    if (client != null && client.talk != null && client.voiceKey != null) {
      unawaited(_openVoice(client, _voiceGeneration));
    }
  }

  void _setVoice(JamVoiceChannel? channel) {
    final old = _voice;
    _voice = channel;
    if (old != null && !identical(old, channel)) unawaited(old.close());
    if ((old != null) != (channel != null) && !_voiceReadyChanges.isClosed) {
      _voiceReadyChanges.add(channel != null);
    }
  }

  bool _voiceCurrent(JamGuestClient client, int generation) =>
      generation == _voiceGeneration &&
      identical(client, _client) &&
      _state == JamConnectionState.connected;

  Future<void> _openVoice(JamGuestClient client, int generation) async {
    final JamVoiceChannel channel;
    try {
      channel = await client.openVoiceChannel(timeout: _connectTimeout * 2);
    } catch (_) {
      if (_voiceCurrent(client, generation)) _retryVoice(client, generation);
      return;
    }
    if (!_voiceCurrent(client, generation)) {
      await channel.close();
      return;
    }
    _voiceAttempt = 0;
    _setVoice(channel);
    channel.events.listen(
      (event) {
        if (event is JamVoiceFrame && !_talkFrames.isClosed) {
          _talkFrames.add(JamVoiceInFrame(event.peerId, event.frame));
        }
      },
      onDone: () {
        if (!identical(_voice, channel)) return; // Replaced or closed.
        _setVoice(null);
        // §6.9: closed while the control connection stands — another, after
        // a short backoff, with the same key.
        if (_voiceCurrent(client, generation)) _retryVoice(client, generation);
      },
    );
  }

  void _retryVoice(JamGuestClient client, int generation) {
    _voiceRetryTimer?.cancel();
    final delay = _voiceBackoff.delay(_voiceAttempt++);
    _voiceRetryTimer = JamTicker.after(delay, () {
      if (_voiceCurrent(client, generation)) {
        unawaited(_openVoice(client, generation));
      }
    });
  }

  /// The CURRENT client's clock-offset estimator (§4). Replaced on every
  /// reconnect (a new connection re-runs the join burst).
  ClockSync get clock => _client.clock;

  /// Sends a fresh §4 ping burst on the current connection (see
  /// [JamGuestClient.resyncClock]) — after a device sleep, say. A no-op
  /// while not [JamConnectionState.connected]: every reconnect starts with
  /// a burst of its own.
  void resyncClock() {
    if (_state == JamConnectionState.connected) _client.resyncClock();
  }

  /// This guest's local clock (µs, arbitrary epoch): monotonic unless
  /// `connect(localClockUs:)` said otherwise.
  int get localNowUs => _client.localNowUs;

  /// The current session-clock time (§4). Throws [StateError] before the
  /// current client's clock is synchronized.
  int get sessionNowUs => _client.sessionNowUs;

  /// Asks the host to start playback (§5.2). Throws [StateError] unless
  /// [connectionState] is [JamConnectionState.connected].
  Future<void> requestPlay() {
    _ensureConnected();
    return _client.requestPlay();
  }

  /// Asks the host to pause playback (§5.2). Throws [StateError] unless
  /// connected.
  Future<void> requestPause() {
    _ensureConnected();
    return _client.requestPause();
  }

  /// Asks the host to seek to [positionUs] (§5.2). Throws [StateError]
  /// unless connected.
  Future<void> requestSeek(int positionUs) {
    _ensureConnected();
    return _client.requestSeek(positionUs);
  }

  /// Asks the host to select [mediaId] (§5.2): a playing room plays it from
  /// its start, a paused one cues it, and the current item stays as it is.
  /// Throws [StateError] unless connected.
  Future<void> requestSetMedia(String mediaId) {
    _ensureConnected();
    return _client.requestSetMedia(mediaId);
  }

  /// Asks the host to skip to the next queue item (§5.2). Throws
  /// [StateError] unless connected.
  Future<void> requestNext() {
    _ensureConnected();
    return _client.requestNext();
  }

  /// Asks the host to skip to the previous queue item (§5.2). Throws
  /// [StateError] unless connected.
  Future<void> requestPrevious() {
    _ensureConnected();
    return _client.requestPrevious();
  }

  /// Asks the host to move [mediaId] to queue position [toIndex] (§5.6).
  /// Throws [StateError] unless connected.
  Future<void> requestQueueMove(String mediaId, int toIndex) {
    _ensureConnected();
    return _client.requestQueueMove(mediaId, toIndex);
  }

  /// Asks the host to remove [mediaId] from the queue (§5.6). Throws
  /// [StateError] unless connected.
  Future<void> requestQueueRemove(String mediaId) {
    _ensureConnected();
    return _client.requestQueueRemove(mediaId);
  }

  /// Fetches media over the HTTP plane (§6.2) via the current client.
  /// Throws [StateError] unless connected.
  Future<Uint8List> fetchMedia(
    String mediaId, {
    void Function(double progress)? onProgress,
  }) {
    _ensureConnected();
    return _client.fetchMedia(mediaId, onProgress: onProgress);
  }

  /// Streams media over the HTTP plane into [sink] (§6.2) via the current
  /// client, verifying its sha256 on completion (see
  /// [JamGuestClient.fetchMediaToSink]). Throws [StateError] unless
  /// connected. Natively, `fetchMediaToFile` wraps this for a file.
  Future<void> fetchMediaToSink(
    String mediaId,
    JamMediaSink sink, {
    void Function(double progress)? onProgress,
    bool reportReady = true,
    int maxBytes = JamGuestClient.defaultMaxMediaBytes,
  }) {
    _ensureConnected();
    return _client.fetchMediaToSink(
      mediaId,
      sink,
      onProgress: onProgress,
      reportReady: reportReady,
      maxBytes: maxBytes,
    );
  }

  /// Fetches artwork bytes (`GET /artwork/{artworkId}`, §6.5) via the
  /// current client. Throws [StateError] unless connected.
  Future<Uint8List> fetchArtwork(String artworkId) {
    _ensureConnected();
    return _client.fetchArtwork(artworkId);
  }

  /// Uploads [length] bytes from [body] to the host as [name] (`POST
  /// /media`, §6.4) via the current client (see
  /// [JamGuestClient.uploadMediaStream]). Throws [StateError] unless
  /// connected. Natively, `uploadMedia` wraps this for a file.
  Future<MediaItem> uploadMediaStream(
    Stream<List<int>> body, {
    required int length,
    required String name,
    required MediaKind kind,
    String mime = 'application/octet-stream',
    int? durationUs,
    void Function(double progress)? onProgress,
  }) {
    _ensureConnected();
    return _client.uploadMediaStream(
      body,
      length: length,
      name: name,
      kind: kind,
      mime: mime,
      durationUs: durationUs,
      onProgress: onProgress,
    );
  }

  /// Sends a §6.3 `media_status` report directly via the current client
  /// (see [JamGuestClient.sendMediaStatus]) — e.g. for a prefetch cache hit
  /// that never touched the network.
  ///
  /// Unlike [requestPlay] and friends, this is close-tolerant rather than
  /// strict: while not [JamConnectionState.connected] (mid-reconnect,
  /// failed, or closed) it is silently dropped instead of throwing
  /// [StateError]. That matches [JamGuestClient]'s own transport-level send
  /// semantics (a message that can't reach the wire is just dropped, not an
  /// error) and suits the caller this exists for — a background prefetch
  /// loop that re-evaluates readiness on every playlist/track change and
  /// should never crash because a reconnect happened to be in flight.
  /// PROTOCOL.md §3.3 means nothing is lost either way: readiness is
  /// forgotten by the host on drop, so the caller re-sends after every
  /// resume (see [connectionStates]).
  void sendMediaStatus(
    String mediaId,
    MediaFetchState state, {
    double? progress,
  }) {
    if (_state != JamConnectionState.connected) return;
    _client.sendMediaStatus(mediaId, state, progress: progress);
  }

  void _ensureConnected() {
    if (_state != JamConnectionState.connected) {
      throw StateError('Session is ${_state.name}, not connected to the host');
    }
  }

  // --- Reconnect machinery -----------------------------------------------------

  void _adopt(JamGuestClient client) {
    for (final sub in _clientSubs) {
      unawaited(sub.cancel());
    }
    _client = client;
    _clientSubs = [
      client.states.listen(_states.add),
      client.playlistUpdates.listen(_playlists.add),
      client.peerEvents.listen(_peerEvents.add),
      client.permissionUpdates.listen(_permissionUpdates.add),
      client.errors.listen(_onClientError),
      client.hostAwayChanges.listen(_setHostAway),
      client.catalogUpdates.listen(_setCatalog),
      client.chatEvents.listen(_onChatEvent),
      client.talkChanges.listen((_) => _emitTalkChange()),
      client.reportAcks.listen(_onReportAck),
    ];
    _setHostAway(client.hostAway);
    _setCatalog(client.catalog);
    _adoptChat(client);
    _failReportWaiters();
    _emitTalkChange(); // §6.9: the welcome says the floor afresh.
    unawaited(client.done.then((_) => _onClientDone(client)));
  }

  void _setHostAway(bool away) {
    if (away == _hostAway) return;
    _hostAway = away;
    if (!_hostAwayChanges.isClosed) _hostAwayChanges.add(away);
  }

  void _setCatalog(CatalogSummary? summary) {
    if (summary == _catalog) return;
    _catalog = summary;
    // A listing of a catalog that is gone is nothing to keep.
    if (summary == null) _catalogCache = null;
    if (!_catalogChanges.isClosed) _catalogChanges.add(summary);
  }

  void _onClientDone(JamGuestClient client) {
    if (!identical(client, _client)) return; // A superseded connection.
    if (_state != JamConnectionState.connected) return; // Local close/failed.
    // §6.9: the voice socket lives with the control connection.
    _adoptVoice(null);
    _failReportWaiters();
    if (client.sessionEnded != null) {
      // §3.4: the host said the room is over. Retrying would only wait for
      // a host that shut down on purpose.
      _transition(JamConnectionState.failed);
      return;
    }
    if (client.lastFatalError?.code == ErrorCode.kicked) {
      // §5.6: a kick is deliberate and terminal — never auto-rejoin.
      _transition(JamConnectionState.failed);
      return;
    }
    _transition(JamConnectionState.reconnecting);
    unawaited(_reconnectLoop());
  }

  Future<void> _reconnectLoop() async {
    var attempt = 0;
    while (_state == JamConnectionState.reconnecting) {
      await _sleep(_backoff.delay(attempt));
      attempt++;
      if (_state != JamConnectionState.reconnecting) return;

      final JamGuestClient next;
      try {
        next = await JamGuestClient.connect(
          _joinUri,
          clientName: _clientName,
          clientKind: _clientKind,
          caps: _caps,
          pingInterval: _pingInterval,
          connectTimeout: _connectTimeout,
          // §3.3: try to reclaim the old slot. An expired/unknown id falls
          // back to a fresh join on the host side — either way the new
          // welcome's peerId is adopted.
          resumePeerId: _client.selfPeerId,
          clientId: _clientId,
          livenessTimeout: _livenessTimeout,
          mediaTimeout: _mediaTimeout,
          localClockUs: _localClockUs,
        );
      } on JamRejectedException catch (e) {
        // §3.1: a reject is authoritative — the session is gone (bad_token
        // after a host restart, kicked, version; full and reasons from a
        // later version are equally final).
        if (_state == JamConnectionState.reconnecting) {
          _lastRejectReason = e.reason;
          _transition(JamConnectionState.failed);
        }
        return;
      } catch (_) {
        continue; // Host unreachable / timeout: keep retrying.
      }
      if (_state != JamConnectionState.reconnecting) {
        await next.close(); // close() raced the reconnect; discard.
        return;
      }
      final before = {for (final p in _client.peers) p.peerId: p};
      _adopt(next);
      _transition(JamConnectionState.connected);
      _adoptVoice(next); // §6.9: a new key, a new voice socket.
      // §3.2 presence is a delta stream, and a reconnect is a gap in it: the
      // fresh `welcome` roster is the truth, so consumers that track
      // presence by event (rather than re-reading [peers]) are handed the
      // difference instead of silently keeping whoever left while this
      // guest was away.
      _emitPeerDelta(before, {for (final p in next.peers) p.peerId: p});
      // Re-emit the fresh welcome snapshot, playlist, and permissions so
      // stream consumers converge without re-reading the getters.
      if (!_states.isClosed) _states.add(next.snapshot);
      if (!_playlists.isClosed) _playlists.add(next.playlist);
      if (!_permissionUpdates.isClosed) {
        _permissionUpdates.add(next.permissions);
      }
      // §6.7: what the welcome did not settle goes out again.
      _pumpChat();
      return;
    }
  }

  /// Emits joined/left events for the difference between two rosters.
  void _emitPeerDelta(
    Map<String, PeerInfo> before,
    Map<String, PeerInfo> after,
  ) {
    if (_peerEvents.isClosed) return;
    for (final peerId in before.keys) {
      if (!after.containsKey(peerId)) {
        _peerEvents.add(JamPeerEvent.left(peerId));
      }
    }
    for (final entry in after.entries) {
      if (!before.containsKey(entry.key)) {
        _peerEvents.add(JamPeerEvent.joined(entry.value));
      }
    }
  }

  /// A [close]-interruptible delay, from [JamTicker]: in a background
  /// browser tab a throttled backoff would turn a 0.5 s retry into a minute,
  /// long past the host's 30 s resume grace (§3.3).
  Future<void> _sleep(Duration duration) {
    final wake = Completer<void>();
    _retryWake = wake;
    _retryTimer = JamTicker.after(duration, () {
      if (!wake.isCompleted) wake.complete();
    });
    return wake.future;
  }

  void _transition(JamConnectionState next) {
    if (_state == next) return;
    _state = next;
    if (!_connStates.isClosed) _connStates.add(next);
  }

  // --- Teardown ------------------------------------------------------------------

  /// Closes the current client, stops any reconnect attempts, and lands the
  /// session in [JamConnectionState.closed]. Idempotent.
  Future<void> close() async {
    if (_state == JamConnectionState.closed) return;
    _transition(JamConnectionState.closed);
    _retryTimer?.cancel();
    _chatPumpTimer?.cancel();
    _chatPumpTimer = null;
    final wake = _retryWake;
    if (wake != null && !wake.isCompleted) wake.complete();
    for (final sub in _clientSubs) {
      unawaited(sub.cancel());
    }
    _clientSubs = const [];
    _adoptVoice(null);
    _failReportWaiters();
    await _client.close();
    await _connStates.close();
    await _states.close();
    await _playlists.close();
    await _peerEvents.close();
    await _permissionUpdates.close();
    await _errors.close();
    await _hostAwayChanges.close();
    await _catalogChanges.close();
    await _chatChanges.close();
    await _chatMediaNeeded.close();
    await _talkChanges.close();
    await _voiceReadyChanges.close();
    await _talkFrames.close();
  }
}

/// One change to [JamGuestSession.chat] or [JamGuestSession.chatOutbox]
/// (§6.7): re-read them for the new state.
@immutable
class JamChatChange {
  const JamChatChange._(this.arrived);

  /// Messages that arrived live with this change and were new to the
  /// session — never a welcome's backlog, never a re-delivery.
  final List<ChatMessage> arrived;
}

/// This side's pacing of chat sends (see `JamGuestSession._chatPacer`): a
/// token bucket of [capacity], refilled one per [interval] — under the
/// host's 5 and 1/s, with a token's room for frames that arrive bunched.
class _ChatPacer {
  static const int capacity = 4;
  static const Duration interval = Duration(milliseconds: 1200);

  double _tokens = capacity.toDouble();
  int _lastUs = monotonicNowUs();

  /// Takes a token and returns [Duration.zero], or returns how long until
  /// one is due (taking nothing).
  Duration take() {
    final now = monotonicNowUs();
    _tokens = min(
      capacity.toDouble(),
      _tokens + (now - _lastUs) / interval.inMicroseconds,
    );
    _lastUs = now;
    if (_tokens >= 1) {
      _tokens -= 1;
      return Duration.zero;
    }
    return Duration(
      microseconds: ((1 - _tokens) * interval.inMicroseconds).ceil(),
    );
  }
}
