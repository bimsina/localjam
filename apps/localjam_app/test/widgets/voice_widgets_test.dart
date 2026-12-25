/// The voice layer's own widgets (VOICE.md, "UI brief — app"): the
/// composer's mic and its gestures (the 250 ms hold, a tap, sliding to
/// cancel, the screen-reader toggle), the recording strip, the voice
/// bubble's states, the Talk button and banner, and the in-place submenu
/// Report uses. Plain parameters, no engine.
library;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_app/src/design/theme.dart';
import 'package:localjam_app/src/widgets/chat_sheet.dart';
import 'package:localjam_app/src/widgets/menu.dart';
import 'package:localjam_app/src/widgets/progress.dart';
import 'package:localjam_app/src/widgets/talk.dart';
import 'package:localjam_app/src/widgets/voice_bubble.dart';
import 'package:localjam_app/src/widgets/voice_recorder.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  TextDirection direction = TextDirection.ltr,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: jamDarkTheme(),
      home: Directionality(
        textDirection: direction,
        child: Scaffold(body: Center(child: child)),
      ),
    ),
  );
  await tester.pump();
}

/// What a mic button reported.
class _Mic {
  int starts = 0;
  int tooShort = 0;
  final List<bool> ends = [];
  final List<bool> armed = [];

  JamVoiceMicButton button({bool recording = false, bool toggle = false}) =>
      JamVoiceMicButton(
        recording: recording,
        toggle: toggle,
        onHoldStart: () => starts++,
        onHoldEnd: ends.add,
        onTooShort: () => tooShort++,
        onCancelArmed: armed.add,
      );
}

void main() {
  group('the clock', () {
    test('M:SS, floored, never negative', () {
      expect(jamVoiceClock(Duration.zero), '0:00');
      expect(jamVoiceClock(const Duration(milliseconds: 12900)), '0:12');
      expect(jamVoiceClock(const Duration(minutes: 1, seconds: 52)), '1:52');
      expect(jamVoiceClock(const Duration(seconds: -3)), '0:00');
    });

    test('the strip counts down only in the last ten seconds', () {
      const max = Duration(minutes: 2);
      expect(
        JamVoiceRecordingStrip.timeLabel(const Duration(seconds: 12), max),
        '0:12',
      );
      expect(
        JamVoiceRecordingStrip.timeLabel(
          const Duration(minutes: 1, seconds: 52),
          max,
        ),
        '1:52 · 8 seconds left',
      );
      expect(
        JamVoiceRecordingStrip.timeLabel(
          const Duration(minutes: 1, seconds: 59, milliseconds: 500),
          max,
        ),
        '1:59 · 1 second left',
      );
    });

    test('the cancel slide is 96 pt, or a third of a narrow row', () {
      expect(jamVoiceCancelDistance(400), kJamVoiceCancelSlide);
      expect(jamVoiceCancelDistance(200), closeTo(70, 0.01));
    });
  });

  group('the mic', () {
    testWidgets('held for 250 ms starts; a shorter touch says to hold', (
      tester,
    ) async {
      final mic = _Mic();
      await _pump(tester, mic.button());
      final center = tester.getCenter(find.byType(JamVoiceMicButton));

      // A quick tap: no recording, the hint.
      await tester.tapAt(center);
      await tester.pump();
      expect(mic.starts, 0);
      expect(mic.tooShort, 1);

      // 200 ms is still a tap.
      var gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 200));
      expect(mic.starts, 0);
      await gesture.up();
      await tester.pump();
      expect(mic.tooShort, 2);
      expect(mic.starts, 0);

      // 250 ms: a hold. Released in place: send.
      gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 260));
      expect(mic.starts, 1);
      await gesture.up();
      await tester.pump();
      expect(mic.ends, [false]);
      expect(mic.tooShort, 2);
    });

    testWidgets('sliding toward the field arms cancel; back re-arms send', (
      tester,
    ) async {
      final mic = _Mic();
      await _pump(tester, mic.button());
      final center = tester.getCenter(find.byType(JamVoiceMicButton));

      final gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 260));
      await gesture.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(mic.armed, [true]);
      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();
      expect(mic.armed, [true, false]);
      await gesture.moveBy(const Offset(-60, 0));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(mic.ends, [true]);
    });

    testWidgets('right to left, the field is to the right', (tester) async {
      final mic = _Mic();
      await _pump(tester, mic.button(), direction: TextDirection.rtl);
      final center = tester.getCenter(find.byType(JamVoiceMicButton));
      final gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 260));
      await gesture.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(mic.armed, isEmpty);
      await gesture.moveBy(const Offset(240, 0));
      await tester.pump();
      expect(mic.armed, [true]);
      await gesture.up();
      await tester.pump();
      expect(mic.ends, [true]);
    });

    testWidgets('a touch the system takes away is a cancel', (tester) async {
      final mic = _Mic();
      await _pump(tester, mic.button());
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JamVoiceMicButton)),
      );
      await tester.pump(const Duration(milliseconds: 260));
      expect(mic.starts, 1);
      await gesture.cancel();
      await tester.pump();
      expect(mic.ends, [true]);
    });

    testWidgets('with a screen reader it is a toggle: tap starts, tap sends', (
      tester,
    ) async {
      final mic = _Mic();
      await _pump(tester, mic.button(toggle: true));
      expect(find.bySemanticsLabel(JamChatStrings.recordVoice), findsOneWidget);
      await tester.tap(find.byType(JamVoiceMicButton));
      await tester.pump();
      expect(mic.starts, 1);
      expect(mic.tooShort, 0);

      await _pump(tester, mic.button(toggle: true, recording: true));
      expect(
        find.bySemanticsLabel(JamChatStrings.recordingSpoken),
        findsOneWidget,
      );
      expect(find.byIcon(CupertinoIcons.arrow_up), findsOneWidget);
      await tester.tap(find.byType(JamVoiceMicButton));
      await tester.pump();
      expect(mic.ends, [false]);
    });
  });

  group('the recording strip', () {
    testWidgets('time, meter and the hint; Release to cancel once armed', (
      tester,
    ) async {
      await _pump(
        tester,
        const SizedBox(
          width: 360,
          child: JamVoiceRecordingStrip(
            elapsed: Duration(seconds: 12),
            level: 0.5,
          ),
        ),
      );
      expect(find.text('0:12'), findsOneWidget);
      expect(find.byType(JamVoiceLevelMeter), findsOneWidget);
      expect(find.text(JamChatStrings.slideToCancel), findsOneWidget);

      await _pump(
        tester,
        const SizedBox(
          width: 360,
          child: JamVoiceRecordingStrip(
            elapsed: Duration(minutes: 1, seconds: 52),
            level: 0.5,
            cancelArmed: true,
          ),
        ),
      );
      expect(find.text('1:52'), findsOneWidget);
      expect(find.text(JamChatStrings.releaseToCancel), findsOneWidget);
      expect(find.bySemanticsLabel('1:52 · 8 seconds left'), findsOneWidget);

      // Not armed: what is left stands where the hint was.
      await _pump(
        tester,
        const SizedBox(
          width: 360,
          child: JamVoiceRecordingStrip(
            elapsed: Duration(minutes: 1, seconds: 52),
            level: 0.5,
          ),
        ),
      );
      expect(find.text('8 seconds left'), findsOneWidget);
      expect(find.text(JamChatStrings.slideToCancel), findsNothing);
    });

    testWidgets('the screen-reader toggle gets a Cancel button instead', (
      tester,
    ) async {
      var cancelled = 0;
      await _pump(
        tester,
        SizedBox(
          width: 360,
          child: JamVoiceRecordingStrip(
            elapsed: const Duration(seconds: 3),
            level: 0,
            onCancel: () => cancelled++,
          ),
        ),
      );
      expect(find.text(JamChatStrings.slideToCancel), findsNothing);
      await tester.tap(find.text(JamChatStrings.cancelRecording));
      expect(cancelled, 1);
    });
  });

  group('the voice bubble', () {
    Widget bubble(
      JamVoiceBubblePhase phase, {
      int positionUs = 0,
      VoidCallback? onToggle,
    }) => SizedBox(
      width: 240,
      child: JamVoiceBubble(
        durationUs: 12000000,
        positionUs: positionUs,
        phase: phase,
        fallbackText: 'Voice message (0:12)',
        onToggle: onToggle,
      ),
    );

    testWidgets('idle: play, the track, the whole length', (tester) async {
      var taps = 0;
      await _pump(
        tester,
        bubble(JamVoiceBubblePhase.idle, onToggle: () => taps++),
      );
      expect(find.byIcon(CupertinoIcons.play_fill), findsOneWidget);
      expect(find.text('0:12'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.play_fill));
      expect(taps, 1);
    });

    testWidgets('playing: stop, and the time counts up', (tester) async {
      await _pump(
        tester,
        bubble(JamVoiceBubblePhase.playing, positionUs: 4200000),
      );
      expect(find.byIcon(CupertinoIcons.stop_fill), findsOneWidget);
      expect(find.text('0:04'), findsOneWidget);
    });

    testWidgets('loading: the one progress ring', (tester) async {
      await _pump(tester, bubble(JamVoiceBubblePhase.loading));
      expect(find.byType(JamProgressRing), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);
    });

    testWidgets('failed: says so, and plays again on a tap', (tester) async {
      var taps = 0;
      await _pump(
        tester,
        bubble(JamVoiceBubblePhase.failed, onToggle: () => taps++),
      );
      expect(find.text(JamChatStrings.voicePlayFailed), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.play_fill));
      expect(taps, 1);
    });

    testWidgets('unavailable: no button, no track', (tester) async {
      await _pump(tester, bubble(JamVoiceBubblePhase.unavailable));
      expect(find.text(JamChatStrings.voiceUnavailable), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);
    });

    testWidgets('a phone that cannot play: the fallback, and why', (
      tester,
    ) async {
      await _pump(tester, bubble(JamVoiceBubblePhase.cannotPlay));
      expect(find.text('Voice message (0:12)'), findsOneWidget);
      expect(find.text(JamChatStrings.voiceCannotPlayHere), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.play_fill), findsNothing);
    });

    testWidgets('a clip under a second still says 0:01', (tester) async {
      await _pump(
        tester,
        const SizedBox(width: 240, child: JamVoiceBubble(durationUs: 400000)),
      );
      expect(find.text('0:01'), findsOneWidget);
    });

    testWidgets('idle, the length rounds as the fallback text does (§6.8)', (
      tester,
    ) async {
      // 3.84 s: the host writes "Voice message (0:04)" and the screen reader
      // says "4 seconds"; the bubble must not say 0:03.
      await _pump(
        tester,
        const SizedBox(width: 240, child: JamVoiceBubble(durationUs: 3840000)),
      );
      expect(find.text('0:04'), findsOneWidget);
    });

    test('240 pt wide, or 70 % of a narrow panel', () {
      expect(jamVoiceBubbleWidth(402), 240);
      expect(jamVoiceBubbleWidth(300), closeTo(210, 0.01));
    });

    test('the spoken label', () {
      expect(
        JamChatStrings.voiceSpoken('Mia', 12),
        'Voice message from Mia, 12 seconds',
      );
      expect(
        JamChatStrings.voiceSpoken('Mia', 1, mine: true),
        'Your voice message, 1 second',
      );
    });
  });

  group('Talk', () {
    test('the banner: your turn first, then who you can hear', () {
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: null,
          audible: const [],
        ),
        isNull,
      );
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: null,
          audible: const ['Mia'],
        ),
        'Mia is talking',
      );
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: null,
          audible: const ['Mia', 'Theo'],
        ),
        'Mia and Theo are talking',
      );
      expect(
        jamTalkBannerMessage(
          requesting: true,
          talkingFor: null,
          audible: const ['Mia'],
        ),
        JamTalkStrings.waiting,
      );
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: const Duration(seconds: 12),
          audible: const ['Mia'],
        ),
        'Talking… 0:12',
      );
      expect(
        jamTalkBannerMessage(
          requesting: false,
          talkingFor: const Duration(seconds: 52),
          audible: const [],
        ),
        'Talking… 0:52 · 8 seconds left',
      );
    });

    testWidgets('held 150 ms talks until released; a tap says to hold', (
      tester,
    ) async {
      var starts = 0, ends = 0, tooShort = 0, unavailable = 0;
      Widget button(JamTalkButtonLook look) => JamTalkButton(
        look: look,
        onHoldStart: () => starts++,
        onHoldEnd: () => ends++,
        onTooShort: () => tooShort++,
        onUnavailable: () => unavailable++,
      );
      await _pump(tester, button(JamTalkButtonLook.idle));
      expect(find.bySemanticsLabel(JamTalkStrings.buttonLabel), findsOneWidget);
      final center = tester.getCenter(find.byType(JamTalkButton));
      await tester.tapAt(center);
      await tester.pump();
      expect(tooShort, 1);
      expect(starts, 0);

      final gesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 160));
      expect(starts, 1);
      await _pump(tester, button(JamTalkButtonLook.talking));
      expect(find.byIcon(CupertinoIcons.mic_fill), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(ends, 1);

      // Off or full: drawn disabled, and a press says why.
      await _pump(tester, button(JamTalkButtonLook.unavailable));
      await tester.tapAt(center);
      await tester.pump();
      expect(unavailable, 1);
      final hold = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 160));
      await hold.up();
      await tester.pump();
      expect(unavailable, 2);
      expect(starts, 1);
    });

    testWidgets('the banner opens its menu on a tap', (tester) async {
      var blocked = 0;
      await _pump(
        tester,
        JamTalkBanner(
          message: 'Mia is talking',
          groups: [
            [JamMenuItem(title: 'Block Mia', onPressed: () => blocked++)],
          ],
        ),
      );
      expect(find.text('Mia is talking'), findsOneWidget);
      await tester.tap(find.text('Mia is talking'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Block Mia'));
      await tester.pumpAndSettle();
      expect(blocked, 1);
    });
  });

  group('the menu', () {
    testWidgets('a submenu opens in place, titled, and its item acts', (
      tester,
    ) async {
      final picked = <String>[];
      await _pump(
        tester,
        JamMenuButton(
          semanticLabel: 'More',
          groups: [
            [
              JamMenuItem(
                title: 'Report',
                submenu: JamSubmenu(
                  title: 'Why are you reporting this?',
                  groups: [
                    [
                      for (final reason in ['Spam', 'Something else'])
                        JamMenuItem(
                          title: reason,
                          onPressed: () => picked.add(reason),
                        ),
                    ],
                  ],
                ),
              ),
              JamMenuItem(title: 'Copy', onPressed: () => picked.add('Copy')),
            ],
          ],
        ),
      );
      await tester.tap(find.bySemanticsLabel('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Report'));
      await tester.pumpAndSettle();
      expect(find.text('Why are you reporting this?'), findsOneWidget);
      expect(find.text('Copy'), findsNothing);
      expect(picked, isEmpty);
      await tester.tap(find.text('Spam'));
      await tester.pumpAndSettle();
      expect(picked, ['Spam']);
      expect(find.text('Why are you reporting this?'), findsNothing);
    });
  });

  testWidgets('every glyph above is a 44 pt target', (tester) async {
    await _pump(
      tester,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          JamVoiceMicButton(
            recording: false,
            onHoldStart: () {},
            onHoldEnd: (_) {},
            onTooShort: () {},
          ),
          JamTalkButton(
            look: JamTalkButtonLook.idle,
            onHoldStart: () {},
            onHoldEnd: () {},
            onTooShort: () {},
            onUnavailable: () {},
          ),
        ],
      ),
    );
    for (final type in [JamVoiceMicButton, JamTalkButton]) {
      final size = tester.getSize(find.byType(type));
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));
    }
  });
}
