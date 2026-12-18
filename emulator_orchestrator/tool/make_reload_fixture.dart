// Make a project file that carries a discovered platform.
//
// This stands in for "a person opened the firmware in Resect, let it find the
// peripherals, and saved": it runs discovery once, accepts what settled, and
// writes the .emu. `verify_reload_path.dart` needs such a file to have
// anything to reload, and no project in the repo has one — a project only
// serializes its platform once it is non-empty, and every checked-in project
// predates discovery.
//
//   dart run tool/make_reload_fixture.dart <elf> <base.repl> <out.emu> <uart port>
//
// The port must be one Renode can bind and the host can reach; in the compose
// stack that means a published one.
import 'dart:io';

import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/repositories/emulator_repository.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/emulation_orchestrator.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/dart_engine.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/ghidra_call_graph_source.dart';
import 'package:emulator_orchestrator/services/analysis/call_graph_service.dart';
import 'package:emulator_orchestrator/services/external/ghidra_installer.dart';
import 'package:emulator_orchestrator/services/external/signatures_service.dart';
import 'package:emulator_orchestrator/services/hooks/artifact_library_service.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';

Future<void> main(List<String> args) async {
  final elfPath = args[0], replPath = args[1], outPath = args[2];
  final uartPort = int.parse(args[3]);
  final db = ArtifactDatabase();
  final engine = DartEngine();
  final orchestrator = EmulationOrchestrator(
    engineLifecycle: engine.lifecycle,
    emulationController: engine.controller,
    callGraphSource: GhidraCallGraphSource(
      signaturesService:
          SignaturesService(db: db, ghidraInstaller: GhidraInstaller()),
      callGraphService: CallGraphService(db: db),
    ),
    traceSource: engine.traceSource,
    emulatorRepository: EmulatorRepository(),
    artifactDb: db,
  );

  var emulator = await orchestrator.createEmulator(
    name: 'ReloadCheck',
    elfFilePath: elfPath,
    baseImagePath: replPath,
  );
  final graph = await orchestrator.generateCallGraph(elfPath);
  final firmware = await ArtifactLibraryService(db).processElfFile(
      elfFilePath: elfPath, symbolNames: graph.symbols.keys.toList());

  await orchestrator.engineLifecycle.start();
  await orchestrator.emulationController.connect();
  final baseText = File(replPath).readAsStringSync();
  final report = await const PeripheralDiscovery().run(
    elfHash: firmware.elfHash,
    db: db,
    monitor: orchestrator.emulationController.execMonitor,
    takenNames: baseReplNames(baseText),
  );
  final configs = resolveCommsConfigs(
    classes: const {CommsClass.i2c, CommsClass.spi, CommsClass.uart},
    overrides: {
      CommsClass.uart: CommsProtocolConfig(port: uartPort, attached: true),
    },
  );
  emulator = emulator.copyWith(
    commsConfigs: configs,
    platform: acceptInto(
      platform: emulator.platform,
      peripherals: [
        for (final p in report.settled)
          withEndpoint(p.peripheral, configs: configs),
      ],
      baseRepl: baseText,
    ),
  );
  emulator = storeRenderedPlatform(emulator: emulator, baseReplText: baseText);
  emulator = emulator.copyWith(emulatorPath: outPath);
  await EmulatorRepository().saveEmulator(emulator, outPath);
  stdout.writeln('saved $outPath with '
      '${emulator.platform.peripherals.length} peripheral(s)');
  for (final p in emulator.platform.peripherals) {
    stdout.writeln('  ${p.name}: ${p.type} endpoint=${p.endpoint}');
  }
  await orchestrator.engineLifecycle.stop();
}
