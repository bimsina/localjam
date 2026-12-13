// The host's Talk floor and the `/voice` relay (PROTOCOL.md §6.9,
// protocol 1.5).
part of 'host_server.dart';

/// A guest's Talk frame as the host relayed it (§6.9), for the host's own
/// player: [peerId] is the talker, [frame] the frame byte for byte as it
/// went on to every other voice socket.
class JamRelayedTalkFrame {
  const JamRelayedTalkFrame(this.peerId, this.frame);

  final String peerId;
  final TalkFrame frame;

  @override
  String toString() =>
      'JamRelayedTalkFrame($peerId, stream ${frame.streamId} '
      'seq ${frame.seq})';
}

/// One hold of the floor (§6.9).
class _Talk {
  _Talk({
    required this.peerId,
    required this.streamId,
    required this.grantedUs,
    required this.relay,
  }) : lastRelayUs = grantedUs;

  final String peerId;
  final int streamId;
  final int grantedUs;

  /// When a frame of this stream was last relayed (the grant until one
  /// is): [JamHostServer.talkIdleRelease] runs from it.
  int lastRelayUs;

  /// The last `seq` relayed; a frame must be past it.
  int lastSeq = -1;

  /// [JamHostServer.relayFramesPerSecond]: the rest are dropped.
  final RateBucket relay;

  /// Fires at the earlier of the hold's end and the idle release, and
  /// either releases the floor or re-arms for what is left.
  Timer? timer;

  Talker get talker => Talker(peerId: peerId, streamId: streamId);
}

/// One `/voice` socket (§6.9): half-open until its `voice_hello`, then
/// bound to the joined peer whose key it presented.
class _VoiceConn {
  _VoiceConn(this.ws, {required this.socket, required this.openedUs})
    : _writtenBefore = socket?.bytesWritten ?? 0;

  final WebSocket ws;
  final GuardedSocket? socket;
  final int openedUs;
  final int _writtenBefore;

  /// The control connection it is bound to; null while half-open.
  _GuestConn? owner;

  /// Streams this socket has been told about (`voice_ready`,
  /// `voice_stream`): a frame of any other is preceded by `voice_stream`.
  final Set<int> announced = {};

  /// Wire bytes of everything the host queued on [ws].
  int queuedBytes = 0;

  bool closed = false;

  bool get bound => owner != null;

  /// Bytes queued for [ws] the kernel has not taken yet (§9.1); null
  /// without a [socket] to ask.
  int? get backlog {
    final socket = this.socket;
    if (socket == null) return null;
    return queuedBytes - (socket.bytesWritten - _writtenBefore);
  }
}

extension _TalkHost on JamHostServer {
  /// The close codes of the voice socket (§6.9).
  static const int closeBadHello = 4001;
  static const int closeReplaced = 4002;
  static const int closeControlGone = 4003;

  /// The most a voice socket may send before its `voice_hello` (§9.1).
  static const int preHelloVoiceBytes = 1024;

  /// One voice-socket message as it arrives (§9.1).
  static const int maxVoiceBinaryBytes = 2048;
  static const int maxVoiceTextBytes = 1024;

  /// Half-open voice sockets (§9.1), apart from the control plane's.
  static const int maxPendingVoiceSockets = 8;

  /// What a bound voice socket may send (§9.1).
  static const int voiceFramesPerSecond = 60;
  static const int voiceFrameBurst = 120;
  static const int voiceBytesPerSecond = 64 * 1024;
  static const int voiceByteBurst = 256 * 1024;

  /// The window a frame's `captureTimeUs` must lie in (§6.9).
  static const int capturePastUs = 1000000;
  static const int captureFutureUs = 250000;

  /// The one frame shape 1.5 relays (§6.9): codec 1, 16 kHz, 640 samples.
  static int get frameBytes =>
      TalkFrame.headerLength +
      ImaAdpcm.payloadBytes(TalkInfo.defaultFrameSamples);

  List<Talker> get _talkers =>
      List.unmodifiable([for (final talk in _floor) talk.talker]);

  _Talk? _talkOf(String peerId) {
    for (final talk in _floor) {
      if (talk.peerId == peerId) return talk;
    }
    return null;
  }

  TalkInfo get _talkInfo => TalkInfo(
    delayMs: talkDelayMs,
    maxTalkers: maxTalkers,
    maxHoldMs: maxTalkHold.inMilliseconds,
    talkers: _talkers,
  );

  // --- The floor -------------------------------------------------------------

  /// Grants [peerId] the floor (the caller has checked it may have it and
  /// that there is room) and broadcasts it.
  _Talk _grantTalk(String peerId) {
    final nowUs = _nowUs();
    final talk = _Talk(
      peerId: peerId,
      streamId: ++_lastStreamId, // §6.9: never reused within the session.
      grantedUs: nowUs,
      relay: RateBucket(
        perSecond: max(1, relayFramesPerSecond),
        capacity: max(1, relayFrameBurst),
      ),
    );
    _floor.add(talk);
    _armTalkTimer(talk);
    _floorChanged();
    return talk;
  }

  void _armTalkTimer(_Talk talk) {
    talk.timer?.cancel();
    final nowUs = _nowUs();
    final holdEndUs = talk.grantedUs + maxTalkHold.inMicroseconds;
    final idleEndUs = talk.lastRelayUs + talkIdleRelease.inMicroseconds;
    final dueUs = min(holdEndUs, idleEndUs);
    talk.timer = Timer(Duration(microseconds: max(0, dueUs - nowUs)), () {
      if (!_floor.contains(talk) || _closed) return;
      final now = _nowUs();
      if (now >= talk.grantedUs + maxTalkHold.inMicroseconds ||
          now >= talk.lastRelayUs + talkIdleRelease.inMicroseconds) {
        _releaseTalk(talk.peerId); // §6.9: the hold, or 3 s of silence.
      } else {
        _armTalkTimer(talk); // A frame came since: what is left of it.
      }
    });
  }

  /// Releases [peerId]'s hold of the floor, if it has one, and broadcasts
  /// the floor. True if it had one.
  bool _releaseTalk(String peerId) {
    final talk = _talkOf(peerId);
    if (talk == null) return false;
    talk.timer?.cancel();
    _floor.remove(talk);
    for (final voice in _voiceConns) {
      voice.announced.remove(talk.streamId);
    }
    _floorChanged();
    return true;
  }

  /// `talk` to every joined peer (§6.9), and [JamHostServer.talkChanges].
  void _floorChanged() {
    if (_closed) return;
    final talkers = _talkers;
    _broadcast(TalkMessage(talkers: talkers));
    if (!_talkChanges.isClosed) _talkChanges.add(talkers);
  }

  /// §6.9: a talker who lost `talk` (the room's policy, or their own
  /// override) loses the floor.
  void _recheckFloor() {
    for (final talk in List.of(_floor)) {
      if (talk.peerId == JamPermissions.hostPeerId) continue;
      if (!_permissions.allows(talk.peerId, JamCapability.talk)) {
        _releaseTalk(talk.peerId);
      }
    }
  }

  /// One guest `talk_start` (§6.9), already within the request rate: the
  /// capability and a bound voice socket (`not_allowed`), already talking
  /// (nothing), the device's talk-start rate (`busy`), a full floor
  /// (`busy`), then the grant.
  void _onTalkStart(_GuestConn conn, String? nonce) {
    final peerId = conn.peerId!;
    if (!offerTalk ||
        !_permissions.allows(peerId, JamCapability.talk) ||
        conn.voice == null) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.notAllowed,
          message: 'not allowed: ${RequestAction.talkStart.wire}',
          nonce: nonce,
        ),
      );
      _emit(
        JamHostEvent._(
          JamHostEventKind.requestDenied,
          peerId: peerId,
          deniedAction: RequestAction.talkStart,
        ),
      );
      return;
    }
    if (_talkOf(peerId) != null) return; // §6.9: nothing happens.
    if (talkStartsPerSecond > 0 &&
        !_deviceBucket(
          _talkStartRates,
          JamHostServer._chatDeviceKey(conn),
          talkStartsPerSecond,
          talkStartBurst,
        ).take()) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.busy,
          message: 'talking too often: try again in a moment',
          nonce: nonce,
        ),
      );
      return;
    }
    if (_floor.length >= maxTalkers) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.busy,
          message: 'the floor is full',
          nonce: nonce,
        ),
      );
      return;
    }
    _grantTalk(peerId);
  }

  // --- The voice socket ------------------------------------------------------

  /// `GET /voice` (§6.9): a WebSocket with no token; its first frame binds
  /// it.
  Future<void> _handleVoiceUpgrade(HttpRequest req) async {
    final res = req.response;
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      res.persistentConnection = false;
      res.statusCode = HttpStatus.upgradeRequired;
      await res.close();
      return;
    }
    final pending = _voiceConns.where((v) => !v.bound).length;
    if (pending >= maxPendingVoiceSockets) {
      res.persistentConnection = false;
      res.statusCode = HttpStatus.serviceUnavailable;
      await res.close();
      return;
    }
    _VoiceConn? voice;
    final socket = _guard?.socketFor(req.connectionInfo);
    final withinBudget =
        socket?.limitUntilTrusted(
          preHelloVoiceBytes,
          maxMessageBytes: maxVoiceTextBytes,
          onExceeded: () {
            final v = voice;
            if (v == null) return; // Still upgrading: destroyed shortly.
            _closeVoice(v, WebSocketStatus.policyViolation);
          },
        ) ??
        true;
    if (!withinBudget) {
      await JamHostServer._closeQuietly(res, HttpStatus.badRequest);
      return;
    }
    // No permessage-deflate, as on the control plane: the caps are on
    // messages as they arrive.
    final ws = await WebSocketTransformer.upgrade(
      req,
      compression: CompressionOptions.compressionOff,
    );
    if (_closed) {
      unawaited(ws.close(WebSocketStatus.goingAway).catchError((_) {}));
      return;
    }
    final opened = voice = _VoiceConn(ws, socket: socket, openedUs: _nowUs());
    _voiceConns.add(opened);
    ws.listen(
      (data) => _onVoiceData(opened, data),
      onDone: () => _onVoiceGone(opened),
      onError: (Object _) => _onVoiceGone(opened),
      cancelOnError: true,
    );
  }

  void _onVoiceData(_VoiceConn voice, Object? data) {
    if (voice.closed || !_voiceConns.contains(voice)) return;
    if (data is String) {
      if (JamHostServer._frameExceeds(data, maxVoiceTextBytes)) {
        _closeVoice(voice, WebSocketStatus.policyViolation);
        return;
      }
      if (voice.bound) return; // §6.9: a guest sends no other text.
      Message? message;
      try {
        final decoded = JamHostServer._codec.decode(data);
        if (decoded.isSupportedVersion) message = decoded.message;
      } on ProtocolException {
        message = null;
      }
      final owner = message is VoiceHelloMessage
          ? _voiceOwnerFor(message.key)
          : null;
      if (owner == null) {
        _closeVoice(voice, closeBadHello);
        return;
      }
      _bindVoice(voice, owner);
      return;
    }
    if (data is! List<int>) return;
    if (data.length > maxVoiceBinaryBytes) {
      _closeVoice(voice, WebSocketStatus.policyViolation);
      return;
    }
    final owner = voice.owner;
    if (owner == null) {
      _closeVoice(voice, closeBadHello); // A first frame that is no hello.
      return;
    }
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _relayGuestFrame(owner, bytes);
  }

  /// The joined peer whose voice key is [key] (§6.9), or null. Compared in
  /// constant time per peer, like the session token.
  _GuestConn? _voiceOwnerFor(String key) {
    if (key.isEmpty) return null;
    for (final conn in _peers.values) {
      final own = conn.voiceKey;
      if (own != null && JamHostServer._secureEquals(own, key)) return conn;
    }
    return null;
  }

  void _bindVoice(_VoiceConn voice, _GuestConn owner) {
    final old = owner.voice;
    if (old != null && old != voice) {
      // §6.9: one voice socket per peer; the newer replaces the older. A
      // talker keeps the floor: its voice goes on on the new socket.
      old.owner = null;
      _closeVoice(old, closeReplaced);
    }
    owner.voice = voice;
    voice.owner = owner;
    voice.socket?.trust(
      maxMessageBytes: maxVoiceBinaryBytes,
      bytesPerSecond: voiceBytesPerSecond,
      byteBurst: voiceByteBurst,
      framesPerSecond: voiceFramesPerSecond,
      frameBurst: voiceFrameBurst,
    );
    final streams = [
      for (final talk in _floor)
        if (talk.peerId != owner.peerId) talk.talker,
    ];
    voice.announced.addAll([for (final s in streams) s.streamId]);
    _voiceAddText(voice, VoiceReadyMessage(streams: streams), force: true);
  }

  /// The socket ended (closed by the guest, or a network error).
  void _onVoiceGone(_VoiceConn voice) {
    if (!_voiceConns.remove(voice)) return; // Closed by the host already.
    voice.closed = true;
    final owner = voice.owner;
    voice.owner = null;
    if (owner != null && identical(owner.voice, voice)) {
      owner.voice = null;
      // §6.9: a talker whose voice socket closes loses the floor.
      final peerId = owner.peerId;
      if (peerId != null && !_closed) _releaseTalk(peerId);
    }
  }

  /// Closes [voice] with [code] and forgets it. A talker whose voice socket
  /// it was loses the floor (§6.9: a `1008` over a bound is a close like
  /// any other); a socket replaced by the peer's newer one was unbound
  /// first, so its talker keeps it.
  void _closeVoice(_VoiceConn voice, int code) {
    _voiceConns.remove(voice);
    voice.closed = true;
    final owner = voice.owner;
    voice.owner = null;
    unawaited(voice.ws.close(code).catchError((_) {}));
    if (owner != null && identical(owner.voice, voice)) {
      owner.voice = null;
      final peerId = owner.peerId;
      if (peerId != null && !_closed) _releaseTalk(peerId);
    }
  }

  /// [conn]'s control connection is being dropped (§6.9): its voice socket
  /// goes with it (`4003`), and so does its hold of the floor.
  void _dropVoiceOf(_GuestConn conn) {
    final voice = conn.voice;
    if (voice != null) _closeVoice(voice, closeControlGone);
    final peerId = conn.peerId;
    if (peerId != null && !_closed) _releaseTalk(peerId);
  }

  /// Session end (§6.9): after `session_ended`, every voice socket closes
  /// `1000`, and the floor is gone.
  void _closeTalkOnSessionEnd() {
    for (final talk in _floor) {
      talk.timer?.cancel();
    }
    _floor.clear();
    for (final voice in List.of(_voiceConns)) {
      _closeVoice(voice, WebSocketStatus.normalClosure);
    }
    _voiceConns.clear();
    _talkStartRates.clear();
  }

  /// Half-open voice sockets past their 10 s (§6.9): `4001`.
  void _expireVoiceHellos(int nowUs) {
    final limitUs = helloTimeout.inMicroseconds;
    for (final voice in List.of(_voiceConns)) {
      if (!voice.bound && nowUs - voice.openedUs > limitUs) {
        _closeVoice(voice, closeBadHello);
      }
    }
  }

  // --- Relaying --------------------------------------------------------------

  /// A binary frame from [owner]'s bound voice socket (§6.9): relayed when
  /// every check passes, dropped without an answer otherwise.
  void _relayGuestFrame(_GuestConn owner, Uint8List bytes) {
    final peerId = owner.peerId;
    if (peerId == null || bytes.length != frameBytes) return;
    final talk = _talkOf(peerId);
    if (talk == null) return; // Holds no floor.
    final frame = TalkFrame.tryDecode(bytes);
    if (frame == null ||
        bytes[0] != TalkFrame.version1 ||
        bytes[3] != TalkFrame.headerLength ||
        frame.codec != TalkCodec.imaAdpcm ||
        frame.sampleRate != TalkInfo.defaultSampleRate ||
        frame.sampleCount != TalkInfo.defaultFrameSamples ||
        frame.streamId != talk.streamId ||
        frame.seq <= talk.lastSeq) {
      return;
    }
    final nowUs = _nowUs();
    if (frame.captureTimeUs < nowUs - capturePastUs ||
        frame.captureTimeUs > nowUs + captureFutureUs) {
      return;
    }
    if (!talk.relay.take()) return; // §9.1: over the relay rate.
    talk.lastSeq = frame.seq;
    talk.lastRelayUs = nowUs;
    _relay(talk, bytes, except: owner.voice);
    if (!_talkFrames.isClosed) {
      _talkFrames.add(JamRelayedTalkFrame(peerId, frame));
    }
  }

  /// Sends [bytes] of [talk]'s stream to every bound voice socket but
  /// [except] — each told who the stream is first — dropping it for any
  /// whose unsent bytes are over [JamHostServer.voiceSocketBacklogBytes].
  void _relay(_Talk talk, Uint8List bytes, {_VoiceConn? except}) {
    for (final voice in List.of(_voiceConns)) {
      if (!voice.bound || identical(voice, except) || voice.closed) continue;
      if (!voice.announced.contains(talk.streamId)) {
        if (!_voiceAddText(voice, VoiceStreamMessage(stream: talk.talker))) {
          continue; // Over its backlog: neither the news nor the frame.
        }
        voice.announced.add(talk.streamId);
      }
      _voiceAddBytes(voice, bytes);
    }
  }

  bool _voiceOverBacklog(_VoiceConn voice) {
    final backlog = voice.backlog;
    return backlog != null && backlog > voiceSocketBacklogBytes;
  }

  bool _voiceAddText(_VoiceConn voice, Message message, {bool force = false}) {
    if (voice.closed || voice.ws.readyState != WebSocket.open) return false;
    if (!force && _voiceOverBacklog(voice)) return false;
    final frame = JamHostServer._codec.encode(message, seq: _seq++);
    try {
      voice.ws.add(frame);
      voice.queuedBytes += JamHostServer._wireBytes(frame);
      return true;
    } on StateError {
      return false;
    }
  }

  bool _voiceAddBytes(_VoiceConn voice, Uint8List bytes) {
    if (voice.closed || voice.ws.readyState != WebSocket.open) return false;
    if (_voiceOverBacklog(voice)) return false; // §9.1: dropped, not queued.
    try {
      voice.ws.add(bytes);
      final n = bytes.length;
      voice.queuedBytes += n + (n < 126 ? 2 : (n < 65536 ? 4 : 10));
      return true;
    } on StateError {
      return false;
    }
  }
}
