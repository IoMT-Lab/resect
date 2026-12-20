import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:test/test.dart';

/// Replaces comms_hooks_test.dart. The policy it guarded survives — which
/// symbols/protocols a session acts on — but the action is attaching a host
/// device to a modeled peripheral's endpoint, not installing a forwarding
/// hook, so the assertions are re-expressed over that.
Emulator _project({
  Map<String, CommsAssignment> assignments = const {},
  List<PeripheralInstance> peripherals = const [],
}) =>
    Emulator.create(
      name: 't',
      elfFilePath: '/dev/null',
      baseImagePath: '/dev/null',
    ).copyWith(
      commsAssignments: assignments,
      platform: PlatformSpec(peripherals: peripherals),
    );

PeripheralInstance _uartOn(int port) => PeripheralInstance(
  name: 'uart0',
  type: 'UART.CMSDK_APB_UART',
  attachment: const PeripheralAttachment(addresses: [0x40004000]),
  endpoint: SocketBridgeEndpoint(port: port, bridgeName: 'uart0_term'),
);

void main() {
  group('protocolOfType', () {
    test('reads the protocol off the Renode namespace', () {
      expect(protocolOfType('UART.CMSDK_APB_UART'), CommsClass.uart);
      expect(protocolOfType('I2C.DA16200_I2C'), CommsClass.i2c);
      expect(protocolOfType('SPI.DA16200_SPI'), CommsClass.spi);
    });

    test('a peripheral that is not a bus Resect models has no protocol', () {
      expect(protocolOfType('Memory.MappedMemory'), isNull);
      expect(protocolOfType('RegisterShim'), isNull);
    });
  });

  group('device config', () {
    test('a bus still has one default port, used when an endpoint is made', () {
      // The port is not stored per protocol any more, but a newly created
      // endpoint still has to start somewhere.
      expect(defaultPort(CommsClass.i2c), 1234);
      expect(defaultPort(CommsClass.spi), 1235);
      expect(defaultPort(CommsClass.uart), 1236);
    });

    test('nothing is attached by default', () {
      expect(
        defaultDeviceConfig.attached,
        isFalse,
        reason: 'attaching a host device must be asked for',
      );
      expect(defaultDeviceConfig.handler, CommsDeviceHandlerKind.silent);
    });

    test('configs survive a round trip through JSON, keyed by peripheral', () {
      const configs = {
        'uart0': CommsDeviceConfig(
          handler: CommsDeviceHandlerKind.echo,
          attached: true,
        ),
      };
      expect(commsDevicesFromJson(commsDevicesToJson(configs)), configs);
    });

    test('a scripted reply table survives a round trip through JSON', () {
      const configs = {
        'uart0': CommsDeviceConfig(
          handler: CommsDeviceHandlerKind.scripted,
          attached: true,
          replies: {'PING': 'PONG', 'AT': 'OK'},
        ),
      };
      expect(commsDevicesFromJson(commsDevicesToJson(configs)), configs);
    });

    test('config equality is structural over the reply table', () {
      // Riverpod suppresses a rebuild when the new state equals the old, so an
      // identity comparison here would make an unchanged table look edited
      // after every reload.
      const a = CommsDeviceConfig(replies: {'X': 'Y'});
      const b = CommsDeviceConfig(replies: {'X': 'Y'});
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(const CommsDeviceConfig(replies: {'X': 'Z'})));
    });

    test('an unknown handler reads back as silent rather than throwing', () {
      final c = CommsDeviceConfig.fromJson(const {
        'handler': 'telepathy',
        'attached': true,
      });
      expect(c.handler, CommsDeviceHandlerKind.silent);
      expect(c.attached, isTrue);
    });

    test('a legacy port key is read and discarded', () {
      // Pre-rekey projects carry one; the peripheral's endpoint holds the
      // port now, so a second copy here would be the bug this removed.
      final c = CommsDeviceConfig.fromJson(const {
        'port': 9999,
        'handler': 'echo',
        'attached': true,
      });
      expect(c.handler, CommsDeviceHandlerKind.echo);
      expect(c.toJson().containsKey('port'), isFalse);
    });
  });

  group('migrating a pre-rekey project', () {
    test('each peripheral inherits the config its bus carried', () {
      final out = migrateProtocolConfigs(
        legacy: const {
          'uart': {'port': 1236, 'handler': 'echo', 'attached': true},
          'i2c': {'port': 1234, 'handler': 'silent', 'attached': false},
        },
        peripherals: const [
          (name: 'uart0', protocol: CommsClass.uart),
          (name: 'uart1', protocol: CommsClass.uart),
          (name: 'i2c0', protocol: CommsClass.i2c),
        ],
      );

      expect(out['uart0']!.handler, CommsDeviceHandlerKind.echo);
      expect(out['uart0']!.attached, isTrue);
      expect(
        out['uart1']!.handler,
        CommsDeviceHandlerKind.echo,
        reason: 'the old shape could not say anything else about uart1',
      );
      expect(out['i2c0']!.attached, isFalse);
    });

    test('a bus with no peripheral has nothing to carry its config onto', () {
      final out = migrateProtocolConfigs(
        legacy: const {
          'spi': {'port': 1235, 'handler': 'echo', 'attached': true},
        },
        peripherals: const [(name: 'uart0', protocol: CommsClass.uart)],
      );
      expect(out, isEmpty);
    });

    test('a peripheral on no bus Resect models is skipped', () {
      final out = migrateProtocolConfigs(
        legacy: const {
          'uart': {'port': 1236, 'handler': 'echo', 'attached': true},
        },
        peripherals: const [(name: 'ram', protocol: null)],
      );
      expect(out, isEmpty);
    });
  });

  group('startCommsSession', () {
    late ServerSocket server;
    late CommsLinkService links;

    setUp(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      links = CommsLinkService();
    });

    tearDown(() async {
      await links.dispose();
      await server.close();
    });

    test(
      'attaches to a peripheral whose protocol is configured attached',
      () async {
        final result = await startCommsSession(
          emulator: _project(peripherals: [_uartOn(server.port)]),
          configs: {'uart0': const CommsDeviceConfig(attached: true)},
          links: links,
          log: (_) {},
        );
        expect(result.attached, {'uart0'});
        expect(links.isAttached('uart0'), isTrue);
        expect(result.status[CommsClass.uart]!.attached, isTrue);
      },
    );

    test('a protocol that is not attached is left alone', () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {'uart0': const CommsDeviceConfig()},
        links: links,
        log: (_) {},
      );
      expect(result.attached, isEmpty);
      expect(links.isAttached('uart0'), isFalse);
    });

    test('a peripheral with no endpoint is skipped', () async {
      final result = await startCommsSession(
        emulator: _project(
          peripherals: const [
            PeripheralInstance(
              name: 'uart0',
              type: 'UART.CMSDK_APB_UART',
              attachment: PeripheralAttachment(addresses: [0x40004000]),
            ),
          ],
        ),
        configs: {'uart0': const CommsDeviceConfig(attached: true)},
        links: links,
        log: (_) {},
      );
      expect(result.attached, isEmpty);
    });

    test(
      'an unreachable endpoint is reported, not thrown',
      () async {
        final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = free.port;
        await free.close();
        final logged = <String>[];
        final result = await startCommsSession(
          emulator: _project(peripherals: [_uartOn(deadPort)]),
          configs: const {'uart0': CommsDeviceConfig(attached: true)},
          links: links,
          log: logged.add,
          // Fail fast; the point is the failure path, not the retry budget.
        );
        expect(result.attached, isEmpty);
        expect(logged.join(), contains('unreachable'));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('handlerFor overrides the built-in device', () async {
      final seen = Completer<Uint8List>();
      await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {'uart0': const CommsDeviceConfig(attached: true)},
        links: links,
        handlerFor: (_) => _CapturingHandler(seen),
        log: (_) {},
      );
      final conn = await server.first;
      conn.add([0x48, 0x49]); // "HI"
      await conn.flush();
      expect(await seen.future.timeout(const Duration(seconds: 5)), [
        0x48,
        0x49,
      ]);
      await conn.close();
    });

    test('stopCommsSession detaches exactly what was attached', () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {'uart0': const CommsDeviceConfig(attached: true)},
        links: links,
        log: (_) {},
      );
      await stopCommsSession(links, result.attached);
      expect(links.isAttached('uart0'), isFalse);
    });
  });

  group('device handlers', () {
    test('silent says nothing', () async {
      expect(
        await const SilentDeviceHandler().onBytes(
          Uint8List.fromList([1, 2, 3]),
        ),
        isEmpty,
      );
    });

    test('echo returns what it got', () async {
      expect(
        await const EchoDeviceHandler().onBytes(Uint8List.fromList([1, 2, 3])),
        [1, 2, 3],
      );
    });

    test('scripted answers whole lines and holds partial ones', () async {
      final h = ScriptedDeviceHandler({'PING': 'PONG'}, lineEnding: '\n');
      expect(
        await h.onBytes(Uint8List.fromList('PI'.codeUnits)),
        isEmpty,
        reason: 'no newline yet, so no line to answer',
      );
      final reply = await h.onBytes(Uint8List.fromList('NG\r\n'.codeUnits));
      expect(String.fromCharCodes(reply), 'PONG\n');
    });

    test('scripted ignores lines it has no answer for', () async {
      final h = ScriptedDeviceHandler({'PING': 'PONG'});
      expect(await h.onBytes(Uint8List.fromList('NOPE\n'.codeUnits)), isEmpty);
    });

    test(
      'deviceHandlerFor builds a scripted device that actually answers',
      () async {
        // The whole point of the fix: `scripted` used to be built with an empty
        // table, so it answered nothing and was indistinguishable from silent
        // while the UI claimed a scripted device was attached.
        final h = deviceHandlerFor(
          const CommsDeviceConfig(
            handler: CommsDeviceHandlerKind.scripted,
            replies: {'PING': 'PONG'},
          ),
        );
        final reply = await h.onBytes(Uint8List.fromList('PING\n'.codeUnits));
        expect(String.fromCharCodes(reply), 'PONG\r\n');
      },
    );

    test('deviceHandlerFor returns a fresh instance per call', () {
      // ScriptedDeviceHandler buffers partial lines, so two links sharing one
      // would interleave each other's half-sent commands.
      const config = CommsDeviceConfig(
        handler: CommsDeviceHandlerKind.scripted,
        replies: {'PING': 'PONG'},
      );
      expect(
        identical(deviceHandlerFor(config), deviceHandlerFor(config)),
        isFalse,
      );
    });

    test('deviceHandlerFor still honours silent and echo', () async {
      expect(
        await deviceHandlerFor(
          const CommsDeviceConfig(),
        ).onBytes(Uint8List.fromList([1, 2])),
        isEmpty,
      );
      expect(
        await deviceHandlerFor(
          const CommsDeviceConfig(handler: CommsDeviceHandlerKind.echo),
        ).onBytes(Uint8List.fromList([1, 2])),
        [1, 2],
      );
    });
  });
}

class _CapturingHandler implements DeviceHandler {
  _CapturingHandler(this.seen);
  final Completer<Uint8List> seen;

  @override
  Future<List<int>> onBytes(Uint8List fromFirmware) async {
    if (!seen.isCompleted) seen.complete(fromFirmware);
    return const [];
  }
}
