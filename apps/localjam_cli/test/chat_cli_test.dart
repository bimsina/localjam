/// The CLI's room chat (PROTOCOL.md §6.7): the log line formats E2E scripts
/// grep for, paced `--say` sending, and the real `host --chat-stdin` /
/// `join --say` commands as processes.
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localjam_cli/localjam_cli.dart';
import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 20),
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
    addTearDown(cli.kill);
    return cli;
  }

  final Process process;
  final List<String> lines = [];

  void kill() => process.kill(ProcessSignal.sigkill);
}

void main() {
  group('log lines', () {
    test('a message, a removal, a re-credit, a refusal', () {
      expect(
        formatChatMessage(
          const ChatMessage(id: 12, from: 'p_3', name: 'Mia', text: 'hello'),
        ),
        'chat #12 Mia (p_3): hello',
      );
      expect(
        formatChatMessage(
          const ChatMessage(id: 1, from: 'host', text: 'two\nlines'),
        ),
        r'chat #1 Host (host): two\nlines',
      );
      expect(
        formatChatMessage(const ChatMessage(id: 2, from: 'p_9', text: 'x')),
        'chat #2 Someone (p_9): x',
      );
      expect(
        formatChatMessage(
          const ChatMessage(id: 3, kind: 'voice', from: 'p_1', name: 'A'),
        ),
        'chat #3 A (p_1) [voice]: ',
      );
      expect(
        formatChatBacklog(
          const ChatBacklog(
            messages: [
              ChatMessage(id: 4, from: 'host', text: 'first'),
              ChatMessage(id: 7, from: 'p_2', name: 'Mia', text: 'second'),
            ],
          ),
        ),
        [
          'chat backlog: 2 message(s)',
          '  chat #4 Host (host): first',
          '  chat #7 Mia (p_2): second',
        ],
      );
      expect(formatChatBacklog(const ChatBacklog()), isEmpty);
      expect(formatChatBacklog(null), isEmpty);
      expect(formatChatRemoved([12, 13]), 'chat removed #12 #13');
      expect(formatChatRecredit(['p_3'], 'p_7'), 'chat recredit p_3 -> p_7');
      expect(
        formatChatNotSent(
          const ErrorMessage(code: ErrorCode.busy, nonce: 'n1'),
        ),
        '! chat not sent (busy) nonce=n1',
      );
      expect(
        formatChatEvent(const JamChatEvent.removed([4])),
        'chat removed #4',
      );
    });
  });

  test('sayPaced: in order, paced, skipping what is empty', () async {
    final sent = <(String, DateTime)>[];
    await sayPaced(
      ['one', '   ', 'two', 'three'],
      (t) => sent.add((t, DateTime.now())),
      interval: const Duration(milliseconds: 60),
    );
    expect(sent.map((s) => s.$1), ['one', 'two', 'three']);
    for (var i = 1; i < sent.length; i++) {
      expect(
        sent[i].$2.difference(sent[i - 1].$2),
        greaterThanOrEqualTo(const Duration(milliseconds: 50)),
      );
    }
    final stopped = <String>[];
    await sayPaced(['a', 'b'], stopped.add, stopped: () => stopped.isNotEmpty);
    expect(stopped, ['a']);
  });

  test('--say pacing stays under the host\'s chat rate: every line posted, '
      'in order, none refused', () async {
    final host = JamHostServer(sessionName: 'cli-chat');
    await host.start();
    addTearDown(host.close);
    final guest = await JamGuestClient.connect(
      host.joinUriFor(InternetAddress.loopbackIPv4),
      clientName: 'bot',
    );
    addTearDown(guest.close);
    final refused = <ErrorMessage>[];
    guest.errors.listen(refused.add);
    final lines = [for (var i = 0; i < 7; i++) 'line $i'];
    await sayPaced(lines, (t) => sendChatLine(guest, t));
    await _waitFor(() => host.chatMessages.length == 7, reason: '7 posts');
    expect(host.chatMessages.map((m) => m.text), lines);
    expect(refused, isEmpty);
    expect(sendChatLine(guest, ' \t '), isFalse);
  });

  test('host --chat-stdin posts every line; join --say sends in order; '
      'both log the stable lines', () async {
    final dir = await Directory.systemTemp.createTemp('localjam_cli_chat');
    addTearDown(() => dir.delete(recursive: true));
    final media = File('${dir.path}/tone.wav')
      ..writeAsBytesSync(List<int>.generate(4096, (i) => i & 0xff));

    final host = await _Cli.start([
      'host',
      '--chat-stdin',
      '--say',
      'welcome, all',
      media.path,
    ]);
    await _waitFor(
      () => host.lines.any((l) => l.startsWith('localjam://')),
      reason: 'the host to print its join link',
    );
    final join = host.lines.firstWhere((l) => l.startsWith('localjam://'));
    await _waitFor(
      () => host.lines.contains('chat #1 Host (host): welcome, all'),
      reason: 'the host\'s --say',
    );
    host.process.stdin.write('from stdin\nsecond line\n');
    await host.process.stdin.flush();
    await _waitFor(
      () => host.lines.contains('chat #3 Host (host): second line'),
      reason: 'the stdin lines',
    );
    expect(host.lines, contains('chat #2 Host (host): from stdin'));

    final guest = await _Cli.start([
      'join',
      '--name',
      'Bot',
      '--say',
      'hi',
      '--say',
      'bye',
      join,
    ]);
    await _waitFor(
      () => guest.lines.any((l) => l.startsWith('chat #5 Bot (')),
      reason: 'the guest\'s second --say',
    );
    // A late joiner prints the welcome's backlog, oldest first.
    expect(
      guest.lines,
      containsAllInOrder([
        'chat backlog: 3 message(s)',
        '  chat #1 Host (host): welcome, all',
        '  chat #2 Host (host): from stdin',
        '  chat #3 Host (host): second line',
      ]),
    );
    final hostChat = host.lines.where((l) => l.startsWith('chat #')).toList();
    expect(hostChat[3], matches(RegExp(r'^chat #4 Bot \(p_\d+\): hi$')));
    expect(hostChat[4], matches(RegExp(r'^chat #5 Bot \(p_\d+\): bye$')));
    expect(guest.lines.where((l) => l.startsWith('! chat not sent')), isEmpty);
  });
}
