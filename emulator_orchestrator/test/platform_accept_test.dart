import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/services/platform/endpoint_commands.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:test/test.dart';

const _base = '''
cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"

uart: UART.Generic_UART @ sysbus
''';

void main() {
  group('endpoint ports', _twoUartTests);

  test('accept -> store -> materialize carries the peripheral to boot', () {
    var emu = Emulator.create(
        name: 't', elfFilePath: '/dev/null', baseImagePath: '/dev/null');

    const discovered = PeripheralInstance(
      name: 'uart0',
      type: 'UART.CMSDK_APB_UART',
      attachment: PeripheralAttachment(addresses: [0x40004000]),
    );
    final configs = defaultsFor(const {CommsClass.uart});
    final withEp = withEndpoint(discovered, configs: configs);
    expect(withEp.endpoint, isA<SocketBridgeEndpoint>());

    emu = emu.copyWith(
      platform: acceptInto(
        platform: emu.platform,
        peripherals: [withEp],
        baseRepl: _base,
      ),
    );
    expect(emu.platform.peripherals, hasLength(1));

    emu = storeRenderedPlatform(emulator: emu, baseReplText: _base);
    final boot = materializePlatform(emulator: emu, baseReplText: _base);
    expect(boot.replText, contains('UART.CMSDK_APB_UART'));
    expect(boot.endpointCommands, hasLength(2));
  });

  test('a project reloaded from .emu still boots its platform', () {
    var emu = Emulator.create(
        name: 't', elfFilePath: '/dev/null', baseImagePath: '/dev/null');
    emu = emu.copyWith(
      platform: acceptInto(
        platform: emu.platform,
        peripherals: [
          withEndpoint(
            const PeripheralInstance(
              name: 'uart0',
              type: 'UART.CMSDK_APB_UART',
              attachment: PeripheralAttachment(addresses: [0x40004000]),
            ),
            configs: defaultsFor(const {CommsClass.uart}),
          ),
        ],
        baseRepl: _base,
      ),
    );
    emu = storeRenderedPlatform(emulator: emu, baseReplText: _base);

    final reloaded = Emulator.fromJson(emu.toJson());
    expect(reloaded.platform.peripherals, hasLength(1),
        reason: 'platform survives the .emu round trip');
    final boot =
        materializePlatform(emulator: reloaded, baseReplText: _base);
    expect(boot.replText, contains('UART.CMSDK_APB_UART'));
    expect(boot.endpointCommands, hasLength(2),
        reason: 'endpoint survives the .emu round trip');
  });
}

/// Every UART used to be given the configured port verbatim, so a platform
/// with two of them bound both to the same port and `deriveEndpointCommands`
/// refused to render it — a two-UART board could not be materialized at all.
void _twoUartTests() {
  PeripheralInstance uart(String name) => PeripheralInstance(
        name: name,
        type: 'UART.CMSDK_APB_UART',
        attachment: const PeripheralAttachment(addresses: [0x40004000]),
      );

  test('two UARTs get distinct ports', () {
    final out = withEndpoints(
      [uart('uart0'), uart('uart1')],
      configs: defaultsFor(const {CommsClass.uart}),
    );
    final ports = [
      for (final p in out) (p.endpoint! as SocketBridgeEndpoint).port,
    ];
    expect(ports.toSet(), hasLength(2));
    expect(ports.first, defaultPort(CommsClass.uart));
  });

  test('a new UART avoids a port the platform already uses', () {
    final first = withEndpoints(
      [uart('uart0')],
      configs: defaultsFor(const {CommsClass.uart}),
    );
    final second = withEndpoints(
      [uart('uart1')],
      configs: defaultsFor(const {CommsClass.uart}),
      existing: PlatformSpec(peripherals: first),
    );
    expect((second.single.endpoint! as SocketBridgeEndpoint).port,
        isNot((first.single.endpoint! as SocketBridgeEndpoint).port));
  });

  test('rebasing moves every UART, keeping them distinct', () {
    // The configured port used to be a seed consumed once at discovery, so
    // editing it afterwards moved nothing while the panel showed the new
    // number.
    final platform = PlatformSpec(
      peripherals: withEndpoints(
        [uart('uart0'), uart('uart1')],
        configs: defaultsFor(const {CommsClass.uart}),
      ),
    );

    final moved = rebaseEndpointPorts(platform, CommsClass.uart, 1300);
    final ports = [
      for (final p in moved.peripherals)
        (p.endpoint! as SocketBridgeEndpoint).port,
    ];
    expect(ports, [1300, 1301]);
    expect(() => deriveEndpointCommands(moved), returnsNormally);
  });

  test('rebasing steps over a port another protocol holds', () {
    const i2c = PeripheralInstance(
      name: 'i2c0',
      type: 'I2C.STM32F7_I2C',
      attachment: PeripheralAttachment(addresses: [0x40005400]),
      endpoint: SocketBridgeEndpoint(port: 1300, bridgeName: 'i2c0_term'),
    );
    final platform = PlatformSpec(peripherals: [
      i2c,
      ...withEndpoints(
        [uart('uart0')],
        configs: defaultsFor(const {CommsClass.uart}),
      ),
    ]);

    final moved = rebaseEndpointPorts(platform, CommsClass.uart, 1300);
    expect((moved.peripherals.first.endpoint! as SocketBridgeEndpoint).port,
        1300,
        reason: 'the I2C peripheral is not this protocol and must not move');
    expect((moved.peripherals.last.endpoint! as SocketBridgeEndpoint).port,
        1301);
  });

  test('rebasing keeps the bridge name, so the wiring still resolves', () {
    final platform = PlatformSpec(
      peripherals: withEndpoints(
        [uart('uart0')],
        configs: defaultsFor(const {CommsClass.uart}),
      ),
    );
    final before = platform.peripherals.single.endpoint! as SocketBridgeEndpoint;
    final after = rebaseEndpointPorts(platform, CommsClass.uart, 1400)
        .peripherals
        .single
        .endpoint! as SocketBridgeEndpoint;
    expect(after.bridgeName, before.bridgeName);
    expect(after.port, 1400);
  });

  test('rebasing a protocol with no peripherals changes nothing', () {
    final platform = PlatformSpec(
      peripherals: withEndpoints(
        [uart('uart0')],
        configs: defaultsFor(const {CommsClass.uart}),
      ),
    );
    expect(rebaseEndpointPorts(platform, CommsClass.i2c, 1300), platform);
  });

  test('two UARTs render without the duplicate-port refusal', () {
    final out = withEndpoints(
      [uart('uart0'), uart('uart1')],
      configs: defaultsFor(const {CommsClass.uart}),
    );
    expect(
      () => deriveEndpointCommands(PlatformSpec(peripherals: out)),
      returnsNormally,
    );
    expect(deriveEndpointCommands(PlatformSpec(peripherals: out)),
        hasLength(4));
  });

  test('a peripheral that already has an endpoint keeps it', () {
    final fixed = uart('uart0').copyWith(
      endpoint: const SocketBridgeEndpoint(port: 9999, bridgeName: 'mine'),
    );
    final out = withEndpoints(
      [fixed],
      configs: defaultsFor(const {CommsClass.uart}),
    );
    expect((out.single.endpoint! as SocketBridgeEndpoint).port, 9999);
  });
}
