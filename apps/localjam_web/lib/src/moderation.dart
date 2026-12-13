/// Report and block on the listener page (docs/design/VOICE.md "UI brief —
/// web guest" and "Report and block", PROTOCOL.md §6.10): the copy, the
/// "Why are you reporting this?" choice, the block alert, what a report's
/// result says, and the Who's here row with its menu. A bubble's menu
/// (chat_section.dart) uses the same flows.
///
/// Reports go to the host alone (V5); a block stays in this page's engine,
/// hides that person's messages and silences their Talk here, and nobody
/// is told (V9). Neither is stored anywhere (V34), the browser included.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart';

import 'room.dart';
import 'widgets.dart';

/// The copy, as in the app (VOICE.md "Report and block").
abstract final class ModerationCopy {
  static const String report = 'Report';
  static const String reasonTitle = 'Why are you reporting this?';
  static const String spam = 'Spam';
  static const String abuse = 'Abusive or harmful';
  static const String other = 'Something else';
  static const String cancel = 'Cancel';
  static const String blockAction = 'Block';
  static const String blockedState = 'Blocked';
  static const String more = 'More';
  static const String reportSent = 'Report sent to the host.';
  static const String reportBusy =
      "You've sent several reports. Try again in a minute.";
  static const String reportFailed = "Couldn't send the report. Try again.";

  /// A report the host refused or no longer takes (the item was shown a
  /// moment before that changed): no "try again", it would not help.
  static const String reportRefused = "Couldn't send the report.";

  /// "Report Mia" (a person, in Who's here).
  static String reportPerson(String name) => 'Report $name';

  static String block(String name) => 'Block $name';
  static String unblock(String name) => 'Unblock $name';
  static String blockTitle(String name) => 'Block $name?';
  static String blockMessage(String name) =>
      "You won't see $name's messages or hear them talk until you leave "
      "this jam. $name won't be told.";
  static String blocked(String name) => '$name is blocked.';
  static String unblocked(String name) => '$name is unblocked.';

  /// A reason as the choice names it.
  static String reason(JamReportReason reason) => switch (reason) {
    JamReportReason.spam => spam,
    JamReportReason.abuse => abuse,
    JamReportReason.other => other,
  };

  /// What a report's result says.
  static String result(JamReportResult result) => switch (result) {
    JamReportResult.sent => reportSent,
    JamReportResult.busy => reportBusy,
    JamReportResult.notConnected || JamReportResult.timeout => reportFailed,
    JamReportResult.notAllowed || JamReportResult.unsupported => reportRefused,
  };
}

/// "Why are you reporting this?": Spam, Abusive or harmful, Something else
/// — or null for Cancel (or a tap outside).
Future<JamReportReason?> chooseReportReason(BuildContext context) =>
    showDialog<JamReportReason>(
      context: context,
      builder: (context) {
        final c = colorsOf(context);
        Widget separator() => Container(height: 0.5, color: c.separator);
        return PageDialog(
          title: ModerationCopy.reasonTitle,
          actions: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final reason in JamReportReason.values) ...[
                separator(),
                PageDialogAction(
                  label: ModerationCopy.reason(reason),
                  ink: c.tint,
                  weight: FontWeight.w400,
                  expand: false,
                  onTap: () => Navigator.of(context).pop(reason),
                ),
              ],
              separator(),
              PageDialogAction(
                label: ModerationCopy.cancel,
                ink: c.tint,
                expand: false,
                onTap: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        );
      },
    );

/// Asks why, sends the report with [send], and says how it went. Nothing
/// is sent when the person cancels.
Future<void> reportFlow(
  BuildContext context,
  Future<JamReportResult> Function(JamReportReason reason) send,
) async {
  final toast = PageToast.of(context);
  final reason = await chooseReportReason(context);
  if (reason == null) return;
  final result = await send(reason);
  toast.show(ModerationCopy.result(result));
}

/// "Block Mia?" — then blocks [peerId] and says so. [name] is the name the
/// page shows for them.
Future<void> blockFlow(
  BuildContext context,
  ListenerRoom room,
  String peerId,
  String name,
) async {
  // Taken now: blocking removes the bubble this may have come from.
  final toast = PageToast.of(context);
  final confirmed = await showPageConfirm(
    context,
    title: ModerationCopy.blockTitle(name),
    message: ModerationCopy.blockMessage(name),
    confirm: ModerationCopy.blockAction,
    cancel: ModerationCopy.cancel,
  );
  if (!confirmed || !room.canBlock(peerId)) return;
  room.blockPeer(peerId);
  toast.show(ModerationCopy.blocked(name));
}

/// Unblocks [peerId] at once (no alert, as in the app) and says so.
void unblockFlow(
  BuildContext context,
  ListenerRoom room,
  String peerId,
  String name,
) {
  room.unblockPeer(peerId);
  PageToast.of(context).show(ModerationCopy.unblocked(name));
}

/// A guest in Who's here: their face and name, "Blocked" under it while
/// they are, and — when there is anything to do — a "•••" button (and the
/// row's tap or long-press) with "Report Mia", "Block Mia" / "Unblock Mia".
class PersonRow extends StatefulWidget {
  const PersonRow({
    super.key,
    required this.room,
    required this.peerId,
    required this.name,
  });

  final ListenerRoom room;
  final String peerId;

  /// The name the row shows (and the menu names them by).
  final String name;

  @override
  State<PersonRow> createState() => _PersonRowState();
}

class _PersonRowState extends State<PersonRow> {
  final GlobalKey _anchor = GlobalKey();

  ListenerRoom get room => widget.room;

  List<PopupMenuEntry<void>> _items() {
    final c = colorsOf(context);
    final id = widget.peerId;
    final name = widget.name;
    // After the menu has gone, and only while this row is still here.
    void later(Future<void> Function() action) => scheduleMicrotask(() {
      if (mounted) unawaited(action());
    });
    return [
      if (room.canReport(id))
        pageMenuItem(
          context,
          ModerationCopy.reportPerson(name),
          () => later(
            () => reportFlow(context, (reason) => room.reportPeer(id, reason)),
          ),
        ),
      if (room.isBlocked(id))
        pageMenuItem(
          context,
          ModerationCopy.unblock(name),
          () => unblockFlow(context, room, id, name),
        )
      else if (room.canBlock(id))
        pageMenuItem(
          context,
          ModerationCopy.block(name),
          () => later(() => blockFlow(context, room, id, name)),
          ink: c.danger,
        ),
    ];
  }

  Future<void> _openMenu() => showPageMenu(context, _anchor, _items());

  @override
  Widget build(BuildContext context) {
    final c = colorsOf(context);
    final blocked = room.isBlocked(widget.peerId);
    final hasMenu = _items().isNotEmpty;
    final row = PageRow(
      leading: Avatar(name: widget.name),
      title: widget.name,
      subtitle: blocked ? ModerationCopy.blockedState : null,
      // The row itself is the button for screen readers (a button inside
      // a button is lost to them); the glyph is for pointers.
      trailing: hasMenu
          ? ExcludeSemantics(
              child: PageIconButton(
                icon: CupertinoIcons.ellipsis,
                label: ModerationCopy.more,
                size: 18,
                color: c.secondaryLabel,
                onPressed: _openMenu,
              ),
            )
          : null,
      onTap: hasMenu ? _openMenu : null,
    );
    return KeyedSubtree(
      key: _anchor,
      child: hasMenu
          ? GestureDetector(onLongPress: _openMenu, child: row)
          : row,
    );
  }
}
