/// Keeps pharmacy retail bills in the **A** / **R** sequences only.
///
/// Drops credit-note style series such as `CR/4/2026-27` and other
/// non A/R prefixes (legacy `0501/2026-27`, packing, etc.).
class InvoiceSeriesFilter {
  const InvoiceSeriesFilter._();

  static bool isArSeries({
    String? invoiceNumber,
    String? displayNumber,
    String? sequencePrefix,
  }) {
    final prefix = (sequencePrefix ?? '').trim().toUpperCase();
    if (prefix == 'A' || prefix == 'R') return true;

    for (final raw in [invoiceNumber, displayNumber]) {
      final token = _leadingToken(raw);
      if (token == null) continue;
      if (token.startsWith('CR')) return false;
      if (token == 'A' || token == 'R') return true;
      // R0112, A002, R/0011, A-15
      if (RegExp(r'^[AR][\d/\-]').hasMatch(token)) return true;
    }
    return false;
  }

  static String? _leadingToken(String? raw) {
    final n = (raw ?? '').trim().toUpperCase();
    if (n.isEmpty || n == '—' || n == '-') return null;
    // "R0112 - AJITH, KOLLAM" → "R0112"
    return n.split(RegExp(r'[\s]')).first.split('-').first.trim();
  }

  static List<T> keepArSeries<T>(
    Iterable<T> items, {
    required String? Function(T item) invoiceNumberOf,
    String? Function(T item)? displayNumberOf,
    String? Function(T item)? sequencePrefixOf,
  }) {
    return items
        .where(
          (item) => isArSeries(
            invoiceNumber: invoiceNumberOf(item),
            displayNumber: displayNumberOf?.call(item),
            sequencePrefix: sequencePrefixOf?.call(item),
          ),
        )
        .toList(growable: false);
  }
}
