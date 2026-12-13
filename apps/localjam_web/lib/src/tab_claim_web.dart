/// The browser's [TabClaim] (see tab_claim.dart): one `localStorage` entry
/// names the tab that last claimed the jam, and every other tab of the
/// origin hears a change to it as a `storage` event — the browser never
/// fires that event in the tab that wrote, and it works wherever
/// `localStorage` does, which is exactly where tabs share a `clientId`.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math';

import 'package:web/web.dart' as web;

import 'tab_claim.dart';

class BrowserTabClaim implements TabClaim {
  BrowserTabClaim._(this._tab);

  /// The entry. Its value is this page load's random id and a count, so
  /// every claim changes it (writing the same value fires no event).
  static const String key = 'localjam.listeningTab';

  /// This page's claim, or [TabClaim.none] when it cannot use
  /// `localStorage` (blocked site data throws): then its `clientId` is its
  /// own too, and there is nothing to agree on.
  static TabClaim open() {
    try {
      web.window.localStorage.getItem(key);
    } catch (_) {
      return TabClaim.none;
    }
    final random = Random();
    // 30 bits at a time: shifts and nextInt are 32-bit in JavaScript.
    final tab = List.generate(
      4,
      (_) => random.nextInt(0x3fffffff).toRadixString(36),
    ).join();
    final claim = BrowserTabClaim._(tab);
    web.window.addEventListener(
      'storage',
      (web.StorageEvent event) {
        // Our entry, or the whole storage cleared (no key).
        if (event.key != null && event.key != key) return;
        if (claim.heldElsewhere) claim._claims.add(null);
      }.toJS,
    );
    return claim;
  }

  final String _tab;
  int _count = 0;

  /// The value this tab wrote last, once read back; null before it
  /// claimed, or when the write did not stick.
  String? _mine;

  final StreamController<void> _claims = StreamController<void>.broadcast();

  @override
  void claim() {
    final value = '$_tab:${++_count}';
    try {
      final storage = web.window.localStorage..setItem(key, value);
      _mine = storage.getItem(key) == value ? value : null;
    } catch (_) {
      _mine = null;
    }
  }

  @override
  bool get heldElsewhere {
    final mine = _mine;
    if (mine == null) return false;
    try {
      final now = web.window.localStorage.getItem(key);
      // Gone (site data cleared) is nobody's claim.
      return now != null && now != mine;
    } catch (_) {
      return false;
    }
  }

  @override
  Stream<void> get claimedElsewhere => _claims.stream;
}
