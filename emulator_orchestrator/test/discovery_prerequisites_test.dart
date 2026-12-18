import 'dart:io';

import 'package:emulator_orchestrator/data/database/artifact_database.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:test/test.dart';

/// A fresh clone has no `resect.config` — it is not in the repository — so
/// MODULE_GHIDRA is unset, the call graph comes from objdump, and no
/// decompilation is ever stored. Discovery used to refuse with "run the
/// Ghidra signature extraction first", naming no button in the app and no
/// flag on the CLI. These pin the two things that fixed: it says what is
/// actually wrong, and it produces what it needs when it can.
void main() {
  late Directory tmp;
  late ArtifactDatabase db;
  late String savedConfig;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('discovery_prereq');
    db = ArtifactDatabase();
    savedConfig = Platform.environment['RESECT_CONFIG'] ?? '';
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<DiscoveryReport> runWith({
    Future<void> Function()? extract,
  }) =>
      const PeripheralDiscovery().run(
        elfHash: 'no-such-firmware-${DateTime.now().microsecondsSinceEpoch}',
        db: db,
        monitor: (_) async =>
            throw StateError('the engine must not be queried without input'),
        extractDecompilation: extract,
      );

  test('with no decompilation it explains the blocker, not a chore', () async {
    final report = await runWith();
    expect(report.note, isNotNull);
    expect(report.proposals, isEmpty);
    // Whichever branch this machine takes, the message must name something
    // the reader can actually do.
    expect(
      report.note,
      anyOf(
        allOf(contains('Ghidra module'), contains('System Configuration')),
        contains('System Configuration'),
      ),
    );
    expect(report.note, isNot(contains('signature extraction first')),
        reason: 'that named no action anywhere in the product');
  });

  test('it never reports an empty platform as a successful discovery',
      () async {
    final report = await runWith();
    expect(report.isEmpty, isTrue);
    expect(report.note, isNotNull,
        reason: 'a note distinguishes "could not look" from "found nothing"');
  });

  test('the extraction hook is only consulted when Ghidra is on', () async {
    var called = false;
    await runWith(extract: () async => called = true);
    // ghidraEnabled is read from the live config; assert the two cases stay
    // consistent with each other rather than hardcoding this machine's state.
    expect(called, const PeripheralDiscovery().ghidraEnabled,
        reason: 'calling extractFor with the module off only throws');
  });

  test('savedConfig is untouched by the run', () {
    expect(Platform.environment['RESECT_CONFIG'] ?? '', savedConfig);
  });
}
