import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

enum EnginePhase { starting, ready, lost }

class EngineState {
  final EnginePhase phase;
  final String? backend;
  final String? message;

  const EngineState(this.phase, {this.backend, this.message});
}

/// Lock-LED state of the desktop keyboard (physical or injected).
class KeyboardLockState {
  final bool capsLock;
  final bool numLock;

  const KeyboardLockState({required this.capsLock, required this.numLock});

  @override
  bool operator ==(Object other) =>
      other is KeyboardLockState &&
      other.capsLock == capsLock &&
      other.numLock == numLock;

  @override
  int get hashCode => Object.hash(capsLock, numLock);

  @override
  String toString() => 'KeyboardLockState(capsLock: $capsLock, numLock: $numLock)';
}

/// A physical desktop key press/release mirrored by the daemon. [code] is an
/// evdev code; a negative code means "release everything" (new session).
class PhysicalKeyEvent {
  final int code;
  final bool down;

  const PhysicalKeyEvent(this.code, this.down);

  @override
  String toString() => 'PhysicalKeyEvent($code, down: $down)';
}

enum PhysicalPointerKind { move, button }

/// Physical desktop pointer activity mirrored by the daemon.
class PhysicalPointerEvent {
  final PhysicalPointerKind kind;
  final double dx;
  final double dy;
  final int button;
  final bool down;

  const PhysicalPointerEvent.move(this.dx, this.dy)
      : kind = PhysicalPointerKind.move,
        button = 0,
        down = false;

  const PhysicalPointerEvent.button(this.button, this.down)
      : kind = PhysicalPointerKind.button,
        dx = 0,
        dy = 0;

  @override
  String toString() => kind == PhysicalPointerKind.move
      ? 'PhysicalPointerEvent.move($dx, $dy)'
      : 'PhysicalPointerEvent.button($button, down: $down)';
}

/// One physical precision-touchpad contact, in normalised 0..1 pad space.
class PhysicalTouchEvent {
  const PhysicalTouchEvent(this.id, this.down, this.x, this.y);

  final int id;
  final bool down;
  final double x;
  final double y;

  @override
  String toString() =>
      'PhysicalTouchEvent($id, down: $down, x: $x, y: $y)';
}

/// Abstraction over the two ways the app talks to the input daemon:
/// a local helper subprocess (desktop) or a TCP connection (phone / remote).
abstract class InputTransport {
  Stream<EngineState> get states;

  /// Called for every `locks <caps> <num>` line from the daemon.
  void Function(KeyboardLockState state)? onLocks;

  /// Called for every `key <code> <0|1>` line from the daemon.
  void Function(PhysicalKeyEvent event)? onPhysicalKey;

  /// Called for every `ptr ...` / `ptrbtn ...` line from the daemon.
  void Function(PhysicalPointerEvent event)? onPhysicalPointer;

  /// Called for every `pad <id> <tip> <x> <y>` precision-touchpad contact.
  void Function(PhysicalTouchEvent event)? onPhysicalTouch;

  Future<void> start();
  Future<void> stop();
  void send(String line);
  void dispose();
}

// ---------------------------------------------------------------------------
// Local: spawns the native "touchpad-helper" binary and speaks over stdin.
// ---------------------------------------------------------------------------

class _LocalProcessTransport implements InputTransport {
  _LocalProcessTransport({this._helperPath});

  final String? _helperPath;
  final StreamController<EngineState> _states =
      StreamController<EngineState>.broadcast();
  Process? _proc;
  bool _running = false;

  @override
  void Function(KeyboardLockState state)? onLocks;

  @override
  void Function(PhysicalKeyEvent event)? onPhysicalKey;

  @override
  void Function(PhysicalPointerEvent event)? onPhysicalPointer;

  @override
  void Function(PhysicalTouchEvent event)? onPhysicalTouch;

  @override
  Stream<EngineState> get states => _states.stream;

  @override
  Future<void> start() async {
    if (_running) return;
    _running = true;
    // The helper process lives until stop(), so run the loop in the
    // background and let start() complete once it has been kicked off.
    unawaited(_run().catchError((Object e) {
      debugPrint('[helper] transport error: $e');
    }));
  }

  @override
  Future<void> stop() async {
    _running = false;
    final p = _proc;
    _proc = null;
    if (p != null) {
      try {
        p.stdin.writeln('quit');
      } catch (_) {}
      p.kill();
      await p.exitCode;
    }
  }

  Future<void> _run() async {
    while (_running) {
      final path = await _resolveHelper();
      if (path == null) {
        _emit(EnginePhase.lost, message: 'helper not found');
        break;
      }
      Process? p;
      try {
        p = await Process.start(path, const []);
      } catch (e) {
        _emit(EnginePhase.lost, message: 'spawn failed: ${e.toString()}');
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      if (!_running) {
        p.kill();
        return;
      }
      _proc = p;
      _emit(EnginePhase.starting);
      p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_onLine);
      p.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(
          (l) => debugPrint('[helper] $l'));
      final code = await p.exitCode;
      if (_proc == p) {
        _proc = null;
        _emit(EnginePhase.lost, message: 'exited ($code)');
      }
      if (_running) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<String?> _resolveHelper() async {
    if (_helperPath != null && await _executable(_helperPath)) {
      return _helperPath;
    }
    // Windows binaries use a .exe suffix; on POSIX keep the plain name.
    final exeSuffix = Platform.isWindows ? '.exe' : '';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final cwd = Directory.current.path;
    final candidates = <String>[
      '$exeDir/touchpad-helper$exeSuffix',
      '$exeDir/lib/touchpad-helper$exeSuffix',
      '$cwd/native/touchpad-helper$exeSuffix',
      '$cwd/native/build/touchpad-helper$exeSuffix',
    ];
    for (final c in candidates) {
      if (await _executable(c)) return c;
    }
    return null;
  }

  static Future<bool> _executable(String path) async {
    final f = File(path);
    if (!await f.exists()) return false;
    // Windows has no `test -x`; any existing file may be spawned.
    if (Platform.isWindows) return true;
    return Process.run('test', ['-x', path]).then((r) => r.exitCode == 0);
  }

  void _onLine(String line) {
    final locks = _parseLocksLine(line);
    if (locks != null) {
      onLocks?.call(locks);
      return;
    }
    final key = _parsePhysicalKeyLine(line);
    if (key != null) {
      onPhysicalKey?.call(key);
      return;
    }
    final ptr = _parsePointerLine(line);
    if (ptr != null) {
      onPhysicalPointer?.call(ptr);
      return;
    }
    final pad = _parsePhysicalTouchLine(line);
    if (pad != null) {
      onPhysicalTouch?.call(pad);
      return;
    }
    final state = _parseStateLine(line);
    if (state != null) {
      _emit(state.phase, backend: state.backend, message: state.message);
    }
  }

  void _emit(EnginePhase phase, {String? backend, String? message}) {
    if (!_states.isClosed) {
      _states.add(EngineState(phase, backend: backend, message: message));
    }
  }

  @override
  void send(String line) {
    final p = _proc;
    if (p == null) return;
    try {
      p.stdin.writeln(line);
    } catch (_) {}
  }

  @override
  void dispose() {
    _running = false;
    if (!_states.isClosed) _states.close();
  }
}

// ---------------------------------------------------------------------------
// Remote: TCP client to a daemon (desktop running `touchpad-helper --listen`).
// With USB: `adb reverse tcp:PORT tcp:PORT` then connect to 127.0.0.1:PORT.
// ---------------------------------------------------------------------------

class _SocketTransport implements InputTransport {
  _SocketTransport({required this.host, required this.port}) {
    assert(host.isNotEmpty);
    assert(port > 0 && port < 65536);
  }

  final String host;
  final int port;
  final StreamController<EngineState> _states =
      StreamController<EngineState>.broadcast();
  Socket? _socket;
  bool _running = false;
  Timer? _heartbeat;
  DateTime _lastLine = DateTime.now();

  @override
  void Function(KeyboardLockState state)? onLocks;

  @override
  void Function(PhysicalKeyEvent event)? onPhysicalKey;

  @override
  void Function(PhysicalPointerEvent event)? onPhysicalPointer;

  @override
  void Function(PhysicalTouchEvent event)? onPhysicalTouch;

  /// A silently dropped Wi-Fi/USB link (no FIN/RST) can leave the socket open
  /// forever and the UI stuck on "Connected". Ping the daemon and mark the
  /// link lost if nothing comes back within [_heartbeatTimeout].
  static const _heartbeatInterval = Duration(seconds: 2);
  static const _heartbeatTimeout = Duration(seconds: 8);

  @override
  Stream<EngineState> get states => _states.stream;

  @override
  Future<void> start() async {
    if (_running) return;
    _running = true;
    // Reconnect/read loop runs for the lifetime of the transport; start()
    // returns immediately instead of blocking until the link closes.
    unawaited(_run().catchError((Object e) {
      _emit(EnginePhase.lost, message: 'transport error');
    }));
  }

  @override
  Future<void> stop() async {
    _running = false;
    _heartbeat?.cancel();
    _heartbeat = null;
    _socket?.destroy();
    _socket = null;
  }

  Future<void> _run() async {
    while (_running) {
      Socket? sock;
      try {
        sock = await Socket.connect(host, port,
            timeout: const Duration(seconds: 4));
      } catch (_) {
        _emit(EnginePhase.lost, message: 'cannot reach $host:$port');
        if (_running) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        continue;
      }
      if (!_running) {
        sock.destroy();
        return;
      }
      _socket = sock;
      final active = sock;
      _emit(EnginePhase.starting);
      _lastLine = DateTime.now();
      _heartbeat?.cancel();
      _heartbeat = Timer.periodic(_heartbeatInterval, (_) {
        if (!_running || _socket != active) return;
        if (DateTime.now().difference(_lastLine) > _heartbeatTimeout) {
          _emit(EnginePhase.lost, message: 'connection timeout');
          active.destroy();
          return;
        }
        try {
          active.write('ping\n');
        } catch (_) {
          active.destroy();
        }
      });
      final sub = utf8.decoder
          .bind(sock)
          .transform(const LineSplitter())
          .listen(_onLine, onError: (Object e) {
        _emit(EnginePhase.lost, message: 'read error');
      });
      await sock.done.then((_) {}, onError: (_) {});
      _heartbeat?.cancel();
      _heartbeat = null;
      await sub.cancel();
      if (_socket == sock) {
        _socket = null;
      }
      _emit(EnginePhase.lost, message: 'connection closed');
      if (_running) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  }

  void _onLine(String line) {
    _lastLine = DateTime.now();
    final locks = _parseLocksLine(line);
    if (locks != null) {
      onLocks?.call(locks);
      return;
    }
    final key = _parsePhysicalKeyLine(line);
    if (key != null) {
      onPhysicalKey?.call(key);
      return;
    }
    final ptr = _parsePointerLine(line);
    if (ptr != null) {
      onPhysicalPointer?.call(ptr);
      return;
    }
    final pad = _parsePhysicalTouchLine(line);
    if (pad != null) {
      onPhysicalTouch?.call(pad);
      return;
    }
    final state = _parseStateLine(line);
    if (state != null) {
      _emit(state.phase, backend: state.backend, message: state.message);
    }
  }

  void _emit(EnginePhase phase, {String? backend, String? message}) {
    if (!_states.isClosed) {
      _states.add(EngineState(phase, backend: backend, message: message));
    }
  }

  @override
  void send(String line) {
    final s = _socket;
    if (s == null) return;
    try {
      s.write(line);
      s.write('\n');
      // Never let a write race with a remote close crash the app: flush()
      // reports a closed/broken socket as an async error, so swallow it.
      unawaited(s.flush().catchError((Object _) {}));
    } catch (_) {}
  }

  @override
  void dispose() {
    _running = false;
    _heartbeat?.cancel();
    _heartbeat = null;
    if (!_states.isClosed) _states.close();
  }
}

// ---------------------------------------------------------------------------
// Engine facade: pick a transport and expose the touchpad protocol.
// ---------------------------------------------------------------------------

/// Backends that expose a native multi-touch touchpad and therefore consume
/// raw `t` touch frames instead of synthetic gesture commands:
/// Linux uinput and the Windows 11 synthetic precision touchpad.
const Set<String> _rawTouchBackends = <String>{'uinput', 'win32-touchpad'};

/// "ready backend=uinput" -> "uinput"
String? _parseBackend(String rest) {
  final payload = rest.substring('ready '.length).trim();
  return payload.startsWith('backend=')
      ? payload.substring('backend='.length)
      : payload;
}

/// "locks 1 0" -> Caps on, Num Lock off. Shared by both transports.
KeyboardLockState? _parseLocksLine(String line) {
  if (!line.startsWith('locks ')) return null;
  final parts = line.substring(6).trim().split(RegExp(r'[\s,]+'));
  if (parts.length < 2) return null;
  return KeyboardLockState(
    capsLock: parts[0] == '1',
    numLock: parts[1] == '1',
  );
}

/// "key 30 1" -> physical A pressed; "key -1 0" -> release all.
PhysicalKeyEvent? _parsePhysicalKeyLine(String line) {
  if (!line.startsWith('key ')) return null;
  final parts = line.substring(4).trim().split(RegExp(r'[\s,]+'));
  if (parts.length < 2) return null;
  final code = int.tryParse(parts[0]);
  if (code == null) return null;
  return PhysicalKeyEvent(code, parts[1] == '1');
}

/// `ptr <dx> <dy>` (movement) or `ptrbtn <btn> <0|1>` (button).
PhysicalPointerEvent? _parsePointerLine(String line) {
  if (line.startsWith('ptrbtn ')) {
    final parts = line.substring(7).trim().split(RegExp(r'[\s,]+'));
    if (parts.length < 2) return null;
    final btn = int.tryParse(parts[0]);
    if (btn == null) return null;
    return PhysicalPointerEvent.button(btn, parts[1] == '1');
  }
  if (line.startsWith('ptr ')) {
    final parts = line.substring(4).trim().split(RegExp(r'[\s,]+'));
    if (parts.length < 2) return null;
    final dx = double.tryParse(parts[0]);
    final dy = double.tryParse(parts[1]);
    if (dx == null || dy == null) return null;
    return PhysicalPointerEvent.move(dx, dy);
  }
  return null;
}

/// `pad <id> <tip> <x> <y>` where x/y are 0..1000 across the physical pad.
PhysicalTouchEvent? _parsePhysicalTouchLine(String line) {
  if (!line.startsWith('pad ')) return null;
  final parts = line.substring(4).trim().split(RegExp(r'[\s,]+'));
  if (parts.length < 4) return null;
  final id = int.tryParse(parts[0]);
  final x = int.tryParse(parts[2]);
  final y = int.tryParse(parts[3]);
  if (id == null || x == null || y == null) return null;
  if (id < 0 || id > 15) return null;
  return PhysicalTouchEvent(
    id,
    parts[1] == '1',
    (x.clamp(0, 1000)) / 1000,
    (y.clamp(0, 1000)) / 1000,
  );
}

/// Parse one daemon `state ...` line into an [EngineState]. Shared by both
/// transports so the protocol stays decoded in exactly one place.
EngineState? _parseStateLine(String line) {
  if (!line.startsWith('state ')) return null;
  final rest = line.substring(6);
  if (rest == 'connecting') {
    return const EngineState(EnginePhase.starting);
  }
  if (rest.startsWith('ready ')) {
    return EngineState(EnginePhase.ready, backend: _parseBackend(rest));
  }
  if (rest.startsWith('lost ')) {
    return EngineState(EnginePhase.lost, message: rest.substring(5));
  }
  return null;
}

class TouchpadEngine {
  TouchpadEngine({this._helperPath, this.host, this.port});

  final String? _helperPath;

  /// When set (and [port] is set), talk to a remote daemon over TCP.
  String? host;
  int? port;

  final StreamController<EngineState> _states =
      StreamController<EngineState>.broadcast();
  final StreamController<KeyboardLockState> _locks =
      StreamController<KeyboardLockState>.broadcast();
  final StreamController<PhysicalKeyEvent> _physicalKeys =
      StreamController<PhysicalKeyEvent>.broadcast();
  final StreamController<PhysicalPointerEvent> _physicalPointer =
      StreamController<PhysicalPointerEvent>.broadcast();
  final StreamController<PhysicalTouchEvent> _physicalTouch =
      StreamController<PhysicalTouchEvent>.broadcast();
  InputTransport? _transport;
  StreamSubscription<EngineState>? _sub;
  EnginePhase _phase = EnginePhase.starting;
  bool _rawTouchpad = false;
  bool _capsLock = false;
  bool _numLock = false;

  bool get remote => host != null && port != null;
  EnginePhase get phase => _phase;
  bool get isReady => _phase == EnginePhase.ready;

  /// True once the daemon announced a uinput touchpad: the app then streams
  /// raw touch frames instead of synthetic gesture commands.
  bool get wantsRawTouch => _rawTouchpad;
  Stream<EngineState> get states => _states.stream;

  bool get capsLock => _capsLock;
  bool get numLock => _numLock;
  Stream<KeyboardLockState> get locks => _locks.stream;

  /// Physical desktop key presses/releases, for mirroring the highlights.
  Stream<PhysicalKeyEvent> get physicalKeys => _physicalKeys.stream;

  /// Physical desktop pointer movement/buttons, for the cursor trail.
  Stream<PhysicalPointerEvent> get physicalPointer =>
      _physicalPointer.stream;

  /// Physical precision-touchpad contacts, for finger-count trails.
  Stream<PhysicalTouchEvent> get physicalTouch => _physicalTouch.stream;

  Future<void> start() async {
    final t = remote
        ? _SocketTransport(host: host!, port: port!)
        : _LocalProcessTransport(helperPath: _helperPath);
    _transport = t;
    t.onLocks = _onLocks;
    t.onPhysicalKey = _onPhysicalKey;
    t.onPhysicalPointer = _onPhysicalPointer;
    t.onPhysicalTouch = _onPhysicalTouch;
    _sub = t.states.listen(_onState);
    await t.start();
  }

  Future<void> restart() async {
    await stop();
    await start();
  }

  Future<void> stop() async {
    final t = _transport;
    _transport = null;
    await _sub?.cancel();
    _sub = null;
    if (t != null) {
      await t.stop();
      // Release the transport's stream; a restart builds a fresh transport.
      t.dispose();
    }
    _phase = EnginePhase.starting;
    _rawTouchpad = false;
    // Tell listeners too, otherwise a UI that is torn down/restarted can keep
    // showing "Connected" from the last ready state.
    if (!_states.isClosed) {
      _states.add(const EngineState(EnginePhase.starting));
    }
  }

  void _onState(EngineState s) {
    _phase = s.phase;
    _rawTouchpad = s.phase == EnginePhase.ready &&
        _rawTouchBackends.contains(s.backend);
    if (!_states.isClosed) {
      _states.add(s);
    }
  }

  void _onLocks(KeyboardLockState state) {
    if (state == KeyboardLockState(capsLock: _capsLock, numLock: _numLock)) {
      return;
    }
    _capsLock = state.capsLock;
    _numLock = state.numLock;
    if (!_locks.isClosed) {
      _locks.add(state);
    }
  }

  /// Mirror an optimistic lock toggle from the on-screen keyboard while the
  /// daemon round-trip is in flight (and to keep the cache across remounts).
  void noteLocks({required bool capsLock, required bool numLock}) {
    _onLocks(KeyboardLockState(capsLock: capsLock, numLock: numLock));
  }

  void _onPhysicalKey(PhysicalKeyEvent event) {
    if (!_physicalKeys.isClosed) {
      _physicalKeys.add(event);
    }
  }

  void _onPhysicalPointer(PhysicalPointerEvent event) {
    if (!_physicalPointer.isClosed) {
      _physicalPointer.add(event);
    }
  }

  void _onPhysicalTouch(PhysicalTouchEvent event) {
    if (!_physicalTouch.isClosed) {
      _physicalTouch.add(event);
    }
  }

  void sendLine(String line) => _transport?.send(line);

  String _f(double v) => v.toStringAsFixed(2);

  void moveBy(double dx, double dy) => sendLine('m ${_f(dx)} ${_f(dy)}');

  void button(int btn, bool down) => sendLine('b $btn ${down ? 1 : 0}');

  void click(int btn) {
    button(btn, true);
    button(btn, false);
  }

  /// Single-command click (press+release inside the daemon). Prefer this over
  /// [click]: it survives lossy transports that drop half of a two-packet pair.
  void clickTap(int btn) => sendLine('c $btn');

  /// Smooth scroll delta, in logical pixels on the pad surface.
  void scrollSmooth(double dx, double dy) =>
      sendLine('s ${_f(dx)} ${_f(dy)}');

  void scrollDiscrete(int dx, int dy) => sendLine('d $dx $dy');

  void scrollStop() => sendLine('q');

  void key(int code, bool down) => sendLine('k $code ${down ? 1 : 0}');

  /// Tap a key chord (e.g. Alt+Tab) as a single atomic daemon-side burst:
  /// presses and releases are bundled in one 'ch' line so a lost packet can
  /// never leave a modifier stuck. Used by multi-finger swipe gestures.
  void chord(Iterable<int> codes) {
    sendLine('ch ${codes.join(',')}');
  }

  /// Create (true) or destroy (false) the separate virtual keyboard device.
  void keyboardMode(bool on) => sendLine('kb ${on ? 1 : 0}');

  void dispose() {
    _physicalTouch.close();
    _physicalPointer.close();
    _physicalKeys.close();
    _locks.close();
    _states.close();
  }
}

/// Modifier keys sent over the protocol (mapped to evdev codes natively).
const kModifierCtrl = 1;
const kModifierShift = 2;
const kModifierAlt = 3;
const kModifierSuper = 4;