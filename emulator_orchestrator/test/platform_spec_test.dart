import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/data/repositories/emulator_repository.dart';
import 'package:test/test.dart';

/// A platform exercising every shape the model supports: an addressed
/// peripheral with an IRQ and a socket endpoint, one with a device-specific
/// Monitor method, one attached to the bus with no address, one not
/// bus-attached at all, and one registered at several addresses.
PlatformSpec _fullPlatform() => const PlatformSpec(
      peripherals: [
        PeripheralInstance(
          name: 'uart0',
          type: 'UART.DA16200_UART',
          attachment: PeripheralAttachment(addresses: [0x40012000]),
          connections: {'IRQ': 'nvic@0'},
          endpoint: SocketBridgeEndpoint(port: 12345, bridgeName: 'term'),
          origin: PeripheralOrigin.userAuthored,
        ),
        PeripheralInstance(
          name: 'i2c',
          type: 'DA16200_I2C',
          attachment: PeripheralAttachment(addresses: [0x40015000]),
          connections: {'IRQ': 'nvic@47'},
          endpoint: MonitorMethodEndpoint(
            method: 'PushSample',
            args: [
              MonitorMethodArg(name: 'x', type: MonitorArgType.integer),
              MonitorMethodArg(name: 'y', type: MonitorArgType.integer),
              MonitorMethodArg(name: 'z', type: MonitorArgType.integer),
            ],
          ),
          origin: PeripheralOrigin.discovered,
        ),
        PeripheralInstance(
          name: 'eth0',
          type: 'Network.Generic_Ethernet',
          attachment: PeripheralAttachment(),
          connections: {'IRQ': 'nvic@16'},
          origin: PeripheralOrigin.userAuthored,
        ),
        PeripheralInstance(
          name: 'hostUart',
          type: 'UART.Generic_UART',
          origin: PeripheralOrigin.userAuthored,
        ),
        PeripheralInstance(
          name: 'internal_sram',
          type: 'Memory.MappedMemory',
          attachment: PeripheralAttachment(
              addresses: [0x00080000, 0x20000000, 0x02000000]),
          params: {'size': '0x80000'},
          origin: PeripheralOrigin.generated,
        ),
        PeripheralInstance(
          name: 'xfc',
          type: 'XFC',
          attachment: PeripheralAttachment(addresses: [0x500B0000]),
          params: {
            'backingFile': '"/workdir/platform/da16200_sflash.bin"',
            'persist': 'true',
          },
          connections: {'IRQ': 'nvic@40'},
          origin: PeripheralOrigin.generated,
        ),
      ],
      renderedRepl: 'uart0: UART.DA16200_UART @ sysbus 0x40012000\n',
      sourceReplSha256: 'deadbeef',
    );

Emulator _emulator({
  PlatformSpec platform = const PlatformSpec(),
  String? baseImagePath,
  String? elfFilePath,
  Map<String, String> hooks = const {},
}) {
  final now = DateTime.fromMillisecondsSinceEpoch(0);
  return Emulator(
    id: 'test',
    name: 'test',
    createdAt: now,
    modifiedAt: now,
    emulationConfig: EmulationConfig.defaults(),
    uiState: UiState.defaults(),
    baseImagePath: baseImagePath,
    elfFilePath: elfFilePath,
    hooks: hooks,
    platform: platform,
  );
}

void main() {
  group('PlatformSpec JSON round-trip', () {
    test('every peripheral shape survives toJson/fromJson', () {
      final before = _fullPlatform();
      final after = PlatformSpec.fromJson(
          jsonDecode(jsonEncode(before.toJson())) as Map<String, dynamic>);
      expect(after, before);
    });

    test('origin is preserved per peripheral, not defaulted', () {
      final after = PlatformSpec.fromJson(
          jsonDecode(jsonEncode(_fullPlatform().toJson()))
              as Map<String, dynamic>);
      expect(
        {for (final p in after.peripherals) p.name: p.origin},
        {
          'uart0': PeripheralOrigin.userAuthored,
          'i2c': PeripheralOrigin.discovered,
          'eth0': PeripheralOrigin.userAuthored,
          'hostUart': PeripheralOrigin.userAuthored,
          'internal_sram': PeripheralOrigin.generated,
          'xfc': PeripheralOrigin.generated,
        },
      );
    });

    test('a bus attachment with no address is distinct from no attachment', () {
      final after = PlatformSpec.fromJson(
          jsonDecode(jsonEncode(_fullPlatform().toJson()))
              as Map<String, dynamic>);
      final eth = after.peripherals.firstWhere((p) => p.name == 'eth0');
      final hostUart = after.peripherals.firstWhere((p) => p.name == 'hostUart');
      expect(eth.attachment, isNotNull);
      expect(eth.attachment!.addresses, isEmpty);
      expect(hostUart.attachment, isNull);
    });

    test('multi-address registration keeps every address in order', () {
      final after = PlatformSpec.fromJson(
          jsonDecode(jsonEncode(_fullPlatform().toJson()))
              as Map<String, dynamic>);
      final sram =
          after.peripherals.firstWhere((p) => p.name == 'internal_sram');
      expect(sram.attachment!.addresses,
          [0x00080000, 0x20000000, 0x02000000]);
    });

    test('param values round-trip verbatim, quoting included', () {
      final after = PlatformSpec.fromJson(
          jsonDecode(jsonEncode(_fullPlatform().toJson()))
              as Map<String, dynamic>);
      final xfc = after.peripherals.firstWhere((p) => p.name == 'xfc');
      expect(xfc.params['backingFile'],
          '"/workdir/platform/da16200_sflash.bin"');
      expect(xfc.params['persist'], 'true');
    });
  });

  group('PlatformSpec tolerant reads', () {
    // CommsAssignment.fromJson uses a bare `byName`, so an unknown enum value
    // makes the whole .emu unloadable. PlatformSpec must not repeat that.
    test('an unknown origin degrades instead of throwing', () {
      final p = PeripheralInstance.fromJson({
        'name': 'x',
        'type': 'T',
        'origin': 'somethingAFutureBuildInvented',
      });
      expect(p.origin, PeripheralOrigin.userAuthored);
    });

    test('an unknown endpoint kind reads as no endpoint', () {
      final p = PeripheralInstance.fromJson({
        'name': 'x',
        'type': 'T',
        'endpoint': {'kind': 'someFutureTransport', 'port': 1},
      });
      expect(p.endpoint, isNull);
    });
  });

  group('.emu persistence', () {
    late Directory dir;
    late EmulatorRepository repo;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('platform_spec_test');
      repo = EmulatorRepository();
    });

    tearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    test('platform survives a save/load cycle through the repository',
        () async {
      final path = '${dir.path}/p.emu';
      await repo.saveEmulator(_emulator(platform: _fullPlatform()), path);
      final loaded = await repo.loadEmulator(path);
      expect(loaded.platform, _fullPlatform());
    });

    test('an empty platform writes no key and reads back empty', () async {
      final path = '${dir.path}/empty.emu';
      await repo.saveEmulator(_emulator(), path);

      final json = jsonDecode(await File(path).readAsString())
          as Map<String, dynamic>;
      expect(json.containsKey('platform'), isFalse);

      final loaded = await repo.loadEmulator(path);
      expect(loaded.platform.isEmpty, isTrue);
    });

    test('an .emu written before this field still loads', () async {
      // A project saved by an older build has no `platform` key at all.
      final path = '${dir.path}/legacy.emu';
      await repo.saveEmulator(_emulator(), path);
      final json = jsonDecode(await File(path).readAsString())
          as Map<String, dynamic>
        ..remove('platform');
      await File(path).writeAsString(jsonEncode(json));

      final loaded = await repo.loadEmulator(path);
      expect(loaded.platform, const PlatformSpec());
    });
  });

  group('the original .repl is never written', () {
    // One .repl is routinely shared by several projects — in this repo's own
    // workdir, stm32wb05_empty.repl is the base image for four .emu files.
    // Writing to it would silently change every project pointing at it, so
    // this is the guarantee that one project cannot alter another.
    test('a full load/edit/save/export cycle leaves it byte-identical',
        () async {
      final dir = await Directory.systemTemp.createTemp('repl_untouched');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });

      final replPath = '${dir.path}/shared.repl';
      final replFile = File(replPath);
      await replFile.writeAsString(
        'cpu: CPU.CortexM @ sysbus\n'
        '    cpuType: "cortex-m4"\n'
        'flash: Memory.MappedMemory @ sysbus 0x0\n'
        '    size: 0x1000\n',
      );
      final elfPath = '${dir.path}/fw.elf';
      await File(elfPath).writeAsBytes([0x7f, 0x45, 0x4c, 0x46]);

      Future<String> replDigest() async =>
          sha256.convert(await replFile.readAsBytes()).toString();
      final before = await replDigest();
      final beforeLen = await replFile.length();

      final repo = EmulatorRepository();
      final emuPath = '${dir.path}/p.emu';

      // save
      await repo.saveEmulator(
        _emulator(
          baseImagePath: replPath,
          elfFilePath: elfPath,
          hooks: const {'main': 'def hook(cpu): pass'},
        ),
        emuPath,
      );

      // load, edit the platform, save again
      final loaded = await repo.loadEmulator(emuPath);
      final edited = loaded.copyWith(
        platform: _fullPlatform().copyWith(
          renderedRepl: '${await replFile.readAsString()}\n'
              'uart0: UART.DA16200_UART @ sysbus 0x40012000\n',
        ),
      );
      await repo.saveEmulator(edited, emuPath);

      // export
      await repo.exportResc(edited, '${dir.path}/out.resc');

      expect(await replDigest(), before,
          reason: 'the shared base .repl was modified');
      expect(await replFile.length(), beforeLen);

      // and the edit really did land in the project, not on disk beside it
      final reloaded = await repo.loadEmulator(emuPath);
      expect(reloaded.platform.renderedRepl, contains('DA16200_UART'));
      expect(await replFile.readAsString(), isNot(contains('DA16200_UART')));
    });
  });
}
