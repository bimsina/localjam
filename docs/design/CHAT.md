# Room chat — design brief (2026-11-28)

One shared **chat** per jam: short text messages that everyone in the jam
reads, beside the music. The host's phone relays every message and keeps a
small backlog in memory so people who join late (or rejoin) see the recent
conversation. Nothing is written to disk on any device, and when the jam
ends the chat is gone.

Status: built (2026-11-28, uncommitted): protocol 1.4 in `localjam_core`,
`localjam_net`, `localjam_client` (host and guest, the guest in the browser
too) and the reference CLI (see Deviations at the end), the app's chat
sheet and panel (B) and the web page's Chat section (C), with tests; the
engine and the UI were reviewed and the E2E run on the Android emulator
passed. Open: emoji and CJK show as boxes on the web page (no fallback
font bundled, decided 2026-11-28); a physical-phone and iPhone Safari pass
(E2E step 10). Protocol 1.4 (additive; `v` stays 1).
PROTOCOL.md §6.7 is the normative text; this brief adds the reasons, the
engine API the app and the web page build against, the UI, the tests and
the work split.

Native app (host and guest), web guest and the reference CLI all get chat.

## Decisions

| # | Decision | Reason |
|---|---|---|
| C1 | **One shared room chat.** No 1:1 or direct messages. | A jam is a room; private side-channels relayed by the host would be private in name only (the host reads everything, §9). |
| C2 | **The host announces support**: `welcome.chat` is present (an object) on every 1.4 welcome. A guest shows chat only when it saw it. | A 1.4 guest on a 1.3 host must show nothing. Inferring support from a missing policy field would be wrong (`JamPolicy.fromJson` reads a missing field as false, and a 1.3 document says nothing either way). |
| C3 | **New capability `send_messages`**, policy field `sendMessages`, **on in all three presets**. The host switches it off room-wide (policy) or for one person (`overrides`). Host and co-hosts can always send: the room switch never reaches co-hosts, and a `send_messages` override is not applied to a co-host. | Talking is not a music right; presets stay about music. A muted guest promoted to co-host must be able to talk, and keeps their mute if demoted again (the override stays in the document). |
| C4 | **`sendMessages` absent decodes as false**; a 1.4 host always writes it. | Absent means the document came from a pre-chat host, which also sent no `welcome.chat`, so no UI ever reads it; and like every capability, absent grants nothing (same fail-closed rule as a welcome without `permissions` = listen-only). The constructor default is `true`, so presets and existing call sites get chat on. |
| C5 | **Send is a `request`** (`chat_send`), removal too (`chat_remove`). | The §9.1 request limiter, the `not_allowed`/`busy` error path and unknown-action tolerance (a 1.3 host ignores it) all come for free. A new G→H type would need its own limiter. |
| C6 | **Host-assigned `id`, monotonically increasing**, order is id order. | One ordering every client agrees on; removal and dedup by id. |
| C7 | **`at` is the host's wall clock, Unix epoch ms (UTC)**, display only. | Guests render a time of day. The session clock (§4) has an arbitrary epoch, pauses with the host's deep sleep, and cannot date backlog messages for a guest that was not synced when they were sent. A wrong or jumping wall clock only mislabels a time; it cannot reorder (order is by id). |
| C8 | **Client nonce** on every send, echoed in the broadcast and in an `error` answering it (new optional `error.nonce`). The host remembers recent nonces per device and posts a repeat nothing. | Optimistic bubbles match their echo; a resend after a reconnect cannot double-post; a refusal marks exactly the bubble it refuses (errors carry no request id otherwise). |
| C9 | **Attribution follows the device** (as §5.6 does for tracks): on a rejoin under a new peerId the host rewrites `from` in its backlog and broadcasts a compact `chat_recredit { from: [old…], to }`. | "My" bubbles stay mine, the host's long-press "turn off messages" names the person's current peerId, and author-only removal keeps working. A mapping frame is a few bytes; re-sending the backlog would be up to 256 KB to every peer on every rejoin. |
| C10 | **Session-only, in memory.** Backlog: newest 200 messages, at most 256 KB (each message counted as its JSON). Jam history (Past jams) is unchanged and never records chat. Clients never persist chat (no files, no `localStorage`). | Owner decision; and a chat log on disk is a privacy liability nobody asked for. |
| C11 | **Text only**, with a `kind` field and `welcome.chat.kinds` as the extension point. An unknown kind is shown as a placeholder (its `text` fallback when present), never dropped. | Voice messages / attachments later are a new kind a host announces; an older client still shows *something* in the right place, so unread counts and removal agree across versions. |
| C12 | **Text limits are protocol rules**, not host policy: 500 characters (grapheme clusters) and 2,000 UTF-8 bytes, at most 20 lines, normalized the same way on both sides (`ChatText.normalize` in core). Over-long text is cut, not refused. | The composer can enforce exactly what the host will; cutting matches the `hname` rule (§1) and never strands an optimistic bubble. Only a buggy client is ever cut. |
| C13 | **Removal**: authors their own (even when muted), host and co-hosts anyone. No tombstone: a removed message vanishes for everyone. | Mirrors own-track removal (§5.6). A "message removed" line is noise in a jam. |
| C14 | **No push or OS notifications** in this version. In-app only: an unread count on the chat button, and one quiet toast when you are in the app but not on the room screen. | Notifications need permission prompts, platform work and copy decisions; the jam's foreground notification is the music's. |
| C15 | **No new error code.** `not_allowed` (no right; kind not announced) and `busy` (rate) only. | §8 stays small; both are already understood by 1.3 clients as non-fatal. |

## Protocol 1.4 (summary; PROTOCOL.md §6.7 is normative)

```
welcome.chat?: { kinds: ["text"], messages: [ <message>, ... ] }   // oldest first; present ⇔ host speaks chat

<message> = { id, kind: "text", from, name, at, text, nonce? }

G→H  request { action: "chat_send", kind?: "text", text, nonce }
G→H  request { action: "chat_remove", chatId }
H→*  chat          <message>                     // to everyone, sender included: the sender's ack
H→*  chat_removed  { ids: [ ... ], nonces?: [ ... ] }   // nonces: only to one sender, see below
H→*  chat_recredit { from: [ oldPeerId, ... ], to: newPeerId }
H→G  error { code: "not_allowed" | "busy", message, fatal: false, nonce? }

permissions.policy.sendMessages        (bool; 1.4 hosts always write it; absent = false)
capability "send_messages"             (overrides; not applied to co-hosts)
```

- `from` is set by the host from the connection (or `"host"`), never taken
  from the request. `name` is the sender's `clientName` at send time (the
  host's `welcome.host` name; `""` when it shares none), trimmed and cut to
  64 grapheme clusters / 256 UTF-8 bytes (`ChatText.normalizeName`).
- Text normalization (§6.7, in order): CR LF / CR → LF; drop C0 controls
  except LF (TAB → space), DEL, C1 controls, U+202A–U+202E, U+2066–U+2069,
  U+FEFF; lone surrogates → U+FFFD; a whitespace-only line (Dart `trim()`'s
  whitespace) → empty, then 3+ consecutive LF → 2; trim; LF after
  the 19th → space; cut to 500 grapheme clusters / 2,000 UTF-8 bytes on a
  cluster boundary; trim again. Empty after that: ignored, no error.
- Nonce: 1–64 of `[A-Za-z0-9_-]`, fresh per message (reference: 22-char
  base64url of 128 random bits). Invalid = absent. Host remembers 64 per
  device (by `clientId`, else peerId). A repeat posts nothing; the host
  sends the existing message (if still in the backlog) to that sender only,
  and if it is gone (removed, or evicted) `chat_removed { ids: [id],
  nonces: [nonce] }` to that sender only, which settles the send.
- Rate: a `chat_send` counts against the request limiter (10/s, 30 burst)
  **and** a chat bucket (1/s, 5 burst) per device (`clientId`, else peerId;
  at most 256 devices remembered), so a rejoin starts no fresh burst. Over either:
  `error { busy, nonce }`, not posted. `chat_remove` counts only against
  the request limiter.
- Backlog eviction drops the oldest first and never the newest message, so
  an empty `welcome.chat.messages` means the host holds none. The 256 KB
  counts each message's JSON (text, name and all), not just its text.
- A `chat_remove` of an id the host does not hold is answered to the
  requester alone with `chat_removed { ids: [id] }`.
- Rejoin merge (client): keep held messages with `id` below the backlog's
  first id (evicted host-side, still fine to show), replace everything from
  that id on with the backlog (an id missing there was removed meanwhile);
  empty backlog → keep none. Then reconcile unsent messages by nonce.

### Compatibility

| Pair | Result |
|---|---|
| 1.3 guest, 1.4 host | Ignores `welcome.chat`, the three broadcast types, `sendMessages` and `send_messages` overrides (§2.1). Plays exactly as before. Receives chat frames it drops (a few hundred bytes each). |
| 1.4 guest, 1.3 host | No `welcome.chat` → `JamChatState.supported` false → no chat UI anywhere, nothing sent. `sendMessages` decodes false and nothing reads it. |
| 1.4 ↔ 1.4 | Chat. |

Note for the People sheet: a 1.3 guest in a 1.4 room cannot see the chat,
and the host cannot tell (no `hello` capability for it; see Deferred).

## Engine API contract (what A exposes, what B and C build against)

All of it is exported through `package:localjam_client/localjam_client.dart`
(which re-exports core and net), and the guest half compiles for the web.
Names are binding; private structure is A's call.

### localjam_core

```dart
// session/permissions.dart
enum JamCapability { …, sendMessages('send_messages') }

class JamPolicy {
  const JamPolicy({required addTracks, required controlPlayback,
                   required editQueue, this.sendMessages = true});
  final bool sendMessages;            // open/jam/listenOnly: all true
  // toJson always writes 'sendMessages'; fromJson: absent/non-bool → false.
  // copyWith(sendMessages:), ==, hashCode, toString include it.
}
// JamPermissions.cohostCapabilities gains sendMessages.
// capabilitiesOf: a sendMessages override is skipped for a co-host.

// protocol/messages.dart
enum RequestAction { …, chatSend('chat_send'), chatRemove('chat_remove') }
// RequestMessage gains: String? text, String? nonce, String? chatKind (wire
// 'kind'), int? chatId — each written only when set.
// ErrorMessage gains: String? nonce (written only when set).

@immutable
class ChatMessage {                   // one §6.7 message
  const ChatMessage({required this.id, this.kind = 'text', required this.from,
                     this.name = '', this.atMs, this.text, this.nonce});
  final int id; final String kind; final String from; final String name;
  final int? atMs;                    // host wall clock, epoch ms; null when absent
  final String? text; final String? nonce;
  static const String textKind = 'text';
  bool get isText => kind == textKind;
  ChatMessage copyWith({String? from});
  Map<String, Object?> toJson();
  factory ChatMessage.fromJson(Map<String, Object?> json);   // throws on misfit
  static ChatMessage? tryFromJson(Map<String, Object?> json);
}

@immutable
class ChatBacklog {                   // welcome.chat
  const ChatBacklog({this.kinds = const {'text'}, this.messages = const []});
  final Set<String> kinds; final List<ChatMessage> messages;   // oldest first
}
// WelcomeMessage.chat: ChatBacklog? (null = host has no chat; omitted when null)

class ChatPostedMessage extends Message   { /* 'chat', payload = ChatMessage */ final ChatMessage message; }
class ChatRemovedMessage extends Message  { /* 'chat_removed' */ final List<int> ids; }
class ChatRecreditMessage extends Message { /* 'chat_recredit' */ final List<String> from; final String to; }

abstract final class ChatText {
  static const int maxCharacters = 500, maxBytes = 2000, maxLines = 20;
  static String normalize(String raw);            // §6.7 rules, exactly
  static int charactersLeft(String draft);         // after normalize; ≤ 0 = at the cap
  static bool isValidNonce(String nonce);
  static String newNonce([Random? random]);        // Random.secure() by default
}
```

Core gains a dependency on `package:characters` (pure Dart) for grapheme
clusters. A pure, I/O-free `JamChatLog` (welcome merge, apply posted /
removed / recredit, unsent outbox keyed by nonce, reconcile) is recommended
in core so the net guest, the engines and the CLI share one tested state
machine.

### localjam_net (A-internal surface, named for the CLI and tests)

- `JamHostServer(…, maxChatBacklog = 200, maxChatBacklogBytes = 256 * 1024,
  chatPerSecond = 1, chatBurst = 5, chatNoncesPerDevice = 64)`.
- `List<ChatMessage> get chatMessages`; `ChatMessage? postChat(String text)`
  (as `"host"`; null when empty after normalization);
  `bool removeChat(Iterable<int> ids)` (one broadcast; false when none
  matched).
- `JamHostEventKind.chatPosted` (`JamHostEvent.chat`), `.chatRemoved`
  (`JamHostEvent.chatIds`), `.chatRecredited`. Adding kinds breaks
  exhaustive switches: the CLI and `host_engine.dart` are A's; the app's
  switch has a `case _`.
- `JamGuestClient` / `JamGuestSession`: `ChatBacklog? get chat` (null = not
  supported), a change stream, `Future<void> requestChatSend({text, nonce,
  kind})`, `Future<void> requestChatRemove(int id)`. The session resends
  unsent messages after each welcome, once reconciled.

### localjam_client — the contract

```dart
enum JamChatDelivery { sending, sent, failed }

/// Why this side cannot send right now (composer copy). Not a reason for
/// hiding chat: that is JamChatState.supported.
enum JamChatSendBlock {
  none,
  chatOff,   // guest/no grant: policy.sendMessages false
  muted,     // a per-person send_messages:false override
  ended,     // the session ended for this side
}

@immutable
class JamChatEntry {
  /// Stable for the entry's whole life: own entries keep their nonce-based
  /// key after the echo ('n:<nonce>'); others' are 'm:<id>'. Use as the
  /// widget key.
  final String key;
  final int? id;                 // null while sending / failed
  final String kind;             // 'text', or a kind this version doesn't know
  final String from;             // peerId or 'host'; re-credited
  final String name;             // sender's name snapshot
  final DateTime? at;            // local DateTime of the host's `at`; local now while unsent
  final String? text;            // normalized text; for an unknown kind its fallback, if any
  final JamChatDelivery delivery;
  final bool mine;               // from this device (follows re-credit)
  bool get isKnownKind => kind == ChatMessage.textKind;
}

@immutable
class JamChatState {
  static const JamChatState unsupported;   // supported false, empty
  final bool supported;          // host: always; guest: the welcome carried `chat`
  final List<JamChatEntry> entries;  // sent ones in id order, then unsent ones in send order
  final int unread;              // others' sent messages with id > last seen
  final JamChatSendBlock sendBlock;
  bool get canSend => supported && sendBlock == JamChatSendBlock.none;
}

// On JamEngine (both sides, so one chat UI serves host and guest):
ValueListenable<JamChatState> get chat;

/// Others' messages as they arrive live (not the welcome backlog, not
/// this side's own, not re-deliveries), after [chat] already holds them.
/// For the off-room toast.
Stream<JamChatEntry> get chatArrivals;

/// Normalizes and sends [text]. Host: posted at once (delivery sent).
/// Guest: an unsent entry (sending) is added and sent when connected —
/// immediately, or after a reconnect; queued while reconnecting or while
/// the host is away. Null when nothing was added: empty after
/// normalization, !chat.value.canSend, or the guest's unsent outbox full
/// (maxUnsentChats). Never throws.
JamChatEntry? sendChat(String text);

/// Sends a failed entry again with its original nonce. False when [key]
/// is not a failed entry or sending is blocked.
bool retryChat(String key);

/// Drops an unsent (sending or failed) entry locally. A sending entry may
/// still land if it already reached the host; the echo then shows it.
void discardChat(String key);

/// Whether this side may remove [entry] for everyone: a sent entry that is
/// mine, or any sent entry when this side is the host or a co-host.
bool canRemoveChat(JamChatEntry entry);

/// Removes a sent entry for everyone. Host: now (one chat_removed). Guest:
/// sends chat_remove; the entry goes when chat_removed arrives (no
/// optimistic removal). False when not allowed or not sent.
Future<bool> removeChat(JamChatEntry entry);

/// Tell the engine whether the chat is on screen. While visible, unread
/// stays 0 and "last seen" follows the newest message.
void setChatVisible(bool visible);

// JamGuestEngine specifics:
static const Duration chatSendTimeout = Duration(seconds: 15);
  // an unsent entry with no echo after 15 s of connected, host-not-away
  // time becomes failed (the clock pauses while reconnecting or away)
static const int maxUnsentChats = 20;
// `errors` no longer carries errors that answer one of this side's chat
// sends (they carry its nonce): those turn that entry failed instead.

// JamHostEngine conveniences (thin wrappers; existing APIs also work):
void setChatEnabled(bool enabled);                // setPolicy(policy.copyWith(sendMessages:))
void setPeerCanChat(String peerId, bool? allowed); // setCapabilityOverride(.., sendMessages, ..)
```

Engine behaviour B and C can rely on:

- **First join**: the welcome backlog counts as read (no "37 unread" on
  arrival). Later arrivals from others count until `setChatVisible(true)`.
  A rejoin within the same engine keeps "last seen", so messages that
  arrived while away count.
- **Reconnect**: `sending` entries stay `sending` (the clock pauses), are
  reconciled against the new welcome by nonce, and the rest are resent
  with the same nonce if this side can still send; otherwise `failed`.
- **Permissions change** (room switch, mute): `sendBlock` updates at once;
  unsent entries the host refuses come back `failed` (via `error.nonce`).
- **Host away** (§3.5): sending is allowed; entries stay `sending` until
  the host wakes and echoes; no timeout runs meanwhile.
- **Session end** (any `JamSessionEndReason`): `sendBlock: ended`, unsent
  entries `failed`; the state is dropped on `close()`. Nothing is written
  anywhere.
- **Kicked**: as session end. The kicked person's messages stay for
  everyone else until someone removes them.
- Entries are capped client-side at 500 (oldest dropped first); the host
  keeps 200. The host engine's `canRemoveChat` is false for a message its
  server let go; a guest's removal of one (the guest cannot tell) is
  answered to that guest alone, and the entry leaves only its view.

## UI brief — app (B)

Visual language: DESIGN_SPEC.md v4.1 (sentence case, soft rectangles, the
room's dark palette R2 for everything opened from the room, raspberry only
for tappable or selected), with v3 as the behavioural baseline. Strings are
constants in one strings block per file. Everything below is hidden when
`chat.value.supported` is false.

**Entry point.**
- Now Playing footer: a chat button (`CupertinoIcons.chat_bubble_2`, the
  `_FooterIcon` treatment) beside the Up next toggle. When `unread > 0` the
  count sits after the glyph as footnote text in the footer's secondary
  white ("3", "99+"). No red badge, no dot: the spec bans badges and status
  dots; a count is text.
- Phones: opens the **Chat** sheet (shared detent sheet, room palette,
  title "Chat", trailing Done). Medium detent; focusing the composer moves
  it to large so the keyboard never covers the last message.
- Wide (≥ 700 pt): the docked panel's switch gains a third segment, "Chat"
  (Up next · People · Chat, the existing order with Chat last); the footer button selects it.
- Mini player: unchanged.
- `setChatVisible(true)` while the sheet or the panel segment is showing.

**Off-room toast.** When a `chatArrivals` entry lands while you're in the
app but not on the room screen (Home, Settings, a sheet elsewhere): one
toast through the single notice channel, people tone: "Mia: see you at the
chorus" (one line, ellipsized). Coalesced: one at a time, a newer one
replaces it, at most one per 5 s. Tap opens the room and the chat. No toast
on the room screen (the count says it) and none for your own messages.

**Sheet / panel layout.**
- A list, newest at the bottom, sticky to the bottom while you're there.
  Scrolled up: new messages don't move the list; a plain "New messages"
  button appears above the composer and jumps down.
- Empty: `JamEmptyState`-style, quiet: title "No messages yet", sentence
  "Everyone in the jam sees what's written here. It's gone when the jam
  ends." (the honest line; also the a11y hint of the chat button).
- **Bubbles.** Soft rectangle, radius 16, 12 × 8 padding, body text
  (system face), max width 75 %. Others: leading 24 pt face
  (`identityColor(name)`, on the last bubble of a run), on
  `elevatedGroupedSurface`; the name line (footnote, secondaryLabel) above
  the first bubble of a run — with "· Host" or "· Co-host" decided by
  `from == "host"` / the permission document, never by name. Mine: trailing,
  no face, no name, on `fill`. **Never raspberry**: a bubble isn't a
  control. A run is consecutive messages from one `from` within 5 minutes.
- Name rule: live roster name (with "Sam 2" disambiguation) for a sender
  still here, else the snapshot `name`, else "Host" for `"host"`, else
  "Someone".
- Times: a centred caption1 secondaryLabel line ("9:41 PM", platform 12/24 h)
  before the first message and before any message ≥ 10 minutes after the
  previous one.
- Unsent: own bubble at 60 % opacity with "Sending…" (footnote,
  tertiaryLabel) under it. Failed: "Not sent. Tap to try again." in
  `danger`; tap opens a menu: Try again / Delete.
- Unknown kind: a bubble in secondaryLabel text: its `text` fallback if
  present, else "This message needs a newer version of LocalJam."
- Plain text only: no links, no markup. Copying is through the long-press
  menu's Copy, not inline selection.

**Composer.** Pinned at the bottom: `JamTextField` (fillSecondary, radius
10), placeholder "Message", grows to 5 lines then scrolls; trailing small
filled button with `arrow_up` (Semantics "Send"), disabled per R8 when the
normalized draft is empty. Phones: the keyboard's action is Send; desktop:
Enter sends, Shift+Enter is a newline. When `ChatText.charactersLeft` ≤ 50,
a footnote counter "12 left" shows; input stops at the cap. The draft lives
in memory only (kept across sheet close/open within the jam).
- Blocked (`sendBlock`), the composer is replaced by one centred footnote
  line: chatOff → "The host turned off chat."; muted → "The host turned off
  your messages."; ended → nothing (the terminal page takes over).
- While reconnecting the composer stays usable; messages show "Sending…".

**Long-press menu** (`JamMenuPanel`): Copy; Delete (when `canRemoveChat`,
destructive, then an alert "Delete message?" / "It's removed for everyone
in the jam." / Delete); host only, on someone else's message: "Turn off
Mia's messages" (→ `setPeerCanChat(from, false)`; hidden for co-hosts and
for the host's own).

**Host moderation in People.**
- Guests can section: a fourth switch, **Send messages**, under the three
  (→ `setChatEnabled`). Presets ignore it: `JamPresetStrings.name/detail`
  compare `policy.copyWith(sendMessages: true)` with the presets, and
  choosing a preset applies `preset.copyWith(sendMessages:
  current.sendMessages)`, so picking "Listen only" never turns chat back on
  and turning chat off never shows "Custom".
- Per-guest ••• menu: a **Send messages** capability item in the
  capabilities group (same toggle semantics as the other three via
  `_toggleCapability`; `_baseAllows` gains the `sendMessages` case). Hidden
  for co-hosts. Subtitle detail: "Can't send messages" / "Can send
  messages".
- `_onGuestError` needs no change: the engine no longer emits chat-answering
  errors on `errors`.

**Accessibility.** Each bubble is one semantics node: "Mia, 9:41 PM: …",
plus "sending" / "not sent". The chat button: "Chat, 3 unread". 44 pt
targets; large text wraps bubbles and grows the composer (the room chrome's
2× clamp applies to the footer, not to message text).

## UI brief — web guest (C)

- `ListenerRoom` gains: `JamChatState get chat`, `bool sendChat(String)`,
  `bool retryChat(String key)`, `void discardChat(String key)`,
  `bool canRemoveChat(JamChatEntry)`, `Future<void> removeChat(JamChatEntry)`,
  `void setChatVisible(bool)`; `EngineRoom` maps them to the engine and
  listens to `engine.chat`. `fake_room.dart` grows the same.
- A **Chat** `PageSection` after the queue, before "Who's here": the last
  50 entries ("Show earlier" reveals the rest the engine holds), the same
  bubble rules as the app in the page's tokens (faces via
  `avatarColorIndex`), then the composer: a text field and a Send button;
  Enter sends, Shift+Enter is a newline; counter at ≤ 50 left.
- The header row gets a chat button with the unread count as text; it
  scrolls to the section. The section counts as visible (→
  `setChatVisible`) while the composer's top edge (just under the newest
  message) is in the viewport and the tab is visible
  (`document.visibilityState`); the section's blank top padding or label
  alone does not count (fixed 2026-12-13: it hid the unread count).
- One listening tab per browser: tabs share the `clientId`, so a tab
  claims the jam in `localStorage` as it joins and any other tab holding it
  leaves without reconnecting ("LocalJam is open in another tab", with
  "Listen here" to take it back). Before this, two tabs superseded each
  other twice a second (fixed 2026-12-13).
- Blocked copy as in the app. Delete via a small "•••" on hover / tap of a
  bubble (no long-press on desktop browsers): Copy, Delete.
- Nothing about chat goes to `localStorage` or `sessionStorage`; the draft
  is in memory.

## Reference CLI (A)

- `localjam join … --say <text>` (repeatable): sent in order once joined,
  paced at one per 1.1 s (stays under the chat rate). `--chat-stdin`: every
  stdin line is a message (turns off the single-key controls, so it works
  piped: `printf 'hi\nbye\n' | localjam join --chat-stdin URL`).
- `localjam host … --say`, `--chat-stdin` the same as the host; key `c`
  toggles room chat on/off (policy) when keys are on; `--no-chat` starts
  with `sendMessages: false`.
- Both print one log line per event, stable for E2E greps:
  `chat #12 Mia (p_3): hello`, `chat removed #12 #13`,
  `chat recredit p_3 -> p_7`, `! chat not sent (busy) nonce=…`.

## Tests

Per package; each package's existing suite stays green (`dart test` /
`flutter test`, `flutter analyze` clean).

- **localjam_core** — `ChatMessage`/`ChatBacklog`/three messages round-trip;
  tolerant decode (bad entries dropped, unknown kind kept, unknown fields
  ignored, missing `at`); `welcome.chat` absent vs `{}`; `RequestMessage`
  chat fields; `ErrorMessage.nonce`. `ChatText.normalize` table: CRLF, every
  stripped control class, bidi controls, lone surrogates, blank-line
  collapse, 20-line cap, 500-grapheme cut with ZWJ family emoji and combining
  marks (never splits a cluster), 2,000-byte cut with 4-byte chars, trim
  order, empty result; `charactersLeft`; nonce validity. Permissions:
  `sendMessages` in presets, toJson always writes it, fromJson absent →
  false, a 1.3 document decodes as before, co-host ignores a `send_messages`
  override and gets it back on demote, unknown capability still skipped.
  `JamChatLog` (if built): merge rule (older-than-window kept, removed
  dropped, empty backlog), recredit, reconcile by nonce, out-of-order and
  duplicate ids.
- **localjam_net (host)** — post + broadcast to all incl. sender with nonce;
  `from` from the connection (a forged `from` field ignored; nobody posts as
  `host`); name snapshot survives `peer_left`; `not_allowed`+nonce when
  muted / room off; co-host sends with room off; unannounced kind refused;
  normalization applied; empty ignored silently; chat rate (5 burst, then
  `busy`+nonce, refill) and interaction with the 10/s limiter; dedup by
  nonce across a resume and across a fresh rejoin (same `clientId`); the
  dedup answer goes to the sender only; backlog eviction by count and by
  bytes, never the newest; welcome carries the backlog; removal rights
  (author, author while muted, co-host, host, other guest refused);
  `chat_removed` for unknown id not sent; recredit rewrites backlog, joiner's
  welcome already rewritten, others get `chat_recredit` after `peer_joined`;
  supersede/resume paths; kicked device's messages stay; nothing written to
  disk (temp dir unchanged). Resource: a peer flooding max-size `chat_send`s
  stays within §9.1 bounds.
- **localjam_net (guest)** — client/session surface `chat` null against a
  host that sends no `welcome.chat` (simulate 1.3 with a raw welcome);
  resend after reconnect reconciles and dedups; web transport compile
  (`flutter test --platform chrome` smoke).
- **localjam_client** — engines in-process (host + guest): optimistic entry
  → sent with stable `key`; `failed` via `error.nonce`, via timeout, and on
  session end; timeout paused while reconnecting / host away; retry keeps
  the nonce and doesn't double-post; outbox cap; unread rules (backlog read
  on first join, counts while hidden, zero while visible, removal
  decrements, own never counts, preserved across rejoin); `chatArrivals`
  fires for live others only; `sendBlock` transitions; `errors` excludes
  chat-answering errors; `canRemoveChat` by role; host `setChatEnabled` /
  `setPeerCanChat`; re-credit keeps `mine` after a fresh rejoin;
  `supported` false against a pre-1.4 welcome. Web: the guest engine's chat
  under `--platform chrome`.
- **apps/localjam_app** — widget tests: footer button hidden when
  unsupported, count text, opens sheet / panel segment; bubble layout
  (mine/others, runs, names with Host/Co-host by role, time lines);
  sending/failed states and the retry menu; blocked composer copy; counter;
  long-press menu by role and the delete alert; People: the Send messages
  switch, presets naming ignoring it, preset choice preserving it, per-guest
  item hidden for co-hosts; off-room toast coalescing; large text (1.3×,
  2.2×) no clipping; light/dark design captures added to
  `tool/capture_design.dart` (chat sheet, empty, blocked, wide panel).
- **apps/localjam_web** — `page_test.dart` with `FakeRoom`: section hidden
  when unsupported, bubbles, composer Enter / Shift+Enter, blocked copy,
  unread button scrolls and clears, nothing written to storage.
- **apps/localjam_cli** — `cli_smoke_test.dart`: `--say` lines appear in
  the host's log in order; `--chat-stdin`; log line formats.

## E2E plan (Mac + devices)

1. `localjam host --chat-stdin --web-dir … test-media/*.m4a` and two
   `localjam join --chat-stdin` bots: messages flow both ways, ids rise,
   each bot's own echo carries its nonce.
2. Late joiner (a third bot, then the web page) gets the backlog in order.
3. Wi-Fi blip: `kill -STOP` a bot for 8 s while it sends, `-CONT`: it
   resumes, the message appears exactly once.
4. Rejoin past grace: stop a bot 35 s, resume → new peerId,
   `chat recredit p_x -> p_y` in the others' logs; in the app (as that
   guest) the bubbles stay on the "mine" side.
5. Rate: a bot pipes 10 lines at once → 5 posted, 5 `! chat not sent
   (busy)`; then one per second all post.
6. Limits: 600 characters / 30 lines / control characters through stdin →
   the host's log shows the cut, normalized text.
7. Moderation on devices: Android host turns off Send messages → guest app
   and web page show "The host turned off chat."; a co-host still sends;
   per-guest mute from People and from a bubble; delete own on a guest,
   anyone's on the host; removal reaches app, web and bots.
8. Interop: build the CLI from the pre-1.4 commit (`git worktree add` under
   the scratchpad, never `.claude/worktrees`) — as a guest of the 1.4 host
   it plays and logs nothing odd; as the host, a 1.4 app guest shows no
   chat button and the 1.4 web page no section.
9. Session end: host ends the jam → guests' terminal pages, no chat
   anywhere; then search the app's data directory on both phones
   (`adb shell run-as dev.bimsina.localjam grep -r <phrase> .`) and the
   browser's site storage for a sent phrase: nothing.
10. Manual (Bibek): Android host + Android guest + iPhone Safari guest:
    keyboard over the sheet, large text, rotation, wide layout on a tablet,
    off-room toast, unread count after the screen was locked.

## Work partition

File ownership is exclusive; nobody edits another builder's files. The
contract above is frozen before B and C start; a change goes through the
lead.

| Builder | Owns | Delivers |
|---|---|---|
| **A — engine** (first) | `packages/localjam_core/**`, `packages/localjam_net/**`, `packages/localjam_client/**`, `apps/localjam_cli/**`, `CHANGELOG.md`, and any further edits to `PROTOCOL.md` and a "Deviations" section at the end of this file | Everything under *Protocol 1.4* and *Engine API contract*, CLI flags, package tests. Leaves the existing `JamHostEventKind` consumers compiling. |
| **B — app** (after A) | `apps/localjam_app/**` | Footer button, chat sheet, wide panel segment, bubbles, composer, toast, People switch and menu item, preset-naming fix, tests and design captures. |
| **C — web** (after A, parallel with B) | `apps/localjam_web/**` | `ListenerRoom`/`EngineRoom`/`FakeRoom` chat surface, the Chat section, header button, tests. |

B and C can start their widget work against `FakeRoom` / a fake
`ValueNotifier<JamChatState>` the moment the contract is merged, and wire
the real engine when A lands.

## Deferred

- **Voice messages and attachments**: a new `kind` announced in
  `welcome.chat.kinds`, bytes over the media plane (a `POST /chat/media` and
  `GET /chat/media/{id}` in a later minor, under the upload key, budgets and
  §9.1 bounds), `text` as the fallback older clients show.
- Push / OS notifications for messages; a chat line in the media
  notification.
- Reactions, replies, edits, typing indicators, read receipts.
- Host-side "remove all of Mia's messages" (the wire already takes a list
  of ids) and a "clear chat".
- Links: detection and opening (the room has no internet anyway).
- System lines in the chat ("Mia joined", "Now playing …").
- `hello.caps: ["chat"]`, so the host's People sheet can mark a 1.3 guest
  that cannot see the chat.
- Saving a chat to Past jams — deliberately not done; would need its own
  privacy decision.

## Deviations (engine, A)

What the engine does beyond, or slightly differently from, the brief
above. Names in the contract are as specified.

- **`JamPolicy.none`** (all four false) is new: the fail-closed policy. A
  permission document without `policy` now decodes to it, and a
  `JamGuestClient` assumes it until the welcome — before, both used
  `listenOnly`, which now grants `sendMessages`. Music rights unchanged.
- **The guest session paces chat sends** a little under the host's rate
  (bursts of 4, then one per 1.2 s; fresh per connection), so messages
  queued while reconnecting — or typed in a burst — are never answered
  `busy`. The CLI's raw client does not pace (`--chat-stdin` piping 10
  lines still shows 5 posted, 5 refused, as in the E2E plan).
- **Send timeout clock**: an entry's 15 s starts when it actually goes out
  on a connection and starts over each time it is sent again (the resend
  after a reconnect); waiting for the pacing or for a connection never
  times out. It runs only while connected to a host that is not away.
- **`maxUnsentChats` (20) counts sending and failed entries**: failed ones
  must be retried or discarded before more can be queued.
- **Engine `errors`** drops every error that carries a `nonce` (in 1.4
  only chat-send refusals do). A refused `chat_remove` carries none and
  still arrives there.
- **Host check order for `chat_send`**: request rate (busy+nonce) → a
  nonce this device already posted (nothing posted, the existing message to
  the sender alone, never an error) → `send_messages` / announced kind
  (`not_allowed`+nonce) → empty after normalization (ignored) → chat rate
  (busy+nonce) → posted. So a repeat is never refused, and an empty or
  refused send does not spend the chat bucket. PROTOCOL.md §6.7 now says
  the repeat check comes first.
- **Nonce memory** is 64 per device as specified, and the host also caps
  how many devices it remembers nonces for at 256 (least recently posting
  forgotten), so made-up `clientId`s cannot grow it; a peer without a
  `clientId` loses its nonces when it disconnects (it can never resume).
- **Extra public surface** (A-internal, for the CLI and tests):
  `JamHostEvent.chat` / `chatIds` / `recreditedFrom` (old peerIds of a
  re-credit; `peerId` is the new one); `JamHostServer.chatKinds`,
  `maxChatNonceDevices`, a `wallClockMs` constructor seam, and
  `kChatRateLimitedBusyMessage` (the chat-rate `busy` text);
  `JamGuestClient.chatEvents` (`JamChatEvent`: posted with `isNew`,
  removed, recredited); `JamGuestSession.chatChanges` (`JamChatChange`,
  with the live `arrived` messages), `chatOutbox`, `isOwnChatSend`,
  `failChatSend`, `failAllChatSends`, `discardChatSend`, `clientName`;
  `JamGuestEngine.debugChatSendTimeout` (tests). `JamChatEntry` has value
  equality. Chat requests that are refused emit
  `JamHostEventKind.requestDenied` with `deniedAction` `chatSend` /
  `chatRemove`, like any other refusal.
- **CLI lines**: a sender without a name prints as `Host` (for `"host"`)
  or `Someone`; newlines in a message print as `\n`, so one message is one
  line; an unknown kind prints as `chat #3 Mia (p_1) [voice]: <fallback>`.
  `host --say` posts once the room is up, paced like `join --say`.
  `join` prints the welcome's backlog before anything else (`chat backlog:
  3 message(s)`, then each message as a `chat #` line indented two spaces,
  so a grep for a live line at the start of a line never matches one).
- **Review fixes (2026-11-28)**, all with tests:
  - The host acts on nothing that arrives on a socket it has dropped
    (kicked, superseded, timed out, over a bound): frames still in flight
    from a kicked guest are ignored, so a muted guest's sends cannot slip
    past the kick (which forgets its overrides). PROTOCOL.md §5.6 says so.
  - A message's `name` is capped (64 clusters / 256 bytes,
    `ChatText.normalizeName`, §6.7, §9.1), and the backlog byte bound
    counts each message's encoded JSON, so long `clientName`s cannot take
    a welcome past it.
  - The chat rate bucket is per device, not per connection
    (`JamHostServer.maxChatRateDevices` = 256).
  - A repeated nonce whose message is gone is answered `chat_removed {
    ids, nonces }` to its sender alone; `ChatRemovedMessage.nonces`,
    `JamChatLog.applyRemoved(…, nonces:)` and `JamChatEvent.nonces` carry
    it, and the send leaves the outbox (its entry leaves `chat`).
    `JamChatEvent.removed` now lists every id the frame named, held by
    that connection or not.
  - A `chat_remove` of an id the host does not hold is answered to the
    requester alone (`chat_removed { ids: [id] }`); the host engine's
    `canRemoveChat` is false for ids its server no longer holds
    (`JamHostServer.holdsChat`).
  - `mine` and unread use every peerId this device has had this session
    (`JamGuestSession.chatOwnPeerIds`), so an own message the host let go
    before a fresh rejoin (not re-credited) stays mine.
  - A whitespace-only line counts as blank in normalization (§6.7 step 3).
  - A mute follows a device only through its `clientId` (§6.7
    Moderation): a device without one, or with a new one, comes back
    unmuted.
