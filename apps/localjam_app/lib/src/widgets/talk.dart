/// Talk (VOICE.md, "Talk"): hold a button in the Now Playing footer and
/// speak to the whole room over the music.
///
/// * [JamTalkButton] — the footer's Talk glyph: hold (≥ 150 ms) to talk,
///   release to stop. Raspberry fills its plate while it is held — at 60 %
///   while the host has not answered, full once you are talking. Drawn
///   disabled (R8) but still pressable when the floor is full or the host
///   turned Talk off, so a press can say why.
/// * [JamTalkBanner] — who is talking, on the room banner's surface above
///   the player: "Mia is talking", or your own "Talking… 0:12". With a
///   menu on a tap (Block and Report, or the host's actions).
///
/// Engine-free: the room maps the engine's Talk state onto these. No Talk
/// UI off the room screen.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import '../design/motion.dart';
import '../design/tokens.dart';
import 'menu.dart';
import 'pressable.dart';
import 'room_banner.dart';
import 'voice_recorder.dart' show jamVoiceClock;

/// Everything Talk says.
abstract final class JamTalkStrings {
  /// The footer button's name.
  static const String button = 'Talk';

  /// What a screen reader calls it, and how it works.
  static const String buttonLabel = 'Talk to everyone';
  static const String buttonHint = 'Hold to talk';

  /// The button as a toggle, with a screen reader on.
  static const String toggleHint =
      'Double-tap to start talking, double-tap again to stop';
  static const String toggleStopHint = 'Double-tap to stop talking';

  /// A tap too short to talk.
  static const String holdToTalk = 'Hold to talk to everyone.';

  static const String waiting = 'Waiting to talk…';
  static String talking(String elapsed) => 'Talking… $elapsed';
  static String talkingWithLeft(String elapsed, int left) =>
      'Talking… $elapsed · ${left == 1 ? '1 second left' : '$left seconds left'}';

  /// Your own turn as a screen reader hears it: said once, without the
  /// clock, so the banner does not speak every second over your own Talk.
  static const String talkingSpoken = 'Talking';

  /// Who is talking, named the way the room names them.
  static String isTalking(List<String> names) => switch (names.length) {
    0 => '',
    1 => '${names.single} is talking',
    _ =>
      '${names.sublist(0, names.length - 1).join(', ')} and ${names.last} '
          'are talking',
  };

  static const String floorFull = 'Someone else is talking.';
  static const String talkOff = 'The host turned off Talk.';
  static const String talkMuted = 'The host turned off Talk for you.';
  static const String inCall = 'You can’t talk during a call.';
  static const String couldNotStart = 'Couldn’t start Talk. Try again.';
  static const String timeLimit = 'You can talk for up to a minute at a time.';
  static const String disconnected = 'Talk stopped: connection lost.';
  static const String stopped = 'Talk stopped.';

  /// The host's banner menu.
  static String turnOffFor(String name) => 'Turn off Talk for $name';
  static String remove(String name) => 'Remove $name from jam';

  /// The banner's menu, named for a screen reader.
  static const String menuLabel = 'People talking';
}

/// How long Talk must be held before it asks for the floor.
const Duration kJamTalkHoldDelay = Duration(milliseconds: 150);

/// The last stretch of a hold in which the banner says what is left.
const Duration kJamTalkCountdown = Duration(seconds: 10);

/// What the Talk banner says, or null for no banner:
///
/// * your own turn first — "Waiting to talk…" while [requesting], then
///   "Talking… 0:12" ([talkingFor]), with what is left of [maxHold] in its
///   last ten seconds;
/// * otherwise the people you can hear ([audible]: not you, never anyone
///   you blocked) — "Mia is talking", "Mia and Theo are talking"; nothing
///   when only blocked people talk.
String? jamTalkBannerMessage({
  required bool requesting,
  required Duration? talkingFor,
  required List<String> audible,
  Duration maxHold = const Duration(minutes: 1),
}) {
  if (talkingFor != null) {
    final elapsed = jamVoiceClock(talkingFor);
    final left = maxHold - talkingFor;
    if (!left.isNegative && left <= kJamTalkCountdown) {
      final seconds = (left.inMilliseconds / 1000).ceil();
      if (seconds > 0) return JamTalkStrings.talkingWithLeft(elapsed, seconds);
    }
    return JamTalkStrings.talking(elapsed);
  }
  if (requesting) return JamTalkStrings.waiting;
  if (audible.isEmpty) return null;
  return JamTalkStrings.isTalking(audible);
}

/// How the Talk button looks.
enum JamTalkButtonLook {
  /// Ready: a bare footer glyph.
  idle,

  /// Pressable but drawn disabled (R8): the floor is full, or the host
  /// turned Talk off. A press says why ([JamTalkButton.onUnavailable]).
  unavailable,

  /// Held, waiting for the host: raspberry at 60 %.
  requesting,

  /// Held and talking: full raspberry.
  talking,
}

/// The footer's Talk glyph (VOICE.md, "Talk"): the footer icons' 34 pt
/// soft-rectangle plate inside a 44 pt target, beside Chat.
class JamTalkButton extends StatefulWidget {
  const JamTalkButton({
    super.key,
    required this.look,
    required this.onHoldStart,
    required this.onHoldEnd,
    required this.onTooShort,
    required this.onUnavailable,
    this.toggle = false,
  });

  final JamTalkButtonLook look;

  /// Held for [kJamTalkHoldDelay].
  final VoidCallback onHoldStart;

  /// Let go (or the system took the touch).
  final VoidCallback onHoldEnd;

  /// A shorter tap.
  final VoidCallback onTooShort;

  /// Any press while [look] is [JamTalkButtonLook.unavailable].
  final VoidCallback onUnavailable;

  /// A screen reader is on (`MediaQuery.accessibleNavigation`): activate
  /// to start talking ([onHoldStart]), activate again to stop
  /// ([onHoldEnd]). No hold.
  final bool toggle;

  /// The plate, as the other footer icons draw theirs.
  static const double plate = 34;

  @override
  State<JamTalkButton> createState() => _JamTalkButtonState();
}

class _JamTalkButtonState extends State<JamTalkButton> {
  bool _holding = false;
  int? _pointer;

  bool get _unavailable => widget.look == JamTalkButtonLook.unavailable;

  void _start() {
    if (_unavailable) {
      widget.onUnavailable();
      return;
    }
    setState(() => _holding = true);
    widget.onHoldStart();
  }

  void _end() {
    if (!_holding) return;
    setState(() => _holding = false);
    widget.onHoldEnd();
  }

  void _tap() {
    if (_unavailable) {
      widget.onUnavailable();
    } else {
      widget.onTooShort();
    }
  }

  /// Asking or talking: what the toggle's next activation stops.
  bool get _on =>
      widget.look == JamTalkButtonLook.requesting ||
      widget.look == JamTalkButtonLook.talking;

  /// The screen reader's activation: the room's own state says which way,
  /// so a Talk the minute (or the host) ended starts again next time.
  void _toggle() {
    if (_on) {
      _holding = false;
      widget.onHoldEnd();
    } else if (_unavailable) {
      widget.onUnavailable();
    } else {
      _holding = true;
      widget.onHoldStart();
    }
  }

  @override
  void didUpdateWidget(JamTalkButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A toggled Talk that ended by itself is not this button's to end.
    if (widget.toggle &&
        !_on &&
        (oldWidget.look == JamTalkButtonLook.requesting ||
            oldWidget.look == JamTalkButtonLook.talking)) {
      _holding = false;
    }
    // The light haptic at the grant (VOICE.md).
    if (widget.look == JamTalkButtonLook.talking &&
        oldWidget.look != JamTalkButtonLook.talking) {
      HapticFeedback.lightImpact();
    }
  }

  @override
  void dispose() {
    // Gone under the finger (the room closed with the other hand): the
    // hold ends here, or the microphone would stay live with nothing on
    // screen. Once the tree is torn down, not while it is.
    if (_holding) {
      _holding = false;
      scheduleMicrotask(widget.onHoldEnd);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = jamReducedMotion(context);
    final colors = context.jamColors;
    final look = widget.look;
    final fill = switch (look) {
      JamTalkButtonLook.talking => colors.tintFilled,
      JamTalkButtonLook.requesting => colors.tintFilled.withValues(alpha: 0.6),
      JamTalkButtonLook.idle ||
      JamTalkButtonLook.unavailable => JamNowPlayingColors.clear,
    };
    final glyph = switch (look) {
      JamTalkButtonLook.talking ||
      JamTalkButtonLook.requesting => JamNowPlayingColors.text,
      JamTalkButtonLook.idle => JamNowPlayingColors.secondary,
      JamTalkButtonLook.unavailable => JamNowPlayingColors.tertiary,
    };

    final box = SizedBox.square(
      dimension: JamMetrics.hitTarget,
      child: Center(
        child: AnimatedContainer(
          duration: reduced ? Duration.zero : JamDuration.fast,
          curve: JamCurve.standard,
          width: JamTalkButton.plate,
          height: JamTalkButton.plate,
          decoration: ShapeDecoration(
            color: fill,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(JamRadius.md)),
            ),
          ),
          child: Icon(
            look == JamTalkButtonLook.talking
                ? CupertinoIcons.mic_fill
                : CupertinoIcons.mic,
            size: JamIconSize.row,
            color: glyph,
          ),
        ),
      ),
    );

    final toggle = widget.toggle;
    return Semantics(
      container: true,
      button: true,
      enabled: !_unavailable,
      toggled: toggle ? _on : null,
      label: JamTalkStrings.buttonLabel,
      hint: !toggle
          ? JamTalkStrings.buttonHint
          : _on
          ? JamTalkStrings.toggleStopHint
          : JamTalkStrings.toggleHint,
      onTap: toggle ? _toggle : _tap,
      excludeSemantics: true,
      child: toggle
          ? GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggle,
              child: box,
            )
          : _hold(box),
    );
  }

  Widget _hold(Widget box) => Listener(
    // The holding finger is the one watched: a second one landing on
    // the button is not.
    onPointerDown: (e) {
      if (!_holding) _pointer = e.pointer;
    },
    onPointerCancel: (e) {
      if (e.pointer == _pointer) _end();
    },
    child: RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        LongPressGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(
                duration: kJamTalkHoldDelay,
                debugOwner: this,
              ),
              (r) => r
                ..onLongPressStart = ((_) => _start())
                ..onLongPressEnd = ((_) => _end()),
            ),
        TapGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(debugOwner: this),
              (r) => r..onTap = _tap,
            ),
      },
      child: box,
    ),
  );
}

/// Who is talking, on the room banner's surface above the player, with the
/// same motion. With [groups], a tap opens them as a menu (Block and Report
/// for each named talker; the host's "Turn off Talk for Mia" and "Remove
/// Mia from jam").
class JamTalkBanner extends StatefulWidget {
  const JamTalkBanner({
    super.key,
    required this.message,
    this.groups,
    this.spokenMessage,
  });

  final String message;
  final List<List<JamMenuItem>>? groups;

  /// What the banner's polite live region says, when not [message]: your
  /// own turn is "Talking" ([JamTalkStrings.talkingSpoken]) while the
  /// banner's clock moves on, so it is announced once, not every second.
  final String? spokenMessage;

  @override
  State<JamTalkBanner> createState() => _JamTalkBannerState();
}

class _JamTalkBannerState extends State<JamTalkBanner> {
  final MenuController _menu = MenuController();

  @override
  Widget build(BuildContext context) {
    Widget banner = JamRoomBanner(
      icon: CupertinoIcons.waveform,
      message: widget.message,
    );
    final spoken = widget.spokenMessage;
    if (spoken != null) {
      banner = Semantics(
        container: true,
        liveRegion: true,
        label: spoken,
        excludeSemantics: true,
        child: banner,
      );
    }
    final groups = widget.groups;
    if (groups == null || groups.isEmpty) return banner;
    return JamMenuAnchor(
      controller: _menu,
      groups: groups,
      alignment: JamMenuAlignment.leading,
      semanticLabel: JamTalkStrings.menuLabel,
      builder: (context, controller) => Semantics(
        button: true,
        onTap: () => controller.open(),
        child: JamPressable(
          onTap: () {
            JamHaptics.selection();
            controller.isOpen ? controller.close() : controller.open();
          },
          child: banner,
        ),
      ),
    );
  }
}
