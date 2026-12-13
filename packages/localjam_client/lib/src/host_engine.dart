/// The whole host side of a jam behind one object: a [JamHostServer] plus
/// local synchronized playback, so the host hears its own jam through the
/// same [AudioSyncController] a guest uses — with the identity session→local
/// clock mapping, because the host's monotonic clock IS the session clock
/// (PROTOCOL.md §4).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localjam_audio/localjam_audio.dart';
import 'package:localjam_net/localjam_net.dart';

import 'audio_sync_controller.dart';
import 'catalog_source.dart';
import 'chat_tracker.dart';
import 'engine_notifier.dart';
import 'jam_chat.dart';
import 'jam_discovery.dart';
import 'jam_engine.dart';
import 'jam_identity.dart';
import 'jam_voice.dart';
import 'media_mime.dart';
import 'session_keepalive.dart';
import 'voice_controller.dart';

/// Where one background [JamHostEngine.importFiles] run is.
@immutable
class JamImportProgress {
  const JamImportProgress({
    required this.total,
    this.completed = 0,
    this.added = 0,
    this.alreadyQueued = 0,
    this.failed = 0,
    this.cancelled = false,
  });

  /// Files handed to the import.
  final int total;

  /// Files dealt with so far (added + alreadyQueued + failed).
  final int completed;

  /// Files that became new playlist items.
  final int added;

  /// Files whose bytes were already queued (§6.4: content-addressed ids).
  final int alreadyQueued;

  /// Files that could not be added (unreadable, gone, ...).
  final int failed;

  /// The import was cancelled (or the room closed) before every file was
  /// dealt with.
  final bool cancelled;

  /// Whether the import has finished (all files dealt with, or cancelled).
  bool get isDone => cancelled || completed >= total;

  JamImportProgress _next({
    bool added = false,
    bool alreadyQueued = false,
    bool failed = false,
  }) => JamImportProgress(
    total: total,
    completed: completed + 1,
    added: this.added + (added ? 1 : 0),
    alreadyQueued: this.alreadyQueued + (alreadyQueued ? 1 : 0),
    failed: this.failed + (failed ? 1 : 0),
  );

  @override
  String toString() =>
      'JamImportProgress($completed/$total, added: $added, '
      'alreadyQueued: $alreadyQueued, failed: $failed'
      '${cancelled ? ', cancelled' : ''})';
}

/// What happened to one file of a [JamHostEngine.importFiles] run: a
/// [result] when it was added (or already queued), an [error] when not.
typedef JamImportOutcome = ({File file, JamAddResult? result, Object? error});

/// A background import of host files ([JamHostEngine.importFiles]): files
/// are added one at a time while the room is already open, with [progress]
/// for the UI and [done] for whoever wants the per-file outcome.
///
/// Nothing to dispose: [progress] holds no resources beyond its listeners,
/// stays readable (and listenable) after the import finishes, and is
/// garbage once nothing references the job. Remove your listeners as with
/// any listenable. An import ends by itself when the room closes.
class JamImport {
  JamImport._(int total)
    : _progress = ValueNotifier<JamImportProgress>(
        JamImportProgress(total: total),
      );

  final ValueNotifier<JamImportProgress> _progress;

  /// Live progress; ends with [JamImportProgress.isDone] true (cancelled if
  /// [cancel] was called or the room closed first).
  ValueListenable<JamImportProgress> get progress => _progress;

  final Completer<List<JamImportOutcome>> _done =
      Completer<List<JamImportOutcome>>();
  bool _cancelled = false;

  /// Every file's outcome, in order, once the import finished (files not
  /// reached before a cancel are absent). Never completes with an error.
  Future<List<JamImportOutcome>> get done => _done.future;

  /// Stops after the file in flight; the rest are not added.
  void cancel() => _cancelled = true;
}

/// One hosted session: server + registry + local playback.
///
/// Create with [start]; add tracks with [addMediaFile] (or, in the
/// background, [importFiles]); drive the transport with
/// [play]/[pause]/[seek]/[setMedia]/[stop]/[next]/[previous]; release with
/// [close].
///
/// The engine also keeps the room honest about being reachable:
///
/// * [joinUri] / [joinUriListenable] carry the LAN candidates guests can
///   actually reach right now, re-scanned every [addressRefreshInterval] and
///   on resume, so a QR rebuilt from them never points at a network the
///   device left. [hasLanAddress] is false when there is none — no Wi-Fi or
///   hotspot (a cellular link never counts, §9) — and the room is then
///   joinable from this machine only until one appears (the room listens on
///   every interface; the QR follows within [noLanAddressRefreshInterval]):
///   the app should say so meanwhile.
/// * Backgrounded where the OS may suspend it (iOS while not playing,
///   Android without its foreground service), the host tells guests it is
///   away (§3.5) so they wait for it instead of declaring it dead —
///   re-judged on every state change, track end and keep-alive change, so a
///   host that starts or stops producing sound in the background says so at
///   once. On resume it says it is back and checks its listening socket,
///   reopening it if the OS took it ([sessionEnded] =
///   [JamSessionEndReason.listenerFailed] if that fails).
class JamHostEngine extends JamEngine {
  JamHostEngine._(
    this._server, {
    required InternetAddress boundAddress,
    required List<InternetAddress> lan,
    required Set<String> nonLanLocals,
  }) : _boundAddress = boundAddress, // ignore: prefer_initializing_formals
       _nonLanLocals = nonLanLocals, // ignore: prefer_initializing_formals
       _lanAddresses = EngineValueNotifier<List<InternetAddress>>(
         List.unmodifiable(lan),
       ),
       _joinLink = _buildJoinLink(_server, lan),
       _joinUri = EngineValueNotifier<Uri>(
         _buildJoinLink(_server, lan).toHttpUri(),
       ) {
    sync = AudioSyncController(
      player: player,
      sessionNowUs: monotonicNowUs,
      localNowUs: monotonicNowUs,
      sessionToLocalUs: (sessionUs) => sessionUs,
      resolveMediaPath: (mediaId) async => _playablePathFor(mediaId),
    );
    _chatLog.applyWelcome(
      ChatBacklog(
        kinds: _server.acceptedChatKinds,
        messages: _server.chatMessages,
      ),
      selfPeerId: JamPermissions.hostPeerId,
    );
    _rebuildChat();
    _eventsSub = _server.events.listen(_onHostEvent);
    _voiceSubs = [
      _server.talkChanges.listen((_) => _voice.onTalkChanged()),
      _server.talkFrames.listen(
        (relayed) => _voice.onTalkFrame(relayed.peerId, relayed.frame),
      ),
      _server.reports.listen(_onReport),
    ];
    _publishReports();
    unawaited(_voice.start());
    // §5.5: the host's own player is the end-of-media detector of last
    // resort — the only one for an item whose duration is unknown.
    _finishedSub = sync.playbackFinished.listen(
      (finished) => _server.reportHostPlaybackFinished(
        finished.mediaId,
        snapshotRev: finished.snapshotRev,
      ),
    );
    // A host whose local output stops (a call, unplugged headphones) is a
    // host iOS may now suspend — and one whose output comes back is not.
    _suspensionSub = sync.outputSuspensionChanges.listen(
      (_) => _reconsiderAway(),
    );
    // A track that ran out, or the next one starting: deferred a microtask,
    // so the end-of-media report this same finish triggers (§5.5) has moved
    // the room on before the host judges whether it went quiet.
    sync.trackFinished.addListener(_onTrackFinishedChanged);
    // Android: the foreground service is what keeps a background host up.
    JamKeepAlive.active.addListener(_reconsiderAway);
    _kickedSub = _server.kickedPeersChanges.listen((kicked) {
      if (!_disposed) _kicked.value = kicked;
    });
    _watchListener();
    _scheduleAddressRefresh();
  }

  /// Starts a [JamHostServer] for [sessionName] and the host's own playback
  /// engine.
  ///
  /// Binds [port] (default: ephemeral) on [address], or — when no address is
  /// given — on every IPv4 interface (`anyIPv4`): one [HttpServer] binds one
  /// address, and a room has to be reachable across whatever LAN appears
  /// (including a hotspot that only gets its interface once the first
  /// device joins it — iOS's `bridge100`) and on the machine itself (two
  /// simulators, two emulators, the CLI beside the app). §9 is carried by
  /// two filters in the server: its remote-address filter
  /// ([JamHostServer.restrictToLanRemotes], on by default) refuses every
  /// off-LAN request on both planes, whichever interface it arrived on; and
  /// because a carrier hands out RFC1918 addresses too, connections that
  /// arrive on one of this device's cellular or tunnel addresses are
  /// refused by that local address ([JamHostServer.admitLocalAddress], fed
  /// from every interface re-scan). The IPv4 interfaces are enumerated for
  /// the join link ([lanCandidates]: private/link-local addresses on
  /// LAN-type interfaces; cellular and tunnel links never count); with none
  /// yet the room is already listening, [hasLanAddress] is false, and the
  /// link gains the address as soon as a re-scan finds one.
  ///
  /// [endPolicy] is applied when the current item reaches its end (§5.5); the
  /// engine defaults to advancing through the playlist.
  ///
  /// [maxPeers], [maxUploadBytes], [uploadBudgetBytes] and
  /// [maxPlaylistLength] forward the server's room-size and guest-upload
  /// caps (§6.4) so a host UI can offer a smaller room or a tighter disk
  /// budget than the defaults.
  ///
  /// Advertising, identity, the saved nudge and the OS session guards are all
  /// best-effort and time-boxed; a room appears even when every one of them
  /// is unavailable.
  ///
  /// With [discoverable] (the default) the room is advertised over mDNS so
  /// nearby devices list it for one-tap join — which means ANYONE on the
  /// network can join without the QR (the advertisement carries the token,
  /// §1/§9). Pass false for invite-only rooms; [setDiscoverable] changes it
  /// while the room runs. Best-effort: platforms without mDNS just stay
  /// QR-only.
  ///
  /// [hostName] is how guests see the person hosting — in the room roster and
  /// in "added by" bylines. It defaults to this device's persistent
  /// [JamIdentity.displayName] ("Silky Puffin"), the same identity a guest
  /// announces, so the host is a person in the room rather than the word
  /// "Host". A discoverable room names them to people nearby too (the
  /// `hname` TXT key, §1). Pass an empty string to host anonymously.
  ///
  /// Tracks are added afterwards: [addMediaFile] one at a time, or
  /// [importFiles] to open the room at once and fill the queue in the
  /// background.
  ///
  /// [staticSite] is the browser player web guests load from this room's
  /// join URL (§1.1); without one they get the server's built-in "install
  /// the app" page. It can be set later too ([staticSite] setter), so an
  /// embedder loading a bundle from its assets need not hold up the room.
  static Future<JamHostEngine> start({
    required String sessionName,
    String? hostName,
    JamEndPolicy endPolicy = JamEndPolicy.advance,
    JamPolicy policy = JamPolicy.jam,
    bool discoverable = true,
    int port = 0,
    InternetAddress? address,
    int maxPeers = JamHostServer.defaultMaxPeers,
    int maxUploadBytes = JamHostServer.defaultMaxUploadBytes,
    int uploadBudgetBytes = JamHostServer.defaultUploadBudgetBytes,
    int maxPlaylistLength = JamHostServer.defaultMaxPlaylistLength,
    StaticSite? staticSite,
  }) async {
    // Nothing on the way to a room may be unbounded: every step below either
    // finishes inside its own budget or is abandoned for a working fallback,
    // so start() returns in well under two seconds on every platform —
    // including one whose prefs, interface list or mDNS stack has stopped
    // answering. Only the socket bind is allowed to fail the call: a host
    // without a server is not a host.
    final displayName =
        hostName ??
        await _bounded<String>(
          JamIdentity.displayName(),
          _identityBudget,
          () => generateJamName(),
        );
    // The server's predicate holds this very set; the engine refills it in
    // place on every re-scan ([_nonLanLocals]).
    final nonLanLocals = <String>{};
    final server = JamHostServer(
      sessionName: sessionName,
      hostName: displayName,
      hostKind: 'flutter',
      endPolicy: endPolicy,
      policy: policy,
      maxPeers: maxPeers,
      maxUploadBytes: maxUploadBytes,
      uploadBudgetBytes: uploadBudgetBytes,
      maxPlaylistLength: maxPlaylistLength,
      staticSite: staticSite,
      admitLocalAddress: (local) =>
          !nonLanLocals.contains(localAddressSeen(local).address),
    );
    final scan = await _scanLan();
    nonLanLocals.addAll(scan.nonLanLocals);
    try {
      final bindAddress = address ?? InternetAddress.anyIPv4;
      await server.start(address: bindAddress, port: port);
      final engine = JamHostEngine._(
        server,
        boundAddress: bindAddress,
        lan: _reachableLan(bindAddress, scan.addresses),
        nonLanLocals: nonLanLocals,
      );
      // Neither the saved nudge nor the OS-level guards are worth a room:
      // both are bounded and both are allowed to fail.
      await _bounded<void>(engine.restorePersistedNudge(), _guardBudget, () {});
      await _bounded<void>(engine.startSessionGuards(), _guardBudget, () {});
      engine._discoveryEnabled.value = discoverable;
      if (discoverable) {
        await engine._serially(() async {
          final advertiser = await engine._startAdvertiser();
          // The room may already be over by the time mDNS answered.
          if (engine._closed) {
            await _stopAdvertiser(advertiser);
          } else {
            engine._advertiser = advertiser;
          }
        });
      }
      // Preload whatever the (idle) snapshot says — a no-op until setMedia.
      unawaited(engine.sync.onSnapshot(server.snapshot));
      return engine;
    } catch (_) {
      await server.close();
      rethrow;
    }
  }

  /// Time each optional step of [start] is given before the fallback wins.
  static const Duration _identityBudget = Duration(milliseconds: 400);
  static const Duration _lanScanBudget = Duration(milliseconds: 400);
  static const Duration _guardBudget = Duration(milliseconds: 500);

  /// The Bonjour daemon's own slice; [JamRoomAdvertiser.totalTimeout] is the
  /// whole step, daemon plus built-in-responder fallback.
  static const Duration _advertiseBudget = JamRoomAdvertiser.defaultTimeout;

  /// [future] with a deadline: on timeout OR on error the [fallback] value is
  /// used and the room still happens. A timed-out future is abandoned, not
  /// cancelled — Dart cannot cancel one — so its own error, if it ever
  /// arrives, is swallowed rather than left to reach the zone.
  static Future<T> _bounded<T>(
    Future<T> future,
    Duration budget,
    T Function() fallback,
  ) async {
    // The abandoned future keeps running — Dart cannot cancel one — so it is
    // given a listener of its own; without it a late failure would surface as
    // an unhandled error long after the room opened.
    unawaited(future.then((_) {}, onError: (Object _) {}));
    try {
      return await future.timeout(budget);
    } catch (error) {
      debugPrint('localjam: host start step gave up after $budget ($error)');
      return fallback();
    }
  }

  /// Starts the room advertisement. A seam so tests can make advertising
  /// hang, fail, or succeed without an mDNS stack.
  @visibleForTesting
  static Future<JamRoomAdvertiser?> Function({
    required String sessionName,
    required int port,
    required String token,
    String? hostName,
    List<InternetAddress> addresses,
    Duration timeout,
  })
  roomAdvertiserStarter = JamRoomAdvertiser.start;

  /// The local address the §9 filter takes a connection to have arrived on,
  /// given the one its socket reports — the identity. A seam: a test machine
  /// cannot make a real connection arrive on a cellular address, so a test
  /// maps loopback onto an address whose link its fake interface list
  /// decides ([networkInterfaceLister]), and the real socket, the real
  /// guard and the real re-scan do the rest.
  @visibleForTesting
  static InternetAddress Function(InternetAddress local) localAddressSeen =
      defaultLocalAddressSeen;

  /// The real mapping (none), and what [localAddressSeen] must be put back
  /// to after a test replaces it.
  @visibleForTesting
  static InternetAddress defaultLocalAddressSeen(InternetAddress local) =>
      local;

  /// Enumerates the device's network interfaces. A seam so tests can make
  /// enumeration slow, huge, or broken.
  @visibleForTesting
  static Future<List<NetworkInterface>> Function() networkInterfaceLister =
      defaultNetworkInterfaceLister;

  /// The real enumeration, and what [networkInterfaceLister] must be put back
  /// to after a test replaces it.
  @visibleForTesting
  static Future<List<NetworkInterface>> defaultNetworkInterfaceLister() =>
      NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );

  /// How often a live room re-scans its interfaces for [joinUri] — there is
  /// no portable interface-change notification, and a phone that hops
  /// between Wi-Fi networks or starts a hotspot must not keep handing out a
  /// stale QR. Also re-scanned on every resume from the background.
  static Duration addressRefreshInterval = const Duration(seconds: 10);

  /// The re-scan interval while there is no LAN address at all
  /// ([hasLanAddress] false): someone is about to switch Wi-Fi on or join
  /// this phone's hotspot, and the QR should appear within moments of it.
  static Duration noLanAddressRefreshInterval = const Duration(seconds: 2);

  /// Whether the OS may suspend this host while its app is in the
  /// background, in its current state — when true, backgrounding announces
  /// the host away (§3.5). A seam for tests; [defaultBackgroundSuspendPolicy]
  /// is the real rule.
  @visibleForTesting
  static bool Function(JamHostEngine engine) backgroundSuspendPolicy =
      defaultBackgroundSuspendPolicy;

  /// iOS suspends a backgrounded app shortly after it stops producing audio
  /// (`UIBackgroundModes: audio` only covers playback), so a paused,
  /// finished, or locally silenced host is going to sleep. Android keeps the
  /// process for as long as the `mediaPlayback` foreground service holds
  /// ([JamKeepAlive.active]); without it the app is a cached process the OS
  /// freezes. Desktop apps are not suspended.
  static bool defaultBackgroundSuspendPolicy(JamHostEngine engine) {
    if (kIsWeb) return false;
    return switch (defaultTargetPlatform) {
      TargetPlatform.iOS => !engine._producingAudio,
      TargetPlatform.android => !JamKeepAlive.active.value,
      _ => false,
    };
  }

  /// Interface-name prefixes of links that are never the room's network
  /// (§9): cellular data — whose addresses can be RFC1918 behind a carrier
  /// NAT and so pass the address test — and point-to-point tunnels, which
  /// no guest shares and which would only cost every joiner a connect
  /// timeout before the real candidate. (Carrier-grade NAT space, 100.64/10,
  /// is already off-LAN by address — [JamHostServer.isLanAddress].)
  static const List<String> _nonLanInterfacePrefixes = [
    'rmnet', // Qualcomm cellular (Android): rmnet0, rmnet_data0, rmnet_ipa0
    'ccmni', // MediaTek cellular (Android)
    'pdp_ip', // iOS cellular
    'wwan', // mobile broadband (Linux, Windows)
    'seth_', // Spreadtrum/Unisoc cellular (seth_lte0)
    'sipa_', // Unisoc cellular
    'v4-', // Android CLAT (464XLAT) stacked on cellular: v4-rmnet_data0
    'clat', // CLAT on other builds
    'ppp', // modem PPP links
    'tun', // VPNs (Android, Linux)
    'utun', // VPNs and system tunnels (Apple)
    'ipsec', // IPsec VPNs (Apple)
    'wg', // WireGuard
  ];

  /// Whether an interface named [name] can carry the room (§9): false for
  /// cellular links and tunnels, true for Wi-Fi, Ethernet, hotspot and USB
  /// tethering interfaces.
  @visibleForTesting
  static bool isLanInterface(String name) {
    final lower = name.toLowerCase();
    for (final prefix in _nonLanInterfacePrefixes) {
      if (lower.startsWith(prefix)) return false;
    }
    return true;
  }

  /// The LAN candidates among [interfaces]: addresses [JamHostServer.isLanAddress]
  /// accepts, on interfaces [isLanInterface] accepts, never loopback.
  @visibleForTesting
  static List<InternetAddress> lanAddressesOf(
    Iterable<NetworkInterface> interfaces,
  ) => [
    for (final iface in interfaces)
      if (isLanInterface(iface.name))
        for (final address in iface.addresses)
          if (!address.isLoopback && JamHostServer.isLanAddress(address))
            address,
  ];

  /// This device's own addresses on interfaces [isLanInterface] rejects —
  /// cellular links and tunnels — which the room refuses connections on
  /// (§9, [JamHostServer.admitLocalAddress]). Never loopback: the resume
  /// self-probe and same-machine guests come in that way. An address a LAN
  /// interface also carries stays out too — it cannot say which link a
  /// connection used, and refusing it would lock the room's own network out.
  @visibleForTesting
  static Set<String> nonLanLocalAddressesOf(
    Iterable<NetworkInterface> interfaces,
  ) {
    final lan = <String>{};
    final nonLan = <String>{};
    for (final iface in interfaces) {
      final into = isLanInterface(iface.name) ? lan : nonLan;
      for (final address in iface.addresses) {
        if (!address.isLoopback) into.add(address.address);
      }
    }
    return nonLan.difference(lan);
  }

  /// The LAN scan plus whether it actually finished: a device whose interface
  /// list is slow or refused is NOT a device without a LAN, and must not be
  /// demoted to a loopback room of one.
  static Future<
    ({
      List<InternetAddress> addresses,
      Set<String> nonLanLocals,
      bool enumerated,
    })
  >
  _scanLan() async {
    try {
      final interfaces = await networkInterfaceLister().timeout(_lanScanBudget);
      return (
        addresses: lanAddressesOf(interfaces),
        nonLanLocals: nonLanLocalAddressesOf(interfaces),
        enumerated: true,
      );
    } catch (error) {
      // NetworkInterface.list can fail on locked-down systems, and can hang
      // on a device whose network stack is mid-transition.
      debugPrint(
        'localjam: interface enumeration failed ($error); '
        'keeping the previous LAN candidates.',
      );
      return (
        addresses: const <InternetAddress>[],
        nonLanLocals: const <String>{},
        enumerated: false,
      );
    }
  }

  /// The device's own LAN-facing IPv4 addresses (§9): every non-loopback
  /// interface address that [JamHostServer.isLanAddress] accepts — private
  /// RFC1918, link-local, or hotspot-range — on an interface that is not a
  /// cellular link or a tunnel ([isLanInterface]). A machine with a public
  /// IPv4 on an interface contributes nothing: a jam is never hosted on the
  /// internet, nor on a carrier's network.
  ///
  /// Empty when the device has no LAN at all (airplane mode, cellular only)
  /// or when the platform refuses to enumerate interfaces.
  @visibleForTesting
  static Future<List<InternetAddress>> lanCandidates() async =>
      (await _scanLan()).addresses;

  /// The candidates a guest can reach given what the server is bound to: all
  /// of [lan] behind a wildcard bind, only the bound address behind a
  /// specific one, nothing behind loopback.
  static List<InternetAddress> _reachableLan(
    InternetAddress bound,
    List<InternetAddress> lan,
  ) {
    if (bound.isLoopback) return const [];
    if (bound.address == InternetAddress.anyIPv4.address) return lan;
    return JamHostServer.isLanAddress(bound) ? [bound] : const [];
  }

  /// One set of join parameters carrying every candidate a guest may try,
  /// in order (§1): the LAN addresses — the first of them is the http
  /// form's own host. Loopback is never advertised beside them: a link is
  /// shown to, scanned and shared with other devices, for which `127.0.0.1`
  /// is themselves (a guest on this same machine reaches the room on its
  /// LAN address too). Only with no LAN address at all does the link name
  /// loopback, so it still parses and a same-machine guest (the CLI beside
  /// the app, a test) can join; [hasLanAddress] is false then and the app
  /// does not present it as a way in.
  static JoinLink _buildJoinLink(
    JamHostServer server,
    List<InternetAddress> lan,
  ) => JoinLink(
    v: MessageCodec.protocolVersion,
    token: server.token,
    name: server.sessionName,
    hosts: [
      for (final a in lan.isEmpty ? [InternetAddress.loopbackIPv4] : lan)
        a.address,
    ],
    port: server.port,
  );

  final JamHostServer _server;
  final InternetAddress _boundAddress;

  /// This device's cellular and tunnel addresses ([nonLanLocalAddressesOf]),
  /// refilled in place on every re-scan: the server's
  /// [JamHostServer.admitLocalAddress] holds this very set and refuses a
  /// connection that arrived on one of them before parsing it (§9). Behind
  /// the wildcard bind the room listens on those links too, and the remote
  /// filter alone cannot tell a stranger behind the carrier's NAT — RFC1918
  /// like a neighbour on the Wi-Fi — from that neighbour.
  ///
  /// Caveat: dart:io gives an accepted socket its listener's address, so
  /// behind the wildcard bind the server is told `0.0.0.0` for every
  /// connection and this set refuses nothing until localjam_net learns the
  /// real local address (the skipped test in host_regression_test.dart).
  final Set<String> _nonLanLocals;
  final ValueNotifier<List<InternetAddress>> _lanAddresses;
  final ValueNotifier<Uri> _joinUri;
  JoinLink _joinLink;

  /// The combined multi-interface join URL for QR codes, share text and
  /// copy/paste, in the http form (§1, 1.2: a phone camera opens it with no
  /// app installed, and this room serves its browser player there, §1.1):
  /// the LAN candidates guests can reach right now, never loopback beside
  /// them ([_buildJoinLink]). Changes when the device's networks do —
  /// listen on [joinUriListenable] and rebuild the QR. While [hasLanAddress] is false it names loopback only
  /// and must not be presented as a way in.
  Uri get joinUri => _joinUri.value;

  /// [joinUri]'s parameters ([JoinLink]), for anything that needs the token
  /// or the candidates rather than a URL.
  JoinLink get joinLink => _joinLink;

  /// The same room as a `localjam://join?...` deep link — "Open in app",
  /// and the form a pre-1.2 joiner understands.
  Uri get localjamUri => _joinLink.toLocaljamUri();

  /// [joinUri], listenable: updated after a network change (re-scanned every
  /// [addressRefreshInterval] and on resume).
  ValueListenable<Uri> get joinUriListenable => _joinUri;

  /// The LAN addresses in [joinUri] (no loopback), listenable. Empty when
  /// the device has no Wi-Fi/Ethernet/hotspot network guests could reach —
  /// see [hasLanAddress].
  ValueListenable<List<InternetAddress>> get lanAddresses => _lanAddresses;

  /// Whether another device can reach this room at all: a LAN address the
  /// server is listening on. False with no Wi-Fi or hotspot (cellular never
  /// counts, §9) — the app should warn "connect to Wi-Fi or start a
  /// hotspot" rather than show a QR. The room listens on every interface
  /// regardless, so this turns true by itself (re-scanned every
  /// [noLanAddressRefreshInterval] while false) once Wi-Fi comes back or a
  /// device joins this phone's hotspot; listen on [lanAddresses] or
  /// [joinUriListenable].
  bool get hasLanAddress => _lanAddresses.value.isNotEmpty;

  /// The address the server was bound to (`anyIPv4` unless [start] was
  /// given one).
  @visibleForTesting
  InternetAddress get boundAddress => _boundAddress;

  @override
  final LocaljamAudio player = JamEngine.audioFactory();

  @override
  late final AudioSyncController sync;

  StreamSubscription<JamHostEvent>? _eventsSub;
  StreamSubscription<JamPlaybackFinished>? _finishedSub;
  StreamSubscription<JamOutputSuspension?>? _suspensionSub;
  StreamSubscription<List<PeerInfo>>? _kickedSub;
  JamRoomAdvertiser? _advertiser;
  Timer? _addressTimer;
  Future<void>? _refreshing;

  /// What the host asked for: whether the room should be advertised over
  /// mDNS (§1). Set by [start]'s `discoverable`, then by [setDiscoverable].
  /// Not the same as [discoverable], which says whether a responder is
  /// actually carrying the room right now.
  final ValueNotifier<bool> _discoveryEnabled = EngineValueNotifier<bool>(
    false,
  );

  /// The tail of the advertising changes in flight. Every start, stop and
  /// restart of [_advertiser] queues behind the one before it, so a host
  /// switching visibility while a network change restarts the responder
  /// never ends up with two advertisements, or with one it turned off.
  Future<void> _advertising = Future<void>.value();

  /// Set while the built-in mDNS responder should be advertising the room
  /// but is not — its restart after an address change failed — so every
  /// re-scan tries again until it is back.
  bool _readvertisePending = false;
  bool _closed = false;
  bool _disposed = false;
  bool _backgrounded = false;
  Future<void>? _repairing;
  Future<void>? _teardownDone;

  final ValueNotifier<bool> _away = EngineValueNotifier<bool>(false);
  final ValueNotifier<List<PeerInfo>> _kicked =
      EngineValueNotifier<List<PeerInfo>>(const []);

  /// Whether the room is currently advertised over mDNS (§1): a responder
  /// is carrying it right now. False on a platform without mDNS even when
  /// the host asked for it ([discoveryEnabled]).
  bool get discoverable => _advertiser != null;

  /// Whether the host wants the room shown to people nearby — what a
  /// "Show to People Nearby" switch displays. [start]'s `discoverable`,
  /// then whatever [setDiscoverable] last asked for.
  bool get discoveryEnabled => _discoveryEnabled.value;

  /// [discoveryEnabled], listenable: changes the moment [setDiscoverable]
  /// is called, before the advertisement itself has caught up.
  ValueListenable<bool> get discoveryEnabledListenable => _discoveryEnabled;

  /// Turns the room's mDNS advertisement (§1) off or on while the jam runs.
  ///
  /// Off withdraws it with goodbye records (TTL 0), so browsers drop the
  /// room at once rather than when its records expire; it stays off across
  /// network changes until the host turns it back on. On starts it again
  /// exactly as [start] does — the OS daemon first, the built-in responder
  /// as the fallback — inside the same budget
  /// ([JamRoomAdvertiser.totalTimeout]); stopping is bounded by it too.
  /// Best-effort like the rest of advertising: a platform without mDNS
  /// stays QR-only, and the next network re-scan tries again.
  ///
  /// [discoveryEnabledListenable] updates immediately. Calls are applied
  /// in order, and the future completes once this one has been. A no-op
  /// once the room has ended.
  Future<void> setDiscoverable(bool enabled) {
    if (_closed) return Future<void>.value();
    _discoveryEnabled.value = enabled;
    return _serially(_applyDiscovery);
  }

  Future<void> _applyDiscovery() async {
    if (_closed) return;
    // Read when this change runs, not when it was asked for: a burst of
    // toggles settles on the last one instead of replaying each.
    if (!_discoveryEnabled.value) {
      _readvertisePending = false;
      final current = _advertiser;
      _advertiser = null;
      await _stopAdvertiser(current);
      return;
    }
    if (_advertiser != null) return;
    final next = await _startAdvertiser();
    if (_closed) {
      await _stopAdvertiser(next);
      return;
    }
    _advertiser = next;
    // A host that asked for it gets the same retries as a room whose
    // responder failed to restart: every re-scan until one takes.
    _readvertisePending = next == null;
  }

  /// Queues [change] behind every advertising change already in flight.
  /// Never fails: a change that throws is logged and the queue moves on.
  Future<void> _serially(Future<void> Function() change) {
    final next = _advertising.then((_) => change()).catchError((Object error) {
      debugPrint('localjam: changing the mDNS advertisement failed ($error)');
    });
    _advertising = next;
    return next;
  }

  /// Advertises the room as it stands now, or null when neither responder
  /// took it inside the budget. The record names the host as guests see
  /// them in the room (`hname`, §1) — nothing when hosting anonymously.
  Future<JamRoomAdvertiser?> _startAdvertiser() => _bounded<JamRoomAdvertiser?>(
    roomAdvertiserStarter(
      sessionName: sessionName,
      port: port,
      token: token,
      hostName: _server.hostName,
      addresses: _lanAddresses.value,
      timeout: _advertiseBudget,
    ),
    // The outer bound has to cover BOTH responders, or a daemon that eats
    // its whole slice would take the fallback down with it.
    JamRoomAdvertiser.totalTimeout,
    () => null,
  );

  /// Withdraws [advertiser] (its goodbye records), inside the same budget a
  /// start gets — a platform channel that stopped answering must not hold
  /// up a toggle, a re-scan or the end of the room.
  static Future<void> _stopAdvertiser(JamRoomAdvertiser? advertiser) async {
    if (advertiser == null) return;
    await _bounded<void>(
      advertiser.stop(),
      JamRoomAdvertiser.totalTimeout,
      () {},
    );
  }

  /// Whether guests have been told this host is away (§3.5): true while the
  /// app is in the background in a state the OS may suspend.
  ValueListenable<bool> get announcedAway => _away;

  /// mediaId → absolute local path of the host's own adds ([addMedia]).
  final Map<String, String> _mediaPaths = {};

  /// Where the host's own player reads [mediaId] from: a guest's upload from
  /// the file the server stored for it (§6.4) — the host never fetches its
  /// own media plane, and the bytes are already on its disk — and the
  /// host's own adds from the file it registered. Uploads used to resolve
  /// to nothing at all: the host's controller parked waiting for a path
  /// that never came, and the host was silent for every guest's track
  /// while the room played on (2026-10-17 run).
  ///
  /// A catalog add (§6.6) plays from the file the registry holds for it
  /// ([JamHostServer.mediaFile]) — the library file — whether or not its
  /// `catalogAdded` event has been handled yet.
  String? _playablePathFor(String mediaId) =>
      _server.storedUploadFile(mediaId)?.path ??
      _mediaPaths[mediaId] ??
      _server.mediaFile(mediaId)?.path;

  /// Latest in-flight fetch progress per peer (§6.3); entries are removed
  /// when the peer's report leaves `fetching` or the peer drops.
  final Map<String, ({String mediaId, double progress})> _fetchProgress = {};

  final StreamController<PlaybackSnapshot> _states =
      StreamController<PlaybackSnapshot>.broadcast();
  final StreamController<List<MediaItem>> _playlists =
      StreamController<List<MediaItem>>.broadcast();
  final StreamController<String?> _mediaEnded =
      StreamController<String?>.broadcast();
  final StreamController<({String mediaId, String? peerId})> _mediaUploads =
      StreamController<({String mediaId, String? peerId})>.broadcast();
  final StreamController<JamCatalogAdd> _catalogAdds =
      StreamController<JamCatalogAdd>.broadcast();

  // --- Server mirror -----------------------------------------------------------

  /// Human-readable session name (also in [joinUri]).
  @override
  String get sessionName => _server.sessionName;

  /// Random session id sent in `welcome` (§3.1).
  @override
  String get sessionId => _server.sessionId;

  /// The bound port.
  int get port => _server.port;

  /// Session token gating both planes (§9).
  String get token => _server.token;

  /// The `localjam://` join URI for one specific interface (e.g. loopback
  /// in tests).
  Uri joinUriFor(InternetAddress iface) => _server.joinUriFor(iface);

  /// The browser player this room serves web guests (§1.1), or null for the
  /// server's built-in "install the app" page. Settable while the room runs:
  /// pages already loaded keep what they loaded.
  StaticSite? get staticSite => _server.staticSite;
  set staticSite(StaticSite? site) => _server.staticSite = site;

  @override
  PlaybackSnapshot get snapshot => _server.snapshot;

  @override
  Stream<PlaybackSnapshot> get states => _states.stream;

  @override
  List<MediaItem> get playlist => _server.playlist;

  @override
  Stream<List<MediaItem>> get playlistUpdates => _playlists.stream;

  /// Currently joined peers (never this host — see [hostPeer]).
  @override
  List<PeerInfo> get peers => _server.peers;

  /// This host as a person: the reserved host peer id plus the display name
  /// [start] was given, which is what every guest sees in `welcome.host`.
  @override
  PeerInfo get hostPeer => _server.hostPeer;

  @override
  String get selfPeerId => JamPermissions.hostPeerId;

  /// The file this host added [item] from — one of its own files, or a song
  /// of its shared library (a catalog add, §6.6, whoever asked for it);
  /// null for a guest's upload.
  ///
  /// An upload is played from the server's own upload store, but that store
  /// is the room's: it is deleted when the room closes. Reporting it here
  /// would hand jam history (and a "start a new jam" restart) a path that
  /// is gone by the time anyone uses it, so a guest's track is recorded as
  /// not replayable on the host — its bytes go with the room, as on every
  /// other device that did not keep a copy.
  @override
  String? localPathFor(MediaItem item) => _mediaPaths[item.mediaId];

  @override
  JamPermissions get permissions => _server.permissions;

  @override
  Stream<JamPermissions> get permissionUpdates => _server.events
      .where((e) => e.kind == JamHostEventKind.permissionsBroadcast)
      .map((e) => e.permissions!);

  /// Raw host observability events (peer joins/leaves, media status,
  /// broadcasts) — everything a host UI needs to repaint on.
  Stream<JamHostEvent> get events => _server.events;

  /// The ended item's mediaId each time the current track reaches its end
  /// (§5.5), before the [JamEndPolicy]'s resulting state broadcast.
  Stream<String?> get mediaEnded => _mediaEnded.stream;

  /// Each guest upload that added a new item (§6.4): the new mediaId plus
  /// the peerId the item is credited to. By the time an event is delivered
  /// the item is already in [playlist], and its file is what this host's
  /// own player plays (idempotent re-uploads of existing content do not
  /// fire).
  Stream<({String mediaId, String? peerId})> get mediaUploads =>
      _mediaUploads.stream;

  /// Readiness for [mediaId] across all joined peers (§6.3).
  Map<String, MediaReadiness> peerMediaStates(String mediaId) =>
      _server.peerMediaStates(mediaId);

  /// Whether every joined peer has reported `ready` for [mediaId] (§6.3).
  bool allPeersReady(String mediaId) => _server.allPeersReady(mediaId);

  /// Whether a [play] is currently held by the §6.3 readiness gate: the
  /// room is `loading` and starts on its own within the server's
  /// `readinessWait` (2.5 s) — "waiting for everyone's download". The
  /// instantaneous answer; [awaitingReadiness] is the same, listenable.
  bool get isAwaitingReadiness => _server.isAwaitingReadiness;

  /// [isAwaitingReadiness], listenable — what a "waiting for everyone's
  /// download" line should be built from.
  ///
  /// The server announces no event when a start is held: the room just stays
  /// `loading`. The release always comes with a state broadcast, and so does
  /// a hold that a skip, a removal or a track end causes; this engine's own
  /// [play] is followed at once. The one silent case is a guest's `play`
  /// request (§5.2) — so while a hold is possible at all (the room is
  /// `loading` a track some guest reports `fetching`) or held, the server is
  /// re-read every [readinessPollInterval]. Outside that window nothing
  /// polls.
  ValueListenable<bool> get awaitingReadiness => _awaitingReadiness;

  /// How often [awaitingReadiness] re-reads the server while a hold is
  /// possible (see there): a bool read, for a hold that lasts at most 2.5 s.
  @visibleForTesting
  static Duration readinessPollInterval = const Duration(milliseconds: 200);

  final ValueNotifier<bool> _awaitingReadiness = EngineValueNotifier<bool>(
    false,
  );
  Timer? _readinessPoll;

  /// Brings [awaitingReadiness] up to date with the server, and starts or
  /// stops the poll that covers holds nothing announces.
  void _syncAwaitingReadiness() {
    if (_disposed) return;
    final awaiting = !_closed && _server.isAwaitingReadiness;
    final watch = !_closed && (awaiting || _readinessHoldPossible);
    if (!watch) {
      _readinessPoll?.cancel();
      _readinessPoll = null;
    } else {
      _readinessPoll ??= Timer.periodic(
        readinessPollInterval,
        (_) => _syncAwaitingReadiness(),
      );
    }
    if (_awaitingReadiness.value == awaiting) return;
    _awaitingReadiness.value = awaiting;
    // A held start counts as producing sound (§3.5): a guest's play held in
    // the background is as much a reason to stay awake as one of ours.
    _reconsiderAway();
  }

  /// Whether the server's gate could hold a start right now: it only ever
  /// holds a freshly selected (`loading`) track somebody is mid-transfer of.
  bool get _readinessHoldPossible {
    final current = snapshot;
    final mediaId = current.mediaId;
    return current.status == PlaybackStatus.loading &&
        mediaId != null &&
        _server.peerMediaStates(mediaId).containsValue(MediaReadiness.fetching);
  }

  /// Latest in-flight fetch progress per peerId (§6.3).
  Map<String, ({String mediaId, double progress})> get peerFetchProgress =>
      Map.unmodifiable(_fetchProgress);

  /// Whether the listening socket is believed alive (see
  /// [JamHostServer.isListening]).
  bool get isListening => _server.isListening;

  /// Reopens a dead listening socket ([JamHostServer.restartListener]). A
  /// seam so tests can make the reopen fail (the port taken meanwhile).
  @visibleForTesting
  static Future<void> Function(JamHostServer server) listenerRestarter =
      defaultListenerRestarter;

  /// The real reopen, and what [listenerRestarter] must be put back to.
  @visibleForTesting
  static Future<void> defaultListenerRestarter(JamHostServer server) =>
      server.restartListener();

  /// Asks the listening socket whether it still accepts connections
  /// ([JamHostServer.selfProbe]) on resume. A seam so tests can stand in an
  /// OS that took the socket without a word — the case only the probe
  /// catches, since nothing completes [JamHostServer.listenerDone] for it.
  @visibleForTesting
  static Future<bool> Function(JamHostServer server) listenerProber =
      defaultListenerProber;

  /// The real probe, and what [listenerProber] must be put back to.
  @visibleForTesting
  static Future<bool> defaultListenerProber(JamHostServer server) =>
      server.selfProbe();

  /// The server behind this engine, for tests that need to reach under the
  /// engine (e.g. to kill its listening socket the way an OS would).
  @visibleForTesting
  JamHostServer get debugServer => _server;

  @override
  int? get sessionNowUsOrNull => monotonicNowUs();

  /// Whether this host is producing (or about to produce) sound — what keeps
  /// a backgrounded iOS app running. A track that ran out only counts as
  /// silence while the room still sits on it: once the room has moved on
  /// (a newer rev — the next track loading) the host is about to play.
  bool get _producingAudio =>
      (snapshot.status == PlaybackStatus.playing || isAwaitingReadiness) &&
      !sync.isOutputSuspended &&
      sync.finishedSnapshotRev != snapshot.rev;

  // --- Media registry (§6.1) ------------------------------------------------

  /// Registers [file] as an audio playlist item and broadcasts the updated
  /// playlist (§6.1). Returns the new item.
  ///
  /// The host must supply durations (§5.5): the native engine reads the
  /// file's headers ([LocaljamAudio.probeDurationUs]) without touching what
  /// is loaded or playing. When the native side cannot tell, the
  /// tag-declared duration is the fallback; without either, end of media
  /// comes from the host's own player instead (§5.5).
  ///
  /// Tags and embedded artwork are extracted here (§6.1/§6.5) — same
  /// best-effort path guest uploads go through on the server — so the
  /// broadcast item carries title/artist/album/artworkId when the file has
  /// them.
  Future<MediaItem> addMediaFile(File file, {String? name}) async =>
      (await addMedia(file, name: name)).item;

  /// [addMediaFile], plus what the add did — the host's half of the same
  /// answer [JamGuestEngine.addMedia] gives, so one app call site serves both
  /// sides. Media ids are content-derived, so re-adding a file that is
  /// already in the queue changes nothing and reports
  /// [JamAddOutcome.alreadyQueued] rather than silently succeeding.
  ///
  /// Throws [StateError] once the room has ended — including when it ends
  /// while this add is still probing, reading tags or hashing: an add that
  /// outlives its room registers nothing and leaves no artwork behind.
  @override
  Future<JamAddResult> addMedia(File file, {String? name}) async {
    _ensureOpenForAdd();
    final knownBefore = {for (final item in playlist) item.mediaId};
    final durationUs = await _probeDurationUs(file.path);
    _ensureOpenForAdd();
    final tags = await readAudioTags(file);
    _ensureOpenForAdd();
    String? artworkId;
    final artworkBytes = tags.artworkBytes;
    if (tags.hasArtwork) {
      artworkId = await _server.addArtwork(
        artworkBytes!,
        mime: tags.artworkMime!,
      );
    }
    final MediaItem item;
    try {
      _ensureOpenForAdd();
      item = await JamHostServer.describeFile(
        file,
        kind: MediaKind.audio,
        name: name,
        mime: mimeForPath(file.path),
        durationUs: durationUs ?? tags.durationUs,
        title: tags.title,
        artist: tags.artist,
        album: tags.album,
        artworkId: artworkId,
        addedBy: JamPermissions.hostPeerId,
      );
      // The last await is behind us: from this check to the registration
      // below nothing yields, so a room that is still open here is open
      // when the item lands, and one that closed during the hash gets
      // nothing.
      _ensureOpenForAdd();
    } catch (_) {
      if (_closed) await _discardArtwork(artworkId);
      rethrow;
    }
    if (knownBefore.contains(item.mediaId) ||
        playlist.any((i) => i.mediaId == item.mediaId)) {
      // Same bytes, same id: the registry already points at a copy, and
      // re-adding would broadcast a playlist that did not change.
      return JamAddResult(item, JamAddOutcome.alreadyQueued);
    }
    _mediaPaths[item.mediaId] = file.path;
    _server.addMedia(item, file);
    return JamAddResult(item, JamAddOutcome.added);
  }

  /// Throws the [StateError] a host add meets once the room has ended.
  void _ensureOpenForAdd() {
    if (_closed) throw StateError('The room has ended; nothing was added.');
  }

  /// Deletes the cover an add abandoned by the end of the room wrote
  /// ([addMedia]), unless a track that made it into the queue shows the
  /// same cover. Best-effort: the server's own upload directory goes with
  /// the room anyway; this covers a write that landed after it was swept.
  Future<void> _discardArtwork(String? artworkId) async {
    if (artworkId == null) return;
    if (playlist.any((i) => i.artworkId == artworkId)) return;
    try {
      await _server.artworkFile(artworkId)?.delete();
    } catch (_) {
      // Already gone with the upload directory.
    }
  }

  /// Adds [files] in the background, one at a time, while the room is
  /// already open — the alternative to awaiting [addMedia] for each before
  /// the room is shown, which on a big pick holds "Start the jam" for a
  /// probe, a tag read and a full sha256 per file.
  ///
  /// With [cueFirst] (the default) the first file to land is selected when
  /// nothing is; with [autoPlay] it is also started, so a fresh room makes
  /// sound as soon as one track is in rather than when all of them are.
  /// Per-file failures are recorded in the outcome, never thrown.
  JamImport importFiles(
    Iterable<File> files, {
    bool cueFirst = true,
    bool autoPlay = false,
  }) {
    final queue = files.toList();
    final job = JamImport._(queue.length);
    unawaited(() async {
      final outcomes = <JamImportOutcome>[];
      for (final file in queue) {
        if (job._cancelled || _closed) break;
        final JamAddResult result;
        try {
          result = await addMedia(file);
        } catch (error) {
          outcomes.add((file: file, result: null, error: error));
          job._progress.value = job.progress.value._next(failed: true);
          continue;
        }
        outcomes.add((file: file, result: result, error: null));
        if (_closed) break;
        job._progress.value = job.progress.value._next(
          added: !result.alreadyQueued,
          alreadyQueued: result.alreadyQueued,
        );
        try {
          if (cueFirst && snapshot.mediaId == null) {
            setMedia(result.item.mediaId);
          }
          if (autoPlay && snapshot.mediaId != null) {
            // Only the first landing starts the room; a host who paused
            // meanwhile is not overruled by the next file.
            autoPlay = false;
            if (snapshot.status != PlaybackStatus.playing &&
                !isAwaitingReadiness) {
              play();
            }
          }
        } catch (error) {
          // Removed from under us (a host edit racing the import): the file
          // is in or it is not; cueing is best-effort.
          debugPrint('localjam: could not cue the imported track ($error)');
        }
      }
      final last = job.progress.value;
      if (!last.isDone) {
        job._progress.value = JamImportProgress(
          total: last.total,
          completed: last.completed,
          added: last.added,
          alreadyQueued: last.alreadyQueued,
          failed: last.failed,
          cancelled: true,
        );
      }
      job._done.complete(outcomes);
    }());
    return job;
  }

  /// Artwork bytes for [item], read straight from the server's registry
  /// (§6.5) — the host never fetches over HTTP. Null when the item has no
  /// artwork or the backing file went away.
  @override
  Future<Uint8List?> artworkFor(MediaItem item) async {
    final artworkId = item.artworkId;
    if (artworkId == null) return null;
    final file = _server.artworkFile(artworkId);
    if (file == null) return null;
    try {
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// The §5.5 duration from the file's headers. Never loads the file into
  /// the shared engine — that used to replace (and, with a snapshot landing
  /// mid-probe, even play) the current track.
  Future<int?> _probeDurationUs(String path) async {
    try {
      return await player.probeDurationUs(path);
    } catch (_) {
      return null; // Native side unavailable; register without a duration.
    }
  }

  // --- Catalog (§6.6) ---------------------------------------------------------

  /// The provider the server reads the source [shareCatalog] last shared
  /// through (one per source, so a refresh keeps adds waiting).
  _SourceCatalogProvider? _catalogProvider;

  /// Bumped by every [shareCatalog] call: a listing that finishes after a
  /// later call (or [close]) is dropped.
  int _catalogShareGeneration = 0;

  final ValueNotifier<CatalogSummary?> _catalog =
      EngineValueNotifier<CatalogSummary?>(null);

  /// The catalog this host offers the room (§6.6): its `rev` and entry
  /// count while [shareCatalog] has a source shared — `count` may be 0 for
  /// an empty library, which guests read as "nothing to browse" — and null
  /// while it shares none.
  @override
  ValueListenable<CatalogSummary?> get catalog => _catalog;

  /// The entries the room can browse, as listed at the last [shareCatalog]
  /// (empty while none is shared): what the host's own "add from my
  /// library" sheet shows.
  List<CatalogEntry> get catalogEntries => _server.catalogEntries;

  /// Each catalog add that landed (§6.6): a guest's `catalog_add`, or the
  /// host's own [addFromCatalog] ([JamCatalogAdd.byHost]). By the time one
  /// is delivered the item is in [playlist]. An add whose content was
  /// already queued does not fire; one that put removed content back in
  /// does.
  Stream<JamCatalogAdd> get catalogAdds => _catalogAdds.stream;

  /// Offers [source]'s songs to the room as a catalog (§6.6) — or, with
  /// null, stops offering one. Off by default: the catalog shows the titles
  /// of the host's music to everyone holding the room token, so it is the
  /// host's to opt in to, per room.
  ///
  /// Lists [source] now ([JamCatalogSource.list]) and publishes the result:
  /// guests get a `catalog` broadcast with the new `rev` and fetch the
  /// listing when they browse. Call it again with the same source to
  /// refresh: re-listed, and republished under a new `rev` only when the
  /// listing changed (an unchanged one is a no-op for the room); adds
  /// already waiting keep their place, except for songs no longer listed.
  /// A different source replaces the old one and drops its waiting adds.
  /// Added songs are probed with the host's own player and typed from
  /// their extension, exactly as [addMedia] does for the host's files.
  ///
  /// When [source]'s listing throws, the error is passed on and the room's
  /// catalog is left as it was. A call overtaken by a later one (or by
  /// [close]) while still listing changes nothing. A no-op after [close].
  Future<void> shareCatalog(JamCatalogSource? source) async {
    if (_closed) return;
    final generation = ++_catalogShareGeneration;
    if (source == null) {
      _catalogProvider = null;
      _server.setCatalog(null);
      _catalog.value = _server.catalog;
      return;
    }
    final entries = await source.list();
    if (_closed || generation != _catalogShareGeneration) return;
    final held = _catalogProvider;
    final provider = held != null && identical(held.source, source)
        ? held
        : _SourceCatalogProvider(source, _probeDurationUs);
    provider.entries = List.unmodifiable(entries);
    _catalogProvider = provider;
    _server.setCatalog(provider);
    _catalog.value = _server.catalog;
  }

  /// Adds catalog entry [catalogId] to the queue for the host itself — its
  /// own "add from my library" — credited to [JamPermissions.hostPeerId],
  /// through the same path a guest's add takes (§6.6), behind any adds
  /// already waiting.
  ///
  /// Completes with what the add did ([JamAddOutcome.alreadyQueued] when
  /// the same content is already in the queue), or null when nothing could
  /// be added: no catalog is shared, [catalogId] is not in it (any more),
  /// its file could not be opened, or sharing stopped meanwhile. Never
  /// throws.
  Future<JamAddResult?> addFromCatalog(String catalogId) async {
    if (_closed) return null;
    final ({MediaItem item, bool added})? result;
    try {
      result = await _server.addFromCatalog(catalogId);
    } catch (error) {
      debugPrint(
        'localjam: could not add $catalogId from the library ($error)',
      );
      return null;
    }
    if (result == null) return null;
    // A room that ended while the add ran keeps no new paths.
    if (!_closed) _adoptCatalogFile(result.item.mediaId);
    return JamAddResult(
      result.item,
      result.added ? JamAddOutcome.added : JamAddOutcome.alreadyQueued,
    );
  }

  /// Records the file a catalog add landed with as the host's own copy of
  /// [mediaId] ([localPathFor], what the player plays) — unless the
  /// registry holds a guest's upload of the same content, which stays the
  /// room's (see [localPathFor]).
  void _adoptCatalogFile(String mediaId) {
    if (_mediaPaths.containsKey(mediaId)) return;
    if (_server.storedUploadFile(mediaId) != null) return;
    final file = _server.mediaFile(mediaId);
    if (file != null) _mediaPaths[mediaId] = file.path;
  }

  CatalogEntry? _catalogEntryFor(String catalogId) {
    for (final entry in _server.catalogEntries) {
      if (entry.catalogId == catalogId) return entry;
    }
    return null;
  }

  // --- Transport (§5) ----------------------------------------------------------
  //
  // The raw room mutations, synchronous, throwing for what cannot be done.
  // The [JamEngine] intents below (transportPlay, queueMove, ...) wrap them
  // for UI code: they never throw and answer whether anything happened.

  /// Starts (or resumes) playback with a scheduled anchor (§5.3) — or, for
  /// a fresh track a guest is still fetching, holds the start for the §6.3
  /// readiness gate ([awaitingReadiness]). Throws [StateError] if no media
  /// is selected.
  void play() {
    _server.play();
    _syncAwaitingReadiness();
  }

  /// Pauses playback, freezing the position (§5.1). Also drops a start held
  /// by the readiness gate.
  void pause() {
    _server.pause();
    _syncAwaitingReadiness();
  }

  /// Seeks to [positionUs], clamped to the current item's duration (§5.5).
  void seek(int positionUs) => _server.seek(positionUs);

  /// Selects [mediaId] (§5.1, §5.2 `set_media`) and keeps the room doing
  /// what it was doing: a room playing (or holding a start) plays it from
  /// its start, through the §6.3 readiness gate like any new track — so the
  /// start may now be held ([awaitingReadiness]); a paused or idle room cues
  /// it. Selecting the current item changes nothing (starting it over is a
  /// [seek] to 0). Throws [ArgumentError] for unknown ids.
  void setMedia(String mediaId) {
    _server.setMedia(mediaId);
    _syncAwaitingReadiness();
  }

  /// Stops playback: back to idle with no media selected (§5.5).
  void stop() {
    _server.stop();
    _syncAwaitingReadiness();
  }

  /// Selects the next playlist item, wrapping at the end.
  void next() {
    _server.next();
    _syncAwaitingReadiness();
  }

  /// Selects the previous playlist item, wrapping at the start.
  void previous() {
    _server.previous();
    _syncAwaitingReadiness();
  }

  // --- Queue ops (§5.6) ------------------------------------------------------

  /// Moves [mediaId] to queue position [toIndex] (clamped) and broadcasts.
  /// Throws [ArgumentError] for an unknown id.
  void moveMediaItem(String mediaId, int toIndex) =>
      _server.moveMediaItem(mediaId, toIndex);

  /// Removes [mediaId] from the queue and broadcasts; removing the current
  /// item advances (see [JamHostServer.removeMediaItem]). Throws
  /// [ArgumentError] for an id not in the playlist.
  void removeMediaItem(String mediaId) {
    _server.removeMediaItem(mediaId);
    _syncAwaitingReadiness();
  }

  // --- Permissions & moderation (§5.6) ---------------------------------------

  /// Replaces the guest-role policy and broadcasts.
  void setPolicy(JamPolicy policy) => _server.setPolicy(policy);

  /// Promotes [peerId] to co-host and broadcasts.
  void promotePeer(String peerId) => _server.promotePeer(peerId);

  /// Demotes [peerId] back to guest and broadcasts.
  void demotePeer(String peerId) => _server.demotePeer(peerId);

  /// Sets (or clears, with `allowed: null`) one per-peer capability override
  /// and broadcasts.
  void setCapabilityOverride(
    String peerId,
    JamCapability capability, {
    required bool? allowed,
  }) => _server.setCapabilityOverride(peerId, capability, allowed: allowed);

  /// Turns the room chat on or off for guests (§6.7): `policy.sendMessages`,
  /// broadcast. Co-hosts can always write. A thin wrapper over [setPolicy].
  void setChatEnabled(bool enabled) {
    if (_closed) return;
    setPolicy(permissions.policy.copyWith(sendMessages: enabled));
  }

  /// Turns [peerId]'s messages off (false), on (true) or back to what the
  /// room says (null) — a `send_messages` override (§5.6), which follows
  /// the device and is not applied while it is a co-host. A thin wrapper
  /// over [setCapabilityOverride].
  void setPeerCanChat(String peerId, bool? allowed) {
    if (_closed) return;
    setCapabilityOverride(peerId, JamCapability.sendMessages, allowed: allowed);
  }

  /// Turns voice messages on or off for guests (§6.8, protocol 1.5):
  /// `policy.sendVoice`, broadcast. Co-hosts keep theirs. A thin wrapper
  /// over [setPolicy].
  void setVoiceEnabled(bool enabled) {
    if (_closed) return;
    setPolicy(permissions.policy.copyWith(sendVoice: enabled));
  }

  /// Turns Talk on or off for guests (§6.9, protocol 1.5): `policy.talk`,
  /// broadcast. Co-hosts keep theirs. A thin wrapper over [setPolicy].
  void setTalkEnabled(bool enabled) {
    if (_closed) return;
    setPolicy(permissions.policy.copyWith(talk: enabled));
  }

  /// Turns [peerId]'s voice messages off (false), on (true) or back to what
  /// the room says (null) — a `send_voice` override (§5.6).
  void setPeerCanSendVoice(String peerId, bool? allowed) {
    if (_closed) return;
    setCapabilityOverride(peerId, JamCapability.sendVoice, allowed: allowed);
  }

  /// Turns [peerId]'s Talk off (false), on (true) or back to what the room
  /// says (null) — a `talk` override (§5.6).
  void setPeerCanTalk(String peerId, bool? allowed) {
    if (_closed) return;
    setCapabilityOverride(peerId, JamCapability.talk, allowed: allowed);
  }

  // --- Reports (§6.10, protocol 1.5) ------------------------------------------

  final EngineValueNotifier<JamReportsState> _reports =
      EngineValueNotifier<JamReportsState>(JamReportsState.empty);
  final StreamController<JamReport> _reportArrivals =
      StreamController<JamReport>.broadcast();

  /// Report ids the host has looked at ([markReportsSeen]).
  final Set<int> _seenReports = {};

  /// The reports guests sent this session, newest first (at most the
  /// server's `maxReports`). Only the host sees them (V7), and only for the
  /// session: nothing of them is written anywhere.
  ValueListenable<JamReportsState> get reports => _reports;

  /// Each report as it arrives, after [reports] holds it.
  Stream<JamReport> get reportArrivals => _reportArrivals.stream;

  /// Marks every held report seen ([JamReportsState.unseen] 0).
  void markReportsSeen() {
    if (_closed) return;
    for (final r in _server.heldReports) {
      _seenReports.add(r.id);
    }
    _publishReports();
  }

  /// Drops report [id] (the host dealt with it, or chose not to).
  void dismissReport(int id) {
    if (_closed) return;
    _server.dismissReport(id);
    _seenReports.remove(id);
    _publishReports();
  }

  void _onReport(JamHostReport report) {
    if (_closed) return;
    _publishReports();
    if (_reportArrivals.isClosed) return;
    for (final r in _reports.value.reports) {
      if (r.id == report.id) {
        _reportArrivals.add(r);
        break;
      }
    }
  }

  /// Rebuilds [reports] from the server's: presence and "still posted"
  /// move with the room.
  void _publishReports() {
    if (_reports.isReleased) return;
    final held = _server.heldReports;
    final present = {for (final p in _server.peers) p.peerId};
    _seenReports.retainAll({for (final r in held) r.id});
    final list = [
      for (final r in held.reversed)
        JamReport(
          id: r.id,
          at: DateTime.fromMillisecondsSinceEpoch(r.atMs),
          reporterPeerId: r.reporterPeerId,
          reporterName: r.reporterName,
          targetPeerId: r.targetPeerId,
          targetName: r.targetName,
          targetPresent:
              r.targetPeerId != null && present.contains(r.targetPeerId),
          message: r.message == null ? null : _reportedEntry(r.message!),
          chatId: r.chatId,
          messageStillPosted: r.chatId != null && _server.holdsChat(r.chatId!),
          reason: r.reason,
          seen: _seenReports.contains(r.id),
        ),
    ];
    _reports.value = JamReportsState(
      reports: List.unmodifiable(list),
      unseen: list.where((r) => !r.seen).length,
    );
  }

  static JamChatEntry _reportedEntry(ChatMessage m) => JamChatEntry(
    key: 'm:${m.id}',
    id: m.id,
    kind: m.kind,
    from: m.from,
    name: m.name,
    at: m.atMs == null ? null : DateTime.fromMillisecondsSinceEpoch(m.atMs!),
    text: m.text,
    delivery: JamChatDelivery.sent,
    mine: m.from == JamPermissions.hostPeerId,
    media: m.media == null
        ? null
        : JamChatMedia(
            id: m.media!.id,
            mime: m.media!.mime,
            sizeBytes: m.media!.sizeBytes,
            durationUs: m.media!.durationUs,
          ),
  );

  // --- Voice (protocol 1.5) ---------------------------------------------------

  late final JamVoiceController _voice = JamVoiceController(
    audio: player,
    sync: sync,
    side: _HostVoiceSide(this),
  );
  List<StreamSubscription<Object?>> _voiceSubs = const [];

  @override
  @protected
  @visibleForTesting
  JamVoiceController get voiceController => _voice;

  /// The Talk offer this room makes (`welcome.talk`), with the floor now;
  /// null when it offers none.
  TalkInfo? get _talkInfo => _server.offerTalk
      ? TalkInfo(
          delayMs: _server.talkDelayMs,
          maxTalkers: _server.maxTalkers,
          maxHoldMs: _server.maxTalkHold.inMilliseconds,
          talkers: _server.talkers,
        )
      : null;

  // --- Room chat (§6.7) -------------------------------------------------------

  final JamChatLog _chatLog = JamChatLog();
  final JamChatTracker _chatTracker = JamChatTracker();

  @override
  ValueListenable<JamChatState> get chat => _chatTracker.state;

  @override
  Stream<JamChatEntry> get chatArrivals => _chatTracker.arrivals;

  /// Posts [text] as the host, at once ([JamHostServer.postChat]).
  @override
  JamChatEntry? sendChat(String text) {
    if (_closed) return null;
    final message = _server.postChat(text);
    if (message == null) return null;
    _chatLog.applyPosted(message);
    _rebuildChat();
    return _chatTracker.entryByKey('m:${message.id}');
  }

  /// A host's text never waits: only a voice message the host could not
  /// post (its store full) can be tried again.
  @override
  bool retryChat(String key) {
    if (_closed || !key.startsWith('n:')) return false;
    return _voice.retry(key.substring(2));
  }

  @override
  void discardChat(String key) {
    if (key.startsWith('n:')) _voice.discard(key.substring(2));
  }

  @override
  bool canRemoveChat(JamChatEntry entry) =>
      !_closed &&
      entry.delivery == JamChatDelivery.sent &&
      entry.id != null &&
      // This side keeps more than the backlog (§6.7, §9.1): a message the
      // host let go can no longer be removed for anyone.
      _server.holdsChat(entry.id!);

  @override
  Future<bool> removeChat(JamChatEntry entry) async {
    if (!canRemoveChat(entry)) return false;
    final id = entry.id!;
    if (!_server.removeChat([id])) return false;
    _chatLog.applyRemoved([id]);
    _rebuildChat();
    return true;
  }

  @override
  void setChatVisible(bool visible) {
    if (_chatTracker.visible == visible) return;
    _chatTracker.visible = visible;
    _rebuildChat();
  }

  void _rebuildChat({List<ChatMessage> arrived = const []}) {
    _voice.onChatChanged();
    _chatTracker.update(
      supported: true,
      messages: _chatLog.messages,
      outbox: const [],
      isOwnSend: (m) => _voice.hostNonceOf(m) != null,
      ownNonceOf: _voice.hostNonceOf,
      selfPeerId: JamPermissions.hostPeerId,
      ownPeerIds: const {JamPermissions.hostPeerId},
      selfName: _server.hostName,
      sendBlock: _closed ? JamChatSendBlock.ended : JamChatSendBlock.none,
      arrived: arrived,
      extraPending: _voice.draftEntries(
        selfPeerId: JamPermissions.hostPeerId,
        selfName: _server.hostName,
      ),
      mediaOf: _voice.mediaOf,
      voiceSupported: _server.acceptVoiceMessages,
      canPlayVoice: _voice.canPlay,
      voiceBlock: _voice.voiceBlock(),
    );
    if (!_reports.isReleased) _publishReports();
  }

  /// Kicks [peerId] from the session (§5.6): fatal `kicked` error, socket
  /// close, no resume, role forgotten — and the DEVICE stays out
  /// (`reject { reason: kicked }`) until [unkickPeer]. Throws
  /// [ArgumentError] if not joined.
  void kickPeer(String peerId) {
    _server.kickPeer(peerId);
    _kicked.value = _server.kickedPeers;
  }

  /// Devices kicked this session and not let back in (§5.6), as they were
  /// known when kicked (peerId then, display name).
  List<PeerInfo> get kickedPeers => _server.kickedPeers;

  /// Whether [kickPeer] would keep [peerId]'s device out until
  /// [unkickPeer] — true when it identified itself with a `clientId` when
  /// it joined (every LocalJam app does). Without one a kick is only a
  /// removal: nothing recognises the device when it comes back (§5.6).
  /// False for a peer that is not joined.
  bool kickKeepsOut(String peerId) => _server.kickKeepsOut(peerId);

  /// [kickedPeers], listenable: changes on every kick and unkick, whoever
  /// made it (this engine, or a layer reaching the server directly).
  ValueListenable<List<PeerInfo>> get kickedPeersListenable => _kicked;

  /// Lets a device kicked earlier this session join again (§5.6). [peerId]
  /// is the id it had when kicked, as listed in [kickedPeers]. Returns
  /// whether there was such a device. It comes back through a fresh join of
  /// its own — nothing reconnects it automatically.
  bool unkickPeer(String peerId) {
    final found = _server.unkickPeer(peerId);
    _kicked.value = _server.kickedPeers;
    return found;
  }

  // --- Intents (host = direct mutation) -----------------------------------

  /// Runs one room mutation for an intent: false, instead of a throw, when
  /// the room has ended or the mutation was refused (no media selected, an
  /// id not in the queue).
  Future<bool> _intent(void Function() mutate) async {
    if (_closed) return false;
    try {
      mutate();
      return true;
    } on ArgumentError {
      return false;
    } on StateError {
      return false;
    }
  }

  /// Plays the room — unless it already is (or a start is already held by
  /// the readiness gate), which would only re-anchor every guest — and ends
  /// a local output suspension.
  @override
  Future<bool> transportPlay() async {
    if (_closed) return false;
    // This device asked to hear the room: wherever its sound goes now is
    // where it wants it, even if its headphones came out while paused.
    sync.acceptCurrentRoute();
    final played =
        snapshot.status == PlaybackStatus.playing ||
        isAwaitingReadiness ||
        await _intent(play);
    if (!_closed) await resumeLocalOutput();
    return played;
  }

  @override
  Future<bool> transportPause() => _intent(pause);

  @override
  Future<bool> transportNext() => _intent(next);

  @override
  Future<bool> transportPrevious() => _intent(previous);

  @override
  Future<bool> transportSeek(int positionUs) => _intent(() => seek(positionUs));

  @override
  Future<bool> transportSetMedia(String mediaId) =>
      _intent(() => setMedia(mediaId));

  @override
  Future<bool> queueMove(String mediaId, int toIndex) =>
      _intent(() => moveMediaItem(mediaId, toIndex));

  @override
  Future<bool> queueRemove(String mediaId) =>
      _intent(() => removeMediaItem(mediaId));

  // --- Event plumbing --------------------------------------------------------

  void _onHostEvent(JamHostEvent event) {
    switch (event.kind) {
      case JamHostEventKind.stateBroadcast:
        final snapshot = event.snapshot!;
        unawaited(sync.onSnapshot(snapshot));
        if (!_states.isClosed) _states.add(snapshot);
        // Paused in the background: iOS is about to suspend us (§3.5) — and
        // playing again: it is not. (The player catching up later — a track
        // finishing or starting — re-judges through trackFinished.)
        _reconsiderAway();
      case JamHostEventKind.playlistBroadcast:
        if (!_playlists.isClosed) _playlists.add(event.playlist!);
      case JamHostEventKind.peerMediaStatus:
        final progress = event.progress;
        if (event.mediaState == MediaFetchState.fetching && progress != null) {
          _fetchProgress[event.peerId!] = (
            mediaId: event.mediaId!,
            progress: progress,
          );
        } else {
          _fetchProgress.remove(event.peerId);
        }
      case JamHostEventKind.peerLeft:
        _fetchProgress.remove(event.peerId);
        _voice.onRosterChanged();
        _publishReports();
      case JamHostEventKind.mediaEnded:
        // The end policy's own state broadcast follows and drives the sync
        // controller; this stream just surfaces the moment.
        if (!_mediaEnded.isClosed) _mediaEnded.add(event.mediaId);
      case JamHostEventKind.mediaUploaded:
        final mediaId = event.mediaId!;
        // Stored by now: if the room had already picked this id (its bytes
        // first arrived another way), the host's player can load it.
        unawaited(sync.notifyMediaAvailable(mediaId));
        if (!_mediaUploads.isClosed) {
          _mediaUploads.add((mediaId: mediaId, peerId: event.peerId));
        }
      case JamHostEventKind.catalogAdded:
        final mediaId = event.mediaId!;
        _adoptCatalogFile(mediaId);
        // In the registry by now: if the room had already picked this id,
        // the host's player can load it.
        unawaited(sync.notifyMediaAvailable(mediaId));
        if (!_catalogAdds.isClosed) {
          final catalogId = event.catalogId!;
          _catalogAdds.add(
            JamCatalogAdd(
              peerId: event.peerId ?? JamPermissions.hostPeerId,
              mediaId: mediaId,
              catalogId: catalogId,
              entry: _catalogEntryFor(catalogId),
            ),
          );
        }
      case JamHostEventKind.chatPosted:
        final message = event.chat!;
        // The host's own posts are applied as they are made; this is a
        // guest's, or a repeat.
        if (_chatLog.applyPosted(message)) {
          _rebuildChat(arrived: [message]);
        }
      case JamHostEventKind.chatRemoved:
        if (_chatLog.applyRemoved(event.chatIds!).isNotEmpty) _rebuildChat();
      case JamHostEventKind.chatRecredited:
        if (_chatLog.applyRecredit(event.recreditedFrom!, event.peerId!)) {
          _rebuildChat();
        }
      case JamHostEventKind.peerJoined:
        _voice.onRosterChanged();
        _publishReports();
      case JamHostEventKind.permissionsBroadcast:
        _voice.onPermissionsChanged();
      case JamHostEventKind.requestDenied:
        // Surfaced via permissionUpdates / the raw events stream.
        break;
    }
    // Any of these can start, release or make possible a readiness hold
    // (§6.3): a state broadcast (a release, or a skip that held the next
    // track), a fetch report, a fetching guest leaving.
    _syncAwaitingReadiness();
  }

  // --- App lifecycle, host availability (§3.5) ---------------------------------

  @override
  Future<void> onAppBackgrounded() async {
    await super.onAppBackgrounded();
    _backgrounded = true;
    await _updateAway();
  }

  /// Back in the foreground: tell guests the host is back (§3.5), make sure
  /// the listening socket survived the nap (the OS may reclaim a suspended
  /// app's sockets without a word), re-verify local playback, and re-scan
  /// the networks — the device may have changed Wi-Fi meanwhile.
  @override
  Future<void> onAppResumed() async {
    final wasBackgrounded = _backgrounded;
    _backgrounded = false;
    await _updateAway();
    // The probe can take its whole timeout on a dead socket; the host's own
    // audio is re-verified meanwhile rather than after it.
    final listener = wasBackgrounded ? _checkListener() : Future<void>.value();
    await super.onAppResumed();
    await listener;
    if (wasBackgrounded) unawaited(refreshLanAddresses());
  }

  /// Announces away exactly while the app is in the background in a state
  /// [backgroundSuspendPolicy] says the OS may suspend — so guests wait for
  /// a napping host instead of calling it dead (§3.5) — and back as soon as
  /// that stops being true.
  Future<void> _updateAway() async {
    if (_closed) return;
    final away = _backgrounded && backgroundSuspendPolicy(this);
    if (away == _server.isAway) return;
    _away.value = away;
    await _server.announceAway(away);
  }

  /// Re-judges [_updateAway] after anything the suspend policy reads
  /// changed — only in the background; the foreground is never away.
  void _reconsiderAway() {
    if (_backgrounded && !_closed) unawaited(_updateAway());
  }

  void _onTrackFinishedChanged() {
    if (!_backgrounded) return;
    // A natural end reaches here before the end-of-media report it also
    // triggers (§5.5) has advanced the room: judge once that has run.
    scheduleMicrotask(_reconsiderAway);
  }

  /// Watches the listening socket: when it dies underneath the live room,
  /// it is reopened once ([_repairListener]); after a successful reopen the
  /// new socket is watched in turn.
  void _watchListener() {
    final done = _server.listenerDone;
    unawaited(
      done.then((error) {
        if (_closed || error == null) return;
        // A deliberate restart retires the old future too; only the current
        // listener's death matters.
        if (!identical(done, _server.listenerDone)) return;
        unawaited(_repairListener(error));
      }),
    );
  }

  /// Asks the server whether it still accepts connections — cheap, a
  /// loopback round trip — and reopens the socket when it does not.
  Future<void> _checkListener() async {
    if (_closed) return;
    bool alive;
    try {
      alive = await listenerProber(_server);
    } catch (_) {
      alive = false;
    }
    if (!alive && !_closed) {
      await _repairListener(StateError('self-probe failed'));
    }
  }

  /// Reopens the listening socket on the same address and port, so the QR
  /// still works and dropped guests resume (§3.3). One attempt per death,
  /// shared by everyone who noticed it; when the port cannot be bound
  /// again the room is ended ([JamSessionEndReason.listenerFailed]).
  Future<void> _repairListener(Object why) {
    final inFlight = _repairing;
    if (inFlight != null) return inFlight;
    final repair = _reopenListener(why);
    _repairing = repair;
    unawaited(
      repair.whenComplete(() {
        if (identical(_repairing, repair)) _repairing = null;
      }),
    );
    return repair;
  }

  Future<void> _reopenListener(Object why) async {
    if (_closed) return;
    debugPrint('localjam: the room stopped listening ($why); reopening it');
    try {
      await listenerRestarter(_server);
    } catch (error) {
      debugPrint('localjam: could not reopen the room ($error); ending it');
      await _teardown(JamSessionEndReason.listenerFailed);
      return;
    }
    if (!_closed) _watchListener();
  }

  // --- Reachability (§1, §9) ----------------------------------------------------

  /// Re-scans the device's networks and, when the reachable LAN candidates
  /// changed, publishes a new [joinUri] (and [lanAddresses]) and refreshes
  /// the built-in mDNS responder's addresses; every scan also refreshes the
  /// cellular and tunnel addresses the room refuses connections on
  /// ([_nonLanLocals]). Runs every
  /// [addressRefreshInterval] ([noLanAddressRefreshInterval] while there is
  /// no LAN) and on resume; call it after anything the app knows changed the
  /// network. A scan that fails keeps the previous candidates — an unknown
  /// LAN is not an absent one. Concurrent calls share one scan.
  Future<void> refreshLanAddresses() {
    if (_closed) return Future<void>.value();
    final running = _refreshing;
    if (running != null) return running;
    final refresh = _refreshLan();
    _refreshing = refresh;
    return refresh.whenComplete(() {
      if (identical(_refreshing, refresh)) _refreshing = null;
    });
  }

  Future<void> _refreshLan() async {
    final scan = await _scanLan();
    if (_closed || !scan.enumerated) return;
    // Unconditionally, and before anything below awaits: a cellular link
    // that came up (or a Wi-Fi address that moved) counts from this scan on.
    _nonLanLocals
      ..clear()
      ..addAll(scan.nonLanLocals);
    final reachable = _reachableLan(_boundAddress, scan.addresses);
    // The same networks listed in another order are the same networks: a
    // reshuffled interface list must not churn the QR or the responder.
    final before = {for (final a in _lanAddresses.value) a.address};
    final after = {for (final a in reachable) a.address};
    final changed = !setEquals(before, after);
    if (changed) {
      _lanAddresses.value = List.unmodifiable(reachable);
      _joinLink = _buildJoinLink(_server, reachable);
      _joinUri.value = _joinLink.toHttpUri();
    }
    if (changed || _readvertisePending) await _readvertise();
  }

  /// Re-arms the periodic re-scan, faster while there is no LAN at all.
  void _scheduleAddressRefresh() {
    _addressTimer?.cancel();
    if (_closed) return;
    _addressTimer = Timer(
      hasLanAddress ? addressRefreshInterval : noLanAddressRefreshInterval,
      () async {
        try {
          await refreshLanAddresses();
        } catch (error) {
          debugPrint('localjam: network re-scan failed ($error)');
        }
        _scheduleAddressRefresh();
      },
    );
  }

  /// The built-in responder answers with the addresses it was started with,
  /// so it is restarted with the new ones; the OS daemon follows interface
  /// changes by itself. A restart that fails leaves [_readvertisePending]
  /// set, and the next re-scan tries again — a failed restart must not leave
  /// the room undiscoverable for the rest of its life.
  ///
  /// Queued with [setDiscoverable]'s changes, and it only ever restores
  /// what the host asked for: a room the host hid stays hidden whatever
  /// the network does.
  Future<void> _readvertise() => _serially(() async {
    if (_closed) return;
    if (!_discoveryEnabled.value) {
      _readvertisePending = false;
      return;
    }
    final current = _advertiser;
    if (current != null && current.transport != 'builtin') return;
    if (current == null && !_readvertisePending) return; // Never advertised.
    _advertiser = null;
    _readvertisePending = true;
    // The old instance says goodbye before the new one announces, so a
    // browser never holds both.
    await _stopAdvertiser(current);
    if (_closed) return;
    final next = await _startAdvertiser();
    if (_closed) {
      await _stopAdvertiser(next);
      return;
    }
    _advertiser = next;
    _readvertisePending = next == null;
  });

  // --- Teardown ------------------------------------------------------------------

  /// Tears the session down: server, sockets, local playback.
  ///
  /// Session-end contract for guests: this is a DELIBERATE end, so the
  /// server says so (§3.4). Every guest is sent
  /// `session_ended { reason: host_ended }` and its socket is then closed
  /// with `normalClosure`; each guest engine publishes
  /// [JamSessionEndReason.hostEnded] on the spot — no "Reconnecting…"
  /// banner, no waiting out a host-gone timeout for a host that is never
  /// coming back. Guests fall silent and release their own guards too:
  /// the music was this room's, and the room is over.
  ///
  /// The server goes first, so that goodbye is sent whatever happens after
  /// it; every later step (advertiser, OS guards, audio) runs in its own
  /// try/catch so one failure cannot skip the rest.
  ///
  /// Silence still means the same thing it always did: a host that crashes,
  /// runs out of battery or leaves the network sends nothing, and guests
  /// fall back to [JamSessionEndReason.hostGone] after their timeout
  /// (PROTOCOL.md §10: host death ends the room).
  @override
  Future<void> close() async {
    await _teardown(JamSessionEndReason.closedLocally);
    if (_disposed) return;
    _disposed = true;
    _readinessPoll?.cancel();
    _readinessPoll = null;
    _catalog.dispose();
    _away.dispose();
    _awaitingReadiness.dispose();
    _kicked.dispose();
    _discoveryEnabled.dispose();
    _lanAddresses.dispose();
    _joinUri.dispose();
    // §6.7: the conversation is dropped with the room.
    _chatLog.clear();
    await _chatTracker.dispose(supported: true);
    await _voice.dispose();
    _reports.dispose();
    await _reportArrivals.close();
    disposeEngineState();
  }

  /// Ends the room (once): publishes [reason], then releases everything but
  /// the listenables, which [close] disposes. Re-entrant: a [sessionEnded]
  /// listener that calls [close] gets the teardown already under way.
  Future<void> _teardown(JamSessionEndReason reason) {
    final running = _teardownDone;
    if (running != null) return running;
    final done = Completer<void>();
    _teardownDone = done.future;
    unawaited(
      _runTeardown(
        reason,
      ).then((_) {}, onError: (Object _) {}).whenComplete(done.complete),
    );
    return done.future;
  }

  Future<void> _runTeardown(JamSessionEndReason reason) async {
    _closed = true;
    _catalogShareGeneration++; // A shareCatalog still listing lands nowhere.
    _catalogProvider = null;
    publishSessionEnd(reason);
    await _step('voice', _voice.onEnded);
    _rebuildChat(); // §6.7: nobody sends any more.
    _syncAwaitingReadiness(); // Nothing is held by a room that is over.
    _addressTimer?.cancel();
    _addressTimer = null;
    JamKeepAlive.active.removeListener(_reconsiderAway);
    sync.trackFinished.removeListener(_onTrackFinishedChanged);
    await _step('server', _server.close);
    await _step('advertiser', () async {
      final advertiser = _advertiser;
      _advertiser = null;
      _readvertisePending = false;
      await _stopAdvertiser(advertiser);
    });
    await _step('session guards', stopSessionGuards);
    await _step('subscriptions', () async {
      await _eventsSub?.cancel();
      _eventsSub = null;
      await _finishedSub?.cancel();
      _finishedSub = null;
      await _suspensionSub?.cancel();
      _suspensionSub = null;
      await _kickedSub?.cancel();
      _kickedSub = null;
      for (final sub in _voiceSubs) {
        await sub.cancel();
      }
      _voiceSubs = const [];
    });
    await _step('sync', sync.dispose);
    // Native side may not be up (tests, stub platforms).
    await _step('player', player.dispose);
    await _step('streams', () async {
      await _states.close();
      await _playlists.close();
      await _mediaEnded.close();
      await _mediaUploads.close();
      await _catalogAdds.close();
    });
  }

  static Future<void> _step(String what, Future<void> Function() run) async {
    try {
      await run();
    } catch (error) {
      debugPrint('localjam: closing the room: $what failed ($error)');
    }
  }
}

/// A [JamCatalogSource] as the server reads it (§6.6): the source's listing
/// as of the last [JamHostEngine.shareCatalog], its files, and the host's
/// own probe and MIME mapping for what gets added.
class _SourceCatalogProvider extends JamCatalogProvider {
  _SourceCatalogProvider(this.source, this._probe);

  final JamCatalogSource source;
  final Future<int?> Function(String path) _probe;

  @override
  List<CatalogEntry> entries = const [];

  @override
  Future<File?> open(String catalogId) => source.open(catalogId);

  @override
  Future<File?> openForArtwork(String catalogId) =>
      source.openForArtwork(catalogId);

  @override
  Future<int?> probeDurationUs(String catalogId, File file) =>
      _probe(file.path);

  @override
  String mimeFor(String catalogId, File file) => mimeForPath(file.path);
}

/// The host's half of voice: voice messages posted directly, the floor
/// taken through the server, Talk frames from its relay.
class _HostVoiceSide implements JamVoiceSide {
  _HostVoiceSide(this._engine);

  final JamHostEngine _engine;

  JamHostServer get _server => _engine._server;

  @override
  bool get isHost => true;

  @override
  String get selfPeerId => JamPermissions.hostPeerId;

  @override
  Set<String> get ownPeerIds => const {JamPermissions.hostPeerId};

  @override
  List<PeerInfo> get peers => _server.peers;

  @override
  PeerInfo? get hostPeer => _engine.hostPeer;

  @override
  JamPermissions get permissions => _server.permissions;

  @override
  bool get ended => _engine._closed;

  @override
  bool get canSendNow => !_engine._closed;

  @override
  JamChatSendBlock get chatSendBlock =>
      _engine._closed ? JamChatSendBlock.ended : JamChatSendBlock.none;

  @override
  bool get voiceAccepted => _server.acceptVoiceMessages;

  @override
  List<ChatMessage> get chatMessages => _engine._chatLog.messages;

  @override
  JamChatEntry? chatEntry(String key) => _engine._chatTracker.entryByKey(key);

  @override
  void chatChanged() {
    if (!_engine._chatTracker.state.isReleased) _engine._rebuildChat();
  }

  @override
  Future<ChatAttachment> uploadVoice(Uint8List bytes) =>
      throw UnsupportedError('the host posts its voice messages directly');

  @override
  void sendVoice(String nonce, ChatAttachment media, String text) {}

  @override
  void attachVoice(String nonce, ChatAttachment media) {}

  @override
  bool outboxHolds(String nonce) => false;

  @override
  void failOutbox(String nonce) {}

  @override
  Future<ChatMessage?> postVoice(Uint8List bytes) async {
    if (_engine._closed) return null;
    final message = await _server.postVoice(bytes);
    if (message != null && !_engine._closed) {
      _engine._chatLog.applyPosted(message);
    }
    return message;
  }

  @override
  Future<Uint8List?> fetchVoice(ChatAttachment media) async =>
      _server.chatMediaBytes(media.id);

  @override
  TalkInfo? get talkInfo => _engine._talkInfo;

  @override
  List<Talker> get talkers => _server.offerTalk ? _server.talkers : const [];

  @override
  bool get voiceChannelReady => true;

  @override
  Future<(JamTalkResult, int?)> requestFloor(Duration timeout) async {
    if (_engine._closed) return (JamTalkResult.notConnected, null);
    final streamId = _server.startHostTalk();
    return streamId == null
        ? (JamTalkResult.floorFull, null)
        : (JamTalkResult.talking, streamId);
  }

  @override
  void releaseFloor() {
    if (!_engine._closed) _server.stopHostTalk();
  }

  @override
  bool sendTalkFrame(TalkFrame frame) {
    if (_engine._closed) return false;
    _server.sendHostTalkFrame(frame);
    return true;
  }

  @override
  bool get reportsSupported => false;

  @override
  Future<JamReportResult> report({
    int? chatId,
    String? peerId,
    required JamReportReason reason,
  }) async => JamReportResult.unsupported;
}
