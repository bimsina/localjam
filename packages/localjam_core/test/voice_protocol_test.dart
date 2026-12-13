/// Protocol 1.5 wire shapes: voice messages and attachments (§6.8), the
/// Talk floor and voice socket text frames (§6.9), reports (§6.10), the
/// roster's `formerPeerIds` (§3.2), and the chat log's voice sends.
library;

import 'dart:convert';

import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

const _codec = MessageCodec();

Message _roundTrip(Message message) =>
    _codec.decode(_codec.encode(message, seq: 1)).message;

Map<String, Object?> _wire(Message message) =>
    (jsonDecode(_codec.encode(message, seq: 1)) as Map)['payload']
        as Map<String, Object?>;

Message _decode(String type, Object? payload) => _codec
    .decode(jsonEncode({'v': 1, 'type': type, 'seq': 1, 'payload': payload}))
    .message;

const _media = ChatAttachment(
  id: 'cm_0123456789ab',
  mime: ChatAttachment.voiceMime,
  sizeBytes: 48211,
  durationUs: 12400000,
);

Map<String, Object?> _mediaJson() => Map.of(_media.toJson());

PlaybackSnapshot _idle() =>
    const PlaybackSnapshot(rev: 0, status: PlaybackStatus.idle);

Map<String, Object?> _welcomeJson(Map<String, Object?> extra) => {
  'sessionId': 's',
  'sessionName': 'n',
  'you': {'peerId': 'p_1', 'uploadKey': 'u'},
  'snapshot': _idle().toJson(),
  ...extra,
};

void main() {
  group('ChatAttachment (§6.8)', () {
    test('round-trips', () {
      expect(_media.toJson(), {
        'id': 'cm_0123456789ab',
        'mime': 'audio/mp4',
        'sizeBytes': 48211,
        'durationUs': 12400000,
      });
      expect(ChatAttachment.tryParse(_media.toJson()), _media);
      expect(
        ChatAttachment.tryParse(jsonDecode(jsonEncode(_media.toJson()))),
        _media,
      );
      expect(_media.hashCode, ChatAttachment.tryParse(_mediaJson()).hashCode);
    });

    test('isValidId: cm_ and 12 lowercase hex characters', () {
      expect(ChatAttachment.isValidId('cm_0123456789ab'), isTrue);
      expect(ChatAttachment.isValidId('cm_ffffffffffff'), isTrue);
      for (final bad in [
        '',
        'cm_',
        'cm_0123456789a', // 11
        'cm_0123456789abc', // 13
        'cm_0123456789AB', // upper case
        'CM_0123456789ab',
        'a_0123456789ab',
        'cm-0123456789ab',
        'cm_0123456789ag',
        ' cm_0123456789ab',
        'cm_0123456789ab\n',
      ]) {
        expect(ChatAttachment.isValidId(bad), isFalse, reason: bad);
      }
    });

    test('idFromSha256Hex takes the first 12 characters', () {
      const digest =
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      expect(ChatAttachment.idFromSha256Hex(digest), 'cm_e3b0c44298fc');
      expect(
        () => ChatAttachment.idFromSha256Hex('E3B0C44298FC1C14'),
        throwsArgumentError,
      );
      expect(() => ChatAttachment.idFromSha256Hex('e3b0'), throwsArgumentError);
    });

    test('tryParse rejects every field that does not fit', () {
      final cases = <String, Object?>{
        'not an object': 'cm_0123456789ab',
        'a list': [_mediaJson()],
        'null': null,
        'no id': _mediaJson()..remove('id'),
        'bad id': _mediaJson()..['id'] = 'cm_XYZ',
        'id not a string': _mediaJson()..['id'] = 12,
        'no mime': _mediaJson()..remove('mime'),
        'empty mime': _mediaJson()..['mime'] = '',
        'mime not a string': _mediaJson()..['mime'] = 4,
        'no sizeBytes': _mediaJson()..remove('sizeBytes'),
        'zero sizeBytes': _mediaJson()..['sizeBytes'] = 0,
        'negative sizeBytes': _mediaJson()..['sizeBytes'] = -1,
        'fractional sizeBytes': _mediaJson()..['sizeBytes'] = 10.5,
        'string sizeBytes': _mediaJson()..['sizeBytes'] = '10',
        'no durationUs': _mediaJson()..remove('durationUs'),
        'zero durationUs': _mediaJson()..['durationUs'] = 0,
        'negative durationUs': _mediaJson()..['durationUs'] = -5,
        'fractional durationUs': _mediaJson()..['durationUs'] = 1.5,
      };
      cases.forEach((name, json) {
        expect(ChatAttachment.tryParse(json), isNull, reason: name);
      });
    });

    test('an unknown mime parses (the client decides it cannot play it); '
        'unknown fields are ignored', () {
      final parsed = ChatAttachment.tryParse(
        _mediaJson()
          ..['mime'] = 'image/heic'
          ..['width'] = 640,
      );
      expect(parsed?.mime, 'image/heic');
      expect(parsed?.id, _media.id);
    });
  });

  group('voice ChatMessage (§6.8)', () {
    final voice = ChatMessage(
      id: 7,
      kind: ChatMessage.voiceKind,
      from: 'p_2',
      name: 'Mia',
      atMs: 1700000000000,
      text: ChatText.voiceFallback(_media.durationUs),
      nonce: 'abc_123',
      media: _media,
    );

    test('round-trips with media through the chat broadcast', () {
      final back =
          _roundTrip(ChatPostedMessage(message: voice)) as ChatPostedMessage;
      expect(back.message, voice);
      expect(back.message.isVoice, isTrue);
      expect(back.message.isText, isFalse);
      expect(back.message.media, _media);
      expect(_wire(ChatPostedMessage(message: voice)), {
        'id': 7,
        'kind': 'voice',
        'from': 'p_2',
        'name': 'Mia',
        'at': 1700000000000,
        'text': 'Voice message (0:12)',
        'nonce': 'abc_123',
        'media': _media.toJson(),
      });
    });

    test('a voice message whose media does not fit is kept, without media', () {
      for (final bad in <Object?>[
        null,
        'cm_0123456789ab',
        _mediaJson()..['id'] = 'nope',
        _mediaJson()..['durationUs'] = 0,
        _mediaJson()..remove('sizeBytes'),
      ]) {
        final message = ChatMessage.tryFromJson({
          'id': 3,
          'kind': 'voice',
          'from': 'p_1',
          'text': 'Voice message (0:03)',
          'media': bad,
        });
        expect(message, isNotNull, reason: '$bad');
        expect(message!.isVoice, isTrue);
        expect(message.media, isNull);
        expect(message.text, 'Voice message (0:03)');
      }
    });

    test('a voice message without text is kept (only "text" needs one)', () {
      final message = ChatMessage.tryFromJson({
        'id': 3,
        'kind': 'voice',
        'from': 'p_1',
        'media': _mediaJson(),
      });
      expect(message?.text, isNull);
      expect(message?.media, _media);
    });

    test('a text message never carries media; it is not written for text', () {
      final message = ChatMessage.fromJson({
        'id': 1,
        'from': 'p_1',
        'text': 'hi',
        'media': _mediaJson(),
      });
      expect(message.media, isNull);
      expect(message.toJson().containsKey('media'), isFalse);
    });

    test('an unknown kind keeps a media object that fits', () {
      final message = ChatMessage.fromJson({
        'id': 1,
        'kind': 'photo',
        'from': 'p_1',
        'text': 'Photo',
        'media': _mediaJson()..['mime'] = 'image/jpeg',
      });
      expect(message.kind, 'photo');
      expect(message.media?.mime, 'image/jpeg');
    });

    test('copyWith (re-credit) keeps media; == and hashCode see it', () {
      final moved = voice.copyWith(from: 'p_9');
      expect(moved.from, 'p_9');
      expect(moved.media, _media);
      final other = ChatMessage(
        id: 7,
        kind: ChatMessage.voiceKind,
        from: 'p_2',
        name: 'Mia',
        atMs: 1700000000000,
        text: voice.text,
        nonce: 'abc_123',
      );
      expect(other, isNot(voice));
      expect(other.hashCode, isNot(voice.hashCode));
    });

    test('a backlog with a voice message and the voice kind', () {
      final welcome =
          _roundTrip(
                WelcomeMessage(
                  sessionId: 's',
                  sessionName: 'n',
                  selfPeerId: 'p_1',
                  snapshot: _idle(),
                  chat: ChatBacklog(
                    kinds: const {ChatMessage.textKind, ChatMessage.voiceKind},
                    messages: [voice],
                  ),
                ),
              )
              as WelcomeMessage;
      expect(welcome.chat!.kinds, {'text', 'voice'});
      expect(welcome.chat!.messages.single, voice);
    });
  });

  group('ChatText voice fallback (§6.8)', () {
    test('rounds to the nearest second, at least one', () {
      expect(ChatText.voiceFallback(400000), 'Voice message (0:01)');
      expect(ChatText.voiceFallback(12500000), 'Voice message (0:13)');
      expect(ChatText.voiceFallback(119600000), 'Voice message (2:00)');
      expect(ChatText.voiceFallback(121000000), 'Voice message (2:01)');
      expect(ChatText.voiceFallback(12400000), 'Voice message (0:12)');
      expect(ChatText.voiceFallback(0), 'Voice message (0:01)');
      expect(ChatText.voiceFallback(-3), 'Voice message (0:01)');
    });

    test('clipSeconds and clipDuration', () {
      expect(ChatText.clipSeconds(1), 1);
      expect(ChatText.clipSeconds(1499999), 1);
      expect(ChatText.clipSeconds(1500000), 2);
      expect(ChatText.clipSeconds(59500000), 60);
      expect(ChatText.clipDuration(59500000), '1:00');
      expect(ChatText.clipDuration(9000000), '0:09');
      expect(ChatText.clipDuration(3665000000), '61:05');
    });
  });

  group('PeerInfo.formerPeerIds (§3.2)', () {
    test('round-trips; omitted when empty', () {
      const peer = PeerInfo(
        peerId: 'p_5',
        clientName: 'Mia',
        clientKind: 'flutter',
        formerPeerIds: ['p_1', 'p_3'],
      );
      final back =
          _roundTrip(const PeerJoinedMessage(peer: peer)) as PeerJoinedMessage;
      expect(back.peer, peer);
      expect(back.peer.formerPeerIds, ['p_1', 'p_3']);
      expect(_wire(const PeerJoinedMessage(peer: peer))['peer'], {
        'peerId': 'p_5',
        'clientName': 'Mia',
        'clientKind': 'flutter',
        'formerPeerIds': ['p_1', 'p_3'],
      });
      const fresh = PeerInfo(peerId: 'p_1', clientName: 'a', clientKind: 'b');
      expect(fresh.toJson().containsKey('formerPeerIds'), isFalse);
      expect(fresh, isNot(peer));
    });

    test('absent or not a list reads as none', () {
      expect(PeerInfo.fromJson(const {'peerId': 'p_1'}).formerPeerIds, isEmpty);
      expect(
        PeerInfo.fromJson(const {
          'peerId': 'p_1',
          'formerPeerIds': 'p_0',
        }).formerPeerIds,
        isEmpty,
      );
    });

    test('keeps the 8 newest of strings that fit, oldest first', () {
      final ids = [for (var i = 1; i <= 12; i++) 'p_$i'];
      final peer = PeerInfo.fromJson({'peerId': 'p_20', 'formerPeerIds': ids});
      expect(peer.formerPeerIds, ids.sublist(4));
      expect(peer.formerPeerIds, hasLength(PeerInfo.maxFormerPeerIds));
    });

    test('drops non-strings, empties, repeats, its own id and "host"', () {
      final peer = PeerInfo.fromJson({
        'peerId': 'p_9',
        'formerPeerIds': [1, '', 'p_1', null, 'p_9', 'host', 'p_1', 'p_2'],
      });
      expect(peer.formerPeerIds, ['p_1', 'p_2']);
    });

    test('rides welcome.peers too', () {
      final welcome =
          _decode(
                'welcome',
                _welcomeJson({
                  'peers': [
                    {
                      'peerId': 'p_4',
                      'clientName': 'Theo',
                      'clientKind': 'web',
                      'formerPeerIds': ['p_2'],
                    },
                    {'clientName': 'no id'},
                  ],
                }),
              )
              as WelcomeMessage;
      expect(welcome.peers.single.formerPeerIds, ['p_2']);
    });
  });

  group('TalkInfo and Talker (§6.9)', () {
    const info = TalkInfo(
      talkers: [
        Talker(peerId: 'p_2', streamId: 3),
        Talker(peerId: 'host', streamId: 4),
      ],
    );

    test('defaults are the 1.5 shape', () {
      const d = TalkInfo();
      expect(d.codecs, [TalkCodec.imaAdpcm]);
      expect(d.sampleRate, 16000);
      expect(d.frameSamples, 640);
      expect(d.delayMs, 400);
      expect(d.maxTalkers, 2);
      expect(d.maxHoldMs, 60000);
      expect(d.talkers, isEmpty);
    });

    test('round-trips', () {
      expect(info.toJson(), {
        'codecs': [1],
        'sampleRate': 16000,
        'frameSamples': 640,
        'delayMs': 400,
        'maxTalkers': 2,
        'maxHoldMs': 60000,
        'talkers': [
          {'peerId': 'p_2', 'streamId': 3},
          {'peerId': 'host', 'streamId': 4},
        ],
      });
      final back = TalkInfo.fromJson(
        jsonDecode(jsonEncode(info.toJson())) as Map<String, Object?>,
      );
      expect(back, info);
      expect(back.hashCode, info.hashCode);
      const custom = TalkInfo(
        codecs: [1, 2],
        sampleRate: 24000,
        frameSamples: 960,
        delayMs: 250,
        maxTalkers: 3,
        maxHoldMs: 30000,
      );
      expect(TalkInfo.fromJson(custom.toJson()), custom);
      expect(custom, isNot(info));
    });

    test('delayMs: absent or outside 100–2000 → 400', () {
      int delay(Object? v) => TalkInfo.fromJson({'delayMs': ?v}).delayMs;
      expect(delay(null), 400);
      expect(delay(99), 400);
      expect(delay(100), 100);
      expect(delay(2000), 2000);
      expect(delay(2001), 400);
      expect(delay(-1), 400);
      expect(delay('300'), 400);
      expect(delay(300.0), 400);
      expect(delay(250), 250);
    });

    test('everything else falls back to its default; never throws', () {
      final odd = TalkInfo.fromJson(const {
        'codecs': [0, 1, 'x', 256, 2, 1.5],
        'sampleRate': 0,
        'frameSamples': 70000,
        'maxTalkers': -1,
        'maxHoldMs': 'long',
        'talkers': [
          {'peerId': 'p_1', 'streamId': 1},
          {'peerId': '', 'streamId': 2},
          {'peerId': 'p_3', 'streamId': 0},
          {'peerId': 'p_4', 'streamId': 0x100000000},
          {'peerId': 'p_5', 'streamId': '6'},
          {'streamId': 7},
          'p_8',
          {'peerId': 'p_9', 'streamId': 0xFFFFFFFF},
        ],
      });
      expect(odd.codecs, [1, 2]);
      expect(odd.sampleRate, 16000);
      expect(odd.frameSamples, 640);
      expect(odd.maxTalkers, 2);
      expect(odd.maxHoldMs, 60000);
      expect(odd.talkers, const [
        Talker(peerId: 'p_1', streamId: 1),
        Talker(peerId: 'p_9', streamId: 0xFFFFFFFF),
      ]);
      expect(TalkInfo.fromJson(const {}), const TalkInfo());
      expect(TalkInfo.fromJson(const {'codecs': 'all'}).codecs, [1]);
      expect(TalkInfo.fromJson(const {'codecs': []}).codecs, isEmpty);
    });

    test('copyWith replaces the floor only', () {
      final floor = info.copyWith(talkers: const []);
      expect(floor.talkers, isEmpty);
      expect(floor.delayMs, info.delayMs);
      expect(info.copyWith(), info);
    });
  });

  group('WelcomeMessage 1.5 fields', () {
    test('talk, reports and voiceKey round-trip', () {
      final welcome = WelcomeMessage(
        sessionId: 's',
        sessionName: 'n',
        selfPeerId: 'p_1',
        uploadKey: 'u1',
        voiceKey: 'v1',
        snapshot: _idle(),
        talk: const TalkInfo(talkers: [Talker(peerId: 'p_2', streamId: 1)]),
        reports: true,
      );
      final wire = _wire(welcome);
      expect(wire['you'], {
        'peerId': 'p_1',
        'uploadKey': 'u1',
        'voiceKey': 'v1',
      });
      expect(wire['reports'], true);
      expect((wire['talk'] as Map)['delayMs'], 400);
      final back = _roundTrip(welcome) as WelcomeMessage;
      expect(back.voiceKey, 'v1');
      expect(back.uploadKey, 'u1');
      expect(back.reports, isTrue);
      expect(back.talk, welcome.talk);
    });

    test('absent: no talk, no reports, no voiceKey (a 1.4 host); none '
        'written', () {
      final welcome = WelcomeMessage(
        sessionId: 's',
        sessionName: 'n',
        selfPeerId: 'p_1',
        snapshot: _idle(),
      );
      final wire = _wire(welcome);
      expect(wire.containsKey('talk'), isFalse);
      expect(wire.containsKey('reports'), isFalse);
      expect((wire['you'] as Map).containsKey('voiceKey'), isFalse);
      final back = _decode('welcome', _welcomeJson({})) as WelcomeMessage;
      expect(back.talk, isNull);
      expect(back.reports, isFalse);
      expect(back.voiceKey, isNull);
    });

    test('mistyped fields read as absent, never fail the welcome', () {
      final back =
          _decode(
                'welcome',
                _welcomeJson({
                  'you': {'peerId': 'p_1', 'voiceKey': 7},
                  'talk': true,
                  'reports': 'yes',
                }),
              )
              as WelcomeMessage;
      expect(back.talk, isNull);
      expect(back.reports, isFalse);
      expect(back.voiceKey, isNull);
      final empty =
          _decode(
                'welcome',
                _welcomeJson({
                  'you': {'peerId': 'p_1', 'voiceKey': ''},
                  'talk': <String, Object?>{},
                }),
              )
              as WelcomeMessage;
      expect(empty.voiceKey, isNull);
      expect(empty.talk, const TalkInfo());
    });
  });

  group('RequestMessage 1.5 fields', () {
    test('new actions have their wire names', () {
      expect(RequestAction.talkStart.wire, 'talk_start');
      expect(RequestAction.talkStop.wire, 'talk_stop');
      expect(RequestAction.report.wire, 'report');
      for (final action in [
        RequestAction.talkStart,
        RequestAction.talkStop,
        RequestAction.report,
      ]) {
        expect(RequestAction.fromWire(action.wire), action);
      }
    });

    test('voice chat_send carries media', () {
      const request = RequestMessage(
        action: RequestAction.chatSend,
        chatKind: ChatMessage.voiceKind,
        chatMediaId: 'cm_0123456789ab',
        nonce: 'n1',
      );
      expect(_wire(request), {
        'action': 'chat_send',
        'kind': 'voice',
        'nonce': 'n1',
        'media': 'cm_0123456789ab',
      });
      final back = _roundTrip(request) as RequestMessage;
      expect(back.chatMediaId, 'cm_0123456789ab');
      expect(back.chatKind, 'voice');
      expect(back.nonce, 'n1');
    });

    test('talk_start carries a nonce, talk_stop nothing', () {
      expect(
        _wire(
          const RequestMessage(action: RequestAction.talkStart, nonce: 'n2'),
        ),
        {'action': 'talk_start', 'nonce': 'n2'},
      );
      expect(_wire(const RequestMessage(action: RequestAction.talkStop)), {
        'action': 'talk_stop',
      });
      final back =
          _roundTrip(
                const RequestMessage(
                  action: RequestAction.talkStart,
                  nonce: 'n2',
                ),
              )
              as RequestMessage;
      expect(back.action, RequestAction.talkStart);
      expect(back.nonce, 'n2');
    });

    test('report of a message and of a person', () {
      const ofMessage = RequestMessage(
        action: RequestAction.report,
        chatId: 12,
        reportReason: JamReportReason.spam,
        nonce: 'r1',
      );
      expect(_wire(ofMessage), {
        'action': 'report',
        'nonce': 'r1',
        'chatId': 12,
        'reason': 'spam',
      });
      final m = _roundTrip(ofMessage) as RequestMessage;
      expect(m.chatId, 12);
      expect(m.reportReason, JamReportReason.spam);
      const ofPeer = RequestMessage(
        action: RequestAction.report,
        targetPeerId: 'p_3',
        reportReason: JamReportReason.abuse,
        nonce: 'r2',
      );
      expect(_wire(ofPeer)['peerId'], 'p_3');
      final p = _roundTrip(ofPeer) as RequestMessage;
      expect(p.targetPeerId, 'p_3');
      expect(p.reportReason, JamReportReason.abuse);
    });

    test('report reason: unknown → other, absent → null', () {
      RequestMessage decode(Map<String, Object?> extra) =>
          _decode('request', {'action': 'report', 'nonce': 'r', ...extra})
              as RequestMessage;
      expect(
        decode({'reason': 'harassment'}).reportReason,
        JamReportReason.other,
      );
      expect(decode({'reason': 3}).reportReason, JamReportReason.other);
      expect(decode({'reason': 'other'}).reportReason, JamReportReason.other);
      expect(decode({'reason': 'abuse'}).reportReason, JamReportReason.abuse);
      expect(decode({}).reportReason, isNull);
      expect(JamReportReason.fromWire(null), JamReportReason.other);
      expect(JamReportReason.fromWire('SPAM'), JamReportReason.other);
      expect(
        [for (final r in JamReportReason.values) r.wire],
        ['spam', 'abuse', 'other'],
      );
    });

    test('mistyped 1.5 fields cost the field, not the request', () {
      final back =
          _decode('request', {
                'action': 'report',
                'media': 5,
                'peerId': ['p_1'],
                'chatId': '4',
              })
              as RequestMessage;
      expect(back.action, RequestAction.report);
      expect(back.chatMediaId, isNull);
      expect(back.targetPeerId, isNull);
      expect(back.chatId, isNull);
      final empty =
          _decode('request', {'action': 'report', 'peerId': '', 'media': ''})
              as RequestMessage;
      expect(empty.targetPeerId, isNull);
      expect(empty.chatMediaId, isNull);
    });
  });

  group('new message types through MessageCodec', () {
    test('talk', () {
      const talk = TalkMessage(
        talkers: [
          Talker(peerId: 'p_1', streamId: 5),
          Talker(peerId: 'host', streamId: 6),
        ],
      );
      expect(_wire(talk), {
        'talkers': [
          {'peerId': 'p_1', 'streamId': 5},
          {'peerId': 'host', 'streamId': 6},
        ],
      });
      final back = _roundTrip(talk) as TalkMessage;
      expect(back.talkers, talk.talkers);
      // An empty floor, a missing list, and bad entries.
      expect((_decode('talk', {}) as TalkMessage).talkers, isEmpty);
      expect(
        (_decode('talk', {
                  'talkers': [
                    {'peerId': 'p_1', 'streamId': 5},
                    {'peerId': 'p_2'},
                    7,
                  ],
                })
                as TalkMessage)
            .talkers,
        const [Talker(peerId: 'p_1', streamId: 5)],
      );
    });

    test('report_received', () {
      const ack = ReportReceivedMessage(nonce: 'r1');
      expect(_wire(ack), {'nonce': 'r1'});
      expect((_roundTrip(ack) as ReportReceivedMessage).nonce, 'r1');
      expect(
        () => _decode('report_received', {}),
        throwsA(isA<ProtocolException>()),
      );
    });

    test('voice_hello', () {
      const hello = VoiceHelloMessage(key: 'k1');
      expect(_wire(hello), {'key': 'k1'});
      expect((_roundTrip(hello) as VoiceHelloMessage).key, 'k1');
      expect(
        () => _decode('voice_hello', {'key': 4}),
        throwsA(isA<ProtocolException>()),
      );
    });

    test('voice_ready', () {
      const ready = VoiceReadyMessage(
        streams: [Talker(peerId: 'p_2', streamId: 9)],
      );
      expect(_wire(ready), {
        'streams': [
          {'peerId': 'p_2', 'streamId': 9},
        ],
      });
      expect((_roundTrip(ready) as VoiceReadyMessage).streams, ready.streams);
      expect(
        (_decode('voice_ready', {'streams': 'x'}) as VoiceReadyMessage).streams,
        isEmpty,
      );
    });

    test('voice_stream', () {
      const stream = VoiceStreamMessage(
        stream: Talker(peerId: 'p_2', streamId: 9),
      );
      expect(_wire(stream), {'peerId': 'p_2', 'streamId': 9});
      expect((_roundTrip(stream) as VoiceStreamMessage).stream, stream.stream);
      for (final bad in <Map<String, Object?>>[
        {},
        {'peerId': 'p_2'},
        {'peerId': 'p_2', 'streamId': 0},
        {'peerId': 7, 'streamId': 1},
      ]) {
        expect(
          () => _decode('voice_stream', bad),
          throwsA(isA<ProtocolException>()),
          reason: '$bad',
        );
      }
    });

    test('media_gone with a nonce', () {
      const error = ErrorMessage(code: ErrorCode.mediaGone, nonce: 'n1');
      final back = _roundTrip(error) as ErrorMessage;
      expect(back.code, ErrorCode.mediaGone);
      expect(back.nonce, 'n1');
      expect(back.fatal, isFalse);
    });

    test('a 1.4 decoder meets nothing it must understand: unknown fields '
        'in known payloads are ignored', () {
      final joined =
          _decode('peer_joined', {
                'peer': {
                  'peerId': 'p_1',
                  'formerPeerIds': ['p_0'],
                  'future': 1,
                },
              })
              as PeerJoinedMessage;
      expect(joined.peer.formerPeerIds, ['p_0']);
      final perms =
          _decode('permissions', {
                'rev': 1,
                'policy': {...JamPolicy.jam.toJson(), 'sendPhotos': true},
              })
              as PermissionsMessage;
      expect(perms.permissions.policy, JamPolicy.jam);
    });
  });

  group('JamChatLog voice sends (§6.8)', () {
    test('a voice pending carries media; setMedia replaces it', () {
      final log = JamChatLog()
        ..applyWelcome(
          const ChatBacklog(kinds: {'text', 'voice'}),
          selfPeerId: 'p_1',
        );
      final pending = log.enqueue(
        nonce: 'v1',
        text: '',
        kind: ChatMessage.voiceKind,
        createdAtMs: 1,
      );
      expect(pending.kind, 'voice');
      expect(pending.media, isNull);
      expect(log.setMedia('v1', _media), isTrue);
      expect(log.pendingByNonce('v1')!.media, _media);
      expect(log.setMedia('nope', _media), isFalse);

      // Failed, then re-enqueued: kept, and a re-upload's media replaces.
      log.markTransmitted('v1');
      log.markFailed('v1');
      const again = ChatAttachment(
        id: 'cm_aaaaaaaaaaaa',
        mime: 'audio/mp4',
        sizeBytes: 10,
        durationUs: 1000000,
      );
      final resent = log.enqueue(
        nonce: 'v1',
        text: 'ignored',
        createdAtMs: 9,
        media: again,
      );
      expect(resent.failed, isFalse);
      expect(resent.kind, 'voice');
      expect(resent.text, '');
      expect(resent.media, again);
      expect(resent.transmissions, 1);
      // Re-enqueued without media: the held one stays.
      log.markFailed('v1');
      expect(log.enqueue(nonce: 'v1', text: '', createdAtMs: 9).media, again);
      // Other state transitions keep media.
      log.markTransmitted('v1');
      expect(log.pendingByNonce('v1')!.media, again);
      log.failAll();
      expect(log.pendingByNonce('v1')!.media, again);
    });

    test('the echo settles the voice send; the message keeps its media', () {
      final log = JamChatLog()
        ..applyWelcome(
          const ChatBacklog(kinds: {'text', 'voice'}),
          selfPeerId: 'p_1',
        )
        ..enqueue(
          nonce: 'v1',
          text: '',
          kind: ChatMessage.voiceKind,
          createdAtMs: 1,
          media: _media,
        );
      final echo = ChatMessage(
        id: 1,
        kind: ChatMessage.voiceKind,
        from: 'p_1',
        text: ChatText.voiceFallback(_media.durationUs),
        nonce: 'v1',
        media: _media,
      );
      expect(log.applyPosted(echo), isTrue);
      expect(log.outbox, isEmpty);
      expect(log.isOwnSend(log.messages.single), isTrue);
      expect(log.messages.single.media, _media);
      // A re-credit keeps the media.
      log.applyRecredit(['p_1'], 'p_7');
      expect(log.messages.single.from, 'p_7');
      expect(log.messages.single.media, _media);
    });
  });
}
