import 'package:flutter/services.dart';

const _shift = 1 << 1, _control = 1 << 2, _alt = 1 << 3;

int heldKeys() {
  final keyboard = HardwareKeyboard.instance;
  return (keyboard.isShiftPressed ? _shift : 0) |
      (keyboard.isControlPressed ? _control : 0) |
      (keyboard.isAltPressed ? _alt : 0);
}

int heldButtons(int buttons) =>
    ((buttons & 1) != 0 ? 1 << 4 : 0) | ((buttons & 4) != 0 ? 1 << 5 : 0) | ((buttons & 2) != 0 ? 1 << 6 : 0);

final _named = <LogicalKeyboardKey, int>{
  LogicalKeyboardKey.backspace: 0x08,
  LogicalKeyboardKey.tab: 0x09,
  LogicalKeyboardKey.enter: 0x0D,
  LogicalKeyboardKey.numpadEnter: 0x0D,
  LogicalKeyboardKey.shiftLeft: 0x10,
  LogicalKeyboardKey.shiftRight: 0x10,
  LogicalKeyboardKey.controlLeft: 0x11,
  LogicalKeyboardKey.controlRight: 0x11,
  LogicalKeyboardKey.altLeft: 0x12,
  LogicalKeyboardKey.altRight: 0x12,
  LogicalKeyboardKey.capsLock: 0x14,
  LogicalKeyboardKey.escape: 0x1B,
  LogicalKeyboardKey.space: 0x20,
  LogicalKeyboardKey.pageUp: 0x21,
  LogicalKeyboardKey.pageDown: 0x22,
  LogicalKeyboardKey.end: 0x23,
  LogicalKeyboardKey.home: 0x24,
  LogicalKeyboardKey.arrowLeft: 0x25,
  LogicalKeyboardKey.arrowUp: 0x26,
  LogicalKeyboardKey.arrowRight: 0x27,
  LogicalKeyboardKey.arrowDown: 0x28,
  LogicalKeyboardKey.insert: 0x2D,
  LogicalKeyboardKey.delete: 0x2E,
};

final _placed = <PhysicalKeyboardKey, int>{
  PhysicalKeyboardKey.semicolon: 0xBA,
  PhysicalKeyboardKey.equal: 0xBB,
  PhysicalKeyboardKey.comma: 0xBC,
  PhysicalKeyboardKey.minus: 0xBD,
  PhysicalKeyboardKey.period: 0xBE,
  PhysicalKeyboardKey.slash: 0xBF,
  PhysicalKeyboardKey.backquote: 0xC0,
  PhysicalKeyboardKey.bracketLeft: 0xDB,
  PhysicalKeyboardKey.backslash: 0xDC,
  PhysicalKeyboardKey.bracketRight: 0xDD,
  PhysicalKeyboardKey.quote: 0xDE,
};

const _hidLetterA = 0x00070004, _hidLetterZ = 0x0007001D, _hidDigit1 = 0x0007001E, _hidDigit9 = 0x00070026, _hidDigit0 = 0x00070027;

int windowsKeyCode(KeyEvent event) {
  final logical = event.logicalKey;
  if (_named[logical] case final code?) return code;
  if (logical.keyId >= LogicalKeyboardKey.f1.keyId && logical.keyId <= LogicalKeyboardKey.f12.keyId) {
    return 0x70 + logical.keyId - LogicalKeyboardKey.f1.keyId;
  }
  final typed = logical.keyId;
  if (typed >= 0x61 && typed <= 0x7A) return typed - 0x20;
  if (typed >= 0x30 && typed <= 0x39) return typed;
  final place = event.physicalKey.usbHidUsage;
  if (place >= _hidLetterA && place <= _hidLetterZ) return 0x41 + place - _hidLetterA;
  if (place >= _hidDigit1 && place <= _hidDigit9) return 0x31 + place - _hidDigit1;
  if (place == _hidDigit0) return 0x30;
  return _placed[event.physicalKey] ?? 0;
}
