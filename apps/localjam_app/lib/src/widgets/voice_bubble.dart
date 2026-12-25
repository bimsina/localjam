/// A voice message's bubble content (VOICE.md, "Voice bubble"): a round
/// play/stop button (raspberry — it is a control), a thin track that fills
/// as the clip plays (secondaryLabel; the played part in label colour) and
/// the length, counting up while it plays. No seeking, no pause (V21):
/// tapping again stops, and the next play starts from the top.
///
/// The bubble's ground, shape and run grouping are the chat row's, the same
/// as a text message's. Engine-free: the row maps the engine's playback
/// state onto [JamVoiceBubblePhase].
library;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:localjam_client/localjam_client.dart' show ChatText;

import '../design/motion.dart';
import '../design/tokens.dart';
import '../design/typography.dart';
import 'chat_sheet.dart' show JamChatStrings;
import 'pressable.dart';
import 'progress.dart';
import 'voice_recorder.dart' show jamVoiceClock;

/// What this clip is doing on this phone.
enum JamVoiceBubblePhase {
  /// Ready to play.
  idle,

  /// Fetching its bytes from the host before it plays.
  loading,

  /// Playing; the track fills.
  playing,

  /// The last try did not play: say so under the track, and try again on a
  /// tap.
  failed,

  /// The host no longer holds it (V16): no play button, no track, not
  /// tappable.
  unavailable,

  /// This platform plays no clips yet (iOS and macOS for now): the host's
  /// fallback text, and why there is no play button.
  cannotPlay,
}

/// The fixed width of a voice bubble: 240 pt, or 70 % of the panel when
/// that is less.
double jamVoiceBubbleWidth(double panelWidth) =>
    panelWidth * 0.7 < 240 ? panelWidth * 0.7 : 240;

/// The play button's round plate.
const double _kGlyph = 32;

/// One voice message's content, inside the chat row's bubble.
class JamVoiceBubble extends StatelessWidget {
  const JamVoiceBubble({
    super.key,
    required this.durationUs,
    this.positionUs = 0,
    this.phase = JamVoiceBubblePhase.idle,
    this.fallbackText = '',
    this.onToggle,
  });

  /// The clip's length, as the host measured it.
  final int durationUs;

  /// How far it has played, while [phase] is playing.
  final int positionUs;

  final JamVoiceBubblePhase phase;

  /// The host's text for it ("Voice message (0:12)"), shown where this
  /// platform cannot play it.
  final String fallbackText;

  /// Play, stop, or try again. Null: the button is drawn but does nothing
  /// (a capture).
  final VoidCallback? onToggle;

  bool get _playing => phase == JamVoiceBubblePhase.playing;

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    switch (phase) {
      case JamVoiceBubblePhase.unavailable:
        return Text(
          JamChatStrings.voiceUnavailable,
          style: context.jamBody.copyWith(color: colors.secondaryLabel),
        );
      case JamVoiceBubblePhase.cannotPlay:
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (fallbackText.isNotEmpty)
              Text(
                fallbackText,
                style: context.jamBody.copyWith(color: colors.label),
              ),
            Text(
              JamChatStrings.voiceCannotPlayHere,
              style: context.jamFootnote.copyWith(color: colors.secondaryLabel),
            ),
          ],
        );
      case JamVoiceBubblePhase.idle:
      case JamVoiceBubblePhase.loading:
      case JamVoiceBubblePhase.playing:
      case JamVoiceBubblePhase.failed:
        break;
    }

    final duration = durationUs <= 0 ? 0 : durationUs;
    final position = _playing ? positionUs.clamp(0, duration) : 0;
    final progress = duration == 0 ? 0.0 : position / duration;
    // Counts up while it plays; otherwise the whole length.
    final shown = _playing
        ? Duration(microseconds: position)
        : Duration(microseconds: duration);
    // Counting up while it plays; otherwise the length as its fallback text
    // and the screen reader give it (§6.8: rounded, at least "0:01").
    final label = _playing
        ? jamVoiceClock(shown)
        : duration > 0
        ? ChatText.clipDuration(duration)
        : jamVoiceClock(shown);

    final Widget glyph = phase == JamVoiceBubblePhase.loading
        ? const SizedBox.square(
            dimension: _kGlyph,
            child: Center(
              child: JamProgressRing(size: JamProgressRing.controlSize),
            ),
          )
        : DecoratedBox(
            decoration: ShapeDecoration(
              color: colors.tintFilled,
              shape: const CircleBorder(),
            ),
            child: SizedBox.square(
              dimension: _kGlyph,
              child: Icon(
                _playing ? CupertinoIcons.stop_fill : CupertinoIcons.play_fill,
                size: JamIconSize.inline,
                color: colors.onTint,
              ),
            ),
          );

    final row = Row(
      children: [
        // Its own 44 pt target: the rest of the bubble is the row's (the
        // long-press menu, and a failed send's Try again).
        JamPressable(
          onTap: onToggle,
          pressedOpacity: 0.7,
          child: SizedBox(
            width: _kGlyph + JamSpace.xs,
            height: JamMetrics.hitTarget,
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: glyph,
            ),
          ),
        ),
        const SizedBox(width: JamSpace.sm),
        Expanded(
          child: _Track(
            progress: progress,
            played: colors.label,
            rest: colors.secondaryLabel,
          ),
        ),
        const SizedBox(width: JamSpace.sm),
        Text(
          label,
          maxLines: 1,
          style: jamTabular(
            context.jamFootnote,
          ).copyWith(color: colors.secondaryLabel),
        ),
      ],
    );

    if (phase != JamVoiceBubblePhase.failed) return row;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row,
        Text(
          JamChatStrings.voicePlayFailed,
          style: context.jamFootnote.copyWith(color: colors.secondaryLabel),
        ),
      ],
    );
  }
}

/// The thin track: the played part in label colour over the rest in
/// secondaryLabel, following the position (about ten times a second)
/// without jumping.
class _Track extends StatelessWidget {
  const _Track({
    required this.progress,
    required this.played,
    required this.rest,
  });

  final double progress;
  final Color played;
  final Color rest;

  static const double _height = 3;

  @override
  Widget build(BuildContext context) {
    final reduced = jamReducedMotion(context);
    return ExcludeSemantics(
      child: SizedBox(
        height: _height,
        child: ClipRRect(
          borderRadius: const BorderRadius.all(Radius.circular(_height / 2)),
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: rest),
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: progress.clamp(0.0, 1.0)),
                // A position arrives about every 100 ms: glide between them.
                duration: reduced || progress == 0
                    ? Duration.zero
                    : JamDuration.instant,
                builder: (context, value, _) => FractionallySizedBox(
                  alignment: AlignmentDirectional.centerStart,
                  widthFactor: value,
                  child: ColoredBox(color: played),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
