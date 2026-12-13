/// Roles, capabilities, and the room permission document
/// (PROTOCOL.md §5.6).
///
/// The host is the single authority: guests learn the current
/// [JamPermissions] from `welcome` and `permissions` broadcasts, use it to
/// enable/disable their own controls, and every request is re-validated
/// host-side anyway (the broadcast is UX, the validation is the contract).
library;

import 'package:meta/meta.dart';

/// One grantable capability (PROTOCOL.md §5.6).
enum JamCapability {
  /// Contribute tracks (uploads, §6.4).
  addTracks('add_tracks'),

  /// Play/pause/seek/select/skip (§5.2).
  controlPlayback('control_playback'),

  /// Reorder the queue and remove OTHER peers' tracks (§5.6; removing your
  /// own track is always allowed).
  editQueue('edit_queue'),

  /// Write in the room chat (§6.7, protocol 1.4). Granted to guests by
  /// [JamPolicy.sendMessages]; the host and co-hosts always have it — a
  /// `send_messages` override is not applied to a co-host (§5.6). Removing
  /// your own message never needs it.
  sendMessages('send_messages'),

  /// Send voice messages (§6.8, protocol 1.5). A voice message is a chat
  /// message, so sending one needs [sendMessages] as well. Granted to guests
  /// by [JamPolicy.sendVoice]; the host and co-hosts always have it, as
  /// they have [sendMessages] (§5.6).
  sendVoice('send_voice'),

  /// Take the Talk floor (§6.9, protocol 1.5); independent of
  /// [sendMessages]. Granted to guests by [JamPolicy.talk]; the host and
  /// co-hosts always have it (§5.6).
  talk('talk'),

  /// Kick peers, promote/demote co-hosts. Host-only in v1.
  manageMembers('manage_members'),

  /// Change the room policy. Host-only in v1.
  changeSettings('change_settings');

  const JamCapability(this.wire);

  /// Wire string for this capability.
  final String wire;

  static JamCapability fromWire(String wire) => values.firstWhere(
    (c) => c.wire == wire,
    orElse: () => throw FormatException('Unknown capability: "$wire"'),
  );
}

/// A peer's role (PROTOCOL.md §5.6). The host itself is not a peer; its
/// reserved peer id is [JamPermissions.hostPeerId].
enum JamRole {
  host('host'),
  cohost('cohost'),
  guest('guest');

  const JamRole(this.wire);

  /// Wire string for this role.
  final String wire;

  static JamRole fromWire(String wire) => values.firstWhere(
    (r) => r.wire == wire,
    orElse: () => throw FormatException('Unknown role: "$wire"'),
  );
}

/// What the GUEST role may do — the room-wide policy the host's presets
/// (Open / Jam / Listen-only) map onto (PROTOCOL.md §5.6). Co-hosts are
/// unaffected by it.
///
/// [sendMessages] (§6.7, protocol 1.4), [sendVoice] and [talk] (§6.8,
/// §6.9, protocol 1.5) are switches of their own — the social
/// capabilities, [JamPermissions.socialCapabilities]: every preset grants
/// them, and a host UI applying a preset keeps the room's current values
/// (`preset.copyWith(sendMessages: current.sendMessages, sendVoice:
/// current.sendVoice, talk: current.talk)`).
@immutable
class JamPolicy {
  const JamPolicy({
    required this.addTracks,
    required this.controlPlayback,
    required this.editQueue,
    this.sendMessages = true,
    this.sendVoice = true,
    this.talk = true,
  });

  /// Grants nothing at all, chat, voice messages and Talk included: what a
  /// client assumes before (or without) a permission document from the host
  /// (§5.6) — fail closed, like a capability nobody granted.
  static const none = JamPolicy(
    addTracks: false,
    controlPlayback: false,
    editQueue: false,
    sendMessages: false,
    sendVoice: false,
    talk: false,
  );

  /// Everyone adds, controls, and edits.
  static const open = JamPolicy(
    addTracks: true,
    controlPlayback: true,
    editQueue: true,
  );

  /// The default: guests add and shape the queue; playback is the host's
  /// (and co-hosts').
  static const jam = JamPolicy(
    addTracks: true,
    controlPlayback: false,
    editQueue: true,
  );

  /// Guests listen; the host runs the room.
  static const listenOnly = JamPolicy(
    addTracks: false,
    controlPlayback: false,
    editQueue: false,
  );

  final bool addTracks;
  final bool controlPlayback;
  final bool editQueue;

  /// Whether guests may write in the room chat (§6.7, protocol 1.4).
  final bool sendMessages;

  /// Whether guests may send voice messages (§6.8, protocol 1.5). A voice
  /// message also needs [sendMessages].
  final bool sendVoice;

  /// Whether guests may take the Talk floor (§6.9, protocol 1.5).
  final bool talk;

  /// Always writes every field, `sendMessages`, `sendVoice` and `talk`
  /// included (a 1.5 host always says, §5.6).
  Map<String, Object?> toJson() => {
    'addTracks': addTracks,
    'controlPlayback': controlPlayback,
    'editQueue': editQueue,
    'sendMessages': sendMessages,
    'sendVoice': sendVoice,
    'talk': talk,
  };

  /// An absent `sendMessages` — a document from a host before 1.4, which
  /// has no chat — or one that is not a bool reads as false: absent grants
  /// nothing, like every capability (§5.6). So do an absent `sendVoice` and
  /// `talk` (a host before 1.5, which announced neither voice messages nor
  /// Talk).
  factory JamPolicy.fromJson(Map<String, Object?> json) => JamPolicy(
    addTracks: (json['addTracks'] as bool?) ?? false,
    controlPlayback: (json['controlPlayback'] as bool?) ?? false,
    editQueue: (json['editQueue'] as bool?) ?? false,
    sendMessages: json['sendMessages'] == true,
    sendVoice: json['sendVoice'] == true,
    talk: json['talk'] == true,
  );

  JamPolicy copyWith({
    bool? addTracks,
    bool? controlPlayback,
    bool? editQueue,
    bool? sendMessages,
    bool? sendVoice,
    bool? talk,
  }) => JamPolicy(
    addTracks: addTracks ?? this.addTracks,
    controlPlayback: controlPlayback ?? this.controlPlayback,
    editQueue: editQueue ?? this.editQueue,
    sendMessages: sendMessages ?? this.sendMessages,
    sendVoice: sendVoice ?? this.sendVoice,
    talk: talk ?? this.talk,
  );

  @override
  bool operator ==(Object other) =>
      other is JamPolicy &&
      other.addTracks == addTracks &&
      other.controlPlayback == controlPlayback &&
      other.editQueue == editQueue &&
      other.sendMessages == sendMessages &&
      other.sendVoice == sendVoice &&
      other.talk == talk;

  @override
  int get hashCode => Object.hash(
    addTracks,
    controlPlayback,
    editQueue,
    sendMessages,
    sendVoice,
    talk,
  );

  @override
  String toString() =>
      'JamPolicy(addTracks: $addTracks, controlPlayback: $controlPlayback, '
      'editQueue: $editQueue, sendMessages: $sendMessages, '
      'sendVoice: $sendVoice, talk: $talk)';
}

/// The room's authoritative permission document (PROTOCOL.md §5.6):
/// revisioned like the playlist, broadcast on every change, included in
/// `welcome`. Immutable — mutators return a new document with `rev + 1`.
@immutable
class JamPermissions {
  const JamPermissions({
    required this.rev,
    required this.policy,
    this.cohosts = const {},
    this.overrides = const {},
  });

  /// A fresh document at rev 0 with [policy].
  const JamPermissions.initial({JamPolicy policy = JamPolicy.jam})
    : this(rev: 0, policy: policy);

  /// The host's reserved peer id, used for attribution ([JamRole.host] in
  /// [roleOf]) — the host is not a joined peer.
  static const hostPeerId = 'host';

  /// Increments on every change; guests keep the highest seen.
  final int rev;

  /// What plain guests may do.
  final JamPolicy policy;

  /// Peers promoted to co-host.
  final Set<String> cohosts;

  /// Per-peer capability overrides, applied after the role base — e.g.
  /// revoke one noisy guest's [JamCapability.addTracks] without touching
  /// the room policy. Only the policy-grade capabilities are meaningful
  /// here; [JamCapability.manageMembers] and [JamCapability.changeSettings]
  /// stay host-only regardless, and an override of one of the
  /// [socialCapabilities] is not applied to a co-host.
  final Map<String, Map<JamCapability, bool>> overrides;

  /// What co-hosts may do (v1: everything except member/settings
  /// management). The room chat (§6.7), voice messages (§6.8) and Talk
  /// (§6.9) are always theirs: neither the policy nor an override of one of
  /// the [socialCapabilities] reaches a co-host.
  static const Set<JamCapability> cohostCapabilities = {
    JamCapability.addTracks,
    JamCapability.controlPlayback,
    JamCapability.editQueue,
    JamCapability.sendMessages,
    JamCapability.sendVoice,
    JamCapability.talk,
  };

  /// The capabilities presets don't set, room switches don't take from
  /// co-hosts, and overrides don't apply to co-hosts (§5.6): the chat,
  /// voice messages and Talk. Social rights, not music rights.
  static const Set<JamCapability> socialCapabilities = {
    JamCapability.sendMessages,
    JamCapability.sendVoice,
    JamCapability.talk,
  };

  /// [peerId]'s role.
  JamRole roleOf(String peerId) => peerId == hostPeerId
      ? JamRole.host
      : cohosts.contains(peerId)
      ? JamRole.cohost
      : JamRole.guest;

  /// [peerId]'s effective capability set: the role base ([JamRole.host] =
  /// everything, [JamRole.cohost] = [cohostCapabilities], [JamRole.guest] =
  /// what [policy] grants), then [overrides] applied on top — except an
  /// override of one of the [socialCapabilities] on a co-host, which stays
  /// in the document (a demoted co-host is muted again) but does not apply
  /// (§5.6).
  Set<JamCapability> capabilitiesOf(String peerId) {
    switch (roleOf(peerId)) {
      case JamRole.host:
        return Set.unmodifiable(JamCapability.values.toSet());
      case JamRole.cohost:
      case JamRole.guest:
        final cohost = roleOf(peerId) == JamRole.cohost;
        final base = cohost
            ? Set<JamCapability>.of(cohostCapabilities)
            : {
                if (policy.addTracks) JamCapability.addTracks,
                if (policy.controlPlayback) JamCapability.controlPlayback,
                if (policy.editQueue) JamCapability.editQueue,
                if (policy.sendMessages) JamCapability.sendMessages,
                if (policy.sendVoice) JamCapability.sendVoice,
                if (policy.talk) JamCapability.talk,
              };
        for (final entry in (overrides[peerId] ?? const {}).entries) {
          // manageMembers/changeSettings are not override-grantable in v1.
          if (entry.key == JamCapability.manageMembers ||
              entry.key == JamCapability.changeSettings) {
            continue;
          }
          // The host and co-hosts can always write in the chat, send voice
          // messages and talk (§5.6, §6.7–§6.9).
          if (cohost && socialCapabilities.contains(entry.key)) continue;
          entry.value ? base.add(entry.key) : base.remove(entry.key);
        }
        return Set.unmodifiable(base);
    }
  }

  /// Whether [peerId] may exercise [capability] right now.
  bool allows(String peerId, JamCapability capability) =>
      capabilitiesOf(peerId).contains(capability);

  // --- Mutators (each returns a new document at rev + 1) -------------------

  JamPermissions withPolicy(JamPolicy newPolicy) => _next(policy: newPolicy);

  JamPermissions promote(String peerId) =>
      cohosts.contains(peerId) ? this : _next(cohosts: {...cohosts, peerId});

  JamPermissions demote(String peerId) => !cohosts.contains(peerId)
      ? this
      : _next(cohosts: {...cohosts}..remove(peerId));

  /// Sets (or, with `allowed: null`, clears) one per-peer override.
  JamPermissions withOverride(
    String peerId,
    JamCapability capability, {
    required bool? allowed,
  }) {
    final peerOverrides = Map<JamCapability, bool>.of(
      overrides[peerId] ?? const {},
    );
    if (allowed == null) {
      if (!peerOverrides.containsKey(capability)) return this;
      peerOverrides.remove(capability);
    } else {
      if (peerOverrides[capability] == allowed) return this;
      peerOverrides[capability] = allowed;
    }
    final next = Map<String, Map<JamCapability, bool>>.of(overrides);
    if (peerOverrides.isEmpty) {
      next.remove(peerId);
    } else {
      next[peerId] = Map.unmodifiable(peerOverrides);
    }
    return _next(overrides: next);
  }

  /// Drops every trace of [peerId] (role + overrides) — for peers that left
  /// for good. Returns `this` (no rev bump) when there was nothing to drop.
  JamPermissions forgetPeer(String peerId) {
    if (!cohosts.contains(peerId) && !overrides.containsKey(peerId)) {
      return this;
    }
    return _next(
      cohosts: {...cohosts}..remove(peerId),
      overrides: Map.of(overrides)..remove(peerId),
    );
  }

  JamPermissions _next({
    JamPolicy? policy,
    Set<String>? cohosts,
    Map<String, Map<JamCapability, bool>>? overrides,
  }) => JamPermissions(
    rev: rev + 1,
    policy: policy ?? this.policy,
    cohosts: Set.unmodifiable(cohosts ?? this.cohosts),
    overrides: Map.unmodifiable(overrides ?? this.overrides),
  );

  // --- Wire shape ----------------------------------------------------------

  Map<String, Object?> toJson() => {
    'rev': rev,
    'policy': policy.toJson(),
    'cohosts': [...cohosts]..sort(),
    'overrides': {
      for (final entry in overrides.entries)
        entry.key: {for (final o in entry.value.entries) o.key.wire: o.value},
    },
  };

  factory JamPermissions.fromJson(Map<String, Object?> json) {
    final rawPolicy = json['policy'];
    final rawOverrides = json['overrides'];
    return JamPermissions(
      rev: (json['rev'] as int?) ?? 0,
      policy: rawPolicy is Map
          ? JamPolicy.fromJson(rawPolicy.cast<String, Object?>())
          : JamPolicy.none,
      cohosts: Set.unmodifiable({
        if (json['cohosts'] is List)
          ...(json['cohosts'] as List).whereType<String>(),
      }),
      overrides: Map.unmodifiable({
        if (rawOverrides is Map)
          for (final entry in rawOverrides.cast<String, Object?>().entries)
            if (entry.value is Map)
              entry.key: Map<JamCapability, bool>.unmodifiable({
                for (final o
                    in (entry.value as Map).cast<String, Object?>().entries)
                  if (o.value is bool)
                    // Unknown capability strings from a newer peer are
                    // skipped, not fatal (§2 forward compatibility).
                    ...?_tryCapability(o.key, o.value as bool),
              }),
      }),
    );
  }

  static Map<JamCapability, bool>? _tryCapability(String wire, bool allowed) {
    try {
      return {JamCapability.fromWire(wire): allowed};
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! JamPermissions ||
        other.rev != rev ||
        other.policy != policy ||
        other.cohosts.length != cohosts.length ||
        !other.cohosts.containsAll(cohosts) ||
        other.overrides.length != overrides.length) {
      return false;
    }
    for (final entry in overrides.entries) {
      final theirs = other.overrides[entry.key];
      if (theirs == null || theirs.length != entry.value.length) return false;
      for (final o in entry.value.entries) {
        if (theirs[o.key] != o.value) return false;
      }
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(rev, policy, cohosts.length, overrides.length);

  @override
  String toString() =>
      'JamPermissions(rev: $rev, policy: $policy, cohosts: $cohosts, '
      'overrides: $overrides)';
}
