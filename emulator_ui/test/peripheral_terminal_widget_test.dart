import 'dart:async';

import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_ui/presentation/screens/comms/peripheral_terminal.dart';
import 'package:emulator_ui/providers/uart_terminal_buffer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Driven through a fake [TerminalPort] rather than a socket. Real IO does not
/// pump under a widget test's fake clock — an earlier version of this test
/// hung forever waiting on a loopback connection — and `PeripheralLink`'s
/// constructor is private and demands a live socket, which is why the
/// interface exists.
class _FakePort implements TerminalPort {
  _FakePort({this.connected = true});

  @override
  final String peripheral = 'uart0';
  @override
  final int port = 13400;

  bool connected;
  @override
  bool get isConnected => connected;

  final _bytes = StreamController<List<int>>.broadcast();
  final _sent = StreamController<List<int>>.broadcast();
  final written = <String>[];

  @override
  Stream<List<int>> get bytes => _bytes.stream;
  @override
  Stream<List<int>> get sent => _sent.stream;

  @override
  void writeString(String s) {
    written.add(s);
    _sent.add(s.codeUnits);
  }

  void firmwareSays(String text) => _bytes.add(text.codeUnits);

  Future<void> dispose() async {
    await _bytes.close();
    await _sent.close();
  }
}

void main() {
  late UartTerminalBuffer buffer;
  late _FakePort port;

  setUp(() {
    buffer = UartTerminalBuffer('uart0');
    port = _FakePort();
  });

  tearDown(() async {
    buffer.dispose();
    await port.dispose();
  });

  Future<void> pump(WidgetTester tester) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: PeripheralTerminal(buffer: buffer),
            ),
          ),
        ),
      );

  testWidgets('disconnected shows why, and refuses input', (tester) async {
    await pump(tester);
    expect(find.textContaining('Not connected'), findsWidgets);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
  });

  testWidgets('firmware output renders as lines', (tester) async {
    buffer.bind(port);
    await pump(tester);

    port.firmwareSays('Dispensing Cabinet Controller firmware v1.0.0\r\n'
        'Type HELP for a list of commands.\r\n');
    await tester.pump();
    await tester.pump();

    expect(find.text('Dispensing Cabinet Controller firmware v1.0.0'),
        findsOneWidget);
    expect(find.text('Type HELP for a list of commands.'), findsOneWidget);
  });

  testWidgets('a line split across chunks renders once, whole',
      (tester) async {
    buffer.bind(port);
    await pump(tester);

    port.firmwareSays('model=Dispensing ');
    await tester.pump();
    expect(find.textContaining('model='), findsNothing,
        reason: 'no newline yet; a torn line should not be shown');

    port.firmwareSays('Cabinet fw=1.0.0\n');
    await tester.pump();
    await tester.pump();
    expect(find.text('model=Dispensing Cabinet fw=1.0.0'), findsOneWidget);
  });

  testWidgets('typing reaches the wire with CRLF and echoes back',
      (tester) async {
    buffer.bind(port);
    await pump(tester);

    await tester.enterText(find.byType(TextField), 'BIN LIST');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump();

    expect(port.written, ['BIN LIST\r\n']);
    expect(find.text('> BIN LIST'), findsOneWidget);
  });

  testWidgets('scrollback survives a reconnect', (tester) async {
    buffer.bind(port);
    await pump(tester);
    port.firmwareSays('first boot\n');
    await tester.pump();
    await tester.pump();
    expect(find.text('first boot'), findsOneWidget);

    // The synthesizer resets Renode between iterations; the terminal is
    // recreated and a new link replaces the old one.
    final next = _FakePort();
    buffer.bind(next);
    await tester.pump();

    expect(find.text('first boot'), findsOneWidget,
        reason: 'losing history on every iteration defeats the purpose');
    expect(find.text('— reconnected —'), findsOneWidget);
    await next.dispose();
  });

  testWidgets('losing the link keeps the scrollback and disables input',
      (tester) async {
    buffer.bind(port);
    await pump(tester);
    port.firmwareSays('ready\n');
    await tester.pump();
    await tester.pump();

    buffer.bind(null);
    await tester.pump();

    expect(find.text('ready'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
  });

  testWidgets('Clear empties the view', (tester) async {
    buffer.bind(port);
    await pump(tester);
    port.firmwareSays('noise\n');
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Clear'));
    await tester.pump();
    expect(find.text('noise'), findsNothing);
  });
}
