/// Host side of a [SocketBridgeEndpoint]: a TCP client that talks to the
/// terminal Renode opened with `emulation CreateServerSocketTerminal`.
///
/// This is the one genuinely new transport in the move to modeled
/// peripherals. The old comms path never needed a client — hooks inside Renode
/// dialled *out* to UDP servers Resect hosted. With a real UART peripheral the
/// direction reverses: Renode listens, and Resect connects in.
///
/// Raw bytes in both directions. Renode's socket terminal does no framing, so
/// neither does this; [lines] is a convenience over [bytes] for the common
/// case of firmware that prints text.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Thrown when the terminal cannot be reached within the retry budget.
class UartConnectException implements Exception {
  final String message;
  const UartConnectException(this.message);
  @override
  String toString() => 'UartConnectException: $message';
}

class UartClient {
  UartClient._(this._socket) {
    _socket.listen(
      (data) {
        _bytes.add(data);
        _feedLines(data);
      },
      onError: _bytes.addError,
      onDone: _closeControllers,
      cancelOnError: false,
    );
  }

  final Socket _socket;
  final _bytes = StreamController<List<int>>.broadcast();
  final _lines = StreamController<String>.broadcast();
  final _pending = StringBuffer();
  var _closed = false;

  /// Connects to the terminal, retrying while it is not yet listening.
  ///
  /// The terminal only exists once `CreateServerSocketTerminal` has run, so a
  /// caller that issues the init commands and connects immediately will race
  /// it. Defaults mirror `RenodeClient.connect` (30s of 500ms attempts).
  static Future<UartClient> connect(
    String host,
    int port, {
    int retries = 60,
    Duration retryDelay = const Duration(milliseconds: 500),
    Duration timeout = const Duration(seconds: 5),
  }) async {
    Object? last;
    for (var attempt = 0; attempt < retries; attempt++) {
      try {
        // Ownership passes to the returned UartClient, which closes it.
        // ignore: close_sinks
        final socket = await Socket.connect(host, port, timeout: timeout);
        socket.setOption(SocketOption.tcpNoDelay, true);
        return UartClient._(socket);
      } on SocketException catch (e) {
        last = e;
        if (attempt < retries - 1) await Future<void>.delayed(retryDelay);
      }
    }
    throw UartConnectException(
        'No UART terminal at $host:$port after $retries attempts. '
        'Was "emulation CreateServerSocketTerminal $port" issued, and is the '
        'port published from the container? ($last)');
  }

  /// Every byte the firmware has written since connecting.
  Stream<List<int>> get bytes => _bytes.stream;

  /// [bytes] decoded as UTF-8 and split on newlines, with `\r` stripped.
  ///
  /// Partial lines are buffered until their terminator arrives, so a line
  /// split across TCP segments is delivered once, whole. Anything still
  /// unterminated when the connection closes is emitted as a final line.
  Stream<String> get lines => _lines.stream;

  void write(List<int> data) {
    if (_closed) throw StateError('UartClient is closed');
    _socket.add(data);
  }

  void writeString(String s) => write(utf8.encode(s));

  /// Completes with the first line matching [pattern], or throws on timeout.
  ///
  /// Subscribes before you act, so call it and keep the future rather than
  /// awaiting it before triggering whatever produces the output.
  Future<String> waitForLine(
    Pattern pattern, {
    Duration timeout = const Duration(seconds: 30),
  }) =>
      lines.firstWhere((l) => l.contains(pattern)).timeout(
            timeout,
            onTimeout: () => throw TimeoutException(
                'No UART line matching "$pattern" within ${timeout.inSeconds}s',
                timeout),
          );

  /// Collects lines until [count] have arrived or [timeout] elapses,
  /// whichever comes first. Returns what it got either way.
  Future<List<String>> collectLines(
    int count, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final out = <String>[];
    final done = Completer<void>();
    final sub = lines.listen((l) {
      out.add(l);
      if (out.length >= count && !done.isCompleted) done.complete();
    });
    try {
      await done.future.timeout(timeout, onTimeout: () {});
    } finally {
      await sub.cancel();
    }
    return out;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close();
    } finally {
      _socket.destroy();
      _closeControllers();
    }
  }

  void _feedLines(List<int> data) {
    // allowMalformed: firmware emits partial sequences and raw control bytes;
    // a decode error must not kill the stream.
    _pending.write(utf8.decode(data, allowMalformed: true));
    final text = _pending.toString();
    if (!text.contains('\n')) return;
    final parts = text.split('\n');
    _pending
      ..clear()
      ..write(parts.removeLast()); // trailing partial line
    for (final p in parts) {
      _lines.add(p.endsWith('\r') ? p.substring(0, p.length - 1) : p);
    }
  }

  void _closeControllers() {
    final tail = _pending.toString();
    if (tail.isNotEmpty && !_lines.isClosed) {
      _lines.add(tail.endsWith('\r') ? tail.substring(0, tail.length - 1) : tail);
    }
    _pending.clear();
    if (!_bytes.isClosed) unawaited(_bytes.close());
    if (!_lines.isClosed) unawaited(_lines.close());
  }
}
