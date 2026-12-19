/// Derives the Renode Monitor commands that wire a platform's peripherals to
/// the host.
///
/// A `.repl` *declares* a peripheral; it does not connect it to anything. The
/// connection is a runtime Monitor command, which is why this is separate from
/// the `.repl` renderer: the renderer produces platform description content,
/// this produces commands issued after `LoadPlatformDescription`.
///
/// ## Why the command strings are built here
///
/// The `renode` package has identical builders — `createUartSocketBridge` and
/// `connectDeviceToBus` in `lib/src/commands.dart` — but `commands.dart` is
/// **not exported** from `package:renode/renode.dart`, so they cannot be
/// called from outside the package without an `implementation_imports`
/// violation. Resect already handles this the same way elsewhere:
/// `DartEmulationController.addHookAtSymbolCommand` builds its own string
/// despite the package having `addHookAtSymbol`. These must stay in lockstep
/// with the package's versions if that package changes its emitted syntax.
library;

import '../../data/models/platform_spec.dart';

/// `emulation CreateServerSocketTerminal <port> "<name>" <telnet> <flush>`
///
/// Renode's signature is
/// `(Int32 port, String name, Boolean telnetMode = True,
///   Boolean flushOnConnect = False)`.
///
/// Both defaults are wrong for this use and are always passed explicitly:
///   * `telnetMode` must be **false**, or the stream carries telnet
///     negotiation bytes instead of raw UART data.
///   * `flushOnConnect` must usually be **false**. Despite the name it
///     DISCARDS output buffered before a client attached
///     (`SocketServerProvider.cs:426` swaps in a fresh empty queue), so true
///     would throw away all of early boot — Resect connects only after
///     issuing the init commands.
String createServerSocketTerminal(int port, String terminalName,
        {bool flushOnConnect = false}) =>
    'emulation CreateServerSocketTerminal $port "$terminalName" false '
    '${flushOnConnect ? 'true' : 'false'}';

/// `connector Connect <device> <terminal>`
String connectorConnect(String device, String terminal) =>
    'connector Connect $device $terminal';

/// Whether [command] is endpoint wiring produced by this file.
///
/// Endpoint wiring is host-side plumbing: it opens a socket so a person or a
/// device model can reach a peripheral. The firmware drives the peripheral
/// through its registers either way, so a failure here costs the terminal,
/// not the run — exactly as a failure to *attach* to the socket already does
/// (`startCommsSession` catches `LinkUnavailableException` and continues).
///
/// Before this existed, a port Renode could not bind took the whole run down
/// at boot. That mattered because the ports are chosen by Resect and, since
/// the Comms panel started moving them, by the user.
///
/// The predicate lives beside the generators deliberately: if a third kind of
/// endpoint command is added above, this is the function that has to learn
/// about it, and it is three lines away.
bool isEndpointCommand(String command) {
  final c = command.trimLeft();
  return c.startsWith('emulation CreateServerSocketTerminal ') ||
      c.startsWith('connector Connect ');
}

/// Setup commands for every peripheral that declares one, in declaration
/// order. Feed the result through the existing `initCommands` path.
///
/// Only [SocketBridgeEndpoint] produces setup commands.
/// [MonitorMethodEndpoint] is invoked on demand — see [monitorMethodCommand] —
/// because it represents an event ("the sensor took a reading"), not a
/// connection to establish at boot.
List<String> deriveEndpointCommands(PlatformSpec platform) {
  final cmds = <String>[];
  final portsSeen = <int, String>{};
  final namesSeen = <String, String>{};

  for (final p in platform.peripherals) {
    final endpoint = p.endpoint;
    if (endpoint is! SocketBridgeEndpoint) continue;

    if (endpoint.port < 1 || endpoint.port > 65535) {
      throw ArgumentError(
          'Peripheral "${p.name}" has socket bridge port ${endpoint.port}, '
          'outside 1-65535.');
    }
    if (endpoint.bridgeName.trim().isEmpty) {
      throw ArgumentError('Peripheral "${p.name}" has an empty bridge name.');
    }
    final clash = portsSeen[endpoint.port];
    if (clash != null) {
      throw ArgumentError(
          'Peripherals "$clash" and "${p.name}" both bind port '
          '${endpoint.port}; the second terminal would fail to listen.');
    }
    final nameClash = namesSeen[endpoint.bridgeName];
    if (nameClash != null) {
      throw ArgumentError(
          'Peripherals "$nameClash" and "${p.name}" both use bridge name '
          '"${endpoint.bridgeName}".');
    }

    // Established by experiment against Renode d1bb7ded: `connector Connect`
    // resolves its first argument as `sysbus.<name>`, and a peripheral
    // declared with no `@` clause at all is NOT reachable that way — the
    // command fails with "Parameters did not match the signature". A
    // null-registration-point type such as UART.Generic_UART must still be
    // declared `@ sysbus`; it then appears in the peripheral tree with no
    // address range and connects fine.
    if (p.attachment == null) {
      throw ArgumentError(
          'Peripheral "${p.name}" has a socket bridge but no bus attachment. '
          'Renode cannot resolve "sysbus.${p.name}" for a peripheral declared '
          'without an "@" clause. Give it "@ sysbus" (no address is needed for '
          'a null-registration-point type such as UART.Generic_UART).');
    }

    portsSeen[endpoint.port] = p.name;
    namesSeen[endpoint.bridgeName] = p.name;

    cmds
      ..add(createServerSocketTerminal(endpoint.port, endpoint.bridgeName,
          flushOnConnect: endpoint.flushOnConnect))
      ..add(connectorConnect('sysbus.${p.name}', endpoint.bridgeName));
  }
  return cmds;
}

/// One on-demand invocation of a peripheral's method, e.g.
/// `i2c PushSample 100 -50 1000`.
///
/// [args] must match [MonitorMethodEndpoint.args] in count and order.
String monitorMethodCommand({
  required String instance,
  required MonitorMethodEndpoint endpoint,
  required List<Object?> args,
}) {
  if (args.length != endpoint.args.length) {
    throw ArgumentError(
        '${endpoint.method} expects ${endpoint.args.length} argument(s), '
        'got ${args.length}.');
  }
  final rendered = <String>[
    for (var i = 0; i < args.length; i++)
      _formatArg(endpoint.args[i], args[i]),
  ];
  return [instance, endpoint.method, ...rendered].join(' ');
}

String _formatArg(MonitorMethodArg spec, Object? value) {
  switch (spec.type) {
    case MonitorArgType.integer:
      if (value is! int) {
        throw ArgumentError(
            'Argument "${spec.name}" expects an int, got ${value.runtimeType}.');
      }
      return '$value';
    case MonitorArgType.boolean:
      if (value is! bool) {
        throw ArgumentError(
            'Argument "${spec.name}" expects a bool, got ${value.runtimeType}.');
      }
      // The Monitor accepts either spelling; the renode package predominantly
      // emits the capitalized form (`sysbus LoadELF "..." True`).
      return value ? 'True' : 'False';
    case MonitorArgType.string:
      if (value is! String) {
        throw ArgumentError(
            'Argument "${spec.name}" expects a String, got '
            '${value.runtimeType}.');
      }
      if (value.contains('"')) {
        throw ArgumentError(
            'Argument "${spec.name}" contains a double quote, which cannot be '
            'escaped in a Monitor command.');
      }
      return '"$value"';
  }
}
