/// Splits a firmware symbol name into tokens.
///
/// Shared by three unrelated consumers, which is why it lives here rather
/// than beside any one of them:
///   - comms/peripheral classification (`services/comms/comms_classifier.dart`)
///   - hook scope suggestion (`services/hooks/scope_suggester.dart`)
///   - symbol grouping (`services/hooks/symbol_group_classifier.dart`)
///
/// They must stay in lockstep: a change to the splitting rules moves all
/// three at once. Pin the rules with `test/symbol_tokens_test.dart`.
///
/// Splitting rules:
///   - boundary at every `_`
///   - boundary at every lower→Upper transition (`aB` → `a`, `B…`)
///   - boundary at every Upper→Upper-followed-by-lower transition
///     (`LPSPIMaster` → `LPSPI`, `Master`)
List<String> tokenize(String name) {
  final out = <String>[];
  for (final part in name.split('_')) {
    if (part.isEmpty) continue;
    out.addAll(_splitCamel(part));
  }
  return out;
}

List<String> _splitCamel(String s) {
  if (s.length <= 1) return [s];
  final out = <String>[];
  var start = 0;
  for (var i = 1; i < s.length; i++) {
    final prev = s.codeUnitAt(i - 1);
    final cur = s.codeUnitAt(i);
    final prevLower = prev >= 0x61 && prev <= 0x7A;
    final prevUpper = prev >= 0x41 && prev <= 0x5A;
    final curUpper = cur >= 0x41 && cur <= 0x5A;

    // lower→Upper: e.g. "aB" in "LcdSpi" splits between 'd' and 'S'.
    if (prevLower && curUpper) {
      out.add(s.substring(start, i));
      start = i;
      continue;
    }
    // Upper→Upper-followed-by-lower: e.g. in "LPSPIMaster", at position 5
    // ('I' then 'M' then 'a') split between 'I' and 'M' so "LPSPI" stays
    // intact and "Master" becomes its own token.
    if (prevUpper && curUpper && i + 1 < s.length) {
      final next = s.codeUnitAt(i + 1);
      final nextLower = next >= 0x61 && next <= 0x7A;
      if (nextLower) {
        out.add(s.substring(start, i));
        start = i;
      }
    }
  }
  out.add(s.substring(start));
  return out;
}
