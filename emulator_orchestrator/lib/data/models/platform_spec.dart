/// The peripherals a project adds on top of its base `.repl`, and the
/// derived platform description those peripherals render into.
///
/// Named `PlatformSpec` rather than `Platform` to avoid colliding with
/// `dart:io`'s `Platform`.
///
/// ## The rule this type exists to enforce
///
/// The user's original `.repl` ([Emulator.baseImagePath]) is **read-only
/// input and is never written**. One `.repl` is routinely shared by several
/// projects — in this repo's own workdir, `stm32wb05_empty.repl` is the base
/// image for four `.emu` files and `mps2-an385.repl` for three — so mutating
/// it would silently change every project pointing at it.
///
/// All derived platform content therefore lives in the `.emu`: both the
/// structured [peripherals] (authoritative for editing) and the whole
/// [renderedRepl] text (what actually boots). Storing the rendered text in
/// full, rather than only the additions, makes a project self-contained from
/// the moment it is created: if someone edits the shared original afterwards,
/// this project still boots exactly what it booted last time. The original is
/// a seed at import, not a live dependency — [sourceReplSha256] records which
/// bytes seeded it so drift can be surfaced rather than silently absorbed.
library;

/// Where a peripheral instance came from, so the UI can tell what Resect
/// proposed from what the user committed to, and so regeneration never
/// silently clobbers hand edits.
enum PeripheralOrigin {
  /// Written by the user.
  userAuthored,

  /// Proposed from the SVD / platform index / classifier corroboration.
  discovered,

  /// Emitted by Resect — e.g. a `RegisterShim` sized from an address block.
  generated,
}

/// Argument types a Monitor method accepts. Used to render an input in the
/// peripheral-interaction UI and to format the Monitor command.
enum MonitorArgType { integer, string, boolean }

/// One parameter of a [MonitorMethodEndpoint].
class MonitorMethodArg {
  final String name;
  final MonitorArgType type;

  const MonitorMethodArg({required this.name, required this.type});

  Map<String, dynamic> toJson() => {'name': name, 'type': type.name};

  factory MonitorMethodArg.fromJson(Map<String, dynamic> json) => MonitorMethodArg(
        name: json['name'] as String? ?? '',
        type: _enumByName(MonitorArgType.values, json['type'], MonitorArgType.integer),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MonitorMethodArg && other.name == name && other.type == type);

  @override
  int get hashCode => Object.hash(name, type);

  @override
  String toString() => 'MonitorMethodArg(${type.name} $name)';
}

/// How the host reaches a peripheral.
///
/// There is deliberately **no uniform per-protocol injection contract**,
/// because Renode does not have one. UART peripherals reach the host as a
/// byte stream over a socket terminal; `DA16200_I2C` is driven by calling
/// `PushSample(x, y, z)` on the instance from the Monitor; `DA16200_SPI` has
/// no host path at all — it answers the firmware from a backing flash file.
sealed class PeripheralEndpoint {
  const PeripheralEndpoint();

  Map<String, dynamic> toJson();

  static PeripheralEndpoint? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    return switch (json['kind']) {
      'socketBridge' => SocketBridgeEndpoint(
          port: (json['port'] as num?)?.toInt() ?? 0,
          bridgeName: json['bridgeName'] as String? ?? '',
          flushOnConnect: json['flushOnConnect'] as bool? ?? false,
        ),
      'monitorMethod' => MonitorMethodEndpoint(
          method: json['method'] as String? ?? '',
          args: ((json['args'] as List<dynamic>?) ?? const [])
              .map((e) => MonitorMethodArg.fromJson(e as Map<String, dynamic>))
              .toList(),
        ),
      // Unknown kinds read as "no endpoint" rather than throwing, so a project
      // written by a newer build still loads. See the note on tolerant reads
      // in [PeripheralInstance.fromJson].
      _ => null,
    };
  }
}

/// A TCP byte stream: Renode listens, Resect dials in.
///
/// Renders to the pair of Monitor commands already available in the `renode`
/// package as `createUartSocketBridge` and `connectDeviceToBus`:
/// `emulation CreateServerSocketTerminal <port> "<bridgeName>" false` then
/// `connector Connect sysbus.<instance> <bridgeName>`.
class SocketBridgeEndpoint extends PeripheralEndpoint {
  final int port;
  final String bridgeName;

  /// Renode's `flushOnConnect`: **discard** output buffered before a client
  /// attached.
  ///
  /// The name reads like "deliver what's pending", and it means the opposite.
  /// `SocketServerProvider.cs:426` replaces the pending queue with a fresh
  /// empty one when a client connects:
  ///
  /// ```csharp
  /// if(flushOnConnect) { queue = new ConcurrentQueue<byte[]>(); }
  /// ```
  ///
  /// Verified by experiment: with it true, output transmitted before
  /// connecting never arrives.
  ///
  /// Defaults to **false** so a client that attaches after boot still
  /// receives what the firmware already printed — Resect connects only after
  /// issuing the init commands, so early output would otherwise be lost. Set
  /// true to start from a clean slate, at the cost of that backlog.
  final bool flushOnConnect;

  const SocketBridgeEndpoint({
    required this.port,
    required this.bridgeName,
    this.flushOnConnect = false,
  });

  @override
  Map<String, dynamic> toJson() => {
        'kind': 'socketBridge',
        'port': port,
        'bridgeName': bridgeName,
        'flushOnConnect': flushOnConnect,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SocketBridgeEndpoint &&
          other.port == port &&
          other.bridgeName == bridgeName &&
          other.flushOnConnect == flushOnConnect);

  @override
  int get hashCode => Object.hash(port, bridgeName, flushOnConnect);

  @override
  String toString() => 'SocketBridgeEndpoint(:$port as "$bridgeName")';
}

/// A named method invoked on the peripheral instance from the Monitor.
///
/// The worked example is `DA16200_I2C.PushSample(short x, short y, short z)`,
/// which queues an accelerometer reading into a 64-deep FIFO and pulses the
/// instance's IRQ — i.e. it means "the sensor took a reading", not "write
/// these bytes to the I2C bus". The method is specific to the peripheral, so
/// the endpoint carries its name and parameters rather than assuming a shape.
class MonitorMethodEndpoint extends PeripheralEndpoint {
  final String method;
  final List<MonitorMethodArg> args;

  const MonitorMethodEndpoint({required this.method, this.args = const []});

  @override
  Map<String, dynamic> toJson() => {
        'kind': 'monitorMethod',
        'method': method,
        'args': args.map((a) => a.toJson()).toList(),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is MonitorMethodEndpoint &&
          other.method == method &&
          _listEq(other.args, args));

  @override
  int get hashCode => Object.hash(method, Object.hashAll(args));

  @override
  String toString() =>
      'MonitorMethodEndpoint($method/${args.length})';
}

/// Where a peripheral sits on a bus.
///
/// [addresses] is a list because a `.repl` may register one peripheral at
/// several points — the DA16200's internal SRAM is visible at `0x00080000`,
/// `0x20000000` and `0x02000000`. An empty list means the peripheral is
/// attached to the bus with no address (`cpu: CPU.CortexM @ sysbus`,
/// `eth0: Network.Generic_Ethernet @ sysbus`).
///
/// A null [PeripheralInstance.attachment] means not bus-attached at all —
/// `Generic_UART` derives from `NullRegistrationPointPeripheralContainer`, so
/// it has no bus address and firmware cannot reach it through memory.
class PeripheralAttachment {
  final String bus;
  final List<int> addresses;

  const PeripheralAttachment({this.bus = 'sysbus', this.addresses = const []});

  Map<String, dynamic> toJson() => {'bus': bus, 'addresses': addresses};

  factory PeripheralAttachment.fromJson(Map<String, dynamic> json) =>
      PeripheralAttachment(
        bus: json['bus'] as String? ?? 'sysbus',
        addresses: ((json['addresses'] as List<dynamic>?) ?? const [])
            .map((e) => (e as num).toInt())
            .toList(),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PeripheralAttachment &&
          other.bus == bus &&
          _listEq(other.addresses, addresses));

  @override
  int get hashCode => Object.hash(bus, Object.hashAll(addresses));

  @override
  String toString() =>
      'PeripheralAttachment($bus, ${addresses.map((a) => '0x${a.toRadixString(16)}').join(', ')})';
}

/// One peripheral declared in the derived `.repl`.
class PeripheralInstance {
  /// Instance name as it appears in the `.repl` and in Monitor commands —
  /// `uart0`, `i2c`, `xfc`.
  final String name;

  /// Renode type name, including its namespace prefix where the `.repl` uses
  /// one: `UART.DA16200_UART`, `Memory.MappedMemory`, `RegisterShim`.
  final String type;

  /// Null means not attached to any bus.
  final PeripheralAttachment? attachment;

  /// Signal connections, keyed by the peripheral's signal name:
  /// `{'IRQ': 'nvic@0'}`, `{'RTCInterrupt': 'nvic@22'}`.
  final Map<String, String> connections;

  /// Constructor/property lines, rendered verbatim after the declaration.
  ///
  /// Values are stored **exactly as they must appear in the `.repl`**,
  /// quoting included: `{'backingFile': '"/workdir/da16200_sflash.bin"',
  /// 'persist': 'true', 'size': '0x1000'}`. Storing the literal token keeps
  /// the model lossless without a type system for repl values; the renderer
  /// emits it unchanged.
  final Map<String, String> params;

  /// How the host reaches this peripheral, if at all.
  final PeripheralEndpoint? endpoint;

  final PeripheralOrigin origin;

  const PeripheralInstance({
    required this.name,
    required this.type,
    this.attachment,
    this.connections = const {},
    this.params = const {},
    this.endpoint,
    this.origin = PeripheralOrigin.userAuthored,
  });

  PeripheralInstance copyWith({
    String? name,
    String? type,
    PeripheralAttachment? attachment,
    bool clearAttachment = false,
    Map<String, String>? connections,
    Map<String, String>? params,
    PeripheralEndpoint? endpoint,
    bool clearEndpoint = false,
    PeripheralOrigin? origin,
  }) =>
      PeripheralInstance(
        name: name ?? this.name,
        type: type ?? this.type,
        attachment: clearAttachment ? null : (attachment ?? this.attachment),
        connections: connections ?? this.connections,
        params: params ?? this.params,
        endpoint: clearEndpoint ? null : (endpoint ?? this.endpoint),
        origin: origin ?? this.origin,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': type,
        if (attachment != null) 'attachment': attachment!.toJson(),
        if (connections.isNotEmpty) 'connections': connections,
        if (params.isNotEmpty) 'params': params,
        if (endpoint != null) 'endpoint': endpoint!.toJson(),
        'origin': origin.name,
      };

  /// Reads tolerantly: an unrecognized `origin` or endpoint `kind` degrades
  /// to a sensible default rather than throwing. `CommsAssignment.fromJson`
  /// uses a bare `byName`, which makes an `.emu` unloadable the moment an
  /// enum shrinks; this type does not repeat that.
  factory PeripheralInstance.fromJson(Map<String, dynamic> json) => PeripheralInstance(
        name: json['name'] as String? ?? '',
        type: json['type'] as String? ?? '',
        attachment: json['attachment'] == null
            ? null
            : PeripheralAttachment.fromJson(
                json['attachment'] as Map<String, dynamic>),
        connections: ((json['connections'] as Map<String, dynamic>?) ?? const {})
            .map((k, v) => MapEntry(k, v as String)),
        params: ((json['params'] as Map<String, dynamic>?) ?? const {})
            .map((k, v) => MapEntry(k, v as String)),
        endpoint:
            PeripheralEndpoint.fromJson(json['endpoint'] as Map<String, dynamic>?),
        origin: _enumByName(
            PeripheralOrigin.values, json['origin'], PeripheralOrigin.userAuthored),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PeripheralInstance &&
          other.name == name &&
          other.type == type &&
          other.attachment == attachment &&
          _mapEq(other.connections, connections) &&
          _mapEq(other.params, params) &&
          other.endpoint == endpoint &&
          other.origin == origin);

  @override
  int get hashCode => Object.hash(
        name,
        type,
        attachment,
        Object.hashAllUnordered(connections.entries.map((e) => Object.hash(e.key, e.value))),
        Object.hashAllUnordered(params.entries.map((e) => Object.hash(e.key, e.value))),
        endpoint,
        origin,
      );

  @override
  String toString() => 'PeripheralInstance($name: $type, ${origin.name})';
}

/// A project's platform additions plus the `.repl` they render into.
class PlatformSpec {
  final List<PeripheralInstance> peripherals;

  /// The whole derived `.repl` text — what is uploaded and actually boots.
  /// Null before the project has rendered once.
  final String? renderedRepl;

  /// SHA-256 of the original `.repl` at the moment it seeded this project.
  /// Lets the UI report that the shared original has since changed, instead
  /// of silently re-absorbing someone else's edit. Null when unknown.
  final String? sourceReplSha256;

  const PlatformSpec({
    this.peripherals = const [],
    this.renderedRepl,
    this.sourceReplSha256,
  });

  bool get isEmpty => peripherals.isEmpty && renderedRepl == null;

  PlatformSpec copyWith({
    List<PeripheralInstance>? peripherals,
    String? renderedRepl,
    bool clearRenderedRepl = false,
    String? sourceReplSha256,
  }) =>
      PlatformSpec(
        peripherals: peripherals ?? this.peripherals,
        renderedRepl:
            clearRenderedRepl ? null : (renderedRepl ?? this.renderedRepl),
        sourceReplSha256: sourceReplSha256 ?? this.sourceReplSha256,
      );

  Map<String, dynamic> toJson() => {
        'peripherals': peripherals.map((p) => p.toJson()).toList(),
        if (renderedRepl != null) 'rendered_repl': renderedRepl,
        if (sourceReplSha256 != null) 'source_repl_sha256': sourceReplSha256,
      };

  factory PlatformSpec.fromJson(Map<String, dynamic> json) => PlatformSpec(
        peripherals: ((json['peripherals'] as List<dynamic>?) ?? const [])
            .map((e) => PeripheralInstance.fromJson(e as Map<String, dynamic>))
            .toList(),
        renderedRepl: json['rendered_repl'] as String?,
        sourceReplSha256: json['source_repl_sha256'] as String?,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PlatformSpec &&
          _listEq(other.peripherals, peripherals) &&
          other.renderedRepl == renderedRepl &&
          other.sourceReplSha256 == sourceReplSha256);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(peripherals), renderedRepl, sourceReplSha256);

  @override
  String toString() =>
      'PlatformSpec(${peripherals.length} peripherals, rendered: ${renderedRepl != null})';
}

/// Reads an enum by name, falling back instead of throwing on an unknown
/// value — so a project written by a newer build still loads.
T _enumByName<T extends Enum>(List<T> values, Object? name, T fallback) {
  if (name is! String) return fallback;
  for (final v in values) {
    if (v.name == name) return v;
  }
  return fallback;
}

bool _listEq<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _mapEq<K, V>(Map<K, V> a, Map<K, V> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (!b.containsKey(e.key) || b[e.key] != e.value) return false;
  }
  return true;
}
