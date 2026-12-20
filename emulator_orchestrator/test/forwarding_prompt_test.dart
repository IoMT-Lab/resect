import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/services/comms/forwarding_target.dart';
import 'package:emulator_orchestrator/services/hooks/hook_classifier.dart';
import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:emulator_orchestrator/services/llm/llm_client.dart';
import 'package:emulator_orchestrator/services/llm/llm_hook_generator.dart';
import 'package:emulator_orchestrator/services/rag/rag_index.dart';
import 'package:resect_hooks/resect_hooks.dart' show returnHook;
import 'package:resect_signatures/resect_signatures.dart';
import 'package:test/test.dart';

RagHit _hit(int id, String kind, String text) => RagHit(
  id: id,
  sourceKind: kind,
  sourceId: '$kind$id',
  text: text,
  score: 1.0,
);

class _IndexShim implements RagIndex {
  _IndexShim(this.byKind);
  final Map<String, List<RagHit>> byKind;

  @override
  Future<List<RagHit>> retrieve(
    String queryText, {
    int topK = 10,
    Set<String>? kinds,
    Set<int> exclude = const {},
  }) async {
    final out = <RagHit>[];
    for (final k in kinds ?? const <String>{}) {
      out.addAll(byKind[k] ?? const []);
    }
    return out.where((h) => !exclude.contains(h.id)).take(topK).toList();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers the two reads `_tryClassify` makes, so classification would
/// succeed if it were reached.
class _DbShim implements ArtifactDatabase {
  @override
  Future<String?> decompilationFor({
    required String elfHash,
    required String functionName,
  }) async => 'int uart_rx_getc(void)\n{\n  return -1;\n}';

  @override
  Future<List<GhidraDataSymbol>> dataSymbolsFor(String elfHash) async =>
      const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Stands in for the rule engine, matching whatever it is handed.
///
/// Every real rule produces a stub, so "a rule matched" and "the hook became
/// `return 0`" are the same event. This makes that event unmistakable.
class _AlwaysMatches implements HookClassifier {
  @override
  ClassificationResult? classify({
    required String functionName,
    required FunctionSignature signature,
    required String decompilation,
    required Map<String, DataSymbol> dataSymbols,
  }) => ClassificationResult(
    ruleName: 'test-rule',
    templateName: 'returnHook',
    hook: returnHook(0),
    invariant: const _NoopInvariant(),
    params: const {},
  );
}

class _NoopInvariant extends HookInvariant {
  const _NoopInvariant();
  @override
  String describe() => 'noop';
  @override
  InvariantResult evaluate(List<int> returnValues) =>
      const InvariantResult.pass();
}

const _signature = FunctionSignature(
  name: 'uart_rx_getc',
  returnType: 'int',
  parameters: [],
  callingConvention: 'default',
);

const _uartTarget = ForwardingTarget(
  peripheralPath: 'sysbus.uart',
  peripheralType: 'Generic_UART',
  protocol: CommsClass.uart,
);

LlmHookGenerator _gen({HookClassifier? classifier, ArtifactDatabase? db}) =>
    LlmHookGenerator(
      index: _IndexShim({
        'decompilation': [
          _hit(1, 'decompilation', 'int uart_rx_getc(void) { return -1; }'),
        ],
      }),
      client: LlmClient(host: 'localhost:0', model: 'x'),
      artifactDb: db,
      classifier: classifier ?? const HookClassifier(),
    );

const _uartRegion = MmioRegion(
  base: 0x40004000,
  accesses: [
    MmioAccess(address: 0x40004000, symbol: 'uart_rx_getc', isWrite: false),
    MmioAccess(
      address: 0x40004004,
      symbol: 'uart_rx_getc',
      isWrite: false,
      testedBit: 1,
      polled: true,
    ),
    MmioAccess(
      address: 0x40004000,
      symbol: 'uart_putc',
      isWrite: true,
      writtenValue: 0x41,
    ),
  ],
);

void main() {
  group('## Forward to', () {
    test('names the device, its methods, and the starting body', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
        forwardTo: _uartTarget,
      );

      expect(prompt, contains('## Forward to'));
      expect(prompt, contains('sysbus.uart (Generic_UART)'));
      expect(prompt, contains("cpu.GetMachine()['sysbus.uart']"));
      expect(prompt, contains('ReceiveChar() -> (bool, byte)'));
      expect(prompt, contains('TransmitChar(byte)'));
      expect(
        prompt,
        contains('import set_return_value'),
        reason: 'the anchored template is in the prompt',
      );
    });

    test('states the three mechanics that are measured, not guessed', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
        forwardTo: _uartTarget,
      );

      expect(prompt, contains('got, ch = dev.ReceiveChar()'));
      expect(prompt, contains('0xFFFFFFFF'));
      expect(prompt, contains('BX LR'));
    });

    test('asks for the direction and empty-receive claims', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
        forwardTo: _uartTarget,
      );

      expect(prompt, contains('# resect-direction:'));
      expect(prompt, contains('# resect-empty:'));
    });

    test(
      'comes after ## Target, so the register mapping is read first',
      () async {
        final prompt = await _gen().composePrompt(
          userPrompt: 'forward this',
          targetSymbol: 'uart_rx_getc',
          signature: _signature,
          forwardTo: _uartTarget,
        );

        expect(
          prompt.indexOf('## Target'),
          lessThan(prompt.indexOf('## Forward to')),
        );
        expect(
          prompt.indexOf('## Forward to'),
          lessThan(prompt.indexOf('## Request')),
        );
      },
    );

    test('absent when no forwarding target is given', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'substitute this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
      );

      expect(prompt, isNot(contains('## Forward to')));
    });

    test('an Ethernet target gets the frame API, not the byte API', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'eth_send',
        signature: _signature,
        forwardTo: const ForwardingTarget(
          peripheralPath: 'sysbus.ethernet',
          peripheralType: 'Generic_Ethernet',
          protocol: CommsClass.unclassified,
        ),
      );

      expect(prompt, contains('Send(byte[], addCrc, minFrameSize)'));
      expect(prompt, contains('Receive() -> (bool, byte[])'));
      expect(prompt, isNot(contains('TransmitChar')));
    });
  });

  group('MMIO evidence in ## Target', () {
    test('says which registers this function drives, and how', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
        forwardTo: _uartTarget,
        mmioRegions: const [_uartRegion],
      );

      expect(prompt, contains('Drives: registers at 0x40004000'));
      expect(prompt, contains('+0x0 (R)'));
      expect(prompt, contains('+0x4 (R, tests bit 1, polled in a loop)'));
    });

    test('a written literal is carried through', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_putc',
        signature: _signature,
        forwardTo: _uartTarget,
        mmioRegions: const [_uartRegion],
      );

      expect(prompt, contains('+0x0 (W, writes 0x41)'));
    });

    test('only this function\'s accesses, not the whole region', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_putc',
        signature: _signature,
        forwardTo: _uartTarget,
        mmioRegions: const [_uartRegion],
      );

      expect(
        prompt,
        isNot(contains('polled in a loop')),
        reason: 'that is uart_rx_getc polling, not uart_putc',
      );
    });

    test('a function that drives nothing gets no Drives line', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'unrelated_fn',
        signature: _signature,
        forwardTo: _uartTarget,
        mmioRegions: const [_uartRegion],
      );

      expect(prompt, isNot(contains('Drives:')));
    });

    test('no regions at all is the ordinary case and adds nothing', () async {
      final prompt = await _gen().composePrompt(
        userPrompt: 'forward this',
        targetSymbol: 'uart_rx_getc',
        signature: _signature,
        forwardTo: _uartTarget,
      );

      expect(prompt, isNot(contains('Drives:')));
      expect(prompt, contains('## Target'));
    });
  });

  group('classifier bypass', () {
    test(
      'a forwarding target stops the rule engine short-circuiting',
      () async {
        final gen = _gen(classifier: _AlwaysMatches(), db: _DbShim());

        final events = await gen
            .generateEvents(
              userPrompt: 'forward this',
              targetSymbol: 'uart_rx_getc',
              elfHash: 'abc',
              signature: _signature,
              forwardTo: _uartTarget,
            )
            .handleError((Object _) {}) // no model listening on localhost:0
            .toList();

        expect(gen.lastClassification, isNull);
        expect(
          events.whereType<LlmResponseChunk>().map((e) => e.text),
          isNot(contains('setReturnValue(cpu, 0)')),
          reason: 'the catalog stub must not be yielded for a forwarding hook',
        );
        expect(
          gen.lastComposedPrompt,
          contains('## Forward to'),
          reason: 'it went down the authoring path instead',
        );
      },
    );

    test('without a forwarding target the rule engine still wins', () async {
      final gen = _gen(classifier: _AlwaysMatches(), db: _DbShim());

      final events = await gen
          .generateEvents(
            userPrompt: 'substitute this',
            targetSymbol: 'uart_rx_getc',
            elfHash: 'abc',
            signature: _signature,
          )
          .toList();

      expect(gen.lastClassification, isNotNull);
      expect(
        events.whereType<LlmResponseChunk>().single.text,
        contains('setReturnValue(cpu, 0)'),
      );
    });
  });
}
