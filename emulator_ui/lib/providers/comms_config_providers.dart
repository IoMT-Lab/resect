import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';

// `CommsDeviceConfig` + `CommsDeviceHandlerKind` live in the orchestrator
// package so the headless CLI and the app resolve configuration identically.
// Re-export them so existing UI imports of this file keep resolving.
export 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart'
    show
        CommsDeviceConfig,
        CommsDeviceHandlerKind,
        defaultDeviceConfig,
        defaultPort;

extension CommsDeviceHandlerKindLabel on CommsDeviceHandlerKind {
  String get label {
    switch (this) {
      case CommsDeviceHandlerKind.silent:
        return 'Silent';
      case CommsDeviceHandlerKind.echo:
        return 'Echo';
      case CommsDeviceHandlerKind.scripted:
        return 'Scripted replies';
    }
  }
}

/// Class selected in the Comms tab's top dropdown.
final selectedCommsClassProvider = StateProvider<CommsClass>(
  (ref) => CommsClass.i2c,
);

/// Symbols whose subtree is collapsed in the Comms tab's functions tree,
/// keyed by class. Pure UI state — not persisted to `.emu`. Per-class
/// keying means collapsing a node under i2c doesn't affect its display
/// under uart if it ever appeared in both (it can't today, but the
/// scoping keeps the contract clean).
final collapsedCommsSymbolsProvider =
    StateProvider<Map<CommsClass, Set<String>>>((ref) => const {});

/// The host-side device configured for each peripheral, keyed by peripheral
/// name.
///
/// Rehydrated from the open project, which is where it is saved. Handler
/// choices used to live only in this provider and were lost on every restart
/// — survivable when the config picked a UDP port for a throwaway stub
/// server, not now that the platform is the project artifact.
///
/// A peripheral with no entry has no device, which is also the default: a
/// host device changes what the firmware sees and has to be asked for.
final commsDeviceConfigProvider = StateProvider<Map<String, CommsDeviceConfig>>(
  (ref) => ref.watch(
    currentEmulatorProvider.select((e) => e?.commsDevices ?? const {}),
  ),
);

/// The config for one peripheral, or the default when it has none.
CommsDeviceConfig deviceConfigFor(
  Map<String, CommsDeviceConfig> configs,
  String peripheral,
) => configs[peripheral] ?? defaultDeviceConfig;
