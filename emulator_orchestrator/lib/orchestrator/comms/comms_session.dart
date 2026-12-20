import 'dart:io';

import '../../data/models/comms_assignment.dart';
import '../../data/models/emulator.dart';
import '../../data/models/hook_decision_state.dart' show CommsProtocolStatus;
import '../../data/models/platform_spec.dart';
import 'comms_config.dart';
import 'comms_link_service.dart';
import 'device_handler.dart';

/// What a synthesis / auto-tune session needs to know about its comms
/// endpoints: the resolved per-protocol configs, the status map the
/// decision-state builder and the recommend prompt read, and which
/// peripherals this call actually attached to (so the caller detaches exactly
/// those and no more).
///
/// `hooks` is gone. There are no comms hooks: the firmware's own driver runs
/// against a modeled peripheral, so there is nothing to intercept.
typedef CommsSessionResult = ({
  Map<String, CommsDeviceConfig> configs,
  Map<CommsClass, CommsProtocolStatus> status,
  Set<String> attached,
});

/// The protocol a peripheral's Renode type implies — `UART.CMSDK_APB_UART`
/// is a UART. Null for types whose namespace is not a bus Resect models.
CommsClass? protocolOfType(String replType) {
  final namespace = replType.split('.').first.toLowerCase();
  return switch (namespace) {
    'uart' => CommsClass.uart,
    'i2c' => CommsClass.i2c,
    'spi' => CommsClass.spi,
    _ => null,
  };
}

/// Builds the host-side device a [config] asks for.
///
/// Takes the whole config rather than just the kind so a scripted device gets
/// its reply table. It used to take the kind alone, which meant `scripted`
/// could only ever be built with an empty table — a device that answers
/// nothing, i.e. indistinguishable from silent, while the UI said otherwise.
///
/// Public because the UART terminal rebuilds the same device after a Renode
/// reset drops the link, and it has to produce the one the user configured.
///
/// Returns a fresh instance per call: [ScriptedDeviceHandler] buffers partial
/// lines, so two links must not share one.
DeviceHandler deviceHandlerFor(CommsDeviceConfig config) =>
    switch (config.handler) {
      CommsDeviceHandlerKind.silent => const SilentDeviceHandler(),
      CommsDeviceHandlerKind.echo => const EchoDeviceHandler(),
      CommsDeviceHandlerKind.scripted => ScriptedDeviceHandler(config.replies),
    };

/// The comms stanza every run shares — CLI `synthesize`/`autotune` and the
/// UI's session bracket all call this one function.
///
/// For each peripheral in the project's platform that exposes a
/// [SocketBridgeEndpoint] and whose protocol is configured `attached`, connect
/// a host-side device to it. Nothing blocks the firmware: the peripheral works
/// whether or not anything is listening, which is the point of moving the
/// model into Renode. Under the old UDP scheme a missing server wedged the
/// emulator on the first read.
///
/// [handlerFor] overrides the built-in device per peripheral — the seam the
/// peripheral-interaction UI plugs into. It existed before and no caller ever
/// passed it.
Future<CommsSessionResult> startCommsSession({
  required Emulator emulator,
  required Map<String, CommsDeviceConfig> configs,
  required CommsLinkService links,
  DeviceHandler Function(String peripheral)? handlerFor,

  /// Where Renode is. Null means `RENODE_HOST`, falling back to localhost —
  /// serial ports are opened by Renode and listen wherever it runs.
  String? host,
  void Function(String msg)? log,
}) async {
  final emit = log ?? stderr.writeln;
  // Still reported per protocol, because that is the grain its one consumer
  // asks in: auto-tune wants to know whether a bus is served, not which of
  // its peripherals is. A bus counts as attached when any peripheral on it
  // is, and reports that peripheral's port.
  final status = <CommsClass, CommsProtocolStatus>{
    for (final p in emulator.platform.peripherals)
      if (protocolOfType(p.type) case final protocol?)
        if (p.endpoint case final SocketBridgeEndpoint endpoint)
          if (configs[p.name]?.attached ?? false)
            protocol: (attached: true, port: endpoint.port),
  };

  final attached = <String>{};
  for (final p in emulator.platform.peripherals) {
    final endpoint = p.endpoint;
    if (endpoint is! SocketBridgeEndpoint) continue;
    final protocol = protocolOfType(p.type);
    if (protocol == null) continue;
    final config = configs[p.name];
    if (config == null || !config.attached) continue;

    final handler = handlerFor?.call(p.name) ?? deviceHandlerFor(config);
    try {
      await links.attach(
        peripheral: p.name,
        port: endpoint.port,
        handler: handler,
        host: host,
      );
      attached.add(p.name);
      emit(
        'Comms: ${p.name} (${protocol.name}) attached on tcp/'
        '${endpoint.port} (${config.handler.name})',
      );
    } on LinkUnavailableException catch (e) {
      emit(
        'Comms: ${p.name} endpoint on tcp/${endpoint.port} unreachable '
        '($e). The firmware still runs — its peripheral works whether or '
        'not a host device is listening.',
      );
    }
  }

  return (configs: configs, status: status, attached: attached);
}

/// Detach exactly the links a [startCommsSession] call made.
Future<void> stopCommsSession(
  CommsLinkService links,
  Set<String> attached,
) async {
  for (final name in attached) {
    await links.detach(name);
  }
}
