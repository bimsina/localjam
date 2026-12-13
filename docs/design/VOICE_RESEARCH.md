# Voice in the room: research (2026-11-28)

Status: research only. Nothing here is specified or built. Inputs: CHAT.md
(protocol 1.4, the `kind` extension point and C11), PROTOCOL.md §1, §6.4,
§6.7, §7, §9/§9.1, WEB_GUEST.md, and `packages/localjam_audio` as it stands.
Platform facts were checked on the web on 2026-11-28; anything not confirmed
from a primary source is marked **unverified**. Sources are numbered [n] at
the end.

## Executive summary

| Feature | Android app | iOS app | macOS app | Browser guest (plain http, LAN IP) |
|---|---|---|---|---|
| **Voice message: record** | Feasible | Feasible, with caveats (session category switch) | Feasible | **Not feasible** (no mic on an insecure origin) |
| **Voice message: play** | Feasible | Feasible | Feasible | Feasible (AAC/M4A decodes everywhere) |
| **Push-to-talk: talk** | Feasible, with caveats (built-in mic only, foreground only) | With caveats (as Android, plus the category switch) | Feasible | **Not feasible** (no mic) |
| **Push-to-talk: listen** | Feasible | Feasible | Feasible | Feasible, with caveats (PCM over WebSocket, scheduled buffers; no AudioWorklet or WebCodecs on http) |
| **Full-duplex group call** | Not recommended (AEC with music, Bluetooth falls to HFP/SCO, sync breaks) | Not recommended (same, plus voice processing reshapes the music path) | With caveats (no Bluetooth issue on wired/built-in) | **Not feasible** to speak; listen-only possible but pointless |

**Bottom line.** Ship **voice messages first**: recorded on native apps only,
AAC-LC in M4A, uploaded over the media plane like §6.4, referenced by a chat
message of a new kind `voice`, played everywhere (browser guests included)
over the music with a local duck. Push-to-talk is a feasible second step if
people ask for it. Full-duplex calls are not recommended: they fight the
product's core promise (high-quality synced music in your headphones) on
every platform.

**The single biggest constraint:** `getUserMedia` (and therefore
`MediaRecorder` with a live mic, and any WebRTC send) only exists in a secure
context, and `http://192.168.x.x` is not one in any shipping browser. The
web guest, which is how iPhones join until the iOS app ships, can listen to
voice but can never produce it. The only fix is TLS, which PROTOCOL.md §9
already rejected for good reasons (below, A.2).

---

## A. Voice messages (record → send → others play)

### A.1 Recording on native (Android, iOS, macOS)

**Candidate: `record` (pub.dev), 7.2.0, published mid-November 2026 [1].**
Actively maintained. Android min SDK 23, iOS 12, macOS 10.15.

| Encoder | Android | iOS | macOS | Web (author's tests) |
|---|---|---|---|---|
| `aacLc` (M4A) | yes | yes | yes | Safari only |
| `opus` | yes, **min SDK 29** | yes, but **in a CAF container** ("may not play outside Apple platforms") | same as iOS | Chrome, Firefox |
| `wav` / `pcm16bits` | yes (not legacy recorder) | yes | yes | yes |

Streaming: `pcm16bits` on every native platform, `aacLc` as ADTS [1] (useful
for push-to-talk, B).

**Defaults that would break LocalJam** (from the config classes [2][3]):

- `AndroidRecordConfig.manageBluetooth` defaults to **true**: it "attempts to
  start a Bluetooth SCO audio connection to a headset". SCO takes the
  headset out of A2DP, so the synced music drops to telephone quality (and
  changes latency) for everyone using Bluetooth headphones on that phone.
  Must be `false`. Also keep `audioManagerMode: modeNormal`, `muteAudio:
  false`, `speakerphone: false`.
- `IosRecordConfig.categoryOptions` defaults to `[defaultToSpeaker,
  allowBluetooth, allowBluetoothA2DP]`. `allowBluetooth` is the HFP option:
  with a Bluetooth headset it routes input *and output* to HFP. Must be
  `[defaultToSpeaker, allowBluetoothA2DP]` only (built-in mic in, A2DP out).
- **Unverified:** whether `record` 7.x on iOS lets the caller keep ownership
  of `AVAudioSession` (no such parameter is documented [3]). It sets
  `.playAndRecord` itself.

**The iOS session conflict.** `localjam_audio` on iOS sets
`.playback/.default` and re-applies it on every engine set-up
(`setUpEngine`, `LocaljamAudioPlugin.swift`). Recording needs
`.playAndRecord`. Two owners of one shared session means: a drift re-anchor
during a recording can flip the category back to `.playback` and kill the
recording; and every category change is an `AVAudioEngine` configuration
change, which the plugin reports as `engineRestarted` and the engine answers
with a re-anchor (an audible gap). Recommendation: **recording lives inside
`localjam_audio`** (iOS/macOS: `AVAudioEngine.inputNode` tap → `AVAudioFile`
AAC writer; Android: `MediaRecorder` AAC/MPEG_4 or `AudioRecord` +
`MediaCodec`), so one component chooses the category: `.playAndRecord` with
`[.defaultToSpeaker, .allowBluetoothA2DP]` while recording, `.playback`
otherwise. `defaultToSpeaker` matters: without it `.playAndRecord` routes
output to the earpiece when no headphones are attached. Whether the switch
costs a music gap on every record start and stop, or whether staying in
`.playAndRecord` for the whole jam is harmless to output quality, is a
hardware question (C.5). `record` remains the fallback on Android only.

**iOS 26 `bluetoothHighQualityRecording`** [4]: full-bandwidth mic and output
on "certain AirPods models", `.default` mode only, falls back to HFP via
`allowBluetoothHFP`, "isn't currently supported in the European Union", and
"may increase input latency ... not recommended for real-time
communication". Useful later for voice messages on AirPods; irrelevant to
calls; not available in the EU.

**macOS** needs `NSMicrophoneUsageDescription` and the
`com.apple.security.device.audio-input` entitlement [1]. No session
categories, so recording does not disturb output.

**Android** records with `RECORD_AUDIO` (runtime permission, asked on first
press of the mic button, behind the app's usual explanation sheet). A
`MIC`/`DEFAULT` source in `MODE_NORMAL` does not touch the output path: music
stays on A2DP, the built-in mic is used even with Bluetooth headphones
connected.

### A.2 Recording in the browser guest: the decisive constraint

- `MediaDevices.getUserMedia()` is on MDN's list of methods that "require a
  secure context" [5]. A secure context is HTTPS, `localhost`/loopback or
  `file:`; `http://192.168.1.7:44100` is none of them.
- **Chrome desktop and Chrome Android** (since M74): `navigator.mediaDevices`
  and the legacy `navigator.getUserMedia` are `[SecureContext]`; on an http
  LAN origin `navigator.mediaDevices` is `undefined` [6].
- **Firefox** (since 68): `getUserMedia` refuses insecure contexts [7];
  `navigator.mediaDevices` is undefined there [8].
- **Safari iOS/macOS:** the same; WebKit treats only `localhost` (not custom
  hosts or LAN IPs) as potentially trustworthy over http [9]. On the iPhone
  this is the case that matters, and it is a hard no.
- `MediaRecorder` itself is not on the secure-context list [5], but with no
  `getUserMedia` there is no live mic stream to give it.
- Chrome's 2025 Local Network Access prompt [10] does not change this: it
  gates requests that cross from a less private address space into a more
  private one, and a page served from the LAN talking to the same LAN host
  crosses nothing. (It also auto-denies its own permission on http pages,
  which would matter only for a cross-space request.)

**Workarounds, and why none is acceptable:**

| Workaround | Verdict |
|---|---|
| Chrome `--unsafely-treat-insecure-origin-as-secure` flag, enterprise policy | Not for guests (owner rule). |
| `localhost` | The page runs on the guest's phone; the host is not its localhost. |
| Self-signed TLS on the host (cert per session, IP SAN) | Every guest gets a full-page "connection is not private" warning on every jam (new IP, new cert); the page would also have to move `ws://` → `wss://` and media to `https://` (mixed content), i.e. the host terminates TLS for everything. Whether a click-through page counts as a secure context for `getUserMedia` in Safari iOS is **unverified**. PROTOCOL.md §9 already explains why this is a bad trade. |
| A CA installed on guests' phones (iOS configuration profile) | Defeats "no install". |
| HTML Media Capture: `<input type=file accept="audio/*" capture>` (works on http, it is a file input) | Android Chrome hands off to a recorder app if the device has one [11]; iOS Safari has been reported to offer the photo library and **video** recorder and return `video/quicktime` [12] (**unverified on iOS 26**). A clumsy fallback, not a voice-message UX. Also needs browser uploads (WEB_GUEST.md D5, phase 2, not built). |

Conclusion: **browser guests play voice messages but do not record them.**
The composer on the web page shows no mic button (not a disabled one with an
explanation they cannot act on; a one-line hint "Voice messages can be
recorded in the LocalJam app" is enough). PROTOCOL.md §9's list of what needs
a secure context ("service workers, PWA install and the wake lock") should
gain "microphone capture" when this is specified.

### A.3 Codec choice: AAC-LC in M4A

| | Records natively on Android/iOS/macOS | Plays in Android app | Plays in iOS/macOS app | Plays in Safari iOS | Plays in Chrome/Firefox |
|---|---|---|---|---|---|
| **AAC-LC / M4A** | yes (all, `record` and platform APIs) | yes (MediaCodec; the plugin already plays M4A songs) | yes (AVAudioFile) | yes (`decodeAudioData`, `<audio>`) | Chrome yes; Firefox via OS decoders (Linux needs system FFmpeg, edge case) |
| Opus / Ogg | Android only, API 29+ | yes | **unverified** (AVAudioFile reads Opus in CAF; Ogg not confirmed) | `<audio>` since 18.4 [13]; `decodeAudioData` **unverified** | yes |
| Opus / CAF (Apple's) | iOS/macOS only | no (needs remux) | yes | likely; unverified | no |
| Opus / WebM | none natively | yes | unverified | WebM Opus via `decodeAudioData` has had a bumpy history [14] | yes |

Only AAC-LC/M4A records on every native target and plays on every target
with no transcode. Settings: mono, 24 kHz (or 44.1 kHz if a device refuses),
**32 kb/s**: speech-transparent, 60 s ≈ 240 KB. No transcode on the host:
the host never decodes voice, it stores and serves bytes.

Aside, for WEB_GUEST.md: Safari 18.4 added Ogg Opus and Vorbis playback [13],
so "Ogg does not play in Safari" is now true only for older iOS and
possibly for `decodeAudioData` (unverified). Worth a device test of the
existing Ogg path.

### A.4 Transport: the media plane, not the control plane

Voice bytes never go through `/ws` (256 KB per message, 256 KB/s per peer,
4 MB queue per peer: one voice note fanned out to 32 peers would be the
biggest thing the control plane ever carried). Two steps, reusing §6.4's
machinery and §6.7's nonce/permission/rate rules:

```
POST /chat/media                                   (1.5)
Authorization: Bearer <token>
X-LocalJam-Upload-Key: <welcome.you.uploadKey>
X-LocalJam-Mime: audio/mp4
X-LocalJam-Duration-Us: 12340000
Content-Length: <n>                                (≤ 1 MiB; 411 without)
<raw M4A bytes>
→ 201 { voiceId: "v_<12 hex of sha256>", mime, sizeBytes, durationUs }
  400 not an M4A (host checks the `ftyp` box) · 401 · 403 (no key / no
  send right / no voice right) · 408 stall · 413 > 1 MiB or > 120 s
  · 429 one in flight per peer · 507 voice store full

G→H request { action: "chat_send", kind: "voice", voiceId,
              text?: <ignored; the host writes the fallback>, nonce }

H→* chat { id, kind: "voice", from, name, at, nonce?,
           text: "Voice message (0:12)",            // fallback for 1.4 clients
           voice: { id: "v_…", durationUs, mime: "audio/mp4", sizeBytes } }

GET /chat/media/{voiceId}        bearer; Range honoured; 404 once evicted
welcome.chat.kinds: ["text", "voice"]       // only when the host accepts voice
permissions.policy.sendVoice    (bool, absent = false; on in all presets)
capability "send_voice"          (overrides; not applied to co-hosts)
```

Why this shape:

- **C11 already works for it.** A 1.4 client shows the `text` fallback in
  the right place, removal and unread counts agree, nothing else changes.
  A 1.5 client on a 1.4 host sees no `"voice"` in `kinds` and hides the mic.
- **Two steps** keep posting in `chat_send`, so the nonce dedup, the
  `not_allowed`/`busy` path, the chat rate and the optimistic bubble are the
  ones 1.4 already has. An uploaded voice no `chat_send` references within
  60 s is dropped. Content-addressed ids make a re-upload after a reconnect
  idempotent, as in §6.4.
- **A separate `sendVoice` switch** lets a host keep text and stop voice
  (noise, a loud room) without a new mechanism. Optional; folding voice into
  `send_messages` is also defensible.
- **Host-probed duration.** The host reads the M4A `mvhd`/`mdhd` duration
  itself (the tag reader already parses MP4), refuses past 120 s + slack,
  and uses its own value in the message: never the sender's claim.

**Caps (host policy, §9.1 additions):** 120 s and 1 MiB per note; 1 voice
note per 5 s per peer (on top of the chat rate); one voice upload in flight
per peer; **voice store 32 MB in memory**, oldest evicted first (the message
stays, its fetch turns `404`, clients show "No longer available"); a voice
removed from chat, or whose message leaves the backlog, frees its bytes
immediately. Worst case one note fanned out to 31 guests is ~31 MB of LAN
transfer, which Wi-Fi absorbs in seconds; guests fetch lazily (when the
bubble is on screen or tapped), never during a music prefetch if they can
wait.

**Session-only, like chat (C10).** Bytes live in host memory, never on disk;
guests hold fetched notes in memory (the web page already has an in-memory
media cache under a budget) and drop them at session end. Nothing in Past
jams.

### A.5 Playing a voice note over synced music

Rule: **the music never stops and never moves.** The room's timeline is the
host's; a voice note is a local overlay on one device.

- Duck the music **locally, by gain only** (to ~25 %) while the note plays,
  ramped over ~150 ms, restored after. No pause, no re-anchor, so §5.4 sync is
  untouched (a gain change does not move the schedule).
- Play the note through **a second, unscheduled "cue" voice inside
  `localjam_audio`**, not a third-party player:
  - Android: a second `AudioTrack`/`MediaPlayer` with `USAGE_MEDIA` and **no
    audio-focus request**. A package such as `just_audio` or `audioplayers`
    requests `AUDIOFOCUS_GAIN` by default; the plugin's `AudioFocusPolicy`
    reads the resulting `AUDIOFOCUS_LOSS` as "the user started another
    player" and stops the music for good (`interruptionBegan{shouldResume:
    false}`). The duck reuses the existing `setVolume` path (`DUCK_VOLUME`).
  - iOS/macOS: a second `AVAudioPlayerNode` on the same engine, into the
    main mixer; music node volume ramped. No session change.
  - Web: the note decoded with `decodeAudioData` (small) into its own
    `AudioBufferSourceNode`, a `GainNode` on the music path; on iOS it rides
    the existing `MediaStreamAudioDestinationNode` → `<audio>` route, so it
    survives screen lock like the music.
- Output latency: irrelevant for a note (it is not synced to anything).

### A.6 Permissions and store declarations

- **Android:** `RECORD_AUDIO` in the app manifest (not in the plugin's
  merged manifest, so the CLI/other embedders do not inherit it). No
  `FOREGROUND_SERVICE_MICROPHONE` if recording stops when the app leaves the
  foreground (recommended for v1: a note in progress is cancelled on
  background, with a toast). Continuing to record with the screen off would
  need the `microphone` FGS type, which cannot be started from the
  background (while-in-use rule) [15] and needs its own Play Console
  foreground-service declaration [15].
- **Play Data safety:** the project's stance (docs/release/DATA_SAFETY.md) is
  that data moving device-to-device on the LAN, never to the developer or a
  third party, is not "collected"; Google's text says only data
  "transmitted off the device" to the developer/third parties is [16]. Voice
  notes follow the same reasoning as songs and chat. Owner to re-confirm,
  and to add a "Voice or sound recordings: not collected, why" row. The
  IARC answer "no chat ... no online interaction" needs revisiting for chat
  already; voice is the same answer.
- **iOS/macOS:** `NSMicrophoneUsageDescription` ("LocalJam uses the
  microphone only while you hold the record button, to send a voice message
  to the people in your jam."); macOS entitlement. App Store privacy label
  "Audio Data": same not-collected reasoning (Apple's "collect" is also
  about the developer/partners); **owner decision**.
- PRIVACY.md gains a bullet like the chat one.

---

## B. Live voice: push-to-talk and group calls

### B.1 Options

| Option | What it takes | Fit |
|---|---|---|
| **WebRTC** (`flutter_webrtc` 1.7.0, Android/iOS/macOS/web [17]) with the host as signalling over `/ws` | SDP/ICE relayed as new control messages; `iceServers: []`; LAN host candidates only | Works offline on native. The heavy part is everything around it (B.2, B.3). |
| **Opus over a WebSocket** (`opus_dart` + `opus_flutter`, libopus 1.3.1 via FFI [18]) | 20 ms frames, ~24 kb/s, relayed by the host on a dedicated `/voice` socket | Simple, one transport (TCP; fine on a LAN with a 150–250 ms jitter buffer). No AEC included. |
| **PCM16 @ 16 kHz over a WebSocket** | 32 KB/s per talker; host fan-out to 31 ≈ 1 MB/s | Simplest, no codec dependency, and the browser can play it (B.2). Good enough for push-to-talk. |
| Raw UDP from Dart | `RawDatagramSocket` on native only | Browsers cannot do UDP; PROTOCOL.md §1 deliberately has none. Not worth a second transport. |

**WebRTC on the LAN, offline:**

- `RTCPeerConnection` is not on MDN's secure-context list and its page shows
  no secure-context notice [5][19]; a 2018 W3C thread confirms it was never
  gated in shipping browsers [20]. Browser **receive-only** WebRTC on http is
  therefore plausible (**unverified on Safari iOS 26**). Sending needs
  `getUserMedia`, so a browser can never talk (A.2).
- **mDNS candidate obfuscation:** a page without a camera/mic permission
  gets its host candidates as random `*.local` names, not IPs [21]. On http
  it can never get that permission, so browser candidates are always
  obfuscated. Offline this still works **if the other side is native with
  real IP candidates**: the browser's connectivity checks reach the native
  side, which learns a peer-reflexive candidate (standard ICE). Browser ↔
  browser needs `.local` resolution, which is unreliable on Android and on
  hotspots [22][23]. So any WebRTC topology must be **host-centred**, never
  a browser mesh.
- Native `flutter_webrtc` does not obfuscate (**unverified for 1.7.0**; it
  is a browser privacy feature).

**Topology for N ≤ 32.** Mesh is N(N−1)/2 links and N−1 encodes per phone:
fine at 3–4 people, absurd at 32. A host SFU in Dart means an RTP/SRTP/DTLS
stack the project does not have; `flutter_webrtc` on the host as a
forwarder re-encodes or mixes per peer (**unverified** how cheaply libwebrtc
forwards a remote track), on the same phone that serves media and holds the
clock. **Push-to-talk avoids all of it:** one talker at a time (host-granted
floor), the host relays one stream to everyone, no mixing, no echo
cancellation needed when nobody receives while sending.

**Echo cancellation is free only inside voice-call modes:** WebRTC's APM on
every platform; iOS voice-processing I/O (`setVoiceProcessingEnabled`), which
also ducks other audio unless configured (iOS 17+
`voiceProcessingOtherAudioDuckingConfiguration`, levels min/mid/max [24]);
Android `VOICE_COMMUNICATION` source with `AcousticEchoCanceler`, which the
CDD says devices should provide [25], but whether it uses `USAGE_MEDIA` music
as its echo reference is device-dependent and **unverified** [26]. Each of
these turns the device into a phone call, which is exactly the problem in
B.2.

### B.2 The music problem

Everyone has synced music in their headphones. Opening a mic changes the
audio path:

- **Bluetooth classic:** A2DP is output-only; a headset mic means HFP/SCO,
  mono 8 kHz (CVSD) or 16 kHz (mSBC), for input *and* output, for as long as
  the mic is open [27][28]. iOS `.playAndRecord` with `allowBluetoothHFP`
  does this; `allowBluetoothA2DP` without HFP keeps A2DP out and uses the
  phone's built-in mic (developers report this option being flaky on some
  iOS versions [29]). Android does it when anything sets a Bluetooth
  communication device (`setCommunicationDevice`, `startBluetoothSco`, or
  `record`'s default `manageBluetooth`) [30][2]. Android 17's audio-managed
  SCO moves the decision into the audio framework, keyed on streaming
  activity [31]: **verify** that a `VOICE_COMMUNICATION` capture alone does
  not now pull a headset into SCO.
- **LE Audio:** Google lists concurrent mic and high-fidelity playback as an
  LE Audio use case [32], so on LE Audio headsets the drop may not happen.
  Device support is still sparse; LocalJam cannot rely on it.
- **iOS AirPods "high quality recording"** (iOS 26) keeps full bandwidth but
  adds input latency, is not for real time and is not in the EU [4].
- **Voice-processing modes** (iOS VPIO, Android `MODE_IN_COMMUNICATION`)
  process or reroute the app's own output; music played through them may be
  ducked, downmixed or resampled (**unverified per device**). Android
  `MODE_IN_COMMUNICATION` is also one of the modes the plugin treats as "a
  call owns the audio path" (`isCallAudioMode`): it would stop the app's own
  music. That would have to change for calls.

**Consequences for the ±40 ms goal (§7, §5.4):**

- An A2DP ↔ HFP/SCO switch is a route change: output latency jumps (A2DP
  typically 150–300 ms, SCO far less), the plugin emits `routeChanged` or
  `engineRestarted`, the engine re-anchors, and the per-route calibration key
  (`currentRouteId`) changes. Every mic open and close = a gap, a re-anchor
  and a different latency. For push-to-talk that is a glitch per press; for
  a call it is telephone-quality music for the whole call, on that person's
  phone only.
- On iOS, the `.playback` ↔ `.playAndRecord` switch itself is an engine
  configuration change → `engineRestarted` → re-anchor (A.1).
- Voice-processing output paths report different latencies, so §7
  calibration done in `.playback` no longer holds.
- Browser listeners are unaffected (they never open a mic).

Hence the push-to-talk rule: **built-in mic, A2DP output untouched, normal
mode, no voice processing**; duck the music locally on receivers (A.5) and
on the talker while the button is held. Accept no AEC: half duplex does not
need it, and with headphones the mic hears little music. A talker on a
loudspeaker leaks music into the stream; noise suppression (platform NS, or
a hint "use headphones") is enough.

**Browser listening to push-to-talk:** AudioWorklet [33] and WebCodecs [5]
are secure-context-only, so on http the page cannot run a worklet jitter
buffer or decode Opus with `AudioDecoder`. What it can do: receive PCM16
chunks on a WebSocket and schedule each as an `AudioBufferSourceNode` with
`start(when)`, which is what the plugin's web side already does for music.
That is the reason to send PCM16 (or IMA-ADPCM, 4:1) rather than Opus if
browsers must hear push-to-talk. Receive-only WebRTC is the alternative
(unverified on Safari).

### B.3 Background, battery, policy

- **Android:** listening in the background is fine under the existing
  `mediaPlayback` FGS. Talking with the app in the background needs
  `mediaPlayback|microphone`; the `microphone` type requires `RECORD_AUDIO`
  and `FOREGROUND_SERVICE_MICROPHONE`, cannot be started from the background,
  and must be declared in Play Console with a justification [15]. Combining
  types is allowed [15]; adding the microphone type when the user first
  holds the button in the foreground is the way (**verify** that changing
  the running service's type with `startForeground` behaves on Android 14–16).
  Recommendation: talk only while the app is visible.
- **iOS:** `UIBackgroundModes audio` (already declared) keeps a playing jam
  alive and lets it play incoming talk. Starting mic capture from the
  background is refused by the session (**unverified exact rule**).
  Apple's PushToTalk framework is the sanctioned background-PTT path, but it
  wakes the app with a `pushtotalk` **APNs** push [34][35]: it needs the
  internet and an Apple push server, so it is not an option offline.
- **Battery:** recording a note is negligible. Push-to-talk adds a WebSocket
  frame stream only while someone talks. A WebRTC call with voice processing
  on 32 phones is a continuous encode/decode per peer and keeps the CPU and
  radio busy for the whole call.

---

## C. Recommendation

### C.1 Order

1. **Voice messages, native recording, playback everywhere** (protocol 1.5).
   Feasible on all three app platforms now; the web page plays them.
2. **Push-to-talk, native talkers, everyone listens** (protocol 1.6), only if
   real jams ask for it: host-granted floor, PCM16 16 kHz on a `/voice`
   WebSocket, built-in mic, local ducking, foreground only.
3. **Full-duplex group calls: not recommended.** Deferred indefinitely. If
   ever: native only, small groups (≤ 4, mesh WebRTC), music paused or
   accepted at HFP quality, clearly a different mode from "jam".

### C.2 Effort (rough agent-days)

| Work | Voice messages | Push-to-talk (after VM) |
|---|---|---|
| Core + net: protocol, host voice store, `/chat/media` routes, caps, tests, CLI `--say-voice <file>` | 2–3 | 2 (floor control, `/voice` socket, relay, limits) |
| `localjam_audio`: recording (Android, iOS/macOS with session ownership), cue player + duck (Android, Apple, web) | 3 | 2–3 (streaming capture, streaming cue playback, jitter buffer) |
| Client engine (`JamChatEntry` voice fields, fetch/cache, outbox for uploads) | 1–2 | 1–2 |
| App UI (hold-to-record, waveform-free bubble with duration and play, permission sheet) | 2 | 2 |
| Web page (play bubble, no mic, hint) | 1 | 1 (PCM scheduler) |
| E2E + docs (PROTOCOL, PRIVACY, DATA_SAFETY) | 1 | 1 |
| **Total** | **≈ 10–12** | **≈ 9–11 more** |

Full-duplex calls: 20+ agent-days for something that still sounds and syncs
worse than the jam does today.

### C.3 Protocol sketch (1.5)

As A.4. Additive: one welcome kind, one message field (`voice`), one request
field (`voiceId`), one policy field (`sendVoice`), one capability
(`send_voice`), two token-gated routes, no new error code (`not_allowed`,
`busy` and the HTTP statuses of §6.4). §9: voice bytes are plaintext on the
LAN, readable by the host and anyone on the segment, like chat; §9.1 rows
for the caps above.

### C.4 Risks

- iOS session ownership between recording and the scheduled music (A.1); the
  biggest engineering risk of voice messages.
- A future dependency silently requesting audio focus (Android) or setting
  the session category (iOS) and stopping the music: keep playback and
  capture inside `localjam_audio`.
- Bluetooth: any code path that starts SCO/HFP degrades the music on that
  phone (B.2).
- Host memory: 32 MB voice store on top of the media cache on low-end
  Android hosts.
- Expectation gap: iPhone guests (web) can hear but not record until the iOS
  app ships; the UI must say so plainly once, not hide it.
- Moderation: voice is harder to skim than text; the host's `sendVoice`
  switch and removal cover it.

### C.5 Owner tests on real hardware

1. Android host + Android guest, Bluetooth (A2DP) headphones on both: record
   a note while music plays; confirm music stays at full quality, no gap, no
   re-sync, and the note used the phone mic.
2. Same on an iPhone (when the iOS app exists): `.playAndRecord` +
   `allowBluetoothA2DP` + `defaultToSpeaker` while recording; measure any
   music gap on record start/stop; try staying in `.playAndRecord` for the
   whole jam and listen for any quality or volume change; AirPods with and
   without iOS 26 high-quality recording (outside the EU).
3. A voice note arriving over music on Android, iPhone Safari (screen locked
   and unlocked), desktop Chrome/Firefox: duck audible, music in sync after.
4. iPhone Safari on the http join URL: confirm `navigator.mediaDevices` is
   undefined (expected), and that `<input accept="audio/*" capture>` returns
   what (for the record).
5. Safari iOS 26: `decodeAudioData` on an Ogg Opus file (WEB_GUEST.md
   claim) and on the M4A notes.
6. If push-to-talk goes ahead: Android `VOICE_COMMUNICATION` capture with
   Bluetooth headphones on Android 16/17 devices (does SCO start?); talker on
   loudspeaker (music leak level); 20 guests listening, latency end to end.

---

## Sources

1. record on pub.dev (7.2.0, encoder tables, setup): https://pub.dev/packages/record
2. record `AndroidRecordConfig` (manageBluetooth default true): https://pub.dev/documentation/record/latest/record/AndroidRecordConfig-class.html
3. record `IosRecordConfig` (default categoryOptions): https://pub.dev/documentation/record/latest/record/IosRecordConfig-class.html
4. Apple, `bluetoothHighQualityRecording` (iOS 26): https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions-swift.struct/bluetoothhighqualityrecording
5. MDN, features restricted to secure contexts: https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts/features_restricted_to_secure_contexts
6. Chromium PSA, getUserMedia secure origins only from M74: https://groups.google.com/g/discuss-webrtc/c/QUdwwa-83K8
7. Mozilla, camera/mic require HTTPS in Firefox 68: https://blog.mozilla.org/webrtc/camera-microphone-require-https-in-firefox-68/
8. MDN, `Navigator.mediaDevices`: https://developer.mozilla.org/en-US/docs/Web/API/Navigator/mediaDevices
9. WebKit bug 220184 (secure context, localhost only): https://bugs.webkit.org/show_bug.cgi?id=220184
10. Chrome, Local Network Access: https://developer.chrome.com/blog/local-network-access and https://wicg.github.io/local-network-access
11. web.dev, recording audio (HTML Media Capture): https://web.dev/articles/media-recording-audio
12. WebKit bug 242110 (iOS `accept="audio/*" capture` behaves as video): https://bugs.webkit.org/show_bug.cgi?id=242110
13. WebKit, Safari 18.4 features (Ogg Opus/Vorbis, MediaRecorder WebM): https://webkit.org/blog/16574/webkit-features-in-safari-18-4/
14. WebKit bug 238546 (WebM Opus inconsistent): https://bugs.webkit.org/show_bug.cgi?id=238546
15. Android, foreground service types (microphone, mediaPlayback, Play declaration): https://developer.android.com/develop/background-work/services/fgs/service-types
16. Google Play, Data safety form guidance: https://support.google.com/googleplay/android-developer/answer/10787469
17. flutter_webrtc on pub.dev (1.7.0): https://pub.dev/packages/flutter_webrtc
18. opus_dart / opus_flutter (libopus 1.3.1): https://pub.dev/packages/opus_dart and https://pub.dev/packages/opus_flutter
19. MDN, `RTCPeerConnection`: https://developer.mozilla.org/en-US/docs/Web/API/RTCPeerConnection
20. W3C webrtc-pc thread on `[SecureContext]` (2018): https://lists.w3.org/Archives/Public/public-webrtc-logs/2018Jul/0161.html
21. Chromium PSA, private IPs in WebRTC become mDNS names (capture permission exemption): https://groups.google.com/g/discuss-webrtc/c/6stQXi72BEU
22. IETF draft, mDNS ICE candidates: https://datatracker.ietf.org/doc/html/draft-ietf-mmusic-mdns-ice-candidates
23. Mozilla bug 1698141 (mDNS candidates break same-LAN P2P): https://bugzilla.mozilla.org/show_bug.cgi?id=1698141
24. Apple, `voiceProcessingOtherAudioDuckingConfiguration` / WWDC23 "What's new in voice processing": https://developer.apple.com/documentation/avfaudio/avaudioinputnode/voiceprocessingotheraudioduckingconfiguration and https://developer.apple.com/videos/play/wwdc2023/10235/
25. AOSP, audio pre-processing (AEC on VOICE_COMMUNICATION): https://source.android.com/docs/core/audio/implement-pre-processing
26. Samsung developer forum, built-in AEC with music playback: https://forum.developer.samsung.com/t/built-in-aec-cancels-human-voice-how-to-configure-correctly/41426
27. Apple forums, playAndRecord moves Bluetooth to HFP: https://developer.apple.com/forums/thread/729659
28. Meta wearables docs (HFP drops output to 8/16 kHz mono): https://wearables.developer.meta.com/docs/develop/dat/microphones-and-speakers/
29. Apple forums, `allowBluetoothA2DP` with playAndRecord on iOS 17: https://developer.apple.com/forums/thread/737904
30. Chromium commit, communication mode moves Bluetooth output to SCO: https://chromium.googlesource.com/chromium/src/+/78d0de138346e6edfc8c33bdd22c45b3eec4f3d0
31. AOSP, audio-managed SCO rearchitecture: https://source.android.com/docs/core/audio/sco-audio-mgmt
32. Android, LE Audio overview: https://developer.android.com/guide/topics/connectivity/ble-audio/overview
33. MDN, `BaseAudioContext.audioWorklet` (secure context): https://developer.mozilla.org/en-US/docs/Web/API/BaseAudioContext/audioWorklet
34. Apple, PushToTalk framework / WWDC22: https://developer.apple.com/documentation/pushtotalk and https://developer.apple.com/videos/play/wwdc2022/10117/
35. Apple forums, PushToTalk push type and background launch: https://developer.apple.com/forums/thread/761553
