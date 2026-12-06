import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import 'touchpad_engine.dart';

const int _idleFadeStartMs = 900;
const int _idleFadeEndMs = 1600;

/// Draws a fading "ghost cursor" trail for physical desktop pointer activity.
///
/// The daemon mirrors real (non-injected) mouse/touchpad movement and clicks
/// as `ptr` / `ptrbtn` lines. This overlay translates those relative deltas
/// into a bounded dot inside the trackpad area, with a short trail and a ripple
/// on physical clicks. It never consumes touches ([IgnorePointer]).
class PhysicalPointerOverlay extends StatefulWidget {
  const PhysicalPointerOverlay({super.key, required this.engine});

  final TouchpadEngine engine;

  @override
  State<PhysicalPointerOverlay> createState() =>
      _PhysicalPointerOverlayState();
}

class _PhysicalPointerOverlayState extends State<PhysicalPointerOverlay>
    with SingleTickerProviderStateMixin {
  static const _trailLife = Duration(milliseconds: 650);
  static const _rippleLife = Duration(milliseconds: 600);
  static const _scale = 0.8;
  static const _margin = 18.0;

  final List<_TrailPoint> _trail = <_TrailPoint>[];
  final List<_Ripple> _ripples = <_Ripple>[];
  StreamSubscription<PhysicalPointerEvent>? _sub;
  Ticker? _ticker;
  Offset? _pos;
  Size _size = Size.zero;
  DateTime? _lastMove;

  @override
  void initState() {
    super.initState();
    _sub = widget.engine.physicalPointer.listen(_onEvent);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _ticker?.dispose();
    super.dispose();
  }

  void _onEvent(PhysicalPointerEvent event) {
    if (!mounted || _size.isEmpty) return;
    final now = DateTime.now();
    if (event.kind == PhysicalPointerKind.move) {
      var p = _pos ?? _size.center(Offset.zero);
      p += Offset(event.dx, event.dy) * _scale;
      p = Offset(
        p.dx.clamp(_margin, _size.width - _margin),
        p.dy.clamp(_margin, _size.height - _margin),
      );
      _pos = p;
      _lastMove = now;
      _trail.add(_TrailPoint(p, now));
      if (_trail.length > 60) _trail.removeAt(0);
      _startTicker();
      setState(() {});
    } else if (event.down && event.button > 0) {
      final p = _pos ?? _size.center(Offset.zero);
      _pos = p;
      _ripples.add(_Ripple(p, now, event.button));
      if (_ripples.length > 8) _ripples.removeAt(0);
      _startTicker();
      setState(() {});
    }
  }

  void _startTicker() {
    final t = _ticker;
    if (t == null) {
      _ticker = createTicker(_tick)..start();
    } else if (!t.isActive) {
      t.start();
    }
  }

  void _tick(Duration _) {
    final now = DateTime.now();
    _trail.removeWhere((p) => now.difference(p.time) > _trailLife);
    _ripples.removeWhere((r) => now.difference(r.time) > _rippleLife);
    final idleMs = _lastMove == null
        ? _idleFadeEndMs
        : now.difference(_lastMove!).inMilliseconds;
    final active = _trail.isNotEmpty ||
        _ripples.isNotEmpty ||
        (_pos != null && idleMs < _idleFadeEndMs);
    if (!active) _ticker?.stop();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(builder: (context, constraints) {
      _size = constraints.biggest;
      return IgnorePointer(
        child: SizedBox.expand(
          child: CustomPaint(
            painter: _PointerPainter(
              pos: _pos,
              lastMove: _lastMove,
              trail: _trail,
              ripples: _ripples,
              now: DateTime.now(),
              primary: cs.primary,
              secondary: cs.secondary,
              tertiary: cs.tertiary,
            ),
          ),
        ),
      );
    });
  }
}

class _TrailPoint {
  const _TrailPoint(this.pos, this.time);
  final Offset pos;
  final DateTime time;
}

class _Ripple {
  const _Ripple(this.pos, this.time, this.button);
  final Offset pos;
  final DateTime time;
  final int button;
}

class _PointerPainter extends CustomPainter {
  _PointerPainter({
    required this.pos,
    required this.lastMove,
    required this.trail,
    required this.ripples,
    required this.now,
    required this.primary,
    required this.secondary,
    required this.tertiary,
  });

  final Offset? pos;
  final DateTime? lastMove;
  final List<_TrailPoint> trail;
  final List<_Ripple> ripples;
  final DateTime now;
  final Color primary;
  final Color secondary;
  final Color tertiary;

  static const int _trailMs = 650;
  static const int _rippleMs = 600;

  @override
  void paint(Canvas canvas, Size size) {
    for (final t in trail) {
      final age = now.difference(t.time).inMilliseconds;
      final f = (1 - age / _trailMs).clamp(0.0, 1.0);
      if (f <= 0) continue;
      canvas.drawCircle(
        t.pos,
        1.2 + 4.0 * f,
        Paint()..color = primary.withValues(alpha: 0.30 * f),
      );
    }

    for (final r in ripples) {
      final age = now.difference(r.time).inMilliseconds;
      final f = (age / _rippleMs).clamp(0.0, 1.0);
      if (f >= 1) continue;
      final color = switch (r.button) {
        1 => primary,
        3 => tertiary,
        _ => secondary,
      };
      canvas.drawCircle(
        r.pos,
        10 + 28 * f,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.4 * (1 - f) + 0.6
          ..color = color.withValues(alpha: 0.8 * (1 - f)),
      );
    }

    final p = pos;
    if (p == null) return;
    double alpha = 1;
    final lm = lastMove;
    if (lm != null) {
      final idleMs = now.difference(lm).inMilliseconds;
      if (idleMs > _idleFadeStartMs) {
        final f = (idleMs - _idleFadeStartMs) /
            (_idleFadeEndMs - _idleFadeStartMs);
        alpha = (1 - f).clamp(0.0, 1.0);
      }
    }
    if (alpha <= 0) return;

    canvas.drawCircle(
      p,
      14,
      Paint()
        ..color = primary.withValues(alpha: 0.18 * alpha)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
    );
    canvas.drawCircle(
      p,
      6.5,
      Paint()..color = primary.withValues(alpha: alpha),
    );
    canvas.drawCircle(
      p,
      2.5,
      Paint()..color = Colors.white.withValues(alpha: 0.9 * alpha),
    );
  }

  @override
  bool shouldRepaint(covariant _PointerPainter old) => true;
}
