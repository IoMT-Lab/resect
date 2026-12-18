import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';

// `CommsProtocolConfig` + `CommsDeviceHandlerKind` live in the orchestrator
// package so the headless CLI and the app resolve configuration identically.
// Re-export them so existing UI imports of this file keep resolving.
export 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart'
    show CommsDeviceHandlerKind, CommsProtocolConfig, defaultPort, defaultsFor;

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
final selectedCommsClassProvider =
    StateProvider<CommsClass>((ref) => CommsClass.i2c);

/// Symbols whose subtree is collapsed in the Comms tab's functions tree,
/// keyed by class. Pure UI state — not persisted to `.emu`. Per-class
/// keying means collapsing a node under i2c doesn't affect its display
/// under uart if it ever appeared in both (it can't today, but the
/// scoping keeps the contract clean).
final collapsedCommsSymbolsProvider =
    StateProvider<Map<CommsClass, Set<String>>>((ref) => const {});

const _configuredClasses = {CommsClass.i2c, CommsClass.spi, CommsClass.uart};

/// Per-protocol endpoint config for the open project.
///
/// Seeded from the single definition in the orchestrator rather than a second
/// literal: this provider used to disagree with `defaultCommsConfigs` about
/// whether a protocol starts virtualized, so which behaviour a run got
/// depended on whether the UI or the CLI started it.
///
/// It also rehydrates from the open project. Ports and handler choices used
/// to live only here, so they were lost on every restart — survivable when
/// the config just picked a UDP port for a throwaway stub server, not now
/// that the platform is the project artifact.
final commsProtocolConfigProvider =
    StateProvider<Map<CommsClass, CommsProtocolConfig>>((ref) {
  final saved = ref.watch(
      currentEmulatorProvider.select((e) => e?.commsConfigs ?? const {}));
  return resolveCommsConfigs(classes: _configuredClasses, overrides: saved);
});
