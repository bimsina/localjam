/// `localjam host <file...>` — starts a [JamHostServer] on all interfaces,
/// registers the given files as the playlist, prints join URLs, and shows a
/// live status line with interactive keyboard transport control. With
/// `--web-dir` it also serves a built web player to browser guests
/// (PROTOCOL.md §1.1) at the printed http join URL.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:args/args.dart';
import 'package:localjam_net/localjam_net.dart';

import 'chat_cli.dart';
import 'host_voice.dart';
import 'tui.dart';
import 'voice_cli.dart';
import 'voice_options.dart';
import 'web_dir.dart';

const _seekStepUs = 10_000_000; // 10 s

const hostUsage = '''
Usage: localjam host [options] <file...>

Serve one or more media files as a LocalJam session.

--web-dir <path> serves a built web player (flutter build web
--base-href /web/) to browsers that open the http join URL; without it
they get a page saying to install the app.

Room chat (PROTOCOL.md §6.7): --say <text> posts a message once the room
is up (repeatable, one per 1.1 s); --chat-stdin posts every line of
standard input (and turns the keys off, so it works piped); --no-chat
starts with chat off for guests. Every chat event is logged as
`chat #12 Mia (p_3): hello`, `chat removed #12`, `chat recredit p_3 -> p_7`.

Voice (PROTOCOL.md §6.8–§6.10, protocol 1.5): --say-voice <file.m4a>
posts the host's voice message once the room is up (repeatable, after any
--say, one per 1.1 s); --talk <file.wav> takes the Talk floor
--talk-after seconds after start (default 2) and streams the file — 16
kHz mono 16-bit PCM WAV, or raw .pcm — in real time, then lets go;
--talk-for <seconds> loops or cuts it to that length. --no-send-voice and
--no-talk start with voice messages / Talk off for guests (keys v and t
toggle them); --no-voice takes no voice messages and offers no Talk at
all (what a 1.4 host does). --talk-out <dir> writes each guest's Talk
stream as <dir>/stream-<id>-<peerId>.wav; --voice-out <dir> each voice
message as <dir>/chat-<id>-<cm_id>.m4a. Reports are logged as they come
(`report #1 Sam (p_2) -> message #12 Mia (p_3) reason=spam`); key r lists
those held. With --chat-stdin, lines starting with / are commands:
/voice <file.m4a>, /talk <file.wav>, /reports,
/policy <send_messages|send_voice|talk> on|off,
/override <peerId> <send_messages|send_voice|talk> on|off|clear;
// posts a line starting with /.

Keys: p = play/pause  s = seek +10s  S = seek -10s  n = next track
      c = chat on/off for guests  v = voice messages on/off for guests
      t = talk on/off for guests  r = list reports  q = quit
''';

/// Runs the `host` command. Returns the process exit code.
Future<int> runHostCommand(ArgResults args) async {
  final files = args.rest;
  if (files.isEmpty) {
    stderr.writeln('host: at least one media file is required');
    stderr.writeln(hostUsage);
    return 64;
  }
  final port = int.tryParse(args['port'] as String);
  if (port == null || port < 0 || port > 65535) {
    stderr.writeln('host: --port must be an integer in [0, 65535]');
    return 64;
  }

  StaticSite? site;
  final webDir = args['web-dir'] as String?;
  if (webDir != null) {
    try {
      site = await loadWebDir(Directory(webDir));
    } on WebDirException catch (e) {
      stderr.writeln('host: --web-dir: $e');
      return 66;
    } on FileSystemException catch (e) {
      stderr.writeln('host: --web-dir: ${e.message}: ${e.path}');
      return 66;
    }
  }

  final VoiceOptions voice;
  try {
    voice = await VoiceOptions.load(args);
  } on VoiceOptionsException catch (e) {
    stderr.writeln('host: ${e.message}');
    return e.exitCode;
  }
  final noVoice = args['no-voice'] as bool;

  final server = JamHostServer(
    sessionName: args['name'] as String,
    staticSite: site,
    policy: JamPolicy.jam.copyWith(
      sendMessages: !(args['no-chat'] as bool),
      sendVoice: !(args['no-send-voice'] as bool),
      talk: !(args['no-talk'] as bool),
    ),
    acceptVoiceMessages: !noVoice,
    offerTalk: !noVoice,
  );
  await server.start(address: InternetAddress.anyIPv4, port: port);

  final screen = StatusScreen();
  try {
    for (final path in files) {
      final file = File(path);
      if (!await file.exists()) {
        stderr.writeln('host: no such file: $path');
        return 66;
      }
      final item = await JamHostServer.describeFile(
        file,
        kind: MediaKind.audio,
        mime: mimeForPath(path),
      );
      server.addMedia(item, file);
      screen.log(
        'added ${item.mediaId}  ${item.name}  '
        '(${item.sizeBytes} bytes, ${item.mime})',
      );
    }
    server.setMedia(server.playlist.first.mediaId);

    if (site != null) {
      screen.log(
        'web player: ${site.files.length} files, '
        '${(site.totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        '${site.index == null ? ' — no index.html, browsers get the '
                  'install-the-app page' : ''}',
      );
    }
    await _printJoinInfo(server, screen);
    screen.log('');
    final chatStdin = args['chat-stdin'] as bool;
    screen.log(
      chatStdin
          ? 'chat: every line of standard input is posted; Ctrl-C quits'
          : 'keys: p = play/pause | s = +10s | S = -10s | '
                'n = next track | c = chat on/off | v = voice messages '
                'on/off | t = talk on/off | r = reports | q = quit',
    );

    return await _runLoop(
      server,
      screen,
      says: args['say'] as List<String>,
      chatStdin: chatStdin,
      voiceOptions: voice,
    );
  } finally {
    screen.done();
    await server.close();
  }
}

Future<void> _printJoinInfo(JamHostServer server, StatusScreen screen) async {
  final addresses = <InternetAddress>[];
  try {
    for (final iface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    )) {
      addresses.addAll(iface.addresses);
    }
  } catch (_) {
    // NetworkInterface.list can fail on locked-down systems; fall back below.
  }
  if (addresses.isEmpty) addresses.add(InternetAddress.loopbackIPv4);

  screen.log(
    'session "${server.sessionName}" (${server.sessionId}) '
    'on port ${server.port}',
  );
  for (final addr in addresses) {
    screen.log(
      '  ${addr.address.padRight(15)} ${server.joinLinkFor(addr).toHttpUri()}',
    );
  }
  // One plain copy-paste line carrying every candidate address (§1: guests
  // try `host` candidates in order), in the http form a browser opens and
  // `localjam join` reads alike — plus the localjam:// form for 1.0 apps.
  final combined = JoinLink(
    v: MessageCodec.protocolVersion,
    token: server.token,
    name: server.sessionName,
    hosts: [for (final a in addresses) a.address],
    port: server.port,
  );
  screen.log('');
  screen.log('join with (browser, app or `localjam join`):');
  screen.log('${combined.toHttpUri()}');
  screen.log('or, in the app\'s own scheme:');
  screen.log('${combined.toLocaljamUri()}');
}

Future<int> _runLoop(
  JamHostServer server,
  StatusScreen screen, {
  List<String> says = const [],
  bool chatStdin = false,
  VoiceOptions voiceOptions = const VoiceOptions(),
}) async {
  final quit = Completer<int>();
  void finish(int code) {
    if (!quit.isCompleted) quit.complete(code);
  }

  // Latest fetch progress per peer for the status line (readiness itself
  // comes from the server's peerMediaStates(); progress only rides events).
  final fetchProgress = <String, ({String mediaId, double progress})>{};

  final events = server.events.listen((event) {
    switch (event.kind) {
      case JamHostEventKind.peerJoined:
        final p = event.peer!;
        screen.log(
          '+ peer joined: ${p.clientName} '
          '(${p.peerId}, ${p.clientKind})',
        );
        final rejoined = formatPeerRejoined(p);
        if (rejoined != null) screen.log(rejoined);
      case JamHostEventKind.peerLeft:
        fetchProgress.remove(event.peerId);
        screen.log('- peer left: ${event.peerId}');
      case JamHostEventKind.peerMediaStatus:
        final progress = event.progress;
        if (event.mediaState == MediaFetchState.fetching && progress != null) {
          fetchProgress[event.peerId!] = (
            mediaId: event.mediaId!,
            progress: progress,
          );
        } else {
          fetchProgress.remove(event.peerId);
        }
        screen.log(
          '  ${event.peerId} media ${event.mediaId}: '
          '${event.mediaState!.wire}'
          '${progress != null ? ' ${(progress * 100).round()}%' : ''}',
        );
      case JamHostEventKind.stateBroadcast:
        final s = event.snapshot!;
        screen.log(
          '> state rev=${s.rev} ${s.status.name} '
          'media=${s.mediaId ?? '-'} pos=${formatPositionUs(s.positionUs)}',
        );
      case JamHostEventKind.playlistBroadcast:
        screen.log('> playlist: ${event.playlist!.length} item(s)');
      case JamHostEventKind.mediaEnded:
        screen.log('> media ended: ${event.mediaId}');
      case JamHostEventKind.mediaUploaded:
        screen.log(
          '+ upload: ${event.mediaId}'
          '${event.peerId != null ? ' from ${event.peerId}' : ''}',
        );
      case JamHostEventKind.catalogAdded:
        screen.log(
          '+ catalog add: ${event.catalogId} -> ${event.mediaId}'
          '${event.peerId != null ? ' by ${event.peerId}' : ''}',
        );
      case JamHostEventKind.permissionsBroadcast:
        screen.log('> permissions rev=${event.permissions!.rev}');
      case JamHostEventKind.requestDenied:
        screen.log('! denied ${event.deniedAction!.wire} from ${event.peerId}');
      case JamHostEventKind.chatPosted:
        screen.log(formatChatMessage(event.chat!));
      case JamHostEventKind.chatRemoved:
        screen.log(formatChatRemoved(event.chatIds!));
      case JamHostEventKind.chatRecredited:
        screen.log(formatChatRecredit(event.recreditedFrom!, event.peerId!));
    }
  });

  void post(String text) {
    if (server.postChat(text) == null) screen.log('! chat: nothing to post');
  }

  final voice = HostVoice(
    server,
    screen.log,
    voiceOutDir: voiceOptions.voiceOutDir,
    talkOutDir: voiceOptions.talkOutDir,
  )..start();
  bool stopped() => quit.isCompleted;
  // --say lines, then --say-voice files at the same pace.
  unawaited(() async {
    await sayPaced(says, post, stopped: stopped);
    var first = says.isEmpty;
    for (final bytes in voiceOptions.sayVoice) {
      if (!first) await Future<void>.delayed(sayInterval);
      first = false;
      if (stopped()) return;
      await voice.postVoiceBytes(bytes);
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
  final StreamSubscription<String>? chatLines = chatStdin
      ? stdinLines().listen(
          (line) => _onStdinLine(line, post, voice, screen.log),
          onError: (Object _) {},
        )
      : null;

  void logError(Object e) => screen.log('! $e');

  final keys = chatStdin
      ? null
      : KeyInput.start((key) {
          try {
            switch (key) {
              case 'p':
                server.snapshot.status == PlaybackStatus.playing
                    ? server.pause()
                    : server.play();
              case 's':
                server.seek(
                  server.snapshot.positionAt(monotonicNowUs()) + _seekStepUs,
                );
              case 'S':
                server.seek(
                  math.max(
                    0,
                    server.snapshot.positionAt(monotonicNowUs()) - _seekStepUs,
                  ),
                );
              case 'n':
                if (server.playlist.isEmpty) break;
                // A skip, not a pick: setMedia on the current item is a no-op
                // (§5.2), so a one-track playlist would never restart.
                server.next();
              case 'c':
                voice.toggleGuestSwitch(JamCapability.sendMessages);
              case 'v':
                voice.toggleGuestSwitch(JamCapability.sendVoice);
              case 't':
                voice.toggleGuestSwitch(JamCapability.talk);
              case 'r':
                voice.printReports();
              case 'q':
                finish(0);
              case '\x03': // Ctrl-C in raw-ish mode.
                finish(130);
            }
          } on StateError catch (e) {
            logError(e.message);
          } on ArgumentError catch (e) {
            logError(e);
          }
        });

  StreamSubscription<ProcessSignal>? sigint;
  try {
    sigint = ProcessSignal.sigint.watch().listen((_) => finish(130));
  } catch (_) {
    // Signal watching unsupported; q still quits.
  }

  String peerSummary() {
    final peers = server.peers;
    if (peers.isEmpty) return 'peers(0)';
    final mediaId = server.snapshot.mediaId;
    final states = mediaId == null
        ? const <String, MediaReadiness>{}
        : server.peerMediaStates(mediaId);
    final parts = peers.map((p) {
      final state = states[p.peerId] ?? MediaReadiness.none;
      var label = state.name;
      if (state == MediaReadiness.fetching) {
        final report = fetchProgress[p.peerId];
        if (report != null && report.mediaId == mediaId) {
          label = 'fetching ${(report.progress * 100).round()}%';
        }
      }
      return '${p.clientName}:$label';
    });
    return 'peers(${peers.length}) [${parts.join(' ')}]';
  }

  final ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
    final s = server.snapshot;
    final name = server.playlist
        .where((i) => i.mediaId == s.mediaId)
        .map((i) => i.name)
        .firstOrNull;
    screen.status(
      'rev=${s.rev} ${s.status.name.padRight(7)} '
      '${(name ?? s.mediaId ?? '-')} '
      'pos=${formatPositionUs(s.positionAt(monotonicNowUs()))} | '
      '${peerSummary()}',
    );
  });

  try {
    return await quit.future;
  } finally {
    ticker.cancel();
    await voice.close();
    await events.cancel();
    await sigint?.cancel();
    await keys?.stop();
    await chatLines?.cancel();
  }
}

/// One `--chat-stdin` line on the host: chat, or a `/` command.
void _onStdinLine(
  String line,
  void Function(String text) post,
  HostVoice voice,
  void Function(String line) log,
) {
  switch (parseCliLine(line)) {
    case ChatLine(:final text):
      post(text);
    case VoiceCommand(:final path):
      unawaited(voice.postVoiceFile(path));
    case TalkCommand(:final path):
      unawaited(voice.talkFile(path));
    case ReportsCommand():
      voice.printReports();
    case PolicyCommand(:final capability, :final allowed):
      voice.setGuestSwitch(capability, allowed);
    case OverrideCommand(:final peerId, :final capability, :final allowed):
      voice.setOverride(peerId, capability, allowed);
    case ReportCommand():
      log('! bad command: the host makes no reports; it moderates directly');
    case final BadCommand bad:
      log(formatBadCommand(bad));
  }
}
