/// The voice machinery both engines share (protocol 1.5, PROTOCOL.md
/// §6.8–§6.10, docs/design/VOICE.md): voice-message recording and delivery,
/// clip playback, Talk capture and scheduled playout, the music duck, the
/// block list and reports. Engine-internal; not exported.
///
/// What differs between host and guest — how a voice message reaches the
/// room, how the floor is asked for, where Talk frames come from — is a
/// [JamVoiceSide] each engine implements.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:localjam_audio/localjam_audio.dart';
import 'package:localjam_net/guest.dart';
import 'package:path_provider/path_provider.dart';

import 'audio_sync_controller.dart';
import 'engine_notifier.dart';
import 'jam_chat.dart';
import 'jam_voice.dart';

/// An upload the host refused (§6.8 `POST /chat/media`): its HTTP status,
/// and `Retry-After` for a 429.
class JamVoiceUploadRefused implements Exception {
  const JamVoiceUploadRefused(this.status, {this.retryAfter});

  final int status;
  final Duration? retryAfter;

  @override
  String toString() => 'JamVoiceUploadRefused($status)';
}

/// What a [JamVoiceController] asks of its engine: the side-specific half
/// of voice.
abstract class JamVoiceSide {
  /// The host engine: no block, no report, voice messages posted directly.
  bool get isHost;

  String get selfPeerId;

  /// Every peerId this side has held this session.
  Set<String> get ownPeerIds;

  /// The other peers in the room.
  List<PeerInfo> get peers;

  PeerInfo? get hostPeer;

  JamPermissions get permissions;

  /// The session ended (or the engine is closing).
  bool get ended;

  /// Requests reach the host now (a guest connected to an awake host).
  bool get canSendNow;

  /// The chat's own send block.
  JamChatSendBlock get chatSendBlock;

  /// The host accepts voice messages (`"voice"` in its chat kinds).
  bool get voiceAccepted;

  /// The chat messages held, in id order.
  List<ChatMessage> get chatMessages;

  /// The chat entry [key] names now, or null.
  JamChatEntry? chatEntry(String key);

  /// Rebuilds the engine's chat (what the controller contributes changed).
  void chatChanged();

  // Voice messages, guest: upload, then hand the send to the outbox.

  /// Throws [JamVoiceUploadRefused] for a refusal, anything else for a
  /// transport failure.
  Future<ChatAttachment> uploadVoice(Uint8List bytes);

  /// Queues the voice `chat_send` under [nonce] (again, for a retry).
  void sendVoice(String nonce, ChatAttachment media, String text);

  /// After a re-upload answering `media_gone`: the outbox entry [nonce]
  /// carries [media] and goes out again.
  void attachVoice(String nonce, ChatAttachment media);

  /// Whether the outbox holds [nonce].
  bool outboxHolds(String nonce);

  /// Gives up on the outbox entry [nonce].
  void failOutbox(String nonce);

  // Voice messages, host.

  /// Posts a voice message as the host; null when refused.
  Future<ChatMessage?> postVoice(Uint8List bytes);

  /// The clip's bytes; null when the host no longer holds it (404). Throws
  /// for anything else.
  Future<Uint8List?> fetchVoice(ChatAttachment media);

  // Talk.

  /// The host's Talk offer; null when it offers none.
  TalkInfo? get talkInfo;

  /// The floor, in grant order.
  List<Talker> get talkers;

  /// The voice socket is bound (always on the host).
  bool get voiceChannelReady;

  /// Asks for the floor: the result, and the stream id when granted;
  /// `unavailable` when no answer came within [timeout] (whatever the
  /// request listens to is let go then).
  Future<(JamTalkResult, int?)> requestFloor(Duration timeout);

  /// Gives the floor back.
  void releaseFloor();

  /// Sends one of this side's Talk frames; false when it could not.
  bool sendTalkFrame(TalkFrame frame);

  // Reports.

  bool get reportsSupported;

  Future<JamReportResult> report({
    int? chatId,
    String? peerId,
    required JamReportReason reason,
  });
}

/// The voice machinery behind `JamEngine`'s voice members.
class JamVoiceController {
  JamVoiceController({
    required this.audio,
    required this.sync,
    required this.side,
  });

  final LocaljamAudio audio;
  final AudioSyncController sync;
  final JamVoiceSide side;

  // --- Tunables (visible for tests) -----------------------------------------

  /// Where recordings are written while they last (V19):
  /// `<app cache>/localjam_voice`. Null where nothing records (a browser).
  @visibleForTesting
  static Future<Directory?> Function() tempDirProvider = _defaultTempDir;

  static Future<Directory?> _defaultTempDir() async {
    if (kIsWeb) return null;
    final base = await getApplicationCacheDirectory();
    return Directory('${base.path}${Platform.pathSeparator}localjam_voice');
  }

  /// Voice messages held unsent at once (their bytes stay in memory).
  static const int maxUnsentVoice = 3;

  /// The in-memory clip cache's budget.
  @visibleForTesting
  static int clipCacheBytes = 16 << 20;

  /// How long `startTalking` waits for the grant or a refusal.
  @visibleForTesting
  static Duration floorTimeout = const Duration(seconds: 2);

  /// A clip not ended this long past its duration is taken as ended (the
  /// platform's `voiceClipEnded` never came): stopped, the duck lifted.
  @visibleForTesting
  static Duration clipEndGrace = const Duration(seconds: 3);

  /// The same, for a clip whose duration is unknown: this long after it
  /// was started.
  @visibleForTesting
  static Duration clipUnknownDurationLimit = const Duration(seconds: 10);

  /// Tries of an upload the host answers 429.
  static const int maxUploadTries = 3;

  /// The longest `Retry-After` honoured.
  static const Duration maxRetryAfter = Duration(seconds: 30);

  /// The earliest a Talk frame may be handed to the output (B's lead).
  static const int minLeadUs = 100000;

  /// The extra delay one stream may get (V28) at most.
  static const int maxExtraDelayUs = 300000;

  /// How many of a stream's first frames the late fallback watches, and
  /// how many of them late trigger it.
  static const int lateWindow = 10;
  static const int lateTrigger = 3;

  /// After the last duck condition clears.
  static const int unduckAfterUs = 300000;

  /// Capture frames held before the grant, at most (3 s).
  static const int maxHeldFrames = 150;

  static const int _talkSampleRate = 16000;
  static const int _talkFrameSamples = 640;
  static const int _talkFrameUs = 40000;

  // --- State ------------------------------------------------------------------

  final EngineValueNotifier<JamVoiceRecordingState> recording =
      EngineValueNotifier(JamVoiceRecordingState.idle);
  final EngineValueNotifier<JamVoicePlayback> playback = EngineValueNotifier(
    JamVoicePlayback.idle,
  );
  final EngineValueNotifier<JamTalkState> talk = EngineValueNotifier(
    JamTalkState.unsupported,
  );
  final EngineValueNotifier<List<JamBlockedPerson>> blockedPeople =
      EngineValueNotifier(const []);

  final StreamController<JamVoiceRecordingEnd> _recordingEnds =
      StreamController.broadcast();
  final StreamController<JamTalkEnd> _talkEnds = StreamController.broadcast();

  Stream<JamVoiceRecordingEnd> get recordingEnds => _recordingEnds.stream;
  Stream<JamTalkEnd> get talkEnds => _talkEnds.stream;

  StreamSubscription<LocaljamAudioEvent>? _eventSub;
  StreamSubscription<JamOutputSuspension?>? _suspensionSub;
  bool _disposed = false;
  bool _ended = false;

  bool _canRecord = false;
  bool _canPlay = false;

  /// This platform records voice (Android with a mic).
  bool get canRecord => _canRecord;

  /// This platform plays clips and Talk and ducks the music.
  bool get canPlay => _canPlay;

  /// Subscribes to the player's voice events, learns what this platform
  /// can do, and sweeps what an earlier run left in the temp directory.
  Future<void> start() async {
    _eventSub = audio.events.listen(_onAudioEvent, onError: (Object _) {});
    _suspensionSub = sync.outputSuspensionChanges.listen(_onOutputSuspension);
    try {
      _canRecord = !kIsWeb && await audio.canRecordVoice();
    } catch (_) {
      _canRecord = false;
    }
    try {
      _canPlay = await audio.canPlayVoice();
    } catch (_) {
      _canPlay = false;
    }
    if (_disposed) return;
    await _sweepTempDir();
    _publishTalk();
    side.chatChanged();
  }

  // --- Capability blocks --------------------------------------------------------

  /// What stops this side recording a voice message.
  JamVoiceBlock voiceBlock() {
    if (_ended || _disposed || side.ended) return JamVoiceBlock.ended;
    if (!side.voiceAccepted) return JamVoiceBlock.unsupported;
    if (!_canRecord) return JamVoiceBlock.cannotRecord;
    if (side.chatSendBlock != JamChatSendBlock.none) {
      return JamVoiceBlock.chatBlocked;
    }
    if (side.isHost) return JamVoiceBlock.none;
    final doc = side.permissions;
    final self = side.selfPeerId;
    if (doc.allows(self, JamCapability.sendVoice)) return JamVoiceBlock.none;
    return doc.overrides[self]?[JamCapability.sendVoice] == false
        ? JamVoiceBlock.muted
        : JamVoiceBlock.voiceOff;
  }

  /// What stops this side talking.
  JamTalkBlock talkBlock() {
    if (_ended || _disposed || side.ended) return JamTalkBlock.ended;
    if (side.talkInfo == null) return JamTalkBlock.unsupported;
    if (!_canRecord) return JamTalkBlock.cannotCapture;
    if (side.isHost) return JamTalkBlock.none;
    final doc = side.permissions;
    final self = side.selfPeerId;
    if (doc.allows(self, JamCapability.talk)) return JamTalkBlock.none;
    return doc.overrides[self]?[JamCapability.talk] == false
        ? JamTalkBlock.muted
        : JamTalkBlock.talkOff;
  }

  bool _isOwn(String peerId) =>
      peerId == side.selfPeerId || side.ownPeerIds.contains(peerId);

  String _nameOf(String peerId) {
    if (peerId == JamPermissions.hostPeerId) {
      return side.hostPeer?.clientName ?? '';
    }
    for (final peer in side.peers) {
      if (peer.peerId == peerId) return peer.clientName;
    }
    for (final m in side.chatMessages.reversed) {
      if (m.from == peerId && m.name.isNotEmpty) return m.name;
    }
    return '';
  }

  // --- Recording ----------------------------------------------------------------

  _Recording? _rec;
  int _recSeq = 0;

  Future<JamVoiceStartResult> startRecording() async {
    if (_disposed || _ended) return JamVoiceStartResult.notAllowed;
    if (voiceBlock() != JamVoiceBlock.none) {
      return JamVoiceStartResult.notAllowed;
    }
    if (_rec != null || _talkOut != null || _drafts.length >= maxUnsentVoice) {
      return JamVoiceStartResult.busy;
    }
    final rec = _rec = _Recording(++_recSeq);
    recording.value = const JamVoiceRecordingState(
      phase: JamVoiceRecordingPhase.starting,
    );
    _updateDuck();
    await _stopClipForMic();
    final String path;
    try {
      final dir = await tempDirProvider();
      if (dir == null) throw StateError('no temp directory');
      await dir.create(recursive: true);
      path = '${dir.path}${Platform.pathSeparator}${_randomName()}.m4a';
      rec.path = path;
      if (rec.cancelled) throw StateError('cancelled');
      await audio.startVoiceRecording(
        path: path,
        maxDurationMs: JamVoiceRecordingState.maxDuration.inMilliseconds,
      );
    } on PlatformException catch (e) {
      _dropRecording(rec);
      return switch (e.code) {
        'permission_denied' => JamVoiceStartResult.micDenied,
        'busy' => JamVoiceStartResult.busy,
        'in_call' => JamVoiceStartResult.inCall,
        _ => JamVoiceStartResult.failed,
      };
    } catch (_) {
      _dropRecording(rec);
      return JamVoiceStartResult.failed;
    }
    if (rec.cancelled || !identical(_rec, rec)) {
      // Cancelled (or the engine ended) while the microphone opened.
      unawaited(_platformCancel(rec));
      return JamVoiceStartResult.failed;
    }
    rec.watch.start();
    rec.ticker = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => _onRecordingTick(rec),
    );
    _publishRecording(rec);
    return JamVoiceStartResult.started;
  }

  void _publishRecording(_Recording rec) {
    if (!identical(_rec, rec)) return;
    recording.value = JamVoiceRecordingState(
      phase: JamVoiceRecordingPhase.recording,
      elapsed: rec.watch.elapsed,
      level: rec.level,
    );
  }

  void _onRecordingTick(_Recording rec) {
    if (!identical(_rec, rec)) return;
    if (rec.watch.elapsed >= JamVoiceRecordingState.maxDuration) {
      // The plugin stops at the cap by itself; this is the backstop.
      unawaited(_finish(rec, JamVoiceRecordingEnd.limitSent));
      return;
    }
    _publishRecording(rec);
  }

  Future<JamChatEntry?> finishRecording() async {
    final rec = _rec;
    if (rec == null) return null;
    if (!rec.watch.isRunning) {
      // Still starting: nothing was recorded.
      await _cancel(rec, null);
      _emitRecordingEnd(JamVoiceRecordingEnd.tooShort);
      return null;
    }
    return _finish(rec, null);
  }

  Future<void> cancelRecording() async {
    final rec = _rec;
    if (rec != null) await _cancel(rec, null);
  }

  /// Stops [rec] and sends it; [end] is what to report (null: the UI
  /// finished it).
  Future<JamChatEntry?> _finish(
    _Recording rec,
    JamVoiceRecordingEnd? end,
  ) async {
    if (!identical(_rec, rec)) return null;
    final elapsed = rec.watch.elapsed;
    _endRecordingState(rec);
    VoiceRecording? result;
    try {
      result = await audio.stopVoiceRecording();
    } catch (_) {
      result = null;
    }
    _updateDuck();
    final durationUs = result?.durationUs ?? elapsed.inMicroseconds;
    final tooShort =
        durationUs < JamVoiceRecordingState.minDuration.inMicroseconds;
    if (result == null || tooShort) {
      await _deleteFile(rec.path);
      if (result != null) await _deleteFile(result.path);
      _emitRecordingEnd(
        tooShort ||
                result == null && elapsed < JamVoiceRecordingState.minDuration
            ? JamVoiceRecordingEnd.tooShort
            : JamVoiceRecordingEnd.failed,
      );
      return null;
    }
    Uint8List bytes;
    try {
      bytes = await File(result.path).readAsBytes();
    } catch (_) {
      await _deleteFile(result.path);
      await _deleteFile(rec.path);
      _emitRecordingEnd(JamVoiceRecordingEnd.failed);
      return null;
    }
    // V19: the file lives no longer than this.
    await _deleteFile(result.path);
    if (rec.path != result.path) await _deleteFile(rec.path);
    if (_disposed || _ended) return null;
    final draft = _VoiceDraft(
      nonce: ChatText.newNonce(),
      bytes: bytes,
      durationUs: durationUs,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _drafts[draft.nonce] = draft;
    side.chatChanged();
    unawaited(_deliver(draft));
    if (end != null) _emitRecordingEnd(end);
    return side.chatEntry('n:${draft.nonce}');
  }

  /// Stops [rec] and throws it away; [end] is what to report.
  Future<void> _cancel(_Recording rec, JamVoiceRecordingEnd? end) async {
    if (!identical(_rec, rec)) return;
    rec.cancelled = true;
    final wasRecording = rec.watch.isRunning;
    _endRecordingState(rec);
    _updateDuck();
    if (wasRecording) await _platformCancel(rec);
    if (end != null) _emitRecordingEnd(end);
  }

  Future<void> _platformCancel(_Recording rec) async {
    try {
      await audio.cancelVoiceRecording();
    } catch (_) {
      // Nothing to cancel: the file goes below either way.
    }
    await _deleteFile(rec.path);
  }

  void _dropRecording(_Recording rec) {
    if (!identical(_rec, rec)) return;
    _endRecordingState(rec);
    _updateDuck();
    unawaited(_deleteFile(rec.path));
  }

  void _endRecordingState(_Recording rec) {
    rec.ticker?.cancel();
    rec.ticker = null;
    rec.watch.stop();
    if (identical(_rec, rec)) _rec = null;
    recording.value = JamVoiceRecordingState.idle;
  }

  void _emitRecordingEnd(JamVoiceRecordingEnd end) {
    if (!_recordingEnds.isClosed) _recordingEnds.add(end);
  }

  static final Random _random = Random.secure();

  static String _randomName() => [
    for (var i = 0; i < 12; i++) _random.nextInt(16).toRadixString(16),
  ].join();

  static Future<void> _deleteFile(String? path) async {
    if (path == null || kIsWeb) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Swept at the next start or close.
    }
  }

  Future<void> _sweepTempDir() async {
    if (kIsWeb) return;
    try {
      final dir = await tempDirProvider();
      if (dir == null || !await dir.exists()) return;
      final current = _rec?.path;
      await for (final entity in dir.list()) {
        if (entity.path == current) continue;
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // In use or gone: next time.
        }
      }
    } catch (_) {
      // No directory: nothing to sweep.
    }
  }

  // --- Delivery -------------------------------------------------------------------

  /// This side's voice messages not posted yet, by nonce, holding their
  /// bytes for retries and for playing them.
  final Map<String, _VoiceDraft> _drafts = {};

  /// The host's own voice messages: id → the nonce their entry keys by.
  final Map<int, String> _hostNonces = {};

  /// The nonce the host's own message [message] keys its entry by.
  String? hostNonceOf(ChatMessage message) => _hostNonces[message.id];

  /// Whether [nonce] is a voice message this controller delivers.
  bool holdsDraft(String nonce) => _drafts.containsKey(nonce);

  /// How many voice messages wait unsent.
  int get unsentVoiceCount => _drafts.length;

  Future<void> _deliver(_VoiceDraft draft, {bool resend = false}) async {
    if (draft.delivering || _disposed || _ended) return;
    draft.delivering = true;
    draft.phase = _DraftPhase.uploading;
    side.chatChanged();
    try {
      if (side.isHost) {
        final message = await side.postVoice(draft.bytes);
        if (!identical(_drafts[draft.nonce], draft)) return;
        if (message == null) {
          draft.phase = _DraftPhase.failed;
          return;
        }
        _hostNonces[message.id] = draft.nonce;
        final id = message.media?.id;
        if (id != null) _cachePut(id, draft.bytes);
        _drafts.remove(draft.nonce);
        return;
      }
      if (!side.canSendNow) {
        draft.phase = _DraftPhase.waiting;
        return;
      }
      final media = await _upload(draft);
      if (media == null || !identical(_drafts[draft.nonce], draft)) return;
      draft.attachment = media;
      _cachePut(media.id, draft.bytes);
      draft.phase = _DraftPhase.handedOff;
      final text = ChatText.voiceFallback(draft.durationUs);
      if (side.outboxHolds(draft.nonce) && !resend) {
        side.attachVoice(draft.nonce, media);
      } else {
        side.sendVoice(draft.nonce, media, text);
      }
    } finally {
      draft.delivering = false;
      if (!_disposed) side.chatChanged();
    }
  }

  /// Uploads [draft]'s bytes (429: waits `Retry-After`, at most
  /// [maxUploadTries]); null when it failed (the draft says how).
  Future<ChatAttachment?> _upload(_VoiceDraft draft) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await side.uploadVoice(draft.bytes);
      } on JamVoiceUploadRefused catch (e) {
        if (e.status == 429 && attempt < maxUploadTries) {
          var wait = e.retryAfter ?? const Duration(seconds: 1);
          if (wait > maxRetryAfter) wait = maxRetryAfter;
          await Future<void>.delayed(wait);
          if (!identical(_drafts[draft.nonce], draft) || _disposed) {
            return null;
          }
          continue;
        }
        draft.phase = _DraftPhase.failed;
        draft.permanent = const {400, 403, 413}.contains(e.status);
        return null;
      } catch (_) {
        draft.phase = side.canSendNow
            ? _DraftPhase.failed
            : _DraftPhase.waiting;
        return null;
      }
    }
  }

  /// The host answered `media_gone` for [nonce]: upload again (same id) and
  /// send again with the same nonce, once (the session counts).
  Future<void> onVoiceMediaNeeded(String nonce) async {
    final draft = _drafts[nonce];
    if (draft == null || _disposed) {
      side.failOutbox(nonce);
      return;
    }
    if (draft.delivering) return;
    draft.delivering = true;
    try {
      final media = await _upload(draft);
      if (!identical(_drafts[nonce], draft)) return;
      if (media == null) {
        draft.phase = _DraftPhase.handedOff;
        side.failOutbox(nonce);
        return;
      }
      draft.attachment = media;
      draft.phase = _DraftPhase.handedOff;
      side.attachVoice(nonce, media);
    } finally {
      draft.delivering = false;
      if (!_disposed) side.chatChanged();
    }
  }

  /// `retryChat` for a voice message: uploads again (idempotent: the same
  /// bytes are the same attachment) and sends again with its nonce. False
  /// when [nonce] is not a failed voice message, or failed for good.
  bool retry(String nonce) {
    final draft = _drafts[nonce];
    if (draft == null || draft.permanent || draft.delivering) return false;
    if (voiceBlock() == JamVoiceBlock.ended) return false;
    final failed =
        draft.phase == _DraftPhase.failed ||
        draft.phase == _DraftPhase.waiting ||
        (draft.phase == _DraftPhase.handedOff && side.outboxHolds(nonce));
    if (!failed) return false;
    unawaited(_deliver(draft, resend: true));
    return true;
  }

  /// `discardChat` for a voice message: its bytes go.
  void discard(String nonce) {
    if (_drafts.remove(nonce) != null) side.chatChanged();
  }

  /// The unsent voice messages the outbox does not hold yet (uploading,
  /// waiting, or failed before the hand-off), as chat entries.
  List<JamChatEntry> draftEntries({
    required String selfPeerId,
    required String selfName,
  }) => [
    for (final d in _drafts.values)
      if (side.isHost || !side.outboxHolds(d.nonce))
        if (!side.isHost || d.phase != _DraftPhase.handedOff)
          JamChatEntry(
            key: 'n:${d.nonce}',
            kind: ChatMessage.voiceKind,
            from: selfPeerId,
            name: selfName,
            at: DateTime.fromMillisecondsSinceEpoch(d.createdAtMs),
            text: ChatText.voiceFallback(d.durationUs),
            delivery: d.phase == _DraftPhase.failed
                ? JamChatDelivery.failed
                : JamChatDelivery.sending,
            mine: true,
            media: _draftMedia(d),
          ),
  ];

  JamChatMedia _draftMedia(_VoiceDraft d) {
    final a = d.attachment;
    return JamChatMedia(
      id: a?.id,
      mime: ChatAttachment.voiceMime,
      sizeBytes: a?.sizeBytes ?? d.bytes.length,
      durationUs: a?.durationUs ?? d.durationUs,
      unavailable: a != null && _gone.contains(a.id),
    );
  }

  /// An entry's [JamChatMedia]: from its attachment (marked unavailable
  /// once the host answered 404), or for an unsent one without its
  /// attachment yet, from what was recorded.
  JamChatMedia? mediaOf(ChatAttachment? media, String? nonce) {
    if (media != null) {
      return JamChatMedia(
        id: media.id,
        mime: media.mime,
        sizeBytes: media.sizeBytes,
        durationUs: media.durationUs,
        unavailable: _gone.contains(media.id),
      );
    }
    final draft = nonce == null ? null : _drafts[nonce];
    return draft == null ? null : _draftMedia(draft);
  }

  /// Whether chat entries from [from] are hidden (blocked).
  bool hides(String from) => isBlocked(from);

  // --- Playback ---------------------------------------------------------------------

  final LinkedHashMap<String, Uint8List> _cache = LinkedHashMap();
  int _cachedBytes = 0;
  final Set<String> _gone = {};

  int _playToken = 0;
  String? _clipId;
  String? _clipKey;
  String? _clipFrom;
  int _clipDurationUs = 0;
  bool _clipActive = false;
  final Stopwatch _clipWatch = Stopwatch();
  Timer? _clipTicker;
  Timer? _clipOverdue;

  /// The bytes cached for [id] (tests).
  @visibleForTesting
  Uint8List? cachedClip(String id) => _cache[id];

  /// The clip cache's size (tests).
  @visibleForTesting
  int get cachedClipBytes => _cachedBytes;

  void _cachePut(String id, Uint8List bytes) {
    final old = _cache.remove(id);
    if (old != null) _cachedBytes -= old.length;
    _cache[id] = bytes;
    _cachedBytes += bytes.length;
    while (_cachedBytes > clipCacheBytes && _cache.length > 1) {
      final oldest = _cache.keys.first;
      _cachedBytes -= _cache.remove(oldest)!.length;
    }
  }

  Uint8List? _cacheGet(String id) {
    final bytes = _cache.remove(id);
    if (bytes != null) _cache[id] = bytes; // most recently played
    return bytes;
  }

  Future<void> play(JamChatEntry entry) async {
    if (_disposed || _ended) return;
    final token = ++_playToken;
    await _stopClip();
    if (token != _playToken) return;
    final media = entry.media;
    final key = entry.key;
    final durationUs = media?.durationUs ?? 0;
    if (!_canPlay || media == null || media.unavailable || !entry.isVoice) {
      playback.value = JamVoicePlayback(
        key: key,
        phase: media?.unavailable == true
            ? JamVoicePlaybackPhase.idle
            : JamVoicePlaybackPhase.failed,
        durationUs: durationUs,
      );
      return;
    }
    final nonce = key.startsWith('n:') ? key.substring(2) : null;
    final id = media.id;
    var bytes = nonce == null ? null : _drafts[nonce]?.bytes;
    if (bytes == null && id != null) bytes = _cacheGet(id);
    if (bytes == null) {
      if (id == null || media.mime != ChatAttachment.voiceMime) {
        playback.value = JamVoicePlayback(
          key: key,
          phase: JamVoicePlaybackPhase.failed,
          durationUs: durationUs,
        );
        return;
      }
      playback.value = JamVoicePlayback(
        key: key,
        phase: JamVoicePlaybackPhase.loading,
        durationUs: durationUs,
      );
      Uint8List? fetched;
      try {
        fetched = await side.fetchVoice(
          ChatAttachment(
            id: id,
            mime: media.mime,
            sizeBytes: media.sizeBytes,
            durationUs: media.durationUs,
          ),
        );
      } catch (_) {
        if (token == _playToken && !_disposed) {
          playback.value = JamVoicePlayback(
            key: key,
            phase: JamVoicePlaybackPhase.failed,
            durationUs: durationUs,
          );
        }
        return;
      }
      if (_disposed) return;
      if (fetched == null) {
        // 404: gone for good — no further fetches.
        _gone.add(id);
        side.chatChanged();
        if (token == _playToken) playback.value = JamVoicePlayback.idle;
        return;
      }
      _cachePut(id, fetched);
      if (token != _playToken) return;
      bytes = fetched;
    }
    final clipId = '$key#$token';
    _clipId = clipId;
    _clipKey = key;
    _clipFrom = entry.from;
    _clipDurationUs = durationUs;
    _clipActive = true;
    _clipOverdue = Timer(
      durationUs > 0
          ? Duration(microseconds: durationUs) + clipEndGrace
          : clipUnknownDurationLimit,
      () {
        // Its end never came: taken as ended (stopped, idle, duck lifted).
        if (_clipId == clipId && !_disposed) unawaited(_stopClip());
      },
    );
    _updateDuck();
    playback.value = JamVoicePlayback(
      key: key,
      phase: JamVoicePlaybackPhase.loading,
      durationUs: durationUs,
    );
    try {
      await audio.playVoiceClip(clipId: clipId, bytes: bytes);
    } catch (_) {
      if (_clipId == clipId) {
        _clearClip();
        playback.value = JamVoicePlayback(
          key: key,
          phase: JamVoicePlaybackPhase.failed,
          durationUs: durationUs,
        );
        _updateDuck();
      }
      return;
    }
    if (_clipId == clipId && !_clipWatch.isRunning) _onClipStarted(clipId);
  }

  void _onClipStarted(String clipId) {
    if (_clipId != clipId || _disposed) return;
    if (!_clipWatch.isRunning) {
      _clipWatch
        ..reset()
        ..start();
      _clipTicker?.cancel();
      _clipTicker = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => _publishClip(),
      );
    }
    _publishClip();
  }

  void _publishClip() {
    final key = _clipKey;
    if (key == null || _disposed) return;
    var positionUs = _clipWatch.elapsedMicroseconds;
    if (_clipDurationUs > 0 && positionUs > _clipDurationUs) {
      positionUs = _clipDurationUs;
    }
    playback.value = JamVoicePlayback(
      key: key,
      phase: JamVoicePlaybackPhase.playing,
      positionUs: positionUs,
      durationUs: _clipDurationUs,
    );
  }

  void _onClipEnded(String clipId, String? reason) {
    if (_clipId != clipId) return;
    final key = _clipKey;
    final durationUs = _clipDurationUs;
    _clearClip();
    playback.value = reason == 'error'
        ? JamVoicePlayback(
            key: key,
            phase: JamVoicePlaybackPhase.failed,
            durationUs: durationUs,
          )
        : JamVoicePlayback.idle;
    _updateDuck();
  }

  void _clearClip() {
    _clipId = null;
    _clipKey = null;
    _clipFrom = null;
    _clipActive = false;
    _clipTicker?.cancel();
    _clipTicker = null;
    _clipOverdue?.cancel();
    _clipOverdue = null;
    _clipWatch
      ..stop()
      ..reset();
  }

  /// Stops the clip playing, if any (its end event is then ignored).
  Future<void> _stopClip() async {
    final wasPlaying = _clipId != null;
    _clearClip();
    if (playback.value.phase != JamVoicePlaybackPhase.idle) {
      playback.value = JamVoicePlayback.idle;
    }
    _updateDuck();
    if (wasPlaying) {
      try {
        await audio.stopVoiceClip();
      } catch (_) {
        // Nothing playing natively.
      }
    }
  }

  Future<void> stop() async {
    _playToken++;
    await _stopClip();
  }

  /// No echo cancellation (V31): a clip playing, or on its way, would go
  /// into what the microphone takes. Recording and Talk stop it first.
  Future<void> _stopClipForMic() async {
    _playToken++; // A play still fetching does not start.
    if (_clipId != null ||
        playback.value.phase == JamVoicePlaybackPhase.loading) {
      await _stopClip();
    }
  }

  /// The chat changed: an own voice message posted lets its draft go, a
  /// clip whose message is gone stops, a re-credit carries a block along.
  /// Engines call it before they rebuild their chat state.
  void onChatChanged() {
    if (_disposed) return;
    final messages = side.chatMessages;
    final recredits = <(String, String)>[];
    for (final m in messages) {
      final previous = _authorOf[m.id];
      if (previous != null && previous != m.from) {
        recredits.add((previous, m.from));
      }
      _authorOf[m.id] = m.from;
      final nonce = m.nonce;
      if (nonce != null && !side.isHost) {
        final draft = _drafts.remove(nonce);
        if (draft != null) {
          final id = m.media?.id;
          if (id != null) _cachePut(id, draft.bytes);
        }
      }
    }
    if (_authorOf.length > messages.length + 64) {
      final live = {for (final m in messages) m.id};
      _authorOf.removeWhere((id, _) => !live.contains(id));
    }
    if (!side.isHost) {
      // A hand-off the outbox let go of without an echo — it reached the
      // host and was removed since (`chat_removed` naming its nonce, §6.7):
      // nothing is left to send, and nothing to show.
      _drafts.removeWhere(
        (nonce, d) =>
            d.phase == _DraftPhase.handedOff &&
            !d.delivering &&
            !side.outboxHolds(nonce),
      );
    }
    final key = _clipKey;
    if (key != null && !_entryExists(key, messages)) unawaited(stop());
    for (final (from, to) in recredits) {
      onRecredit(from, to);
    }
  }

  final Map<int, String> _authorOf = {};

  /// Whether the chat still shows the entry [key] (called before the
  /// engine rebuilds its state from [messages]).
  bool _entryExists(String key, List<ChatMessage> messages) {
    if (key.startsWith('m:')) {
      final id = int.tryParse(key.substring(2));
      return messages.any((m) => m.id == id && !isBlocked(m.from));
    }
    final nonce = key.substring(2);
    return _drafts.containsKey(nonce) ||
        side.outboxHolds(nonce) ||
        messages.any((m) => m.nonce == nonce || _hostNonces[m.id] == nonce);
  }

  // --- Talk ---------------------------------------------------------------------------

  JamTalkPhase _talkPhase = JamTalkPhase.idle;
  _TalkOut? _talkOut;
  DateTime? _talkingSince;
  Timer? _holdTimer;
  final Map<int, _InStream> _inStreams = {};
  Set<int> _audibleStreams = {};

  int get _delayUs =>
      (side.talkInfo?.delayMs ?? TalkInfo.defaultDelayMs) * 1000;

  Future<JamTalkResult> startTalking() async {
    if (_disposed || _ended) return JamTalkResult.notAllowed;
    if (talkBlock() != JamTalkBlock.none) return JamTalkResult.notAllowed;
    if (_talkOut != null || _rec != null) return JamTalkResult.notAllowed;
    if (!side.canSendNow) return JamTalkResult.notConnected;
    if (!side.voiceChannelReady) return JamTalkResult.unavailable;
    final out = _talkOut = _TalkOut();
    _talkPhase = JamTalkPhase.requesting;
    _silenceIncoming();
    _publishTalk();
    _updateDuck();
    await _stopClipForMic();
    if (!await sync.prepareVoiceClock()) {
      _abandonTalk(out);
      return JamTalkResult.unavailable;
    }
    if (!identical(_talkOut, out)) return JamTalkResult.unavailable;
    // V32: capture from the press; frames wait for the grant.
    out.sub = audio.startVoiceCapture().listen(
      (frame) => _onCaptureFrame(out, frame),
      onError: (Object error) => _onCaptureError(out, error),
      onDone: () => _onCaptureDone(out),
    );
    _floorRequests++;
    final request = side
        .requestFloor(floorTimeout)
        .whenComplete(() => _floorRequests--);
    final (result, streamId) = await Future.any([
      request.timeout(
        floorTimeout,
        onTimeout: () => (JamTalkResult.unavailable, null),
      ),
      out.failed.future,
    ]);
    if (!identical(_talkOut, out)) {
      // Ended meanwhile (backgrounded, the session ended): give back a
      // floor granted after all.
      if (result == JamTalkResult.talking) side.releaseFloor();
      return result == JamTalkResult.talking
          ? JamTalkResult.unavailable
          : result;
    }
    if (result != JamTalkResult.talking || streamId == null) {
      _abandonTalk(out);
      return result == JamTalkResult.talking
          ? JamTalkResult.unavailable
          : result;
    }
    out.streamId = streamId;
    _talkPhase = JamTalkPhase.talking;
    _talkingSince = DateTime.now();
    final maxHold = Duration(
      milliseconds: side.talkInfo?.maxHoldMs ?? TalkInfo.defaultMaxHoldMs,
    );
    _holdTimer = Timer(
      maxHold,
      () => unawaited(_finishTalk(out, JamTalkEnd.timeLimit)),
    );
    _publishTalk();
    // V32: send what was held, but only what can still be heard on time.
    final cutoffUs = _sessionNowUs() - (_delayUs - minLeadUs);
    final held = out.held;
    out.held = [];
    for (final frame in held) {
      final at = sync.nativeToSessionUs(frame.nativeTimeUs);
      if (at == null || at < cutoffUs) continue;
      _pairFrame(out, frame);
    }
    if (out.released) await _finishTalk(out, JamTalkEnd.released);
    return JamTalkResult.talking;
  }

  int _sessionNowUs() => sync.sessionNowUs();

  int _floorRequests = 0;

  /// Floor requests the side has not answered yet (tests): each holds its
  /// listeners until it is answered or [floorTimeout] passes.
  @visibleForTesting
  int get floorRequestsPending => _floorRequests;

  Future<void> stopTalking() async {
    final out = _talkOut;
    if (out == null) return;
    if (out.streamId == null) {
      // Let go before the grant: what was said goes out at the grant.
      out.released = true;
      return;
    }
    await _finishTalk(out, JamTalkEnd.released);
  }

  void _onCaptureFrame(_TalkOut out, VoiceFrame frame) {
    if (!identical(_talkOut, out)) return;
    if (out.streamId == null) {
      out.held.add(frame);
      if (out.held.length > maxHeldFrames) out.held.removeAt(0);
      return;
    }
    _pairFrame(out, frame);
  }

  void _onCaptureError(_TalkOut out, Object error) {
    if (!identical(_talkOut, out)) return;
    final code = error is PlatformException ? error.code : null;
    if (out.streamId == null) {
      if (!out.failed.isCompleted) {
        out.failed.complete((
          switch (code) {
            'permission_denied' => JamTalkResult.micDenied,
            'in_call' => JamTalkResult.inCall,
            _ => JamTalkResult.unavailable,
          },
          null,
        ));
      }
      return;
    }
    unawaited(
      _finishTalk(
        out,
        code == 'in_call' ? JamTalkEnd.interrupted : JamTalkEnd.captureFailed,
      ),
    );
  }

  void _onCaptureDone(_TalkOut out) {
    if (!identical(_talkOut, out) || out.stopping) return;
    // The OS ended the capture (an interruption event says why).
    if (out.streamId == null) {
      if (!out.failed.isCompleted) {
        out.failed.complete((JamTalkResult.unavailable, null));
      }
      return;
    }
    unawaited(_finishTalk(out, out.interruptedBy ?? JamTalkEnd.interrupted));
  }

  /// Pairs 20 ms capture frames into 40 ms wire frames: a frame whose
  /// partner was lost goes out with silence in its place.
  void _pairFrame(_TalkOut out, VoiceFrame frame) {
    final half = out.half;
    if (half == null) {
      out.half = frame;
      return;
    }
    if (frame.seq == half.seq + 1) {
      out.half = null;
      _sendPair(out, half, frame.pcm16);
    } else {
      _sendPair(out, half, null);
      out.half = frame;
    }
  }

  void _sendPair(
    _TalkOut out,
    VoiceFrame first,
    Uint8List? second, {
    bool last = false,
  }) {
    final streamId = out.streamId;
    if (streamId == null) return;
    final captureUs =
        sync.nativeToSessionUs(first.nativeTimeUs) ??
        (out.lastCaptureUs == null
            ? _sessionNowUs()
            : out.lastCaptureUs! + _talkFrameUs);
    final pcm = Int16List(_talkFrameSamples);
    _readPcm(first.pcm16, pcm, 0);
    if (second != null) _readPcm(second, pcm, _talkFrameSamples ~/ 2);
    _sendFrame(out, streamId, captureUs, pcm, last: last);
  }

  void _sendFrame(
    _TalkOut out,
    int streamId,
    int captureUs,
    Int16List pcm, {
    bool last = false,
  }) {
    final frame = TalkFrame(
      codec: TalkCodec.imaAdpcm,
      streamId: streamId,
      seq: out.seq++,
      captureTimeUs: captureUs,
      sampleRate: _talkSampleRate,
      sampleCount: _talkFrameSamples,
      payload: out.encoder.encodeBlock(pcm),
      last: last,
    );
    out.lastCaptureUs = captureUs;
    side.sendTalkFrame(frame);
  }

  static void _readPcm(Uint8List bytes, Int16List into, int offset) {
    final data = ByteData.sublistView(bytes);
    final n = min(bytes.length ~/ 2, into.length - offset);
    for (var i = 0; i < n; i++) {
      into[offset + i] = data.getInt16(i * 2, Endian.little);
    }
  }

  /// Ends this side's Talk: the last frame (with the end flag) and
  /// `talk_stop` when it still holds the floor; [end] goes on [talkEnds]
  /// unless the UI asked for it.
  Future<void> _finishTalk(
    _TalkOut out,
    JamTalkEnd end, {
    bool holdsFloor = true,
  }) async {
    if (!identical(_talkOut, out)) return;
    _talkOut = null;
    out.stopping = true;
    _holdTimer?.cancel();
    _holdTimer = null;
    final streamId = out.streamId;
    if (streamId != null && holdsFloor) {
      final half = out.half;
      out.half = null;
      if (half != null) {
        _sendPair(out, half, null, last: true);
      } else {
        _sendFrame(
          out,
          streamId,
          out.lastCaptureUs == null
              ? _sessionNowUs()
              : out.lastCaptureUs! + _talkFrameUs,
          Int16List(_talkFrameSamples),
          last: true,
        );
      }
      side.releaseFloor();
    }
    _talkPhase = JamTalkPhase.idle;
    _talkingSince = null;
    _publishTalk();
    _updateDuck();
    final sub = out.sub;
    out.sub = null;
    if (end != JamTalkEnd.released && !_talkEnds.isClosed) _talkEnds.add(end);
    await sub?.cancel();
  }

  /// Gives up on a request that was not granted: capture stops, held
  /// frames are discarded.
  void _abandonTalk(_TalkOut out) {
    if (!identical(_talkOut, out)) return;
    _talkOut = null;
    out.stopping = true;
    out.held = [];
    _talkPhase = JamTalkPhase.idle;
    _publishTalk();
    _updateDuck();
    final sub = out.sub;
    out.sub = null;
    unawaited(sub?.cancel());
  }

  /// The floor changed (a `talk` broadcast, a grant, a release).
  void onTalkChanged() {
    if (_disposed) return;
    final talkers = side.talkers;
    final out = _talkOut;
    final mine = talkers.any((t) => _isOwn(t.peerId));
    if (out != null && out.streamId != null && !mine) {
      unawaited(
        _finishTalk(
          out,
          !side.canSendNow
              ? JamTalkEnd.disconnected
              : _atHoldLimit()
              ? JamTalkEnd.timeLimit
              : talkBlock() != JamTalkBlock.none
              ? JamTalkEnd.revoked
              // Freed for no reason of this side's (the host sends
              // permissions before it frees the floor of someone who lost
              // `talk`): 3 s without a relayed frame, or the voice socket
              // gone (§6.9) — the voice connection was lost.
              : JamTalkEnd.disconnected,
          holdsFloor: false,
        ),
      );
    } else if (out == null && mine && side.canSendNow) {
      // A grant that came after this side gave up: give it back.
      side.releaseFloor();
    }
    _publishTalk();
  }

  /// How near the hold limit a floor the host takes back counts as the
  /// limit: the host's hold runs from its grant, this side's from hearing
  /// of it, so the host's release can beat this side's own cut (on the
  /// host engine it always does: the server's timer is armed first).
  static const Duration _holdLimitSlack = Duration(seconds: 1);

  bool _atHoldLimit() {
    final since = _talkingSince;
    if (since == null) return false;
    final maxHold = Duration(
      milliseconds: side.talkInfo?.maxHoldMs ?? TalkInfo.defaultMaxHoldMs,
    );
    return DateTime.now().difference(since) + _holdLimitSlack >= maxHold;
  }

  /// One relayed Talk frame from [peerId].
  void onTalkFrame(String peerId, TalkFrame frame) {
    if (_disposed || _ended || !_canPlay) return;
    // V29: half duplex; never the local talker; never a blocked person.
    if (_talkOut != null || _isOwn(peerId) || isBlocked(peerId)) return;
    // The OS holds the music's output (a call, focus lost, the device
    // gone): Talk is not heard either — dropped, not held for later.
    if (sync.isOutputSuspended) return;
    if (frame.codec != TalkCodec.imaAdpcm ||
        frame.sampleRate != _talkSampleRate) {
      return;
    }
    if (!sync.voiceClockReady) {
      unawaited(sync.prepareVoiceClock());
      return;
    }
    final stream = _inStreams[frame.streamId] ??= _InStream(peerId);
    final playAtSessionUs = frame.captureTimeUs + _delayUs + stream.extraUs;
    final playAtNativeUs = sync.sessionToNativeUs(playAtSessionUs);
    final nowNativeUs = sync.nativeNowUs();
    if (playAtNativeUs == null || nowNativeUs == null) return;
    final leadUs = playAtNativeUs - nowNativeUs;
    final watching = stream.seen < lateWindow;
    if (watching) stream.seen++;
    if (leadUs < minLeadUs) {
      // Dropped whole (§6.9); V28's fallback for a path that cannot keep up.
      if (watching) {
        stream.late++;
        stream.maxLateUs = max(stream.maxLateUs, minLeadUs - leadUs);
        if (stream.late >= lateTrigger) {
          final extra = min(stream.maxLateUs + _talkFrameUs, maxExtraDelayUs);
          if (extra > stream.extraUs) stream.extraUs = extra;
        }
      }
      stream.lateDropped++;
      return;
    }
    final pcm = ImaAdpcm.decodeBlock(frame.payload, frame.sampleCount);
    if (pcm == null) return;
    stream.scheduled++;
    unawaited(
      _schedule(frame.streamId, [
        ScheduledVoiceFrame(
          playAtNativeUs: playAtNativeUs,
          pcm16: _pcmBytes(pcm),
        ),
      ]),
    );
  }

  /// The per-stream extra delay (V28) given to [streamId] so far (tests).
  @visibleForTesting
  int extraDelayUsOf(int streamId) => _inStreams[streamId]?.extraUs ?? 0;

  /// Frames of [streamId] dropped late (tests, diagnostics).
  @visibleForTesting
  int lateDroppedOf(int streamId) => _inStreams[streamId]?.lateDropped ?? 0;

  static Uint8List _pcmBytes(Int16List pcm) {
    final bytes = Uint8List(pcm.length * 2);
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < pcm.length; i++) {
      data.setInt16(i * 2, pcm[i], Endian.little);
    }
    return bytes;
  }

  Future<void> _schedule(int streamId, List<ScheduledVoiceFrame> frames) async {
    try {
      await audio.scheduleVoiceFrames(streamId, frames);
    } catch (_) {
      // Unsupported or the output failed: this frame is silence.
    }
  }

  Future<void> _stopStream(int streamId) async {
    try {
      await audio.stopVoiceStream(streamId);
    } catch (_) {
      // Nothing queued.
    }
  }

  /// V29: nothing of anyone else plays while this side talks.
  void _silenceIncoming() {
    for (final t in side.talkers) {
      if (!_isOwn(t.peerId)) unawaited(_stopStream(t.streamId));
    }
  }

  void _publishTalk() {
    if (_disposed) return;
    final info = side.talkInfo;
    final talkers = [
      for (final t in side.talkers)
        JamTalker(
          peerId: t.peerId,
          name: _nameOf(t.peerId),
          streamId: t.streamId,
          me: _isOwn(t.peerId),
          blocked: isBlocked(t.peerId),
        ),
    ];
    final state = JamTalkState(
      supported: info != null,
      canHear: info != null && _canPlay,
      talkers: List.unmodifiable(talkers),
      maxTalkers: info?.maxTalkers ?? TalkInfo.defaultMaxTalkers,
      phase: _talkPhase,
      block: talkBlock(),
      talkingSince: _talkingSince,
      maxHold: Duration(
        milliseconds: info?.maxHoldMs ?? TalkInfo.defaultMaxHoldMs,
      ),
    );
    // Who this side hears changed: warm the output for a new voice; keep
    // the duck over a leaving one's tail. Only over a bound voice channel:
    // a dropped connection leaves the floor it saw last standing, but no
    // voice can reach it until it is back (and told the floor afresh).
    final audible = side.voiceChannelReady
        ? {for (final t in state.audible) t.streamId}
        : const <int>{};
    final joined = audible.difference(_audibleStreams);
    if (_canPlay && joined.isNotEmpty) {
      // The voice is ~delayMs away: have the clock mapping ready for it.
      if (!sync.voiceClockReady) unawaited(sync.prepareVoiceClock());
      if (_talkOut == null) {
        for (final id in joined) {
          unawaited(_schedule(id, const []));
        }
      }
    }
    if (_audibleStreams.difference(audible).isNotEmpty) {
      _tailUntilUs = monotonicNowUs() + _delayUs + unduckAfterUs;
    }
    _audibleStreams = audible;
    if (_inStreams.length > 32) {
      final live = {for (final t in state.talkers) t.streamId};
      _inStreams.removeWhere((id, _) => !live.contains(id));
    }
    talk.value = state;
    _updateDuck();
  }

  // --- Ducking ------------------------------------------------------------------------

  bool _ducked = false;
  Timer? _unduckTimer;
  int _tailUntilUs = 0;

  /// Whether the music is ducked now (tests).
  @visibleForTesting
  bool get musicDucked => _ducked;

  bool _duckWanted() =>
      !_ended &&
      !_disposed &&
      (_clipActive ||
          _rec != null ||
          _talkOut != null ||
          (_canPlay && _audibleStreams.isNotEmpty && !sync.isOutputSuspended));

  void _updateDuck() {
    if (_duckWanted()) {
      _unduckTimer?.cancel();
      _unduckTimer = null;
      _setDucked(true);
      return;
    }
    if (!_ducked) return;
    if (_ended || _disposed) {
      _unduckTimer?.cancel();
      _unduckTimer = null;
      _setDucked(false);
      return;
    }
    final nowUs = monotonicNowUs();
    final atUs = max(nowUs + unduckAfterUs, _tailUntilUs);
    _unduckTimer?.cancel();
    _unduckTimer = Timer(Duration(microseconds: atUs - nowUs), () {
      _unduckTimer = null;
      if (!_duckWanted()) _setDucked(false);
    });
  }

  void _setDucked(bool ducked) {
    if (_ducked == ducked) return;
    if (ducked && !_canPlay) return;
    _ducked = ducked;
    unawaited(() async {
      try {
        await audio.setMusicDucked(ducked);
      } catch (_) {
        // No duck on this platform.
      }
    }());
  }

  /// The music's output was suspended (or follows the room again): Talk
  /// goes silent with it and ducks nothing; back, the next frames play.
  void _onOutputSuspension(JamOutputSuspension? suspension) {
    if (_disposed || _ended) return;
    if (suspension != null) {
      for (final id in _audibleStreams) {
        unawaited(_stopStream(id));
      }
    } else if (_canPlay && _audibleStreams.isNotEmpty) {
      // The next frames play; the clock is re-read for them now.
      unawaited(sync.prepareVoiceClock());
    }
    _updateDuck();
  }

  // --- Block ----------------------------------------------------------------------------

  final List<_BlockedPerson> _blocked = [];

  bool isBlocked(String peerId) =>
      _blocked.any((person) => person.ids.contains(peerId));

  bool canBlock(String peerId) =>
      !side.isHost &&
      !_disposed &&
      peerId.isNotEmpty &&
      peerId != JamPermissions.hostPeerId &&
      !_isOwn(peerId) &&
      !isBlocked(peerId);

  void blockPeer(String peerId) {
    if (!canBlock(peerId)) return;
    _blocked.add(_BlockedPerson({peerId}, peerId, _nameOf(peerId)));
    onRosterChanged(publish: false);
    _onBlocksChanged();
    if (_clipFrom != null && isBlocked(_clipFrom!)) unawaited(stop());
    for (final t in side.talkers) {
      if (isBlocked(t.peerId)) unawaited(_stopStream(t.streamId));
    }
  }

  void unblockPeer(String peerId) {
    final before = _blocked.length;
    _blocked.removeWhere((person) => person.ids.contains(peerId));
    if (_blocked.length != before) _onBlocksChanged();
  }

  void _onBlocksChanged() {
    blockedPeople.value = List.unmodifiable([
      for (final p in _blocked)
        JamBlockedPerson(peerId: p.latest, name: p.name),
    ]);
    side.chatChanged();
    _publishTalk();
  }

  /// The roster changed: a blocked person back under a new peerId (its
  /// `formerPeerIds` name an old one) stays blocked.
  void onRosterChanged({bool publish = true}) {
    if (_disposed) return;
    var changed = false;
    for (final peer in side.peers) {
      for (final person in _blocked) {
        final known =
            person.ids.contains(peer.peerId) ||
            peer.formerPeerIds.any(person.ids.contains);
        if (!known) continue;
        changed |= person.ids.add(peer.peerId);
        if (person.latest != peer.peerId) {
          person.latest = peer.peerId;
          changed = true;
        }
        if (peer.clientName.isNotEmpty && person.name != peer.clientName) {
          person.name = peer.clientName;
          changed = true;
        }
      }
    }
    if (!publish) return;
    if (changed) {
      _onBlocksChanged();
    } else {
      _publishTalk();
    }
  }

  /// `chat_recredit`: messages of [from] are [to]'s now — a block follows.
  void onRecredit(String from, String to) {
    var changed = false;
    for (final person in _blocked) {
      if (person.ids.contains(from) && person.ids.add(to)) {
        person.latest = to;
        changed = true;
      }
    }
    if (changed) _onBlocksChanged();
  }

  // --- Report -----------------------------------------------------------------------------

  bool get reportsSupported => !side.isHost && side.reportsSupported;

  bool canReport(String peerId) =>
      reportsSupported &&
      !_ended &&
      peerId.isNotEmpty &&
      peerId != JamPermissions.hostPeerId &&
      !_isOwn(peerId);

  Future<JamReportResult> reportMessage(
    JamChatEntry entry,
    JamReportReason reason,
  ) async {
    final id = entry.id;
    if (id == null ||
        entry.delivery != JamChatDelivery.sent ||
        !canReport(entry.from)) {
      return JamReportResult.unsupported;
    }
    if (!side.canSendNow) return JamReportResult.notConnected;
    try {
      return await side.report(chatId: id, reason: reason);
    } catch (_) {
      return JamReportResult.notConnected;
    }
  }

  Future<JamReportResult> reportPeer(
    String peerId,
    JamReportReason reason,
  ) async {
    if (!canReport(peerId)) return JamReportResult.unsupported;
    if (!side.canSendNow) return JamReportResult.notConnected;
    try {
      return await side.report(peerId: peerId, reason: reason);
    } catch (_) {
      return JamReportResult.notConnected;
    }
  }

  // --- Lifecycle ---------------------------------------------------------------------------

  Future<void> debugSetCaptureSource(String? wavPath) async {
    if (kReleaseMode) return;
    try {
      await audio.debugSetVoiceCaptureSource(wavPath);
    } catch (_) {
      // Not a debug build of the plugin, or no voice here.
    }
  }

  void _onAudioEvent(LocaljamAudioEvent event) {
    if (_disposed) return;
    switch (event.kind) {
      case LocaljamAudioEventKind.voiceClipStarted:
        final id = event.clipId;
        if (id != null) _onClipStarted(id);
      case LocaljamAudioEventKind.voiceClipEnded:
        final id = event.clipId;
        if (id != null) _onClipEnded(id, event.reason);
      case LocaljamAudioEventKind.voiceRecordingLevel:
        final rec = _rec;
        if (rec != null) {
          rec.level = (event.level ?? 0).clamp(0.0, 1.0).toDouble();
          if (rec.watch.isRunning) _publishRecording(rec);
        }
      case LocaljamAudioEventKind.voiceRecordingLimitReached:
        final rec = _rec;
        if (rec != null) {
          unawaited(_finish(rec, JamVoiceRecordingEnd.limitSent));
        }
      case LocaljamAudioEventKind.voiceCaptureInterrupted:
        if (event.recording) {
          final rec = _rec;
          if (rec != null) {
            unawaited(_cancel(rec, JamVoiceRecordingEnd.interrupted));
          }
        } else {
          final out = _talkOut;
          if (out != null) {
            out.interruptedBy = JamTalkEnd.interrupted;
            if (out.streamId == null) {
              if (!out.failed.isCompleted) {
                out.failed.complete((
                  event.reason == 'call'
                      ? JamTalkResult.inCall
                      : JamTalkResult.unavailable,
                  null,
                ));
              }
            } else {
              unawaited(_finishTalk(out, JamTalkEnd.interrupted));
            }
          }
        }
      default:
        break;
    }
  }

  /// Permissions changed: a recording or Talk this side may no longer make
  /// stops.
  void onPermissionsChanged() {
    if (_disposed) return;
    final rec = _rec;
    if (rec != null && voiceBlock() != JamVoiceBlock.none) {
      unawaited(_cancel(rec, JamVoiceRecordingEnd.revoked));
    }
    final out = _talkOut;
    if (out != null && talkBlock() != JamTalkBlock.none) {
      if (out.streamId == null) {
        if (!out.failed.isCompleted) {
          out.failed.complete((JamTalkResult.notAllowed, null));
        }
      } else {
        unawaited(_finishTalk(out, JamTalkEnd.revoked));
      }
    }
    _publishTalk();
  }

  /// The connection changed: waiting voice messages go out, Talk stops on
  /// a drop.
  void onConnectionChanged() {
    if (_disposed || _ended) return;
    if (side.canSendNow) {
      for (final draft in _drafts.values.toList()) {
        if (draft.phase == _DraftPhase.waiting) unawaited(_deliver(draft));
      }
    } else {
      final out = _talkOut;
      if (out != null) {
        if (out.streamId == null) {
          if (!out.failed.isCompleted) {
            out.failed.complete((JamTalkResult.notConnected, null));
          }
        } else {
          unawaited(
            _finishTalk(out, JamTalkEnd.disconnected, holdsFloor: false),
          );
        }
      }
    }
    _publishTalk();
  }

  /// The app left the screen: recording and talking are foreground only.
  Future<void> onBackgrounded() async {
    final rec = _rec;
    if (rec != null) await _cancel(rec, JamVoiceRecordingEnd.backgrounded);
    final out = _talkOut;
    if (out != null) {
      if (out.streamId == null) {
        _abandonTalk(out);
        if (!out.failed.isCompleted) {
          out.failed.complete((JamTalkResult.unavailable, null));
        }
        if (!_talkEnds.isClosed) _talkEnds.add(JamTalkEnd.backgrounded);
      } else {
        await _finishTalk(out, JamTalkEnd.backgrounded);
      }
    }
  }

  /// The session ended: everything stops, nothing is kept.
  Future<void> onEnded() async {
    if (_ended) return;
    _ended = true;
    final rec = _rec;
    if (rec != null) await _cancel(rec, null);
    final out = _talkOut;
    if (out != null) {
      if (out.streamId == null) {
        _abandonTalk(out);
        if (!out.failed.isCompleted) {
          out.failed.complete((JamTalkResult.notConnected, null));
        }
      } else {
        await _finishTalk(out, JamTalkEnd.disconnected, holdsFloor: false);
      }
    }
    await stop();
    for (final id in _inStreams.keys.toList()) {
      unawaited(_stopStream(id));
    }
    _inStreams.clear();
    _audibleStreams = {};
    _cache.clear();
    _cachedBytes = 0;
    _drafts.clear();
    _updateDuck();
    _publishTalk();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await onEnded();
    _disposed = true;
    _unduckTimer?.cancel();
    _unduckTimer = null;
    _setDucked(false);
    await _eventSub?.cancel();
    _eventSub = null;
    await _suspensionSub?.cancel();
    _suspensionSub = null;
    await _sweepTempDir();
    _blocked.clear();
    recording.dispose();
    playback.dispose();
    talk.dispose();
    blockedPeople.dispose();
    await _recordingEnds.close();
    await _talkEnds.close();
  }
}

class _Recording {
  _Recording(this.seq);

  final int seq;
  String? path;
  final Stopwatch watch = Stopwatch();
  Timer? ticker;
  double level = 0;
  bool cancelled = false;
}

enum _DraftPhase { waiting, uploading, handedOff, failed }

class _VoiceDraft {
  _VoiceDraft({
    required this.nonce,
    required this.bytes,
    required this.durationUs,
    required this.createdAtMs,
  });

  final String nonce;
  final Uint8List bytes;
  final int durationUs;
  final int createdAtMs;
  ChatAttachment? attachment;
  _DraftPhase phase = _DraftPhase.uploading;
  bool permanent = false;
  bool delivering = false;
}

class _TalkOut {
  StreamSubscription<VoiceFrame>? sub;
  List<VoiceFrame> held = [];
  int? streamId;
  VoiceFrame? half;
  int seq = 0;
  int? lastCaptureUs;
  final ImaAdpcmEncoder encoder = ImaAdpcmEncoder();
  bool released = false;
  bool stopping = false;
  JamTalkEnd? interruptedBy;
  final Completer<(JamTalkResult, int?)> failed = Completer();
}

class _InStream {
  _InStream(this.peerId);

  final String peerId;
  int extraUs = 0;
  int seen = 0;
  int late = 0;
  int maxLateUs = 0;
  int lateDropped = 0;
  int scheduled = 0;
}

class _BlockedPerson {
  _BlockedPerson(this.ids, this.latest, this.name);

  final Set<String> ids;
  String latest;
  String name;
}
