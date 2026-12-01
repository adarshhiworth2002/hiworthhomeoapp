/// Parse MFD / expiry shortcuts used on stock create/edit.
///
/// UI always shows **month/year only**:
/// - `1222` → `12/2022`
/// - `07/22` → `07/2022`
/// - `15/12/2022` → `12/2022` (day discarded for display)
/// Full `dd/mm/yyyy` is still accepted as input; [toApiDate] keeps day 1 when
/// only month/year was entered.
class StockDateParser {
  const StockDateParser._();

  /// Internal canonical `dd/mm/yyyy` used by [tryParse] / [toApiDate].
  static String formatDisplay(DateTime date) {
    final d = date.day.toString().padLeft(2, '0');
    final m = date.month.toString().padLeft(2, '0');
    final y = date.year.toString().padLeft(4, '0');
    return '$d/$m/$y';
  }

  /// Pharmacy MFD / EXPIRY display: `MM/yyyy` (no day).
  static String formatMonthYear(DateTime date) {
    final m = date.month.toString().padLeft(2, '0');
    final y = date.year.toString().padLeft(4, '0');
    return '$m/$y';
  }

  /// Parse any supported date input and return `MM/yyyy` (or null if invalid).
  static String? toMonthYearDisplay(String? raw) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return null;
    final parsed = tryParse(trimmed);
    if (parsed == null || parsed.isEmpty) {
      // Already month/year-shaped but unparsable → keep raw when it looks right.
      if (RegExp(r'^\d{1,2}[/\-.]\d{2,4}$').hasMatch(trimmed)) {
        final parts = trimmed.split(RegExp(r'[/\-.]'));
        final m = (parts[0]).padLeft(2, '0');
        var y = parts[1];
        if (y.length == 2) {
          final yi = int.tryParse(y) ?? 0;
          y = (yi >= 70 ? 1900 + yi : 2000 + yi).toString();
        }
        return '$m/$y';
      }
      return null;
    }
    final parts = parsed.split('/');
    if (parts.length == 3) {
      return '${parts[1].padLeft(2, '0')}/${parts[2]}';
    }
    return parsed;
  }

  /// Returns a display date, empty string if blank, or null if invalid.
  static String? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';

    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digits != trimmed.replaceAll(RegExp(r'[/\-.]'), '')) {
      // Mixed garbage.
    }

    // Laravel / ISO: yyyy-MM-dd or yyyy/MM/dd
    if (RegExp(r'^\d{4}[/\-.]\d{1,2}[/\-.]\d{1,2}$').hasMatch(trimmed)) {
      final parts = trimmed.split(RegExp(r'[/\-.]'));
      final y = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      final d = int.tryParse(parts[2]);
      if (y == null || m == null || d == null) return null;
      if (!_isValid(d, m, y)) return null;
      return formatDisplay(DateTime(y, m, d));
    }

    // MM/yyyy or MM-yyyy (common pharmacy MFD/EXP)
    if (RegExp(r'^\d{1,2}[/\-.]\d{2,4}$').hasMatch(trimmed)) {
      final parts = trimmed.split(RegExp(r'[/\-.]'));
      final m = int.tryParse(parts[0]);
      var y = int.tryParse(parts[1]);
      if (m == null || y == null) return null;
      if (parts[1].length == 2) y = y >= 70 ? 1900 + y : 2000 + y;
      if (!_isValid(1, m, y)) return null;
      return formatDisplay(DateTime(y, m, 1));
    }

    if (RegExp(r'^\d{1,2}[/\-.]\d{1,2}[/\-.]\d{2,4}$').hasMatch(trimmed)) {
      final parts = trimmed.split(RegExp(r'[/\-.]'));
      final d = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      var y = int.tryParse(parts[2]);
      if (d == null || m == null || y == null) return null;
      if (parts[2].length == 2) y = y >= 70 ? 1900 + y : 2000 + y;
      if (!_isValid(d, m, y)) return null;
      return formatDisplay(DateTime(y, m, d));
    }

    if (digits.length == 4) {
      final m = int.tryParse(digits.substring(0, 2));
      var y = int.tryParse(digits.substring(2, 4));
      if (m == null || y == null) return null;
      y = y >= 70 ? 1900 + y : 2000 + y;
      if (!_isValid(1, m, y)) return null;
      return formatDisplay(DateTime(y, m, 1));
    }

    if (digits.length == 6) {
      final d = int.tryParse(digits.substring(0, 2));
      final m = int.tryParse(digits.substring(2, 4));
      var y = int.tryParse(digits.substring(4, 6));
      if (d == null || m == null || y == null) return null;
      y = y >= 70 ? 1900 + y : 2000 + y;
      if (!_isValid(d, m, y)) return null;
      return formatDisplay(DateTime(y, m, d));
    }

    if (digits.length == 8) {
      final d = int.tryParse(digits.substring(0, 2));
      final m = int.tryParse(digits.substring(2, 4));
      final y = int.tryParse(digits.substring(4, 8));
      if (d == null || m == null || y == null) return null;
      if (!_isValid(d, m, y)) return null;
      return formatDisplay(DateTime(y, m, d));
    }

    return null;
  }

  static bool _isValid(int day, int month, int year) {
    if (month < 1 || month > 12) return false;
    if (year < 1900 || year > 2100) return false;
    if (day < 1) return false;
    final last = DateTime(year, month + 1, 0).day;
    return day <= last;
  }

  /// ISO `yyyy-MM-dd` for Odoo date fields.
  static String? toApiDate(String? display) {
    final parsed = tryParse(display ?? '');
    if (parsed == null || parsed.isEmpty) return parsed;
    final parts = parsed.split('/');
    if (parts.length != 3) return null;
    final d = parts[0].padLeft(2, '0');
    final m = parts[1].padLeft(2, '0');
    var y = parts[2];
    if (y.length == 2) {
      final yi = int.tryParse(y) ?? 0;
      y = (yi >= 70 ? 1900 + yi : 2000 + yi).toString();
    }
    return '$y-$m-$d';
  }
}
