/// Copies a chat message's text (CHAT.md "Long-press menu": Copy).
///
/// The page is served over plain `http://` from a LAN address, which is not
/// a secure context: `navigator.clipboard` is missing there, and Flutter's
/// own `Clipboard.setData` throws on the web without it. The browser build
/// ([copy_text_web.dart]) falls back to `document.execCommand('copy')` on
/// a hidden text area, which works inside the tap that asked for it. Off
/// the web (tests) this is `Clipboard.setData`.
library;

export 'copy_text_io.dart' if (dart.library.js_interop) 'copy_text_web.dart';
