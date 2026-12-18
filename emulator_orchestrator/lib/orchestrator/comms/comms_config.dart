import '../../data/models/comms_assignment.dart';

/// Built-in host-side devices a peripheral endpoint can be attached to.
///
/// `zero` and `random` are gone with the UDP request/response model: over a
/// byte stream there is no read to fill. See `device_handler.dart`.
enum CommsDeviceHandlerKind { silent, echo, scripted }

/// Per-protocol endpoint configuration.
///
/// ## One definition, not three
///
/// This used to disagree with itself in three places: `defaultCommsConfigs`
/// built configs with `virtualized: true`, the UI's
/// `commsProtocolConfigProvider` built them with `virtualized: false`, and
/// this constructor defaulted every protocol to port 1234 regardless. Which
/// one a run got depended on which surface started it. [defaultPort] and
/// [defaultsFor] below are now the only source, and the constructor requires
/// a port so it cannot quietly invent one.
class CommsProtocolConfig {
  const CommsProtocolConfig({
    required this.port,
    this.handler = CommsDeviceHandlerKind.silent,
    this.attached = false,
  });

  /// TCP port of the peripheral's socket endpoint — the one Renode opens with
  /// `CreateServerSocketTerminal`, which Resect connects *to*. The old field
  /// of the same name was a UDP port Resect listened on.
  final int port;

  final CommsDeviceHandlerKind handler;

  /// Whether Resect attaches a host-side device to this bus.
  ///
  /// Named for what it does. The old `virtualized` meant "replace the
  /// firmware's driver with a forwarding hook", which is no longer a thing
  /// that happens.
  final bool attached;

  CommsProtocolConfig copyWith({
    int? port,
    CommsDeviceHandlerKind? handler,
    bool? attached,
  }) =>
      CommsProtocolConfig(
        port: port ?? this.port,
        handler: handler ?? this.handler,
        attached: attached ?? this.attached,
      );

  Map<String, dynamic> toJson() => {
        'port': port,
        'handler': handler.name,
        'attached': attached,
      };

  /// Tolerant on every field: this is session configuration, and a value a
  /// newer build wrote should not stop an older one opening the project.
  factory CommsProtocolConfig.fromJson(
    Map<String, dynamic> json, {
    int fallbackPort = 1234,
  }) =>
      CommsProtocolConfig(
        port: (json['port'] as num?)?.toInt() ?? fallbackPort,
        handler: CommsDeviceHandlerKind.values.firstWhere(
          (h) => h.name == json['handler'],
          orElse: () => CommsDeviceHandlerKind.silent,
        ),
        attached: json['attached'] as bool? ?? false,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CommsProtocolConfig &&
          other.port == port &&
          other.handler == handler &&
          other.attached == attached);

  @override
  int get hashCode => Object.hash(port, handler, attached);

  @override
  String toString() =>
      'CommsProtocolConfig(port: $port, handler: ${handler.name}, '
      'attached: $attached)';
}

/// The one table of default ports.
int defaultPort(CommsClass protocol) => switch (protocol) {
      CommsClass.i2c => 1234,
      CommsClass.spi => 1235,
      CommsClass.uart => 1236,
      CommsClass.unclassified => 0,
    };

/// Defaults for [classes]. Nothing is attached by default: connecting a
/// host-side device is a change in what the firmware sees, and must be asked
/// for rather than assumed.
Map<CommsClass, CommsProtocolConfig> defaultsFor(Set<CommsClass> classes) => {
      for (final c in classes)
        if (c != CommsClass.unclassified)
          c: CommsProtocolConfig(port: defaultPort(c)),
    };

/// Merges user-set configs over the defaults **per protocol**.
///
/// The UI used to decide this wholesale: if any one protocol was switched on,
/// the whole tab's configs won, and otherwise the defaults did — so switching
/// on UART silently replaced the I2C port too, and switching nothing on
/// discarded a port the user had typed. Resolution is per protocol now.
Map<CommsClass, CommsProtocolConfig> resolveCommsConfigs({
  required Set<CommsClass> classes,
  Map<CommsClass, CommsProtocolConfig> overrides = const {},
}) {
  final out = defaultsFor(classes);
  for (final e in overrides.entries) {
    if (e.key == CommsClass.unclassified) continue;
    out[e.key] = e.value;
  }
  return out;
}

Map<String, dynamic> commsConfigsToJson(
        Map<CommsClass, CommsProtocolConfig> configs) =>
    {for (final e in configs.entries) e.key.name: e.value.toJson()};

Map<CommsClass, CommsProtocolConfig> commsConfigsFromJson(
    Map<String, dynamic> json) {
  final out = <CommsClass, CommsProtocolConfig>{};
  for (final e in json.entries) {
    final cls = CommsClass.values.firstWhere(
      (c) => c.name == e.key,
      orElse: () => CommsClass.unclassified,
    );
    if (cls == CommsClass.unclassified) continue;
    out[cls] = CommsProtocolConfig.fromJson(
      (e.value as Map).cast<String, dynamic>(),
      fallbackPort: defaultPort(cls),
    );
  }
  return out;
}
