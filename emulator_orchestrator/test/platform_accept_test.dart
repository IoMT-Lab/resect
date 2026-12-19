import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/services/platform/endpoint_commands.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_catalog.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_matcher.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';
import 'package:test/test.dart';

const _base = '''
cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"

uart: UART.Generic_UART @ sysbus
''';

void main() {
  _reservedNameTests();
  _registeredRangeTests();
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

void _reservedNameTests() {
  group('reserved .repl names', () {
    test('discovery never proposes a name the grammar reserves', () {
      // `reset_handler` + `reset_vector` share the prefix `reset_`, which the
      // namer cuts back to `reset` — a keyword. Renode answers
      // `Error E00: Syntax error, Unexpected reset.; expected entry` and
      // rejects the whole platform, so every run died before loading.
      final proposal = proposeFor(
        const MmioRegion(base: 0x1A00, accesses: [
          MmioAccess(address: 0x1A00, symbol: 'reset_handler', isWrite: false),
          MmioAccess(address: 0x1A04, symbol: 'reset_vector', isWrite: true),
        ]),
        const <CatalogEntry>[],
      );
      expect(replReservedNames.contains(proposal.peripheral.name), isFalse,
          reason: 'got "${proposal.peripheral.name}"');
    });

    test('rendering a reserved name is refused rather than emitted', () {
      expect(
        () => renderRepl(
          baseRepl: 'cpu: CPU.CortexM @ sysbus\n',
          platform: const PlatformSpec(peripherals: [
            PeripheralInstance(
              name: 'reset',
              type: 'Miscellaneous.OpenTitan_VerilatorSwTestStatus',
              attachment: PeripheralAttachment(addresses: [0x1A00]),
            ),
          ]),
        ),
        throwsArgumentError,
      );
    });
  });
}

void _registeredRangeTests() {
  group('ranges the base platform already claims', () {
    // Verbatim from the DispensingCabinet board's mps2-an385 .repl.
    const base = '''
nvic: IRQControllers.NVIC @ sysbus 0xE000E000
    systickFrequency: 64000000
    IRQ -> cpu@0

cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"

flash: Memory.MappedMemory @ sysbus 0x00000000
    size: 0x400000

sram: Memory.MappedMemory @ sysbus 0x20000000
    size: 0x400000

uart: UART.Generic_UART @ sysbus
''';

    test('reads each addressed entry and skips the addressless ones', () {
      final ranges = parseBaseReplRanges(base);
      // nvic, flash, sram. `cpu` and `uart` have no address clause.
      expect(ranges, hasLength(3));
    });

    test('a size attribute sets the extent', () {
      final flash = parseBaseReplRanges(base)
          .firstWhere((r) => r.start == 0x0);
      expect(flash.end, 0x3FFFFF);
    });

    test('0x1A00 is inside flash, which is why Renode refused it', () {
      final ranges = parseBaseReplRanges(base);
      expect(ranges.any((r) => r.start <= 0x1A00 && 0x1A00 <= r.end), isTrue);
    });

    test('a real peripheral address is not claimed', () {
      final ranges = parseBaseReplRanges(base);
      expect(ranges.any((r) => r.start <= 0x40004000 && 0x40004000 <= r.end),
          isFalse);
    });

    test('an entry with no size claims only its own base address', () {
      final ranges = parseBaseReplRanges('nvic: X @ sysbus 0xE000E000\n');
      expect(ranges.single.start, 0xE000E000);
      expect(ranges.single.end, 0xE000E000);
    });

    test('a platform with no addressed entries claims nothing', () {
      expect(parseBaseReplRanges('uart: UART.Generic_UART @ sysbus\n'),
          isEmpty);
    });
  });
}
