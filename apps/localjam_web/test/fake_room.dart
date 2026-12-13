/// A scriptable [ListenerRoom] for widget tests: every field is mutable,
/// [changed] notifies, and every action is recorded in [calls]. Plus a
/// faked browser for the one-listening-tab agreement ([FakeBrowser]).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:localjam_web/src/room.dart';
import 'package:localjam_web/src/tab_claim.dart';

MediaItem track(
  String id, {
  String? title,
  String? artist,
  int durationUs = 180000000,
}) => MediaItem(
  mediaId: id,
  kind: MediaKind.audio,
  name: '$id.mp3',
  mime: 'audio/mpeg',
  sizeBytes: 1000,
  durationUs: durationUs,
  sha256: 'a' * 64,
  title: title,
  artist: artist,
);

const JamPrefetchState readyState = JamPrefetchState(
  phase: JamPrefetchPhase.ready,
  progress: 1,
  path: 'memory:x',
);

class FakeRoom extends ChangeNotifier implements ListenerRoom {
  FakeRoom({
    this.jamName = 'Road Trip',
    List<MediaItem>? queue,
    PlaybackSnapshot? snapshot,
    Map<String, JamPrefetchState>? prefetch,
    this.canControl = false,
  }) : queue = queue ?? [track('m_a', title: 'Night Drive', artist: 'Kai')],
       snapshot =
           snapshot ??
           const PlaybackSnapshot(
             rev: 3,
             status: PlaybackStatus.playing,
             mediaId: 'm_a',
             anchor: PlaybackAnchor(hostTimeUs: 0, positionUs: 0),
           ),
       prefetch = prefetch ?? {'m_a': readyState};

  final List<String> calls = [];

  @override
  String jamName;
  @override
  String selfPeerId = 'p_me';
  @override
  String myName = 'Neon Walrus';
  @override
  PeerInfo? hostPeer = const PeerInfo(
    peerId: 'host',
    clientName: 'Silky Puffin',
    clientKind: 'flutter',
  );
  @override
  List<PeerInfo> peers = const [
    PeerInfo(peerId: 'p_2', clientName: 'Mia', clientKind: 'flutter'),
  ];
  @override
  PlaybackSnapshot snapshot;
  @override
  List<MediaItem> queue;
  @override
  Map<String, JamPrefetchState> prefetch;
  @override
  JamConnectionState connection = JamConnectionState.connected;
  @override
  bool hostAway = false;
  @override
  bool clockSynced = true;
  @override
  bool canControl;
  @override
  JamOutputSuspension? outputSuspension;
  @override
  JamSessionEndReason? endReason;
  @override
  RejectReason? rejectReason;
  @override
  int nudgeUs = 0;
  @override
  bool muted = false;
  @override
  int? durationUs = 180000000;

  void changed() => notifyListeners();

  @override
  Future<void> setNudgeUs(int offsetUs, {bool persist = true}) async {
    calls.add('nudge $offsetUs${persist ? '' : ' (live)'}');
    nudgeUs = offsetUs;
    notifyListeners();
  }

  @override
  Future<void> setMuted(bool muted) async {
    calls.add('muted $muted');
    this.muted = muted;
    notifyListeners();
  }

  @override
  int? positionUsNow() => 42000000;

  @override
  Future<Uint8List?> artworkFor(MediaItem item) async => null;

  @override
  String? addedByLabel(MediaItem item) => null;

  @override
  Future<void> play() async => calls.add('play');

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> next() async => calls.add('next');

  @override
  Future<void> previous() async => calls.add('previous');

  @override
  Future<void> select(String mediaId) async => calls.add('select $mediaId');

  @override
  Future<void> resumeAudio() async => calls.add('resume');

  @override
  bool retryFetch(String mediaId) {
    calls.add('retry $mediaId');
    return true;
  }

  @override
  Future<void> leave() async => calls.add('leave');

  // --- Chat ---------------------------------------------------------------

  /// What the page shows; set it and call [changed].
  @override
  JamChatState chat = const JamChatState(supported: true);

  /// Roles by peer id (the host is always [JamRole.host]).
  Map<String, JamRole> roles = {};

  /// The host's `send_voice` for this guest (the room's switch, or this
  /// guest's override); set it and call [changed].
  bool sendVoice = true;

  @override
  bool get voiceMessagesAllowed =>
      guestMaySendVoice(chat, sendVoice: sendVoice);

  /// Whether [sendChat] adds an entry (false: the engine refused it).
  bool acceptChats = true;

  /// The last [setChatVisible] value, and every call to it.
  bool? chatVisible;
  final List<bool> visibility = [];

  /// Whether this page may remove anyone's messages (a co-host), not just its own.
  bool removeAny = false;

  int _nonce = 0;

  @override
  JamRole roleOf(String peerId) => peerId == JamPermissions.hostPeerId
      ? JamRole.host
      : roles[peerId] ?? JamRole.guest;

  @override
  bool sendChat(String text) {
    calls.add('chat ${jsonText(text)}');
    if (!acceptChats || !chat.canSend) return false;
    final normalized = ChatText.normalize(text);
    if (normalized.isEmpty) return false;
    final key = 'n:${_nonce++}';
    chat = withEntries(chat, [
      ...chat.entries,
      JamChatEntry(
        key: key,
        from: selfPeerId,
        name: myName,
        at: DateTime(2026, 11, 28, 21, 41),
        text: normalized,
        delivery: JamChatDelivery.sending,
        mine: true,
      ),
    ]);
    notifyListeners();
    return true;
  }

  @override
  bool retryChat(String key) {
    calls.add('retry chat $key');
    return true;
  }

  @override
  void discardChat(String key) => calls.add('discard chat $key');

  @override
  bool canRemoveChat(JamChatEntry entry) =>
      entry.delivery == JamChatDelivery.sent && (entry.mine || removeAny);

  @override
  Future<void> removeChat(JamChatEntry entry) async =>
      calls.add('remove chat ${entry.id}');

  @override
  void setChatVisible(bool visible) {
    if (chatVisible == visible) return;
    chatVisible = visible;
    visibility.add(visible);
    if (visible && chat.unread > 0) {
      chat = withEntries(chat, chat.entries, unread: 0);
      notifyListeners();
    }
  }

  // --- Voice, Talk, report and block (protocol 1.5) ----------------------

  /// The clip playing; [playVoice] and [stopVoice] script it, and a test
  /// may set any phase.
  @override
  final ValueNotifier<JamVoicePlayback> voicePlayback = ValueNotifier(
    JamVoicePlayback.idle,
  );

  /// Who has the floor; set its value (the room notifies, as the engine's
  /// does).
  @override
  late final ValueNotifier<JamTalkState> talk = ValueNotifier(
    JamTalkState.unsupported,
  )..addListener(notifyListeners);

  @override
  late final ValueNotifier<List<JamBlockedPerson>> blockedPeople =
      ValueNotifier<List<JamBlockedPerson>>(const [])
        ..addListener(notifyListeners);

  /// What [playVoice] moves to: playing (the default), or loading.
  JamVoicePlaybackPhase playTo = JamVoicePlaybackPhase.playing;

  @override
  Future<void> playVoice(JamChatEntry entry) async {
    calls.add('play voice ${entry.key}');
    voicePlayback.value = JamVoicePlayback(
      key: entry.key,
      phase: playTo,
      durationUs: entry.media?.durationUs ?? 0,
    );
  }

  @override
  Future<void> stopVoice() async {
    calls.add('stop voice');
    voicePlayback.value = JamVoicePlayback.idle;
  }

  /// Whether this page may block at all (false: a host engine).
  bool blockingAllowed = true;

  @override
  bool canBlock(String peerId) =>
      blockingAllowed &&
      peerId != JamPermissions.hostPeerId &&
      peerId != selfPeerId &&
      !isBlocked(peerId);

  @override
  bool isBlocked(String peerId) =>
      blockedPeople.value.any((p) => p.peerId == peerId);

  /// As the engine: their entries leave the chat (and its unread count),
  /// and a clip of theirs stops.
  @override
  void blockPeer(String peerId) {
    calls.add('block $peerId');
    final name = [
      for (final p in peers)
        if (p.peerId == peerId) p.clientName,
    ].firstOrNull;
    final hidden = [
      for (final e in chat.entries)
        if (e.from == peerId) e.key,
    ];
    if (hidden.contains(voicePlayback.value.key)) {
      voicePlayback.value = JamVoicePlayback.idle;
    }
    chat = withEntries(chat, [
      for (final e in chat.entries)
        if (e.from != peerId) e,
    ], unread: 0);
    blockedPeople.value = [
      ...blockedPeople.value,
      JamBlockedPerson(peerId: peerId, name: name ?? ''),
    ];
  }

  @override
  void unblockPeer(String peerId) {
    calls.add('unblock $peerId');
    blockedPeople.value = [
      for (final p in blockedPeople.value)
        if (p.peerId != peerId) p,
    ];
  }

  @override
  bool reportsSupported = true;

  /// What the next report answers.
  JamReportResult reportResult = JamReportResult.sent;

  @override
  bool canReport(String peerId) =>
      reportsSupported &&
      peerId != JamPermissions.hostPeerId &&
      peerId != selfPeerId;

  @override
  Future<JamReportResult> reportMessage(
    JamChatEntry entry,
    JamReportReason reason,
  ) async {
    calls.add('report message ${entry.id} ${reason.name}');
    return reportResult;
  }

  @override
  Future<JamReportResult> reportPeer(
    String peerId,
    JamReportReason reason,
  ) async {
    calls.add('report person $peerId ${reason.name}');
    return reportResult;
  }
}

/// [chat] with [entries] (and [unread]), its voice fields kept.
JamChatState withEntries(
  JamChatState chat,
  List<JamChatEntry> entries, {
  int? unread,
}) => JamChatState(
  supported: chat.supported,
  entries: entries,
  unread: unread ?? chat.unread,
  sendBlock: chat.sendBlock,
  voiceSupported: chat.voiceSupported,
  canPlayVoice: chat.canPlayVoice,
  voiceBlock: chat.voiceBlock,
);

/// A chat whose host takes voice messages (and that this page can play,
/// unless [canPlay] is false).
JamChatState voiceChat(
  List<JamChatEntry> entries, {
  int unread = 0,
  bool canPlay = true,
  JamChatSendBlock sendBlock = JamChatSendBlock.none,
}) => JamChatState(
  supported: true,
  entries: entries,
  unread: unread,
  sendBlock: sendBlock,
  voiceSupported: true,
  canPlayVoice: canPlay,
  // A browser plays voice messages but cannot record them.
  voiceBlock: JamVoiceBlock.cannotRecord,
);

/// A sent voice message from someone else, [seconds] long (or no longer
/// held by the host, [unavailable]).
JamChatEntry voiceMessage(
  int id, {
  double seconds = 12,
  String from = 'p_2',
  String name = 'Mia',
  DateTime? at,
  bool mine = false,
  bool unavailable = false,
}) => JamChatEntry(
  key: mine ? 'n:sent$id' : 'm:$id',
  id: id,
  kind: ChatMessage.voiceKind,
  from: from,
  name: name,
  at: at ?? DateTime(2026, 11, 28, 21, 41),
  text: ChatText.voiceFallback((seconds * 1000000).round()),
  delivery: JamChatDelivery.sent,
  mine: mine,
  media: JamChatMedia(
    id: 'cm_0123456789ab',
    sizeBytes: 48000,
    durationUs: (seconds * 1000000).round(),
    unavailable: unavailable,
  ),
);

/// A talker on the floor.
JamTalker talker(
  String peerId,
  String name, {
  int streamId = 1,
  bool blocked = false,
}) =>
    JamTalker(peerId: peerId, name: name, streamId: streamId, blocked: blocked);

/// The floor as this page hears it.
JamTalkState floor(List<JamTalker> talkers) =>
    JamTalkState(supported: true, canHear: true, talkers: talkers);

/// [text] with its line breaks visible, for [FakeRoom.calls].
String jsonText(String text) => text.replaceAll('\n', r'\n');

/// A sent message from someone else (or, with [mine], from this page).
JamChatEntry message(
  int id,
  String text, {
  String from = 'p_2',
  String name = 'Mia',
  DateTime? at,
  bool mine = false,
  String kind = ChatMessage.textKind,
}) => JamChatEntry(
  key: mine ? 'n:sent$id' : 'm:$id',
  id: id,
  kind: kind,
  from: from,
  name: name,
  at: at ?? DateTime(2026, 11, 28, 21, 41),
  text: text,
  delivery: JamChatDelivery.sent,
  mine: mine,
);

/// This browser's tabs, faked: the one entry naming who claimed the jam
/// last, as `localStorage` holds it, and every claim heard by the others.
class FakeBrowser {
  String? holder;
  final List<FakeTab> _tabs = [];
  int _ids = 0;

  /// A tab of this browser.
  FakeTab tab() {
    final tab = FakeTab._(this, 'tab${++_ids}');
    _tabs.add(tab);
    return tab;
  }

  /// Another tab claims the jam, and this one does not hear it (frozen in
  /// the background): only the storage says so.
  void claimUnheard() => holder = 'frozen:${++_ids}';
}

class FakeTab implements TabClaim {
  FakeTab._(this.browser, this.id);

  final FakeBrowser browser;
  final String id;

  /// Where [claim] is recorded, in order with the rest of a test's events.
  List<String>? log;

  int _count = 0;
  String? _mine;
  final StreamController<void> _claims = StreamController<void>.broadcast(
    sync: true,
  );

  @override
  void claim() {
    log?.add('claim');
    _mine = '$id:${++_count}';
    browser.holder = _mine;
    for (final other in browser._tabs) {
      if (other != this && other.heldElsewhere) other._claims.add(null);
    }
  }

  @override
  bool get heldElsewhere =>
      _mine != null && browser.holder != null && browser.holder != _mine;

  @override
  Stream<void> get claimedElsewhere => _claims.stream;
}
