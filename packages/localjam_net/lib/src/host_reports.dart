// Reports (PROTOCOL.md §6.10, protocol 1.5) and the per-device peerId
// history behind `formerPeerIds` (§3.2).
part of 'host_server.dart';

/// One report a guest made to the host (§6.10). Never broadcast: only the
/// host sees it.
class JamHostReport {
  const JamHostReport({
    required this.id,
    required this.atMs,
    required this.reporterPeerId,
    required this.reporterName,
    required this.targetPeerId,
    required this.targetName,
    required this.message,
    required this.chatId,
    required this.reason,
  });

  /// Per session, from 1.
  final int id;

  /// The host's wall clock when it was made (or last re-made: a device
  /// reporting the same target again updates its report).
  final int atMs;

  final String reporterPeerId;
  final String reporterName;

  /// The current peerId of the person reported — a message's author as
  /// re-credited (§6.7), or the person named — or null when unknown (a
  /// message the host no longer held).
  final String? targetPeerId;

  /// Their name as the host knew it then ('' when unknown).
  final String targetName;

  /// The message as the host held it when it was reported; null for a
  /// person, or a message no longer held. Kept after the message is
  /// removed.
  final ChatMessage? message;

  /// The reported message's id, even when it was no longer held; null for
  /// a person.
  final int? chatId;

  final JamReportReason reason;

  JamHostReport _with({required int atMs, required JamReportReason reason}) =>
      JamHostReport(
        id: id,
        atMs: atMs,
        reporterPeerId: reporterPeerId,
        reporterName: reporterName,
        targetPeerId: targetPeerId,
        targetName: targetName,
        message: message,
        chatId: chatId,
        reason: reason,
      );

  @override
  String toString() =>
      'JamHostReport(#$id ${reason.wire} by $reporterPeerId on '
      '${chatId != null ? 'message $chatId' : targetPeerId})';
}

/// A held report and what dedups it.
class _HeldReport {
  _HeldReport(this.report, {required this.reporter, required this.target});

  JamHostReport report;

  /// The reporter's device key (`JamHostServer._chatDeviceKey`).
  final String reporter;

  /// What was reported: `m:<chatId>`, or `p:` and the person's device
  /// (else peerId).
  final String target;
}

extension _ReportsHost on JamHostServer {
  /// How many devices' peerId histories, and how many peers' names, the
  /// host remembers (§3.2, §6.10): the least recently seen are forgotten.
  static const int maxRememberedDevices = 1024;
  static const int maxRememberedPeers = 4096;

  /// A `clientId` longer than this is not remembered at all (§9.1): real
  /// ids are short random strings, and 4,096 remembered peers must not
  /// mean 4,096 copies of a pre-hello-sized id.
  static const int maxRememberedDeviceIdLength = 256;

  /// Records that [peerId] joined as [name] from [device] (null for none),
  /// and returns the peerIds the same device held before it this session,
  /// oldest first, at most [PeerInfo.maxFormerPeerIds] (§3.2).
  List<String> _rememberJoin(String peerId, String name, String? device) {
    if (device != null && device.length > maxRememberedDeviceIdLength) {
      device = null;
    }
    _peerNames.remove(peerId);
    // The name as a message would carry it (§6.7): capped, so the memory
    // stays bounded however long a hello's `clientName` was.
    _peerNames[peerId] = (name: ChatText.normalizeName(name), device: device);
    while (_peerNames.length > maxRememberedPeers) {
      _peerNames.remove(_peerNames.keys.first);
    }
    if (device == null) return const [];
    final history = _devicePeerIds.remove(device) ?? <String>[];
    _devicePeerIds[device] = history; // Most recently seen device last.
    while (_devicePeerIds.length > maxRememberedDevices) {
      _devicePeerIds.remove(_devicePeerIds.keys.first);
    }
    final former = [
      for (final id in history)
        if (id != peerId) id,
    ];
    history
      ..remove(peerId)
      ..add(peerId);
    while (history.length > PeerInfo.maxFormerPeerIds + 1) {
      history.removeAt(0);
    }
    return List.unmodifiable(
      former.length > PeerInfo.maxFormerPeerIds
          ? former.sublist(former.length - PeerInfo.maxFormerPeerIds)
          : former,
    );
  }

  /// Whether this host assigned [peerId] this session (§6.10).
  bool _assignedPeerId(String peerId) {
    if (!peerId.startsWith('p_')) return false;
    final n = int.tryParse(peerId.substring(2));
    return n != null && n >= 1 && n <= _peerCounter && 'p_$n' == peerId;
  }

  /// The peerId [peerId]'s device holds now, when it is joined under
  /// another (§5.6 re-credit), else [peerId].
  String _currentPeerIdOf(String peerId) {
    final device = _peerNames[peerId]?.device;
    if (device == null) return peerId;
    return _joinedPeerOf(device) ?? peerId;
  }

  void _denyReport(_GuestConn conn, String? nonce) {
    _sendTo(
      conn,
      ErrorMessage(
        code: ErrorCode.notAllowed,
        message: 'not allowed: ${RequestAction.report.wire}',
        nonce: nonce,
      ),
    );
    _emit(
      JamHostEvent._(
        JamHostEventKind.requestDenied,
        peerId: conn.peerId,
        deniedAction: RequestAction.report,
      ),
    );
  }

  /// One guest `report` (§6.10), already within the request rate. No
  /// capability is needed. `not_allowed`: a host that takes no reports, no
  /// target, the host or the reporter itself as the target, a peerId never
  /// assigned; `busy` over the report rate; otherwise recorded (once per
  /// device and target, the newest reason winning) and acknowledged to the
  /// reporter alone.
  void _onReport(_GuestConn conn, RequestMessage request, String? nonce) {
    final reporter = conn.peerId!;
    final reporterDevice = conn.device;
    if (!takeReports) {
      _denyReport(conn, nonce);
      return;
    }
    final chatId = request.chatId;
    final named = request.targetPeerId;
    String? targetPeerId;
    String targetName = '';
    ChatMessage? snapshot;
    final String targetKey;
    if (chatId != null) {
      // §6.10: with both, chatId wins. An id never posted names nothing.
      if (chatId < 1 || chatId >= _chatNextId) {
        _denyReport(conn, nonce);
        return;
      }
      final held = _heldChat(chatId)?.message;
      if (held != null) {
        if (held.from == JamPermissions.hostPeerId || held.from == reporter) {
          _denyReport(conn, nonce);
          return;
        }
        snapshot = held;
        targetPeerId = held.from;
        targetName = held.name;
      }
      targetKey = 'm:$chatId';
    } else if (named != null) {
      final ownDevice =
          reporterDevice != null && _peerNames[named]?.device == reporterDevice;
      if (named == JamPermissions.hostPeerId ||
          named == reporter ||
          ownDevice ||
          !_assignedPeerId(named)) {
        _denyReport(conn, nonce);
        return;
      }
      targetPeerId = _currentPeerIdOf(named);
      targetName =
          _peers[targetPeerId]?.info?.clientName ??
          _peerNames[named]?.name ??
          '';
      final device = _peerNames[named]?.device;
      targetKey = device != null ? 'p:c:$device' : 'p:p:$named';
    } else {
      _denyReport(conn, nonce);
      return;
    }
    final reporterKey = JamHostServer._chatDeviceKey(conn);
    if (reportsPerSecond > 0 &&
        !_deviceBucket(
          _reportRates,
          reporterKey,
          reportsPerSecond,
          reportBurst,
        ).take()) {
      _sendTo(
        conn,
        ErrorMessage(
          code: ErrorCode.busy,
          message: 'reporting too often: try again in a moment',
          nonce: nonce,
        ),
      );
      return;
    }
    final reason = request.reportReason ?? JamReportReason.other;
    final atMs = _wallClockMs();
    _HeldReport? same;
    for (final held in _reports) {
      if (held.reporter == reporterKey && held.target == targetKey) {
        same = held;
        break;
      }
    }
    final JamHostReport report;
    if (same != null) {
      report = same.report = same.report._with(atMs: atMs, reason: reason);
    } else {
      report = JamHostReport(
        id: ++_reportLastId,
        atMs: atMs,
        reporterPeerId: reporter,
        reporterName: conn.info?.clientName ?? '',
        targetPeerId: targetPeerId,
        targetName: targetName,
        message: snapshot,
        chatId: chatId,
        reason: reason,
      );
      _reports.add(
        _HeldReport(report, reporter: reporterKey, target: targetKey),
      );
      while (_reports.length > max(1, maxReports)) {
        _reports.removeAt(0); // §6.10: the newest are kept.
      }
    }
    if (!_reportsOut.isClosed) _reportsOut.add(report);
    if (nonce != null) _sendTo(conn, ReportReceivedMessage(nonce: nonce));
  }

  void _reportsClear() {
    _reports.clear();
    _reportRates.clear();
  }
}
