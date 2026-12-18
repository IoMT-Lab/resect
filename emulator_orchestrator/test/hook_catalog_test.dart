import 'package:emulator_orchestrator/services/hooks/hook_catalog.dart';
import 'package:test/test.dart';

/// Catalog tests: structural checks on the generated hook code. We can't assert
/// byte-equivalence with the legacy `return0HookCode`/`return1HookCode`
/// constants because hooks-dart's `returnHook` composes via
/// `import set_return_value` (inlined), producing a `def setReturnValue(...)`
/// helper plus a call with the constant — functionally equivalent to the legacy
/// inline form, but textually different. End-to-end synthesis regression is the
/// operational parity check; these tests just guard the structural contract.
void main() {
  final catalog = HookCatalog.system();

  group('return hook', () {
    test('builds a Hook with the correct value substituted into the call', () {
      final hook = catalog.build('return', {'value': 7});
      expect(hook.scope, isNull);
      expect(
        hook.code,
        contains('setReturnValue(cpu, 7)'),
        reason: 'call line should reference the requested value',
      );
      expect(
        hook.code,
        contains('cpu.SetRegisterUlong(0, value)'),
        reason: 'helper definition should set R0 (ARM ABI return register)',
      );
      // resect_hooks 1.6.1 (hooks-dart 1d9e6ac) changed how the return itself
      // is performed: instead of assigning PC = LR, it writes 0x4770 (Thumb
      // `BX LR`) into memory at the current PC and lets the CPU execute it.
      // That PERMANENTLY rewrites the hooked function's first instruction —
      // verified by experiment, see TODO.txt. Pinned here so a future change
      // to the return mechanism is noticed rather than shipped silently.
      expect(
        hook.code,
        contains('cpu.Bus.WriteWord(cpu.PC, 0x4770)'),
        reason: 'helper definition should return via an in-place BX LR patch',
      );
    });

    test('preset 0 — default artifact for new firmware', () {
      final hook = catalog.build('return', {'value': 0});
      expect(hook.code, contains('setReturnValue(cpu, 0)'));
    });

    test('preset 1 — default artifact for new firmware', () {
      final hook = catalog.build('return', {'value': 1});
      expect(hook.code, contains('setReturnValue(cpu, 1)'));
    });

    test('defaults value to 0 when omitted', () {
      final hook = catalog.build('return');
      expect(hook.code, contains('setReturnValue(cpu, 0)'));
    });
  });

  group('catalog shape', () {
    test('exposes all seeded kinds', () {
      final kinds = catalog.all.map((d) => d.kindId).toSet();
      expect(kinds, containsAll(<String>[
        'return',
        'read',
        'write',
        'increment',
      ]));
      // The i2c_*/uart_* forwarding descriptors are gone with the UDP comms
      // path: the firmware's own driver now runs against a modeled
      // peripheral, so there is no transaction to forward.
      expect(kinds.where((k) => k.startsWith('i2c_') || k.startsWith('uart_')),
          isEmpty);
    });

    test('unknown kind throws ArgumentError', () {
      expect(() => catalog.build('nonexistent'), throwsArgumentError);
    });

    test('stateful builders attach the expected scope', () {
      expect(catalog.build('read', {'scope': 'reg'}).scope, 'reg');
      expect(catalog.build('write', {'scope': 'reg', 'value': 1}).scope, 'reg');
      expect(catalog.build('increment', {'scope': 'reg'}).scope, 'reg');
    });
  });
}
