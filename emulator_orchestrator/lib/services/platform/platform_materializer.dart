/// Turns a project's stored platform into the two things the engine needs:
/// the `.repl` text to boot, and the Monitor commands that wire its
/// peripherals to the host.
///
/// This is project-level logic, deliberately kept out of the engine. The
/// engine implementation stays ignorant of [PlatformSpec]; it is handed text
/// and a command list.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../data/models/emulator.dart';
import '../../data/models/platform_spec.dart';
import 'endpoint_commands.dart';
import 'repl_renderer.dart';

/// Why the stored platform and the base `.repl` on disk disagree.
enum PlatformDriftKind {
  /// The base `.repl` file's bytes differ from the ones that seeded this
  /// project. Someone edited the shared original, or another project moved it.
  baseReplChanged,

  /// Re-rendering the stored model produces different text than the stored
  /// rendered output — the renderer itself changed.
  renderMismatch,
}

class PlatformDrift {
  final PlatformDriftKind kind;
  final String detail;

  const PlatformDrift(this.kind, this.detail);

  @override
  String toString() => 'PlatformDrift(${kind.name}: $detail)';
}

class MaterializedPlatform {
  /// The platform description to upload and boot.
  final String replText;

  /// Monitor commands to issue after `LoadPlatformDescription`.
  final List<String> endpointCommands;

  /// Non-empty when the stored platform disagrees with the base file on disk.
  /// Never fatal — the project still boots what it booted last time — but the
  /// caller should surface it rather than swallow it.
  final List<PlatformDrift> drift;

  const MaterializedPlatform({
    required this.replText,
    this.endpointCommands = const [],
    this.drift = const [],
  });

  bool get hasDrift => drift.isNotEmpty;
}

/// Produces what to boot for [emulator], given the current contents of its
/// base `.repl`.
///
/// Boots the **stored** rendered text when the project has one, not a fresh
/// render. That is what makes a project self-contained: if someone edits the
/// shared base afterwards, this project still boots exactly what it booted
/// last time, and the change is reported as [PlatformDriftKind.baseReplChanged]
/// instead of silently taking effect. Re-rendering happens when the project is
/// edited, not when it is loaded.
///
/// A project with no peripherals boots its base unchanged.
MaterializedPlatform materializePlatform({
  required Emulator emulator,
  required String baseReplText,
}) {
  final platform = emulator.platform;

  if (platform.isEmpty) {
    return MaterializedPlatform(replText: baseReplText);
  }

  final drift = <PlatformDrift>[];

  final baseHash = sha256.convert(utf8.encode(baseReplText)).toString();
  final seededFrom = platform.sourceReplSha256;
  if (seededFrom != null && seededFrom != baseHash) {
    drift.add(PlatformDrift(
      PlatformDriftKind.baseReplChanged,
      'The base .repl has changed since this project was created '
      '(seeded from ${_short(seededFrom)}, now ${_short(baseHash)}). '
      'This project still boots its stored platform.',
    ));
  }

  final stored = platform.renderedRepl;
  final fresh = renderRepl(baseRepl: baseReplText, platform: platform);

  if (stored != null && stored != fresh && seededFrom == baseHash) {
    // The base is unchanged, so a difference means the renderer's output
    // changed under a stored project.
    drift.add(const PlatformDrift(
      PlatformDriftKind.renderMismatch,
      'Re-rendering this project produces different text than was stored. '
      'The renderer changed; the stored platform is what boots.',
    ));
  }

  return MaterializedPlatform(
    replText: stored ?? fresh,
    endpointCommands: deriveEndpointCommands(platform),
    drift: drift,
  );
}

/// Renders [emulator]'s model against [baseReplText] and returns the project
/// with the result stored, along with the hash of the base it was rendered
/// from. Call this when the platform is edited — not when it is loaded.
Emulator storeRenderedPlatform({
  required Emulator emulator,
  required String baseReplText,
}) {
  final rendered =
      renderRepl(baseRepl: baseReplText, platform: emulator.platform);
  return emulator.copyWith(
    platform: emulator.platform.copyWith(
      renderedRepl: rendered,
      sourceReplSha256: sha256.convert(utf8.encode(baseReplText)).toString(),
    ),
  );
}

String _short(String sha) => sha.length <= 12 ? sha : sha.substring(0, 12);
