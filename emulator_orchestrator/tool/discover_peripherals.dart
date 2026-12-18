// Full §3 chain, end to end, with nothing hand-picked:
//
//   ELF -> Ghidra decompilation (all functions)
//       -> MMIO access extraction
//       -> region clustering
//       -> live Renode peripheral catalog (reflection over the running build)
//       -> proposal per region
//       -> rendered .repl fragment
//
// Run with:
//   dart run tool/discover_peripherals.dart <elf> [renodeHost] [renodePort]

import 'dart:convert';
import 'dart:io';

import 'package:emulator_orchestrator/services/external/ghidra_installer.dart';
import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_catalog.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_matcher.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';
import 'package:renode/renode.dart';
import 'package:resect_signatures/resect_signatures.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('usage: discover_peripherals <elf> [host] [port]');
    exit(2);
  }
  final elf = args.first;
  final host = args.length > 1 ? args[1] : '127.0.0.1';
  final port = args.length > 2 ? int.parse(args[2]) : 5678;

  // Ghidra takes a minute; cache its output next to the ELF so the clustering
  // and matching can be iterated on without re-decompiling.
  final cachePath = '${Directory.systemTemp.path}/'
      '${elf.split('/').last}.decomp.json';
  Map<String, String> sources;
  List<MemorySection> memoryMap;
  final cache = File(cachePath);
  if (cache.existsSync()) {
    stdout.writeln('=== reusing $cachePath ===');
    final j = jsonDecode(cache.readAsStringSync()) as Map<String, dynamic>;
    sources = (j['sources'] as Map<String, dynamic>)
        .map((k, v) => MapEntry(k, v as String));
    memoryMap = (j['memoryMap'] as List<dynamic>)
        .map((e) => MemorySection.fromJson(e as Map<String, dynamic>))
        .toList();
  } else {
    final installer = GhidraInstaller();
    final ghidraDir = installer.resolveInstallDir();
    if (ghidraDir == null) throw StateError('Ghidra not installed.');
    final javaHome = await installer.resolveJavaHome();

    stdout.writeln('=== decompiling $elf ===');
    final info = await extractProgramInfo(
      elfPath: elf,
      ghidraDir: ghidraDir,
      javaHome: javaHome,
    );
    sources = <String, String>{};
    info.decompilation.forEach((symbol, d) {
      final src = d.source;
      if (src != null && src.isNotEmpty) sources[symbol] = src;
    });
    memoryMap = info.memoryMap;
    cache.writeAsStringSync(jsonEncode({
      'sources': sources,
      'memoryMap': memoryMap.map((m) => m.toJson()).toList(),
    }));
  }
  stdout.writeln('functions with source: ${sources.length}');
  stdout.writeln('\n=== ELF memory map ===');
  for (final m in memoryMap) {
    stdout.writeln('  ${m.name.padRight(16)} '
        '0x${m.start.toRadixString(16)}..0x${m.end.toRadixString(16)}  '
        '${m.permissions}');
  }

  // Loaded sections only: the ELF marks them with permissions, and the
  // file-only sections (symtab, headers) all report address 0 with '---'.
  final mapped = memoryMap
      .where((m) => m.permissions.replaceAll('-', '').isNotEmpty)
      .map((m) => MappedRange(m.start, m.end))
      .toList();
  stdout.writeln('loaded ranges: ${mapped.length}');

  final regions = extractRegions(sources, mapped: mapped);
  stdout.writeln('\n=== regions ===');
  for (final r in regions) {
    stdout.writeln('$r');
    stdout.writeln('  read-only: ${_hex(r.readOnlyOffsets)}');
    stdout.writeln('  polled:    ${r.polledBits}');
    stdout.writeln('  symbols:   ${(r.symbols.toList()..sort()).join(', ')}');
  }

  stdout.writeln('\n=== catalog (live renode at $host:$port) ===');
  final client = await RenodeClient.connect(host, port,
      retryCount: 60, retryDelay: const Duration(milliseconds: 500));
  final raw = await client.call(catalogQueryCommand());
  final catalog = parseCatalogResponse(raw);
  stdout.writeln('types with a register map: ${catalog.length} '
      '(${catalog.where((e) => e.knownSize).length} registerable at an '
      'address)');

  stdout.writeln('\n=== proposals ===');
  final baseReplPath = Platform.environment['BASE_REPL'];
  // Names already spoken for: the base platform's own declarations, plus
  // whatever earlier regions have claimed in this pass.
  final taken = baseReplPath == null
      ? <String>{}
      : baseReplNames(File(baseReplPath).readAsStringSync());
  final proposals = <PeripheralProposal>[];
  for (final r in regions) {
    final p = proposeFor(r, catalog, taken: taken);
    taken.add(p.peripheral.name);
    proposals.add(p);
    stdout.writeln('${p.peripheral.name}: ${p.peripheral.type} @ sysbus '
        '0x${r.base.toRadixString(16)}'
        '${p.ambiguous ? '   [AMBIGUOUS]' : ''}');
    stdout.writeln('  ${p.rationale}');
    if (p.alternatives.isNotEmpty) {
      stdout.writeln('  runners-up: '
          '${p.alternatives.map((a) => a.toString()).join(' | ')}');
    }
  }
  await client.dispose();

  final outPath = Platform.environment['OUT_REPL'];
  if (baseReplPath != null && outPath != null) {
    final settled = proposals.where((p) => !p.ambiguous && !p.isShim).toList();
    final spec = PlatformSpec(
      peripherals: settled.map((p) => p.peripheral).toList(),
    );
    final text = renderRepl(
      baseRepl: File(baseReplPath).readAsStringSync(),
      platform: spec,
    );
    File(outPath).writeAsStringSync(text);
    stdout.writeln('\n=== rendered ${settled.length} settled proposal(s) '
        'to $outPath ===');
  }
}

String _hex(Iterable<int> xs) =>
    (xs.toList()..sort()).map((x) => '0x${x.toRadixString(16)}').join(', ');
