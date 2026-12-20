import 'dart:convert';

import 'package:drift/native.dart';
import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/comms/forwarding_target.dart';
import 'package:emulator_orchestrator/services/hooks/hook_binding_seeder.dart';
import 'package:test/test.dart';

const _uartTarget = ForwardingTarget(
  peripheralPath: 'sysbus.uart',
  peripheralType: 'Generic_UART',
  protocol: CommsClass.uart,
);

const _authoredBody = '''
import set_return_value
dev = cpu.GetMachine()['sysbus.uart']
got, ch = dev.ReceiveChar()
setReturnValue(cpu, ch if got else 0xFFFFFFFF)
# resect-direction: receive
# resect-empty: returns -1 when no character is waiting
''';

Future<void> _seedFirmware(
  ArtifactDatabase db, {
  required String elfHash,
  required Map<String, String> decompilations,
}) async {
  for (final e in decompilations.entries) {
    await db
        .into(db.ghidraDecompilations)
        .insert(
          GhidraDecompilationsCompanion.insert(
            elfHash: elfHash,
            functionName: e.key,
            sourceText: e.value,
          ),
        );
    await db
        .into(db.signatures)
        .insert(
          SignaturesCompanion.insert(
            elfHash: elfHash,
            symbolName: e.key,
            signatureJson: jsonEncode({
              'return_type': 'int',
              'calling_convention': 'default',
              'parameters': <Map<String, dynamic>>[],
            }),
          ),
        );
  }
}

void main() {
  late ArtifactDatabase db;

  setUp(() {
    db = ArtifactDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() => db.close());

  group('forwarding branch', () {
    test('authors for a comms symbol on a bus with a generic device', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf1',
        decompilations: {
          'uart_rx_getc': 'int uart_rx_getc(void) { return -1; }',
        },
      );

      final authored = <String>[];
      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf1',
            commsAssignments: const {
              'uart_rx_getc': CommsAssignment(protocol: CommsClass.uart),
            },
            forwardTargets: const {CommsClass.uart: _uartTarget},
            author:
                ({
                  required symbol,
                  required signature,
                  required decompilation,
                  required target,
                }) async {
                  authored.add(symbol);
                  return const AuthoredForwardingHook(
                    body: _authoredBody,
                    provenance: 'comms:llm:test',
                  );
                },
          );

      expect(authored, ['uart_rx_getc']);
      final binding = outcome.bindings['uart_rx_getc']!;
      expect(binding.targetInstance, 'sysbus.uart');
      expect(binding.provenance, 'comms:llm:test');
      expect(
        binding.scope,
        'uart',
        reason: 'one scope per bus, so hooks on it share module state',
      );

      final artifact = await db.getArtifactById(binding.artifactId);
      expect(artifact!.artifactData, contains('ReceiveChar'));
    });

    test('lifts the direction and empty-receive claims off the body', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf2',
        decompilations: {
          'uart_rx_getc': 'int uart_rx_getc(void) { return -1; }',
        },
      );

      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf2',
            commsAssignments: const {
              'uart_rx_getc': CommsAssignment(protocol: CommsClass.uart),
            },
            forwardTargets: const {CommsClass.uart: _uartTarget},
            author:
                ({
                  required symbol,
                  required signature,
                  required decompilation,
                  required target,
                }) async => const AuthoredForwardingHook(
                  body: _authoredBody,
                  provenance: 'comms:llm:test',
                ),
          );

      final claim = outcome.claims['uart_rx_getc']!;
      expect(claim.direction, CommsDirection.receive);
      expect(claim.emptyContract, 'returns -1 when no character is waiting');
    });

    test('an author that returns nothing leaves the symbol unbound', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf3',
        decompilations: {'uart_putc': 'void uart_putc(char c) { }'},
      );

      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf3',
            commsAssignments: const {
              'uart_putc': CommsAssignment(protocol: CommsClass.uart),
            },
            forwardTargets: const {CommsClass.uart: _uartTarget},
            author:
                ({
                  required symbol,
                  required signature,
                  required decompilation,
                  required target,
                }) async => null,
          );

      expect(
        outcome.bindings.containsKey('uart_putc'),
        isFalse,
        reason:
            'a stub on a comms symbol is a bus that silently does '
            'nothing — better to leave it unbound',
      );
    });

    test('a bus with no generic device goes through the rule engine', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf4',
        decompilations: {'i2c_read': 'int i2c_read(void) { return 0; }'},
      );

      var called = false;
      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf4',
            commsAssignments: const {
              'i2c_read': CommsAssignment(protocol: CommsClass.i2c),
            },
            forwardTargets: const {CommsClass.uart: _uartTarget},
            author:
                ({
                  required symbol,
                  required signature,
                  required decompilation,
                  required target,
                }) async {
                  called = true;
                  return null;
                },
          );

      expect(called, isFalse);
      expect(outcome.claims, isEmpty);
    });

    test('with no targets at all it behaves exactly as before', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf5',
        decompilations: {'uart_putc': 'void uart_putc(char c) { }'},
      );

      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf5',
            commsAssignments: const {
              'uart_putc': CommsAssignment(protocol: CommsClass.uart),
            },
          );

      expect(outcome.claims, isEmpty);
    });
  });

  group('no author supplied', () {
    test(
      'a comms symbol is left unbound, not stubbed by the rule engine',
      () async {
        await _seedFirmware(
          db,
          elfHash: 'elf6',
          decompilations: {
            // Shaped to match rule 1 (empty / void return), so the rule engine
            // would certainly produce a stub if it were reached.
            'uart_init': 'void uart_init(void) { return; }',
          },
        );

        final outcome = await HookBindingSeeder(artifactDb: db)
            .seedBindingsForElf(
              elfHash: 'elf6',
              commsAssignments: const {
                'uart_init': CommsAssignment(protocol: CommsClass.uart),
              },
              forwardTargets: const {CommsClass.uart: _uartTarget},
            );

        expect(
          outcome.bindings.containsKey('uart_init'),
          isFalse,
          reason:
              'this is project open: no author, so no hook — and a stub '
              'would claim a bus that moves no bytes',
        );
      },
    );

    test('a non-comms symbol is still classified as usual', () async {
      await _seedFirmware(
        db,
        elfHash: 'elf7',
        decompilations: {'board_init': 'void board_init(void) { return; }'},
      );

      final outcome = await HookBindingSeeder(artifactDb: db)
          .seedBindingsForElf(
            elfHash: 'elf7',
            commsAssignments: const {},
            forwardTargets: const {CommsClass.uart: _uartTarget},
          );

      expect(outcome.bindings.containsKey('board_init'), isTrue);
    });
  });

  group('forwardingTargetsIn', () {
    test('a Generic_UART in the platform is the decision to forward', () {
      const platform = PlatformSpec(
        peripherals: [
          PeripheralInstance(
            name: 'uart',
            type: 'UART.Generic_UART',
            attachment: PeripheralAttachment(),
          ),
        ],
      );

      final targets = forwardingTargetsIn(platform);
      expect(targets[CommsClass.uart]!.peripheralPath, 'sysbus.uart');
      expect(targets[CommsClass.uart]!.peripheralType, 'Generic_UART');
    });

    test('a modeled UART is not a forwarding target', () {
      const platform = PlatformSpec(
        peripherals: [
          PeripheralInstance(
            name: 'uart0',
            type: 'UART.CMSDK_APB_UART',
            attachment: PeripheralAttachment(addresses: [0x40004000]),
          ),
        ],
      );

      expect(forwardingTargetsIn(platform), isEmpty);
    });
  });

  group('strategiesIn', () {
    PeripheralInstance generic() => const PeripheralInstance(
      name: 'uart_generic',
      type: 'UART.Generic_UART',
      attachment: PeripheralAttachment(),
    );
    PeripheralInstance modelled() => const PeripheralInstance(
      name: 'uart0',
      type: 'UART.CMSDK_APB_UART',
      attachment: PeripheralAttachment(addresses: [0x40004000]),
    );

    test('a generic device alone reads as forwarded', () {
      final s = strategiesIn(
        PlatformSpec(peripherals: [generic()]),
        CommsClass.uart,
      );
      expect(s.forwarded, isNotNull);
      expect(s.modelled, isEmpty);
      expect(s.conflicted, isFalse);
    });

    test('a matched part alone reads as modelled', () {
      final s = strategiesIn(
        PlatformSpec(peripherals: [modelled()]),
        CommsClass.uart,
      );
      expect(s.forwarded, isNull);
      expect(s.modelled.single.name, 'uart0');
    });

    test('both at once is a conflict, not two strategies working', () {
      // Hooking the driver bypasses every peripheral on the bus, so the
      // matched part is never reached. Nothing used to say so.
      final s = strategiesIn(
        PlatformSpec(peripherals: [generic(), modelled()]),
        CommsClass.uart,
      );
      expect(s.conflicted, isTrue);
    });

    test('a future generic is read as generic without an edit here', () {
      final s = strategiesIn(
        const PlatformSpec(
          peripherals: [
            PeripheralInstance(name: 'spi_g', type: 'SPI.Generic_SPI'),
          ],
        ),
        CommsClass.spi,
      );
      expect(
        s.modelled,
        isEmpty,
        reason: 'anything named Generic_* is a generic, not a matched part',
      );
    });

    test('a bus with nothing on it is empty', () {
      expect(
        strategiesIn(const PlatformSpec(), CommsClass.uart).isEmpty,
        isTrue,
      );
    });
  });

  group('ForwardingClaims.parse', () {
    test('a missing direction is not established, not a default', () {
      final claims = ForwardingClaims.parse('setReturnValue(cpu, 0)');
      expect(claims.direction, isNull);
      expect(claims.isEmpty, isTrue);
    });

    test('an unknown direction word is ignored rather than guessed at', () {
      final claims = ForwardingClaims.parse('# resect-direction: sideways');
      expect(claims.direction, isNull);
    });

    test('a transmit hook need not state an empty contract', () {
      final claims = ForwardingClaims.parse('# resect-direction: transmit');
      expect(claims.direction, CommsDirection.transmit);
      expect(claims.emptyContract, isNull);
    });
  });
}
