/// The room chat's wire shapes, text rules and client state machine
/// (PROTOCOL.md §6.7, protocol 1.4).
library;

import 'dart:convert';
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:localjam_core/localjam_core.dart';
import 'package:test/test.dart';

const _codec = MessageCodec();

Message _roundTrip(Message message) =>
    _codec.decode(_codec.encode(message, seq: 1)).message;

Map<String, Object?> _wire(Message message) =>
    (jsonDecode(_codec.encode(message, seq: 1)) as Map)['payload']
        as Map<String, Object?>;

ChatMessage _m(int id, {String from = 'p_1', String? nonce, String? text}) =>
    ChatMessage(
      id: id,
      from: from,
      name: 'N$id',
      atMs: 1700000000000 + id,
      text: text ?? 'm$id',
      nonce: nonce,
    );

void main() {
  group('ChatText.normalize', () {
    final cases = <String, (String, String)>{
      'CR LF and lone CR become LF': ('a\r\nb\rc\n\rd', 'a\nb\nc\n\nd'),
      'TAB becomes a space': ('a\tb', 'a b'),
      'C0 controls go, LF stays': ('a\u0000b\u0007c\u001bd\ne', 'abcd\ne'),
      'DEL and C1 controls go': ('a\u007fb\u0080c\u0085d\u009fe', 'abcde'),
      'bidi embedding, override and isolate controls go': (
        'a\u202ab\u202bc\u202cd\u202de\u202ef\u2066g\u2067h\u2068i\u2069j',
        'abcdefghij',
      ),
      'BOM goes': ('\ufeffhi\ufeff there', 'hi there'),
      'other format characters stay (ZWJ, LRM)': (
        'a\u200db\u200ec',
        'a\u200db\u200ec',
      ),
      'a lone high surrogate becomes U+FFFD': ('a\ud83db', 'a�b'),
      'a lone low surrogate becomes U+FFFD': ('a\ude00b', 'a�b'),
      'a trailing lone surrogate becomes U+FFFD': ('ab\ud83d', 'ab�'),
      'a real pair stays': ('a\u{1F600}b', 'a\u{1F600}b'),
      'three or more LFs become two': ('a\n\n\nb\n\n\n\n\nc', 'a\n\nb\n\nc'),
      'a line of only whitespace is blank': ('a\n \n \n \nb', 'a\n\nb'),
      'one whitespace-only line becomes empty': ('a\n \t \nb', 'a\n\nb'),
      'Unicode whitespace counts (as String.trim says)': (
        'a\n\u00a0\u3000\n\u2003\n\u202f\u205f\u1680\nb',
        'a\n\nb',
      ),
      'a line with text keeps its spaces': ('a  \n  b', 'a  \n  b'),
      'a format character is not whitespace': (
        'a\n\u200b\n\nb',
        'a\n\u200b\n\nb',
      ),
      'CRs collapse after becoming LFs': ('a\r\n\r\n\r\nb', 'a\n\nb'),
      'trimmed both ends': ('  \n hi \n\t ', 'hi'),
      'controls between spaces trim as well': (' \u0000 hi \u0007 ', 'hi'),
      'empty after normalization': ('\u0000\t\r\n \u202e', ''),
      'plain text untouched': ('hello, world', 'hello, world'),
    };
    cases.forEach((name, c) {
      test(name, () => expect(ChatText.normalize(c.$1), c.$2));
    });

    test('blank lines are collapsed before the trim, both before the cap', () {
      expect(ChatText.normalize('\n\n\n\nhi\n\n\n'), 'hi');
    });

    test('past 20 lines every further LF becomes a space', () {
      final raw = List.generate(30, (i) => 'l$i').join('\n');
      final out = ChatText.normalize(raw);
      final lines = out.split('\n');
      expect(lines, hasLength(ChatText.maxLines));
      expect(lines.take(19), List.generate(19, (i) => 'l$i'));
      expect(lines.last, List.generate(11, (i) => 'l${i + 19}').join(' '));
    });

    test('exactly 20 lines are kept as they are', () {
      final raw = List.generate(20, (i) => 'l$i').join('\n');
      expect(ChatText.normalize(raw), raw);
    });

    test('blank lines count as lines for the cap', () {
      final raw = List.generate(15, (i) => 'l$i').join('\n\n');
      final out = ChatText.normalize(raw);
      expect('\n'.allMatches(out), hasLength(19));
    });

    test('cut at 500 characters', () {
      final out = ChatText.normalize('x' * 600);
      expect(out, 'x' * 500);
    });

    test('cut counts grapheme clusters: a ZWJ family is one', () {
      const family = '\u{1F468}\u200d\u{1F469}\u200d\u{1F467}'; // 18 bytes
      // 100 families = 1800 bytes, 100 characters: under both caps.
      expect(ChatText.normalize(family * 100), family * 100);
      // 120 = 2160 bytes: the byte cap cuts, after whole families.
      final out = ChatText.normalize(family * 120);
      expect(out, family * 111); // 111 × 18 = 1998 ≤ 2000.
      expect(utf8.encode(out).length, lessThanOrEqualTo(ChatText.maxBytes));
    });

    test('a cluster is never split at the 500-character cap', () {
      // 499 x, then e + combining acute (one cluster), then more.
      final raw = '${'x' * 499}étail';
      final out = ChatText.normalize(raw);
      expect(out.characters.length, 500);
      expect(out.endsWith('é'), isTrue);
      // Family emoji straddling the cap.
      const family = '\u{1F468}\u200d\u{1F469}\u200d\u{1F467}';
      final raw2 = '${'x' * 499}$family$family';
      final out2 = ChatText.normalize(raw2);
      expect(out2, '${'x' * 499}$family');
    });

    test('2,000-byte cap with 3- and 4-byte characters', () {
      // 3-byte: 500 × 3 = 1500 bytes; the character cap binds.
      expect(ChatText.normalize('€' * 600), '€' * 500);
      // 4-byte: 500 × 4 = 2000 bytes; both caps exactly.
      final emoji = '\u{1F600}' * 600;
      final out = ChatText.normalize(emoji);
      expect(out, '\u{1F600}' * 500);
      expect(utf8.encode(out).length, 2000);
      // A leading 'a': 1 + 4n bytes and 1 + n characters, both at 499.
      final mixed = ChatText.normalize('a${'\u{1F600}' * 600}');
      expect(mixed, 'a${'\u{1F600}' * 499}'); // 1 + 1996 = 1997 bytes.
    });

    test('trimmed again after the cut', () {
      final out = ChatText.normalize('${'x' * 499} yz');
      expect(out, 'x' * 499);
    });

    test('is idempotent', () {
      final rng = Random(7);
      const alphabet =
          'ab \n\r\t\u0000\u202e\u{1F600}é\ud83d€\u00a0\u3000\u0301';
      for (var i = 0; i < 200; i++) {
        final raw = String.fromCharCodes([
          for (var j = 0; j < rng.nextInt(700); j++)
            alphabet.codeUnitAt(rng.nextInt(alphabet.length)),
        ]);
        final once = ChatText.normalize(raw);
        expect(ChatText.normalize(once), once);
        expect(once.characters.length, lessThanOrEqualTo(500));
        expect(utf8.encode(once).length, lessThanOrEqualTo(2000));
        expect('\n'.allMatches(once).length, lessThan(20));
      }
    });
  });

  group('ChatText.normalizeName', () {
    test('trimmed; short names untouched, controls and all', () {
      expect(ChatText.normalizeName('  Mia  '), 'Mia');
      expect(ChatText.normalizeName(''), '');
      expect(ChatText.normalizeName('a\u202eb'), 'a\u202eb');
    });

    test('cut at 64 characters, never inside a cluster', () {
      expect(ChatText.normalizeName('x' * 15000), 'x' * 64);
      const family = '\u{1F468}\u200d\u{1F469}\u200d\u{1F467}'; // 18 bytes
      final out = ChatText.normalizeName('${'x' * 63}$family$family');
      expect(out, '${'x' * 63}$family');
    });

    test('cut at 256 bytes, and trimmed again', () {
      // 4-byte characters: 64 × 4 = 256, both caps exactly.
      expect(ChatText.normalizeName('\u{1F600}' * 100), '\u{1F600}' * 64);
      // One cluster of many combining marks: the byte cap binds.
      final heavy = 'e${'\u0301' * 200}'; // 1 + 400 bytes, one cluster.
      expect(ChatText.normalizeName('ab $heavy'), 'ab');
      for (final raw in ['x' * 15000, '€' * 300, heavy * 3]) {
        final out = ChatText.normalizeName(raw);
        expect(out.characters.length, lessThanOrEqualTo(64));
        expect(utf8.encode(out).length, lessThanOrEqualTo(256));
      }
    });
  });

  group('ChatText.charactersLeft', () {
    test('counts down to the cap and below', () {
      expect(ChatText.charactersLeft(''), 500);
      expect(ChatText.charactersLeft('hello'), 495);
      expect(ChatText.charactersLeft('x' * 450), 50);
      expect(ChatText.charactersLeft('x' * 500), 0);
      expect(ChatText.charactersLeft('x' * 510), -10);
    });

    test('counts after normalization', () {
      expect(ChatText.charactersLeft('  hi\u0000\r\n'), 498);
    });

    test('a long emoji sequence nears the byte cap first', () {
      const family = '\u{1F468}\u200d\u{1F469}\u200d\u{1F467}'; // 18 bytes
      // 100 families: 1800 bytes, 200 left = 50 four-byte characters.
      expect(ChatText.charactersLeft(family * 100), 50);
      expect(ChatText.charactersLeft(family * 112), lessThanOrEqualTo(0));
    });
  });

  group('nonces', () {
    test('validity', () {
      expect(ChatText.isValidNonce('a'), isTrue);
      expect(ChatText.isValidNonce('A-z_09'), isTrue);
      expect(ChatText.isValidNonce('x' * 64), isTrue);
      expect(ChatText.isValidNonce('x' * 65), isFalse);
      expect(ChatText.isValidNonce(''), isFalse);
      expect(ChatText.isValidNonce('has space'), isFalse);
      expect(ChatText.isValidNonce('a+b'), isFalse);
      expect(ChatText.isValidNonce('é'), isFalse);
    });

    test('newNonce is 22 base64url characters and valid', () {
      final seen = <String>{};
      for (var i = 0; i < 50; i++) {
        final nonce = ChatText.newNonce();
        expect(nonce, hasLength(22));
        expect(ChatText.isValidNonce(nonce), isTrue);
        seen.add(nonce);
      }
      expect(seen, hasLength(50));
      expect(ChatText.newNonce(Random(1)), ChatText.newNonce(Random(1)));
    });
  });

  group('wire shapes', () {
    test('ChatMessage round-trips, optional fields omitted when null', () {
      const full = ChatMessage(
        id: 12,
        from: 'p_3',
        name: 'Mia',
        atMs: 1732800000000,
        text: 'hello',
        nonce: 'abc',
      );
      expect(ChatMessage.fromJson(full.toJson()), full);
      expect(full.toJson(), {
        'id': 12,
        'kind': 'text',
        'from': 'p_3',
        'name': 'Mia',
        'at': 1732800000000,
        'text': 'hello',
        'nonce': 'abc',
      });
      const bare = ChatMessage(id: 1, kind: 'voice', from: 'host');
      expect(bare.toJson(), {
        'id': 1,
        'kind': 'voice',
        'from': 'host',
        'name': '',
      });
      expect(ChatMessage.fromJson(bare.toJson()), bare);
      expect(full.copyWith(from: 'p_9').from, 'p_9');
      expect(full.copyWith(from: 'p_9').text, 'hello');
    });

    test('tolerant decode: misfits throw, optional misfits read absent', () {
      expect(ChatMessage.tryFromJson({'from': 'p_1', 'text': 'x'}), isNull);
      expect(
        ChatMessage.tryFromJson({'id': 0, 'from': 'p_1', 'text': 'x'}),
        isNull,
      );
      expect(
        ChatMessage.tryFromJson({'id': 1.5, 'from': 'p_1', 'text': 'x'}),
        isNull,
      );
      expect(ChatMessage.tryFromJson({'id': 1, 'text': 'x'}), isNull);
      expect(
        ChatMessage.tryFromJson({'id': 1, 'from': 'p_1', 'kind': 'text'}),
        isNull,
      );
      // No kind = text.
      expect(ChatMessage.tryFromJson({'id': 1, 'from': 'p_1'}), isNull);
      final lenient = ChatMessage.fromJson({
        'id': 4,
        'from': 'p_1',
        'text': 'x',
        'name': 7,
        'at': '9:41',
        'nonce': 'not valid!',
        'future': {'field': true},
      });
      expect(lenient.name, '');
      expect(lenient.atMs, isNull);
      expect(lenient.nonce, isNull);
      expect(lenient.kind, 'text');
      // An unknown kind is kept, with or without a fallback.
      final voice = ChatMessage.fromJson({
        'id': 5,
        'kind': 'voice',
        'from': 'p_2',
        'text': 'Voice message',
      });
      expect(voice.isText, isFalse);
      expect(voice.text, 'Voice message');
      expect(
        ChatMessage.fromJson({'id': 6, 'kind': 'voice', 'from': 'p_2'}).text,
        isNull,
      );
    });

    test('ChatBacklog: defaults, dropped misfits, unknown kinds', () {
      final backlog = ChatBacklog.fromJson({
        'kinds': ['text', 'voice', 3],
        'messages': [
          _m(1).toJson(),
          {'id': -1, 'from': 'p_1', 'text': 'bad'},
          'not a map',
          {'id': 3, 'kind': 'sticker', 'from': 'p_2'},
          _m(4).toJson(),
        ],
      });
      expect(backlog.kinds, {'text', 'voice'});
      expect(backlog.messages.map((m) => m.id), [1, 3, 4]);
      expect(backlog.messages[1].kind, 'sticker');
      final empty = ChatBacklog.fromJson(const {});
      expect(empty.kinds, {'text'});
      expect(empty.messages, isEmpty);
      final round = ChatBacklog.fromJson(
        ChatBacklog(messages: [_m(1), _m(2)]).toJson(),
      );
      expect(round.messages, [_m(1), _m(2)]);
    });

    test('the three broadcasts round-trip through the codec', () {
      final posted = _roundTrip(ChatPostedMessage(message: _m(7, nonce: 'n')));
      expect(posted, isA<ChatPostedMessage>());
      expect((posted as ChatPostedMessage).message, _m(7, nonce: 'n'));
      expect(_wire(ChatPostedMessage(message: _m(7)))['id'], 7);

      final removed = _roundTrip(const ChatRemovedMessage(ids: [3, 4]));
      expect((removed as ChatRemovedMessage).ids, [3, 4]);
      expect(removed.nonces, isEmpty);
      expect(_wire(const ChatRemovedMessage(ids: [3])), {
        'ids': [3],
      });
      // The answer to a repeated nonce whose message is gone.
      final answer = _roundTrip(
        const ChatRemovedMessage(ids: [3], nonces: ['n-1']),
      );
      expect((answer as ChatRemovedMessage).nonces, ['n-1']);
      expect(_wire(const ChatRemovedMessage(ids: [3], nonces: ['n-1'])), {
        'ids': [3],
        'nonces': ['n-1'],
      });

      final recredit = _roundTrip(
        const ChatRecreditMessage(from: ['p_1', 'p_2'], to: 'p_5'),
      );
      expect((recredit as ChatRecreditMessage).from, ['p_1', 'p_2']);
      expect(recredit.to, 'p_5');
    });

    test(
      'tolerant broadcasts: bad ids dropped; a misfit chat is malformed',
      () {
        final removed = _codec.decode(
          jsonEncode({
            'v': 1,
            'type': 'chat_removed',
            'seq': 1,
            'payload': {
              'ids': [1, 'x', -2, 0, 5],
            },
          }),
        );
        expect((removed.message as ChatRemovedMessage).ids, [1, 5]);
        final answer = _codec.decode(
          jsonEncode({
            'v': 1,
            'type': 'chat_removed',
            'seq': 1,
            'payload': {
              'ids': [1],
              'nonces': ['ok', 7, 'not valid!', ''],
            },
          }),
        );
        expect((answer.message as ChatRemovedMessage).nonces, ['ok']);
        expect(
          () => _codec.decode(
            jsonEncode({
              'v': 1,
              'type': 'chat',
              'seq': 1,
              'payload': {'id': 1},
            }),
          ),
          throwsA(isA<ProtocolException>()),
        );
        expect(
          () => _codec.decode(
            jsonEncode({
              'v': 1,
              'type': 'chat_recredit',
              'seq': 1,
              'payload': {
                'from': ['p_1'],
              },
            }),
          ),
          throwsA(isA<ProtocolException>()),
        );
      },
    );

    WelcomeMessage welcome({ChatBacklog? chat}) => WelcomeMessage(
      sessionId: 's',
      sessionName: 'n',
      selfPeerId: 'p_1',
      snapshot: PlaybackSnapshot.initial,
      chat: chat,
    );

    test('welcome.chat: absent means no chat, {} means chat with none', () {
      final without = _roundTrip(welcome()) as WelcomeMessage;
      expect(without.chat, isNull);
      expect(_wire(welcome()).containsKey('chat'), isFalse);

      final decoded = _codec.decode(
        jsonEncode({
          'v': 1,
          'type': 'welcome',
          'seq': 1,
          'payload': {..._wire(welcome()), 'chat': <String, Object?>{}},
        }),
      );
      final chat = (decoded.message as WelcomeMessage).chat;
      expect(chat, isNotNull);
      expect(chat!.kinds, {'text'});
      expect(chat.messages, isEmpty);

      final full =
          _roundTrip(welcome(chat: ChatBacklog(messages: [_m(1), _m(2)])))
              as WelcomeMessage;
      expect(full.chat!.messages, [_m(1), _m(2)]);
      expect(_wire(welcome(chat: const ChatBacklog()))['chat'], {
        'kinds': ['text'],
        'messages': <Object?>[],
      });
    });

    test('RequestMessage chat fields: written only when set', () {
      const send = RequestMessage(
        action: RequestAction.chatSend,
        text: 'hi',
        nonce: 'n1',
        chatKind: 'text',
      );
      expect(_wire(send), {
        'action': 'chat_send',
        'kind': 'text',
        'text': 'hi',
        'nonce': 'n1',
      });
      final decoded = _roundTrip(send) as RequestMessage;
      expect(decoded.action, RequestAction.chatSend);
      expect(decoded.text, 'hi');
      expect(decoded.nonce, 'n1');
      expect(decoded.chatKind, 'text');
      expect(decoded.chatId, isNull);

      const remove = RequestMessage(
        action: RequestAction.chatRemove,
        chatId: 4,
      );
      expect(_wire(remove), {'action': 'chat_remove', 'chatId': 4});
      expect((_roundTrip(remove) as RequestMessage).chatId, 4);

      expect(_wire(const RequestMessage(action: RequestAction.play)), {
        'action': 'play',
      });

      final mistyped = RequestMessage.fromPayload({
        'action': 'chat_send',
        'text': 5,
        'nonce': ['x'],
        'kind': false,
        'chatId': '4',
      });
      expect(mistyped.text, isNull);
      expect(mistyped.nonce, isNull);
      expect(mistyped.chatKind, isNull);
      expect(mistyped.chatId, isNull);
    });

    test('ErrorMessage.nonce: written only when set', () {
      const plain = ErrorMessage(code: ErrorCode.busy, message: 'slow');
      expect(_wire(plain).containsKey('nonce'), isFalse);
      expect((_roundTrip(plain) as ErrorMessage).nonce, isNull);
      const chat = ErrorMessage(code: ErrorCode.notAllowed, nonce: 'n7');
      expect(_wire(chat)['nonce'], 'n7');
      expect((_roundTrip(chat) as ErrorMessage).nonce, 'n7');
      expect(
        ErrorMessage.fromPayload({'code': 'busy', 'nonce': 7}).nonce,
        isNull,
      );
    });
  });

  group('JamChatLog', () {
    test('a first welcome holds the backlog and says it is supported', () {
      final log = JamChatLog();
      expect(log.supported, isFalse);
      log.applyWelcome(
        ChatBacklog(messages: [_m(2), _m(1)]),
        selfPeerId: 'p_1',
      );
      expect(log.supported, isTrue);
      expect(log.kinds, {'text'});
      expect(log.messages.map((m) => m.id), [1, 2]);
      expect(log.lastId, 2);
    });

    test('no welcome.chat: unsupported and empty', () {
      final log = JamChatLog()
        ..applyWelcome(ChatBacklog(messages: [_m(1)]), selfPeerId: 'p_1')
        ..applyWelcome(null, selfPeerId: 'p_1');
      expect(log.supported, isFalse);
      expect(log.messages, isEmpty);
    });

    test('rejoin merge: older than the window kept, removed dropped', () {
      final log = JamChatLog()
        ..applyWelcome(
          ChatBacklog(messages: [for (var i = 1; i <= 6; i++) _m(i)]),
          selfPeerId: 'p_1',
        );
      // While away: 1–3 evicted host-side, 5 removed, 7 and 8 posted.
      log.applyWelcome(
        ChatBacklog(messages: [_m(4), _m(6), _m(7), _m(8)]),
        selfPeerId: 'p_1',
      );
      expect(log.messages.map((m) => m.id), [1, 2, 3, 4, 6, 7, 8]);
    });

    test('rejoin merge: an empty backlog keeps none', () {
      final log = JamChatLog()
        ..applyWelcome(ChatBacklog(messages: [_m(1)]), selfPeerId: 'p_1')
        ..applyWelcome(const ChatBacklog(), selfPeerId: 'p_1');
      expect(log.messages, isEmpty);
    });

    test('posted: out of order inserted in id order, duplicates ignored', () {
      final log = JamChatLog()
        ..applyWelcome(const ChatBacklog(), selfPeerId: 'p_1');
      expect(log.applyPosted(_m(3)), isTrue);
      expect(log.applyPosted(_m(1)), isTrue);
      expect(log.applyPosted(_m(2)), isTrue);
      expect(log.applyPosted(_m(2)), isFalse);
      expect(log.messages.map((m) => m.id), [1, 2, 3]);
      expect(log.messageById(2), _m(2));
      expect(log.messageById(9), isNull);
    });

    test('capped: the oldest go', () {
      final log = JamChatLog(maxMessages: 3)
        ..applyWelcome(
          ChatBacklog(messages: [for (var i = 1; i <= 5; i++) _m(i)]),
          selfPeerId: 'p_1',
        );
      expect(log.messages.map((m) => m.id), [3, 4, 5]);
      log.applyPosted(_m(6));
      expect(log.messages.map((m) => m.id), [4, 5, 6]);
      // Older than anything kept, and no room: not held.
      expect(log.applyPosted(_m(1)), isFalse);
      expect(log.messages.map((m) => m.id), [4, 5, 6]);
    });

    test('removed and recredit', () {
      final log = JamChatLog()
        ..applyWelcome(
          ChatBacklog(
            messages: [
              _m(1),
              _m(2, from: 'p_2'),
              _m(3, from: 'p_3'),
            ],
          ),
          selfPeerId: 'p_9',
        );
      expect(log.applyRemoved([2, 42]), [2]);
      expect(log.applyRemoved([42]), isEmpty);
      expect(log.applyRecredit(['p_1', 'p_3'], 'p_7'), isTrue);
      expect(log.messages.map((m) => m.from), ['p_7', 'p_7']);
      expect(log.applyRecredit(['p_1'], 'p_7'), isFalse);
      expect(log.applyRecredit(['p_7'], 'p_7'), isFalse);
    });

    test('outbox: queued, settled by its echo, kept own after it', () {
      final log = JamChatLog()
        ..applyWelcome(const ChatBacklog(), selfPeerId: 'p_1');
      log.enqueue(nonce: 'a', text: 'one', createdAtMs: 1);
      log.enqueue(nonce: 'b', text: 'two', createdAtMs: 2);
      expect(log.outbox.map((p) => p.nonce), ['a', 'b']);
      // Someone else echoing my nonce does not settle it.
      log.applyPosted(_m(1, from: 'p_2', nonce: 'a'));
      expect(log.outbox, hasLength(2));
      expect(log.isOwnSend(log.messages.single), isFalse);
      log.applyPosted(_m(2, nonce: 'a'));
      expect(log.outbox.map((p) => p.nonce), ['b']);
      expect(log.isOwnSend(log.messageById(2)!), isTrue);
    });

    test('outbox: reconciled by nonce against a rejoin backlog', () {
      final log = JamChatLog()
        ..applyWelcome(const ChatBacklog(), selfPeerId: 'p_1');
      log.enqueue(nonce: 'a', text: 'one', createdAtMs: 1);
      log.enqueue(nonce: 'b', text: 'two', createdAtMs: 2);
      log.markTransmitted('a');
      log.markTransmitted('b');
      // Rejoined fresh as p_4; the host re-credited `a` already.
      log.applyWelcome(
        ChatBacklog(
          messages: [_m(1, from: 'p_4', nonce: 'a')],
        ),
        selfPeerId: 'p_4',
      );
      expect(log.outbox.map((p) => p.nonce), ['b']);
      expect(log.outbox.single.transmissions, 1);
      expect(log.isOwnSend(log.messages.single), isTrue);
      expect(log.ownPeerIds, {'p_1', 'p_4'});
    });

    test('outbox: a removal naming a nonce settles that send', () {
      final log = JamChatLog()
        ..applyWelcome(ChatBacklog(messages: [_m(1)]), selfPeerId: 'p_1');
      log.enqueue(nonce: 'a', text: 'one', createdAtMs: 1);
      log.enqueue(nonce: 'b', text: 'two', createdAtMs: 2);
      log.markFailed('a');
      // The host's answer to a repeat of `a`: posted as #7, gone since.
      expect(log.applyRemoved([7], nonces: ['a']), isEmpty);
      expect(log.outbox.map((p) => p.nonce), ['b']);
      expect(log.pendingByNonce('a'), isNull);
      // An id it held goes as for any removal.
      expect(log.applyRemoved([1], nonces: ['zz']), [1]);
      expect(log.outbox.map((p) => p.nonce), ['b']);
    });

    test('outbox: fail, retry keeps the nonce and text, discard, failAll', () {
      final log = JamChatLog()
        ..applyWelcome(const ChatBacklog(), selfPeerId: 'p_1');
      log.enqueue(nonce: 'a', text: 'one', createdAtMs: 1);
      expect(log.markFailed('a'), isTrue);
      expect(log.markFailed('a'), isFalse);
      expect(log.pendingByNonce('a')!.failed, isTrue);
      final again = log.enqueue(nonce: 'a', text: 'ignored', createdAtMs: 9);
      expect(again.failed, isFalse);
      expect(again.text, 'one');
      expect(again.createdAtMs, 1);
      expect(log.outbox, hasLength(1));
      log.enqueue(nonce: 'b', text: 'two', createdAtMs: 2);
      expect(log.failAll(), isTrue);
      expect(log.outbox.every((p) => p.failed), isTrue);
      expect(log.failAll(), isFalse);
      expect(log.discard('a'), isTrue);
      expect(log.discard('a'), isFalse);
      // A discarded send that already reached the host still reads as own.
      log.applyPosted(_m(5, nonce: 'a'));
      expect(log.isOwnSend(log.messageById(5)!), isTrue);
      log.clear();
      expect(log.supported, isFalse);
      expect(log.outbox, isEmpty);
    });
  });
}
