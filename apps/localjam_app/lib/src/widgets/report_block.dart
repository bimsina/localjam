/// Report and block (VOICE.md, "Report and block"; protocol 1.5 §6.10).
///
/// * **Report** goes to the host alone, never to anyone else in the room
///   (V5). Guests and co-hosts report a message (the chat's long-press
///   menu) or a person (People, the Talk banner); either asks why, in the
///   same panel ([jamReportItem]), then says whether it reached the host.
/// * **Block** is this phone's alone (V9): it hides that person's messages
///   and silences their Talk here, for the rest of the jam, and nobody is
///   told. Behind an alert ([jamConfirmBlock]); undone without one.
///
/// The host has neither (V8): it moderates directly. Its view of reports
/// is the Reports sheet (`reports_sheet.dart`).
library;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:localjam_client/localjam_client.dart';

import 'dialogs.dart';
import 'menu.dart';

/// Everything report and block say.
abstract final class JamReportStrings {
  static const String report = 'Report';
  static String reportPerson(String name) => 'Report $name';

  /// The second step's question, and its three answers.
  static const String reasonTitle = 'Why are you reporting this?';
  static const String spam = 'Spam';
  static const String abuse = 'Abusive or harmful';
  static const String other = 'Something else';

  static String reason(JamReportReason reason) => switch (reason) {
    JamReportReason.spam => spam,
    JamReportReason.abuse => abuse,
    JamReportReason.other => other,
  };

  // What became of a report.
  static const String sent = 'Report sent to the host.';
  static const String busy =
      'You’ve sent several reports. Try again in a minute.';
  static const String failed = 'Couldn’t send the report. Try again.';

  // Block.
  static String block(String name) => 'Block $name';
  static String blockTitle(String name) => 'Block $name?';
  static String blockBody(String name) =>
      'You won’t see $name’s messages or hear them talk until you leave '
      'this jam. $name won’t be told.';
  static const String blockConfirm = 'Block';
  static const String cancel = 'Cancel';
  static String blocked(String name) => '$name is blocked.';
  static String unblock(String name) => 'Unblock $name';
  static String unblocked(String name) => '$name is unblocked.';

  /// A blocked person's row in People.
  static const String blockedDetail = 'Blocked';

  // The host's reports.
  static const String reports = 'Reports';
  static String reportsValue(int count, int unseen) =>
      unseen > 0 ? '$unseen new' : '$count';
  static String reportedMessage(String reporter, String target) =>
      '$reporter reported a message from $target';
  static String reportedPerson(String reporter, String target) =>
      '$reporter reported $target';
  static const String deleteMessage = 'Delete message';
  static String turnOffMessages(String name) => 'Turn off $name’s messages';
  static String turnOffVoice(String name) => 'Turn off $name’s voice messages';
  static String turnOffTalk(String name) => 'Turn off Talk for $name';
  static String remove(String name) => 'Remove $name from jam';
  static const String dismiss = 'Dismiss';
  static const String noReports = 'No reports';
  static const String noReportsBody =
      'When someone reports a message or a person, it shows up here. Only '
      'you see reports.';

  /// A report arriving, on the host: a toast with [view].
  static String arrived(String reporter) => '$reporter sent a report.';
  static const String view = 'View';

  /// The row menu's spoken name.
  static String menuFor(String reporter) => 'Actions for $reporter’s report';
}

/// The toast copy for a report's result, or null for none.
String? jamReportResultCopy(JamReportResult result) => switch (result) {
  JamReportResult.sent => JamReportStrings.sent,
  JamReportResult.busy => JamReportStrings.busy,
  JamReportResult.notConnected ||
  JamReportResult.timeout => JamReportStrings.failed,
  // The item was not offered in the first place (VOICE.md); a race says
  // as little.
  JamReportResult.unsupported ||
  JamReportResult.notAllowed => JamReportStrings.failed,
};

/// A Report item whose choice asks why first, in the same panel: "Spam",
/// "Abusive or harmful", "Something else" under "Why are you reporting
/// this?". [title] is "Report" in the chat menu and "Report Mia" where the
/// person is the subject.
JamMenuItem jamReportItem({
  required String title,
  required void Function(JamReportReason reason) onReason,
}) => JamMenuItem(
  title: title,
  icon: CupertinoIcons.flag,
  submenu: JamSubmenu(
    title: JamReportStrings.reasonTitle,
    groups: [
      [
        for (final reason in const [
          JamReportReason.spam,
          JamReportReason.abuse,
          JamReportReason.other,
        ])
          JamMenuItem(
            title: JamReportStrings.reason(reason),
            onPressed: () => onReason(reason),
          ),
      ],
    ],
  ),
);

/// The Block item ("Block Mia"), destructive in tone.
JamMenuItem jamBlockItem({
  required String name,
  required VoidCallback onPressed,
}) => JamMenuItem(
  title: JamReportStrings.block(name),
  icon: CupertinoIcons.nosign,
  destructive: true,
  onPressed: onPressed,
);

/// The Unblock item ("Unblock Mia"): no alert behind it.
JamMenuItem jamUnblockItem({
  required String name,
  required VoidCallback onPressed,
}) => JamMenuItem(
  title: JamReportStrings.unblock(name),
  icon: CupertinoIcons.person_crop_circle_badge_checkmark,
  onPressed: onPressed,
);

/// "Block Mia?" — what blocking does, and that Mia won't know. True for
/// Block.
Future<bool> jamConfirmBlock(BuildContext context, String name) =>
    JamDialogs.confirmDestructive(
      context,
      title: JamReportStrings.blockTitle(name),
      message: JamReportStrings.blockBody(name),
      confirmLabel: JamReportStrings.blockConfirm,
      cancelLabel: JamReportStrings.cancel,
    );
