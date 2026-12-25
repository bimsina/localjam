/// The offensive-word filter of the room chat (PROTOCOL.md §6.7): strong
/// profanity and slurs are masked before a message is posted, and again
/// where one from a host without the filter is shown.
///
/// It is a word list, not a judge of meaning: it catches the plain spelling
/// and the usual disguises ("sh1t", "fuuuck"), and leaves alone the words
/// that are as often innocent (a "Dick", a "cockpit"). Reporting, blocking
/// and the host's switches (§6.10, §5.6) are for everything else.
library;

/// Masks offensive words in chat text.
abstract final class ChatFilter {
  /// [text] with every offensive word cut to its first character and
  /// asterisks ("f***"). Everything else, spacing and length included, is
  /// unchanged, so a text within the §6.7 caps stays within them, and
  /// masking twice changes nothing more.
  static String mask(String text) => text.replaceAllMapped(_token, (match) {
    final token = match[0]!;
    // "!" stands in for an "i" inside a word and is punctuation around it.
    var start = 0;
    var end = token.length;
    while (start < end && token[start] == '!') {
      start++;
    }
    while (end > start && token[end - 1] == '!') {
      end--;
    }
    final word = token.substring(start, end);
    if (!_isOffensive(word)) return token;
    return token.substring(0, start) +
        word[0] +
        '*' * (word.length - 1) +
        token.substring(end);
  });

  /// A run of letters, digits and the symbols that pass for letters. No
  /// lookbehind: older Safari, where the browser guest runs, has none.
  static final RegExp _token = RegExp(r'[\p{L}\p{N}@$!]+', unicode: true);

  /// Three or more of one character in a row.
  static final RegExp _stretched = RegExp(r'(.)\1{2,}');

  static const Map<String, String> _lookalikes = {
    '0': 'o',
    '1': 'i',
    '3': 'e',
    '4': 'a',
    '5': 's',
    '7': 't',
    '@': 'a',
    r'$': 's',
    '!': 'i',
  };

  static bool _isOffensive(String word) {
    if (word.length < 3) return false;
    final plain = word.toLowerCase().split('').map((c) {
      return _lookalikes[c] ?? c;
    }).join();
    if (_words.contains(plain)) return true;
    // "fuuuck" is one letter stretched, "niggggger" a double one.
    return _words.contains(plain.replaceAllMapped(_stretched, (m) => m[1]!)) ||
        _words.contains(plain.replaceAllMapped(_stretched, (m) => m[1]! * 2));
  }

  /// Whole words, lower case, inflections spelled out: a substring match
  /// would mask "Scunthorpe".
  static const Set<String> _words = {
    // Profanity.
    'fuck', 'fucks', 'fucked', 'fucker', 'fuckers', 'fuckin', 'fucking', //
    'fuckface', 'fuckhead', 'fuckwit', 'motherfucker', 'motherfuckers',
    'motherfucking', 'fck', 'fcking', 'fuk', 'fuking',
    'shit', 'shits', 'shitty', 'shitting', 'shithead', 'bullshit',
    'asshole', 'assholes', 'arsehole', 'arseholes', 'dickhead', 'dickheads',
    'bitch', 'bitches', 'bitching', 'bastard', 'bastards',
    'cunt', 'cunts', 'twat', 'twats', 'wanker', 'wankers',
    'whore', 'whores', 'slut', 'sluts', 'slutty',
    // Sexual.
    'cocksucker', 'cocksuckers', 'blowjob', 'blowjobs', 'handjob', 'cumshot',
    'pussy', 'pussies', 'porn', 'porno', 'dildo', 'rape', 'rapist',
    // Slurs.
    'nigger', 'niggers', 'nigga', 'niggas', 'faggot', 'faggots', 'fag',
    'fags', 'dyke', 'dykes', 'tranny', 'trannies', 'shemale', 'retard',
    'retards', 'retarded', 'kike', 'kikes', 'spic', 'spics', 'chink',
    'chinks', 'gook', 'gooks', 'wetback', 'wetbacks', 'paki', 'pakis',
    'raghead', 'ragheads', 'towelhead', 'towelheads',
    // Telling someone to hurt themselves.
    'kys',
  };
}
