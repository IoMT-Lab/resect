import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/hook_binding.dart';
import 'package:emulator_orchestrator/services/comms/forwarding_target.dart';
import 'package:emulator_orchestrator/services/comms/mapping_validator.dart';
import 'package:test/test.dart';

const _target = ForwardingTarget(
  peripheralPath: 'sysbus.uart',
  peripheralType: 'Generic_UART',
  protocol: CommsClass.uart,
);

HookBinding _mapping({String target = 'sysbus.uart'}) => HookBinding(
  artifactId: 1,
  fidelity: 0.5,
  provenance: 'comms:llm:test',
  createdAt: DateTime(2026, 12, 19),
  scope: 'uart',
  targetInstance: target,
);

Map<String, MappingCheck> _judge({
  required RoundTripObservation observation,
  required Map<String, CommsAssignment> assignments,
  Map<String, HookBinding>? bindings,
}) => judgeRoundTrip(
  observation: observation,
  assignments: assignments,
  bindings: bindings ?? {for (final s in assignments.keys) s: _mapping()},
  target: _target,
);

void main() {
  group('the round trip', () {
    test('bytes reaching the device pass a transmit mapping', () {
      final checks = _judge(
        observation: const RoundTripObservation(
          received: [0x48, 0x69],
          completed: true,
        ),
        assignments: const {
          'uart_putc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.transmit,
          ),
        },
      );
      expect(checks['uart_putc']!.result, MappingValidation.passed);
      expect(checks['uart_putc']!.detail, contains('2 bytes'));
    });

    test('a transmit mapping that moved nothing fails', () {
      final checks = _judge(
        observation: const RoundTripObservation(completed: true),
        assignments: const {
          'uart_putc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.transmit,
          ),
        },
      );
      expect(checks['uart_putc']!.result, MappingValidation.failed);
    });
  });

  group('the empty path', () {
    // The check that exists because its failure is otherwise silent.
    test('a firmware that stalled while reading fails the mapping', () {
      final checks = _judge(
        observation: const RoundTripObservation(
          executed: {'uart_rx_getc'},
          completed: false,
        ),
        assignments: const {
          'uart_rx_getc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.receive,
          ),
        },
      );
      expect(checks['uart_rx_getc']!.result, MappingValidation.failed);
      expect(checks['uart_rx_getc']!.detail, contains('no-data'));
    });

    test('reading with nothing waiting and carrying on passes', () {
      final checks = _judge(
        observation: const RoundTripObservation(
          executed: {'uart_rx_getc'},
          completed: true,
        ),
        assignments: const {
          'uart_rx_getc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.receive,
          ),
        },
      );
      expect(checks['uart_rx_getc']!.result, MappingValidation.passed);
    });

    test('a receive function the firmware never called stays untested', () {
      final checks = _judge(
        observation: const RoundTripObservation(completed: true),
        assignments: const {
          'uart_rx_getc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.receive,
          ),
        },
      );
      expect(checks['uart_rx_getc']!.result, MappingValidation.untested);
      expect(checks['uart_rx_getc']!.detail, contains('never called'));
    });
  });

  group('what cannot be judged says so', () {
    test('no direction established means untested, never passed', () {
      final checks = _judge(
        observation: const RoundTripObservation(
          received: [1, 2, 3],
          completed: true,
        ),
        assignments: const {
          'uart_init': CommsAssignment(protocol: CommsClass.uart),
        },
      );
      expect(checks['uart_init']!.result, MappingValidation.untested);
      expect(checks['uart_init']!.detail, contains('No direction'));
    });

    test('a harness that could not run blames itself, not the hook', () {
      final checks = _judge(
        observation: const RoundTripObservation(error: 'Renode did not start'),
        assignments: const {
          'uart_putc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.transmit,
          ),
        },
      );
      expect(checks['uart_putc']!.result, MappingValidation.untested);
      expect(checks['uart_putc']!.detail, contains('could not run'));
    });

    test('a binding pointing at another device is not judged here', () {
      final checks = _judge(
        observation: const RoundTripObservation(received: [1], completed: true),
        assignments: const {
          'eth_send': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.transmit,
          ),
        },
        bindings: {'eth_send': _mapping(target: 'sysbus.ethernet')},
      );
      expect(checks, isEmpty);
    });
  });

  group('applyChecks', () {
    test('stamps the verdict, the words and the time onto the binding', () {
      final at = DateTime(2026, 12, 19, 4, 30);
      final updated = applyChecks(
        bindings: {'uart_putc': _mapping()},
        checks: const {
          'uart_putc': MappingCheck(
            MappingValidation.passed,
            '2 bytes reached the device.',
          ),
        },
        at: at,
      );
      expect(updated['uart_putc']!.validation, MappingValidation.passed);
      expect(
        updated['uart_putc']!.validationDetail,
        '2 bytes reached the device.',
      );
      expect(updated['uart_putc']!.validatedAt, at);
    });

    test('a fresh mapping reads untested until something checks it', () {
      expect(_mapping().validation, MappingValidation.untested);
    });
  });
}
