import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/customer_payment_model.dart';
import 'WebApi/web_api_impl.dart';
import 'api_request_helper.dart';
import 'endPoints.dart';
import 'invoice_list_pager.dart';

/// Shared cache for customer payments used by Cash Book YOU GOT rows.
/// Uses Laravel `api/flutter/get_customer_payment_list` only.
class CustomerPaymentListService {
  const CustomerPaymentListService._();

  static List<CustomerPaymentRecord>? _cache;
  static DateTime? _cachedAt;
  static Future<List<CustomerPaymentRecord>>? _inFlight;
  static const _cacheTtl = Duration(seconds: 4);
  /// Cancelled locally / on website — never resurrect via head merge.
  static final Set<int> _removedIds = <int>{};
  /// Exact ids from the last successful newest-page response (not re-sorted cache).
  static Set<int> _lastHeadIds = <int>{};
  static final List<void Function(int paymentId)> _removalListeners = [];

  static bool get hasFreshCache =>
      _cache != null &&
      _cachedAt != null &&
      DateTime.now().difference(_cachedAt!) < _cacheTtl;

  static List<CustomerPaymentRecord> get cached =>
      _cache ?? const <CustomerPaymentRecord>[];

  /// Cash Book VMs listen so a cancel updates open screens without pull-refresh.
  static void addRemovalListener(void Function(int paymentId) listener) {
    _removalListeners.add(listener);
  }

  static void removeRemovalListener(void Function(int paymentId) listener) {
    _removalListeners.remove(listener);
  }

  static Future<List<CustomerPaymentRecord>> fetch({
    required String sessionId,
    String? webSessionId,
    bool forceRefresh = false,
    bool headOnly = false,
  }) async {
    if (!forceRefresh && !headOnly && hasFreshCache) {
      return _dropRemoved(_cache!);
    }
    if (!forceRefresh &&
        !headOnly &&
        _cache != null &&
        _cache!.isNotEmpty) {
      return _dropRemoved(_cache!);
    }

    // Never share an in-flight full fetch with a head reconcile (or vice versa).
    final pending = _inFlight;
    if (!forceRefresh && headOnly && pending != null) {
      // Wait for current request, then run a fresh head so cancel is not missed.
      try {
        await pending;
      } catch (_) {}
    } else if (!forceRefresh && pending != null) {
      return pending;
    }

    final future = _fetchPreferred(
      flutterSessionId: sessionId,
      webSessionId: webSessionId,
      headOnly: headOnly && !forceRefresh,
    );
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    }
  }

  static Future<List<CustomerPaymentRecord>> _fetchPreferred({
    required String flutterSessionId,
    String? webSessionId,
    required bool headOnly,
  }) async {
    // Laravel / Flutter API only (no Odoo).
    try {
      final fromApi = headOnly
          ? await _refreshHead(flutterSessionId)
          : await _fetchAllFlutter(flutterSessionId);
      final cleaned = _dropRemoved(fromApi);
      _cache = cleaned;
      _cachedAt = DateTime.now();
      return cleaned;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('CustomerPaymentListService flutter api: $e');
      }
    }

    return _dropRemoved(_cache ?? const []);
  }

  /// Newest API page is source of truth for that window.
  /// Ids that were on the previous head page but missing now = cancelled.
  static List<CustomerPaymentRecord> _reconcileWithHead(
    List<CustomerPaymentRecord> head,
    List<CustomerPaymentRecord>? previous,
  ) {
    final headById = <int, CustomerPaymentRecord>{};
    final withoutId = <CustomerPaymentRecord>[];
    for (final payment in head) {
      final id = payment.id;
      if (id != null && _removedIds.contains(id)) continue;
      if (id == null) {
        withoutId.add(payment);
      } else {
        headById[id] = payment;
      }
    }

    final newHeadIds = headById.keys.toSet();
    // First live poll after a cold/full cache: seed from previous newest page
    // so cancels already gone from the API drop immediately (not only next poll).
    if (_lastHeadIds.isEmpty && previous != null && previous.isNotEmpty) {
      final sorted = [...previous]..sort(_compareNewestFirst);
      final seedCount = head.length.clamp(1, InvoiceListPager.pageSize);
      _lastHeadIds = {
        for (final p in sorted.take(seedCount))
          if (p.id != null) p.id!,
      };
    }
    // Drop anything that was on the last real head page and is gone now.
    for (final id in _lastHeadIds) {
      if (!newHeadIds.contains(id)) {
        _removedIds.add(id);
      }
    }
    _lastHeadIds = Set<int>.from(newHeadIds);

    if (previous == null || previous.isEmpty) {
      final copy = [...headById.values, ...withoutId];
      copy.sort(_compareNewestFirst);
      return copy;
    }

    final byId = Map<int, CustomerPaymentRecord>.from(headById);
    for (final payment in previous) {
      final id = payment.id;
      if (id == null) {
        withoutId.add(payment);
        continue;
      }
      if (_removedIds.contains(id)) continue;
      if (byId.containsKey(id)) continue;
      // Still keep older pages not covered by this head response.
      byId[id] = payment;
    }

    final merged = [...byId.values, ...withoutId];
    merged.sort(_compareNewestFirst);
    return merged;
  }

  static Future<List<CustomerPaymentRecord>> _fetchAllFlutter(
    String sessionId,
  ) async {
    final byId = <int, CustomerPaymentRecord>{};
    final withoutId = <CustomerPaymentRecord>[];
    var offset = 0;
    Set<int>? firstPageIds;

    for (var page = 0; page < InvoiceListPager.maxPages; page++) {
      final batch = await _fetchPage(
        sessionId: sessionId,
        limit: InvoiceListPager.pageSize,
        offset: offset,
      );
      if (batch.isEmpty) break;

      if (page == 0) {
        firstPageIds = {
          for (final p in batch)
            if (p.id != null) p.id!,
        };
      }

      var added = 0;
      for (final payment in batch) {
        final id = payment.id;
        if (id != null && _removedIds.contains(id)) continue;
        if (id == null) {
          withoutId.add(payment);
          added++;
          continue;
        }
        if (byId.containsKey(id)) continue;
        byId[id] = payment;
        added++;
      }
      if (kDebugMode) {
        debugPrint(
          'get_customer_payment_list page=$page offset=$offset '
          'got=${batch.length} added=$added total=${byId.length + withoutId.length}',
        );
      }
      if (added == 0) break;
      if (batch.length < InvoiceListPager.pageSize) break;
      offset += InvoiceListPager.pageSize;
    }

    if (firstPageIds != null) {
      _lastHeadIds = firstPageIds;
    }

    final merged = [...byId.values, ...withoutId];
    merged.sort(_compareNewestFirst);
    return merged;
  }

  static Future<List<CustomerPaymentRecord>> _refreshHead(
    String sessionId,
  ) async {
    try {
      final page = await _fetchPage(
        sessionId: sessionId,
        limit: InvoiceListPager.pageSize,
        offset: 0,
      );
      if (page.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'get_customer_payment_list head empty — keeping cache '
            '(${_cache?.length ?? 0})',
          );
        }
        return _dropRemoved(_cache ?? const []);
      }
      final before = _cache?.length ?? 0;
      final merged = _reconcileWithHead(page, _cache);
      if (kDebugMode && merged.length != before) {
        debugPrint(
          'get_customer_payment_list head reconcile: '
          '$before → ${merged.length} (removed=${_removedIds.length})',
        );
      }
      return merged;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('get_customer_payment_list head refresh: $e');
      }
      return _dropRemoved(_cache ?? const []);
    }
  }

  static Future<List<CustomerPaymentRecord>> _fetchPage({
    required String sessionId,
    required int limit,
    required int offset,
  }) async {
    final params = <String, dynamic>{
      'state': 'all',
      'limit': limit,
      'offset': offset,
      'skip': offset,
      'page': (offset ~/ limit) + 1,
    };
    final response = await WebApiImpl().fetchInvoiceList(
      endpointPath: EndPoint.customerPaymentList.path,
      userDetails: ApiRequestHelper.jsonRpcCall(params),
      sessionId: sessionId,
      logResponseBody: kDebugMode,
    );
    if (response.statusCode != 200) {
      if (kDebugMode) {
        debugPrint(
          'get_customer_payment_list HTTP ${response.statusCode}',
        );
      }
      return const [];
    }
    // HTML 404 pages sometimes still return 200 with non-json.
    final body = response.body.trim();
    if (!body.startsWith('{')) return const [];
    final decoded = json.decode(body);
    if (decoded is! Map) return const [];
    final map = Map<String, dynamic>.from(decoded);
    final result = map['result'];
    final statusSource =
        result is Map ? Map<String, dynamic>.from(result) : map;
    final status = '${statusSource['status'] ?? ''}'.trim().toLowerCase();
    if (status == 'error' || status == 'fail' || status == 'failed') {
      if (kDebugMode) {
        debugPrint(
          'get_customer_payment_list error: ${statusSource['message']}',
        );
      }
      return const [];
    }
    return CustomerPaymentRecord.parseList(map)
        .where(_isActivePayment)
        .toList(growable: false);
  }

  static bool _isActivePayment(CustomerPaymentRecord payment) {
    // Cancelled website payments must not appear in Cash Book.
    final name = payment.name.toUpperCase();
    if (name.contains('CANCEL')) return false;
    return payment.amount > 0.0001 || payment.invoices.isNotEmpty;
  }

  static int _compareNewestFirst(
    CustomerPaymentRecord a,
    CustomerPaymentRecord b,
  ) {
    final da = a.dateTime ?? DateTime(1970);
    final db = b.dateTime ?? DateTime(1970);
    final byDate = db.compareTo(da);
    if (byDate != 0) return byDate;
    return (b.id ?? 0).compareTo(a.id ?? 0);
  }

  /// Drop cache so cancelled payments disappear on next force refresh.
  static void clearCache() {
    _cache = null;
    _cachedAt = null;
    // Keep _removedIds + _lastHeadIds so live sync cannot resurrect cancels.
  }

  /// Instantly drop a cancelled payment so live sync cannot bring it back.
  static void removeFromCache(int paymentId) {
    if (paymentId <= 0) return;
    _removedIds.add(paymentId);
    _lastHeadIds.remove(paymentId);
    final current = _cache;
    if (current != null && current.isNotEmpty) {
      final next =
          current.where((p) => p.id != paymentId).toList(growable: false);
      if (next.length != current.length) {
        _cache = next;
        _cachedAt = DateTime.now();
      }
    }
    for (final listener in List<void Function(int)>.from(_removalListeners)) {
      try {
        listener(paymentId);
      } catch (e) {
        if (kDebugMode) {
          debugPrint('CustomerPaymentListService removal listener: $e');
        }
      }
    }
  }

  static List<CustomerPaymentRecord> _dropRemoved(
    List<CustomerPaymentRecord> rows,
  ) {
    if (_removedIds.isEmpty || rows.isEmpty) return rows;
    return rows
        .where((p) {
          final id = p.id;
          return id == null || !_removedIds.contains(id);
        })
        .toList(growable: false);
  }
}
