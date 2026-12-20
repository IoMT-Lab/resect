import '../../data/models/comms_assignment.dart';
import '../../data/models/hook_binding.dart';
import 'forwarding_target.dart';

/// What one run of the firmware showed about a forwarded bus.
///
/// Produced by whatever actually drives Renode; kept separate from the
/// judging below so the verdicts can be checked without an engine.
class RoundTripObservation {
  /// Bytes the generic device received from the firmware while an echo
  /// device sat on the far end. Empty means nothing was transmitted.
  final List<int> received;

  /// Bytes the echo device sent back that the firmware then read.
  final List<int> echoed;

  /// Symbols the firmware executed during the run.
  final Set<String> executed;

  /// True when the run ended on its own terms. False when it stalled or the
  /// engine stopped it — the shape a receive hook takes when it answers the
  /// no-data case wrongly and the caller spins on it.
  final bool completed;

  /// Set when the run could not be made at all. No verdict is reached then:
  /// a mapping nobody could check is untested, not failed.
  final String? error;

  const RoundTripObservation({
    this.received = const [],
    this.echoed = const [],
    this.executed = const {},
    this.completed = false,
    this.error,
  });
}

/// A verdict about one mapping, with the sentence a person reads.
class MappingCheck {
  final MappingValidation result;
  final String detail;
  const MappingCheck(this.result, this.detail);
}

/// Turns one observed run into a verdict per mapped symbol.
///
/// Two checks, from §8 of the comms plan:
///
/// 1. **The round trip.** An echo device on the far end, the firmware's own
///    transmit path driving it. Bytes arriving proves the register mapping,
///    the direction and the buffer handling in one shot — there is no way to
///    get bytes to the device by accident.
/// 2. **The empty path.** Whether the firmware kept going with nothing to
///    read. This is the only check on the empty-receive contract, and it is
///    the one that otherwise fails silently: a `getc` that answers 0 for "no
///    data" where the caller reads 0 as a valid NUL byte corrupts the stream
///    and raises nothing at all.
///
/// A symbol whose direction nobody established cannot be judged by either,
/// and says so rather than being marked passed.
Map<String, MappingCheck> judgeRoundTrip({
  required RoundTripObservation observation,
  required Map<String, CommsAssignment> assignments,
  required Map<String, HookBinding> bindings,
  required ForwardingTarget target,
}) {
  final out = <String, MappingCheck>{};

  for (final entry in bindings.entries) {
    final symbol = entry.key;
    if (entry.value.targetInstance != target.peripheralPath) continue;

    if (observation.error != null) {
      // Deliberately not `failed`: nothing was learned about the mapping,
      // and recording a failure would blame the hook for the harness.
      out[symbol] = MappingCheck(
        MappingValidation.untested,
        'The check could not run: ${observation.error}',
      );
      continue;
    }

    final direction = assignments[symbol]?.direction;
    switch (direction) {
      case CommsDirection.transmit:
        out[symbol] = observation.received.isEmpty
            ? const MappingCheck(
                MappingValidation.failed,
                'Nothing reached the device. The hook ran, or the firmware '
                'never called this function — either way no bytes moved.',
              )
            : MappingCheck(
                MappingValidation.passed,
                '${observation.received.length} bytes reached the device.',
              );

      case CommsDirection.receive:
        if (!observation.completed) {
          out[symbol] = const MappingCheck(
            MappingValidation.failed,
            'The firmware stopped making progress while reading. Its '
            'no-data answer is probably wrong — check what the real '
            'function returns when nothing is waiting.',
          );
        } else if (!observation.executed.contains(symbol)) {
          out[symbol] = const MappingCheck(
            MappingValidation.untested,
            'The firmware never called this function during the run, so '
            'nothing was learned about it.',
          );
        } else {
          out[symbol] = MappingCheck(
            MappingValidation.passed,
            observation.echoed.isEmpty
                ? 'Read with nothing waiting and the firmware carried on.'
                : 'Read ${observation.echoed.length} bytes back and the '
                      'firmware carried on.',
          );
        }

      case CommsDirection.transfer:
        out[symbol] = observation.received.isEmpty || !observation.completed
            ? const MappingCheck(
                MappingValidation.failed,
                'A transfer moved nothing, or the firmware stalled part way '
                'through one.',
              )
            : const MappingCheck(
                MappingValidation.passed,
                'Bytes moved both ways and the firmware carried on.',
              );

      case null:
        out[symbol] = const MappingCheck(
          MappingValidation.untested,
          'No direction established for this function, so there is nothing '
          'to check it against. Set transmit or receive first.',
        );
    }
  }

  return out;
}

/// Apply [checks] to [bindings], stamping the time the check ran.
Map<String, HookBinding> applyChecks({
  required Map<String, HookBinding> bindings,
  required Map<String, MappingCheck> checks,
  required DateTime at,
}) {
  final out = Map<String, HookBinding>.from(bindings);
  for (final entry in checks.entries) {
    final binding = out[entry.key];
    if (binding == null) continue;
    out[entry.key] = binding.copyWith(
      validation: entry.value.result,
      validationDetail: entry.value.detail,
      validatedAt: at,
    );
  }
  return out;
}
