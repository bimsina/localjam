import 'package:flutter/services.dart';

/// Starts watching Enter (nothing to do off the web).
void watchEnterKey() {}

/// Whether the Enter being handled now came with Shift.
bool enterWithShift() => HardwareKeyboard.instance.isShiftPressed;

/// Whether the Enter being handled now ends an IME composition.
bool enterComposing() => false;

/// Forgets the last Enter, once it has been acted on.
void clearEnterKey() {}
