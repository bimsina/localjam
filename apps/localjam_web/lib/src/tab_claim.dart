/// One browser, one listening tab.
///
/// Every tab of the page on one origin shares this browser's `clientId`
/// (the engine keeps it in `localStorage`, `JamIdentity.clientId`), and
/// PROTOCOL.md §3.3 "One device is one peer" has the host drop the older
/// socket of a `clientId` when a newer `hello` carries it. Two tabs open on
/// the jam therefore took turns: the second tab's join dropped the first,
/// whose reconnect (§3.3, 0.5 s later) dropped the second, and so on twice a
/// second for as long as both stayed open — each turn a fresh peerId, a
/// roster change and a `chat_recredit` for the whole room. On the wire a
/// supersede is a plain drop (`peer_left`, the socket closed going-away),
/// the same as a timeout, so the engine cannot tell it from a network blip
/// and must keep reconnecting.
///
/// So the tabs settle it among themselves, through the very storage the
/// `clientId` lives in: a tab claims the jam as it starts to join
/// ([claim]), and a tab that holds it lets go as soon as another one claims
/// it ([claimedElsewhere]), or finds on a dropped connection that one did
/// ([heldElsewhere]: a frozen background tab can miss the event). Letting
/// go means leaving without reconnecting and saying so, with "Listen here"
/// to claim it back. Where the storage is shared, so is the `clientId`;
/// where it is not (storage blocked), each tab has its own id and the host
/// supersedes nothing.
library;

import 'dart:async';

/// The page's side of the "one listening tab" agreement.
abstract class TabClaim {
  /// No other tabs to agree with (tests, and a browser without storage).
  static const TabClaim none = _NoTabs();

  /// Claims the jam for this tab: any other tab of this browser holding it
  /// lets go. Call it as this tab starts to join.
  void claim();

  /// Whether another tab claimed the jam since this one last did. False
  /// before this tab has claimed it.
  bool get heldElsewhere;

  /// Fires when another tab claims the jam (then [heldElsewhere] is true).
  Stream<void> get claimedElsewhere;
}

class _NoTabs implements TabClaim {
  const _NoTabs();

  @override
  void claim() {}

  @override
  bool get heldElsewhere => false;

  @override
  Stream<void> get claimedElsewhere => const Stream.empty();
}
