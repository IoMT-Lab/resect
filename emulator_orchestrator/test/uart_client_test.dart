import 'dart:async';
import 'dart:io';

import 'package:emulator_orchestrator/services/platform/uart_client.dart';
import 'package:test/test.dart';

/// A stand-in for the terminal Renode opens with
/// `emulation CreateServerSocketTerminal`: a plain TCP server, no framing.
class _FakeTerminal {
  _FakeTerminal._(this._server);

  final ServerSocket _server;
  final _connections = <Socket>[];
  final received = <int>[];
  final _firstConnection = Completer<Socket>();

  static Future<_FakeTerminal> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final t = _FakeTerminal._(server);
    server.listen((socket) {
      t._connections.add(socket);
      if (!t._firstConnection.isCompleted) t._firstConnection.complete(socket);
      socket.listen(t.received.addAll, onError: (_) {});
    });
    return t;
  }

  int get port => _server.port;
  Future<Socket> get connection => _firstConnection.future;

  Future<void> send(String s) async {
    (await connection).write(s);
    await (await connection).flush();
  }

  Future<void> sendBytes(List<int> b) async {
    (await connection).add(b);
    await (await connection).flush();
  }

  Future<void> dropConnection() async => (await connection).close();

  Future<void> stop() async {
    for (final c in _connections) {
      c.destroy();
    }
    await _server.close();
  }
}

void main() {
  late _FakeTerminal term;

  setUp(() async => term = await _FakeTerminal.start());
  tearDown(() async => term.stop());

  group('connecting', () {
    test('connects to a listening terminal', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      expect(c, isNotNull);
    });

    test('explains itself when nothing is listening', () async {
      final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = dead.port;
      await dead.close();

      expect(
        () => UartClient.connect('127.0.0.1', port,
            retries: 2, retryDelay: const Duration(milliseconds: 10)),
        throwsA(isA<UartConnectException>().having((e) => e.message, 'message',
            contains('CreateServerSocketTerminal'))),
      );
    });
  });

  group('receiving', () {
    test('raw bytes arrive on the byte stream', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.bytes.first;
      await term.sendBytes([0x41, 0x42, 0x43]);
      expect(await got, [0x41, 0x42, 0x43]);
    });

    test('lines split on \\n and \\r is stripped', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.collectLines(3, timeout: const Duration(seconds: 5));
      await term.send('one\r\ntwo\nthree\r\n');
      expect(await got, ['one', 'two', 'three']);
    });

    test('a line split across two writes arrives once, whole', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.collectLines(1, timeout: const Duration(seconds: 5));
      await term.send('Neuralert: [MAIN] Watch');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await term.send('dog task created\n');
      expect(await got, ['Neuralert: [MAIN] Watchdog task created']);
    });

    test('an unterminated tail is emitted when the connection drops',
        () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.collectLines(2, timeout: const Duration(seconds: 5));
      await term.send('done\nno newline here');
      await term.dropConnection();
      expect(await got, ['done', 'no newline here']);
    });

    test('malformed bytes do not kill the stream', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.collectLines(1, timeout: const Duration(seconds: 5));
      await term.sendBytes([0xFF, 0xFE, 0x6F, 0x6B, 0x0A]); // junk + "ok\n"
      expect((await got).single, endsWith('ok'));
    });
  });

  group('waitForLine', () {
    test('resolves on the first match', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final hit = c.waitForLine('MQTT CONNECTED');
      await term.send('Neuralert: [x] booting\n'
          'Neuralert: [x] MQTT CONNECTED\n');
      expect(await hit, contains('MQTT CONNECTED'));
    });

    test('times out with a message naming the pattern', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      await expectLater(
        c.waitForLine('never', timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TimeoutException>()
            .having((e) => e.message, 'message', contains('never'))),
      );
    });
  });

  group('sending', () {
    test('writeString reaches the terminal', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      c.writeString('hello\n');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(String.fromCharCodes(term.received), 'hello\n');
    });

    test('writing after close is refused', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      await c.close();
      expect(() => c.writeString('x'), throwsA(isA<StateError>()));
    });

    test('close is idempotent', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      await c.close();
      await c.close();
    });
  });

  group('collectLines', () {
    test('returns what it got when the count is never reached', () async {
      final c = await UartClient.connect('127.0.0.1', term.port);
      addTearDown(c.close);
      final got = c.collectLines(10, timeout: const Duration(milliseconds: 300));
      await term.send('a\nb\n');
      expect(await got, ['a', 'b']);
    });
  });
}
