/// The room chat (docs/design/CHAT.md, protocol 1.4): one shared
/// conversation per jam, beside the music.
///
/// * [showChatSheet] — the **Chat** sheet on phones: the shared detent sheet
///   in the room's dark palette (R2), title "Chat", trailing Done, opening
///   at the medium detent; focusing the composer takes it to the large one
///   so the keyboard never covers the last message.
/// * [ChatPanel] — the sheet's body, and the docked panel's third segment
///   on wide windows (on the backdrop, [ChatPanel.onBackdrop]).
///
/// Written against the abstract [JamEngine]: host and guest render the same
/// chat, and the difference is what you may do (`canRemoveChat`, the host's
/// "Turn off Mia’s messages"). Everything about the chat is hidden while
/// `engine.chat.value.supported` is false (a host before 1.4).
///
/// Bubbles are soft rectangles, never raspberry — a bubble is not a control.
/// Plain text only: no links, no markup; copying is the long-press menu's.
/// Nothing here is written anywhere: the draft lives in memory, per engine,
/// and goes with the jam.
///
/// Protocol 1.5 (docs/design/VOICE.md): with an empty draft the composer's
/// Send becomes a mic — hold to record a voice message, release to send,
/// slide toward the field to cancel ([JamVoiceMicButton]) — and voice
/// messages are bubbles that play ([JamVoiceBubble]). Guests and co-hosts
/// can report a message to the host and block its sender on this phone.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, debugPrint, defaultTargetPlatform;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:localjam_client/localjam_client.dart';

import '../design/motion.dart';
import '../design/tokens.dart';
import '../design/typography.dart';
import '../screens/history_screen.dart' show jamClockTime;
import '../state/session_controller.dart';
import '../util/format.dart' show kJamUnnamedPeer;
import 'avatar.dart';
import 'buttons.dart';
import 'dialogs.dart';
import 'empty_state.dart';
import 'menu.dart';
import 'microphone.dart';
import 'pressable.dart';
import 'report_block.dart';
import 'room_sheet.dart' show jamRosterColors, jamRosterNamesById;
import 'sheet.dart';
import 'text_field.dart';
import 'voice_bubble.dart';
import 'voice_recorder.dart';

/// Everything the chat says.
abstract final class JamChatStrings {
  static const String title = 'Chat';

  /// The footer button's name; with unread messages, [buttonLabel].
  static const String button = 'Chat';
  static String buttonLabel(int unread) =>
      unread > 0 ? '$button, $unread unread' : button;

  /// The count after the footer glyph: text, never a badge.
  static String count(int unread) => unread > 99 ? '99+' : '$unread';

  static const String emptyTitle = 'No messages yet';

  /// The honest line: who reads it, and that it does not last. Also the
  /// chat button's screen-reader hint.
  static const String emptyBody =
      'Everyone in the jam sees what’s written here. It’s gone when the jam '
      'ends.';

  static const String placeholder = 'Message';
  static const String send = 'Send';
  static String charactersLeft(int n) => '$n left';

  static const String sending = 'Sending…';
  static const String failed = 'Not sent. Tap to try again.';
  static const String sendingSpoken = 'sending';
  static const String failedSpoken = 'not sent';

  static const String tryAgain = 'Try again';
  static const String copy = 'Copy';
  static const String delete = 'Delete';
  static const String cancel = 'Cancel';
  static const String deleteTitle = 'Delete message?';
  static const String deleteBody = 'It’s removed for everyone in the jam.';
  static String muteSender(String name) => 'Turn off $name’s messages';

  static const String chatOff = 'The host turned off chat.';
  static const String muted = 'The host turned off your messages.';

  static const String newMessages = 'New messages';

  /// A kind this version cannot show, with no fallback text of its own.
  static const String unknownKind =
      'This message needs a newer version of LocalJam.';

  /// Who wrote it, when nothing better is known.
  static const String host = 'Host';
  static const String cohost = 'Co-host';
  static const String someone = 'Someone';
  static const String you = 'You';

  /// The name line's role suffix: "Mia · Host".
  static String withRole(String name, String role) => '$name · $role';

  /// The off-room toast: "Mia: see you at the chorus".
  static String toast(String name, String text) => '$name: $text';

  /// A send the engine had no room for: failed ones wait to be retried or
  /// deleted ([JamGuestEngine.maxUnsentChats]).
  static const String outboxFull = 'Send or delete your unsent messages first.';
  static const String deleteFailed = 'Couldn’t delete that. Try again.';
  static const String actionFailed = 'Couldn’t change that. Try again.';

  // Voice messages (VOICE.md, protocol 1.5): the composer's mic.

  /// The mic's name for a screen reader.
  static const String recordVoice = 'Record a voice message';

  /// A tap too short to record, and a recording under a second.
  static const String holdToRecord = 'Hold to record, release to send.';
  static const String slideToCancel = '‹ Slide to cancel';
  static const String releaseToCancel = 'Release to cancel';

  /// After the elapsed time in the last ten seconds: "1:52 · 8 seconds left".
  static String secondsLeft(int n) =>
      n == 1 ? '1 second left' : '$n seconds left';
  static String elapsedWithLeft(String elapsed, int left) =>
      '$elapsed · ${secondsLeft(left)}';

  /// The note reached the cap and was sent by itself.
  static const String voiceLimit = 'Voice messages can be up to 2 minutes.';
  static const String recordingStopped = 'Recording stopped.';
  static const String voiceRevoked = 'The host turned off voice messages.';
  static const String recordFailed = 'Couldn’t record. Try again.';
  static const String recordInCall = 'You can’t record during a call.';

  /// The mic as a toggle, with a screen reader on.
  static const String recordingSpoken = 'Recording. Double-tap to send.';
  static const String cancelRecording = 'Cancel';

  // The voice bubble.
  static const String voiceUnavailable = 'No longer available';
  static const String voicePlayFailed = 'Couldn’t play. Tap to try again.';

  /// In place of the play button where this platform plays no clips yet.
  /// Names no other platform: App Review Guideline 2.3.10.
  static const String voiceCannotPlayHere =
      'This device can’t play voice messages yet.';

  /// "Voice message from Mia, 12 seconds"; your own, "Your voice message,
  /// 12 seconds".
  static String voiceSpoken(String name, int seconds, {bool mine = false}) {
    final length = seconds == 1 ? '1 second' : '$seconds seconds';
    return mine
        ? 'Your voice message, $length'
        : 'Voice message from $name, $length';
  }

  static const String voicePlayHint = 'Double-tap to play';
  static const String voiceStopHint = 'Double-tap to stop';
}

/// A run of bubbles: consecutive messages from one sender within this.
const Duration kJamChatRunGap = Duration(minutes: 5);

/// A time line goes before a message this long after the one before.
const Duration kJamChatTimeGap = Duration(minutes: 10);

/// How close to the end counts as "at the bottom" (the list follows new
/// messages from there).
const double _kStickSlop = 24;

/// The bubble's share of the list's width.
const double _kBubbleMaxShare = 0.75;

/// The corner of a bubble.
const double _kBubbleRadius = 16;

/// The counter shows from here down ([ChatText.charactersLeft]).
const int _kCounterFrom = 50;

/// Who wrote [entry], by the chat's name rule: the live roster name for a
/// sender still here ([namesById], "Sam 2" and all), else the name they
/// wrote under, else "Host" for the host, else "Someone".
String jamChatSenderName(JamChatEntry entry, Map<String, String> namesById) {
  final live = namesById[entry.from];
  if (live != null && live != kJamUnnamedPeer) return live;
  final snapshot = entry.name.trim();
  if (snapshot.isNotEmpty) return snapshot;
  if (entry.from == JamPermissions.hostPeerId) return JamChatStrings.host;
  return live ?? JamChatStrings.someone;
}

/// What [entry] says as one line of plain text — the toast's quote. A
/// voice message is its fallback, "Voice message (0:12)" (the host writes
/// it; worked out from the length when it is missing).
String jamChatPreview(JamChatEntry entry) {
  final text = entry.text;
  final media = entry.media;
  final shown = (text != null && text.isNotEmpty)
      ? text
      : entry.kind == ChatMessage.voiceKind && media != null
      ? ChatText.voiceFallback(media.durationUs)
      : JamChatStrings.unknownKind;
  return shown.replaceAll('\n', ' ');
}

/// The direction [text] reads in, by its first strong character (the
/// Unicode bidi rule, P2–P3): right-to-left for Hebrew, Arabic and the
/// scripts beside them, left-to-right for any other letter, and null — the
/// surrounding direction — when it has no letter at all ("👍", "1:30").
TextDirection? jamTextDirectionOf(String text) {
  for (final r in text.runes) {
    if (_rtl(r)) return TextDirection.rtl;
    if (_strongLtr(r)) return TextDirection.ltr;
  }
  return null;
}

bool _rtl(int r) =>
    (r >= 0x0590 && r <= 0x08FF) ||
    (r >= 0xFB1D && r <= 0xFDFF) ||
    (r >= 0xFE70 && r <= 0xFEFE) ||
    (r >= 0x10800 && r <= 0x10FFF) ||
    (r >= 0x1E800 && r <= 0x1EFFF);

bool _strongLtr(int r) =>
    (r >= 0x41 && r <= 0x5A) ||
    (r >= 0x61 && r <= 0x7A) ||
    (r >= 0xC0 && r <= 0x24F && r != 0xD7 && r != 0xF7) ||
    (r >= 0x370 && r <= 0x58F) ||
    (r >= 0x0900 && r <= 0x1FFF) ||
    (r >= 0x2C00 && r <= 0x2DFF) ||
    (r >= 0x3040 && r <= 0xD7FF) ||
    (r >= 0xF900 && r <= 0xFAFF) ||
    (r >= 0xFF21 && r <= 0xFF3A) ||
    (r >= 0xFF41 && r <= 0xFF5A) ||
    (r >= 0x20000 && r <= 0x3FFFF);

/// The draft per engine: kept in memory across closing and opening the chat
/// within one jam, gone with the engine. Never written anywhere.
final Expando<TextEditingController> _drafts = Expando<TextEditingController>(
  'localjam chat drafts',
);

/// How many chat panels are on screen for an engine, told to it as one
/// `setChatVisible` after the frame: the engine notifies at once, and a
/// panel mounts and unmounts mid-build (a sheet closing as a panel
/// segment opens must not read as "hidden").
class _Shown {
  int count = 0;
  bool scheduled = false;
}

final Expando<_Shown> _shown = Expando<_Shown>('localjam chat shown');

void _markShown(JamEngine engine, bool shown) {
  final state = _shown[engine] ??= _Shown();
  state.count += shown ? 1 : -1;
  if (state.scheduled) return;
  state.scheduled = true;
  scheduleMicrotask(() {
    state.scheduled = false;
    engine.setChatVisible(state.count > 0);
  });
}

/// The panel a recording was started from, per engine: the one that says
/// how it ended ([JamEngine.voiceRecordingEnds]) — a phone that shows two
/// chats for a moment (a rotation) says it once.
final Expando<Object> _recorders = Expando<Object>('localjam voice recorder');

/// Opens the Chat sheet over the room.
Future<void> showChatSheet(
  BuildContext context,
  JamEngine engine, {
  required String selfName,
}) {
  // Owned by the sheet for its life; a DraggableScrollableController holds
  // nothing but a reference, so it is left to the collector rather than
  // disposed under a sheet still animating away.
  final detents = DraggableScrollableController();
  return showJamSheet<void>(
    context,
    title: JamChatStrings.title,
    actions: const JamSheetActions.done(),
    initialChildSize: kJamSheetMediumSize,
    controller: detents,
    builder: (_) =>
        ChatPanel(engine: engine, selfName: selfName, detents: detents),
  );
}

/// The conversation and the composer: the Chat sheet's body, and the docked
/// panel's Chat segment.
class ChatPanel extends StatefulWidget {
  const ChatPanel({
    super.key,
    required this.engine,
    required this.selfName,
    this.detents,
    this.onBackdrop = false,
    this.scrollController,
  });

  final JamEngine engine;

  /// This device's display name (the engine knows peers, not itself).
  final String selfName;

  /// The sheet's detents, so a focused composer can take it to large.
  final DraggableScrollableController? detents;

  /// Docked beside the player on the Now Playing backdrop.
  final bool onBackdrop;

  /// The list's controller; by default the enclosing sheet's
  /// ([JamSheetScrollController]) or one of its own.
  final ScrollController? scrollController;

  @override
  State<ChatPanel> createState() => _ChatPanelState();
}

class _ChatPanelState extends State<ChatPanel> with WidgetsBindingObserver {
  final List<StreamSubscription<Object?>> _subs = [];
  ScrollController? _ownScroll;
  ScrollController? _scroll;
  late final FocusNode _focus = FocusNode(onKeyEvent: _onKey);

  bool _atBottom = true;
  bool _showNew = false;
  bool _resumed = true;

  /// Whether this panel's route is the one on top: on a wide window a sheet
  /// over the room covers the docked chat, and covered is not reading.
  bool _routeCurrent = true;

  /// The engine's entries at the last look, and their keys: what is new is
  /// what was not there. Not "the last one changed" — sent messages come in
  /// id order and this side's unsent ones after them, so another's message
  /// lands *before* a lingering failed one of yours.
  List<JamChatEntry> _previous = const [];
  Set<String> _keys = const {};

  /// The oldest messages the engine let go (its 500 cap) while you were
  /// scrolled up reading: still shown above the rest, so what you are
  /// reading does not move, until you are back at the end.
  List<JamChatEntry> _held = const [];

  /// Whether this panel counts as showing the chat ([_markShown]).
  bool _counted = false;

  /// A voice hold under way from this composer, from the moment the
  /// microphone is known to be allowed: the recording row shows at once,
  /// before the engine has started.
  bool _holding = false;

  /// The finger has slid far enough that letting go cancels.
  bool _cancelArmed = false;

  /// The engine's answer to the current hold's start, while it is coming.
  Future<JamVoiceStartResult?>? _starting;

  StreamSubscription<JamVoiceRecordingEnd>? _voiceEnds;

  JamEngine get _engine => widget.engine;

  TextEditingController get _draft =>
      _drafts[_engine] ??= TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _resumed = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _engine.chat.addListener(_onChat);
    _seen(_engine.chat.value.entries);
    _draft.addListener(_onDraft);
    _focus.addListener(_onFocus);
    void refresh(Object? _) {
      if (mounted) setState(() {});
    }

    // Names and roles ("· Co-host", who can be turned off) follow the room.
    _subs.add(_engine.permissionUpdates.listen(refresh));
    final engine = _engine;
    if (engine is JamGuestEngine) {
      _subs.add(engine.peerEvents.listen(refresh));
    } else if (engine is JamHostEngine) {
      _subs.add(engine.events.listen(refresh));
    }
    _listenVoice();
    _setVisible();
    _stickToBottom();
  }

  /// How recordings this panel started ended without being asked to.
  void _listenVoice() {
    unawaited(_voiceEnds?.cancel());
    _voiceEnds = _engine.voiceRecordingEnds.listen(_onVoiceEnd);
  }

  void _onVoiceEnd(JamVoiceRecordingEnd end) {
    if (!mounted) return;
    if (_holding) setState(() => _holding = false);
    if (!identical(_recorders[_engine], this)) return;
    final copy = switch (end) {
      JamVoiceRecordingEnd.sent || JamVoiceRecordingEnd.backgrounded => null,
      JamVoiceRecordingEnd.tooShort => JamChatStrings.holdToRecord,
      JamVoiceRecordingEnd.limitSent => JamChatStrings.voiceLimit,
      JamVoiceRecordingEnd.interrupted => JamChatStrings.recordingStopped,
      JamVoiceRecordingEnd.revoked => JamChatStrings.voiceRevoked,
      JamVoiceRecordingEnd.failed => JamChatStrings.recordFailed,
    };
    if (end == JamVoiceRecordingEnd.limitSent) {
      _stickToBottom(always: true);
    }
    if (copy == null) return;
    _notify(
      copy,
      tone: end == JamVoiceRecordingEnd.failed
          ? JamNoticeTone.error
          : end == JamVoiceRecordingEnd.tooShort ||
                end == JamVoiceRecordingEnd.limitSent
          ? JamNoticeTone.neutral
          : JamNoticeTone.warning,
    );
  }

  void _notify(String message, {JamNoticeTone tone = JamNoticeTone.neutral}) =>
      context.getInheritedWidgetOfExactType<JamSession>()?.notifier?.notify(
        message,
        tone: tone,
      );

  /// The mic was held long enough: ask for the microphone if it is not
  /// allowed yet (this hold then records nothing), otherwise start.
  void _onHoldStart() {
    _starting = _beginRecording();
  }

  Future<JamVoiceStartResult?> _beginRecording() async {
    if (!_engine.chat.value.canSendVoice) return null;
    if (!await jamMicrophoneForHold(context)) return null;
    if (!mounted) return null;
    final engine = _engine;
    _recorders[engine] = this;
    setState(() => _holding = true);
    JamVoiceStartResult result;
    try {
      result = await engine.startVoiceRecording();
    } catch (e) {
      debugPrint('localjam: voice recording failed to start: $e');
      result = JamVoiceStartResult.failed;
    }
    if (!mounted) return result;
    if (result != JamVoiceStartResult.started) {
      setState(() => _holding = false);
    }
    switch (result) {
      case JamVoiceStartResult.started:
      // The room said no (the switch went off under the finger): the mic
      // is about to go away, and that says it.
      case JamVoiceStartResult.notAllowed:
        break;
      case JamVoiceStartResult.micDenied:
        unawaited(jamAskForMicrophone(context));
      case JamVoiceStartResult.busy:
        _notify(JamChatStrings.outboxFull, tone: JamNoticeTone.warning);
      case JamVoiceStartResult.inCall:
        _notify(JamChatStrings.recordInCall, tone: JamNoticeTone.warning);
      case JamVoiceStartResult.failed:
        _notify(JamChatStrings.recordFailed, tone: JamNoticeTone.error);
    }
    return result;
  }

  /// Let go: send, or — slid past the line, or taken away — cancel. Waits
  /// for the start to be answered, so a quick release still ends what it
  /// began (the engine says "too short" for under a second).
  Future<void> _onHoldEnd(bool cancel) async {
    final starting = _starting;
    _starting = null;
    if (_cancelArmed) setState(() => _cancelArmed = false);
    final result = await starting;
    if (result != JamVoiceStartResult.started) return;
    final engine = _engine;
    // Already over: the engine sent it at the limit, or something took the
    // microphone, and said so.
    if (engine.voiceRecording.value.phase == JamVoiceRecordingPhase.idle) {
      if (mounted && _holding) setState(() => _holding = false);
      return;
    }
    try {
      if (cancel) {
        await engine.cancelVoiceRecording();
      } else {
        final entry = await engine.finishVoiceRecording();
        if (entry != null && mounted) _stickToBottom(always: true);
      }
    } catch (e) {
      debugPrint('localjam: voice recording failed to end: $e');
      if (mounted) {
        _notify(JamChatStrings.recordFailed, tone: JamNoticeTone.error);
      }
    }
    if (mounted && _holding) setState(() => _holding = false);
  }

  void _onTooShort() => _notify(JamChatStrings.holdToRecord);

  void _onCancelArmed(bool armed) {
    if (armed != _cancelArmed) setState(() => _cancelArmed = armed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next =
        widget.scrollController ??
        JamSheetScrollController.maybeOf(context) ??
        (_ownScroll ??= ScrollController());
    if (!identical(next, _scroll)) {
      _scroll?.removeListener(_onScroll);
      _scroll = next..addListener(_onScroll);
    }
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    if (current != _routeCurrent) {
      _routeCurrent = current;
      _setVisible();
    }
  }

  @override
  void didUpdateWidget(ChatPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.engine, widget.engine)) {
      oldWidget.engine.chat.removeListener(_onChat);
      if (_counted) _markShown(oldWidget.engine, false);
      _counted = false;
      _drafts[oldWidget.engine]?.removeListener(_onDraft);
      widget.engine.chat.addListener(_onChat);
      _seen(widget.engine.chat.value.entries);
      _held = const [];
      _draft.addListener(_onDraft);
      _holding = false;
      _cancelArmed = false;
      _starting = null;
      _listenVoice();
      _setVisible();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _engine.chat.removeListener(_onChat);
    if (_counted) _markShown(_engine, false);
    _draft.removeListener(_onDraft);
    _scroll?.removeListener(_onScroll);
    _ownScroll?.dispose();
    _focus.dispose();
    unawaited(_voiceEnds?.cancel());
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _abandonHold();
    super.dispose();
  }

  /// The panel went away under a hold nobody ended (the sheet closed while
  /// the mic was held, or a screen reader's toggle was left recording): the
  /// note is thrown away, never left recording with nothing on screen and
  /// sent by itself at the limit.
  void _abandonHold() {
    final starting = _starting;
    if (starting == null) return;
    _starting = null;
    final engine = _engine;
    unawaited(
      starting.then((result) async {
        if (result != JamVoiceStartResult.started) return;
        if (engine.voiceRecording.value.phase == JamVoiceRecordingPhase.idle) {
          return;
        }
        await engine.cancelVoiceRecording();
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    _setVisible();
  }

  /// On screen means: this panel is up, nothing covers it, and the app is
  /// in front. A phone locked with the chat open counts what arrives
  /// meanwhile.
  void _setVisible() {
    final shown = _resumed && _routeCurrent;
    if (shown == _counted) return;
    _counted = shown;
    _markShown(_engine, shown);
  }

  void _seen(List<JamChatEntry> entries) {
    _previous = entries;
    _keys = {for (final e in entries) e.key};
  }

  void _onDraft() {
    if (mounted) setState(() {});
  }

  void _onFocus() {
    if (!_focus.hasFocus) return;
    final detents = widget.detents;
    if (detents == null || !detents.isAttached) return;
    if (jamReducedMotion(context)) {
      detents.jumpTo(kJamSheetLargeSize);
    } else {
      unawaited(
        detents.animateTo(
          kJamSheetLargeSize,
          duration: JamDuration.sheet,
          curve: JamCurve.emphasized,
        ),
      );
    }
  }

  void _onChat() {
    if (!mounted) return;
    final entries = _engine.chat.value.entries;
    final added = [
      for (final e in entries)
        if (!_keys.contains(e.key)) e,
    ];
    final previous = _previous;
    _seen(entries);
    if (_atBottom) {
      _held = const [];
    } else {
      // The oldest let go to make room (the count did not drop, so nothing
      // was deleted): held, so the rows you are reading stay where they are.
      var trimmed = 0;
      while (trimmed < previous.length &&
          !_keys.contains(previous[trimmed].key)) {
        trimmed++;
      }
      if (trimmed > 0 && entries.length >= previous.length) {
        _held = [..._held, ...previous.take(trimmed)];
      }
    }
    if (added.isNotEmpty) {
      if (added.any((e) => e.mine)) {
        // You just wrote: the list follows, wherever it was.
        _stickToBottom(always: true);
      } else if (_atBottom && !_userScrolling) {
        // At the end: the list follows.
        _stickToBottom();
      } else {
        // Scrolled up reading, or a finger has the list: it stays put, and
        // says there is more.
        _showNew = true;
      }
    }
    setState(() {});
  }

  void _onScroll() {
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final position = scroll.position;
    final atBottom = position.pixels >= position.maxScrollExtent - _kStickSlop;
    if (atBottom == _atBottom &&
        !(atBottom && (_showNew || _held.isNotEmpty))) {
      return;
    }
    setState(() {
      _atBottom = atBottom;
      if (atBottom) {
        _showNew = false;
        _held = const [];
      }
    });
  }

  /// A finger, or the fling it left, is moving the list.
  bool get _userScrolling {
    final scroll = _scroll;
    return scroll != null &&
        scroll.hasClients &&
        scroll.position.userScrollDirection != ScrollDirection.idle;
  }

  /// Puts the list at its end once laid out — again for a frame or two,
  /// because a lazily built list only knows its true length once its end
  /// is built.
  ///
  /// Never out from under a finger: a jump ends the drag or fling it lands
  /// in, and the list would snap back to the newest message. Only what you
  /// just wrote ([always]) goes to the end regardless.
  void _stickToBottom({int tries = 3, bool always = false}) {
    _atBottom = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _scroll;
      if (!mounted || scroll == null || !scroll.hasClients) return;
      if (!always && (_userScrolling || !_atBottom)) return;
      final position = scroll.position;
      final end = position.maxScrollExtent;
      if (position.pixels < end) position.jumpTo(end);
      if (tries > 1) _stickToBottom(tries: tries - 1, always: always);
    });
  }

  void _jumpToNew() {
    setState(() => _showNew = false);
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final end = scroll.position.maxScrollExtent;
    if (jamReducedMotion(context)) {
      scroll.jumpTo(end);
    } else {
      unawaited(
        scroll
            .animateTo(
              end,
              duration: JamDuration.base,
              curve: JamCurve.standard,
            )
            .then((_) => _stickToBottom()),
      );
    }
  }

  bool get _desktop => switch (defaultTargetPlatform) {
    TargetPlatform.macOS ||
    TargetPlatform.windows ||
    TargetPlatform.linux => true,
    _ => false,
  };

  /// Desktop: Enter sends, Shift+Enter is a newline. Phones send with the
  /// keyboard's own Send key ([TextInputAction.send]).
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_desktop) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    // An input method still composing: its Enter commits the composition
    // (Japanese, Chinese, Korean), and is the input method's, not a send.
    if (_draft.value.composing.isValid) return KeyEventResult.ignored;
    if (HardwareKeyboard.instance.isShiftPressed) {
      _insertNewline();
    } else if (event is KeyDownEvent) {
      _send();
    }
    return KeyEventResult.handled;
  }

  void _insertNewline() {
    final value = _draft.value;
    final selection = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    final next = value.replaced(selection, '\n');
    final capped = const _ChatCap().formatEditUpdate(value, next);
    _draft.value = capped;
  }

  void _send() {
    final text = _draft.text;
    if (ChatText.normalize(text).isEmpty) return;
    if (!_engine.chat.value.canSend) return;
    final entry = _engine.sendChat(text);
    if (entry == null) {
      JamSession.read(
        context,
      ).notify(JamChatStrings.outboxFull, tone: JamNoticeTone.warning);
      return;
    }
    _draft.clear();
    _stickToBottom(always: true);
    // Keep the keyboard up for the next line.
    if (!_focus.hasFocus) _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final state = _engine.chat.value;
    if (!state.supported) return const SizedBox.shrink();
    final namesById = jamRosterNamesById(_engine, selfName: widget.selfName);
    final faces = jamRosterColors(_engine, selfName: widget.selfName);
    final held = _held;
    final entries = held.isEmpty ? state.entries : [...held, ...state.entries];
    final colors = context.jamColors;

    final list = LayoutBuilder(
      builder: (context, constraints) {
        final maxBubble =
            (constraints.maxWidth - JamSpace.page * 2) * _kBubbleMaxShare;
        final voiceWidth = jamVoiceBubbleWidth(constraints.maxWidth);
        final scroll = _scroll;
        final slivers = <Widget>[
          if (entries.isEmpty)
            // Centred in what is left, and scrolling rather than clipping
            // when the medium detent or large text leaves less.
            SliverLayoutBuilder(
              builder: (context, constraints) => SliverToBoxAdapter(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: constraints.remainingPaintExtent,
                  ),
                  child: const Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: JamSpace.lg),
                      child: JamEmptyState(
                        icon: CupertinoIcons.chat_bubble_2,
                        title: JamChatStrings.emptyTitle,
                        body: JamChatStrings.emptyBody,
                      ),
                    ),
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                JamSpace.page,
                JamSpace.sm,
                JamSpace.page,
                JamSpace.md,
              ),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, i) => _rowAt(
                    entries,
                    i,
                    namesById: namesById,
                    faces: faces,
                    maxBubble: maxBubble,
                    voiceWidth: voiceWidth,
                    canPlayVoice: state.canPlayVoice,
                  ),
                  childCount: entries.length,
                  findChildIndexCallback: (key) {
                    if (key is! ValueKey<String>) return null;
                    final i = entries.indexWhere((e) => e.key == key.value);
                    return i < 0 ? null : i;
                  },
                ),
              ),
            ),
        ];
        return NotificationListener<ScrollMetricsNotification>(
          // The viewport changed under the list (the keyboard, a detent):
          // stay at the end if that is where you were. Scrolling itself
          // reports here too, on every frame of a drag: not that.
          onNotification: (_) {
            if (_atBottom && !_userScrolling) _stickToBottom(tries: 1);
            return false;
          },
          child: CustomScrollView(controller: scroll, slivers: slivers),
        );
      },
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(child: list),
              if (_showNew)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: JamSpace.xs,
                  child: Center(
                    child: JamButton.gray(
                      label: JamChatStrings.newMessages,
                      icon: CupertinoIcons.arrow_down,
                      size: JamButtonSize.small,
                      onPressed: _jumpToNew,
                    ),
                  ),
                ),
            ],
          ),
        ),
        _Composer(
          state: state,
          draft: _draft,
          focus: _focus,
          desktop: _desktop,
          onSend: _send,
          separator: colors.separator,
          voice: _VoiceControls(
            recording: _engine.voiceRecording,
            holding: _holding,
            cancelArmed: _cancelArmed,
            onHoldStart: _onHoldStart,
            onHoldEnd: (cancel) => unawaited(_onHoldEnd(cancel)),
            onTooShort: _onTooShort,
            onCancelArmed: _onCancelArmed,
          ),
        ),
      ],
    );
  }

  Widget _rowAt(
    List<JamChatEntry> entries,
    int i, {
    required Map<String, String> namesById,
    required Map<String, Color> faces,
    required double maxBubble,
    required double voiceWidth,
    required bool canPlayVoice,
  }) {
    final entry = entries[i];
    final previous = i > 0 ? entries[i - 1] : null;
    final next = i + 1 < entries.length ? entries[i + 1] : null;
    final showTime = _timeBefore(previous, entry);
    final runStart =
        previous == null || showTime || !_continues(previous, entry);
    final runEnd =
        next == null || _timeBefore(entry, next) || !_continues(entry, next);
    final name = entry.mine
        ? JamChatStrings.you
        : jamChatSenderName(entry, namesById);
    final permissions = _engine.permissions;
    final role = entry.from == JamPermissions.hostPeerId
        ? JamChatStrings.host
        : permissions.roleOf(entry.from) == JamRole.cohost
        ? JamChatStrings.cohost
        : null;
    // "Host · Host" says nothing twice.
    final nameLine = role == null || role == name
        ? name
        : JamChatStrings.withRole(name, role);
    return _ChatRow(
      key: ValueKey<String>(entry.key),
      engine: _engine,
      entry: entry,
      name: name,
      nameLine: nameLine,
      faceColor: faces[entry.from] ?? identityColor(name),
      showTime: showTime,
      runStart: runStart,
      showName: runStart && !entry.mine,
      showFace: runEnd && !entry.mine,
      first: i == 0,
      maxBubble: maxBubble,
      voiceWidth: voiceWidth,
      canPlayVoice: canPlayVoice,
      onBackdrop: widget.onBackdrop,
    );
  }

  /// One sender, within [kJamChatRunGap] of the last.
  static bool _continues(JamChatEntry a, JamChatEntry b) {
    if (a.mine != b.mine) return false;
    if (!a.mine && a.from != b.from) return false;
    final at = a.at;
    final bt = b.at;
    if (at == null || bt == null) return true;
    return bt.difference(at) < kJamChatRunGap;
  }

  /// A time line before [entry]: the first message, and any that comes
  /// [kJamChatTimeGap] or more after the one before.
  static bool _timeBefore(JamChatEntry? previous, JamChatEntry entry) {
    final at = entry.at;
    if (at == null) return false;
    if (previous == null) return true;
    final before = previous.at;
    if (before == null) return false;
    return at.difference(before) >= kJamChatTimeGap;
  }
}

/// Stops input at the protocol's cap ([ChatText.charactersLeft]): what was
/// typed or pasted past it is cut at a character boundary, so the composer
/// can never hold more than the host would post.
class _ChatCap extends TextInputFormatter {
  const _ChatCap();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (ChatText.charactersLeft(newValue.text) >= 0) return newValue;
    // While an input method is still composing, let it finish; the
    // committed text comes through here again.
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) {
      return newValue;
    }
    final text = newValue.text;
    final caret = newValue.selection.isValid
        ? newValue.selection.end.clamp(0, text.length)
        : text.length;
    final before = text.substring(0, caret);
    final after = text.substring(caret);
    final old = oldValue.text;
    var common = 0;
    while (common < old.length &&
        common < before.length &&
        old.codeUnitAt(common) == before.codeUnitAt(common)) {
      common++;
    }
    final kept = before.substring(0, common);
    final inserted = before.substring(common).characters;
    if (ChatText.charactersLeft(kept + after) < 0) return oldValue;
    var lo = 0;
    var hi = inserted.length;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (ChatText.charactersLeft(kept + inserted.take(mid).string + after) >=
          0) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    final head = kept + inserted.take(lo).string;
    return TextEditingValue(
      text: head + after,
      selection: TextSelection.collapsed(offset: head.length),
    );
  }
}

/// One message, with the lines that belong before and after it: a time,
/// the sender's name, the bubble (and their face), "Sending…" / "Not sent".
class _ChatRow extends StatefulWidget {
  const _ChatRow({
    super.key,
    required this.engine,
    required this.entry,
    required this.name,
    required this.nameLine,
    required this.faceColor,
    required this.showTime,
    required this.runStart,
    required this.showName,
    required this.showFace,
    required this.first,
    required this.maxBubble,
    required this.voiceWidth,
    required this.canPlayVoice,
    required this.onBackdrop,
  });

  final JamEngine engine;
  final JamChatEntry entry;

  /// Who wrote it ("You" for this device).
  final String name;

  /// The name line: "Mia", "Theo · Co-host".
  final String nameLine;
  final Color faceColor;
  final bool showTime;

  /// The first of a run: set apart from the run before it.
  final bool runStart;
  final bool showName;
  final bool showFace;
  final bool first;
  final double maxBubble;

  /// A voice bubble's fixed width ([jamVoiceBubbleWidth]).
  final double voiceWidth;

  /// Whether this platform plays voice messages ([JamChatState.canPlayVoice]).
  final bool canPlayVoice;
  final bool onBackdrop;

  @override
  State<_ChatRow> createState() => _ChatRowState();
}

class _ChatRowState extends State<_ChatRow> {
  final MenuController _menu = MenuController();

  JamChatEntry get _entry => widget.entry;

  void _open() {
    JamHaptics.selection();
    _menu.open();
  }

  String _time(DateTime at) => jamClockTime(
    at,
    use24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );

  /// A voice message whose clip this side can describe (its media parsed;
  /// one that did not is shown as its fallback text).
  bool get _isVoice =>
      _entry.kind == ChatMessage.voiceKind && _entry.media != null;

  List<List<JamMenuItem>> _groups() {
    final engine = widget.engine;
    final entry = _entry;
    final text = entry.text;
    final voice = _isVoice;
    // No Copy for a voice message: its text is only the fallback.
    final copy = voice
        ? null
        : JamMenuItem(
            title: JamChatStrings.copy,
            icon: CupertinoIcons.doc_on_doc,
            onPressed: text == null || text.isEmpty
                ? null
                : () => unawaited(Clipboard.setData(ClipboardData(text: text))),
          );
    if (entry.delivery != JamChatDelivery.sent) {
      // Unsent: only this device has it, so Delete just drops it here.
      return [
        if (entry.delivery == JamChatDelivery.failed)
          [
            JamMenuItem(
              title: JamChatStrings.tryAgain,
              icon: CupertinoIcons.arrow_clockwise,
              onPressed: engine.chat.value.canSend
                  ? () => engine.retryChat(entry.key)
                  : null,
            ),
          ],
        ?(copy == null ? null : [copy]),
        [
          JamMenuItem(
            title: JamChatStrings.delete,
            icon: CupertinoIcons.trash,
            destructive: true,
            onPressed: () => engine.discardChat(entry.key),
          ),
        ],
      ];
    }
    final host = engine is JamHostEngine ? engine : null;
    final permissions = engine.permissions;
    final canMute =
        host != null &&
        !entry.mine &&
        entry.from != JamPermissions.hostPeerId &&
        permissions.roleOf(entry.from) != JamRole.cohost &&
        engine.peers.any((p) => p.peerId == entry.from) &&
        permissions
            .capabilitiesOf(entry.from)
            .contains(JamCapability.sendMessages);
    // Guests and co-hosts, on someone else's message (V5, V8): to the host,
    // and on this phone.
    final canReport = !entry.mine && engine.canReport(entry.from);
    final canBlock = !entry.mine && engine.canBlock(entry.from);
    return [
      ?(copy == null ? null : [copy]),
      if (canMute)
        [
          JamMenuItem(
            title: JamChatStrings.muteSender(widget.name),
            icon: CupertinoIcons.chat_bubble_2,
            onPressed: () => _mute(host, entry.from),
          ),
        ],
      if (canReport || canBlock)
        [
          if (canReport)
            jamReportItem(
              title: JamReportStrings.report,
              onReason: (reason) => unawaited(_report(reason)),
            ),
          if (canBlock)
            jamBlockItem(
              name: widget.name,
              onPressed: () => unawaited(_block()),
            ),
        ],
      if (engine.canRemoveChat(entry))
        [
          JamMenuItem(
            title: JamChatStrings.delete,
            icon: CupertinoIcons.trash,
            destructive: true,
            onPressed: () => unawaited(_confirmDelete()),
          ),
        ],
    ];
  }

  Future<void> _report(JamReportReason reason) async {
    final session = context
        .getInheritedWidgetOfExactType<JamSession>()
        ?.notifier;
    JamReportResult result;
    try {
      result = await widget.engine.reportMessage(_entry, reason);
    } catch (e) {
      debugPrint('localjam: report failed: $e');
      result = JamReportResult.notConnected;
    }
    final copy = jamReportResultCopy(result);
    if (copy == null) return;
    session?.notify(
      copy,
      tone: result == JamReportResult.sent
          ? JamNoticeTone.done
          : JamNoticeTone.warning,
    );
  }

  Future<void> _block() async {
    final engine = widget.engine;
    final peerId = _entry.from;
    final name = widget.name;
    // Read now: the block takes this row off the list.
    final session = context
        .getInheritedWidgetOfExactType<JamSession>()
        ?.notifier;
    if (!await jamConfirmBlock(context, name)) return;
    if (!engine.canBlock(peerId)) return;
    JamHaptics.destructive();
    engine.blockPeer(peerId);
    session?.notify(JamReportStrings.blocked(name), tone: JamNoticeTone.done);
  }

  void _mute(JamHostEngine host, String peerId) {
    try {
      host.setPeerCanChat(peerId, false);
    } catch (e) {
      debugPrint('localjam: chat mute failed: $e');
      if (!mounted) return;
      JamSession.read(
        context,
      ).notify(JamChatStrings.actionFailed, tone: JamNoticeTone.error);
    }
  }

  Future<void> _confirmDelete() async {
    final confirmed = await JamDialogs.confirmDestructive(
      context,
      title: JamChatStrings.deleteTitle,
      message: JamChatStrings.deleteBody,
      confirmLabel: JamChatStrings.delete,
      cancelLabel: JamChatStrings.cancel,
    );
    if (!confirmed || !mounted) return;
    JamHaptics.destructive();
    final removed = await widget.engine.removeChat(_entry);
    if (!removed && mounted) {
      JamSession.read(
        context,
      ).notify(JamChatStrings.deleteFailed, tone: JamNoticeTone.error);
    }
  }

  /// What this message's clip is doing, as its bubble shows it.
  JamVoiceBubblePhase _voicePhase(JamVoicePlayback playback) {
    if (!widget.canPlayVoice) return JamVoiceBubblePhase.cannotPlay;
    if (_entry.media?.unavailable ?? false) {
      return JamVoiceBubblePhase.unavailable;
    }
    if (playback.key != _entry.key) return JamVoiceBubblePhase.idle;
    return switch (playback.phase) {
      JamVoicePlaybackPhase.idle => JamVoiceBubblePhase.idle,
      JamVoicePlaybackPhase.loading => JamVoiceBubblePhase.loading,
      JamVoicePlaybackPhase.playing => JamVoiceBubblePhase.playing,
      JamVoicePlaybackPhase.failed => JamVoiceBubblePhase.failed,
    };
  }

  /// Play from the top, or stop: one clip at a time (V21).
  void _toggleVoice(JamVoicePlayback playback) {
    final engine = widget.engine;
    final ours = playback.key == _entry.key;
    if (ours &&
        (playback.phase == JamVoicePlaybackPhase.playing ||
            playback.phase == JamVoicePlaybackPhase.loading)) {
      unawaited(engine.stopVoice());
    } else {
      unawaited(engine.playVoice(_entry));
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = _entry;
    final colors = context.jamColors;
    final mine = entry.mine;
    final unsent = entry.delivery != JamChatDelivery.sent;
    final failed = entry.delivery == JamChatDelivery.failed;
    final known = entry.isKnownKind;
    final text = known
        ? (entry.text ?? '')
        : ((entry.text?.isNotEmpty ?? false)
              ? entry.text!
              : JamChatStrings.unknownKind);

    // Never raspberry: a bubble is not a control (CHAT.md).
    final ground = widget.onBackdrop
        ? (mine ? JamNowPlayingColors.glass : JamNowPlayingColors.segmentTrack)
        : (mine ? colors.fill : colors.elevatedGroupedSurface);
    final at = entry.at;
    final when = at == null ? null : _time(at);
    final status = switch (entry.delivery) {
      JamChatDelivery.sending => ', ${JamChatStrings.sendingSpoken}',
      JamChatDelivery.failed => ', ${JamChatStrings.failedSpoken}',
      JamChatDelivery.sent => '',
    };
    final spoken =
        '${widget.name}${when == null ? '' : ', $when'}: $text$status';

    Widget anchored(
      Widget painted, {
      required String label,
      String? hint,
      VoidCallback? onTap,
    }) => JamMenuAnchor(
      controller: _menu,
      groups: _groups(),
      alignment: mine ? JamMenuAlignment.trailing : JamMenuAlignment.leading,
      // The menu is about this message: say which.
      semanticLabel: label,
      builder: (context, _) => Semantics(
        container: true,
        label: label,
        hint: hint,
        onTap: onTap,
        onLongPress: _open,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          onLongPress: _open,
          child: painted,
        ),
      ),
    );

    final Widget bubble;
    if (_isVoice) {
      final media = entry.media!;
      bubble = ValueListenableBuilder<JamVoicePlayback>(
        valueListenable: widget.engine.voicePlayback,
        builder: (context, playback, _) {
          final phase = _voicePhase(playback);
          final playing =
              phase == JamVoiceBubblePhase.playing ||
              phase == JamVoiceBubblePhase.loading;
          final tappable =
              phase != JamVoiceBubblePhase.unavailable &&
              phase != JamVoiceBubblePhase.cannotPlay;
          VoidCallback? toggle;
          if (tappable) toggle = () => _toggleVoice(playback);
          final label = [
            JamChatStrings.voiceSpoken(
              widget.name,
              ChatText.clipSeconds(media.durationUs),
              mine: mine,
            ),
            if (phase == JamVoiceBubblePhase.unavailable)
              JamChatStrings.voiceUnavailable.toLowerCase(),
            if (phase == JamVoiceBubblePhase.cannotPlay)
              JamChatStrings.voiceCannotPlayHere,
            if (phase == JamVoiceBubblePhase.failed)
              JamChatStrings.voicePlayFailed,
          ].join(', ');
          Widget painted = Container(
            width: widget.voiceWidth,
            padding: const EdgeInsetsDirectional.fromSTEB(
              JamSpace.sm,
              JamSpace.xxs,
              JamSpace.md,
              JamSpace.xxs,
            ),
            constraints: const BoxConstraints(
              minHeight: JamMetrics.hitTarget + JamSpace.xs,
            ),
            alignment: AlignmentDirectional.centerStart,
            decoration: ShapeDecoration(
              color: ground,
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(_kBubbleRadius)),
              ),
            ),
            child: Padding(
              padding: EdgeInsetsDirectional.only(
                start:
                    phase == JamVoiceBubblePhase.unavailable ||
                        phase == JamVoiceBubblePhase.cannotPlay
                    ? JamSpace.xs
                    : 0,
                top:
                    phase == JamVoiceBubblePhase.unavailable ||
                        phase == JamVoiceBubblePhase.cannotPlay
                    ? JamSpace.xs
                    : 0,
                bottom:
                    phase == JamVoiceBubblePhase.failed ||
                        phase == JamVoiceBubblePhase.unavailable ||
                        phase == JamVoiceBubblePhase.cannotPlay
                    ? JamSpace.xs
                    : 0,
              ),
              child: JamVoiceBubble(
                durationUs: media.durationUs,
                positionUs: playback.key == entry.key ? playback.positionUs : 0,
                phase: phase,
                fallbackText: jamChatPreview(entry),
                onToggle: toggle,
              ),
            ),
          );
          if (unsent) painted = Opacity(opacity: 0.6, child: painted);
          return anchored(
            painted,
            label: '$label$status',
            hint: !tappable
                ? null
                : playing
                ? JamChatStrings.voiceStopHint
                : JamChatStrings.voicePlayHint,
            onTap: toggle,
          );
        },
      );
    } else {
      Widget painted = Container(
        constraints: BoxConstraints(maxWidth: widget.maxBubble),
        padding: const EdgeInsets.symmetric(
          horizontal: JamSpace.md,
          vertical: JamSpace.sm,
        ),
        decoration: ShapeDecoration(
          color: ground,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(_kBubbleRadius)),
          ),
        ),
        child: Text(
          text,
          // The message's own direction: Arabic or Hebrew reads from the
          // right in an English room, and the other way round.
          textDirection: jamTextDirectionOf(text),
          style: context.jamBody.copyWith(
            color: known ? colors.label : colors.secondaryLabel,
          ),
        ),
      );
      if (unsent) painted = Opacity(opacity: 0.6, child: painted);
      bubble = anchored(
        painted,
        label: spoken,
        hint: failed ? JamChatStrings.failed : null,
        onTap: failed ? _open : null,
      );
    }

    const faceSize = JamAvatarSize.strip;
    const faceGap = JamSpace.sm;
    final Widget line = mine
        ? Align(alignment: AlignmentDirectional.centerEnd, child: bubble)
        : Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              SizedBox(
                width: faceSize,
                child: widget.showFace
                    ? ExcludeSemantics(
                        child: JamAvatar(
                          name: widget.name,
                          size: faceSize,
                          color: widget.faceColor,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: faceGap),
              Flexible(child: bubble),
            ],
          );

    final children = <Widget>[
      if (widget.showTime && when != null)
        Padding(
          padding: EdgeInsets.only(
            top: widget.first ? JamSpace.xs : JamSpace.md,
            bottom: JamSpace.sm,
          ),
          child: ExcludeSemantics(
            child: Text(
              when,
              textAlign: TextAlign.center,
              style: context.jamCaption1.copyWith(color: colors.secondaryLabel),
            ),
          ),
        )
      else if (widget.runStart && !widget.first)
        const SizedBox(height: JamSpace.sm),
      if (widget.showName)
        Padding(
          padding: const EdgeInsetsDirectional.only(
            start: faceSize + faceGap + JamSpace.md,
            bottom: JamSpace.xxs,
          ),
          child: ExcludeSemantics(
            child: Text(
              widget.nameLine,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.jamFootnote.copyWith(color: colors.secondaryLabel),
            ),
          ),
        ),
      line,
      if (unsent)
        Padding(
          padding: const EdgeInsets.only(top: JamSpace.xxs),
          child: ExcludeSemantics(
            child: failed
                ? Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: JamPressable(
                      onTap: _open,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: JamMetrics.hitTarget,
                        ),
                        child: Align(
                          alignment: AlignmentDirectional.topEnd,
                          widthFactor: 1,
                          heightFactor: 1,
                          child: Text(
                            JamChatStrings.failed,
                            textAlign: TextAlign.end,
                            style: context.jamFootnote.copyWith(
                              color: colors.danger,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : Text(
                    JamChatStrings.sending,
                    textAlign: TextAlign.end,
                    style: context.jamFootnote.copyWith(
                      color: colors.tertiaryLabel,
                    ),
                  ),
          ),
        ),
    ];

    return Padding(
      padding: const EdgeInsets.only(top: JamSpace.xxs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}

/// What the composer needs for voice messages: the engine's recording, the
/// panel's hold, and where the mic's gestures go.
class _VoiceControls {
  const _VoiceControls({
    required this.recording,
    required this.holding,
    required this.cancelArmed,
    required this.onHoldStart,
    required this.onHoldEnd,
    required this.onTooShort,
    required this.onCancelArmed,
  });

  final ValueListenable<JamVoiceRecordingState> recording;
  final bool holding;
  final bool cancelArmed;
  final VoidCallback onHoldStart;
  final ValueChanged<bool> onHoldEnd;
  final VoidCallback onTooShort;
  final ValueChanged<bool> onCancelArmed;
}

/// The composer: the field and Send, or — when the room says no — one line
/// saying why. With an empty draft and voice messages allowed, Send's place
/// holds the mic, and while a note records the row becomes the recording
/// strip (the field kept underneath, so nothing moves).
class _Composer extends StatelessWidget {
  const _Composer({
    required this.state,
    required this.draft,
    required this.focus,
    required this.desktop,
    required this.onSend,
    required this.separator,
    required this.voice,
  });

  final JamChatState state;
  final TextEditingController draft;
  final FocusNode focus;
  final bool desktop;
  final VoidCallback onSend;
  final Color separator;
  final _VoiceControls voice;

  /// Keeps the mic one widget across the swap to the recording strip, so
  /// the finger holding it is never lost.
  static const Key _micKey = ValueKey<String>('jam.chat.mic');

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    final media = MediaQuery.of(context);
    // A phone sheet runs under the keyboard; a form sheet already stands
    // clear of it.
    final keyboard = jamInFormSheet(context) ? 0.0 : media.viewInsets.bottom;
    final bottom =
        (keyboard > media.padding.bottom ? keyboard : media.padding.bottom) +
        JamSpace.sm;

    final blocked = switch (state.sendBlock) {
      JamChatSendBlock.none => null,
      JamChatSendBlock.chatOff => JamChatStrings.chatOff,
      JamChatSendBlock.muted => JamChatStrings.muted,
      JamChatSendBlock.ended => '',
    };
    if (blocked != null) {
      if (blocked.isEmpty) return SizedBox(height: media.padding.bottom);
      return Padding(
        padding: EdgeInsets.fromLTRB(
          JamSpace.page,
          JamSpace.md,
          JamSpace.page,
          bottom + JamSpace.xs,
        ),
        child: Text(
          blocked,
          textAlign: TextAlign.center,
          style: context.jamFootnote.copyWith(color: colors.secondaryLabel),
        ),
      );
    }

    final left = ChatText.charactersLeft(draft.text);
    final canSend = ChatText.normalize(draft.text).isNotEmpty;
    final toggle = media.accessibleNavigation;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        JamSpace.page,
        JamSpace.sm,
        JamSpace.page - JamSpace.xs,
        bottom,
      ),
      child: ValueListenableBuilder<JamVoiceRecordingState>(
        valueListenable: voice.recording,
        builder: (context, recording, _) {
          final active =
              voice.holding || recording.phase != JamVoiceRecordingPhase.idle;
          final showMic = active || (!canSend && state.canSendVoice);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (left <= _kCounterFrom && !active)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    end: JamMetrics.hitTarget + JamSpace.xs,
                    bottom: JamSpace.xs,
                  ),
                  child: Text(
                    JamChatStrings.charactersLeft(left < 0 ? 0 : left),
                    textAlign: TextAlign.end,
                    style: jamTabular(
                      context.jamFootnote,
                    ).copyWith(color: colors.secondaryLabel),
                  ),
                ),
              LayoutBuilder(
                builder: (context, constraints) => Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Stack(
                        alignment: AlignmentDirectional.centerStart,
                        children: [
                          // Kept (and keeping its size and focus) under the
                          // strip, so the row does not move while a note
                          // records.
                          Visibility(
                            visible: !active,
                            maintainState: true,
                            maintainAnimation: true,
                            maintainSize: true,
                            child: JamTextField(
                              controller: draft,
                              focusNode: focus,
                              placeholder: JamChatStrings.placeholder,
                              minLines: 1,
                              maxLines: 5,
                              keyboardType: TextInputType.multiline,
                              textInputAction: desktop
                                  ? TextInputAction.newline
                                  : TextInputAction.send,
                              clearButton: false,
                              inputFormatters: const [_ChatCap()],
                              onSubmitted: (_) => onSend(),
                            ),
                          ),
                          // Over the field, centred on it; taller than it
                          // only when large text wraps the hint (R10).
                          if (active)
                            JamVoiceRecordingStrip(
                              elapsed: recording.elapsed,
                              level: recording.level,
                              cancelArmed: voice.cancelArmed,
                              maxDuration: JamVoiceRecordingState.maxDuration,
                              onCancel: toggle
                                  ? () => voice.onHoldEnd(true)
                                  : null,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: JamSpace.xs),
                    if (showMic)
                      JamVoiceMicButton(
                        key: _micKey,
                        recording: active,
                        toggle: toggle,
                        cancelDistance: jamVoiceCancelDistance(
                          constraints.maxWidth,
                        ),
                        onHoldStart: voice.onHoldStart,
                        onHoldEnd: voice.onHoldEnd,
                        onTooShort: voice.onTooShort,
                        onCancelArmed: voice.onCancelArmed,
                      )
                    else
                      _SendButton(onPressed: canSend ? onSend : null),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Send: a small filled soft rectangle with an arrow, disabled (R8) while
/// there is nothing to send.
class _SendButton extends StatelessWidget {
  const _SendButton({required this.onPressed});

  final VoidCallback? onPressed;

  /// The painted plate inside the 44 pt target.
  static const double _plate = kJamComposerPlate;

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    final enabled = onPressed != null;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: JamChatStrings.send,
      onTap: onPressed,
      excludeSemantics: true,
      child: JamPressable(
        onTap: onPressed,
        pressedOpacity: 0.7,
        child: SizedBox.square(
          dimension: JamMetrics.hitTarget,
          // Its centre on the field's one-line centre, and on its last
          // line as the field grows.
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: enabled ? colors.tintFilled : colors.fill,
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(
                      Radius.circular(JamRadius.buttonSmall),
                    ),
                  ),
                ),
                child: SizedBox.square(
                  dimension: _plate,
                  child: Icon(
                    CupertinoIcons.arrow_up,
                    size: JamIconSize.inline + 2,
                    color: enabled ? colors.onTint : colors.tertiaryLabel,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
