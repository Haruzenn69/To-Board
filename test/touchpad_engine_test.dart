import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:touchpad/src/touchpad_engine.dart' as tp;

/// Regression: the daemon announces `state ready backend=uinput`; the engine
/// must set wantsRawTouch ONLY for the real backend name (after the `=`) and
/// not for the whole "backend=uinput" token.
void main() {
  Future<tp.TouchpadEngine> connectAndAnnounce(
    String stateLine,
    Completer<tp.EngineState> saw,
  ) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.write('$stateLine\n');
    });
    final e = tp.TouchpadEngine(host: server.address.address, port: server.port);
    e.states.listen((s) {
      if (s.phase == tp.EnginePhase.ready && !saw.isCompleted) {
        saw.complete(s);
      }
    }, onError: (_) {});
    // Do not await start(): its socket loop only returns when the peer closes.
    unawaited(e.start());
    return e;
  }

  test('uinput backend enables raw touch mode', () async {
    final saw = Completer<tp.EngineState>();
    final e = await connectAndAnnounce('state ready backend=uinput', saw);

    final s = await saw.future.timeout(const Duration(seconds: 5));
    expect(s.phase, tp.EnginePhase.ready);
    expect(s.backend, 'uinput');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(e.wantsRawTouch, isTrue);

    await e.stop();
  });

  test('locks line updates Caps/Num Lock state', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.write('state ready backend=win32\nlocks 1 0\n');
    });
    final e = tp.TouchpadEngine(host: server.address.address, port: server.port);
    final seen = Completer<tp.KeyboardLockState>();
    e.locks.listen((l) {
      if (!seen.isCompleted) seen.complete(l);
    });
    unawaited(e.start());

    final l = await seen.future.timeout(const Duration(seconds: 5));
    expect(l.capsLock, isTrue);
    expect(l.numLock, isFalse);
    expect(e.capsLock, isTrue);
    expect(e.numLock, isFalse);

    await e.stop();
  });

  test('key lines surface physical key events', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.write('state ready backend=win32\n'
          'key 30 1\nkey 30 0\nkey -1 0\n');
    });
    final e = tp.TouchpadEngine(host: server.address.address, port: server.port);
    final events = <tp.PhysicalKeyEvent>[];
    final done = Completer<void>();
    e.physicalKeys.listen((ev) {
      events.add(ev);
      if (events.length == 3 && !done.isCompleted) done.complete();
    });
    unawaited(e.start());

    await done.future.timeout(const Duration(seconds: 5));
    expect(events.map((e) => e.code), <int>[30, 30, -1]);
    expect(events.map((e) => e.down), <bool>[true, false, false]);

    await e.stop();
  });

  test('ptr lines surface physical pointer events', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.write('state ready backend=win32\n'
          'ptr 5 -3\nptrbtn 1 1\nptrbtn 1 0\n');
    });
    final e = tp.TouchpadEngine(host: server.address.address, port: server.port);
    final events = <tp.PhysicalPointerEvent>[];
    final done = Completer<void>();
    e.physicalPointer.listen((ev) {
      events.add(ev);
      if (events.length == 3 && !done.isCompleted) done.complete();
    });
    unawaited(e.start());

    await done.future.timeout(const Duration(seconds: 5));
    expect(events[0].kind, tp.PhysicalPointerKind.move);
    expect(events[0].dx, 5);
    expect(events[0].dy, -3);
    expect(events[1].kind, tp.PhysicalPointerKind.button);
    expect(events[1].button, 1);
    expect(events[1].down, isTrue);
    expect(events[2].down, isFalse);

    await e.stop();
  });

  test('pad lines surface physical touchpad contacts', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      s.write('state ready backend=win32\n'
          'pad 0 1 250 750\npad 0 0 250 750\n');
    });
    final e = tp.TouchpadEngine(host: server.address.address, port: server.port);
    final events = <tp.PhysicalTouchEvent>[];
    final done = Completer<void>();
    e.physicalTouch.listen((ev) {
      events.add(ev);
      if (events.length == 2 && !done.isCompleted) done.complete();
    });
    unawaited(e.start());

    await done.future.timeout(const Duration(seconds: 5));
    expect(events[0].id, 0);
    expect(events[0].down, isTrue);
    expect(events[0].x, closeTo(0.25, 0.001));
    expect(events[0].y, closeTo(0.75, 0.001));
    expect(events[1].down, isFalse);

    await e.stop();
  });

  test('x11 backend stays in synthetic mode', () async {
    final saw = Completer<tp.EngineState>();
    final e = await connectAndAnnounce('state ready backend=x11', saw);

    final s = await saw.future.timeout(const Duration(seconds: 5));
    expect(s.backend, 'x11');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(e.wantsRawTouch, isFalse);

    await e.stop();
  });
}