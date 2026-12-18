import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';
import 'package:test/test.dart';

const _base = 'cpu: CPU.CortexM @ sysbus\n'
    '    cpuType: "cortex-m4"\n'
    'nvic: IRQControllers.NVIC @ sysbus 0xE000E000\n'
    '    IRQ -> cpu@0\n';

void main() {
  group('renderRepl golden output', () {
    test('a DA16200-shaped platform renders byte for byte', () {
      const platform = PlatformSpec(peripherals: [
        PeripheralInstance(
          name: 'uart0',
          type: 'UART.DA16200_UART',
          attachment: PeripheralAttachment(addresses: [0x40012000]),
          connections: {'IRQ': 'nvic@0'},
          // An endpoint must NOT appear in the .repl — it is a Monitor command.
          endpoint: SocketBridgeEndpoint(port: 12345, bridgeName: 'term'),
        ),
        PeripheralInstance(
          name: 'syscon',
          type: 'RegisterShim',
          attachment: PeripheralAttachment(addresses: [0x50000000]),
          params: {
            'size': '0x2000',
            'presets': '"0x1000=0x2118;0x1004=0x10000"',
          },
          origin: PeripheralOrigin.generated,
        ),
        PeripheralInstance(
          name: 'eth0',
          type: 'Network.Generic_Ethernet',
          attachment: PeripheralAttachment(),
          connections: {'IRQ': 'nvic@16'},
        ),
        PeripheralInstance(
          name: 'internal_sram',
          type: 'Memory.MappedMemory',
          attachment: PeripheralAttachment(
              addresses: [0x00080000, 0x20000000, 0x02000000]),
          params: {'size': '0x80000'},
        ),
        PeripheralInstance(name: 'hostUart', type: 'UART.Generic_UART'),
      ]);

      expect(
        renderRepl(baseRepl: _base, platform: platform),
        '$_base'
        '\n'
        '// ====================================================================\n'
        '// Added by Resect. Edit the project, not this file —\n'
        '// it is regenerated from the project every time it loads.\n'
        '// ====================================================================\n'
        '\n'
        'uart0: UART.DA16200_UART @ sysbus 0x40012000\n'
        '    IRQ -> nvic@0\n'
        '\n'
        'syscon: RegisterShim @ sysbus 0x50000000\n'
        '    size: 0x2000\n'
        '    presets: "0x1000=0x2118;0x1004=0x10000"\n'
        '\n'
        'eth0: Network.Generic_Ethernet @ sysbus\n'
        '    IRQ -> nvic@16\n'
        '\n'
        'internal_sram: Memory.MappedMemory @ {\n'
        '        sysbus 0x80000;\n'
        '        sysbus 0x20000000;\n'
        '        sysbus 0x2000000\n'
        '    }\n'
        '    size: 0x80000\n'
        '\n'
        'hostUart: UART.Generic_UART\n',
      );
    });

    test('rendering is deterministic — same input, identical bytes', () {
      const platform = PlatformSpec(peripherals: [
        PeripheralInstance(
          name: 'a',
          type: 'T',
          attachment: PeripheralAttachment(addresses: [0x1000]),
          params: {'x': '1', 'y': '2'},
          connections: {'IRQ': 'nvic@1', 'Other': 'nvic@2'},
        ),
      ]);
      expect(renderRepl(baseRepl: _base, platform: platform),
          renderRepl(baseRepl: _base, platform: platform));
    });
  });

  group('the base text is never reinterpreted', () {
    test('an empty platform returns the base unchanged', () {
      expect(renderRepl(baseRepl: _base, platform: const PlatformSpec()),
          _base);
    });

    test('registration forms the renderer cannot emit still survive', () {
      // These are real lines from bundled platforms. The renderer has no way
      // to *write* a size-range or a BusMultiRegistration, but it must never
      // damage one, because the base text is copied rather than parsed.
      const exotic = 'portGPIO: Miscellaneous.CombinedInput\n'
          'timerIRQ: Miscellaneous.CombinedInput @ none\n'
          'biosMemory: Memory.MappedMemory @ {\n'
          '        sysbus <0xFF0000, +0x10000>\n'
          '    }\n'
          'gic: IRQControllers.ARM_GenericInterruptController @ {\n'
          '        sysbus new Bus.BusMultiRegistration '
          '{ address: 0x8000000; size: 0x010000; region: "distributor" }\n'
          '    }\n';
      final out = renderRepl(
        baseRepl: exotic,
        platform: const PlatformSpec(peripherals: [
          PeripheralInstance(
            name: 'added',
            type: 'RegisterShim',
            attachment: PeripheralAttachment(addresses: [0x40000000]),
          ),
        ]),
      );
      expect(out, startsWith(exotic));
      expect(out, contains('sysbus <0xFF0000, +0x10000>'));
      expect(out, contains('region: "distributor"'));
      expect(out, contains('added: RegisterShim @ sysbus 0x40000000'));
    });

    test('a base without a trailing newline gets exactly one', () {
      final out = renderRepl(
          baseRepl: 'cpu: CPU.CortexM @ sysbus',
          platform: const PlatformSpec());
      expect(out, 'cpu: CPU.CortexM @ sysbus\n');
    });
  });

  group('refuses to emit a broken .repl', () {
    test('duplicate instance names', () {
      expect(
        () => renderRepl(
          baseRepl: _base,
          platform: const PlatformSpec(peripherals: [
            PeripheralInstance(name: 'uart0', type: 'A'),
            PeripheralInstance(name: 'uart0', type: 'B'),
          ]),
        ),
        throwsA(isA<ArgumentError>().having(
            (e) => e.message, 'message', contains('Duplicate'))),
      );
    });

    test('empty name', () {
      expect(
        () => renderRepl(
          baseRepl: _base,
          platform: const PlatformSpec(
              peripherals: [PeripheralInstance(name: '  ', type: 'T')]),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('empty type', () {
      expect(
        () => renderRepl(
          baseRepl: _base,
          platform: const PlatformSpec(
              peripherals: [PeripheralInstance(name: 'x', type: '')]),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('name collisions with the base .repl', () {
    test('a peripheral named like an existing declaration is refused', () {
      // Renode answers E02 and refuses the whole platform, so emitting it
      // would produce a project that cannot boot. Discovery hits this
      // directly: it names devices after the firmware's own symbols, and
      // uart_init/uart_putc give `uart`.
      const base = 'cpu: CPU.CortexM @ sysbus\n'
          '    cpuType: "cortex-m3"\n'
          '\n'
          'uart: UART.Generic_UART @ sysbus\n';
      final spec = PlatformSpec(peripherals: [
        const PeripheralInstance(
          name: 'uart',
          type: 'UART.CMSDK_APB_UART',
          attachment: PeripheralAttachment(addresses: [0x40004000]),
        ),
      ]);
      expect(
        () => renderRepl(baseRepl: base, platform: spec),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('indented property lines are not mistaken for declarations', () {
      const base = 'cpu: CPU.CortexM @ sysbus\n'
          '    cpuType: "cortex-m3"\n'
          '// uart: a commented-out declaration\n';
      expect(baseReplNames(base), {'cpu'});
    });
  });
}
