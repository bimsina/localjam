/// Recording a voice message in the chat composer (VOICE.md, "Composer:
/// recording a voice message"): hold the mic to record, release to send,
/// slide toward the field to cancel. No lock (V22).
///
/// * [JamVoiceMicButton] — the mic in Send's place while the draft is
///   empty: the gestures, and nothing else. It says what the finger did
///   ([JamVoiceMicButton.onHoldStart], [JamVoiceMicButton.onHoldEnd],
///   [JamVoiceMicButton.onTooShort]); whoever holds the engine decides
///   what that means.
/// * [JamVoiceRecordingStrip] — what the composer row becomes while a note
///   records: the time (and, in the last ten seconds, what is left), a
///   level meter in label colour — never raspberry, a meter is not a
///   control — and "‹ Slide to cancel".
///
/// Engine-free: the panel maps the engine's recording state onto these.
library;

import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import '../design/motion.dart';
import '../design/tokens.dart';
import '../design/typography.dart';
import 'buttons.dart';
import 'chat_sheet.dart' show JamChatStrings;

/// How long the mic must be held before it records (V22): a shorter touch
/// is a tap, and says how it works.
const Duration kJamVoiceHoldDelay = Duration(milliseconds: 250);

/// How far the finger slides toward the field before a release cancels:
/// 96 pt, or 35 % of the composer row if that is less.
const double kJamVoiceCancelSlide = 96;
const double kJamVoiceCancelShare = 0.35;

/// The last stretch of a note in which the strip says what is left.
const Duration kJamVoiceCountdown = Duration(seconds: 10);

/// The longest note (V12): at this, the engine sends it by itself.
const Duration kJamVoiceMaxDuration = Duration(minutes: 2);

/// How far [rowWidth]'s composer lets the finger slide before cancelling.
double jamVoiceCancelDistance(double rowWidth) =>
    math.min(kJamVoiceCancelSlide, rowWidth * kJamVoiceCancelShare);

/// "0:12", "2:00": a clip's length or a recording's time, in whole seconds
/// (floored, so a counter ticks on the second).
String jamVoiceClock(Duration d) {
  final seconds = d.isNegative ? 0 : d.inSeconds;
  final m = seconds ~/ 60;
  final s = seconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// The composer's mic: a small filled soft rectangle in Send's place, the
/// same size, raspberry (it is a control).
///
/// * Held for [kJamVoiceHoldDelay]: [onHoldStart], a light haptic, and the
///   plate grows to 1.2× under the finger.
/// * Released: [onHoldEnd] with whether the finger had slid past
///   [cancelDistance] toward the field ("Release to cancel"); sliding back
///   re-arms send. A touch the system takes away (a call, a gesture)
///   counts as a cancel.
/// * A shorter tap: [onTooShort].
///
/// With [toggle] (a screen reader is on, `MediaQuery.accessibleNavigation`)
/// it is a toggle instead: a double-tap starts, the next one sends, and the
/// strip offers Cancel. No sliding.
class JamVoiceMicButton extends StatefulWidget {
  const JamVoiceMicButton({
    super.key,
    required this.recording,
    required this.onHoldStart,
    required this.onHoldEnd,
    required this.onTooShort,
    this.onCancelArmed,
    this.cancelDistance = kJamVoiceCancelSlide,
    this.toggle = false,
  });

  /// Whether a note is recording from this composer: what the toggle's
  /// second tap ends, and how it is named.
  final bool recording;

  final VoidCallback onHoldStart;

  /// The hold ended: true when it was released past [cancelDistance] (or
  /// taken away), false to send.
  final ValueChanged<bool> onHoldEnd;

  final VoidCallback onTooShort;

  /// The finger crossed [cancelDistance] one way or the other.
  final ValueChanged<bool>? onCancelArmed;

  final double cancelDistance;

  /// A screen reader is on: tap to start, tap again to send.
  final bool toggle;

  @override
  State<JamVoiceMicButton> createState() => _JamVoiceMicButtonState();
}

class _JamVoiceMicButtonState extends State<JamVoiceMicButton> {
  /// A hold is under way (accepted, not yet released).
  bool _holding = false;
  bool _armed = false;
  int? _pointer;

  void _start() {
    HapticFeedback.lightImpact();
    setState(() {
      _holding = true;
      _armed = false;
    });
    widget.onHoldStart();
  }

  void _move(Offset offsetFromOrigin) {
    if (!_holding) return;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // Toward the field: left in a left-to-right composer.
    final toward = rtl ? offsetFromOrigin.dx : -offsetFromOrigin.dx;
    final armed = toward >= widget.cancelDistance;
    if (armed == _armed) return;
    if (armed) HapticFeedback.selectionClick();
    setState(() => _armed = armed);
    widget.onCancelArmed?.call(armed);
  }

  void _end({required bool taken}) {
    if (!_holding) return;
    final cancel = taken || _armed;
    if (cancel) HapticFeedback.lightImpact();
    setState(() {
      _holding = false;
      _armed = false;
    });
    widget.onCancelArmed?.call(false);
    widget.onHoldEnd(cancel);
  }

  void _toggle() {
    if (widget.recording) {
      widget.onHoldEnd(false);
    } else {
      HapticFeedback.lightImpact();
      widget.onHoldStart();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    final reduced = jamReducedMotion(context);
    final toggle = widget.toggle;
    final plate = AnimatedScale(
      scale: _holding ? 1.2 : 1,
      duration: reduced ? Duration.zero : const Duration(milliseconds: 150),
      curve: JamCurve.standard,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: colors.tintFilled,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(
              Radius.circular(JamRadius.buttonSmall),
            ),
          ),
        ),
        child: SizedBox.square(
          dimension: kJamComposerPlate,
          child: Icon(
            toggle && widget.recording
                ? CupertinoIcons.arrow_up
                : CupertinoIcons.mic,
            size: JamIconSize.inline + 2,
            color: colors.onTint,
          ),
        ),
      ),
    );

    final box = SizedBox.square(
      dimension: JamMetrics.hitTarget,
      // On the field's one-line centre, as Send is.
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(padding: const EdgeInsets.only(bottom: 4), child: plate),
      ),
    );

    final Widget gestures;
    if (toggle) {
      gestures = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggle,
        child: box,
      );
    } else {
      gestures = Listener(
        // A hold the system takes away (a call, an edge gesture) never
        // reaches the recognizer's end: it is a cancel. The holding finger
        // is the one watched: a second one landing on the mic is not.
        onPointerDown: (e) {
          if (!_holding) _pointer = e.pointer;
        },
        onPointerCancel: (e) {
          if (e.pointer == _pointer) _end(taken: true);
        },
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            LongPressGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                  LongPressGestureRecognizer
                >(
                  () => LongPressGestureRecognizer(
                    duration: kJamVoiceHoldDelay,
                    debugOwner: this,
                  ),
                  (r) => r
                    ..onLongPressStart = ((_) => _start())
                    ..onLongPressMoveUpdate = ((d) => _move(d.offsetFromOrigin))
                    ..onLongPressEnd = ((_) => _end(taken: false)),
                ),
            TapGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  () => TapGestureRecognizer(debugOwner: this),
                  (r) => r..onTap = widget.onTooShort,
                ),
          },
          child: box,
        ),
      );
    }

    return Semantics(
      container: true,
      button: true,
      toggled: toggle ? widget.recording : null,
      label: toggle && widget.recording
          ? JamChatStrings.recordingSpoken
          : JamChatStrings.recordVoice,
      onTap: toggle ? _toggle : widget.onTooShort,
      excludeSemantics: true,
      child: gestures,
    );
  }
}

/// The painted plate of the composer's trailing button (Send, the mic)
/// inside its 44 pt target.
const double kJamComposerPlate = 30;

/// The composer row while a note records.
///
/// [elapsed] in tabular figures (label colour); the level meter; and the
/// hint — "‹ Slide to cancel", what is left in the last
/// [kJamVoiceCountdown] ("8 seconds left"), or "Release to cancel" once
/// [cancelArmed]. With
/// [onCancel] (the screen-reader toggle) a Cancel button stands where the
/// hint would.
class JamVoiceRecordingStrip extends StatelessWidget {
  const JamVoiceRecordingStrip({
    super.key,
    required this.elapsed,
    required this.level,
    this.cancelArmed = false,
    this.onCancel,
    this.maxDuration = kJamVoiceMaxDuration,
  });

  final Duration elapsed;

  /// 0–1.
  final double level;
  final bool cancelArmed;
  final VoidCallback? onCancel;
  final Duration maxDuration;

  /// The time as the strip says it: "0:12", or "1:52 · 8 seconds left".
  static String timeLabel(Duration elapsed, Duration max) {
    final clock = jamVoiceClock(elapsed);
    final left = max - elapsed;
    if (left > kJamVoiceCountdown || left.isNegative) return clock;
    // Counted up, so "10 seconds left" lands on 1:50 and "1 second left"
    // holds through the last second.
    final seconds = (left.inMilliseconds / 1000).ceil();
    if (seconds <= 0) return clock;
    return JamChatStrings.elapsedWithLeft(clock, seconds);
  }

  /// What is left, in the last [kJamVoiceCountdown]: "8 seconds left",
  /// or null before then.
  static String? leftLabel(Duration elapsed, Duration max) {
    final left = max - elapsed;
    if (left > kJamVoiceCountdown || left.isNegative) return null;
    final seconds = (left.inMilliseconds / 1000).ceil();
    return seconds <= 0 ? null : JamChatStrings.secondsLeft(seconds);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    // Spoken whole ("1:52 · 8 seconds left"); drawn as the clock, with what
    // is left in the hint's place, so a narrow row or large text never
    // pushes the clock off the row. The hint wraps instead (R10).
    final spoken = timeLabel(elapsed, maxDuration);
    final left = leftLabel(elapsed, maxDuration);
    final cancel = onCancel;
    final String hint;
    final Color hintColor;
    if (cancelArmed) {
      hint = JamChatStrings.releaseToCancel;
      hintColor = colors.label;
    } else if (left != null) {
      hint = left;
      hintColor = colors.label;
    } else {
      hint = JamChatStrings.slideToCancel;
      hintColor = colors.secondaryLabel;
    }
    return Semantics(
      container: true,
      liveRegion: false,
      label: spoken,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: JamSpace.md),
        child: Row(
          children: [
            ExcludeSemantics(
              child: Text(
                jamVoiceClock(elapsed),
                maxLines: 1,
                style: jamTabular(
                  context.jamBody,
                ).copyWith(color: colors.label),
              ),
            ),
            const SizedBox(width: JamSpace.md),
            JamVoiceLevelMeter(level: level, color: colors.label),
            const SizedBox(width: JamSpace.md),
            Expanded(
              child: cancel != null
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (left != null)
                          Flexible(
                            child: ExcludeSemantics(
                              child: Text(
                                left,
                                textAlign: TextAlign.end,
                                style: context.jamSubheadline.copyWith(
                                  color: colors.label,
                                ),
                              ),
                            ),
                          ),
                        JamButton.plain(
                          label: JamChatStrings.cancelRecording,
                          size: JamButtonSize.small,
                          onPressed: cancel,
                        ),
                      ],
                    )
                  // Wraps at large text rather than being cut short: the
                  // row grows (the mic stays put, bottom-aligned).
                  : ExcludeSemantics(
                      child: Text(
                        hint,
                        textAlign: TextAlign.end,
                        style: context.jamSubheadline.copyWith(
                          color: hintColor,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A small level meter: five bars that rise with [level] (0–1), taller in
/// the middle. In [color] (label, never the tint): a meter is not a
/// control.
class JamVoiceLevelMeter extends StatelessWidget {
  const JamVoiceLevelMeter({
    super.key,
    required this.level,
    required this.color,
  });

  final double level;
  final Color color;

  static const List<double> _weights = [0.45, 0.75, 1, 0.75, 0.45];
  static const double _bar = 3;
  static const double _gap = 2;
  static const double _min = 3;
  static const double height = 18;

  @override
  Widget build(BuildContext context) {
    final reduced = jamReducedMotion(context);
    final l = level.isNaN ? 0.0 : level.clamp(0.0, 1.0);
    return ExcludeSemantics(
      child: SizedBox(
        height: height,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < _weights.length; i++) ...[
              if (i > 0) const SizedBox(width: _gap),
              AnimatedContainer(
                duration: reduced ? Duration.zero : JamDuration.instant,
                curve: JamCurve.standard,
                width: _bar,
                height: _min + (height - _min) * l * _weights[i],
                decoration: ShapeDecoration(
                  color: color,
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(_bar / 2)),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
