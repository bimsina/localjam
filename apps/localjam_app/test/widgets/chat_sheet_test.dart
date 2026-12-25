/// The room chat's panel (CHAT.md, UI brief — app): bubbles, runs, names
/// and times; sending and failed states; the composer, its cap and its
/// blocked copy; the long-press menu by role. Against fake engines, so
/// every state is on cue.
library;

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/design/theme.dart';
import 'package:localjam_app/src/design/tokens.dart';
import 'package:localjam_app/src/state/session_controller.dart';
import 'package:localjam_app/src/widgets/avatar.dart';
import 'package:localjam_app/src/widgets/chat_sheet.dart';
import 'package:localjam_app/src/widgets/dialogs.dart';
import 'package:localjam_app/src/widgets/text_field.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

import '../harness.dart';

/// What a fake engine was asked to do.
class _Calls {
  final List<String> sent = [];
  final List<String> retried = [];
  final List<String> discarded = [];
  final List<JamChatEntry> removed = [];
  final List<bool> visible = [];
  final List<(String, bool?)> muted = [];
}

mixin _FakeChat {
  late final ValueNotifier<JamChatState> state;
  final _Calls calls = _Calls();
  bool removeAnswers = true;

  ValueListenable<JamChatState> get chat => state;

  JamChatEntry? sendChat(String text) {
    calls.sent.add(text);
    final entry = JamChatEntry(
      key: 'n:${calls.sent.length}',
      from: selfPeerId,
      text: ChatText.normalize(text),
      at: DateTime(2026, 11, 28, 21, 50),
      delivery: JamChatDelivery.sending,
      mine: true,
    );
    state.value = JamChatState(
      supported: true,
      entries: [...state.value.entries, entry],
      sendBlock: state.value.sendBlock,
    );
    return entry;
  }

  bool retryChat(String key) {
    calls.retried.add(key);
    return true;
  }

  void discardChat(String key) => calls.discarded.add(key);

  bool canRemoveChat(JamChatEntry entry);

  Future<bool> removeChat(JamChatEntry entry) async {
    calls.removed.add(entry);
    return removeAnswers;
  }

  void setChatVisible(bool visible) => calls.visible.add(visible);

  String get selfPeerId;

  // Protocol 1.5: idle voice, and no report or block (chat_voice_test.dart
  // has those on cue).
  final ValueNotifier<JamVoiceRecordingState> _recording = ValueNotifier(
    JamVoiceRecordingState.idle,
  );
  final ValueNotifier<JamVoicePlayback> _playback = ValueNotifier(
    JamVoicePlayback.idle,
  );

  ValueListenable<JamVoiceRecordingState> get voiceRecording => _recording;

  Stream<JamVoiceRecordingEnd> get voiceRecordingEnds => const Stream.empty();

  ValueListenable<JamVoicePlayback> get voicePlayback => _playback;

  bool canReport(String peerId) => false;

  bool canBlock(String peerId) => false;
}

/// A guest's side: `p_me`, with the host Theo and the guests in [peers].
class _FakeGuest with _FakeChat implements JamGuestEngine {
  _FakeGuest(
    JamChatState initial, {
    this.peers = const [],
    JamPermissions? permissions,
  }) : permissions = permissions ?? const JamPermissions.initial() {
    state = ValueNotifier(initial);
  }

  @override
  final List<PeerInfo> peers;

  @override
  final JamPermissions permissions;

  @override
  String get selfPeerId => 'p_me';

  @override
  PeerInfo? get hostPeer => const PeerInfo(
    peerId: JamPermissions.hostPeerId,
    clientName: 'Theo',
    clientKind: 'flutter',
  );

  @override
  Stream<JamPermissions> get permissionUpdates => const Stream.empty();

  @override
  Stream<JamPeerEvent> get peerEvents => const Stream.empty();

  /// A guest removes only its own.
  @override
  bool canRemoveChat(JamChatEntry entry) =>
      entry.delivery == JamChatDelivery.sent && entry.mine;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The host's side, with the guests in [peers].
class _FakeHost with _FakeChat implements JamHostEngine {
  _FakeHost(
    JamChatState initial, {
    this.peers = const [],
    JamPermissions? permissions,
  }) : permissions = permissions ?? const JamPermissions.initial() {
    state = ValueNotifier(initial);
  }

  @override
  final List<PeerInfo> peers;

  @override
  final JamPermissions permissions;

  @override
  String get selfPeerId => JamPermissions.hostPeerId;

  @override
  Stream<JamPermissions> get permissionUpdates => const Stream.empty();

  @override
  Stream<JamHostEvent> get events => const Stream.empty();

  @override
  bool canRemoveChat(JamChatEntry entry) =>
      entry.delivery == JamChatDelivery.sent;

  @override
  void setPeerCanChat(String peerId, bool? allowed) =>
      calls.muted.add((peerId, allowed));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PeerInfo _peer(String id, String name) =>
    PeerInfo(peerId: id, clientName: name, clientKind: 'flutter');

final DateTime _t0 = DateTime(2026, 11, 28, 21, 41);

JamChatEntry _msg(
  int id,
  String from,
  String text, {
  String name = '',
  Duration after = Duration.zero,
  bool mine = false,
  JamChatDelivery delivery = JamChatDelivery.sent,
  String kind = ChatMessage.textKind,
}) => JamChatEntry(
  key: delivery == JamChatDelivery.sent && !mine ? 'm:$id' : 'n:$id',
  id: delivery == JamChatDelivery.sent ? id : null,
  kind: kind,
  from: from,
  name: name,
  at: _t0.add(after),
  text: text,
  delivery: delivery,
  mine: mine,
);

JamChatState _state(
  List<JamChatEntry> entries, {
  JamChatSendBlock block = JamChatSendBlock.none,
}) => JamChatState(supported: true, entries: entries, sendBlock: block);

Future<void> _pump(
  WidgetTester tester,
  JamEngine engine, {
  double textScale = 1,
  Key? key,
}) async {
  final session = testSession();
  tester.view.physicalSize =
      const Size(402, 874) * tester.view.devicePixelRatio;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    JamSession(
      controller: session,
      child: MaterialApp(
        theme: jamDarkTheme(),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: textScale,
          maxScaleFactor: textScale,
          child: Scaffold(
            body: ChatPanel(key: key, engine: engine, selfName: 'Bibek'),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// The scroll physics differ: iOS bounces, Android clamps.
const _phones = TargetPlatformVariant(<TargetPlatform>{
  TargetPlatform.iOS,
  TargetPlatform.android,
});

void main() {
  testWidgets('a host without chat shows nothing at all', (tester) async {
    final engine = _FakeGuest(JamChatState.unsupported);
    await _pump(tester, engine);
    expect(find.byType(JamTextField), findsNothing);
    expect(find.text(JamChatStrings.emptyTitle), findsNothing);
    expect(find.text(JamChatStrings.chatOff), findsNothing);
  });

  testWidgets('empty: the honest line, and a composer', (tester) async {
    final engine = _FakeGuest(_state(const []));
    await _pump(tester, engine);
    expect(find.text(JamChatStrings.emptyTitle), findsOneWidget);
    expect(find.text(JamChatStrings.emptyBody), findsOneWidget);
    expect(find.byType(JamTextField), findsOneWidget);
    expect(find.text(JamChatStrings.placeholder), findsOneWidget);
  });

  testWidgets('on screen while mounted: visible, then not', (tester) async {
    final engine = _FakeGuest(_state(const []));
    await _pump(tester, engine);
    expect(engine.calls.visible, [true]);
    await tester.pumpWidget(const SizedBox());
    expect(engine.calls.visible, [true, false]);
  });

  testWidgets('bubbles: mine trailing with no name; others in runs, named '
      'once with their role, faced on the last', (tester) async {
    final engine = _FakeGuest(
      _state([
        _msg(1, JamPermissions.hostPeerId, 'Welcome in', name: 'Theo'),
        _msg(2, 'p_mia', 'see you at the chorus', name: 'Mia'),
        _msg(
          3,
          'p_mia',
          'this one is good',
          name: 'Mia',
          after: const Duration(minutes: 1),
        ),
        _msg(
          4,
          'p_me',
          'agreed',
          mine: true,
          after: const Duration(minutes: 2),
        ),
        _msg(
          5,
          'p_jo',
          'back later',
          name: 'Jo',
          after: const Duration(minutes: 20),
        ),
      ]),
      peers: [_peer('p_mia', 'Mia'), _peer('p_jo', 'Jo')],
      permissions: const JamPermissions(
        rev: 1,
        policy: JamPolicy.jam,
        cohosts: {'p_jo'},
      ),
    );
    await _pump(tester, engine);

    // Names by role, from the document, never from the name.
    expect(find.text('Theo · Host'), findsOneWidget);
    expect(find.text('Mia'), findsOneWidget); // once for her run of two
    expect(find.text('Jo · Co-host'), findsOneWidget);
    expect(find.text('You'), findsNothing);
    // A time before the first message, and before one 10+ minutes on.
    expect(find.text('9:41 PM'), findsOneWidget);
    expect(find.text('10:01 PM'), findsOneWidget);
    expect(find.text('9:42 PM'), findsNothing);
    // One face per run of others, never one for mine.
    expect(find.byType(JamAvatar), findsNWidgets(3));

    // Mine on the trailing side, others' leading.
    final mine = tester.getRect(find.text('agreed'));
    final theirs = tester.getRect(find.text('see you at the chorus'));
    expect(mine.right, greaterThan(theirs.right));
    expect(theirs.left, lessThan(100));

    // One node per bubble, said as it reads.
    expect(
      find.bySemanticsLabel('Mia, 9:41 PM: see you at the chorus'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('You, 9:43 PM: agreed'), findsOneWidget);
  });

  testWidgets('the name rule: roster, then the name they wrote under, then '
      'Someone', (tester) async {
    final engine = _FakeGuest(
      _state([
        _msg(1, 'p_gone', 'still here?', name: 'Ana'),
        _msg(2, 'p_ghost', 'hi', after: const Duration(minutes: 6)),
        _msg(
          3,
          'p_sam2',
          'me too',
          name: 'Sam',
          after: const Duration(minutes: 7),
        ),
      ]),
      peers: [_peer('p_sam1', 'Sam'), _peer('p_sam2', 'Sam')],
    );
    await _pump(tester, engine);
    expect(find.text('Ana'), findsOneWidget);
    expect(find.text(JamChatStrings.someone), findsOneWidget);
    expect(find.text('Sam 2'), findsOneWidget);
  });

  testWidgets('an unknown kind shows its fallback, or says it needs a newer '
      'version', (tester) async {
    final engine = _FakeGuest(
      _state([
        _msg(1, 'p_mia', 'Voice message', name: 'Mia', kind: 'voice'),
        JamChatEntry(
          key: 'm:2',
          id: 2,
          kind: 'sticker',
          from: 'p_mia',
          name: 'Mia',
          at: _t0,
          delivery: JamChatDelivery.sent,
          mine: false,
        ),
      ]),
      peers: [_peer('p_mia', 'Mia')],
    );
    await _pump(tester, engine);
    expect(find.text('Voice message'), findsOneWidget);
    expect(find.text(JamChatStrings.unknownKind), findsOneWidget);
  });

  testWidgets('sending is dimmed and says so; failed offers Try again and '
      'Delete', (tester) async {
    final engine = _FakeGuest(
      _state([
        _msg(
          1,
          'p_me',
          'on its way',
          mine: true,
          delivery: JamChatDelivery.sending,
        ),
        _msg(
          2,
          'p_me',
          'did not go',
          mine: true,
          delivery: JamChatDelivery.failed,
        ),
      ]),
    );
    await _pump(tester, engine);
    expect(find.text(JamChatStrings.sending), findsOneWidget);
    expect(find.text(JamChatStrings.failed), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('on its way'),
        matching: find.byWidgetPredicate(
          (w) => w is Opacity && w.opacity == 0.6,
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('You, 9:41 PM: on its way, sending'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('You, 9:41 PM: did not go, not sent'),
      findsOneWidget,
    );

    await tester.tap(find.text('did not go'));
    await tester.pumpAndSettle();
    expect(find.text(JamChatStrings.tryAgain), findsOneWidget);
    await tester.tap(find.text(JamChatStrings.tryAgain));
    await tester.pumpAndSettle();
    expect(engine.calls.retried, ['n:2']);

    await tester.tap(find.text(JamChatStrings.failed));
    await tester.pumpAndSettle();
    await tester.tap(find.text(JamChatStrings.delete));
    await tester.pumpAndSettle();
    // Unsent: only here, so no "removed for everyone" alert.
    expect(find.text(JamChatStrings.deleteTitle), findsNothing);
    expect(engine.calls.discarded, ['n:2']);
  });

  group('composer', () {
    testWidgets('Send is off until there is something to send, then sends '
        'and clears', (tester) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final send = find.bySemanticsLabel(JamChatStrings.send);
      expect(
        tester.getSemantics(send).flagsCollection.isEnabled,
        Tristate.isFalse,
      );

      await tester.enterText(find.byType(CupertinoTextField), '   \n ');
      await tester.pump();
      expect(
        tester.getSemantics(send).flagsCollection.isEnabled,
        Tristate.isFalse,
      );

      await tester.enterText(find.byType(CupertinoTextField), ' hello there ');
      await tester.pump();
      expect(
        tester.getSemantics(send).flagsCollection.isEnabled,
        Tristate.isTrue,
      );
      await tester.tap(send);
      await tester.pump();
      expect(engine.calls.sent, [' hello there ']);
      expect(find.text('hello there'), findsOneWidget); // the bubble
      expect(
        tester
            .widget<CupertinoTextField>(find.byType(CupertinoTextField))
            .controller!
            .text,
        isEmpty,
      );
    });

    testWidgets('the keyboard’s Send sends', (tester) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      await tester.enterText(find.byType(CupertinoTextField), 'hi');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(engine.calls.sent, ['hi']);
    });

    testWidgets('desktop: Enter sends, Shift+Enter is a newline', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      await tester.tap(find.byType(CupertinoTextField));
      await tester.enterText(find.byType(CupertinoTextField), 'one');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      final field = tester.widget<CupertinoTextField>(
        find.byType(CupertinoTextField),
      );
      expect(field.controller!.text, 'one\n');
      expect(engine.calls.sent, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(engine.calls.sent, ['one\n']);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('desktop: an Enter that commits an IME composition sends '
        'nothing', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      await tester.showKeyboard(find.byType(CupertinoTextField));
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'にほん',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange(start: 0, end: 3),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(engine.calls.sent, isEmpty);
      // Committed: now Enter sends.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '日本',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(engine.calls.sent, ['日本']);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('the counter shows from 50 left, and input stops at the cap', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      final field = find.byType(CupertinoTextField);
      await tester.enterText(field, 'a' * 449);
      await tester.pump();
      expect(find.textContaining(' left'), findsNothing);
      await tester.enterText(field, 'a' * 488);
      await tester.pump();
      expect(find.text(JamChatStrings.charactersLeft(12)), findsOneWidget);
      await tester.enterText(field, 'a' * 600);
      await tester.pump();
      final text = tester.widget<CupertinoTextField>(field).controller!.text;
      expect(text.length, ChatText.maxCharacters);
      expect(find.text(JamChatStrings.charactersLeft(0)), findsOneWidget);
    });

    testWidgets('the draft outlives closing the chat, within the jam', (
      tester,
    ) async {
      final engine = _FakeGuest(_state(const []));
      await _pump(tester, engine);
      await tester.enterText(find.byType(CupertinoTextField), 'half a thought');
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, engine, key: UniqueKey());
      expect(find.text('half a thought'), findsOneWidget);
    });

    testWidgets('room chat off: one line instead of the composer', (
      tester,
    ) async {
      final engine = _FakeGuest(
        _state(const [], block: JamChatSendBlock.chatOff),
      );
      await _pump(tester, engine);
      expect(find.text(JamChatStrings.chatOff), findsOneWidget);
      expect(find.byType(JamTextField), findsNothing);
    });

    testWidgets('muted: says it is your messages', (tester) async {
      final engine = _FakeGuest(
        _state(const [], block: JamChatSendBlock.muted),
      );
      await _pump(tester, engine);
      expect(find.text(JamChatStrings.muted), findsOneWidget);
      expect(find.byType(JamTextField), findsNothing);
    });

    testWidgets('ended: nothing — the page it ended on takes over', (
      tester,
    ) async {
      final engine = _FakeGuest(
        _state(const [], block: JamChatSendBlock.ended),
      );
      await _pump(tester, engine);
      expect(find.byType(JamTextField), findsNothing);
      expect(find.text(JamChatStrings.chatOff), findsNothing);
      expect(find.text(JamChatStrings.muted), findsNothing);
    });
  });

  group('long-press menu', () {
    testWidgets('a guest on someone else’s message: Copy, nothing more', (
      tester,
    ) async {
      final engine = _FakeGuest(
        _state([_msg(1, 'p_mia', 'see you at the chorus', name: 'Mia')]),
        peers: [_peer('p_mia', 'Mia')],
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('see you at the chorus'));
      await tester.pumpAndSettle();
      expect(find.text(JamChatStrings.copy), findsOneWidget);
      expect(find.text(JamChatStrings.delete), findsNothing);
      expect(find.text(JamChatStrings.muteSender('Mia')), findsNothing);
      await tester.tap(find.text(JamChatStrings.copy));
      await tester.pumpAndSettle();
    });

    testWidgets('a guest deletes their own, behind the alert', (tester) async {
      final engine = _FakeGuest(_state([_msg(1, 'p_me', 'oops', mine: true)]));
      await _pump(tester, engine);
      await tester.longPress(find.text('oops'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(JamChatStrings.delete));
      await tester.pumpAndSettle();
      expect(find.text(JamChatStrings.deleteTitle), findsOneWidget);
      expect(find.text(JamChatStrings.deleteBody), findsOneWidget);
      expect(engine.calls.removed, isEmpty);
      await tester.tap(
        find.descendant(
          of: find.byType(JamConfirmDialog),
          matching: find.text(JamChatStrings.delete),
        ),
      );
      await tester.pumpAndSettle();
      expect(engine.calls.removed.single.id, 1);
    });

    testWidgets('the host: Delete anyone’s, and turn off a guest’s messages', (
      tester,
    ) async {
      final engine = _FakeHost(
        _state([_msg(1, 'p_mia', 'see you at the chorus', name: 'Mia')]),
        peers: [_peer('p_mia', 'Mia')],
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('see you at the chorus'));
      await tester.pumpAndSettle();
      expect(find.text(JamChatStrings.copy), findsOneWidget);
      expect(find.text(JamChatStrings.delete), findsOneWidget);
      await tester.tap(find.text(JamChatStrings.muteSender('Mia')));
      await tester.pumpAndSettle();
      expect(engine.calls.muted, [('p_mia', false)]);
    });

    testWidgets('the host never mutes a co-host, or themselves', (
      tester,
    ) async {
      final engine = _FakeHost(
        _state([
          _msg(1, 'p_jo', 'co-host here', name: 'Jo'),
          _msg(2, JamPermissions.hostPeerId, 'mine', mine: true),
        ]),
        peers: [_peer('p_jo', 'Jo')],
        permissions: const JamPermissions(
          rev: 1,
          policy: JamPolicy.jam,
          cohosts: {'p_jo'},
        ),
      );
      await _pump(tester, engine);
      await tester.longPress(find.text('co-host here'));
      await tester.pumpAndSettle();
      expect(find.text(JamChatStrings.muteSender('Jo')), findsNothing);
      expect(find.text(JamChatStrings.delete), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('mine'));
      await tester.pumpAndSettle();
      expect(find.textContaining('’s messages'), findsNothing);
    });
  });

  testWidgets('scrolled up, a new message leaves the list and offers to '
      'jump down', (tester) async {
    final entries = [
      for (var i = 1; i <= 40; i++)
        _msg(
          i,
          'p_mia',
          'line $i',
          name: 'Mia',
          after: Duration(seconds: i),
        ),
    ];
    final engine = _FakeGuest(_state(entries), peers: [_peer('p_mia', 'Mia')]);
    await _pump(tester, engine);
    await tester.pumpAndSettle();
    // Opens at the end.
    expect(find.text('line 40'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 600));
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(find.byType(CustomScrollView));
    final scroll = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .pixels;
    engine.state.value = _state([
      ...entries,
      _msg(
        41,
        'p_mia',
        'new one',
        name: 'Mia',
        after: const Duration(minutes: 1),
      ),
    ]);
    await tester.pumpAndSettle();
    expect(
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .pixels,
      scroll,
    );
    expect(tester.getTopLeft(find.byType(CustomScrollView)), before);
    expect(find.text(JamChatStrings.newMessages), findsOneWidget);
    await tester.tap(find.text(JamChatStrings.newMessages));
    await tester.pumpAndSettle();
    expect(find.text('new one'), findsOneWidget);
    expect(find.text(JamChatStrings.newMessages), findsNothing);
  });

  group('the finger has the list', () {
    ScrollPosition position(WidgetTester tester) =>
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;

    Future<_FakeGuest> open(WidgetTester tester) async {
      final engine = _FakeGuest(
        _state([
          for (var i = 1; i <= 40; i++)
            _msg(
              i,
              'p_mia',
              'line $i',
              name: 'Mia',
              after: Duration(seconds: i),
            ),
        ]),
        peers: [_peer('p_mia', 'Mia')],
      );
      await _pump(tester, engine);
      await tester.pumpAndSettle();
      expect(position(tester).pixels, position(tester).maxScrollExtent);
      return engine;
    }

    /// A finger moving down the list, one frame per step.
    Future<TestGesture> pull(WidgetTester tester, List<double> steps) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(CustomScrollView)),
      );
      for (final dy in steps) {
        await gesture.moveBy(Offset(0, dy));
        await tester.pump(const Duration(milliseconds: 16));
      }
      return gesture;
    }

    testWidgets('a quick flick from the end is not pulled back', (
      tester,
    ) async {
      await open(tester);
      // The first frames stay within what still counts as the end.
      final gesture = await pull(tester, [20, 12, 60, 70, 70]);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(
        position(tester).maxScrollExtent - position(tester).pixels,
        greaterThan(150),
      );
    }, variant: _phones);

    testWidgets('a slow drag from the end keeps the finger', (tester) async {
      await open(tester);
      final gesture = await pull(tester, [20, for (var i = 0; i < 40; i++) 4]);
      expect(
        position(tester).maxScrollExtent - position(tester).pixels,
        greaterThan(100),
      );
      await gesture.up();
      await tester.pumpAndSettle();
    }, variant: _phones);

    testWidgets('a message arriving mid-drag says so and does not take the '
        'list away; yours still does', (tester) async {
      final engine = await open(tester);
      final gesture = await pull(tester, [20, 6, 6]);
      final before = position(tester).pixels;
      engine.state.value = _state([
        ...engine.state.value.entries,
        _msg(
          41,
          'p_mia',
          'new one',
          name: 'Mia',
          after: const Duration(minutes: 1),
        ),
      ]);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(position(tester).pixels, before);
      expect(find.text(JamChatStrings.newMessages), findsOneWidget);
      await gesture.up();
      await tester.pumpAndSettle();

      engine.sendChat('mine');
      await tester.pumpAndSettle();
      expect(position(tester).pixels, position(tester).maxScrollExtent);
      expect(find.text(JamChatStrings.newMessages), findsNothing);
    }, variant: _phones);

    testWidgets('at the end, the keyboard coming up keeps it at the end', (
      tester,
    ) async {
      await open(tester);
      tester.view.physicalSize =
          const Size(402, 540) * tester.view.devicePixelRatio;
      await tester.pumpAndSettle();
      expect(position(tester).pixels, position(tester).maxScrollExtent);
    });
  });

  testWidgets('scrolled up behind a failed message of yours, another’s '
      'new message still says so', (tester) async {
    // Sent messages come in id order and unsent ones after them: Mia's new
    // one lands before your failed one, so the last row never changes.
    final failed = _msg(
      99,
      'p_me',
      'lost one',
      mine: true,
      delivery: JamChatDelivery.failed,
    );
    final entries = [
      for (var i = 1; i <= 40; i++)
        _msg(
          i,
          'p_mia',
          'line $i',
          name: 'Mia',
          after: Duration(seconds: i),
        ),
    ];
    final engine = _FakeGuest(
      _state([...entries, failed]),
      peers: [_peer('p_mia', 'Mia')],
    );
    await _pump(tester, engine);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 600));
    await tester.pumpAndSettle();
    engine.state.value = _state([
      ...entries,
      _msg(
        41,
        'p_mia',
        'new one',
        name: 'Mia',
        after: const Duration(minutes: 1),
      ),
      failed,
    ]);
    await tester.pumpAndSettle();
    expect(find.text(JamChatStrings.newMessages), findsOneWidget);
    await tester.tap(find.text(JamChatStrings.newMessages));
    await tester.pumpAndSettle();
    expect(find.text('new one'), findsOneWidget);
    expect(find.text('lost one'), findsOneWidget);
  });

  testWidgets('the oldest let go at the cap while you read: what you read '
      'stays put', (tester) async {
    List<JamChatEntry> lines(int from, int to) => [
      for (var i = from; i <= to; i++)
        _msg(
          i,
          'p_mia',
          'line $i',
          name: 'Mia',
          after: Duration(seconds: i),
        ),
    ];
    final engine = _FakeGuest(
      _state(lines(1, 40)),
      peers: [_peer('p_mia', 'Mia')],
    );
    await _pump(tester, engine);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 600));
    await tester.pumpAndSettle();
    final reading = find.text('line 25');
    expect(reading, findsOneWidget);
    final before = tester.getTopLeft(reading);
    // At the cap the engine drops the oldest as the newest comes in.
    engine.state.value = _state(lines(2, 41));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(reading), before);
    engine.state.value = _state(lines(3, 42));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(reading), before);
    // Back at the end, the list is the engine's again.
    await tester.tap(find.text(JamChatStrings.newMessages));
    await tester.pumpAndSettle();
    expect(find.text('line 42'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 4000));
    await tester.pumpAndSettle();
    expect(find.text('line 1'), findsNothing);
    expect(find.text('line 3'), findsOneWidget);
  });

  testWidgets('covered by a sheet, the chat is not on screen', (tester) async {
    final engine = _FakeGuest(_state(const []));
    await _pump(tester, engine);
    expect(engine.calls.visible, [true]);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        PageRouteBuilder<void>(
          opaque: false,
          pageBuilder: (_, _, _) => const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(engine.calls.visible, [true, false]);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(engine.calls.visible, [true, false, true]);
  });

  testWidgets('a bubble reads in its own direction', (tester) async {
    final engine = _FakeGuest(
      _state([
        _msg(1, 'p_mia', 'مرحبا بالجميع', name: 'Mia'),
        _msg(2, 'p_mia', 'שלום', name: 'Mia'),
        _msg(3, 'p_mia', '12 — hello', name: 'Mia'),
        _msg(4, 'p_mia', '👍', name: 'Mia'),
      ]),
      peers: [_peer('p_mia', 'Mia')],
    );
    await _pump(tester, engine);
    TextDirection? of(String text) =>
        tester.widget<Text>(find.text(text)).textDirection;
    expect(of('مرحبا بالجميع'), TextDirection.rtl);
    expect(of('שלום'), TextDirection.rtl);
    expect(of('12 — hello'), TextDirection.ltr);
    expect(of('👍'), isNull);
    expect(jamTextDirectionOf('“Привет”'), TextDirection.ltr);
    expect(jamTextDirectionOf('नमस्ते'), TextDirection.ltr);
    expect(jamTextDirectionOf('... ١٢٣'), TextDirection.rtl);
  });

  testWidgets('the menu is named for its message, not “Chat”', (tester) async {
    final engine = _FakeGuest(
      _state([_msg(1, 'p_mia', 'see you at the chorus', name: 'Mia')]),
      peers: [_peer('p_mia', 'Mia')],
    );
    await _pump(tester, engine);
    final spoken = RegExp(r'^Mia, 9:41.*: see you at the chorus$');
    expect(find.bySemanticsLabel(spoken), findsOneWidget);
    await tester.longPress(find.text('see you at the chorus'));
    await tester.pumpAndSettle();
    expect(find.text(JamChatStrings.copy), findsOneWidget);
    expect(find.bySemanticsLabel(JamChatStrings.title), findsNothing);
    // The bubble, and the menu that is about it.
    expect(find.bySemanticsLabel(spoken), findsNWidgets(2));
  });

  for (final scale in [1.3, 2.2]) {
    testWidgets('at ${scale}x text nothing clips', (tester) async {
      final engine = _FakeGuest(
        _state([
          _msg(
            1,
            'p_mia',
            'A longer message that has to wrap over a few lines at large '
                'text sizes without clipping',
            name: 'Mia',
          ),
          _msg(2, 'p_me', 'short', mine: true),
          _msg(
            3,
            'p_me',
            'failed',
            mine: true,
            delivery: JamChatDelivery.failed,
          ),
        ]),
        peers: [_peer('p_mia', 'Mia')],
      );
      await _pump(tester, engine, textScale: scale);
      await tester.enterText(find.byType(CupertinoTextField), 'a' * 470);
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  }

  test('the count is text, capped at 99+', () {
    expect(JamChatStrings.count(3), '3');
    expect(JamChatStrings.count(99), '99');
    expect(JamChatStrings.count(100), '99+');
    expect(JamChatStrings.buttonLabel(3), 'Chat, 3 unread');
    expect(JamChatStrings.buttonLabel(0), 'Chat');
  });

  test('colours for the bubble ground are never the tint', () {
    expect(JamColors.dark.fill, isNot(JamColors.dark.tintFilled));
    expect(
      JamColors.dark.elevatedGroupedSurface,
      isNot(JamColors.dark.tintFilled),
    );
  });
}
