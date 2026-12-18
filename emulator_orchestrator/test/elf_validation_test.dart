import 'dart:io';

import 'package:emulator_orchestrator/services/external/signatures_service.dart';
import 'package:resect_signatures/resect_signatures.dart';
import 'package:test/test.dart';

/// Picking the `.repl` in the ELF slot is one wrong click — a project carries
/// both files — and nothing checked. Ghidra then "succeeded" over a text file,
/// wrote no program_info.json, and the failure surfaced as forty lines of its
/// script search path.
void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('elfcheck'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('a .repl in the ELF slot is refused by name, not by Ghidra', () {
    final repl = File('${tmp.path}/mps2-an385.repl')
      ..writeAsStringSync('cpu: CPU.CortexM @ sysbus\n');
    expect(
      () => assertIsElf(repl.path),
      throwsA(
        isA<SignaturesException>().having((e) => e.toString(), 'message',
            allOf(contains('Not an ELF'), contains('mps2-an385.repl'))),
      ),
    );
  });

  test('a missing file says so', () {
    expect(() => assertIsElf('${tmp.path}/nope.elf'),
        throwsA(isA<SignaturesException>()));
  });

  test('an empty file is not mistaken for an ELF', () {
    final empty = File('${tmp.path}/empty.elf')..writeAsBytesSync([]);
    expect(() => assertIsElf(empty.path), throwsA(isA<SignaturesException>()));
  });

  test('a real ELF header passes', () {
    final elf = File('${tmp.path}/fw.elf')
      ..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 0x01, 0x01, 0x01, 0x00]);
    expect(() => assertIsElf(elf.path), returnsNormally);
  });
}
