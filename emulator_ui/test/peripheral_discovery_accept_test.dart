import 'dart:io';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_ui/providers/app_providers.dart';
import 'package:emulator_ui/providers/comms_config_providers.dart';
import 'package:emulator_ui/providers/peripheral_discovery_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Drives the Comms tab's **Add** button through the same providers the
/// widget does — no GUI, but the real controller and the real provider graph.
///
/// This is the gap that let a run boot without the peripheral the user had
/// just accepted: the orchestrator-side functions were tested, and so was the
/// synthesis path, but nothing covered the controller in between.

const _baseRepl = '''
nvic: IRQControllers.NVIC @ sysbus 0xE000E000
    IRQ -> cpu@0

cpu: CPU.CortexM @ sysbus
    cpuType: "cortex-m3"
    nvic: nvic

uart: UART.Generic_UART @ sysbus
''';

const _discoveredUart = PeripheralInstance(
  name: 'uart0',
  type: 'UART.CMSDK_APB_UART',
  attachment: PeripheralAttachment(addresses: [0x40004000]),
);

void main() {
  late Directory tmp;
  late File replFile;
  late ProviderContainer container;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('discovery_accept');
    replFile = File('${tmp.path}/mps2-an385.repl')
      ..writeAsStringSync(_baseRepl);
    container = ProviderContainer();
    container.read(currentEmulatorProvider.notifier).state = Emulator.create(
      name: 'dc',
      elfFilePath: '${tmp.path}/fw.elf',
      baseImagePath: replFile.path,
    );
  });

  tearDown(() {
    container.dispose();
    tmp.deleteSync(recursive: true);
  });

  Emulator emulator() => container.read(currentEmulatorProvider)!;

  test('Add puts the peripheral on the project', () {
    container.read(peripheralDiscoveryProvider.notifier)
        .accept([_discoveredUart]);

    expect(emulator().platform.peripherals, hasLength(1));
    expect(emulator().platform.peripherals.single.type,
        'UART.CMSDK_APB_UART');
  });

  test('Add gives a UART the endpoint that makes it reachable', () {
    container.read(peripheralDiscoveryProvider.notifier)
        .accept([_discoveredUart]);

    final endpoint = emulator().platform.peripherals.single.endpoint;
    expect(endpoint, isA<SocketBridgeEndpoint>());
    expect((endpoint! as SocketBridgeEndpoint).port,
        defaultPort(CommsClass.uart));
  });

  test('a name the base .repl already uses is refused, not added', () {
    // The base declares `uart`. Renode rejects the whole platform on a
    // duplicate name, so this one must not land — discovery avoids taken
    // names when it proposes, and this is the backstop if one slips through.
    //
    // Note what it does NOT do: rename. The peripheral is dropped, and
    // silently. That is safe but opaque; see TODO.txt.
    container.read(peripheralDiscoveryProvider.notifier).accept(
      [_discoveredUart.copyWith(name: 'uart')],
    );
    expect(emulator().platform.peripherals, isEmpty);
  });

  test('what Add produced is what a run boots', () {
    container.read(peripheralDiscoveryProvider.notifier)
        .accept([_discoveredUart]);

    // Exactly what SynthesisController._materialize does before a run.
    final boot = materializePlatform(
      emulator: emulator(),
      baseReplText: replFile.readAsStringSync(),
    );
    expect(boot.replText, contains('UART.CMSDK_APB_UART'));
    expect(boot.replText, contains('0x40004000'));
    expect(boot.endpointCommands, hasLength(2));
    expect(boot.endpointCommands.first, contains('CreateServerSocketTerminal'));
    expect(boot.endpointCommands.last, contains('connector Connect'));
    expect(boot.drift, isEmpty);
  });

  test('the project is marked dirty so the platform gets saved', () {
    expect(container.read(emulatorDirtyProvider), isFalse);
    container.read(peripheralDiscoveryProvider.notifier)
        .accept([_discoveredUart]);
    expect(container.read(emulatorDirtyProvider), isTrue);
  });

  test('the platform survives save and reload', () {
    container.read(peripheralDiscoveryProvider.notifier)
        .accept([_discoveredUart]);
    final reloaded = Emulator.fromJson(emulator().toJson());
    expect(reloaded.platform.peripherals, hasLength(1));
    expect(reloaded.platform.peripherals.single.endpoint,
        isA<SocketBridgeEndpoint>());
  });

  test('accepting twice does not duplicate the peripheral', () {
    final notifier = container.read(peripheralDiscoveryProvider.notifier)
      ..accept([_discoveredUart])
      ..accept([_discoveredUart]);
    expect(notifier, isNotNull);
    expect(emulator().platform.peripherals, hasLength(1));
  });

  test('with no project open, Add is a no-op rather than a crash', () {
    container.read(currentEmulatorProvider.notifier).state = null;
    expect(
      () => container
          .read(peripheralDiscoveryProvider.notifier)
          .accept([_discoveredUart]),
      returnsNormally,
    );
  });
}
