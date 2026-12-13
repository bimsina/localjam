/// Who is talking (docs/design/VOICE.md "UI brief — web guest", PROTOCOL.md
/// §6.9): one line under the page's header — "Mia is talking", "Mia and
/// Theo are talking" — while anyone this page hears holds the floor, and
/// nothing otherwise. Screen readers hear it change (a polite live region,
/// `aria-live="polite"` in the browser).
///
/// The page listens to Talk and never talks (V33: no microphone on a
/// plain-http page): there is no Talk button. Blocked people are never
/// named, and nothing shows when only they talk (V9). The voice itself is
/// the engine's: decoded and scheduled at the room's instant through B's
/// web plugin, on the audio the page's "Tap to listen" woke.
library;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:localjam_client/localjam_client.dart';
import 'package:material_ui/material_ui.dart';

import 'chat_section.dart' show chatRosterNames;
import 'design.dart';
import 'room.dart';
import 'widgets.dart';

/// The line's copy.
abstract final class TalkCopy {
  static const String someone = 'Someone';

  /// "Mia is talking", "Mia and Theo are talking", "Mia, Theo and Sam are
  /// talking"; empty for nobody.
  static String line(List<String> names) => switch (names) {
    [] => '',
    [final one] => '$one is talking',
    [...final rest, final last] => '${rest.join(', ')} and $last are talking',
  };
}

/// The names [room] shows for the people it hears talking, in grant order:
/// the chat's roster names ("Sam 2" and all), else the talker's own.
List<String> audibleTalkerNames(ListenerRoom room, JamTalkState talk) {
  final audible = talk.audible;
  if (audible.isEmpty) return const [];
  final live = chatRosterNames(room);
  return [
    for (final t in audible)
      live[t.peerId] ??
          (t.name.trim().isEmpty ? TalkCopy.someone : t.name.trim()),
  ];
}

/// The line, or nothing.
class TalkLine extends StatelessWidget {
  const TalkLine({super.key, required this.room});

  final ListenerRoom room;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<JamTalkState>(
    valueListenable: room.talk,
    builder: (context, talk, _) {
      final c = colorsOf(context);
      final text = TalkCopy.line(audibleTalkerNames(room, talk));
      return AnimatedSize(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: text.isEmpty
            ? const SizedBox(width: double.infinity)
            : Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Semantics(
                  container: true,
                  liveRegion: true,
                  label: text,
                  excludeSemantics: true,
                  child: Row(
                    children: [
                      Icon(
                        CupertinoIcons.speaker_3_fill,
                        size: 18,
                        color: c.label,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: PageType.subheadline.copyWith(
                            color: c.label,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
      );
    },
  );
}
