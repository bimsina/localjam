import 'package:meta/meta.dart';

import '../session/permissions.dart';
import '../session/playback_state.dart';
import 'chat_text.dart';
import 'talk_frame.dart';

/// Wire message types for the LocalJam control plane (PROTOCOL.md).
///
/// Every concrete [Message] knows its wire `type` string and how to serialize
/// its payload; `fromPayload` factories perform the reverse. Unknown payload
/// fields are ignored on decode (forward compatibility, PROTOCOL.md §2), and
/// absent optional fields never crash decoding.
///
/// All times are integer microseconds.

// ---------------------------------------------------------------------------
// Supporting value types
// ---------------------------------------------------------------------------

/// Why the host rejected a join (PROTOCOL.md §3.1).
///
/// Every reject is terminal for the join it answers: a guest never retries
/// the same `hello` against the same host (§3.1). That includes a reason
/// this client does not know, which decodes to [unknown] instead of
/// throwing — otherwise a reason added in a later 1.x would be dropped as a
/// malformed frame and look like a host that never answered.
enum RejectReason {
  badToken('bad_token'),
  full('full'),

  /// The guest's major protocol version is not one the host speaks (§2).
  version('version'),

  /// This device was kicked from the session and the host has not let it
  /// back in (§5.6). Rejoining is the host's call, not a retry's.
  kicked('kicked'),

  /// A reason from a later protocol version. Still a reject, still final.
  unknown('unknown');

  const RejectReason(this.wire);

  /// Wire string for this reason.
  final String wire;

  /// The reason [wire] names, or [RejectReason.unknown] for anything this
  /// version does not know (tolerant decoding, §2).
  static RejectReason fromWire(String wire) =>
      values.firstWhere((r) => r.wire == wire, orElse: () => unknown);
}

/// Error codes carried by the `error` message (PROTOCOL.md §8).
enum ErrorCode {
  badToken('bad_token'),
  versionUnsupported('version_unsupported'),
  sessionFull('session_full'),
  mediaGone('media_gone'),

  /// The requesting peer lacks the capability for that action (§5.6).
  /// Never fatal: the connection stays up. Also refuses a `talk_start`
  /// without `talk` or a bound voice socket (§6.9) and a `report` the host
  /// does not take (§6.10), with the request's nonce.
  notAllowed('not_allowed'),

  /// The peer was removed from the session by the host (§5.6). Always
  /// fatal; the close follows and clients must not auto-rejoin.
  kicked('kicked'),
  internal('internal'),

  /// The host is at a bound it can lift later and refused the request
  /// rather than queue more (§6.6: too many catalog adds pending, or the
  /// queue at its cap). Never fatal; a 1.2 client reads it as a generic
  /// error (§2.1).
  busy('busy'),

  /// A code from a later protocol version. The error's `fatal` flag still
  /// says whether the connection is ending (§8).
  unknown('unknown');

  const ErrorCode(this.wire);

  /// Wire string for this code.
  final String wire;

  /// The code [wire] names, or [ErrorCode.unknown] for anything this version
  /// does not know (tolerant decoding, §2).
  static ErrorCode fromWire(String wire) =>
      values.firstWhere((c) => c.wire == wire, orElse: () => unknown);
}

/// Why a session ended, as carried by `session_ended` (PROTOCOL.md §3.4).
enum SessionEndedReason {
  /// The host deliberately ended the room: "End jam", not a crash.
  hostEnded('host_ended'),

  /// A reason this client does not know. `session_ended` is terminal
  /// whatever the reason, so an unrecognized one decodes here instead of
  /// throwing — a later protocol version may name reasons we predate, and
  /// the guest still must leave rather than sit in reconnect (§2).
  unknown('unknown');

  const SessionEndedReason(this.wire);

  /// Wire string for this reason.
  final String wire;

  /// The reason [wire] names, or [SessionEndedReason.unknown] for anything
  /// this version does not know (forward compatibility, §2).
  static SessionEndedReason fromWire(String wire) =>
      values.firstWhere((r) => r.wire == wire, orElse: () => unknown);
}

/// Kind of a playlist item (PROTOCOL.md §6.1).
enum MediaKind {
  audio('audio'),
  video('video'),
  image('image');

  const MediaKind(this.wire);

  /// Wire string for this kind.
  final String wire;

  /// The kind [wire] names. Throws [FormatException] for a kind this
  /// version does not know — see [tryFromWire] for the tolerant form.
  static MediaKind fromWire(String wire) =>
      tryFromWire(wire) ??
      (throw FormatException('Unknown media kind: "$wire"'));

  /// The kind [wire] names, or null when this version does not know it. A
  /// playlist item of an unknown kind is one this client cannot play, so
  /// decoders drop the item rather than the whole playlist (§6.1).
  static MediaKind? tryFromWire(String wire) {
    for (final kind in values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// A guest's local fetch state for one media item (PROTOCOL.md §6.3).
enum MediaFetchState {
  none('none'),
  fetching('fetching'),
  ready('ready');

  const MediaFetchState(this.wire);

  /// Wire string for this state.
  final String wire;

  /// The state [wire] names. A state this version does not know decodes as
  /// [none]: whatever a later guest means by it, the host cannot count it as
  /// possession, and the readiness gate (§6.3) must not wait on it.
  static MediaFetchState fromWire(String wire) =>
      values.firstWhere((s) => s.wire == wire, orElse: () => none);
}

/// Action a guest asks the host to apply (PROTOCOL.md §5.2).
enum RequestAction {
  play('play'),
  pause('pause'),
  seek('seek'),
  setMedia('set_media'),

  /// Skip to the next queue item (wrapping). Unambiguous under races, unlike
  /// a guest-computed set_media.
  next('next'),

  /// Skip to the previous queue item (wrapping).
  previous('previous'),

  /// Move [RequestMessage.mediaId] to [RequestMessage.toIndex] (§5.6).
  queueMove('queue_move'),

  /// Remove [RequestMessage.mediaId] from the queue (§5.6).
  queueRemove('queue_remove'),

  /// Add the host's catalog entries [RequestMessage.catalogIds] to the queue
  /// (§6.6, protocol 1.3). Needs `add_tracks`, like an upload.
  catalogAdd('catalog_add'),

  /// Write [RequestMessage.text] in the room chat, with
  /// [RequestMessage.nonce] and optionally [RequestMessage.chatKind] (§6.7,
  /// protocol 1.4). Needs `send_messages`; answered by the host's `chat`
  /// broadcast, the sender's copy included.
  chatSend('chat_send'),

  /// Remove the chat message [RequestMessage.chatId] for everyone (§6.7,
  /// protocol 1.4): its author, the host or a co-host.
  chatRemove('chat_remove'),

  /// Take the Talk floor (§6.9, protocol 1.5), with [RequestMessage.nonce].
  /// Needs `talk` and a bound voice socket; granted when the host's `talk`
  /// broadcast lists the requester, refused with `not_allowed` or `busy`
  /// carrying the nonce.
  talkStart('talk_start'),

  /// Let go of the Talk floor (§6.9, protocol 1.5). Carries nothing.
  talkStop('talk_stop'),

  /// Report a message ([RequestMessage.chatId]) or a person
  /// ([RequestMessage.targetPeerId]) to the host (§6.10, protocol 1.5), for
  /// [RequestMessage.reportReason], with [RequestMessage.nonce]. Needs no
  /// capability; answered by `report_received` to the reporter alone.
  report('report');

  const RequestAction(this.wire);

  /// Wire string for this action.
  final String wire;

  /// The action [wire] names. Throws [FormatException] for an action this
  /// version does not know, which makes the codec reject the frame — and a
  /// host ignores a frame it cannot decode, so an unknown action is ignored
  /// (§2.1), exactly as a 1.2 host ignores `catalog_add`.
  static RequestAction fromWire(String wire) => values.firstWhere(
    (a) => a.wire == wire,
    orElse: () => throw FormatException('Unknown request action: "$wire"'),
  );
}

/// Why someone reported a message or a person (PROTOCOL.md §6.10, protocol
/// 1.5). The wire string is the [name].
enum JamReportReason {
  spam,
  abuse,
  other;

  /// The wire string for this reason.
  String get wire => name;

  /// The reason [raw] names; anything else — absent, not a string, or a
  /// reason from a later minor — is [other] (§2.1).
  static JamReportReason fromWire(Object? raw) {
    for (final reason in values) {
      if (reason.name == raw) return reason;
    }
    return other;
  }
}

/// A peer as announced by the host (PROTOCOL.md §3.1/§3.2).
@immutable
class PeerInfo {
  const PeerInfo({
    required this.peerId,
    required this.clientName,
    required this.clientKind,
    this.formerPeerIds = const [],
  });

  /// The most [formerPeerIds] one roster entry carries (§3.2, §9.1).
  static const int maxFormerPeerIds = 8;

  final String peerId;
  final String clientName;

  /// Open-ended on the wire ("flutter", "web", ...); kept as a string.
  final String clientKind;

  /// The peerIds the same device held earlier in this session, oldest first
  /// (§3.2, protocol 1.5): it came back from a fresh join, a supersede or a
  /// kick it was let back in from. Empty for a device on its first peerId,
  /// one that sent no `clientId`, and any host before 1.5. Omitted from the
  /// wire when empty.
  final List<String> formerPeerIds;

  Map<String, Object?> toJson() => {
    'peerId': peerId,
    'clientName': clientName,
    'clientKind': clientKind,
    if (formerPeerIds.isNotEmpty) 'formerPeerIds': formerPeerIds,
  };

  /// Decodes one roster entry. Throws without a string `peerId`. Of
  /// `formerPeerIds` only non-empty strings are kept — not the entry's own
  /// peerId, not the host's reserved id, no repeats — and of those the
  /// [maxFormerPeerIds] newest (the list's last); anything else about it
  /// reads as none.
  factory PeerInfo.fromJson(Map<String, Object?> json) {
    final peerId = json['peerId'] as String;
    return PeerInfo(
      peerId: peerId,
      clientName: (json['clientName'] as String?) ?? '',
      clientKind: (json['clientKind'] as String?) ?? '',
      formerPeerIds: _formerPeerIds(json['formerPeerIds'], peerId),
    );
  }

  static List<String> _formerPeerIds(Object? raw, String peerId) {
    if (raw is! List) return const [];
    final seen = <String>{};
    final ids = [
      for (final id in raw)
        if (id is String &&
            id.isNotEmpty &&
            id != peerId &&
            id != JamPermissions.hostPeerId &&
            seen.add(id))
          id,
    ];
    if (ids.isEmpty) return const [];
    final start = ids.length > maxFormerPeerIds
        ? ids.length - maxFormerPeerIds
        : 0;
    return List.unmodifiable(ids.sublist(start));
  }

  /// [PeerInfo.fromJson], or null for an entry that does not fit the schema
  /// — so one bad roster entry costs that entry, not the whole `welcome`.
  static PeerInfo? tryFromJson(Map<String, Object?> json) {
    try {
      return PeerInfo.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PeerInfo &&
      other.peerId == peerId &&
      other.clientName == clientName &&
      other.clientKind == clientKind &&
      _listEquals(other.formerPeerIds, formerPeerIds);

  @override
  int get hashCode => Object.hash(
    peerId,
    clientName,
    clientKind,
    Object.hashAll(formerPeerIds),
  );

  @override
  String toString() =>
      'PeerInfo($peerId, $clientName, $clientKind'
      '${formerPeerIds.isEmpty ? '' : ', was $formerPeerIds'})';
}

/// Container extensions stripped from a filename when it stands in for a
/// missing tag title ([MediaItem.displayTitle]).
///
/// A whitelist, not "everything after the last dot": a track legitimately
/// called `Vol. 2` or `Ep. 04` must keep its number, and only a known media
/// suffix is noise worth hiding.
const Set<String> _strippableMediaExtensions = {
  'aac',
  'aif',
  'aiff',
  'alac',
  'caf',
  'flac',
  'm4a',
  'm4b',
  'mp3',
  'mp4',
  'oga',
  'ogg',
  'opus',
  'wav',
  'wma',
};

/// [name] without a trailing known media extension ("track1.m4a" →
/// "track1"): the title a file stands in for when it carries none. Only the
/// extensions in a fixed whitelist are taken off — `Vol. 2` keeps its
/// number — and a name that is all extension (`.mp3`) is returned whole.
String stripMediaExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return name;
  final extension = name.substring(dot + 1).toLowerCase();
  if (!_strippableMediaExtensions.contains(extension)) return name;
  return name.substring(0, dot);
}

/// One playlist entry (PROTOCOL.md §6.1).
@immutable
class MediaItem {
  const MediaItem({
    required this.mediaId,
    required this.kind,
    required this.name,
    required this.mime,
    required this.sizeBytes,
    this.durationUs,
    required this.sha256,
    this.title,
    this.artist,
    this.album,
    this.artworkId,
    this.addedBy,
    this.catalogId,
  });

  final String mediaId;
  final MediaKind kind;
  final String name;
  final String mime;
  final int sizeBytes;

  /// Null for items without an intrinsic duration (e.g. images).
  final int? durationUs;

  /// Lowercase hex digest of the file, for caching and verification.
  final String sha256;

  /// Tag metadata (§6.1), extracted by the host; null when the file carried
  /// no usable tags. [name] (the display filename) is the fallback.
  final String? title;
  final String? artist;
  final String? album;

  /// Content-derived id of the item's embedded artwork (`a_` + first 12 hex
  /// chars of the artwork bytes' sha256), fetchable via
  /// `GET /artwork/{artworkId}` (§6.5). Null when the item has none. Items
  /// sharing artwork bytes (an album) share one artworkId.
  final String? artworkId;

  /// Who contributed the item (§5.6 attribution): a peerId, the reserved
  /// [JamPermissions.hostPeerId], or null for legacy items.
  final String? addedBy;

  /// The host catalog entry (§6.6, protocol 1.3) this item was added from,
  /// so a client can mark that catalog row as queued. Set by the host when
  /// a catalog add lands (a guest's `catalog_add` or the host's own);
  /// null for uploads, the host's own files, and hosts older than 1.3.
  final String? catalogId;

  /// The best display title: [title] when tagged, else the filename with its
  /// media extension stripped ("track1.m4a" reads as "track1"). The untouched
  /// filename stays available as [name] for anything that needs the real file
  /// — cache keys, downloads, diagnostics.
  ///
  /// A name that is all extension (`.mp3`) or carries an unrecognized suffix
  /// is returned whole; there is nothing better to show.
  String get displayTitle {
    final tagged = title;
    if (tagged != null && tagged.isNotEmpty) return tagged;
    return stripMediaExtension(name);
  }

  Map<String, Object?> toJson() => {
    'mediaId': mediaId,
    'kind': kind.wire,
    'name': name,
    'mime': mime,
    'sizeBytes': sizeBytes,
    'durationUs': durationUs,
    'sha256': sha256,
    if (title != null) 'title': title,
    if (artist != null) 'artist': artist,
    if (album != null) 'album': album,
    if (artworkId != null) 'artworkId': artworkId,
    if (addedBy != null) 'addedBy': addedBy,
    if (catalogId != null) 'catalogId': catalogId,
  };

  /// Decodes one §6.1 item. Throws for an unknown `kind` or a field of the
  /// wrong type; playlist decoders use [tryFromJson] instead.
  ///
  /// A non-positive `durationUs` decodes as null (unknown): no real item
  /// lasts zero or negative time, and passing one on would make every
  /// position "past the end" (§5.5). An optional `catalogId` (1.3) that is
  /// not a non-empty string decodes as absent rather than failing the item.
  factory MediaItem.fromJson(Map<String, Object?> json) {
    final durationUs = json['durationUs'] as int?;
    final catalogId = json['catalogId'];
    return MediaItem(
      mediaId: json['mediaId'] as String,
      kind: MediaKind.fromWire(json['kind'] as String),
      name: (json['name'] as String?) ?? '',
      mime: (json['mime'] as String?) ?? '',
      sizeBytes: (json['sizeBytes'] as int?) ?? 0,
      durationUs: durationUs != null && durationUs > 0 ? durationUs : null,
      sha256: (json['sha256'] as String?) ?? '',
      title: json['title'] as String?,
      artist: json['artist'] as String?,
      album: json['album'] as String?,
      artworkId: json['artworkId'] as String?,
      addedBy: json['addedBy'] as String?,
      catalogId: catalogId is String && catalogId.isNotEmpty ? catalogId : null,
    );
  }

  /// [MediaItem.fromJson], or null for an item this client cannot use: a
  /// `kind` from a later protocol version, or an entry that does not fit the
  /// schema. Playlists drop such items and keep the rest (§2, §6.1) — one
  /// video item must never cost an audio-only guest the whole queue.
  static MediaItem? tryFromJson(Map<String, Object?> json) {
    final kind = json['kind'];
    if (kind is! String || MediaKind.tryFromWire(kind) == null) return null;
    try {
      return MediaItem.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is MediaItem &&
      other.mediaId == mediaId &&
      other.kind == kind &&
      other.name == name &&
      other.mime == mime &&
      other.sizeBytes == sizeBytes &&
      other.durationUs == durationUs &&
      other.sha256 == sha256 &&
      other.title == title &&
      other.artist == artist &&
      other.album == album &&
      other.artworkId == artworkId &&
      other.addedBy == addedBy &&
      other.catalogId == catalogId;

  @override
  int get hashCode => Object.hash(
    mediaId,
    kind,
    name,
    mime,
    sizeBytes,
    durationUs,
    sha256,
    title,
    artist,
    album,
    artworkId,
    addedBy,
    catalogId,
  );
}

/// What a host's catalog is, as the control plane announces it (§6.6):
/// `welcome.catalog` and the `catalog` broadcast.
///
/// A summary is a notification, never the list: guests fetch the entries
/// over the media plane (`GET /catalog`) when [rev] changes. [count] 0 means
/// the host offers nothing to browse.
@immutable
class CatalogSummary {
  const CatalogSummary({required this.rev, required this.count});

  /// Increments on every change to the catalog: its contents, or the host
  /// turning it on or off.
  final int rev;

  /// How many entries the catalog holds; 0 when the host offers none.
  final int count;

  /// Whether there is anything to browse.
  bool get isOffered => count > 0;

  Map<String, Object?> toJson() => {'rev': rev, 'count': count};

  /// Decodes `{rev, count}`; throws when `rev` is missing or not an int. A
  /// missing or negative `count` reads as 0.
  factory CatalogSummary.fromJson(Map<String, Object?> json) {
    final count = json['count'];
    return CatalogSummary(
      rev: json['rev'] as int,
      count: count is int && count > 0 ? count : 0,
    );
  }

  /// [CatalogSummary.fromJson], or null for a value that does not fit.
  static CatalogSummary? tryFromJson(Map<String, Object?> json) {
    try {
      return CatalogSummary.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CatalogSummary && other.rev == rev && other.count == count;

  @override
  int get hashCode => Object.hash(rev, count);

  @override
  String toString() => 'CatalogSummary(rev: $rev, count: $count)';
}

/// One song a host offers in its catalog (§6.6). NOT a playlist item: it
/// has no `mediaId` and no `sha256`, and its bytes are not servable. It
/// becomes a §6.1 [MediaItem] only once someone adds it
/// ([RequestAction.catalogAdd]).
@immutable
class CatalogEntry {
  const CatalogEntry({
    required this.catalogId,
    required this.title,
    this.artist,
    this.album,
    this.durationUs,
    this.sizeBytes,
    this.hasArtwork,
  });

  /// Opaque and host-local, stable for the session and never reused for a
  /// different song within it (reference host on Android: `c_<MediaStore
  /// id>`). Not content-derived.
  final String catalogId;

  /// Display title (the host's library title, which is usually the tag).
  final String title;
  final String? artist;
  final String? album;

  /// The library's duration in µs; null when unknown.
  final int? durationUs;

  /// File size in bytes; null when unknown.
  final int? sizeBytes;

  /// Whether the song has an embedded cover the host can serve from
  /// `GET /catalog/{catalogId}/artwork`: `false` means none (do not ask),
  /// null means the host does not know until someone asks.
  final bool? hasArtwork;

  Map<String, Object?> toJson() => {
    'catalogId': catalogId,
    'title': title,
    'artist': ?artist,
    'album': ?album,
    'durationUs': ?durationUs,
    'sizeBytes': ?sizeBytes,
    'hasArtwork': ?hasArtwork,
  };

  /// Decodes one entry. Throws when `catalogId` or `title` is missing or of
  /// the wrong type, or `catalogId` is empty; listing decoders use
  /// [tryFromJson]. A non-positive `durationUs` and a negative `sizeBytes`
  /// read as unknown, and an optional field of the wrong type as absent.
  factory CatalogEntry.fromJson(Map<String, Object?> json) {
    final catalogId = json['catalogId'] as String;
    if (catalogId.isEmpty) {
      throw const FormatException('empty catalogId');
    }
    final artist = json['artist'];
    final album = json['album'];
    final durationUs = json['durationUs'];
    final sizeBytes = json['sizeBytes'];
    final hasArtwork = json['hasArtwork'];
    return CatalogEntry(
      catalogId: catalogId,
      title: json['title'] as String,
      artist: artist is String ? artist : null,
      album: album is String ? album : null,
      durationUs: durationUs is int && durationUs > 0 ? durationUs : null,
      sizeBytes: sizeBytes is int && sizeBytes >= 0 ? sizeBytes : null,
      hasArtwork: hasArtwork is bool ? hasArtwork : null,
    );
  }

  /// [CatalogEntry.fromJson], or null for an entry that does not fit the
  /// schema: a listing drops it and keeps the rest (§2.1).
  static CatalogEntry? tryFromJson(Map<String, Object?> json) {
    try {
      return CatalogEntry.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CatalogEntry &&
      other.catalogId == catalogId &&
      other.title == title &&
      other.artist == artist &&
      other.album == album &&
      other.durationUs == durationUs &&
      other.sizeBytes == sizeBytes &&
      other.hasArtwork == hasArtwork;

  @override
  int get hashCode => Object.hash(
    catalogId,
    title,
    artist,
    album,
    durationUs,
    sizeBytes,
    hasArtwork,
  );

  @override
  String toString() => 'CatalogEntry($catalogId, $title)';
}

/// The body of `GET /catalog` (§6.6): the catalog's [rev] and its
/// [items]. Media plane, not a control message.
@immutable
class CatalogListing {
  const CatalogListing({required this.rev, this.items = const []});

  final int rev;
  final List<CatalogEntry> items;

  Map<String, Object?> toJson() => {
    'rev': rev,
    'items': [for (final e in items) e.toJson()],
  };

  /// Decodes a listing; entries that do not fit are dropped (§2.1). Throws
  /// when `rev` is missing or not an int.
  factory CatalogListing.fromJson(Map<String, Object?> json) => CatalogListing(
    rev: json['rev'] as int,
    items: List.unmodifiable(
      _tolerantList(json['items'], CatalogEntry.tryFromJson),
    ),
  );

  /// [CatalogListing.fromJson], or null for a body that does not fit.
  static CatalogListing? tryFromJson(Object? json) {
    if (json is! Map) return null;
    try {
      return CatalogListing.fromJson(json.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }
}

/// An attachment as the host stored it (PROTOCOL.md §6.8, protocol 1.5):
/// the `media` object of a voice message, and the body of a `POST
/// /chat/media` answer. Every field is the host's own derivation, never a
/// sender's claim.
@immutable
class ChatAttachment {
  const ChatAttachment({
    required this.id,
    required this.mime,
    required this.sizeBytes,
    required this.durationUs,
  });

  /// The one attachment type of protocol 1.5: a voice recording, AAC in an
  /// MP4 container (§6.8).
  static const String voiceMime = 'audio/mp4';

  static final RegExp _id = RegExp(r'^cm_[0-9a-f]{12}$');

  /// `cm_` and the first 12 hex characters (lowercase) of the sha256 of the
  /// bytes: content-derived, so a re-upload of the same bytes is the same
  /// attachment.
  final String id;

  /// The MIME type the attachment was uploaded as ([voiceMime] in 1.5). A
  /// client that cannot play it shows the message's text (§2.1).
  final String mime;

  /// The attachment's length in bytes.
  final int sizeBytes;

  /// The recording's duration in µs, read by the host from the container.
  final int durationUs;

  /// Whether [id] has the §6.8 shape: `cm_` and 12 lowercase hex characters.
  static bool isValidId(String id) => _id.hasMatch(id);

  /// The id of the bytes whose sha256, as lowercase hex, is [sha256Hex]:
  /// `cm_` and its first 12 characters. Throws [ArgumentError] for a digest
  /// shorter than that or not lowercase hex.
  static String idFromSha256Hex(String sha256Hex) {
    final id = sha256Hex.length >= 12 ? 'cm_${sha256Hex.substring(0, 12)}' : '';
    if (!isValidId(id)) {
      throw ArgumentError.value(sha256Hex, 'sha256Hex', 'not lowercase hex');
    }
    return id;
  }

  /// Decodes a `media` object; null when anything about it does not fit
  /// §6.8: not an object, an [id] that is not [isValidId], a [mime] that is
  /// not a non-empty string, a [sizeBytes] or [durationUs] that is not a
  /// positive integer. Unknown fields are ignored. Never throws.
  static ChatAttachment? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final mime = json['mime'];
    final sizeBytes = json['sizeBytes'];
    final durationUs = json['durationUs'];
    if (id is! String || !isValidId(id)) return null;
    if (mime is! String || mime.isEmpty) return null;
    if (sizeBytes is! int || sizeBytes <= 0) return null;
    if (durationUs is! int || durationUs <= 0) return null;
    return ChatAttachment(
      id: id,
      mime: mime,
      sizeBytes: sizeBytes,
      durationUs: durationUs,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'mime': mime,
    'sizeBytes': sizeBytes,
    'durationUs': durationUs,
  };

  @override
  bool operator ==(Object other) =>
      other is ChatAttachment &&
      other.id == id &&
      other.mime == mime &&
      other.sizeBytes == sizeBytes &&
      other.durationUs == durationUs;

  @override
  int get hashCode => Object.hash(id, mime, sizeBytes, durationUs);

  @override
  String toString() =>
      'ChatAttachment($id, $mime, $sizeBytes B, ${durationUs}us)';
}

/// One room chat message (PROTOCOL.md §6.7, protocol 1.4): the payload of a
/// `chat` broadcast and an entry of `welcome.chat.messages`.
@immutable
class ChatMessage {
  const ChatMessage({
    required this.id,
    this.kind = textKind,
    required this.from,
    this.name = '',
    this.atMs,
    this.text,
    this.nonce,
    this.media,
  });

  /// The kind of protocol 1.4.
  static const String textKind = 'text';

  /// A voice message (§6.8, protocol 1.5): [media] is its recording, [text]
  /// the host's fallback ([ChatText.voiceFallback]).
  static const String voiceKind = 'voice';

  /// Assigned by the host: 1 for the session's first message, one more for
  /// each after it, never reused. The conversation's order is id order.
  final int id;

  /// [textKind], [voiceKind], or a kind from a later minor this client may
  /// not know — kept and shown as a placeholder ([text] as its fallback),
  /// never dropped (§2.1).
  final String kind;

  /// The sender's peerId, or [JamPermissions.hostPeerId]. Set by the host
  /// from the connection, never from the request.
  final String from;

  /// The sender's display name when it wrote (a snapshot; `""` when it
  /// shared none).
  final String name;

  /// The host's wall clock when it posted the message, Unix epoch ms (UTC).
  /// Display only — order is [id]'s. Null when the host sent none.
  final int? atMs;

  /// The text as the host normalized it ([ChatText.normalize]); for a kind
  /// this client does not know, its optional fallback.
  final String? text;

  /// The sender's nonce, echoed when its send carried a valid one.
  final String? nonce;

  /// The attachment (§6.8, protocol 1.5): a voice message's recording. Null
  /// for a text message, and for a message whose `media` did not fit
  /// ([ChatAttachment.tryParse]) — such a message is kept and shown as its
  /// [text], never played.
  final ChatAttachment? media;

  bool get isText => kind == textKind;

  /// Whether this is a voice message (§6.8). It may still carry no [media]
  /// (one that did not parse).
  bool get isVoice => kind == voiceKind;

  /// This message attributed to [from] (§6.7 `chat_recredit`), nothing
  /// else changed.
  ChatMessage copyWith({String? from}) => ChatMessage(
    id: id,
    kind: kind,
    from: from ?? this.from,
    name: name,
    atMs: atMs,
    text: text,
    nonce: nonce,
    media: media,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'from': from,
    'name': name,
    'at': ?atMs,
    'text': ?text,
    'nonce': ?nonce,
    'media': ?media?.toJson(),
  };

  /// Decodes one §6.7 message. Throws for one that does not fit: no
  /// positive integer `id`, no string `from`, a `"text"` without a string
  /// `text`. An absent `kind` reads as `"text"`; a missing or mistyped
  /// `name` as `""`, `at` as unknown, a `nonce` that is not
  /// [ChatText.isValidNonce] as none; unknown fields are ignored. A message
  /// of any kind but `"text"` keeps its `media` when that fits
  /// ([ChatAttachment.tryParse]) and is kept without it when it does not
  /// (§6.8); a `"text"` message never carries one.
  factory ChatMessage.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final from = json['from'];
    final rawKind = json['kind'];
    final text = json['text'];
    final name = json['name'];
    final at = json['at'];
    final nonce = json['nonce'];
    if (id is! int || id <= 0) {
      throw const FormatException('chat message without a positive id');
    }
    if (from is! String) {
      throw const FormatException('chat message without a from');
    }
    final kind = rawKind is String ? rawKind : textKind;
    if (kind == textKind && text is! String) {
      throw const FormatException('text chat message without text');
    }
    return ChatMessage(
      id: id,
      kind: kind,
      from: from,
      name: name is String ? name : '',
      atMs: at is int ? at : null,
      text: text is String ? text : null,
      nonce: nonce is String && ChatText.isValidNonce(nonce) ? nonce : null,
      media: kind == textKind ? null : ChatAttachment.tryParse(json['media']),
    );
  }

  /// [ChatMessage.fromJson], or null for a message that does not fit: a
  /// backlog drops it and keeps the rest (§6.7).
  static ChatMessage? tryFromJson(Map<String, Object?> json) {
    try {
      return ChatMessage.fromJson(json);
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is ChatMessage &&
      other.id == id &&
      other.kind == kind &&
      other.from == from &&
      other.name == name &&
      other.atMs == atMs &&
      other.text == text &&
      other.nonce == nonce &&
      other.media == media;

  @override
  int get hashCode =>
      Object.hash(id, kind, from, name, atMs, text, nonce, media);

  @override
  String toString() => 'ChatMessage(#$id $kind from $from)';
}

/// `welcome.chat` (PROTOCOL.md §6.7, protocol 1.4): that the host speaks
/// chat, the kinds it accepts, and its backlog. A 1.5 host that accepts
/// voice messages lists [ChatMessage.voiceKind] in [kinds] (§6.8).
@immutable
class ChatBacklog {
  const ChatBacklog({
    this.kinds = const {ChatMessage.textKind},
    this.messages = const [],
  });

  /// The message kinds the host accepts in a `chat_send`.
  final Set<String> kinds;

  /// The host's backlog, oldest first (id order). Empty means the host
  /// holds no message at all: it never lets the newest go.
  final List<ChatMessage> messages;

  Map<String, Object?> toJson() => {
    'kinds': [...kinds],
    'messages': [for (final m in messages) m.toJson()],
  };

  /// Decodes `welcome.chat`. Never throws: absent `kinds` reads as
  /// `["text"]`, non-string entries are skipped, and messages that do not
  /// fit are dropped (§6.7). A string kind this client does not know is
  /// kept in [kinds] — it is the host's to accept, not ours to send.
  factory ChatBacklog.fromJson(Map<String, Object?> json) {
    final rawKinds = json['kinds'];
    return ChatBacklog(
      kinds: rawKinds is List
          ? Set.unmodifiable(rawKinds.whereType<String>())
          : const {ChatMessage.textKind},
      messages: List.unmodifiable(
        _tolerantList(json['messages'], ChatMessage.tryFromJson),
      ),
    );
  }
}

/// One Talk stream (PROTOCOL.md §6.9, protocol 1.5): who holds the floor
/// under which stream id. An entry of `welcome.talk.talkers`, of the `talk`
/// broadcast and of `voice_ready`, and the payload of `voice_stream`.
@immutable
class Talker {
  const Talker({required this.peerId, required this.streamId});

  /// The talker's peerId, or [JamPermissions.hostPeerId].
  final String peerId;

  /// The stream's id: a positive u32 the host assigned at the grant, one
  /// more than the last, never reused within the session. Talk frames
  /// carry it ([TalkFrame.streamId]).
  final int streamId;

  /// The largest stream id a Talk frame can carry (u32).
  static const int maxStreamId = 0xFFFFFFFF;

  Map<String, Object?> toJson() => {'peerId': peerId, 'streamId': streamId};

  /// Decodes `{peerId, streamId}`; null when `peerId` is not a non-empty
  /// string or `streamId` not an integer in 1…[maxStreamId]. Never throws.
  static Talker? tryFromJson(Map<String, Object?> json) {
    final peerId = json['peerId'];
    final streamId = json['streamId'];
    if (peerId is! String || peerId.isEmpty) return null;
    if (streamId is! int || streamId < 1 || streamId > maxStreamId) {
      return null;
    }
    return Talker(peerId: peerId, streamId: streamId);
  }

  @override
  bool operator ==(Object other) =>
      other is Talker && other.peerId == peerId && other.streamId == streamId;

  @override
  int get hashCode => Object.hash(peerId, streamId);

  @override
  String toString() => 'Talker($peerId, #$streamId)';
}

/// `welcome.talk` (PROTOCOL.md §6.9, protocol 1.5): that the host offers
/// Talk, the frames it relays, the playout delay, the floor's bounds and
/// who holds the floor now.
@immutable
class TalkInfo {
  const TalkInfo({
    this.codecs = const [TalkCodec.imaAdpcm],
    this.sampleRate = defaultSampleRate,
    this.frameSamples = defaultFrameSamples,
    this.delayMs = defaultDelayMs,
    this.maxTalkers = defaultMaxTalkers,
    this.maxHoldMs = defaultMaxHoldMs,
    this.talkers = const [],
  });

  /// The shape of every 1.5 frame: 16 kHz mono, 640 samples (40 ms).
  static const int defaultSampleRate = 16000;
  static const int defaultFrameSamples = 640;

  /// The playout delay a client uses when the host's is absent or outside
  /// [minDelayMs]…[maxDelayMs] (§6.9).
  static const int defaultDelayMs = 400;
  static const int minDelayMs = 100;
  static const int maxDelayMs = 2000;

  static const int defaultMaxTalkers = 2;
  static const int defaultMaxHoldMs = 60000;

  /// The frame codecs the host relays ([TalkCodec] ids).
  final List<int> codecs;

  /// The sample rate (Hz) and samples per frame every frame has; a talker
  /// sends nothing else.
  final int sampleRate;
  final int frameSamples;

  /// The playout delay every receiver applies: a frame plays at its
  /// `captureTimeUs` plus this, on the session clock.
  final int delayMs;

  /// The floor's bounds, for display (the host enforces them).
  final int maxTalkers;
  final int maxHoldMs;

  /// Who holds the floor now, in grant order.
  final List<Talker> talkers;

  /// This, with the floor [talkers] (a `talk` broadcast).
  TalkInfo copyWith({List<Talker>? talkers}) => TalkInfo(
    codecs: codecs,
    sampleRate: sampleRate,
    frameSamples: frameSamples,
    delayMs: delayMs,
    maxTalkers: maxTalkers,
    maxHoldMs: maxHoldMs,
    talkers: talkers ?? this.talkers,
  );

  Map<String, Object?> toJson() => {
    'codecs': codecs,
    'sampleRate': sampleRate,
    'frameSamples': frameSamples,
    'delayMs': delayMs,
    'maxTalkers': maxTalkers,
    'maxHoldMs': maxHoldMs,
    'talkers': [for (final t in talkers) t.toJson()],
  };

  /// Decodes `welcome.talk`. Never throws: a field that is absent or does
  /// not fit takes its default — `delayMs` outside 100–2,000 included
  /// (§6.9) —, `codecs` keeps the integers 1–255 of its list (absent or not
  /// a list: `[1]`), and talkers that do not fit are dropped.
  factory TalkInfo.fromJson(Map<String, Object?> json) {
    final rawCodecs = json['codecs'];
    final delayMs = json['delayMs'];
    return TalkInfo(
      codecs: rawCodecs is List
          ? List.unmodifiable(
              rawCodecs.whereType<int>().where((c) => c >= 1 && c <= 255),
            )
          : const [TalkCodec.imaAdpcm],
      sampleRate: _intIn(json['sampleRate'], 1, 0xFFFF) ?? defaultSampleRate,
      frameSamples:
          _intIn(json['frameSamples'], 1, 0xFFFF) ?? defaultFrameSamples,
      delayMs: delayMs is int && delayMs >= minDelayMs && delayMs <= maxDelayMs
          ? delayMs
          : defaultDelayMs,
      maxTalkers: _intIn(json['maxTalkers'], 1, 0xFFFF) ?? defaultMaxTalkers,
      maxHoldMs: _intIn(json['maxHoldMs'], 1, 0x7FFFFFFF) ?? defaultMaxHoldMs,
      talkers: List.unmodifiable(
        _tolerantList(json['talkers'], Talker.tryFromJson),
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is TalkInfo &&
      _listEquals(other.codecs, codecs) &&
      other.sampleRate == sampleRate &&
      other.frameSamples == frameSamples &&
      other.delayMs == delayMs &&
      other.maxTalkers == maxTalkers &&
      other.maxHoldMs == maxHoldMs &&
      _listEquals(other.talkers, talkers);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(codecs),
    sampleRate,
    frameSamples,
    delayMs,
    maxTalkers,
    maxHoldMs,
    Object.hashAll(talkers),
  );

  @override
  String toString() =>
      'TalkInfo(codecs: $codecs, ${sampleRate}Hz × $frameSamples, '
      'delay ${delayMs}ms, talkers: $talkers)';
}

// ---------------------------------------------------------------------------
// Message hierarchy
// ---------------------------------------------------------------------------

/// Base class for every control-plane message (PROTOCOL.md §2).
///
/// The envelope fields (`v`, `seq`) live in the codec; a [Message] is the
/// `type` + `payload` pair.
@immutable
sealed class Message {
  const Message();

  /// The wire `type` string (snake_case, per PROTOCOL.md).
  String get type;

  /// Serializes this message's `payload` object.
  Map<String, Object?> payloadToJson();
}

/// G→H join handshake (PROTOCOL.md §3.1).
class HelloMessage extends Message {
  const HelloMessage({
    required this.token,
    required this.clientName,
    required this.clientKind,
    this.caps = const [],
    this.encodings = const ['json'],
    this.resumePeerId,
    this.clientId,
  });

  static const wireType = 'hello';

  final String token;
  final String clientName;
  final String clientKind;

  /// Peer id to resume within the host's reconnect grace window (§3.3).
  /// Omitted from the wire when null (fresh join).
  final String? resumePeerId;

  /// Stable per-device id (optional): one device is one peer slot, so
  /// a host replaces any peer already joined under this id instead of
  /// leaving a ghost of it in the roster (§3.3). Omitted when null — a
  /// client without one can never resume or keep a role across rejoins.
  final String? clientId;

  /// Capabilities, e.g. "audio", "video".
  final List<String> caps;

  /// Reserved for future binary encoding negotiation.
  final List<String> encodings;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'token': token,
    'clientName': clientName,
    'clientKind': clientKind,
    'caps': caps,
    'encodings': encodings,
    if (resumePeerId != null) 'resumePeerId': resumePeerId,
    if (clientId != null) 'clientId': clientId,
  };

  factory HelloMessage.fromPayload(Map<String, Object?> json) => HelloMessage(
    token: json['token'] as String,
    clientName: (json['clientName'] as String?) ?? '',
    clientKind: (json['clientKind'] as String?) ?? '',
    caps: _stringList(json['caps']),
    encodings: _stringList(json['encodings'], fallback: const ['json']),
    resumePeerId: json['resumePeerId'] as String?,
    clientId: json['clientId'] as String?,
  );
}

/// H→G successful join response (PROTOCOL.md §3.1).
class WelcomeMessage extends Message {
  const WelcomeMessage({
    required this.sessionId,
    required this.sessionName,
    required this.selfPeerId,
    this.peers = const [],
    required this.snapshot,
    this.playlist = const [],
    this.permissions,
    this.host,
    this.uploadKey,
    this.hostAway = false,
    this.catalog,
    this.chat,
    this.talk,
    this.reports = false,
    this.voiceKey,
  });

  static const wireType = 'welcome';

  final String sessionId;
  final String sessionName;

  /// The joining guest's own peer id (wire shape: `you: {peerId}`).
  final String selfPeerId;

  /// This peer's upload credential (wire: `you.uploadKey`, §6.4): an opaque
  /// secret issued per join, presented as `X-LocalJam-Upload-Key` on
  /// `POST /media`. It is how the host knows WHICH peer is uploading — the
  /// session token only proves someone is in the room. Null from a host that
  /// accepts no uploads from this peer.
  final String? uploadKey;

  /// This peer's voice-socket credential (wire: `you.voiceKey`, §6.9,
  /// protocol 1.5): opaque, issued per join, presented in `voice_hello` on
  /// `/voice`. Comes with [talk]; null from a host that offers no Talk.
  final String? voiceKey;

  /// Whether the host had announced it is away (§3.5) when this guest
  /// joined. Omitted from the wire when false.
  final bool hostAway;

  final List<PeerInfo> peers;

  /// Full current playback state, so late join is just convergence.
  final PlaybackSnapshot snapshot;

  final List<MediaItem> playlist;

  /// The room permission document (§5.6). Null only from a host that omits it;
  /// clients then assume listen-only until a broadcast arrives.
  final JamPermissions? permissions;

  /// The host itself as a person (optional): peerId is the reserved
  /// [JamPermissions.hostPeerId] and `clientName` its display identity
  /// ("Silky Puffin"), so guests can name the host in a roster and in
  /// "added by" bylines instead of calling everyone's host "Host". NOT a
  /// member of [peers] — the host is not a joined peer (§5.6). Null from a
  /// host that does not send one; clients fall back to the role word.
  final PeerInfo? host;

  /// The host's catalog as it stands (§6.6, protocol 1.3), or null when the
  /// host offers none (the field is absent). Omitted from the wire when null.
  final CatalogSummary? catalog;

  /// The room chat (§6.7, protocol 1.4): the kinds the host accepts and its
  /// backlog. Null means the host has no chat — every host before 1.4 —
  /// and the guest then shows none and sends none. A 1.4 host always sends
  /// it. Omitted from the wire when null.
  final ChatBacklog? chat;

  /// How the host offers Talk (§6.9, protocol 1.5), or null when it offers
  /// none (the field is absent; every host before 1.5). Omitted from the
  /// wire when null.
  final TalkInfo? talk;

  /// Whether the host takes `report` requests (§6.10, protocol 1.5).
  /// Written only when true; anything but `true` reads as false.
  final bool reports;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'sessionId': sessionId,
    'sessionName': sessionName,
    'you': {
      'peerId': selfPeerId,
      'uploadKey': ?uploadKey,
      'voiceKey': ?voiceKey,
    },
    'peers': [for (final p in peers) p.toJson()],
    'snapshot': snapshot.toJson(),
    'playlist': [for (final i in playlist) i.toJson()],
    if (permissions != null) 'permissions': permissions!.toJson(),
    if (host != null) 'host': host!.toJson(),
    if (hostAway) 'hostAway': true,
    if (catalog != null) 'catalog': catalog!.toJson(),
    if (chat != null) 'chat': chat!.toJson(),
    if (talk != null) 'talk': talk!.toJson(),
    if (reports) 'reports': true,
  };

  /// The 1.5 fields decode tolerantly: a `talk` that is not an object reads
  /// as no Talk, a `voiceKey` that is not a non-empty string as none, and
  /// `reports` as true only when it is `true`.
  factory WelcomeMessage.fromPayload(Map<String, Object?> json) {
    final you = json['you'] as Map<String, Object?>? ?? const {};
    final rawPermissions = json['permissions'];
    final rawHost = json['host'];
    final rawCatalog = json['catalog'];
    final rawChat = json['chat'];
    final rawTalk = json['talk'];
    final uploadKey = you['uploadKey'];
    final voiceKey = you['voiceKey'];
    return WelcomeMessage(
      sessionId: json['sessionId'] as String,
      sessionName: (json['sessionName'] as String?) ?? '',
      selfPeerId: you['peerId'] as String,
      peers: _tolerantList(json['peers'], PeerInfo.tryFromJson),
      snapshot: PlaybackSnapshot.fromJson(
        json['snapshot'] as Map<String, Object?>,
      ),
      playlist: _tolerantList(json['playlist'], MediaItem.tryFromJson),
      permissions: rawPermissions is Map
          ? JamPermissions.fromJson(rawPermissions.cast<String, Object?>())
          : null,
      host: rawHost is Map
          ? PeerInfo.tryFromJson(rawHost.cast<String, Object?>())
          : null,
      uploadKey: uploadKey is String && uploadKey.isNotEmpty ? uploadKey : null,
      hostAway: json['hostAway'] == true,
      catalog: rawCatalog is Map
          ? CatalogSummary.tryFromJson(rawCatalog.cast<String, Object?>())
          : null,
      chat: rawChat is Map
          ? ChatBacklog.fromJson(rawChat.cast<String, Object?>())
          : null,
      talk: rawTalk is Map
          ? TalkInfo.fromJson(rawTalk.cast<String, Object?>())
          : null,
      reports: json['reports'] == true,
      voiceKey: voiceKey is String && voiceKey.isNotEmpty ? voiceKey : null,
    );
  }
}

/// H→G join rejection (PROTOCOL.md §3.1). Terminal for the join it answers.
class RejectMessage extends Message {
  const RejectMessage({required this.reason, this.versions = const []});

  static const wireType = 'reject';

  final RejectReason reason;

  /// For [RejectReason.version]: the major protocol versions the host does
  /// speak (§2), so a guest can tell "update this app" from "the host's app
  /// is the old one". Omitted from the wire when empty.
  final List<int> versions;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'reason': reason.wire,
    if (versions.isNotEmpty) 'versions': versions,
  };

  factory RejectMessage.fromPayload(Map<String, Object?> json) {
    final rawVersions = json['versions'];
    return RejectMessage(
      // An absent reason is still a reject (§3.1): a guest that cannot say
      // why it was refused must still stop asking.
      reason: RejectReason.fromWire(
        (json['reason'] as String?) ?? RejectReason.unknown.wire,
      ),
      versions: rawVersions is List
          ? List.unmodifiable(rawVersions.whereType<int>())
          : const [],
    );
  }
}

/// H→* presence: a peer joined (PROTOCOL.md §3.2).
class PeerJoinedMessage extends Message {
  const PeerJoinedMessage({required this.peer});

  static const wireType = 'peer_joined';

  final PeerInfo peer;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'peer': peer.toJson()};

  factory PeerJoinedMessage.fromPayload(Map<String, Object?> json) =>
      PeerJoinedMessage(
        peer: PeerInfo.fromJson(json['peer'] as Map<String, Object?>),
      );
}

/// H→* presence: a peer left (PROTOCOL.md §3.2).
class PeerLeftMessage extends Message {
  const PeerLeftMessage({required this.peerId});

  static const wireType = 'peer_left';

  final String peerId;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'peerId': peerId};

  factory PeerLeftMessage.fromPayload(Map<String, Object?> json) =>
      PeerLeftMessage(peerId: json['peerId'] as String);
}

/// H→* the room is over, deliberately (PROTOCOL.md §3.4).
///
/// Sent immediately before the host closes every socket, so a planned
/// shutdown ("End jam") is distinguishable from a crash or a walk out of
/// range — which is only detectable as silence, and so costs guests a long
/// reconnect timeout. Terminal: a guest that receives one must not attempt
/// to reconnect, whatever the [reason] says.
class SessionEndedMessage extends Message {
  const SessionEndedMessage({this.reason = SessionEndedReason.hostEnded});

  static const wireType = 'session_ended';

  final SessionEndedReason reason;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'reason': reason.wire};

  factory SessionEndedMessage.fromPayload(Map<String, Object?> json) =>
      SessionEndedMessage(
        // An absent or unrecognized reason still ends the session (§2).
        reason: SessionEndedReason.fromWire(
          (json['reason'] as String?) ?? SessionEndedReason.unknown.wire,
        ),
      );
}

/// H→* the host's own availability (PROTOCOL.md §3.5).
///
/// `away: true` is sent just before the host expects to stop answering —
/// typically a phone host going to the background, which the OS may suspend
/// — and `away: false` when it is back. It turns the silence that follows
/// from "the host died" into "the host's phone is asleep": guests still
/// notice the dead connection quickly (§3.3) and keep reconnecting, but give
/// up on the room only after a much longer wait. The latest value also rides
/// `welcome.hostAway`, so a guest that (re)joins mid-nap is told too.
class HostStatusMessage extends Message {
  const HostStatusMessage({required this.away});

  static const wireType = 'host_status';

  final bool away;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'away': away};

  factory HostStatusMessage.fromPayload(Map<String, Object?> json) =>
      HostStatusMessage(away: json['away'] == true);
}

/// G→H clock sync ping (PROTOCOL.md §4). Times are monotonic microseconds.
class ClockPingMessage extends Message {
  const ClockPingMessage({required this.t0});

  static const wireType = 'clock_ping';

  /// Guest monotonic time (µs) at send.
  final int t0;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'t0': t0};

  factory ClockPingMessage.fromPayload(Map<String, Object?> json) =>
      ClockPingMessage(t0: json['t0'] as int);
}

/// H→G clock sync pong (PROTOCOL.md §4).
class ClockPongMessage extends Message {
  const ClockPongMessage({
    required this.t0,
    required this.t1,
    required this.t2,
  });

  static const wireType = 'clock_pong';

  /// Echoed guest send time (µs).
  final int t0;

  /// Host receive time (µs, session clock).
  final int t1;

  /// Host send time (µs, session clock).
  final int t2;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'t0': t0, 't1': t1, 't2': t2};

  factory ClockPongMessage.fromPayload(Map<String, Object?> json) =>
      ClockPongMessage(
        t0: json['t0'] as int,
        t1: json['t1'] as int,
        t2: json['t2'] as int,
      );
}

/// G→H request that the host may apply (PROTOCOL.md §5.2).
///
/// Guests never mutate state directly. [mediaId] accompanies
/// [RequestAction.setMedia]; [positionUs] accompanies [RequestAction.seek];
/// [catalogIds] accompanies [RequestAction.catalogAdd]; [chatMediaId] a
/// voice [RequestAction.chatSend]; [chatId] or [targetPeerId], and
/// [reportReason], a [RequestAction.report].
class RequestMessage extends Message {
  const RequestMessage({
    required this.action,
    this.mediaId,
    this.positionUs,
    this.toIndex,
    this.catalogIds,
    this.text,
    this.nonce,
    this.chatKind,
    this.chatId,
    this.chatMediaId,
    this.targetPeerId,
    this.reportReason,
  });

  static const wireType = 'request';

  final RequestAction action;
  final String? mediaId;
  final int? positionUs;

  /// Target queue index for [RequestAction.queueMove] (§5.6).
  final int? toIndex;

  /// The host catalog entries to add, in order, for
  /// [RequestAction.catalogAdd] (§6.6). Non-string entries of the wire list
  /// are dropped on decode; omitted from the wire when null.
  final List<String>? catalogIds;

  /// The message for [RequestAction.chatSend] (§6.7), as the sender wrote
  /// it; the host normalizes it ([ChatText.normalize]).
  final String? text;

  /// The sender's nonce for [RequestAction.chatSend] (§6.7) — and, in 1.5,
  /// [RequestAction.talkStart] (§6.9) and [RequestAction.report] (§6.10):
  /// echoed in the `chat` broadcast, in `report_received`, and in an
  /// `error` refusing the request. One that is not [ChatText.isValidNonce]
  /// counts as none.
  final String? nonce;

  /// The chat message kind for [RequestAction.chatSend] (wire `kind`, §6.7);
  /// null means `"text"`.
  final String? chatKind;

  /// The chat message to remove, for [RequestAction.chatRemove] (§6.7), or
  /// to report, for [RequestAction.report] (§6.10).
  final int? chatId;

  /// The attachment a voice [RequestAction.chatSend] posts (wire `media`,
  /// §6.8, protocol 1.5): an id from `POST /chat/media`. Decoded as any
  /// string; the host judges it.
  final String? chatMediaId;

  /// The person a [RequestAction.report] names (wire `peerId`, §6.10,
  /// protocol 1.5). A [chatId] wins over it.
  final String? targetPeerId;

  /// Why, for a [RequestAction.report] (wire `reason`, §6.10). Null when
  /// the request carries none, which a host reads as
  /// [JamReportReason.other]; an unknown reason decodes as
  /// [JamReportReason.other].
  final JamReportReason? reportReason;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'action': action.wire,
    if (mediaId != null) 'mediaId': mediaId,
    if (positionUs != null) 'positionUs': positionUs,
    if (toIndex != null) 'toIndex': toIndex,
    if (catalogIds != null) 'catalogIds': catalogIds,
    'kind': ?chatKind,
    'text': ?text,
    'nonce': ?nonce,
    'chatId': ?chatId,
    'media': ?chatMediaId,
    'peerId': ?targetPeerId,
    'reason': ?reportReason?.wire,
  };

  /// The 1.4 chat fields and the 1.5 fields decode as absent when they are
  /// of the wrong type, so a mistyped one costs that field, not the
  /// request.
  factory RequestMessage.fromPayload(Map<String, Object?> json) {
    final rawCatalogIds = json['catalogIds'];
    final text = json['text'];
    final nonce = json['nonce'];
    final kind = json['kind'];
    final chatId = json['chatId'];
    final media = json['media'];
    final peerId = json['peerId'];
    final reason = json['reason'];
    return RequestMessage(
      action: RequestAction.fromWire(json['action'] as String),
      mediaId: json['mediaId'] as String?,
      positionUs: json['positionUs'] as int?,
      toIndex: json['toIndex'] as int?,
      catalogIds: rawCatalogIds is List ? _stringList(rawCatalogIds) : null,
      text: text is String ? text : null,
      nonce: nonce is String ? nonce : null,
      chatKind: kind is String ? kind : null,
      chatId: chatId is int ? chatId : null,
      chatMediaId: media is String && media.isNotEmpty ? media : null,
      targetPeerId: peerId is String && peerId.isNotEmpty ? peerId : null,
      reportReason: reason == null ? null : JamReportReason.fromWire(reason),
    );
  }
}

/// H→* authoritative playback state broadcast (PROTOCOL.md §5.1).
///
/// The payload is exactly a [PlaybackSnapshot].
class StateMessage extends Message {
  const StateMessage({required this.snapshot});

  static const wireType = 'state';

  final PlaybackSnapshot snapshot;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => snapshot.toJson();

  factory StateMessage.fromPayload(Map<String, Object?> json) =>
      StateMessage(snapshot: PlaybackSnapshot.fromJson(json));
}

/// H→* playlist broadcast (PROTOCOL.md §6.1).
class PlaylistMessage extends Message {
  const PlaylistMessage({required this.rev, this.items = const []});

  static const wireType = 'playlist';

  /// Increments on every playlist change.
  final int rev;

  final List<MediaItem> items;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'rev': rev,
    'items': [for (final i in items) i.toJson()],
  };

  /// Items this client cannot use (an unknown `kind`, a malformed entry)
  /// are dropped; the rest of the playlist stands (§2, §6.1).
  factory PlaylistMessage.fromPayload(Map<String, Object?> json) =>
      PlaylistMessage(
        rev: json['rev'] as int,
        items: _tolerantList(json['items'], MediaItem.tryFromJson),
      );
}

/// H→* room permission document broadcast (PROTOCOL.md §5.6). The payload
/// is exactly a [JamPermissions] (rev included), mirroring how `state`
/// carries a snapshot.
class PermissionsMessage extends Message {
  const PermissionsMessage({required this.permissions});

  static const wireType = 'permissions';

  final JamPermissions permissions;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => permissions.toJson();

  factory PermissionsMessage.fromPayload(Map<String, Object?> json) =>
      PermissionsMessage(permissions: JamPermissions.fromJson(json));
}

/// H→* the host's catalog changed, appeared or vanished (PROTOCOL.md §6.6,
/// protocol 1.3). The payload is exactly a [CatalogSummary]: a
/// notification, never the list — guests re-fetch `GET /catalog` when
/// [summary]'s rev is newer than what they hold. `count: 0` means the host
/// offers no catalog any more.
class CatalogMessage extends Message {
  const CatalogMessage({required this.summary});

  static const wireType = 'catalog';

  final CatalogSummary summary;

  int get rev => summary.rev;
  int get count => summary.count;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => summary.toJson();

  factory CatalogMessage.fromPayload(Map<String, Object?> json) =>
      CatalogMessage(summary: CatalogSummary.fromJson(json));
}

/// H→* a chat message was posted (PROTOCOL.md §6.7, protocol 1.4). The
/// payload is exactly a [ChatMessage]; the sender's own copy is its
/// acknowledgement.
class ChatPostedMessage extends Message {
  const ChatPostedMessage({required this.message});

  static const wireType = 'chat';

  final ChatMessage message;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => message.toJson();

  factory ChatPostedMessage.fromPayload(Map<String, Object?> json) =>
      ChatPostedMessage(message: ChatMessage.fromJson(json));
}

/// H→* chat messages were removed for everyone (PROTOCOL.md §6.7, protocol
/// 1.4). No tombstone: clients drop them from view.
///
/// Also sent to one peer alone, as the host's answer to a request about a
/// message it no longer holds: a `chat_remove` of an id it does not hold,
/// or a `chat_send` repeating a nonce whose message is gone ([nonces] set).
class ChatRemovedMessage extends Message {
  const ChatRemovedMessage({required this.ids, this.nonces = const []});

  static const wireType = 'chat_removed';

  /// The removed messages' ids. Entries that are not positive integers are
  /// dropped on decode.
  final List<int> ids;

  /// The nonces of the receiver's own sends that these messages answer:
  /// sent, and gone since (removed, or let go from the backlog), so the
  /// receiver stops sending them. Only in the answer to a repeated nonce;
  /// written only when not empty. Entries that are not valid nonces are
  /// dropped on decode.
  final List<String> nonces;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'ids': ids,
    if (nonces.isNotEmpty) 'nonces': nonces,
  };

  factory ChatRemovedMessage.fromPayload(Map<String, Object?> json) {
    final raw = json['ids'];
    final rawNonces = json['nonces'];
    return ChatRemovedMessage(
      ids: raw is List
          ? List.unmodifiable(raw.whereType<int>().where((id) => id > 0))
          : const [],
      nonces: rawNonces is List
          ? List.unmodifiable(
              rawNonces.whereType<String>().where(ChatText.isValidNonce),
            )
          : const [],
    );
  }
}

/// H→* a device rejoined under a new peerId: its chat messages now carry
/// [to] (PROTOCOL.md §6.7, protocol 1.4). Sent after the joiner's
/// `peer_joined`, never to the joiner (its `welcome.chat` already says so).
class ChatRecreditMessage extends Message {
  const ChatRecreditMessage({required this.from, required this.to});

  static const wireType = 'chat_recredit';

  /// The peerIds the device's messages carried until now.
  final List<String> from;

  /// The peerId they carry from now on.
  final String to;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'from': from, 'to': to};

  /// Throws when `to` is missing or not a string; non-string `from` entries
  /// are dropped.
  factory ChatRecreditMessage.fromPayload(Map<String, Object?> json) =>
      ChatRecreditMessage(
        from: _stringList(json['from']),
        to: json['to'] as String,
      );
}

/// G→H media readiness report (PROTOCOL.md §6.3, §7).
class MediaStatusMessage extends Message {
  const MediaStatusMessage({
    required this.mediaId,
    required this.state,
    this.progress,
    this.reportedLatencyUs,
  });

  static const wireType = 'media_status';

  final String mediaId;
  final MediaFetchState state;

  /// Fetch progress in [0, 1]; meaningful while fetching.
  final double? progress;

  /// Optional platform-reported output latency for host diagnostics (§7).
  final int? reportedLatencyUs;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'mediaId': mediaId,
    'state': state.wire,
    if (progress != null) 'progress': progress,
    if (reportedLatencyUs != null) 'reportedLatencyUs': reportedLatencyUs,
  };

  factory MediaStatusMessage.fromPayload(Map<String, Object?> json) =>
      MediaStatusMessage(
        mediaId: json['mediaId'] as String,
        state: MediaFetchState.fromWire(json['state'] as String),
        progress: (json['progress'] as num?)?.toDouble(),
        reportedLatencyUs: json['reportedLatencyUs'] as int?,
      );
}

/// H→G error report (PROTOCOL.md §8). Fatal errors are followed by a close.
class ErrorMessage extends Message {
  const ErrorMessage({
    required this.code,
    this.message = '',
    this.fatal = false,
    this.nonce,
  });

  static const wireType = 'error';

  final ErrorCode code;
  final String message;
  final bool fatal;

  /// The `nonce` of the request this error answers (§8, protocol 1.4): a
  /// `chat_send` (§6.7) — and in 1.5 a `talk_start` (§6.9) or a `report`
  /// (§6.10) — so the sender knows exactly which request was refused. With
  /// a nonce, [ErrorCode.mediaGone] answers a voice `chat_send` whose
  /// attachment the host does not hold (§6.8). Omitted from the wire when
  /// null; a non-string reads as absent.
  final String? nonce;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'code': code.wire,
    'message': message,
    'fatal': fatal,
    'nonce': ?nonce,
  };

  factory ErrorMessage.fromPayload(Map<String, Object?> json) {
    final nonce = json['nonce'];
    return ErrorMessage(
      code: ErrorCode.fromWire(json['code'] as String),
      message: (json['message'] as String?) ?? '',
      fatal: (json['fatal'] as bool?) ?? false,
      nonce: nonce is String ? nonce : null,
    );
  }
}

/// H→* the Talk floor changed (PROTOCOL.md §6.9, protocol 1.5): who holds
/// it now, in grant order. The whole floor every time, like `permissions`;
/// a talker finding itself in [talkers] is its grant.
class TalkMessage extends Message {
  const TalkMessage({this.talkers = const []});

  static const wireType = 'talk';

  final List<Talker> talkers;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'talkers': [for (final t in talkers) t.toJson()],
  };

  /// Talkers that do not fit are dropped (§2.1); an absent list is an
  /// empty floor.
  factory TalkMessage.fromPayload(Map<String, Object?> json) => TalkMessage(
    talkers: List.unmodifiable(
      _tolerantList(json['talkers'], Talker.tryFromJson),
    ),
  );
}

/// H→G the host recorded this peer's `report` (PROTOCOL.md §6.10, protocol
/// 1.5). To the reporter alone; nobody else hears of a report.
class ReportReceivedMessage extends Message {
  const ReportReceivedMessage({required this.nonce});

  static const wireType = 'report_received';

  /// The report request's nonce.
  final String nonce;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'nonce': nonce};

  /// Throws when `nonce` is missing or not a string: such an answer names
  /// no report, and the codec drops the frame.
  factory ReportReceivedMessage.fromPayload(Map<String, Object?> json) =>
      ReportReceivedMessage(nonce: json['nonce'] as String);
}

/// G→H, on `/voice`: the first text frame, binding the socket to the
/// joined peer whose `welcome.you.voiceKey` it carries (PROTOCOL.md §6.9,
/// protocol 1.5).
class VoiceHelloMessage extends Message {
  const VoiceHelloMessage({required this.key});

  static const wireType = 'voice_hello';

  final String key;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {'key': key};

  /// Throws when `key` is missing or not a string.
  factory VoiceHelloMessage.fromPayload(Map<String, Object?> json) =>
      VoiceHelloMessage(key: json['key'] as String);
}

/// H→G, on `/voice`: the socket is bound; [streams] are the streams the
/// host is relaying right now (PROTOCOL.md §6.9, protocol 1.5).
class VoiceReadyMessage extends Message {
  const VoiceReadyMessage({this.streams = const []});

  static const wireType = 'voice_ready';

  final List<Talker> streams;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => {
    'streams': [for (final t in streams) t.toJson()],
  };

  /// Entries that do not fit are dropped (§2.1).
  factory VoiceReadyMessage.fromPayload(Map<String, Object?> json) =>
      VoiceReadyMessage(
        streams: List.unmodifiable(
          _tolerantList(json['streams'], Talker.tryFromJson),
        ),
      );
}

/// H→G, on `/voice`: whose a stream is, sent before the stream's first
/// binary frame on this socket (PROTOCOL.md §6.9, protocol 1.5). The
/// payload is exactly a [Talker].
class VoiceStreamMessage extends Message {
  const VoiceStreamMessage({required this.stream});

  static const wireType = 'voice_stream';

  final Talker stream;

  @override
  String get type => wireType;

  @override
  Map<String, Object?> payloadToJson() => stream.toJson();

  /// Throws for a payload that is not a [Talker] (§2.1: the frame is
  /// dropped).
  factory VoiceStreamMessage.fromPayload(Map<String, Object?> json) =>
      VoiceStreamMessage(
        stream:
            Talker.tryFromJson(json) ??
            (throw const FormatException('voice_stream without a stream')),
      );
}

/// A message whose `type` this client does not know.
///
/// PROTOCOL.md §2 requires unknown types to be ignored, not rejected; the
/// codec decodes them into this carrier so callers can log and skip them.
/// It is never produced by this client's own code paths and re-encodes its
/// raw payload verbatim.
class UnknownMessage extends Message {
  const UnknownMessage({required this.type, this.payload = const {}});

  @override
  final String type;

  /// The raw, unparsed payload.
  final Map<String, Object?> payload;

  @override
  Map<String, Object?> payloadToJson() => payload;
}

// ---------------------------------------------------------------------------
// Decode helpers
// ---------------------------------------------------------------------------

List<String> _stringList(Object? value, {List<String> fallback = const []}) {
  if (value is! List) return fallback;
  return List.unmodifiable(value.whereType<String>());
}

/// [value] when it is an int in [min]…[max], else null.
int? _intIn(Object? value, int min, int max) =>
    value is int && value >= min && value <= max ? value : null;

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

List<Map<String, Object?>> _mapList(Object? value) {
  if (value is! List) return const [];
  return [
    for (final e in value)
      if (e is Map) e.cast<String, Object?>(),
  ];
}

/// Decodes each object entry of [value] with [decode], keeping the ones it
/// accepts: the list survives entries it cannot use (§2).
List<T> _tolerantList<T>(
  Object? value,
  T? Function(Map<String, Object?> json) decode,
) => [for (final e in _mapList(value)) ?decode(e)];
