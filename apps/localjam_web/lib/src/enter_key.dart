/// What the last Enter key press carried, for the chat composer.
///
/// The browser hands Enter in the composer to the page as the keyboard's
/// Send action (the field asks for `enterkeyhint="send"`, so a phone's key
/// reads "send"), Shift+Enter included, and it does so from the text
/// field's own `keydown` listener — before Flutter's keyboard handling has
/// seen that key press, so `HardwareKeyboard` may not know Shift is down
/// yet (it does when Shift went down first, as on a real keyboard, but not
/// when a key arrives with the modifier only on the event). The browser
/// build ([enter_key_web.dart]) watches `keydown` in the capture phase,
/// which runs before the field's listener, and remembers whether Enter came
/// with Shift or inside an IME composition. Off the web (tests) this is
/// [HardwareKeyboard] alone.
library;

export 'enter_key_io.dart' if (dart.library.js_interop) 'enter_key_web.dart';
