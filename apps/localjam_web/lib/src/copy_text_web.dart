import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Puts [text] on the clipboard; false when the browser refused. Call it
/// synchronously from a tap: both ways need the user's gesture.
Future<bool> copyText(String text) async {
  if (web.window.isSecureContext) {
    // localhost and https: the async API is there. Started inside the tap;
    // a refusal (no permission, the page not focused) comes back later.
    try {
      await web.window.navigator.clipboard.writeText(text).toDart;
      return true;
    } catch (_) {
      // The old way, while the gesture still counts.
      return _execCopy(text);
    }
  }
  return _execCopy(text);
}

bool _execCopy(String text) {
  final previous = web.document.activeElement;
  final area = web.HTMLTextAreaElement()
    ..value = text
    ..readOnly = true;
  // Off screen, and 16px so iOS Safari does not zoom to it.
  area.style
    ..position = 'fixed'
    ..top = '0'
    ..left = '-9999px'
    ..opacity = '0'
    ..fontSize = '16px';
  var copied = false;
  try {
    web.document.body?.append(area);
    area
      ..focus()
      ..select()
      ..setSelectionRange(0, text.length);
    copied = web.document.execCommand('copy');
  } catch (_) {
    copied = false;
  } finally {
    area.remove();
    if (previous != null && previous.isA<web.HTMLElement>()) {
      (previous as web.HTMLElement).focus();
    }
  }
  return copied;
}
