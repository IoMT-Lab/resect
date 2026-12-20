import 'dart:async';

import 'package:drift/native.dart';
import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/models/call_graph.dart';
import 'package:emulator_orchestrator/data/models/hook_binding.dart';
import 'package:emulator_orchestrator/data/models/synthesis_manifest.dart';
import 'package:emulator_orchestrator/data/models/synthesizer_result.dart';
import 'package:emulator_orchestrator/orchestrator/engine/call_graph_source.dart';
import 'package:emulator_orchestrator/orchestrator/engine/emulation_controller.dart';
import 'package:emulator_orchestrator/orchestrator/engine/paused_event.dart';
import 'package:emulator_orchestrator/orchestrator/workflows/synthesizer_workflow.dart';
import 'package:test/test.dart';

const _commsBody = '''
import set_return_value
dev = cpu.GetMachine()['sysbus.uart']
dev.TransmitChar(cpu.GetRegister(0).RawValue)
setReturnValue(cpu, 0)
# resect-direction: transmit
''';

/// Records what the synthesizer installed, and pauses once at [pauseAt] so a
/// run terminates instead of sitting out the clean-run window.
class _Controller implements EmulationController {
  _Controller({required this.pauseAt});

  final String pauseAt;
  final defined = <String, String>{};
  final scopes = <String, String?>{};
  Map<String, String> mapped = const {};
  final _paused = StreamController<PausedEvent>.broadcast();
  final _started = StreamController<void>.broadcast();

  @override
  Future<void> defineHook(String n, String c, {String? scope}) async {
    defined[n] = c;
    scopes[n] = scope;
  }

  @override
  Future<void> mapHooks(Map<String, String> m) async => mapped = Map.of(m);

  @override
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  }) async {
    // Short delays, not microtasks: the synthesizer subscribes around the
    // start call and a broadcast stream drops anything emitted before the
    // listener attaches. It also ignores a pause until it has seen the
    // firmware start, so onStarted has to come first.
    Timer(const Duration(milliseconds: 20), () {
      if (!_started.isClosed) _started.add(null);
    });
    Timer(const Duration(milliseconds: 60), () {
      if (!_paused.isClosed) {
        _paused.add(
          PausedEvent(user: false, symbol: pauseAt, unhandledAccess: true),
        );
      }
    });
  }

  @override
  Stream<PausedEvent> get onPaused => _paused.stream;

  @override
  bool get isConnected => true;
  @override
  Future<bool> connect() async => true;
  @override
  Future<void> load(
    String baseImage,
    String elfPath, {
    String? replContent,
    List<String> endpointCommands = const [],
  }) async {}
  @override
  Future<void> reset() async {}
  @override
  void disconnect() {}
  @override
  Stream<bool> get connectionStatus => const Stream.empty();
  @override
  Future<void> loadMemoryMap(String memoryMapPath) async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> resume() async {}
  @override
  Future<List<String>> execMonitor(List<String> commands) async => const [];
  @override
  Stream<void> get onStarted => _started.stream;
  @override
  Stream<void> get onResumed => const Stream.empty();
  @override
  Stream<void> get onReset => const Stream.empty();
  @override
  String? get lastExecutedSymbol => null;
  @override
  List<String> get recentExecutionTrace => const [];
}

class _NoGraph implements CallGraphSource {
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

void main() {
  late ArtifactDatabase db;
  late int commsArtifact;

  setUp(() async {
    db = ArtifactDatabase.forTesting(NativeDatabase.memory());
    commsArtifact = await db.addArtifact(
      artifactType: 'renode_hook',
      artifactData: _commsBody,
      origin: 'user',
      architecture: 'ARM',
      targetSymbolName: 'uart_putc',
      intrinsicScore: 0.5,
    );
  });

  tearDown(() => db.close());

  Future<SynthesizerResult> runWith(_Controller controller) =>
      SynthesizerWorkflow(emulationController: controller, artifactDb: db).run(
        elfPath: '/dev/null',
        elfHash: 'elfhash0000',
        baseImagePath: '/dev/null',
        maxIterations: 2,
        hookBindings: {
          'uart_putc': HookBinding(
            artifactId: commsArtifact,
            fidelity: 0.5,
            provenance: 'comms:llm:test',
            createdAt: DateTime(2026, 12, 19),
            scope: 'uart',
            targetInstance: 'sysbus.uart',
          ),
        },
      );

  test('a comms mapping is installed before the firmware starts', () async {
    // Nothing about a forwarded function raises an unhandled access, so the
    // iteration loop never comes round to it. Pre-seeding is the only way its
    // hook is ever installed.
    final controller = _Controller(pauseAt: 'some_other_fn');
    final result = await runWith(controller);

    // Not compared verbatim: hooks-dart substitutes `import set_return_value`
    // for the helper's own source before Renode sees the body.
    expect(controller.defined['uart_putc_comms'], contains('TransmitChar'));
    expect(
      controller.defined['uart_putc_comms'],
      contains('# resect-direction: transmit'),
      reason: 'the claim travels with the hook that was authored from it',
    );
    expect(
      controller.scopes['uart_putc_comms'],
      'uart',
      reason: 'one scope per bus, so hooks on it share module state',
    );
    expect(controller.mapped['uart_putc'], 'uart_putc_comms');

    final decision = result.manifest!.decisions.singleWhere(
      (d) => d.symbol == 'uart_putc',
    );
    expect(decision.decisionKind, ManifestDecisionKind.comms);
    expect(decision.decisionSource, 'comms:sysbus.uart');
    expect(
      decision.appliedHook.artifactId,
      commsArtifact,
      reason:
          'the comms decision kind points at a body again, rather than '
          'recording a bodiless decision',
    );
    expect(decision.appliedHook.scope, 'uart');
  });

  test(
    'a comms mapping that faults stops the run instead of substituting',
    () async {
      final controller = _Controller(pauseAt: 'uart_putc');
      final result = await runWith(controller);

      expect(result.success, isFalse);
      expect(
        result.terminationReason,
        SynthesisTerminationReason.commsMappingFailed,
      );
      expect(result.failedSymbol, 'uart_putc');
    },
  );
}
