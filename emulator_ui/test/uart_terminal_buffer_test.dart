import 'dart:async';

import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_ui/providers/uart_terminal_buffer.dart';
import 'package:flutter_test/flutter_test.dart';

/// Feeds bytes at a [UartTerminalBuffer] the way a link does.
class _FakePort implements TerminalPort {
  final _rx = StreamController<List<int>>.broadcast();
  final _tx = StreamController<List<int>>.broadcast();

  @override
  Stream<List<int>> get bytes => _rx.stream;
  @override
  Stream<List<int>> get sent => _tx.stream;
  @override
  String get peripheral => 'uart0';
  @override
  int get port => 1236;
  @override
  bool get isConnected => true;
  @override
  void writeString(String text) => _tx.add(text.codeUnits);

  void emit(String text) => _rx.add(text.codeUnits);
  Future<void> dispose() async {
    await _rx.close();
    await _tx.close();
  }
}

void main() {
  _echoTests();
  late UartTerminalBuffer buffer;
  late _FakePort port;

  setUp(() {
    buffer = UartTerminalBuffer('uart0');
    port = _FakePort();
    buffer.bind(port);
  });

  tearDown(() async {
    await port.dispose();
    buffer.dispose();
  });

  Future<List<String>> settle() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return buffer.lines.where((l) => !l.sent).map((l) => l.text).toList();
  }

  test('a trailing CR is held until the next read resolves it', () async {
    port.emit('STAT\r');
    expect(await settle(), isEmpty,
        reason: 'it may yet turn out to be the CR of a CRLF');
    port.emit('model=x\n');
    expect(await settle(), ['STAT', 'model=x']);
  });

  test('a bare CR ends a line', () async {
    // The DispensingCabinet firmware echoes the command terminated by CR and
    // then prints its reply. Splitting on LF alone ran the two together:
    // `STATmodel=Dispensing Cabinet Controller`.
    port.emit('STAT\rmodel=Dispensing Cabinet Controller\r\n');
    expect(await settle(), ['STAT', 'model=Dispensing Cabinet Controller']);
  });

  test('LF still ends a line', () async {
    port.emit('one\ntwo\n');
    expect(await settle(), ['one', 'two']);
  });

  test('CRLF ends exactly one line, not two', () async {
    port.emit('one\r\ntwo\r\n');
    expect(await settle(), ['one', 'two']);
  });

  test('a CRLF split across two reads is still one line end', () async {
    // The held-CR case: breaking on the CR as soon as it arrives would put a
    // blank line between every pair.
    port.emit('one\r');
    port.emit('\ntwo\r\n');
    expect(await settle(), ['one', 'two']);
  });

  test('an unterminated tail is held, not rendered torn', () async {
    port.emit('partial');
    expect(await settle(), isEmpty);
    port.emit(' finished\n');
    expect(await settle(), ['partial finished']);
  });
}

void _echoTests() {
  late UartTerminalBuffer buffer;
  late _FakePort port;

  setUp(() {
    buffer = UartTerminalBuffer('uart0');
    port = _FakePort();
    buffer.bind(port);
  });

  tearDown(() async {
    await port.dispose();
    buffer.dispose();
  });

  Future<List<String>> output() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return buffer.lines.where((l) => !l.sent).map((l) => l.text).toList();
  }

  group('echo of a sent line', () {
    test('is dropped, so the reply starts clean', () async {
      // The DispensingCabinet firmware echoes what it receives and prints its
      // reply with no break between, which showed as `STATmodel=...`.
      buffer.send('STAT');
      port.emit('STATmodel=Dispensing Cabinet Controller\n');
      expect(await output(), ['model=Dispensing Cabinet Controller']);
    });

    test('is matched even when it arrives split across reads', () async {
      buffer.send('BIN LIST');
      port.emit('BIN ');
      expect(await output(), isEmpty);
      port.emit('LISTA1 - Acetaminophen\n');
      expect(await output(), ['A1 - Acetaminophen']);
    });

    test('firmware that does not echo keeps all its output', () async {
      buffer.send('STAT');
      port.emit('model=x\n');
      expect(await output(), ['model=x'],
          reason: 'nothing may be eaten from a device that never echoed');
    });

    test('two sends in flight are matched in order', () async {
      buffer..send('A')..send('B');
      port.emit('Aone\nBtwo\n');
      expect(await output(), ['one', 'two']);
    });

    test('a queued echo does not survive a reconnect', () async {
      buffer.send('STAT');
      final next = _FakePort();
      buffer.bind(next);
      next.emit('STATmodel=x\n');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(buffer.lines.where((l) => !l.sent && !l.notice).last.text,
          'STATmodel=x',
          reason: 'the old echo belongs to a link that is gone');
      await next.dispose();
    });
  });
}
