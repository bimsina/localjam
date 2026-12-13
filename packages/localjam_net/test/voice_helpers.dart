/// Helpers for the protocol 1.5 voice suites (PROTOCOL.md §6.8–§6.10):
/// synthetic M4A files, raw `/chat/media` requests, raw `/voice` sockets
/// and Talk frames.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';

/// A real AAC M4A (afconvert's "hello", 0.84 s by `mdhd`), from core's
/// fixtures.
Uint8List helloM4a() =>
    File('../localjam_core/test/fixtures/hello.m4a').readAsBytesSync();

Uint8List _box(String type, List<int> payload) {
  final out = BytesBuilder()
    ..add(_u32(payload.length + 8))
    ..add(ascii.encode(type))
    ..add(payload);
  return out.takeBytes();
}

List<int> _u32(int v) => [
  (v >> 24) & 0xff,
  (v >> 16) & 0xff,
  (v >> 8) & 0xff,
  v & 0xff,
];

List<int> _header(int timescale, int duration) => [
  0, 0, 0, 0, // version 0, flags
  ..._u32(0), // creation
  ..._u32(0), // modification
  ..._u32(timescale),
  ..._u32(duration),
  0, 0, 0, 0, // language, quality / rate…
];

Uint8List _trak({required String handler, required int durationMs}) => _box(
  'trak',
  _box('mdia', [
    ..._box('mdhd', _header(1000, durationMs)),
    ..._box('hdlr', [
      0, 0, 0, 0, // version, flags
      ..._u32(0), // pre-defined
      ...ascii.encode(handler),
      ...List.filled(13, 0), // reserved ×3, empty name
    ]),
    ..._box(
      'minf',
      _box(
        'stbl',
        _box('stsd', [
          0, 0, 0, 0, // version, flags
          ..._u32(1), // entry count
          ..._box(handler == 'soun' ? 'mp4a' : 'avc1', List.filled(28, 0)),
        ]),
      ),
    ),
  ]),
);

/// A minimal M4A the host's probe accepts (§6.8): `ftyp`, then a `moov`
/// with a `soun`/`mp4a` track of [durationMs]; [video] adds a `vide`
/// track, `audio: false` leaves the sound track out, [firstBox] renames
/// the first box. [pad] bytes of a `free` box (seeded by [seed], so ids
/// differ) make it as big as wanted.
Uint8List m4a({
  int durationMs = 1000,
  int pad = 0,
  int seed = 0,
  bool video = false,
  bool audio = true,
  String firstBox = 'ftyp',
}) {
  final out = BytesBuilder()
    ..add(_box(firstBox, [...ascii.encode('M4A '), ..._u32(0)]))
    ..add(
      _box('moov', [
        ..._box('mvhd', [..._header(1000, durationMs), ...List.filled(80, 0)]),
        if (audio) ..._trak(handler: 'soun', durationMs: durationMs),
        if (video) ..._trak(handler: 'vide', durationMs: durationMs),
      ]),
    )
    ..add(
      _box('free', [
        ..._u32(seed),
        for (var i = 0; i < pad; i++) (seed * 31 + i) & 0xff,
      ]),
    );
  return out.takeBytes();
}

/// One raw HTTP exchange with the host.
class RawResponse {
  RawResponse(this.status, this.headers, this.body);
  final int status;
  final HttpHeaders headers;
  final Uint8List body;

  Map<String, Object?> get json =>
      (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();
}

/// POSTs [bytes] to `/chat/media` (§6.8) with the given credentials;
/// null [mime] leaves the header out.
Future<RawResponse> postChatMedia(
  JamHostServer host,
  Uint8List bytes, {
  String? uploadKey,
  String? mime = ChatAttachment.voiceMime,
  String? token,
  String method = 'POST',
}) async {
  final http = HttpClient();
  addTearDown(() => http.close(force: true));
  final req = await http.openUrl(
    method,
    Uri.parse('http://127.0.0.1:${host.port}/chat/media'),
  );
  req.headers.set(
    HttpHeaders.authorizationHeader,
    'Bearer ${token ?? host.token}',
  );
  if (uploadKey != null) {
    req.headers.set(JamGuestClient.uploadKeyHeader, uploadKey);
  }
  if (mime != null) req.headers.set('X-LocalJam-Mime', mime);
  req.contentLength = bytes.length;
  req.add(bytes);
  final res = await req.close();
  final body = BytesBuilder();
  await res.forEach(body.add);
  return RawResponse(res.statusCode, res.headers, body.takeBytes());
}

/// `GET` (or [method]) `/chat/media/[id]`.
Future<RawResponse> getChatMedia(
  JamHostServer host,
  String id, {
  String method = 'GET',
  String? token,
  Map<String, String> headers = const {},
}) async {
  final http = HttpClient();
  addTearDown(() => http.close(force: true));
  final req = await http.openUrl(
    method,
    Uri.parse('http://127.0.0.1:${host.port}/chat/media/$id'),
  );
  req.headers.set(
    HttpHeaders.authorizationHeader,
    'Bearer ${token ?? host.token}',
  );
  headers.forEach(req.headers.set);
  final res = await req.close();
  final body = BytesBuilder();
  await res.forEach(body.add);
  return RawResponse(res.statusCode, res.headers, body.takeBytes());
}

String keyOf(List<Map<String, Object?>> frames, String field) {
  final welcome = frames.firstWhere((f) => f['type'] == 'welcome');
  final you = ((welcome['payload']! as Map)['you']! as Map)
      .cast<String, Object?>();
  return you[field]! as String;
}

String uploadKeyOf(List<Map<String, Object?>> frames) =>
    keyOf(frames, 'uploadKey');
String voiceKeyOf(List<Map<String, Object?>> frames) =>
    keyOf(frames, 'voiceKey');
String peerIdOf(List<Map<String, Object?>> frames) {
  final welcome = frames.firstWhere((f) => f['type'] == 'welcome');
  return ((welcome['payload']! as Map)['you']! as Map)['peerId']! as String;
}

var _seq = 1000;

void rawSend(WebSocket ws, String type, Map<String, Object?> payload) {
  ws.add(jsonEncode({'v': 1, 'type': type, 'seq': _seq++, 'payload': payload}));
}

void rawRequest(WebSocket ws, String action, [Map<String, Object?>? extra]) =>
    rawSend(ws, 'request', {'action': action, ...?extra});

List<Map<String, Object?>> ofType(
  List<Map<String, Object?>> frames,
  String type,
) => [
  for (final f in frames)
    if (f['type'] == type) (f['payload']! as Map).cast<String, Object?>(),
];

/// Lets frames already on the wire land.
Future<void> settle([int ms = 150]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// A raw `/voice` socket: its text frames decoded, its binary ones kept.
class RawVoice {
  RawVoice._(this.ws) {
    ws.listen(
      (data) {
        if (data is String) {
          texts.add((jsonDecode(data) as Map).cast<String, Object?>());
        } else {
          binaries.add(Uint8List.fromList(data as List<int>));
        }
        order.add(data is String ? 'text' : 'binary');
      },
      onDone: () {
        if (!done.isCompleted) done.complete(ws.closeCode);
      },
      onError: (Object _) {},
    );
  }

  static Future<RawVoice> open(JamHostServer host) async {
    final ws = await WebSocket.connect('ws://127.0.0.1:${host.port}/voice');
    addTearDown(() => ws.close().catchError((Object _) {}));
    return RawVoice._(ws);
  }

  /// Opens a socket and binds it with [key], waiting for `voice_ready`.
  static Future<RawVoice> bind(JamHostServer host, String key) async {
    final voice = await open(host);
    voice.hello(key);
    await waitFor(
      () => voice.ofType('voice_ready').isNotEmpty,
      reason: 'voice_ready',
    );
    return voice;
  }

  final WebSocket ws;
  final List<Map<String, Object?>> texts = [];
  final List<Uint8List> binaries = [];
  final List<String> order = [];
  final Completer<int?> done = Completer();

  void hello(String key) => rawSend(ws, 'voice_hello', {'key': key});

  List<Map<String, Object?>> ofType(String type) => [
    for (final f in texts)
      if (f['type'] == type) (f['payload']! as Map).cast<String, Object?>(),
  ];

  Future<int?> closed() => done.future.timeout(const Duration(seconds: 15));
}

/// A frame of the one shape 1.5 relays (§6.9): codec 1, 16 kHz, 640
/// samples, 348 bytes. [captureTimeUs] defaults to the host's now (one
/// process, one monotonic clock).
Uint8List talkFrame(
  int streamId,
  int seq, {
  int? captureTimeUs,
  int sampleRate = 16000,
  int sampleCount = 640,
  int codec = TalkCodec.imaAdpcm,
  bool last = false,
  int fill = 0,
}) => TalkFrame(
  codec: codec,
  streamId: streamId,
  seq: seq,
  captureTimeUs: captureTimeUs ?? monotonicNowUs(),
  sampleRate: sampleRate,
  sampleCount: sampleCount,
  payload: Uint8List(
    codec == TalkCodec.imaAdpcm ? ImaAdpcm.payloadBytes(sampleCount) : 324,
  )..fillRange(4, 8, fill),
  last: last,
).encode();

/// A `POST /chat/media` over a raw socket that sends [first] now and the
/// rest when told ([finish]), for uploads caught in flight.
class RawChatUpload {
  RawChatUpload._(this.socket, this.bytes, this.sent) {
    socket.listen(
      received.addAll,
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
      onError: (Object _) {
        if (!closed.isCompleted) closed.complete();
      },
    );
  }

  static Future<RawChatUpload> start(
    JamHostServer host,
    String uploadKey,
    Uint8List bytes, {
    int first = 10,
    int? declared,
    bool lengthHeader = true,
  }) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      host.port,
    );
    addTearDown(socket.destroy);
    socket.add(
      ascii.encode(
        'POST /chat/media HTTP/1.1\r\nHost: 127.0.0.1\r\n'
        'Authorization: Bearer ${host.token}\r\n'
        'X-LocalJam-Upload-Key: $uploadKey\r\n'
        'X-LocalJam-Mime: audio/mp4\r\n'
        '${lengthHeader ? 'Content-Length: ${declared ?? bytes.length}\r\n' : 'Transfer-Encoding: chunked\r\n'}'
        '\r\n',
      ),
    );
    final n = first.clamp(0, bytes.length);
    if (n > 0) socket.add(bytes.sublist(0, n));
    await socket.flush();
    return RawChatUpload._(socket, bytes, n);
  }

  final Socket socket;
  final Uint8List bytes;
  final int sent;
  final List<int> received = [];
  final Completer<void> closed = Completer();

  Future<void> finish() async {
    socket.add(bytes.sublist(sent));
    await socket.flush();
  }

  /// The status line's code, once the host has answered.
  Future<int> status() async {
    await waitFor(
      () =>
          RegExp(r'^HTTP/1\.1 \d{3}').hasMatch(latin1.decode(received)) ||
          closed.isCompleted,
      timeout: const Duration(seconds: 10),
      reason: 'an answer',
    );
    final match = RegExp(
      r'^HTTP/1\.1 (\d{3})',
    ).firstMatch(latin1.decode(received));
    return match == null ? -1 : int.parse(match.group(1)!);
  }
}
