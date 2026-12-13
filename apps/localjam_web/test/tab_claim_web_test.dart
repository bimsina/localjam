/// The browser's half of "one listening tab" (tab_claim_web.dart): the
/// `localStorage` entry and its `storage` event. A browser fires that
/// event only in the *other* tabs of an origin, so the test plays the
/// other tab itself: it writes the entry and dispatches the event.
/// `flutter test --platform chrome test/tab_claim_web_test.dart`.
@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:localjam_web/src/tab_claim_web.dart';
import 'package:web/web.dart' as web;

/// Another tab of this browser writes [value] to the entry.
void otherTabWrites(String key, String value) {
  web.window.localStorage.setItem(key, value);
  web.window.dispatchEvent(
    web.StorageEvent(
      'storage',
      web.StorageEventInit(key: key, newValue: value),
    ),
  );
}

void main() {
  const key = BrowserTabClaim.key;
  setUp(() => web.window.localStorage.removeItem(key));

  test('a claim holds until another tab claims: that is heard, and a '
      'claim back takes it again', () async {
    final tab = BrowserTabClaim.open();
    expect(tab, isA<BrowserTabClaim>());
    var heard = 0;
    final sub = tab.claimedElsewhere.listen((_) => heard++);
    addTearDown(sub.cancel);

    // Before this tab claimed anything, nothing is held elsewhere.
    otherTabWrites(key, 'stale:1');
    await Future<void>.delayed(Duration.zero);
    expect(tab.heldElsewhere, isFalse);
    expect(heard, 0);

    tab.claim();
    expect(tab.heldElsewhere, isFalse);
    // Another key, or the storage cleared: no one claimed anything.
    otherTabWrites('flutter.localjam.displayName', 'Neon Walrus');
    web.window.localStorage.removeItem(key);
    web.window.dispatchEvent(
      web.StorageEvent('storage', web.StorageEventInit()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(heard, 0);
    expect(tab.heldElsewhere, isFalse);

    tab.claim();
    otherTabWrites(key, 'another:1');
    await Future<void>.delayed(Duration.zero);
    expect(tab.heldElsewhere, isTrue);
    expect(heard, 1);

    tab.claim();
    expect(tab.heldElsewhere, isFalse);
    expect(web.window.localStorage.getItem(key), isNot('another:1'));
  });

  test('two page loads of one browser: the later claim wins, every claim '
      'is a change', () {
    final a = BrowserTabClaim.open();
    final b = BrowserTabClaim.open();
    a.claim();
    b.claim();
    expect(a.heldElsewhere, isTrue);
    expect(b.heldElsewhere, isFalse);
    final before = web.window.localStorage.getItem(key);
    b.claim();
    expect(web.window.localStorage.getItem(key), isNot(before));
    a.claim();
    expect(a.heldElsewhere, isFalse);
    expect(b.heldElsewhere, isTrue);
  });
}
