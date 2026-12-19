// How many times does one run boot the firmware?
//
// `SynthesisController.startSynthesis` does two things to the engine:
// `restartEmulation(...)` and then `runSynthesizer()`. This calls the same
// pair against a live Renode and counts, so a double boot is measurable
// without the GUI — which is the only place the bug shows.
//
// It used to read `LOADED 2, STARTED 2`: the firmware ran once for nothing
// and was then stopped, which is the stray engine-initiated pause in the
// trace sidebar and the startup banner printed twice in the terminal pane.
// It should now read `STARTED 1`. Two loads are expected and harmless — the
// synthesizer reloads for a clean CPU state before its first iteration, and
// a load without a start neither prints nor pauses.
//
//   dart run tool/count_firmware_boots.dart <project.emu>
//
// Needs a Renode reachable on RENODE_HOST:RENODE_PORT and a project whose
// platform carries a discovered peripheral.
import 'dart:io';
import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/repositories/emulator_repository.dart';
import 'package:emulator_orchestrator/orchestrator/emulation_orchestrator.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/dart_engine.dart';
import 'package:emulator_orchestrator/orchestrator/engine/emulation_controller.dart';
import 'package:emulator_orchestrator/orchestrator/engine/paused_event.dart';
import 'package:emulator_orchestrator/orchestrator/engine/dart/ghidra_call_graph_source.dart';
import 'package:emulator_orchestrator/services/analysis/call_graph_service.dart';
import 'package:emulator_orchestrator/services/external/ghidra_installer.dart';
import 'package:emulator_orchestrator/services/external/signatures_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';

Future<void> main(List<String> args) async {
  final emu = await EmulatorRepository().loadEmulator(args.first);
  final db = ArtifactDatabase();
  final engine = DartEngine();
  final counter = _CountingController(engine.controller);
  final o = EmulationOrchestrator(
    engineLifecycle: engine.lifecycle,
    emulationController: counter,
    callGraphSource: GhidraCallGraphSource(
      signaturesService:
          SignaturesService(db: db, ghidraInstaller: GhidraInstaller()),
      callGraphService: CallGraphService(db: db),
    ),
    traceSource: engine.traceSource,
    emulatorRepository: EmulatorRepository(),
    artifactDb: db,
  );
  final boot = materializePlatform(
      emulator: emu,
      baseReplText: File(emu.baseImagePath!).readAsStringSync());

  await engine.lifecycle.start();

  stdout.writeln('>>> restartEmulation (what the UI does first)');
  await o.restartEmulation(
    elfPath: emu.elfFilePath!,
    baseImagePath: emu.baseImagePath!,
    replContent: boot.replText,
    endpointCommands: boot.endpointCommands,
    startAfterLoad: false,
  );
  stdout.writeln('>>> that call has returned — firmware is already running');

  // The socket exists now that load opens it, so the banner can be counted
  // from before the firmware has executed at all. Two boots print it twice;
  // that is the symptom in the terminal pane.
  var banners = 0;
  final port = (emu.platform.peripherals
          .firstWhere((p) => p.endpoint is SocketBridgeEndpoint)
          .endpoint! as SocketBridgeEndpoint)
      .port;
  final links = CommsLinkService();
  try {
    final link = await links.attach(
        peripheral: 'probe', port: port, handler: const SilentDeviceHandler());
    link.bytes.listen((d) {
      if (String.fromCharCodes(d).contains('Dispensing Cabinet')) banners++;
    });
    stdout.writeln('>>> attached to tcp/$port before any start');
  } catch (e) {
    stdout.writeln('>>> COULD NOT ATTACH to tcp/$port: $e');
  }

  stdout.writeln('>>> runSynthesizer (what the UI does next)');
  await o.runSynthesizer(
    elfPath: emu.elfFilePath!,
    elfHash: 'probe',
    baseImagePath: emu.baseImagePath!,
    replContent: boot.replText,
    endpointCommands: boot.endpointCommands,
    maxIterations: 1,
  );
  await Future<void>.delayed(const Duration(seconds: 2));
  stdout.writeln('>>> BANNERS: $banners');
  await links.dispose();
  stdout.writeln('>>> FIRMWARE LOADED ${counter.loads} time(s), '
      'STARTED ${counter.starts} time(s) for ONE run');
  await engine.lifecycle.stop();
}

/// Counts what the orchestrator asks the engine to do, so a double boot is
/// measurable without a UI and without depending on which layer logs a load.
class _CountingController implements EmulationController {
  _CountingController(this._d);
  final EmulationController _d;
  var loads = 0;
  var starts = 0;

  @override
  Future<void> load(String baseImage, String elfPath,
      {String? replContent, List<String> endpointCommands = const []}) {
    loads++;
    return _d.load(baseImage, elfPath,
        replContent: replContent, endpointCommands: endpointCommands);
  }

  @override
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  }) {
    starts++;
    return _d.start(
      vectorTableOffset: vectorTableOffset,
      startFrom: startFrom,
      endAt: endAt,
      initCommands: initCommands,
      pauseOnUnhandled: pauseOnUnhandled,
    );
  }

  @override
  Future<bool> connect() => _d.connect();
  @override
  void disconnect() => _d.disconnect();
  @override
  bool get isConnected => _d.isConnected;
  @override
  Stream<bool> get connectionStatus => _d.connectionStatus;
  @override
  Future<void> loadMemoryMap(String p) => _d.loadMemoryMap(p);
  @override
  Future<void> pause() => _d.pause();
  @override
  Future<void> resume() => _d.resume();
  @override
  Future<void> reset() => _d.reset();
  @override
  Future<void> defineHook(String n, String c, {String? scope}) =>
      _d.defineHook(n, c, scope: scope);
  @override
  Future<void> mapHooks(Map<String, String> m) => _d.mapHooks(m);
  @override
  Future<List<String>> execMonitor(List<String> c) => _d.execMonitor(c);
  @override
  Stream<void> get onStarted => _d.onStarted;
  @override
  Stream<PausedEvent> get onPaused => _d.onPaused;
  @override
  Stream<void> get onResumed => _d.onResumed;
  @override
  Stream<void> get onReset => _d.onReset;
  @override
  String? get lastExecutedSymbol => _d.lastExecutedSymbol;
  @override
  List<String> get recentExecutionTrace => _d.recentExecutionTrace;
}
