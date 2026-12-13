/// The CLI's voice messages, Talk and reports (PROTOCOL.md §6.8–§6.10): the
/// log lines E2E scripts grep for (docs/design/VOICE.md "Reference CLI"),
/// and the `/` commands `--chat-stdin` takes.
library;

import 'package:localjam_net/localjam_net.dart';

import 'talk_cli.dart';

// --- Log lines ---------------------------------------------------------------

/// `voice uploaded cm_0123456789ab 0:12 10234B`.
String formatVoiceUploaded(ChatAttachment media) =>
    'voice uploaded ${media.id} ${ChatText.clipDuration(media.durationUs)} '
    '${media.sizeBytes}B';

/// `! voice not sent (413)` — an HTTP status, an error code (`media_gone`,
/// `not_allowed`, `busy`) or a local reason.
String formatVoiceNotSent(String reason) => '! voice not sent ($reason)';

/// `voice fetched #12 10234B`.
String formatVoiceFetched(int chatId, int bytes) =>
    'voice fetched #$chatId ${bytes}B';

/// `voice gone #12 (404)`.
String formatVoiceGone(int chatId, int status) =>
    'voice gone #$chatId ($status)';

/// `voice saved #12 <path>` (`--voice-out`).
String formatVoiceSaved(int chatId, String path) =>
    'voice saved #$chatId $path';

/// How a talker is named in Talk lines: `host`, or `p_3 Mia`.
String talkerLabel(String peerId, String name) =>
    peerId == JamPermissions.hostPeerId || name.isEmpty
    ? peerId
    : '$peerId $name';

/// `talk floor: p_3 Mia (stream 7), host (stream 8)`, or
/// `talk floor: empty` — every `talk` broadcast.
String formatTalkFloor(
  List<Talker> talkers,
  String Function(String peerId) nameOf,
) => talkers.isEmpty
    ? 'talk floor: empty'
    : 'talk floor: ${talkers.map((t) => '${talkerLabel(t.peerId, nameOf(t.peerId))} (stream ${t.streamId})').join(', ')}';

/// `talk started stream 7` — this side's own grant.
String formatTalkStarted(int streamId) => 'talk started stream $streamId';

/// `talk stopped stream 7: 250 frames sent`, with why when the stream was
/// cut short: ` (released by the host)`, ` (voice socket closed)`,
/// ` (quit)`.
String formatTalkStopped(TalkSendResult result, int streamId) {
  final why = switch (result.end) {
    TalkEnd.finished => '',
    TalkEnd.released => ' (released by the host)',
    TalkEnd.socketClosed => ' (voice socket closed)',
    TalkEnd.stopped => ' (quit)',
  };
  return 'talk stopped stream $streamId: ${result.framesSent} frames sent$why';
}

/// `! talk refused (busy)` — `not_allowed`, `busy`, `timeout`, or a local
/// reason.
String formatTalkRefused(String reason) => '! talk refused ($reason)';

/// `talk stream 7 p_3 Mia ended: 250 frames, 0 late, 0 missing, plays at
/// +400ms` — "plays at" is the delay a player would use: `delayMs` plus
/// any late-fallback extra.
String formatTalkStreamEnded(TalkStreamSummary s) =>
    'talk stream ${s.streamId} ${talkerLabel(s.peerId, s.name)} ended: '
    '${s.frames} frames, ${s.late} late, ${s.missing} missing, '
    'plays at +${s.playoutOffsetUs ~/ 1000}ms';

/// `talk stream 7 timing: seq 0..249 capture 1200000..11160000us lead min
/// 352ms avg 358ms max 361ms` — lead is how long before its playout
/// instant (capture + "plays at") each frame arrived, on the session
/// clock; under 100 ms is late. Duplicates and a missing end flag are
/// named when there are any.
String formatTalkStreamTiming(TalkStreamSummary s) {
  String ms(int? us) => us == null ? '?' : '${(us / 1000).round()}ms';
  final lead = s.minLeadUs == null
      ? 'lead unknown (clock not synchronized)'
      : 'lead min ${ms(s.minLeadUs)} avg ${ms(s.avgLeadUs)} '
            'max ${ms(s.maxLeadUs)}';
  return 'talk stream ${s.streamId} timing: '
      'seq ${s.firstSeq ?? '?'}..${s.lastSeq ?? '?'} '
      'capture ${s.firstCaptureUs ?? '?'}..${s.lastCaptureUs ?? '?'}us '
      '$lead'
      '${s.duplicates > 0 ? ', ${s.duplicates} duplicate(s)' : ''}'
      '${s.sawLast ? '' : ', no end flag'}';
}

/// `talk saved stream 7 <path>` (`--talk-out`).
String formatTalkSaved(int streamId, String path) =>
    'talk saved stream $streamId $path';

/// A stream's file name under `--talk-out`:
/// `stream-7-p_3.wav`.
String talkOutFileName(int streamId, String peerId) =>
    'stream-$streamId-$peerId.wav';

/// A recording's file name under `--voice-out`:
/// `chat-12-cm_0123456789ab.m4a`.
String voiceOutFileName(int chatId, String mediaId) =>
    'chat-$chatId-$mediaId.m4a';

/// `report sent nonce=…` — the host's `report_received`.
String formatReportSent(String nonce) => 'report sent nonce=$nonce';

/// `> report message #12 reason=spam nonce=…` / `> report person p_3 …`
/// — a report as it goes out, so its nonce can be matched.
String formatReportSending({
  int? chatId,
  String? peerId,
  JamReportReason? reason,
  required String nonce,
}) =>
    '> report ${chatId != null ? 'message #$chatId' : 'person $peerId'} '
    'reason=${(reason ?? JamReportReason.other).wire} nonce=$nonce';

/// `! report not sent (busy)` — `not_allowed`, `busy`, `timeout`.
String formatReportNotSent(String reason) => '! report not sent ($reason)';

/// The host's line for a report (§6.10):
/// `report #1 Sam (p_2) -> message #12 Mia (p_3) reason=spam`, or
/// `report #2 Sam (p_2) -> person Mia (p_3) reason=abuse`. A target the
/// host no longer knew reads `Someone (-)`.
String formatHostReport(JamHostReport r) {
  final reporter = r.reporterName.isEmpty ? 'Someone' : r.reporterName;
  final target =
      '${r.targetName.isEmpty ? 'Someone' : r.targetName} '
      '(${r.targetPeerId ?? '-'})';
  final what = r.chatId != null
      ? 'message #${r.chatId} $target'
      : 'person $target';
  return 'report #${r.id} $reporter (${r.reporterPeerId}) -> $what '
      'reason=${r.reason.wire}';
}

/// The host's held reports (key `r`, `/reports`): `reports: 2 held`, then
/// one [formatHostReport] line each, oldest first, indented so a grep for
/// a live `report #` line at the start of a line never matches one.
List<String> formatHeldReports(List<JamHostReport> reports) => [
  'reports: ${reports.length} held',
  for (final r in reports) '  ${formatHostReport(r)}',
];

/// `peer joined p_7 Mia (was p_3)` — a returning device (§3.2
/// `formerPeerIds`); null for anyone new.
String? formatPeerRejoined(PeerInfo peer) => peer.formerPeerIds.isEmpty
    ? null
    : 'peer joined ${peer.peerId} ${peer.clientName} '
          '(was ${peer.formerPeerIds.join(',')})';

/// What a host offers (§6.8–§6.10), one line at join and at start:
/// `voice: messages=on talk=on delay=400ms maxTalkers=2 reports=on`.
String formatVoiceSupport({
  required bool messages,
  required TalkInfo? talk,
  required bool reports,
}) =>
    'voice: messages=${messages ? 'on' : 'off'} '
    'talk=${talk == null ? 'off' : 'on delay=${talk.delayMs}ms maxTalkers=${talk.maxTalkers}'} '
    'reports=${reports ? 'on' : 'off'}';

/// `> voice messages on for guests` / `> talk off for guests` — the host's
/// switches (keys `v`, `t`; `--no-send-voice`, `--no-talk`).
String formatGuestSwitch(String what, bool on) =>
    '> $what ${on ? 'on' : 'off'} for guests';

// --- `--chat-stdin` commands ---------------------------------------------------

/// One line of `--chat-stdin`: a chat message, or a `/` command.
sealed class CliLine {
  const CliLine();
}

/// Text to send to the chat. `//x` sends `/x`.
final class ChatLine extends CliLine {
  const ChatLine(this.text);
  final String text;
}

/// `/voice <file.m4a>`: send a voice message.
final class VoiceCommand extends CliLine {
  const VoiceCommand(this.path);
  final String path;
}

/// `/talk <file.wav>`: talk from a 16 kHz mono WAV (or `.pcm`).
final class TalkCommand extends CliLine {
  const TalkCommand(this.path);
  final String path;
}

/// `/report-message <chatId> [reason]`, `/report-person <peerId> [reason]`.
final class ReportCommand extends CliLine {
  const ReportCommand({this.chatId, this.peerId, this.reason});
  final int? chatId;
  final String? peerId;
  final JamReportReason? reason;
}

/// `/reports` (host): print the held reports.
final class ReportsCommand extends CliLine {
  const ReportsCommand();
}

/// `/policy <send_messages|send_voice|talk> on|off` (host): the room
/// switch for guests.
final class PolicyCommand extends CliLine {
  const PolicyCommand(this.capability, this.allowed);
  final JamCapability capability;
  final bool allowed;
}

/// `/override <peerId> <send_messages|send_voice|talk> on|off|clear`
/// (host): one person's switch.
final class OverrideCommand extends CliLine {
  const OverrideCommand(this.peerId, this.capability, this.allowed);
  final String peerId;
  final JamCapability capability;

  /// Null clears the override.
  final bool? allowed;
}

/// A `/` line that is no command, or a command used wrongly.
final class BadCommand extends CliLine {
  const BadCommand(this.message);
  final String message;
}

/// `! bad command: …`.
String formatBadCommand(BadCommand c) => '! bad command: ${c.message}';

/// The capabilities `/policy` and `/override` switch.
const Map<String, JamCapability> switchableCapabilities = {
  'send_messages': JamCapability.sendMessages,
  'send_voice': JamCapability.sendVoice,
  'talk': JamCapability.talk,
};

/// Parses one `--chat-stdin` line. Lines not starting with `/` are chat;
/// `//` escapes a leading `/`.
CliLine parseCliLine(String line) {
  if (!line.startsWith('/')) return ChatLine(line);
  if (line.startsWith('//')) return ChatLine(line.substring(1));
  final trimmed = line.trim();
  final space = trimmed.indexOf(RegExp(r'\s'));
  final name = space < 0 ? trimmed : trimmed.substring(0, space);
  final rest = space < 0 ? '' : trimmed.substring(space).trim();
  final args = rest.isEmpty ? const <String>[] : rest.split(RegExp(r'\s+'));

  JamReportReason? reasonOf(List<String> extra, void Function(String) bad) {
    if (extra.isEmpty) return null;
    if (extra.length > 1) {
      bad('too many arguments');
      return null;
    }
    for (final r in JamReportReason.values) {
      if (r.wire == extra.single) return r;
    }
    bad('unknown reason "${extra.single}" (spam, abuse or other)');
    return null;
  }

  bool? switchOf(String word) => switch (word) {
    'on' => true,
    'off' => false,
    _ => null,
  };

  switch (name) {
    case '/voice':
      return rest.isEmpty
          ? const BadCommand('/voice <file.m4a>')
          : VoiceCommand(rest);
    case '/talk':
      return rest.isEmpty
          ? const BadCommand('/talk <file.wav>')
          : TalkCommand(rest);
    case '/report-message':
    case '/report-person':
      final usage = name == '/report-message'
          ? '/report-message <chatId> [spam|abuse|other]'
          : '/report-person <peerId> [spam|abuse|other]';
      if (args.isEmpty) return BadCommand(usage);
      String? problem;
      final reason = reasonOf(args.sublist(1), (m) => problem = m);
      if (problem != null) return BadCommand('$usage: $problem');
      if (name == '/report-person') {
        return ReportCommand(peerId: args.first, reason: reason);
      }
      final chatId = int.tryParse(args.first);
      if (chatId == null || chatId < 1) {
        return BadCommand('$usage: "${args.first}" is no message id');
      }
      return ReportCommand(chatId: chatId, reason: reason);
    case '/reports':
      return args.isEmpty
          ? const ReportsCommand()
          : const BadCommand('/reports takes no arguments');
    case '/policy':
      const usage = '/policy <send_messages|send_voice|talk> on|off';
      if (args.length != 2) return const BadCommand(usage);
      final capability = switchableCapabilities[args[0]];
      final on = switchOf(args[1]);
      if (capability == null || on == null) return const BadCommand(usage);
      return PolicyCommand(capability, on);
    case '/override':
      const usage =
          '/override <peerId> <send_messages|send_voice|talk> on|off|clear';
      if (args.length != 3) return const BadCommand(usage);
      final capability = switchableCapabilities[args[1]];
      if (capability == null) return const BadCommand(usage);
      if (args[2] == 'clear') return OverrideCommand(args[0], capability, null);
      final on = switchOf(args[2]);
      if (on == null) return const BadCommand(usage);
      return OverrideCommand(args[0], capability, on);
    default:
      return BadCommand(
        'unknown command $name (// sends a line starting '
        'with /)',
      );
  }
}

/// `--report-reason`'s value, or null when absent. Throws
/// [FormatException] for anything but spam, abuse, other.
JamReportReason? parseReportReason(String? raw) {
  if (raw == null) return null;
  for (final r in JamReportReason.values) {
    if (r.wire == raw) return r;
  }
  throw FormatException('--report-reason must be spam, abuse or other');
}
