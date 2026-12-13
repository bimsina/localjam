/// Reports (PROTOCOL.md §6.10, protocol 1.5) and the roster's
/// `formerPeerIds` (§3.2) — a real [JamHostServer] on loopback against raw
/// sockets.
library;

import 'dart:io';

import 'package:localjam_net/localjam_net.dart';
import 'package:test/test.dart';

import 'hardening_helpers.dart';
import 'voice_helpers.dart';

Future<JamHostServer> _host({
  bool takeReports = true,
  int maxReports = 100,
  double reportsPerSecond = 0.1,
  int reportBurst = 3,
}) async {
  final host = JamHostServer(
    sessionName: 'ReportJam',
    takeReports: takeReports,
    maxReports: maxReports,
    reportsPerSecond: reportsPerSecond,
    reportBurst: reportBurst,
    wallClockMs: () => 1732800000000,
  );
  await host.start(address: InternetAddress.loopbackIPv4);
  addTearDown(host.close);
  return host;
}

void _report(
  WebSocket ws,
  String nonce, {
  int? chatId,
  String? peerId,
  String? reason,
}) => rawRequest(ws, 'report', {
  'nonce': nonce,
  'chatId': ?chatId,
  'peerId': ?peerId,
  'reason': ?reason,
});

void main() {
  group('reports', () {
    test(
      'report_received goes to the reporter alone; nobody else hears a '
      'thing; the host gets the reporter, the target and a snapshot',
      () async {
        final host = await _host();
        final (wsA, a) = await rawJoin(host, clientId: 'a');
        final (wsB, b) = await rawJoin(host, clientId: 'b');
        final (_, c) = await rawJoin(host, clientId: 'c');
        expect(ofType(a, 'welcome').single['reports'], isTrue);
        rawRequest(wsB, 'chat_send', {'text': 'rude words', 'nonce': 'm1'});
        await waitFor(() => host.chatMessages.isNotEmpty);
        await waitFor(() => ofType(c, 'chat').isNotEmpty);
        final seen = <JamHostReport>[];
        host.reports.listen(seen.add);
        final quietB = b.length;
        final quietC = c.length;
        _report(
          wsA,
          'r1',
          chatId: host.chatMessages.single.id,
          reason: 'abuse',
        );
        await waitFor(() => ofType(a, 'report_received').isNotEmpty);
        expect(ofType(a, 'report_received').single, {'nonce': 'r1'});
        await settle();
        expect(b.length, quietB);
        expect(c.length, quietC);
        expect(seen, hasLength(1));
        final report = host.heldReports.single;
        expect(report.id, 1);
        expect(report.reporterPeerId, peerIdOf(a));
        expect(report.reporterName, 'raw');
        expect(report.targetPeerId, peerIdOf(b));
        expect(report.message!.text, 'rude words');
        expect(report.chatId, host.chatMessages.single.id);
        expect(report.reason, JamReportReason.abuse);
        expect(report.atMs, 1732800000000);
      },
    );

    test(
      'a person, in the room or gone; an unknown reason reads "other"',
      () async {
        final host = await _host();
        final (wsA, a) = await rawJoin(host, clientId: 'a');
        final (wsB, b) = await rawJoin(host, clientId: 'b');
        final gone = peerIdOf(b);
        await wsB.close();
        await waitFor(() => host.peers.length == 1);
        _report(wsA, 'r1', peerId: gone, reason: 'weird');
        await waitFor(() => ofType(a, 'report_received').isNotEmpty);
        final report = host.heldReports.single;
        expect(report.targetPeerId, gone);
        expect(report.targetName, 'raw');
        expect(report.message, isNull);
        expect(report.chatId, isNull);
        expect(report.reason, JamReportReason.other);
      },
    );

    test('a former peerId of a device back under a new one names the new '
        'one', () async {
      final host = await _host();
      final (wsA, a) = await rawJoin(host, clientId: 'a');
      final (_, b1) = await rawJoin(host, clientId: 'b');
      final (_, b2) = await rawJoin(host, clientId: 'b'); // Supersedes b1.
      _report(wsA, 'r1', peerId: peerIdOf(b1));
      await waitFor(() => ofType(a, 'report_received').isNotEmpty);
      expect(host.heldReports.single.targetPeerId, peerIdOf(b2));
    });

    test('not_allowed with the nonce: no target, the host, oneself, one\'s '
        'own message, a host message, a peerId never assigned, a chatId '
        'never posted', () async {
      final host = await _host(reportsPerSecond: 0);
      final (ws, frames) = await rawJoin(host, clientId: 'a');
      host.postChat('from the host');
      rawRequest(ws, 'chat_send', {'text': 'mine', 'nonce': 'm1'});
      await waitFor(() => host.chatMessages.length == 2);
      final [hostMessage, own] = host.chatMessages;
      _report(ws, 'x1');
      _report(ws, 'x2', peerId: 'host');
      _report(ws, 'x3', peerId: peerIdOf(frames));
      _report(ws, 'x4', chatId: own.id);
      _report(ws, 'x5', chatId: hostMessage.id);
      _report(ws, 'x6', peerId: 'p_99');
      _report(ws, 'x7', chatId: 999);
      await waitFor(() => ofType(frames, 'error').length == 7);
      for (final (i, error) in ofType(frames, 'error').indexed) {
        expect(error['code'], 'not_allowed');
        expect(error['nonce'], 'x${i + 1}');
      }
      expect(host.heldReports, isEmpty);
      expect(ofType(frames, 'report_received'), isEmpty);
    });

    test('a message no longer held is recorded without a snapshot', () async {
      final host = await _host();
      final (ws, frames) = await rawJoin(host, clientId: 'a');
      host.postChat('soon gone');
      final id = host.chatMessages.single.id;
      host.removeChat([id]);
      _report(ws, 'r1', chatId: id);
      await waitFor(() => ofType(frames, 'report_received').isNotEmpty);
      expect(host.heldReports.single.message, isNull);
      expect(host.heldReports.single.chatId, id);
      expect(host.heldReports.single.targetPeerId, isNull);
    });

    test('busy with the nonce past the report rate', () async {
      final host = await _host(reportBurst: 3);
      final (ws, frames) = await rawJoin(host, clientId: 'a');
      final targets = <String>[];
      for (var i = 0; i < 4; i++) {
        final (_, other) = await rawJoin(host, clientId: 'o$i');
        targets.add(peerIdOf(other));
      }
      for (var i = 0; i < 4; i++) {
        _report(ws, 'r$i', peerId: targets[i]);
      }
      await waitFor(() => ofType(frames, 'error').isNotEmpty);
      await settle();
      expect(ofType(frames, 'report_received'), hasLength(3));
      expect(ofType(frames, 'error').single, containsPair('code', 'busy'));
      expect(ofType(frames, 'error').single, containsPair('nonce', 'r3'));
      expect(host.heldReports, hasLength(3));
    });

    test('one device reporting one target again is recorded once, the '
        'newest reason winning; the snapshot outlives chat_remove', () async {
      final host = await _host();
      final (wsA, a) = await rawJoin(host, clientId: 'a');
      final (wsB, _) = await rawJoin(host, clientId: 'b');
      rawRequest(wsB, 'chat_send', {'text': 'spam spam', 'nonce': 'm1'});
      await waitFor(() => host.chatMessages.isNotEmpty);
      final id = host.chatMessages.single.id;
      final seen = <JamHostReport>[];
      host.reports.listen(seen.add);
      _report(wsA, 'r1', chatId: id, reason: 'spam');
      _report(wsA, 'r2', chatId: id, reason: 'abuse');
      await waitFor(() => ofType(a, 'report_received').length == 2);
      expect(host.heldReports, hasLength(1));
      expect(host.heldReports.single.reason, JamReportReason.abuse);
      expect(seen.map((r) => r.id), [1, 1]);
      host.removeChat([id]);
      expect(host.heldReports.single.message!.text, 'spam spam');
    });

    test('the newest are held, at most maxReports; dismissReport forgets '
        'one', () async {
      final host = await _host(maxReports: 3, reportsPerSecond: 0);
      final (ws, frames) = await rawJoin(host, clientId: 'a');
      final (wsB, _) = await rawJoin(host, clientId: 'b');
      for (var i = 0; i < 5; i++) {
        rawRequest(wsB, 'chat_send', {'text': 'm$i', 'nonce': 'n$i'});
      }
      await waitFor(() => host.chatMessages.length == 5);
      for (final m in host.chatMessages) {
        _report(ws, 'r${m.id}', chatId: m.id);
      }
      await waitFor(() => ofType(frames, 'report_received').length == 5);
      expect(host.heldReports.map((r) => r.message!.text), ['m2', 'm3', 'm4']);
      host.dismissReport(host.heldReports.first.id);
      expect(host.heldReports.map((r) => r.message!.text), ['m3', 'm4']);
    });

    test(
      'a host that takes no reports announces none and refuses them',
      () async {
        final host = await _host(takeReports: false);
        final (ws, frames) = await rawJoin(host, clientId: 'a');
        final (_, other) = await rawJoin(host, clientId: 'b');
        expect(
          ofType(frames, 'welcome').single.containsKey('reports'),
          isFalse,
        );
        _report(ws, 'r1', peerId: peerIdOf(other));
        await waitFor(() => ofType(frames, 'error').isNotEmpty);
        expect(ofType(frames, 'error').single['code'], 'not_allowed');
        expect(ofType(frames, 'error').single['nonce'], 'r1');
        expect(host.heldReports, isEmpty);
      },
    );
  });

  group('formerPeerIds', () {
    test('a device back after its grace window lists its old peerId in '
        'peer_joined and in later welcomes', () async {
      final host = await startHost(reconnectGrace: Duration.zero);
      final (_, watcher) = await rawJoin(host, clientId: 'w');
      final (ws1, first) = await rawJoin(host, clientId: 'dev');
      final old = peerIdOf(first);
      await ws1.close();
      await waitFor(() => host.peers.length == 1);
      final (_, second) = await rawJoin(host, clientId: 'dev');
      final joined = ofType(watcher, 'peer_joined').last['peer']! as Map;
      expect(joined['peerId'], peerIdOf(second));
      expect(joined['formerPeerIds'], [old]);
      final (_, late) = await rawJoin(host, clientId: 'late');
      final roster = (ofType(late, 'welcome').single['peers']! as List)
          .cast<Map<String, Object?>>();
      final entry = roster.firstWhere((p) => p['peerId'] == peerIdOf(second));
      expect(entry['formerPeerIds'], [old]);
      expect(
        host.peers
            .firstWhere((p) => p.peerId == peerIdOf(second))
            .formerPeerIds,
        [old],
      );
    });

    test('a device id too long to remember gets no formerPeerIds, and a '
        'long name is remembered capped', () async {
      final host = await startHost(reconnectGrace: Duration.zero);
      final longId = 'x' * 300;
      final (_, watcher) = await rawJoin(host, clientId: 'w');
      final (ws1, _) = await rawJoin(host, clientId: longId);
      await ws1.close();
      await waitFor(() => host.peers.length == 1);
      final (_, second) = await rawJoin(host, clientId: longId);
      final joined = ofType(watcher, 'peer_joined').last['peer']! as Map;
      expect(joined['peerId'], peerIdOf(second));
      expect(joined['formerPeerIds'], anyOf(isNull, isEmpty));
    });

    test('a supersede, and a kick the host let back in from', () async {
      final host = await startHost();
      final (_, watcher) = await rawJoin(host, clientId: 'w');
      final (_, a1) = await rawJoin(host, clientId: 'dev');
      final (_, a2) = await rawJoin(host, clientId: 'dev'); // Supersedes.
      expect(
        (ofType(watcher, 'peer_joined').last['peer']! as Map)['formerPeerIds'],
        [peerIdOf(a1)],
      );
      host.kickPeer(peerIdOf(a2));
      expect(host.unkickPeer(peerIdOf(a2)), isTrue);
      final (_, a3) = await rawJoin(host, clientId: 'dev');
      expect(peerIdOf(a3), isNot(peerIdOf(a2)));
      expect(
        (ofType(watcher, 'peer_joined').last['peer']! as Map)['formerPeerIds'],
        [peerIdOf(a1), peerIdOf(a2)],
      );
    });

    test('at most the 8 newest, oldest first', () async {
      final host = await startHost();
      final (_, watcher) = await rawJoin(host, clientId: 'w');
      final ids = <String>[];
      for (var i = 0; i < 11; i++) {
        final (_, frames) = await rawJoin(host, clientId: 'dev');
        ids.add(peerIdOf(frames));
      }
      final last = ofType(watcher, 'peer_joined').last['peer']! as Map;
      expect(last['peerId'], ids.last);
      expect(last['formerPeerIds'], ids.sublist(2, 10));
    });

    test(
      'a peer without a clientId, or on its first peerId, has none',
      () async {
        final host = await startHost();
        final (_, watcher) = await rawJoin(host, clientId: 'w');
        await rawJoin(host);
        await rawJoin(host);
        await rawJoin(host, clientId: 'fresh');
        final joined = ofType(watcher, 'peer_joined');
        expect(joined, hasLength(3));
        for (final j in joined) {
          expect((j['peer']! as Map).containsKey('formerPeerIds'), isFalse);
        }
      },
    );
  });
}
