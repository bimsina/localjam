/// The `host` command's voice (PROTOCOL.md §6.8–§6.10): posting the host's
/// own voice messages, its Talk, every guest's Talk stream as relayed, the
/// guests' switches and the reports — each logged in the stable lines of
/// `voice_cli.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:localjam_net/localjam_net.dart';

import 'join_voice.dart' show logStreamEnded, talkPcmFor;
import 'talk_cli.dart';
import 'voice_cli.dart';
import 'wav.dart';

/// The host's voice, Talk and reports, on top of a started
/// [JamHostServer]. [start] it once, [close] it before the server.
class HostVoice {
  HostVoice(this.server, this.log, {this.voiceOutDir, this.talkOutDir});

  final JamHostServer server;
  final void Function(String line) log;

  /// Write every voice message's recording here (`--voice-out`).
  final String? voiceOutDir;

  /// Write each guest's Talk stream here as a WAV (`--talk-out`).
  final String? talkOutDir;

  late final TalkListener _listener = TalkListener(
    delayMs: () => server.talkDelayMs,
    keepAudio: talkOutDir != null,
    onEnded: (stream) =>
        logStreamEnded(stream, _nameOf(stream.peerId), log, talkOutDir),
  );

  final List<StreamSubscription<Object?>> _subs = [];
  final Map<String, String> _names = {};
  bool _talking = false;
  bool _closed = false;

  /// Whether a Talk run of the host's is under way.
  bool get talking => _talking;

  /// Subscribes to the floor, the relayed frames, the reports and the
  /// chat (for `--voice-out`), and logs what the host offers.
  void start() {
    _subs
      ..add(
        server.talkChanges.listen((talkers) {
          log(formatTalkFloor(talkers, _nameOf));
          _listener.onFloor(talkers);
        }),
      )
      ..add(
        server.talkFrames.listen(
          (relayed) => _listener.onFrame(
            relayed.peerId,
            relayed.frame,
            monotonicNowUs(),
          ),
        ),
      )
      ..add(server.reports.listen((r) => log(formatHostReport(r))))
      ..add(server.events.listen(_onEvent));
    log(
      formatVoiceSupport(
        messages: server.acceptVoiceMessages,
        talk: server.offerTalk
            ? TalkInfo(
                delayMs: server.talkDelayMs,
                maxTalkers: server.maxTalkers,
              )
            : null,
        reports: server.takeReports,
      ),
    );
    final policy = server.permissions.policy;
    if (server.acceptVoiceMessages) {
      log(formatGuestSwitch('voice messages', policy.sendVoice));
    }
    if (server.offerTalk) log(formatGuestSwitch('talk', policy.talk));
  }

  /// Ends the streams being received (logging each) and stops a Talk run.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _listener.close();
    for (final sub in _subs) {
      await sub.cancel();
    }
  }

  String _nameOf(String peerId) {
    if (peerId == JamPermissions.hostPeerId) return server.hostName;
    for (final peer in server.peers) {
      if (peer.peerId == peerId) return peer.clientName;
    }
    return _names[peerId] ?? '';
  }

  void _onEvent(JamHostEvent event) {
    switch (event.kind) {
      case JamHostEventKind.peerJoined:
        final peer = event.peer!;
        _names[peer.peerId] = peer.clientName;
      case JamHostEventKind.chatPosted:
        final message = event.chat!;
        final media = message.media;
        final dir = voiceOutDir;
        if (dir == null || !message.isVoice || media == null) return;
        final bytes = server.chatMediaBytes(media.id);
        if (bytes == null) return;
        final path = '$dir/${voiceOutFileName(message.id, media.id)}';
        try {
          File(path).writeAsBytesSync(bytes, flush: true);
          log(formatVoiceSaved(message.id, path));
        } on FileSystemException catch (e) {
          log(
            '! voice: cannot write $path (${e.osError?.message ?? e.message})',
          );
        }
      default:
        break;
    }
  }

  // --- Voice messages (§6.8) ----------------------------------------------

  /// Posts the M4A file at [path] as the host's voice message: the `chat`
  /// line, or `! voice not sent (…)`.
  Future<void> postVoiceFile(String path) async {
    final Uint8List bytes;
    try {
      bytes = await File(path).readAsBytes();
    } on FileSystemException {
      log(formatVoiceNotSent('cannot read $path'));
      return;
    }
    await postVoiceBytes(bytes);
  }

  /// Posts [bytes] as the host's voice message. The host's store does the
  /// checks a guest's upload gets (§6.8); a refusal has no status, so it
  /// reads `refused` (`off` when voice messages are off).
  Future<void> postVoiceBytes(Uint8List bytes) async {
    if (_closed) return;
    if (!server.acceptVoiceMessages) {
      log(formatVoiceNotSent('off'));
      return;
    }
    final message = await server.postVoice(bytes);
    if (message == null) log(formatVoiceNotSent('refused'));
  }

  // --- Talk (§6.9) --------------------------------------------------------

  /// Talks from the WAV (or `.pcm`) at [path], looped or cut to [length]
  /// when given.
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

  /// Takes the floor for the host, relays [payloads] in real time on the
  /// host's clock and gives the floor back.
  Future<void> talk(List<Uint8List> payloads) async {
    if (_closed) return;
    if (_talking) {
      log(formatTalkRefused('already talking'));
      return;
    }
    _talking = true;
    try {
      final streamId = server.startHostTalk();
      if (streamId == null) {
        log(formatTalkRefused(server.offerTalk ? 'busy' : 'not_allowed'));
        return;
      }
      log(formatTalkStarted(streamId));
      bool holds() => server.talkers.any(
        (t) => t.peerId == JamPermissions.hostPeerId && t.streamId == streamId,
      );
      final result = await sendTalk(
        payloads: payloads,
        streamId: streamId,
        // The host's session clock is its own monotonic clock (§4).
        sessionNowUs: monotonicNowUs,
        send: (frame) {
          server.sendHostTalkFrame(frame);
          return true;
        },
        released: () => !holds(),
        stopped: () => _closed,
      );
      if (result.end != TalkEnd.released) server.stopHostTalk();
      log(formatTalkStopped(result, streamId));
    } finally {
      _talking = false;
    }
  }

  // --- Switches and reports -----------------------------------------------

  /// Switches [capability] (send_messages, send_voice, talk) for guests
  /// room-wide and logs it.
  void setGuestSwitch(JamCapability capability, bool on) {
    final policy = server.permissions.policy;
    server.setPolicy(switch (capability) {
      JamCapability.sendMessages => policy.copyWith(sendMessages: on),
      JamCapability.sendVoice => policy.copyWith(sendVoice: on),
      JamCapability.talk => policy.copyWith(talk: on),
      _ => policy,
    });
    log(formatGuestSwitch(switchLabel(capability), on));
  }

  /// Flips [capability] for guests (keys `c`, `v`, `t`).
  void toggleGuestSwitch(JamCapability capability) {
    final policy = server.permissions.policy;
    final on = switch (capability) {
      JamCapability.sendMessages => policy.sendMessages,
      JamCapability.sendVoice => policy.sendVoice,
      JamCapability.talk => policy.talk,
      _ => false,
    };
    setGuestSwitch(capability, !on);
  }

  /// Sets or clears ([allowed] null) one person's [capability] and logs
  /// `> override p_3 talk off`.
  void setOverride(String peerId, JamCapability capability, bool? allowed) {
    server.setCapabilityOverride(peerId, capability, allowed: allowed);
    log(
      '> override $peerId ${capability.wire} '
      '${allowed == null ? 'clear' : (allowed ? 'on' : 'off')}',
    );
  }

  /// Logs the held reports (key `r`, `/reports`).
  void printReports() => formatHeldReports(server.heldReports).forEach(log);
}

/// How the host's switch lines name [capability]: `chat`, `voice messages`,
/// `talk`.
String switchLabel(JamCapability capability) => switch (capability) {
  JamCapability.sendMessages => 'chat',
  JamCapability.sendVoice => 'voice messages',
  JamCapability.talk => 'talk',
  _ => capability.wire,
};
