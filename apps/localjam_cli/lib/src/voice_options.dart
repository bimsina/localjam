/// The voice flags `host` and `join` share (docs/design/VOICE.md
/// "Reference CLI"), read and checked before anything connects: a missing
/// file or a WAV of the wrong shape is an error at start, not halfway
/// through a run.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:localjam_net/localjam_net.dart';

import 'join_voice.dart' show talkPcmFor;
import 'talk_cli.dart';
import 'voice_cli.dart';
import 'wav.dart';

/// A flag that cannot be used, with the exit code to end on.
class VoiceOptionsException implements Exception {
  const VoiceOptionsException(this.exitCode, this.message);

  /// 64 usage, 65 bad data (a WAV of the wrong shape), 66 cannot read.
  final int exitCode;
  final String message;

  @override
  String toString() => message;
}

/// The voice flags of one run.
class VoiceOptions {
  const VoiceOptions({
    this.sayVoice = const [],
    this.talkPath,
    this.talkPayloads,
    this.talkAfter = const Duration(seconds: 2),
    this.fetchVoice = false,
    this.voiceOutDir,
    this.talkOutDir,
    this.reportMessage,
    this.reportPerson,
    this.reportReason,
  });

  /// `--say-voice`: each file's bytes, in order.
  final List<Uint8List> sayVoice;

  /// `--talk` (and `--talk-for`): the frames' payloads, encoded up front.
  final String? talkPath;
  final List<Uint8List>? talkPayloads;

  /// `--talk-after`.
  final Duration talkAfter;

  /// `--fetch-voice` (implied by `--voice-out` on `join`).
  final bool fetchVoice;
  final String? voiceOutDir;
  final String? talkOutDir;

  /// `--report-message`, `--report-person`, `--report-reason`.
  final int? reportMessage;
  final String? reportPerson;
  final JamReportReason? reportReason;

  /// Reads [args]' voice flags (those its command defines). Throws
  /// [VoiceOptionsException].
  static Future<VoiceOptions> load(ArgResults args) async {
    String? option(String name) =>
        args.options.contains(name) ? args[name] as String? : null;
    bool flag(String name) =>
        args.options.contains(name) && (args[name] as bool);

    final sayVoice = <Uint8List>[];
    if (args.options.contains('say-voice')) {
      for (final path in args['say-voice'] as List<String>) {
        try {
          sayVoice.add(await File(path).readAsBytes());
        } on FileSystemException {
          throw VoiceOptionsException(66, '--say-voice: cannot read $path');
        }
      }
    }

    Duration seconds(String name, String raw) {
      final value = double.tryParse(raw);
      if (value == null || value < 0 || value > 3600) {
        throw VoiceOptionsException(
          64,
          '--$name must be a number of seconds (0–3600)',
        );
      }
      return Duration(microseconds: (value * 1e6).round());
    }

    final talkAfterRaw = option('talk-after');
    final talkAfter = talkAfterRaw == null
        ? const Duration(seconds: 2)
        : seconds('talk-after', talkAfterRaw);
    final talkForRaw = option('talk-for');
    final talkFor = talkForRaw == null ? null : seconds('talk-for', talkForRaw);
    if (talkFor != null && talkFor < const Duration(milliseconds: 40)) {
      throw const VoiceOptionsException(64, '--talk-for must be ≥ 0.04 s');
    }

    final talkPath = option('talk');
    List<Uint8List>? talkPayloads;
    if (talkPath != null) {
      try {
        talkPayloads = encodeTalkPayloads(
          talkPcmFor(await readTalkPcm(talkPath), talkFor),
        );
      } on FileSystemException {
        throw VoiceOptionsException(66, '--talk: cannot read $talkPath');
      } on FormatException catch (e) {
        throw VoiceOptionsException(65, '--talk: $talkPath: ${e.message}');
      }
    } else if (talkFor != null) {
      throw const VoiceOptionsException(64, '--talk-for needs --talk');
    }

    Future<String?> dir(String name) async {
      final path = option(name);
      if (path == null) return null;
      try {
        await Directory(path).create(recursive: true);
      } on FileSystemException {
        throw VoiceOptionsException(66, '--$name: cannot create $path');
      }
      return path;
    }

    final voiceOutDir = await dir('voice-out');
    final talkOutDir = await dir('talk-out');

    int? reportMessage;
    final reportMessageRaw = option('report-message');
    if (reportMessageRaw != null) {
      reportMessage = int.tryParse(reportMessageRaw);
      if (reportMessage == null || reportMessage < 1) {
        throw const VoiceOptionsException(
          64,
          '--report-message must be a message id (the number after #)',
        );
      }
    }
    final reportPerson = option('report-person');
    if (reportPerson != null && reportPerson.trim().isEmpty) {
      throw const VoiceOptionsException(64, '--report-person needs a peerId');
    }
    final JamReportReason? reportReason;
    try {
      reportReason = parseReportReason(option('report-reason'));
    } on FormatException catch (e) {
      throw VoiceOptionsException(64, e.message);
    }

    return VoiceOptions(
      sayVoice: sayVoice,
      talkPath: talkPath,
      talkPayloads: talkPayloads,
      talkAfter: talkAfter,
      fetchVoice: flag('fetch-voice') || voiceOutDir != null,
      voiceOutDir: voiceOutDir,
      talkOutDir: talkOutDir,
      reportMessage: reportMessage,
      reportPerson: reportPerson?.trim(),
      reportReason: reportReason,
    );
  }
}
