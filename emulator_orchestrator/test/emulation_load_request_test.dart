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
  late _RecordingController controller;
  late EmulationWorkflow workflow;

  EmulationLoadRequest request() => const EmulationLoadRequest(
        elfPath: '/dev/null',
        baseImagePath: '/dev/null',
        replContent: _derived,
        initCommands: ['connector Connect sysbus.uart uart_term'],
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
  int resetCount = 0;

  ({String? repl, String? base, List<String>? init}) snapshot() =>
      (repl: loadedReplContent, base: loadedBaseImage, init: issuedInitCommands);

  @override
  bool get isConnected => connected;

  @override
  Future<bool> connect() async {
    connected = true;
    return true;
  }

  @override
  Future<void> load(String baseImage, String elfPath,
      {String? replContent}) async {
    loadedBaseImage = baseImage;
    loadedReplContent = replContent;
  }

  @override
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  }) async {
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
