import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// One active contact on the app's own trackpad.
class TouchContact {
  const TouchContact(this.id, this.pos);
  final int id;
  final Offset pos;
}

/// Snapshot of the app trackpad's current contacts, published on every
/// pointer down/move/up so the overlay can draw per-finger trails.
class TouchTrailFrame {
  const TouchTrailFrame(this.contacts, this.palm, {this.normalized = false});
  const TouchTrailFrame.empty()
      : contacts = const <TouchContact>[],
        palm = false,
        normalized = false;

  final List<TouchContact> contacts;

  /// A flat palm (>=5 simultaneous contacts) was seen this session.
  final bool palm;

  /// Positions are 0..1 fractions of the overlay instead of local pixels.
  final bool normalized;
}

/// Draws per-finger trails and a finger-count/palm badge over the app's
/// trackpad. Purely visual: it never intercepts touches.
class TouchTrailOverlay extends StatefulWidget {
  const TouchTrailOverlay({
    super.key,
    required this.frame,
    this.badgePrefix = '',
    this.minFingersForBadge = 2,
    this.badgeAtBottom = false,
  });

  final ValueListenable<TouchTrailFrame> frame;
  final String badgePrefix;
  final int minFingersForBadge;
  final bool badgeAtBottom;

  @override
  State<TouchTrailOverlay> createState() => _TouchTrailOverlayState();
}

class _TouchTrailOverlayState extends State<TouchTrailOverlay>
    with SingleTickerProviderStateMixin {
  static const _trailLife = Duration(milliseconds: 700);
  static const _sampleGap = Duration(milliseconds: 32);

  final Map<int, List<_TrailPoint>> _trails = <int, List<_TrailPoint>>{};
  List<TouchContact> _active = const <TouchContact>[];
  bool _palm = false;
  bool _normalized = false;
  Ticker? _ticker;

  @override
  void initState() {
    super.initState();
    widget.frame.addListener(_onFrame);
    _onFrame();
  }

  @override
  void dispose() {
    widget.frame.removeListener(_onFrame);
    _ticker?.dispose();
    super.dispose();
  }

  void _onFrame() {
    if (!mounted) return;
    final now = DateTime.now();
    final frame = widget.frame.value;
    _active = frame.contacts;
    _palm = frame.palm;
    _normalized = frame.normalized;
    final movedEpsilon = frame.normalized ? 0.0025 : 0.75;

    for (final c in frame.contacts) {
      final list = _trails.putIfAbsent(c.id, () => <_TrailPoint>[]);
      final last = list.isEmpty ? null : list.last;
      final moved =
          last == null || (last.pos - c.pos).distance > movedEpsilon;
      final stale = last == null || now.difference(last.time) > _sampleGap;
      if (moved || stale) {
        list.add(_TrailPoint(c.pos, now, frame.contacts.length, frame.palm));
        if (list.length > 64) list.removeAt(0);
      }
    }

    _startTicker();
    setState(() {});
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
    _trails.removeWhere((_, list) {
      list.removeWhere((p) => now.difference(p.time) > _trailLife);
      return list.isEmpty;
    });
    if (_active.isEmpty && _trails.isEmpty) _ticker?.stop();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fingers = _active.length;
    final base = _active.isEmpty
        ? null
        : _palm
            ? 'PALM'
            : fingers >= widget.minFingersForBadge
                ? '$fingers jari'
                : null;
    final label = base == null ? null : '${widget.badgePrefix}$base';
    final labelColor = _colorFor(fingers, _palm, cs);

    return IgnorePointer(
      child: Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _TouchTrailPainter(
                trails: _trails,
                active: _active,
                palm: _palm,
                normalized: _normalized,
                now: DateTime.now(),
                colorFor: (n, palm) => _colorFor(n, palm, cs),
              ),
            ),
          ),
          if (label != null)
            Positioned(
              top: widget.badgeAtBottom ? null : 12,
              bottom: widget.badgeAtBottom ? 16 : null,
              left: 0,
              right: 0,
              child: Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: labelColor.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: labelColor.withValues(alpha: 0.65),
                      width: 1.2,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _palm
                            ? Icons.pan_tool_rounded
                            : Icons.touch_app_rounded,
                        size: 15,
                        color: labelColor,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.4,
                          color: labelColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

Color _colorFor(int fingers, bool palm, ColorScheme cs) {
  if (palm || fingers >= 5) return cs.error;
  if (fingers >= 3) return cs.tertiary;
  if (fingers == 2) return cs.secondary;
  return cs.primary;
}

class _TrailPoint {
  const _TrailPoint(this.pos, this.time, this.fingers, this.palm);
  final Offset pos;
  final DateTime time;
  final int fingers;
  final bool palm;
}

class _TouchTrailPainter extends CustomPainter {
  _TouchTrailPainter({
    required this.trails,
    required this.active,
    required this.palm,
    required this.normalized,
    required this.now,
    required this.colorFor,
  });

  final Map<int, List<_TrailPoint>> trails;
  final List<TouchContact> active;
  final bool palm;
  final bool normalized;
  final DateTime now;
  final Color Function(int fingers, bool palm) colorFor;

  static const int _trailMs = 700;

  Offset _local(Offset p, Size size) => normalized
      ? Offset(p.dx * size.width, p.dy * size.height)
      : p;

  @override
  void paint(Canvas canvas, Size size) {
    for (final list in trails.values) {
      for (final p in list) {
        final age = now.difference(p.time).inMilliseconds;
        final f = (1 - age / _trailMs).clamp(0.0, 1.0);
        if (f <= 0) continue;
        final color = colorFor(p.fingers, p.palm);
        canvas.drawCircle(
          _local(p.pos, size),
          1.2 + 5.0 * f,
          Paint()..color = color.withValues(alpha: 0.35 * f),
        );
      }
    }

    if (active.isEmpty) return;
    final color = colorFor(active.length, palm);
    final radius = palm ? 22.0 : 7.0;
    for (final c in active) {
      final pos = _local(c.pos, size);
      canvas.drawCircle(
        pos,
        radius + 8,
        Paint()
          ..color = color.withValues(alpha: palm ? 0.14 : 0.20)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7),
      );
      canvas.drawCircle(
        pos,
        radius,
        Paint()..color = color.withValues(alpha: 0.85),
      );
      if (!palm) {
        canvas.drawCircle(
          pos,
          radius * 0.38,
          Paint()..color = Colors.white.withValues(alpha: 0.9),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TouchTrailPainter old) => true;
}
