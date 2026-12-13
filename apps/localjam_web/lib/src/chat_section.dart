/// The room chat on the listener page (docs/design/CHAT.md "UI brief — web
/// guest", PROTOCOL.md §6.7): a section after the queue with the newest
/// messages, the composer under them, and the header's chat button with the
/// unread count as plain text. Voice messages (§6.8) play in their bubble
/// ([VoiceBubble]); someone else's message can be reported to the host or
/// its sender blocked from its menu (§6.10, moderation.dart).
///
/// The section tells the room it is on screen ([ListenerRoom.setChatVisible])
/// while the top of its composer — right under the newest message, where
/// the next one lands — is inside the page's viewport and the tab is
/// visible (see [ChatSectionState]'s `_updateVisibility`): a hidden tab
/// (`document.visibilityState`, which the engine reports as
/// [AppLifecycleState.hidden]) or a locked iPhone is not reading. Nothing
/// about the chat is stored: the draft lives in this widget, the messages
/// in the engine, both gone with the jam.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:flutter/services.dart';
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart';

import 'copy_text.dart';
import 'design.dart';
import 'enter_key.dart';
import 'moderation.dart';
import 'room.dart';
import 'voice_bubble.dart';
import 'widgets.dart';

/// The chat's copy, in one place (CHAT.md "UI brief — app (B)", which the
/// page follows in its own tokens).
abstract final class ChatCopy {
  static const String header = 'Chat';
  static const String button = 'Chat';
  static const String emptyTitle = 'No messages yet';
  static const String emptyMessage =
      "Everyone in the jam sees what's written here. It's gone when the jam "
      'ends.';
  static const String placeholder = 'Message';
  static const String send = 'Send';
  static const String sending = 'Sending…';
  static const String notSent = 'Not sent. Tap to try again.';
  static const String unknownKind =
      'This message needs a newer version of LocalJam.';
  static const String chatOff = 'The host turned off chat.';
  static const String muted = 'The host turned off your messages.';
  static const String showEarlier = 'Show earlier';
  static const String copy = 'Copy';
  static const String copied = 'Copied';
  static const String copyFailed = "Couldn't copy";
  static const String delete = 'Delete';
  static const String tryAgain = 'Try again';
  static const String more = 'More';
  static const String deleteTitle = 'Delete message?';
  static const String deleteMessage = "It's removed for everyone in the jam.";
  static const String cancel = 'Cancel';
  static const String host = 'Host';
  static const String cohost = 'Co-host';
  static const String someone = 'Someone';
  static const String you = 'You';
  static const String sendingState = 'sending';
  static const String notSentState = 'not sent';

  /// "12 left", once few are left.
  static String left(int n) => '$n left';

  /// The chat button's label: "Chat", or "Chat, 3 unread".
  static String buttonLabel(int unread) =>
      unread > 0 ? '$button, $unread unread' : button;

  /// The count as the button shows it: "3", "99+".
  static String count(int unread) => unread > 99 ? '99+' : '$unread';
}

/// The page's chat section. [ChatSectionState.reveal] scrolls the newest
/// message and the composer into view (the header's chat button).
class ChatSection extends StatefulWidget {
  const ChatSection({super.key, required this.room});

  final ListenerRoom room;

  /// How many of the newest entries show before "Show earlier".
  static const int shownByDefault = 50;

  /// The counter shows once this few characters are left.
  static const int counterFrom = 50;

  /// Consecutive messages from one sender within this form a run.
  static const Duration runGap = Duration(minutes: 5);

  /// A time line goes before a message this long after the one before.
  static const Duration timeGap = Duration(minutes: 10);

  @override
  State<ChatSection> createState() => ChatSectionState();
}

class ChatSectionState extends State<ChatSection> with WidgetsBindingObserver {
  final TextEditingController _draft = TextEditingController();
  final FocusNode _focus = FocusNode(debugLabel: 'chat composer');
  final GlobalKey _endKey = GlobalKey(debugLabel: 'chat end');

  /// The card's first row: the messages, or the empty line.
  final GlobalKey _contentKey = GlobalKey(debugLabel: 'chat content');
  late final AppLifecycleListener _lifecycle;

  ScrollPosition? _position;
  bool _tabVisible = true;
  bool _reported = false;
  bool _visibilityQueued = false;

  /// Whether the composer (the end of the chat) was in the viewport, even
  /// in part, at the last look: new messages then keep it in view (sticky
  /// bottom), and scrolled away from it they move nothing.
  bool _endOnScreen = false;

  /// Whether any of the chat's card (the messages, the composer) was in the
  /// viewport at the last look. Not the section's top padding or its label:
  /// with only those on screen nobody is reading anything.
  bool _onScreen = false;
  Timer? _stickTimer;
  bool _showAll = false;

  /// The engine's entries at the last look, and their keys: what is new is
  /// what was not there. Not "the last one changed": sent messages come in
  /// id order and this page's unsent ones after them, so another's message
  /// lands *before* a lingering failed one of yours.
  List<JamChatEntry> _previous = const [];
  Set<String> _keys = const {};

  /// How many of the newest show (before "Show earlier"). While you read
  /// mid-chat (the section on screen, its end not) it grows with what
  /// arrives, so nothing slides out from above what you are reading; the
  /// rest of the time the oldest shown makes way for the newest.
  int _window = ChatSection.shownByDefault;

  /// The oldest messages the engine let go (its cap) while you read: still
  /// shown, so the rows under them do not move, until you are back at the
  /// end.
  List<JamChatEntry> _held = const [];

  ListenerRoom get room => widget.room;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tabVisible = _visibleIn(WidgetsBinding.instance.lifecycleState);
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        _tabVisible = _visibleIn(state);
        _updateVisibility();
      },
    );
    _draft.addListener(_onDraft);
    watchEnterKey();
    _seen(room.chat.entries);
  }

  void _seen(List<JamChatEntry> entries) {
    _previous = entries;
    _keys = {for (final e in entries) e.key};
  }

  /// Takes in a new list from the engine: what came, what went, and
  /// whether the end follows.
  void _take(List<JamChatEntry> entries) {
    final added = [
      for (final e in entries)
        if (!_keys.contains(e.key)) e,
    ].length;
    final previous = _previous;
    _seen(entries);
    final reading = _onScreen && !_endOnScreen;
    // The oldest let go to make room (the count did not drop, so nothing
    // was deleted).
    var trimmed = 0;
    while (trimmed < previous.length &&
        !_keys.contains(previous[trimmed].key)) {
      trimmed++;
    }
    if (reading) {
      if (trimmed > 0 && entries.length >= previous.length) {
        _held = [..._held, ...previous.take(trimmed)];
      }
      _window += added;
    } else if (_held.isNotEmpty) {
      // As many go from the top as came in at the bottom.
      _held = _held.sublist(math.min(_held.length, added));
    }
    if (added > 0 && _endOnScreen) {
      // Something new: keep the end in view, as it was.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) reveal(sticky: true);
      });
      // Once more when the field has settled: after a send, the composer
      // clearing scrolls its caret into view, which can cut the end off.
      _stickTimer?.cancel();
      _stickTimer = Timer(const Duration(milliseconds: 350), () {
        if (mounted) reveal(sticky: true);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (!identical(position, _position)) {
      _position?.removeListener(_updateVisibility);
      _position = position?..addListener(_updateVisibility);
    }
  }

  @override
  void didChangeMetrics() => _queueVisibility();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stickTimer?.cancel();
    _lifecycle.dispose();
    _position?.removeListener(_updateVisibility);
    _draft
      ..removeListener(_onDraft)
      ..dispose();
    _focus.dispose();
    if (_reported) {
      // Not now: the room notifies, and its listeners rebuild — not while
      // the tree is being torn down.
      final room = this.room;
      scheduleMicrotask(() => room.setChatVisible(false));
    }
    super.dispose();
  }

  /// A tab in front, focused or not, is visible; hidden, paused (frozen)
  /// and detached are not.
  static bool _visibleIn(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  void _onDraft() {
    if (mounted) setState(() {});
  }

  void _queueVisibility() {
    if (_visibilityQueued) return;
    _visibilityQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityQueued = false;
      if (mounted) _updateVisibility();
    });
  }

  /// Where the chat's card and its end are against the page's viewport, and
  /// whether the chat counts as read.
  ///
  /// It counts as read ([ListenerRoom.setChatVisible]) while the tab is
  /// visible and the top edge of the end (the composer, or the line that
  /// stands in for it) is inside the viewport: the seam between the newest
  /// message and the composer, where the next message lands.
  ///
  /// Not "any part of the section": its box starts with [PageSection]'s
  /// 28 px top padding and the "Chat" label, and a long chat's card starts
  /// with its oldest messages. A page at the top with a 2-song queue showed
  /// 12 px of that blank padding, counted everything as read, and never
  /// showed an unread count. With the seam on screen, the newest message is
  /// right above it in view, and the end is on screen too, so [_take] keeps
  /// whatever arrives in view (sticky bottom): what counts as read is what
  /// the page shows. Anywhere else — the chat below the fold, scrolled up
  /// to older messages, scrolled past it — an arrival lands out of sight,
  /// and it counts until the person comes back to the end (the header's
  /// button takes them there).
  void _updateVisibility() {
    if (!mounted) return;
    var onScreen = false;
    var endOnScreen = false;
    var seamOnScreen = false;
    final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
    final end = _endKey.currentContext?.findRenderObject();
    if (viewport is RenderBox &&
        end is RenderBox &&
        viewport.attached &&
        end.attached &&
        viewport.hasSize &&
        end.hasSize) {
      final top = viewport.localToGlobal(Offset.zero).dy;
      final bottom = top + viewport.size.height;
      final endTop = end.localToGlobal(Offset.zero).dy;
      final endBottom = endTop + end.size.height;
      endOnScreen = endTop < bottom && endBottom > top;
      seamOnScreen = endTop >= top && endTop < bottom;
      final content = _contentKey.currentContext?.findRenderObject();
      final cardTop = content is RenderBox && content.attached
          ? content.localToGlobal(Offset.zero).dy
          : endTop;
      onScreen = cardTop < bottom && endBottom > top;
    }
    _onScreen = onScreen;
    _endOnScreen = endOnScreen;
    final visible = seamOnScreen && _tabVisible;
    if (visible != _reported) {
      _reported = visible;
      room.setChatVisible(visible);
    }
  }

  /// Scrolls the end of the chat (the newest message, the composer) to the
  /// bottom of the viewport. With [sticky], only as far as keeps it there.
  void reveal({bool sticky = false}) {
    final target = _endKey.currentContext;
    if (target == null) return;
    unawaited(
      Scrollable.ensureVisible(
        target,
        alignment: 1,
        alignmentPolicy: sticky
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.explicit,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  bool get _draftSendable =>
      room.chat.canSend && ChatText.normalize(_draft.text).isNotEmpty;

  void _send() {
    if (!_draftSendable) return;
    if (room.sendChat(_draft.text)) _draft.clear();
  }

  /// A phone's or tablet's browser: its Send is the on-screen keyboard's.
  static bool get _softKeyboard =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  /// The keyboard's Send (and a desktop's Enter, which the browser hands
  /// over as the same action). Shift+Enter is a new line instead, and a
  /// hardware Enter that ends an IME composition only commits it.
  ///
  /// The on-screen keyboard's Send key always sends: Gboard keeps the last
  /// word composing until something commits it, so guarding on the
  /// composition there took two presses.
  void _onSubmitted(String _) {
    final value = _draft.value;
    final shift = enterWithShift();
    final composing = enterComposing();
    clearEnterKey();
    if (!_softKeyboard && (value.composing.isValid || composing)) return;
    if (shift) {
      final selection = value.selection.isValid
          ? value.selection
          : TextSelection.collapsed(offset: value.text.length);
      final text = value.text.replaceRange(
        selection.start,
        selection.end,
        '\n',
      );
      if (ChatText.charactersLeft(text) < 0) return;
      _draft.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: selection.start + 1),
      );
      return;
    }
    _send();
  }

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final chat = room.chat;
    if (!identical(chat.entries, _previous)) _take(chat.entries);
    final entries = _held.isEmpty ? chat.entries : [..._held, ...chat.entries];
    _queueVisibility();
    final hidden = _showAll ? 0 : math.max(0, entries.length - _window);
    final shown = hidden == 0 ? entries : entries.sublist(hidden);
    return PageSection(
      header: ChatCopy.header,
      children: [
        KeyedSubtree(
          key: _contentKey,
          child: entries.isEmpty
              ? _empty(c)
              : _ChatList(
                  room: room,
                  entries: shown,
                  onShowEarlier: hidden == 0
                      ? null
                      : () => setState(() => _showAll = true),
                ),
        ),
        KeyedSubtree(key: _endKey, child: _composer(c, chat)),
      ],
    );
  }

  Widget _empty(PageColors c) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
    child: Column(
      children: [
        Text(
          ChatCopy.emptyTitle,
          textAlign: TextAlign.center,
          style: PageType.headline.copyWith(color: c.label),
        ),
        const SizedBox(height: 4),
        Text(
          ChatCopy.emptyMessage,
          textAlign: TextAlign.center,
          style: PageType.footnote.copyWith(color: c.secondaryLabel),
        ),
      ],
    ),
  );

  Widget _composer(PageColors c, JamChatState chat) {
    final String? blocked = switch (chat.sendBlock) {
      JamChatSendBlock.none => null,
      JamChatSendBlock.chatOff => ChatCopy.chatOff,
      JamChatSendBlock.muted => ChatCopy.muted,
      // The terminal page takes over.
      JamChatSendBlock.ended => '',
    };
    if (blocked != null) {
      if (blocked.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Text(
          blocked,
          textAlign: TextAlign.center,
          style: PageType.footnote.copyWith(color: c.secondaryLabel),
        ),
      );
    }
    final left = ChatText.charactersLeft(_draft.text);
    final sendable = _draftSendable;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _draft,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: 5,
                  keyboardType: TextInputType.multiline,
                  // The keyboard's key reads "send" (enterkeyhint); on a
                  // desktop browser Enter sends and Shift+Enter is a line.
                  textInputAction: TextInputAction.send,
                  textCapitalization: TextCapitalization.sentences,
                  inputFormatters: const [ChatLimitFormatter()],
                  onSubmitted: _onSubmitted,
                  // Keep the keyboard up after a send.
                  onEditingComplete: () {},
                  style: PageType.body.copyWith(color: c.label),
                  cursorColor: c.tint,
                  decoration: InputDecoration(
                    hintText: ChatCopy.placeholder,
                    hintStyle: PageType.body.copyWith(color: c.tertiaryLabel),
                    filled: true,
                    fillColor: c.fillSecondary,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              _SendButton(onPressed: sendable ? _send : null),
            ],
          ),
          if (left <= ChatSection.counterFrom)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 52, 0),
              child: Text(
                ChatCopy.left(math.max(0, left)),
                textAlign: TextAlign.end,
                style: PageType.tabular(
                  PageType.footnote.copyWith(
                    color: left <= 0 ? c.danger : c.secondaryLabel,
                  ),
                ),
              ),
            ),
          // The host takes voice messages from this guest, and this page
          // can play them but not record them (no microphone on a
          // plain-http page, V11). Turned off for the room or for this
          // guest, it would point at something they cannot do.
          if (room.voiceMessagesAllowed)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 8, 2),
              child: Text(
                VoiceCopy.recordInApp,
                style: PageType.footnote.copyWith(color: c.secondaryLabel),
              ),
            ),
        ],
      ),
    );
  }
}

/// Stops the draft at the §6.7 cap ([ChatText.charactersLeft]): what would
/// go past it is cut from what was typed or pasted. Deleting always works,
/// and an IME composition is left alone until it is committed (cutting into
/// one breaks Japanese, Chinese and Korean input).
class ChatLimitFormatter extends TextInputFormatter {
  const ChatLimitFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.composing.isValid) return newValue;
    final text = newValue.text;
    if (ChatText.charactersLeft(text) >= 0) return newValue;
    final old = oldValue.text;
    if (text.length <= old.length) return newValue;
    // What was inserted: between the common prefix and suffix.
    var prefix = 0;
    final most = math.min(old.length, text.length);
    while (prefix < most && old.codeUnitAt(prefix) == text.codeUnitAt(prefix)) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < most - prefix &&
        old.codeUnitAt(old.length - 1 - suffix) ==
            text.codeUnitAt(text.length - 1 - suffix)) {
      suffix++;
    }
    // Never split a surrogate pair at the seams.
    bool high(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
    bool low(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
    if (prefix > 0 && high(text.codeUnitAt(prefix - 1))) prefix--;
    if (suffix > 0 && low(text.codeUnitAt(text.length - suffix))) suffix--;
    final before = text.substring(0, prefix);
    final after = text.substring(text.length - suffix);
    final inserted = text.substring(prefix, text.length - suffix).characters;
    // The most clusters of the insertion that still fit.
    var lo = 0;
    var hi = inserted.length;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      final candidate = '$before${inserted.take(mid)}$after';
      if (ChatText.charactersLeft(candidate) >= 0) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    if (lo == 0) return oldValue;
    final kept = inserted.take(lo).toString();
    return TextEditingValue(
      text: '$before$kept$after',
      selection: TextSelection.collapsed(offset: before.length + kept.length),
    );
  }
}

/// The composer's send button: a small filled circle with an arrow, gray
/// while there is nothing to send.
class _SendButton extends StatelessWidget {
  const _SendButton({required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final enabled = onPressed != null;
    return Semantics(
      button: true,
      enabled: enabled,
      label: ChatCopy.send,
      onTap: onPressed,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Center(
            // Raspberry only while it can be tapped; gray until then, as
            // in the app.
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: enabled ? c.tintFilled : c.fill,
                shape: BoxShape.circle,
              ),
              child: Icon(
                CupertinoIcons.arrow_up,
                size: 18,
                color: enabled ? c.onTint : c.tertiaryLabel,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The header's chat button: the glyph, then the unread count as text (no
/// badge, no dot).
class ChatButton extends StatefulWidget {
  const ChatButton({super.key, required this.unread, required this.onPressed});

  final int unread;
  final VoidCallback onPressed;

  @override
  State<ChatButton> createState() => _ChatButtonState();
}

class _ChatButtonState extends State<ChatButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final unread = widget.unread;
    return Semantics(
      button: true,
      label: ChatCopy.buttonLabel(unread),
      hint: ChatCopy.emptyMessage,
      onTap: widget.onPressed,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapCancel: () => setState(() => _pressed = false),
        onTapUp: (_) => setState(() => _pressed = false),
        onTap: widget.onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          child: Opacity(
            opacity: _pressed ? 0.6 : 1,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(CupertinoIcons.chat_bubble_2, size: 26, color: c.tint),
                  if (unread > 0) ...[
                    const SizedBox(width: 4),
                    Text(
                      ChatCopy.count(unread),
                      style: PageType.tabular(
                        PageType.subheadline.copyWith(
                          color: c.tint,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The messages, oldest first: time lines, name lines, runs.
class _ChatList extends StatelessWidget {
  const _ChatList({
    required this.room,
    required this.entries,
    required this.onShowEarlier,
  });

  final ListenerRoom room;
  final List<JamChatEntry> entries;
  final VoidCallback? onShowEarlier;

  /// The name rule (CHAT.md): the live roster name for a sender still
  /// here ([chatRosterNames], "Sam 2" and all), else the snapshot, else
  /// "Host" for the host, else "Someone".
  String _nameOf(JamChatEntry e, Map<String, String?> live) {
    final name = live[e.from];
    if (name != null) return name;
    final snapshot = e.name.trim();
    if (snapshot.isNotEmpty) return snapshot;
    return e.from == JamPermissions.hostPeerId
        ? ChatCopy.host
        : ChatCopy.someone;
  }

  /// "Mia · Host", "Sam · Co-host" — by the permission document, never by
  /// name.
  String _nameLine(JamChatEntry e, String name) {
    final role = room.roleOf(e.from);
    return switch (role) {
      JamRole.host => name == ChatCopy.host ? name : '$name · ${ChatCopy.host}',
      JamRole.cohost => '$name · ${ChatCopy.cohost}',
      JamRole.guest => name,
    };
  }

  static bool _sameRun(JamChatEntry a, JamChatEntry b) {
    if (a.from != b.from || a.mine != b.mine) return false;
    final at = a.at;
    final bt = b.at;
    if (at == null || bt == null) return true;
    return bt.difference(at) < ChatSection.runGap;
  }

  static bool _timeLineBefore(JamChatEntry? previous, JamChatEntry e) {
    final at = e.at;
    if (at == null) return false;
    final before = previous?.at;
    return before == null || at.difference(before) >= ChatSection.timeGap;
  }

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final localizations = MaterialLocalizations.of(context);
    final h24 = MediaQuery.alwaysUse24HourFormatOf(context);
    String timeOf(DateTime at) => localizations.formatTimeOfDay(
      TimeOfDay.fromDateTime(at),
      alwaysUse24HourFormat: h24,
    );
    final live = chatRosterNames(room);
    final rows = <Widget>[];
    if (onShowEarlier != null) {
      rows.add(
        Center(
          child: PageButton(
            label: ChatCopy.showEarlier,
            style: PageButtonStyle.plain,
            onPressed: onShowEarlier,
          ),
        ),
      );
    }
    final timeLines = [
      for (var i = 0; i < entries.length; i++)
        _timeLineBefore(i == 0 ? null : entries[i - 1], entries[i]),
    ];
    bool startsRun(int i) =>
        i == 0 || timeLines[i] || !_sameRun(entries[i - 1], entries[i]);
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final first = startsRun(i);
      final lastOfRun = i == entries.length - 1 || startsRun(i + 1);
      if (timeLines[i]) {
        rows.add(
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 4 : 12, bottom: 4),
            child: Text(
              timeOf(e.at!),
              textAlign: TextAlign.center,
              style: PageType.caption.copyWith(color: c.secondaryLabel),
            ),
          ),
        );
      } else if (first && i > 0) {
        rows.add(const SizedBox(height: 8));
      }
      final name = _nameOf(e, live);
      rows.add(
        _BubbleRow(
          key: ValueKey(e.key),
          room: room,
          entry: e,
          name: name,
          nameLine: !e.mine && first ? _nameLine(e, name) : null,
          showFace: !e.mine && lastOfRun,
          time: e.at == null ? null : timeOf(e.at!),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );
  }
}

/// Everyone in [room] by peer id, named as the app names them (CHAT.md
/// name rule, the app's RB-19): the host keeps the plain name, then the
/// others take theirs in peer-id order — an order every phone in the jam
/// agrees on — so the second "Sam" is "Sam 2" here and on every phone. A
/// person who shared no name maps to null (the message's own name, then
/// "Someone", stands in).
Map<String, String?> chatRosterNames(ListenerRoom room) {
  final host = room.hostPeer?.clientName.trim() ?? '';
  final raw = <String, String>{
    JamPermissions.hostPeerId: host.isEmpty ? ChatCopy.host : host,
    room.selfPeerId: room.myName.trim(),
    for (final peer in room.peers) peer.peerId: peer.clientName.trim(),
  };
  final others = [
    for (final id in raw.keys)
      if (id != JamPermissions.hostPeerId) id,
  ]..sort();
  final order = [JamPermissions.hostPeerId, ...others];
  final out = <String, String?>{};
  final seen = <String, int>{};
  final taken = raw.values.toSet();
  for (final id in order) {
    final name = raw[id]!;
    if (name.isEmpty) {
      out[id] = null;
      continue;
    }
    final n = (seen[name] ?? 0) + 1;
    seen[name] = n;
    if (n == 1) {
      out[id] = name;
      continue;
    }
    var k = n;
    var candidate = '$name $k';
    while (taken.contains(candidate)) {
      candidate = '$name ${++k}';
    }
    taken.add(candidate);
    out[id] = candidate;
  }
  return out;
}

/// The direction [text] reads in, by its first strong character (the
/// Unicode bidi rule, P2–P3): right-to-left for Hebrew, Arabic and the
/// scripts beside them, left-to-right for any other letter, and null — the
/// page's direction — when it has no letter at all ("👍", "1:30").
TextDirection? chatTextDirectionOf(String text) {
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

/// One message: a face (others, last of a run), the name line (others,
/// first of a run), the bubble, and for this page's unsent ones the state
/// line. Tapping it (or a long-press) opens its menu; a mouse hovering it
/// shows "•••" too (no hover-only affordance: a tap works everywhere). A
/// voice message's play button plays instead.
class _BubbleRow extends StatefulWidget {
  const _BubbleRow({
    super.key,
    required this.room,
    required this.entry,
    required this.name,
    required this.nameLine,
    required this.showFace,
    required this.time,
  });

  final ListenerRoom room;
  final JamChatEntry entry;
  final String name;
  final String? nameLine;
  final bool showFace;
  final String? time;

  static const double face = 24;
  static const double faceGap = 8;

  @override
  State<_BubbleRow> createState() => _BubbleRowState();
}

class _BubbleRowState extends State<_BubbleRow> {
  final GlobalKey _bubbleKey = GlobalKey();
  bool _hovered = false;
  bool _pressed = false;

  /// "Copied" (or that it could not), for a moment after Copy.
  String? _copyNote;
  Timer? _copyNoteTimer;

  @override
  void dispose() {
    _copyNoteTimer?.cancel();
    super.dispose();
  }

  /// Copies inside the tap (the browser wants the gesture), then says so.
  void _copy(String text) {
    unawaited(
      copyText(text).then((copied) {
        if (!mounted) return;
        final note = copied ? ChatCopy.copied : ChatCopy.copyFailed;
        setState(() => _copyNote = note);
        // The row is one node: say it rather than show it alone.
        unawaited(
          SemanticsService.sendAnnouncement(
            View.of(context),
            note,
            Directionality.of(context),
          ),
        );
        _copyNoteTimer?.cancel();
        _copyNoteTimer = Timer(const Duration(milliseconds: 1500), () {
          if (mounted) setState(() => _copyNote = null);
        });
      }),
    );
  }

  JamChatEntry get entry => widget.entry;

  /// How a voice message shows here, or null for text (and for a voice
  /// message whose media did not parse: its fallback text stands in).
  _Voice? get _voice {
    final media = entry.isVoice ? entry.media : null;
    if (media == null) return null;
    if (media.unavailable) return _Voice.unavailable;
    if (!widget.room.chat.canPlayVoice ||
        media.mime != ChatAttachment.voiceMime) {
      return _Voice.cantPlay;
    }
    return _Voice.playable;
  }

  String get _semantics {
    final who = entry.mine ? ChatCopy.you : widget.name;
    final media = entry.isVoice ? entry.media : null;
    final String text;
    if (media != null) {
      text = media.unavailable
          ? VoiceCopy.spokenUnavailable
          : VoiceCopy.spoken(media.durationUs);
    } else {
      text = entry.isKnownKind
          ? entry.text ?? ''
          : entry.text ?? ChatCopy.unknownKind;
    }
    final time = widget.time;
    final state = switch (entry.delivery) {
      JamChatDelivery.sending => ', ${ChatCopy.sendingState}',
      JamChatDelivery.failed => ', ${ChatCopy.notSentState}',
      JamChatDelivery.sent => '',
    };
    return time == null ? '$who: $text$state' : '$who, $time: $text$state';
  }

  Future<void> _openMenu() async {
    final room = widget.room;
    final c = colorsOf(context);
    final text = entry.text;
    // An action that opens a dialog runs after the menu has gone, and only
    // while this bubble is still here.
    void later(Future<void> Function() action) => scheduleMicrotask(() {
      if (mounted) unawaited(action());
    });
    final items = <PopupMenuEntry<void>>[];
    if (entry.delivery == JamChatDelivery.failed) {
      items
        ..add(
          pageMenuItem(
            context,
            ChatCopy.tryAgain,
            () => room.retryChat(entry.key),
            // Not while the room says no (chat off, muted): as in the app.
            enabled: room.chat.canSend,
          ),
        )
        ..add(
          pageMenuItem(
            context,
            ChatCopy.delete,
            () => room.discardChat(entry.key),
            ink: c.danger,
          ),
        );
    } else {
      // No Copy for a voice message (VOICE.md "Voice bubble").
      if (!entry.isVoice && text != null && text.isNotEmpty) {
        // Copied inside the tap: the browser wants the gesture.
        items.add(pageMenuItem(context, ChatCopy.copy, () => _copy(text)));
      }
      if (room.canRemoveChat(entry)) {
        final target = entry;
        items.add(
          pageMenuItem(context, ChatCopy.delete, () {
            later(() async {
              if (await confirmChatDelete(context)) {
                await room.removeChat(target);
              }
            });
          }, ink: c.danger),
        );
      }
      // Someone else's sent message: report it to the host, or block them
      // (§6.10; never the host, VOICE.md V8).
      final from = entry.from;
      final name = widget.name;
      if (!entry.mine) {
        final target = entry;
        if (entry.id != null && room.canReport(from)) {
          items.add(
            pageMenuItem(context, ModerationCopy.report, () {
              later(
                () => reportFlow(
                  context,
                  (reason) => room.reportMessage(target, reason),
                ),
              );
            }),
          );
        }
        if (room.canBlock(from)) {
          items.add(
            pageMenuItem(context, ModerationCopy.block(name), () {
              later(() => blockFlow(context, room, from, name));
            }, ink: c.danger),
          );
        }
      }
    }
    await showPageMenu(context, _bubbleKey, items);
  }

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final mine = entry.mine;
    final unsent = entry.delivery != JamChatDelivery.sent;
    final known = entry.isKnownKind;
    final text = known ? entry.text ?? '' : entry.text ?? ChatCopy.unknownKind;
    final voice = _voice;
    final ground = _pressed
        ? Color.alphaBlend(
            c.fill.withValues(alpha: 0.6),
            mine ? c.bubbleMine : c.bubble,
          )
        : mine
        ? c.bubbleMine
        : c.bubble;
    final bubble = LayoutBuilder(
      builder: (context, constraints) {
        if (voice == _Voice.playable) {
          // Fixed width: 240, or 70 % of the room there is.
          return Opacity(
            opacity: unsent ? 0.6 : 1,
            child: KeyedSubtree(
              key: _bubbleKey,
              child: VoiceBubble(
                room: widget.room,
                entry: entry,
                width: math.min(
                  VoiceBubble.maxWidth,
                  constraints.maxWidth * 0.7,
                ),
                color: ground,
                label: _semantics,
                onMenu: _openMenu,
              ),
            ),
          );
        }
        final Widget content = switch (voice) {
          _Voice.unavailable => Text(
            VoiceCopy.unavailable,
            style: PageType.body.copyWith(color: c.secondaryLabel),
          ),
          _Voice.cantPlay => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                text,
                textDirection: chatTextDirectionOf(text),
                style: PageType.body.copyWith(color: c.label),
              ),
              const SizedBox(height: 2),
              Text(
                VoiceCopy.cantPlayHere,
                style: PageType.footnote.copyWith(color: c.secondaryLabel),
              ),
            ],
          ),
          // Plain text, never markup (§6.7), in its own direction.
          _ => Text(
            text,
            textDirection: chatTextDirectionOf(text),
            style: PageType.body.copyWith(
              color: entry.isKnownKind ? c.label : c.secondaryLabel,
            ),
          ),
        };
        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.75),
          child: Opacity(
            opacity: unsent ? 0.6 : 1,
            child: Container(
              key: _bubbleKey,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: ground,
                borderRadius: BorderRadius.circular(16),
              ),
              child: content,
            ),
          ),
        );
      },
    );
    final more = AnimatedOpacity(
      duration: const Duration(milliseconds: 120),
      opacity: _hovered ? 1 : 0,
      child: IgnorePointer(
        ignoring: !_hovered,
        child: ExcludeSemantics(
          child: PageIconButton(
            icon: CupertinoIcons.ellipsis,
            label: ChatCopy.more,
            size: 16,
            color: c.secondaryLabel,
            onPressed: _openMenu,
          ),
        ),
      ),
    );
    final line = Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisAlignment: mine ? MainAxisAlignment.end : MainAxisAlignment.start,
      children: [
        if (!mine) ...[
          SizedBox(
            width: _BubbleRow.face,
            child: widget.showFace
                ? Avatar(name: widget.name, size: _BubbleRow.face)
                : null,
          ),
          const SizedBox(width: _BubbleRow.faceGap),
        ],
        if (mine) more,
        Flexible(child: bubble),
        if (!mine) more,
      ],
    );
    final delivery = switch (entry.delivery) {
      JamChatDelivery.sending => Text(
        ChatCopy.sending,
        style: PageType.footnote.copyWith(color: c.tertiaryLabel),
      ),
      JamChatDelivery.failed => Text(
        ChatCopy.notSent,
        style: PageType.footnote.copyWith(color: c.danger),
      ),
      JamChatDelivery.sent => null,
    };
    final note = _copyNote;
    // The name, the state and the note are in the bubble's label already.
    final column = Column(
      crossAxisAlignment: mine
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        if (widget.nameLine != null)
          ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                start: _BubbleRow.face + _BubbleRow.faceGap + 4,
                bottom: 2,
              ),
              child: Text(
                widget.nameLine!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PageType.footnote.copyWith(color: c.secondaryLabel),
              ),
            ),
          ),
        line,
        if (delivery != null)
          ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: delivery,
            ),
          ),
        if (note != null)
          ExcludeSemantics(
            child: Padding(
              padding: EdgeInsetsDirectional.only(
                top: 2,
                start: mine ? 0 : _BubbleRow.face + _BubbleRow.faceGap + 4,
              ),
              child: Text(
                note,
                style: PageType.footnote.copyWith(color: c.secondaryLabel),
              ),
            ),
          ),
      ],
    );
    final gestures = MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapCancel: () => setState(() => _pressed = false),
        onTapUp: (_) => setState(() => _pressed = false),
        onTap: _openMenu,
        onLongPress: _openMenu,
        child: column,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      // One node for screen readers — who, when, what — that opens the
      // menu; a playable voice message is two (its play button, and the
      // message), so a button never sits inside a button.
      child: voice == _Voice.playable
          ? Semantics(
              container: true,
              explicitChildNodes: true,
              child: gestures,
            )
          : Semantics(
              container: true,
              button: true,
              label: _semantics,
              onTap: _openMenu,
              excludeSemantics: true,
              child: gestures,
            ),
    );
  }
}

/// How a voice message shows on this page.
enum _Voice {
  /// The play button, the track and the length.
  playable,

  /// The host no longer holds it (its store let it go): "No longer
  /// available", nothing to tap.
  unavailable,

  /// This browser cannot play it: the fallback text, and why.
  cantPlay,
}

/// "Delete message?" — true when the person confirmed.
Future<bool> confirmChatDelete(BuildContext context) => showPageConfirm(
  context,
  title: ChatCopy.deleteTitle,
  message: ChatCopy.deleteMessage,
  confirm: ChatCopy.delete,
  cancel: ChatCopy.cancel,
);
