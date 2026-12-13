/// The Talk button's hold, through the engine (VOICE.md, "Talk"): the
/// microphone ask, the start, a toast for what came of it, the release,
/// and a toast for a Talk that stopped without the finger letting go.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:localjam_client/localjam_client.dart';

import '../state/session_controller.dart';
import 'microphone.dart';
import 'talk.dart';

/// What a start answered [result] says, given the room's [block]; null for
/// a grant and for a refused microphone (the permission flow speaks).
String? jamTalkResultCopy(JamTalkResult result, JamTalkBlock block) =>
    switch (result) {
      JamTalkResult.talking || JamTalkResult.micDenied => null,
      JamTalkResult.floorFull => JamTalkStrings.floorFull,
      JamTalkResult.notAllowed =>
        block == JamTalkBlock.muted
            ? JamTalkStrings.talkMuted
            : JamTalkStrings.talkOff,
      JamTalkResult.inCall => JamTalkStrings.inCall,
      JamTalkResult.unavailable ||
      JamTalkResult.notConnected => JamTalkStrings.couldNotStart,
    };

/// What a Talk that ended by itself says; null when the person ended it
/// (letting go, or leaving the app on purpose).
String? jamTalkEndCopy(JamTalkEnd end) => switch (end) {
  JamTalkEnd.released || JamTalkEnd.backgrounded => null,
  JamTalkEnd.timeLimit => JamTalkStrings.timeLimit,
  JamTalkEnd.revoked => JamTalkStrings.talkOff,
  JamTalkEnd.disconnected => JamTalkStrings.disconnected,
  JamTalkEnd.captureFailed || JamTalkEnd.interrupted => JamTalkStrings.stopped,
};

/// Why a disabled Talk button did nothing.
String jamTalkUnavailableCopy(JamTalkState talk) => switch (talk.block) {
  JamTalkBlock.muted => JamTalkStrings.talkMuted,
  JamTalkBlock.talkOff => JamTalkStrings.talkOff,
  _ => JamTalkStrings.floorFull,
};

/// One room's Talk holds. [context] is the room's own, alive as long as
/// this is.
class JamTalkHold {
  JamTalkHold(this.context);

  final BuildContext context;

  /// The finger let go before the host answered.
  bool _released = false;

  void _notify(String message, {JamNoticeTone tone = JamNoticeTone.neutral}) {
    if (!context.mounted) return;
    context.getInheritedWidgetOfExactType<JamSession>()?.notifier?.notify(
      message,
      tone: tone,
    );
  }

  /// Held long enough: ask for the microphone if it is not allowed yet
  /// (this hold then talks to no one), otherwise ask the host.
  Future<void> start(JamEngine engine) async {
    _released = false;
    if (!await jamMicrophoneForHold(context)) return;
    if (!context.mounted || _released) return;
    JamTalkResult result;
    try {
      result = await engine.startTalking();
    } catch (e) {
      debugPrint('localjam: talk failed to start: $e');
      result = JamTalkResult.unavailable;
    }
    // Let go (or the room went) while the host was answering: done already,
    // whether or not the room is still there to say anything.
    if (result == JamTalkResult.talking && _released) {
      unawaited(engine.stopTalking());
      return;
    }
    if (!context.mounted) return;
    switch (result) {
      case JamTalkResult.talking:
        return;
      case JamTalkResult.micDenied:
        unawaited(jamAskForMicrophone(context));
        return;
      case _:
        final copy = jamTalkResultCopy(result, engine.talk.value.block);
        if (copy == null) return;
        _notify(
          copy,
          tone: result == JamTalkResult.floorFull
              ? JamNoticeTone.neutral
              : JamNoticeTone.warning,
        );
    }
  }

  /// Let go: asking or talking, either way it ends.
  void end(JamEngine engine) {
    _released = true;
    if (engine.talk.value.phase != JamTalkPhase.idle) {
      unawaited(engine.stopTalking());
    }
  }

  /// A press on the disabled button: why.
  void unavailable(JamEngine engine) =>
      _notify(jamTalkUnavailableCopy(engine.talk.value));

  /// A tap too short to talk.
  void tooShort() => _notify(JamTalkStrings.holdToTalk);

  /// Talk stopped without the finger letting go.
  void ended(JamTalkEnd end) {
    final copy = jamTalkEndCopy(end);
    if (copy == null) return;
    _notify(
      copy,
      tone: end == JamTalkEnd.timeLimit
          ? JamNoticeTone.neutral
          : JamNoticeTone.warning,
    );
  }
}
