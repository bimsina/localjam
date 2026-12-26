# 1.1.0 — owner checklist before production

1.1.0 (room chat, voice messages, Talk, report and block; protocol 1.5)
goes to the Play **internal testing** track and to a GitHub release. These
are the checks only real phones and the Play Console can do. Promote to
production only after the "Must pass" block.

What overnight testing covered: every package suite, the CLI end to end,
the browser guest in Chrome, and the app on the Android emulator with an
injected WAV as the microphone (the emulator's real mic is silent). Not
covered: a real microphone, Bluetooth, real Wi-Fi airtime, iPhone Safari.

## Must pass (one real Android phone, about 15 minutes)

Install from the internal track. Host a jam with a song playing.

1. **Microphone permission**: the first hold of the mic in Chat shows the
   explanation, then Android's prompt. Deny once: the mic explains and
   nothing records. Allow: it records.
2. **Voice message on the speaker**: hold the mic 5 s and release. Listen
   for: the music dips smoothly (about 150 ms) while you record and comes
   back to full; no click, dropout or jump in the song; the song's position
   does not move. Play the message back: it is your voice, clear, and the
   music dips while it plays and comes back after.
3. **Slide to cancel**: hold, slide left, release: nothing is sent.
4. **Talk with a second phone or a laptop**: join from the second device
   (app or browser) and hold Talk on the phone for 10 s. The other device
   hears you about 0.4 s late with its music lowered, and the banner names
   you. Nothing plays back on the talking phone.
5. **Bluetooth A2DP headphones on the host** (the H1 risk): repeat 2 and 4
   with headphones connected. The music must stay in the headphones in
   full quality the whole time: no switch to "call quality", no route
   change, no pause. This is the check that matters most.
6. **Unplug or disconnect the headphones** while a voice message plays:
   both the music and the voice stop; nothing comes out of the speaker.
7. **A phone call or the assistant** during Talk: Talk stops, the music
   pauses as before, and both behave after the call.
8. **Report and block**: from the second device report a message; the host
   gets "… sent a report." and Reports lists it. Block someone on a guest:
   their messages disappear for that guest only.

## Nice to know (when you have more phones)

- **Same instant (H2)**: two or three phones side by side, someone talks:
  the voice should start together (target within 20 ms on speakers).
  Diagnostics → Voice shows playout error and late drops.
- **iPhone Safari as a browser guest**: voice messages play after "Tap to
  listen", and Talk is audible (older Safari may refuse 16 kHz audio).
- **Screen off (H4, H6)**: a guest with the screen off for 5 minutes still
  hears Talk.
- **Busy hotspot (H3)**: 6–10 phones, two talkers for a minute while the
  next song downloads: the music stays in sync.
- **Two talkers on loudspeakers in one room (H5)**: judge the feedback.

## Play Console before production

- **Content rating (IARC)**: redo the questionnaire. Users can communicate
  (chat, voice messages, live Talk): yes. Block and report: yes. Can be
  limited to invited friends: yes. The saved 1.0.0 answers say "no chat"
  and are wrong for 1.1.0 (`DATA_SAFETY.md`, App content).
- **Data safety**: stays "no data collected" by the reasoning in
  `DATA_SAFETY.md` (audio and messages go only to the other devices in the
  jam, never to the developer). Your call whether Play reads user-to-user
  LAN audio as "shared"; if you decide it does, the form changes.
- **Permissions**: `RECORD_AUDIO` is new; no foreground-service microphone
  type (Talk works only with the app open). Since 1.1.1 the microphone is
  declared optional (`uses-feature ... required="false"`), so the 19
  devices without one that 1.1.0 dropped keep getting updates; on them
  there is no mic button and no Talk button. Promote 1.1.1, not 1.1.0.
- **Release notes** for the store: see the 1.1.0 entry in `CHANGELOG.md`.

## Going live (state on 2026-12-14)

Done: internal testing has 3 (1.1.1). Production has a saved draft promoted
from it, with name and notes and with no 1.0.0 bundle kept; Play says
"Ready to release" and no device is lost. The store description with the
Talk section is saved in Publishing overview, not yet submitted. The website
(privacy page, home, download, support) is pushed to `localjam_website`
main; `privacy.html` says effective 14 December 2026 and covers the
microphone, chat, voice, reports and blocks.

Also done: the website deployed (pushing `localjam_website` main deploys
it); the owner passed the phone checks; the content rating questionnaire was
redone (users interact: yes; block and report: yes; chat moderation: no;
limited to invited friends: yes) and is saved in Publishing overview. The
ratings are unchanged: ESRB Teen, PEGI Parental Guidance, 12+ elsewhere.

Sent for review on 2026-12-14: 3 (1.1.1) to production at a 100 % roll-out
in all countries, with the store description and the content rating, as one
submission from Publishing overview. Approved and released the same day
(Dec 14, 8:54 AM): production shows 3 (1.1.1) "Available on Google Play", and
the public listing has the TALK TO THE ROOM section.

Left:

- After it's live on the public listing, post (marketing, `post.md`).

## 1.1.2 on Google Play (state on 2026-12-27)

4 (1.1.2) is on internal testing and was submitted to production on
2026-12-27, at a 100 % roll-out in all countries, as the only change in
Publishing overview. Managed publishing is off, so it goes live by itself once
Google approves it. No new declaration was asked for, no device is lost, and
the permissions are the same as in 1.1.1. The GitHub release v1.1.2 is
published.

Checked on an emulator with the release build: the update from 1.1.1 keeps the
name and the history, a clean install, hosting, chat (scrolling back, "New
messages", word masking both ways), playing a voice message, a guest's Talk
relayed to another guest, playback with the screen off, the media controls,
and a browser guest in sync. Not checked on this build: a real microphone,
Bluetooth and a phone call (`DEVICE_TESTING.md`).
