import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/hook_decision_state.dart'
    show CommsProtocolStatus;
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:flutter/foundation.dart';

/// Session-scoped comms bracket for UI synthesis and auto-tune runs — the
/// UI's counterpart of the CLI's comms stanza, built on the shared
/// [startCommsSession].
///
/// There is nothing to merge any more. The configs are per peripheral and a
/// peripheral with no entry has no device, so "the defaults" and "the saved
/// configs" are the same statement. The merge this replaced resolved whole
/// protocols against a default set, which is how switching UART on used to
/// silently move the I2C port.
///
/// [release] detaches only the links this scope made, so it can coexist with
/// anything else driving the app-lifetime [CommsLinkService].
class CommsSessionScope {
  CommsSessionScope._(this._links, this._result);

  final CommsLinkService _links;
  final CommsSessionResult _result;

  Map<String, CommsDeviceConfig> get configs => _result.configs;
  Map<CommsClass, CommsProtocolStatus> get status => _result.status;

  /// Peripheral names this scope attached a host-side device to.
  Set<String> get attached => _result.attached;

  static Future<CommsSessionScope> acquire({
    required Emulator emulator,
    required Map<String, CommsDeviceConfig> tabConfigs,
    required CommsLinkService links,
  }) async {
    final result = await startCommsSession(
      emulator: emulator,
      configs: tabConfigs,
      links: links,
      log: debugPrint,
    );
    return CommsSessionScope._(links, result);
  }

  /// Detach the links this scope made (and nothing else).
  Future<void> release() => stopCommsSession(_links, _result.attached);
}
