/// The host's reports (VOICE.md, "Host: switches and reports"; §6.10).
///
/// Reports reach the host alone (V5), with who sent them (V7); co-hosts
/// see none. People shows a Reports row once there is one ("3", "2 new" —
/// text, never a badge), and it opens this sheet: newest first, each
/// report saying who reported what and why, with the message as it was
/// when it was reported — a voice message plays while it is still posted.
/// A report's "•••" holds what the host can do about it, each only where
/// it applies, and Dismiss. Opening the sheet marks every report seen.
///
/// Nothing here is kept past the jam: the engine holds reports in memory.
library;

import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:localjam_client/localjam_client.dart';

import '../design/tokens.dart';
import '../design/typography.dart';
import '../screens/history_screen.dart' show jamClockTime;
import '../state/session_controller.dart';
import '../util/format.dart' show kJamUnnamedPeer;
import 'chat_sheet.dart' show JamChatStrings, jamChatPreview;
import 'empty_state.dart';
import 'menu.dart';
import 'report_block.dart';
import 'room_sheet.dart' show jamConfirmRemovePeer, jamRosterNamesById;
import 'section.dart';
import 'sheet.dart';
import 'voice_bubble.dart';

/// How many Reports sheets show each host's reports.
final Expando<int> _showing = Expando<int>('Reports sheets showing');

/// Whether a Reports sheet shows [host]'s reports: one landing there is
/// seen as it lands, so no toast announces it, and a toast's View has
/// nothing left to open.
bool jamReportsShowing(JamHostEngine host) => (_showing[host] ?? 0) > 0;

/// Opens the Reports sheet over the room, and marks every report seen.
Future<void> showReportsSheet(
  BuildContext context,
  JamHostEngine host, {
  required String selfName,
}) {
  host.markReportsSeen();
  return showJamSheet<void>(
    context,
    title: JamReportStrings.reports,
    actions: const JamSheetActions.done(),
    grouped: true,
    initialChildSize: kJamSheetMediumSize,
    builder: (_) => ReportsPanel(host: host, selfName: selfName),
  );
}

/// The Reports sheet's body.
class ReportsPanel extends StatefulWidget {
  const ReportsPanel({super.key, required this.host, required this.selfName});

  final JamHostEngine host;

  /// This device's display name, for the roster's names.
  final String selfName;

  @override
  State<ReportsPanel> createState() => _ReportsPanelState();
}

class _ReportsPanelState extends State<ReportsPanel> {
  final List<StreamSubscription<Object?>> _subs = [];

  JamHostEngine get _host => widget.host;

  @override
  void initState() {
    super.initState();
    _showing[_host] = (_showing[_host] ?? 0) + 1;
    if (_host.sessionEnded.value != null) return;
    _host.reports.addListener(_onReports);
    void refresh(Object? _) {
      if (mounted) setState(() {});
    }

    // Who is still here, and what they may do, decide the menu.
    _subs
      ..add(_host.events.listen(refresh))
      ..add(_host.permissionUpdates.listen(refresh));
  }

  @override
  void dispose() {
    _showing[_host] = (_showing[_host] ?? 1) - 1;
    _host.reports.removeListener(_onReports);
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    super.dispose();
  }

  /// A report arriving while the sheet is open is seen as it lands.
  void _onReports() {
    if (!mounted) return;
    if (_host.reports.value.unseen > 0) _host.markReportsSeen();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final reports = _host.reports.value.reports;
    final names = jamRosterNamesById(_host, selfName: widget.selfName);
    final scroll = JamSheetScrollController.maybeOf(context);
    if (reports.isEmpty) {
      return ListView(
        controller: scroll,
        padding: const EdgeInsets.symmetric(vertical: JamSpace.huge),
        children: const [
          JamEmptyState(
            icon: CupertinoIcons.flag,
            title: JamReportStrings.noReports,
            body: JamReportStrings.noReportsBody,
          ),
        ],
      );
    }
    return ListView(
      controller: scroll,
      padding: EdgeInsets.only(
        top: JamSpace.sm,
        bottom: JamSpace.xxxl + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        JamSectionList(
          children: [
            for (final report in reports)
              JamSection(
                key: ValueKey<int>(report.id),
                child: _ReportCard(host: _host, report: report, names: names),
              ),
          ],
        ),
      ],
    );
  }
}

/// [peerId]'s name as the room says it, else [given], else "Someone".
String _nameOf(Map<String, String> names, String? peerId, String given) {
  final live = peerId == null ? null : names[peerId];
  if (live != null && live != kJamUnnamedPeer) return live;
  final trimmed = given.trim();
  if (trimmed.isNotEmpty) return trimmed;
  if (peerId == JamPermissions.hostPeerId) return JamChatStrings.host;
  return JamChatStrings.someone;
}

/// One report: who reported what, why and when, the message as it was, and
/// a "•••" with what can be done about it.
class _ReportCard extends StatelessWidget {
  const _ReportCard({
    required this.host,
    required this.report,
    required this.names,
  });

  final JamHostEngine host;
  final JamReport report;
  final Map<String, String> names;

  /// The message as it is posted now, while it still is.
  JamChatEntry? get _posted {
    final id = report.chatId;
    if (id == null || !report.messageStillPosted) return null;
    for (final entry in host.chat.value.entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    final reporter = _nameOf(names, report.reporterPeerId, report.reporterName);
    final target = _nameOf(names, report.targetPeerId, report.targetName);
    final aboutMessage = report.chatId != null;
    final title = aboutMessage
        ? JamReportStrings.reportedMessage(reporter, target)
        : JamReportStrings.reportedPerson(reporter, target);
    final time = jamClockTime(
      report.at,
      use24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final detail = '${JamReportStrings.reason(report.reason)} · $time';
    final snapshot = report.message;

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        JamSpace.lg,
        JamSpace.md,
        JamSpace.xs,
        JamSpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Semantics(
                  container: true,
                  label: '$title. $detail',
                  excludeSemantics: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(title, style: context.jamBody),
                      const SizedBox(height: JamSpace.xxs),
                      Text(
                        detail,
                        style: context.jamFootnote.copyWith(
                          color: colors.secondaryLabel,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              JamMenuButton(
                semanticLabel: JamReportStrings.menuFor(reporter),
                alignment: JamMenuAlignment.trailing,
                groups: _groups(context, target),
              ),
            ],
          ),
          if (snapshot != null) ...[
            const SizedBox(height: JamSpace.sm),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: JamSpace.md),
              child: _Snapshot(
                host: host,
                snapshot: snapshot,
                posted: _posted,
                sender: target,
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<List<JamMenuItem>> _groups(BuildContext context, String target) {
    final peerId = report.targetPeerId;
    final permissions = host.permissions;
    final present =
        peerId != null &&
        report.targetPresent &&
        host.peers.any((p) => p.peerId == peerId);
    final guest = present && permissions.roleOf(peerId) != JamRole.cohost;
    final can = present
        ? permissions.capabilitiesOf(peerId)
        : const <JamCapability>{};
    final posted = _posted;

    void guarded(void Function() action) {
      try {
        action();
      } catch (e) {
        debugPrint('localjam: report action failed: $e');
        JamSession.read(
          context,
        ).notify(JamChatStrings.actionFailed, tone: JamNoticeTone.error);
      }
    }

    return [
      [
        if (posted != null)
          JamMenuItem(
            title: JamReportStrings.deleteMessage,
            icon: CupertinoIcons.trash,
            destructive: true,
            onPressed: () => unawaited(_delete(context, posted)),
          ),
        if (guest && can.contains(JamCapability.sendMessages))
          JamMenuItem(
            title: JamReportStrings.turnOffMessages(target),
            icon: CupertinoIcons.chat_bubble_2,
            onPressed: () => guarded(() => host.setPeerCanChat(peerId, false)),
          ),
        if (guest &&
            host.chat.value.voiceSupported &&
            can.contains(JamCapability.sendVoice))
          JamMenuItem(
            title: JamReportStrings.turnOffVoice(target),
            icon: CupertinoIcons.mic,
            onPressed: () =>
                guarded(() => host.setPeerCanSendVoice(peerId, false)),
          ),
        if (guest &&
            host.talk.value.supported &&
            can.contains(JamCapability.talk))
          JamMenuItem(
            title: JamReportStrings.turnOffTalk(target),
            icon: CupertinoIcons.waveform,
            onPressed: () => guarded(() => host.setPeerCanTalk(peerId, false)),
          ),
        if (present)
          JamMenuItem(
            title: JamReportStrings.remove(target),
            icon: CupertinoIcons.person_badge_minus,
            destructive: true,
            onPressed: () =>
                unawaited(jamConfirmRemovePeer(context, host, peerId, target)),
          ),
      ],
      [
        JamMenuItem(
          title: JamReportStrings.dismiss,
          icon: CupertinoIcons.xmark,
          onPressed: () => host.dismissReport(report.id),
        ),
      ],
    ].where((group) => group.isNotEmpty).toList();
  }

  Future<void> _delete(BuildContext context, JamChatEntry entry) async {
    final session = JamSession.read(context);
    final removed = await host.removeChat(entry);
    if (!removed) {
      session.notify(JamChatStrings.deleteFailed, tone: JamNoticeTone.error);
    }
  }
}

/// The reported message as it was: its text, or a voice bubble that plays
/// while the message is still posted.
class _Snapshot extends StatelessWidget {
  const _Snapshot({
    required this.host,
    required this.snapshot,
    required this.posted,
    required this.sender,
  });

  final JamHostEngine host;
  final JamChatEntry snapshot;
  final JamChatEntry? posted;

  /// Who sent it, for a screen reader ("Voice message from Mia, 8
  /// seconds"), as the chat says it.
  final String sender;

  @override
  Widget build(BuildContext context) {
    final colors = context.jamColors;
    final media = snapshot.media;
    final voice = snapshot.kind == ChatMessage.voiceKind && media != null;
    final ground = colors.fill;
    const shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(16)),
    );
    if (!voice) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: JamSpace.md,
            vertical: JamSpace.sm,
          ),
          decoration: ShapeDecoration(color: ground, shape: shape),
          child: Text(
            jamChatPreview(snapshot),
            style: context.jamBody.copyWith(color: colors.label),
          ),
        ),
      );
    }
    final live = posted;
    return LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: AlignmentDirectional.centerStart,
        child: ValueListenableBuilder<JamVoicePlayback>(
          valueListenable: host.voicePlayback,
          builder: (context, playback, _) {
            final JamVoiceBubblePhase phase;
            if (!host.chat.value.canPlayVoice) {
              phase = JamVoiceBubblePhase.cannotPlay;
            } else if (live == null || (live.media?.unavailable ?? false)) {
              phase = JamVoiceBubblePhase.unavailable;
            } else if (playback.key != live.key) {
              phase = JamVoiceBubblePhase.idle;
            } else {
              phase = switch (playback.phase) {
                JamVoicePlaybackPhase.idle => JamVoiceBubblePhase.idle,
                JamVoicePlaybackPhase.loading => JamVoiceBubblePhase.loading,
                JamVoicePlaybackPhase.playing => JamVoiceBubblePhase.playing,
                JamVoicePlaybackPhase.failed => JamVoiceBubblePhase.failed,
              };
            }
            final playing =
                phase == JamVoiceBubblePhase.playing ||
                phase == JamVoiceBubblePhase.loading;
            VoidCallback? toggle;
            if (live != null &&
                phase != JamVoiceBubblePhase.unavailable &&
                phase != JamVoiceBubblePhase.cannotPlay) {
              toggle = () =>
                  unawaited(playing ? host.stopVoice() : host.playVoice(live));
            }
            // Said as the chat says a voice bubble (VOICE.md "Voice
            // bubble"): who, how long, and what a double-tap does.
            final label = [
              JamChatStrings.voiceSpoken(
                sender,
                ChatText.clipSeconds(media.durationUs),
              ),
              if (phase == JamVoiceBubblePhase.unavailable)
                JamChatStrings.voiceUnavailable.toLowerCase(),
              if (phase == JamVoiceBubblePhase.cannotPlay)
                JamChatStrings.voicePlaysOnAndroid,
              if (phase == JamVoiceBubblePhase.failed)
                JamChatStrings.voicePlayFailed,
            ].join(', ');
            final bubble = Container(
              width: jamVoiceBubbleWidth(constraints.maxWidth),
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
              decoration: ShapeDecoration(color: ground, shape: shape),
              child: JamVoiceBubble(
                durationUs: media.durationUs,
                positionUs: live != null && playback.key == live.key
                    ? playback.positionUs
                    : 0,
                phase: phase,
                fallbackText: jamChatPreview(snapshot),
                onToggle: toggle,
              ),
            );
            return Semantics(
              container: true,
              label: label,
              hint: toggle == null
                  ? null
                  : playing
                  ? JamChatStrings.voiceStopHint
                  : JamChatStrings.voicePlayHint,
              onTap: toggle,
              excludeSemantics: true,
              child: bubble,
            );
          },
        ),
      ),
    );
  }
}
