import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/cheque_clearance_model.dart';
import '../services/WebApi/web_api_impl.dart';
import 'api_request_helper.dart';
import 'calendar_date.dart';
import 'endPoints.dart';

class ChequeClearanceService {
  const ChequeClearanceService._();

  static List<ChequeClearanceModel>? _cache;
  static DateTime? _cachedAt;
  static Future<List<ChequeClearanceModel>>? _inFlight;
  /// Short TTL so live sync / list page pick up new deposits quickly.
  static const _cacheTtl = Duration(seconds: 4);
  /// Dedicated Laravel endpoint is stubbed empty on the current host —
  /// prefer the payment-list path and only retry dedicated occasionally.
  static bool _preferPaymentList = true;
  static DateTime? _lastDedicatedProbeAt;

  static bool get hasFreshCache =>
      _cache != null &&
      _cachedAt != null &&
      DateTime.now().difference(_cachedAt!) < _cacheTtl;

  static List<ChequeClearanceModel>? get cachedItems => _cache;

  /// Stable id set for change / notification detection.
  static Set<int> fingerprintIds([List<ChequeClearanceModel>? items]) {
    final list = items ?? _cache ?? const <ChequeClearanceModel>[];
    final ids = <int>{};
    for (final c in list) {
      final id = c.partnerPaymentId ?? c.id;
      if (id != null && id > 0) ids.add(id);
    }
    return ids;
  }

  static Future<List<ChequeClearanceModel>> fetch({
    required String sessionId,
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && hasFreshCache) {
      return _cache!;
    }

    final pending = _inFlight;
    if (!forceRefresh && pending != null) {
      return pending;
    }

    final future = _fetchFromApi(sessionId: sessionId);
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    }
  }

  static Future<List<ChequeClearanceModel>> _fetchFromApi({
    required String sessionId,
  }) async {
    final webApi = WebApiImpl();
    final today = CalendarDate.ymd();

    // Payment list is the working source on the current Laravel host.
    // Skip the empty dedicated call on the hot path; probe it rarely.
    var viaPayments = false;
    List<ChequeClearanceModel> items = const [];

    final shouldProbeDedicated = !_preferPaymentList ||
        _lastDedicatedProbeAt == null ||
        DateTime.now().difference(_lastDedicatedProbeAt!) >
            const Duration(minutes: 5);

    if (shouldProbeDedicated && !_preferPaymentList) {
      items = await _fetchDedicatedEndpoint(
        webApi: webApi,
        sessionId: sessionId,
      );
      _lastDedicatedProbeAt = DateTime.now();
      if (items.isEmpty) _preferPaymentList = true;
    }

    if (items.isEmpty) {
      items = await _fetchViaCustomerPayments(
        webApi: webApi,
        sessionId: sessionId,
        todayYmd: today,
      );
      viaPayments = items.isNotEmpty;
      if (viaPayments) _preferPaymentList = true;
    }

    // Rare background probe of dedicated endpoint without blocking UX.
    if (_preferPaymentList && shouldProbeDedicated) {
      _lastDedicatedProbeAt = DateTime.now();
      unawaited(() async {
        final probe = await _fetchDedicatedEndpoint(
          webApi: WebApiImpl(),
          sessionId: sessionId,
        );
        if (probe.isNotEmpty) {
          _preferPaymentList = false;
          _cache = probe;
          _cachedAt = DateTime.now();
        }
      }());
    }

    if (kDebugMode) {
      debugPrint(
        'get_cheque_clearance ready ${items.length} cheques '
        'viaPayments=$viaPayments today=$today',
      );
      if (items.isNotEmpty) {
        final first = items.first;
        debugPrint(
          'cheque[0]=${first.serialNumber ?? first.displayChequeNo} '
          'total=${first.totalAmount} clearance=${first.clearanceDate} '
          'pay=${first.displayCustomerPayment}',
        );
      }
    }

    _cache = items;
    _cachedAt = DateTime.now();
    return items;
  }

  static Future<List<ChequeClearanceModel>> _fetchDedicatedEndpoint({
    required WebApiImpl webApi,
    required String sessionId,
  }) async {
    try {
      final response = await webApi.fetchInvoiceList(
        endpointPath: EndPoint.chequeClearance.path,
        userDetails: ApiRequestHelper.jsonRpcCall(<String, dynamic>{
          'date': CalendarDate.ymd(),
          'clearance_date': CalendarDate.ymd(),
        }),
        sessionId: sessionId,
        logResponseBody: false,
      );

      if (response.statusCode != 200) {
        if (kDebugMode) {
          debugPrint(
            'get_cheque_clearance HTTP ${response.statusCode}',
          );
        }
        return const [];
      }

      final body = json.decode(response.body);
      if (body is! Map) return const [];

      final map = Map<String, dynamic>.from(body);
      if (map['result'] is Map &&
          (map['result'] as Map)['status'] == 'error') {
        return const [];
      }
      if (map['status'] == 'error') return const [];

      final items = ChequeClearanceModel.parseList(map);
      if (kDebugMode && items.isEmpty) {
        final preview = response.body.length > 400
            ? '${response.body.substring(0, 400)}…'
            : response.body;
        debugPrint('get_cheque_clearance empty dedicated: $preview');
      }
      return items;
    } catch (e, s) {
      if (kDebugMode) {
        debugPrint('get_cheque_clearance dedicated err: $e\n$s');
      }
      return const [];
    }
  }

  /// Build today's clearance rows from `get_customer_payment_list`.
  ///
  /// On http://46.37.122.167:8000 the dedicated clearance API returns
  /// `cheques: []` even when cheque payments have `deposit_date` = today.
  static Future<List<ChequeClearanceModel>> _fetchViaCustomerPayments({
    required WebApiImpl webApi,
    required String sessionId,
    required String todayYmd,
  }) async {
    try {
      final response = await webApi.fetchInvoiceList(
        endpointPath: EndPoint.customerPaymentList.path,
        userDetails: ApiRequestHelper.jsonRpcCall(<String, dynamic>{
          // Newest payments first — enough to cover today's cheque deposits.
          'limit': 120,
          'offset': 0,
        }),
        sessionId: sessionId,
        logResponseBody: false,
      );
      if (response.statusCode != 200) {
        if (kDebugMode) {
          debugPrint(
            'cheque fallback get_customer_payment_list '
            'HTTP ${response.statusCode}',
          );
        }
        return const [];
      }

      final decoded = json.decode(response.body);
      if (decoded is! Map) return const [];
      final rows = _extractPaymentMaps(Map<String, dynamic>.from(decoded));
      final out = <ChequeClearanceModel>[];

      for (final raw in rows) {
        if (!_isChequePayment(raw)) continue;
        if (_isInactivePayment(raw)) continue;
        if (!_matchesTodayClearance(raw, todayYmd)) continue;
        out.add(_chequeFromPayment(raw));
      }

      out.sort((a, b) {
        final ai = a.partnerPaymentId ?? a.id ?? 0;
        final bi = b.partnerPaymentId ?? b.id ?? 0;
        return bi.compareTo(ai);
      });

      if (kDebugMode) {
        debugPrint(
          'cheque fallback from payments: ${out.length} for $todayYmd '
          '(scanned ${rows.length} payments)',
        );
      }
      return out;
    } catch (e, s) {
      if (kDebugMode) {
        debugPrint('cheque fallback payments err: $e\n$s');
      }
      return const [];
    }
  }

  static List<Map<String, dynamic>> _extractPaymentMaps(
    Map<String, dynamic> response,
  ) {
    final result = response['result'];
    final root = result is Map
        ? Map<String, dynamic>.from(result)
        : response;
    final data = root['data'];
    final candidates = <dynamic>[
      if (data is Map) ...[
        data['payments'],
        data['payment_list'],
        data['records'],
        data['items'],
      ],
      root['payments'],
      root['payment_list'],
      root['records'],
      root['data'],
    ];
    for (final c in candidates) {
      if (c is! List) continue;
      return c
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false);
    }
    return const [];
  }

  static bool _isChequePayment(Map<String, dynamic> raw) {
    final mode =
        '${raw['payment_mode'] ?? raw['journal_type'] ?? raw['payment_type'] ?? ''}'
            .trim()
            .toLowerCase();
    if (mode == 'cheque' || mode == 'check' || mode == 'chq') return true;
    final chequeNo = '${raw['cheque_no'] ?? raw['cheque_number'] ?? ''}'.trim();
    return chequeNo.isNotEmpty;
  }

  static bool _isInactivePayment(Map<String, dynamic> raw) {
    final state = '${raw['state'] ?? raw['status'] ?? ''}'.trim().toLowerCase();
    return state == 'cancelled' ||
        state == 'canceled' ||
        state == 'cancel' ||
        state == 'rejected' ||
        state == 'bounced';
  }

  /// Match website "Today Cheque Clearance" = deposit/clearance date is today.
  static bool _matchesTodayClearance(
    Map<String, dynamic> raw,
    String todayYmd,
  ) {
    for (final key in const [
      'deposit_date',
      'clearance_date',
      'cleared_date',
      'clear_date',
      'date_clearance',
    ]) {
      final ymd = _asYmd(raw[key]);
      if (ymd != null && ymd == todayYmd) return true;
    }
    return false;
  }

  static String? _asYmd(dynamic value) {
    if (value == null || value == false) return null;
    final parsed = CalendarDate.parse(value.toString());
    if (parsed != null) return CalendarDate.ymd(parsed);
    final s = value.toString().trim();
    if (RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s)) {
      return s.substring(0, 10);
    }
    return null;
  }

  static ChequeClearanceModel _chequeFromPayment(Map<String, dynamic> raw) {
    final payId = _asInt(raw['id'] ?? raw['payment_id'] ?? raw['partner_payment_id']);
    final payName = '${raw['name'] ?? raw['payment_name'] ?? ''}'.trim();
    final chequeNo =
        '${raw['cheque_no'] ?? raw['cheque_number'] ?? ''}'.trim();
    final amount = _asDouble(
          raw['received_amount'] ??
              raw['cheque_amount'] ??
              raw['amount'] ??
              raw['payment_amount'],
        ) ??
        0;
    final clearance = _asYmd(
          raw['deposit_date'] ??
              raw['clearance_date'] ??
              raw['cleared_date'],
        ) ??
        CalendarDate.ymd();

    return ChequeClearanceModel.fromJson({
      'id': payId,
      'serial_number': chequeNo.isNotEmpty
          ? chequeNo
          : (payName.isNotEmpty
              ? payName
              : ChequeClearanceModel.formatPartnerPaymentName(payId)),
      'name': payName,
      'date': raw['date'] ?? raw['create_date'],
      'cheque_no': chequeNo.isEmpty ? null : chequeNo,
      'cheque_number': chequeNo.isEmpty ? null : chequeNo,
      'cheque_date': raw['cheque_date'] ?? raw['date'],
      'clearance_date': clearance,
      'deposit_date': clearance,
      'list_cheque_amount': amount,
      'cheque_amount': amount,
      'total_amount': amount,
      'payment_amount': amount,
      'list_balance_amount': raw['old_balance'],
      'balance': raw['old_balance'],
      'old_balance': raw['old_balance'],
      'advance_amount': raw['advance_amt'] ?? raw['advance_amount'],
      'bank': raw['cheque_bank'] ?? raw['bank_name'] ?? raw['bank'],
      'bank_name': raw['cheque_bank'] ?? raw['bank_name'],
      'payment_bank': raw['cheque_bank'],
      'state': raw['state'] ?? raw['status'],
      'partner_payment_id': payId,
      'customer_payment': payName.isNotEmpty
          ? payName
          : ChequeClearanceModel.formatPartnerPaymentName(payId),
      'partner_id': raw['customer_id'] ?? raw['partner_id'],
      'partner_name': raw['customer_name'] ?? raw['partner_name'],
      'customer': raw['customer_name'],
      'payment_mode': 'Cheque',
      'lines': raw['lines'],
      'invoices': raw['invoices'],
    });
  }

  static int? _asInt(dynamic value) {
    if (value == null || value == false || value == true) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString());
  }

  static double? _asDouble(dynamic value) {
    if (value == null || value == false) return null;
    if (value is num) return value.toDouble();
    return double.tryParse(value.toString().replaceAll(',', '').trim());
  }

  static Future<void> prefetch(
    String sessionId, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && hasFreshCache) return;
    try {
      await fetch(sessionId: sessionId, forceRefresh: forceRefresh);
    } catch (e, s) {
      if (kDebugMode) debugPrint('Cheque clearance prefetch: $e\n$s');
    }
  }

  static void clearCache() {
    _cache = null;
    _cachedAt = null;
    _inFlight = null;
  }
}
