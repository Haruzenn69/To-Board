import 'dart:io';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/host_scanner.dart';
import 'src/keyboard_surface.dart';
import 'src/settings_store.dart';
import 'src/touchpad_engine.dart';
import 'src/touchpad_settings.dart';
import 'src/touchpad_surface.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const TouchpadApp());
}

class TouchpadApp extends StatelessWidget {
  const TouchpadApp({super.key});

  static final _defaultDarkColorScheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF877AA9),
    brightness: Brightness.dark,
  );

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        final ColorScheme darkScheme =
            darkDynamic ?? _defaultDarkColorScheme;

        return MaterialApp(
          title: 'To Board',
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            colorScheme: darkScheme,
            scaffoldBackgroundColor: darkScheme.surface,
            useMaterial3: true,
          ),
          home: const TouchpadHome(),
        );
      },
    );
  }
}

class TouchpadHome extends StatefulWidget {
  const TouchpadHome({super.key});

  @override
  State<TouchpadHome> createState() => _TouchpadHomeState();
}

class _TouchpadHomeState extends State<TouchpadHome> {
  late final TouchpadEngine _engine;

  final bool _isAndroid = Platform.isAndroid;

  EngineState _state = const EngineState(EnginePhase.starting);

  bool _keyboardMode = false;

  TouchpadSettings _settings = const TouchpadSettings();

  @override
  void initState() {
    super.initState();
    // Phone talks to the daemon on the laptop. Default: localhost over
    // `adb reverse tcp:4321 tcp:4321`. If a serverHost was saved (LAN/hotspot
    // mode) the phone connects directly to the laptop's LAN address instead.
    _engine = TouchpadEngine(
      host: _isAndroid ? '127.0.0.1' : null,
      port: _isAndroid ? 4321 : null,
    );
    _engine.states.listen(_onState);
    _restoreSettingsAndConnect();
  }

  Future<void> _restoreSettingsAndConnect() async {
    final saved = await SettingsStore.load();
    if (!mounted) return;
    setState(() => _settings = saved);
    if (_isAndroid && saved.serverHost.isNotEmpty) {
      _engine.host = saved.serverHost;
    }
    await _engine.start();
  }

  void _onState(EngineState s) {
    if (mounted) setState(() => _state = s);
  }

  Future<void> _openSettings() async {
    final updated = await Navigator.of(context).push<TouchpadSettings>(
      MaterialPageRoute(
        builder: (ctx) => _SettingsPage(initial: _settings),
      ),
    );
    if (updated == null || !mounted) return;
    final hostChanged = updated.serverHost != _settings.serverHost;
    setState(() {
      _settings = updated;
      if (_isAndroid) {
        _engine.host = updated.serverHost.isEmpty
            ? '127.0.0.1'
            : updated.serverHost;
      }
    });
    SettingsStore.save(updated);
    if (hostChanged) await _engine.restart();
  }

  @override
  void dispose() {
    _engine.stop();
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (dotColor, label) = switch (_state.phase) {
      EnginePhase.ready => (const Color(0xFF00E676), 'Connected · ${_state.backend ?? ''}'),
      EnginePhase.starting => (const Color(0xFFFFB74D), 'Connecting…'),
      EnginePhase.lost => (const Color(0xFFFF5252), 'Disconnected'),
    };

    return Scaffold(
      backgroundColor: cs.surface,
      body: Column(
        children: [
          // Expressive top status & controls bar
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.only(left: 8, right: 8, top: 8, bottom: 0),
              child: Row(
                children: [
                  // Material 3 Expressive Status Pill
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: dotColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: dotColor.withValues(alpha: 0.28),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: dotColor.withValues(alpha: 0.6),
                                blurRadius: 6,
                                spreadRadius: 1,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          label,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.2,
                            color: dotColor == const Color(0xFF00E676)
                                ? cs.primary
                                : Colors.white70,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (_state.phase == EnginePhase.lost && _isAndroid) ...[
                    FilledButton.tonal(
                      onPressed: () => _engine.restart(),
                      style: FilledButton.styleFrom(
                        backgroundColor: cs.errorContainer,
                        foregroundColor: cs.onErrorContainer,
                        side: BorderSide(color: cs.error.withValues(alpha: 0.4), width: 1.2),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                        minimumSize: const Size(0, 36),
                        shape: const StadiumBorder(),
                      ),
                      child: const Text(
                        'Retry',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  // Touchpad gesture settings
                  IconButton(
                    tooltip: 'Settings',
                    onPressed: _openSettings,
                    icon: Icon(
                      Icons.settings_rounded,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                    style: IconButton.styleFrom(
                      minimumSize: const Size(36, 36),
                    ),
                  ),
                  const SizedBox(width: 4),
                  // Material 3 Expressive Mode Switch Button
                  FilledButton.tonalIcon(
                    key: const Key('mode-toggle'),
                    onPressed: () => setState(() => _keyboardMode = !_keyboardMode),
                    icon: Icon(
                      _keyboardMode ? Icons.touch_app_rounded : Icons.keyboard_rounded,
                      size: 17,
                    ),
                    label: Text(
                      _keyboardMode ? 'Touchpad' : 'Keyboard',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.3,
                      ),
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: cs.secondaryContainer,
                      foregroundColor: cs.onSecondaryContainer,
                      side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6), width: 1.2),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      minimumSize: const Size(0, 36),
                      shape: const StadiumBorder(),
                      elevation: 0,
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Active surface: either the touchpad or the virtual keyboard.
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: _keyboardMode
                  ? KeyboardSurface(
                      engine: _engine,
                      onSwitch: () => setState(() => _keyboardMode = false),
                    )
                  : TouchpadSurface(engine: _engine, settings: _settings),
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-page settings editor. Edits mutate a local copy and the page pops
/// with the resulting [TouchpadSettings] when the user saves.
class _SettingsPage extends StatefulWidget {
  const _SettingsPage({required this.initial});

  final TouchpadSettings initial;

  @override
  State<_SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<_SettingsPage> {
  late TouchpadSettings _s = widget.initial;
  late _ConnectionMode _mode = widget.initial.serverHost.trim().isEmpty
      ? _ConnectionMode.usb
      : _ConnectionMode.lan;
  late final TextEditingController _hostCtrl =
      TextEditingController(text: widget.initial.serverHost);
  bool _scanning = false;

  @override
  void dispose() {
    _hostCtrl.dispose();
    super.dispose();
  }

  void _done() {
    final host = _mode == _ConnectionMode.usb ? '' : _hostCtrl.text.trim();
    if (_mode == _ConnectionMode.lan && host.isEmpty) {
      _snack('Enter the laptop IP address or tap Scan.');
      return;
    }
    Navigator.of(context).pop(_s.copyWith(serverHost: host));
  }

  void _reset() {
    setState(() {
      _s = const TouchpadSettings();
      // Reset the Connection section too, otherwise a later Save would keep
      // the previous LAN host even though every other setting went back to
      // its default.
      _mode = _ConnectionMode.usb;
      _hostCtrl.clear();
    });
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _scan() async {
    FocusScope.of(context).unfocus();
    setState(() => _scanning = true);
    final t0 = DateTime.now();
    final hits = await scanForDaemon();
    if (!mounted) return;
    setState(() => _scanning = false);
    final elapsed = DateTime.now().difference(t0).inSeconds;
    if (hits.isEmpty) {
      _snack('No laptop found after ${elapsed}s. Make sure the daemon is '
          'running with --host 0.0.0.0 and port 4321 is allowed through the '
          'firewall.');
      return;
    }
    if (hits.length == 1) {
      _applyHost(hits.first);
      return;
    }
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('Found laptops',
                  style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            for (final h in hits)
              ListTile(
                leading: const Icon(Icons.laptop_mac_rounded),
                title: Text(h),
                onTap: () => Navigator.of(ctx).pop(h),
              ),
          ],
        ),
      ),
    );
    if (!mounted || pick == null) return;
    _applyHost(pick);
  }

  void _applyHost(String host) {
    setState(() {
      _mode = _ConnectionMode.lan;
      _hostCtrl.text = host;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        title: const Text('Settings'),
        titleTextStyle: Theme.of(context).textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
            ),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                _SettingsSection(
                  title: 'Pointer',
                  icon: Icons.ads_click_rounded,
                  children: [
                    _SliderTile(
                      label: 'Cursor sensitivity',
                      description:
                          'How far the cursor travels per finger swipe',
                      value: _s.cursorSensitivity,
                      min: 0.5,
                      max: 6,
                      step: 0.1,
                      valueLabel:
                          '${_s.cursorSensitivity.toStringAsFixed(1)}×',
                      onChanged: (v) => setState(
                          () => _s = _s.copyWith(cursorSensitivity: v)),
                    ),
                    const _SettingsDivider(),
                    _ToggleTile(
                      title: 'Natural scrolling',
                      subtitle: 'Content follows your fingers',
                      icon: Icons.swap_vert_rounded,
                      value: _s.naturalScroll,
                      onChanged: (v) => setState(
                          () => _s = _s.copyWith(naturalScroll: v)),
                    ),
                  ],
                ),
                _SettingsSection(
                  title: 'Scrolling',
                  icon: Icons.swipe_vertical_rounded,
                  children: [
                    _SliderTile(
                      label: 'Scroll speed',
                      description: 'Multiplier for two-finger scrolling',
                      value: _s.scrollScale,
                      min: 0.25,
                      max: 3,
                      step: 0.25,
                      valueLabel: '${_s.scrollScale.toStringAsFixed(2)}×',
                      onChanged: (v) =>
                          setState(() => _s = _s.copyWith(scrollScale: v)),
                    ),
                  ],
                ),
                _SettingsSection(
                  title: 'Gestures',
                  icon: Icons.gesture_rounded,
                  children: [
                    _ToggleTile(
                      title: '3-finger gestures',
                      subtitle:
                          'Tap for middle click · swipe for task view / app switch',
                      icon: Icons.touch_app_rounded,
                      value: _s.multiFingerGestures,
                      onChanged: (v) => setState(
                          () => _s = _s.copyWith(multiFingerGestures: v)),
                    ),
                    const _SettingsDivider(),
                    _ToggleTile(
                      title: 'Double-tap to drag',
                      subtitle: 'Double-tap, hold, then move',
                      icon: Icons.pan_tool_alt_rounded,
                      value: _s.dragLock,
                      onChanged: (v) =>
                          setState(() => _s = _s.copyWith(dragLock: v)),
                    ),
                  ],
                ),
                _SettingsSection(
                  title: 'Connection',
                  icon: Icons.cable_rounded,
                  children: [
                    _ModeSelector(
                      mode: _mode,
                      onChanged: (m) => setState(() => _mode = m),
                    ),
                    const SizedBox(height: 12),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      child: _mode == _ConnectionMode.usb
                          ? const _UsbHelp(key: ValueKey('usb'))
                          : _LanField(
                              key: const ValueKey('lan'),
                              controller: _hostCtrl,
                              scanning: _scanning,
                              onScan: _scan,
                            ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          border: Border(
            top: BorderSide(
              color: cs.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Row(
              children: [
                TextButton.icon(
                  onPressed: _reset,
                  icon: const Icon(Icons.restart_alt_rounded, size: 18),
                  label: const Text('Reset'),
                ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: _done,
                  icon: const Icon(Icons.check_rounded, size: 18),
                  label: const Text('Save'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

enum _ConnectionMode { usb, lan }

class _SettingsSection extends StatelessWidget {
  const _SettingsSection({
    required this.title,
    required this.icon,
    required this.children,
  });

  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Row(
              children: [
                Icon(icon, size: 16, color: cs.primary),
                const SizedBox(width: 8),
                Text(
                  title.toUpperCase(),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.1,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Material(
            color: cs.surfaceContainerHigh,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.35),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsDivider extends StatelessWidget {
  const _SettingsDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      color:
          Theme.of(context).colorScheme.outlineVariant.withValues(alpha: 0.4),
    );
  }
}

class _SliderTile extends StatelessWidget {
  const _SliderTile({
    required this.label,
    required this.description,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.valueLabel,
    required this.onChanged,
  });

  final String label;
  final String description;
  final double value;
  final double min;
  final double max;
  final double step;
  final String valueLabel;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final divisions = ((max - min) / step).round();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  valueLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            description,
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 4,
              overlayShape:
                  const RoundSliderOverlayShape(overlayRadius: 16),
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              label: valueLabel,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

class _ToggleTile extends StatelessWidget {
  const _ToggleTile({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      secondary: Icon(icon, size: 20, color: cs.onSurfaceVariant),
      title: Text(
        title,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
      ),
      value: value,
      onChanged: onChanged,
    );
  }
}

class _ModeSelector extends StatelessWidget {
  const _ModeSelector({required this.mode, required this.onChanged});

  final _ConnectionMode mode;
  final ValueChanged<_ConnectionMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<_ConnectionMode>(
      expandedInsets: EdgeInsets.zero,
      showSelectedIcon: false,
      segments: const [
        ButtonSegment(
          value: _ConnectionMode.usb,
          icon: Icon(Icons.usb_rounded, size: 18),
          label: Text('USB cable'),
        ),
        ButtonSegment(
          value: _ConnectionMode.lan,
          icon: Icon(Icons.wifi_rounded, size: 18),
          label: Text('Wi-Fi / LAN'),
        ),
      ],
      selected: {mode},
      onSelectionChanged: (s) => onChanged(s.first),
      style: SegmentedButton.styleFrom(
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}

class _UsbHelp extends StatelessWidget {
  const _UsbHelp({super.key});

  static const _command = 'adb reverse tcp:4321 tcp:4321';

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.usb_rounded, size: 18, color: cs.primary),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Plug the phone into the laptop with a USB cable',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'Run this once on the laptop, then keep USB debugging enabled:',
          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: cs.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  _command,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontFamilyFallback: const ['Consolas', 'Courier New'],
                    fontSize: 12,
                    color: cs.onSurface,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Copy command',
                onPressed: () {
                  Clipboard.setData(const ClipboardData(text: _command));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Command copied'),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
                icon: const Icon(Icons.copy_rounded, size: 18),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'No port forwarding or IP address needed.',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _LanField extends StatelessWidget {
  const _LanField({
    super.key,
    required this.controller,
    required this.scanning,
    required this.onScan,
  });

  final TextEditingController controller;
  final bool scanning;
  final VoidCallback onScan;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Laptop IP address',
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: controller,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '192.168.1.10',
                  prefixIcon: const Icon(Icons.laptop_mac_rounded, size: 18),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 48,
              child: FilledButton.tonalIcon(
                onPressed: scanning ? null : onScan,
                icon: scanning
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: cs.primary,
                        ),
                      )
                    : const Icon(Icons.wifi_find_rounded, size: 18),
                label: const Text('Scan'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'Both devices must share the same Wi-Fi or hotspot. Start the daemon '
          'with --host 0.0.0.0.',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}
