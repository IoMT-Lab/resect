// Does a saved project still boot when the app is started fresh?
//
// This walks the path a person takes when they open Resect, load a project
// they made earlier, and press run — the path that used to fail with
//
//   Could not execute command 'connector Connect sysbus.uart uart_term':
//   Parameters did not match the signature
//
// Two things make that path different from the one a brand-new project takes,
// and this tool reproduces both:
//
//   1. Nothing has connected to Renode yet. A new project connects as a side
//      effect of looking for peripherals; a loaded one skips that, so the run
//      starts with the control channel down and `restart()` hands off to
//      `start()`. The hand-off used to drop the platform text, so Renode
//      booted a board with no UART while the endpoint commands still named
//      one.
//
//   2. Renode itself is still up from the previous session — it is a
//      long-lived service, and restarting the app does not restart it. Its
//      serial port from last time is still bound, so the new run's
//      CreateServerSocketTerminal hits an address already in use unless the
//      run clears the machine first.
//
// So: run twice through EmulationOrchestrator.restartEmulation, each time
// with a freshly built engine that has not connected, against one Renode that
// stays up in between. Run 2 is the one that used to fail.
//
//   dart run tool/verify_reload_path.dart <project.emu>

import 'dart:io';

import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/repositories/emulator_repository.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:emulator_orchestrator/orchestrator/emulation_orchestrator.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/dart_engine.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/ghidra_call_graph_source.dart';
import 'package:emulator_orchestrator/services/analysis/call_graph_service.dart';
import 'package:emulator_orchestrator/services/external/ghidra_installer.dart';
import 'package:emulator_orchestrator/services/external/signatures_service.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';

var _failures = 0;

void _check(bool ok, String what) {
  stdout.writeln('${ok ? '  [ok]  ' : '  [XX]  '}$what');
  if (!ok) _failures++;
}

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'usage: dart run tool/verify_reload_path.dart <project.emu>',
    );
    exit(2);
  }

  final emu = await EmulatorRepository().loadEmulator(args.first);
  final basePath = emu.baseImagePath;
  if (basePath == null || !File(basePath).existsSync()) {
    stderr.writeln('project has no base platform file on disk: $basePath');
    exit(2);
  }
  final boot = materializePlatform(
    emulator: emu,
    baseReplText: File(basePath).readAsStringSync(),
  );

  stdout
    ..writeln('project     : ${emu.name}')
    ..writeln('peripherals : ${emu.platform.peripherals.length}');
  for (final c in boot.endpointCommands) {
    stdout.writeln('  endpoint  : $c');
  }
  if (boot.endpointCommands.isEmpty) {
    stderr.writeln(
      '\nThis project opens no serial ports, so it cannot show '
      'the failure. Use one with a discovered UART.',
    );
    exit(2);
  }

  // Declarations the booted platform must carry. Anything the endpoint
  // commands name has to exist on the sysbus, or Renode rejects the connect.
  final named = <String>{
    for (final c in boot.endpointCommands)
      ...RegExp(
        r'sysbus\.([A-Za-z_][A-Za-z0-9_]*)',
      ).allMatches(c).map((m) => m.group(1)!),
  };

  final artifactDb = ArtifactDatabase();

  // One Renode for both runs — this is what makes run 2 meaningful. The app
  // container goes away and comes back; the renode service does not.
  for (var run = 1; run <= 2; run++) {
    stdout.writeln('\n== run $run ==');
    final engine = DartEngine();
    final orchestrator = EmulationOrchestrator(
      engineLifecycle: engine.lifecycle,
      emulationController: engine.controller,
      callGraphSource: GhidraCallGraphSource(
        signaturesService: SignaturesService(
          db: artifactDb,
          ghidraInstaller: GhidraInstaller(),
        ),
        callGraphService: CallGraphService(db: artifactDb),
      ),
      traceSource: engine.traceSource,
      emulatorRepository: EmulatorRepository(),
      artifactDb: artifactDb,
    );

    await engine.lifecycle.start();
    _check(
      !engine.controller.isConnected,
      'run starts with the control channel down, as a loaded project does',
    );

    try {
      await orchestrator.restartEmulation(
        elfPath: emu.elfFilePath!,
        baseImagePath: basePath,
        replContent: boot.replText,
        endpointCommands: boot.endpointCommands,
        vectorTableOffset: emu.emulationConfig.vectorTableOffset,
        startFrom: emu.emulationConfig.startFrom,
        endAt: emu.emulationConfig.endAt,
        pauseOnUnhandled: emu.emulationConfig.pauseOnUnhandled,
        memoryMapPath: emu.emulationConfig.memoryMapPath,
      );
      _check(true, 'the firmware loaded and started');
    } catch (e) {
      _check(false, 'the firmware loaded and started — $e');
      await engine.lifecycle.stop();
      continue;
    }

    // Ask Renode what it actually booted, rather than trusting what we sent.
    // `peripherals` is the listing; bare `sysbus` prints the bus's own API.
    final peripherals = (await engine.controller.execMonitor([
      'peripherals',
    ])).join('\n');
    for (final n in named) {
      _check(
        peripherals.contains(n),
        'Renode booted a platform that has "$n" on the sysbus',
      );
    }

    // Booting is not the point; talking to the firmware is. Attach over the
    // same path the Synthesize terminal uses and wait for the console to say
    // something. A platform that boots but says nothing is still broken from
    // where a person sits.
    final links = CommsLinkService();
    final attached = await startCommsSession(
      emulator: emu,
      configs: emu.commsDevices,
      links: links,
      handlerFor: (_) => const SilentDeviceHandler(),
      log: (_) {},
    );
    if (attached.attached.isEmpty) {
      _check(false, 'a host device attached to the firmware console');
    } else {
      final name = attached.attached.first;
      final chatter = await links
          .link(name)!
          .bytes
          .first
          .timeout(const Duration(seconds: 20), onTimeout: () => const []);
      _check(
        chatter.isNotEmpty,
        'the firmware talks over $name: '
        '"${String.fromCharCodes(chatter).trim()}"',
      );
    }
    await stopCommsSession(links, attached.attached);
    await links.dispose();

    await engine.lifecycle.stop();
  }

  stdout.writeln(
    '\n${_failures == 0 ? 'PASS' : 'FAIL ($_failures)'} — a saved project '
    'boots on a cold start, twice against the same Renode.',
  );
  exit(_failures == 0 ? 0 : 1);
}
