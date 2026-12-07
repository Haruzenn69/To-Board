import 'dart:async';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import 'touchpad_engine.dart';

/// A laptop-style virtual keyboard. It drives a separate virtual keyboard
/// device on the daemon (which it creates on mount via `kb 1` and destroys on
/// dispose via `kb 0`), so the touchpad device is left untouched while typing.
class KeyboardSurface extends StatefulWidget {
  const KeyboardSurface({super.key, required this.engine, this.onSwitch});

  final TouchpadEngine engine;

  /// Reserved for a special switch key. The top bar already has a
  /// touchpad/keyboard toggle, and the former Swch key is now Num.
  final VoidCallback? onSwitch;

  @override
  State<KeyboardSurface> createState() => _KeyboardSurfaceState();
}

// Key definitions: (label, evdev code, flex width). Codes are Linux
// input-event-codes.h values; the daemon passes them through unchanged.
// A null code marks the special Swch key (which triggers [onSwitch]).
typedef KDef = ({String label, int? code, double flex});

KDef _d(String label, int? code, [double flex = 1]) =>
    (label: label, code: code, flex: flex);

class _KeyboardSurfaceState extends State<KeyboardSurface> {
  final Set<int> _held = <int>{};

  // Injected key-down events do not auto-repeat on every desktop (Windows
  // SendInput fires once), so Backspace held down generates its own taps.
  Timer? _repeatDelay;
  Timer? _repeatTimer;
  static const int _backspaceCode = 14;
  static const Duration _repeatDelayMs = Duration(milliseconds: 400);
  static const Duration _repeatInterval = Duration(milliseconds: 60);

  // Mirrors the desktop lock LEDs. The daemon reports them, so a lock toggled
  // on a physical keyboard highlights here too; the engine caches the last
  // value so it survives switching to the touchpad and back.
  bool _capsLock = false;
  bool _numLock = false;
  StreamSubscription<KeyboardLockState>? _lockSub;

  // Keys currently held on the physical desktop keyboard, mirrored by the
  // daemon so the on-screen key lights up too.
  final Set<int> _physical = <int>{};
  StreamSubscription<PhysicalKeyEvent>? _physicalSub;

  static const int _capsCode = 58; // KEY_CAPSLOCK
  static const int _numCode = 69; // KEY_NUMLOCK
  static const int _leftShiftCode = 42;
  static const int _rightShiftCode = 54;

  static const Map<String, String> _shiftedLabels = {
    '`': '~',
    '1': '!',
    '2': '@',
    '3': '#',
    '4': r'$',
    '5': '%',
    '6': '^',
    '7': '&',
    '8': '*',
    '9': '(',
    '0': ')',
    '-': '_',
    '=': '+',
    '[': '{',
    ']': '}',
    '\\': '|',
    ';': ':',
    "'": '"',
    ',': '<',
    '.': '>',
    '/': '?',
  };

  bool get _shiftHeld =>
      _held.contains(_leftShiftCode) ||
      _held.contains(_rightShiftCode) ||
      _physical.contains(_leftShiftCode) ||
      _physical.contains(_rightShiftCode);

  String _displayLabel(KDef def) {
    final label = def.label;
    if (label.length == 1 &&
        label.codeUnitAt(0) >= 0x41 &&
        label.codeUnitAt(0) <= 0x5A) {
      return _shiftHeld ^ _capsLock ? label : label.toLowerCase();
    }
    if (_shiftHeld) return _shiftedLabels[label] ?? label;
    return label;
  }

  static final List<List<KDef>> _rows = [
    [
      _d('Esc', 1),
      _d('F1', 59),
      _d('F2', 60),
      _d('F3', 61),
      _d('F4', 62),
      _d('F5', 63),
      _d('F6', 64),
      _d('F7', 65),
      _d('F8', 66),
      _d('F9', 67),
      _d('F10', 68),
      _d('F11', 87),
      _d('F12', 88),
      _d('PrtSc', 99),
      _d('Num', 69),
      _d('Del', 111),
    ],
    [
      _d('`', 41),
      _d('1', 2),
      _d('2', 3),
      _d('3', 4),
      _d('4', 5),
      _d('5', 6),
      _d('6', 7),
      _d('7', 8),
      _d('8', 9),
      _d('9', 10),
      _d('0', 11),
      _d('-', 12),
      _d('=', 13),
      _d('Backspace', 14, 2.0),
      _d('PgUp', 104),
    ],
    [
      _d('Tab', 15, 1.5),
      _d('Q', 16),
      _d('W', 17),
      _d('E', 18),
      _d('R', 19),
      _d('T', 20),
      _d('Y', 21),
      _d('U', 22),
      _d('I', 23),
      _d('O', 24),
      _d('P', 25),
      _d('[', 26),
      _d(']', 27),
      _d('\\', 43, 1.5),
      _d('PgDn', 109),
    ],
    [
      _d('Caps', 58, 1.75),
      _d('A', 30),
      _d('S', 31),
      _d('D', 32),
      _d('F', 33),
      _d('G', 34),
      _d('H', 35),
      _d('J', 36),
      _d('K', 37),
      _d('L', 38),
      _d(';', 39),
      _d("'", 40),
      _d('Enter', 28, 2.25),
      _d('Home', 102),
    ],
    [
      _d('\u21E7', 42, 2.25), // Shift
      _d('Z', 44), _d('X', 45), _d('C', 46), _d('V', 47), _d('B', 48),
      _d('N', 49), _d('M', 50), _d(',', 51), _d('.', 52), _d('/', 53),
      _d('\u21E7', 54, 1.75),
      _d('\u2191', 103), // Up
      _d('End', 107),
    ],
    [
      _d('Ctrl', 29, 1.25),
      _d('Win', 125, 1.25),
      _d('Alt', 56, 1.25),
      _d('Space', 57, 5.5),
      _d('Alt', 100, 1.25),
      _d('RClick', null, 1.25),
      _d('Ctrl', 97, 1.25),
      _d('\u2190', 105), // Left
      _d('\u2193', 108), // Down
      _d('\u2192', 106), // Right
    ],
  ];

  @override
  void initState() {
    super.initState();
    _capsLock = widget.engine.capsLock;
    _numLock = widget.engine.numLock;
    _lockSub = widget.engine.locks.listen((state) {
      if (!mounted) return;
      setState(() {
        _capsLock = state.capsLock;
        _numLock = state.numLock;
      });
    });
    _physicalSub = widget.engine.physicalKeys.listen((event) {
      if (!mounted) return;
      setState(() {
        if (event.code < 0) {
          _physical.clear();
        } else if (event.down) {
          _physical.add(event.code);
        } else {
          _physical.remove(event.code);
        }
      });
    });
    widget.engine.keyboardMode(true);
  }

  void _stopRepeat() {
    _repeatDelay?.cancel();
    _repeatDelay = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  void _startRepeat() {
    _stopRepeat();
    _repeatDelay = Timer(_repeatDelayMs, () {
      _repeatTimer = Timer.periodic(_repeatInterval, (_) {
        // One press/release per tick, so each repetition deletes one
        // character even if the desktop does not repeat injected keys.
        widget.engine.key(_backspaceCode, true);
        widget.engine.key(_backspaceCode, false);
      });
    });
  }

  @override
  void dispose() {
    _stopRepeat();
    _lockSub?.cancel();
    _physicalSub?.cancel();
    for (final code in _held) {
      widget.engine.key(code, false);
    }
    _held.clear();
    widget.engine.keyboardMode(false);
    super.dispose();
  }

  void _down(int code) {
    _held.add(code);
    if (code == _capsCode || code == _numCode) {
      setState(() {
        if (code == _capsCode) {
          _capsLock = !_capsLock;
        } else {
          _numLock = !_numLock;
        }
      });
      // Optimistic local state; the daemon's next `locks` line is the source
      // of truth and also catches physical-keyboard changes.
      widget.engine.noteLocks(capsLock: _capsLock, numLock: _numLock);
    } else if (code == _leftShiftCode || code == _rightShiftCode) {
      setState(() {});
    }
    if (code == _backspaceCode) {
      // Emit a full tap and release immediately; repeats are taps too, so the
      // kernel autorepeat on Linux cannot double up on top of them.
      widget.engine.key(code, true);
      widget.engine.key(code, false);
      _startRepeat();
    } else {
      widget.engine.key(code, true);
    }
  }

  void _up(int code) {
    if (code == _backspaceCode) _stopRepeat();
    _held.remove(code);
    if (code == _leftShiftCode || code == _rightShiftCode) {
      setState(() {});
    }
    widget.engine.key(code, false);
  }

  Widget _panel(Widget child) =>
      Padding(padding: const EdgeInsets.all(2), child: child);

  Widget _row(List<KDef> keys) => Row(
    children: [
      for (final k in keys)
        Expanded(
          flex: (k.flex * 100).round(),
          child: _panel(
            _Key(
              k,
              _down,
              _up,
              label: _displayLabel(k),
              onSwitch: widget.onSwitch,
              onRightClick: () => widget.engine.clickTap(3),
              active:
                  (k.code == _capsCode && _capsLock) ||
                  (k.code == _numCode && _numLock),
              physicalPressed: k.code != null && _physical.contains(k.code),
            ),
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // The function-key row (Esc..Del) is intentionally shorter: 3/4 the
        // height of the other rows.
        for (var i = 0; i < _rows.length; i++)
          Expanded(flex: i == 0 ? 3 : 4, child: _row(_rows[i])),
      ],
    );
  }
}

/// Four-pane Windows logo drawn as vectors, so it renders even when the
/// device font has no brand glyphs.
class WindowsLogo extends StatelessWidget {
  const WindowsLogo({super.key, this.size = 15, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _WindowsLogoPainter(color),
    );
  }
}

class _WindowsLogoPainter extends CustomPainter {
  const _WindowsLogoPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final gap = size.width * 0.14;
    final cell = (size.width - gap) / 2;
    final radius = Radius.circular(size.width * 0.04);
    final paint = Paint()..color = color;
    for (final dx in [0.0, cell + gap]) {
      for (final dy in [0.0, cell + gap]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(dx, dy, cell, cell), radius),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _WindowsLogoPainter old) => old.color != color;
}

/// A context-menu box with three lines plus a pointer arrow at the lower
/// right, used for the right-click key.
class RightClickIcon extends StatelessWidget {
  const RightClickIcon({super.key, this.size = 18, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Right click',
      child: CustomPaint(
        size: Size.square(size),
        painter: _RightClickIconPainter(color),
      ),
    );
  }
}

class _RightClickIconPainter extends CustomPainter {
  const _RightClickIconPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = w * 0.085;
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final box = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.02, h * 0.04, w * 0.68, h * 0.68),
      Radius.circular(w * 0.06),
    );
    canvas.drawRRect(box, line);

    final lineWidth = stroke * 0.9;
    for (final y in const [0.22, 0.38, 0.54]) {
      canvas.drawLine(
        Offset(w * 0.14, h * y),
        Offset(w * 0.58, h * y),
        Paint()
          ..color = color
          ..strokeWidth = lineWidth
          ..strokeCap = StrokeCap.round,
      );
    }

    // Pointer arrow, tip near the box's lower-right corner and tail pointing
    // down-right, so it reads as "right click this menu".
    final tip = Offset(w * 0.72, h * 0.60);
    final s = w * 0.30;
    final arrow = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tip.dx + s * 0.00, tip.dy + s * 0.875)
      ..lineTo(tip.dx + s * 0.25, tip.dy + s * 0.625)
      ..lineTo(tip.dx + s * 0.4375, tip.dy + s)
      ..lineTo(tip.dx + s * 0.5625, tip.dy + s * 0.9375)
      ..lineTo(tip.dx + s * 0.375, tip.dy + s * 0.5625)
      ..lineTo(tip.dx + s * 0.6875, tip.dy + s * 0.5625)
      ..close();
    canvas.drawPath(arrow, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _RightClickIconPainter old) =>
      old.color != color;
}

enum KeyGlyphKind { tab, shift, enter, backspace, arrow }

/// Vector key faces loaded from SVG assets. Filled glyphs are tinted with the
/// key's foreground color; Shift stays an outline.
class KeyGlyph extends StatelessWidget {
  const KeyGlyph({
    super.key,
    required this.kind,
    required this.color,
    required this.label,
    this.size = 18,
    this.quarterTurns = 0,
  });

  final KeyGlyphKind kind;
  final Color color;
  final String label;
  final double size;
  final int quarterTurns;

  String get _asset => switch (kind) {
    KeyGlyphKind.tab => 'tab',
    KeyGlyphKind.shift => 'shift',
    KeyGlyphKind.enter => 'enter',
    KeyGlyphKind.backspace => 'backspace',
    KeyGlyphKind.arrow => 'arrow',
  };

  @override
  Widget build(BuildContext context) {
    final icon = SvgPicture.asset(
      'assets/keyboard_icons/$_asset.svg',
      width: size,
      height: size,
      colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
    );
    return Semantics(
      label: label,
      child: quarterTurns == 0
          ? icon
          : RotatedBox(quarterTurns: quarterTurns, child: icon),
    );
  }
}

enum _KeyCategory { normal, modifier, accent }

_KeyCategory _getCategory(KDef def) {
  if (def.code == null) {
    return def.label == 'RClick' ? _KeyCategory.modifier : _KeyCategory.accent;
  }
  final l = def.label;
  // Function keys F1-F12 only (not the letter 'F')
  if (RegExp(r'^F([1-9]|1[0-2])$').hasMatch(l)) {
    return _KeyCategory.modifier;
  }
  if (l == 'Esc' ||
      l == 'PrtSc' ||
      l == 'Del' ||
      l == 'Tab' ||
      l == 'Caps' ||
      l == 'Num' ||
      l == 'Enter' ||
      l == '\u21E7' ||
      l == 'Ctrl' ||
      l == 'Win' ||
      l == 'Alt' ||
      l == 'PgUp' ||
      l == 'PgDn' ||
      l == 'Home' ||
      l == 'End' ||
      l == 'Backspace') {
    return _KeyCategory.modifier;
  }
  return _KeyCategory.normal;
}

class _Key extends StatefulWidget {
  const _Key(
    this.def,
    this.onDown,
    this.onUp, {
    required this.label,
    this.onSwitch,
    this.onRightClick,
    this.active = false,
    this.physicalPressed = false,
  });

  final KDef def;

  /// The label to paint, already resolved for Shift/Caps Lock.
  final String label;
  final void Function(int code) onDown;
  final void Function(int code) onUp;
  final VoidCallback? onSwitch;
  final VoidCallback? onRightClick;

  /// True for a lock key (Caps/Num) whose lock is currently on.
  final bool active;

  /// True while the matching physical desktop key is held down.
  final bool physicalPressed;

  @override
  State<_Key> createState() => _KeyState();
}

class _KeyState extends State<_Key> {
  bool _pressed = false;

  void _finish() {
    if (!_pressed) return;
    _pressed = false;
    setState(() {});
    final code = widget.def.code;
    if (code != null) widget.onUp(code);
  }

  Widget _face(Color color, _KeyCategory cat) {
    switch (widget.def.label) {
      case 'Win':
        return WindowsLogo(size: 15, color: color);
      case 'RClick':
        return RightClickIcon(size: 18, color: color);
      case 'Tab':
        return KeyGlyph(kind: KeyGlyphKind.tab, color: color, label: 'Tab');
      case 'Enter':
        return KeyGlyph(kind: KeyGlyphKind.enter, color: color, label: 'Enter');
      case 'Backspace':
        return KeyGlyph(
          kind: KeyGlyphKind.backspace,
          color: color,
          label: 'Backspace',
        );
      case '\u21E7':
        return KeyGlyph(
          kind: KeyGlyphKind.shift,
          color: color,
          label: 'Shift',
          size: 14,
        );
      case '\u2190':
        return KeyGlyph(
          kind: KeyGlyphKind.arrow,
          color: color,
          label: 'Left arrow',
          size: 10,
          quarterTurns: 3,
        );
      case '\u2191':
        return KeyGlyph(
          kind: KeyGlyphKind.arrow,
          color: color,
          label: 'Up arrow',
          size: 10,
        );
      case '\u2193':
        return KeyGlyph(
          kind: KeyGlyphKind.arrow,
          color: color,
          label: 'Down arrow',
          size: 10,
          quarterTurns: 2,
        );
      case '\u2192':
        return KeyGlyph(
          kind: KeyGlyphKind.arrow,
          color: color,
          label: 'Right arrow',
          size: 10,
          quarterTurns: 1,
        );
    }
    return Text(
      widget.label,
      style: TextStyle(
        fontSize: 14,
        fontWeight: cat == _KeyCategory.accent
            ? FontWeight.w700
            : FontWeight.w500,
        color: color,
        letterSpacing: 0.2,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cat = _getCategory(widget.def);
    final cs = Theme.of(context).colorScheme;

    // Material 3 Expressive dynamic color palette adapting to wallpaper
    final (baseColor, borderColor, textColor, pressedColor) = switch (cat) {
      _KeyCategory.accent => (
        cs.primaryContainer,
        cs.primary.withValues(alpha: 0.6),
        cs.onPrimaryContainer,
        cs.primary,
      ),
      _KeyCategory.modifier => (
        cs.surfaceContainerHigh,
        cs.outlineVariant.withValues(alpha: 0.4),
        cs.onSurfaceVariant,
        cs.secondaryContainer,
      ),
      _KeyCategory.normal => (
        cs.surfaceContainer,
        cs.outlineVariant.withValues(alpha: 0.6),
        cs.onSurface,
        cs.primaryContainer,
      ),
    };

    final lit = widget.active;
    final pressed = _pressed || widget.physicalPressed;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        _pressed = true;
        setState(() {});
        final code = widget.def.code;
        if (widget.def.label == 'RClick') {
          widget.onRightClick?.call();
        } else if (code == null) {
          widget.onSwitch?.call();
        } else {
          widget.onDown(code);
        }
      },
      onPointerUp: (_) => _finish(),
      onPointerCancel: (_) => _finish(),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOutQuad,
        margin: EdgeInsets.only(
          top: pressed ? 2.0 : 0.0,
          bottom: pressed ? 0.0 : 2.0,
        ),
        decoration: BoxDecoration(
          color: pressed ? pressedColor : (lit ? cs.primary : baseColor),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: pressed || lit ? cs.primary : borderColor,
            width: lit ? 1.5 : 1.0,
          ),
          boxShadow: pressed
              ? [
                  BoxShadow(
                    color: cs.primary.withValues(alpha: 0.5),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
                ]
              : lit
              ? [
                  BoxShadow(
                    color: cs.primary.withValues(alpha: 0.45),
                    blurRadius: 7,
                  ),
                ]
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.38),
                    offset: const Offset(0, 1.8),
                    blurRadius: 1.5,
                  ),
                ],
        ),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: _face(
                pressed ? textColor : (lit ? cs.onPrimary : textColor),
                cat,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
