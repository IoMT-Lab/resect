import 'dart:async';
import 'dart:io';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:emulator_ui/providers/app_providers.dart';
import 'package:emulator_ui/providers/comms_bus_provider.dart';
import 'package:emulator_ui/providers/comms_config_providers.dart';
import 'package:emulator_ui/providers/config_providers.dart';
import 'package:emulator_ui/providers/uart_terminal_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// The rail's visibility is derived from the platform, never from which
/// firmware is loaded — that is the whole point of not keying on a banner
/// string. These drive the real providers through a ProviderContainer.

PeripheralInstance _uart(String name, int port) => PeripheralInstance(
  name: name,
  type: 'UART.CMSDK_APB_UART',
  attachment: const PeripheralAttachment(addresses: [0x40004000]),
  endpoint: SocketBridgeEndpoint(port: port, bridgeName: '${name}_term'),
);

Emulator _project(List<PeripheralInstance> peripherals) => Emulator.create(
  name: 't',
  elfFilePath: '/dev/null',
  baseImagePath: '/dev/null',
).copyWith(platform: PlatformSpec(peripherals: peripherals));

void main() {
  late ServerSocket server;
  late CommsLinkService links;
  late ProviderContainer container;
  // Accepted connections, kept. `server.first` would cancel the subscription,
  // which closes the listening socket — fine for one connection, fatal for a
  // test about reconnecting.
  late List<Socket> accepted;
  late StreamSubscription<Socket> acceptLoop;

  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    accepted = [];
    acceptLoop = server.listen(accepted.add);
    links = CommsLinkService();
    container = ProviderContainer(
      overrides: [commsLinkServiceProvider.overrideWithValue(links)],
    );
  });

  tearDown(() async {
    container.dispose();
    await links.dispose();
    await acceptLoop.cancel();
    for (final c in accepted) {
      c.destroy();
    }
    await server.close();
  });

  void open(List<PeripheralInstance> peripherals) =>
      container.read(currentEmulatorProvider.notifier).state = _project(
        peripherals,
      );

  group('which endpoints exist', () {
    test('no project, nothing to show', () {
      expect(container.read(terminalEndpointsProvider), isEmpty);
    });

    test('a platform with no UART endpoint shows no terminal', () {
      open(const [
        PeripheralInstance(
          name: 'shim',
          type: 'RegisterShim',
          attachment: PeripheralAttachment(addresses: [0x50000000]),
        ),
      ]);
      expect(container.read(terminalEndpointsProvider), isEmpty);
    });

    test('a UART declared without an endpoint shows no terminal', () {
      open(const [
        PeripheralInstance(
          name: 'uart0',
          type: 'UART.CMSDK_APB_UART',
          attachment: PeripheralAttachment(addresses: [0x40004000]),
        ),
      ]);
      expect(container.read(terminalEndpointsProvider), isEmpty);
    });

    test('a UART with a socket endpoint shows one', () {
      open([_uart('uart0', server.port)]);
      final found = container.read(terminalEndpointsProvider);
      expect(found, hasLength(1));
      expect(found.single.peripheral, 'uart0');
      expect(found.single.port, server.port);
      expect(found.single.isConnected, isFalse);
    });

    test('two UARTs show two', () {
      open([_uart('uart0', server.port), _uart('uart1', server.port + 1)]);
      expect(container.read(terminalEndpointsProvider), hasLength(2));
    });

    test('the preference off suppresses it entirely', () {
      final off =
          ProviderContainer(
              overrides: [
                commsLinkServiceProvider.overrideWithValue(links),
                uartTerminalEnabledProvider.overrideWithValue(false),
              ],
            )
            ..read(currentEmulatorProvider.notifier).state = _project([
              _uart('uart0', server.port),
            ]);
      expect(off.read(terminalEndpointsProvider), isEmpty);
      off.dispose();
    });

    test('the preference defaults on when nothing was ever set', () {
      expect(container.read(uartTerminalEnabledProvider), isTrue);
    });
  });

  group('start', () {
    test('connects to the endpoint and surfaces the link', () async {
      open([_uart('uart0', server.port)]);
      await container.read(uartTerminalControllerProvider).start();

      expect(links.isAttached('uart0'), isTrue);
      final found = container.read(terminalEndpointsProvider);
      expect(found.single.link, isNotNull);
      expect(found.single.isConnected, isTrue);
    });

    test('reuses a link the comms session already made', () async {
      open([_uart('uart0', server.port)]);
      final existing = await links.attach(
        peripheral: 'uart0',
        port: server.port,
        handler: const EchoDeviceHandler(),
        retries: 3,
      );

      await container.read(uartTerminalControllerProvider).start();

      // One socket terminal takes one client; a second connection would
      // fight the first for the firmware's output.
      expect(identical(links.link('uart0'), existing), isTrue);
      expect(links.links, hasLength(1));
    });

    test('an unreachable endpoint is not a run failure', () async {
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final dead = free.port;
      await free.close();
      open([_uart('uart0', dead)]);

      await expectLater(
        container.read(uartTerminalControllerProvider).start(),
        completes,
      );
      expect(links.isAttached('uart0'), isFalse);
      // The endpoint is still listed, disconnected — "the run ended", not
      // "this never existed".
      expect(container.read(terminalEndpointsProvider), hasLength(1));
      expect(
        container.read(terminalEndpointsProvider).single.isConnected,
        isFalse,
      );
    });

    test('an unreachable endpoint says so in the pane', () async {
      // An empty pane looks exactly like firmware that has not printed yet,
      // so silence here reads as a hang rather than a missing socket.
      final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final dead = free.port;
      await free.close();
      open([_uart('uart0', dead)]);

      final controller = container.read(uartTerminalControllerProvider);
      await controller.start();

      final lines = controller.bufferFor('uart0').lines;
      expect(lines, isNotEmpty, reason: 'the pane must not just sit blank');
      expect(
        lines.last.notice,
        isTrue,
        reason: 'it is Resect speaking, not the firmware',
      );
      expect(lines.last.text, contains('$dead'));
    });

    test(
      'keeps retrying an endpoint that was not up yet',
      () async {
        // The symptom this covers: the socket terminal is created by the run's
        // init commands and destroyed by every synthesizer reset, so an attach
        // made a moment too early fails. Re-attachment used to be driven only
        // by link-change events — and after a failed attach nothing changes, so
        // no event ever came. The pane stayed empty for the whole run with
        // Renode listening the entire time.
        final late = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = late.port;
        await late.close(); // nothing is listening on `port` yet

        open([_uart('uart0', port)]);
        final controller = container.read(uartTerminalControllerProvider);
        await controller.start();
        expect(
          links.isAttached('uart0'),
          isFalse,
          reason: 'nothing is listening yet, so the first attach must fail',
        );

        // The run's init commands open it, a beat later.
        final opened = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        final here = <Socket>[];
        final loop = opened.listen(here.add);

        // Give the retry timer a few ticks.
        final deadline = DateTime.now().add(const Duration(seconds: 12));
        while (!links.isAttached('uart0') &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }

        expect(
          links.isAttached('uart0'),
          isTrue,
          reason: 'the endpoint came up; the terminal must find it',
        );

        await controller.stop();
        await loop.cancel();
        for (final c in here) {
          c.destroy();
        }
        await opened.close();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('does nothing when the preference is off', () async {
      final off =
          ProviderContainer(
              overrides: [
                commsLinkServiceProvider.overrideWithValue(links),
                uartTerminalEnabledProvider.overrideWithValue(false),
              ],
            )
            ..read(currentEmulatorProvider.notifier).state = _project([
              _uart('uart0', server.port),
            ]);

      await off.read(uartTerminalControllerProvider).start();
      expect(links.isAttached('uart0'), isFalse);
      off.dispose();
    });
  });

  group('stop', () {
    test("drops its own links but not the comms session's", () async {
      open([_uart('uart0', server.port), _uart('uart1', server.port)]);
      // The comms session opened uart1 for a configured device; one socket
      // terminal takes one client, so the terminal shares that link and must
      // not close it on the way out.
      container.read(commsSessionOwnedLinksProvider.notifier).state = {'uart1'};
      await container.read(uartTerminalControllerProvider).start();
      expect(links.links, hasLength(2));

      await container.read(uartTerminalControllerProvider).stop();

      expect(links.isAttached('uart0'), isFalse);
      expect(links.isAttached('uart1'), isTrue);
    });

    test('a new run starts a clean pane', () async {
      // Scrollback survives a run *ending* so it can be read afterwards, but
      // carrying it into the next run puts two boots in one pane with nothing
      // marking the seam.
      open([_uart('uart0', server.port)]);
      final controller = container.read(uartTerminalControllerProvider);
      await controller.start();

      final buffer = controller.bufferFor('uart0');
      accepted.first.add('from the first run\n'.codeUnits);
      await accepted.first.flush();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(buffer.lines, isNotEmpty);

      await controller.stop();
      expect(
        buffer.lines,
        isNotEmpty,
        reason: 'stopping must not discard it — that is what stop promises',
      );

      await controller.start();
      expect(
        buffer.lines,
        isEmpty,
        reason: 'the next run begins a new console',
      );
    });

    test(
      'keeps the scrollback — a run ending is not a reason to lose it',
      () async {
        open([_uart('uart0', server.port)]);
        final controller = container.read(uartTerminalControllerProvider);
        await controller.start();
        controller.bufferFor('uart0');

        accepted.single.add('ready\n'.codeUnits);
        await accepted.single.flush();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(controller.bufferFor('uart0').lines, isNotEmpty);

        await controller.stop();

        expect(controller.supervised, isEmpty);
        expect(
          controller.bufferFor('uart0').lines,
          isNotEmpty,
          reason: 'what the firmware said outlives the connection',
        );
      },
    );
  });

  group('supervision', () {
    test('re-attaches after the far end drops', () async {
      // The synthesizer resets Renode every iteration, destroying and
      // recreating the socket terminal. A single attach would give a terminal
      // that works for one iteration and is dead for the rest of the run.
      open([_uart('uart0', server.port)]);
      await container.read(uartTerminalControllerProvider).start();
      expect(links.isAttached('uart0'), isTrue);
      expect(accepted, hasLength(1));

      accepted.first.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 800));

      expect(
        links.isAttached('uart0'),
        isTrue,
        reason: 'the supervisor should have reconnected',
      );
      expect(links.link('uart0')!.isConnected, isTrue);
    });

    test(
      'a session-owned link keeps its configured device across a drop',
      () async {
        // Renode is reset between synthesizer iterations, so every link drops
        // and this controller is the only thing that re-attaches. It used to
        // re-attach with a silent device unconditionally, which meant a
        // configured Echo lasted exactly one iteration and then vanished with
        // no message.
        open([_uart('uart0', server.port)]);
        // Keyed by peripheral: a board with two UARTs can echo one and leave
        // the other silent, so restoring the right device means restoring this
        // peripheral's, not its bus's.
        container.read(commsDeviceConfigProvider.notifier).state = {
          'uart0': const CommsDeviceConfig(
            handler: CommsDeviceHandlerKind.echo,
            attached: true,
          ),
        };
        container.read(commsSessionOwnedLinksProvider.notifier).state = {
          'uart0',
        };

        await container.read(uartTerminalControllerProvider).start();
        expect(accepted, hasLength(1));

        accepted.first.destroy();
        await Future<void>.delayed(const Duration(milliseconds: 800));
        expect(links.isAttached('uart0'), isTrue);
        expect(accepted, hasLength(2), reason: 'it should have reconnected');

        // The far end should echo, which a silent device would not.
        final echoed = accepted.last.first;
        accepted.last.add('hello\n'.codeUnits);
        await accepted.last.flush();
        expect(String.fromCharCodes(await echoed), 'hello\n');
      },
    );

    test('a link this controller owns stays silent across a drop', () async {
      // Nothing is attached, so the user is typing at the terminal themselves
      // and does not want a device answering over them.
      open([_uart('uart0', server.port)]);
      container.read(commsDeviceConfigProvider.notifier).state = {
        'uart0': const CommsDeviceConfig(handler: CommsDeviceHandlerKind.echo),
      };

      await container.read(uartTerminalControllerProvider).start();
      accepted.first.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(accepted, hasLength(2));

      final received = <int>[];
      accepted.last.listen(received.addAll);
      accepted.last.add('hello\n'.codeUnits);
      await accepted.last.flush();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        received,
        isEmpty,
        reason: 'a silent device answers nothing; an echo would send it back',
      );
    });
  });
}
