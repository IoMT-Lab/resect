import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Why a synthesizer run stopped. Kept DISTINCT from
/// [SynthesisManifest.failedSymbol] so a control-flow outcome
/// (max-iterations reached, user cancel) is never stored in a
/// symbol-name field and then mistaken for a hookable symbol.
enum SynthesisTerminationReason {
  /// Firmware ran the clean-execution window with no unhandled access.
  cleanRun,

  /// A real symbol exhausted all its candidate hooks.
  symbolExhausted,

  /// A forced override for a real symbol failed; the run bailed.
  forcedOverrideFailed,

  /// The iteration cap was reached (no clean run, no exhaustion yet).
  maxIterations,

  /// The user cancelled the run.
  cancelled,

  /// The firmware halted for something other than an unhandled access — an
  /// `endAt` symbol, a wait-for-interrupt, a fault — and nothing resumed it
  /// before the wait expired.
  ///
  /// Distinct from [cancelled]: nobody asked for this, the run simply had
  /// nothing further to do. There is no symbol to hook, because the pause
  /// named no unhandled access.
  pausedNotResumed,
}

/// Parse a [SynthesisTerminationReason] from its `.name`; tolerant of
/// null / unknown values (legacy manifests) → null.
SynthesisTerminationReason? terminationReasonFromName(String? name) {
  if (name == null) return null;
  for (final r in SynthesisTerminationReason.values) {
    if (r.name == name) return r;
  }
  return null;
}

/// Per-run record of the synthesizer's per-symbol decisions, written
/// to disk alongside the project as `manifests/<run_id>.json` and
/// rendered visually in the post-synthesis report tab.
///
/// The manifest is the load-bearing artifact that lets a future
/// reader (LLM, CLI tool, the user opening a project months later)
/// reconstruct *why* synthesis settled where it did — not just which
/// hooks ended up applied, but the decision provenance (forced
/// override / comms / warm-start / binding / iteration fallback /
/// LLM on-demand) and any prior failed attempts.
///
/// **Schema versioning.** [manifestVersion] is bumped on additive
/// shape changes; the parser accepts every published version it
/// knows about. v1 (the original shipping shape) carried only
/// decisions + a run-outcome block. v2 adds run-level metrics
/// (`metrics`, `executedSymbols`, `timing`) alongside the existing
/// fields, and an optional `autoTuneRound` on each
/// [ManifestDecision]. v1 manifests load into the v2 reader with
/// all new fields null; v2 manifests carry the new fields populated.
class SynthesisManifest {
  const SynthesisManifest({
    required this.manifestVersion,
    required this.elfHash,
    required this.elfFileName,
    required this.synthesizerRunId,
    required this.result,
    required this.decisions,
    this.failedSymbol,
    this.lastPauseSymbol,
    this.terminationReason,
    this.finalExecutionSymbol,
    this.recentExecutionTrace,
    this.metrics,
    this.executedSymbols,
    this.timing,
    this.stops,
    this.phaseTimings,
    this.census,
  });

  /// Schema version. Bump on shape changes; the parser accepts every
  /// version this build understands ([_supportedVersions]). Manifests
  /// written by this build use [_currentManifestVersion].
  final int manifestVersion;

  /// SHA-256 of the firmware ELF this run targeted. Lets a future
  /// manifest-diff view detect when the firmware changed under it.
  final String elfHash;

  /// Filename of the firmware ELF — for human-readable display.
  final String elfFileName;

  /// Unique run identifier — typically the run's start timestamp
  /// (ISO-8601) which doubles as both the manifest filename and a
  /// stable cross-reference for the synthesis-report UI.
  final String synthesizerRunId;

  /// Top-level run outcome: success/fail, iteration count, wall
  /// time. Subset of the data carried by the live [SynthesizerResult].
  final ManifestRunResult result;

  /// One [ManifestDecision] per symbol that received a hook during
  /// this run, in iteration-apply order. Symbols the synthesizer
  /// never touched (because emulation never paused at them) aren't
  /// included — the manifest records *decisions*, not the call graph.
  final List<ManifestDecision> decisions;

  /// The symbol whose hook candidates were exhausted (or whose
  /// forced override failed) — non-null iff `result.success == false`.
  final String? failedSymbol;

  /// The LAST symbol the firmware tried to call (via an unhandled
  /// access) before the synthesizer terminated, regardless of
  /// `result.success`. Distinct from [failedSymbol]:
  ///   - On `success == false`: typically equal to [failedSymbol].
  ///   - On `success == true`: the symbol where the firmware last
  ///     paused even though all paused symbols had hooks — i.e. the
  ///     end of the trace, useful for the LLM advisor when deciding
  ///     "where is the firmware actually stuck".
  /// Null on legacy manifests that pre-date the field. Optional
  /// (no schema-version bump).
  final String? lastPauseSymbol;

  /// Why the run stopped (`cleanRun` / `symbolExhausted` /
  /// `forcedOverrideFailed` / `maxIterations` / `cancelled`). Carries
  /// control-flow outcomes so they never have to be smuggled through
  /// [failedSymbol]. Null on legacy manifests. Additive (no schema
  /// bump).
  final SynthesisTerminationReason? terminationReason;

  /// The most recent function the firmware ENTERED before the run ended
  /// — "where execution actually got to," populated even on a clean
  /// (never-paused) run. Distinct from [failedSymbol] (last fault) and
  /// [lastPauseSymbol] (last unhandled-access pause), both of which are
  /// null/stale on a clean quiescent end. Null on legacy manifests.
  /// Additive (no schema bump).
  final String? finalExecutionSymbol;

  /// The last N functions entered before the run ended, oldest→newest
  /// (ends at [finalExecutionSymbol]) — the PATH into where execution
  /// stopped, so the call that led to a sink (e.g. an error handler) is
  /// visible. Null on legacy manifests. Additive.
  final List<String>? recentExecutionTrace;

  /// Run-level aggregate fidelity metrics (v2+). Populated by the
  /// caller after the synthesizer returns, by running
  /// [FidelityCalculator] against the manifest's decisions + the
  /// run's executed symbols + the call graph. Null on v1 manifests
  /// loaded from disk.
  final ManifestMetrics? metrics;

  /// Symbols the firmware actually reached during this run (v2+).
  /// Subset of the call graph; used by the coverage-fidelity
  /// computation and by the closed-loop orchestrator's progress
  /// signal. Null on v1 manifests.
  final List<String>? executedSymbols;

  /// Optional per-iteration wall-clock timing (v2+). Each entry
  /// captures one iteration of the synthesizer's main loop. Null
  /// when not captured (cheap-build mode); populated when a richer
  /// timing breakdown is asked for.
  final List<IterationTiming>? timing;

  /// Every stop condition the run hit, in order, each stamped with
  /// elapsed run time — "time to first emulator crash" is the first
  /// entry. Null on manifests that pre-date the field. Additive.
  final List<StopTiming>? stops;

  /// Where the run's wall time went beyond raw emulation: hook
  /// candidate selection vs LLM hook generation. Null on manifests
  /// that pre-date the field. Additive.
  final PhaseTimings? phaseTimings;

  /// Counts of the artifacts feeding this synthesis (hook catalog,
  /// bindings, classifications, RAG chunks, Ghidra rows). Null on
  /// manifests that pre-date the field. Additive.
  final ArtifactCensus? census;

  /// Manifest versions this build can parse. The most recent
  /// version in this set is what newly-built manifests are tagged
  /// with ([_currentManifestVersion]).
  static const _supportedVersions = {1, 2};
  static const _currentManifestVersion = 2;

  /// Version this build stamps onto new manifests. Exposed for the
  /// manifest builder and tests; consumers should generally read
  /// [manifestVersion] off a constructed manifest instead.
  static int get currentVersion => _currentManifestVersion;

  Map<String, dynamic> toJson() => {
        'manifest_version': manifestVersion,
        'elf_hash': elfHash,
        'elf_file_name': elfFileName,
        'synthesizer_run_id': synthesizerRunId,
        'result': result.toJson(),
        'decisions': decisions.map((d) => d.toJson()).toList(),
        if (failedSymbol != null) 'failed_symbol': failedSymbol,
        if (lastPauseSymbol != null) 'last_pause_symbol': lastPauseSymbol,
        if (terminationReason != null)
          'termination_reason': terminationReason!.name,
        if (finalExecutionSymbol != null)
          'final_execution_symbol': finalExecutionSymbol,
        if (recentExecutionTrace != null)
          'recent_execution_trace': recentExecutionTrace,
        if (metrics != null) 'metrics': metrics!.toJson(),
        if (executedSymbols != null) 'executed_symbols': executedSymbols,
        if (timing != null)
          'timing': timing!.map((t) => t.toJson()).toList(),
        if (stops != null) 'stops': stops!.map((s) => s.toJson()).toList(),
        if (phaseTimings != null) 'phase_timings': phaseTimings!.toJson(),
        if (census != null) 'census': census!.toJson(),
      };

  factory SynthesisManifest.fromJson(Map<String, dynamic> json) {
    final version = json['manifest_version'] as int;
    if (!_supportedVersions.contains(version)) {
      throw FormatException(
        'Unsupported synthesis-manifest version: $version '
        '(this build understands versions ${_supportedVersions.join(", ")}).',
      );
    }
    return SynthesisManifest(
      manifestVersion: version,
      elfHash: json['elf_hash'] as String,
      elfFileName: json['elf_file_name'] as String,
      synthesizerRunId: json['synthesizer_run_id'] as String,
      result:
          ManifestRunResult.fromJson(json['result'] as Map<String, dynamic>),
      decisions: (json['decisions'] as List<dynamic>)
          .map((e) =>
              ManifestDecision.fromJson(e as Map<String, dynamic>))
          .toList(),
      failedSymbol: json['failed_symbol'] as String?,
      lastPauseSymbol: json['last_pause_symbol'] as String?,
      terminationReason:
          terminationReasonFromName(json['termination_reason'] as String?),
      finalExecutionSymbol: json['final_execution_symbol'] as String?,
      recentExecutionTrace: (json['recent_execution_trace'] as List<dynamic>?)
          ?.map((e) => e as String)
          .toList(),
      metrics: json['metrics'] == null
          ? null
          : ManifestMetrics.fromJson(json['metrics'] as Map<String, dynamic>),
      executedSymbols: (json['executed_symbols'] as List<dynamic>?)
          ?.map((e) => e as String)
          .toList(),
      timing: (json['timing'] as List<dynamic>?)
          ?.map((e) => IterationTiming.fromJson(e as Map<String, dynamic>))
          .toList(),
      stops: (json['stops'] as List<dynamic>?)
          ?.map((e) => StopTiming.fromJson(e as Map<String, dynamic>))
          .toList(),
      phaseTimings: json['phase_timings'] == null
          ? null
          : PhaseTimings.fromJson(
              json['phase_timings'] as Map<String, dynamic>),
      census: json['census'] == null
          ? null
          : ArtifactCensus.fromJson(json['census'] as Map<String, dynamic>),
    );
  }

  /// Return a copy of this manifest with the v2 enrichment fields
  /// (`metrics`, `executedSymbols`, `timing`) populated. Used by the
  /// synthesis caller after the workflow returns to fold in
  /// [FidelityCalculator] output without re-building the rest of
  /// the manifest.
  SynthesisManifest withMetrics({
    required ManifestMetrics metrics,
    required List<String> executedSymbols,
    List<IterationTiming>? timing,
    List<StopTiming>? stops,
    PhaseTimings? phaseTimings,
    ArtifactCensus? census,
  }) =>
      SynthesisManifest(
        manifestVersion: manifestVersion,
        elfHash: elfHash,
        elfFileName: elfFileName,
        synthesizerRunId: synthesizerRunId,
        result: result,
        decisions: decisions,
        failedSymbol: failedSymbol,
        lastPauseSymbol: lastPauseSymbol,
        terminationReason: terminationReason,
        finalExecutionSymbol: finalExecutionSymbol,
        recentExecutionTrace: recentExecutionTrace,
        metrics: metrics,
        executedSymbols: executedSymbols,
        timing: timing ?? this.timing,
        stops: stops ?? this.stops,
        phaseTimings: phaseTimings ?? this.phaseTimings,
        census: census ?? this.census,
      );

  /// Return a copy with the auto-tune round's telemetry folded in —
  /// the advisor / custom-hook-authoring wall times (onto
  /// [phaseTimings]) and the artifact census. Called by the auto-tune
  /// engine before the round report is emitted so the written
  /// `round_NN_manifest.json` is the complete per-round record and a
  /// disk reader loses nothing versus the in-memory report.
  SynthesisManifest withRoundTelemetry({
    double? advisorSeconds,
    double? roundHookGenSeconds,
    ArtifactCensus? census,
  }) {
    final pt = phaseTimings;
    final folded = (advisorSeconds == null && roundHookGenSeconds == null)
        ? pt
        : (pt ?? const PhaseTimings(selectionSeconds: 0, generationSeconds: 0))
            .withRoundTimings(
            advisorSeconds: advisorSeconds,
            roundHookGenSeconds: roundHookGenSeconds,
          );
    return SynthesisManifest(
      manifestVersion: manifestVersion,
      elfHash: elfHash,
      elfFileName: elfFileName,
      synthesizerRunId: synthesizerRunId,
      result: result,
      decisions: decisions,
      failedSymbol: failedSymbol,
      lastPauseSymbol: lastPauseSymbol,
      terminationReason: terminationReason,
      finalExecutionSymbol: finalExecutionSymbol,
      recentExecutionTrace: recentExecutionTrace,
      metrics: metrics,
      executedSymbols: executedSymbols,
      timing: timing,
      stops: stops,
      phaseTimings: folded,
      census: census ?? this.census,
    );
  }

  /// Format the manifest as pretty-printed JSON ready to write to
  /// disk. Uses a 2-space indent to keep diffs readable.
  String toPrettyJson() =>
      const JsonEncoder.withIndent('  ').convert(toJson());
}

/// Top-level outcome embedded in the manifest. Distinct from the
/// in-memory [SynthesizerResult] because the manifest stays serialized
/// for the long haul and shouldn't carry references to ephemeral
/// per-run code-state maps.
class ManifestRunResult {
  const ManifestRunResult({
    required this.success,
    required this.totalIterations,
    required this.durationSeconds,
  });

  final bool success;
  final int totalIterations;
  final double durationSeconds;

  Map<String, dynamic> toJson() => {
        'success': success,
        'total_iterations': totalIterations,
        'duration_seconds': durationSeconds,
      };

  factory ManifestRunResult.fromJson(Map<String, dynamic> json) =>
      ManifestRunResult(
        success: json['success'] as bool,
        totalIterations: json['total_iterations'] as int,
        durationSeconds: (json['duration_seconds'] as num).toDouble(),
      );
}

/// Run-level aggregate fidelity metrics (manifest v2+).
///
/// Produced by [FidelityCalculator] over the manifest's hooked symbols
/// + the run's executed symbols + the project call graph, then folded
/// into the manifest via [SynthesisManifest.withMetrics] before
/// persistence. The closed-loop LLM orchestrator reads these directly
/// instead of recomputing each round.
class ManifestMetrics {
  const ManifestMetrics({
    required this.overallFidelity,
    required this.coverageFidelity,
    required this.subgraphFidelity,
    required this.intactCount,
    required this.degradedCount,
    required this.hookedCount,
    this.executedCount,
    this.totalSymbols,
  });

  /// Overall weighted fidelity across the whole call graph. 0–1.
  final double overallFidelity;

  /// Fidelity averaged over only the functions traversed during this
  /// run. Null if no traversal data was captured.
  final double? coverageFidelity;

  /// Fidelity averaged over only functions on paths between the
  /// project's configured start/stop symbols. Null if start/stop are
  /// not set on the project.
  final double? subgraphFidelity;

  /// Functions whose fidelity stayed at 1.0 after propagation.
  final int intactCount;

  /// Functions transitively affected (0.0 < fidelity < 1.0).
  final int degradedCount;

  /// Functions directly hooked (fidelity forced to efficacy, default 0.0).
  final int hookedCount;

  /// Coverage as recorded numbers: symbols executed this run and the
  /// call graph's total, so readers (reports, UI) never recompute the
  /// ratio. Null on manifests enriched before these were recorded.
  final int? executedCount;
  final int? totalSymbols;

  /// Executed / total, or null when either side wasn't recorded (or the
  /// graph was empty).
  double? get coverageRatio {
    final e = executedCount;
    final t = totalSymbols;
    if (e == null || t == null || t == 0) return null;
    return e / t;
  }

  Map<String, dynamic> toJson() => {
        'overall_fidelity': overallFidelity,
        if (coverageFidelity != null) 'coverage_fidelity': coverageFidelity,
        if (subgraphFidelity != null) 'subgraph_fidelity': subgraphFidelity,
        'intact_count': intactCount,
        'degraded_count': degradedCount,
        'hooked_count': hookedCount,
        if (executedCount != null) 'executed_count': executedCount,
        if (totalSymbols != null) 'total_symbols': totalSymbols,
      };

  factory ManifestMetrics.fromJson(Map<String, dynamic> json) =>
      ManifestMetrics(
        overallFidelity: (json['overall_fidelity'] as num).toDouble(),
        coverageFidelity: (json['coverage_fidelity'] as num?)?.toDouble(),
        subgraphFidelity: (json['subgraph_fidelity'] as num?)?.toDouble(),
        intactCount: json['intact_count'] as int,
        degradedCount: json['degraded_count'] as int,
        hookedCount: json['hooked_count'] as int,
        executedCount: json['executed_count'] as int?,
        totalSymbols: json['total_symbols'] as int?,
      );
}

/// Per-iteration wall-clock timing (manifest v2+). Optional; null
/// list means the caller chose not to capture per-iteration timing
/// for this run.
class IterationTiming {
  const IterationTiming({
    required this.iterationIndex,
    required this.wallClockSeconds,
  });

  final int iterationIndex;
  final double wallClockSeconds;

  Map<String, dynamic> toJson() => {
        'iteration_index': iterationIndex,
        'wall_clock_seconds': wallClockSeconds,
      };

  factory IterationTiming.fromJson(Map<String, dynamic> json) =>
      IterationTiming(
        iterationIndex: json['iteration_index'] as int,
        wallClockSeconds:
            (json['wall_clock_seconds'] as num).toDouble(),
      );
}

/// One stop condition hit during a run, stamped with the run clock.
/// "Time to first emulator crash" is the first entry of the manifest's
/// `stops` list.
class StopTiming {
  const StopTiming({
    required this.elapsedSeconds,
    required this.kind,
    this.symbol,
  });

  /// Run wall time when the stop occurred.
  final double elapsedSeconds;

  /// `unhandled_access` (a fault the synthesizer will hook),
  /// `pause` (a non-fault pause), or `clean_exit` (the run ended
  /// without further stops).
  final String kind;

  /// The symbol involved, when the stop names one.
  final String? symbol;

  Map<String, dynamic> toJson() => {
        'elapsed_seconds': elapsedSeconds,
        'kind': kind,
        if (symbol != null) 'symbol': symbol,
      };

  factory StopTiming.fromJson(Map<String, dynamic> json) => StopTiming(
        elapsedSeconds: (json['elapsed_seconds'] as num).toDouble(),
        kind: json['kind'] as String,
        symbol: json['symbol'] as String?,
      );
}

/// Where a run's wall time went beyond raw emulation.
class PhaseTimings {
  const PhaseTimings({
    required this.selectionSeconds,
    required this.generationSeconds,
    this.advisorSeconds,
    this.roundHookGenSeconds,
  });

  /// Time spent choosing hook candidates (DB lookup, ranking,
  /// preference reorder, group planning).
  final double selectionSeconds;

  /// Time spent in LLM hook authoring (the synthesizer's fallback).
  final double generationSeconds;

  /// Auto-tune only: wall time of the round's advisor (recommendation)
  /// LLM call. Null on plain synthesis runs and pre-fold manifests.
  final double? advisorSeconds;

  /// Auto-tune only: wall time of the round's custom-hook authoring
  /// pass, when one ran. Displayed as part of generation time.
  final double? roundHookGenSeconds;

  /// Copy with the auto-tune round fields folded in.
  PhaseTimings withRoundTimings({
    double? advisorSeconds,
    double? roundHookGenSeconds,
  }) =>
      PhaseTimings(
        selectionSeconds: selectionSeconds,
        generationSeconds: generationSeconds,
        advisorSeconds: advisorSeconds ?? this.advisorSeconds,
        roundHookGenSeconds: roundHookGenSeconds ?? this.roundHookGenSeconds,
      );

  Map<String, dynamic> toJson() => {
        'selection_seconds': selectionSeconds,
        'generation_seconds': generationSeconds,
        if (advisorSeconds != null) 'advisor_seconds': advisorSeconds,
        if (roundHookGenSeconds != null)
          'round_hook_gen_seconds': roundHookGenSeconds,
      };

  factory PhaseTimings.fromJson(Map<String, dynamic> json) => PhaseTimings(
        selectionSeconds: (json['selection_seconds'] as num).toDouble(),
        generationSeconds: (json['generation_seconds'] as num).toDouble(),
        advisorSeconds: (json['advisor_seconds'] as num?)?.toDouble(),
        roundHookGenSeconds:
            (json['round_hook_gen_seconds'] as num?)?.toDouble(),
      );
}

/// Counts of the artifacts feeding a synthesis run — how much knowledge
/// the loop had to work with. Reported per round and cumulatively.
class ArtifactCensus {
  const ArtifactCensus({
    required this.hookArtifacts,
    required this.hookBindings,
    required this.forcedOverrides,
    required this.commsAssignments,
    required this.groupMembers,
    required this.ragChunksByKind,
    required this.signatures,
    required this.decompilations,
    this.chip,
    this.chipCorpusChunksByKind = const {},
  });

  /// Hook bodies in the artifact DB. NOTE: the firmware-scoped query
  /// ignores the ELF hash today (known debt), so this counts the whole
  /// catalog — reports label it accordingly.
  final int hookArtifacts;
  final int hookBindings;
  final int forcedOverrides;
  final int commsAssignments;

  /// Symbols belonging to recognized object groups.
  final int groupMembers;

  /// RAG chunks by source kind (docs / symbols / hooks /
  /// decompilations …). Empty when no RAG index exists.
  final Map<String, int> ragChunksByKind;

  /// Ghidra-derived rows for this firmware (0 when extraction never ran).
  final int signatures;
  final int decompilations;

  /// Detected MCU part (e.g. STM32WB05), or null when unidentified.
  final String? chip;

  /// Shared chip-corpus chunks by kind (svd_register / sdk_header /
  /// sdk_source / datasheet). Empty when no corpus fed this run — the
  /// audit answer to "did this round have SDK context".
  final Map<String, int> chipCorpusChunksByKind;

  int get chipCorpusChunksTotal =>
      chipCorpusChunksByKind.values.fold(0, (a, b) => a + b);

  int get ragChunksTotal =>
      ragChunksByKind.values.fold(0, (a, b) => a + b);

  int get total =>
      hookArtifacts +
      hookBindings +
      forcedOverrides +
      commsAssignments +
      groupMembers +
      ragChunksTotal +
      signatures +
      decompilations;

  Map<String, dynamic> toJson() => {
        'hook_artifacts': hookArtifacts,
        'hook_bindings': hookBindings,
        'forced_overrides': forcedOverrides,
        'comms_assignments': commsAssignments,
        'group_members': groupMembers,
        'rag_chunks_by_kind': ragChunksByKind,
        'signatures': signatures,
        'decompilations': decompilations,
        if (chip != null) 'chip': chip,
        if (chipCorpusChunksByKind.isNotEmpty)
          'chip_corpus_chunks_by_kind': chipCorpusChunksByKind,
      };

  factory ArtifactCensus.fromJson(Map<String, dynamic> json) =>
      ArtifactCensus(
        hookArtifacts: json['hook_artifacts'] as int? ?? 0,
        hookBindings: json['hook_bindings'] as int? ?? 0,
        forcedOverrides: json['forced_overrides'] as int? ?? 0,
        commsAssignments: json['comms_assignments'] as int? ?? 0,
        groupMembers: json['group_members'] as int? ?? 0,
        ragChunksByKind: (json['rag_chunks_by_kind'] as Map<String, dynamic>?)
                ?.map((k, v) => MapEntry(k, v as int)) ??
            const {},
        signatures: json['signatures'] as int? ?? 0,
        decompilations: json['decompilations'] as int? ?? 0,
        chip: json['chip'] as String?,
        chipCorpusChunksByKind:
            (json['chip_corpus_chunks_by_kind'] as Map<String, dynamic>?)
                    ?.map((k, v) => MapEntry(k, v as int)) ??
                const {},
      );
}

/// One decision made by the synthesizer for one symbol during one run.
///
/// The fields shadow [HookDecision] plus runtime-only data
/// (iteration index, prior failed attempts, LLM telemetry). The
/// pre-synthesis report shows what *will* happen; this records what
/// *did* happen.
class ManifestDecision {
  const ManifestDecision({
    required this.symbol,
    required this.appliedHook,
    required this.decisionKind,
    required this.decisionSource,
    this.fidelityAtDecision,
    this.iterationIndex,
    this.previousAttempts,
    this.llmInvocation,
    this.autoTuneRound,
  });

  final String symbol;
  final AppliedHook appliedHook;
  final ManifestDecisionKind decisionKind;

  /// Provenance string capturing *why* this decision was made.
  /// Examples: `user.hookOverrides`, `comms:i2c_read`,
  /// `warm_start`, `classifier:rule-3-counter-global`,
  /// `llm:gemma4:e4b`, `default_template:return_0`.
  final String decisionSource;

  /// The fidelity value used at the moment of selection. Set for
  /// binding-driven decisions (where the binding's fidelity is the
  /// sort key) and for iteration-fallback decisions (where the
  /// artifact's intrinsic score is the sort key). Null for
  /// override / comms / warm-start where fidelity doesn't apply.
  final double? fidelityAtDecision;

  /// 0-based iteration loop index for iteration-fallback and
  /// llm-on-demand decisions. Null for pre-seeded decisions
  /// (override / comms / warm-start) — those happen before the
  /// loop starts.
  final int? iterationIndex;

  /// Earlier artifacts tried for this symbol before the applied
  /// hook stuck. Empty/null when the first try worked.
  final List<PreviousAttempt>? previousAttempts;

  /// LLM telemetry for `llm_on_demand` decisions; null otherwise.
  final LlmInvocation? llmInvocation;

  /// When this decision was driven by an overlay change the
  /// closed-loop LLM orchestrator wrote during a specific auto-tune
  /// round, the round index lands here. Null for decisions outside
  /// auto-tune sessions or for the baseline (round 0) run.
  final int? autoTuneRound;

  Map<String, dynamic> toJson() => {
        'symbol': symbol,
        'applied_hook': appliedHook.toJson(),
        'decision_kind': decisionKind.jsonName,
        'decision_source': decisionSource,
        if (fidelityAtDecision != null)
          'fidelity_at_decision': fidelityAtDecision,
        if (iterationIndex != null) 'iteration_index': iterationIndex,
        if (previousAttempts != null && previousAttempts!.isNotEmpty)
          'previous_attempts':
              previousAttempts!.map((p) => p.toJson()).toList(),
        if (llmInvocation != null) 'llm_invocation': llmInvocation!.toJson(),
        if (autoTuneRound != null) 'auto_tune_round': autoTuneRound,
      };

  factory ManifestDecision.fromJson(Map<String, dynamic> json) =>
      ManifestDecision(
        symbol: json['symbol'] as String,
        appliedHook: AppliedHook.fromJson(
            json['applied_hook'] as Map<String, dynamic>),
        decisionKind: ManifestDecisionKind.fromJson(
            json['decision_kind'] as String),
        decisionSource: json['decision_source'] as String,
        fidelityAtDecision:
            (json['fidelity_at_decision'] as num?)?.toDouble(),
        iterationIndex: json['iteration_index'] as int?,
        previousAttempts: (json['previous_attempts'] as List<dynamic>?)
            ?.map((e) => PreviousAttempt.fromJson(e as Map<String, dynamic>))
            .toList(),
        llmInvocation: json['llm_invocation'] == null
            ? null
            : LlmInvocation.fromJson(
                json['llm_invocation'] as Map<String, dynamic>),
        autoTuneRound: json['auto_tune_round'] as int?,
      );
}

/// The hook that was actually applied to a symbol, identified by a
/// SHA-256 of the code body so a future manifest reader can verify
/// the body hasn't drifted, plus the [artifactId] when the hook
/// came from a DB row.
///
/// [artifactId] is nullable because comms hooks are catalog-built
/// at synthesis time (no DB row), and warm-start hooks carry just
/// the code without a back-reference to the artifact the prior run
/// used. The [bodyHash] is the content-addressed identifier that
/// always works.
class AppliedHook {
  const AppliedHook({
    required this.bodyHash,
    this.artifactId,
    this.scope,
  });

  final int? artifactId;
  final String bodyHash;
  final String? scope;

  /// Compute the SHA-256 of [body] as a hex string. Same hash used
  /// by [ArtifactLibraryService.hashElfFile] for ELF files — the
  /// manifest stays consistent with the rest of the project's
  /// content-addressed identifiers.
  static String hashBody(String body) =>
      sha256.convert(utf8.encode(body)).toString();

  Map<String, dynamic> toJson() => {
        if (artifactId != null) 'artifact_id': artifactId,
        'body_hash': bodyHash,
        if (scope != null) 'scope': scope,
      };

  factory AppliedHook.fromJson(Map<String, dynamic> json) => AppliedHook(
        artifactId: json['artifact_id'] as int?,
        bodyHash: json['body_hash'] as String,
        scope: json['scope'] as String?,
      );
}

/// One artifact that was tried for a symbol and rejected before the
/// applied hook stuck. Useful for "why did we end up with the no-op"
/// post-mortems on iteration-fallback decisions.
class PreviousAttempt {
  const PreviousAttempt({
    required this.artifactId,
    required this.outcome,
  });

  final int artifactId;

  /// Free-form short label for why this artifact didn't survive.
  /// Today's values: `unhandled_access_repeat`. Stays open-ended so
  /// new failure modes (timeout, crash, gate-fail) can be added
  /// without a schema bump.
  final String outcome;

  Map<String, dynamic> toJson() => {
        'artifact_id': artifactId,
        'outcome': outcome,
      };

  factory PreviousAttempt.fromJson(Map<String, dynamic> json) =>
      PreviousAttempt(
        artifactId: json['artifact_id'] as int,
        outcome: json['outcome'] as String,
      );
}

/// LLM telemetry attached to `llm_on_demand` decisions — captures
/// which model produced the hook plus token counts so a future
/// audit can sanity-check generation budgets.
class LlmInvocation {
  const LlmInvocation({
    required this.model,
    this.promptTokens,
    this.completionTokens,
    this.thinkingTokens,
  });

  final String model;
  final int? promptTokens;
  final int? completionTokens;
  final int? thinkingTokens;

  Map<String, dynamic> toJson() => {
        'model': model,
        if (promptTokens != null) 'prompt_tokens': promptTokens,
        if (completionTokens != null) 'completion_tokens': completionTokens,
        if (thinkingTokens != null) 'thinking_tokens': thinkingTokens,
      };

  factory LlmInvocation.fromJson(Map<String, dynamic> json) => LlmInvocation(
        model: json['model'] as String,
        promptTokens: json['prompt_tokens'] as int?,
        completionTokens: json['completion_tokens'] as int?,
        thinkingTokens: json['thinking_tokens'] as int?,
      );
}

/// How the synthesizer arrived at the applied hook for a symbol —
/// mirrors the project-level overlay priority order plus the two
/// runtime-only kinds (iteration fallback and on-demand LLM).
enum ManifestDecisionKind {
  /// User's forced override (`Emulator.hookOverrides`); pre-seeded.
  forcedOverride('forced_override'),

  /// Symbol driving a bus with a host-side device attached —
  /// `Emulator.commsAssignments` + `CommsProtocolConfig.attached`.
  comms('comms'),

  /// Warm-start body from `Emulator.hooks` (previous run's result);
  /// pre-seeded.
  warmStart('warm_start'),

  /// Per-symbol [HookBinding] drove the iteration sort and the first
  /// candidate it picked survived.
  binding('binding'),

  /// No binding (or the binding failed); the synthesizer's
  /// iteration loop fell through to an artifact selected by
  /// intrinsic-score sort.
  iterationFallback('iteration_fallback'),

  /// All DB candidates exhausted; the LLM generated a fresh hook
  /// at synthesis time. See [LlmInvocation] on the same decision
  /// for token telemetry.
  llmOnDemand('llm_on_demand'),

  /// Coherent object-group hook: a member of a recognized symbol group
  /// faulted, so the whole group was force-installed together with a
  /// shared scope. The `decision_source` is `group_override:<scope>`.
  /// See `SymbolGroupClassifier` and the `symbol_groups` docs page.
  groupOverride('group_override');

  const ManifestDecisionKind(this.jsonName);

  /// Stable wire-format identifier — the value that round-trips
  /// through the JSON `decision_kind` field. Decoupled from the
  /// Dart enum's `name` so renaming the Dart identifier doesn't
  /// silently break existing manifest files.
  final String jsonName;

  static ManifestDecisionKind fromJson(String name) {
    for (final v in ManifestDecisionKind.values) {
      if (v.jsonName == name) return v;
    }
    throw FormatException('Unknown ManifestDecisionKind: $name');
  }
}

/// Short display label per decision kind, shared by every renderer
/// (round-report markdown, CLI console, UI tags) so the surfaces can't
/// drift on naming. Presentation beyond the label — color, glyph —
/// stays per-surface.
const manifestDecisionKindShortLabel = <ManifestDecisionKind, String>{
  ManifestDecisionKind.forcedOverride: 'OVERRIDE',
  ManifestDecisionKind.comms: 'COMMS',
  ManifestDecisionKind.warmStart: 'WARM',
  ManifestDecisionKind.binding: 'BINDING',
  ManifestDecisionKind.iterationFallback: 'FALLBACK',
  ManifestDecisionKind.llmOnDemand: 'LLM',
  ManifestDecisionKind.groupOverride: 'GROUP',
};
