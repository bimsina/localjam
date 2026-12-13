// The guest's side of voice (PROTOCOL.md §6.8–§6.10, protocol 1.5): the
// voice channel, and the errors of attachment uploads and fetches.
part of 'guest_client.dart';

/// `POST /chat/media` refused (§6.8): [status] is the HTTP status (`400`
/// bad bytes, `403` not allowed, `413` too big or too long, `429` busy —
/// with [retryAfter] when over the rate —, `507` no room, ...).
class JamChatMediaRefused implements Exception {
  const JamChatMediaRefused(this.status, {this.retryAfter});

  final int status;

  /// The host's `Retry-After`, when it sent one.
  final Duration? retryAfter;

  @override
  String toString() =>
      'JamChatMediaRefused($status'
      '${retryAfter == null ? '' : ', retry after ${retryAfter!.inSeconds} s'})';
}

/// `GET /chat/media/{id}` answered `404` (§6.8): the recording is gone for
/// good (removed, evicted, or the message left the backlog). Stop asking.
class JamChatMediaGone implements Exception {
  const JamChatMediaGone(this.id);

  final String id;

  @override
  String toString() => 'JamChatMediaGone($id)';
}

/// One event of a [JamVoiceChannel] (§6.9).
sealed class JamVoiceEvent {
  const JamVoiceEvent();
}

/// The socket is bound: `voice_ready`, with the streams the host is
/// relaying right now (never this peer's own).
final class JamVoiceReady extends JamVoiceEvent {
  const JamVoiceReady(this.streams);

  final List<Talker> streams;

  @override
  String toString() => 'JamVoiceReady($streams)';
}

/// `voice_stream`: a stream's first frame on this socket follows.
final class JamVoiceStreamStarted extends JamVoiceEvent {
  const JamVoiceStreamStarted(this.stream);

  final Talker stream;

  @override
  String toString() => 'JamVoiceStreamStarted($stream)';
}

/// One relayed Talk frame, with its talker resolved from `voice_ready` /
/// `voice_stream` on this very socket.
final class JamVoiceFrame extends JamVoiceEvent {
  const JamVoiceFrame(this.peerId, this.frame);

  final String peerId;
  final TalkFrame frame;

  @override
  String toString() =>
      'JamVoiceFrame($peerId, stream ${frame.streamId} seq ${frame.seq})';
}

/// A bound voice socket (§6.9), from [JamGuestClient.openVoiceChannel].
class JamVoiceChannel {
  JamVoiceChannel._(this._socket) {
    _sub = _socket.frames.listen(
      _onFrame,
      onDone: _onDone,
      onError: (Object _) {}, // A close follows.
      cancelOnError: false,
    );
  }

  static const MessageCodec _codec = MessageCodec();

  final JamVoiceSocket _socket;
  late final StreamSubscription<Object?> _sub;

  // Single-subscription and buffered: the `voice_ready` that completes the
  // open is still there for whoever listens first.
  final StreamController<JamVoiceEvent> _events = StreamController();
  final Completer<List<Talker>> _ready = Completer();
  final Completer<int?> _done = Completer();

  /// streamId → talker, as this socket was told.
  final Map<int, String> _streams = {};

  bool _closed = false;
  int _seq = 0;

  /// Every event, in order, starting with [JamVoiceReady].
  /// Single-subscription.
  Stream<JamVoiceEvent> get events => _events.stream;

  /// Whether frames can be sent now.
  bool get isOpen => !_closed && _socket.isOpen;

  /// The close code once the socket has ended (null when none was sent).
  Future<int?> get done => _done.future;

  /// Sends one frame of this peer's stream. False when the socket is not
  /// open (nothing is queued).
  bool send(TalkFrame frame) {
    if (!isOpen) return false;
    final Uint8List bytes;
    try {
      bytes = frame.encode();
    } on ArgumentError {
      return false;
    }
    try {
      _socket.sendBytes(bytes);
      return true;
    } on StateError {
      return false;
    }
  }

  /// Closes the socket; completes once it is closed (bounded).
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket
          .close(JamCloseCode.normalClosure)
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
    await _sub.cancel();
    _finish();
  }

  void _hello(String key) {
    _socket.send(_codec.encode(VoiceHelloMessage(key: key), seq: _seq++));
  }

  void _onFrame(Object? data) {
    if (data is String) {
      final DecodedMessage decoded;
      try {
        decoded = _codec.decode(data);
      } on ProtocolException {
        return;
      }
      if (!decoded.isSupportedVersion) return;
      switch (decoded.message) {
        case VoiceReadyMessage(:final streams):
          for (final s in streams) {
            _streams[s.streamId] = s.peerId;
          }
          if (!_ready.isCompleted) _ready.complete(streams);
          _add(JamVoiceReady(List.unmodifiable(streams)));
        case VoiceStreamMessage(:final stream):
          _streams[stream.streamId] = stream.peerId;
          _add(JamVoiceStreamStarted(stream));
        default:
          break; // §6.9: unknown text types are ignored.
      }
      return;
    }
    if (data is! Uint8List) return;
    final frame = TalkFrame.tryDecode(data);
    // §2.1: a frame of a version or codec this side does not know is
    // skipped.
    if (frame == null || frame.codec != TalkCodec.imaAdpcm) return;
    final peerId = _streams[frame.streamId];
    if (peerId == null) return; // Never told whose: not playable.
    _add(JamVoiceFrame(peerId, frame));
  }

  void _add(JamVoiceEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _onDone() => _finish();

  void _finish() {
    _closed = true;
    final code = _socket.closeCode;
    if (!_ready.isCompleted) {
      _ready.completeError(
        JamTransportException(
          'the voice socket closed${code == null ? '' : ' ($code)'} '
          'before it was bound',
        ),
      );
      // Nobody may be waiting any more (the open timed out).
      _ready.future.ignore();
    }
    if (!_done.isCompleted) _done.complete(code);
    if (!_events.isClosed) unawaited(_events.close());
  }
}
