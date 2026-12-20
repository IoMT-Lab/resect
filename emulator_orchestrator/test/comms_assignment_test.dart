import 'dart:convert';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:test/test.dart';

void main() {
  group('CommsAssignment round trip', () {
    test('every field survives JSON', () {
      const before = CommsAssignment(
        protocol: CommsClass.uart,
        direction: CommsDirection.receive,
        emptyContract: 'returns -1 when no character is waiting',
        provenance: CommsProvenance.llm,
      );
      final after = CommsAssignment.fromJson(
        jsonDecode(jsonEncode(before.toJson())) as Map<String, dynamic>,
      );
      expect(after, before);
    });

    test('a bare protocol stays bare — no invented direction', () {
      const before = CommsAssignment(protocol: CommsClass.i2c);
      final json = before.toJson();
      expect(json.containsKey('direction'), isFalse);
      expect(json.containsKey('empty_contract'), isFalse);
      expect(json.containsKey('provenance'), isFalse);
      expect(CommsAssignment.fromJson(json).direction, isNull);
    });
  });

  group('CommsAssignment tolerant reads', () {
    // Unknown enum values must degrade, not throw: a strict byName here once
    // turned a shrinking CommsClass into a generic .emu load failure.
    test('an unknown direction reads as not established', () {
      final a = CommsAssignment.fromJson({
        'protocol': 'uart',
        'direction': 'somethingAFutureBuildInvented',
      });
      expect(a.protocol, CommsClass.uart);
      expect(a.direction, isNull);
    });

    test('an unknown provenance falls back to classifier', () {
      final a = CommsAssignment.fromJson({
        'protocol': 'uart',
        'provenance': 'oracle',
      });
      expect(a.provenance, CommsProvenance.classifier);
    });

    test('a pre-removal role is read and discarded', () {
      final a = CommsAssignment.fromJson({'protocol': 'i2c', 'role': 'write'});
      expect(a.protocol, CommsClass.i2c);
      expect(a.direction, isNull);
    });
  });

  group('copyWith', () {
    const base = CommsAssignment(
      protocol: CommsClass.uart,
      direction: CommsDirection.receive,
      emptyContract: 'returns -1',
    );

    test('reassigning the protocol keeps the derived claims', () {
      final moved = base.copyWith(
        protocol: CommsClass.spi,
        provenance: CommsProvenance.user,
      );
      expect(moved.protocol, CommsClass.spi);
      expect(moved.direction, CommsDirection.receive);
      expect(moved.emptyContract, 'returns -1');
      expect(moved.provenance, CommsProvenance.user);
    });

    test('direction can be cleared back to not established', () {
      expect(base.copyWith(clearDirection: true).direction, isNull);
    });
  });

  group('a pre-rekey project opens', () {
    // The config used to be keyed by protocol. A board with uart0 and uart1
    // got one Attach decision for both, which is exactly what the migration
    // has to reproduce — there is no other reading of the old shape.
    Map<String, dynamic> legacyProject() => {
      'version': 1,
      'emulator': {
        'id': 'x',
        'name': 'Legacy',
        'created_at': '2026-12-01T00:00:00Z',
        'modified_at': '2026-12-01T00:00:00Z',
      },
      'platform': {
        'peripherals': [
          {
            'name': 'uart0',
            'type': 'UART.CMSDK_APB_UART',
            'attachment': {
              'bus': 'sysbus',
              'addresses': [0x40004000],
            },
            'endpoint': {
              'kind': 'socketBridge',
              'port': 1236,
              'bridgeName': 'uart0_term',
            },
            'origin': 'discovered',
          },
          {
            'name': 'uart1',
            'type': 'UART.CMSDK_APB_UART',
            'attachment': {
              'bus': 'sysbus',
              'addresses': [0x40005000],
            },
            'endpoint': {
              'kind': 'socketBridge',
              'port': 1237,
              'bridgeName': 'uart1_term',
            },
            'origin': 'discovered',
          },
        ],
      },
      'comms_configs': {
        'uart': {'port': 1236, 'handler': 'echo', 'attached': true},
      },
    };

    test('both UARTs inherit the one decision the bus used to carry', () {
      final e = Emulator.fromJson(legacyProject());
      expect(e.commsDevices.keys.toSet(), {'uart0', 'uart1'});
      expect(e.commsDevices['uart0']!.handler, CommsDeviceHandlerKind.echo);
      expect(e.commsDevices['uart1']!.attached, isTrue);
    });

    test('the ports stay on the peripherals, not in the config', () {
      final e = Emulator.fromJson(legacyProject());
      expect(e.commsDevices['uart0']!.toJson().containsKey('port'), isFalse);
      final ports = [
        for (final p in e.platform.peripherals)
          (p.endpoint! as SocketBridgeEndpoint).port,
      ];
      expect(ports, [
        1236,
        1237,
      ], reason: 'the legacy base port must not have moved either of them');
    });

    test('it saves in the new shape and reads back the same', () {
      final before = Emulator.fromJson(legacyProject());
      final after = Emulator.fromJson(
        jsonDecode(jsonEncode(before.toJson())) as Map<String, dynamic>,
      );
      expect(after.commsDevices, before.commsDevices);
      expect(before.toJson().containsKey('comms_configs'), isFalse);
      expect(before.toJson().containsKey('comms_devices'), isTrue);
    });

    test('one UART can now be echoed while the other stays silent', () {
      final e = Emulator.fromJson(legacyProject());
      final changed = e.copyWith(
        commsDevices: {...e.commsDevices, 'uart1': const CommsDeviceConfig()},
      );
      expect(changed.commsDevices['uart0']!.attached, isTrue);
      expect(changed.commsDevices['uart1']!.attached, isFalse);
    });
  });

  group('MMIO regions survive the project file', () {
    // Discovery computes these and used to throw them away, which is why the
    // prompt could not say which registers a function drives.
    test('a region round-trips with its accesses intact', () {
      const region = MmioRegion(
        base: 0x40004000,
        accesses: [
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

      final now = DateTime.parse('2026-12-19T00:00:00Z');
      final before = Emulator.create(
        name: 'RegionCheck',
      ).copyWith(createdAt: now, modifiedAt: now, mmioRegions: const [region]);
      final after = Emulator.fromJson(
        jsonDecode(jsonEncode(before.toJson())) as Map<String, dynamic>,
      );

      final read = after.mmioRegions.single;
      expect(read.base, 0x40004000);
      expect(read.symbols, {'uart_rx_getc', 'uart_putc'});
      expect(read.polledBits, {
        0x4: {1},
      });
      expect(read.accesses.firstWhere((a) => a.isWrite).writtenValue, 0x41);
    });

    test('a project with no regions writes no key', () {
      final now = DateTime.parse('2026-12-19T00:00:00Z');
      final json = Emulator.create(
        name: 'Bare',
      ).copyWith(createdAt: now, modifiedAt: now).toJson();
      expect(json.containsKey('mmio_regions'), isFalse);
    });

    test('an unreadable access degrades rather than failing the load', () {
      final region = MmioRegion.fromJson({
        'base': 0x40004000,
        'accesses': [
          {'address': 0x40004000, 'symbol': 'x', 'is_write': false},
          <String, dynamic>{},
        ],
      });
      expect(region.accesses.length, 2);
      expect(region.accesses.last.symbol, '');
    });
  });

  group('.emu serialization', () {
    test('assignments survive a whole-project round trip', () {
      final now = DateTime.parse('2026-12-19T00:00:00Z');
      final before = Emulator.create(name: 'DirectionCheck').copyWith(
        createdAt: now,
        modifiedAt: now,
        commsAssignments: const {
          'uart_putc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.transmit,
            provenance: CommsProvenance.llm,
          ),
          'uart_rx_getc': CommsAssignment(
            protocol: CommsClass.uart,
            direction: CommsDirection.receive,
            emptyContract: 'returns -1 when no character is waiting',
            provenance: CommsProvenance.llm,
          ),
          'uart_init': CommsAssignment(protocol: CommsClass.uart),
        },
      );

      final after = Emulator.fromJson(
        jsonDecode(jsonEncode(before.toJson())) as Map<String, dynamic>,
      );

      expect(after.commsAssignments, before.commsAssignments);
      expect(
        after.commsAssignments['uart_rx_getc']!.emptyContract,
        'returns -1 when no character is waiting',
      );
      expect(after.commsAssignments['uart_init']!.direction, isNull);
    });
  });
}
