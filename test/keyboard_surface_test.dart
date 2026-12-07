import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:touchpad/src/touchpad_engine.dart';
import 'package:touchpad/src/keyboard_surface.dart';

class _FakeEngine extends TouchpadEngine {
  @override
  bool get wantsRawTouch => false;
  final List<String> sent = <String>[];
  final StreamController<PhysicalKeyEvent> _physical =
      StreamController<PhysicalKeyEvent>.broadcast();
  @override
  Stream<PhysicalKeyEvent> get physicalKeys => _physical.stream;
  void emitPhysical(int code, bool down) =>
      _physical.add(PhysicalKeyEvent(code, down));
  @override
  void sendLine(String line) => sent.add(line);
}

void main() {
  Finder glyph(KeyGlyphKind kind) =>
      find.byWidgetPredicate((w) => w is KeyGlyph && w.kind == kind);

  Finder arrow(int quarterTurns) => find.byWidgetPredicate(
    (w) =>
        w is KeyGlyph &&
        w.kind == KeyGlyphKind.arrow &&
        w.quarterTurns == quarterTurns,
  );

  Color? faceOf(WidgetTester t, Finder finder) {
    final box = t.widget<AnimatedContainer>(
      find.ancestor(of: finder, matching: find.byType(AnimatedContainer)).first,
    );
    return (box.decoration! as BoxDecoration).color;
  }

  Future<void> down(WidgetTester t, int id, Offset pos) async {
    t.binding.handlePointerEvent(PointerDownEvent(pointer: id, position: pos));
  }

  Future<void> up(WidgetTester t, int id, Offset pos) async {
    t.binding.handlePointerEvent(PointerUpEvent(pointer: id, position: pos));
  }

  Future<void> cancel(WidgetTester t, int id, Offset pos) async {
    t.binding.handlePointerEvent(
      PointerCancelEvent(pointer: id, position: pos),
    );
  }

  testWidgets('mount creates keyboard device, dispose destroys it', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    expect(e.sent, contains('kb 1'));

    await t.pumpWidget(MaterialApp(home: const Scaffold()));
    expect(e.sent.last, 'kb 0');
  });

  testWidgets('Windows keys show the logo icon instead of text', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    expect(find.text('Win'), findsNothing);
    final win = find.byType(WindowsLogo);
    expect(win, findsOneWidget);

    await down(t, 1, t.getCenter(win.first));
    expect(e.sent, contains('k 125 1'));
    await up(t, 1, t.getCenter(win.first));
    expect(e.sent, contains('k 125 0'));
  });

  testWidgets('right Windows key sends a right click', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final rc = find.byType(RightClickIcon);
    expect(rc, findsOneWidget);
    await down(t, 1, t.getCenter(rc));
    expect(e.sent, contains('c 3'));
    await up(t, 1, t.getCenter(rc));
  });

  testWidgets('special keys use SVG glyphs and keep their codes', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    await t.pumpAndSettle();
    e.sent.clear();

    expect(glyph(KeyGlyphKind.tab), findsOneWidget);
    expect(glyph(KeyGlyphKind.shift), findsNWidgets(2));
    expect(glyph(KeyGlyphKind.enter), findsOneWidget);
    expect(glyph(KeyGlyphKind.backspace), findsOneWidget);
    expect(arrow(0), findsOneWidget); // up
    expect(arrow(1), findsOneWidget); // right
    expect(arrow(2), findsOneWidget); // down
    expect(arrow(3), findsOneWidget); // left

    for (final (finder, code) in <(Finder, int)>[
      (glyph(KeyGlyphKind.tab), 15),
      (glyph(KeyGlyphKind.enter), 28),
      (glyph(KeyGlyphKind.backspace), 14),
      (glyph(KeyGlyphKind.shift).first, 42),
      (arrow(0), 103),
      (arrow(1), 106),
      (arrow(2), 108),
      (arrow(3), 105),
    ]) {
      e.sent.clear();
      await down(t, 1, t.getCenter(finder));
      await up(t, 1, t.getCenter(finder));
      await t.pump();
      expect(e.sent, contains('k $code 1'));
      expect(e.sent, contains('k $code 0'));
    }
  });

  testWidgets('pressing a key sends down then up', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final a = find.text('a');
    expect(a, findsOneWidget);
    await down(t, 1, t.getCenter(a));
    await up(t, 1, t.getCenter(a));
    await t.pump();

    expect(e.sent, contains('k 30 1'));
    expect(e.sent, contains('k 30 0'));
  });

  testWidgets('hold keeps key down until release', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final space = find.text('Space');
    await down(t, 1, t.getCenter(space));
    await t.pump();
    expect(e.sent, contains('k 57 1'));
    expect(e.sent, isNot(contains('k 57 0')));

    await up(t, 1, t.getCenter(space));
    await t.pump();
    expect(e.sent, contains('k 57 0'));
  });

  testWidgets('holding Backspace repeats deletions', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final bs = glyph(KeyGlyphKind.backspace);
    await down(t, 1, t.getCenter(bs));
    await t.pump();
    expect(e.sent.where((s) => s == 'k 14 1'), hasLength(1));

    // Keep holding: repeats start after the delay.
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 200));
    expect(e.sent.where((s) => s == 'k 14 1').length, greaterThan(2));
    expect(
      e.sent.where((s) => s == 'k 14 0').length,
      e.sent.where((s) => s == 'k 14 1').length,
    );

    await up(t, 1, t.getCenter(bs));
    await t.pump();
    final sent = e.sent.length;
    await t.pump(const Duration(seconds: 1));
    expect(e.sent.length, sent, reason: 'releasing must stop the repeat');
  });

  testWidgets('pointer cancel releases the key', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final upKey = arrow(0);
    expect(upKey, findsOneWidget);
    await down(t, 1, t.getCenter(upKey));
    await cancel(t, 1, t.getCenter(upKey));
    await t.pump();

    expect(e.sent, contains('k 103 1'));
    expect(e.sent, contains('k 103 0'));
  });

  testWidgets('nav cluster uses evdev codes', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    for (final (label, code) in [
      ('PgUp', 104),
      ('PgDn', 109),
      ('Home', 102),
      ('End', 107),
      ('Del', 111),
      ('PrtSc', 99),
    ]) {
      e.sent.clear();
      final key = find.text(label);
      expect(key, findsOneWidget, reason: label);
      await down(t, 1, t.getCenter(key));
      await up(t, 1, t.getCenter(key));
      await t.pump();
      expect(e.sent, contains('k $code 1'));
      expect(e.sent, contains('k $code 0'));
    }
  });

  testWidgets('F11/F12 use real evdev codes and Enter matches Backspace', (
    t,
  ) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    Future<void> tap(String label) async {
      final f = find.text(label);
      await down(t, 1, t.getCenter(f));
      await up(t, 1, t.getCenter(f));
      await t.pumpAndSettle();
    }

    await tap('F11');
    expect(e.sent, containsAllInOrder(<String>['k 87 1', 'k 87 0']));
    expect(e.sent.where((s) => s == 'k 69 1'), isEmpty);

    await tap('F12');
    expect(e.sent, containsAllInOrder(<String>['k 88 1', 'k 88 0']));

    // Enter must use the same modifier color as Backspace.
    expect(
      faceOf(t, glyph(KeyGlyphKind.enter)),
      faceOf(t, glyph(KeyGlyphKind.backspace)),
    );
  });

  testWidgets('physical desktop keys highlight the matching on-screen key', (
    t,
  ) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    await t.pumpAndSettle();

    Color? face(String label) {
      final box = t.widget<AnimatedContainer>(
        find
            .ancestor(
              of: find.text(label),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      return (box.decoration! as BoxDecoration).color;
    }

    final normal = face('a');

    e.emitPhysical(30, true);
    await t.pumpAndSettle();
    expect(face('a'), isNot(normal));

    e.emitPhysical(30, false);
    await t.pumpAndSettle();
    expect(face('a'), normal);

    // A session reset clears any stale highlight.
    e.emitPhysical(30, true);
    await t.pumpAndSettle();
    expect(face('a'), isNot(normal));
    e.emitPhysical(-1, false);
    await t.pumpAndSettle();
    expect(face('a'), normal);
  });

  testWidgets('labels follow Shift and Caps Lock', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    expect(find.text('a'), findsOneWidget);
    expect(find.text('A'), findsNothing);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('!'), findsNothing);

    final shift = glyph(KeyGlyphKind.shift).first;
    await down(t, 1, t.getCenter(shift));
    await t.pump();
    expect(find.text('A'), findsOneWidget);
    expect(find.text('a'), findsNothing);
    expect(find.text('!'), findsOneWidget);
    expect(find.text('1'), findsNothing);

    await up(t, 1, t.getCenter(shift));
    await t.pump();
    expect(find.text('a'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);

    // A physical Shift also updates the on-screen labels.
    e.emitPhysical(42, true);
    await t.pumpAndSettle();
    expect(find.text('A'), findsOneWidget);
    e.emitPhysical(42, false);
    await t.pumpAndSettle();
    expect(find.text('a'), findsOneWidget);

    // Caps Lock changes letters only, not the number row.
    final caps = find.text('Caps');
    await down(t, 2, t.getCenter(caps));
    await up(t, 2, t.getCenter(caps));
    await t.pumpAndSettle();
    expect(find.text('A'), findsOneWidget);
    expect(find.text('a'), findsNothing);
    expect(find.text('1'), findsOneWidget);

    // Shift while Caps is on restores lowercase, like a real keyboard.
    await down(t, 3, t.getCenter(shift));
    await t.pump();
    expect(find.text('a'), findsOneWidget);
    await up(t, 3, t.getCenter(shift));
    await t.pump();

    // Turn Caps off again.
    await down(t, 4, t.getCenter(caps));
    await up(t, 4, t.getCenter(caps));
    await t.pumpAndSettle();
    expect(find.text('a'), findsOneWidget);
  });

  testWidgets('unmounting releases any held keys before kb 0', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final shift = glyph(KeyGlyphKind.shift);
    await down(t, 1, t.getCenter(shift.first));
    await t.pump();
    expect(e.sent, contains('k 42 1'));

    await t.pumpWidget(MaterialApp(home: const Scaffold()));
    expect(e.sent, contains('k 42 0'));
    expect(e.sent.last, 'kb 0');
  });

  testWidgets('Num replaces Swch; Caps and Num highlight when locked', (
    t,
  ) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    Color? face(String label) {
      final box = t.widget<AnimatedContainer>(
        find
            .ancestor(
              of: find.text(label),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      return (box.decoration! as BoxDecoration).color;
    }

    Future<void> tap(String label) async {
      final f = find.text(label);
      await down(t, 1, t.getCenter(f));
      await up(t, 1, t.getCenter(f));
      await t.pumpAndSettle();
    }

    expect(find.text('Swch'), findsNothing);
    expect(find.text('Num'), findsOneWidget);

    final capsOff = face('Caps');
    await tap('Caps');
    expect(e.sent, containsAllInOrder(<String>['k 58 1', 'k 58 0']));
    expect(face('Caps'), isNot(capsOff));
    await tap('Caps'); // leave it off
    expect(face('Caps'), capsOff);

    final numOff = face('Num');
    await tap('Num');
    expect(e.sent, containsAllInOrder(<String>['k 69 1', 'k 69 0']));
    expect(face('Num'), isNot(numOff));
    await tap('Num'); // leave it off
    expect(face('Num'), numOff);
  });
}
