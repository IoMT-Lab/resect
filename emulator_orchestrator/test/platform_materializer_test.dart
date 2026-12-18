import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:test/test.dart';

const _base = 'cpu: CPU.CortexM @ sysbus\n'
    '    cpuType: "cortex-m4"\n';

const _uart0 = PeripheralInstance(
  name: 'uart0',
  type: 'UART.DA16200_UART',
  attachment: PeripheralAttachment(addresses: [0x40012000]),
  connections: {'IRQ': 'nvic@0'},
  endpoint: SocketBridgeEndpoint(port: 12345, bridgeName: 'term'),
);

Emulator _emu(PlatformSpec platform) {
  final now = DateTime.fromMillisecondsSinceEpoch(0);
  return Emulator(
    id: 'test',
    name: 'test',
    createdAt: now,
    modifiedAt: now,
    emulationConfig: EmulationConfig.defaults(),
    uiState: UiState.defaults(),
    platform: platform,
  );
}

String _sha(String s) => sha256.convert(utf8.encode(s)).toString();

void main() {
  group('a project with no platform', () {
    test('boots its base unchanged and wires nothing', () {
      final m = materializePlatform(
          emulator: _emu(const PlatformSpec()), baseReplText: _base);
      expect(m.replText, _base);
      expect(m.endpointCommands, isEmpty);
      expect(m.hasDrift, isFalse);
    });
  });

  group('a project with a platform', () {
    test('boots the stored text and emits its endpoint commands', () {
      final emu = storeRenderedPlatform(
        emulator: _emu(const PlatformSpec(peripherals: [_uart0])),
        baseReplText: _base,
      );
      final m = materializePlatform(emulator: emu, baseReplText: _base);

      expect(m.replText, emu.platform.renderedRepl);
      expect(m.replText, contains('uart0: UART.DA16200_UART @ sysbus 0x40012000'));
      expect(m.endpointCommands, [
        'emulation CreateServerSocketTerminal 12345 "term" false false',
        'connector Connect sysbus.uart0 term',
      ]);
      expect(m.hasDrift, isFalse);
    });

    test('storeRenderedPlatform records the base it rendered from', () {
      final emu = storeRenderedPlatform(
        emulator: _emu(const PlatformSpec(peripherals: [_uart0])),
        baseReplText: _base,
      );
      expect(emu.platform.sourceReplSha256, _sha(_base));
    });
  });

  group('drift', () {
    test('an edited base is reported, and the project still boots its own', () {
      final emu = storeRenderedPlatform(
        emulator: _emu(const PlatformSpec(peripherals: [_uart0])),
        baseReplText: _base,
      );
      final storedText = emu.platform.renderedRepl;

      // Someone edits the shared original — e.g. another project adds a region.
      const edited = '$_base'
          'extra: Memory.MappedMemory @ sysbus 0x90000000\n'
          '    size: 0x100\n';

      final m = materializePlatform(emulator: emu, baseReplText: edited);

      expect(m.replText, storedText,
          reason: 'the project must boot what it booted last time');
      expect(m.replText, isNot(contains('0x90000000')));
      expect(m.drift.single.kind, PlatformDriftKind.baseReplChanged);
      expect(m.drift.single.detail, contains('has changed'));
    });

    test('a stored render that no longer matches is reported', () {
      final emu = storeRenderedPlatform(
        emulator: _emu(const PlatformSpec(peripherals: [_uart0])),
        baseReplText: _base,
      );
      // Simulate a renderer change by corrupting the stored text while keeping
      // the base hash intact.
      final stale = emu.copyWith(
        platform: emu.platform.copyWith(
            renderedRepl: '${emu.platform.renderedRepl}// stale\n'),
      );

      final m = materializePlatform(emulator: stale, baseReplText: _base);
      expect(m.drift.single.kind, PlatformDriftKind.renderMismatch);
      expect(m.replText, endsWith('// stale\n'),
          reason: 'stored output is still what boots');
    });

    test('no stored render yet — a fresh render boots, no drift', () {
      final emu = _emu(const PlatformSpec(peripherals: [_uart0]));
      final m = materializePlatform(emulator: emu, baseReplText: _base);
      expect(m.replText, contains('uart0: UART.DA16200_UART'));
      expect(m.hasDrift, isFalse);
    });

    test('an unseeded project does not claim the base changed', () {
      // sourceReplSha256 null = we never recorded what seeded it.
      final emu = _emu(const PlatformSpec(
        peripherals: [_uart0],
        renderedRepl: 'anything\n',
      ));
      final m = materializePlatform(emulator: emu, baseReplText: _base);
      expect(m.drift.where((d) => d.kind == PlatformDriftKind.baseReplChanged),
          isEmpty);
    });
  });

  group('refusals propagate', () {
    test('a socket bridge without an attachment fails loudly', () {
      final emu = _emu(const PlatformSpec(peripherals: [
        PeripheralInstance(
          name: 'hostUart',
          type: 'UART.Generic_UART',
          endpoint: SocketBridgeEndpoint(port: 1, bridgeName: 't'),
        ),
      ]));
      expect(() => materializePlatform(emulator: emu, baseReplText: _base),
          throwsA(isA<ArgumentError>()));
    });
  });
}
