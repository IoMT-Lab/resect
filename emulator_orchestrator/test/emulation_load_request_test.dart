import 'dart:io';
import 'dart:async';

import 'package:emulator_orchestrator/orchestrator/engine/emulation_controller.dart';
import 'package:emulator_orchestrator/orchestrator/engine/paused_event.dart';
import 'package:emulator_orchestrator/data/models/call_graph.dart';
import 'package:emulator_orchestrator/orchestrator/engine/call_graph_source.dart';
import 'package:emulator_orchestrator/orchestrator/engine/engine_lifecycle.dart';
import 'package:emulator_orchestrator/orchestrator/engine/trace_event.dart';
import 'package:emulator_orchestrator/orchestrator/engine/trace_source.dart';
import 'package:emulator_orchestrator/orchestrator/workflows/emulation_workflow.dart';
import 'package:test/test.dart';

const _derived = '''
cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"

uart: UART.CMSDK_APB_UART @ sysbus 0x40004000
''';

/// The first run of a session takes a different path: `restart` sees no
/// connection and hands off to `start`. That hand-off used to restate nine
/// arguments by hand and omit `replContent`, so Renode booted the base
/// `.repl` — no discovered peripherals — while still being told to wire them
/// up, and reported it as `connector Connect sysbus.uart ...: Parameters did
/// not match the signature`.
///
/// Nothing covered that path, which is why a one-line omission survived.
void main() {
  _orchestratorThreadingTests();
  late _RecordingController controller;
  late EmulationWorkflow workflow;

  EmulationLoadRequest request({bool startAfterLoad = true}) =>
      EmulationLoadRequest(
        elfPath: '/dev/null',
        baseImagePath: '/dev/null',
        replContent: _derived,
        initCommands: const ['cpu PC 0x8000'],
        endpointCommands: const [
          'emulation CreateServerSocketTerminal 1236 "uart0_term" false false',
          'connector Connect sysbus.uart0 uart0_term',
        ],
        startAfterLoad: startAfterLoad,
      );

  setUp(() {
    controller = _RecordingController();
    workflow = EmulationWorkflow(
      engineLifecycle: _NoopLifecycle(),
      emulationController: controller,
      traceSource: _NoopTrace(),
      callGraphSource: _NoopGraph(),
      onStateChanged: (_) {},
      onPauseEvent: (_) {},
    );
  });

  test('a first run still uploads the project platform', () async {
    controller.connected = false; // nothing has connected yet
    await workflow.restart(request());

    expect(controller.loadedReplContent, isNotNull,
        reason: 'the derived platform must reach the engine');
    expect(controller.loadedReplContent, contains('UART.CMSDK_APB_UART'));
  });

  test('a later run uploads the same platform', () async {
    controller.connected = true;
    await workflow.restart(request());

    expect(controller.loadedReplContent, contains('UART.CMSDK_APB_UART'));
  });

  test('both paths agree on every field', () async {
    controller.connected = false;
    await workflow.restart(request());
    final cold = controller.snapshot();

    final warm = _RecordingController()..connected = true;
    await EmulationWorkflow(
      engineLifecycle: _NoopLifecycle(),
      emulationController: warm,
      traceSource: _NoopTrace(),
      callGraphSource: _NoopGraph(),
      onStateChanged: (_) {},
      onPauseEvent: (_) {},
    ).restart(request());

    expect(warm.snapshot(), cold,
        reason: 'connected or not, the engine should be told the same thing');
  });

  test('socket wiring is issued with the load, not with the start', () async {
    // It used to ride along with the run's init commands, which meant
    // nothing could connect to a peripheral until the firmware had been
    // started once. That is what forced a run to boot before it could wire
    // up its terminals.
    await workflow.restart(request());

    expect(controller.loadedEndpointCommands, hasLength(2));
    expect(controller.loadedEndpointCommands.first,
        contains('CreateServerSocketTerminal'));
    expect(controller.issuedInitCommands, ['cpu PC 0x8000'],
        reason: "start carries the project's own commands and nothing else");
  });

  test('the cold path wires sockets too', () async {
    // `restart` hands off to `start` when nothing is connected yet. That
    // hand-off has dropped a field before.
    controller.connected = false;
    await workflow.restart(request());

    expect(controller.loadedEndpointCommands, hasLength(2));
  });

  test('startAfterLoad: false loads the platform but does not run it',
      () async {
    // The synthesizer resets, reloads and starts on its own first iteration.
    // Starting here as well booted the firmware twice for every run.
    await workflow.restart(request(startAfterLoad: false));

    expect(controller.loadedReplContent, contains('UART.CMSDK_APB_UART'),
        reason: 'the platform still has to be loaded');
    expect(controller.loadedEndpointCommands, hasLength(2),
        reason: 'and its sockets still have to be opened');
    expect(controller.startCount, 0, reason: 'but nothing may start it');
  });

  test('the default still starts, so a plain run is unaffected', () async {
    await workflow.restart(request());
    expect(controller.startCount, 1);
  });

  test('adopting an engine clears whatever it was holding', () async {
    // Renode outlives the app, and can still own a socket terminal bound to
    // the port this run needs.
    controller.connected = false;
    await workflow.restart(request());
    expect(controller.resetCount, greaterThan(0));
  });
}

class _NoopLifecycle implements EngineLifecycle {
  @override
  Future<void> start({
    String? engineDir,
    int serverPort = 0,
    int renodePort = 0,
    String loggingPath = '',
    Duration startupDelay = Duration.zero,
  }) async {}

  @override
  Future<void> stop() async {}

  @override
  bool get isRunning => true;
}

class _RecordingController implements EmulationController {
  bool connected = false;
  String? loadedReplContent;
  String? loadedBaseImage;
  List<String>? issuedInitCommands;
  List<String> loadedEndpointCommands = const [];
  int resetCount = 0;
  int startCount = 0;

  ({
    String? repl,
    String? base,
    List<String>? init,
    List<String> endpoints,
  }) snapshot() => (
        repl: loadedReplContent,
        base: loadedBaseImage,
        init: issuedInitCommands,
        endpoints: loadedEndpointCommands,
      );

  @override
  bool get isConnected => connected;

  @override
  Future<bool> connect() async {
    connected = true;
    return true;
  }

  @override
  Future<void> load(String baseImage, String elfPath,
      {String? replContent, List<String> endpointCommands = const []}) async {
    loadedBaseImage = baseImage;
    loadedReplContent = replContent;
    loadedEndpointCommands = endpointCommands;
  }

  @override
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  }) async {
    startCount++;
    issuedInitCommands = initCommands;
  }

  @override
  Future<void> reset() async => resetCount++;

  @override
  void disconnect() => connected = false;

  @override
  Stream<bool> get connectionStatus => const Stream.empty();
  @override
  Future<void> loadMemoryMap(String memoryMapPath) async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> resume() async {}
  @override
  Future<void> defineHook(String n, String c, {String? scope}) async {}
  @override
  Future<void> mapHooks(Map<String, String> m) async {}
  @override
  Future<List<String>> execMonitor(List<String> commands) async => const [];
  @override
  Stream<void> get onStarted => const Stream.empty();
  @override
  Stream<PausedEvent> get onPaused => const Stream.empty();
  @override
  Stream<void> get onResumed => const Stream.empty();
  @override
  Stream<void> get onReset => const Stream.empty();
  @override
  String? get lastExecutedSymbol => null;
  @override
  List<String> get recentExecutionTrace => const [];
}

class _NoopTrace implements TraceSource {
  @override
  Future<bool> connect() async => true;
  @override
  void disconnect() {}
  @override
  bool get isConnected => true;
  @override
  Stream<TraceEvent> get traceStream => const Stream.empty();
  @override
  Stream<TraceEvent> get filteredTraceStream => const Stream.empty();
}

class _NoopGraph implements CallGraphSource {
  @override
  Future<bool> connect() async => true;
  @override
  void disconnect() {}
  @override
  bool get isConnected => true;
  @override
  Stream<bool> get connectionStatus => const Stream.empty();
  @override
  Future<CallGraph> getCallGraph(String elfPath) async =>
      throw UnimplementedError();
}

void _orchestratorThreadingTests() {
  test('runSynthesizer hands the endpoint commands to the synthesizer', () {
    // The orchestrator declared the parameter and dropped it on the floor, so
    // the synthesizer's per-iteration reload wired no socket terminal: the
    // first reset killed the one the initial load made, and the terminal pane
    // was dead for the rest of every run. Asserted against the source because
    // the failure is a missing argument, not a behaviour the fakes can reach
    // without a live engine.
    final src = File('lib/orchestrator/emulation_orchestrator.dart')
        .readAsStringSync();
    final call = src.substring(src.indexOf('}) async => synthesizerWorkflow.run('));
    expect(call.substring(0, call.indexOf(');')),
        contains('endpointCommands: endpointCommands'));
  });
}
