/// Tests for roles/capabilities and the permission document
/// (PROTOCOL.md §5.6).
library;

import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

void main() {
  group('capability derivation', () {
    test('the host holds every capability regardless of policy', () {
      const perms = JamPermissions.initial(policy: JamPolicy.listenOnly);
      expect(perms.roleOf(JamPermissions.hostPeerId), JamRole.host);
      expect(
        perms.capabilitiesOf(JamPermissions.hostPeerId),
        JamCapability.values.toSet(),
      );
    });

    test('presets map onto guest capabilities', () {
      const open = JamPermissions.initial(policy: JamPolicy.open);
      expect(open.capabilitiesOf('p_1'), {
        JamCapability.addTracks,
        JamCapability.controlPlayback,
        JamCapability.editQueue,
        ...JamPermissions.socialCapabilities,
      });

      const jam = JamPermissions.initial();
      expect(jam.policy, JamPolicy.jam);
      expect(jam.capabilitiesOf('p_1'), {
        JamCapability.addTracks,
        JamCapability.editQueue,
        ...JamPermissions.socialCapabilities,
      });
      expect(jam.allows('p_1', JamCapability.controlPlayback), isFalse);

      const locked = JamPermissions.initial(policy: JamPolicy.listenOnly);
      // Every preset grants the chat (§6.7), voice messages and Talk (§6.8,
      // §6.9): they are not music rights.
      expect(locked.capabilitiesOf('p_1'), JamPermissions.socialCapabilities);
    });

    test('a co-host gets the co-host set even under listen-only policy', () {
      final perms = const JamPermissions.initial(
        policy: JamPolicy.listenOnly,
      ).promote('p_2');
      expect(perms.roleOf('p_2'), JamRole.cohost);
      expect(perms.capabilitiesOf('p_2'), JamPermissions.cohostCapabilities);
      // Never member/settings management (host-only in v1).
      expect(perms.allows('p_2', JamCapability.manageMembers), isFalse);
      expect(perms.allows('p_2', JamCapability.changeSettings), isFalse);
      // Other guests remain locked out of the music.
      expect(perms.capabilitiesOf('p_3'), JamPermissions.socialCapabilities);
    });

    test('overrides win over the role base, both directions', () {
      final perms =
          const JamPermissions.initial() // jam: add + edit
              .withOverride('p_4', JamCapability.addTracks, allowed: false)
              .withOverride(
                'p_5',
                JamCapability.controlPlayback,
                allowed: true,
              );
      expect(perms.allows('p_4', JamCapability.addTracks), isFalse);
      expect(perms.allows('p_4', JamCapability.editQueue), isTrue);
      expect(perms.allows('p_5', JamCapability.controlPlayback), isTrue);
    });

    test('host-only capabilities cannot be granted via overrides', () {
      final perms = const JamPermissions.initial()
          .withOverride('p_1', JamCapability.manageMembers, allowed: true)
          .withOverride('p_1', JamCapability.changeSettings, allowed: true);
      expect(perms.allows('p_1', JamCapability.manageMembers), isFalse);
      expect(perms.allows('p_1', JamCapability.changeSettings), isFalse);
    });
  });

  group('mutators', () {
    test('each real change bumps rev exactly once; no-ops return this', () {
      const initial = JamPermissions.initial();
      expect(initial.rev, 0);

      final promoted = initial.promote('p_1');
      expect(promoted.rev, 1);
      expect(identical(promoted.promote('p_1'), promoted), isTrue);

      final demoted = promoted.demote('p_1');
      expect(demoted.rev, 2);
      expect(identical(demoted.demote('p_1'), demoted), isTrue);

      final overridden = demoted.withOverride(
        'p_1',
        JamCapability.addTracks,
        allowed: false,
      );
      expect(overridden.rev, 3);
      expect(
        identical(
          overridden.withOverride(
            'p_1',
            JamCapability.addTracks,
            allowed: false,
          ),
          overridden,
        ),
        isTrue,
      );

      final cleared = overridden.withOverride(
        'p_1',
        JamCapability.addTracks,
        allowed: null,
      );
      expect(cleared.rev, 4);
      expect(cleared.overrides, isEmpty);
      expect(
        identical(
          cleared.withOverride('p_x', JamCapability.editQueue, allowed: null),
          cleared,
        ),
        isTrue,
      );

      final repoliced = cleared.withPolicy(JamPolicy.open);
      expect(repoliced.rev, 5);
    });

    test('forgetPeer drops role and overrides together', () {
      final perms = const JamPermissions.initial()
          .promote('p_1')
          .withOverride('p_1', JamCapability.editQueue, allowed: false);
      final forgotten = perms.forgetPeer('p_1');
      expect(forgotten.cohosts, isEmpty);
      expect(forgotten.overrides, isEmpty);
      expect(forgotten.rev, perms.rev + 1);
      expect(identical(forgotten.forgetPeer('p_1'), forgotten), isTrue);
    });
  });

  group('wire shape', () {
    test('round-trips through JSON', () {
      final perms = const JamPermissions.initial(policy: JamPolicy.open)
          .promote('p_2')
          .withOverride('p_3', JamCapability.addTracks, allowed: false)
          .withOverride('p_3', JamCapability.controlPlayback, allowed: true);
      final decoded = JamPermissions.fromJson(perms.toJson());
      expect(decoded, perms);
      expect(decoded.rev, perms.rev);
      expect(decoded.capabilitiesOf('p_3'), perms.capabilitiesOf('p_3'));
    });

    test('unknown capability strings in overrides are skipped, not fatal', () {
      final decoded = JamPermissions.fromJson({
        'rev': 7,
        'policy': {'addTracks': true},
        'cohosts': ['p_1'],
        'overrides': {
          'p_2': {'add_tracks': false, 'teleport': true},
        },
      });
      expect(decoded.rev, 7);
      expect(decoded.allows('p_2', JamCapability.addTracks), isFalse);
      expect(decoded.overrides['p_2'], hasLength(1));
    });

    test('a missing/empty document decodes to nothing granted', () {
      final decoded = JamPermissions.fromJson(const {});
      expect(decoded.policy, JamPolicy.none);
      expect(decoded.capabilitiesOf('p_1'), isEmpty);
    });
  });

  group('send_messages (1.4, §6.7)', () {
    test('every preset grants it and toJson always writes it', () {
      for (final preset in [
        JamPolicy.open,
        JamPolicy.jam,
        JamPolicy.listenOnly,
      ]) {
        expect(preset.sendMessages, isTrue);
        expect(preset.toJson()['sendMessages'], isTrue);
      }
      final off = JamPolicy.jam.copyWith(sendMessages: false);
      expect(off.toJson(), containsPair('sendMessages', false));
      expect(off, isNot(JamPolicy.jam));
      expect(off.hashCode, isNot(JamPolicy.jam.hashCode));
      expect(off.copyWith(sendMessages: true), JamPolicy.jam);
      expect(off.toString(), contains('sendMessages: false'));
      expect(JamPolicy.fromJson(off.toJson()), off);
    });

    test('absent or non-bool decodes as false; a 1.3 document as before', () {
      // A 1.3 host's document: three fields, no chat.
      final legacy = JamPermissions.fromJson({
        'rev': 3,
        'policy': {
          'addTracks': true,
          'controlPlayback': false,
          'editQueue': true,
        },
        'cohosts': <String>[],
        'overrides': <String, Object?>{},
      });
      expect(legacy.policy.addTracks, isTrue);
      expect(legacy.policy.editQueue, isTrue);
      expect(legacy.policy.controlPlayback, isFalse);
      expect(legacy.policy.sendMessages, isFalse);
      expect(legacy.capabilitiesOf('p_1'), {
        JamCapability.addTracks,
        JamCapability.editQueue,
      });
      expect(
        JamPolicy.fromJson(const {'sendMessages': 'yes'}).sendMessages,
        isFalse,
      );
      expect(
        JamPolicy.fromJson(const {'sendMessages': true}).sendMessages,
        isTrue,
      );
    });

    test('the room switch and a per-person override reach guests', () {
      final perms = const JamPermissions.initial()
          .withPolicy(JamPolicy.jam.copyWith(sendMessages: false))
          .withOverride('p_2', JamCapability.sendMessages, allowed: true)
          .withOverride('p_3', JamCapability.sendMessages, allowed: false);
      expect(perms.allows('p_1', JamCapability.sendMessages), isFalse);
      expect(perms.allows('p_2', JamCapability.sendMessages), isTrue);
      expect(perms.allows('p_3', JamCapability.sendMessages), isFalse);
      final decoded = JamPermissions.fromJson(perms.toJson());
      expect(decoded.overrides['p_3'], {JamCapability.sendMessages: false});
      expect(decoded, perms);
    });

    test('a co-host ignores a send_messages override and the room switch, '
        'and gets the mute back on demote', () {
      final muted = const JamPermissions.initial()
          .withPolicy(JamPolicy.jam.copyWith(sendMessages: false))
          .withOverride('p_1', JamCapability.sendMessages, allowed: false)
          .withOverride('p_1', JamCapability.addTracks, allowed: false);
      final cohost = muted.promote('p_1');
      expect(cohost.allows('p_1', JamCapability.sendMessages), isTrue);
      // Other overrides still apply to a co-host.
      expect(cohost.allows('p_1', JamCapability.addTracks), isFalse);
      // The override stays in the document...
      expect(cohost.overrides['p_1']?[JamCapability.sendMessages], isFalse);
      // ...so a demoted co-host is muted again.
      final demoted = cohost.demote('p_1');
      expect(demoted.allows('p_1', JamCapability.sendMessages), isFalse);
      expect(
        JamPermissions.cohostCapabilities,
        contains(JamCapability.sendMessages),
      );
    });

    test('the host can always write; the wire name is send_messages', () {
      final perms = const JamPermissions.initial().withPolicy(
        JamPolicy.listenOnly.copyWith(sendMessages: false),
      );
      expect(
        perms.allows(JamPermissions.hostPeerId, JamCapability.sendMessages),
        isTrue,
      );
      expect(JamCapability.sendMessages.wire, 'send_messages');
      expect(
        JamCapability.fromWire('send_messages'),
        JamCapability.sendMessages,
      );
    });

    test('JamPolicy.none grants nothing, chat included', () {
      const none = JamPermissions.initial(policy: JamPolicy.none);
      expect(none.capabilitiesOf('p_1'), isEmpty);
    });
  });

  group('send_voice and talk (1.5, §6.8, §6.9)', () {
    const social = [JamCapability.sendVoice, JamCapability.talk];

    test('wire names', () {
      expect(JamCapability.sendVoice.wire, 'send_voice');
      expect(JamCapability.talk.wire, 'talk');
      expect(JamCapability.fromWire('send_voice'), JamCapability.sendVoice);
      expect(JamCapability.fromWire('talk'), JamCapability.talk);
      expect(JamPermissions.socialCapabilities, {
        JamCapability.sendMessages,
        JamCapability.sendVoice,
        JamCapability.talk,
      });
    });

    test('default true, every preset carries both, none grants neither', () {
      const plain = JamPolicy(
        addTracks: false,
        controlPlayback: false,
        editQueue: false,
      );
      expect(plain.sendVoice, isTrue);
      expect(plain.talk, isTrue);
      for (final preset in [
        JamPolicy.open,
        JamPolicy.jam,
        JamPolicy.listenOnly,
      ]) {
        expect(preset.sendVoice, isTrue);
        expect(preset.talk, isTrue);
        final perms = JamPermissions.initial(policy: preset);
        for (final c in social) {
          expect(perms.allows('p_1', c), isTrue, reason: '$preset $c');
        }
      }
      expect(JamPolicy.none.sendVoice, isFalse);
      expect(JamPolicy.none.talk, isFalse);
      const none = JamPermissions.initial(policy: JamPolicy.none);
      for (final c in social) {
        expect(none.allows('p_1', c), isFalse);
      }
    });

    test('toJson always writes both; fromJson round-trips', () {
      for (final policy in [
        JamPolicy.jam,
        JamPolicy.none,
        JamPolicy.jam.copyWith(sendVoice: false),
        JamPolicy.jam.copyWith(talk: false),
      ]) {
        final json = policy.toJson();
        expect(json['sendVoice'], policy.sendVoice);
        expect(json['talk'], policy.talk);
        expect(json.containsKey('sendVoice'), isTrue);
        expect(json.containsKey('talk'), isTrue);
        expect(JamPolicy.fromJson(json), policy);
      }
      expect(JamPolicy.jam.toJson(), {
        'addTracks': true,
        'controlPlayback': false,
        'editQueue': true,
        'sendMessages': true,
        'sendVoice': true,
        'talk': true,
      });
    });

    test('absent or non-bool decodes as false (a 1.4 document)', () {
      final legacy = JamPermissions.fromJson({
        'rev': 4,
        'policy': {
          'addTracks': true,
          'controlPlayback': false,
          'editQueue': true,
          'sendMessages': true,
        },
      });
      expect(legacy.policy.sendVoice, isFalse);
      expect(legacy.policy.talk, isFalse);
      expect(legacy.allows('p_1', JamCapability.sendMessages), isTrue);
      expect(legacy.allows('p_1', JamCapability.sendVoice), isFalse);
      expect(legacy.allows('p_1', JamCapability.talk), isFalse);
      final odd = JamPolicy.fromJson(const {'sendVoice': 1, 'talk': 'true'});
      expect(odd.sendVoice, isFalse);
      expect(odd.talk, isFalse);
    });

    test('copyWith, ==, hashCode and toString cover both', () {
      final noVoice = JamPolicy.jam.copyWith(sendVoice: false);
      final noTalk = JamPolicy.jam.copyWith(talk: false);
      expect(noVoice, isNot(JamPolicy.jam));
      expect(noTalk, isNot(JamPolicy.jam));
      expect(noVoice, isNot(noTalk));
      expect(noVoice.hashCode, isNot(JamPolicy.jam.hashCode));
      expect(noTalk.hashCode, isNot(noVoice.hashCode));
      expect(noVoice.copyWith(sendVoice: true), JamPolicy.jam);
      expect(noTalk.copyWith(talk: true), JamPolicy.jam);
      // Other fields untouched.
      expect(noVoice.talk, isTrue);
      expect(noVoice.sendMessages, isTrue);
      expect(noVoice.toString(), contains('sendVoice: false'));
      expect(noTalk.toString(), contains('talk: false'));
    });

    test('room switch and per-person overrides reach guests', () {
      final perms = const JamPermissions.initial()
          .withPolicy(JamPolicy.jam.copyWith(sendVoice: false, talk: false))
          .withOverride('p_2', JamCapability.sendVoice, allowed: true)
          .withOverride('p_2', JamCapability.talk, allowed: true)
          .withOverride('p_3', JamCapability.talk, allowed: false);
      expect(perms.allows('p_1', JamCapability.sendVoice), isFalse);
      expect(perms.allows('p_1', JamCapability.talk), isFalse);
      expect(perms.allows('p_2', JamCapability.sendVoice), isTrue);
      expect(perms.allows('p_2', JamCapability.talk), isTrue);
      expect(perms.allows('p_3', JamCapability.talk), isFalse);
      final decoded = JamPermissions.fromJson(perms.toJson());
      expect(decoded, perms);
      expect(decoded.toJson()['overrides'], {
        'p_2': {'send_voice': true, 'talk': true},
        'p_3': {'talk': false},
      });
    });

    test('send_voice does not imply send_messages, and talk is independent '
        'of both', () {
      final perms = const JamPermissions.initial().withPolicy(
        JamPolicy.jam.copyWith(sendMessages: false),
      );
      // The host checks both for a voice message (§6.8); the capability
      // set keeps them apart.
      expect(perms.allows('p_1', JamCapability.sendMessages), isFalse);
      expect(perms.allows('p_1', JamCapability.sendVoice), isTrue);
      expect(perms.allows('p_1', JamCapability.talk), isTrue);
    });

    test('a co-host has both, whatever the room switch and overrides say, '
        'and gets the overrides back on demote', () {
      final muted = const JamPermissions.initial()
          .withPolicy(
            JamPolicy.listenOnly.copyWith(sendVoice: false, talk: false),
          )
          .withOverride('p_1', JamCapability.sendVoice, allowed: false)
          .withOverride('p_1', JamCapability.talk, allowed: false);
      expect(muted.allows('p_1', JamCapability.sendVoice), isFalse);
      expect(muted.allows('p_1', JamCapability.talk), isFalse);
      final cohost = muted.promote('p_1');
      expect(cohost.capabilitiesOf('p_1'), JamPermissions.cohostCapabilities);
      for (final c in social) {
        expect(cohost.allows('p_1', c), isTrue);
        expect(JamPermissions.cohostCapabilities, contains(c));
        expect(cohost.overrides['p_1']?[c], isFalse);
      }
      final demoted = cohost.demote('p_1');
      for (final c in social) {
        expect(demoted.allows('p_1', c), isFalse);
      }
      // The host always has both.
      for (final c in social) {
        expect(muted.allows(JamPermissions.hostPeerId, c), isTrue);
      }
    });

    test('unknown capability strings in overrides are still skipped', () {
      final decoded = JamPermissions.fromJson({
        'rev': 1,
        'policy': JamPolicy.jam.toJson(),
        'overrides': {
          'p_1': {'talk': false, 'fly': true, 'send_photos': false},
        },
      });
      expect(decoded.overrides['p_1'], {JamCapability.talk: false});
    });
  });
}
