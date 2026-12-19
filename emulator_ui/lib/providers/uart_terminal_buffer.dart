import 'dart:async';
import 'dart:convert';

import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:flutter/foundation.dart';

/// One line of console traffic.
@immutable
class TerminalLine {
  const TerminalLine(this.text, {this.sent = false, this.notice = false});

  final String text;

  /// Typed by the person rather than printed by the firmware.
  final bool sent;

  /// Written by Resect, not by either end — a reconnect marker.
  final bool notice;
}

/// Scrollback for one peripheral, owned above the widget tree.
///
/// It has to outlive the link. The synthesizer resets Renode and re-issues the
/// run's init commands on **every iteration**, which destroys and recreates
/// the socket terminal, so a long run goes through a series of distinct
/// [PeripheralLink] objects. A buffer living in the widget would blank itself
/// each time — losing exactly the history someone is watching the terminal to
/// read.
class UartTerminalBuffer extends ChangeNotifier {
  UartTerminalBuffer(this.peripheral, {this.maxLines = 2000});

  final String peripheral;

  /// Lines retained. This is a window on a stream, not a log.
  final int maxLines;

  final List<TerminalLine> _lines = [];
  final StringBuffer _partial = StringBuffer();

  StreamSubscription<List<int>>? _rx;
  StreamSubscription<List<int>>? _tx;
  TerminalPort? _port;

  List<TerminalLine> get lines => List.unmodifiable(_lines);
  TerminalPort? get port => _port;
  bool get isConnected => _port?.isConnected ?? false;

  /// Point the buffer at a (possibly new) port without discarding history.
  ///
  /// Passing null detaches — the view then shows the scrollback greyed out
  /// rather than vanishing, because "the run ended" and "this never existed"
  /// should not look the same.
  void bind(TerminalPort? next) {
    if (identical(next, _port)) return;
    _rx?.cancel();
    _tx?.cancel();
    _rx = null;
    _tx = null;

    final reconnecting = _port != null && next != null && _lines.isNotEmpty;
    _port = next;

    if (next == null) {
      notifyListeners();
      return;
    }
    if (reconnecting) {
      _append(const TerminalLine('— reconnected —', notice: true));
    }
    _rx = next.bytes.listen(_onOutput);
    _tx = next.sent.listen((data) {
      final text = utf8.decode(data, allowMalformed: true).trim();
      if (text.isNotEmpty) _append(TerminalLine(text, sent: true));
    });
    notifyListeners();
  }

  void send(String text) {
    if (text.isEmpty) return;
    // CRLF: the common firmware line reader accepts either, and sending both
    // avoids a command sitting unterminated on a reader that wants CR.
    _port?.writeString('$text\r\n');
  }

  /// Write a line from Resect itself, distinct from anything either end said.
  ///
  /// Used to report that a peripheral has no reachable terminal. That failure
  /// is survivable — the firmware drives its peripheral either way and the run
  /// continues — but it is invisible otherwise: the pane simply stays empty,
  /// which looks identical to firmware that has not printed yet.
  void notice(String text) => _append(TerminalLine(text, notice: true));

  void clear() {
    _lines.clear();
    _partial.clear();
    notifyListeners();
  }

  void _onOutput(List<int> data) {
    _partial.write(utf8.decode(data, allowMalformed: true));
    final text = _partial.toString();
    final parts = text.split('\n');
    // The tail is whatever has arrived since the last newline — not a
    // complete line yet, so hold it rather than rendering a torn one.
    _partial
      ..clear()
      ..write(parts.removeLast());
    for (final p in parts) {
      _append(TerminalLine(p.replaceAll('\r', '')));
    }
  }

  void _append(TerminalLine line) {
    _lines.add(line);
    if (_lines.length > maxLines) {
      _lines.removeRange(0, _lines.length - maxLines);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _rx?.cancel();
    _tx?.cancel();
    super.dispose();
  }
}
