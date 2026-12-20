/// A per-symbol record of which artifact this project has chosen as the
/// preferred substitute for a given function, plus how strongly that
/// choice is supported by evidence.
///
/// Bindings are the per-project compatibility overlay: same artifact body
/// (e.g. the catalog `return 0` template) can carry fidelity 0.0 against
/// one symbol (no binding — falls back to the artifact's intrinsic floor)
/// and 0.25 against another (classifier rule 2 matched the decomp). They
/// sit alongside [hookOverrides] (forced) and [hookPreferences] (soft
/// re-order) on the [Emulator] data model and serialize into the `.emu`
/// JSON as the `hook_bindings` map.
///
/// `provenance` is a free-form string distinguishing the binding's source
/// — `classifier:rule<N>` / `llm:<modelTag>` / `harness+judge` / `user`.
/// The synthesizer doesn't interpret it; downstream consumers (the
/// pre-synthesis report, the manifest, the Hook Database dialog) use it
/// to label rows for the user.
class HookBinding {
  const HookBinding({
    required this.artifactId,
    required this.fidelity,
    required this.provenance,
    required this.createdAt,
    this.scope,
    this.targetInstance,
    this.validation = MappingValidation.untested,
    this.validationDetail,
    this.validatedAt,
  });

  /// Primary-key id of the artifact in the global artifact DB.
  final int artifactId;

  /// 0.0–1.0. The synthesizer's iteration uses this (when present) as the
  /// candidate-sort key, falling back to `Artifacts.intrinsicScore` for
  /// candidates without a matching binding.
  final double fidelity;

  /// Source label — `classifier:rule3` / `llm:gemma4:e4b` / `harness+judge` /
  /// `user`. Used by reporters; opaque to the synthesizer.
  final String provenance;

  /// When this binding was recorded. Useful for downstream UIs that need
  /// to surface "this binding is stale" hints once Stage 3 (harness +
  /// scorer) lands.
  final DateTime createdAt;

  /// Renode `AddHookAtSymbol` scope (the 3rd arg) that should be used
  /// when this binding's hook is deployed. Null = no scope (Renode
  /// spins up a fresh Python interpreter per call). Stateful hooks
  /// — counters, busy-ready toggles, comms read/write pairs — need a
  /// non-null scope or their module-level state evaporates between
  /// invocations. Stateless hooks ignore scope.
  ///
  /// Catalog templates set this correctly: `returnHook` → null,
  /// `incrementHook(fn)` → fn (per-symbol isolation), comms hooks →
  /// protocol name (shared across an i2c/spi/uart bus). The classifier
  /// surfaces it via `cls.hook.scope`; the seeder threads it onto the
  /// binding.
  final String? scope;

  /// Renode path of the device this hook forwards to — `sysbus.uart`.
  ///
  /// Set only on a comms mapping: a hook that carries a driver function's
  /// payload to one of the fork's register-less generic devices instead of
  /// substituting for the function. Null on every ordinary binding, which is
  /// also what distinguishes the two — a mapping is a binding that points at
  /// a device, so there is no separate "is a mapping" flag to disagree with
  /// it.
  final String? targetInstance;

  /// Whether this mapping has been shown to actually move bytes.
  ///
  /// Always [MappingValidation.untested] until the round trip has run. This
  /// is the field that answers "do not let the model run wild": an unchecked
  /// mapping sits in the same list as a checked one, saying so. Meaningless
  /// on an ordinary binding, which is why it reads untested there and nothing
  /// displays it.
  final MappingValidation validation;

  /// What the check saw — the reason for a failure, or what came back on a
  /// pass. Plain words, for the row a person reads.
  final String? validationDetail;

  /// When the check last ran. Null while untested.
  final DateTime? validatedAt;

  HookBinding copyWith({
    int? artifactId,
    double? fidelity,
    String? provenance,
    DateTime? createdAt,
    String? scope,
    bool clearScope = false,
    String? targetInstance,
    bool clearTargetInstance = false,
    MappingValidation? validation,
    String? validationDetail,
    DateTime? validatedAt,
  }) => HookBinding(
    artifactId: artifactId ?? this.artifactId,
    fidelity: fidelity ?? this.fidelity,
    provenance: provenance ?? this.provenance,
    createdAt: createdAt ?? this.createdAt,
    scope: clearScope ? null : (scope ?? this.scope),
    targetInstance: clearTargetInstance
        ? null
        : (targetInstance ?? this.targetInstance),
    validation: validation ?? this.validation,
    validationDetail: validationDetail ?? this.validationDetail,
    validatedAt: validatedAt ?? this.validatedAt,
  );

  Map<String, dynamic> toJson() => {
    'artifact_id': artifactId,
    'fidelity': fidelity,
    'provenance': provenance,
    'created_at': createdAt.toIso8601String(),
    if (scope != null && scope!.isNotEmpty) 'scope': scope,
    if (targetInstance != null && targetInstance!.isNotEmpty)
      'target_instance': targetInstance,
    if (validation != MappingValidation.untested) 'validation': validation.name,
    if (validationDetail != null) 'validation_detail': validationDetail,
    if (validatedAt != null) 'validated_at': validatedAt!.toIso8601String(),
  };

  factory HookBinding.fromJson(Map<String, dynamic> json) {
    // Normalize empty-string scope to null so callers don't have to
    // special-case both. Mirrors how `hookOverrideScopes` is treated
    // at the synthesizer's pre-seed sites.
    final rawScope = json['scope'] as String?;
    final scope = (rawScope == null || rawScope.isEmpty) ? null : rawScope;
    final rawTarget = json['target_instance'] as String?;
    return HookBinding(
      artifactId: json['artifact_id'] as int,
      fidelity: (json['fidelity'] as num).toDouble(),
      provenance: json['provenance'] as String,
      createdAt: DateTime.parse(json['created_at'] as String),
      scope: scope,
      targetInstance: (rawTarget == null || rawTarget.isEmpty)
          ? null
          : rawTarget,
      validation: _validationByName(json['validation']),
      validationDetail: json['validation_detail'] as String?,
      validatedAt: switch (json['validated_at']) {
        final String t => DateTime.tryParse(t),
        _ => null,
      },
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HookBinding &&
          other.artifactId == artifactId &&
          other.fidelity == fidelity &&
          other.provenance == provenance &&
          other.createdAt == createdAt &&
          other.scope == scope &&
          other.targetInstance == targetInstance &&
          other.validation == validation &&
          other.validationDetail == validationDetail &&
          other.validatedAt == validatedAt);

  @override
  int get hashCode => Object.hash(
    artifactId,
    fidelity,
    provenance,
    createdAt,
    scope,
    targetInstance,
    validation,
    validationDetail,
    validatedAt,
  );

  @override
  String toString() =>
      'HookBinding(artifactId: $artifactId, fidelity: ${fidelity.toStringAsFixed(2)}, '
      'provenance: $provenance${scope != null ? ', scope: $scope' : ''}'
      '${targetInstance != null ? ', forwards to: $targetInstance' : ''})';
}

/// Whether a comms mapping has been shown to move bytes.
///
/// An authored hook is a claim about the firmware until something checks it.
/// The check is the round trip in §8 of the comms plan: attach an echo device,
/// call the transmit function, see the bytes come back.
enum MappingValidation {
  /// Nothing has checked this mapping. The honest default.
  untested,

  /// The round trip ran and the bytes came back.
  passed,

  /// The round trip ran and something was wrong. The reason is in
  /// [HookBinding.validationDetail].
  failed,
}

/// Tolerant read: a value this build does not know reads as untested rather
/// than making the whole project fail to load.
MappingValidation _validationByName(Object? name) {
  if (name is! String) return MappingValidation.untested;
  for (final v in MappingValidation.values) {
    if (v.name == name) return v;
  }
  return MappingValidation.untested;
}
