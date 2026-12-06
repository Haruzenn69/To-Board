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

  testWidgets('pressing a key sends down then up', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final a = find.text('A');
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

  testWidgets('pointer cancel releases the key', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final upKey = find.text('\u2191');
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

  testWidgets('F11/F12 use real evdev codes and Enter keeps normal color', (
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

    await tap('F11');
    expect(e.sent, containsAllInOrder(<String>['k 87 1', 'k 87 0']));
    expect(e.sent.where((s) => s == 'k 69 1'), isEmpty);

    await tap('F12');
    expect(e.sent, containsAllInOrder(<String>['k 88 1', 'k 88 0']));

    // Enter must look like a regular key now, not the old accent color.
    expect(face('Enter'), face('A'));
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

    final normal = face('A');

    e.emitPhysical(30, true);
    await t.pumpAndSettle();
    expect(face('A'), isNot(normal));

    e.emitPhysical(30, false);
    await t.pumpAndSettle();
    expect(face('A'), normal);

    // A session reset clears any stale highlight.
    e.emitPhysical(30, true);
    await t.pumpAndSettle();
    expect(face('A'), isNot(normal));
    e.emitPhysical(-1, false);
    await t.pumpAndSettle();
    expect(face('A'), normal);
  });

  testWidgets('unmounting releases any held keys before kb 0', (t) async {
    final e = _FakeEngine();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KeyboardSurface(engine: e)),
      ),
    );
    e.sent.clear();

    final shift = find.text('\u21E7');
    await down(t, 1, t.getCenter(shift.first));
    await t.pump();
    expect(e.sent, contains('k 42 1'));

    await t.pumpWidget(MaterialApp(home: const Scaffold()));
    expect(e.sent, contains('k 42 0'));
    expect(e.sent.last, 'kb 0');
  });

  testWidgets('NumLk replaces Swch; Caps and NumLk highlight when locked', (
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
    expect(find.text('NumLk'), findsOneWidget);

    final capsOff = face('Caps');
    await tap('Caps');
    expect(e.sent, containsAllInOrder(<String>['k 58 1', 'k 58 0']));
    expect(face('Caps'), isNot(capsOff));
    await tap('Caps'); // leave it off
    expect(face('Caps'), capsOff);

    final numOff = face('NumLk');
    await tap('NumLk');
    expect(e.sent, containsAllInOrder(<String>['k 69 1', 'k 69 0']));
    expect(face('NumLk'), isNot(numOff));
    await tap('NumLk'); // leave it off
    expect(face('NumLk'), numOff);
  });
}
