import 'dart:js_interop';

import 'package:flutter/services.dart';
import 'package:web/web.dart' as web;

bool _watching = false;
bool _shift = false;
bool _composing = false;

/// Starts watching Enter, once per page.
void watchEnterKey() {
  if (_watching) return;
  _watching = true;
  web.window.addEventListener(
    'keydown',
    (web.KeyboardEvent event) {
      // Every key press starts over: what one Enter carried never sticks
      // to the next key (an on-screen keyboard's Send may come with no
      // Enter keydown of its own, or as an IME's 229).
      final enter = event.key == 'Enter';
      _shift = enter && event.shiftKey;
      // 229: a key the IME is processing (Safari's composition Enter).
      _composing = enter && (event.isComposing || event.keyCode == 229);
    }.toJS,
    web.AddEventListenerOptions(capture: true),
  );
}

/// Whether the Enter being handled now came with Shift.
bool enterWithShift() => _shift || HardwareKeyboard.instance.isShiftPressed;

/// Whether the Enter being handled now ends an IME composition.
bool enterComposing() => _composing;

/// Forgets the last Enter, once it has been acted on.
void clearEnterKey() {
  _shift = false;
  _composing = false;
}
