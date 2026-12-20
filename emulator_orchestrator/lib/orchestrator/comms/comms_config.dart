import '../../data/models/comms_assignment.dart';

/// Built-in host-side devices a peripheral endpoint can be attached to.
///
/// `zero` and `random` are gone with the UDP request/response model: over a
/// byte stream there is no read to fill. See `device_handler.dart`.
enum CommsDeviceHandlerKind { silent, echo, scripted }

/// What host-side device sits on the far end of ONE peripheral's endpoint.
///
/// ## Keyed by peripheral, not by protocol
///
/// This used to be one config per bus, so a board with `uart0` and `uart1`
/// got a single Attach decision and a single handler for both — you could
/// not echo one and leave the other alone. The link service underneath was
/// converted to per-peripheral long ago; its own comment says the unit of
/// attachment is a peripheral instance, and the config was left behind.
/// This is the config catching up.
///
/// ## The port is not here
///
/// A peripheral's port lives on its endpoint in the platform, and that is
/// the only copy. Holding a second one here is what made the port box a
/// display of a number nothing used: the box said 1300 while the socket
/// stayed on 1236. Changing a port is an edit to the platform.
class CommsDeviceConfig {
  const CommsDeviceConfig({
    this.handler = CommsDeviceHandlerKind.silent,
    this.attached = false,
    this.replies = const {},
  });

  final CommsDeviceHandlerKind handler;

  /// Whether Resect attaches a host-side device to this peripheral.
  ///
  /// Named for what it does. The old `virtualized` meant "replace the
  /// firmware's driver with a forwarding hook", which is no longer a thing
  /// that happens.
  ///
  /// It says what was *asked for*. Whether a device is really on the far end
  /// is a different question, answered by the live link.
  final bool attached;

  /// What a [CommsDeviceHandlerKind.scripted] device answers: the trimmed
  /// line the firmware sent, mapped to the text to send back.
  ///
  /// Empty for every other handler kind. It lives here rather than being
  /// passed in at attach time because it is a project decision — "when this
  /// firmware says X, the device says Y" — and has to survive a reload like
  /// the port and the handler choice do.
  final Map<String, String> replies;

  CommsDeviceConfig copyWith({
    CommsDeviceHandlerKind? handler,
    bool? attached,
    Map<String, String>? replies,
  }) => CommsDeviceConfig(
    handler: handler ?? this.handler,
    attached: attached ?? this.attached,
    replies: replies ?? this.replies,
  );

  Map<String, dynamic> toJson() => {
    'handler': handler.name,
    'attached': attached,
    if (replies.isNotEmpty) 'replies': replies,
  };

  /// Tolerant on every field: this is session configuration, and a value a
  /// newer build wrote should not stop an older one opening the project.
  /// A legacy `port` key is read and discarded — the platform holds it now.
  factory CommsDeviceConfig.fromJson(Map<String, dynamic> json) =>
      CommsDeviceConfig(
        handler: CommsDeviceHandlerKind.values.firstWhere(
          (h) => h.name == json['handler'],
          orElse: () => CommsDeviceHandlerKind.silent,
        ),
        attached: json['attached'] as bool? ?? false,
        replies: switch (json['replies']) {
          final Map<dynamic, dynamic> m => {
            for (final e in m.entries) '${e.key}': '${e.value}',
          },
          _ => const {},
        },
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CommsDeviceConfig &&
          other.handler == handler &&
          other.attached == attached &&
          _sameReplies(other.replies, replies));

  @override
  int get hashCode => Object.hash(handler, attached, _repliesHash(replies));

  @override
  String toString() =>
      'CommsDeviceConfig(handler: ${handler.name}, '
      'attached: $attached, replies: ${replies.length})';
}

/// Maps are compared by identity, so [CommsDeviceConfig] needs these to keep
/// `==` structural. Riverpod suppresses a rebuild when the new state equals the
/// old one, so an identity comparison here would make an edited reply table
/// look like a change every time and an unchanged one look edited after a
/// reload.
///
/// `package:collection` would supply `MapEquality`, but it is not a dependency
/// of this package and nothing else here needs it.
bool _sameReplies(Map<String, String> a, Map<String, String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (b[e.key] != e.value) return false;
  }
  return true;
}

/// Order-independent, so two equal tables built in different orders hash the
/// same.
int _repliesHash(Map<String, String> replies) {
  var h = 0;
  for (final e in replies.entries) {
    h ^= Object.hash(e.key, e.value);
  }
  return h;
}

/// The one table of default ports.
int defaultPort(CommsClass protocol) => switch (protocol) {
  CommsClass.i2c => 1234,
  CommsClass.spi => 1235,
  CommsClass.uart => 1236,
  CommsClass.unclassified => 0,
};

/// Nothing is attached by default: connecting a host-side device changes what
/// the firmware sees, and must be asked for rather than assumed.
const defaultDeviceConfig = CommsDeviceConfig();

Map<String, dynamic> commsDevicesToJson(
  Map<String, CommsDeviceConfig> devices,
) => {for (final e in devices.entries) e.key: e.value.toJson()};

Map<String, CommsDeviceConfig> commsDevicesFromJson(
  Map<String, dynamic> json,
) => {
  for (final e in json.entries)
    e.key: CommsDeviceConfig.fromJson((e.value as Map).cast<String, dynamic>()),
};

/// Read a pre-rekey project's per-protocol configs onto its peripherals.
///
/// Each peripheral inherits the config its protocol carried, which is what
/// the old shape meant in every case it could express. The legacy `port` is
/// dropped: peripherals already hold their own, and a port typed for a
/// peripheral that was never created has nothing to apply to.
Map<String, CommsDeviceConfig> migrateProtocolConfigs({
  required Map<String, dynamic> legacy,
  required Iterable<({String name, CommsClass? protocol})> peripherals,
}) {
  final byProtocol = <CommsClass, CommsDeviceConfig>{};
  for (final e in legacy.entries) {
    final cls = CommsClass.values.firstWhere(
      (c) => c.name == e.key,
      orElse: () => CommsClass.unclassified,
    );
    if (cls == CommsClass.unclassified) continue;
    byProtocol[cls] = CommsDeviceConfig.fromJson(
      (e.value as Map).cast<String, dynamic>(),
    );
  }
  return {
    for (final p in peripherals)
      if (byProtocol[p.protocol] case final config?) p.name: config,
  };
}
