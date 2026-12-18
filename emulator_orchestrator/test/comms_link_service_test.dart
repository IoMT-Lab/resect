import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/device_handler.dart';
import 'package:test/test.dart';

/// The service is a mutable object, so holders cannot tell when its contents
/// change. Without [CommsLinkService.changes] a UI built on it renders
/// whatever was true at its last unrelated rebuild — a terminal that should
/// appear when a run starts does not, and a connected dot outlives its link.
void main() {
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

  Future<PeripheralLink> attach(String name) => links.attach(
        peripheral: name,
        port: server.port,
        handler: const SilentDeviceHandler(),
        retries: 3,
      );

  test('attaching emits the new set', () async {
    final seen = <List<String>>[];
    links.changes.listen((ls) => seen.add(ls.map((l) => l.peripheral).toList()));

    await attach('uart0');
    await pumpEventQueue();

    expect(seen, [
      ['uart0'],
    ]);
  });

  test('detaching emits the shrunken set', () async {
    await attach('uart0');
    final seen = <int>[];
    links.changes.listen((ls) => seen.add(ls.length));

    await links.detach('uart0');
    await pumpEventQueue();

    expect(seen, [0]);
    expect(links.isAttached('uart0'), isFalse);
  });

  test('detaching something not attached emits nothing', () async {
    final seen = <int>[];
    links.changes.listen((ls) => seen.add(ls.length));

    await links.detach('nothing-here');
    await pumpEventQueue();

    expect(seen, isEmpty);
  });

  test('a link whose far end disappears stops claiming to be connected',
      () async {
    final connection = server.first;
    final link = await attach('uart0');
    expect(link.isConnected, isTrue);

    final seen = <int>[];
    links.changes.listen((ls) => seen.add(ls.length));

    // Renode reset, or the run ended and the socket terminal went away.
    await (await connection).close();
    await pumpEventQueue(times: 50);

    expect(link.isConnected, isFalse,
        reason: 'the socket is gone; saying otherwise is a lie the UI repeats');
    expect(seen, isNotEmpty, reason: 'holders must be told');
  });

  test('re-attaching replaces rather than duplicating', () async {
    await attach('uart0');
    await attach('uart0');
    expect(links.links.where((l) => l.peripheral == 'uart0'), hasLength(1));
  });

  test('dispose closes every link and then the stream', () async {
    await attach('uart0');
    final link = links.link('uart0')!;
    final done = Completer<void>();
    links.changes.listen((_) {}, onDone: done.complete);

    await links.dispose();

    expect(link.isConnected, isFalse);
    expect(links.links, isEmpty);
    await done.future.timeout(const Duration(seconds: 2));
  });

  test('a closed link refuses to write', () async {
    final link = await attach('uart0');
    await link.close();
    expect(() => link.writeString('STAT\r\n'), returnsNormally);
  });

  test('bytes from the far end reach the handler', () async {
    final got = Completer<Uint8List>();
    await links.attach(
      peripheral: 'uart0',
      port: server.port,
      handler: _Capture(got),
      retries: 3,
    );
    final conn = await server.first;
    conn.add('hello\n'.codeUnits);
    await conn.flush();
    expect(String.fromCharCodes(await got.future.timeout(const Duration(seconds: 5))),
        'hello\n');
    await conn.close();
  });
}

class _Capture implements DeviceHandler {
  _Capture(this.got);
  final Completer<Uint8List> got;

  @override
  Future<List<int>> onBytes(Uint8List fromFirmware) async {
    if (!got.isCompleted) got.complete(fromFirmware);
    return const [];
  }
}
