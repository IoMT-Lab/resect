import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:test/test.dart';

const _base = '''
cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"

uart: UART.Generic_UART @ sysbus
''';

void main() {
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
