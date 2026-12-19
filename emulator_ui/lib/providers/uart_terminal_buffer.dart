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

    _pendingEcho.clear();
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
    // Queue the echo this line will produce. A firmware that echoes what it
    // receives sends those characters back with no line break before its
    // reply, so `STAT` ran into `model=...` and the pane showed
    // `STATmodel=...`. Resect already renders the typed line itself, so the
    // echo is dropped rather than shown twice.
    _pendingEcho.add(text);
    // CRLF: the common firmware line reader accepts either, and sending both
    // avoids a command sitting unterminated on a reader that wants CR.
    _port?.writeString('$text\r\n');
  }

  /// Lines sent but whose echo has not come back yet, oldest first.
  final List<String> _pendingEcho = [];

  /// Removes the echo of a sent line from the head of [text], if it is there.
  ///
  /// Only an exact prefix match counts, and only against the oldest unmatched
  /// line: a firmware that does not echo must not have real output eaten, and
  /// a partial read must not half-match. Anything still queued when the link
  /// drops is discarded by [bind].
  String _stripEcho(String line) {
    if (_pendingEcho.isEmpty) return line;
    final echo = _pendingEcho.first;
    if (!line.startsWith(echo)) return line;
    _pendingEcho.removeAt(0);
    return line.substring(echo.length);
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
    var text = _partial.toString();

    // A serial console ends a line with CR, LF or CRLF, and which one is the
    // firmware's choice. Splitting on LF alone and deleting CR ran the echo of
    // a typed command into the reply to it: a device whose line reader answers
    // a bare CR printed `STATmodel=...` and `LOG 5no log entries` as single
    // lines. Treat all three as line ends.
    //
    // A trailing CR is held back rather than resolved here: it may be the
    // first half of a CRLF that the next read completes, and breaking on it
    // now would put a blank line between every pair.
    final heldCr = text.endsWith('\r');
    if (heldCr) text = text.substring(0, text.length - 1);
    text = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

    final parts = text.split('\n');
    // The tail is whatever has arrived since the last line end — not a
    // complete line yet, so hold it rather than rendering a torn one.
    final tail = parts.removeLast();
    _partial
      ..clear()
      ..write(heldCr ? '$tail\r' : tail);
    for (final p in parts) {
      final stripped = _stripEcho(p);
      // A line that was nothing but the echo carries no information; the
      // typed line is already in the scrollback.
      if (stripped.isEmpty && stripped != p) continue;
      _append(TerminalLine(stripped));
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
