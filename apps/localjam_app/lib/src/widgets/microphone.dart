/// Asking for the microphone from a hold (VOICE.md, "Microphone
/// permission"): the composer's mic and Talk share it.
///
/// The first hold ever shows the rationale and then the system's prompt
/// instead of recording; a refusal says so in a toast; a refusal for good
/// is an alert with Open Settings, the only place left to change it.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';

import '../state/session_controller.dart';
import '../util/permissions.dart';
import 'dialogs.dart';

/// Whether a hold may record right now. When it may not, the ask runs
/// (rationale, prompt, and what a refusal says) and the answer is false:
/// this hold does not record, the next one will.
Future<bool> jamMicrophoneForHold(BuildContext context) async {
  if (await JamMicrophone.granted()) return true;
  if (!context.mounted) return false;
  await jamAskForMicrophone(context);
  return false;
}

/// The rationale, the system's prompt, and what follows a refusal.
Future<void> jamAskForMicrophone(BuildContext context) async {
  final session = context.getInheritedWidgetOfExactType<JamSession>()?.notifier;
  final outcome = await JamMicrophone.request();
  if (!context.mounted) return;
  switch (outcome) {
    case JamPermissionOutcome.granted:
    case JamPermissionOutcome.dismissed:
    case JamPermissionOutcome.unsupported:
      return;
    case JamPermissionOutcome.denied:
      session?.notify(
        JamPermissionCopy.microphoneDenied,
        tone: JamNoticeTone.warning,
      );
    case JamPermissionOutcome.permanentlyDenied:
      final open = await JamDialogs.confirm(
        context,
        title: JamPermissionCopy.microphoneBlockedTitle,
        message: JamPermissionCopy.microphoneBlockedBody,
        confirmLabel: JamPermissionCopy.openSettings,
        cancelLabel: JamDialogStrings.cancel,
      );
      if (open) unawaited(openAppSettings());
  }
}
