import 'dart:io';

import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_providers.dart';

/// State of the peripheral-discovery pass for the open project.
sealed class DiscoveryState {
  const DiscoveryState();
}

class DiscoveryIdle extends DiscoveryState {
  const DiscoveryIdle();
}

class DiscoveryRunning extends DiscoveryState {
  const DiscoveryRunning([this.message]);

  /// Progress from the Ghidra pass when discovery has to produce the
  /// decompilation first — that step downloads Ghidra and a JRE on a fresh
  /// machine and takes minutes, so saying nothing looks like a hang.
  final String? message;
}

class DiscoveryDone extends DiscoveryState {
  const DiscoveryDone(this.report);
  final DiscoveryReport report;
}

class DiscoveryFailed extends DiscoveryState {
  const DiscoveryFailed(this.message);
  final String message;
}

/// Runs discovery and applies accepted proposals to the project's platform.
///
/// Discovery is a read: it looks at stored decompilation and asks the running
/// engine what peripheral types it ships. Nothing reaches the project until
/// [accept] is called, so a proposal the user disagrees with costs nothing.
class PeripheralDiscoveryController extends StateNotifier<DiscoveryState> {
  PeripheralDiscoveryController(this._ref) : super(const DiscoveryIdle());

  final Ref _ref;

  Future<void> run() async {
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) {
      state = const DiscoveryFailed('No project open.');
      return;
    }
    final firmware = _ref.read(artifactProcessingProvider).valueOrNull;
    final elfHash = firmware?.elfHash;
    if (elfHash == null) {
      state = const DiscoveryFailed(
        'Firmware not processed yet — load the call graph first.',
      );
      return;
    }
    state = const DiscoveryRunning();
    try {
      final orchestrator = _ref.read(emulationOrchestratorProvider);
      final controller = orchestrator.emulationController;

      // Start the engine if it isn't up. Discovery is a read — it asks the
      // running build which peripheral types it ships and what register maps
      // they declare — so requiring the user to kick off a synthesis run
      // first, purely to look at their own firmware, was backwards.
      if (!controller.isConnected) {
        await orchestrator.engineLifecycle.start();
        if (!await controller.connect()) {
          state = const DiscoveryFailed(
            'Could not reach Renode. Discovery asks the running engine '
            'which peripheral types it ships, so one has to be up — check '
            'RENODE_HOST / RENODE_PORT in System Configuration.',
          );
          return;
        }
      }

      final elfPath = emulator.elfFilePath;
      final report = await const PeripheralDiscovery().run(
        elfHash: elfHash,
        db: _ref.read(artifactDatabaseProvider),
        monitor: controller.execMonitor,
        takenNames: _takenNames(emulator),
        // Lets discovery skip regions the board already claims. Read here
        // rather than from the Monitor: discovery runs before any machine
        // exists, so `peripherals` answers "Select active machine first."
        baseRepl: switch (emulator.baseImagePath) {
          final String path when File(path).existsSync() => File(
            path,
          ).readAsStringSync(),
          _ => null,
        },
        // Produce the decompilation if it is not already stored. The
        // alternative was refusing with "run the Ghidra signature extraction
        // first", which named no button anywhere in the app.
        extractDecompilation: elfPath == null
            ? null
            : () async {
                final signatures = _ref.read(signaturesServiceProvider);
                await for (final progress in signatures.extractFor(elfPath)) {
                  state = DiscoveryRunning(progress.message);
                }
              },
      );
      // Keep the regions, not just the proposals built from them. They are
      // the only record of which registers each function drives, and discovery
      // used to discard them the moment it had proposed something — so the
      // hook prompt had no way to say "this function drives uart0 at
      // 0x40004000". Written whether or not anything is accepted: the
      // evidence is true either way.
      final latest = _ref.read(currentEmulatorProvider);
      if (latest != null && report.regions.isNotEmpty) {
        _ref.read(currentEmulatorProvider.notifier).state = latest.copyWith(
          mmioRegions: report.regions,
        );
        _ref.read(emulatorDirtyProvider.notifier).state = true;
      }
      state = DiscoveryDone(report);
    } catch (e) {
      state = DiscoveryFailed('$e');
    }
  }

  /// Adds [peripherals] to the project's platform, giving each the endpoint
  /// its protocol needs, and marks the project dirty.
  void accept(Iterable<PeripheralInstance> peripherals) {
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) return;
    final endpointed = withEndpoints(peripherals, existing: emulator.platform);
    final base = _baseRepl(emulator);
    final platform = acceptInto(
      platform: emulator.platform,
      peripherals: endpointed,
      baseRepl: base,
    );
    // Re-render immediately. The project stores the whole platform text, not
    // just its own additions, so it boots exactly what it booted last time
    // even if the shared base `.repl` is edited afterwards.
    _ref.read(currentEmulatorProvider.notifier).state = storeRenderedPlatform(
      emulator: emulator.copyWith(platform: platform),
      baseReplText: base,
    );
    _ref.read(emulatorDirtyProvider.notifier).state = true;
  }

  void clear() => state = const DiscoveryIdle();

  /// The base `.repl` is read-only input and is never written; this only
  /// reads it, to learn which declaration names are already spoken for.
  /// Renode rejects a whole platform on a duplicate name.
  static String _baseRepl(Emulator emulator) {
    final path = emulator.baseImagePath;
    if (path == null || path.isEmpty) return '';
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : '';
  }

  static Set<String> _takenNames(Emulator emulator) =>
      baseReplNames(_baseRepl(emulator))
        ..addAll(emulator.platform.peripherals.map((p) => p.name));
}

final peripheralDiscoveryProvider =
    StateNotifierProvider<PeripheralDiscoveryController, DiscoveryState>(
      PeripheralDiscoveryController.new,
    );
