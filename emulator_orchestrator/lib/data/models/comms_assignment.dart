/// Communication-bus classification for a single symbol in the call graph.
///
/// Resect's Comms tab groups firmware functions by the bus protocol they
/// drive (i2c / spi / uart), plus a catch-all `unclassified` bucket for
/// protocol-matched-but-ambiguous symbols and for user-moved items.
///
/// Classification is evidence, not a hook decision. It corroborates which
/// peripherals the firmware actually uses and names the symbols that exercise
/// them — see `services/platform/peripheral_matcher.dart`, which uses it to
/// narrow the catalog. When a peripheral is served by forwarding rather than
/// by a modeled part, the same assignment also carries the reviewable claims
/// a forwarding hook was authored from: [direction] and [emptyContract].
class CommsAssignment {
  final CommsClass protocol;

  /// Which way the payload moves, as read out of the function's own
  /// decompilation — not from its name.
  ///
  /// Null means nobody has established it: an unclassified symbol, a setup
  /// routine that moves no payload, or a data path nothing has looked at yet.
  /// The old `CommsRole` was guessed from substrings and missed `putc`/`getc`
  /// and `tx`/`rx` outright; nothing here derives this from the name.
  final CommsDirection? direction;

  /// What a receive function hands back when no data is waiting, in words —
  /// "returns -1 when no character", "blocks until a byte arrives".
  ///
  /// This is the claim that fails silently when it is wrong: a `getc` that
  /// answers 0 for "nothing" while its caller treats 0 as a valid NUL byte
  /// corrupts the stream and raises nothing. It is kept in plain language, on
  /// the assignment, so a human can disagree with it without reading Python.
  final String? emptyContract;

  /// Who established this assignment.
  final CommsProvenance provenance;

  const CommsAssignment({
    required this.protocol,
    this.direction,
    this.emptyContract,
    this.provenance = CommsProvenance.classifier,
  });

  CommsAssignment copyWith({
    CommsClass? protocol,
    CommsDirection? direction,
    bool clearDirection = false,
    String? emptyContract,
    bool clearEmptyContract = false,
    CommsProvenance? provenance,
  }) => CommsAssignment(
    protocol: protocol ?? this.protocol,
    direction: clearDirection ? null : (direction ?? this.direction),
    emptyContract: clearEmptyContract
        ? null
        : (emptyContract ?? this.emptyContract),
    provenance: provenance ?? this.provenance,
  );

  Map<String, dynamic> toJson() => {
    'protocol': protocol.name,
    if (direction != null) 'direction': direction!.name,
    if (emptyContract != null) 'empty_contract': emptyContract,
    if (provenance != CommsProvenance.classifier) 'provenance': provenance.name,
  };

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
        direction: _enumOrNull(CommsDirection.values, json['direction']),
        emptyContract: json['empty_contract'] as String?,
        provenance:
            _enumOrNull(CommsProvenance.values, json['provenance']) ??
            CommsProvenance.classifier,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CommsAssignment &&
          other.protocol == protocol &&
          other.direction == direction &&
          other.emptyContract == emptyContract &&
          other.provenance == provenance);

  @override
  int get hashCode =>
      Object.hash(protocol, direction, emptyContract, provenance);

  @override
  String toString() =>
      'CommsAssignment(protocol: ${protocol.name}, '
      'direction: ${direction?.name}, '
      'emptyContract: $emptyContract, provenance: ${provenance.name})';
}

T? _enumOrNull<T extends Enum>(List<T> values, Object? name) {
  if (name is! String) return null;
  for (final v in values) {
    if (v.name == name) return v;
  }
  return null;
}

/// The four classification buckets surfaced in the Comms tab.
///
/// `i2c`/`spi`/`uart` are real comms protocols; `unclassified` is a catch-all
/// for symbols whose protocol-substring match was ambiguous or that the user
/// moved here.
enum CommsClass { i2c, spi, uart, unclassified }

/// Which way a comms function moves its payload.
///
/// `transmit` is firmware → device, `receive` is device → firmware. A
/// function that does both — a full-duplex SPI transfer, say — is `transfer`.
enum CommsDirection { transmit, receive, transfer }

/// Who established a [CommsAssignment].
///
/// Needed because "existing wins" in the merge cannot otherwise tell a
/// deliberate user choice from a stale suggestion a previous classifier run
/// persisted.
enum CommsProvenance {
  /// The name-pattern classifier.
  classifier,

  /// A person, in the Comms tab.
  user,

  /// Derived by the model while authoring a forwarding hook.
  llm,
}
