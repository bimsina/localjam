/// The real `localjam host` and `localjam join` processes with the voice
/// flags and `/` commands (docs/design/VOICE.md "Reference CLI"), the way
/// the E2E plan drives them: voice messages up and down byte for byte,
/// Talk into `--talk-out`, reports, the host's switches, `--no-voice`, and
/// the flags refused at start.
@Timeout(Duration(seconds: 150))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localjam_cli/localjam_cli.dart';
import 'package:test/test.dart';

const _media = '../../test-media/voice';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 30),
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A `localjam` process with its output collected line by line.
class _Cli {
  _Cli(this.process) {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
  }

  static Future<_Cli> start(List<String> args) async {
    final process = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/localjam.dart',
      ...args,
    ]);
    final cli = _Cli(process);
    addTearDown(cli.stop);
    return cli;
  }

  final Process process;
  final List<String> lines = [];

  bool has(String line) => lines.contains(line);
  bool any(Pattern p) => lines.any((l) => l.contains(p));

  void send(String line) => process.stdin.writeln(line);

  /// Ctrl-C (the commands quit cleanly on it), then a hard kill.
  Future<void> stop() async {
    process.kill(ProcessSignal.sigint);
    final exited = await process.exitCode
        .timeout(const Duration(seconds: 5))
        .then((_) => true, onError: (_) => false);
    if (!exited) process.kill(ProcessSignal.sigkill);
  }

  Future<String> joinLink() async {
    await _waitFor(
      () => lines.any((l) => l.startsWith('localjam://')),
      reason: 'the host to print its join link',
    );
    return lines.firstWhere((l) => l.startsWith('localjam://'));
  }

  Future<String> peerId() async {
    await _waitFor(() => any(' as p_'), reason: 'the guest to join');
    return lines.firstWhere((l) => l.contains(' as p_')).split(' as ').last;
  }
}

void main() {
  late Directory tmp;
  // The playlist item the hosts serve: any bytes do (as chat_cli_test).
  late String track;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('localjam_cli_vp');
    track = (File(
      '${tmp.path}/tone.wav',
    )..writeAsBytesSync(List<int>.generate(4096, (i) => i & 0xff))).path;
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('voice messages, Talk, reports and switches across real '
      'processes', () async {
    final out = tmp.path;
    final host = await _Cli.start([
      'host',
      '--chat-stdin',
      '--say-voice',
      '$_media/voice.m4a',
      '--voice-out',
      '$out/host-voice',
      '--talk-out',
      '$out/host-talk',
      track,
    ]);
    final link = await host.joinLink();
    await _waitFor(
      () => host.any(RegExp(r'^chat #1 Host \(host\) \[voice 0:0\d cm_')),
      reason: 'the host\'s --say-voice',
    );

    final a = await _Cli.start([
      'join',
      '--name',
      'A',
      '--chat-stdin',
      '--fetch-voice',
      '--voice-out',
      '$out/a',
      '--talk',
      '$_media/voice16k.wav',
      '--talk-for',
      '2',
      '--talk-after',
      '4',
      link,
    ]);
    final b = await _Cli.start([
      'join',
      '--name',
      'B',
      '--chat-stdin',
      '--fetch-voice',
      '--talk-out',
      '$out/b',
      link,
    ]);
    final aId = await a.peerId();
    final bId = await b.peerId();

    // The backlog's voice message, fetched byte for byte.
    await _waitFor(
      () => a.has('voice fetched #1 16818B'),
      reason: 'A fetches the host\'s voice message',
    );
    final hostMessage = host.lines.firstWhere((l) => l.startsWith('chat #1'));
    final hostId = RegExp(r'cm_[0-9a-f]{12}').stringMatch(hostMessage)!;
    await _waitFor(
      () => a.has('voice saved #1 $out/a/chat-1-$hostId.m4a'),
      reason: 'A saves it',
    );
    expect(
      File('$out/a/chat-1-$hostId.m4a').readAsBytesSync(),
      File('$_media/voice.m4a').readAsBytesSync(),
    );
    await _waitFor(() => b.has('voice fetched #1 16818B'), reason: 'B too');

    // A guest's voice message by command.
    a.send('/voice $_media/voice2.m4a');
    await _waitFor(
      () => b.has('voice fetched #2 15363B'),
      reason: 'B fetches A\'s voice message',
    );
    expect(
      a.any(RegExp(r'^voice uploaded cm_[0-9a-f]{12} 0:0\d 15363B$')),
      isTrue,
    );
    expect(
      host.any(RegExp('^chat #2 A \\($aId\\) \\[voice 0:0\\d cm_')),
      isTrue,
    );
    expect(
      host.any(RegExp(r'^voice saved #2 .*/host-voice/chat-2-cm_')),
      isTrue,
    );
    a.send('/voice $_media/not-audio.m4a');
    await _waitFor(
      () => a.has('! voice not sent (400)'),
      reason: 'not audio is refused',
    );

    // Talk: A's --talk reaches B, timed and whole.
    final ended =
        'talk stream 1 $aId A ended: 50 frames, 0 late, '
        '0 missing, plays at +400ms';
    await _waitFor(() => b.has(ended), reason: 'B hears A\'s Talk');
    expect(
      a.lines,
      containsAllInOrder([
        'talk floor: $aId A (stream 1)',
        'talk started stream 1',
        'talk stopped stream 1: 50 frames sent',
      ]),
    );
    expect(b.has('talk floor: $aId A (stream 1)'), isTrue);
    await _waitFor(() => host.has(ended), reason: 'the host hears it too');
    final source = talkPcmFor(
      await readTalkPcm('$_media/voice16k.wav'),
      const Duration(seconds: 2),
    );
    final heard = talkPcmFromBytes(
      File('$out/b/stream-1-$aId.wav').readAsBytesSync(),
    );
    expect(snrDb(source, heard), greaterThan(20));

    // Reports: B reports A's text message and A, by command.
    a.send('something rude');
    await _waitFor(
      () => b.any(RegExp('^chat #3 A \\($aId\\): something rude\$')),
      reason: 'A\'s text message',
    );
    b.send('/report-message 3 spam');
    b.send('/report-person $aId abuse');
    await _waitFor(
      () =>
          host.has('report #1 B ($bId) -> message #3 A ($aId) reason=spam') &&
          host.has('report #2 B ($bId) -> person A ($aId) reason=abuse'),
      reason: 'the host gets both reports',
    );
    await _waitFor(
      () =>
          b.lines.where((l) => l.startsWith('report sent nonce=')).length == 2,
      reason: 'B is told both were sent',
    );
    expect(a.any(RegExp(r'^(> |! )?report ')), isFalse);
    host.send('/reports');
    await _waitFor(() => host.has('reports: 2 held'), reason: '/reports');

    // The host's switches: Talk off for guests, then A's /talk is refused.
    host.send('/policy talk off');
    await _waitFor(
      () => host.has('> talk off for guests'),
      reason: 'the switch',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    a.send('/talk $_media/voice16k.wav');
    await _waitFor(
      () => a.has('! talk refused (not_allowed)'),
      reason: 'Talk refused once off',
    );
    host.send('/policy send_voice off');
    await _waitFor(() => host.has('> voice messages off for guests'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    a.send('/voice $_media/voice.m4a');
    await _waitFor(
      () => a.has('! voice not sent (403)'),
      reason: 'voice messages refused once off',
    );
    a.send('/nonsense');
    await _waitFor(() => a.any('! bad command: unknown command /nonsense'));
  });

  test('a --no-voice host: voice messages 404, Talk not_allowed', () async {
    final host = await _Cli.start([
      'host',
      '--no-voice',
      '--chat-stdin',
      track,
    ]);
    final link = await host.joinLink();
    await _waitFor(() => host.has('voice: messages=off talk=off reports=on'));
    final a = await _Cli.start([
      'join',
      '--say-voice',
      '$_media/voice.m4a',
      '--talk',
      '$_media/voice16k.wav',
      '--talk-after',
      '0.5',
      link,
    ]);
    await _waitFor(
      () =>
          a.has('! voice not sent (404)') &&
          a.has('! talk refused (not_allowed)'),
      reason: 'both refused',
    );
    expect(a.has('voice: messages=off talk=off reports=on'), isTrue);
  });

  test('flags refused at start, before connecting', () async {
    Future<(int, String)> run(List<String> args) async {
      final r = await Process.run(Platform.resolvedExecutable, [
        'run',
        'bin/localjam.dart',
        ...args,
      ]);
      return (r.exitCode, '${r.stdout}${r.stderr}');
    }

    const nowhere = 'localjam://join?v=1&host=127.0.0.1&port=9&token=x';
    final stereo = File('${tmp.path}/stereo.wav')
      ..writeAsBytesSync(
        (encodeWav(Int16List(64), sampleRate: 44100)..[22] = 2),
      );
    final (code1, out1) = await run(['join', '--talk', stereo.path, nowhere]);
    expect(code1, 65);
    expect(out1, contains('not 16 kHz mono 16-bit PCM (found 44100 Hz, 2 ch'));
    final (code2, out2) = await run([
      'join',
      '--say-voice',
      '${tmp.path}/missing.m4a',
      nowhere,
    ]);
    expect(code2, 66);
    expect(out2, contains('--say-voice: cannot read'));
    final (code3, out3) = await run([
      'host',
      '--talk',
      '$_media/not-audio.m4a',
      track,
    ]);
    expect(code3, 65);
    expect(out3, contains('not a RIFF WAVE file'));
    final (code4, out4) = await run(['join', '--report-message', 'x', nowhere]);
    expect(code4, 64);
    expect(out4, contains('--report-message must be a message id'));
  });
}
