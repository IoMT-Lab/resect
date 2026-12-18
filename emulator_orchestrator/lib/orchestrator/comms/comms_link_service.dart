import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../config/env_config.dart';
import '../../services/platform/uart_client.dart';
import 'device_handler.dart';

/// Thrown when a peripheral's endpoint cannot be reached.
class LinkUnavailableException implements Exception {
  final String peripheral;
  final int port;
  final String detail;
  const LinkUnavailableException(this.peripheral, this.port, this.detail);

  @override
  String toString() =>
      'LinkUnavailableException($peripheral on tcp/$port: $detail)';
}

/// What a terminal needs from the far end of a peripheral's endpoint.
///
/// [PeripheralLink] is the only production implementation, but its
/// constructor is private and takes a connected socket, so without this
/// interface nothing could render a terminal without standing up real IO —
/// which does not work under a widget test's fake clock.
abstract class TerminalPort {
  String get peripheral;
  int get port;
  bool get isConnected;

  /// Bytes the firmware emitted.
  Stream<List<int>> get bytes;

  /// Bytes sent to the firmware, so a view can echo what was typed.
  Stream<List<int>> get sent;

  void writeString(String s);
}

/// One live connection between a modeled peripheral and a host-side device.
class PeripheralLink implements TerminalPort {
  PeripheralLink._(this.peripheral, this.port, this._client, this._handler,
      {void Function()? onClosed}) {
    _sub = _client.bytes.listen(
      (data) async {
        final reply = await _handler.onBytes(Uint8List.fromList(data));
        if (reply.isNotEmpty && !_closed) _client.write(reply);
      },
      // The far end can go away without anyone calling close() — Renode is
      // reset, or the run ends and the socket terminal disappears. UartClient
      // closes its controllers when the socket does, so the stream ending is
      // the signal. Without this, isConnected kept reporting true for a link
      // to nothing, and a UI dot driven by it was simply wrong.
      onDone: () {
        if (_closed) return;
        _closed = true;
        onClosed?.call();
      },
    );
  }

  /// The `.repl` name of the peripheral this is attached to.
  @override
  final String peripheral;

  @override
  final int port;
  final UartClient _client;
  final DeviceHandler _handler;
  late final StreamSubscription<List<int>> _sub;
  var _closed = false;

  /// Real state, not a configuration flag: true while the socket is open.
  @override
  bool get isConnected => !_closed;

  /// Everything the firmware has emitted, for a UI that wants to show traffic
  /// rather than assert that traffic is happening.
  @override
  Stream<List<int>> get bytes => _client.bytes;

  /// Bytes sent *to* the firmware, so a terminal can echo what was typed —
  /// the firmware's own driver decides whether to echo, and most do not.
  @override
  Stream<List<int>> get sent => _sentController.stream;

  final _sentController = StreamController<List<int>>.broadcast();

  /// Send bytes to the firmware.
  ///
  /// The attached [DeviceHandler] answers automatically; this is the other
  /// caller — a person typing into a terminal. Both write to the same socket,
  /// which is correct: a UART has one wire in each direction regardless of
  /// who is driving it.
  void write(List<int> data) {
    if (_closed || data.isEmpty) return;
    _client.write(data);
    _sentController.add(data);
  }

  @override
  void writeString(String s) => write(utf8.encode(s));

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub.cancel();
    await _sentController.close();
    await _client.close();
  }
}

/// Attaches host-side devices to the modeled peripherals' endpoints.
///
/// Replaces `CommsBusService`, which hosted a UDP server per protocol for the
/// Python forwarding hooks to dial out to. There are no forwarding hooks any
/// more: the firmware drives a real peripheral, Renode opens a socket terminal
/// for it, and Resect connects *in*. So the unit of attachment is a
/// peripheral instance, not a protocol — a platform with two UARTs has two
/// endpoints on two ports, which the old per-protocol keying could not
/// express.
class CommsLinkService {
  final Map<String, PeripheralLink> _links = {};
  final _changes = StreamController<List<PeripheralLink>>.broadcast();

  /// Emits the current set of links whenever one is attached, detached, or
  /// drops on its own.
  ///
  /// The service is a mutable object, so anything holding it has no way to
  /// know when its contents change. A UI pane built on it rendered whatever
  /// was true the last time it happened to rebuild for some other reason —
  /// which meant a terminal that should appear when a run starts did not, and
  /// a connected indicator kept showing a link that had already dropped.
  Stream<List<PeripheralLink>> get changes => _changes.stream;

  void _notify() {
    if (!_changes.isClosed) _changes.add(links.toList(growable: false));
  }

  /// Whether a host-side device is attached to [peripheral] right now.
  ///
  /// This asks the link, not the config. The panel that reported a protocol as
  /// "listening" purely because its Virtualize checkbox was ticked is exactly
  /// what this exists to replace.
  bool isAttached(String peripheral) =>
      _links[peripheral]?.isConnected ?? false;

  PeripheralLink? link(String peripheral) => _links[peripheral];

  Iterable<PeripheralLink> get links => _links.values;

  /// Connects to [peripheral]'s socket endpoint and pumps it through
  /// [handler]. Re-attaching replaces any existing link for that peripheral.
  ///
  /// [host] defaults to wherever Renode is — `RENODE_HOST`, or `localhost`.
  /// It used to default to `127.0.0.1`, which is only right when Renode runs
  /// on the same machine with the port published. In the compose stack Renode
  /// is its own container, the serial port listens there, and loopback from
  /// the Resect container reaches the Resect container.
  Future<PeripheralLink> attach({
    required String peripheral,
    required int port,
    required DeviceHandler handler,
    String? host,
    int retries = 60,
    Duration retryDelay = const Duration(milliseconds: 500),
  }) async {
    await detach(peripheral);
    final target = host ?? EnvConfig.renodeHost();
    final UartClient client;
    try {
      client = await UartClient.connect(target, port,
          retries: retries, retryDelay: retryDelay);
    } on UartConnectException catch (e) {
      throw LinkUnavailableException(peripheral, port, e.message);
    }
    final link = PeripheralLink._(peripheral, port, client, handler,
        onClosed: _notify);
    _links[peripheral] = link;
    _notify();
    return link;
  }

  Future<void> detach(String peripheral) async {
    final link = _links.remove(peripheral);
    if (link == null) return;
    await link.close();
    _notify();
  }

  Future<void> dispose() async {
    final all = _links.values.toList();
    _links.clear();
    for (final l in all) {
      await l.close();
    }
    _notify();
    await _changes.close();
  }
}
