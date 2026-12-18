/// Communication-bus classification for a single symbol in the call graph.
///
/// Resect's Comms tab groups firmware functions by the bus protocol they
/// drive (i2c / spi / uart), plus a catch-all `unclassified` bucket for
/// protocol-matched-but-ambiguous symbols and for user-moved items.
///
/// The classification no longer drives hooks. Under the modeled-peripheral
/// model the firmware's own driver runs against a Renode peripheral, so there
/// is nothing to intercept; what the classification is *for* is corroborating
/// which peripherals the firmware actually uses, and naming the symbols that
/// exercise them. See `services/platform/peripheral_matcher.dart`, which uses
/// it to narrow the catalog.
class CommsAssignment {
  final CommsClass protocol;

  const CommsAssignment({required this.protocol});

  CommsAssignment copyWith({CommsClass? protocol}) =>
      CommsAssignment(protocol: protocol ?? this.protocol);

  Map<String, dynamic> toJson() => {'protocol': protocol.name};

  /// Tolerant of values this build does not know.
  ///
  /// A strict `byName` here made a shrinking [CommsClass] turn every existing
  /// `.emu` into a generic load failure, and the field is advisory — losing
  /// one symbol's bucket is not worth refusing to open the project. Projects
  /// written before the hook-based model was removed also carry a `role`,
  /// which is read and discarded.
  factory CommsAssignment.fromJson(Map<String, dynamic> json) =>
      CommsAssignment(
        protocol: CommsClass.values.firstWhere(
          (c) => c.name == json['protocol'],
          orElse: () => CommsClass.unclassified,
        ),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CommsAssignment && other.protocol == protocol);

  @override
  int get hashCode => protocol.hashCode;

  @override
  String toString() => 'CommsAssignment(protocol: ${protocol.name})';
}

/// The four classification buckets surfaced in the Comms tab.
///
/// `i2c`/`spi`/`uart` are real comms protocols; `unclassified` is a catch-all
/// for symbols whose protocol-substring match was ambiguous or that the user
/// moved here.
enum CommsClass { i2c, spi, uart, unclassified }
