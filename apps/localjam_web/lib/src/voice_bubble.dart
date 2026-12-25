/// A voice message in the page's chat (docs/design/VOICE.md "Voice bubble"
/// and "UI brief — web guest", PROTOCOL.md §6.8): a round raspberry
/// play/stop button, a thin track that fills as it plays, and the length —
/// counting up while it plays. Play and stop only (V21): a second play
/// starts from the top.
///
/// The page plays; the engine fetches the clip into memory (never a URL,
/// never the browser's cache: the host answers `no-store`, V18) and B's web
/// plugin plays it through the `AudioContext` the page's "Tap to listen"
/// woke. Nothing about it is stored.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoActivityIndicator, CupertinoIcons;
import 'package:flutter/semantics.dart' show OrdinalSortKey;
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'room.dart';
import 'widgets.dart';

/// The voice bubble's copy (VOICE.md "Voice bubble", in the page's words
/// where a browser differs from the app).
abstract final class VoiceCopy {
  static const String play = 'Play';
  static const String stop = 'Stop';
  static const String voiceMessage = 'Voice message';
  static const String unavailable = 'No longer available';
  static const String failed = "Couldn't play. Tap to try again.";

  /// The app says "This device can’t play voice messages yet." where it cannot
  /// play them; a browser that cannot says so of itself.
  static const String cantPlayHere =
      "Voice messages can't play in this browser.";

  /// Under the composer while the host takes voice messages: this page can
  /// play them but not record them (a plain-http page has no microphone).
  /// Says where recording happens; "are recorded" read as a notice that
  /// messages get recorded.
  static const String recordInApp =
      'Voice messages can be recorded in the LocalJam app.';

  /// "12 seconds", "1 second".
  static String seconds(int durationUs) {
    final s = ChatText.clipSeconds(durationUs);
    return s == 1 ? '1 second' : '$s seconds';
  }

  /// What a screen reader says for the message: "Voice message, 12 seconds".
  static String spoken(int durationUs) =>
      '$voiceMessage, ${seconds(durationUs)}';

  /// …and for one the host no longer holds.
  static const String spokenUnavailable = '$voiceMessage, no longer available';

  /// …and after a play failed.
  static const String spokenFailed = "couldn't play";
}

/// "0:03" for how far a clip has played (whole seconds gone by).
String voiceClipElapsed(int positionUs) =>
    _clock(math.max(0, positionUs) ~/ 1000000);

String _clock(int seconds) =>
    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

/// The bubble for a voice message this page can play: fixed width, its
/// [color] the bubble's (mine or another's). The play button and the rest
/// are two nodes for screen readers: "Play" / "Stop", and [label] — the
/// message, which opens its menu ([onMenu]).
class VoiceBubble extends StatelessWidget {
  const VoiceBubble({
    super.key,
    required this.room,
    required this.entry,
    required this.width,
    required this.color,
    required this.label,
    required this.onMenu,
  });

  final ListenerRoom room;
  final JamChatEntry entry;
  final double width;
  final Color color;
  final String label;
  final VoidCallback onMenu;

  /// The bubble's width, at most (VOICE.md: 240 pt, or 70 % of the panel).
  static const double maxWidth = 240;

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final media = entry.media!;
    return ValueListenableBuilder<JamVoicePlayback>(
      valueListenable: room.voicePlayback,
      builder: (context, playback, _) {
        final ours = playback.key == entry.key;
        final phase = ours ? playback.phase : JamVoicePlaybackPhase.idle;
        final playing = phase == JamVoicePlaybackPhase.playing;
        final loading = phase == JamVoicePlaybackPhase.loading;
        final failed = phase == JamVoicePlaybackPhase.failed;
        final durationUs = ours && playback.durationUs > 0
            ? playback.durationUs
            : media.durationUs;
        final int positionUs = playing
            ? playback.positionUs.clamp(0, math.max(0, durationUs))
            : 0;
        final fraction = playing && durationUs > 0
            ? positionUs / durationUs
            : 0.0;
        // Inside the tap, synchronously: the browser may want the gesture
        // to (re)start its audio.
        void toggle() => unawaited(
          playing || loading ? room.stopVoice() : room.playVoice(entry),
        );
        final button = Semantics(
          sortKey: const OrdinalSortKey(1),
          button: true,
          label: playing || loading ? VoiceCopy.stop : VoiceCopy.play,
          onTap: toggle,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: toggle,
            child: SizedBox.square(
              dimension: 44,
              child: Center(
                child: loading
                    ? CupertinoActivityIndicator(radius: 9, color: c.tint)
                    : Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: c.tintFilled,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          playing
                              ? CupertinoIcons.stop_fill
                              : CupertinoIcons.play_fill,
                          size: 15,
                          color: c.onTint,
                        ),
                      ),
              ),
            ),
          ),
        );
        final track = ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: SizedBox(
            height: 4,
            width: double.infinity,
            child: Stack(
              children: [
                Positioned.fill(
                  child: ColoredBox(
                    color: c.secondaryLabel.withValues(alpha: 0.35),
                  ),
                ),
                FractionallySizedBox(
                  widthFactor: fraction.clamp(0.0, 1.0),
                  heightFactor: 1,
                  alignment: AlignmentDirectional.centerStart,
                  child: ColoredBox(color: c.label),
                ),
              ],
            ),
          ),
        );
        final length = Text(
          playing
              ? voiceClipElapsed(positionUs)
              : ChatText.clipDuration(media.durationUs),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: PageType.tabular(
            PageType.footnote.copyWith(color: c.secondaryLabel),
          ),
        );
        return Container(
          width: width,
          padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 12, 2),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  button,
                  const SizedBox(width: 6),
                  Expanded(
                    child: Semantics(
                      sortKey: const OrdinalSortKey(0),
                      button: true,
                      label: failed
                          ? '$label, ${VoiceCopy.spokenFailed}'
                          : label,
                      onTap: onMenu,
                      excludeSemantics: true,
                      // Large text in a narrow bubble: the length goes
                      // under the track rather than out of the bubble.
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final scale = MediaQuery.textScalerOf(
                            context,
                          ).scale(1);
                          if (constraints.maxWidth >= 64 * scale + 40) {
                            return Row(
                              children: [
                                Expanded(child: track),
                                const SizedBox(width: 10),
                                length,
                              ],
                            );
                          }
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                track,
                                const SizedBox(height: 4),
                                length,
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
              if (failed)
                ExcludeSemantics(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: toggle,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        10,
                        0,
                        0,
                        8,
                      ),
                      child: Text(
                        VoiceCopy.failed,
                        style: PageType.footnote.copyWith(color: c.danger),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
