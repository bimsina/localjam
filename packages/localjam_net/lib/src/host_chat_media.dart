// The host's attachment store and voice messages (PROTOCOL.md §6.8,
// protocol 1.5): `POST /chat/media`, `GET|HEAD /chat/media/{id}`, the
// voice `chat_send`, and the host's own [JamHostServer.postVoice].
part of 'host_server.dart';

/// One attachment the host holds (§6.8). Memory only.
class _ChatMedia {
  _ChatMedia({
    required this.id,
    required this.bytes,
    required this.mime,
    required this.durationUs,
  });

  final String id;
  final Uint8List bytes;
  final String mime;
  final int durationUs;

  /// Uploads not posted yet, by device (see `JamHostServer._chatDeviceKey`),
  /// with when each landed (monotonic µs): what makes an attachment
  /// pending, and what its 60 s run from. A device holding one may post it.
  final Map<String, int> claims = {};

  /// The ids of the backlog messages that refer to it. Served only while
  /// there is one.
  final Set<int> refs = {};

  /// The device each guest message among [refs] was posted from: it may
  /// post the bytes again (§6.8). Kept per message, and so bounded by the
  /// backlog — a record of every device that ever uploaded the bytes would
  /// grow by a `clientId` with every rejoin for as long as one message
  /// referred to them.
  final Map<int, String> posters = {};

  /// Whether [deviceKey] uploaded these bytes and may post them now.
  bool mayPost(String deviceKey) =>
      claims.containsKey(deviceKey) || posters.containsValue(deviceKey);

  /// No message refers to it yet: not served, kept while a claim is fresh.
  bool get pending => refs.isEmpty;

  /// The oldest message that refers to it: eviction goes by this (§6.8).
  int get oldestRef => refs.reduce(min);

  ChatAttachment get attachment => ChatAttachment(
    id: id,
    mime: mime,
    sizeBytes: bytes.length,
    durationUs: durationUs,
  );
}

/// How an attachment upload's body ended, and what came of it.
extension _ChatMediaHost on JamHostServer {
  /// Whether [peerId] may post a voice message now (§6.8): it needs
  /// `send_messages` and `send_voice` both.
  bool _mayPostVoice(String peerId) =>
      _permissions.allows(peerId, JamCapability.sendMessages) &&
      _permissions.allows(peerId, JamCapability.sendVoice);

  /// Drops what no longer counts as pending (§6.8): claims older than
  /// [chatMediaPendingTtl], and attachments that are left with neither a
  /// claim nor a message.
  void _sweepChatMedia() {
    if (_chatMedia.isEmpty) return;
    final cutoff = _nowUs() - chatMediaPendingTtl.inMicroseconds;
    final dead = <String>[];
    for (final entry in _chatMedia.values) {
      entry.claims.removeWhere((_, landedUs) => landedUs < cutoff);
      if (entry.refs.isEmpty && entry.claims.isEmpty) dead.add(entry.id);
    }
    dead.forEach(_freeChatMedia);
  }

  void _freeChatMedia(String id) {
    final entry = _chatMedia.remove(id);
    if (entry != null) _chatMediaHeld -= entry.bytes.length;
  }

  /// How many attachments [deviceKey] uploaded and has not posted yet.
  int _pendingChatMediaOf(String deviceKey) => _chatMedia.values
      .where((entry) => entry.claims.containsKey(deviceKey))
      .length;

  /// Bytes of the attachments no message refers to yet: what eviction can
  /// never free.
  int get _pendingChatMediaBytes {
    var bytes = 0;
    for (final entry in _chatMedia.values) {
      if (entry.pending) bytes += entry.bytes.length;
    }
    return bytes;
  }

  /// Evicts the attachments of the oldest messages until [need] more bytes
  /// fit beside everything held and reserved (§6.8). False when even every
  /// referenced attachment gone would not make the room — nothing is
  /// evicted then.
  bool _makeChatMediaRoom(int need) {
    bool fits() =>
        _chatMediaHeld + _chatMediaReserved + need <= chatMediaStoreBytes;
    if (fits()) return true;
    if (_pendingChatMediaBytes + _chatMediaReserved + need >
        chatMediaStoreBytes) {
      return false;
    }
    final byAge = [
      for (final entry in _chatMedia.values)
        if (!entry.pending) entry,
    ]..sort((a, b) => a.oldestRef.compareTo(b.oldestRef));
    for (final entry in byAge) {
      if (fits()) break;
      // The messages stay; their fetch answers 404 from now on, and
      // nothing else announces it (§6.8).
      _freeChatMedia(entry.id);
    }
    return fits();
  }

  /// [message] left the backlog (removed, or let go): it no longer refers
  /// to its attachment, which is freed with its last message unless an
  /// upload of it is still waiting to be posted (§6.8).
  void _releaseChatMediaOf(ChatMessage message) {
    final media = message.media;
    if (media == null) return;
    final entry = _chatMedia[media.id];
    if (entry == null || !entry.refs.remove(message.id)) return;
    entry.posters.remove(message.id);
    if (entry.refs.isEmpty) {
      // A fresh claim keeps it as pending; a stale one is swept with it.
      final cutoff = _nowUs() - chatMediaPendingTtl.inMicroseconds;
      entry.claims.removeWhere((_, landedUs) => landedUs < cutoff);
      if (entry.claims.isEmpty) _freeChatMedia(entry.id);
    }
  }

  /// The device rate bucket for [key] in [buckets], least recently used
  /// forgotten past [JamHostServer.maxChatRateDevices] (§9.1).
  RateBucket _deviceBucket(
    Map<String, RateBucket> buckets,
    String key,
    double perSecond,
    int burst,
  ) {
    final bucket =
        buckets.remove(key) ??
        RateBucket(perSecond: perSecond, capacity: max(1, burst));
    buckets[key] = bucket; // Most recently used last.
    while (buckets.length > JamHostServer.maxChatRateDevices) {
      buckets.remove(buckets.keys.first);
    }
    return bucket;
  }

  // --- POST /chat/media ------------------------------------------------------

  /// `POST /chat/media` (§6.8): an attachment, checked and kept in memory.
  /// The refusals, in order: `401` token, `405` method, `400` mime, `403`
  /// key or rights, `411` no length, `413` too big, `429` one in flight /
  /// pending full / over the voice-upload rate (with `Retry-After`), `507`
  /// no room; then, once the body is in, `408` stalled, `413` over the cap
  /// as read or longer than [maxVoiceDurationUs], `400` not an AAC M4A
  /// without video, `403` the uploader is gone or lost its rights.
  Future<void> _handleChatMediaUpload(HttpRequest req) async {
    if (!_bearerMatches(req.headers.value(HttpHeaders.authorizationHeader))) {
      await _refuseUpload(req, HttpStatus.unauthorized);
      return;
    }
    if (req.method != 'POST') {
      req.response.headers.set(HttpHeaders.allowHeader, 'POST');
      await _refuseUpload(req, HttpStatus.methodNotAllowed);
      return;
    }
    if (req.headers.value('X-LocalJam-Mime') != ChatAttachment.voiceMime) {
      await _refuseUpload(req, HttpStatus.badRequest);
      return;
    }
    // §6.8: who uploads is proved by the upload key, as for §6.4.
    final uploader = _uploaderFor(req.headers.value('X-LocalJam-Upload-Key'));
    final peerId = uploader?.peerId;
    if (uploader == null || peerId == null || !_mayPostVoice(peerId)) {
      await _refuseUpload(req, HttpStatus.forbidden);
      return;
    }
    final declared = req.contentLength;
    if (declared < 0) {
      await _refuseUpload(req, HttpStatus.lengthRequired);
      return;
    }
    if (declared > maxChatMediaBytes) {
      await _refuseUpload(req, HttpStatus.requestEntityTooLarge);
      return;
    }
    _sweepChatMedia();
    final deviceKey = JamHostServer._chatDeviceKey(uploader);
    if ((_chatUploadsInFlight[peerId] ?? 0) >= 1 ||
        _pendingChatMediaOf(deviceKey) >= maxPendingChatMediaPerDevice) {
      await _refuseUpload(req, HttpStatus.tooManyRequests);
      return;
    }
    // §6.8: the store reserves the declared length now; the room taken by
    // pending attachments and other uploads cannot be evicted.
    if (_pendingChatMediaBytes + _chatMediaReserved + declared >
        chatMediaStoreBytes) {
      await _refuseUpload(req, HttpStatus.insufficientStorage);
      return;
    }
    if (voiceUploadsPerSecond > 0) {
      final bucket = _deviceBucket(
        _voiceUploadRates,
        deviceKey,
        voiceUploadsPerSecond,
        voiceUploadBurst,
      );
      if (!bucket.take()) {
        final wait = bucket.until();
        final seconds = max(
          1,
          (wait.inMicroseconds / Duration.microsecondsPerSecond).ceil(),
        );
        req.response.headers.set(HttpHeaders.retryAfterHeader, '$seconds');
        await _refuseUpload(req, HttpStatus.tooManyRequests);
        return;
      }
    }

    var reserved = declared;
    _chatMediaReserved += reserved;
    _chatUploadsInFlight[peerId] = (_chatUploadsInFlight[peerId] ?? 0) + 1;
    void unreserve() {
      _chatMediaReserved -= reserved;
      reserved = 0;
    }

    try {
      final builder = BytesBuilder(copy: false);
      final outcome = await _receiveBody(
        req,
        declared: declared,
        maxBytes: maxChatMediaBytes,
        onChunk: builder.add,
      );
      final failure = switch (outcome.end) {
        _BodyEnd.complete => null,
        _BodyEnd.overLimit => HttpStatus.requestEntityTooLarge,
        _BodyEnd.overBudget => HttpStatus.insufficientStorage,
        _BodyEnd.stalled => HttpStatus.requestTimeout,
        _BodyEnd.aborted => HttpStatus.badRequest,
        _BodyEnd.writeFailed => HttpStatus.insufficientStorage,
      };
      if (failure != null) {
        builder.clear();
        if (outcome.end != _BodyEnd.stalled &&
            outcome.end != _BodyEnd.aborted) {
          await _drainRefused(
            outcome.body,
            remaining: declared - outcome.received,
          );
        }
        await JamHostServer._closeQuietly(req.response, failure);
        unawaited(outcome.body.cancel());
        return;
      }
      final bytes = builder.takeBytes();
      // §6.8: the host derives everything itself, decoding no audio.
      final info = Mp4AudioProbe.probe(bytes);
      final status = switch (info) {
        null => HttpStatus.badRequest,
        Mp4AudioInfo(hasAacTrack: false) => HttpStatus.badRequest,
        Mp4AudioInfo(hasVideoTrack: true) => HttpStatus.badRequest,
        Mp4AudioInfo(:final durationUs) when durationUs <= 0 =>
          HttpStatus.badRequest,
        Mp4AudioInfo(:final durationUs) when durationUs > maxVoiceDurationUs =>
          HttpStatus.requestEntityTooLarge,
        _ => null,
      };
      if (status != null) {
        await JamHostServer._closeQuietly(req.response, status);
        return;
      }
      // The landing (§6.8, as §6.4): the rights are judged again now, as
      // the peer the device holds now. Nothing awaits from here until the
      // store holds the outcome.
      final landing = _landingPeer(uploader);
      if (_closed || landing == null || !_mayPostVoice(landing)) {
        await JamHostServer._closeQuietly(req.response, HttpStatus.forbidden);
        return;
      }
      final id = ChatAttachment.idFromSha256Hex(outcome.digest!);
      unreserve();
      _sweepChatMedia();
      final nowUs = _nowUs();
      var entry = _chatMedia[id];
      final int answer;
      if (entry != null) {
        // Content-derived ids: the same bytes again store nothing (§6.8).
        answer = HttpStatus.ok;
      } else {
        if (!_makeChatMediaRoom(bytes.length)) {
          await JamHostServer._closeQuietly(
            req.response,
            HttpStatus.insufficientStorage,
          );
          return;
        }
        entry = _ChatMedia(
          id: id,
          bytes: bytes,
          mime: ChatAttachment.voiceMime,
          durationUs: info!.durationUs,
        );
        _chatMedia[id] = entry;
        _chatMediaHeld += bytes.length;
        answer = HttpStatus.created;
      }
      entry.claims[deviceKey] = nowUs;
      final res = req.response;
      res.statusCode = answer;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(entry.attachment.toJson()));
      await res.close();
    } finally {
      unreserve();
      final left = (_chatUploadsInFlight[peerId] ?? 1) - 1;
      if (left <= 0) {
        _chatUploadsInFlight.remove(peerId);
      } else {
        _chatUploadsInFlight[peerId] = left;
      }
    }
  }

  // --- GET|HEAD /chat/media/{id} ----------------------------------------------

  /// `GET` / `HEAD /chat/media/{id}` (§6.8): an attachment a message in the
  /// backlog refers to, `no-store`, with `Range`.
  Future<void> _serveChatMedia(HttpRequest req) async {
    final res = req.response;
    if (!_bearerMatches(req.headers.value(HttpHeaders.authorizationHeader))) {
      res.statusCode = HttpStatus.unauthorized;
      await res.close();
      return;
    }
    if (req.method != 'GET' && req.method != 'HEAD') {
      res.statusCode = HttpStatus.methodNotAllowed;
      res.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await res.close();
      return;
    }
    _sweepChatMedia();
    final id = req.uri.path.substring('/chat/media/'.length);
    final entry = ChatAttachment.isValidId(id) ? _chatMedia[id] : null;
    if (entry == null || entry.pending) {
      // Never uploaded, still pending, freed or evicted: gone (§6.8).
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final bytes = entry.bytes;
    final size = bytes.length;
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      // §6.8: a browser's HTTP cache may live on disk; the chat may not.
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    try {
      res.headers.contentType = ContentType.parse(entry.mime);
    } catch (_) {
      res.headers.contentType = ContentType.binary;
    }
    var start = 0;
    var end = size - 1;
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      final range = JamHostServer._parseRange(rangeHeader, size);
      if (range != null && !range.satisfiable) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
        await res.close();
        return;
      }
      if (range != null) {
        start = range.start;
        end = range.end;
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$size',
        );
      }
    }
    res.contentLength = end - start + 1;
    // `dart:io` drops the body of a HEAD response by itself.
    res.add(Uint8List.sublistView(bytes, start, end + 1));
    await res.close();
  }

  // --- Voice chat_send ---------------------------------------------------------

  /// The voice half of a guest `chat_send` (§6.8), after the nonce check:
  /// the rights (`not_allowed`), the attachment held for this device
  /// (`media_gone` — the client uploads again and resends the nonce), the
  /// chat rate (`busy`), then the post with the host's own fallback text.
  /// A `text` in the request is ignored.
  void _onVoiceChatSend(
    _GuestConn conn,
    RequestMessage request,
    String? nonce,
    String deviceKey,
  ) {
    final peerId = conn.peerId!;
    if (!acceptVoiceMessages || !_mayPostVoice(peerId)) {
      _denyChatSend(conn, nonce);
      return;
    }
    _sweepChatMedia();
    final mediaId = request.chatMediaId;
    final entry = mediaId == null ? null : _chatMedia[mediaId];
    if (entry == null || !entry.mayPost(deviceKey)) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.mediaGone,
          message: 'the attachment is not held: upload it again',
          nonce: nonce,
        ),
      );
      return;
    }
    if (!_takeChatRate(deviceKey)) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.busy,
          message: kChatRateLimitedBusyMessage,
          nonce: nonce,
        ),
      );
      return;
    }
    entry.claims.remove(deviceKey);
    final message = _postChat(
      text: ChatText.voiceFallback(entry.durationUs),
      kind: ChatMessage.voiceKind,
      from: peerId,
      name: conn.info?.clientName ?? '',
      device: conn.device,
      nonce: nonce,
      media: entry,
    );
    entry.posters[message.id] = deviceKey;
    if (nonce != null) _rememberChatNonce(deviceKey, nonce, message.id);
  }
}
