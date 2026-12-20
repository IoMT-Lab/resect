import 'dart:async';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';
import 'comms_bus_provider.dart';
import 'comms_config_providers.dart';
import 'config_providers.dart';
import 'uart_terminal_buffer.dart';

/// A UART the current project exposes to the host, and the live link to it if
/// there is one.
@immutable
class TerminalEndpoint {
  const TerminalEndpoint({
    required this.peripheral,
    required this.port,
    this.link,
  });

  /// The `.repl` name — `uart0`.
  final String peripheral;
  final int port;

  /// Null until something connects. The terminal shows a disconnected state
  /// rather than vanishing, so a dropped link reads as "this went away"
  /// instead of "this never existed".
  final PeripheralLink? link;

  bool get isConnected => link?.isConnected ?? false;
}

/// Every UART in the project's platform that Renode opens a socket terminal
/// for.
///
/// Read off [PlatformSpec], so it holds for any firmware with a discovered
/// UART and is empty for firmware without one. Nothing here knows which
/// firmware is loaded.
final uartEndpointsProvider = Provider<List<({String peripheral, int port})>>((
  ref,
) {
  final platform = ref.watch(
    currentEmulatorProvider.select((e) => e?.platform),
  );
  if (platform == null) return const [];
  return [
    for (final p in platform.peripherals)
      if (protocolOfType(p.type) == CommsClass.uart &&
          p.endpoint is SocketBridgeEndpoint)
        (peripheral: p.name, port: (p.endpoint! as SocketBridgeEndpoint).port),
  ];
});

/// The live links, rebuilt whenever one attaches, detaches, or drops.
///
/// [CommsLinkService] is a mutable object behind a plain `Provider`, so
/// watching it alone tells you nothing about when its contents change. This
/// watches its change stream instead.
final liveLinksProvider = StreamProvider<List<PeripheralLink>>((ref) {
  final service = ref.watch(commsLinkServiceProvider);
  return service.changes;
});

/// What the terminal rail renders: the project's UART endpoints, each paired
/// with its link if one is live.
final terminalEndpointsProvider = Provider<List<TerminalEndpoint>>((ref) {
  if (!ref.watch(uartTerminalEnabledProvider)) return const [];
  final endpoints = ref.watch(uartEndpointsProvider);
  if (endpoints.isEmpty) return const [];

  // Seed from the service so the first build is right, then follow the stream.
  final service = ref.watch(commsLinkServiceProvider);
  final live =
      ref.watch(liveLinksProvider).valueOrNull ??
      service.links.toList(growable: false);
  final byName = {for (final l in live) l.peripheral: l};

  return [
    for (final e in endpoints)
      TerminalEndpoint(
        peripheral: e.peripheral,
        port: e.port,
        link: byName[e.peripheral],
      ),
  ];
});

/// Keeps a link open for each of the project's UART endpoints, and a
/// scrollback buffer per peripheral that survives the link.
///
/// Deliberately separate from `startCommsSession`, which attaches a host
/// *device* when `CommsProtocolConfig.attached` is set. Wanting to type at a
/// UART is a different intent and should not require pretending to want a
/// device — and `startCommsSession` is shared with the CLI, where a retry
/// budget spent on an unreachable endpoint would stall every headless run.
///
/// It supervises rather than connecting once. The synthesizer resets Renode
/// and re-issues the run's init commands on every iteration, so the socket
/// terminal is destroyed and recreated repeatedly; a single attach would give
/// a terminal that works for one iteration and then shows disconnected for
/// the rest of the run.
class UartTerminalController {
  UartTerminalController(this._ref) {
    // The change subscription reads providers from a stream callback, so it
    // has to die with the container. Without this it fires after teardown and
    // reads a disposed Ref.
    _ref.onDispose(() {
      _disposed = true;
      _retry?.cancel();
      _watch?.cancel();
      for (final b in _buffers.values) {
        b.dispose();
      }
      _buffers.clear();
    });
  }

  final Ref _ref;
  var _disposed = false;

  final Map<String, UartTerminalBuffer> _buffers = {};
  final Set<String> _supervised = {};
  StreamSubscription<List<PeripheralLink>>? _watch;
  Timer? _retry;
  var _reattaching = false;

  /// How often to retry an endpoint that is not attached.
  ///
  /// Link-change events alone are not enough. The socket terminal is created
  /// by the run's init commands and destroyed by every synthesizer reset, so
  /// an attach attempted a moment too early fails — and then no further link
  /// event arrives, because nothing changed. The pane stayed empty for the
  /// rest of the run with Renode listening the whole time.
  static const _retryInterval = Duration(seconds: 2);

  /// Scrollback for [peripheral], created on first use and kept afterwards.
  UartTerminalBuffer bufferFor(String peripheral) =>
      _buffers.putIfAbsent(peripheral, () => UartTerminalBuffer(peripheral));

  /// Begin supervising the project's UART endpoints. Call once a run is up —
  /// the socket terminal is created by the run's init commands, so connecting
  /// before them can only time out.
  Future<void> start() async {
    if (_disposed || !_ref.read(uartTerminalEnabledProvider)) return;
    // A new run starts a new console. Scrollback survives a run *ending* —
    // that is what [stop] is careful about — but carrying it into the next
    // run interleaves two boots in one pane with nothing marking the seam.
    for (final buffer in _buffers.values) {
      buffer.clear();
    }
    _supervised
      ..clear()
      ..addAll(_ref.read(uartEndpointsProvider).map((e) => e.peripheral));
    if (_supervised.isEmpty) return;

    await _watch?.cancel();
    _watch = _ref.read(commsLinkServiceProvider).changes.listen((_) {
      if (_disposed) return;
      _rebind();
      unawaited(_reattachDropped());
    });
    // Only the first attempt reports a failure in the pane. Later ones run on
    // every link change, including the drop that *is* a run ending — and
    // "nothing is listening" is true and useless at that moment.
    await _reattachDropped(announceFailures: true);

    _retry?.cancel();
    _retry = Timer.periodic(_retryInterval, (_) {
      if (_disposed || _supervised.isEmpty) return;
      unawaited(_reattachDropped());
    });
  }

  /// Stop supervising and drop exactly the links this controller opened.
  ///
  /// Scrollback is kept: a run ending is not a reason to lose what the
  /// firmware said.
  Future<void> stop() async {
    _retry?.cancel();
    _retry = null;
    await _watch?.cancel();
    _watch = null;
    if (_disposed) return;
    final service = _ref.read(commsLinkServiceProvider);
    for (final name in _supervised.toList()) {
      if (_ownedElsewhere(name)) continue;
      await service.detach(name);
    }
    _supervised.clear();
    _rebind();
  }

  /// True when the comms session opened this link for a configured device.
  /// One socket terminal takes one client, so the terminal shares that link
  /// rather than competing with it — and must not close it on the way out.
  bool _ownedElsewhere(String peripheral) =>
      _ref.read(commsSessionOwnedLinksProvider).contains(peripheral);

  /// The device to put back on [peripheral] when its link has dropped.
  ///
  /// A Renode reset between synthesizer iterations drops every link, and this
  /// controller is the only thing that re-attaches. Re-attaching with a silent
  /// device unconditionally — which is what it used to do — meant a configured
  /// Echo or scripted device lasted exactly one iteration and then vanished
  /// without a word.
  ///
  /// When the comms session opened the link, rebuild what the project asked
  /// for. When this controller opened it, silence is right: nothing is
  /// attached, and a person typing does not want a device answering over them.
  DeviceHandler _handlerToRestore(String peripheral) {
    if (!_ownedElsewhere(peripheral)) return const SilentDeviceHandler();
    // This peripheral's own device, not its bus's: a board with two UARTs
    // can echo one and leave the other silent, and restoring the wrong one
    // would put a device on a link nobody asked to have one.
    final config = _ref.read(commsDeviceConfigProvider)[peripheral];
    return config == null
        ? const SilentDeviceHandler()
        : deviceHandlerFor(config);
  }

  Future<void> _reattachDropped({bool announceFailures = false}) async {
    if (_disposed || _reattaching) return;
    _reattaching = true;
    try {
      final service = _ref.read(commsLinkServiceProvider);
      for (final e in _ref.read(uartEndpointsProvider)) {
        if (!_supervised.contains(e.peripheral)) continue;
        if (service.isAttached(e.peripheral)) continue;
        try {
          await service.attach(
            peripheral: e.peripheral,
            port: e.port,
            handler: _handlerToRestore(e.peripheral),
            // Short: the endpoint is opened by the run's init commands, so it
            // should already be there. A long budget would stall for half a
            // minute every time a platform declares an endpoint Renode never
            // opened — and the synthesizer's reset means this runs often.
            retries: 10,
            retryDelay: const Duration(milliseconds: 200),
          );
        } on LinkUnavailableException catch (err) {
          debugPrint('UART terminal: ${e.peripheral} unreachable ($err)');
          // Say so in the pane, but only when a run has just been started.
          // The run carries on without the socket — a peripheral whose
          // terminal could not be opened still works for the firmware — but
          // an empty pane is indistinguishable from firmware that has not
          // printed yet, so silence at that moment reads as a hang.
          if (!announceFailures) continue;
          bufferFor(e.peripheral).notice(
            '— no terminal on tcp/${e.port}: nothing is listening. '
            'The firmware still drives this peripheral; you just cannot '
            'reach it from here. —',
          );
        }
      }
      _rebind();
    } finally {
      _reattaching = false;
    }
  }

  void _rebind() {
    if (_disposed) return;
    final service = _ref.read(commsLinkServiceProvider);
    for (final entry in _buffers.entries) {
      final link = service.link(entry.key);
      entry.value.bind(link != null && link.isConnected ? link : null);
    }
  }

  @visibleForTesting
  Set<String> get supervised => Set.unmodifiable(_supervised);
}

/// Peripherals whose link belongs to the comms session (a configured host
/// device), so the terminal shares it instead of closing it.
final commsSessionOwnedLinksProvider = StateProvider<Set<String>>((ref) => {});

final uartTerminalControllerProvider = Provider<UartTerminalController>(
  UartTerminalController.new,
);
