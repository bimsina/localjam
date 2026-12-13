/// The CLI's room chat (PROTOCOL.md §6.7): one log line per chat event, in
/// formats stable enough for E2E scripts to grep, and paced sending for
/// `--say` lines.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localjam_net/localjam_net.dart';

/// How far apart `--say` lines go out: just over the host's chat rate of
/// one a second (§9.1), so a run of them is never answered `busy`.
const Duration sayInterval = Duration(milliseconds: 1100);

/// `chat #12 Mia (p_3): hello` — newlines shown as `\n`, so one message is
/// one line. A sender without a name reads "Host" for the host and
/// "Someone" otherwise; a kind this build does not know is named in
/// brackets before its fallback text. A voice message (§6.8) shows its
/// length and attachment id there:
/// `chat #12 Mia (p_3) [voice 0:12 cm_0123456789ab]: Voice message (0:12)`
/// (just `[voice]` when its `media` did not parse).
String formatChatMessage(ChatMessage message) {
  final name = message.name.isNotEmpty
      ? message.name
      : message.from == JamPermissions.hostPeerId
      ? 'Host'
      : 'Someone';
  final media = message.media;
  final kind = message.isText
      ? ''
      : message.isVoice && media != null
      ? ' [voice ${ChatText.clipDuration(media.durationUs)} ${media.id}]'
      : ' [${message.kind}]';
  final text = (message.text ?? '').replaceAll('\n', r'\n');
  return 'chat #${message.id} $name (${message.from})$kind: $text';
}

/// The welcome's backlog (§6.7) as log lines: `chat backlog: 3 message(s)`,
/// then one [formatChatMessage] line per message, oldest first, indented
/// like the welcome's peer lines so a grep for a live `chat #` line at the
/// start of a line never matches one. Nothing when the host has no chat or
/// holds no message.
List<String> formatChatBacklog(ChatBacklog? backlog) {
  if (backlog == null || backlog.messages.isEmpty) return const [];
  return [
    'chat backlog: ${backlog.messages.length} message(s)',
    for (final message in backlog.messages) '  ${formatChatMessage(message)}',
  ];
}

/// `chat removed #12 #13`.
String formatChatRemoved(Iterable<int> ids) =>
    'chat removed ${ids.map((id) => '#$id').join(' ')}';

/// `chat recredit p_3 -> p_7` (several old ids are comma-separated).
String formatChatRecredit(Iterable<String> from, String to) =>
    'chat recredit ${from.join(',')} -> $to';

/// `! chat not sent (busy) nonce=…` for an error answering a send.
String formatChatNotSent(ErrorMessage error) =>
    '! chat not sent (${error.code.wire}) nonce=${error.nonce}';

/// The log line for one chat event a guest client applied.
String formatChatEvent(JamChatEvent event) => switch (event.kind) {
  JamChatEventKind.posted => formatChatMessage(event.message!),
  JamChatEventKind.removed => formatChatRemoved(event.ids),
  JamChatEventKind.recredited => formatChatRecredit(event.from, event.to!),
};

/// Sends [lines] in order, one per [interval], through [send]; stops early
/// once [stopped] says so. Lines with nothing left after normalizing are
/// skipped without a wait.
Future<void> sayPaced(
  Iterable<String> lines,
  void Function(String text) send, {
  Duration interval = sayInterval,
  bool Function()? stopped,
}) async {
  var first = true;
  for (final line in lines) {
    if (stopped?.call() ?? false) return;
    if (ChatText.normalize(line).isEmpty) continue;
    if (!first) await Future<void>.delayed(interval);
    if (stopped?.call() ?? false) return;
    first = false;
    send(line);
  }
}

/// Every line of standard input, as it arrives (`--chat-stdin`).
Stream<String> stdinLines() =>
    stdin.transform(utf8.decoder).transform(const LineSplitter());
