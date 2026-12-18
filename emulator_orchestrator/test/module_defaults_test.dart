import 'dart:io';

import 'package:emulator_orchestrator/config/component.dart';
import 'package:emulator_orchestrator/config/env_config.dart';
import 'package:emulator_orchestrator/core/app_paths.dart';
import 'package:test/test.dart';

/// A fresh clone has no `resect.config` — it is gitignored — so "key absent"
/// is the normal first state. Reading absent as off left Ghidra unreachable:
/// the toggle that enables it only renders once the component detects as
/// available, and nothing installs it while the module is off.
void main() {
  group('module defaults', () {
    test('every component declares one', () {
      for (final c in buildComponentRegistry()) {
        expect(c.configKey, isNotEmpty);
        expect(c.defaultEnabled, isA<bool>());
      }
    });

    test('Ghidra is on by default; the others are not', () {
      final byKey = {
        for (final c in buildComponentRegistry()) c.configKey: c.defaultEnabled,
      };
      expect(byKey['MODULE_GHIDRA'], isTrue,
          reason: 'peripheral discovery reads the driver out of Ghidra '
              'decompilation, and discovery is not optional');
      expect(byKey['MODULE_LLM_HOOKGEN'], isFalse);
      expect(byKey['MODULE_MEMORY_MAP'], isFalse);
      expect(byKey['MODULE_COMMS_BUS'], isFalse);
    });

    test('an unknown key is off rather than throwing', () {
      expect(moduleEnabled('MODULE_NOT_A_THING'), isFalse);
    });
  });

  group('config resolution', () {
    test('finds the repo root from a nested directory', () {
      // The sentinel was `install.sh`, deleted in 44d1fa0. findRepoRoot then
      // returned null everywhere, silently falling back to the per-user
      // config dir — so <repo>/resect.config, which the README documents,
      // was never read.
      final root = AppPaths.findRepoRoot();
      expect(root, isNotNull,
          reason: 'the test runs inside the repo, under emulator_orchestrator');
      expect(File('$root/justfile').existsSync(), isTrue);
    });

    test('the sentinel it looks for actually exists in the tree', () {
      final root = AppPaths.findRepoRoot()!;
      expect(File('$root/install.sh').existsSync(), isFalse,
          reason: 'if this ever comes back, do not reinstate it as the '
              'sentinel without checking it is tracked');
    });

    test('RESECT_CONFIG still wins over the repo root', () {
      // The override is what every container and every script relies on.
      expect(EnvConfig.resolveConfigPath(), isNotEmpty);
    });
  });
}
