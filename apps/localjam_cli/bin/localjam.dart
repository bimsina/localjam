import 'dart:io';

import 'package:args/args.dart';
import 'package:localjam_cli/src/clock_sim_command.dart';
import 'package:localjam_cli/src/host_command.dart';
import 'package:localjam_cli/src/join_command.dart';

ArgParser _buildParser() {
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');

  parser.addCommand('host')
    ..addOption(
      'port',
      abbr: 'p',
      defaultsTo: '0',
      help: 'TCP port to bind (0 = ephemeral).',
    )
    ..addOption('name', defaultsTo: 'LocalJam', help: 'Session name.')
    ..addOption(
      'web-dir',
      valueHelp: 'path',
      help:
          'Serve this built web player to browser guests (a\n'
          '`flutter build web --base-href /web/` directory).',
    )
    ..addMultiOption(
      'say',
      valueHelp: 'text',
      splitCommas: false,
      help: 'Post this chat message once the room is up (repeatable).',
    )
    ..addFlag(
      'chat-stdin',
      negatable: false,
      help: 'Post every line of standard input to the chat (keys off).',
    )
    ..addFlag(
      'no-chat',
      negatable: false,
      help: 'Start with the chat off for guests (key c toggles it).',
    )
    ..addMultiOption(
      'say-voice',
      valueHelp: 'file.m4a',
      splitCommas: false,
      help: 'Post this voice message once the room is up (repeatable).',
    )
    ..addFlag(
      'no-send-voice',
      negatable: false,
      help: 'Start with voice messages off for guests (key v toggles).',
    )
    ..addFlag(
      'no-talk',
      negatable: false,
      help: 'Start with Talk off for guests (key t toggles).',
    )
    ..addFlag(
      'no-voice',
      negatable: false,
      help:
          'Take no voice messages and offer no Talk at all (as a 1.4\n'
          'host).',
    );
  _addTalkOptions(parser.commands['host']!, who: 'start');
  parser.commands['host']!
    ..addOption(
      'voice-out',
      valueHelp: 'dir',
      help: 'Save every voice message posted as <dir>/chat-<id>-<cm_id>.m4a.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');

  parser.addCommand('join')
    ..addOption(
      'skew-ppm',
      defaultsTo: '0',
      help:
          'Artificial playback-clock skew in parts per million\n'
          '(e.g. 5000 = +0.5%; makes drift correction observable).',
    )
    ..addOption('name', defaultsTo: 'guest', help: 'Client name.')
    ..addOption(
      'client-id',
      help:
          'Stable device id sent in hello (a host keeps a removed guest\n'
          'out by it). Default: a new random id each run; give each\n'
          'terminal its own value to be recognised across runs.',
    )
    ..addMultiOption(
      'say',
      valueHelp: 'text',
      splitCommas: false,
      help: 'Send this chat message once joined (repeatable).',
    )
    ..addFlag(
      'chat-stdin',
      negatable: false,
      help: 'Send every line of standard input to the chat (keys off).',
    )
    ..addMultiOption(
      'say-voice',
      valueHelp: 'file.m4a',
      splitCommas: false,
      help: 'Send this voice message once joined (repeatable).',
    )
    ..addFlag(
      'fetch-voice',
      negatable: false,
      help: 'Fetch every voice message posted (backlog included).',
    )
    ..addOption(
      'voice-out',
      valueHelp: 'dir',
      help:
          'Save every voice message fetched as\n'
          '<dir>/chat-<id>-<cm_id>.m4a (implies --fetch-voice).',
    );
  _addTalkOptions(parser.commands['join']!, who: 'joining');
  parser.commands['join']!
    ..addOption(
      'report-message',
      valueHelp: 'chatId',
      help: 'Report this message to the host once joined.',
    )
    ..addOption(
      'report-person',
      valueHelp: 'peerId',
      help: 'Report this person to the host once joined.',
    )
    ..addOption(
      'report-reason',
      allowed: ['spam', 'abuse', 'other'],
      help: 'The reason the reports give (default: none, read as other).',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage.');

  addClockSimOptions(parser.addCommand('clock-sim'));

  return parser;
}

/// `--talk`, `--talk-after`, `--talk-for`, `--talk-out` (both commands).
void _addTalkOptions(ArgParser command, {required String who}) => command
  ..addOption(
    'talk',
    valueHelp: 'file.wav',
    help:
        'Take the Talk floor and stream this 16 kHz mono 16-bit WAV\n'
        '(or raw .pcm) in real time, then let go.',
  )
  ..addOption(
    'talk-after',
    valueHelp: 'seconds',
    defaultsTo: '2',
    help: 'Delay from $who to --talk.',
  )
  ..addOption(
    'talk-for',
    valueHelp: 'seconds',
    help: 'Loop or cut the --talk audio to this length.',
  )
  ..addOption(
    'talk-out',
    valueHelp: 'dir',
    help:
        'Write every Talk stream received as\n'
        '<dir>/stream-<id>-<peerId>.wav.',
  );

void _printUsage(ArgParser parser, IOSink out) {
  out.writeln('LocalJam demo CLI — synchronized playback over LAN, with a');
  out.writeln('SIMULATED player (no audio output; sync telemetry is the');
  out.writeln('product).');
  out.writeln();
  out.writeln('Usage: localjam <command> [options]');
  out.writeln();
  out.writeln('Global options:');
  out.writeln(parser.usage);
  out.writeln();
  out.writeln('Commands:');
  out.writeln();
  out.writeln('  host <file...>   Serve media files as a session.');
  out.writeln(_indent(parser.commands['host']!.usage));
  out.writeln();
  out.writeln('  join <url>       Join a session as a guest.');
  out.writeln(_indent(parser.commands['join']!.usage));
  out.writeln();
  out.writeln(
    '  clock-sim        Simulate host/guest clock skew and Wi-Fi jitter',
  );
  out.writeln('                   against the clock-sync estimator.');
  out.writeln(_indent(parser.commands['clock-sim']!.usage));
  out.writeln();
  out.writeln('Example (two terminals):');
  out.writeln(r'  $ localjam host song.mp3 other.mp3');
  out.writeln(
    r'  $ localjam join "http://192.168.1.7:44100/join#v=1&token=..." '
    '--skew-ppm 5000',
  );
  out.writeln();
  out.writeln('Example (clock sync under phone-like conditions):');
  out.writeln(
    r'  $ localjam clock-sim --clock-skew-ppm 100 --jitter powersave '
    '--sleep-at 20',
  );
}

String _indent(String text) => text.split('\n').map((l) => '    $l').join('\n');

Future<void> main(List<String> argv) async {
  final parser = _buildParser();
  final ArgResults args;
  try {
    args = parser.parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('localjam: ${e.message}');
    stderr.writeln();
    _printUsage(parser, stderr);
    exit(64);
  }

  final command = args.command;
  if (args['help'] as bool || command == null) {
    _printUsage(parser, stdout);
    await stdout.flush();
    exit(
      command == null && !(args['help'] as bool) && argv.isNotEmpty ? 64 : 0,
    );
  }
  if (command['help'] as bool) {
    stdout.writeln(switch (command.name) {
      'host' => hostUsage,
      'join' => joinUsage,
      _ => clockSimUsage,
    });
    stdout.writeln(parser.commands[command.name]!.usage);
    await stdout.flush();
    exit(0);
  }

  final code = switch (command.name) {
    'host' => await runHostCommand(command),
    'join' => await runJoinCommand(command),
    'clock-sim' => runClockSimCommand(command, stdout, stderr),
    _ => 64, // Unreachable: the parser rejects unknown commands.
  };
  exit(code);
}
