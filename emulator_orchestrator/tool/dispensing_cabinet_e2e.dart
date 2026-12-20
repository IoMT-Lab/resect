// End-to-end proof over the product path, not a bespoke script.
//
// Every step below is the same function the app calls:
//
//   call graph (Ghidra) -> PeripheralDiscovery.run
//                       -> withEndpoint / acceptInto / storeRenderedPlatform
//                       -> materializePlatform
//                       -> EmulationController.load + start
//                       -> startCommsSession -> PeripheralLink
//                       -> link.writeString / link.bytes
//
// Nothing here hand-writes a peripheral, a port, or a Monitor command.
//
// Run with:
//   dart run tool/dispensing_cabinet_e2e.dart <elf> <repl>

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/data/repositories/emulator_repository.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:emulator_orchestrator/orchestrator/emulation_orchestrator.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/dart_engine.dart';
import 'package:emulator_orchestrator/services/analysis/call_graph_service.dart';

import 'package:emulator_orchestrator/services/external/ghidra_installer.dart';
import 'package:emulator_orchestrator/services/external/signatures_service.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/ghidra_call_graph_source.dart';
import 'package:emulator_orchestrator/services/hooks/artifact_library_service.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';

const _ok = '  [ok]  ';
const _bad = '  [XX]  ';
var _failures = 0;

void _check(bool condition, String what) {
  stdout.writeln('${condition ? _ok : _bad}$what');
  if (!condition) _failures++;
}

Future<void> main(List<String> args) async {
  final elfPath = args.isNotEmpty
      ? args[0]
      : '/home/evan/Documents/DispensingCabinet/dispensing-cabinet(1).elf';
  final replPath = args.length > 1
      ? args[1]
      : '/home/evan/Documents/DispensingCabinet/mps2-an385(1).repl';

  final baseBefore = File(replPath).readAsBytesSync();

  final artifactDb = ArtifactDatabase();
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

  final links = CommsLinkService();

  try {
    stdout.writeln('== 1. project ==');
    var emulator = await orchestrator.createEmulator(
      name: 'DispensingCabinet-e2e',
      elfFilePath: elfPath,
      baseImagePath: replPath,
    );
    _check(emulator.platform.isEmpty, 'starts with no peripherals of its own');

    stdout.writeln('== 2. call graph, cold ==');
    // Deliberately connect nothing first. This is the app's state right after
    // Open ELF: no engine started, no source connected. Call-graph loading
    // used to depend on the status-bar widget having connected the source as
    // a side effect of building, so it broke the moment that widget changed.
    _check(
      !orchestrator.callGraphSource.isConnected,
      'call-graph source starts disconnected',
    );
    final graph = await orchestrator.generateCallGraph(elfPath);
    _check(
      graph.symbols.isNotEmpty,
      'call graph loads anyway: ${graph.symbols.length} symbols',
    );

    final firmware = await ArtifactLibraryService(artifactDb).processElfFile(
      elfFilePath: elfPath,
      symbolNames: graph.symbols.keys.toList(),
    );
    final elfHash = firmware.elfHash;

    stdout.writeln('== 3. discovery, cold ==');
    // Same again: nothing has started the engine. Discovery is a read, so it
    // brings the engine up itself rather than telling the user to go kick off
    // a synthesis run before they can look at their own firmware.
    _check(
      !orchestrator.emulationController.isConnected,
      'engine starts disconnected',
    );
    await orchestrator.engineLifecycle.start();
    _check(
      await orchestrator.emulationController.connect(),
      'engine connects on demand',
    );
    final baseText = File(replPath).readAsStringSync();
    final report = await const PeripheralDiscovery().run(
      elfHash: elfHash,
      db: artifactDb,
      monitor: orchestrator.emulationController.execMonitor,
      takenNames: baseReplNames(baseText),
    );
    if (report.note != null) stdout.writeln('     note: ${report.note}');
    stdout.writeln(
      '     ${report.regions.length} region(s), '
      '${report.registerableTypes}/${report.catalogSize} usable types',
    );
    for (final p in report.proposals) {
      stdout.writeln(
        '     - ${p.peripheral.name}: ${p.peripheral.type}'
        '${p.ambiguous ? '  [ambiguous]' : ''}'
        '${p.isShim ? '  [shim]' : ''}',
      );
    }
    final settled = report.settled;
    _check(
      settled.isNotEmpty,
      'discovery settled on ${settled.length} '
      'peripheral(s) with no human in the loop',
    );

    stdout.writeln('== 4. accept into the project ==');
    emulator = emulator.copyWith(
      platform: acceptInto(
        platform: emulator.platform,
        peripherals: [for (final p in settled) withEndpoint(p.peripheral)],
        baseRepl: baseText,
      ),
    );
    emulator = storeRenderedPlatform(
      emulator: emulator,
      baseReplText: baseText,
    );
    _check(
      emulator.platform.peripherals.isNotEmpty,
      'platform holds ${emulator.platform.peripherals.length} peripheral(s)',
    );
    final uart = emulator.platform.peripherals
        .where((p) => protocolOfType(p.type) == CommsClass.uart)
        .toList();
    _check(
      uart.length == 1,
      'exactly one UART, named "${uart.map((u) => u.name).join()}"',
    );
    _check(uart.single.endpoint != null, 'it has an endpoint to connect to');

    stdout.writeln('== 5. boot what the project describes ==');
    final boot = materializePlatform(
      emulator: emulator,
      baseReplText: baseText,
    );
    for (final d in boot.drift) {
      stdout.writeln('     drift: $d');
    }
    _check(
      boot.replText.contains(uart.single.type),
      'derived .repl declares ${uart.single.type}',
    );
    _check(
      boot.endpointCommands.length == 2,
      'endpoint commands derived: ${boot.endpointCommands.join(' | ')}',
    );

    await orchestrator.emulationController.load(
      replPath,
      elfPath,
      replContent: boot.replText,
      endpointCommands: boot.endpointCommands,
    );
    await orchestrator.emulationController.start();
    _check(true, 'emulation started');

    stdout.writeln('== 6. attach and talk ==');
    // The only choice a person makes: a host device on each UART.
    final configs = <String, CommsDeviceConfig>{
      for (final p in emulator.platform.peripherals)
        if (protocolOfType(p.type) == CommsClass.uart)
          p.name: const CommsDeviceConfig(attached: true),
    };
    emulator = emulator.copyWith(commsDevices: configs);
    final session = await startCommsSession(
      emulator: emulator,
      configs: configs,
      links: links,
      log: (m) => stdout.writeln('     $m'),
    );
    _check(
      session.attached.isNotEmpty,
      'attached to ${session.attached.join(', ')}',
    );

    final link = links.link(uart.single.name);
    _check(link != null && link.isConnected, 'link is live');

    if (link != null) {
      final banner = await _collect(link, const Duration(seconds: 6));
      stdout.writeln('     <- ${banner.trim().replaceAll('\n', '\n        ')}');
      _check(
        banner.contains('Dispensing Cabinet'),
        'firmware output reached the host',
      );

      link.writeString('STAT\r\n');
      stdout.writeln('     -> STAT');
      final reply = await _collect(link, const Duration(seconds: 6));
      stdout.writeln('     <- ${reply.trim().replaceAll('\n', '\n        ')}');
      _check(reply.contains('model='), 'host input reached the firmware');
    }

    stdout.writeln('== 7. the terminal path, with no device configured ==');
    // This is what the UI's terminal rail does: no CommsDeviceConfig says
    // `attached`, so startCommsSession opens nothing. A person wanting to type
    // at a UART is a different intent from configuring a host device, and it
    // works without one.
    _check(
      emulator.commsDevices.values.every((c) => !c.attached),
      'no host device is configured',
    );

    final endpoint = uart.single.endpoint! as SocketBridgeEndpoint;
    final terminal = await links.attach(
      peripheral: uart.single.name,
      port: endpoint.port,
      handler: const SilentDeviceHandler(),
      retries: 10,
      retryDelay: const Duration(milliseconds: 200),
    );
    _check(terminal.isConnected, 'terminal connected anyway');

    final banner2 = await _collect(terminal, const Duration(seconds: 4));
    terminal.writeString('BIN LIST\r\n');
    stdout.writeln('     -> BIN LIST');
    final bins = await _collect(terminal, const Duration(seconds: 5));
    stdout.writeln('     <- ${bins.trim().replaceAll('\n', '\n        ')}');
    _check(
      bins.contains('Acetaminophen'),
      'the firmware answered a typed command',
    );
    _check(banner2.isNotEmpty || bins.isNotEmpty, 'traffic flowed');
    await links.detach(uart.single.name);

    stdout.writeln('== 8. the base .repl is untouched ==');
    _check(
      _bytesEqual(baseBefore, File(replPath).readAsBytesSync()),
      'base .repl byte-identical after the whole run',
    );
  } finally {
    await stopCommsSession(links, {});
    await links.dispose();
    try {
      await orchestrator.resetEmulation();
    } catch (_) {}
    await orchestrator.engineLifecycle.stop();
    orchestrator.dispose();
  }

  stdout.writeln(
    _failures == 0 ? '\nAll checks passed.' : '\n$_failures check(s) FAILED.',
  );
  exit(_failures == 0 ? 0 : 1);
}

Future<String> _collect(PeripheralLink link, Duration window) async {
  final buf = StringBuffer();
  final sub = link.bytes.listen(
    (d) => buf.write(utf8.decode(d, allowMalformed: true)),
  );
  await Future<void>.delayed(window);
  await sub.cancel();
  return buf.toString();
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
