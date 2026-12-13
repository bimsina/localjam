/// `localjam join <uri>` — connects as a guest, prefetches every playlist
/// item, then runs the SIMULATED player: a 250 ms tick that follows the
/// authoritative anchor, accumulates artificial playback-clock skew, and
/// applies §5.4 drift correction — rendering everything as one status line.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:args/args.dart';
import 'package:localjam_net/localjam_net.dart';

import 'chat_cli.dart';
import 'join_voice.dart';
import 'sim_player.dart';
import 'tui.dart';
import 'voice_cli.dart';
import 'voice_options.dart';

const _seekStepUs = 10_000_000; // 10 s
const _tickInterval = Duration(milliseconds: 250);

const joinUsage = '''
Usage: localjam join [options] <join URL>

The join URL is either form a host prints: http://host:port/join#...
or localjam://join?...

Join a LocalJam session as a guest and run a simulated, drift-corrected
player (no audio output; the sync telemetry is the product).

Room chat (PROTOCOL.md §6.7): --say <text> sends a message once joined
(repeatable, one per 1.1 s); --chat-stdin sends every line of standard
input (and turns the keys off, so it works piped:
printf 'hi\nbye\n' | localjam join --chat-stdin URL). Every chat event is
logged as `chat #12 Mia (p_3): hello`; a refused send as
`! chat not sent (busy) nonce=...`.

Voice (PROTOCOL.md §6.8–§6.10, protocol 1.5): --say-voice <file.m4a>
uploads and sends a voice message once joined (repeatable, after any
--say, one per 1.1 s); --fetch-voice fetches every voice message posted
(the backlog's too), --voice-out <dir> also saves each as
<dir>/chat-<id>-<cm_id>.m4a. --talk <file.wav> takes the Talk floor
--talk-after seconds after joining (default 2) and streams the file —
16 kHz mono 16-bit PCM WAV, or raw .pcm — in real time as 40 ms frames,
then lets go; --talk-for <seconds> loops or cuts it to that length.
--talk-out <dir> writes every Talk stream received as
<dir>/stream-<id>-<peerId>.wav. --report-message <chatId>,
--report-person <peerId> and --report-reason spam|abuse|other send a
report to the host once joined. With --chat-stdin, lines starting with /
are commands: /voice <file.m4a>, /talk <file.wav>,
/report-message <chatId> [reason], /report-person <peerId> [reason];
// sends a line starting with /.

Lines: `chat #12 Mia (p_3) [voice 0:12 cm_...]: Voice message (0:12)`,
`voice uploaded cm_... 0:12 10234B`, `! voice not sent (413)`,
`voice fetched #12 10234B`, `voice gone #12 (404)`,
`talk floor: p_3 Mia (stream 7), host (stream 8)`,
`talk started stream 7`, `talk stopped stream 7: 250 frames sent`,
`! talk refused (busy)`, `talk stream 7 p_3 Mia ended: 250 frames,
0 late, 0 missing, plays at +400ms` (then a `talk stream 7 timing:`
line), `report sent nonce=...`, `! report not sent (busy)`,
`peer joined p_7 Mia (was p_3)`.

Keys: p = request play/pause  s = request seek +10s  S = request seek -10s
      q = quit
''';

/// The `hello.clientId` this run announces (PROTOCOL.md §3.3): [requested]
/// (`--client-id`) when given, otherwise a fresh random id for this process.
///
/// The id is what a host keeps a removed guest out by (§5.6) — without one
/// a kicked CLI guest could join straight back. It is not persisted: a
/// stored per-user id would be shared by every `localjam join` on the
/// machine, and the host treats one id as one device, so a second terminal
/// would push the first out of the room (§3.3). A guest that wants to be
/// recognised across runs passes the same `--client-id` each time.
String cliClientId(String? requested, {math.Random? random}) {
  final pinned = requested?.trim() ?? '';
  if (pinned.isNotEmpty) return pinned;
  final rng = random ?? math.Random.secure();
  final hex = StringBuffer('cli-');
  for (var i = 0; i < 16; i++) {
    hex.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return hex.toString();
}

/// Runs the `join` command. Returns the process exit code.
Future<int> runJoinCommand(ArgResults args) async {
  if (args.rest.length != 1) {
    stderr.writeln('join: exactly one join URI is required');
    stderr.writeln(joinUsage);
    return 64;
  }
  // Either form (§1); JoinLink.parse also forgives the whitespace and <…>
  // a pasted link can come with.
  final link = JoinLink.parse(args.rest.single);
  if (link == null) {
    stderr.writeln('join: not a LocalJam join URL: ${args.rest.single}');
    return 64;
  }
  final joinUri = link.toHttpUri();
  final skewPpm = double.tryParse(args['skew-ppm'] as String);
  if (skewPpm == null) {
    stderr.writeln('join: --skew-ppm must be a number');
    return 64;
  }
  final VoiceOptions voice;
  try {
    voice = await VoiceOptions.load(args);
  } on VoiceOptionsException catch (e) {
    stderr.writeln('join: ${e.message}');
    return e.exitCode;
  }

  final screen = StatusScreen();
  final JamGuestClient client;
  try {
    client = await JamGuestClient.connect(
      joinUri,
      clientName: args['name'] as String,
      clientKind: 'cli',
      clientId: cliClientId(args['client-id'] as String?),
    );
  } on Object catch (e) {
    stderr.writeln('join: could not connect: $e');
    return 69;
  }

  try {
    screen.log(
      'joined "${client.sessionName}" (${client.sessionId}) '
      'as ${client.selfPeerId}',
    );
    for (final peer in client.peers) {
      screen.log('  peer: ${peer.clientName} (${peer.peerId})');
    }
    formatChatBacklog(client.chat).forEach(screen.log);
    return await _runLoop(
      client,
      screen,
      skewPpm: skewPpm,
      says: args['say'] as List<String>,
      chatStdin: args['chat-stdin'] as bool,
      voiceOptions: voice,
      selfName: args['name'] as String,
    );
  } finally {
    screen.done();
    await client.close();
  }
}

/// What to say when the host's socket closes: a deliberate end (the host
/// sent `session_ended` first, §3.4) is not a dropped connection.
String describeHostClose(SessionEndedMessage? ended) => switch (ended?.reason) {
  SessionEndedReason.hostEnded => 'The host ended the jam',
  // Terminal whatever the reason; one this build predates is still an end.
  SessionEndedReason.unknown => 'The jam ended',
  null => 'connection closed by host',
};

/// Sends [text] to the room chat (§6.7) as [client]: normalized, under a
/// fresh nonce. False when nothing is left of it or the host has no chat.
bool sendChatLine(JamGuestClient client, String text) {
  final normalized = ChatText.normalize(text);
  if (normalized.isEmpty || client.chat == null) return false;
  unawaited(
    client.requestChatSend(text: normalized, nonce: ChatText.newNonce()),
  );
  return true;
}

Future<int> _runLoop(
  JamGuestClient client,
  StatusScreen screen, {
  required double skewPpm,
  List<String> says = const [],
  bool chatStdin = false,
  VoiceOptions voiceOptions = const VoiceOptions(),
  String selfName = '',
}) async {
  final quit = Completer<int>();
  void finish(int code) {
    if (!quit.isCompleted) quit.complete(code);
  }

  final subs = <StreamSubscription<Object?>>[];
  final fetched = <String>{};

  Future<void> prefetch(MediaItem item) async {
    if (!fetched.add(item.mediaId)) return;
    try {
      await client.fetchMedia(
        item.mediaId,
        onProgress: (p) {
          screen.status(
            'fetch ${item.name.padRight(20)} '
            '${progressBar(p)}',
          );
        },
      );
      screen.log('fetched ${item.mediaId}  ${item.name}  (sha256 ok)');
    } on Object catch (e) {
      fetched.remove(item.mediaId);
      screen.log('! fetch failed for ${item.mediaId}: $e');
    }
  }

  subs.add(
    client.peerEvents.listen((event) {
      switch (event.kind) {
        case JamPeerEventKind.joined:
          screen.log(
            '+ peer joined: ${event.peer!.clientName} (${event.peerId})',
          );
          final rejoined = formatPeerRejoined(event.peer!);
          if (rejoined != null) screen.log(rejoined);
        case JamPeerEventKind.left:
          screen.log('- peer left: ${event.peerId}');
      }
    }),
  );
  subs.add(
    client.playlistUpdates.listen((items) {
      screen.log('> playlist: ${items.length} item(s)');
      for (final item in items) {
        unawaited(prefetch(item));
      }
    }),
  );
  subs.add(
    client.states.listen(
      (s) => screen.log(
        '> state rev=${s.rev} ${s.status.name} '
        'media=${s.mediaId ?? '-'} pos=${formatPositionUs(s.positionUs)}',
      ),
    ),
  );
  // §6.7: every chat event. Every send the host refused is logged by
  // [GuestVoice], which tells a text send's nonce from its own.
  subs.add(client.chatEvents.listen((e) => screen.log(formatChatEvent(e))));
  final voice = GuestVoice(
    client,
    screen.log,
    selfName: selfName,
    fetchVoice: voiceOptions.fetchVoice,
    voiceOutDir: voiceOptions.voiceOutDir,
    talkOutDir: voiceOptions.talkOutDir,
  )..start();
  final chatWanted = says.isNotEmpty || chatStdin;
  if (chatWanted && client.chat == null) {
    screen.log('! the host has no chat (it predates protocol 1.4)');
  }
  void say(String text) => sendChatLine(client, text);
  bool stopped() => quit.isCompleted;
  // --say lines, then --say-voice files at the same pace, then the
  // reports: one sequence, so a script knows the order.
  unawaited(() async {
    await sayPaced(says, say, stopped: stopped);
    var first = says.isEmpty;
    for (final bytes in voiceOptions.sayVoice) {
      if (!first) await Future<void>.delayed(sayInterval);
      first = false;
      if (stopped()) return;
      await voice.sendVoiceBytes(bytes);
    }
    if (stopped()) return;
    if (voiceOptions.reportMessage != null) {
      voice.report(
        chatId: voiceOptions.reportMessage,
        reason: voiceOptions.reportReason,
      );
    }
    if (voiceOptions.reportPerson != null) {
      voice.report(
        peerId: voiceOptions.reportPerson,
        reason: voiceOptions.reportReason,
      );
    }
  }());
  final talkPayloads = voiceOptions.talkPayloads;
  if (talkPayloads != null) {
    unawaited(
      Future<void>.delayed(voiceOptions.talkAfter).then((_) {
        if (!stopped()) return voice.talk(talkPayloads);
      }),
    );
  }
  if (chatStdin) {
    subs.add(
      stdinLines().listen(
        (line) => _onStdinLine(line, say, voice, screen.log),
        onError: (Object _) {},
      ),
    );
  }

  // The socket closing (host shutdown or drop) ends the session. `done` also
  // completes on our own close() after quitting, hence the guard.
  unawaited(
    client.done.then((_) {
      if (quit.isCompleted) return;
      screen.log(describeHostClose(client.sessionEnded));
      finish(0);
    }),
  );

  // §6.2 v1 policy: fully prefetch everything before playing.
  for (final item in client.playlist) {
    await prefetch(item);
  }

  // Wait for the join burst to synchronize the clock (§4).
  while (!client.clock.isSynchronized) {
    if (quit.isCompleted) return quit.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  screen.log(
    'clock synchronized: offset=${client.clock.offsetUs}us '
    'bestRtt=${client.clock.bestRttUs}us '
    '(skew is learned over the next ~10 s; see skew= below)',
  );
  screen.log(
    chatStdin
        ? 'chat: every line of standard input is sent; Ctrl-C quits'
        : 'keys: p = play/pause | s = +10s | S = -10s | q = quit '
              '(requests; the host applies them)',
  );

  final sim = SimPlayer(skewPpm: skewPpm);

  final keys = chatStdin
      ? null
      : KeyInput.start((key) {
          final snapshot = client.snapshot;
          // Seeking needs session time, undefined while the clock re-bursts.
          if ((key == 's' || key == 'S') && !client.clock.isSynchronized) {
            return;
          }
          switch (key) {
            case 'p':
              unawaited(
                snapshot.status == PlaybackStatus.playing
                    ? client.requestPause()
                    : client.requestPlay(),
              );
            case 's':
              unawaited(
                client.requestSeek(
                  snapshot.positionAt(client.sessionNowUs) + _seekStepUs,
                ),
              );
            case 'S':
              unawaited(
                client.requestSeek(
                  math.max(
                    0,
                    snapshot.positionAt(client.sessionNowUs) - _seekStepUs,
                  ),
                ),
              );
            case 'q':
              finish(0);
            case '\x03':
              finish(130);
          }
        });

  StreamSubscription<ProcessSignal>? sigint;
  try {
    sigint = ProcessSignal.sigint.watch().listen((_) => finish(130));
  } catch (_) {
    // Signal watching unsupported; q still quits.
  }

  var lastTickUs = client.localNowUs;
  final ticker = Timer.periodic(_tickInterval, (_) {
    final nowUs = client.localNowUs;
    final elapsedUs = nowUs - lastTickUs;
    lastTickUs = nowUs;

    // A detected clock discontinuity (this machine slept) resets the
    // estimator until a fresh join burst lands (§4); session time is
    // undefined until then.
    if (!client.clock.isSynchronized) {
      screen.status('clock resyncing after a discontinuity (device sleep?)…');
      return;
    }
    final snapshot = client.snapshot;
    final sessionNowUs = client.sessionNowUs;
    sim.tick(
      snapshot: snapshot,
      sessionNowUs: sessionNowUs,
      elapsedUs: elapsedUs,
    );
    final expectedUs = snapshot.positionAt(sessionNowUs);

    // Clock telemetry (§4): the RTT floor gating samples, and the host
    // clock's estimated rate relative to ours — the number that matters
    // when the two terminals run on different machines.
    final clock = client.clock;
    screen.status(
      'offset=${formatSignedUs(clock.offsetUs ?? 0)} '
      'floor=${clock.rttFloorUs}us '
      'skew=${clock.skewPpm >= 0 ? '+' : ''}'
      '${clock.skewPpm.toStringAsFixed(1)}ppm | '
      '${snapshot.status.name.padRight(7)} '
      'exp=${formatPositionUs(expectedUs)} '
      'act=${formatPositionUs(sim.positionUs)} '
      'drift=${formatSignedUs(sim.lastDriftUs)} '
      'action=${describeDriftAction(sim.lastAction)} '
      'slews=${sim.slews} resyncs=${sim.hardResyncs}',
    );
  });

  try {
    return await quit.future;
  } finally {
    ticker.cancel();
    await voice.close();
    for (final sub in subs) {
      await sub.cancel();
    }
    await sigint?.cancel();
    await keys?.stop();
  }
}

/// One `--chat-stdin` line on a guest: chat, or a `/` command.
void _onStdinLine(
  String line,
  void Function(String text) say,
  GuestVoice voice,
  void Function(String line) log,
) {
  switch (parseCliLine(line)) {
    case ChatLine(:final text):
      say(text);
    case VoiceCommand(:final path):
      unawaited(voice.sendVoiceFile(path));
    case TalkCommand(:final path):
      unawaited(voice.talkFile(path));
    case ReportCommand(:final chatId, :final peerId, :final reason):
      voice.report(chatId: chatId, peerId: peerId, reason: reason);
    case ReportsCommand() || PolicyCommand() || OverrideCommand():
      log('! bad command: ${line.trim().split(' ').first} is the host\'s');
    case final BadCommand bad:
      log(formatBadCommand(bad));
  }
}
