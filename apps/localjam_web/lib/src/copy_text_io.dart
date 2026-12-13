import 'package:flutter/services.dart';

/// Puts [text] on the clipboard; false when it could not.
Future<bool> copyText(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } catch (_) {
    return false;
  }
}
