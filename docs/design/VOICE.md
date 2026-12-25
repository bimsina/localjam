# Voice and room safety — design brief (2026-12-13)

Three things that ship together in app 1.1.0, on protocol 1.5:

- **Report and block** — chat hardening. A guest can report a message or a
  person to the host, who sees the report in the app and can act on it;
  anyone but the host can block someone on their own device, which hides
  that person's messages and silences their Talk for them.
- **Voice messages** — hold the mic in the chat composer, release to send a
  recording of up to two minutes. The host keeps it in memory with the rest
  of the chat; everyone can play it, browsers included.
- **Talk** — hold a button and speak to the whole room, live, over the
  music. The host grants at most two talkers at a time and relays their
  voice; every phone plays it at the same instant, the way the music is
  played, and lowers its own music while anyone talks.

Nothing is written to disk on any device, nothing reaches the developer,
and when the jam ends it is all gone.

Status: shipped in 1.1.0 (2026-12-13): audio (Android; web playback),
core, net, client, app, web and CLI, each with an independent review whose
fixes landed with tests; E2E passed on an Android emulator, the browser
guest and the CLI, older clients and hosts included. Owner
hardware checks (H1–H6) and the release checklist are in
`docs/release/CHECKLIST_1.1.md`. Protocol 1.5 (additive; `v` stays 1).
PROTOCOL.md §6.8 (voice messages and attachments), §6.9 (Talk) and §6.10
(reports and blocking) are the normative text, with edits to §1, §2.1, §3.1,
§3.2, §5.2, §5.6, §8, §9, §9.1 and §10; this brief adds the reasons, the
engine API the app, the web page and the CLI build against, the UI, the
tests, the E2E plan and the work split. `docs/design/VOICE_RESEARCH.md` is
the research it rests on (platform audio, codecs, browsers, store rules).
Where the built code differs from this brief, "## Deviations" says so.

Native app (host and guest; Android records and talks, iOS/macOS for now
neither record nor play voice), web guest (plays voice messages and hears
Talk, cannot record or talk) and the reference CLI get all three.

## Decisions

Owner decisions are marked *(owner)*; the rest are this brief's.

| # | Decision | Reason |
|---|---|---|
| V1 | **Scope** *(owner)*: report and block; voice messages; Talk (hold to talk, to the whole room). No hands-free "Huddle", no direct messages, no calls. | Huddle waits until real-device tests show the music survives echo cancellation (VOICE_RESEARCH B.2). DMs relayed by the host would be private in name only (§9, as C1). |
| V2 | **Shared layers** *(owner)*: chat messages keep the 1.4 `kind` extension point; recordings are **attachments** in a host-memory store, shaped to carry photos later; the voice layer (recorder, capture, clip and stream playout, music duck) lives in `localjam_audio`; live voice rides its own WebSocket, `/voice`, never `/ws`. | One store, one playback layer and one socket serve both features and the next ones. Voice on `/ws` would put 25 frames/s per talker in front of every control message (TCP head-of-line, the 256 KB/s control rate, the 4 MB backlog drop) and tangle two very different bound sets. |
| V3 | **Two capabilities** *(owner)*: `send_voice` (policy `sendVoice`) and `talk` (policy `talk`). Absent decodes false; a 1.5 host always writes both; on in every preset; room-wide or per person; the room switch never reaches co-hosts and overrides are not applied to them; presets ignore them (as `sendMessages`, `guests_can.dart`). | Same reasoning as C3/C4: social rights are not music rights, a muted guest promoted to co-host can talk, and absent grants nothing. |
| V4 | **A voice message needs `send_messages` and `send_voice`.** Talk needs only `talk`. | A voice message *is* a chat message: turning someone's messages off must silence their voice messages too, with one switch. Talk is a different medium the host may want on while the chat is off (a quiet chat at a loud party), so it gets its own switch, and the host's "turn off" actions name each one. |
| V5 | **Reports go to the host only** *(owner)* — a report of a message and a report of a person (Play's UGC policy asks for both). The host sees them in the app and can delete the message, turn the person's messages, voice messages or Talk off, or remove them. Rate-limited, deduplicated, never broadcast, no developer email. | Nobody outside the room is involved in a local jam; the host is the only moderator there is. |
| V6 | **A report is a `request`** (`report`) answered by `report_received { nonce }` to the reporter alone; refusals carry the nonce (`not_allowed`, `busy`). `welcome.reports: true` announces support. | The request limiter, nonce error path and older-host tolerance come for free (as C5). The acknowledgement lets the UI say "Report sent to the host" truthfully, and a 1.4 host's silence is caught by the announcement instead of a timeout. |
| V7 | **The host sees who reported** (name and peerId); co-hosts see no reports. | A host acting on an anonymous report cannot weigh it (or notice one person reporting everyone); co-hosts are trusted with music, not with who complained about whom. The reporter is told nothing more than "sent to the host". |
| V8 | **The host has no Report and no Block; nobody can block the host.** Guests and co-hosts can block guests and co-hosts. | The host moderates directly (delete, turn off, remove); blocking would only hide abuse from the one person who can stop it. The host's messages and Talk carry the room ("next song is mine", "we're leaving"), and a guest who cannot stand the host can leave. *(The lead leaned this way; this brief decides it.)* |
| V9 | **Block is local** *(owner)*: hides that person's text and voice messages entirely (no placeholder, no unread count, no toast) and does not play their Talk; session-only; never on the wire; the blocked person is not told. | A collapsed "blocked message" line still invites a look; a block exists to stop seeing. Nothing to store, nothing to leak. |
| V10 | **A block follows the person across a rejoin** through a new roster field, **`formerPeerIds`** (§3.2), plus `chat_recredit`. | `chat_recredit` alone is not enough: the host sends it only when the returning device had messages in the backlog (`host_server.dart` `_recreditChat`), so someone who only talked would come back unblocked under a new peerId. `formerPeerIds` reveals nothing a re-credit does not. |
| V11 | **Voice messages are recorded on native only** *(owner)* — Android now, iOS later; browsers play but cannot record. | A plain-`http` page has no `getUserMedia` (secure context, §9, VOICE_RESEARCH A.2). |
| V12 | **AAC-LC in M4A, mono, ~24 kHz, ~32 kb/s; at most 2 min and 1 MiB** *(owner)*. B falls back to 44.1 kHz where an encoder refuses 24 kHz (same bitrate). | The one codec every target decodes natively, Safari included; 2 min ≈ 480 KB, so 1 MiB is generous slack for encoder variance. |
| V13 | **Two steps: upload (`POST /chat/media`), then `chat_send { kind: "voice", media: <id>, nonce }`** *(owner)*. Id = `cm_` + first 12 hex of the bytes' sha256. | The chat frame stays small and on the control plane; a content-derived id makes a re-upload after a reconnect idempotent (`200` instead of `201`) and lets the host deduplicate. |
| V14 | **The host derives all metadata** *(owner)*: it checks the first box is `ftyp`, finds an `mp4a` sound track and no video track, and reads the duration from `mdhd`/`mvhd` itself, in pure Dart over the bytes (`Mp4AudioProbe`, core). It never decodes audio and never trusts a sender's duration. | Duration drives the fallback text and the 2-minute cap; a lying sender could otherwise post a "0:01" hour. The existing metadata reader (`media_metadata.dart`, `audio_metadata_reader`) works on files only, and the store never touches disk. |
| V15 | **The host writes the text fallback**, `Voice message (M:SS)`, fixed English, and ignores request `text` for voice. | A 1.4 client shows it in place (§6.7's unknown-kind rule), screen readers and toasts use it, and a sender cannot smuggle arbitrary text into a voice bubble. |
| V16 | **Attachment store: memory only, 32 MiB, oldest messages' attachments evicted first**; the message stays and its fetch answers `404` ("No longer available"); no eviction broadcast. Freed when the message is removed or leaves the backlog; unreferenced uploads dropped after 60 s; one upload in flight per peer; a voice-upload rate on top of the chat rate *(owner)*. | 32 MiB ≈ 65 two-minute notes, on a phone that also holds the catalog covers (32 MB) and the music. Broadcasting evictions would be noise; clients learn on tap. |
| V17 | **`media_gone` (with the nonce) answers a voice `chat_send` whose attachment the host does not hold**; the client re-uploads (same id) and resends (same nonce), once. | A long reconnect can outlive the 60 s pending window. `media_gone` already means "the thing you named is gone" (today: a playlist item, without nonce); the nonce tells the two apart, and nonce'd errors already bypass `JamGuestEngine.errors`. |
| V18 | **`Cache-Control: no-store` on `/chat/media/{id}`**; clients cache clips in memory only. | A browser's HTTP cache may be on disk; the chat is session-only. |
| V19 | **The one disk exception: the recording itself.** The Android encoder (MediaRecorder/MediaMuxer) needs a seekable file, so C records to a file in the app's cache directory, reads it into memory on stop and deletes it at once; cancel deletes it; C sweeps the directory at engine start and close. | No platform encoder writes a valid M4A to memory. The file lives for at most the recording plus a moment, and never outlives the engine. |
| V20 | **Playback is an overlay**: a second player without audio focus; the music never pauses, seeks or re-anchors; it is ducked by gain (~25 %, ~150 ms ramp) while a clip plays, while recording, while one's own person talks and while anyone audible talks *(owner, extended to recording)*. | Audio focus would stop the music (AUDIOFOCUS_LOSS, VOICE_RESEARCH A.5). Ducking while recording keeps the device's own speaker out of the note. |
| V21 | **Voice bubbles play and stop; no pause, resume or seek in 1.1.0.** Tapping again plays from the start. | B's `playVoiceClip` has no start position, and clips are at most two minutes. Resume needs a `startPositionUs` (deferred). |
| V22 | **Composer: hold the mic to record, release to send, slide left to cancel; no lock.** Shorter than 1 s is discarded with a hint. At 2:00 the note is sent by itself. | The familiar pattern (WhatsApp, Telegram, Signal). A lock ("hands-free recording") adds a third state and a second gesture; deferred. Auto-send at the cap keeps what was said. |
| V23 | **Talk floor on the control plane** *(owner)*: `talk_start` / `talk_stop` requests, a `talk { talkers }` broadcast of the whole floor; at most 2 talkers, released after 60 s held, after 3 s without a relayed frame, and on disconnect, voice-socket close, capability loss or kick. | Requests reuse the limiter and nonce errors; a full-state broadcast cannot drift. The 3 s idle rule frees a floor whose talker's voice socket died silently. |
| V24 | **`/voice` is a separate WebSocket, authenticated by its first text frame `voice_hello { key }`** with a per-join `you.voiceKey`; one voice socket per peer; it dies with the control connection that issued the key. | A browser cannot set headers on a WebSocket, and a key in the URL lands in request lines and logs. Binding to a joined peer (not just the session token) is what stops one peer speaking as another. |
| V25 | **Stream ownership is announced in-band**: `voice_stream { streamId, peerId }` precedes a stream's first frame on each socket, `voice_ready` lists live streams at bind. | `talk` travels on `/ws` and may arrive before or after the voice; a receiver must never have to guess who a frame belongs to. |
| V26 | **Codec: IMA-ADPCM, 16 kHz mono, 40 ms wire frames** (two 20 ms capture frames); 24-byte header with version, codec id, flags, streamId, seq, capture time, sample rate, sample count. Codec id makes Opus additive later. | See *Bandwidth and timing*: PCM16 at 20 ms would take ~18 Mb/s and ~3,100 packets/s of hotspot airtime for 2 talkers × 31 listeners; ADPCM at 40 ms is ~5 Mb/s and ~1,550 packets/s. ADPCM is ~60 lines of pure Dart that the CLI, the engine and the browser share; Opus needs a native or WASM codec in every client. |
| V27 | **Same-instant playout at `captureTimeUs + delayMs`, `delayMs` = 400, announced in `welcome.talk`** (clients accept 100–2,000). | The lead suggested 150–250 ms. That does not fit a Bluetooth listener: capture framing (~50 ms) + network (~30 ms typical) + B's playout writer lead (40 ms) + A2DP output (~150–250 ms, unverified per device) ≈ 270–370 ms. Same-instant matters most when phones share a room, where a smeared voice is worst. Announced, so the host can change it after hardware tests without a protocol change. |
| V28 | **Late frames are dropped whole; a receiver may add a fixed extra delay to one stream** (3 of its first 10 frames late → largest lateness + one frame, at most 300 ms), and never shrinks it within that stream. | Playing late would put that listener out of step with the room; the fallback keeps a slow path (Bluetooth, power-save Wi-Fi) hearing the stream whole instead of in pieces, at its own cost only. |
| V29 | **Half duplex per device**: a device whose person is talking plays no Talk; a talker never hears itself (the host never relays a stream back to its talker). | Without echo cancellation (deliberately off, V31) a phone on its speaker would feed the other talker straight back into the room. |
| V30 | **Talking is foreground only** *(owner)*; listening to Talk continues in the background, as music does. | Background mic capture needs `FOREGROUND_SERVICE_MICROPHONE` and a second service type, and Play review. Listening needs no microphone, and the media foreground service already keeps the process alive. |
| V31 | **Built-in microphone, normal audio mode, no voice processing, never Bluetooth SCO/HFP** *(owner)*. | SCO moves the headset from A2DP to a call profile and turns the music into call-quality mono (VOICE_RESEARCH B.2). |
| V32 | **A talker captures from the press** and holds its frames until the grant; frames older than `delayMs − 100 ms` at the grant are dropped; on refusal all are discarded. | The first syllable is not lost to the grant's round trip, and nothing that would arrive late everywhere is sent. |
| V33 | **Browsers listen to Talk, never talk** *(owner)*: Talk PCM is scheduled with `AudioBufferSourceNode.start(when)`; no AudioWorklet, no WebCodecs. | Microphone needs a secure context; scheduled buffers need nothing new and work on every browser the web guest supports. |
| V34 | **Session-only everywhere** *(owner)*: no voice, report or block in Past jams, no file, no `localStorage`. | As C10. |
| V35 | **Test hooks are part of the contract** *(owner)*: a debug-only capture source that reads a WAV (B: `debugSetVoiceCaptureSource`), an app `--dart-define` that sets it, CLI `--say-voice` and `--talk` (paced real time) with stable log lines, and a CLI way to report. | Overnight E2E runs on an emulator with no microphone and no person. |

## Protocol 1.5 (summary; PROTOCOL.md §6.8–§6.10 are normative)

```
welcome  { …,
           you: { peerId, uploadKey, voiceKey? },                 // voiceKey ⇔ talk
           chat: { kinds: ["text","voice"], messages },           // "voice" ⇔ host accepts voice
           talk?: { codecs: [1], sampleRate: 16000, frameSamples: 640,
                    delayMs: 400, maxTalkers: 2, maxHoldMs: 60000,
                    talkers: [ {peerId, streamId} ] },
           reports?: true }
peer_joined { peer: { peerId, clientName, clientKind, formerPeerIds? } }   // and welcome.peers

permissions.policy  { …, sendMessages, sendVoice, talk }
capabilities        … "send_messages", "send_voice", "talk"

POST /chat/media   Bearer + X-LocalJam-Upload-Key + X-LocalJam-Mime: audio/mp4 + Content-Length
                   → 201|200 { id: "cm_<12 hex>", mime, sizeBytes, durationUs }
                   | 400 401 403 404 408 411 413 429 507
GET|HEAD /chat/media/{id}   Bearer, Range → 200|206 (no-store) | 404 401 405 416

G→H request { action: "chat_send", kind: "voice", media: "cm_…", nonce }
H→* chat    { id, kind: "voice", from, name, at, nonce?,
              text: "Voice message (0:12)",
              media: { id, mime: "audio/mp4", sizeBytes, durationUs } }
H→G error   { code: "media_gone", fatal: false, nonce }        // re-upload, resend same nonce

G→H request { action: "talk_start", nonce }   |  { action: "talk_stop" }
H→* talk    { talkers: [ {peerId, streamId} ] }                // whole floor, grant order
H→G error   { code: "not_allowed" | "busy", fatal: false, nonce }

/voice  (WebSocket; no token in the upgrade)
G→H text   voice_hello  { key }                 // first frame, ≤ 10 s
H→G text   voice_ready  { streams: [ {streamId, peerId} ] }
H→G text   voice_stream { streamId, peerId }    // before a stream's first frame on this socket
G↔H binary frame: 24-byte header + payload      // close 4001 bad key, 4002 replaced, 4003 peer gone

G→H request { action: "report", chatId? | peerId?, reason?: "spam"|"abuse"|"other", nonce }
H→G report_received { nonce }
```

**Talk frame, version 1** (little-endian): `version` u8 = 1 · `codec` u8
(1 = IMA-ADPCM) · `flags` u8 (bit 0 = last frame) · `headerLength` u8 = 24 ·
`streamId` u32 · `seq` u32 · `captureTimeUs` i64 (session clock) ·
`sampleRate` u16 = 16000 · `sampleCount` u16 = 640 · payload: i16
predictor (= first sample) · u8 step index (0–88) · u8 0 · 320 bytes of
4-bit codes for samples 1…639, earlier sample in the low nibble, last high
nibble 0. 324-byte payload, 348-byte frame, 25 frames/s per talker.

**Host checks, in order.** `chat_send` (voice): request rate → repeated
nonce (never refused, never re-posted) → `send_messages` + `send_voice` +
`"voice"` announced (`not_allowed`) → attachment held for this device
(`media_gone`) → chat rate (`busy`) → posted. `talk_start`: request rate →
`talk` capability and a bound voice socket (`not_allowed`) → already
talking (no-op) → talk-start rate (`busy`) → floor full (`busy`) → granted.
`report`: request rate → the host takes reports and the target is valid —
not the host, not the reporter, for a message not one of theirs, a peerId
it assigned (`not_allowed`) → report rate (`busy`) → dedup → recorded,
`report_received`.

### Compatibility

| Pair | Behaviour |
|---|---|
| 1.4 guest, 1.5 host | Voice messages show as their `text` fallback ("Voice message (0:12)") through the unknown-kind path (C11). No Talk (it never opens `/voice`; the host still relays to everyone else). No report UI. Blocks are 1.5-client-only. The 1.4 guest ignores the new policy, roster and welcome fields. |
| 1.5 guest, 1.4 host | No `"voice"` in kinds, no `welcome.talk`, no `welcome.reports`: no mic button, no Talk button, no Report item. Block still works (it is local), without `formerPeerIds` continuity (only `chat_recredit`). |
| 1.5 guest, 1.5 host with voice messages off (`acceptVoiceMessages: false`) or Talk not offered (`offerTalk: false`) | Exactly the missing pieces are hidden. Policy switches (`sendVoice`, `talk` false) are different: the feature exists and the UI says the host turned it off. |
| 1.5 iOS/macOS app (no `canPlayVoice`, no `canRecordVoice`) | Voice messages show as their fallback text with "This device can’t play voice messages yet" in place of the play button; no Talk playback, no Talk button, no ducking. Report and block work. |
| 1.5 browser guest | Plays voice messages and hears Talk; no mic, no Talk button. Report and block work. |
| 1.4 CLI against a 1.5 host | `chat #3 Mia (p_1) [voice]: Voice message (0:12)` (its unknown-kind line). |

## Bandwidth and timing

**Why IMA-ADPCM at 40 ms.** The worst case the app supports is 32 joined
guests on one phone's hotspot with 2 talkers: each talker's stream goes to
the other 31 guests, so the host transmits 62 unicast streams (Wi-Fi
multicast is unusable here: lowest basic rate, no retries, and dropped by
many phones in power save). Airtime on a busy hotspot is bounded far more
by packets per second than by bytes: each unicast frame costs a fixed
~150–200 µs of contention, preamble, inter-frame spaces and acknowledgement
before its payload (estimate, 802.11n at typical phone rates; not measured
on our hardware).

| Option | Payload/frame | Frame on air (≈) | Frames/s per stream | Host downlink, 62 streams | Packets/s | Rough airtime |
|---|---|---|---|---|---|---|
| PCM16, 20 ms | 640 B | ~750 B | 50 | ~18.5 Mb/s | 3,100 | 60–75 % |
| PCM16, 40 ms | 1,280 B | ~1,390 B | 25 | ~17 Mb/s | 1,550 | 45–55 % |
| IMA-ADPCM, 20 ms | 164 B | ~280 B | 50 | ~7 Mb/s | 3,100 | 50–60 % |
| **IMA-ADPCM, 40 ms** | **324 B** | **~470 B** | **25** | **~5.8 Mb/s** | **1,550** | **25–35 %** |
| Opus 24 kb/s, 40 ms (later) | ~120 B | ~260 B | 25 | ~3.2 Mb/s | 1,550 | 20–30 % |

("Frame on air" adds the 24-byte header, WebSocket framing, TCP/IP and
802.11 MAC/LLC headers.) The 40 ms frame halves the packet rate for 20 ms
of extra capture delay that the 400 ms budget absorbs; ADPCM's 4:1 cuts the
remaining bytes. Opus at the same frame rate saves bytes but not packets,
which is why it is a later, additive codec (id 2) rather than a reason to
ship native codecs now. On a home router instead of a hotspot every frame
crosses the air twice (host → AP → guest), doubling the cost — still under
the PCM16 figure. A typical room (6–10 guests, one talker) is ~5 % of the
airtime. *Owner hardware test H3 measures the real thing.*

**Delay budget (why 400 ms).** From the first sample of a frame to the
moment it is heard:

| Stage | Phone speaker | Bluetooth (A2DP) |
|---|---|---|
| Capture framing: 40 ms of audio, plus input pipeline (B timestamps at the ADC where the device allows) | ~45–60 ms | ~45–60 ms |
| Encode, send, host relay, receive, decode (LAN, typical) | ~5–30 ms | ~5–30 ms |
| B's playout writer lead (writes 40 ms ahead of the output) | 40 ms | 40 ms |
| Output pipeline (B's Android timestamps account for it; Android `outputLatencyUs` is 0) | ~20–60 ms | ~150–250 ms (unverified, varies by headset and codec) |
| **Total, typical** | **~110–190 ms** | **~240–380 ms** |

400 ms leaves ~200 ms of jitter headroom on a speaker — enough for most
Wi-Fi power-save wake-ups (a 102.4 ms beacon interval, unverified per
device) — and fits most Bluetooth listeners without the fallback. A smaller
delay helps in exactly one way (the voice through the phones lags the
talker's real voice less, for people in earshot of both) and costs
same-instant playout for everyone on Bluetooth or a sleepy radio. Host
policy: `JamHostServer(talkDelayMs: …)`; owner test H2 decides whether 400
stays.

## Engine API contract (what A, B and C expose; what C, D, E and F build against)

All new public names are listed here. Anything not listed is internal to
its owner. Builders may add, never rename, without going through the lead;
additions are recorded under *Deviations*.

### localjam_core (A)

```dart
// session/permissions.dart
enum JamCapability {
  addTracks, controlPlayback, editQueue, sendMessages,
  sendVoice('send_voice'),           // 1.5
  talk('talk'),                      // 1.5
  manageMembers, changeSettings;
}
class JamPolicy {
  const JamPolicy({required addTracks, required controlPlayback, required editQueue,
                   this.sendMessages = true, this.sendVoice = true, this.talk = true});
  final bool sendVoice; final bool talk;   // toJson always writes; fromJson: == true
  // JamPolicy.none: all false. Presets: open/jam/listenOnly keep the defaults (true).
  // copyWith / == / hashCode / toString cover both.
}
class JamPermissions {
  // cohostCapabilities gains sendVoice and talk.
  /// The capabilities presets don't set, room switches don't take from
  /// co-hosts, and overrides don't apply to co-hosts.
  static const Set<JamCapability> socialCapabilities =
      {JamCapability.sendMessages, JamCapability.sendVoice, JamCapability.talk};
}

// protocol/messages.dart
enum RequestAction { …, chatSend, chatRemove,
  talkStart('talk_start'), talkStop('talk_stop'), report('report') }

enum JamReportReason { spam, abuse, other;   // wire = name
  static JamReportReason fromWire(Object? raw);   // unknown/absent → other
}

class PeerInfo { …; final List<String> formerPeerIds; }   // default const []; ≤ 8 decoded

class ChatAttachment {
  const ChatAttachment({required id, required mime, required sizeBytes, required durationUs});
  static const String voiceMime = 'audio/mp4';
  static bool isValidId(String id);            // ^cm_[0-9a-f]{12}$
  static ChatAttachment? tryParse(Object? json);   // null when any field does not fit §6.8
  Map<String, Object?> toJson();
}
class ChatMessage { …;
  static const String voiceKind = 'voice';
  final ChatAttachment? media;                 // null for text, and for a voice message whose media did not parse
  bool get isVoice => kind == voiceKind;
}
class TalkInfo {                               // welcome.talk
  final List<int> codecs; final int sampleRate; final int frameSamples;
  final int delayMs;                           // decoded: absent / out of 100–2000 → 400
  final int maxTalkers; final int maxHoldMs; final List<Talker> talkers;
}
class Talker { final String peerId; final int streamId; }
class WelcomeMessage { …; final TalkInfo? talk; final bool reports; final String? voiceKey; }
class RequestMessage { …;
  final String? chatMediaId;                   // wire 'media'
  final String? targetPeerId;                  // wire 'peerId' (report)
  final JamReportReason? reportReason;         // wire 'reason' (report)
}
class TalkMessage extends Message { final List<Talker> talkers; }            // 'talk'
class ReportReceivedMessage extends Message { final String nonce; }          // 'report_received'
class VoiceHelloMessage extends Message { final String key; }                // 'voice_hello'
class VoiceReadyMessage extends Message { final List<Talker> streams; }      // 'voice_ready'
class VoiceStreamMessage extends Message { final Talker stream; }            // 'voice_stream'
// MessageCodec decodes all five.

// protocol/chat_text.dart — additions to the existing ChatText
abstract final class ChatText { …
  static int clipSeconds(int durationUs);      // max(1, round(durationUs / 1e6))
  static String clipDuration(int durationUs);  // '0:12', '2:00'
  static String voiceFallback(int durationUs); // 'Voice message (0:12)'
}

// protocol/talk_frame.dart (new)
abstract final class TalkCodec { static const int imaAdpcm = 1; }
class TalkFrame {
  static const int version1 = 1, headerLength = 24, flagLast = 0x01;
  const TalkFrame({required codec, required streamId, required seq, required captureTimeUs,
                   required sampleRate, required sampleCount, required payload, this.last = false});
  Uint8List encode();
  /// Null for anything malformed, too short, or of a version this side does not know.
  static TalkFrame? tryDecode(Uint8List bytes);
}
class ImaAdpcmEncoder {                         // stateful across frames of one stream
  Uint8List encodeBlock(Int16List pcm);        // pcm.length = sampleCount; returns the payload
}
abstract final class ImaAdpcm {
  static int payloadBytes(int sampleCount);    // 4 + sampleCount ~/ 2
  static Int16List? decodeBlock(Uint8List payload, int sampleCount);   // null when the length is wrong
}

// media/mp4_probe.dart (new; pure Dart, no I/O)
class Mp4AudioInfo { final int durationUs; final bool hasAacTrack; final bool hasVideoTrack; }
abstract final class Mp4AudioProbe {
  /// Null unless the first box is ftyp and a moov box parses. Walks ≤ 8
  /// levels and ≤ 4,096 boxes, honours 64-bit and to-end sizes, never reads
  /// past the buffer. Duration from the sound track's mdhd, else mvhd.
  static Mp4AudioInfo? probe(Uint8List bytes);
}

// session/chat_log.dart
class JamChatPending { …; final ChatAttachment? media; }
class JamChatLog { …;
  void enqueue(String nonce, String text, {String kind = 'text', ChatAttachment? media});
  void setMedia(String nonce, ChatAttachment media);   // after a re-upload
}
```

### localjam_net (A)

Host:

```dart
class JamHostServer {
  JamHostServer({…,
    bool acceptVoiceMessages = true,            // "voice" in welcome.chat.kinds, /chat/media routes
    bool offerTalk = true,                      // welcome.talk, voiceKey, /voice
    bool takeReports = true,                    // welcome.reports
    int maxChatMediaBytes = 1 << 20,
    int chatMediaStoreBytes = 32 << 20,
    Duration chatMediaPendingTtl = const Duration(seconds: 60),
    int maxPendingChatMediaPerDevice = 2,
    double voiceUploadsPerSecond = 0.2, int voiceUploadBurst = 3,
    int maxVoiceDurationUs = 121000000,
    int maxTalkers = 2,
    Duration maxTalkHold = const Duration(seconds: 60),
    Duration talkIdleRelease = const Duration(seconds: 3),
    int talkDelayMs = 400,
    double talkStartsPerSecond = 1, int talkStartBurst = 3,
    int relayFramesPerSecond = 30, int relayFrameBurst = 15,
    int voiceSocketBacklogBytes = 64 << 10,
    int maxReports = 100,
    double reportsPerSecond = 0.1, int reportBurst = 3,
  });

  // Voice messages (the host's own: no HTTP step).
  Future<ChatMessage?> postVoice(Uint8List bytes);   // null when refused (probe, size, store)
  bool holdsChatMedia(String id);                     // served right now
  Uint8List? chatMediaBytes(String id);               // for the host's own playback
  int get chatMediaStoreUsedBytes;                    // tests, diagnostics

  // Talk.
  List<Talker> get talkers;
  Stream<List<Talker>> get talkChanges;
  int? startHostTalk();                               // streamId, or null when the floor is full
  void stopHostTalk();
  void sendHostTalkFrame(TalkFrame frame);            // relayed to every bound socket
  Stream<JamRelayedTalkFrame> get talkFrames;         // guests' frames as relayed, for the host's player
  // Reports.
  List<JamHostReport> get heldReports;                // newest last, ≤ maxReports
  Stream<JamHostReport> get reports;
  void dismissReport(int id);
}
class JamRelayedTalkFrame { final String peerId; final TalkFrame frame; }
class JamHostReport {
  final int id;                     // per session, from 1
  final int atMs;                   // host wall clock
  final String reporterPeerId; final String reporterName;
  final String? targetPeerId;       // current peerId of the target person (re-credited), null if unknown
  final String targetName;
  final ChatMessage? message;       // snapshot when a message was reported and still held
  final int? chatId;                // the reported id, even when no longer held
  final JamReportReason reason;
}
```

`JamHostEventKind` gets **no new values** (`host_engine.dart`,
`host_command.dart` and `session_controller.dart` switch over it); voice,
Talk and reports have their own streams above.

Guest (`JamGuestClient` for the CLI, `JamGuestSession` for engines):

```dart
class JamGuestClient { …
  String? get voiceKey;  TalkInfo? get talk;  bool get reportsSupported;
  void requestChatSendVoice({required String nonce, required String mediaId});
  void requestTalkStart({required String nonce});
  void requestTalkStop();
  void requestReport({required String nonce, int? chatId, String? peerId, JamReportReason? reason});
  Stream<List<Talker>> get talkChanges;
  Stream<String> get reportAcks;                       // nonces
  Future<ChatAttachment> uploadChatMedia(Uint8List bytes, {String mime = ChatAttachment.voiceMime});
      // throws JamChatMediaRefused(status, retryAfter?)
  Future<Uint8List> fetchChatMedia(ChatAttachment media);
      // body bound: min(sizeBytes, 1 MiB) + 64 KB; throws JamChatMediaGone on 404
  Future<JamVoiceChannel> openVoiceChannel();          // needs voiceKey; throws when refused
}
class JamVoiceChannel {
  Stream<JamVoiceEvent> get events;                    // ready(streams) | streamStarted(Talker) | frame(peerId, TalkFrame)
  bool send(TalkFrame frame);                          // false when not open
  Future<void> close();
  Future<int?> get done;                               // close code
}

class JamGuestSession { …
  TalkInfo? get talk;  Stream<void> get talkChanges;   // welcome + talk broadcasts
  bool get reportsSupported;
  bool get voiceReady;  Stream<bool> get voiceReadyChanges;
  Stream<JamVoiceInFrame> get talkFrames;              // peerId resolved via voice_stream
  bool sendTalkFrame(TalkFrame frame);
  void requestTalkStart({required String nonce});  void requestTalkStop();
  Future<JamReportAck> requestReport({int? chatId, String? peerId, JamReportReason? reason});
      // received | notAllowed | busy | timeout (10 s) | notConnected
  Future<ChatAttachment> uploadChatMedia(Uint8List bytes, {String mime});
  Future<Uint8List> fetchChatMedia(ChatAttachment media);
  void requestChatSend(String nonce, String text, {String kind = 'text', ChatAttachment? media});
  void attachChatMedia(String nonce, ChatAttachment media);   // after a re-upload; requeues the send
  Stream<String> get chatMediaNeeded;                  // nonce answered media_gone (first time only)
}
class JamVoiceInFrame { final String peerId; final TalkFrame frame; }
```

The session opens the voice channel after every welcome that carries
`talk` (and reopens it with backoff 0.5 s → 5 s while the control
connection stands), closes it with the control connection, and routes an
error's nonce to whichever request owns it (chat send, talk start, report;
nonces come from `ChatText.newNonce` so they never collide). A
`media_gone` for a pending voice send goes to `chatMediaNeeded` instead of
failing it; a second one fails it.

Transport: `JamGuestTransport.connectVoice(Uri)` → `JamVoiceSocket`
(`frames` of `String | Uint8List`, `send(String)`, `sendBytes(Uint8List)`,
`close`, `closeCode`), io and web implementations as for `connectControl`.

### localjam_audio (B) — as C consumes it

From B's current `localjam_audio.dart` (Android implemented; web pending;
iOS/macOS answer `unsupported`):

```dart
Future<bool> canRecordVoice();    // Android with a mic
Future<bool> canPlayVoice();      // Android and web
Future<void> startVoiceRecording({required String path, int maxDurationMs = 120000});
    // PlatformException codes: permission_denied, busy, in_call, mic_unavailable,
    // record_failed, bad_args, unsupported
Future<VoiceRecording?> stopVoiceRecording();   // {path, durationUs, sizeBytes}; null if < ~0.5 s or failed
Future<void> cancelVoiceRecording();            // deletes the file
Future<void> playVoiceClip({required String clipId, String? path, Uint8List? bytes});
    // clip_failed, in_call, bad_args, unsupported; one clip at a time
Future<void> stopVoiceClip();
Stream<VoiceFrame> startVoiceCapture();         // 20 ms: seq, nativeTimeUs, pcm16 (640 B, 320 samples)
Future<void> stopVoiceCapture();
Future<void> scheduleVoiceFrames(int streamId, List<ScheduledVoiceFrame> frames);
    // playAtNativeUs as playAt's nativeTimeUs (subtract outputLatencyUs; Android 0);
    // schedule ≥ ~100 ms ahead; late frames dropped whole
Future<void> stopVoiceStream(int streamId);
Future<void> setMusicDucked(bool ducked);       // ~25 %, ~150 ms ramp, gain only
Future<void> debugSetVoiceCaptureSource(String? wavPath);   // debug builds only
Future<Map<String, Object?>> debugVoiceStats(); // playoutErrorUs*, playoutLateDropped, musicVolume, …
// events: voiceClipStarted/voiceClipEnded(clipId, reason), voiceRecordingLevel(level),
//         voiceRecordingLimitReached, voiceCaptureInterrupted(reason, recording)
```

C always plays clips from **bytes** it fetched with the bearer token (never a
URL: the token must not ride a URL, and the bytes are already in memory).
C pairs two 20 ms capture frames into one 40 ms wire frame and schedules
received 40 ms frames as they are.

### localjam_client — the contract (C)

New file `jam_voice.dart` (types), plus additions to `JamEngine`,
`JamGuestEngine`, `JamHostEngine`, `jam_chat.dart`. C lands the **types and
abstract members first** (a stub commit that compiles, members throwing
`UnimplementedError` or returning idle states) so D and E can build at once.

```dart
// jam_chat.dart additions
enum JamVoiceBlock { none, unsupported, cannotRecord, chatBlocked, voiceOff, muted, ended }
//  unsupported: the host accepts no voice ("voice" not in kinds)
//  cannotRecord: this device can't (web, iOS/macOS for now)
//  chatBlocked: chat itself is blocked (JamChatState.sendBlock != none)
//  voiceOff: policy.sendVoice false (room)   muted: override false for me

class JamChatMedia {
  final String? id; final String mime; final int sizeBytes; final int durationUs;
  final bool unavailable;            // the host answered 404: gone for good
  bool get playable;                 // id != null && !unavailable && mime == audio/mp4
}
class JamChatEntry { …; final JamChatMedia? media; }   // isKnownKind: text or voice
class JamChatState { …;
  final bool voiceSupported;          // host accepts voice
  final bool canPlayVoice;            // this platform plays clips
  final JamVoiceBlock voiceBlock;
  bool get canSendVoice => voiceBlock == JamVoiceBlock.none;
}
// Entries of blocked people are absent from `entries` and never counted in `unread`.

// jam_voice.dart
enum JamVoiceRecordingPhase { idle, starting, recording }
class JamVoiceRecordingState {
  final JamVoiceRecordingPhase phase;
  final Duration elapsed;             // updated ~10/s
  final double level;                 // 0..1
  static const Duration maxDuration = Duration(minutes: 2);
  static const Duration minDuration = Duration(seconds: 1);
}
enum JamVoiceStartResult { started, notAllowed, micDenied, busy, inCall, failed }
enum JamVoiceRecordingEnd { sent, tooShort, limitSent, interrupted, backgrounded, revoked, failed }

enum JamVoicePlaybackPhase { idle, loading, playing, failed }
class JamVoicePlayback {
  final String? key;                  // JamChatEntry.key
  final JamVoicePlaybackPhase phase;
  final int positionUs;               // from voiceClipStarted, ~10/s
  final int durationUs;
}

class JamTalker { final String peerId; final String name; final int streamId;
                  final bool me; final bool blocked; }
enum JamTalkPhase { idle, requesting, talking }
enum JamTalkBlock { none, unsupported, cannotCapture, talkOff, muted, ended }
class JamTalkState {
  final bool supported;               // welcome.talk present
  final bool canHear;                 // platform plays Talk
  final List<JamTalker> talkers;      // grant order; includes me and blocked people
  final int maxTalkers;
  final JamTalkPhase phase;
  final JamTalkBlock block;
  final DateTime? talkingSince;       // mine
  final Duration maxHold;
  bool get canTalk => block == JamTalkBlock.none;
  bool get floorFull;                 // talkers (not me) >= maxTalkers
  List<JamTalker> get audible;        // not me, not blocked
}
enum JamTalkResult { talking, floorFull, notAllowed, micDenied, inCall, unavailable, notConnected }
enum JamTalkEnd { released, timeLimit, revoked, disconnected, backgrounded, captureFailed, interrupted }

class JamBlockedPerson { final String peerId; final String name; }   // latest peerId
enum JamReportResult { sent, busy, notAllowed, notConnected, unsupported, timeout }

class JamReport {                      // host only
  final int id; final DateTime at;
  final String reporterPeerId; final String reporterName;
  final String? targetPeerId; final String targetName; final bool targetPresent;
  final JamChatEntry? message;         // snapshot (kind, text, media) when a message was reported
  final int? chatId; final bool messageStillPosted;
  final JamReportReason reason;
  final bool seen;
}
class JamReportsState { final List<JamReport> reports; final int unseen; }  // newest first

abstract class JamEngine { …
  // Voice messages
  ValueListenable<JamVoiceRecordingState> get voiceRecording;
  Stream<JamVoiceRecordingEnd> get voiceRecordingEnds;   // ends the UI did not ask for, and tooShort
  Future<JamVoiceStartResult> startVoiceRecording();     // checks canSendVoice; ducks music
  Future<JamChatEntry?> finishVoiceRecording();          // null when < 1 s (tooShort) or failed
  Future<void> cancelVoiceRecording();
  ValueListenable<JamVoicePlayback> get voicePlayback;
  Future<void> playVoice(JamChatEntry entry);            // stops any clip; fetch (memory) then play
  Future<void> stopVoice();
  // Talk
  ValueListenable<JamTalkState> get talk;
  Stream<JamTalkEnd> get talkEnds;
  Future<JamTalkResult> startTalking();
  Future<void> stopTalking();
  // Block (guests and co-hosts; the host engine answers canBlock false)
  ValueListenable<List<JamBlockedPerson>> get blockedPeople;
  bool canBlock(String peerId);        // not host, not me, not already blocked, not on the host engine
  bool isBlocked(String peerId);       // follows formerPeerIds and chat_recredit
  void blockPeer(String peerId);
  void unblockPeer(String peerId);
  // Report (guests and co-hosts)
  bool get reportsSupported;
  bool canReport(String peerId);       // reportsSupported, not host, not me, not the host engine
  Future<JamReportResult> reportMessage(JamChatEntry entry, JamReportReason reason);
  Future<JamReportResult> reportPeer(String peerId, JamReportReason reason);
  // Test hook: debug/profile only, inert (no-op) in release.
  Future<void> debugSetVoiceCaptureSource(String? wavPath);
}

class JamHostEngine { …
  ValueListenable<JamReportsState> get reports;
  Stream<JamReport> get reportArrivals;
  void markReportsSeen();
  void dismissReport(int id);
  void setVoiceEnabled(bool enabled);                   // policy.sendVoice
  void setTalkEnabled(bool enabled);                    // policy.talk
  void setPeerCanSendVoice(String peerId, bool? allowed);   // override; null clears
  void setPeerCanTalk(String peerId, bool? allowed);
}
```

**Engine behaviour D, E and F can rely on.**

- *Recording.* `startVoiceRecording` returns `notAllowed` when
  `canSendVoice` is false and `micDenied` on `permission_denied` (D asks for
  the permission *before* calling it). It records to
  `<cache>/localjam_voice/<random>.m4a` (V19), ducks the music, and updates
  `voiceRecording` about ten times a second. `finishVoiceRecording` stops,
  returns null for under 1 s (emitting `tooShort`), otherwise reads the
  bytes, deletes the file, adds an optimistic entry (`delivery: sending`,
  `media` with no id yet) and returns it; upload and send continue in the
  background. At 2:00 the engine finishes and sends by itself
  (`limitSent`). A call or the OS taking the mic (`interrupted`), the app
  going to the background (`backgrounded`) or the host revoking voice
  (`revoked`) cancel the recording and delete the file. At most 3 unsent
  voice messages (their bytes are held in memory for retries); a fourth
  start answers `busy`.
- *Sending.* Upload, then `chat_send` with the returned id. `429` waits its
  `Retry-After` (at most three tries); `413`, `400` and `403` fail the
  entry for good; `507` and transport errors fail it, retryable with
  `retryChat` (which re-uploads when needed). After a reconnect the pending
  send goes out again; `media_gone` triggers one silent re-upload and resend
  with the same nonce. `discardChat` drops the bytes.
- *Playing.* `playVoice` stops any clip, fetches the bytes if not cached
  (`loading`), plays from the start (`playing`), ducks the music, and
  returns to `idle` on `voiceClipEnded`; a `404` marks the entry's media
  `unavailable` (no further fetches); other failures set `failed` for that
  key until the next `playVoice`. Cache: in memory, about 16 MB, least
  recently played evicted, cleared at session end. A clip ends when the
  message is removed, its sender is blocked, or the session ends. Own voice
  messages play from the bytes kept at send time.
- *Talk.* `startTalking` returns at the grant or refusal (or `unavailable`
  after 2 s without either). It opens capture at once and holds frames
  until the grant (V32). While talking: music ducked, no Talk playback
  (V29), frames encoded and sent; `talkEnds` reports why talking stopped
  when the user did not stop it, including the engine's own 60 s cut
  (`timeLimit`, it sends `talk_stop` itself). Releasing sends the last
  frame with the end flag, then `talk_stop`. Talking stops when the app
  goes to the background (`backgrounded`).
- *Hearing Talk.* Frames of a non-blocked talker are decoded and scheduled
  at `captureTimeUs + delayMs` through the same session → local → native
  chain as music anchors (C adds `AudioSyncController.sessionToNativeUs`,
  which includes the output latency and the nudge). Not before the clock is
  synced and the native clock calibrated; frames that would start less than
  100 ms from now are dropped (B's lead time), and the per-stream late
  fallback of V28 applies. Hearing continues in the background.
- *Ducking.* Ducked while any of: a clip plays, recording, I am talking,
  `talk.audible` is non-empty. Unducked 300 ms after the last condition
  clears — and for a talker leaving the floor, after `delayMs` + 300 ms, so
  the tail of their voice is still under the duck. Ducking starts when the
  `talk` broadcast arrives, ~`delayMs` before the voice, so the ramp is done
  when it starts.
- *Blocking.* Hides the person's entries (present and future), stops a
  playing clip of theirs, stops scheduling their Talk (`stopVoiceStream`),
  and marks them `blocked` in `talk.talkers`. Survives reconnects within
  the engine's lifetime; gone when the engine closes. A blocked person who
  left and comes back is still blocked if the host lists their old peerId
  in `formerPeerIds` or re-credits their messages.
- *Reporting.* `reportMessage` sends the entry's `id` (sent entries only);
  `reportPeer` the current peerId. Results map from the session's ack.
- *Host.* The host engine posts its own voice messages through
  `postVoice`, talks through `startHostTalk`, plays guests' Talk from
  `talkFrames`, and surfaces reports. `setPeerCanSendVoice` etc. are
  `setCapabilityOverride` with the matching capability.
- `JamChatSendBlock`, `ErrorCode`, `JamHostEventKind` are unchanged.

## UI brief — app (D)

DESIGN_SPEC v4.1 applies throughout: sentence case, soft rectangles,
room palette R2, raspberry only for what is tappable or selected, no badges
or dots, `JamProgressRing` only for progress, toasts 4 s + 60 ms/char (≤ 10
s), 44 pt targets, large text (R10), motion 100–350 ms. Strings go in
`JamChatStrings`, `RoomSheetStrings`, and a new `JamTalkStrings` /
`JamReportStrings`; the copy below is final unless the lead changes it.

### Composer: recording a voice message

- When the draft is empty and `chat.canSendVoice`, the Send button's place
  holds a **mic button** (`CupertinoIcons.mic`, raspberry, same size as
  Send; semantics "Record a voice message"). Typing swaps it back to Send.
  When `voiceBlock` is `voiceOff`/`muted`, the mic is not shown and nothing
  explains it unless the person was recording (toast below);
  `cannotRecord`/`unsupported`: not shown.
- **Hold (≥ 250 ms) to record.** First press ever: the microphone rationale
  sheet (below) instead of recording. A tap shorter than 250 ms shows the
  toast "Hold to record, release to send."
- While recording, the composer row becomes the **recording row**: elapsed
  time "0:12" (tabular figures, label colour), a level meter (label colour,
  not raspberry), and "‹ Slide to cancel" in secondaryLabel; the mic button
  stays under the finger, enlarged (scale 1.2, 150 ms). Light haptic at
  start.
- **Release to send.** **Slide left** past 96 pt (or 35 % of the row,
  whichever is smaller) and the hint becomes "Release to cancel"; releasing
  there cancels (light haptic). Sliding back re-arms send.
- In the last 10 s the elapsed time is followed by "10 seconds left" (then
  counting), and at 2:00 the note is sent: toast "Voice messages can be up
  to 2 minutes."
- Under 1 s: nothing is sent; toast "Hold to record, release to send."
- `voiceRecordingEnds`: `interrupted` → "Recording stopped."; `revoked` →
  "The host turned off voice messages."; `failed` → "Couldn’t record. Try
  again."; `backgrounded` → nothing (the person left on purpose).
- `startVoiceRecording` results: `busy` → "Send or delete your unsent
  messages first." (existing `outboxFull`); `inCall` → "You can’t record
  during a call."; `failed` → "Couldn’t record. Try again."
- **Screen reader on** (`MediaQuery.accessibleNavigation`): the mic is a
  toggle — double-tap starts ("Recording. Double-tap to send."), a second
  double-tap sends; a "Cancel" button appears in the row. No sliding.

### Microphone permission

- `JamPermissionKind.microphone` in `util/permissions.dart`
  (`Permission.microphone`), with a `JamPermissionRationale`: icon
  `CupertinoIcons.mic`; title "Use the microphone"; body "LocalJam records
  your voice only while you hold the mic or the Talk button."; does-bullet
  "Sends voice messages and Talk to people in this jam"; never-bullet
  "Never listens in the background or saves recordings". Shown on the first
  hold of either the composer mic or Talk; the system prompt follows.
- Denied: toast "LocalJam can’t use the microphone." Permanently denied:
  an alert "Turn on the microphone" / "Allow LocalJam to use the microphone
  in Settings to send voice messages and talk." with "Open Settings" and
  "Cancel".
- `RECORD_AUDIO` goes in the **app's** `AndroidManifest.xml` (D), not the
  plugin's. No `FOREGROUND_SERVICE_MICROPHONE`.

### Voice bubble

- Same bubble shape and run grouping as text (`kJamChatRunGap`,
  `kJamChatTimeGap`); fixed width (240 pt, or 70 % of the panel). Content:
  a round play/stop glyph button (raspberry; `play_fill` / `stop_fill`), a
  thin track (secondaryLabel; the played part in label colour) that fills
  with `voicePlayback.positionUs`, and the duration "0:12" (counting up
  while playing). No seeking.
- `loading`: the glyph is replaced by a small `JamProgressRing`.
- `media.unavailable`: glyph and track removed; "No longer available" in
  secondaryLabel; not tappable.
- `failed`: "Couldn’t play. Tap to try again." under the track.
- Own messages while uploading/sending: the existing "Sending…" /
  "Not sent. Tap to try again." treatment; the glyph plays the local bytes.
- `!chat.canPlayVoice` (iOS/macOS for now): the fallback text and "This
  device can’t play voice messages yet." in secondaryLabel.
- Semantics: "Voice message from Mia, 12 seconds" + hint "Double-tap to
  play" / "Double-tap to stop".
- Long-press menu (existing `JamMenuPanel`): Delete (as text), Report
  (others' messages), Block Mia (guests/co-hosts, others' messages), no
  Copy for voice.
- **Off-room toast** (C14 path): "Mia: Voice message (0:12)".

### Talk

- A **Talk button** in the Now Playing footer, beside Chat (`_FooterIcon`,
  `CupertinoIcons.mic`, label "Talk"), shown when `talk.supported &&
  talk.canHear` and the device can capture (`canRecordVoice`). Semantics
  "Talk to everyone", hint "Hold to talk". Hold (≥ 150 ms) to talk; a
  shorter tap shows "Hold to talk to everyone."
- While held: `phase == requesting` → the footer button fills raspberry at
  60 % and the talk banner says "Waiting to talk…"; `talking` → full
  raspberry, the banner "Talking… 0:12", light haptic at the grant. In the
  last 10 s: "Talking… 0:52 · 8 seconds left". Release ends it.
- **Talk banner** (the `JamRoomBanner` surface, above the player, same
  motion): "Mia is talking" / "Mia and Theo are talking" (audible talkers,
  names via `jamPeerName`; blocked talkers are never named; nothing when
  only blocked people talk). Tapping it (guest/co-host) opens a menu with
  Block and Report for each named talker; on the host: "Turn off Talk for
  Mia" and "Remove Mia from jam".
- Floor full: the button stays tappable but drawn disabled (R8); a hold
  answers toast "Someone else is talking."
- Results and ends as toasts: `notAllowed` + `talkOff` → "The host turned
  off Talk."; `muted` → "The host turned off Talk for you."; `micDenied`
  → permission flow; `inCall` → "You can’t talk during a call.";
  `unavailable`/`notConnected` → "Couldn’t start Talk. Try again.";
  `timeLimit` → "You can talk for up to a minute at a time."; `revoked` →
  "The host turned off Talk."; `disconnected` → "Talk stopped: connection
  lost."; `captureFailed`/`interrupted` → "Talk stopped."
- No Talk UI off the room screen (no off-room toast for Talk).

### Report and block

- **Report** (guests and co-hosts, `canReport`): chat long-press "Report",
  People per-person menu "Report Mia". Both open a `JamMenuPanel` submenu
  titled "Why are you reporting this?" with "Spam", "Abusive or harmful",
  "Something else". Result toasts: `sent` → "Report sent to the host.";
  `busy` → "You’ve sent several reports. Try again in a minute.";
  `notConnected`/`timeout` → "Couldn’t send the report. Try again.";
  `unsupported`/`notAllowed` → the item is not shown in the first place.
- **Block** (guests and co-hosts, `canBlock`): chat long-press "Block Mia",
  People per-person menu "Block Mia". Alert "Block Mia?" / "You won’t see
  Mia’s messages or hear them talk until you leave this jam. Mia won’t be
  told." with "Block" (destructive) and "Cancel". Toast "Mia is blocked."
- People: a blocked person's row shows "Blocked" in secondaryLabel; their
  menu has "Unblock Mia" (no alert; toast "Mia is unblocked.").

### Host: switches and reports

- **People → Guests can**: two new switches under "Send messages": "Send
  voice messages" (`setVoiceEnabled`; drawn disabled, R8, while "Send
  messages" is off) and "Talk" (`setTalkEnabled`). Shown only when the host
  accepts voice / offers Talk. Presets ignore all three
  (`JamPresetStrings.music`/`choose` keep `sendVoice` and `talk` as they keep
  `sendMessages`), and the preset name ignores them.
- **Per-guest menu**: "Turn off voice messages" / "Turn on voice messages",
  "Turn off Talk" / "Turn on Talk" (overrides), beside the existing messages
  item; not for co-hosts. Row details (`room_sheet.dart` detail switch):
  `(sendVoice, false)` "can’t send voice messages", `(sendVoice, true)` "can
  send voice messages", `(talk, false)` "can’t talk", `(talk, true)` "can
  talk". `_baseAllows` gains `sendVoice` and `talk` (the exhaustive switches
  stop compiling when A adds the values — D fixes them in the same
  integration).
- **Reports**: a "Reports" row in People (host only, only when at least one
  report exists) with "3" or "2 new" in secondaryLabel (text, not a badge).
  It opens the **Reports sheet**: newest first; each row "Sam reported a
  message from Mia" or "Sam reported Mia", the reason ("Spam", "Abusive or
  harmful", "Something else") and time, and the message snapshot (text, or a
  voice bubble that plays while the message is still posted). Row menu:
  "Delete message" (if still posted), "Turn off Mia’s messages", "Turn off
  Mia’s voice messages", "Turn off Talk for Mia", "Remove Mia from jam"
  (each only when Mia is present and the action applies), "Dismiss".
  Opening the sheet calls `markReportsSeen`.
- A report arriving shows a toast (people tone) "Sam sent a report." with
  the action "View".

### Diagnostics and captures

- The Diagnostics sheet (debug and profile builds) gains a Voice section
  from `player.debugVoiceStats()` and the engine: capture time source,
  playout error p50/p95, late drops, music volume, talk delay in use per
  stream. E2E reads it by screenshot.
- `tool/capture_design.dart` gains captures: composer recording row, voice
  bubbles (idle, playing, loading, unavailable), talk banner (one and two
  talkers), Talk button full, Reports sheet, block alert — at R10 large text
  too.

### Debug audio injection (D)

In debug and profile builds only, the app reads
`--dart-define=LOCALJAM_DEBUG_VOICE_WAV=<absolute path>`; when set it calls
`engine.debugSetVoiceCaptureSource(path)` after each engine starts, so
recording and Talk read that WAV (any rate and channel count; B resamples)
in real time instead of the microphone, and no `RECORD_AUDIO` is needed.
`kReleaseMode` compiles it out. The path must be readable by the app: push
to `/sdcard/Android/data/dev.bimsina.localjam/files/voice.wav` (the app's
external files directory), or `adb push` to `/data/local/tmp` then `adb
shell run-as dev.bimsina.localjam cp …` into `files/` (unverified which
works on the test emulator image; B's integration test uses the latter).

## UI brief — web guest (E)

- `ListenerRoom` gains: `voicePlayback`, `playVoice(entry)`, `stopVoice()`,
  `talk` (`ValueListenable<JamTalkState>`), `blockedPeople`, `canBlock`,
  `isBlocked`, `blockPeer`, `unblockPeer`, `reportsSupported`, `canReport`,
  `reportMessage`, `reportPeer`; `EngineRoom` forwards to the engine,
  `FakeRoom` fakes all of it.
- **Voice bubble** in the Chat section: play/stop button (raspberry),
  progress bar, duration; loading spinner; "No longer available";
  "Couldn’t play. Tap to try again." Plays through B's web plugin
  (`decodeAudioData` + a gain node; the AudioContext is already unlocked by
  the page's listen gesture — unverified that a clip started from a chat tap
  needs nothing more on iOS Safari). No mic button; a record-in-app hint
  (see the UI deviations below).
- **Talk**: a single line under the Now playing header, "Mia is talking" /
  "Mia and Theo are talking", `aria-live="polite"`, hidden otherwise. No
  Talk button.
- **Report and block**: each bubble from someone else has a "•••" button
  (and long-press) with "Report" (reasons as in the app) and "Block Mia";
  the Who's here list rows get the same menu (plus "Unblock Mia"). Copy as
  in the app; confirmation via the page's existing `confirm`-style dialog.
- Browser HTTP cache is bypassed by `no-store` (V18); nothing about voice,
  reports or blocks goes into `localStorage`.

## Reference CLI (F)

`join`:

| Flag | Effect |
|---|---|
| `--say-voice <file.m4a>` (repeatable) | Once joined, upload each file and send it as a voice message (after any `--say`, paced like `--say`). |
| `--talk <file.wav>` | Once the voice socket is ready (after `--talk-after`, default 2 s), take the floor, stream the WAV (16 kHz mono PCM16 only; anything else is an error at start) in real time as 40 ms ADPCM frames stamped with the session clock, then release. |
| `--talk-after <seconds>` | Delay before `--talk` (lets several bots line up). |
| `--fetch-voice` | Fetch every voice message posted (backlog included) and log it. |
| `--talk-out <dir>` | Write every received Talk stream as `<dir>/stream-<id>-<peerId>.wav` (decoded, gaps as silence) and log a summary when it ends. A test tool: the only CLI path that writes audio. |
| `--report-message <chatId>`, `--report-person <peerId>`, `--report-reason spam\|abuse\|other` | Send one report once joined. |

`--chat-stdin` lines starting with `/` are commands: `/voice <file.m4a>`,
`/talk <file.wav>`, `/report-message <chatId> [reason]`, `/report-person
<peerId> [reason]`; `//` sends a line starting with `/`.

`host`: `--say-voice <file.m4a>` (repeatable, `postVoice`), `--talk
<file.wav>` and `--talk-after` (host floor), `--no-send-voice` and
`--no-talk` (policy off at start; keys `v` and `t` toggle, logging `> voice
messages on|off for guests`, `> talk on|off for guests`), `--no-voice` (no
voice messages accepted, Talk not offered — the compatibility case), key `r`
prints held reports, `--talk-out <dir>` as for join.

**Stable log lines** (grep targets; both commands where they apply):

```
chat #12 Mia (p_3) [voice 0:12 cm_0123456789ab]: Voice message (0:12)
voice uploaded cm_0123456789ab 0:12 10234B
! voice not sent (413)                         # status, or media_gone / not_allowed / busy
voice fetched #12 10234B
voice gone #12 (404)
talk floor: p_3 Mia (stream 7), host (stream 8)   # every talk broadcast; "talk floor: empty"
talk started stream 7                          # this CLI's own grant
talk stopped stream 7: 250 frames sent
! talk refused (busy)                          # or not_allowed / timeout
talk stream 7 p_3 Mia ended: 250 frames, 0 late, 0 missing, plays at +400ms
report sent nonce=…                            # report_received
! report not sent (busy)
report #1 Sam (p_2) -> message #12 Mia (p_3) reason=spam      # host
report #2 Sam (p_2) -> person Mia (p_3) reason=abuse          # host
peer joined p_7 Mia (was p_3)                  # formerPeerIds, when present
```

"late" counts frames that would have started less than 100 ms from the
moment they arrived (the CLI does not play audio; it applies the same rule).

Fixtures: a spoken WAV and M4A in `test-media/voice/` (F adds them;
generated on a Mac with `afconvert`, e.g. `afconvert -f WAVE -d
LEI16@16000 -c 1 in.aiff voice16k.wav` and `afconvert -f m4af -d aac -b
32000 -c 1 voice16k.wav voice.m4a` — flags unverified), plus a 70 s WAV for
the hold limit.

## Privacy and store implications (for the lead)

- **PRIVACY.md** gains: voice messages (recorded only while holding the
  mic; the recording goes to the host's memory and to anyone in the jam who
  plays it; never saved on any device — the sender's phone keeps a
  temporary file only while recording and deletes it when the message is
  sent or cancelled; gone when the jam ends or when the host's memory
  fills); Talk (live, relayed by the host's phone, recorded nowhere); both
  cross the local network unencrypted, like everything else in a jam;
  reports (the reporter's name, what was reported and why go to the host's
  phone only, kept in memory for the jam, never to the developer); blocks
  (stay on the blocker's device, nobody is told); the microphone permission
  and when it is used.
- **Data safety form**: still "no data collected" by the current reasoning
  (nothing reaches the developer or a third party; audio goes peer to peer
  inside the room at the user's request) — but add *Audio → Voice or sound
  recordings* to the "considered and why not" table. Whether Play treats
  user-to-user audio over the LAN as "shared" is the lead's call
  (unverified against current Play guidance).
- **IARC questionnaire** must be redone: users can communicate (chat, voice
  messages, live voice) — yes; block and report — yes; can be limited to
  invited friends — yes. The saved 2026-11-13 answers ("no chat…, block and
  report: no") are wrong once 1.4/1.5 ship.
- **Play UGC policy**: in-app report of content and of users, and in-app
  blocking, are both present (V5, V9); the store listing and the privacy
  page should say reports go to the jam's host, who can remove content and
  people.
- **Permissions declaration**: `RECORD_AUDIO` (runtime, asked on first
  hold); no `FOREGROUND_SERVICE_MICROPHONE`.
- CHANGELOG "Unreleased": voice messages, Talk, report, block, protocol 1.5.

## Tests

Every package's existing suites stay green. New tests per owner:

**localjam_core (A)**
- Permissions: `sendVoice`/`talk` default true, `none` false, `toJson`
  writes both, absent → false, unknown capability strings still skipped;
  co-host gets both and ignores overrides of both; presets carry both.
- Messages: round-trip `ChatAttachment` (and `tryParse` rejecting every
  malformed field), voice `ChatMessage` with/without media, `TalkInfo`
  (delayMs clamping rule), `PeerInfo.formerPeerIds` (cap 8, absent → []),
  `WelcomeMessage` talk/reports/voiceKey, `RequestMessage` media/peerId/
  reason, the five new message types through `MessageCodec`, unknown
  `report.reason` → other.
- `ChatText.voiceFallback`: 0.4 s → "0:01", 12.5 s → "0:13", 119.6 s →
  "2:00", 121 s → "2:01".
- `TalkFrame`: encode/decode round trip; `tryDecode` null for short input,
  version ≠ 1, headerLength < 24, payload length ≠ `payloadBytes`; extra
  header bytes (headerLength 28) skipped correctly.
- IMA-ADPCM: the standard step/index tables; decode of a known vector
  (A writes one from the RIFF IMA-ADPCM reference algorithm and checks it
  against `afconvert -d ima4` output or a published vector — unverified
  which is available); encode → decode of a 1 kHz sine at 16 kHz has SNR ≥
  20 dB; each block decodes alone; encoder state carries across blocks.
- `Mp4AudioProbe`: a real AAC M4A from the recorder (fixture) and
  `test-media/track1.m4a` give the right duration ±1 ms; rejects
  non-`ftyp` first box, MP3, a video MP4, truncated `moov`, 64-bit box
  sizes that overrun, a box nest 9 deep, 5,000 empty boxes; never throws.
- `JamChatLog`: voice pending with media, `setMedia`.

**localjam_net (A)** — real sockets, as `chat_test.dart`:
- Upload: 201 then 200 for the same bytes; every refusal code (400 for each
  probe failure, 401, 403 for no key / wrong key / no `send_voice` / no
  `send_messages` / uploader gone at landing, 404 when
  `acceptVoiceMessages` is false, 408, 411, 413 by header and by count and
  by duration, 429 in-flight / pending / rate with `Retry-After`, 507).
- Store: 60 s pending drop (fake clock), freed on `chat_remove`, freed on
  backlog eviction, shared id freed with the last message, eviction of the
  oldest when full (fetch 404 after, message still in backlog), 507 when
  only pending fills it.
- Fetch: 200 with `no-store`, Range 206, 416, HEAD, 404 for pending /
  unknown / freed, 401, 405.
- `chat_send` voice: check order (each refusal with nonce), `media_gone`,
  re-upload + same nonce posts once, request `text` ignored, host-written
  fallback, `media` echoed; a 1.4-style client (no `kind` knowledge) sees
  fallback text.
- Talk: grant, idempotent repeat, floor full (busy+nonce), not_allowed
  without capability or without bound socket, rate busy; release on stop /
  60 s / 3 s idle / control drop / voice close / capability revoked / kick;
  `talk` broadcast contents; streamIds never reused; co-host and host
  floor.
- `/voice`: bind with key, 4001 for bad key / silence 10 s / non-hello
  first frame, 4002 on a second socket, 4003 on control drop and resume,
  1000 at session end; `voice_ready` lists live streams; `voice_stream`
  before the first frame of each stream on each socket; frames relayed
  byte-identical to all but the talker; dropped: wrong streamId, no floor,
  old seq, capture time out of window, bad shape, over relay rate; 64 KB
  backlog drop for a non-reading socket while others keep receiving;
  message-size and rate closes (1008); half-open voice cap separate from
  control.
- Reports: `report_received` to the reporter only (nobody else gets any
  frame), not_allowed for host / self / unknown peerId / no target, busy
  over rate, dedup per target with newest reason, snapshot taken at report
  time and kept after `chat_remove`, cap 100, `reports` stream,
  `takeReports: false` → no `welcome.reports` and reports ignored.
- `formerPeerIds`: rejoin after grace with the same `clientId` lists the
  old id in `peer_joined` and later welcomes; kicked-and-let-back-in too;
  cap 8; no clientId → none.
- Guest session: voice channel opened per welcome, reopened after a socket
  drop, closed with control; `chatMediaNeeded` on the first `media_gone`,
  failure on the second; nonce routing for talk/report errors.

**localjam_audio (B)** — B's own plan (Kotlin unit tests for PCM, mixer and
policy; `example/integration_test/voice_integration_test.dart` with an
injected WAV). Add for C's needs: two streams mix; a frame scheduled 50 ms
ahead is dropped whole; ducking ramps and composes with OS ducking; a clip
plays while music plays without focus change; web implementation tests in
Chrome (`flutter test --platform chrome`).

**localjam_client (C)** — with fake player / fake session as the existing
engine tests:
- Recording: results for each block; tooShort; limitSent; interrupted /
  backgrounded / revoked delete the file; temp directory swept at start and
  close; at most 3 unsent; duck on during recording.
- Sending: optimistic entry, upload → send, 429 retry, 413 fail, 507
  retryable, reconnect resend, `media_gone` → re-upload once, discard drops
  bytes.
- Playing: fetch + cache (LRU bound), `unavailable` on 404, failed state,
  one clip at a time, clip stopped on remove/block, duck on/off with clip
  events.
- Talk: capture → 40 ms frames (pairing, seq, captureTime mapping through
  calibration), held until grant and trimmed, discarded on refusal; end
  flag + `talk_stop` on release; 60 s self-cut; backgrounded end; half
  duplex (no scheduling while talking); scheduling time =
  `captureTimeUs + delayMs` mapped, the < 100 ms drop, late fallback (3 of
  first 10) and its cap; blocked talker not scheduled; duck timing
  (immediate on `talk`, held `delayMs + 300 ms` after).
- Block: entries hidden and not counted unread; follows `formerPeerIds` and
  `chat_recredit`; `canBlock` false for host / self / on the host engine;
  unblock restores.
- Report: results map; `canReport` rules.
- Host engine: reports state, `markReportsSeen`, `dismissReport`, the four
  switches write the right policy/overrides.

**apps/localjam_app (D)** — widget tests against a fake engine: mic ↔
Send swap; hold/tap/slide-cancel/release gestures (including the 250 ms
threshold and the screen-reader toggle); recording row; every toast for
results and ends; voice bubble states; permission rationale flow; Talk
button states, banner text (one, two, blocked-only); report submenu and
block alert; People switches (disabled state), per-guest items and detail
strings; Reports row and sheet actions; presets keep `sendVoice`/`talk`;
golden/capture run at R10.

**apps/localjam_web (E)** — `FakeRoom` page tests: voice bubble states and
play/stop; talk line text and `aria-live`; "•••" menu, report reasons,
block/unblock; no mic or Talk control anywhere; nothing written to
`localStorage` (extend `chat_storage_test.dart`).

**apps/localjam_cli (F)** — unit tests for WAV reading and pacing (frames
every 40 ms ± scheduler slack, capture times monotonic), stdin command
parsing, every log line format; an in-process host+join test that
exercises `--say-voice`, `--fetch-voice`, `--talk` → `--talk-out` (decoded
WAV correlates with the source, SNR ≥ 20 dB after alignment), and a report.

## E2E plan (Mac + devices)

Work in a git worktree under the scratchpad (never under
`.claude/worktrees`). Android emulator `dev.bimsina.localjam` debug build
with `--dart-define=LOCALJAM_DEBUG_VOICE_WAV=…` (D's injection); CLI from
the worktree; Chrome for the web guest. Grep app state with `adb shell
run-as dev.bimsina.localjam grep -r <phrase> .` only for files that are
expected (there should be none for voice — step 11 checks); app logs via
`adb logcat -s flutter`. Holds: `adb shell input swipe x y x y <ms>` (same
point = long press of that duration); slide-cancel: `adb shell input swipe
x y x-200 y 1500`.

1. **Suites**: `dart test` in core, net, CLI; `flutter test` in client,
   app, web; B's Kotlin unit tests and `voice_integration_test.dart` on the
   emulator.
2. **CLI only, voice messages**: `localjam host --say-voice
   test-media/voice/voice.m4a`; two `localjam join --fetch-voice`; expect
   the `chat … [voice 0:0x cm_…]` line and `voice fetched` on both; host
   `--no-voice` → join `--say-voice` logs `! voice not sent (404)`.
3. **CLI only, Talk**: host + three joins, two with `--talk voice16k.wav
   --talk-after 3`, the third with `--talk-out $OUT`; expect `talk floor:`
   with two talkers, the third's WAVs correlate with the source, and the
   `plays at +400ms` summary on every listener. A fourth join with `--talk`
   at the same time logs `! talk refused (busy)`. A 70 s WAV is cut at ~60
   s (`talk floor: empty` on the host at 60 ± 1 s).
4. **CLI only, reports and continuity**: join A (`--client-id a`)
   `--report-message <id> --report-reason spam` → host logs `report #1 …
   reason=spam`, A logs `report sent`; a burst of 5 reports → `! report not
   sent (busy)`; join B quits and rejoins with the same `--client-id` after
   the grace window → `peer joined p_N B (was p_M)`.
5. **App guest, voice message**: CLI host; app joins; hold the mic 4 s
   (injected WAV) → host logs a voice line with duration 0:04 ± 0:01; CLI
   join `--fetch-voice` fetches it. Slide-cancel → no line. Tap → hint
   toast (screenshot).
6. **App host, voice message**: app hosts; CLI join `--say-voice`; the
   bubble appears; tap → playing (screenshot), Diagnostics shows music
   volume 0.25 while it plays and 1.0 after.
7. **App guest hears Talk**: CLI host `--talk voice16k.wav --talk-after
   10` with music playing; app banner "<host name> is talking"; Diagnostics
   shows playout error p95 within ±10 ms (unverified that the emulator's
   audio timestamps are good enough — if not, record and move the check to
   step 12) and no late drops; music ducked during, restored after.
8. **App talks**: app guest holds Talk 5 s (injected WAV) → CLI join with
   `--talk-out` receives one stream that correlates with the injected
   source; a second app hold while two CLI talkers hold the floor → toast
   "Someone else is talking." (screenshot).
9. **Moderation**: app hosts; CLI join reports a message and a person →
   toast "… sent a report.", Reports sheet lists both; "Delete message"
   removes it for the CLI (`chat removed` line); "Turn off Talk for …" →
   that CLI's next `--talk` logs `! talk refused (not_allowed)`; People
   switches "Send voice messages" off → CLI `/voice` gets `! voice not
   sent (403)`.
10. **Block**: app guest blocks a CLI guest → the CLI's next text and voice
    messages do not appear (and no unread); the CLI's Talk is not ducked or
    bannered; the CLI rejoins with the same `--client-id` after the grace
    window → still hidden.
11. **Web guest**: Chrome joins the CLI host; plays a voice message (no
    mic button visible); hears Talk with the "is talking" line; report and
    block from the "•••" menu; DevTools Application tab shows nothing new
    in `localStorage`, and the clip response carries `Cache-Control:
    no-store`. On the app: after a session with voice, `run-as … ls
    cache/localjam_voice` is empty and `grep -r cm_ .` finds nothing.
12. **Compatibility**: build the CLI from `main` (1.4) in a second worktree;
    1.4 join against the 1.5 host prints `[voice]: Voice message (0:12)`;
    1.5 app against a 1.4 CLI host shows no mic, Talk or Report.
13. **Owner hardware tests** (not overnight; see *Risks*): H1–H6.

## Work partition

File ownership is exclusive; nobody edits another builder's files. The
contract above is frozen when this brief is accepted; a change goes
through the lead.

| Builder | Owns | Delivers | Starts |
|---|---|---|---|
| **A — core + net** | `packages/localjam_core/**`, `packages/localjam_net/**`, further `PROTOCOL.md` edits, the engine part of *Deviations* | Everything under *Protocol 1.5*, the core and net contract, bounds, package tests. First commit: core types only (permissions, messages, `TalkFrame`, `ImaAdpcm`, `Mp4AudioProbe`) so C, D, E, F compile. | now |
| **B — audio** | `packages/localjam_audio/**` | The plugin surface above (already under way), the web implementation of clip playback, Talk playout and ducking, `debugVoiceStats`, its tests. | running |
| **C — client** | `packages/localjam_client/**` | The client contract: stub commit first, then recording/upload/fetch/cache/playback, Talk capture → frames → socket and socket → scheduled playout, ducking, block list, reports, host switches and reports state, tests. | after A's core types and B's surface |
| **D — app** | `apps/localjam_app/**` (manifest `RECORD_AUDIO`, permission sheet, strings, captures, Diagnostics) | The app UI brief, the `room_sheet.dart` exhaustive-switch fixes, debug injection, widget tests, captures. | now, against fakes |
| **E — web** | `apps/localjam_web/**` | `ListenerRoom`/`EngineRoom`/`FakeRoom` additions, voice bubble, talk line, report/block menus, tests. | now, against `FakeRoom` |
| **F — CLI** | `apps/localjam_cli/**`, `test-media/voice/**` | Flags, stdin commands, log lines, fixtures, tests. | after A's net surface |
| **Lead** | `CHANGELOG.md`, `PRIVACY.md`, `docs/release/**`, this brief's status line, integration | Privacy/store updates above, merges in dependency order (A core + D's switch fix together), the E2E run. | — |

## Risks and owner hardware tests

- **H1 Music survives recording and Talk** (owner, real Android phones,
  speaker and Bluetooth): recording and capturing never move the music to
  a call profile, never change its route or latency, and the music stays
  in sync while ducked. VOICE_RESEARCH B.2 says normal mode + built-in mic
  avoids SCO; unverified on Android 15–17 and on Samsung/Pixel variants.
- **H2 Same instant**: two or three phones side by side (speaker, then one
  on Bluetooth), a CLI talker; record the room with a fourth phone and
  measure the voice onset spread (target ≤ 20 ms on speakers) and whether
  the Bluetooth listener needed the late fallback. Decides whether 400 ms
  stays.
- **H3 Hotspot airtime**: host phone as hotspot, 6–10 phones plus CLI bots
  (each bot holds 2 sockets: 32 per address caps one Mac at 16 bots), two
  talkers for a minute while a new track prefetches; check music drift and
  late-frame counts.
- **H4 Wi-Fi power save**: a listener's screen off for 5 min, then Talk;
  late frames and fallback engagement (beacon-buffered delivery). Unverified
  whether the media foreground service keeps the radio awake enough.
- **H5 Feedback**: two talkers in one room on loudspeakers (half duplex
  prevents the loop on the talking phones; listeners' speakers still reach
  the talkers' mics). Judge whether a "lower music and Talk on listeners
  near a talker" problem is real.
- **H6 Background listening**: Talk heard with the screen off on a guest
  (B's voice track under the media foreground service — unverified).
- **TCP head-of-line**: a lost segment on `/voice` stalls that socket
  ~200 ms+; frames behind it arrive late and are dropped (by design), never
  delaying the control plane.
- **No echo cancellation** by decision (V31): a talker standing next to a
  playing speaker sends the music back into the room, ducked; acceptable for
  hold-to-talk.

## Deferred

- Hands-free Huddle (needs AEC that keeps the music), DMs, calls.
- Pause/resume and seek in voice bubbles (needs `startPositionUs` from B);
  waveform in the bubble; recording lock; playback speed.
- Opus (codec id 2) and an Opus-capable browser path.
- Voice recording and Talk on iOS and macOS; voice playback there.
- Browser recording/talking (needs a secure context: TLS, §11 Q2).
- Background talking (`FOREGROUND_SERVICE_MICROPHONE`).
- Photos and other attachments (the store and `media` object are ready;
  needs a new mime and kind).
- An "attachment evicted" broadcast; host pre-emption of the floor; a
  per-person talk queue.
- Persistent or cross-jam blocks; host-side block; hiding a blocked
  person's songs.
- `hello.caps` advertising voice playback, so a host can avoid relaying to
  clients that cannot play.

## Unverified (could not be checked from code)

- B's web implementation (clip playback, scheduled Talk playout, gain
  duck) does not exist yet; its behaviour on iOS Safari (decoding AAC M4A
  bytes, starting a clip from a chat tap) is from VOICE_RESEARCH, not
  tested.
- Bluetooth output latency figures, Wi-Fi per-packet airtime and
  power-save wake intervals are typical published values, not measured.
- Whether `audio_metadata_reader` could parse in-memory bytes (the probe is
  specified as new pure-Dart code either way).
- Android 15–17 behaviour of normal-mode capture beside A2DP music
  (VOICE_RESEARCH B.2) — H1.
- `afconvert` flag spellings for the fixtures; which push path the test
  emulator's app can read (D's injection).
- Play's classification of user-to-user LAN audio for the Data safety form.

## Deviations

(Each builder records here any addition to or departure from the contract
above, with the reason.)

### Engine — localjam_core (A1, 2026-12-13)

- **`JamChatLog.enqueue` keeps its 1.4 named shape** —
  `enqueue({required nonce, required text, kind, required createdAtMs,
  media})`, returning `JamChatPending`; the contract's positional form was
  shorthand. Re-enqueueing a queued nonce keeps its text and kind; a
  `media` given replaces the held one. `setMedia` returns `bool` (false
  when the nonce is not in the outbox), like the log's other mutators.
- **IMA-ADPCM is its own file**, `protocol/ima_adpcm.dart` (exported
  beside `talk_frame.dart`).
- **Additions** (no renames): `ChatAttachment.idFromSha256Hex` and value
  equality; `PeerInfo.maxFormerPeerIds`; `Talker.tryFromJson`/`toJson`,
  `Talker.maxStreamId`; `TalkInfo.fromJson`/`toJson`/`copyWith({talkers})`
  and its constants (`defaultSampleRate`, `defaultFrameSamples`,
  `defaultDelayMs`, `minDelayMs`, `maxDelayMs`, `defaultMaxTalkers`,
  `defaultMaxHoldMs`); `JamReportReason.wire`; `TalkFrame.durationUs`,
  `withLast`, value equality; `ImaAdpcm.stepTable`, `indexTable`,
  `maxStepIndex`, `headerBytes`; `ImaAdpcmEncoder({stepIndex})`,
  `stepIndex`, `reset()`; `Mp4AudioProbe.maxDepth`, `maxBoxes`.
- **Decode details the contract left open.** `RequestMessage.reportReason`
  is null when the request carries no `reason` (a host reads null as
  `other`) and `other` for any unknown value. `PeerInfo.formerPeerIds` also
  drops empty strings, repeats, the entry's own peerId and `"host"`.
  `ChatMessage.media` is parsed for every kind but `"text"`, so a later
  attachment kind keeps its `media`. `TalkFrame.tryDecode` also refuses
  codec 0, stream id 0, sample rate 0 and sample count 0, checks the
  payload length only for codec 1, and decodes an unknown codec's payload
  as it is (the receiver skips it, §2.1). `ImaAdpcm.decodeBlock` also
  answers null for a step index past 88; the reserved byte and the pad
  nibble are ignored. `TalkInfo.fromJson` gives every absent or
  out-of-range field its default, not only `delayMs`.
- **`Mp4AudioProbe` is strict about structure.** Any box whose size runs
  past its container makes the file malformed (null) — so a truncated
  upload fails even when its `moov` is intact. PROTOCOL.md §6.8 now says
  so. Depth counts the top level as 1; an empty container at level 8 is
  fine, a box at level 9 is not. Only the first top-level `moov` counts;
  `hdlr` is read only under `mdia` (QuickTime's data handler in `minf` is
  ignored); `mp4a` is judged by the `stsd` entry type, without parsing
  `esds`. The duration falls back to `mvhd` also when the sound track's
  `mdhd` has a zero timescale or the all-ones "unknown" duration. Note
  that `mdhd` counts encoder priming and padding: afconvert's 0.72 s
  "hello" reads 0.84 s (2,112 + 520 frames at 22,050 Hz). The 121 s cap's
  one second of slack absorbs it; the fallback text can read a second
  long now and then.
- **Known vectors.** `ImaAdpcm`'s decoder matches Apple's IMA4 decoder
  (`afconvert`) bit for bit on two fixtures, one Apple-encoded signal with
  75 clipped samples and 89 hand-made packets that decode at every step
  index. Apple's IMA4 decoder keeps its running predictor across packets
  when the header's index matches and its predictor is within 127; the
  test applies that rule itself. The encoder is checked against vectors
  from an independent Python implementation of the reference algorithm.
- **Interim net fix.** Until the net builder serves them, `host_server.dart`
  ignores `talk_start`, `talk_stop` and `report`, as a 1.4 host does.
  (Superseded: A2 serves them.)

### Engine — localjam_net (A2, 2026-12-13)

- **`JamHostServer.chatKinds` stays the static 1.4 set** (`{"text"}`), so
  code that reads it keeps compiling; what the welcome announces is the new
  instance getter **`acceptedChatKinds`** (`{"text", "voice"}` unless
  `acceptVoiceMessages` is false). `host_engine.dart` still seeds its own
  chat log from `chatKinds`; it should read `acceptedChatKinds`.
- **Shapes the contract left open.** `JamGuestSession.requestChatSend`
  keeps its 1.4 named form (`{required text, required nonce, kind, media}`,
  `Future<void>`), as A1 did for `enqueue`. `attachChatMedia` returns
  `bool` (false when the nonce is not in the outbox). `JamVoiceEvent` is
  sealed: `JamVoiceReady(streams)`, `JamVoiceStreamStarted(stream)`,
  `JamVoiceFrame(peerId, frame)`; the channel skips frames of a codec it
  does not know or of a stream it was never told about. `JamReportAck` is
  an enum. `JamGuestTransport.connectVoice(uri, {timeout = 10 s})`.
- **Additions** (no renames): `JamGuestClient.openVoiceChannel({timeout})`
  completes once the socket is bound (`voice_ready`), and the client closes
  its channels with itself; `JamVoiceChannel.isOpen`;
  `JamGuestClient.maxChatMediaBytes`; `JamChatMediaRefused.status` /
  `retryAfter`, `JamChatMediaGone.id`; `JamGuestSession.reportTimeout`
  (10 s) and a `@visibleForTesting voiceKey`; `JamRelayedTalkFrame` and
  `JamHostReport` have `toString`. `GuardedSocket.trust` takes separate
  `byteBurst` / `frameBurst`, and `RateBucket` takes a fractional rate and
  answers `until()` (what `Retry-After` says).
- **Session behaviour.** `requestTalkStart` throws `StateError` unless
  connected, like every other request; `requestTalkStop` is a no-op then
  (the host releases a dropped peer's floor itself). `requestReport` answers
  `notAllowed` at once when the host announced no `reports`, and
  `notConnected` for a report whose connection dropped before the answer.
  A voice send queued without `media` waits in the outbox for
  `attachChatMedia`. The voice channel reopens on `JamBackoff` 0.5 s × 2 up
  to 5 s, ±20 % jitter.
- **Host details.**
  - Upload refusals are judged in this order: `401`, `405`, `400` (mime),
    `403`, `411`, `413` (header), `429` (in flight, pending), `507`, `429`
    (rate, with `Retry-After`). The voice-upload rate is spent when a
    request passes those checks, so a body then refused (`400`, `413` by
    duration) has spent its token.
  - `chatMediaStoreUsedBytes` counts held attachments, pending ones
    included; reservations of uploads in flight are not in it (they still
    count against the store).
  - `postVoice` answers null when `acceptVoiceMessages` is false.
  - A voice socket replaced by a newer one (`4002`) does not release its
    peer's floor: the voice goes on on the new socket. `voice_ready` lists
    the live streams but the peer's own, and a stream it listed gets no
    `voice_stream` later on that socket. Half-open voice sockets expire on
    the liveness tick, after `helloTimeout` (10 s).
  - The host's own frames (`sendHostTalkFrame`) are dropped unless they
    carry its streamId; they are not held to the relay rate or the
    capture-time window.
  - Hold and idle releases run on their own timers, not on the liveness
    tick.
  - A report naming a `chatId` the host never posted is `not_allowed` (no
    target), and so is a `peerId` the reporter's own device held earlier
    (the reporter itself). A repeat of a report keeps its id, takes the
    newest reason and time, and comes out on `reports` again. A refused
    `talk_start` or `report` emits `requestDenied`, as other refusals do.
  - Peer histories for `formerPeerIds` are kept for the 1,024 most recently
    seen devices, and names for reports for the 4,096 most recently joined
    peerIds; a report on a forgotten peerId is still taken, with an empty
    name.

### Engine — localjam_client (C, 2026-12-13)

- **A2's names match the contract.** The guest side is written against
  `JamGuestSession` as it landed (`uploadChatMedia`/`JamChatMediaRefused`,
  `fetchChatMedia`/`JamChatMediaGone`, `requestChatSend(kind:, media:)`,
  `attachChatMedia`, `chatMediaNeeded`, `talk`/`talkChanges`,
  `voiceReady`/`voiceReadyChanges`, `talkFrames`, `sendTalkFrame`,
  `requestTalkStart({nonce})`, `requestTalkStop`, `requestReport` →
  `JamReportAck`) and the host side against `JamHostServer`'s. A
  `talk_start` refusal is read from the session's `errors` by its nonce
  (`busy` → `floorFull`, anything else → `notAllowed`).
- **Additions** (no renames): `JamEngine.audioFactory` (static, how the
  engines create their `LocaljamAudio`; tests and the browser test swap in
  a fake or a noting wrapper); `AudioSyncController.prepareVoiceClock`,
  `voiceClockReady`, `nativeToSessionUs` and `nativeNowUs` beside the
  contract's `sessionToNativeUs`; `JamChatMedia.copyWith`,
  `JamChatEntry.isVoice` and `withMedia`, `JamVoiceRecordingState.isRecording`,
  `JamVoicePlayback.isActive(key)`, and `idle`/`empty`/`unsupported`
  constants on the state types. `JamTalkState()`'s default block is
  `unsupported`; `JamChatState`'s `voiceBlock` defaults the same way.
- **Keys.** A guest's own voice message is keyed `n:<nonce>` from the
  press on, like a 1.4 text send. The host's own is too: the host engine
  remembers which nonce each `postVoice` message answered, so its entry
  keeps its key and stays `mine` (the host posts no nonce on the wire).
- **Retry always re-uploads.** `retryChat` on a failed voice message
  uploads its bytes again (an upload is idempotent on the host: same bytes,
  same id) and resends under the same nonce, rather than guessing whether
  the host still holds them. On the host, `retryChat` now answers true for
  a failed host voice post.
- **Own clips share the cache.** The bytes kept at send time go into the
  16 MB least-recently-played cache under the message's media id once it
  is posted; they are not pinned, so after eviction an own message is
  fetched like anyone's.
- **Talk details.** Released before the grant: what was captured is sent
  at the grant, the last frame flagged, then `talk_stop`. The last frame is
  the pending 20 ms half padded with silence, or a silent frame when no
  half is pending. A gap in the capture sequence fills that half with
  silence. The clock mapping is prepared (calibration, output latency) at
  the press and when a new talker appears on the floor, so the first
  frames are not dropped for want of it. At most 150 capture frames (3 s)
  are held before a grant.
- **Order of the chat hooks.** Each engine lets the voice controller see a
  chat change before it rebuilds `chat`, so a re-credit carries a block to
  the new peerId in the same rebuild (no flash of a blocked entry).
- **`JamHostEngine.reportArrivals`** also fires when a report is updated
  (the same reporter re-reporting the same target).
- **Playback without `canPlayVoice`** (iOS for now) sets `failed` for the
  key at once; nothing is fetched.
- **Test tooling.** `tool/web_engine_test.sh <file>` runs any one browser
  test against the host helper; the helper gained `POST /voice` (the host
  posts hello.m4a) and `POST /talk/<frames>` (the host talks a tone in real
  time).

### UI — app and web (D, E, review; 2026-12-13)

- **The web shows a record-in-app hint** under the composer, "Voice
  messages can be recorded in the LocalJam app.", which this brief listed
  as deferred (lead decision). It hides when the host turned voice messages
  off for the room or for that guest (`ListenerRoom.voiceMessagesAllowed`).
- **Talk with a screen reader** is a toggle (activate to start, again to
  stop), like the mic's; the brief only gave the mic one.
- **Report reasons** open as a submenu inside the same menu; the recording
  countdown sits in the hint slot; at large text the hint wraps.
- **Diagnostics → Voice** shows the plugin's mean and max playout error and
  the number of Talk streams (the contract has no p50/p95 or per-stream
  delay).
- **Closing the panel mid-hold** throws a voice note away (it never sends
  itself at the limit); the room going away mid-Talk stops talking.
- **Device lost**: voice stops with the music when headphones or Bluetooth
  go (`voiceClipEnded` reason `output_lost`); Talk frames are dropped while
  the OS holds the music's output (a call, focus loss, a lost device).
