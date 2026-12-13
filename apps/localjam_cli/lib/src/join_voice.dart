/// The `join` command's voice (PROTOCOL.md §6.8–§6.10): sending voice
/// messages from M4A files, fetching posted ones, the voice socket and
/// every Talk stream it carries, talking from a WAV, and reports — each
/// logged in the stable lines of `voice_cli.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:localjam_net/localjam_net.dart';

import 'chat_cli.dart';
import 'talk_cli.dart';
import 'voice_cli.dart';
import 'wav.dart';

/// A voice message sent and not yet posted (§6.8).
class _VoiceSend {
  _VoiceSend(this.bytes);

  final Uint8List bytes;

  /// Re-uploaded once already after a `media_gone` (V17).
  bool reuploaded = false;
}

/// One guest's voice, Talk and reports, on top of a connected
/// [JamGuestClient]. [start] it once joined, [close] it before the client.
class GuestVoice {
  GuestVoice(
    this.client,
    this.log, {
    this.fetchVoice = false,
    this.voiceOutDir,
    this.talkOutDir,
    this.openVoiceSocket = true,
    this.selfName = '',
    void Function(ErrorMessage error)? onOtherError,
    this.grantTimeout = const Duration(seconds: 5),
    this.reportTimeout = const Duration(seconds: 10),
    this.voiceReadyTimeout = const Duration(seconds: 10),
  }) : onOtherError = onOtherError ?? ((e) => log(formatChatNotSent(e)));

  final JamGuestClient client;
  final void Function(String line) log;

  /// Fetch every voice message posted, the backlog's included
  /// (`--fetch-voice`), and log each.
  final bool fetchVoice;

  /// Also write each fetched recording here (`--voice-out`).
  final String? voiceOutDir;

  /// Write each received Talk stream here as a WAV (`--talk-out`).
  final String? talkOutDir;

  /// Open the voice socket when the host offers Talk (a listener needs it
  /// as much as a talker).
  final bool openVoiceSocket;

  /// This guest's own name (`hello.clientName`), for lines about itself.
  final String selfName;

  /// An error with a nonce this object did not send: a text chat send's.
  final void Function(ErrorMessage error) onOtherError;

  final Duration grantTimeout;
  final Duration reportTimeout;
  final Duration voiceReadyTimeout;

  late final TalkListener _listener = TalkListener(
    delayMs: () => client.talk?.delayMs ?? TalkInfo.defaultDelayMs,
    keepAudio: talkOutDir != null,
    onEnded: _onStreamEnded,
  );

  final List<StreamSubscription<Object?>> _subs = [];
  final Map<String, _VoiceSend> _voiceSends = {};
  final Map<String, Timer> _reports = {};
  final Map<String, String> _names = {};
  final Set<int> _fetched = {};
  Future<void> _fetchChain = Future.value();

  JamVoiceChannel? _channel;
  bool _bound = false;
  bool _talking = false;
  String? _talkNonce;
  Completer<String?>? _grant;
  bool _started = false;
  bool _closed = false;
  bool _clientDone = false;

  /// Whether the voice socket is bound now (`voice_ready` received).
  bool get voiceReady => _bound;

  /// Whether a Talk run is under way.
  bool get talking => _talking;

  /// Subscribes, logs what the host offers, fetches the backlog's voice
  /// messages (with [fetchVoice]) and opens the voice socket.
  void start() {
    if (_started) return;
    _started = true;
    for (final peer in client.peers) {
      _names[peer.peerId] = peer.clientName;
    }
    _subs
      ..add(client.chatEvents.listen(_onChat))
      ..add(client.errors.where((e) => e.nonce != null).listen(_onError))
      ..add(client.talkChanges.listen(_onFloor))
      ..add(client.reportAcks.listen(_onReportAck))
      ..add(
        client.peerEvents.listen((e) {
          final peer = e.peer;
          if (peer != null) _names[peer.peerId] = peer.clientName;
        }),
      );
    unawaited(client.done.then((_) => _clientDone = true));
    final chat = client.chat;
    log(
      formatVoiceSupport(
        messages: chat?.kinds.contains(ChatMessage.voiceKind) ?? false,
        talk: client.talk,
        reports: client.reportsSupported,
      ),
    );
    final talkers = client.talk?.talkers ?? const <Talker>[];
    if (talkers.isNotEmpty) log(formatTalkFloor(talkers, _nameOf));
    if (fetchVoice) {
      for (final message in chat?.messages ?? const <ChatMessage>[]) {
        if (message.isVoice && message.media != null) _queueFetch(message);
      }
    }
    if (openVoiceSocket && client.talk != null && client.voiceKey != null) {
      unawaited(_voiceLoop());
    }
  }

  /// Ends the streams being received (logging each), stops a Talk run and
  /// closes the voice socket.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final timer in _reports.values) {
      timer.cancel();
    }
    _reports.clear();
    _listener.close();
    final grant = _grant;
    if (grant != null && !grant.isCompleted) grant.complete('quit');
    await _channel?.close();
    for (final sub in _subs) {
      await sub.cancel();
    }
  }

  String _nameOf(String peerId) {
    if (peerId == client.selfPeerId) return selfName;
    for (final peer in client.peers) {
      if (peer.peerId == peerId) return peer.clientName;
    }
    return _names[peerId] ?? '';
  }

  // --- Voice messages (§6.8) ----------------------------------------------

  /// Sends the M4A file at [path] as a voice message.
  Future<void> sendVoiceFile(String path) async {
    final Uint8List bytes;
    try {
      bytes = await File(path).readAsBytes();
    } on FileSystemException {
      log(formatVoiceNotSent('cannot read $path'));
      return;
    }
    await sendVoiceBytes(bytes);
  }

  /// Uploads [bytes] and sends them as a voice message: `voice uploaded`,
  /// then the host's `chat` line — or `! voice not sent (…)`.
  Future<void> sendVoiceBytes(Uint8List bytes) async {
    if (_closed) return;
    final media = await _upload(bytes);
    if (media == null || _closed) return;
    log(formatVoiceUploaded(media));
    final nonce = ChatText.newNonce();
    _voiceSends[nonce] = _VoiceSend(bytes);
    client.requestChatSendVoice(nonce: nonce, mediaId: media.id);
  }

  Future<ChatAttachment?> _upload(Uint8List bytes) async {
    try {
      return await client.uploadChatMedia(bytes);
    } on JamChatMediaRefused catch (e) {
      log(formatVoiceNotSent('${e.status}'));
    } on TimeoutException {
      log(formatVoiceNotSent('timeout'));
    } on Object catch (e) {
      log(formatVoiceNotSent('$e'));
    }
    return null;
  }

  Future<void> _onVoiceSendError(
    String nonce,
    _VoiceSend send,
    ErrorMessage error,
  ) async {
    // V17: the host no longer holds the upload (a long reconnect outlived
    // its 60 s): upload the same bytes (same id) and send the same nonce,
    // once.
    if (error.code == ErrorCode.mediaGone && !send.reuploaded) {
      send.reuploaded = true;
      final media = await _upload(send.bytes);
      if (media == null || _closed) {
        _voiceSends.remove(nonce);
        return;
      }
      client.requestChatSendVoice(nonce: nonce, mediaId: media.id);
      return;
    }
    _voiceSends.remove(nonce);
    log(formatVoiceNotSent(error.code.wire));
  }

  void _onChat(JamChatEvent event) {
    if (event.kind != JamChatEventKind.posted) return;
    final message = event.message!;
    final nonce = message.nonce;
    if (nonce != null) _voiceSends.remove(nonce);
    if (fetchVoice && message.isVoice && message.media != null) {
      _queueFetch(message);
    }
  }

  void _queueFetch(ChatMessage message) {
    if (!_fetched.add(message.id)) return;
    _fetchChain = _fetchChain.then((_) => _fetch(message));
  }

  Future<void> _fetch(ChatMessage message) async {
    if (_closed) return;
    final media = message.media!;
    try {
      final bytes = await client.fetchChatMedia(media);
      if (_closed) return;
      final id = ChatAttachment.idFromSha256Hex(
        sha256.convert(bytes).toString(),
      );
      if (id != media.id) {
        log('! voice fetched #${message.id} does not match ${media.id}');
      }
      log(formatVoiceFetched(message.id, bytes.length));
      final dir = voiceOutDir;
      if (dir != null) {
        final path = '$dir/${voiceOutFileName(message.id, media.id)}';
        await File(path).writeAsBytes(bytes, flush: true);
        log(formatVoiceSaved(message.id, path));
      }
    } on JamChatMediaGone {
      log(formatVoiceGone(message.id, 404));
    } on JamHttpStatusException catch (e) {
      log('! voice fetch failed #${message.id} (${e.statusCode})');
    } on Object catch (e) {
      if (!_closed) log('! voice fetch failed #${message.id} ($e)');
    }
  }

  // --- Errors carrying a nonce --------------------------------------------

  void _onError(ErrorMessage error) {
    final nonce = error.nonce!;
    if (nonce == _talkNonce) {
      final grant = _grant;
      if (grant != null && !grant.isCompleted) grant.complete(error.code.wire);
      return;
    }
    final send = _voiceSends[nonce];
    if (send != null) {
      unawaited(_onVoiceSendError(nonce, send, error));
      return;
    }
    final report = _reports.remove(nonce);
    if (report != null) {
      report.cancel();
      log(formatReportNotSent(error.code.wire));
      return;
    }
    onOtherError(error);
  }

  // --- Reports (§6.10) ----------------------------------------------------

  /// Reports the message [chatId] or the person [peerId] to the host:
  /// `> report …`, then `report sent nonce=…` or `! report not sent (…)`.
  void report({int? chatId, String? peerId, JamReportReason? reason}) {
    if (_closed) return;
    final nonce = ChatText.newNonce();
    log(
      formatReportSending(
        chatId: chatId,
        peerId: peerId,
        reason: reason,
        nonce: nonce,
      ),
    );
    _reports[nonce] = Timer(reportTimeout, () {
      if (_reports.remove(nonce) != null) {
        log(formatReportNotSent('timeout'));
      }
    });
    client.requestReport(
      nonce: nonce,
      chatId: chatId,
      peerId: peerId,
      reason: reason,
    );
  }

  void _onReportAck(String nonce) {
    final timer = _reports.remove(nonce);
    if (timer == null) return;
    timer.cancel();
    log(formatReportSent(nonce));
  }

  // --- Talk (§6.9) --------------------------------------------------------

  void _onFloor(List<Talker> talkers) {
    log(formatTalkFloor(talkers, _nameOf));
    _listener.onFloor(talkers);
    final grant = _grant;
    if (grant != null &&
        !grant.isCompleted &&
        talkers.any((t) => t.peerId == client.selfPeerId)) {
      grant.complete(null);
    }
  }

  int? _ownStream() {
    for (final t in client.talk?.talkers ?? const <Talker>[]) {
      if (t.peerId == client.selfPeerId) return t.streamId;
    }
    return null;
  }

  /// Talks from the WAV (or `.pcm`) at [path] — looped or cut to [length]
  /// when given (`--talk-for`).
  Future<void> talkFile(String path, {Duration? length}) async {
    final Int16List pcm;
    try {
      pcm = await readTalkPcm(path);
    } on FormatException catch (e) {
      log('! talk: $path: ${e.message}');
      return;
    } on FileSystemException {
      log('! talk: cannot read $path');
      return;
    }
    await talk(encodeTalkPayloads(talkPcmFor(pcm, length)));
  }

  /// Takes the floor, sends [payloads] in real time and gives the floor
  /// back: `talk started stream N` … `talk stopped stream N: … frames
  /// sent`, or `! talk refused (…)`.
  Future<void> talk(List<Uint8List> payloads) async {
    if (_closed) return;
    if (_talking) {
      log(formatTalkRefused('already talking'));
      return;
    }
    _talking = true;
    try {
      // §6.9: talk_start needs a bound voice socket; a host without Talk
      // refuses it, which is the line to show.
      if (client.talk != null && openVoiceSocket) {
        await _waitFor(() => _bound, voiceReadyTimeout);
      }
      // Every frame is stamped on the session clock (§4).
      await _waitFor(() => client.clock.isSynchronized, voiceReadyTimeout);
      if (_closed) return;
      if (!client.clock.isSynchronized) {
        log(formatTalkRefused('clock not synchronized'));
        return;
      }
      final nonce = ChatText.newNonce();
      final grant = Completer<String?>();
      _talkNonce = nonce;
      _grant = grant;
      client.requestTalkStart(nonce: nonce);
      final refusal = await grant.future.timeout(
        grantTimeout,
        onTimeout: () => 'timeout',
      );
      _talkNonce = null;
      _grant = null;
      final streamId = _ownStream();
      if (refusal != null || streamId == null) {
        // A grant may still be on its way after a timeout: give it back.
        if (refusal == 'timeout') client.requestTalkStop();
        if (!_closed) log(formatTalkRefused(refusal ?? 'timeout'));
        return;
      }
      log(formatTalkStarted(streamId));
      final result = await sendTalk(
        payloads: payloads,
        streamId: streamId,
        sessionNowUs: () => client.sessionNowUs,
        send: (frame) => _channel?.send(frame) ?? false,
        released: () => _ownStream() != streamId,
        stopped: () => _closed || _clientDone,
      );
      if (result.end != TalkEnd.released) client.requestTalkStop();
      log(formatTalkStopped(result, streamId));
    } finally {
      _talking = false;
    }
  }

  Future<void> _waitFor(bool Function() condition, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition() && !_closed && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Keeps a voice socket open while the control connection stands (§6.9:
  /// reopened after a close, backing off 0.5 s → 5 s).
  Future<void> _voiceLoop() async {
    var backoff = const Duration(milliseconds: 500);
    while (!_closed && !_clientDone) {
      final JamVoiceChannel channel;
      try {
        channel = await client.openVoiceChannel(timeout: voiceReadyTimeout);
      } on Object catch (e) {
        if (_closed || _clientDone) return;
        log('! voice socket: $e');
        await Future<void>.delayed(backoff);
        backoff = _next(backoff);
        continue;
      }
      if (_closed) {
        await channel.close();
        return;
      }
      _channel = channel;
      backoff = const Duration(milliseconds: 500);
      final events = channel.events.listen(_onVoiceEvent);
      final code = await channel.done;
      await events.cancel();
      _channel = null;
      _bound = false;
      if (_closed || _clientDone) return;
      log('voice socket closed${code == null ? '' : ' ($code)'}');
      // 4003: the control connection that issued the key is gone; this
      // client does not resume.
      if (code == 4003) return;
      await Future<void>.delayed(backoff);
      backoff = _next(backoff);
    }
  }

  static Duration _next(Duration d) =>
      d * 2 > const Duration(seconds: 5) ? const Duration(seconds: 5) : d * 2;

  void _onVoiceEvent(JamVoiceEvent event) {
    switch (event) {
      case JamVoiceReady(:final streams):
        _bound = true;
        _listener.markLive(streams);
        log(
          streams.isEmpty
              ? 'voice ready'
              : 'voice ready: ${streams.map((s) => '${talkerLabel(s.peerId, _nameOf(s.peerId))} (stream ${s.streamId})').join(', ')}',
        );
      case JamVoiceStreamStarted():
        break;
      case JamVoiceFrame(:final peerId, :final frame):
        _listener.onFrame(
          peerId,
          frame,
          client.clock.isSynchronized ? client.sessionNowUs : null,
        );
    }
  }

  void _onStreamEnded(TalkStreamTracker stream) =>
      logStreamEnded(stream, _nameOf(stream.peerId), log, talkOutDir);
}

/// [pcm] looped or cut to [length] (`--talk-for`), or as it is.
Int16List talkPcmFor(Int16List pcm, Duration? length) => length == null
    ? pcm
    : loopPcm(pcm, length.inMicroseconds * talkSampleRate ~/ 1000000);

/// Logs one ended stream — the summary and timing lines — and writes its
/// audio under [talkOutDir] when given.
void logStreamEnded(
  TalkStreamTracker stream,
  String name,
  void Function(String line) log,
  String? talkOutDir,
) {
  final summary = stream.summary(name: name);
  log(formatTalkStreamEnded(summary));
  log(formatTalkStreamTiming(summary));
  if (talkOutDir == null) return;
  final pcm = stream.decodedPcm();
  if (pcm == null) return;
  final path = '$talkOutDir/${talkOutFileName(stream.streamId, stream.peerId)}';
  try {
    File(path).writeAsBytesSync(encodeWav(pcm), flush: true);
    log(formatTalkSaved(stream.streamId, path));
  } on FileSystemException catch (e) {
    log('! talk: cannot write $path (${e.osError?.message ?? e.message})');
  }
}
