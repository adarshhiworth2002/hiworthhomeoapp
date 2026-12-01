import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/invoice_summary_model.dart';
import '../../models/payment_book_model.dart';
import 'appConfig.dart';
import 'auth_session_store.dart';
import 'calendar_date.dart';
import 'session_helper.dart';

/// Website `/payment-book` fallback when Flutter `get_payment_book` ignores
/// date filters (always returns today only).
class PaymentBookWebApi {
  const PaymentBookWebApi._();

  static Future<PaymentBookModel?> fetch({
    required String email,
    required String password,
    String? apiToken,
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
  }) async {
    final session = await _Session.open(
      email: email,
      password: password,
      apiToken: apiToken,
    );
    if (session == null) return null;
    try {
      return await session.fetchBook(
        dateFrom: dateFrom,
        dateTo: dateTo,
        customer: customer,
        customerType: customerType,
        paymentMode: paymentMode,
      );
    } finally {
      session.close();
    }
  }

  static String _ymd(String? raw) {
    final d = CalendarDate.parse(raw);
    if (d == null) return (raw ?? '').trim();
    return CalendarDate.ymd(d);
  }

  static String _dmy(String? raw) {
    final d = CalendarDate.parse(raw);
    if (d == null) return (raw ?? '').trim();
    return CalendarDate.dmy(d);
  }
}

class _Session {
  _Session({
    required this.client,
    required this.base,
    required this.cookies,
    required this.bearer,
  });

  final http.Client client;
  final String base;
  final Map<String, String> cookies;
  final String bearer;

  static Future<_Session?> open({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;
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
      final csrf = _extractCsrf(loginGet.body) ?? _xsrfFromCookies(cookies);
      if (csrf == null || csrf.isEmpty) {
        client.close();
        return null;
      }

      final loginPost = await _request(
        client,
        method: 'POST',
        uri: Uri.parse('$base/login'),
        cookies: cookies,
        form: {
          '_token': csrf,
          'email': login,
          'login': login,
          'password': pass,
        },
        xsrfToken: _xsrfFromCookies(cookies) ?? csrf,
        bearerToken: bearer,
        followRedirects: false,
        referer: '$base/login',
      );
      _storeCookies(cookies, loginPost.headers);
      final loc = loginPost.headers['location'];
      final ok = loginPost.statusCode >= 200 &&
          loginPost.statusCode < 400 &&
          (loc == null || !loc.toLowerCase().contains('login'));
      if (!ok && loginPost.statusCode != 302) {
        client.close();
        return null;
      }
      if (loc != null && loc.isNotEmpty && !loc.toLowerCase().contains('login')) {
        final next = loc.startsWith('http')
            ? Uri.parse(loc)
            : Uri.parse('$base${loc.startsWith('/') ? '' : '/'}$loc');
        final land = await _request(
          client,
          method: 'GET',
          uri: next,
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: true,
          referer: '$base/login',
        );
        _storeCookies(cookies, land.headers);
      }
      return _Session(
        client: client,
        base: base,
        cookies: cookies,
        bearer: bearer,
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('PaymentBookWebApi.open: $e\n$s');
      client.close();
      return null;
    }
  }

  Future<PaymentBookModel?> fetchBook({
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
  }) async {
    final yFrom = PaymentBookWebApi._ymd(dateFrom);
    final yTo = PaymentBookWebApi._ymd(dateTo);
    final dFrom = PaymentBookWebApi._dmy(dateFrom);
    final dTo = PaymentBookWebApi._dmy(dateTo);

    // Prefer the same DMY query the website Search form uses.
    // Do NOT send per_page/limit — those trigger HTTP 500 on this server.
    final attempts = <Map<String, String>>[
      {
        if (dFrom.isNotEmpty) 'date_from': dFrom,
        if (dTo.isNotEmpty) 'date_to': dTo,
        if ((customer ?? '').trim().isNotEmpty) 'customer': customer!.trim(),
        if ((customerType ?? '').trim().isNotEmpty)
          'customer_type': customerType!.trim(),
        if ((paymentMode ?? '').trim().isNotEmpty)
          'payment_mode': paymentMode!.trim(),
      },
      {
        if (yFrom.isNotEmpty) 'date_from': yFrom,
        if (yTo.isNotEmpty) 'date_to': yTo,
        if (yFrom.isNotEmpty) 'from': yFrom,
        if (yTo.isNotEmpty) 'to': yTo,
        if ((customer ?? '').trim().isNotEmpty) 'customer': customer!.trim(),
        if ((customer ?? '').trim().isNotEmpty) 'q': customer!.trim(),
        if ((customerType ?? '').trim().isNotEmpty)
          'customer_type': customerType!.trim(),
        if ((paymentMode ?? '').trim().isNotEmpty)
          'payment_mode': paymentMode!.trim(),
      },
    ];

    List<InvoiceSummaryModel> best = const [];
    double? totalAmount;
    double? totalBalance;
    int? kpiInvoiceCount;
    String? pageFrom = yFrom.isEmpty ? null : yFrom;
    String? pageTo = yTo.isEmpty ? null : yTo;

    // Pass 1: HTTP 200 only. Pass 2: allow Laravel 500 bodies that still
    // contain a usable Payment Book page (DMY often 500, YMD may be 200).
    for (final allowServerError in const [false, true]) {
      for (final qp in attempts) {
        final uri =
            Uri.parse('$base/payment-book').replace(queryParameters: qp);
        final html = await getHtml(uri, allowServerError: allowServerError);
        if (html == null || html.isEmpty) continue;

        final kpi = _parseKpiCards(html);
        if (kpi != null) {
          totalAmount = kpi.totalAmount ?? totalAmount;
          totalBalance = kpi.totalBalance ?? totalBalance;
          kpiInvoiceCount = kpi.invoiceCount ?? kpiInvoiceCount;
          pageFrom = kpi.dateFrom ?? pageFrom;
          pageTo = kpi.dateTo ?? pageTo;
        }

        // Prefer embedded JSON if the page ships a data blob.
        final fromJson = _parseJsonBlob(html);
        if (fromJson != null && fromJson.invoices.length > best.length) {
          best = fromJson.invoices;
          totalAmount = fromJson.totalAmount ?? totalAmount;
          totalBalance = fromJson.totalBalance ?? totalBalance;
          pageFrom = fromJson.dateFrom ?? pageFrom;
          pageTo = fromJson.dateTo ?? pageTo;
        }

        final rows = _parseTable(html);
        if (rows.length > best.length) {
          best = rows;
        }

        // Follow simple "next" pagination while dates stay in range.
        var nextUrl = _nextPageUrl(html);
        var guard = 0;
        var pageHtml = html;
        while (nextUrl != null && guard < 20) {
          guard++;
          final nextHtml = await getHtml(
            nextUrl,
            allowServerError: allowServerError,
          );
          if (nextHtml == null || nextHtml.isEmpty) break;
          pageHtml = nextHtml;
          final more = _parseTable(pageHtml);
          if (more.isEmpty) break;
          best = _mergeById(best, more);
          nextUrl = _nextPageUrl(pageHtml);
        }

        // Stop once we match the website invoice KPI (or have a solid page).
        if (kpiInvoiceCount != null && best.length >= kpiInvoiceCount) break;
        if (best.length >= 50) break;
      }
      if (kpiInvoiceCount != null && best.length >= kpiInvoiceCount) break;
      if (best.isNotEmpty && !allowServerError) {
        // Prefer a clean 200 page even if shorter; only fall through to 500
        // bodies when we got nothing usable.
        break;
      }
    }

    if (best.isEmpty) return null;

    // Client date window (website may still return extras).
    if (yFrom.isNotEmpty || yTo.isNotEmpty) {
      final fromDay = CalendarDate.parse(yFrom);
      final toDay = CalendarDate.parse(yTo);
      best = best.where((inv) {
        final day = CalendarDate.parse(inv.invoiceDate);
        if (day == null) return true;
        if (fromDay != null && day.isBefore(fromDay)) return false;
        if (toDay != null && day.isAfter(toDay)) return false;
        return true;
      }).toList(growable: false);
    }

    totalAmount ??= _sumTotals(best);
    totalBalance ??= _sumBalances(best);
    // List length is authoritative for what we can show; KPI money is preferred.
    final count = best.length;

    if (kDebugMode) {
      debugPrint(
        'PaymentBookWebApi: scraped ${best.length} bills '
        'amount=$totalAmount balance=$totalBalance '
        'kpiCount=$kpiInvoiceCount from=$pageFrom to=$pageTo',
      );
    }

    return PaymentBookModel(
      cardName: 'Payment Book',
      dateFrom: pageFrom,
      dateTo: pageTo,
      homeCount: count,
      totalCount: count,
      totalAmount: totalAmount,
      totalBalance: totalBalance,
      invoices: best,
    );
  }

  Future<String?> getHtml(
    Uri uri, {
    bool allowServerError = false,
  }) async {
    try {
      final res = await _request(
        client,
        method: 'GET',
        uri: uri,
        cookies: cookies,
        bearerToken: bearer,
        followRedirects: true,
        referer: '$base/home',
        acceptJson: false,
      );
      _storeCookies(cookies, res.headers);
      final body = res.body;
      final looksLikeBook = body.contains('payment-book') ||
          body.contains('Payment Book') ||
          body.contains('Total Amount');
      if (res.statusCode < 200 || res.statusCode >= 400) {
        if (kDebugMode) {
          debugPrint('PaymentBookWebApi: GET $uri HTTP ${res.statusCode}');
        }
        // Laravel sometimes returns 500 with a still-usable Payment Book page.
        if (!allowServerError || !looksLikeBook) return null;
      }
      if (body.contains('Login —') && !looksLikeBook) {
        return null;
      }
      return body;
    } catch (e, s) {
      if (kDebugMode) debugPrint('PaymentBookWebApi.getHtml: $e\n$s');
      return null;
    }
  }

  void close() => client.close();

  static PaymentBookModel? _parseJsonBlob(String html) {
    final patterns = [
      RegExp(
        r'''id=["']payment-book[-_]?(?:data|json)["'][^>]*>([\s\S]*?)</(?:script|div|pre|code)>''',
        caseSensitive: false,
      ),
      RegExp(
        r'\{\s*"invoices"\s*:\s*\[[\s\S]*?"total_amount"\s*:',
        caseSensitive: false,
      ),
    ];
    for (final re in patterns) {
      for (final m in re.allMatches(html)) {
        var raw = (m.groupCount >= 1 ? m.group(1) : m.group(0))?.trim() ?? '';
        if (raw.startsWith('<!--')) {
          raw = raw
              .replaceFirst(RegExp(r'^<!--'), '')
              .replaceFirst(RegExp(r'-->$'), '')
              .trim();
        }
        if (!raw.startsWith('{')) continue;
        try {
          final decoded = json.decode(raw);
          if (decoded is Map) {
            return PaymentBookModel.fromResponse(
              {'status': 'success', 'data': Map<String, dynamic>.from(decoded)},
            );
          }
        } catch (_) {}
      }
    }
    return null;
  }

  static List<InvoiceSummaryModel> _parseTable(String html) {
    final out = <InvoiceSummaryModel>[];
    final seen = <String>{};
    final rowRe = RegExp(r'<tr[^>]*>([\s\S]*?)</tr>', caseSensitive: false);
    // Capture attrs + body so DataTables `data-order="2026-12-01"` dates
    // are not lost when the visible cell text is empty/icon-only.
    final cellRe = RegExp(
      r'<t[dh]([^>]*)>([\s\S]*?)</t[dh]>',
      caseSensitive: false,
    );
    final invRe =
        RegExp(r'\b([AR]\d{2,}|\d{3,}/\d{4}-\d{2})\b', caseSensitive: false);
    final idRe = RegExp(
      r'(?:customer-invoices|invoices?|payment-book|bills?)/(\d+)',
      caseSensitive: false,
    );
    final moneyRe = RegExp(r'[-+]?\d[\d,]*\.?\d*');
    final dataDateRe = RegExp(
      r'''data-(?:order|date|value)=["']([^"']+)["']''',
      caseSensitive: false,
    );

    for (final row in rowRe.allMatches(html)) {
      final rowHtml = row.group(1) ?? '';
      final lower = rowHtml.toLowerCase();
      if (lower.contains('<th') ||
          lower.contains('invoice number') ||
          lower.contains('bill no')) {
        continue;
      }

      final cellTexts = <String>[];
      String? attrDate;
      for (final m in cellRe.allMatches(rowHtml)) {
        final attrs = m.group(1) ?? '';
        final text = _stripTags(m.group(2) ?? '').trim();
        for (final dm in dataDateRe.allMatches(attrs)) {
          final raw = (dm.group(1) ?? '').trim();
          if (_looksLikeDate(raw)) {
            attrDate ??= _normalizeDate(raw);
          }
        }
        if (text.isNotEmpty) cellTexts.add(text);
      }
      if (cellTexts.isEmpty && attrDate == null) continue;

      String? number;
      for (final c in cellTexts) {
        final m = invRe.firstMatch(c);
        if (m != null) {
          number = m.group(0)!.toUpperCase();
          break;
        }
      }
      if (number == null || number.isEmpty) continue;
      final key = number;
      if (!seen.add(key)) continue;

      final id = int.tryParse(idRe.firstMatch(rowHtml)?.group(1) ?? '');
      String? date = attrDate;
      String? customer;
      String? status;
      String? mode;
      final moneys = <double>[];

      for (final c in cellTexts) {
        if (invRe.hasMatch(c)) continue;
        final cl = c.toLowerCase();
        if (cl == 'view' || cl == 'edit' || cl == 'open') continue;
        if (_looksLikeDate(c)) {
          date ??= _normalizeDate(c);
          continue;
        }
        if (_looksLikeStatus(cl)) {
          status ??= c;
          continue;
        }
        if (_looksLikeMode(cl)) {
          mode ??= cl;
          continue;
        }
        final cleaned = c.replaceAll(',', '').replaceAll('₹', '').trim();
        if (moneyRe.hasMatch(cleaned) &&
            RegExp(r'^[-+]?\d').hasMatch(cleaned) &&
            !cleaned.contains('/')) {
          final v = double.tryParse(moneyRe.firstMatch(cleaned)!.group(0)!);
          if (v != null) moneys.add(v);
          continue;
        }
        if (c == '-' || c == '—' || c == 'Walk-in' || c == 'WALK-IN') {
          customer ??= c == 'Walk-in' || c == 'WALK-IN' ? null : c;
          continue;
        }
        customer ??= c;
      }

      // Last resort: any YYYY-MM-DD / DD/MM/YYYY in the raw row HTML.
      date ??= _firstDateInHtml(rowHtml);

      double? total;
      double? balance;
      if (moneys.length >= 2) {
        // Website Payment Book columns: … Mode | Total | Balance | Status
        total = moneys[moneys.length - 2];
        balance = moneys.last;
      } else if (moneys.length == 1) {
        total = moneys.first;
        balance = moneys.first;
      }

      final parsed = _parseBillStatus(status);
      out.add(
        InvoiceSummaryModel(
          id: id,
          invoiceNumber: number,
          invoiceDate: date,
          customer: customer,
          status: status,
          paymentMode: mode,
          total: total,
          balance: balance,
          moveState: parsed.moveState,
          paymentState: parsed.paymentState,
          isPaid: parsed.isPaid,
          isCreditCustomer: (mode ?? '').contains('credit'),
        ),
      );
    }
    return out;
  }

  static String? _firstDateInHtml(String rowHtml) {
    final patterns = [
      RegExp(r'\b(\d{4}-\d{2}-\d{2})\b'),
      RegExp(r'\b(\d{1,2}/\d{1,2}/\d{4})\b'),
      RegExp(r'\b(\d{1,2}-\d{1,2}-\d{4})\b'),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(rowHtml);
      if (m == null) continue;
      final normalized = _normalizeDate(m.group(1)!);
      if (normalized.isNotEmpty) return normalized;
    }
    return null;
  }

  /// Map website status badges (PAID / NOT_PAID / PARTIAL / DRAFT / …).
  /// Never treat "not_paid" as paid — `contains('paid')` falsely matches it.
  static ({
    String? moveState,
    String? paymentState,
    bool isPaid,
  }) _parseBillStatus(String? raw) {
    final state = (raw ?? '').toLowerCase().trim();
    final norm = state.replaceAll('_', ' ').replaceAll('-', ' ');
    if (norm.isEmpty) {
      return (moveState: null, paymentState: null, isPaid: false);
    }
    if (norm.contains('cancel')) {
      return (moveState: 'cancel', paymentState: null, isPaid: false);
    }
    if (norm == 'draft' || norm.contains('draft')) {
      return (moveState: 'draft', paymentState: null, isPaid: false);
    }
    if (norm.contains('not paid') ||
        norm == 'unpaid' ||
        norm == 'due' ||
        norm == 'outstanding') {
      return (moveState: 'posted', paymentState: 'not_paid', isPaid: false);
    }
    if (norm.contains('partial')) {
      return (moveState: 'posted', paymentState: 'partial', isPaid: false);
    }
    if (norm == 'paid' ||
        norm == 'payment done' ||
        norm == 'fully paid' ||
        norm.startsWith('paid ')) {
      return (moveState: 'posted', paymentState: 'paid', isPaid: true);
    }
    if (norm == 'open' || norm == 'posted') {
      return (moveState: 'posted', paymentState: 'not_paid', isPaid: false);
    }
    return (moveState: null, paymentState: null, isPaid: false);
  }

  static bool _looksLikeDate(String c) {
    final s = c.trim();
    if (s.isEmpty) return false;
    return RegExp(r'\d{1,4}[/-]\d{1,2}[/-]\d{1,4}').hasMatch(s) ||
        RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s) ||
        CalendarDate.parse(s) != null;
  }

  static bool _looksLikeStatus(String cl) {
    final norm = cl.replaceAll('_', ' ').replaceAll('-', ' ').trim();
    return norm == 'draft' ||
        norm == 'open' ||
        norm == 'paid' ||
        norm == 'cancel' ||
        norm == 'cancelled' ||
        norm == 'canceled' ||
        norm == 'partial' ||
        norm == 'posted' ||
        norm == 'not paid' ||
        norm == 'unpaid' ||
        norm == 'in payment' ||
        norm.contains('payment done');
  }

  /// Reads the website KPI strip: Invoices / Total Amount / Total Balance.
  static ({
    int? invoiceCount,
    double? totalAmount,
    double? totalBalance,
    String? dateFrom,
    String? dateTo,
  })? _parseKpiCards(String html) {
    final text = _stripTags(html);
    int? invoiceCount;
    double? totalAmount;
    double? totalBalance;
    String? dateFrom;
    String? dateTo;

    final inv = RegExp(
      r'Invoices\s*[:\-]?\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(text);
    if (inv != null) invoiceCount = int.tryParse(inv.group(1) ?? '');

    final amt = RegExp(
      r'Total\s*Amount\s*[:\-]?\s*₹?\s*([\d,]+(?:\.\d+)?)',
      caseSensitive: false,
    ).firstMatch(text);
    if (amt != null) {
      totalAmount = double.tryParse(
        (amt.group(1) ?? '').replaceAll(',', ''),
      );
    }

    final bal = RegExp(
      r'Total\s*Balance\s*[:\-]?\s*₹?\s*([\d,]+(?:\.\d+)?)',
      caseSensitive: false,
    ).firstMatch(text);
    if (bal != null) {
      totalBalance = double.tryParse(
        (bal.group(1) ?? '').replaceAll(',', ''),
      );
    }

    // Header subtitle: "21 Invoices - Balance ₹ 800.00"
    if (invoiceCount == null) {
      final sub = RegExp(
        r'(\d+)\s*Invoices\s*[-–]\s*Balance',
        caseSensitive: false,
      ).firstMatch(text);
      if (sub != null) invoiceCount = int.tryParse(sub.group(1) ?? '');
    }
    if (totalBalance == null) {
      final subBal = RegExp(
        r'Invoices\s*[-–]\s*Balance\s*₹?\s*([\d,]+(?:\.\d+)?)',
        caseSensitive: false,
      ).firstMatch(text);
      if (subBal != null) {
        totalBalance = double.tryParse(
          (subBal.group(1) ?? '').replaceAll(',', ''),
        );
      }
    }

    final period = RegExp(
      r'Period\s*[:\-]?\s*(\d{4}-\d{2}-\d{2})\s*[-–]\s*(\d{4}-\d{2}-\d{2})',
      caseSensitive: false,
    ).firstMatch(text);
    if (period != null) {
      dateFrom = period.group(1);
      dateTo = period.group(2);
    }

    if (invoiceCount == null && totalAmount == null && totalBalance == null) {
      return null;
    }
    return (
      invoiceCount: invoiceCount,
      totalAmount: totalAmount,
      totalBalance: totalBalance,
      dateFrom: dateFrom,
      dateTo: dateTo,
    );
  }

  static bool _looksLikeMode(String cl) {
    final t = cl.trim();
    return t == 'cash' ||
        t == 'credit' ||
        t == 'upi' ||
        t == 'card' ||
        t == 'cheque' ||
        t == 'check' ||
        t == 'bank' ||
        t == 'bank transfer' ||
        t.startsWith('credit ') ||
        t.startsWith('cash ');
  }

  static String _normalizeDate(String raw) {
    final d = CalendarDate.parse(raw.trim());
    if (d != null) return CalendarDate.ymd(d);
    return raw.trim();
  }

  static String _stripTags(String html) => html
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll(RegExp(r'&nbsp;', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static Uri? _nextPageUrl(String html) {
    final m = RegExp(
      r'''<a[^>]+href=["']([^"']*page=\d+[^"']*)["'][^>]*>\s*(?:Next|›|»|>)\s*<''',
      caseSensitive: false,
    ).firstMatch(html);
    final href = m?.group(1);
    if (href == null || href.isEmpty || href == '#') return null;
    if (href.startsWith('http')) return Uri.tryParse(href);
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return Uri.tryParse('$base${href.startsWith('/') ? '' : '/'}$href');
  }

  static List<InvoiceSummaryModel> _mergeById(
    List<InvoiceSummaryModel> a,
    List<InvoiceSummaryModel> b,
  ) {
    final byKey = <String, InvoiceSummaryModel>{};
    void put(InvoiceSummaryModel inv) {
      final key = inv.id != null && inv.id! > 0
          ? 'id:${inv.id}'
          : 'no:${inv.displayNumber}';
      byKey[key] = inv;
    }

    for (final inv in a) {
      put(inv);
    }
    for (final inv in b) {
      put(inv);
    }
    return byKey.values.toList(growable: false);
  }

  static double _sumTotals(List<InvoiceSummaryModel> rows) {
    var s = 0.0;
    for (final i in rows) {
      s += i.total ?? 0;
    }
    return s;
  }

  static double _sumBalances(List<InvoiceSummaryModel> rows) {
    var s = 0.0;
    for (final i in rows) {
      s += i.balance ?? 0;
    }
    return s;
  }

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
    bool acceptJson = false,
  }) async {
    final headers = <String, String>{
      'Accept': acceptJson
          ? 'application/json'
          : 'text/html,application/xhtml+xml',
      'User-Agent': SessionHelper.jsonUserAgent,
      'Connection': 'keep-alive',
    };
    if (referer != null && referer.isNotEmpty) headers['Referer'] = referer;
    final token = (bearerToken ?? '').trim();
    if (token.isNotEmpty) headers['Authorization'] = 'Bearer $token';
    final xsrf = (xsrfToken ?? _xsrfFromCookies(cookies) ?? '').trim();
    if (xsrf.isNotEmpty) {
      headers['X-XSRF-TOKEN'] = xsrf;
      headers['X-CSRF-TOKEN'] = xsrf;
    }
    if (cookies.isNotEmpty) {
      headers['Cookie'] =
          cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    }

    late final http.Response res;
    if (method == 'POST') {
      headers['Content-Type'] = 'application/x-www-form-urlencoded';
      res = await client
          .post(uri, headers: headers, body: form ?? const <String, String>{})
          .timeout(const Duration(seconds: 45));
    } else {
      res = await client
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 45));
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
  }

  static void _storeCookies(
    Map<String, String> jar,
    Map<String, String> headers,
  ) {
    final raw = headers['set-cookie'];
    if (raw == null || raw.isEmpty) return;
    for (final part in raw.split(',')) {
      final first = part.split(';').first;
      final eq = first.indexOf('=');
      if (eq <= 0) continue;
      final k = first.substring(0, eq).trim();
      final v = first.substring(eq + 1).trim();
      if (k.isNotEmpty) jar[k] = v;
    }
  }

  static String? _xsrfFromCookies(Map<String, String> cookies) {
    final raw = cookies['XSRF-TOKEN'];
    if (raw == null || raw.isEmpty) return null;
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  static String? _extractCsrf(String html) {
    final m = RegExp(
      r'''name=["']_token["']\s+value=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(html);
    if (m != null) return m.group(1);
    final meta = RegExp(
      r'''name=["']csrf-token["']\s+content=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(html);
    return meta?.group(1);
  }
}
