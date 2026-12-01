import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/employee_performance_model.dart';
import '../../models/invoice_summary_model.dart';
import 'appConfig.dart';
import 'auth_session_store.dart';
import 'calendar_date.dart';
import 'session_helper.dart';

/// Website fallback when `/api/flutter/get_employee_performance*` is empty.
///
/// Mirrors `/employee-performance` (worker list),
/// `/employee-performance/{id}/bills` (per-worker invoices), and
/// `/employee-performance/kpi` chart JSON (`work_minutes`).
class EmployeePerformanceWebApi {
  const EmployeePerformanceWebApi._();

  /// Workers plus Today/Month bill counts (website table has name only).
  static Future<
      ({
        List<EmployeePerformanceRow> workers,
        Map<int, List<InvoiceSummaryModel>> billsByWorker,
      })> fetchWorkersWithStats({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final session = await _WebSession.open(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    if (session == null) {
      return (
        workers: const <EmployeePerformanceRow>[],
        billsByWorker: const <int, List<InvoiceSummaryModel>>{},
      );
    }
    try {
      final html = await session.getHtml('/employee-performance');
      if (html == null || html.isEmpty) {
        return (
          workers: const <EmployeePerformanceRow>[],
          billsByWorker: const <int, List<InvoiceSummaryModel>>{},
        );
      }
      var rows = parseWorkersHtml(html);
      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: workers=${rows.length} '
          '[${rows.map((e) => e.displayName).join(", ")}]',
        );
      }

      // Website graph source of truth for work minutes.
      final kpiHtml = await session.getHtml('/employee-performance/kpi');
      final kpiById = <int, EmployeeKpiChartRow>{};
      final kpiByName = <String, EmployeeKpiChartRow>{};
      if (kpiHtml != null && kpiHtml.isNotEmpty) {
        for (final chart in parseKpiChartHtml(kpiHtml)) {
          if (chart.id > 0) kpiById[chart.id] = chart;
          final key = chart.label.trim().toLowerCase();
          if (key.isNotEmpty) kpiByName[key] = chart;
        }
      }

      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final monthStart = DateTime(now.year, now.month, 1);
      final billsByWorker = <int, List<InvoiceSummaryModel>>{};
      final enriched = <EmployeePerformanceRow>[];
      for (final row in rows) {
        final wid = row.workerId ?? row.id;
        final chart = kpiById[wid] ??
            kpiByName[row.displayName.trim().toLowerCase()];
        if (wid <= 0) {
          enriched.add(_withKpiMinutes(row, chart));
          continue;
        }
        final bills = await session.getWorkerBills(
          workerId: wid,
          workerName: row.displayName,
          dateFrom: monthStart,
          dateTo: today,
        );
        billsByWorker[wid] = bills;
        var todayCount = 0;
        for (final inv in bills) {
          final day = CalendarDate.parse(inv.invoiceDate);
          if (day != null &&
              day.year == today.year &&
              day.month == today.month &&
              day.day == today.day) {
            todayCount += 1;
          }
        }
        enriched.add(
          _withKpiMinutes(
            row.copyWith(
              billsToday: todayCount,
              billsMonth: bills.length,
              totalBills: bills.length,
            ),
            chart,
          ),
        );
      }

      // Include KPI-only workers missing from the list page.
      for (final chart in [...kpiById.values]) {
        final key = chart.label.trim().toLowerCase();
        final already = enriched.any(
          (e) =>
              (e.workerId ?? e.id) == chart.id ||
              e.displayName.trim().toLowerCase() == key,
        );
        if (already) continue;
        enriched.add(
          EmployeePerformanceRow(
            id: chart.id,
            displayName: chart.label,
            workerId: chart.id > 0 ? chart.id : null,
            billsToday: chart.invoiceCount,
            billsMonth: chart.invoiceCount,
            totalBills: chart.invoiceCount,
            workMinutesTotal: chart.workMinutes,
          ),
        );
      }

      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: stats '
          '${enriched.map((e) => '${e.displayName}:t${e.billsToday}/m${e.billsMonth}/wm${e.workMinutesTotal}').join(", ")}',
        );
      }
      return (workers: enriched, billsByWorker: billsByWorker);
    } finally {
      session.close();
    }
  }

  /// Work minutes only — used when Flutter API already returned employee rows.
  static Future<List<EmployeeKpiChartRow>> fetchKpiChartRows({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final session = await _WebSession.open(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    if (session == null) return const [];
    try {
      final html = await session.getHtml('/employee-performance/kpi');
      if (html == null || html.isEmpty) return const [];
      return parseKpiChartHtml(html);
    } finally {
      session.close();
    }
  }

  /// Website `/invoices/timer-logs` — Done rows for [day] (default today).
  /// Avg work time matches the Duration column (MM:SS), not KPI work_minutes totals.
  static Future<EmployeeTimerDayStats?> fetchTodayTimerLogStats({
    required String email,
    required String password,
    String? apiToken,
    DateTime? day,
  }) async {
    final session = await _WebSession.open(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    if (session == null) return null;
    try {
      final target = day ?? DateTime.now();
      final dayOnly = DateTime(target.year, target.month, target.day);
      final logs = <EmployeeTimerLogRow>[];
      // List is paginated (~20/page); pull a few pages to cover "today".
      for (var page = 1; page <= 5; page++) {
        final path = page <= 1
            ? '/invoices/timer-logs'
            : '/invoices/timer-logs?page=$page';
        final html = await session.getHtml(path);
        if (html == null || html.isEmpty) break;
        final pageRows = parseTimerLogsHtml(html);
        if (pageRows.isEmpty) break;
        logs.addAll(pageRows);
        if (pageRows.length < 15) break;
      }

      final todayLogs = <EmployeeTimerLogRow>[];
      final byWorkerSecs = <String, List<int>>{};
      for (final log in logs) {
        if (!_timerLogOnDay(log, dayOnly)) continue;
        if (!_timerLogDone(log.status)) continue;
        final secs = _parseDurationToSeconds(log.duration);
        if (secs == null || secs < 0) continue;
        todayLogs.add(log);
        final key = log.workedBy.trim().toLowerCase();
        if (key.isNotEmpty) {
          byWorkerSecs.putIfAbsent(key, () => []).add(secs);
        }
      }

      if (todayLogs.isEmpty) {
        return EmployeeTimerDayStats(
          day: dayOnly,
          doneCount: 0,
          avgWorkTime: '00:00',
          avgSeconds: 0,
          byWorkerAvg: const {},
        );
      }

      final allSecs = todayLogs
          .map((e) => _parseDurationToSeconds(e.duration) ?? 0)
          .toList(growable: false);
      final avgSecs =
          allSecs.fold<int>(0, (s, v) => s + v) / allSecs.length;
      final byWorkerAvg = <String, String>{};
      byWorkerSecs.forEach((name, list) {
        if (list.isEmpty) return;
        final avg = list.fold<int>(0, (s, v) => s + v) / list.length;
        byWorkerAvg[name] = _formatSecondsAsMmSs(avg.round());
      });

      final stats = EmployeeTimerDayStats(
        day: dayOnly,
        doneCount: todayLogs.length,
        avgWorkTime: _formatSecondsAsMmSs(avgSecs.round()),
        avgSeconds: avgSecs,
        byWorkerAvg: byWorkerAvg,
      );
      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: timer-logs today '
          'done=${stats.doneCount} avg=${stats.avgWorkTime} '
          'workers=${byWorkerAvg.entries.map((e) => '${e.key}:${e.value}').join(", ")}',
        );
      }
      return stats;
    } finally {
      session.close();
    }
  }

  /// Parses Cash/Credit Timer Logs table rows.
  static List<EmployeeTimerLogRow> parseTimerLogsHtml(String html) {
    final out = <EmployeeTimerLogRow>[];
    final rowRe = RegExp(r'<tr[^>]*>([\s\S]*?)</tr>', caseSensitive: false);
    final cellRe =
        RegExp(r'<t[dh][^>]*>([\s\S]*?)</t[dh]>', caseSensitive: false);
    for (final row in rowRe.allMatches(html)) {
      final rowHtml = row.group(1) ?? '';
      if (rowHtml.contains('<th') ||
          rowHtml.toLowerCase().contains('invoice no')) {
        continue;
      }
      final cells = cellRe
          .allMatches(rowHtml)
          .map((m) => _stripTags(m.group(1) ?? '').trim())
          .where((t) => t.isNotEmpty)
          .toList(growable: false);
      if (cells.length < 7) continue;
      out.add(
        EmployeeTimerLogRow(
          invoiceNo: cells[0],
          invoiceRef: cells[1],
          customer: cells[2],
          workedBy: cells[3],
          start: cells[4],
          end: cells[5],
          duration: cells[6],
          status: cells.length > 7 ? cells[7] : '',
        ),
      );
    }
    return out;
  }

  static bool _timerLogDone(String? status) {
    final s = (status ?? '').trim().toLowerCase();
    return s == 'done' || s.contains('done') || s.contains('complete');
  }

  static bool _timerLogOnDay(EmployeeTimerLogRow log, DateTime day) {
    for (final raw in [log.start, log.end]) {
      final parsed = CalendarDate.parse(raw);
      if (parsed == null) continue;
      if (parsed.year == day.year &&
          parsed.month == day.month &&
          parsed.day == day.day) {
        return true;
      }
      // Fallback: DD/MM/YYYY embedded in "01/12/2026 07:10:42 AM"
      final m = RegExp(r'(\d{1,2})/(\d{1,2})/(\d{4})').firstMatch(raw);
      if (m != null) {
        final d = int.tryParse(m.group(1)!) ?? 0;
        final mo = int.tryParse(m.group(2)!) ?? 0;
        final y = int.tryParse(m.group(3)!) ?? 0;
        if (y == day.year && mo == day.month && d == day.day) return true;
      }
    }
    return false;
  }

  static int? _parseDurationToSeconds(String? raw) {
    final t = (raw ?? '').trim();
    if (t.isEmpty || t == '-' || t == '—') return null;
    final m = RegExp(r'^(\d{1,3}):(\d{2})(?::(\d{2}))?$').firstMatch(t);
    if (m == null) return null;
    final a = int.tryParse(m.group(1)!) ?? 0;
    final b = int.tryParse(m.group(2)!) ?? 0;
    final c = m.group(3) != null ? (int.tryParse(m.group(3)!) ?? 0) : null;
    // Website Duration column is MM:SS (e.g. 01:02). HH:MM:SS if 3 parts.
    if (c != null) return a * 3600 + b * 60 + c;
    return a * 60 + b;
  }

  static String _formatSecondsAsMmSs(int seconds) {
    if (seconds <= 0) return '00:00';
    final mm = seconds ~/ 60;
    final ss = seconds % 60;
    return '${mm.toString().padLeft(2, '0')}:${ss.toString().padLeft(2, '0')}';
  }

  static EmployeePerformanceRow _withKpiMinutes(
    EmployeePerformanceRow row,
    EmployeeKpiChartRow? chart,
  ) {
    if (chart == null) return row;
    // Keep totals for graphs; do NOT treat work_minutes as avg work time
    // (chart stores cumulative minutes, e.g. 4396 — not MM:SS averages).
    return row.copyWith(
      workMinutesTotal: chart.workMinutes > 0
          ? chart.workMinutes
          : row.workMinutesTotal,
    );
  }

  /// Parses `#employee-performance-chart-data` JSON from the KPI page.
  static List<EmployeeKpiChartRow> parseKpiChartHtml(String html) {
    final payloads = <String>[];

    final byId = RegExp(
      r'''id=["']employee-performance-chart-data["'][^>]*>([\s\S]*?)</(?:script|div|pre|code|textarea)>''',
      caseSensitive: false,
    );
    for (final m in byId.allMatches(html)) {
      final raw = m.group(1)?.trim();
      if (raw != null && raw.isNotEmpty) payloads.add(raw);
    }

    if (payloads.isEmpty) {
      final jsonBlob = RegExp(
        r'\{\s*"rows"\s*:\s*\[[\s\S]*?"work_minutes"\s*:[\s\S]*?\}',
        caseSensitive: false,
      );
      for (final m in jsonBlob.allMatches(html)) {
        payloads.add(m.group(0)!);
      }
    }

    for (final raw in payloads) {
      final decoded = _tryDecodeMap(raw);
      if (decoded == null) continue;
      final rowsRaw = decoded['rows'];
      if (rowsRaw is! List) continue;
      final out = <EmployeeKpiChartRow>[];
      for (final item in rowsRaw) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final id = _asInt(map['id']) ?? 0;
        final label = (map['label'] ?? map['name'] ?? '').toString().trim();
        if (label.isEmpty) continue;
        out.add(
          EmployeeKpiChartRow(
            id: id,
            label: label,
            workMinutes: _asDouble(map['work_minutes']) ?? 0,
            totalAmount: _asDouble(map['total_amount']) ?? 0,
            invoiceCount: _asInt(map['invoice_count']) ?? 0,
          ),
        );
      }
      if (out.isNotEmpty) {
        if (kDebugMode) {
          debugPrint(
            'EmployeePerformanceWebApi: kpi chart '
            '${out.map((e) => '${e.label}:${e.workMinutes}').join(", ")}',
          );
        }
        return out;
      }
    }
    return const [];
  }

  static Map<String, dynamic>? _tryDecodeMap(String raw) {
    var text = raw.trim();
    if (text.startsWith('<!--')) {
      text = text.replaceFirst(RegExp(r'^<!--'), '').replaceFirst(RegExp(r'-->$'), '').trim();
    }
    if (!text.startsWith('{')) return null;
    try {
      final decoded = json.decode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static int? _asInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '');
  }

  static double? _asDouble(dynamic v) {
    if (v is double) return v;
    if (v is num) return v.toDouble();
    return double.tryParse(v?.toString() ?? '');
  }

  static Future<List<EmployeePerformanceRow>> fetchWorkers({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final packed = await fetchWorkersWithStats(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    return packed.workers;
  }

  static Future<List<InvoiceSummaryModel>> fetchWorkerBills({
    required String email,
    required String password,
    required int workerId,
    String? workerName,
    DateTime? dateFrom,
    DateTime? dateTo,
    String? apiToken,
  }) async {
    if (workerId <= 0) return const [];
    final session = await _WebSession.open(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    if (session == null) return const [];
    try {
      return await session.getWorkerBills(
        workerId: workerId,
        workerName: workerName,
        dateFrom: dateFrom,
        dateTo: dateTo,
      );
    } finally {
      session.close();
    }
  }

  /// Parses website table rows (`KIRAN`, `Pharmacy Admin`, …).
  static List<EmployeePerformanceRow> parseWorkersHtml(String html) {
    final rows = <EmployeePerformanceRow>[];
    final seen = <String>{};

    void add(String rawName, int id) {
      final name = _decodeHtml(rawName.trim());
      final key = name.toLowerCase();
      if (name.isEmpty || id <= 0 || !seen.add(key)) return;
      rows.add(
        EmployeePerformanceRow(
          id: id,
          displayName: name,
          workerId: id,
        ),
      );
    }

    // Name cell then bills link (common table layout).
    final nameThenLink = RegExp(
      r'<td class="cell-strong">\s*([^<]+?)\s*</td>[\s\S]*?'
      r'employee-performance/(\d+)/bills',
      caseSensitive: false,
    );
    for (final m in nameThenLink.allMatches(html)) {
      add(m.group(1) ?? '', int.tryParse(m.group(2) ?? '') ?? 0);
    }

    // Bills link then name (or anchor text = name).
    final linkThenName = RegExp(
      r'employee-performance/(\d+)/bills[^>]*>\s*([^<]+?)\s*</a>',
      caseSensitive: false,
    );
    for (final m in linkThenName.allMatches(html)) {
      add(m.group(2) ?? '', int.tryParse(m.group(1) ?? '') ?? 0);
    }

    if (rows.isNotEmpty) return rows;

    final nameOnly = RegExp(
      r'<td class="cell-strong">\s*([^<]+?)\s*</td>',
      caseSensitive: false,
    );
    var i = 0;
    for (final m in nameOnly.allMatches(html)) {
      final name = _decodeHtml(m.group(1)?.trim() ?? '');
      final key = name.toLowerCase();
      if (name.isEmpty || !seen.add(key)) continue;
      i += 1;
      rows.add(EmployeePerformanceRow(id: i, displayName: name));
    }
    return rows;
  }

  /// Parses `/employee-performance/{id}/bills` table into invoice rows.
  static List<InvoiceSummaryModel> parseBillsHtml(
    String html, {
    String? billedBy,
  }) {
    final out = <InvoiceSummaryModel>[];
    final seen = <String>{};
    final rowRe = RegExp(r'<tr[^>]*>([\s\S]*?)</tr>', caseSensitive: false);
    final cellRe = RegExp(r'<t[dh][^>]*>([\s\S]*?)</t[dh]>', caseSensitive: false);
    final invRe = RegExp(r'\bR\d{2,}\b', caseSensitive: false);
    final idRe = RegExp(
      r'(?:customer-invoices|invoices?|bills?)/(\d+)',
      caseSensitive: false,
    );

    for (final row in rowRe.allMatches(html)) {
      final rowHtml = row.group(1) ?? '';
      if (rowHtml.contains('<th') || rowHtml.toLowerCase().contains('invoice number')) {
        continue;
      }
      final cells = cellRe
          .allMatches(rowHtml)
          .map((m) => _stripTags(m.group(1) ?? '').trim())
          .where((t) => t.isNotEmpty)
          .toList(growable: false);
      if (cells.isEmpty) continue;

      String? number;
      for (final c in cells) {
        final m = invRe.firstMatch(c);
        if (m != null) {
          number = m.group(0)!.toUpperCase();
          break;
        }
      }
      if (number == null || number.isEmpty) continue;
      if (!seen.add(number)) continue;

      final idMatch = idRe.firstMatch(rowHtml);
      final id = int.tryParse(idMatch?.group(1) ?? '');

      String? date;
      String? customer;
      String? status;
      String? workHours;
      for (final c in cells) {
        if (invRe.hasMatch(c)) continue;
        if (c.toLowerCase() == 'view') continue;
        if (_looksLikeDate(c)) {
          date ??= _normalizeDate(c);
          continue;
        }
        if (_looksLikeStatus(c)) {
          status ??= c;
          continue;
        }
        if (_looksLikeTime(c)) {
          workHours ??= c;
          continue;
        }
        if (c == '-' || c == '—') continue;
        customer ??= c;
      }

      final state = (status ?? '').toLowerCase();
      final minutesFromHours = _hhMmToMinutesString(workHours);
      out.add(
        InvoiceSummaryModel(
          id: id,
          invoiceNumber: number,
          invoiceDate: date,
          customer: customer,
          status: status,
          moveState: state.contains('draft')
              ? 'draft'
              : (state.contains('paid') || state.contains('posted')
                  ? 'posted'
                  : null),
          paymentState: state.contains('paid') ? 'paid' : null,
          isPaid: state.contains('paid'),
          workHours: workHours,
          workMinutes: minutesFromHours,
          billedBy: (billedBy ?? '').trim().isEmpty ? null : billedBy!.trim(),
        ),
      );
    }
    return out;
  }

  static String? _hhMmToMinutesString(String? hhmm) {
    if (hhmm == null || hhmm.isEmpty) return null;
    final m = RegExp(r'^(\d{1,2}):(\d{2})(?::(\d{2}))?$').firstMatch(hhmm.trim());
    if (m == null) return null;
    final h = int.tryParse(m.group(1)!) ?? 0;
    final min = int.tryParse(m.group(2)!) ?? 0;
    final sec = int.tryParse(m.group(3) ?? '') ?? 0;
    final total = h * 60 + min + (sec / 60.0);
    return total.toStringAsFixed(2);
  }

  static String _ymd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  static String _stripTags(String raw) {
    return _decodeHtml(
      raw
          .replaceAll(RegExp(r'<[^>]+>'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim(),
    );
  }

  static String _decodeHtml(String raw) {
    return raw
        .replaceAll('&amp;', '&')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&quot;', '"')
        .replaceAll('&#039;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .trim();
  }

  static bool _looksLikeDate(String raw) {
    final t = raw.trim();
    if (RegExp(r'^\d{1,2}[/-]\d{1,2}[/-]\d{2,4}$').hasMatch(t)) return true;
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(t)) return true;
    if (RegExp(r'^\d{1,2}-[A-Za-z]{3}-\d{4}$').hasMatch(t)) return true;
    return false;
  }

  static bool _looksLikeTime(String raw) {
    return RegExp(r'^\d{1,2}:\d{2}(:\d{2})?$').hasMatch(raw.trim());
  }

  static bool _looksLikeStatus(String raw) {
    final t = raw.trim().toLowerCase();
    return t == 'draft' ||
        t == 'paid' ||
        t == 'posted' ||
        t == 'partial' ||
        t == 'cancel' ||
        t == 'cancelled' ||
        t == 'unpaid';
  }

  static String _normalizeDate(String raw) {
    final t = raw.trim();
    final iso = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(t);
    if (iso != null) return t;
    final dmy = RegExp(r'^(\d{1,2})[/-](\d{1,2})[/-](\d{2,4})$').firstMatch(t);
    if (dmy != null) {
      final d = int.parse(dmy.group(1)!);
      final m = int.parse(dmy.group(2)!);
      var y = int.parse(dmy.group(3)!);
      if (y < 100) y += 2000;
      return '${y.toString().padLeft(4, '0')}-'
          '${m.toString().padLeft(2, '0')}-'
          '${d.toString().padLeft(2, '0')}';
    }
    return t;
  }
}

class _WebSession {
  _WebSession({
    required this.client,
    required this.base,
    required this.cookies,
    required this.bearer,
  });

  final http.Client client;
  final String base;
  final Map<String, String> cookies;
  final String bearer;

  static Future<_WebSession?> open({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) {
      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: missing credentials '
          'emailEmpty=${login.isEmpty} passEmpty=${pass.isEmpty}',
        );
      }
      return null;
    }

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return null;

    final client = http.Client();
    final cookies = <String, String>{};
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      final loginGet = await _request(
        client,
        method: 'GET',
        uri: Uri.parse('$base/login'),
        cookies: cookies,
        bearerToken: bearer,
      );
      _storeCookies(cookies, loginGet.headers);
      final loginToken =
          _extractCsrf(loginGet.body) ?? _xsrfFromCookies(cookies);
      if (loginToken == null || loginToken.isEmpty) {
        if (kDebugMode) {
          debugPrint('EmployeePerformanceWebApi: no login CSRF');
        }
        client.close();
        return null;
      }

      final loginPost = await _request(
        client,
        method: 'POST',
        uri: Uri.parse('$base/login'),
        cookies: cookies,
        form: {
          '_token': loginToken,
          'email': login,
          'login': login,
          'password': pass,
        },
        xsrfToken: _xsrfFromCookies(cookies) ?? loginToken,
        bearerToken: bearer,
        followRedirects: false,
        referer: '$base/login',
      );
      _storeCookies(cookies, loginPost.headers);
      final loginLoc = loginPost.headers['location'];
      final loginOk = _looksLoggedIn(
        statusCode: loginPost.statusCode,
        location: loginLoc,
        body: loginPost.body,
      );
      if (!loginOk) {
        if (kDebugMode) {
          debugPrint(
            'EmployeePerformanceWebApi: web login failed '
            'HTTP ${loginPost.statusCode} loc=$loginLoc',
          );
        }
        client.close();
        return null;
      }

      if (loginLoc != null && loginLoc.isNotEmpty && !_isLoginUrl(loginLoc)) {
        final next = loginLoc.startsWith('http')
            ? Uri.parse(loginLoc)
            : Uri.parse(
                '$base${loginLoc.startsWith('/') ? '' : '/'}$loginLoc',
              );
        final land = await _request(
          client,
          method: 'GET',
          uri: next,
          cookies: cookies,
          bearerToken: bearer,
          referer: '$base/login',
          followRedirects: true,
        );
        _storeCookies(cookies, land.headers);
      }

      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: web session ok '
          'cookies=${cookies.keys.join(",")}',
        );
      }
      return _WebSession(
        client: client,
        base: base,
        cookies: cookies,
        bearer: bearer,
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('EmployeePerformanceWebApi.open: $e\n$s');
      client.close();
      return null;
    }
  }

  Map<String, int>? _workerIdByName;

  /// Name → website worker id from `/employee-performance` links.
  /// Flutter API `id` / `worker_id` often differs (404 on `/…/{id}/bills`).
  Future<Map<String, int>> workerIdByName() async {
    if (_workerIdByName != null) return _workerIdByName!;
    final map = <String, int>{};
    final html = await getHtml('/employee-performance');
    if (html != null && html.isNotEmpty) {
      for (final row in EmployeePerformanceWebApi.parseWorkersHtml(html)) {
        final id = row.workerId ?? row.id;
        final key = row.displayName.trim().toLowerCase();
        if (id > 0 && key.isNotEmpty) map[key] = id;
      }
      // Catch hrefs the table regex might miss.
      final hrefRe = RegExp(
        r'employee-performance/(\d+)/bills',
        caseSensitive: false,
      );
      for (final m in hrefRe.allMatches(html)) {
        final id = int.tryParse(m.group(1) ?? '') ?? 0;
        if (id <= 0) continue;
        // Prefer name-paired entries already in [map]; keep id as fallback key.
        map.putIfAbsent('id:$id', () => id);
      }
    }
    if (kDebugMode) {
      debugPrint(
        'EmployeePerformanceWebApi: worker ids '
        '${map.entries.where((e) => !e.key.startsWith('id:')).map((e) => '${e.key}->${e.value}').join(', ')}',
      );
    }
    _workerIdByName = map;
    return map;
  }

  Future<List<int>> _candidateWorkerIds(int workerId, String? workerName) async {
    final out = <int>[];
    final seen = <int>{};
    void add(int id) {
      if (id > 0 && seen.add(id)) out.add(id);
    }

    final nameKey = (workerName ?? '').trim().toLowerCase();
    if (nameKey.isNotEmpty) {
      final map = await workerIdByName();
      final resolved = map[nameKey];
      if (resolved != null) add(resolved);
    }
    add(workerId);
    return out;
  }

  Future<List<InvoiceSummaryModel>> getWorkerBills({
    required int workerId,
    String? workerName,
    DateTime? dateFrom,
    DateTime? dateTo,
  }) async {
    final qp = <String, String>{};
    if (dateFrom != null) {
      qp['date_from'] = EmployeePerformanceWebApi._ymd(dateFrom);
      qp['from'] = EmployeePerformanceWebApi._ymd(dateFrom);
    }
    if (dateTo != null) {
      qp['date_to'] = EmployeePerformanceWebApi._ymd(dateTo);
      qp['to'] = EmployeePerformanceWebApi._ymd(dateTo);
    }
    final query = qp.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');

    final candidates = await _candidateWorkerIds(workerId, workerName);
    for (final id in candidates) {
      final path = '/employee-performance/$id/bills';
      final uri = qp.isEmpty ? path : '$path?$query';
      final html = await getHtml(uri);
      if (html == null || html.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'EmployeePerformanceWebApi: bills miss id=$id '
            '(tried name=${workerName ?? "-"})',
          );
        }
        continue;
      }
      final bills = EmployeePerformanceWebApi.parseBillsHtml(
        html,
        billedBy: workerName,
      );
      if (kDebugMode) {
        debugPrint(
          'EmployeePerformanceWebApi: worker=$id bills=${bills.length} '
          'range=${qp['date_from'] ?? "-"}..${qp['date_to'] ?? "-"} '
          'name=${workerName ?? "-"}',
        );
      }
      // Valid page (even 0 rows) — stop trying other ids.
      return bills;
    }
    return const [];
  }

  Future<String?> getHtml(String pathOrUrl) async {
    try {
      final uri = pathOrUrl.startsWith('http')
          ? Uri.parse(pathOrUrl)
          : Uri.parse(
              '$base${pathOrUrl.startsWith('/') ? '' : '/'}$pathOrUrl',
            );
      final res = await _request(
        client,
        method: 'GET',
        uri: uri,
        cookies: cookies,
        bearerToken: bearer,
        referer: '$base/home',
        followRedirects: true,
      );
      _storeCookies(cookies, res.headers);
      if (res.statusCode < 200 || res.statusCode >= 400) {
        if (kDebugMode) {
          debugPrint(
            'EmployeePerformanceWebApi: GET $uri HTTP ${res.statusCode}',
          );
        }
        return null;
      }
      final html = res.body;
      final looksLikeLogin = html.contains('Login —') &&
          !html.contains('employee-performance') &&
          !html.contains('Employee Performance');
      if (looksLikeLogin) {
        if (kDebugMode) {
          debugPrint('EmployeePerformanceWebApi: GET $uri got login page');
        }
        return null;
      }
      return html;
    } catch (e, s) {
      if (kDebugMode) debugPrint('EmployeePerformanceWebApi.getHtml: $e\n$s');
      return null;
    }
  }

  void close() => client.close();

  static Future<http.Response> _request(
    http.Client client, {
    required String method,
    required Uri uri,
    required Map<String, String> cookies,
    Map<String, String>? form,
    String? xsrfToken,
    String? bearerToken,
    String? referer,
    bool followRedirects = false,
    int attempt = 0,
  }) async {
    final headers = <String, String>{
      'Accept': 'text/html,application/xhtml+xml',
      'User-Agent': SessionHelper.jsonUserAgent,
      'Connection': 'keep-alive',
    };
    if (referer != null && referer.isNotEmpty) {
      headers['Referer'] = referer;
    }
    final token = (bearerToken ?? '').trim();
    if (token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final xsrf = (xsrfToken ?? _xsrfFromCookies(cookies) ?? '').trim();
    if (xsrf.isNotEmpty) {
      headers['X-XSRF-TOKEN'] = xsrf;
      headers['X-CSRF-TOKEN'] = xsrf;
    }
    if (cookies.isNotEmpty) {
      headers['Cookie'] =
          cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    }

    try {
      late final http.Response res;
      if (method == 'POST') {
        headers['Content-Type'] = 'application/x-www-form-urlencoded';
        res = await client
            .post(
              uri,
              headers: headers,
              body: form ?? const <String, String>{},
            )
            .timeout(const Duration(seconds: 30));
      } else {
        res = await client
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 30));
      }

      if (followRedirects &&
          res.statusCode >= 300 &&
          res.statusCode < 400 &&
          (res.headers['location'] ?? '').isNotEmpty) {
        final loc = res.headers['location']!;
        final next = loc.startsWith('http') ? Uri.parse(loc) : uri.resolve(loc);
        _storeCookies(cookies, res.headers);
        return _request(
          client,
          method: 'GET',
          uri: next,
          cookies: cookies,
          bearerToken: bearerToken,
          referer: referer,
          followRedirects: true,
        );
      }
      return res;
    } catch (e) {
      if (attempt < 2) {
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
        return _request(
          client,
          method: method,
          uri: uri,
          cookies: cookies,
          form: form,
          xsrfToken: xsrfToken,
          bearerToken: bearerToken,
          referer: referer,
          followRedirects: followRedirects,
          attempt: attempt + 1,
        );
      }
      rethrow;
    }
  }

  static void _storeCookies(
    Map<String, String> jar,
    Map<String, String> headers,
  ) {
    void absorb(String? raw) {
      if (raw == null || raw.isEmpty) return;
      for (final piece in raw.split(RegExp(r',(?=[^ ;]+=)'))) {
        final part = piece.split(';').first;
        final eq = part.indexOf('=');
        if (eq <= 0) continue;
        jar[part.substring(0, eq).trim()] = part.substring(eq + 1).trim();
      }
    }

    absorb(headers['set-cookie']);
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'set-cookie') absorb(entry.value);
    }
  }

  static String? _extractCsrf(String html) {
    final patterns = <RegExp>[
      RegExp(r'name="_token"\s+value="([^"]+)"', caseSensitive: false),
      RegExp(r'name="csrf-token"\s+content="([^"]+)"', caseSensitive: false),
      RegExp(r'csrf-token"\s+content="([^"]+)"', caseSensitive: false),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(html);
      final v = m?.group(1)?.trim();
      if (v != null && v.isNotEmpty) return v;
    }
    return null;
  }

  static String? _xsrfFromCookies(Map<String, String> cookies) {
    for (final key in const ['XSRF-TOKEN', 'xsrf-token']) {
      final raw = cookies[key];
      if (raw == null || raw.isEmpty) continue;
      try {
        return Uri.decodeComponent(raw);
      } catch (_) {
        return raw;
      }
    }
    return null;
  }

  static bool _isLoginUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('/login') || lower.endsWith('login');
  }

  static bool _looksLoggedIn({
    required int statusCode,
    required String? location,
    required String body,
  }) {
    if (location != null && location.isNotEmpty && !_isLoginUrl(location)) {
      return true;
    }
    if (statusCode >= 200 &&
        statusCode < 400 &&
        body.contains('Logout') &&
        !body.contains('Login —')) {
      return true;
    }
    if (statusCode >= 300 && statusCode < 400) {
      return location != null && !_isLoginUrl(location);
    }
    return false;
  }
}

/// One worker bar from `/employee-performance/kpi` chart JSON.
class EmployeeKpiChartRow {
  const EmployeeKpiChartRow({
    required this.id,
    required this.label,
    this.workMinutes = 0,
    this.totalAmount = 0,
    this.invoiceCount = 0,
  });

  final int id;
  final String label;
  final double workMinutes;
  final double totalAmount;
  final int invoiceCount;
}

/// One Cash/Credit Timer Logs table row (`/invoices/timer-logs`).
class EmployeeTimerLogRow {
  const EmployeeTimerLogRow({
    required this.invoiceNo,
    required this.invoiceRef,
    required this.customer,
    required this.workedBy,
    required this.start,
    required this.end,
    required this.duration,
    required this.status,
  });

  final String invoiceNo;
  final String invoiceRef;
  final String customer;
  final String workedBy;
  final String start;
  final String end;
  final String duration;
  final String status;
}

/// Aggregated Done timer-log stats for one calendar day.
class EmployeeTimerDayStats {
  const EmployeeTimerDayStats({
    required this.day,
    required this.doneCount,
    required this.avgWorkTime,
    required this.avgSeconds,
    required this.byWorkerAvg,
  });

  final DateTime day;
  final int doneCount;
  /// Website-style MM:SS average of Duration column.
  final String avgWorkTime;
  final double avgSeconds;
  /// Lowercase worker name → MM:SS avg.
  final Map<String, String> byWorkerAvg;
}
