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
            name: 't', elfFilePath: '/dev/null', baseImagePath: '/dev/null')
        .copyWith(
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

  group('config defaults', () {
    test('one definition, not three', () {
      // defaultCommsConfigs said virtualized:true, the UI provider said
      // false, and the constructor defaulted every protocol to port 1234.
      final d = defaultsFor({CommsClass.i2c, CommsClass.spi, CommsClass.uart});
      expect(d[CommsClass.i2c]!.port, 1234);
      expect(d[CommsClass.spi]!.port, 1235);
      expect(d[CommsClass.uart]!.port, 1236);
      expect(d.values.every((c) => !c.attached), isTrue,
          reason: 'attaching a host device must be asked for');
    });

    test('unclassified never gets a config', () {
      expect(defaultsFor(CommsClass.values.toSet()),
          isNot(contains(CommsClass.unclassified)));
    });

    test('overrides resolve per protocol, not wholesale', () {
      // Switching UART on used to make the whole tab's configs win, which
      // silently replaced the I2C port too.
      final resolved = resolveCommsConfigs(
        classes: {CommsClass.i2c, CommsClass.uart},
        overrides: const {
          CommsClass.uart: CommsProtocolConfig(port: 9999, attached: true),
        },
      );
      expect(resolved[CommsClass.uart]!.port, 9999);
      expect(resolved[CommsClass.uart]!.attached, isTrue);
      expect(resolved[CommsClass.i2c]!.port, 1234);
      expect(resolved[CommsClass.i2c]!.attached, isFalse);
    });

    test('configs survive a round trip through JSON', () {
      const configs = {
        CommsClass.uart:
            CommsProtocolConfig(port: 12345, handler: CommsDeviceHandlerKind.echo, attached: true),
      };
      expect(commsConfigsFromJson(commsConfigsToJson(configs)), configs);
    });

    test('a scripted reply table survives a round trip through JSON', () {
      const configs = {
        CommsClass.uart: CommsProtocolConfig(
          port: 12345,
          handler: CommsDeviceHandlerKind.scripted,
          attached: true,
          replies: {'PING': 'PONG', 'AT': 'OK'},
        ),
      };
      expect(commsConfigsFromJson(commsConfigsToJson(configs)), configs);
    });

    test('config equality is structural over the reply table', () {
      // Riverpod suppresses a rebuild when the new state equals the old, so an
      // identity comparison here would make an unchanged table look edited
      // after every reload.
      const a = CommsProtocolConfig(port: 1, replies: {'X': 'Y'});
      const b = CommsProtocolConfig(port: 1, replies: {'X': 'Y'});
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(const CommsProtocolConfig(port: 1, replies: {'X': 'Z'})));
    });

    test('an unknown handler reads back as silent rather than throwing', () {
      final c = CommsProtocolConfig.fromJson(
          const {'port': 7, 'handler': 'telepathy', 'attached': true});
      expect(c.handler, CommsDeviceHandlerKind.silent);
      expect(c.port, 7);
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

    test('attaches to a peripheral whose protocol is configured attached',
        () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {
          CommsClass.uart:
              CommsProtocolConfig(port: server.port, attached: true),
        },
        links: links,
        log: (_) {},
      );
      expect(result.attached, {'uart0'});
      expect(links.isAttached('uart0'), isTrue);
      expect(result.status[CommsClass.uart]!.attached, isTrue);
    });

    test('a protocol that is not attached is left alone', () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {CommsClass.uart: CommsProtocolConfig(port: server.port)},
        links: links,
        log: (_) {},
      );
      expect(result.attached, isEmpty);
      expect(links.isAttached('uart0'), isFalse);
    });

    test('a peripheral with no endpoint is skipped', () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: const [
          PeripheralInstance(
            name: 'uart0',
            type: 'UART.CMSDK_APB_UART',
            attachment: PeripheralAttachment(addresses: [0x40004000]),
          ),
        ]),
        configs: {
          CommsClass.uart:
              CommsProtocolConfig(port: server.port, attached: true),
        },
        links: links,
        log: (_) {},
      );
      expect(result.attached, isEmpty);
    });

    test('an unreachable endpoint is reported, not thrown', () async {
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = free.port;
      await free.close();
      final logged = <String>[];
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(deadPort)]),
        configs: {
          CommsClass.uart: CommsProtocolConfig(port: deadPort, attached: true),
        },
        links: links,
        log: logged.add,
        // Fail fast; the point is the failure path, not the retry budget.
      );
      expect(result.attached, isEmpty);
      expect(logged.join(), contains('unreachable'));
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('handlerFor overrides the built-in device', () async {
      final seen = Completer<Uint8List>();
      await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {
          CommsClass.uart:
              CommsProtocolConfig(port: server.port, attached: true),
        },
        links: links,
        handlerFor: (_) => _CapturingHandler(seen),
        log: (_) {},
      );
      final conn = await server.first;
      conn.add([0x48, 0x49]); // "HI"
      await conn.flush();
      expect(await seen.future.timeout(const Duration(seconds: 5)), [0x48, 0x49]);
      await conn.close();
    });

    test('stopCommsSession detaches exactly what was attached', () async {
      final result = await startCommsSession(
        emulator: _project(peripherals: [_uartOn(server.port)]),
        configs: {
          CommsClass.uart:
              CommsProtocolConfig(port: server.port, attached: true),
        },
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
          await const SilentDeviceHandler()
              .onBytes(Uint8List.fromList([1, 2, 3])),
          isEmpty);
    });

    test('echo returns what it got', () async {
      expect(
          await const EchoDeviceHandler()
              .onBytes(Uint8List.fromList([1, 2, 3])),
          [1, 2, 3]);
    });

    test('scripted answers whole lines and holds partial ones', () async {
      final h = ScriptedDeviceHandler({'PING': 'PONG'}, lineEnding: '\n');
      expect(await h.onBytes(Uint8List.fromList('PI'.codeUnits)), isEmpty,
          reason: 'no newline yet, so no line to answer');
      final reply = await h.onBytes(Uint8List.fromList('NG\r\n'.codeUnits));
      expect(String.fromCharCodes(reply), 'PONG\n');
    });

    test('scripted ignores lines it has no answer for', () async {
      final h = ScriptedDeviceHandler({'PING': 'PONG'});
      expect(await h.onBytes(Uint8List.fromList('NOPE\n'.codeUnits)), isEmpty);
    });

    test('deviceHandlerFor builds a scripted device that actually answers',
        () async {
      // The whole point of the fix: `scripted` used to be built with an empty
      // table, so it answered nothing and was indistinguishable from silent
      // while the UI claimed a scripted device was attached.
      final h = deviceHandlerFor(const CommsProtocolConfig(
        port: 1,
        handler: CommsDeviceHandlerKind.scripted,
        replies: {'PING': 'PONG'},
      ));
      final reply = await h.onBytes(Uint8List.fromList('PING\n'.codeUnits));
      expect(String.fromCharCodes(reply), 'PONG\r\n');
    });

    test('deviceHandlerFor returns a fresh instance per call', () {
      // ScriptedDeviceHandler buffers partial lines, so two links sharing one
      // would interleave each other's half-sent commands.
      const config = CommsProtocolConfig(
        port: 1,
        handler: CommsDeviceHandlerKind.scripted,
        replies: {'PING': 'PONG'},
      );
      expect(identical(deviceHandlerFor(config), deviceHandlerFor(config)),
          isFalse);
    });

    test('deviceHandlerFor still honours silent and echo', () async {
      expect(
          await deviceHandlerFor(const CommsProtocolConfig(port: 1))
              .onBytes(Uint8List.fromList([1, 2])),
          isEmpty);
      expect(
          await deviceHandlerFor(const CommsProtocolConfig(
            port: 1,
            handler: CommsDeviceHandlerKind.echo,
          )).onBytes(Uint8List.fromList([1, 2])),
          [1, 2]);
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
