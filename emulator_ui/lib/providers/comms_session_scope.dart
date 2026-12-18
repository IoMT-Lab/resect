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
/// The tab's configs are merged over the defaults **per protocol**. They used
/// to win wholesale: if any one protocol was switched on, the whole tab's
/// configs replaced the defaults, and otherwise the defaults replaced the
/// whole tab — so switching UART on silently moved the I2C port, and
/// switching nothing on discarded a port the user had typed.
///
/// [release] detaches only the links this scope made, so it can coexist with
/// anything else driving the app-lifetime [CommsLinkService].
class CommsSessionScope {
  CommsSessionScope._(this._links, this._result);

  final CommsLinkService _links;
  final CommsSessionResult _result;

  Map<CommsClass, CommsProtocolConfig> get configs => _result.configs;
  Map<CommsClass, CommsProtocolStatus> get status => _result.status;

  /// Peripheral names this scope attached a host-side device to.
  Set<String> get attached => _result.attached;

  static Future<CommsSessionScope> acquire({
    required Emulator emulator,
    required Map<CommsClass, CommsProtocolConfig> tabConfigs,
    required CommsLinkService links,
  }) async {
    final configs = resolveCommsConfigs(
      classes: const {CommsClass.i2c, CommsClass.uart, CommsClass.spi},
      overrides: tabConfigs,
    );
    final result = await startCommsSession(
      emulator: emulator,
      configs: configs,
      links: links,
      log: debugPrint,
    );
    return CommsSessionScope._(links, result);
  }

  /// Detach the links this scope made (and nothing else).
  Future<void> release() => stopCommsSession(_links, _result.attached);
}
