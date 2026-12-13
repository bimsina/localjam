/// Voice messages, Talk, block and report as a UI sees them (protocol 1.5,
/// PROTOCOL.md §6.8–§6.10, docs/design/VOICE.md): the same shapes on host
/// and guest, so one UI serves both sides. See the voice members of
/// `JamEngine` and the report members of `JamHostEngine`.
///
/// Everything here is session-only: nothing of it is written anywhere.
library;

import 'package:flutter/foundation.dart';
import 'package:localjam_net/guest.dart';

import 'jam_chat.dart';

// --- Voice messages: recording ----------------------------------------------

/// Where this side's voice-message recording is.
enum JamVoiceRecordingPhase {
  /// Not recording.
  idle,

  /// Asked the platform to start; the microphone is opening.
  starting,

  /// Recording: [JamVoiceRecordingState.elapsed] and
  /// [JamVoiceRecordingState.level] move.
  recording,
}

/// This side's voice-message recording (`JamEngine.voiceRecording`).
@immutable
class JamVoiceRecordingState {
  const JamVoiceRecordingState({
    this.phase = JamVoiceRecordingPhase.idle,
    this.elapsed = Duration.zero,
    this.level = 0,
  });

  /// Not recording.
  static const JamVoiceRecordingState idle = JamVoiceRecordingState();

  /// The longest voice message (V12): at this the engine finishes and sends
  /// by itself ([JamVoiceRecordingEnd.limitSent]).
  static const Duration maxDuration = Duration(minutes: 2);

  /// Shorter than this is discarded ([JamVoiceRecordingEnd.tooShort]).
  static const Duration minDuration = Duration(seconds: 1);

  final JamVoiceRecordingPhase phase;

  /// How long it has recorded; updated about ten times a second.
  final Duration elapsed;

  /// The input level, 0..1, for a meter.
  final double level;

  bool get isRecording => phase != JamVoiceRecordingPhase.idle;

  @override
  bool operator ==(Object other) =>
      other is JamVoiceRecordingState &&
      other.phase == phase &&
      other.elapsed == elapsed &&
      other.level == level;

  @override
  int get hashCode => Object.hash(phase, elapsed, level);

  @override
  String toString() =>
      'JamVoiceRecordingState(${phase.name}, $elapsed, '
      '${level.toStringAsFixed(2)})';
}

/// What `JamEngine.startVoiceRecording` did.
enum JamVoiceStartResult {
  /// Recording.
  started,

  /// `JamChatState.canSendVoice` is false (see `JamChatState.voiceBlock`).
  notAllowed,

  /// The OS refused the microphone (ask for the permission first).
  micDenied,

  /// Already recording or talking, or three voice messages are still
  /// unsent.
  busy,

  /// A phone call owns the audio.
  inCall,

  /// The microphone or the encoder would not start.
  failed,
}

/// Why a recording ended without the UI finishing or cancelling it — and
/// [tooShort] for a finish under [JamVoiceRecordingState.minDuration]
/// (`JamEngine.voiceRecordingEnds`).
enum JamVoiceRecordingEnd {
  /// Sent (not emitted: the UI finished it).
  sent,

  /// Under one second: discarded.
  tooShort,

  /// Two minutes reached: sent by itself.
  limitSent,

  /// A call or the OS took the microphone: discarded.
  interrupted,

  /// The app went to the background: discarded.
  backgrounded,

  /// The host turned this side's voice messages (or chat) off: discarded.
  revoked,

  /// The recording failed: discarded.
  failed,
}

// --- Voice messages: playback -----------------------------------------------

/// Where the voice clip `JamVoicePlayback.key` names is.
enum JamVoicePlaybackPhase {
  /// Nothing playing.
  idle,

  /// Fetching the clip's bytes from the host.
  loading,

  /// Playing.
  playing,

  /// The last `JamEngine.playVoice` of [JamVoicePlayback.key] failed (not
  /// for a clip the host no longer holds: that is `JamChatMedia.unavailable`).
  failed,
}

/// The one voice clip this side plays at a time (`JamEngine.voicePlayback`).
@immutable
class JamVoicePlayback {
  const JamVoicePlayback({
    this.key,
    this.phase = JamVoicePlaybackPhase.idle,
    this.positionUs = 0,
    this.durationUs = 0,
  });

  /// Nothing playing.
  static const JamVoicePlayback idle = JamVoicePlayback();

  /// The entry ([JamChatEntry.key]) this is about; null when idle.
  final String? key;

  final JamVoicePlaybackPhase phase;

  /// How far it has played (µs), about ten times a second.
  final int positionUs;

  /// The clip's duration (µs), from its message.
  final int durationUs;

  /// Whether [key] is loading or playing.
  bool isActive(String key) =>
      this.key == key &&
      (phase == JamVoicePlaybackPhase.loading ||
          phase == JamVoicePlaybackPhase.playing);

  @override
  bool operator ==(Object other) =>
      other is JamVoicePlayback &&
      other.key == key &&
      other.phase == phase &&
      other.positionUs == positionUs &&
      other.durationUs == durationUs;

  @override
  int get hashCode => Object.hash(key, phase, positionUs, durationUs);

  @override
  String toString() =>
      'JamVoicePlayback(${key ?? '-'}, ${phase.name}, '
      '$positionUs/$durationUs)';
}

// --- Talk -------------------------------------------------------------------

/// One holder of the Talk floor (`JamTalkState.talkers`).
@immutable
class JamTalker {
  const JamTalker({
    required this.peerId,
    required this.name,
    required this.streamId,
    this.me = false,
    this.blocked = false,
  });

  /// Their peerId, or [JamPermissions.hostPeerId].
  final String peerId;

  /// Their display name ("" when they shared none).
  final String name;

  /// The stream their frames carry.
  final int streamId;

  /// This side.
  final bool me;

  /// Blocked by this side: their voice is not played.
  final bool blocked;

  @override
  bool operator ==(Object other) =>
      other is JamTalker &&
      other.peerId == peerId &&
      other.name == name &&
      other.streamId == streamId &&
      other.me == me &&
      other.blocked == blocked;

  @override
  int get hashCode => Object.hash(peerId, name, streamId, me, blocked);

  @override
  String toString() =>
      'JamTalker($peerId, #$streamId${me ? ', me' : ''}'
      '${blocked ? ', blocked' : ''})';
}

/// Where this side's own Talk is.
enum JamTalkPhase {
  /// Not talking.
  idle,

  /// Asked the host for the floor (capturing already, V32).
  requesting,

  /// Holding the floor: the room hears this side.
  talking,
}

/// Why this side cannot talk — the Talk button's copy.
enum JamTalkBlock {
  /// Nothing stops it.
  none,

  /// The host offers no Talk (no `welcome.talk`, or a host before 1.5).
  unsupported,

  /// This device cannot capture (a browser; iOS/macOS for now).
  cannotCapture,

  /// The host turned Talk off for guests (`policy.talk` false).
  talkOff,

  /// The host turned this person's Talk off (a `talk: false` override).
  muted,

  /// The session ended for this side.
  ended,
}

/// Talk as it stands for this side (`JamEngine.talk`).
@immutable
class JamTalkState {
  const JamTalkState({
    this.supported = false,
    this.canHear = false,
    this.talkers = const [],
    this.maxTalkers = TalkInfo.defaultMaxTalkers,
    this.phase = JamTalkPhase.idle,
    this.block = JamTalkBlock.unsupported,
    this.talkingSince,
    this.maxHold = const Duration(milliseconds: TalkInfo.defaultMaxHoldMs),
  });

  /// No Talk in this room.
  static const JamTalkState unsupported = JamTalkState();

  /// Whether the host offers Talk (its welcome carried `talk`).
  final bool supported;

  /// Whether this platform plays Talk.
  final bool canHear;

  /// Who holds the floor, in grant order — this side and blocked people
  /// included (see [audible]).
  final List<JamTalker> talkers;

  /// The most talkers at once.
  final int maxTalkers;

  final JamTalkPhase phase;
  final JamTalkBlock block;

  /// When this side's floor was granted; null unless [phase] is talking.
  final DateTime? talkingSince;

  /// The longest one hold: the engine stops by itself at this
  /// (`JamTalkEnd.timeLimit`).
  final Duration maxHold;

  /// Whether the Talk button may be pressed.
  bool get canTalk => block == JamTalkBlock.none;

  /// Whether the floor is full for this side: as many others talk as the
  /// host allows.
  bool get floorFull => talkers.where((t) => !t.me).length >= maxTalkers;

  /// The talkers this side hears: not itself, not blocked.
  List<JamTalker> get audible => [
    for (final t in talkers)
      if (!t.me && !t.blocked) t,
  ];

  @override
  bool operator ==(Object other) =>
      other is JamTalkState &&
      other.supported == supported &&
      other.canHear == canHear &&
      listEquals(other.talkers, talkers) &&
      other.maxTalkers == maxTalkers &&
      other.phase == phase &&
      other.block == block &&
      other.talkingSince == talkingSince &&
      other.maxHold == maxHold;

  @override
  int get hashCode => Object.hash(
    supported,
    canHear,
    Object.hashAll(talkers),
    maxTalkers,
    phase,
    block,
    talkingSince,
    maxHold,
  );

  @override
  String toString() =>
      'JamTalkState(${supported ? '${phase.name}, ${block.name}, '
                '$talkers' : 'unsupported'})';
}

/// What `JamEngine.startTalking` did.
enum JamTalkResult {
  /// Granted: the room hears this side until `JamEngine.stopTalking`.
  talking,

  /// As many people talk as the host allows (or the host refused `busy`).
  floorFull,

  /// [JamTalkState.canTalk] is false, or the host refused.
  notAllowed,

  /// The OS refused the microphone.
  micDenied,

  /// A phone call owns the audio.
  inCall,

  /// No grant or refusal within 2 s, the voice channel is not up, or the
  /// microphone failed.
  unavailable,

  /// Not connected to the host.
  notConnected,
}

/// Why this side stopped talking without the UI asking (`JamEngine.talkEnds`).
enum JamTalkEnd {
  /// The UI released (not emitted).
  released,

  /// The 60 s hold ran out: the engine stopped by itself.
  timeLimit,

  /// The host took the floor or this side's Talk away.
  revoked,

  /// The connection to the host dropped.
  disconnected,

  /// The app went to the background (Talk is foreground only, V30).
  backgrounded,

  /// The microphone failed.
  captureFailed,

  /// A call or the OS took the microphone.
  interrupted,
}

// --- Block and report -------------------------------------------------------

/// Someone this side blocked (`JamEngine.blockedPeople`).
@immutable
class JamBlockedPerson {
  const JamBlockedPerson({required this.peerId, required this.name});

  /// Their latest peerId (follows `formerPeerIds` and `chat_recredit`).
  final String peerId;

  /// Their name when last seen.
  final String name;

  @override
  bool operator ==(Object other) =>
      other is JamBlockedPerson && other.peerId == peerId && other.name == name;

  @override
  int get hashCode => Object.hash(peerId, name);

  @override
  String toString() => 'JamBlockedPerson($peerId, $name)';
}

/// What `JamEngine.reportMessage` / `reportPeer` did.
enum JamReportResult {
  /// The host has it (`report_received`).
  sent,

  /// Too many reports: try later.
  busy,

  /// The host refused it (its target cannot be reported).
  notAllowed,

  /// Not connected to the host.
  notConnected,

  /// The host takes no reports, or this side cannot report that.
  unsupported,

  /// The host did not answer in 10 s.
  timeout,
}

/// One report the host holds (host only; `JamHostEngine.reports`).
@immutable
class JamReport {
  const JamReport({
    required this.id,
    required this.at,
    required this.reporterPeerId,
    required this.reporterName,
    this.targetPeerId,
    required this.targetName,
    this.targetPresent = false,
    this.message,
    this.chatId,
    this.messageStillPosted = false,
    this.reason = JamReportReason.other,
    this.seen = false,
  });

  /// Per session, from 1.
  final int id;

  /// When it arrived (host clock).
  final DateTime at;

  final String reporterPeerId;
  final String reporterName;

  /// The reported person's current peerId; null when unknown.
  final String? targetPeerId;
  final String targetName;

  /// Whether the reported person is in the room now.
  final bool targetPresent;

  /// The reported message as it was when reported (kind, text, media);
  /// null for a report of a person.
  final JamChatEntry? message;

  /// The reported message's id, even when no longer held.
  final int? chatId;

  /// Whether the reported message is still in the chat.
  final bool messageStillPosted;

  final JamReportReason reason;

  /// Whether the host has looked at the reports since it arrived
  /// (`JamHostEngine.markReportsSeen`).
  final bool seen;

  @override
  bool operator ==(Object other) =>
      other is JamReport &&
      other.id == id &&
      other.at == at &&
      other.reporterPeerId == reporterPeerId &&
      other.reporterName == reporterName &&
      other.targetPeerId == targetPeerId &&
      other.targetName == targetName &&
      other.targetPresent == targetPresent &&
      other.message == message &&
      other.chatId == chatId &&
      other.messageStillPosted == messageStillPosted &&
      other.reason == reason &&
      other.seen == seen;

  @override
  int get hashCode => Object.hash(
    id,
    at,
    reporterPeerId,
    reporterName,
    targetPeerId,
    targetName,
    targetPresent,
    message,
    chatId,
    messageStillPosted,
    reason,
    seen,
  );

  @override
  String toString() =>
      'JamReport(#$id ${reason.name}: $reporterName → $targetName'
      '${chatId == null ? '' : ' (chat #$chatId)'}${seen ? '' : ', unseen'})';
}

/// The reports the host holds, newest first (`JamHostEngine.reports`).
@immutable
class JamReportsState {
  const JamReportsState({this.reports = const [], this.unseen = 0});

  static const JamReportsState empty = JamReportsState();

  /// Newest first.
  final List<JamReport> reports;

  /// How many arrived since `JamHostEngine.markReportsSeen`.
  final int unseen;

  @override
  bool operator ==(Object other) =>
      other is JamReportsState &&
      listEquals(other.reports, reports) &&
      other.unseen == unseen;

  @override
  int get hashCode => Object.hash(Object.hashAll(reports), unseen);

  @override
  String toString() => 'JamReportsState(${reports.length}, $unseen unseen)';
}
