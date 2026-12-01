import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/invoice_summary_model.dart';
import '../../models/payment_book_model.dart';
import '../services/WebApi/web_api_impl.dart';
import 'api_request_helper.dart';
import 'auth_session_store.dart';
import 'calendar_date.dart';
import 'endPoints.dart';
import 'invoice_series_classifier.dart';
import 'payment_book_web_api.dart';
import 'payment_history_service.dart';

class PaymentBookService {
  const PaymentBookService._();

  /// Last book written (home card / optimistic upsert).
  static PaymentBookModel? _cache;
  static DateTime? _cachedAt;
  static String? _cacheKey;
  /// Per-filter caches so today/home refresh cannot wipe a date-range list.
  static final Map<String, PaymentBookModel> _cacheByKey = {};
  static final Map<String, DateTime> _cachedAtByKey = {};
  static final Map<String, Future<PaymentBookModel>> _inFlightByKey = {};
  static const _cacheTtl = Duration(seconds: 8);

  /// `get_payment_book` crashes on string `date_from`/`date_to`
  /// (`'str' object has no attribute 'strftime'`).
  /// Custom date ranges use `get_payment_history` as a fallback.
  static const bool paymentBookAcceptsDateStrings = false;

  static bool get hasFreshCache =>
      _cache != null &&
      _cachedAt != null &&
      DateTime.now().difference(_cachedAt!) < _cacheTtl;

  static bool _hasFreshKey(String key) {
    final at = _cachedAtByKey[key];
    return at != null &&
        _cacheByKey.containsKey(key) &&
        DateTime.now().difference(at) < _cacheTtl;
  }

  static PaymentBookModel? get cachedBook => _cache;

  static String _key({
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
  }) =>
      '${dateFrom ?? ''}|${dateTo ?? ''}|${customer ?? ''}|'
      '${customerType ?? ''}|${paymentMode ?? ''}';

  static bool _isTodayOnly(String? dateFrom, String? dateTo) {
    final today = _formatApiDate(PaymentBookFilter.todayDate());
    // No dates = show all (history fallback). Do not treat as "today".
    if (dateFrom == null && dateTo == null) return false;
    return dateFrom == today && (dateTo == null || dateTo == today);
  }

  static Future<PaymentBookModel> fetch({
    required String sessionId,
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
    bool forceRefresh = false,
  }) async {
    final key = _key(
      dateFrom: dateFrom,
      dateTo: dateTo,
      customer: customer,
      customerType: customerType,
      paymentMode: paymentMode,
    );
    if (!forceRefresh && _hasFreshKey(key)) {
      return _cacheByKey[key]!;
    }

    final pending = _inFlightByKey[key];
    if (!forceRefresh && pending != null) {
      return pending;
    }

    final priorKey = _cacheKey;
    final future = _fetchFromApi(
      sessionId: sessionId,
      dateFrom: dateFrom,
      dateTo: dateTo,
      customer: customer,
      customerType: customerType,
      paymentMode: paymentMode,
      filterKey: key,
      priorKey: priorKey,
    );
    _inFlightByKey[key] = future;
    try {
      final result = await future;
      _cacheByKey[key] = result;
      _cachedAtByKey[key] = DateTime.now();
      _cache = result;
      _cachedAt = DateTime.now();
      _cacheKey = key;
      return result;
    } finally {
      if (identical(_inFlightByKey[key], future)) {
        _inFlightByKey.remove(key);
      }
    }
  }

  static PaymentBookModel _bookFromWebsite(
    PaymentBookModel web, {
    String? dateFrom,
    String? dateTo,
  }) {
    final invoices = _enrichModesFromHistory(web.invoices);
    if (kDebugMode) {
      final open = invoices
          .where(
            (i) => i.paymentBookRowStyle == PaymentBookRowStyle.creditOpen,
          )
          .length;
      final paid = invoices
          .where(
            (i) => i.paymentBookRowStyle == PaymentBookRowStyle.creditPaid,
          )
          .length;
      debugPrint(
        'get_payment_book credit styles open=$open paid=$paid '
        'of ${invoices.length}',
      );
    }
    return PaymentBookModel(
      cardName: web.cardName ?? 'Payment Book',
      dateFrom: dateFrom ?? web.dateFrom,
      dateTo: dateTo ?? web.dateTo,
      homeCount: web.homeCount > 0 ? web.homeCount : invoices.length,
      totalCount: web.totalCount > 0 ? web.totalCount : invoices.length,
      totalBalance: web.totalBalance,
      totalAmount: web.totalAmount,
      invoices: invoices,
    );
  }

  static Future<PaymentBookModel> _fetchFromApi({
    required String sessionId,
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
    required String filterKey,
    String? priorKey,
  }) async {
    // Today: Flutter get_payment_book already returns payment_mode for Credit
    // Unpaid / Credit Paid colours. Hitting the website scrape first made the
    // colour legend wait on a slow login+HTML path even when the API was ready.
    // Date ranges still prefer the website (API ignores custom dates).
    PaymentBookModel book;
    var via = 'api';
    final todayOnly = _isTodayOnly(dateFrom, dateTo);
    final webFuture = _fetchViaWebsite(
      dateFrom: dateFrom,
      dateTo: dateTo,
      customer: customer,
      customerType: customerType,
      paymentMode: paymentMode,
    );

    if (todayOnly) {
      final apiBook = await _fetchPaymentBookEndpoint(
        sessionId: sessionId,
        customer: customer,
        customerType: customerType,
        paymentMode: paymentMode,
      );
      book = PaymentBookModel(
        cardName: apiBook.cardName,
        dateFrom: dateFrom ?? apiBook.dateFrom,
        dateTo: dateTo ?? apiBook.dateTo,
        homeCount: apiBook.homeCount,
        totalCount: apiBook.totalCount,
        totalBalance: apiBook.totalBalance,
        totalAmount: apiBook.totalAmount,
        invoices: _enrichModesFromHistory(apiBook.invoices),
      );
      via = 'api';

      // If the scrape already finished with rows, prefer it; otherwise keep API
      // and let a late scrape warm the cache for the next open.
      final web = await Future.any<PaymentBookModel?>([
        webFuture,
        Future<PaymentBookModel?>.delayed(
          const Duration(milliseconds: 250),
          () => null,
        ),
      ]);
      if (web != null && web.invoices.isNotEmpty) {
        book = _bookFromWebsite(web, dateFrom: dateFrom, dateTo: dateTo);
        via = 'website';
      } else {
        unawaited(() async {
          final late = await webFuture;
          if (late == null || late.invoices.isEmpty) return;
          final upgraded = _applyTrustedTotals(
            _applyLocalFilters(
              _bookFromWebsite(late, dateFrom: dateFrom, dateTo: dateTo),
              customer: customer,
              customerType: customerType,
              paymentMode: paymentMode,
            ),
          );
          _cacheByKey[filterKey] = upgraded;
          _cachedAtByKey[filterKey] = DateTime.now();
          _cache = upgraded;
          _cachedAt = DateTime.now();
          _cacheKey = filterKey;
          if (kDebugMode) {
            debugPrint(
              'get_payment_book late website upgrade '
              '${upgraded.invoices.length} invoices',
            );
          }
        }());
      }
    } else {
      final web = await webFuture;
      if (web != null && web.invoices.isNotEmpty) {
        book = _bookFromWebsite(web, dateFrom: dateFrom, dateTo: dateTo);
        via = 'website';
      } else {
        book = await _fetchViaPaymentHistory(
          sessionId: sessionId,
          dateFrom: dateFrom,
          dateTo: dateTo,
        );
        via = 'history';
      }
    }

    // Client-side filters (API may ignore customer name; history fallback
    // also needs type/mode filtering). Always re-apply trusted Dis% totals
    // after filters so parallel home refreshes cannot flash MRP amounts.
    final filtered = _applyTrustedTotals(
      _applyLocalFilters(
        book,
        customer: customer,
        customerType: customerType,
        paymentMode: paymentMode,
      ),
    );

    if (kDebugMode) {
      debugPrint(
        'get_payment_book ready ${filtered.invoices.length} invoices '
        'amount=${filtered.totalAmount} via=$via '
        'from=${filtered.dateFrom} to=${filtered.dateTo}',
      );
    }

    // Only merge into a *same-filter* cache after a sparse refresh.
    // Never blend today (7) with a prior date-range list (108).
    final prior = _cache;
    final priorN = prior?.invoices.length ?? 0;
    final nextN = filtered.invoices.length;
    final sameFilter = priorKey == filterKey;
    final homeHint = filtered.homeCount;
    if (sameFilter &&
        prior != null &&
        priorN > 0 &&
        nextN < priorN &&
        (nextN == 0 || (homeHint > 0 && nextN < homeHint))) {
      final merged = _mergeInvoiceLists(prior.invoices, filtered.invoices);
      var bal = 0.0;
      var tot = 0.0;
      for (final inv in merged) {
        bal += inv.balance ?? 0;
        tot += inv.total ?? 0;
      }
      final kept = PaymentBookModel(
        cardName: (filtered.cardName ?? '').isNotEmpty
            ? filtered.cardName
            : prior.cardName,
        dateFrom: filtered.dateFrom ?? prior.dateFrom,
        dateTo: filtered.dateTo ?? prior.dateTo,
        homeCount: homeHint > prior.homeCount ? homeHint : prior.homeCount,
        totalCount: merged.length,
        totalBalance: filtered.totalBalance ?? bal,
        totalAmount: filtered.totalAmount ?? tot,
        invoices: merged,
      );
      _cacheByKey[filterKey] = kept;
      _cachedAtByKey[filterKey] = DateTime.now();
      _cache = kept;
      _cachedAt = DateTime.now();
      _cacheKey = filterKey;
      return kept;
    }

    _cacheByKey[filterKey] = filtered;
    _cachedAtByKey[filterKey] = DateTime.now();
    _cache = filtered;
    _cachedAt = DateTime.now();
    _cacheKey = filterKey;
    return filtered;
  }

  /// Fill blank scrape payment_mode / credit flags from invoice history cache.
  /// Keeps website Total/Balance/status — never ORs [isPaid] from history.
  static List<InvoiceSummaryModel> _enrichModesFromHistory(
    List<InvoiceSummaryModel> rows,
  ) {
    final seed = PaymentHistoryService.cachedInvoices;
    if (seed == null || seed.isEmpty) return rows;

    final byId = <int, InvoiceSummaryModel>{};
    final byNumber = <String, InvoiceSummaryModel>{};
    for (final inv in seed) {
      final id = inv.id;
      if (id != null) byId[id] = inv;
      final num = (inv.invoiceNumber ?? '').trim().toUpperCase();
      if (num.isNotEmpty) byNumber[num] = inv;
    }

    return rows.map((row) {
      InvoiceSummaryModel? hit;
      final id = row.id;
      if (id != null) hit = byId[id];
      if (hit == null) {
        final num = (row.invoiceNumber ?? '').trim().toUpperCase();
        if (num.isNotEmpty) hit = byNumber[num];
      }
      if (hit == null) return row;

      final rowMode = (row.paymentMode ?? '').trim().toLowerCase();
      final hitMode = (hit.paymentMode ?? '').trim().toLowerCase();
      final hitIsCredit =
          hitMode.contains('credit') || hit.isCreditCustomer;
      final rowLooksNonCredit = rowMode.contains('cash') ||
          rowMode.contains('upi') ||
          rowMode.contains('card') ||
          rowMode.contains('cheque') ||
          rowMode.contains('bank');
      // Scrape/API often tags credit bills as cash; always prefer history
      // credit so list / Payment Book colours do not flicker on refresh.
      final String? mode;
      if (rowMode.isEmpty) {
        mode = hit.paymentMode;
      } else if (hitIsCredit && rowLooksNonCredit) {
        mode = hit.paymentMode ?? 'credit';
      } else {
        mode = InvoiceSummaryModel.preferPaymentMode(
          row.paymentMode,
          hit.paymentMode,
        );
      }
      final payState = (row.paymentState ?? '').trim().isNotEmpty
          ? row.paymentState
          : hit.paymentState;
      final status =
          (row.status ?? '').trim().isNotEmpty ? row.status : hit.status;
      final move = (row.moveState ?? '').trim().isNotEmpty
          ? row.moveState
          : hit.moveState;
      final customer = (row.customer ?? '').trim().isNotEmpty
          ? row.customer
          : hit.customer;
      final invoiceDate = (row.invoiceDate ?? '').trim().isNotEmpty
          ? row.invoiceDate
          : hit.invoiceDate;
      final createdAt = (row.createdAt ?? '').trim().isNotEmpty
          ? row.createdAt
          : hit.createdAt;
      final createDateDisplay = (row.createDateDisplay ?? '').trim().isNotEmpty
          ? row.createDateDisplay
          : hit.createDateDisplay;
      final credit = row.isCreditCustomer ||
          hit.isCreditCustomer ||
          (mode ?? '').toLowerCase().contains('credit');

      if (mode == row.paymentMode &&
          payState == row.paymentState &&
          status == row.status &&
          move == row.moveState &&
          customer == row.customer &&
          invoiceDate == row.invoiceDate &&
          createdAt == row.createdAt &&
          createDateDisplay == row.createDateDisplay &&
          credit == row.isCreditCustomer) {
        return row;
      }

      return InvoiceSummaryModel(
        id: row.id ?? hit.id,
        invoiceNumber: row.invoiceNumber ?? hit.invoiceNumber,
        customer: customer,
        pharmacyCustomerId: row.pharmacyCustomerId ?? hit.pharmacyCustomerId,
        address: row.address ?? hit.address,
        phone: row.phone ?? hit.phone,
        responsiblePerson: row.responsiblePerson ?? hit.responsiblePerson,
        doctor: row.doctor ?? hit.doctor,
        invoiceDate: invoiceDate,
        createdAt: createdAt,
        createDateDisplay: createDateDisplay,
        expiryMedicineBill: row.expiryMedicineBill || hit.expiryMedicineBill,
        verifyStatus: row.verifyStatus ?? hit.verifyStatus,
        billedBy: row.billedBy ?? hit.billedBy,
        taxAmount: InvoiceSummaryModel.preferAmount(
          row.taxAmount,
          hit.taxAmount,
        ),
        balance: InvoiceSummaryModel.preferBalance(row.balance, hit.balance),
        subtotal: InvoiceSummaryModel.preferAmount(row.subtotal, hit.subtotal),
        discountTotal: InvoiceSummaryModel.preferAmount(
          row.discountTotal,
          hit.discountTotal,
        ),
        total: InvoiceSummaryModel.preferAmount(row.total, hit.total),
        supplierInvoiceNo: row.supplierInvoiceNo ?? hit.supplierInvoiceNo,
        poNumber: row.poNumber ?? hit.poNumber,
        supplierInvoiceAmount:
            row.supplierInvoiceAmount ?? hit.supplierInvoiceAmount,
        previousInvoice: row.previousInvoice ?? hit.previousInvoice,
        deliveryDate: row.deliveryDate ?? hit.deliveryDate,
        status: status,
        moveState: move,
        paymentState: payState,
        isPaid: row.isPaid,
        paymentMode: mode,
        advanceAmount: row.advanceAmount ?? hit.advanceAmount,
        oldBalance: row.oldBalance ?? hit.oldBalance,
        gstType: row.gstType ?? hit.gstType,
        discountCategory: row.discountCategory ?? hit.discountCategory,
        discountType: row.discountType ?? hit.discountType,
        discountRate: row.discountRate ?? hit.discountRate,
        verifiedBy: row.verifiedBy ?? hit.verifiedBy,
        expense: row.expense ?? hit.expense,
        expenseAmt: row.expenseAmt ?? hit.expenseAmt,
        remarks: row.remarks ?? hit.remarks,
        workMinutes: row.workMinutes ?? hit.workMinutes,
        workHours: row.workHours ?? hit.workHours,
        isCreditCustomer: credit,
        sequencePrefix: row.sequencePrefix ?? hit.sequencePrefix,
        invoiceType: row.invoiceType ?? hit.invoiceType,
        b2bFlag: row.b2bFlag ?? hit.b2bFlag,
        lines: row.lines.isNotEmpty ? row.lines : hit.lines,
      );
    }).toList(growable: false);
  }

  static Future<PaymentBookModel?> _fetchViaWebsite({
    String? dateFrom,
    String? dateTo,
    String? customer,
    String? customerType,
    String? paymentMode,
  }) async {
    try {
      final auth = await AuthSessionStore.load();
      final email = (auth?.email ?? '').trim();
      final password = auth?.password ?? '';
      if (email.isEmpty || password.isEmpty) return null;
      return await PaymentBookWebApi.fetch(
        email: email,
        password: password,
        apiToken: auth?.apiToken ?? AuthSessionStore.currentApiToken,
        dateFrom: dateFrom,
        dateTo: dateTo,
        customer: customer,
        customerType: customerType,
        paymentMode: paymentMode,
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('payment book website: $e\n$s');
      return null;
    }
  }

  static List<InvoiceSummaryModel> _mergeInvoiceLists(
    List<InvoiceSummaryModel> base,
    List<InvoiceSummaryModel> incoming,
  ) {
    final byId = <int, InvoiceSummaryModel>{};
    for (final inv in incoming) {
      final id = inv.id;
      if (id != null) byId[id] = inv;
    }
    final out = <InvoiceSummaryModel>[];
    final seen = <int>{};
    for (final inv in incoming) {
      final id = inv.id;
      if (id == null) {
        out.add(inv);
        continue;
      }
      if (seen.contains(id)) continue;
      seen.add(id);
      out.add(inv);
    }
    for (final inv in base) {
      final id = inv.id;
      if (id == null) {
        out.add(inv);
        continue;
      }
      if (seen.contains(id)) continue;
      seen.add(id);
      final patch = byId[id];
      out.add(patch == null ? inv : inv.mergedWith(patch));
    }
    return out;
  }

  static Future<PaymentBookModel> _fetchPaymentBookEndpoint({
    required String sessionId,
    String? customer,
    String? customerType,
    String? paymentMode,
  }) async {
    final params = <String, dynamic>{};
    if (customer != null && customer.trim().isNotEmpty) {
      params['customer'] = customer.trim();
      params['customer_name'] = customer.trim();
    }
    if (customerType != null && customerType.isNotEmpty) {
      params['customer_type'] = customerType;
    }
    if (paymentMode != null && paymentMode.isNotEmpty) {
      params['payment_mode'] = paymentMode;
    }

    final webApi = WebApiImpl();
    final response = await webApi.fetchInvoiceList(
      endpointPath: EndPoint.paymentBook.path,
      userDetails: ApiRequestHelper.jsonRpcCall(params),
      sessionId: sessionId,
      logResponseBody: kDebugMode,
    );

    if (response.statusCode != 200) {
      return _cache ?? const PaymentBookModel();
    }

    final body = json.decode(response.body);
    if (body is! Map) return _cache ?? const PaymentBookModel();

    final map = Map<String, dynamic>.from(body);
    final result = map['result'];
    if (result is Map && result['status'] == 'error') {
      if (kDebugMode) {
        debugPrint('get_payment_book error: ${result['message']}');
      }
      return _cache ?? const PaymentBookModel();
    }

    final parsed = _applyTrustedTotals(PaymentBookModel.fromResponse(map));
    // Today-only endpoint often returns invoices:[] (or a short page) while
    // totals/home_count reflect more bills. Fill from history/cache so the
    // list matches the filter totals.
    final apiCount = parsed.totalCount > 0 ? parsed.totalCount : parsed.homeCount;
    final needsFill = parsed.invoices.isEmpty ||
        (apiCount > 0 && parsed.invoices.length < apiCount);
    if (needsFill &&
        (_cache?.invoices.isNotEmpty == true ||
            PaymentHistoryService.hasAnyCache)) {
      final seed = _cache?.invoices.isNotEmpty == true
          ? _cache!.invoices
          : (PaymentHistoryService.cachedInvoices ?? const []);
      if (seed.isNotEmpty) {
        final today = CalendarDate.today();
        final ranged = seed.where((inv) {
          final day = CalendarDate.parse(inv.invoiceDate);
          if (day == null) return true;
          return !day.isBefore(today) && !day.isAfter(today);
        }).toList(growable: false);
        if (ranged.isEmpty) return parsed;
        final merged = _mergeInvoiceLists(parsed.invoices, ranged);
        var bal = 0.0;
        var tot = 0.0;
        for (final inv in merged) {
          bal += inv.balance ?? 0;
          tot += inv.total ?? 0;
        }
        return PaymentBookModel(
          cardName: parsed.cardName,
          dateFrom: parsed.dateFrom,
          dateTo: parsed.dateTo,
          homeCount: parsed.homeCount,
          totalCount: merged.length,
          // Prefer API money totals when present — they match the website.
          totalBalance: parsed.totalBalance ?? bal,
          totalAmount: parsed.totalAmount ?? tot,
          invoices: merged,
        );
      }
    }
    return parsed;
  }

  /// Fallback when payment-book date params are broken on the server.
  /// Uses [PaymentHistoryService] so sparse `get_payment_history` still
  /// expands via `get_customer_invoice_list` instead of wiping the catalog.
  static Future<PaymentBookModel> _fetchViaPaymentHistory({
    required String sessionId,
    String? dateFrom,
    String? dateTo,
  }) async {
    final invoices = await PaymentHistoryService.fetchInvoices(
      sessionId: sessionId,
      forceRefresh: true,
    );
    // Keep only rows inside the requested date window (API may return extra).
    // Keep numbered drafts the website still lists (e.g. R1034).
    final ranged = invoices.where((inv) {
      final state =
          (inv.moveState ?? inv.paymentState ?? inv.status ?? '')
              .toLowerCase();
      if (state.contains('cancel')) return false;
      final day = CalendarDate.parse(inv.invoiceDate);
      if (day == null) return true;
      if (dateFrom != null) {
        final from = CalendarDate.parse(dateFrom);
        if (from != null && day.isBefore(from)) {
          return false;
        }
      }
      if (dateTo != null) {
        final to = CalendarDate.parse(dateTo);
        if (to != null && day.isAfter(to)) {
          return false;
        }
      }
      return true;
    }).toList(growable: false);

    double bal = 0;
    double tot = 0;
    for (final inv in ranged) {
      bal += inv.balance ?? 0;
      tot += inv.total ?? 0;
    }

    return PaymentBookModel(
      cardName: 'Payment Book',
      dateFrom: dateFrom,
      dateTo: dateTo,
      homeCount: ranged.length,
      totalCount: ranged.length,
      totalBalance: bal,
      totalAmount: tot,
      invoices: ranged,
    );
  }

  static PaymentBookModel _applyTrustedTotals(PaymentBookModel book) {
    final list = book.invoices
        .map(PaymentHistoryService.withTrustedTotals)
        .toList(growable: false);
    if (identical(list, book.invoices)) return book;
    var changed = false;
    for (var i = 0; i < list.length; i++) {
      if (!identical(list[i], book.invoices[i])) {
        changed = true;
        break;
      }
    }
    if (!changed) return book;
    var bal = 0.0;
    var tot = 0.0;
    for (final inv in list) {
      bal += inv.balance ?? 0;
      tot += inv.total ?? 0;
    }
    // Keep website/API KPI totals when present — row-level Dis% patches
    // must not replace the Payment Book summary cards.
    return PaymentBookModel(
      cardName: book.cardName,
      dateFrom: book.dateFrom,
      dateTo: book.dateTo,
      homeCount: book.homeCount,
      totalCount: list.length,
      totalBalance: book.totalBalance ?? bal,
      totalAmount: book.totalAmount ?? tot,
      invoices: list,
    );
  }

  static PaymentBookModel _applyLocalFilters(
    PaymentBookModel book, {
    String? customer,
    String? customerType,
    String? paymentMode,
  }) {
    var list = List<InvoiceSummaryModel>.from(book.invoices);

    if (customer != null && customer.trim().isNotEmpty) {
      final q = customer.trim().toLowerCase();
      list = list.where((item) {
        final name = item.listCustomerLabel.toLowerCase();
        final raw = (item.customer ?? '').toLowerCase();
        final number = (item.invoiceNumber ?? '').toLowerCase();
        return name.contains(q) ||
            raw.contains(q) ||
            number.contains(q) ||
            (q.contains('walk') && item.isWalkInOrNamelessCustomer);
      }).toList(growable: false);
    }

    if (customerType != null && customerType.isNotEmpty) {
      list = list.where((item) {
        switch (customerType) {
          case 'credit':
            return item.isCreditPaymentMode;
          case 'normal':
            return !item.isCreditPaymentMode;
          case 'b2b':
            return InvoiceSeriesClassifier.isB2bInvoice(item);
          case 'b2c':
            return InvoiceSeriesClassifier.isB2cInvoice(item);
          default:
            return true;
        }
      }).toList(growable: false);
    }

    if (paymentMode != null && paymentMode.isNotEmpty) {
      final mode = paymentMode.toLowerCase();
      list = list.where((item) {
        final raw = (item.paymentMode ?? '').toLowerCase().trim();
        // Drafts often omit mode; treat blank as cash (same as PaymentBookFilter).
        if (raw.isEmpty) return mode == 'cash';
        return raw == mode || raw.contains(mode);
      }).toList(growable: false);
    }

    if (identical(list, book.invoices) || list.length == book.invoices.length) {
      // Still recompute when we filtered in place with same length unlikely;
      // only skip rebuild when nothing changed.
      final unchanged = list.length == book.invoices.length &&
          (list.isEmpty || identical(list.first, book.invoices.first));
      if (unchanged) return book;
    }

    double bal = 0;
    double tot = 0;
    for (final inv in list) {
      bal += inv.balance ?? 0;
      tot += inv.total ?? 0;
    }

    return PaymentBookModel(
      cardName: book.cardName,
      dateFrom: book.dateFrom,
      dateTo: book.dateTo,
      homeCount: list.length,
      totalCount: list.length,
      totalBalance: bal,
      totalAmount: tot,
      invoices: list,
    );
  }

  static Future<void> prefetch(
    String sessionId, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && hasFreshCache) return;
    try {
      // Home card matches website Payment Book default (today).
      final today = _formatApiDate(PaymentBookFilter.todayDate());
      await fetch(
        sessionId: sessionId,
        dateFrom: today,
        dateTo: today,
        forceRefresh: forceRefresh,
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('Payment book prefetch: $e\n$s');
    }
  }

  static String _formatApiDate(DateTime date) {
    final y = date.year.toString().padLeft(4, '0');
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static void clearCache() {
    _cache = null;
    _cachedAt = null;
    _cacheKey = null;
    _cacheByKey.clear();
    _cachedAtByKey.clear();
    _inFlightByKey.clear();
  }

  /// Optimistically drop a discarded draft from the home/payment-book cache.
  static void removeInvoice(int invoiceId) {
    if (invoiceId <= 0) return;
    final book = _cache;
    if (book == null) return;
    final kept = book.invoices.where((i) => i.id != invoiceId).toList();
    if (kept.length == book.invoices.length) return;
    var balance = 0.0;
    var amount = 0.0;
    for (final inv in kept) {
      balance += inv.balance ?? 0;
      amount += inv.total ?? 0;
    }
    _cache = PaymentBookModel(
      cardName: book.cardName,
      dateFrom: book.dateFrom,
      dateTo: book.dateTo,
      homeCount: (book.homeCount - 1).clamp(0, 1 << 30).toInt(),
      totalCount: kept.length,
      totalBalance: balance,
      totalAmount: amount,
      invoices: kept,
    );
    _cachedAt = DateTime.now();
  }

  /// Patch / insert one invoice so the home Payment Book card updates instantly.
  static void upsertInvoice(InvoiceSummaryModel invoice) {
    final id = invoice.id;
    if (id == null || id <= 0) return;
    final patched = PaymentHistoryService.withTrustedTotals(invoice);
    final book = _cache;
    final list = List<InvoiceSummaryModel>.from(book?.invoices ?? const []);
    final idx = list.indexWhere((i) => i.id == id);
    if (idx >= 0) {
      list[idx] = PaymentHistoryService.withTrustedTotals(
        list[idx].mergedWith(patched),
      );
    } else {
      list.insert(0, patched);
    }
    var balance = 0.0;
    var amount = 0.0;
    for (final inv in list) {
      balance += inv.balance ?? 0;
      amount += inv.total ?? 0;
    }
    final next = PaymentBookModel(
      cardName: book?.cardName ?? 'Payment Book',
      dateFrom: book?.dateFrom,
      dateTo: book?.dateTo,
      homeCount: list.length,
      totalCount: list.length,
      totalBalance: balance,
      totalAmount: amount,
      invoices: list,
    );
    _cache = next;
    _cachedAt = DateTime.now();
    // Keep per-filter cache in sync so Credit Unpaid/Paid colour filters
    // see the upsert without waiting for the next network fetch.
    final key = _cacheKey;
    if (key != null) {
      _cacheByKey[key] = next;
      _cachedAtByKey[key] = _cachedAt!;
    }
    final today = _formatApiDate(PaymentBookFilter.todayDate());
    final todayKey = _key(dateFrom: today, dateTo: today);
    _cacheByKey[todayKey] = next;
    _cachedAtByKey[todayKey] = _cachedAt!;
  }
}
