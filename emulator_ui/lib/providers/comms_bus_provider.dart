import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/services/hooks/hook_catalog.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'comms_config_providers.dart';
import 'app_providers.dart';

/// The app-lifetime [CommsLinkService] — the host-side devices attached to
/// modeled peripherals' endpoints.
///
/// Replaces `commsBusServiceProvider`, which owned a UDP server per protocol
/// for Python forwarding hooks to dial out to. Those are gone.
final commsLinkServiceProvider = Provider<CommsLinkService>((ref) {
  final service = CommsLinkService();
  ref.onDispose(service.dispose);
  return service;
});

/// Shared HookCatalog for hook-source generation. Constructing it once at app
/// boot via the provider amortizes the hooks-dart `includeSystemModules()`
/// call.
final hookCatalogProvider = Provider<HookCatalog>(
  (ref) => HookCatalog.system(),
);

/// Reconciles live links with the per-peripheral config.
///
/// Attaching is session-scoped — `CommsSessionScope` does it around each
/// synthesis / auto-tune run through the shared `startCommsSession`. What
/// this controller owns is the other direction: when the user unticks Attach
/// outside a run, or changes a port or handler, the stale link must go, or
/// the panel would keep reporting a connection to something nobody asked for.
class CommsLinkController {
  CommsLinkController(this._ref) {
    _ref.listen<Map<String, CommsDeviceConfig>>(
      commsDeviceConfigProvider,
      _sync,
      fireImmediately: true,
    );
  }

  final Ref _ref;

  Future<void> _sync(
    Map<String, CommsDeviceConfig>? prev,
    Map<String, CommsDeviceConfig> next,
  ) async {
    final service = _ref.read(commsLinkServiceProvider);
    final platform = _ref.read(currentEmulatorProvider)?.platform;
    if (platform == null) return;

    for (final p in platform.peripherals) {
      if (protocolOfType(p.type) == null) continue;
      final nextCfg = next[p.name];
      final prevCfg = prev?[p.name];

      // The port is no longer compared here: it lives on the peripheral's
      // endpoint, so a port change is a platform change, and the link is
      // rebuilt by the run that reads the platform rather than by this.
      final handlerChanged =
          prevCfg != null && prevCfg.handler != nextCfg?.handler;

      if (!(nextCfg?.attached ?? false) || handlerChanged) {
        await service.detach(p.name);
      }
    }
  }
}

final commsLinkControllerProvider = Provider<CommsLinkController>(
  CommsLinkController.new,
);
