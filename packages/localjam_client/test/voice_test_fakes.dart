/// Fakes for the voice layer (protocol 1.5): an audio facade whose voice
/// methods are scripted and recorded — engines get it through
/// [JamEngine.audioFactory], so no platform channel carries voice in a VM
/// test — and a scripted [JamVoiceSide] for the controller's unit tests.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_client/src/chat_tracker.dart';
import 'package:localjam_client/src/voice_controller.dart';

/// The real AAC M4A fixture (afconvert's 0.72 s "hello"; the host's probe
/// reads 0.84 s from `mdhd`).
Uint8List helloM4a() =>
    File('../localjam_core/test/fixtures/hello.m4a').readAsBytesSync();

/// A [LocaljamAudio] whose voice methods are scripted and recorded. Music
/// methods it does not override reach the (mocked) platform channel.
class FakeVoiceAudio extends LocaljamAudio {
  FakeVoiceAudio({this.canRecord = true, this.canPlay = true});

  bool canRecord;
  bool canPlay;

  final StreamController<LocaljamAudioEvent> eventsController =
      StreamController<LocaljamAudioEvent>.broadcast();

  @override
  Stream<LocaljamAudioEvent> get events => eventsController.stream;

  void emit(LocaljamAudioEvent event) => eventsController.add(event);

  final List<String> calls = [];

  int countOf(String call) => calls.where((c) => c == call).length;

  // Clock.
  int calibrationOffsetUs = 0;
  int outputLatency = 0;

  @override
  Future<NativeClockCalibration> calibrate(
    int Function() dartNowUs, {
    int samples = 10,
  }) async {
    calls.add('calibrate');
    return NativeClockCalibration(offsetUs: calibrationOffsetUs, rttUs: 100);
  }

  @override
  Future<int> outputLatencyUs() async => outputLatency;

  @override
  Future<bool> canRecordVoice() async => canRecord;

  @override
  Future<bool> canPlayVoice() async => canPlay;

  // Recording.
  String? recordingPath;
  PlatformException? startRecordingError;

  /// What [stopVoiceRecording] reports as recorded (µs); null answers null.
  int? recordedDurationUs = 5000000;

  /// The bytes the "encoder" writes.
  Uint8List recordedBytes = Uint8List.fromList(List.filled(4000, 7));

  @override
  Future<void> startVoiceRecording({
    required String path,
    int maxDurationMs = 120000,
  }) async {
    calls.add('startVoiceRecording');
    final error = startRecordingError;
    if (error != null) throw error;
    recordingPath = path;
    await File(path).writeAsBytes(recordedBytes);
  }

  @override
  Future<VoiceRecording?> stopVoiceRecording() async {
    calls.add('stopVoiceRecording');
    final path = recordingPath;
    recordingPath = null;
    final durationUs = recordedDurationUs;
    if (path == null || durationUs == null) return null;
    return VoiceRecording(
      path: path,
      durationUs: durationUs,
      sizeBytes: recordedBytes.length,
    );
  }

  @override
  Future<void> cancelVoiceRecording() async {
    calls.add('cancelVoiceRecording');
    final path = recordingPath;
    recordingPath = null;
    if (path != null && File(path).existsSync()) File(path).deleteSync();
  }

  // Clips.
  final List<({String clipId, Uint8List bytes})> clips = [];
  PlatformException? playError;
  String? playingClip;

  /// Emit `voiceClipStarted` as a real player does.
  bool autoStartClips = true;

  @override
  Future<void> playVoiceClip({
    required String clipId,
    String? path,
    Uint8List? bytes,
  }) async {
    calls.add('playVoiceClip');
    final error = playError;
    if (error != null) throw error;
    final previous = playingClip;
    if (previous != null) {
      emit(
        LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.voiceClipEnded,
          clipId: previous,
          reason: 'replaced',
        ),
      );
    }
    clips.add((clipId: clipId, bytes: bytes!));
    playingClip = clipId;
    if (autoStartClips) {
      emit(
        LocaljamAudioEvent(
          kind: LocaljamAudioEventKind.voiceClipStarted,
          clipId: clipId,
        ),
      );
    }
  }

  /// The current clip ends by itself.
  void endClip({String reason = 'completed'}) {
    final clip = playingClip;
    if (clip == null) return;
    playingClip = null;
    emit(
      LocaljamAudioEvent(
        kind: LocaljamAudioEventKind.voiceClipEnded,
        clipId: clip,
        reason: reason,
      ),
    );
  }

  @override
  Future<void> stopVoiceClip() async {
    calls.add('stopVoiceClip');
    endClip(reason: 'stopped');
  }

  // Capture.
  StreamController<VoiceFrame>? capture;
  Object? captureError;

  bool get capturing => capture != null && !capture!.isClosed;

  @override
  Stream<VoiceFrame> startVoiceCapture() {
    calls.add('startVoiceCapture');
    late final StreamController<VoiceFrame> controller;
    controller = StreamController<VoiceFrame>(
      onListen: () {
        final error = captureError;
        if (error != null) {
          controller.addError(error);
          unawaited(controller.close());
        }
      },
      onCancel: () => calls.add('stopVoiceCapture'),
    );
    capture = controller;
    return controller.stream;
  }

  /// Pushes one 20 ms capture frame.
  void pushFrame(int seq, int nativeTimeUs, {int value = 0}) {
    final pcm = Uint8List(VoiceFrame.bytesPerFrame);
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i < VoiceFrame.samplesPerFrame; i++) {
      data.setInt16(i * 2, value, Endian.little);
    }
    capture!.add(VoiceFrame(seq: seq, nativeTimeUs: nativeTimeUs, pcm16: pcm));
  }

  @override
  Future<void> stopVoiceCapture() async {
    calls.add('stopVoiceCapture');
    await capture?.close();
  }

  // Talk playout.
  final List<({int streamId, List<ScheduledVoiceFrame> frames})> scheduled = [];
  final List<int> stoppedStreams = [];

  /// Scheduled frames (not warm-ups) of [streamId].
  List<ScheduledVoiceFrame> framesOf(int streamId) => [
    for (final s in scheduled)
      if (s.streamId == streamId) ...s.frames,
  ];

  @override
  Future<void> scheduleVoiceFrames(
    int streamId,
    List<ScheduledVoiceFrame> frames,
  ) async {
    calls.add('scheduleVoiceFrames');
    scheduled.add((streamId: streamId, frames: frames));
  }

  @override
  Future<void> stopVoiceStream(int streamId) async {
    calls.add('stopVoiceStream');
    stoppedStreams.add(streamId);
  }

  // Duck.
  final List<bool> duckCalls = [];

  bool get ducked => duckCalls.isNotEmpty && duckCalls.last;

  @override
  Future<void> setMusicDucked(bool ducked) async {
    calls.add('setMusicDucked');
    duckCalls.add(ducked);
  }

  String? captureSource;

  @override
  Future<void> debugSetVoiceCaptureSource(String? wavPath) async {
    calls.add('debugSetVoiceCaptureSource');
    captureSource = wavPath;
  }

  @override
  Future<void> dispose() async => calls.add('dispose');
}

/// A scripted [JamVoiceSide]: a guest (or, with [isHost], the host) whose
/// chat is a real [JamChatTracker] over [messages] and [outbox].
class FakeVoiceSide implements JamVoiceSide {
  FakeVoiceSide({this.isHost = false});

  @override
  final bool isHost;

  late JamVoiceController controller;

  final JamChatTracker tracker = JamChatTracker();

  @override
  String selfPeerId = 'p_me';

  @override
  Set<String> ownPeerIds = {'p_me'};

  @override
  List<PeerInfo> peers = [];

  @override
  PeerInfo? hostPeer = const PeerInfo(
    peerId: JamPermissions.hostPeerId,
    clientName: 'Host',
    clientKind: 'flutter',
  );

  @override
  JamPermissions permissions = const JamPermissions.initial();

  @override
  bool ended = false;

  @override
  bool canSendNow = true;

  @override
  JamChatSendBlock chatSendBlock = JamChatSendBlock.none;

  @override
  bool voiceAccepted = true;

  final List<ChatMessage> messages = [];
  final List<JamChatPending> outbox = [];

  @override
  List<ChatMessage> get chatMessages => messages;

  @override
  JamChatEntry? chatEntry(String key) => tracker.entryByKey(key);

  int chatChanges = 0;

  @override
  void chatChanged() {
    chatChanges++;
    controller.onChatChanged();
    tracker.update(
      supported: true,
      messages: messages,
      outbox: outbox,
      isOwnSend: (m) => m.nonce != null || controller.hostNonceOf(m) != null,
      ownNonceOf: controller.hostNonceOf,
      selfPeerId: selfPeerId,
      ownPeerIds: ownPeerIds,
      selfName: 'Me',
      sendBlock: chatSendBlock,
      extraPending: controller.draftEntries(
        selfPeerId: selfPeerId,
        selfName: 'Me',
      ),
      hidden: controller.hides,
      mediaOf: controller.mediaOf,
      voiceSupported: voiceAccepted,
      canPlayVoice: controller.canPlay,
      voiceBlock: controller.voiceBlock(),
    );
  }

  /// Posts [message] as arriving in the chat.
  void post(ChatMessage message) {
    messages.add(message);
    outbox.removeWhere((p) => p.nonce == message.nonce);
    chatChanged();
  }

  // Voice messages.
  final List<Uint8List> uploads = [];

  /// Answers each upload; default: an attachment of the bytes.
  Future<ChatAttachment> Function(Uint8List bytes)? onUpload;

  static ChatAttachment attachmentOf(Uint8List bytes, {int durationUs = 0}) =>
      ChatAttachment(
        id: 'cm_${bytes.length.toRadixString(16).padLeft(12, '0')}',
        mime: ChatAttachment.voiceMime,
        sizeBytes: bytes.length,
        durationUs: durationUs == 0 ? 5000000 : durationUs,
      );

  @override
  Future<ChatAttachment> uploadVoice(Uint8List bytes) async {
    uploads.add(bytes);
    final answer = onUpload;
    return answer != null ? answer(bytes) : attachmentOf(bytes);
  }

  final List<({String nonce, ChatAttachment media})> sends = [];
  final List<({String nonce, ChatAttachment media})> attaches = [];

  @override
  void sendVoice(String nonce, ChatAttachment media, String text) {
    sends.add((nonce: nonce, media: media));
    outbox.removeWhere((p) => p.nonce == nonce);
    outbox.add(
      JamChatPending(
        nonce: nonce,
        text: text,
        kind: ChatMessage.voiceKind,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        media: media,
      ),
    );
  }

  @override
  void attachVoice(String nonce, ChatAttachment media) {
    attaches.add((nonce: nonce, media: media));
    final i = outbox.indexWhere((p) => p.nonce == nonce);
    if (i < 0) return;
    final p = outbox[i];
    outbox[i] = JamChatPending(
      nonce: nonce,
      text: p.text,
      kind: p.kind,
      createdAtMs: p.createdAtMs,
      media: media,
    );
  }

  @override
  bool outboxHolds(String nonce) => outbox.any((p) => p.nonce == nonce);

  final List<String> failedOutbox = [];

  @override
  void failOutbox(String nonce) {
    failedOutbox.add(nonce);
    final i = outbox.indexWhere((p) => p.nonce == nonce);
    if (i < 0) return;
    final p = outbox[i];
    outbox[i] = JamChatPending(
      nonce: nonce,
      text: p.text,
      kind: p.kind,
      createdAtMs: p.createdAtMs,
      media: p.media,
      failed: true,
    );
    chatChanged();
  }

  Future<ChatMessage?> Function(Uint8List bytes)? onPost;

  @override
  Future<ChatMessage?> postVoice(Uint8List bytes) async =>
      onPost == null ? null : onPost!(bytes);

  final List<String> fetches = [];

  /// Bytes the "host" holds, by attachment id; absent → 404.
  final Map<String, Uint8List> held = {};

  /// Thrown by fetches while set.
  Object? fetchError;

  @override
  Future<Uint8List?> fetchVoice(ChatAttachment media) async {
    fetches.add(media.id);
    final error = fetchError;
    if (error != null) throw error;
    return held[media.id];
  }

  // Talk.
  @override
  TalkInfo? talkInfo = const TalkInfo();

  @override
  List<Talker> talkers = [];

  @override
  bool voiceChannelReady = true;

  /// The answer to the next floor request (null: never answers).
  Completer<(JamTalkResult, int?)>? floor;
  int floorRequests = 0;
  int floorReleases = 0;

  @override
  Future<(JamTalkResult, int?)> requestFloor(Duration timeout) {
    floorRequests++;
    final answer = floor ??= Completer();
    return answer.future;
  }

  @override
  void releaseFloor() {
    floorReleases++;
    talkers = [
      for (final t in talkers)
        if (!ownPeerIds.contains(t.peerId)) t,
    ];
  }

  final List<TalkFrame> sentFrames = [];

  @override
  bool sendTalkFrame(TalkFrame frame) {
    sentFrames.add(frame);
    return true;
  }

  // Reports.
  @override
  bool reportsSupported = true;

  JamReportResult reportAnswer = JamReportResult.sent;
  final List<({int? chatId, String? peerId, JamReportReason reason})> reports =
      [];

  @override
  Future<JamReportResult> report({
    int? chatId,
    String? peerId,
    required JamReportReason reason,
  }) async {
    reports.add((chatId: chatId, peerId: peerId, reason: reason));
    return reportAnswer;
  }
}

/// Scripted clocks for the controller's [AudioSyncController]:
/// `session = local + sessionOffsetUs`.
class VoiceClock {
  int localUs = 10000000;
  int sessionOffsetUs = 0;

  int localNowUs() => localUs;
  int sessionNowUs() => localUs + sessionOffsetUs;
  int sessionToLocalUs(int sessionUs) => sessionUs - sessionOffsetUs;
}
