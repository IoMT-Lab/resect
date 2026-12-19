import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/endpoint_commands.dart';
import 'package:test/test.dart';

const _uart0 = PeripheralInstance(
  name: 'uart0',
  type: 'UART.DA16200_UART',
  attachment: PeripheralAttachment(addresses: [0x40012000]),
  endpoint: SocketBridgeEndpoint(port: 12345, bridgeName: 'term'),
);

const _pushSample = MonitorMethodEndpoint(
  method: 'PushSample',
  args: [
    MonitorMethodArg(name: 'x', type: MonitorArgType.integer),
    MonitorMethodArg(name: 'y', type: MonitorArgType.integer),
    MonitorMethodArg(name: 'z', type: MonitorArgType.integer),
  ],
);

void main() {
  group('socket bridge setup', () {
    test('emits the exact pair da16200.resc uses', () {
      expect(
        deriveEndpointCommands(const PlatformSpec(peripherals: [_uart0])),
        [
          'emulation CreateServerSocketTerminal 12345 "term" false false',
          'connector Connect sysbus.uart0 term',
        ],
      );
    });

    test('a null-registration peripheral still connects via sysbus.<name>', () {
      // Generic_UART has no address, but must be declared "@ sysbus" so the
      // connector can resolve it — verified against Renode d1bb7ded.
      expect(
        deriveEndpointCommands(const PlatformSpec(peripherals: [
          PeripheralInstance(
            name: 'hostUart',
            type: 'UART.Generic_UART',
            attachment: PeripheralAttachment(),
            endpoint: SocketBridgeEndpoint(port: 13371, bridgeName: 'termB'),
          ),
        ])),
        [
          'emulation CreateServerSocketTerminal 13371 "termB" false false',
          'connector Connect sysbus.hostUart termB',
        ],
      );
    });

    test('flushOnConnect true is emitted explicitly when asked for', () {
      // Despite the name, true DISCARDS output buffered before the client
      // attached. Default is false so early boot output survives.
      expect(
        deriveEndpointCommands(const PlatformSpec(peripherals: [
          PeripheralInstance(
            name: 'uart0',
            type: 'UART.DA16200_UART',
            attachment: PeripheralAttachment(),
            endpoint: SocketBridgeEndpoint(
                port: 12345, bridgeName: 'term', flushOnConnect: true),
          ),
        ])).first,
        'emulation CreateServerSocketTerminal 12345 "term" false true',
      );
    });

    test('peripherals without a socket bridge contribute nothing', () {
      expect(
        deriveEndpointCommands(const PlatformSpec(peripherals: [
          PeripheralInstance(
            name: 'i2c',
            type: 'DA16200_I2C',
            attachment: PeripheralAttachment(addresses: [0x40015000]),
            endpoint: _pushSample,
          ),
          PeripheralInstance(
            name: 'spi',
            type: 'DA16200_SPI',
            attachment: PeripheralAttachment(addresses: [0x500B1000]),
          ),
        ])),
        isEmpty,
      );
    });

    test('order follows declaration order', () {
      final cmds = deriveEndpointCommands(const PlatformSpec(peripherals: [
        PeripheralInstance(
          name: 'b',
          type: 'T',
          attachment: PeripheralAttachment(),
          endpoint: SocketBridgeEndpoint(port: 2, bridgeName: 'tb'),
        ),
        _uart0,
      ]));
      expect(cmds.first, contains(' 2 "tb"'));
      expect(cmds.last, 'connector Connect sysbus.uart0 term');
    });
  });

  group('socket bridge refusals', () {
    PlatformSpec one(PeripheralInstance p) => PlatformSpec(peripherals: [p]);

    test('no bus attachment — the connector could not resolve it', () {
      expect(
        () => deriveEndpointCommands(one(const PeripheralInstance(
          name: 'hostUart',
          type: 'UART.Generic_UART',
          endpoint: SocketBridgeEndpoint(port: 1, bridgeName: 't'),
        ))),
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
            contains('no bus attachment'))),
      );
    });

    test('two peripherals on one port', () {
      expect(
        () => deriveEndpointCommands(const PlatformSpec(peripherals: [
          _uart0,
          PeripheralInstance(
            name: 'uart1',
            type: 'UART.DA16200_UART',
            attachment: PeripheralAttachment(),
            endpoint: SocketBridgeEndpoint(port: 12345, bridgeName: 'other'),
          ),
        ])),
        throwsA(isA<ArgumentError>()
            .having((e) => e.message, 'message', contains('both bind port'))),
      );
    });

    test('two peripherals sharing a bridge name', () {
      expect(
        () => deriveEndpointCommands(const PlatformSpec(peripherals: [
          _uart0,
          PeripheralInstance(
            name: 'uart1',
            type: 'UART.DA16200_UART',
            attachment: PeripheralAttachment(),
            endpoint: SocketBridgeEndpoint(port: 9999, bridgeName: 'term'),
          ),
        ])),
        throwsA(isA<ArgumentError>().having(
            (e) => e.message, 'message', contains('both use bridge name'))),
      );
    });

    test('port out of range', () {
      expect(
        () => deriveEndpointCommands(one(const PeripheralInstance(
          name: 'u',
          type: 'T',
          attachment: PeripheralAttachment(),
          endpoint: SocketBridgeEndpoint(port: 70000, bridgeName: 't'),
        ))),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('empty bridge name', () {
      expect(
        () => deriveEndpointCommands(one(const PeripheralInstance(
          name: 'u',
          type: 'T',
          attachment: PeripheralAttachment(),
          endpoint: SocketBridgeEndpoint(port: 1, bridgeName: '  '),
        ))),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('monitor method invocation', () {
    test('renders the PushSample line from da16200/i2c.cs doc', () {
      expect(
        monitorMethodCommand(
            instance: 'i2c', endpoint: _pushSample, args: [100, -50, 1000]),
        'i2c PushSample 100 -50 1000',
      );
    });

    test('a method with no arguments', () {
      expect(
        monitorMethodCommand(
          instance: 'wdog',
          endpoint: const MonitorMethodEndpoint(method: 'Reset'),
          args: const [],
        ),
        'wdog Reset',
      );
    });

    test('strings are quoted, bools capitalized', () {
      expect(
        monitorMethodCommand(
          instance: 'dev',
          endpoint: const MonitorMethodEndpoint(method: 'Configure', args: [
            MonitorMethodArg(name: 'label', type: MonitorArgType.string),
            MonitorMethodArg(name: 'on', type: MonitorArgType.boolean),
          ]),
          args: const ['hello world', true],
        ),
        'dev Configure "hello world" True',
      );
    });

    test('arity mismatch is refused', () {
      expect(
        () => monitorMethodCommand(
            instance: 'i2c', endpoint: _pushSample, args: [1, 2]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.message, 'message', contains('expects 3'))),
      );
    });

    test('type mismatch is refused', () {
      expect(
        () => monitorMethodCommand(
            instance: 'i2c', endpoint: _pushSample, args: ['x', 2, 3]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.message, 'message', contains('expects an int'))),
      );
    });

    test('a quote in a string argument is refused, not silently mangled', () {
      expect(
        () => monitorMethodCommand(
          instance: 'dev',
          endpoint: const MonitorMethodEndpoint(method: 'M', args: [
            MonitorMethodArg(name: 's', type: MonitorArgType.string),
          ]),
          args: const ['he said "hi"'],
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('isEndpointCommand', () {
    test('recognises the commands this file generates', () {
      expect(isEndpointCommand(createServerSocketTerminal(1236, 'uart0_term')),
          isTrue);
      expect(isEndpointCommand(connectorConnect('sysbus.uart0', 'uart0_term')),
          isTrue);
    });

    test('every derived command is recognised', () {
      // The predicate decides whether a failure is survivable. A command this
      // file emits but the predicate does not know about would take a whole
      // run down for an unreachable socket.
      const platform = PlatformSpec(peripherals: [
        PeripheralInstance(
          name: 'uart0',
          type: 'UART.CMSDK_APB_UART',
          attachment: PeripheralAttachment(addresses: [0x40004000]),
          endpoint: SocketBridgeEndpoint(port: 1236, bridgeName: 'uart0_term'),
        ),
      ]);
      final commands = deriveEndpointCommands(platform);
      expect(commands, isNotEmpty);
      expect(commands.every(isEndpointCommand), isTrue);
    });

    test('does not claim a project\'s own init commands', () {
      // Those are the user's, and a failure in one is a real failure.
      expect(isEndpointCommand('sysbus LoadELF @/tmp/fw.elf'), isFalse);
      expect(isEndpointCommand('cpu PC 0x8000'), isFalse);
      expect(isEndpointCommand('emulation CreateUartPtyTerminal "t" "/tmp/p"'),
          isFalse);
      expect(isEndpointCommand(''), isFalse);
    });
  });
}
