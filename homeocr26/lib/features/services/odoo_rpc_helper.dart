import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/cheque_clearance_model.dart';
import '../../models/invoice_summary_model.dart';
import '../../models/stock_item_model.dart';
import 'appConfig.dart';
import 'auth_session_store.dart';
import 'flutter_customer_invoice_web_api.dart';
import 'invoice_calc_helper.dart';
import 'invoice_helper.dart';
import 'session_helper.dart';
import 'stock_date_parser.dart';

class InvoiceDraftResult {
  const InvoiceDraftResult({
    required this.invoiceId,
    required this.invoiceNumber,
  });

  final int invoiceId;
  final String invoiceNumber;
}

/// Result of rewriting tax on invoice lines after a tax-slab error.
class InvoiceLineTaxFixResult {
  const InvoiceLineTaxFixResult({
    this.fixed = false,
    this.stockEntryIds = const [],
  });

  final bool fixed;
  final List<int> stockEntryIds;
}

/// Customer credit limit from `pharmacy.customer` (API / Odoo).
class CustomerCreditLimitInfo {
  const CustomerCreditLimitInfo({
    required this.creditLimit,
    required this.outstanding,
    required this.availableCredit,
    this.customerId,
    this.customerName,
  });

  final int? customerId;
  final String? customerName;
  final double creditLimit;
  final double outstanding;
  final double availableCredit;

  bool get hasLimit => creditLimit > 0.0001;

  /// True when outstanding + [billAmount] would go past the credit limit.
  bool wouldExceed(double billAmount) {
    if (!hasLimit) return false;
    final bill = billAmount < 0 ? 0.0 : billAmount;
    return (outstanding + bill) > creditLimit + 0.009;
  }

  /// Same style of warning the website / API uses for over-limit credit.
  String warningMessage(double billAmount) {
    String money(double v) {
      final n = v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);
      return 'Rs $n';
    }

    final bill = billAmount < 0 ? 0.0 : billAmount;
    final remaining = (creditLimit - outstanding);
    return 'Credit limit is exceeded.\n\n'
        'Credit Limit: ${money(creditLimit)}\n'
        'Used: ${money(outstanding)}\n'
        'Remaining: ${money(remaining < 0 ? 0 : remaining)}\n'
        'This bill: ${money(bill)}\n\n'
        'Increase the credit limit on the website, or lower this bill amount, then try again.';
  }
}

/// One Group Discount row under a Price Category (Company/Group/Potency/Pack → %).
class PriceCategoryGroupDiscountRule {
  const PriceCategoryGroupDiscountRule({
    this.company,
    this.group,
    this.potency,
    this.packing,
    required this.discountPercent,
  });

  final String? company;
  final String? group;
  final String? potency;
  final String? packing;
  final double discountPercent;
}

/// Customer's Price Category (A/B/…) plus its Group Discount matrix.
class CustomerPriceCategoryInfo {
  const CustomerPriceCategoryInfo({
    required this.categoryId,
    required this.categoryName,
    this.discountType = 'percentage',
    this.headerPercentage,
    this.groupRules = const [],
  });

  final int categoryId;
  final String categoryName;
  final String discountType;
  final double? headerPercentage;
  final List<PriceCategoryGroupDiscountRule> groupRules;

  bool get hasGroupRules => groupRules.isNotEmpty;
}

class OdooWebAuth {
  const OdooWebAuth({
    required this.sessionId,
    this.name,
    this.uid,
  });

  final String sessionId;
  final String? name;
  final int? uid;
}

class _PartnerPaymentLineRef {
  const _PartnerPaymentLineRef({
    required this.moveId,
    this.payAmount,
    this.balance,
    this.total,
    this.invoiceLabel,
    this.selected = false,
  });

  final int moveId;
  final double? payAmount;
  final double? balance;
  final double? total;
  final String? invoiceLabel;
  final bool selected;
}

/// Lightweight Odoo JSON-RPC helpers used when Flutter pharmacy APIs
/// (e.g. add_to_invoice generate) reject empty drafts.
class OdooRpcHelper {
  static String? _cachedWebSessionId;
  static String? _cachedWebLoginKey;
  static DateTime? _cachedWebSessionAt;
  static const _webSessionTtl = Duration(minutes: 15);

  /// Stock create/edit still needs Odoo `entry.stock` write while global RPC
  /// stays off for other app features. Nested calls share this gate.
  static int _stockRpcBypassDepth = 0;

  static bool get _rpcAllowed =>
      AppConfig.odooRpcEnabled || _stockRpcBypassDepth > 0;

  /// Run [action] with Odoo web RPC allowed (stock create / edit / masters).
  static Future<T> withStockRpc<T>(Future<T> Function() action) async {
    _stockRpcBypassDepth++;
    try {
      return await action();
    } finally {
      _stockRpcBypassDepth--;
    }
  }

  /// Flutter `/api/flutter/login` session is not always a valid Odoo
  /// `/web` session. Authenticate the same way as Customer WebView.
  static Future<String?> cachedWebSessionId({
    required String db,
    required String login,
    required String password,
  }) async {
    // App features are Laravel + Flutter-local only — except stock RPC bypass.
    if (!_rpcAllowed) return null;

    final key = '$db|$login';
    final now = DateTime.now();
    if (_cachedWebSessionId != null &&
        _cachedWebLoginKey == key &&
        _cachedWebSessionAt != null &&
        now.difference(_cachedWebSessionAt!) < _webSessionTtl) {
      return _cachedWebSessionId;
    }

    final sid = await webSessionId(db: db, login: login, password: password);
    if (sid != null) {
      _cachedWebSessionId = sid;
      _cachedWebLoginKey = key;
      _cachedWebSessionAt = now;
    }
    return sid;
  }

  static void clearWebSessionCache() {
    _cachedWebSessionId = null;
    _cachedWebLoginKey = null;
    _cachedWebSessionAt = null;
    _fieldsCache.clear();
    _fieldsMetaCache.clear();
    _cachedPartnerPaymentLinePayField = null;
    _missingModels.clear();
    _potencyDefaultsCache.clear();
    _cachedPotencyRows = null;
    _cachedPotencyModel = null;
    _customerPriceCategoryField = null;
    _cusDiscountLinesField = null;
    _cusDiscountLineModel = null;
    _cusDiscountLineFieldMap = null;
    _cusDiscountLineFieldMaps.clear();
  }

  /// Drop web session and field cache so line field lists stay fresh.
  static void invalidateWebSession() {
    _cachedWebSessionId = null;
    _cachedWebLoginKey = null;
    _cachedWebSessionAt = null;
    _fieldsCache.clear();
    _fieldsMetaCache.clear();
    _cachedPartnerPaymentLinePayField = null;
    _potencyDefaultsCache.clear();
  }

  /// Flutter `/api/flutter/login` session is not always a valid Odoo
  /// `/web` session. Authenticate the same way as Customer WebView.
  static Future<String?> webSessionId({
    required String db,
    required String login,
    required String password,
  }) async {
    if (!_rpcAllowed) return null;
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
      try {
        final auth = await webAuthenticate(
          db: db,
          login: login,
          password: password,
        );
        if (auth != null && auth.sessionId.isNotEmpty) return auth.sessionId;
      } catch (e) {
        lastError = e;
        if (kDebugMode) {
          debugPrint('webSessionId attempt $attempt failed: $e');
        }
      }
    }
    if (kDebugMode && lastError != null) {
      debugPrint('webSessionId failed: $lastError');
    }
    return null;
  }

  /// Same authenticate call the website uses (`/web/session/authenticate`).
  static Future<OdooWebAuth?> webAuthenticate({
    required String db,
    required String login,
    required String password,
  }) async {
    if (!_rpcAllowed) return null;
    final uri = Uri.parse('${AppConfig.odooBaseUrl}web/session/authenticate');
    final response = await http
        .post(
          uri,
          headers: SessionHelper.jsonHeaders(),
          body: jsonEncode({
            'jsonrpc': '2.0',
            'method': 'call',
            'id': 1,
            'params': {
              'db': db,
              'login': login,
              'password': password,
            },
          }),
        )
        .timeout(const Duration(seconds: 30));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Authenticate HTTP ${response.statusCode}');
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map) return null;
    if (decoded['error'] != null) {
      final err = decoded['error'];
      final msg = err is Map
          ? (err['data'] is Map
              ? (err['data']['message'] ?? err['message'])
              : err['message'])
          : err;
      throw Exception(msg ?? 'Authentication error');
    }
    final result = decoded['result'];
    if (result is! Map || result['uid'] == null || result['uid'] == false) {
      return null;
    }

    String? sid;
    final setCookie = response.headers['set-cookie'];
    if (setCookie != null) {
      final m = RegExp(r'session_id=([^;]+)').firstMatch(setCookie);
      if (m != null && m.group(1)!.isNotEmpty) sid = m.group(1);
    }
    sid ??= result['session_id']?.toString();
    if (sid == null || sid.isEmpty) return null;

    final uidRaw = result['uid'];
    final uid = uidRaw is int ? uidRaw : int.tryParse('$uidRaw');
    final name = result['name']?.toString() ??
        result['username']?.toString() ??
        login;
    return OdooWebAuth(sessionId: sid, name: name, uid: uid);
  }

  static Future<dynamic> callKw({
    required String sessionId,
    required String model,
    required String method,
    List<dynamic> args = const [],
    Map<String, dynamic> kwargs = const {},
  }) async {
    if (!_rpcAllowed) return null;
    final uri = Uri.parse('${AppConfig.odooBaseUrl}web/dataset/call_kw');
    final body = {
      'jsonrpc': '2.0',
      'method': 'call',
      'params': {
        'model': model,
        'method': method,
        'args': args,
        'kwargs': kwargs,
      },
      'id': 1,
    };
    final response = await http
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            'Cookie': SessionHelper.cookie(sessionId),
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 45));

    if (kDebugMode) {
      final preview = response.body.length > 500
          ? '${response.body.substring(0, 500)}…'
          : response.body;
      debugPrint('odoo call_kw $model.$method → $preview');
    }

    if (response.statusCode != 200) {
      throw Exception('Odoo HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) throw Exception('Unexpected Odoo response');
    if (decoded['error'] != null) {
      final err = decoded['error'];
      final msg = err is Map
          ? (err['data'] is Map
              ? (err['data']['message'] ?? err['message'])
              : err['message'])
          : err;
      final text = msg?.toString() ?? 'Odoo error';
      if (text.toLowerCase().contains('session expired')) {
        invalidateWebSession();
        throw Exception('Session expired');
      }
      throw Exception(text);
    }
    return decoded['result'];
  }

  /// Create an empty customer invoice draft and return its display number.
  /// Returns `id:123` when created but name is still `/`.
  /// Create empty customer invoice and return id + pharmacy bill number.
  /// Draft `name` is often `/`; bill no. lives in `display_name` (e.g. `0620/2026-27 - date`).
  static Future<InvoiceDraftResult?> createEmptyCustomerInvoiceDraft(
    String sessionId,
  ) async {
    try {
      final created = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'create',
        args: [
          {
            'move_type': 'out_invoice',
          },
        ],
        kwargs: {
          'context': {
            'default_move_type': 'out_invoice',
          },
        },
      );
      final id = created is int
          ? created
          : int.tryParse(created?.toString() ?? '');
      if (id == null) return null;

      // Clear Odoo default partner (Administrator) so website/app show blank.
      // Force local calendar invoice date (avoids UTC server "yesterday").
      try {
        final available = await _modelFields(sessionId, 'account.move');
        final clearVals = <String, dynamic>{'partner_id': false};
        final todayIso = _ymd(DateTime.now());
        if (available.contains('invoice_date')) {
          clearVals['invoice_date'] = todayIso;
        }
        if (available.contains('date')) clearVals['date'] = todayIso;
        await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'write',
          args: [
            [id],
            clearVals,
          ],
        );
      } catch (_) {}

      final available = await _modelFields(sessionId, 'account.move');
      const wanted = [
        'name',
        'display_name',
        'payment_reference',
        'ref',
        'invoice_number',
        'invoice_no',
        'pharmacy_invoice_number',
        'bill_number',
        'bill_no',
      ];
      final readFields = available.isEmpty
          ? const ['name', 'display_name']
          : wanted.where(available.contains).toList(growable: false);
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'read',
        args: [
          [id],
          readFields,
        ],
      );
      String? number;
      if (rows is List && rows.isNotEmpty && rows.first is Map) {
        final row = _normalizeOdooMap(
          Map<String, dynamic>.from(rows.first as Map),
        );
        number = _pharmacyInvoiceNumber(row);
      }
      if (number != null &&
          (number == '/' || number.toLowerCase().startsWith('draft-'))) {
        number = null;
      }
      number ??= 'DRAFT-$id';
      return InvoiceDraftResult(invoiceId: id, invoiceNumber: number);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('createEmptyCustomerInvoiceDraft failed: $e');
      }
      return null;
    }
  }

  /// Legacy wrapper — prefer [createEmptyCustomerInvoiceDraft].
  static Future<String?> createEmptyCustomerInvoice(String sessionId) async {
    final draft = await createEmptyCustomerInvoiceDraft(sessionId);
    if (draft == null) return null;
    return draft.invoiceNumber;
  }

  /// Next customer bill number from the backend sequence / latest invoice.
  /// Follows whatever format the website currently uses (`R0043`, `0502/2026-27`).
  static Future<String?> peekNextCustomerInvoiceNumber(String sessionId) async {
    try {
      final available = await _modelFields(sessionId, 'account.move');
      const wanted = [
        'id',
        'name',
        'display_name',
        'invoice_number',
        'invoice_no',
        'pharmacy_invoice_number',
        'bill_number',
        'bill_no',
        'journal_id',
        'sequence_prefix',
        'sequence_number',
      ];
      final fields = available.isEmpty
          ? const ['id', 'name', 'display_name']
          : wanted.where(available.contains).toList(growable: false);

      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'search_read',
        args: [
          [
            ['move_type', '=', 'out_invoice'],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': 20,
          'order': 'id desc',
        },
      );
      if (rows is! List) return null;

      int? journalId;
      String? lastNumber;
      String? sequencePrefix;
      int? sequenceNumber;
      for (final raw in rows) {
        if (raw is! Map) continue;
        final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
        journalId ??= _m2oId(map['journal_id']);
        final number = _pharmacyInvoiceNumber(map);
        if (number == null || InvoiceHelper.isPlaceholderNumber(number)) {
          continue;
        }
        lastNumber = number;
        journalId = _m2oId(map['journal_id']) ?? journalId;
        sequencePrefix = map['sequence_prefix']?.toString();
        final seqRaw = map['sequence_number'];
        sequenceNumber = seqRaw is int
            ? seqRaw
            : int.tryParse('$seqRaw');
        break;
      }

      final fromCustomSeq = await _nextFromPharmacyJournalSequence(
        sessionId,
        journalId,
      );
      if (fromCustomSeq != null && fromCustomSeq.isNotEmpty) {
        if (kDebugMode) {
          debugPrint('peekNextCustomerInvoiceNumber seq=$fromCustomSeq');
        }
        return fromCustomSeq;
      }

      if (lastNumber != null &&
          sequencePrefix != null &&
          sequencePrefix.isNotEmpty &&
          !sequencePrefix.contains('%') &&
          !sequencePrefix.startsWith('INV/') &&
          lastNumber.startsWith(sequencePrefix) &&
          sequenceNumber != null &&
          sequenceNumber > 0) {
        final trailing = RegExp(r'(\d+)$').firstMatch(lastNumber);
        final pad = trailing?.group(1)?.length ?? 0;
        if (pad > 0) {
          final fromMoveSeq =
              '$sequencePrefix${(sequenceNumber + 1).toString().padLeft(pad, '0')}';
          if (kDebugMode) {
            debugPrint(
              'peekNextCustomerInvoiceNumber moveSeq=$fromMoveSeq '
              'last=$lastNumber',
            );
          }
          return fromMoveSeq;
        }
      }

      if (lastNumber == null) return null;
      final next = InvoiceHelper.nextAfter(lastNumber);
      if (kDebugMode) {
        debugPrint('peekNextCustomerInvoiceNumber last=$lastNumber next=$next');
      }
      return next;
    } catch (e) {
      if (kDebugMode) debugPrint('peekNextCustomerInvoiceNumber: $e');
      return null;
    }
  }

  /// Custom pharmacy sequence on the sales journal (not Odoo INV/ sequence).
  static Future<String?> _nextFromPharmacyJournalSequence(
    String sessionId,
    int? journalId,
  ) async {
    if (journalId == null || journalId <= 0) return null;
    try {
      final meta = await _fieldsMeta(sessionId, 'account.journal');
      final seqFields = <String>[];
      for (final entry in meta.entries) {
        final key = entry.key;
        final info = entry.value;
        final type = info['type']?.toString();
        final relation = info['relation']?.toString();
        if (type != 'many2one' || relation != 'ir.sequence') continue;
        final lower = key.toLowerCase();
        if (lower == 'sequence_id' ||
            lower.contains('refund') ||
            lower.contains('payment') ||
            lower.contains('secure')) {
          continue;
        }
        seqFields.add(key);
      }
      if (seqFields.isEmpty) return null;

      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.journal',
        method: 'read',
        args: [
          [journalId],
          seqFields,
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;
      final journal = _normalizeOdooMap(
        Map<String, dynamic>.from(rows.first as Map),
      );

      for (final field in seqFields) {
        final seqId = _m2oId(journal[field]);
        if (seqId == null || seqId <= 0) continue;
        final formatted = await _formatSequenceNext(sessionId, seqId);
        if (formatted != null &&
            formatted.isNotEmpty &&
            !formatted.startsWith('INV/')) {
          return formatted;
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('_nextFromPharmacyJournalSequence: $e');
    }
    return null;
  }

  static Future<String?> _formatSequenceNext(
    String sessionId,
    int sequenceId,
  ) async {
    try {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'ir.sequence',
        method: 'read',
        args: [
          [sequenceId],
          [
            'prefix',
            'suffix',
            'padding',
            'number_next_actual',
            'number_next',
          ],
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;
      final row = _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
      final prefix = (row['prefix'] ?? '').toString();
      final suffix = (row['suffix'] ?? '').toString();
      if (prefix.contains('%') || suffix.contains('%')) return null;
      final padRaw = row['padding'];
      final padding = padRaw is int ? padRaw : int.tryParse('$padRaw') ?? 0;
      final nextRaw = row['number_next_actual'] ?? row['number_next'];
      final next = nextRaw is int ? nextRaw : int.tryParse('$nextRaw');
      if (next == null || next <= 0) return null;
      final body = padding > 0 ? next.toString().padLeft(padding, '0') : '$next';
      return '$prefix$body$suffix';
    } catch (e) {
      if (kDebugMode) debugPrint('_formatSequenceNext: $e');
      return null;
    }
  }

  /// Draft pharmacy bills often have `name='/'` and are missing from the
  /// Flutter `get_customer_invoice_list?state=draft` API — load them via Odoo.
  static Future<List<InvoiceSummaryModel>> listDraftCustomerInvoices(
    String sessionId, {
    int limit = 100,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'account.move');
      final wanted = <String>[
        'id',
        'name',
        'display_name',
        'invoice_date',
        'date',
        'state',
        'payment_state',
        'amount_untaxed',
        'amount_tax',
        'amount_total',
        'amount_residual',
        'invoice_partner_display_name',
        'partner_id',
        'pharmacy_customer_id',
        'create_uid',
        'invoice_number',
        'invoice_no',
        'pharmacy_invoice_number',
        'bill_number',
        'bill_no',
      ];
      // Unknown fields make Odoo search_read fail entirely.
      final fields = available.isEmpty
          ? <String>['id', 'name', 'display_name', 'state', 'amount_total']
          : wanted.where(available.contains).toList(growable: false);
      if (!fields.contains('id')) fields.insert(0, 'id');

      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'search_read',
        args: [
          [
            ['move_type', '=', 'out_invoice'],
            ['state', '=', 'draft'],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': limit,
          'order': 'id desc',
        },
      );
      if (rows is! List) return const [];

      final list = <InvoiceSummaryModel>[];
      for (final raw in rows) {
        if (raw is! Map) continue;
        final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
        final billNo = _pharmacyInvoiceNumber(map) ??
            (map['id'] != null ? 'DRAFT-${map['id']}' : null);
        if (billNo == null || billNo.isEmpty) continue;
        map['invoice_number'] = billNo;
        map['status'] = 'draft';
        map['state'] = 'draft';
        map['move_state'] = 'draft';
        list.add(
          InvoiceSummaryModel.fromJson(Map<String, dynamic>.from(map)),
        );
      }
      if (kDebugMode) {
        debugPrint('listDraftCustomerInvoices → ${list.length} drafts');
      }
      return list;
    } catch (e) {
      if (kDebugMode) debugPrint('listDraftCustomerInvoices failed: $e');
      return const [];
    }
  }

  /// Resolve an [entry.stock] row for invoice line create / QR lookup.
  static Future<Map<String, dynamic>?> findEntryStockRow(
    String sessionId, {
    int? stockDisplayId,
    int? entryStockId,
    String? medicine,
    String? batch,
    String? potency,
  }) async {
    try {
      if (entryStockId != null && entryStockId > 0) {
        final direct = await readEntryStockRowById(
          sessionId,
          entryStockId,
          medicine: medicine,
          batch: batch,
          potency: potency,
        );
        if (direct != null) return direct;
      }

      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return null;

      final fields = <String>['id'];
      for (final f in const [
        'uid',
        'barcode',
        'product_barcode',
        'qr_data',
        'qr_code',
        'default_code',
        'stock_display_id',
        'display_id',
        'medicine_id',
        'batch',
        'batch_no',
        'potency_id',
        'packing_id',
        'pharmacy_company_id',
        'pharmacy_group_id',
        'item_qty',
        'stock',
        'mrp',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      final domains = <List<dynamic>>[];
      if (stockDisplayId != null) {
        if (available.contains('stock_display_id')) {
          domains.add([
            ['stock_display_id', '=', stockDisplayId],
          ]);
        }
        if (available.contains('display_id')) {
          domains.add([
            ['display_id', '=', stockDisplayId],
          ]);
        }
      }

      final med = (medicine ?? '').trim();
      if (med.isNotEmpty && available.contains('medicine_id')) {
        final domain = <List<dynamic>>[
          ['medicine_id.name', 'ilike', med],
        ];
        final bat = (batch ?? '').trim();
        if (bat.isNotEmpty) {
          if (available.contains('batch_no')) {
            domain.add(['batch_no', '=', bat]);
          } else if (available.contains('batch')) {
            domain.add(['batch', '=', bat]);
          }
        }
        final pot = (potency ?? '').trim();
        if (pot.isNotEmpty && available.contains('potency_id')) {
          domain.add(['potency_id.name', '=', pot]);
        }
        domains.add(domain);
      }

      Map<String, dynamic>? best;
      var bestScore = -1;

      for (final domain in domains) {
        final rows = await callKw(
          sessionId: sessionId,
          model: 'entry.stock',
          method: 'search_read',
          args: [domain],
          kwargs: {
            'fields': fields,
            'limit': 20,
            'order': 'id desc',
          },
        );
        if (rows is! List || rows.isEmpty) continue;
        for (final raw in rows) {
          if (raw is! Map) continue;
          final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
          final score = _scoreEntryStockRow(
            map,
            stockDisplayId: stockDisplayId,
            medicine: medicine,
            batch: batch,
            potency: potency,
          );
          if (score > bestScore) {
            bestScore = score;
            best = map;
          }
        }
      }

      if (best != null && bestScore >= 20) return best;
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('findEntryStockRow failed: $e');
      return null;
    }
  }

  /// Read a single [entry.stock] row by Odoo id (exact match).
  static Future<Map<String, dynamic>?> readEntryStockRowById(
    String sessionId,
    int entryStockId, {
    String? medicine,
    String? batch,
    String? potency,
  }) async {
    if (entryStockId <= 0) return null;
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return null;

      final fields = <String>['id'];
      for (final f in const [
        'uid',
        'barcode',
        'product_barcode',
        'qr_data',
        'qr_code',
        'default_code',
        'stock_display_id',
        'display_id',
        'medicine_id',
        'batch',
        'batch_no',
        'potency_id',
        'packing_id',
        'pharmacy_company_id',
        'pharmacy_group_id',
        'item_qty',
        'stock',
        'mrp',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'search_read',
        args: [
          [
            ['id', '=', entryStockId],
          ],
        ],
        kwargs: {'fields': fields, 'limit': 1},
      );
      if (rows is! List || rows.isEmpty) return null;
      final raw = rows.first;
      if (raw is! Map) return null;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
      final score = _scoreEntryStockRow(
        map,
        medicine: medicine,
        batch: batch,
        potency: potency,
      );
      if (score < 0) return null;
      return map;
    } catch (e) {
      if (kDebugMode) debugPrint('readEntryStockRowById failed: $e');
      return null;
    }
  }

  static int _scoreEntryStockRow(
    Map<String, dynamic> row, {
    int? stockDisplayId,
    String? medicine,
    String? batch,
    String? potency,
  }) {
    var score = 0;

    if (stockDisplayId != null && stockDisplayId > 0) {
      final display = row['stock_display_id'] ?? row['display_id'];
      final displayId = display is int
          ? display
          : int.tryParse(display?.toString() ?? '');
      if (displayId == stockDisplayId) {
        score += 50;
      } else {
        return -1;
      }
    }

    final med = (medicine ?? '').trim().toLowerCase();
    if (med.isNotEmpty) {
      final rowMed = (
        row['medicine_id_name'] ??
            (row['medicine_id'] is List && (row['medicine_id'] as List).length >= 2
                ? (row['medicine_id'] as List)[1]
                : null) ??
            ''
      ).toString().trim().toLowerCase();
      if (rowMed.isEmpty) {
        score += 5;
      } else if (rowMed == med) {
        score += 40;
      } else if (rowMed.contains(med) || med.contains(rowMed)) {
        score += 20;
      } else {
        return -1;
      }
    }

    final bat = (batch ?? '').trim().toLowerCase();
    if (bat.isNotEmpty) {
      final rowBatch = (row['batch'] ?? row['batch_no'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      if (rowBatch.isEmpty) {
        score += 2;
      } else if (rowBatch == bat) {
        score += 15;
      } else {
        return -1;
      }
    }

    final pot = (potency ?? '').trim().toLowerCase();
    if (pot.isNotEmpty) {
      final rowPot = (
        row['potency_id_name'] ??
            (row['potency_id'] is List && (row['potency_id'] as List).length >= 2
                ? (row['potency_id'] as List)[1]
                : null) ??
            ''
      ).toString().trim().toLowerCase();
      if (rowPot.isEmpty) {
        score += 2;
      } else if (rowPot == pot) {
        score += 15;
      } else {
        return -1;
      }
    }

    return score;
  }

  /// Resolve add_to_invoice qr_data token from pharmacy stock display id / product.
  static Future<String?> findEntryStockQrToken(
    String sessionId, {
    int? stockDisplayId,
    int? entryStockId,
    String? medicine,
    String? batch,
    String? potency,
  }) async {
    final map = await findEntryStockRow(
      sessionId,
      stockDisplayId: stockDisplayId,
      entryStockId: entryStockId,
      medicine: medicine,
      batch: batch,
      potency: potency,
    );
    if (map == null) return null;
    for (final key in const [
      'product_barcode',
      'barcode',
      'qr_data',
      'qr_code',
      'uid',
      'default_code',
    ]) {
      final v = map[key]?.toString().trim();
      if (v != null && v.isNotEmpty && v != 'false') return v;
    }
    return null;
  }

  /// Reverse lookup for add_to_invoice / get_qr_details enrichment.
  static Future<Map<String, dynamic>?> findEntryStockRowByQrToken(
    String sessionId,
    String token,
  ) async {
    final trimmed = token.trim();
    if (trimmed.isEmpty) return null;
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return null;

      final fields = <String>['id'];
      for (final f in const [
        'uid',
        'barcode',
        'product_barcode',
        'qr_data',
        'qr_code',
        'default_code',
        'stock_display_id',
        'display_id',
        'medicine_id',
        'batch',
        'batch_no',
        'potency_id',
        'packing_id',
        'pharmacy_company_id',
        'pharmacy_group_id',
        'rack_id',
        'item_qty',
        'stock',
        'mrp',
        'gst',
        'hsn',
        'exp_date',
        'exp',
        'mfd_date',
        'mfd',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      for (final field in const [
        'uid',
        'barcode',
        'product_barcode',
        'qr_data',
        'qr_code',
        'default_code',
      ]) {
        if (!available.contains(field)) continue;
        final rows = await callKw(
          sessionId: sessionId,
          model: 'entry.stock',
          method: 'search_read',
          args: [
            [
              [field, '=', trimmed],
            ],
          ],
          kwargs: {'fields': fields, 'limit': 1, 'order': 'id desc'},
        );
        if (rows is! List || rows.isEmpty) continue;
        final raw = rows.first;
        if (raw is! Map) continue;
        return _normalizeOdooMap(Map<String, dynamic>.from(raw));
      }
    } catch (e) {
      if (kDebugMode) debugPrint('findEntryStockRowByQrToken failed: $e');
    }
    return null;
  }

  static int? _m2oId(dynamic value) {
    if (value == null || value == false) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is List && value.isNotEmpty) {
      final first = value.first;
      if (first is int) return first;
      if (first is num) return first.toInt();
    }
    return int.tryParse('$value');
  }

  /// Add a pharmacy invoice line **without** linking `stock_entry_id` or
  /// adjusting sellable stock (free-text / non-stock bill lines).
  static Future<bool> addManualLineToCustomerInvoice(
    String sessionId, {
    required int invoiceId,
    required String productName,
    required double quantity,
    String? potency,
    String? company,
    String? pack,
    String? group,
    String? batch,
    String? hsn,
    String? rack,
    String? mfd,
    String? expiry,
    double? priceUnit,
    double? discount,
    double? taxPercent,
  }) async {
    if (invoiceId <= 0 || quantity <= 0) return false;
    final name = productName.trim();
    if (name.isEmpty) return false;

    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      final vals = <String, dynamic>{
        if (available.contains('display_type')) 'display_type': 'product',
      };

      Future<void> putNamed(
        String field,
        List<String> models,
        String? value,
      ) async {
        if (!available.contains(field)) return;
        final trimmed = (value ?? '').trim();
        if (trimmed.isEmpty) return;
        final id = await findOrCreateNamedRecord(
          sessionId,
          models: models,
          name: trimmed,
        );
        if (id != null && id > 0) vals[field] = id;
      }

      await putNamed('medicine_id', const [
        'pharmacy.medicine',
      ], name);
      await putNamed('potency_id', const ['pharmacy.potency'], potency);
      await putNamed('packing_id', const [
        'pharmacy.packing',
        'pharmacy.pack',
        'product.packing',
      ], pack);
      await putNamed('pack_id', const [
        'pharmacy.packing',
        'pharmacy.pack',
        'product.packing',
      ], pack);
      await putNamed('pharmacy_company_id', const [
        'pharmacy.company',
      ], company);
      await putNamed('pharmacy_group_id', const [
        'pharmacy.group',
      ], group);
      await putNamed('rack_id', const [
        'pharmacy.rack',
        'stock.rack',
      ], rack);

      if (available.contains('name')) vals['name'] = name;
      if (available.contains('product_name')) vals['product_name'] = name;

      final batchText = (batch ?? '').trim();
      if (batchText.isNotEmpty) {
        if (available.contains('batch_no')) {
          vals['batch_no'] = batchText;
        } else if (available.contains('batch')) {
          vals['batch'] = batchText;
        }
      }

      final hsnText = (hsn ?? '').trim();
      if (hsnText.isNotEmpty && available.contains('hsn')) {
        vals['hsn'] = hsnText;
      }
      if (hsnText.isNotEmpty && available.contains('hsn_code')) {
        vals['hsn_code'] = hsnText;
      }

      final mfdApi = StockDateParser.toApiDate(mfd);
      final expApi = StockDateParser.toApiDate(expiry);
      if (mfdApi != null && mfdApi.isNotEmpty) {
        if (available.contains('mfd')) vals['mfd'] = mfdApi;
        if (available.contains('mfd_date')) vals['mfd_date'] = mfdApi;
      }
      if (expApi != null && expApi.isNotEmpty) {
        if (available.contains('expiry')) vals['expiry'] = expApi;
        if (available.contains('expiry_date')) vals['expiry_date'] = expApi;
        if (available.contains('exp_date')) vals['exp_date'] = expApi;
      }

      final qtyField = available.contains('quantity')
          ? 'quantity'
          : (available.contains('qty') ? 'qty' : null);
      if (qtyField != null) vals[qtyField] = quantity;

      final tax = InvoiceCalcHelper.normalizeCustomerTaxPercent(taxPercent);
      for (final key in const [
        'tax_percent',
        'gst',
        'gst_percent',
        'tax',
      ]) {
        if (available.contains(key)) vals[key] = tax;
      }
      if (priceUnit != null && priceUnit > 0) {
        _putPharmacyCustomerLinePrices(
          vals,
          available,
          mrp: priceUnit,
          discount: discount,
          taxPercent: tax,
          quantity: quantity,
        );
      }

      // Prefer medicine_id; fall back to name-only if master create failed.
      if (!vals.containsKey('medicine_id') &&
          !vals.containsKey('name') &&
          !vals.containsKey('product_name')) {
        if (kDebugMode) {
          debugPrint('addManualLineToCustomerInvoice: no medicine/name vals');
        }
        return false;
      }

      if (kDebugMode) {
        debugPrint(
          'addManualLineToCustomerInvoice invoice=$invoiceId vals=$vals',
        );
      }

      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'write',
        args: [
          [invoiceId],
          {
            'invoice_line_ids': [
              [0, 0, vals],
            ],
          },
        ],
      );
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('addManualLineToCustomerInvoice failed: $e');
      }
      return false;
    }
  }

  /// Add a pharmacy invoice line via [stock_entry_id] (no QR barcode required).
  static Future<bool> addStockLineToCustomerInvoice(
    String sessionId, {
    required int invoiceId,
    required Map<String, dynamic> stockRow,
    required double quantity,
    double? priceUnit,
    double? discount,
    double? taxPercent,
  }) async {
    if (invoiceId <= 0 || quantity <= 0) return false;
    final stockId = _m2oId(stockRow['id']);
    if (stockId == null || stockId <= 0) return false;

    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      final vals = <String, dynamic>{
        if (available.contains('display_type')) 'display_type': 'product',
      };

      void putM2o(String field, dynamic raw) {
        if (!available.contains(field)) return;
        final id = _m2oId(raw);
        if (id != null && id > 0) vals[field] = id;
      }

      putM2o('stock_entry_id', stockId);
      putM2o('medicine_id', stockRow['medicine_id']);
      putM2o('potency_id', stockRow['potency_id']);
      putM2o('packing_id', stockRow['packing_id']);
      putM2o('pack_id', stockRow['packing_id']);
      putM2o('pharmacy_company_id', stockRow['pharmacy_company_id']);
      putM2o('pharmacy_group_id', stockRow['pharmacy_group_id']);

      final batch = stockRow['batch'] ?? stockRow['batch_no'];
      if (batch != null && batch != false) {
        final b = batch.toString().trim();
        if (b.isNotEmpty) {
          if (available.contains('batch_no')) {
            vals['batch_no'] = b;
          } else if (available.contains('batch')) {
            vals['batch'] = b;
          }
        }
      }

      final medName = (stockRow['medicine_id_name'] ??
              stockRow['display_name'] ??
              'Product')
          .toString()
          .trim();
      if (available.contains('name')) vals['name'] = medName;
      if (available.contains('product_name')) vals['product_name'] = medName;

      final qtyField = available.contains('quantity')
          ? 'quantity'
          : (available.contains('qty') ? 'qty' : null);
      if (qtyField != null) vals[qtyField] = quantity;

      // Customer lines: server requires 5 / 12 / 18 only.
      final taxRaw = taxPercent ??
          (stockRow['gst'] is num
              ? (stockRow['gst'] as num).toDouble()
              : (stockRow['tax_percent'] is num
                  ? (stockRow['tax_percent'] as num).toDouble()
                  : (stockRow['gst_percent'] is num
                      ? (stockRow['gst_percent'] as num).toDouble()
                      : null)));
      final tax = InvoiceCalcHelper.normalizeCustomerTaxPercent(taxRaw);
      for (final key in const [
        'tax_percent',
        'gst',
        'gst_percent',
        'tax',
      ]) {
        if (available.contains(key)) vals[key] = tax;
      }

      final unit = priceUnit ??
          (stockRow['mrp'] is num ? (stockRow['mrp'] as num).toDouble() : null);
      if (unit != null && unit > 0) {
        _putPharmacyCustomerLinePrices(
          vals,
          available,
          mrp: unit,
          discount: discount,
          taxPercent: tax,
          quantity: quantity,
        );
      }

      if (!vals.containsKey('stock_entry_id') &&
          !vals.containsKey('medicine_id')) {
        if (kDebugMode) {
          debugPrint(
            'addStockLineToCustomerInvoice: no stock_entry_id/medicine_id on line model',
          );
        }
        return false;
      }

      if (kDebugMode) {
        debugPrint(
          'addStockLineToCustomerInvoice invoice=$invoiceId stock=$stockId vals=$vals',
        );
      }

      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'write',
        args: [
          [invoiceId],
          {
            'invoice_line_ids': [
              [0, 0, vals],
            ],
          },
        ],
      );

      // Best-effort stock qty reduction (keep item_qty + stock in sync).
      try {
        await _adjustEntryStockFields(
          sessionId: sessionId,
          entryId: stockId,
          delta: -quantity,
          includeStockField: true,
          currentValues: stockRow,
        );
      } catch (_) {}

      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('addStockLineToCustomerInvoice failed: $e');
      }
      return false;
    }
  }

  /// Persist website-style line prices + Dis% on pharmacy customer lines.
  ///
  /// This pharmacy Odoo build keeps `amount_total` on MRP + expense and does
  /// **not** recompute from `discount` / `dis2_percent` on RPC write (those
  /// only update after website onchange). So we must write the discounted
  /// Unit TP into `price_unit` ourselves while still storing Dis% for the
  /// DIS column and keeping list MRP on `mrp`.
  static void _putPharmacyCustomerLinePrices(
    Map<String, dynamic> vals,
    Set<String> available, {
    required double mrp,
    double? discount,
    double? taxPercent,
    double? quantity,
  }) {
    if (mrp <= 0) return;

    void put(String key, dynamic value) {
      if (!available.contains(key)) return;
      vals[key] = value;
    }

    final disc = (discount != null && discount > 0) ? discount : 0.0;
    final unitTp = disc > 0 ? mrp * (1.0 - disc / 100.0) : mrp;
    final tax = (taxPercent != null && taxPercent > 0) ? taxPercent : 0.0;
    final unitP =
        tax > 0 ? unitTp * 100.0 / (100.0 + tax) : unitTp;
    final qty = (quantity != null && quantity > 0) ? quantity : 1.0;

    put('mrp', mrp);
    // Tax-inclusive Unit TP — drives amount_total on this server (Dis% alone
    // does not). Website DIS still comes from dis2_percent / discount below.
    put('price_unit', unitTp);
    put('unit_tp', unitTp);
    put('u_price', unitP);
    put('unit_p', unitP);
    put('price_subtotal', unitP * qty);
    put('price_total', unitTp * qty);
    put('total', unitTp * qty);

    if (discount == null) return;

    const pharmacyDiscKeys = [
      'dis',
      'dis_percent',
      'discount_percent',
      'dis2_percent',
    ];
    for (final key in pharmacyDiscKeys) {
      if (!available.contains(key)) continue;
      vals[key] = disc;
    }
    // Website DIS column — store Dis% even though amount uses price_unit.
    if (available.contains('discount')) {
      vals['discount'] = disc;
    }
  }

  /// Push app-computed bill total onto the move so Payment Book / website
  /// amount match Dis% + expense (server compute often ignores line Dis%).
  static Future<bool> writePharmacyInvoiceTotals(
    String sessionId, {
    required int invoiceId,
    required double total,
    double? balance,
    double? untaxed,
    double? taxAmount,
    double? discountTotal,
  }) async {
    if (invoiceId <= 0 || total < 0) return false;
    try {
      final available = await _modelFields(sessionId, 'account.move');
      if (available.isEmpty) return false;
      final vals = <String, dynamic>{};
      void put(String key, double? value) {
        if (value == null || !available.contains(key)) return;
        vals[key] = value;
      }

      // Prefer pharmacy `total` (website TOTAL) then standard amount fields.
      put('total', total);
      put('amount_total', total);
      put('amount_total_signed', total);
      put('balance', balance ?? total);
      put('amount_residual', balance ?? total);
      put('amount_residual_signed', balance ?? total);
      put('amount_untaxed', untaxed);
      put('amount_untaxed_signed', untaxed);
      put('subtotal', untaxed);
      put('amount_tax', taxAmount);
      put('tax_amount', taxAmount);
      put('discount_total', discountTotal);
      put('amount_discount', discountTotal);
      // Custom pharmacy totals seen on some builds.
      put('bill_amount', total);
      put('invoice_total', total);
      put('pharmacy_total', total);
      put('grand_total', total);
      put('balance_due', balance ?? total);
      put('amount_due', balance ?? total);

      if (vals.isEmpty) return false;

      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'write',
        args: [
          [invoiceId],
          vals,
        ],
        kwargs: {
          'context': {
            'check_move_validity': false,
            'skip_invoice_sync': true,
            'tracking_disable': true,
          },
        },
      );
      if (kDebugMode) {
        debugPrint(
          'writePharmacyInvoiceTotals #$invoiceId → $vals',
        );
      }
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('writePharmacyInvoiceTotals failed: $e');
      return false;
    }
  }

  /// Run website-style `onchange` for Dis% so pharmacy Python recomputes
  /// Unit TP / line Total / move TOTAL (RPC `write` alone often skips it).
  static Future<bool> applyPharmacyLineDiscountOnchange(
    String sessionId, {
    required int lineId,
    required double mrp,
    required double discount,
    double? quantity,
    double? taxPercent,
  }) async {
    if (lineId <= 0 || mrp <= 0) return false;
    final disc = discount < 0 ? 0.0 : discount;
    try {
      final fieldOnchange = await _lineFormFieldOnchange(sessionId);
      final changedFields = <String>[];
      for (final key in const [
        'dis2_percent',
        'discount',
        'dis',
        'dis_percent',
        'discount_percent',
        'mrp',
      ]) {
        if (fieldOnchange.containsKey(key)) changedFields.add(key);
      }
      if (changedFields.isEmpty) {
        changedFields.addAll(['dis2_percent', 'mrp']);
      }

      final available = await _modelFields(sessionId, 'account.move.line');
      final values = <String, dynamic>{};
      void putVal(String key, dynamic value) {
        if (!available.contains(key)) return;
        values[key] = value;
      }

      putVal('mrp', mrp);
      putVal('dis2_percent', disc);
      putVal('discount', disc);
      putVal('dis', disc);
      putVal('dis_percent', disc);
      putVal('discount_percent', disc);
      if (quantity != null && quantity > 0) {
        putVal('quantity', quantity);
      }
      if (values.isEmpty) {
        values['mrp'] = mrp;
        values['dis2_percent'] = disc;
      }

      final result = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'onchange',
        args: [
          [lineId],
          values,
          changedFields.where(values.containsKey).toList(growable: false),
          fieldOnchange,
        ],
        kwargs: {
          'context': {
            'check_move_validity': false,
          },
        },
      );

      if (result is! Map) return false;
      final rawValue = result['value'];
      final writeVals = <String, dynamic>{};
      if (rawValue is Map) {
        for (final e in rawValue.entries) {
          final key = e.key.toString();
          final v = e.value;
          // Skip x2many commands / nested records from onchange.
          if (v is List || v is Map) continue;
          if (v == false &&
              (key.endsWith('_id') || key.endsWith('_ids'))) {
            continue;
          }
          writeVals[key] = v;
        }
      }

      // Guarantee Dis% + Unit TP even when onchange returns a sparse value.
      _putPharmacyCustomerLinePrices(
        writeVals,
        available,
        mrp: mrp,
        discount: disc,
        taxPercent: taxPercent,
        quantity: quantity,
      );

      if (writeVals.isEmpty) return false;

      await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'write',
        args: [
          [lineId],
          writeVals,
        ],
        kwargs: {
          'context': {
            'check_move_validity': false,
          },
        },
      );
      if (kDebugMode) {
        debugPrint(
          'applyPharmacyLineDiscountOnchange #$lineId → $writeVals',
        );
      }
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('applyPharmacyLineDiscountOnchange failed: $e');
      }
      return false;
    }
  }

  static final Map<String, Map<String, String>> _lineOnchangeCache = {};

  static Future<Map<String, String>> _lineFormFieldOnchange(
    String sessionId,
  ) async {
    final cached = _lineOnchangeCache['account.move.line'];
    if (cached != null) return cached;
    final out = <String, String>{};
    try {
      final view = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'fields_view_get',
        args: const [],
        kwargs: const {
          'view_type': 'form',
          'toolbar': false,
        },
      );
      if (view is Map && view['fields'] is Map) {
        for (final e in (view['fields'] as Map).entries) {
          final meta = e.value;
          if (meta is! Map) continue;
          final onchange = meta['onchange'];
          if (onchange == null) continue;
          final text = onchange.toString().trim();
          if (text.isEmpty || text == 'false') continue;
          out[e.key.toString()] = text;
        }
      }
      if (kDebugMode && view is Map) {
        final arch = view['arch']?.toString() ?? '';
        final clip = arch.length > 1200 ? '${arch.substring(0, 1200)}…' : arch;
        debugPrint('account.move.line form arch (clip): $clip');
        debugPrint(
          'account.move.line onchange fields: ${out.keys.take(40).join(',')}',
        );
      }
    } catch (e) {
      if (kDebugMode) debugPrint('fields_view_get move.line: $e');
    }
    // Always include pharmacy discount keys so onchange still runs.
    for (final key in const [
      'dis2_percent',
      'discount',
      'dis_percent',
      'discount_percent',
      'mrp',
      'price_unit',
      'quantity',
      'unit_tp',
      'u_price',
    ]) {
      out.putIfAbsent(key, () => '1');
    }
    _lineOnchangeCache['account.move.line'] = out;
    return out;
  }

  /// One product line's Dis% / MRP from the app (not from a stale Odoo read).
  static Map<String, dynamic> pharmacyLineDiscountSpec({
    required int lineId,
    required double mrp,
    required double discount,
    double? quantity,
    double? taxPercent,
  }) =>
      {
        'lineId': lineId,
        'mrp': mrp,
        'discount': discount,
        if (quantity != null) 'quantity': quantity,
        if (taxPercent != null) 'taxPercent': taxPercent,
      };

  /// After line Dis% writes: trigger onchange, push move totals, verify read.
  ///
  /// Pass [appLines] from the bill screen — do **not** trust Odoo's current
  /// `dis2_percent` (often still 0 until website onchange runs).
  static Future<bool> syncPharmacyWebsiteTotals(
    String sessionId, {
    required int invoiceId,
    required double total,
    double? balance,
    double? untaxed,
    double? taxAmount,
    double? discountTotal,
    List<Map<String, dynamic>>? appLines,
  }) async {
    if (invoiceId <= 0) return false;
    try {
      final lineAvailable =
          await _modelFields(sessionId, 'account.move.line');

      // Prefer app Dis%/MRP. Fall back to reading lines only for ids.
      final specs = <Map<String, dynamic>>[];
      if (appLines != null && appLines.isNotEmpty) {
        for (final raw in appLines) {
          final lineId = _asInt(raw['lineId'] ?? raw['id']);
          final mrp = _asDouble(raw['mrp']);
          final disc = _asDouble(raw['discount']) ?? 0.0;
          if (lineId == null || lineId <= 0 || mrp == null || mrp <= 0) {
            continue;
          }
          specs.add({
            'lineId': lineId,
            'mrp': mrp,
            'discount': disc,
            'quantity': _asDouble(raw['quantity']),
            'taxPercent': _asDouble(raw['taxPercent'] ?? raw['tax']),
          });
        }
      }

      if (specs.isEmpty) {
        final lineFields = <String>['id', 'display_type'];
        for (final f in const [
          'mrp',
          'price_unit',
          'quantity',
          'dis2_percent',
          'discount',
          'dis',
          'tax',
          'tax_percent',
          'gst',
        ]) {
          if (lineAvailable.contains(f)) lineFields.add(f);
        }
        final rows = await callKw(
          sessionId: sessionId,
          model: 'account.move.line',
          method: 'search_read',
          args: [
            [
              ['move_id', '=', invoiceId],
            ],
            lineFields,
          ],
          kwargs: const {'limit': 80},
        );
        if (rows is List) {
          for (final raw in rows.whereType<Map>()) {
            final map = Map<String, dynamic>.from(raw);
            final display = map['display_type']?.toString() ?? '';
            if (display.isNotEmpty && display != 'product') continue;
            final lineId = _asInt(map['id']);
            var mrp = _asDouble(map['mrp']);
            final priceUnit = _asDouble(map['price_unit']);
            var disc = _asDouble(map['dis2_percent']) ??
                _asDouble(map['dis']) ??
                _asDouble(map['discount']) ??
                0.0;
            // Recover list MRP when price_unit is already Unit TP.
            if (mrp != null &&
                priceUnit != null &&
                disc > 0.01 &&
                (mrp - priceUnit).abs() < 0.05) {
              final factor = 1.0 - disc / 100.0;
              if (factor > 0.01) mrp = priceUnit / factor;
            }
            mrp ??= priceUnit;
            if (lineId == null || mrp == null || mrp <= 0) continue;
            // Infer Dis% from prices when Odoo still has DIS=0.
            if (disc < 0.01 &&
                priceUnit != null &&
                priceUnit > 0 &&
                mrp > priceUnit + 0.01) {
              disc = (1.0 - priceUnit / mrp) * 100.0;
            }
            specs.add({
              'lineId': lineId,
              'mrp': mrp,
              'discount': disc,
              'quantity': _asDouble(map['quantity']),
              'taxPercent': _asDouble(map['tax']) ??
                  _asDouble(map['tax_percent']) ??
                  _asDouble(map['gst']),
            });
          }
        }
      }

      if (kDebugMode) {
        debugPrint(
          'syncPharmacyWebsiteTotals #$invoiceId '
          'appLines=${appLines?.length ?? 0} specs=${specs.length}',
        );
      }

      // Line Dis%/Unit TP are usually already written by
      // updateCustomerInvoiceLine during save. Re-write via move only when
      // callers pass appLines (ensures website DIS column sticks).
      if (appLines != null && appLines.isNotEmpty) {
        for (final spec in specs) {
          final lineId = spec['lineId'] as int;
          final mrp = (spec['mrp'] as num).toDouble();
          final disc = (spec['discount'] as num).toDouble();
          final qty = spec['quantity'] is num
              ? (spec['quantity'] as num).toDouble()
              : null;
          final tax = spec['taxPercent'] is num
              ? (spec['taxPercent'] as num).toDouble()
              : null;
          if (disc < 0.01) continue;

          await _writePharmacyLineDiscountViaMove(
            sessionId,
            invoiceId: invoiceId,
            lineId: lineId,
            mrp: mrp,
            discount: disc,
            quantity: qty,
            taxPercent: tax,
            available: lineAvailable,
          );
        }

        if (kDebugMode) {
          await _verifyPharmacyLineDiscounts(
            sessionId,
            invoiceId: invoiceId,
            available: lineAvailable,
          );
        }
      }

      final wrote = await writePharmacyInvoiceTotals(
        sessionId,
        invoiceId: invoiceId,
        total: total,
        balance: balance,
        untaxed: untaxed,
        taxAmount: taxAmount,
        discountTotal: discountTotal,
      );

      try {
        final moveFields = await _modelFields(sessionId, 'account.move');
        final readFields = <String>['id'];
        for (final f in const [
          'amount_total',
          'amount_untaxed',
          'amount_residual',
          'amount_tax',
          'total',
          'balance',
          'subtotal',
          'customer_expense_amount',
          'expense_amount',
        ]) {
          if (moveFields.contains(f)) readFields.add(f);
        }
        final verify = await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'read',
          args: [
            [invoiceId],
            readFields,
          ],
        );
        if (kDebugMode) {
          debugPrint(
            'syncPharmacyWebsiteTotals verify #$invoiceId '
            'want=$total got=$verify',
          );
        }

        if (verify is List && verify.isNotEmpty && verify.first is Map) {
          final row = Map<String, dynamic>.from(verify.first as Map);
          final got = _asDouble(row['total']) ?? _asDouble(row['amount_total']);
          if (got != null && (got - total).abs() > 0.5) {
            await writePharmacyInvoiceTotals(
              sessionId,
              invoiceId: invoiceId,
              total: total,
              balance: balance,
              untaxed: untaxed,
              taxAmount: taxAmount,
              discountTotal: discountTotal,
            );
            if (kDebugMode) {
              debugPrint(
                'syncPharmacyWebsiteTotals re-wrote totals '
                '(server had $got, want $total)',
              );
            }
          }
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('syncPharmacyWebsiteTotals verify failed: $e');
        }
      }

      return wrote;
    } catch (e) {
      if (kDebugMode) debugPrint('syncPharmacyWebsiteTotals failed: $e');
      return writePharmacyInvoiceTotals(
        sessionId,
        invoiceId: invoiceId,
        total: total,
        balance: balance,
        untaxed: untaxed,
        taxAmount: taxAmount,
        discountTotal: discountTotal,
      );
    }
  }

  /// Write Dis% onto a line through `account.move.invoice_line_ids` so pharmacy
  /// parent computes / website DIS refresh the same way as the form UI.
  static Future<void> _writePharmacyLineDiscountViaMove(
    String sessionId, {
    required int invoiceId,
    required int lineId,
    required double mrp,
    required double discount,
    double? quantity,
    double? taxPercent,
    required Set<String> available,
  }) async {
    final vals = <String, dynamic>{};
    _putPharmacyCustomerLinePrices(
      vals,
      available,
      mrp: mrp,
      discount: discount,
      taxPercent: taxPercent,
      quantity: quantity,
    );
    if (vals.isEmpty) return;

    // Command UPDATE (1, id, values) on invoice lines.
    try {
      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'write',
        args: [
          [invoiceId],
          {
            'invoice_line_ids': [
              [1, lineId, vals],
            ],
          },
        ],
        kwargs: {
          'context': {
            'check_move_validity': false,
            'skip_invoice_sync': true,
          },
        },
      );
      if (kDebugMode) {
        debugPrint(
          'writePharmacyLineDiscountViaMove #$invoiceId '
          'line=$lineId → $vals',
        );
      }
      return;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('writePharmacyLineDiscountViaMove parent failed: $e');
      }
    }

    // Fallback: direct line write.
    try {
      await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'write',
        args: [
          [lineId],
          vals,
        ],
        kwargs: {
          'context': {'check_move_validity': false},
        },
      );
      if (kDebugMode) {
        debugPrint(
          'writePharmacyLineDiscountViaMove direct #$lineId → $vals',
        );
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('writePharmacyLineDiscountViaMove direct failed: $e');
      }
    }
  }

  static Future<void> _verifyPharmacyLineDiscounts(
    String sessionId, {
    required int invoiceId,
    required Set<String> available,
  }) async {
    if (!kDebugMode) return;
    try {
      final fields = <String>['id', 'display_type', 'name'];
      for (final f in const [
        'mrp',
        'price_unit',
        'unit_tp',
        'dis2_percent',
        'discount',
        'dis',
        'dis_percent',
        'price_total',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'search_read',
        args: [
          [
            ['move_id', '=', invoiceId],
          ],
          fields,
        ],
        kwargs: const {'limit': 40},
      );
      if (rows is! List) return;
      for (final raw in rows.whereType<Map>()) {
        final display = raw['display_type']?.toString() ?? '';
        if (display.isNotEmpty && display != 'product') continue;
        debugPrint(
          'verify line DIS #$invoiceId/'
          '${raw['id']}: mrp=${raw['mrp']} price_unit=${raw['price_unit']} '
          'unit_tp=${raw['unit_tp']} dis2=${raw['dis2_percent']} '
          'discount=${raw['discount']} dis=${raw['dis']} '
          'price_total=${raw['price_total']}',
        );
      }
    } catch (e) {
      debugPrint('verifyPharmacyLineDiscounts failed: $e');
    }
  }

  /// Update an existing pharmacy invoice line (edit bill).
  static Future<bool> updateCustomerInvoiceLine(
    String sessionId, {
    required int lineId,
    double? quantity,
    double? priceUnit,
    double? discount,
    String? batch,
    String? hsn,
    String? rack,
    double? taxPercent,
  }) async {
    if (lineId <= 0) return false;
    // callKw no-ops when RPC is off — callers must use Laravel
    // (add_to_invoice / website line update) so stock stays correct.
    if (!AppConfig.odooRpcEnabled) return false;
    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      final vals = <String, dynamic>{};

      void put(String key, dynamic value) {
        if (!available.contains(key)) return;
        if (value == null) return;
        vals[key] = value;
      }

      final qtyField = available.contains('quantity')
          ? 'quantity'
          : (available.contains('qty') ? 'qty' : null);
      if (quantity != null && qtyField != null) {
        vals[qtyField] = quantity;
      }

      double? tax;
      if (taxPercent != null) {
        tax = InvoiceCalcHelper.normalizeCustomerTaxPercent(taxPercent);
        for (final key in const [
          'tax_percent',
          'gst',
          'gst_percent',
          'tax',
        ]) {
          put(key, tax);
        }
      }

      final unit = priceUnit;
      if (unit != null && unit > 0) {
        _putPharmacyCustomerLinePrices(
          vals,
          available,
          mrp: unit,
          discount: discount,
          taxPercent: tax,
          quantity: quantity,
        );
      } else if (discount != null && discount >= 0) {
        const pharmacyDiscKeys = [
          'dis',
          'dis_percent',
          'discount_percent',
          'dis2_percent',
        ];
        for (final key in pharmacyDiscKeys) {
          if (!available.contains(key)) continue;
          vals[key] = discount;
        }
        // Standard discount drives amount_total on this Odoo build.
        if (available.contains('discount')) {
          vals['discount'] = discount;
        }
      }
      if (batch != null && batch.trim().isNotEmpty) {
        if (available.contains('batch_no')) {
          vals['batch_no'] = batch.trim();
        } else if (available.contains('batch')) {
          vals['batch'] = batch.trim();
        }
      }
      if (hsn != null && hsn.trim().isNotEmpty) {
        if (available.contains('hsn')) vals['hsn'] = hsn.trim();
        if (available.contains('hsn_code')) vals['hsn_code'] = hsn.trim();
      }
      if (rack != null && rack.trim().isNotEmpty) {
        if (available.contains('rack')) vals['rack'] = rack.trim();
      }

      if (vals.isEmpty) return true;

      await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'write',
        args: [
          [lineId],
          vals,
        ],
        kwargs: {
          'context': {
            'check_move_validity': false,
          },
        },
      );
      if (kDebugMode) {
        debugPrint('updateCustomerInvoiceLine #$lineId → $vals');
      }

      // Dis% + Unit TP are written above. Skip website onchange — this Odoo
      // build rejects field `dis` and fields_view_get fails, wasting seconds.
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('updateCustomerInvoiceLine failed: $e');
      return false;
    }
  }

  /// After add_to_invoice returns a tax error but still created the line,
  /// rewrite product-line tax to an allowed slab (5/12/18).
  static Future<InvoiceLineTaxFixResult> fixCustomerInvoiceLineTaxes(
    String sessionId, {
    required int invoiceId,
    double? taxPercent,
  }) async {
    if (invoiceId <= 0) return const InvoiceLineTaxFixResult();
    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      final fields = <String>['id'];
      for (final f in const [
        'display_type',
        'tax_percent',
        'gst',
        'gst_percent',
        'tax',
        'stock_entry_id',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'search_read',
        args: [
          [
            ['move_id', '=', invoiceId],
            ['display_type', '=', 'product'],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': 80,
        },
      );
      if (rows is! List || rows.isEmpty) {
        return const InvoiceLineTaxFixResult();
      }
      final tax = InvoiceCalcHelper.normalizeCustomerTaxPercent(taxPercent);
      var any = false;
      final entryIds = <int>{};
      for (final raw in rows) {
        if (raw is! Map) continue;
        final id = _asInt(raw['id']);
        if (id == null || id <= 0) continue;
        final entryId = _m2oId(raw['stock_entry_id']);
        if (entryId != null && entryId > 0) entryIds.add(entryId);
        final ok = await updateCustomerInvoiceLine(
          sessionId,
          lineId: id,
          taxPercent: tax,
        );
        if (ok) any = true;
      }
      return InvoiceLineTaxFixResult(
        fixed: any,
        stockEntryIds: entryIds.toList(growable: false),
      );
    } catch (e) {
      if (kDebugMode) debugPrint('fixCustomerInvoiceLineTaxes failed: $e');
      return const InvoiceLineTaxFixResult();
    }
  }

  /// Deduct sellable `stock` (and related qty fields) on `entry.stock`.
  static Future<bool> deductEntrySellableStock({
    required String sessionId,
    required int entryId,
    required double qty,
  }) async {
    if (entryId <= 0 || qty <= 0) return false;
    try {
      return await _adjustEntryStockFields(
        sessionId: sessionId,
        entryId: entryId,
        delta: -qty,
        includeStockField: true,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('deductEntrySellableStock failed: $e');
      return false;
    }
  }

  /// Restore sellable `stock` (and related qty fields) on `entry.stock`.
  static Future<bool> restoreEntrySellableStock({
    required String sessionId,
    required int entryId,
    required double qty,
  }) async {
    if (entryId <= 0 || qty <= 0) return false;
    return _increaseEntryStock(
      sessionId: sessionId,
      entryId: entryId,
      qty: qty,
      includeStockField: true,
    );
  }

  /// Resolve a product invoice line id by linked `stock_entry_id`.
  static Future<int?> findCustomerInvoiceLineIdByStockEntry({
    required String sessionId,
    required int invoiceId,
    required int stockEntryId,
  }) async {
    if (invoiceId <= 0 || stockEntryId <= 0) return null;
    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      if (!available.contains('stock_entry_id')) return null;
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'search_read',
        args: [
          [
            ['move_id', '=', invoiceId],
            ['display_type', '=', 'product'],
            ['stock_entry_id', '=', stockEntryId],
          ],
        ],
        kwargs: {
          'fields': ['id'],
          'limit': 1,
          'order': 'id desc',
        },
      );
      if (rows is! List || rows.isEmpty) return null;
      final first = rows.first;
      if (first is! Map) return null;
      return _asInt(first['id']);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('findCustomerInvoiceLineIdByStockEntry failed: $e');
      }
      return null;
    }
  }

  /// Product lines on a customer invoice (for Dis% / line-id matching).
  static Future<List<Map<String, dynamic>>> listCustomerInvoiceProductLines({
    required String sessionId,
    required int invoiceId,
  }) async {
    if (invoiceId <= 0) return const [];
    try {
      final available = await _modelFields(sessionId, 'account.move.line');
      final fields = <String>['id', 'display_type', 'name', 'quantity'];
      for (final f in const [
        'stock_entry_id',
        'medicine_id',
        'batch_no',
        'batch',
        'mrp',
        'price_unit',
        'dis2_percent',
        'discount',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final domain = <List<dynamic>>[
        ['move_id', '=', invoiceId],
      ];
      if (available.contains('display_type')) {
        domain.add(['display_type', '=', 'product']);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move.line',
        method: 'search_read',
        args: [domain],
        kwargs: {
          'fields': fields,
          'limit': 80,
          'order': 'id asc',
        },
      );
      if (rows is! List) return const [];
      final out = <Map<String, dynamic>>[];
      for (final raw in rows.whereType<Map>()) {
        final map = Map<String, dynamic>.from(raw);
        final display = map['display_type']?.toString() ?? '';
        if (display.isNotEmpty && display != 'product') continue;
        out.add(map);
      }
      return out;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('listCustomerInvoiceProductLines failed: $e');
      }
      return const [];
    }
  }

  /// Resolve `account.move.line` id when QR/stock ids don't match Odoo's
  /// `stock_entry_id` (common: app has display id 128027, line links 127300).
  static Future<int?> resolveCustomerInvoiceLineId({
    required String sessionId,
    required int invoiceId,
    int? stockEntryId,
    int? stockDisplayId,
    String? productName,
    String? batch,
    Set<int>? excludeLineIds,
  }) async {
    if (invoiceId <= 0) return null;
    final exclude = excludeLineIds ?? const <int>{};

    Future<int?> byStock(int? id) async {
      if (id == null || id <= 0) return null;
      final found = await findCustomerInvoiceLineIdByStockEntry(
        sessionId: sessionId,
        invoiceId: invoiceId,
        stockEntryId: id,
      );
      if (found != null && found > 0 && !exclude.contains(found)) return found;
      return null;
    }

    final byEntry = await byStock(stockEntryId);
    if (byEntry != null) return byEntry;
    if (stockDisplayId != null &&
        stockDisplayId != stockEntryId) {
      final byDisplay = await byStock(stockDisplayId);
      if (byDisplay != null) return byDisplay;
    }

    final rows = await listCustomerInvoiceProductLines(
      sessionId: sessionId,
      invoiceId: invoiceId,
    );
    if (rows.isEmpty) return null;

    final candidates = rows.where((r) {
      final id = _asInt(r['id']);
      return id != null && id > 0 && !exclude.contains(id);
    }).toList(growable: false);
    if (candidates.isEmpty) return null;

    String norm(String? s) => (s ?? '').trim().toLowerCase();
    final wantName = norm(productName);
    final wantBatch = norm(batch);

    String rowName(Map<String, dynamic> r) {
      final med = r['medicine_id'];
      if (med is List && med.length > 1) return norm(med[1]?.toString());
      return norm(r['name']?.toString());
    }

    String rowBatch(Map<String, dynamic> r) =>
        norm((r['batch_no'] ?? r['batch'])?.toString());

    // Prefer exact product + batch.
    if (wantName.isNotEmpty) {
      for (final r in candidates) {
        if (rowName(r) != wantName) continue;
        if (wantBatch.isNotEmpty && rowBatch(r) != wantBatch) continue;
        final id = _asInt(r['id']);
        if (id != null && id > 0) return id;
      }
      for (final r in candidates) {
        if (rowName(r) != wantName) continue;
        final id = _asInt(r['id']);
        if (id != null && id > 0) return id;
      }
    }

    // Single unmatched product line on the bill.
    if (candidates.length == 1) {
      return _asInt(candidates.first['id']);
    }

    // Newest unmatched product line (QR add usually creates the latest id).
    int? bestId;
    for (final r in candidates) {
      final id = _asInt(r['id']);
      if (id == null) continue;
      if (bestId == null || id > bestId) bestId = id;
    }
    if (kDebugMode && bestId != null) {
      debugPrint(
        'resolveCustomerInvoiceLineId #$invoiceId fallback newest=$bestId '
        'product=$productName batch=$batch '
        'entry=$stockEntryId display=$stockDisplayId',
      );
    }
    return bestId;
  }

  /// Product lines on a customer invoice (for Dis% sync when stock_entry_id
  /// from QR/scan does not match the line Odoo created).
  static Future<List<Map<String, dynamic>>> findCustomerInvoiceProductLines({
    required String sessionId,
    required int invoiceId,
  }) async {
    // Prefer the shared listing helper (no brittle display_type domain).
    return listCustomerInvoiceProductLines(
      sessionId: sessionId,
      invoiceId: invoiceId,
    );
  }

  /// Match a bill line to an Odoo product line by name/batch/qty when
  /// `stock_entry_id` lookup fails (common after `add_to_invoice`).
  static Future<int?> findCustomerInvoiceLineIdByProduct({
    required String sessionId,
    required int invoiceId,
    String? productName,
    String? batch,
    double? quantity,
    Set<int>? excludeLineIds,
  }) async {
    return resolveCustomerInvoiceLineId(
      sessionId: sessionId,
      invoiceId: invoiceId,
      productName: productName,
      batch: batch,
      excludeLineIds: excludeLineIds,
    );
  }

  /// Find or create a `pharmacy.customer` so the website many2one can show it.
  /// Returns the pharmacy.customer id (never a res.partner id).
  static Future<int?> findOrCreatePharmacyCustomer({
    required String sessionId,
    required String name,
    int? existingId,
    String? address,
    String? phone,
  }) async {
    final want = name.trim();

    if (existingId != null && existingId > 0) {
      // Trust the app's pharmacy.customer id — re-reading often times out and
      // slows Save for no benefit when the id came from a prior successful pick.
      return existingId;
    }

    if (want.isEmpty) return null;

    try {
      // Exact name match first.
      final found = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.customer',
        method: 'search_read',
        args: [
          [
            ['name', '=', want],
          ],
        ],
        kwargs: {
          'fields': ['id', 'name'],
          'limit': 5,
        },
      );
      if (found is List) {
        for (final row in found.whereType<Map>()) {
          final id = row['id'];
          final n = (row['name'] ?? '').toString().trim();
          if (n.toLowerCase() != want.toLowerCase()) continue;
          if (id is int) return id;
          final parsed = int.tryParse(id?.toString() ?? '');
          if (parsed != null) return parsed;
        }
      }

      final ns = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.customer',
        method: 'name_search',
        args: [want, [], '=', 8],
      );
      if (ns is List) {
        for (final row in ns) {
          if (row is! List || row.length < 2) continue;
          final label = row[1]?.toString().trim() ?? '';
          if (label.toLowerCase() != want.toLowerCase()) continue;
          final id = row[0];
          if (id is int) return id;
          final parsed = int.tryParse(id?.toString() ?? '');
          if (parsed != null) return parsed;
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('find pharmacy.customer "$want": $e');
    }

    // Create so website Customer many2one has a real record.
    try {
      final available = await _modelFields(sessionId, 'pharmacy.customer');
      final createVals = <String, dynamic>{'name': want};
      final addr = (address ?? '').trim();
      final ph = (phone ?? '').trim();
      if (addr.isNotEmpty) {
        if (available.contains('address')) createVals['address'] = addr;
        if (available.contains('street')) createVals['street'] = addr;
      }
      if (ph.isNotEmpty) {
        if (available.contains('mobile')) {
          createVals['mobile'] = ph;
        } else if (available.contains('phone')) {
          createVals['phone'] = ph;
        }
      }
      final created = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.customer',
        method: 'create',
        args: [createVals],
      );
      if (created is int) return created;
      return int.tryParse(created?.toString() ?? '');
    } catch (e) {
      if (kDebugMode) debugPrint('create pharmacy.customer "$want": $e');
      return null;
    }
  }

  /// Update customer invoice header fields (draft, open, and paid).
  /// Clears default Administrator partner when [clearCustomer] is true.
  ///
  /// Website Customer field is `pharmacy_customer_id` (many2one). Writing only
  /// `customer_name` makes the app show the name while the website stays blank.
  static Future<bool> updateCustomerInvoiceHeader({
    required String sessionId,
    required int invoiceId,
    String? customerName,
    int? pharmacyCustomerId,
    bool clearCustomer = false,
    String? address,
    String? phone,
    String? doctor,
    int? doctorId,
    int? responsiblePersonId,
    String? responsiblePersonName,
    String? paymentMode,
    String? gstType,
    bool? expiryMedicineBill,
    int? discountCategoryId,
    bool clearDiscountCategory = false,
    String? discountType,
    double? discountRate,
    String? expense,
    double? expenseAmt,
    String? remarks,
    String? verifiedBy,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'account.move');
      final moveMeta = await _fieldsMeta(sessionId, 'account.move');
      final vals = <String, dynamic>{};

      void putIf(String key, dynamic value) {
        if (!available.contains(key)) return;
        if (value == null) return;
        vals[key] = value;
      }

      if (clearCustomer ||
          ((customerName ?? '').trim().isEmpty && pharmacyCustomerId == null)) {
        if (available.contains('partner_id')) vals['partner_id'] = false;
        if (available.contains('pharmacy_customer_id')) {
          vals['pharmacy_customer_id'] = false;
        }
        if (available.contains('customer_name')) vals['customer_name'] = false;
      } else {
        final name = (customerName ?? '').trim();
        // Always resolve a real pharmacy.customer — website binds to that M2O.
        int? resolvedPharmacyId = pharmacyCustomerId;
        if (name.isNotEmpty) {
          resolvedPharmacyId = await findOrCreatePharmacyCustomer(
            sessionId: sessionId,
            name: name,
            existingId: pharmacyCustomerId,
            address: address,
            phone: phone,
          );
        } else if (pharmacyCustomerId != null) {
          // Validate existing id still exists.
          resolvedPharmacyId = await findOrCreatePharmacyCustomer(
            sessionId: sessionId,
            name: '',
            existingId: pharmacyCustomerId,
          );
        }

        if (resolvedPharmacyId != null) {
          putIf('pharmacy_customer_id', resolvedPharmacyId);
        }
        if (name.isNotEmpty) {
          putIf('customer_name', name);
        }

        // Also set partner_id the way the website expects:
        // - if relation is pharmacy.customer → use that id
        // - if relation is res.partner → use linked partner / name match
        if (available.contains('partner_id')) {
          final partnerRel =
              moveMeta['partner_id']?['relation']?.toString() ?? 'res.partner';
          if (partnerRel == 'pharmacy.customer' && resolvedPharmacyId != null) {
            vals['partner_id'] = resolvedPharmacyId;
          } else if (resolvedPharmacyId != null) {
            // Prefer partner linked on pharmacy.customer, if any.
            int? linkedPartner;
            try {
              final custMeta =
                  await _fieldsMeta(sessionId, 'pharmacy.customer');
              final partnerField = custMeta.containsKey('partner_id')
                  ? 'partner_id'
                  : (custMeta.containsKey('res_partner_id')
                      ? 'res_partner_id'
                      : null);
              if (partnerField != null) {
                final rows = await callKw(
                  sessionId: sessionId,
                  model: 'pharmacy.customer',
                  method: 'read',
                  args: [
                    [resolvedPharmacyId],
                    [partnerField],
                  ],
                );
                if (rows is List && rows.isNotEmpty && rows.first is Map) {
                  final map = _normalizeOdooMap(
                    Map<String, dynamic>.from(rows.first as Map),
                  );
                  final raw = map[partnerField];
                  if (raw is int) {
                    linkedPartner = raw;
                  } else {
                    linkedPartner = int.tryParse(raw?.toString() ?? '');
                  }
                }
              }
            } catch (e) {
              if (kDebugMode) {
                debugPrint('pharmacy.customer partner link: $e');
              }
            }
            if (linkedPartner != null) {
              vals['partner_id'] = linkedPartner;
            } else if (name.isNotEmpty) {
              final partnerId = await _findPartnerIdByName(sessionId, name);
              if (partnerId != null) vals['partner_id'] = partnerId;
            }
          } else if (name.isNotEmpty) {
            final partnerId = await _findPartnerIdByName(sessionId, name);
            if (partnerId != null) vals['partner_id'] = partnerId;
          }
        }
      }

      putIf('manual_address', (address ?? '').trim().isEmpty ? false : address);
      putIf('address', (address ?? '').trim().isEmpty ? null : address);
      putIf('phone_no', (phone ?? '').trim().isEmpty ? false : phone);
      putIf('phone', (phone ?? '').trim().isEmpty ? null : phone);

      await _putCustomerInvoiceDoctorFields(
        sessionId: sessionId,
        available: available,
        moveMeta: moveMeta,
        vals: vals,
        doctorName: (doctor ?? '').trim(),
        doctorId: doctorId,
      );

      if (responsiblePersonId != null) {
        putIf('responsible_person_id', responsiblePersonId);
      } else if ((responsiblePersonName ?? '').trim().isNotEmpty) {
        putIf('responsible_person', responsiblePersonName!.trim());
      }

      if (paymentMode != null && paymentMode.trim().isNotEmpty) {
        putIf('payment_mode', paymentMode.trim().toLowerCase());
      }

      if (gstType != null) {
        final g = gstType.trim().toLowerCase();
        final mapped = g.contains('plus')
            ? 'plus'
            : (g.contains('igst')
                ? 'igst'
                : (g.contains('no') ? 'no_gst' : 'minus'));
        putIf('gst_type', mapped);
      }

      if (expiryMedicineBill != null) {
        putIf('expiry_medicine_bill', expiryMedicineBill);
      }
      if (clearDiscountCategory && available.contains('discount_category_id')) {
        vals['discount_category_id'] = false;
      } else if (discountCategoryId != null) {
        putIf('discount_category_id', discountCategoryId);
      }
      if (discountType != null) {
        final t = discountType.trim().toLowerCase();
        putIf(
          'discount_type',
          t.contains('rupee') || t.contains('amount') ? 'amount' : 'percentage',
        );
      }
      if (discountRate != null) putIf('discount_rate', discountRate);

      _putCustomerInvoiceExpenseFields(
        available: available,
        moveMeta: moveMeta,
        vals: vals,
        expense: (expense ?? '').trim(),
        expenseAmt: expenseAmt,
      );

      if (kDebugMode) {
        final doctorRequested = (doctor ?? '').trim().isNotEmpty || doctorId != null;
        final expenseRequested =
            (expense ?? '').trim().isNotEmpty || (expenseAmt != null && expenseAmt > 0);
        if (doctorRequested &&
            !vals.keys.any((k) => k.toString().toLowerCase().contains('doctor'))) {
          debugPrint(
            'updateCustomerInvoiceHeader: doctor not written '
            '(no matching account.move field). metaDoctor='
            '${moveMeta.keys.where((k) => k.toLowerCase().contains('doctor')).toList()}',
          );
        }
        if (expenseRequested &&
            !vals.keys.any((k) => k.toString().toLowerCase().contains('expense'))) {
          debugPrint(
            'updateCustomerInvoiceHeader: expense not written '
            '(no matching account.move field). metaExpense='
            '${moveMeta.keys.where((k) => k.toLowerCase().contains('expense')).toList()}',
          );
        }
      }

      putIf('narration', (remarks ?? '').trim().isEmpty ? false : remarks);
      putIf('remarks', (remarks ?? '').trim().isEmpty ? false : remarks);
      putIf(
        'verified_by',
        (verifiedBy ?? '').trim().isEmpty ? false : verifiedBy,
      );

      if (vals.isEmpty) {
        await _probeWriteDoctorExpenseFields(
          sessionId: sessionId,
          invoiceId: invoiceId,
          doctorName: (doctor ?? '').trim(),
          doctorId: doctorId,
          expense: (expense ?? '').trim(),
          expenseAmt: expenseAmt,
          alreadyWritten: const {},
        );
        return true;
      }

      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'write',
        args: [
          [invoiceId],
          vals,
        ],
      );
      if (kDebugMode) {
        debugPrint('updateCustomerInvoiceHeader #$invoiceId → $vals');
      }

      await _probeWriteDoctorExpenseFields(
        sessionId: sessionId,
        invoiceId: invoiceId,
        doctorName: (doctor ?? '').trim(),
        doctorId: doctorId,
        expense: (expense ?? '').trim(),
        expenseAmt: expenseAmt,
        alreadyWritten: vals,
      );
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('updateCustomerInvoiceHeader failed: $e');
      return false;
    }
  }

  /// Match account.move fields by technical name / label keywords.
  static List<String> _moveFieldsMatching(
    Set<String> available,
    Map<String, Map<String, dynamic>> moveMeta, {
    required List<String> hints,
    List<String>? types,
    List<String>? excludeHints,
  }) {
    final scored = <({String key, int score})>[];
    final keys = available.isNotEmpty ? available : moveMeta.keys.toSet();
    for (final key in keys) {
      final lower = key.toLowerCase();
      final meta = moveMeta[key];
      final label = (meta?['string'] ?? '').toString().toLowerCase();
      final type = meta?['type']?.toString();
      if (types != null &&
          type != null &&
          type.isNotEmpty &&
          !types.contains(type)) {
        continue;
      }
      final blob = '$lower $label';
      if (excludeHints != null &&
          excludeHints.any((h) => blob.contains(h))) {
        continue;
      }
      var score = 0;
      for (final hint in hints) {
        if (lower == hint) {
          score += 100;
        } else if (lower.contains(hint)) {
          score += 40;
        }
        if (label.contains(hint)) score += 20;
      }
      if (score > 0) scored.add((key: key, score: score));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    return scored.map((e) => e.key).toList(growable: false);
  }

  /// Known pharmacy invoice header aliases (website / custom modules).
  static const List<String> _doctorFieldCandidates = [
    'doctor_name',
    'doctor',
    'doctor_id',
    'physician_id',
    'physician',
    'physician_name',
    'prescriber_id',
    'prescriber',
    'prescriber_name',
    'dr_name',
    'doc_name',
  ];

  static const List<String> _expenseTextFieldCandidates = [
    'customer_expense',
    'expense',
    'expense_note',
    'expense_text',
    'expenses',
    'expense_description',
    'expense_name',
    'other_expense',
  ];

  static const List<String> _expenseAmtFieldCandidates = [
    'customer_expense_amount',
    'expense_amt',
    'expense_amount',
    'expenses_amt',
    'expense_total',
    'other_charge',
    'other_charges',
    'other_expense_amount',
  ];

  static Future<void> _putCustomerInvoiceDoctorFields({
    required String sessionId,
    required Set<String> available,
    required Map<String, Map<String, dynamic>> moveMeta,
    required Map<String, dynamic> vals,
    required String doctorName,
    int? doctorId,
  }) async {
    // Empty doctor: leave existing Odoo value alone (do not wipe on save).
    if (doctorName.isEmpty && doctorId == null) return;

    bool exists(String key) =>
        available.contains(key) || moveMeta.containsKey(key);
    String? typeOf(String key) => moveMeta[key]?['type']?.toString();

    final keys = <String>{
      ..._moveFieldsMatching(
        available,
        moveMeta,
        hints: const [
          'doctor',
          'physician',
          'prescriber',
          'dr_name',
          'doc_name',
        ],
        types: const ['many2one', 'char', 'text'],
      ),
      for (final key in _doctorFieldCandidates)
        if (exists(key)) key,
    };

    final m2oKeys = <String>[];
    final charKeys = <String>[];
    for (final key in keys) {
      if (!exists(key)) continue;
      final t = typeOf(key);
      if (t == 'many2one') {
        m2oKeys.add(key);
      } else if (t == 'char' || t == 'text') {
        charKeys.add(key);
      } else if (t == null) {
        if (key.endsWith('_id')) {
          m2oKeys.add(key);
        } else {
          charKeys.add(key);
        }
      }
    }

    int? resolved = doctorId;
    if (resolved == null && doctorName.isNotEmpty && m2oKeys.isNotEmpty) {
      final relModels = <String>[];
      for (final key in m2oKeys) {
        final rel = moveMeta[key]?['relation']?.toString().trim();
        if (rel != null && rel.isNotEmpty && !relModels.contains(rel)) {
          relModels.add(rel);
        }
      }
      for (final extra in const [
        'res.partner',
        'pharmacy.doctor',
        'hr.employee',
      ]) {
        if (!relModels.contains(extra)) relModels.add(extra);
      }
      resolved = await findOrCreateNamedRecord(
        sessionId,
        models: relModels,
        name: doctorName,
      );
    }

    if (resolved != null) {
      for (final key in m2oKeys) {
        vals[key] = resolved;
      }
    }

    if (doctorName.isNotEmpty) {
      for (final key in charKeys) {
        vals[key] = doctorName;
      }
      // Char mirror so reopen shows a name even if Many2one resolve failed.
      for (final key in const ['doctor_name', 'doctor', 'physician_name']) {
        if (exists(key) &&
            typeOf(key) != 'many2one' &&
            !vals.containsKey(key)) {
          vals[key] = doctorName;
        }
      }
    }
  }

  static void _putCustomerInvoiceExpenseFields({
    required Set<String> available,
    required Map<String, Map<String, dynamic>> moveMeta,
    required Map<String, dynamic> vals,
    required String expense,
    double? expenseAmt,
  }) {
    // Empty expense: leave existing Odoo values alone.
    if (expense.isEmpty && (expenseAmt == null || expenseAmt == 0)) return;

    bool exists(String key) =>
        available.contains(key) || moveMeta.containsKey(key);
    String? typeOf(String key) => moveMeta[key]?['type']?.toString();

    final textTargets = <String>{
      ..._moveFieldsMatching(
        available,
        moveMeta,
        hints: const ['expense'],
        types: const ['char', 'text'],
        excludeHints: const ['amount', 'amt', 'total', 'percent'],
      ),
      for (final key in _expenseTextFieldCandidates)
        if (exists(key)) key,
    };

    final amountTargets = <String>{
      ..._moveFieldsMatching(
        available,
        moveMeta,
        hints: const [
          'expense_amt',
          'expense_amount',
          'expense amount',
        ],
        types: const ['float', 'monetary', 'integer'],
      ),
      for (final key in _expenseAmtFieldCandidates)
        if (exists(key)) key,
    };

    for (final key in {...available, ...moveMeta.keys}) {
      final lower = key.toLowerCase();
      if (!lower.contains('expense') && !lower.contains('other_charge')) {
        continue;
      }
      final t = typeOf(key);
      if (t == 'float' || t == 'monetary' || t == 'integer') {
        amountTargets.add(key);
      } else if (t == 'char' || t == 'text') {
        if (!lower.contains('amount') && !lower.contains('amt')) {
          textTargets.add(key);
        }
      }
    }

    if (expense.isNotEmpty) {
      for (final key in textTargets) {
        if (!exists(key)) continue;
        final t = typeOf(key);
        if (t == 'float' || t == 'monetary' || t == 'integer') continue;
        vals[key] = expense;
      }
    }

    if (expenseAmt != null && expenseAmt != 0) {
      for (final key in amountTargets) {
        if (!exists(key)) continue;
        final t = typeOf(key);
        if (t == 'char' || t == 'text') continue;
        if (key == 'expense' && (t == null || t == 'char' || t == 'text')) {
          continue;
        }
        vals[key] = expenseAmt;
      }
    }
  }

  /// When fields_get misses custom pharmacy fields, try writing aliases one-by-one.
  static Future<void> _probeWriteDoctorExpenseFields({
    required String sessionId,
    required int invoiceId,
    required String doctorName,
    int? doctorId,
    required String expense,
    double? expenseAmt,
    required Map<String, dynamic> alreadyWritten,
  }) async {
    Future<bool> tryWrite(Map<String, dynamic> chunk) async {
      if (chunk.isEmpty) return false;
      try {
        await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'write',
          args: [
            [invoiceId],
            chunk,
          ],
        );
        if (kDebugMode) {
          debugPrint(
            'updateCustomerInvoiceHeader #$invoiceId probe ok → $chunk',
          );
        }
        return true;
      } catch (e) {
        if (kDebugMode) {
          debugPrint(
            'updateCustomerInvoiceHeader #$invoiceId probe fail $chunk: $e',
          );
        }
        return false;
      }
    }

    final wroteDoctor = alreadyWritten.keys.any((k) {
      final lower = k.toString().toLowerCase();
      return lower.contains('doctor') ||
          lower.contains('physician') ||
          lower.contains('prescriber');
    });
    if (!wroteDoctor && (doctorName.isNotEmpty || doctorId != null)) {
      if (doctorId != null) {
        for (final key in const [
          'doctor_id',
          'doctor',
          'physician_id',
          'prescriber_id',
        ]) {
          if (await tryWrite({key: doctorId})) break;
        }
      }
      if (doctorName.isNotEmpty) {
        // Resolve once for Many2one probes.
        final resolved = doctorId ??
            await findOrCreateNamedRecord(
              sessionId,
              models: const [
                'res.partner',
                'pharmacy.doctor',
                'hr.employee',
              ],
              name: doctorName,
            );
        var ok = false;
        if (resolved != null) {
          for (final key in const [
            'doctor_id',
            'doctor',
            'physician_id',
            'prescriber_id',
          ]) {
            if (await tryWrite({key: resolved})) {
              ok = true;
              break;
            }
          }
        }
        if (!ok) {
          for (final key in const [
            'doctor_name',
            'doctor',
            'physician_name',
            'prescriber_name',
            'dr_name',
            'doc_name',
          ]) {
            if (await tryWrite({key: doctorName})) break;
          }
        }
      }
    }

    final wroteExpenseText = alreadyWritten.keys.any((k) {
      final lower = k.toString().toLowerCase();
      return lower.contains('expense') &&
          !lower.contains('amt') &&
          !lower.contains('amount') &&
          !lower.contains('total') &&
          !lower.contains('charge');
    });
    if (!wroteExpenseText && expense.isNotEmpty) {
      for (final key in _expenseTextFieldCandidates) {
        if (await tryWrite({key: expense})) break;
      }
    }

    final wroteExpenseAmt = alreadyWritten.keys.any((k) {
      final lower = k.toString().toLowerCase();
      return lower.contains('expense') &&
              (lower.contains('amt') ||
                  lower.contains('amount') ||
                  lower.contains('total')) ||
          lower.contains('other_charge');
    });
    if (!wroteExpenseAmt && expenseAmt != null && expenseAmt != 0) {
      for (final key in _expenseAmtFieldCandidates) {
        if (await tryWrite({key: expenseAmt})) break;
      }
    }
  }

  static Future<int?> _findPartnerIdByName(
    String sessionId,
    String name,
  ) async {
    try {
      final result = await callKw(
        sessionId: sessionId,
        model: 'res.partner',
        method: 'name_search',
        args: [name, [], 'ilike', 5],
      );
      if (result is! List || result.isEmpty) return null;
      for (final row in result) {
        if (row is List && row.length >= 2) {
          final label = row[1]?.toString().trim().toLowerCase() ?? '';
          if (label == name.toLowerCase() || label.startsWith(name.toLowerCase())) {
            final id = row[0];
            if (id is int) return id;
            return int.tryParse(id?.toString() ?? '');
          }
        }
      }
      // Fallback: first result.
      final first = result.first;
      if (first is List && first.isNotEmpty) {
        final id = first[0];
        if (id is int) return id;
        return int.tryParse(id?.toString() ?? '');
      }
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('_findPartnerIdByName failed: $e');
      return null;
    }
  }

  static Future<int?> _findRecordIdByName(
    String sessionId,
    String model,
    String name,
  ) async {
    final want = name.trim();
    if (want.isEmpty || model.trim().isEmpty) return null;
    try {
      final result = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'name_search',
        args: [want, [], 'ilike', 8],
      );
      if (result is! List || result.isEmpty) return null;
      for (final row in result) {
        if (row is! List || row.length < 2) continue;
        final label = row[1]?.toString().trim().toLowerCase() ?? '';
        if (label == want.toLowerCase() || label.startsWith(want.toLowerCase())) {
          final id = row[0];
          if (id is int) return id;
          return int.tryParse(id?.toString() ?? '');
        }
      }
      final first = result.first;
      if (first is List && first.isNotEmpty) {
        final id = first[0];
        if (id is int) return id;
        return int.tryParse(id?.toString() ?? '');
      }
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('_findRecordIdByName($model) failed: $e');
      return null;
    }
  }

  /// Load partner names for Customer & Doctor dropdowns.
  static Future<List<String>> searchPartnerNames(
    String sessionId, {
    int limit = 120,
  }) async {
    final names = <String>{};

    Future<void> fromModel(String model) async {
      try {
        final result = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'name_search',
          args: ['', [], 'ilike', limit],
        );
        if (result is! List) return;
        for (final row in result) {
          if (row is List && row.length >= 2) {
            final name = row[1]?.toString().trim() ?? '';
            if (name.isNotEmpty) names.add(name);
          } else if (row is Map) {
            final name = (row['display_name'] ?? row['name'] ?? '')
                .toString()
                .trim();
            if (name.isNotEmpty) names.add(name);
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('name_search $model: $e');
      }
    }

    await fromModel('res.partner');
    await fromModel('pharmacy.customer');

    final sorted = names.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return sorted;
  }

  /// Pharmacy customer rows with address / phone / credit flags for New Bill.
  static Future<List<Map<String, dynamic>>> searchPharmacyCustomers(
    String sessionId, {
    int limit = 5000,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'pharmacy.customer');
      final fields = <String>['id', 'name'];
      for (final f in const [
        'mobile',
        'phone',
        'address',
        'place',
        'credit_limit_amount',
        'credit_limit_days',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.customer',
        method: 'search_read',
        args: const [[]],
        kwargs: {
          'fields': fields,
          'limit': limit,
          'order': 'name asc',
        },
      );
      if (rows is! List) return const [];
      return rows
          .whereType<Map>()
          .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
          .toList(growable: false);
    } catch (e) {
      if (kDebugMode) debugPrint('searchPharmacyCustomers: $e');
      return const [];
    }
  }

  /// Single pharmacy customer details (address, mobile, credit).
  static Future<Map<String, dynamic>?> readPharmacyCustomer(
    String sessionId,
    int customerId,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'pharmacy.customer');
      final fields = <String>['id', 'name', 'mobile', 'address', 'place'];
      for (final f in const [
        'credit_limit_amount',
        'credit_limit_days',
        'credit_limit',
        'available_credit',
        'remaining_credit',
        'credit_balance',
        'outstanding_balance',
        'old_balance',
        'due_amount',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      // Any other credit_* fields the server exposes.
      for (final f in available) {
        if (f.startsWith('credit_') && !fields.contains(f)) fields.add(f);
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.customer',
        method: 'read',
        args: [
          [customerId],
          fields,
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;
      return _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
    } catch (e) {
      if (kDebugMode) debugPrint('readPharmacyCustomer: $e');
      return null;
    }
  }

  /// Credit limit snapshot for Customer Invoice warnings (non-blocking).
  ///
  /// Uses `pharmacy.customer.credit_limit_amount` from the server. Outstanding
  /// is [oldBalance] from the invoice form (`customer_old_balance`) when given.
  static Future<CustomerCreditLimitInfo?> readCustomerCreditLimitInfo(
    String sessionId, {
    int? customerId,
    String? customerName,
    double? oldBalance,
  }) async {
    try {
      Map<String, dynamic>? row;
      if (customerId != null && customerId > 0) {
        row = await readPharmacyCustomer(sessionId, customerId);
      }
      if (row == null && (customerName ?? '').trim().isNotEmpty) {
        final want = customerName!.trim().toLowerCase();
        final list = await searchPharmacyCustomers(sessionId, limit: 80);
        for (final r in list) {
          final n = (r['name'] ?? '').toString().trim().toLowerCase();
          if (n == want) {
            row = r;
            break;
          }
        }
      }
      if (row == null) return null;

      double asD(dynamic v) {
        if (v is num) return v.toDouble();
        return double.tryParse('$v') ?? 0;
      }

      final limit = asD(
        row['credit_limit_amount'] ?? row['credit_limit'],
      );
      final outstanding = oldBalance ??
          asD(
            row['outstanding_balance'] ??
                row['old_balance'] ??
                row['due_amount'] ??
                row['credit_balance'],
          );
      final availableField = asD(
        row['available_credit'] ?? row['remaining_credit'],
      );
      final available = limit > 0
          ? (availableField != 0
              ? availableField
              : (limit - outstanding).clamp(0.0, double.infinity).toDouble())
          : 0.0;

      return CustomerCreditLimitInfo(
        customerId: _asInt(row['id']),
        customerName: (row['name'] ?? '').toString().trim(),
        creditLimit: limit,
        outstanding: outstanding,
        availableCredit: available,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('readCustomerCreditLimitInfo: $e');
      return null;
    }
  }

  /// Website Responsible Person dropdown (`pharmacy.responsible`).
  static Future<List<Map<String, dynamic>>> searchResponsiblePersons(
    String sessionId, {
    int limit = 100,
  }) async {
    try {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.responsible',
        method: 'search_read',
        args: const [[]],
        kwargs: {
          'fields': ['id', 'name', 'display_name'],
          'limit': limit,
          'order': 'name asc',
        },
      );
      if (rows is! List) return const [];
      return rows
          .whereType<Map>()
          .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
          .toList(growable: false);
    } catch (e) {
      if (kDebugMode) debugPrint('searchResponsiblePersons: $e');
      return const [];
    }
  }

  /// Website master dropdown values (potency / group / company / pack / …).
  /// Tries known pharmacy models and returns names in website order.
  static Future<List<String>> searchPharmacyMasterNames(
    String sessionId, {
    required List<String> models,
    int limit = 1000,
    String? nameContains,
  }) async {
    for (final model in models) {
      if (_missingModels.contains(model)) continue;
      try {
        final available = await _modelFields(sessionId, model);
        if (available.isEmpty) {
          _missingModels.add(model);
          continue;
        }

        final fields = <String>['id', 'name', 'display_name'];
        if (available.contains('sequence')) fields.add('sequence');

        final order = available.contains('sequence')
            ? 'sequence asc, id asc'
            : (available.contains('name') ? 'name asc, id asc' : 'id asc');

        final q = (nameContains ?? '').trim();
        // Prefer name_search when filtering — finds TEST* even past the A–B page.
        if (q.isNotEmpty) {
          try {
            final ns = await callKw(
              sessionId: sessionId,
              model: model,
              method: 'name_search',
              args: [q, [], 'ilike', limit.clamp(1, 200)],
            );
            if (ns is List && ns.isNotEmpty) {
              final names = <String>[];
              final seen = <String>{};
              for (final row in ns) {
                String name = '';
                if (row is List && row.length >= 2) {
                  name = row[1]?.toString().trim() ?? '';
                } else if (row is Map) {
                  final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
                  name = (map['display_name'] ?? map['name'] ?? '')
                      .toString()
                      .trim();
                }
                if (name.isEmpty || name == 'false') continue;
                if (seen.add(name.toLowerCase())) names.add(name);
              }
              if (names.isNotEmpty) return names;
            }
          } catch (_) {
            // Fall through to search_read with domain.
          }
        }

        final domain = q.isEmpty
            ? const <dynamic>[]
            : <dynamic>[
                '|',
                ['name', 'ilike', q],
                ['display_name', 'ilike', q],
              ];

        final names = <String>[];
        final seen = <String>{};
        var offset = 0;
        final pageSize = limit > 200 ? 100 : limit;

        while (names.length < limit) {
          final rows = await callKw(
            sessionId: sessionId,
            model: model,
            method: 'search_read',
            args: [domain],
            kwargs: {
              'fields': fields,
              'limit': pageSize,
              'offset': offset,
              'order': order,
            },
          );
          if (rows is! List || rows.isEmpty) break;

          for (final row in rows.whereType<Map>()) {
            final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
            final name = (map['display_name'] ?? map['name'] ?? '')
                .toString()
                .trim();
            if (name.isEmpty || name == 'false') continue;
            final key = name.toLowerCase();
            if (seen.add(key)) names.add(name);
            if (names.length >= limit) break;
          }

          if (rows.length < pageSize) break;
          offset += pageSize;
          if (offset > 5000) break;
        }

        if (names.isNotEmpty) return names;
      } catch (e) {
        _missingModels.add(model);
        if (kDebugMode) debugPrint('searchPharmacyMasterNames $model: $e');
      }
    }
    return const [];
  }

  static Future<List<String>> searchPotencyNames(String sessionId) async {
    final rows = await loadPotencyMasterRows(sessionId);
    return rows
        .map((e) => (e['name'] ?? '').trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  static String? _cachedPotencyModel;
  static List<Map<String, String>>? _cachedPotencyRows;

  /// Full website potency master — always `pharmacy.potency` (Search: Potency).
  static Future<List<Map<String, String>>> loadPotencyMasterRows(
    String sessionId, {
    int pageSize = 100,
  }) async {
    if (_cachedPotencyRows != null && _cachedPotencyRows!.length >= 50) {
      return _cachedPotencyRows!;
    }

    const model = 'pharmacy.potency';
    _missingModels.remove(model);

    // 1) name_search — same API the website many2one uses (fast, complete).
    try {
      final ns = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'name_search',
        args: ['', [], 'ilike', 500],
      );
      if (ns is List && ns.isNotEmpty) {
        final seen = <String>{};
        final rows = <Map<String, String>>[];
        for (final row in ns) {
          if (row is! List || row.length < 2) continue;
          final name = row[1]?.toString().trim() ?? '';
          if (name.isEmpty || name == 'false') continue;
          // Skip wizard-like garbage labels.
          if (name.contains('medicine.potency.search.wizard')) continue;
          if (!seen.add(name.toLowerCase())) continue;
          final entry = <String, String>{'name': name};
          final id = row[0];
          if (id != null) entry['id'] = id.toString();
          rows.add(entry);
        }
        if (rows.length >= 20) {
          _cachedPotencyModel = model;
          _cachedPotencyRows = rows;
          if (kDebugMode) {
            debugPrint('loadPotencyMasterRows name_search → ${rows.length}');
          }
          return rows;
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('pharmacy.potency name_search: $e');
    }

    // 2) search_read fallback (paged) — stop early on network errors.
    try {
      final out = <Map<String, String>>[];
      final seen = <String>{};
      var offset = 0;
      while (offset < 1000) {
        final rows = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'search_read',
          args: const [[]],
          kwargs: {
            'fields': ['id', 'name', 'display_name'],
            'limit': pageSize,
            'offset': offset,
            'order': 'name asc, id asc',
          },
        );
        if (rows is! List || rows.isEmpty) break;
        for (final row in rows.whereType<Map>()) {
          final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
          final name =
              (map['display_name'] ?? map['name'] ?? '').toString().trim();
          if (name.isEmpty || name == 'false') continue;
          if (!seen.add(name.toLowerCase())) continue;
          final entry = <String, String>{'name': name};
          if (map['id'] != null) entry['id'] = map['id'].toString();
          out.add(entry);
        }
        if (rows.length < pageSize) break;
        offset += pageSize;
      }
      // Only cache a complete-ish page walk (avoid locking in ~100 of 222).
      if (out.length >= 150) {
        _cachedPotencyModel = model;
        _cachedPotencyRows = out;
      }
      if (out.isNotEmpty) {
        if (kDebugMode) {
          debugPrint('loadPotencyMasterRows search_read → ${out.length}');
        }
        return out;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('pharmacy.potency search_read: $e');
    }

    // 3) Last resort: distinct potencies already on entry.stock (one page only).
    // Do NOT cache — allow a later retry of name_search to get the full list.
    final fromStock = await _loadPotenciesFromEntryStock(sessionId);
    if (fromStock.isNotEmpty) {
      if (kDebugMode) {
        debugPrint('potency fallback entry.stock count=${fromStock.length}');
      }
      return fromStock;
    }

    if (kDebugMode) debugPrint('loadPotencyMasterRows: empty');
    return const [];
  }

  /// Distinct potency labels (+ sample group/hsn) from pharmacy stock.
  static Future<List<Map<String, String>>> _loadPotenciesFromEntryStock(
    String sessionId,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return const [];

      final fields = <String>['id'];
      for (final f in const [
        'potency_id',
        'pharmacy_group_id',
        'hsn',
        'hsn_code',
        'pharmacy_company_id',
        'packing_id',
        'rack_id',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      if (!fields.contains('potency_id')) return const [];

      final byPotency = <String, Map<String, String>>{};
      // Single larger page — avoid hammering the server.
      final rows = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'search_read',
        args: const [[]],
        kwargs: {
          'fields': fields,
          'limit': 400,
          'offset': 0,
          'order': 'id desc',
        },
      );
      if (rows is! List) return const [];

      for (final row in rows.whereType<Map>()) {
        final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
        final name = (map['potency_id_name'] ?? '').toString().trim();
        if (name.isEmpty || name == 'false') continue;
        final key = name.toLowerCase();
        if (byPotency.containsKey(key)) continue;

        String? pick(List<String> keys) {
          for (final k in keys) {
            final v = map[k];
            if (v == null || v == false) continue;
            final t = v.toString().trim();
            if (t.isNotEmpty && t != 'false') return t;
          }
          return null;
        }

        final entry = <String, String>{'name': name};
        final id = map['potency_id'];
        if (id != null) entry['id'] = id.toString();
        final group = pick(const ['pharmacy_group_id_name']);
        final hsn = pick(const ['hsn', 'hsn_code']);
        final company = pick(const ['pharmacy_company_id_name']);
        final pack = pick(const ['packing_id_name']);
        final rack = pick(const ['rack_id_name', 'rack']);
        if (group != null) entry['group'] = group;
        if (hsn != null) entry['hsn'] = hsn;
        if (company != null) entry['company'] = company;
        if (pack != null) entry['pack'] = pack;
        if (rack != null) entry['rack'] = rack;
        byPotency[key] = entry;
      }

      final list = byPotency.values.toList()
        ..sort((a, b) => (a['name'] ?? '').compareTo(b['name'] ?? ''));
      return list;
    } catch (e) {
      if (kDebugMode) debugPrint('_loadPotenciesFromEntryStock: $e');
      return const [];
    }
  }

  static final Map<String, Map<String, String>> _potencyDefaultsCache = {};

  /// Website defaults when potency is chosen without a product (group / hsn / …).
  ///
  /// Priority matches Odoo website:
  /// 1) `pharmacy.group` ↔ `potency_line_ids` (Group + HSN) — NOT newest stock
  /// 2) `entry.stock` only for company / pack / rack (prefer rows in that group)
  static Future<Map<String, String>> readPotencyRelatedDefaults(
    String sessionId,
    String potencyName, {
    int? potencyId,
  }) async {
    final want = potencyName.trim();
    if (want.isEmpty) return const {};

    final cacheKey = want.toLowerCase();
    final cached = _potencyDefaultsCache[cacheKey];
    if (cached != null && cached.isNotEmpty) {
      return Map<String, String>.from(cached);
    }

    final model = _cachedPotencyModel ?? 'pharmacy.potency';

    // Resolve potency id from cache / master (for stock lookups).
    int? resolvedId = potencyId;
    if (resolvedId == null && _cachedPotencyRows != null) {
      for (final r in _cachedPotencyRows!) {
        if ((r['name'] ?? '').trim().toLowerCase() != cacheKey) continue;
        resolvedId = int.tryParse(r['id'] ?? '');
        break;
      }
    }
    if (resolvedId == null) {
      try {
        final ns = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'name_search',
          args: [want, [], '=', 5],
        );
        if (ns is List) {
          for (final row in ns) {
            if (row is! List || row.length < 2) continue;
            final label = row[1]?.toString().trim() ?? '';
            if (label.toLowerCase() != want.toLowerCase()) continue;
            final id = row[0];
            resolvedId = id is int ? id : int.tryParse(id?.toString() ?? '');
            break;
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('resolve potency id: $e');
      }
    }

    final defaults = <String, String>{};

    // 1) Website source of truth: pharmacy.group linked to this potency.
    final fromGroup = await _defaultsFromPharmacyGroupPotencyLink(
      sessionId,
      want,
      potencyId: resolvedId,
    );
    if (fromGroup.isNotEmpty) {
      defaults.addAll(fromGroup);
    }

    // 1b) Homeopathy decimal potencies (0/1, 0/16, …) default to DIL on website
    // when no explicit potency-line row exists yet.
    if ((defaults['group'] ?? '').isEmpty &&
        RegExp(r'^\d+\s*/\s*\d+$').hasMatch(want)) {
      try {
        final dil = await callKw(
          sessionId: sessionId,
          model: 'pharmacy.group',
          method: 'search_read',
          args: [
            [
              '|',
              ['name', '=', 'DIL'],
              ['name', 'ilike', 'DIL'],
            ],
          ],
          kwargs: {
            'fields': ['id', 'name', 'hsn'],
            'limit': 5,
            'order': 'name asc',
          },
        );
        if (dil is List) {
          for (final row in dil.whereType<Map>()) {
            final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
            final name = (map['name'] ?? '').toString().trim();
            if (name.toUpperCase() != 'DIL') continue;
            defaults['group'] = name;
            final hsn = (map['hsn'] ?? '').toString().trim();
            if (hsn.isNotEmpty && hsn != 'false') defaults['hsn'] = hsn;
            if (kDebugMode) {
              debugPrint('potency decimal→DIL fallback "$want" → $defaults');
            }
            break;
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('DIL fallback: $e');
      }
    }

    // 2) entry.stock: fill company/pack/rack; only fill group/hsn if link missing.
    // Prefer stock rows whose group matches the website group (e.g. DIL not LM).
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isNotEmpty && available.contains('potency_id')) {
        final fields = <String>['id', 'potency_id'];
        for (final f in const [
          'pharmacy_group_id',
          'group_id',
          'group',
          'hsn',
          'hsn_code',
          'gst',
          'gst_percent',
          'tax_percent',
          'pharmacy_company_id',
          'company_id',
          'packing_id',
          'pack_id',
          'rack',
          'rack_id',
        ]) {
          if (available.contains(f)) fields.add(f);
        }

        // Match by id OR by potency name (duplicate potency ids exist).
        final List<dynamic> stockDomain;
        if (resolvedId != null) {
          stockDomain = [
            '|',
            ['potency_id', '=', resolvedId],
            ['potency_id.name', '=', want],
          ];
        } else {
          stockDomain = [
            ['potency_id.name', '=', want],
          ];
        }

        final wantGroup = (defaults['group'] ?? '').trim().toLowerCase();
        Map<String, String>? best;
        var bestScore = -1;
        final groupCounts = <String, int>{};
        final groupSamples = <String, Map<String, String>>{};

        final found = await callKw(
          sessionId: sessionId,
          model: 'entry.stock',
          method: 'search_read',
          args: [stockDomain],
          kwargs: {
            'fields': fields,
            'limit': 80,
            'order': 'id desc',
          },
        );

        if (found is List && found.isNotEmpty) {
          for (final row in found.whereType<Map>()) {
            final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
            String? pick(List<String> keys) {
              for (final k in keys) {
                final v = map[k];
                if (v == null || v == false) continue;
                final t = v.toString().trim();
                if (t.isNotEmpty && t != 'false') return t;
              }
              return null;
            }

            final entry = <String, String>{};
            final group = pick(const [
              'pharmacy_group_id_name',
              'group_id_name',
              'group',
            ]);
            final hsn = pick(const ['hsn', 'hsn_code']);
            final company = pick(const [
              'pharmacy_company_id_name',
              'company_id_name',
            ]);
            final pack = pick(const ['packing_id_name', 'pack_id_name']);
            final rack = pick(const ['rack', 'rack_id_name']);
            if (group != null) entry['group'] = group;
            if (hsn != null) entry['hsn'] = hsn;
            final taxRaw =
                map['gst'] ?? map['gst_percent'] ?? map['tax_percent'];
            if (taxRaw is num && taxRaw > 0) {
              final n = taxRaw.toDouble();
              entry['tax'] = n == n.roundToDouble()
                  ? n.toInt().toString()
                  : n.toStringAsFixed(2);
            } else if (taxRaw != null && taxRaw != false) {
              final n = double.tryParse('$taxRaw');
              if (n != null && n > 0) {
                entry['tax'] = n == n.roundToDouble()
                    ? n.toInt().toString()
                    : n.toStringAsFixed(2);
              }
            }
            if (company != null) entry['company'] = company;
            if (pack != null) entry['pack'] = pack;
            if (rack != null) entry['rack'] = rack;
            if (entry.isEmpty) continue;

            if (group != null) {
              final gk = group.toLowerCase();
              groupCounts[gk] = (groupCounts[gk] ?? 0) + 1;
              groupSamples.putIfAbsent(
                gk,
                () => Map<String, String>.from(entry),
              );
            }

            var score = 0;
            if (wantGroup.isNotEmpty &&
                (group ?? '').toLowerCase() == wantGroup) {
              score += 100;
            } else if (wantGroup.isNotEmpty) {
              score -= 50;
            }
            if ((entry['company'] ?? '').isNotEmpty) score += 2;
            if ((entry['pack'] ?? '').isNotEmpty) score += 2;
            if ((entry['rack'] ?? '').isNotEmpty) score += 1;
            if ((entry['hsn'] ?? '').isNotEmpty) score += 1;

            if (score > bestScore) {
              bestScore = score;
              best = entry;
            }
          }
        }

        // If website group unknown, use most common stock group (not newest).
        if (wantGroup.isEmpty && groupCounts.isNotEmpty) {
          var modeKey = '';
          var modeCount = -1;
          groupCounts.forEach((k, c) {
            if (c > modeCount) {
              modeCount = c;
              modeKey = k;
            }
          });
          // Prefer DIL-style over "LM potency" when counts are close.
          final preferred = _pickPreferredGroupDefaults([
            for (final e in groupSamples.entries)
              {'group': e.value['group'] ?? e.key, ...e.value},
          ]);
          if (preferred != null) {
            best = preferred;
          } else {
            best = groupSamples[modeKey];
          }
          if (kDebugMode) {
            debugPrint(
              'potency stock mode group="${best?['group']}" counts=$groupCounts',
            );
          }
        }

        if (best != null && best.isNotEmpty) {
          // When website group is known, only take stock extras from matching rows.
          final bestGroup = (best['group'] ?? '').trim().toLowerCase();
          final groupOk =
              wantGroup.isEmpty || bestGroup.isEmpty || bestGroup == wantGroup;

          if ((defaults['group'] ?? '').isEmpty &&
              (best['group'] ?? '').isNotEmpty) {
            defaults['group'] = best['group']!;
          }
          if ((defaults['hsn'] ?? '').isEmpty &&
              (best['hsn'] ?? '').isNotEmpty &&
              groupOk) {
            defaults['hsn'] = best['hsn']!;
          }
          if ((defaults['tax'] ?? '').isEmpty &&
              (best['tax'] ?? '').isNotEmpty &&
              groupOk) {
            defaults['tax'] = best['tax']!;
          }
          if (groupOk) {
            for (final key in const ['company', 'pack', 'rack']) {
              if ((defaults[key] ?? '').isEmpty &&
                  (best[key] ?? '').isNotEmpty) {
                defaults[key] = best[key]!;
              }
            }
          }
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('readPotencyRelatedDefaults stock: $e');
    }

    // Fill HSN from group master if still missing.
    if (defaults.isNotEmpty) {
      await _fillHsnFromPharmacyGroup(
        sessionId,
        defaults,
        potencyName: want,
        potencyId: resolvedId,
      );
    }

    if (defaults.isNotEmpty) {
      if (kDebugMode) {
        debugPrint('potency defaults "$want" id=$resolvedId → $defaults');
      }
      _potencyDefaultsCache[cacheKey] = Map<String, String>.from(defaults);
      return defaults;
    }

    if (kDebugMode) {
      debugPrint('No potency defaults for "$want" id=$resolvedId');
    }
    return const {};
  }

  /// Fill missing HSN / tax from `pharmacy.group` (website stores HSN + tax on group).
  ///
  /// Odoo rejects the whole `search_read` if any requested field is invalid —
  /// this server exposes `hsn` + `tax`, not `tax_percent`.
  static Future<void> _fillHsnFromPharmacyGroup(
    String sessionId,
    Map<String, String> defaults, {
    required String potencyName,
    int? potencyId,
  }) async {
    final needHsn = (defaults['hsn'] ?? '').trim().isEmpty;
    final needTax = (defaults['tax'] ?? '').trim().isEmpty;
    if (!needHsn && !needTax) return;
    final groupName = (defaults['group'] ?? '').trim();
    if (groupName.isEmpty) return;
    try {
      final available = await _modelFields(sessionId, 'pharmacy.group');
      if (available.isEmpty) return;
      final fields = <String>['id', 'name'];
      for (final f in const [
        'display_name',
        'hsn',
        'tax',
        'tax_percent',
        'gst',
        'gst_percent',
        'type',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final canHsn = fields.contains('hsn');
      final canTax = fields.any(
        (f) => f == 'tax' || f == 'tax_percent' || f.contains('gst'),
      );
      if (!(needHsn && canHsn) && !(needTax && canTax)) return;
      final found = await callKw(
        sessionId: sessionId,
        model: 'pharmacy.group',
        method: 'search_read',
        args: [
          [
            '|',
            ['name', '=', groupName],
            ['display_name', '=', groupName],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': 3,
        },
      );
      if (found is! List || found.isEmpty) return;
      for (final row in found.whereType<Map>()) {
        final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
        if (needHsn && (defaults['hsn'] ?? '').trim().isEmpty) {
          final hsn = (map['hsn'] ?? '').toString().trim();
          if (hsn.isNotEmpty && hsn != 'false') {
            defaults['hsn'] = hsn;
          }
        }
        if (needTax) {
          _applyTaxFromGroupMap(defaults, map);
        }
        final hsnOk = !needHsn || (defaults['hsn'] ?? '').trim().isNotEmpty;
        final taxOk = !needTax || (defaults['tax'] ?? '').trim().isNotEmpty;
        if (hsnOk && taxOk) return;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('_fillHsnFromPharmacyGroup: $e');
    }
  }

  /// Map pharmacy.group tax/gst fields into potency defaults.
  /// Prefer `tax` (this Odoo schema) before legacy `tax_percent`.
  static void _applyTaxFromGroupMap(
    Map<String, String> defaults,
    Map<String, dynamic> map,
  ) {
    if ((defaults['tax'] ?? '').trim().isNotEmpty) return;
    for (final key in const [
      'tax',
      'tax_percent',
      'gst_percent',
      'gst',
    ]) {
      final raw = map[key];
      if (raw == null || raw == false) continue;
      final n = raw is num ? raw.toDouble() : double.tryParse('$raw');
      if (n != null && n > 0) {
        defaults['tax'] = n == n.roundToDouble()
            ? n.toInt().toString()
            : n.toStringAsFixed(2);
        return;
      }
    }
    final type = (map['type'] ?? '').toString().trim();
    if (type.isNotEmpty && type != 'false') {
      final n = double.tryParse(type.replaceAll('%', '').trim());
      if (n != null && n > 0) {
        defaults['tax'] = n == n.roundToDouble()
            ? n.toInt().toString()
            : n.toStringAsFixed(2);
      }
    }
  }

  static final Map<String, Map<String, Map<String, dynamic>>> _fieldsMetaCache =
      {};

  /// True when Odoo rejects the model (`KeyError`, or Flutter wraps as
  /// `Exception: pharmacy.medicine.company`).
  static bool _isMissingModelError(String model, Object error) {
    final msg = error.toString().trim();
    final lower = msg.toLowerCase();
    if (lower.contains('keyerror') || lower.contains('does not exist')) {
      return true;
    }
    final bare = 'exception: ${model.toLowerCase()}';
    return lower == bare || lower.startsWith('$bare\n');
  }

  /// fields_get with type + relation (for one2many / many2one discovery).
  static Future<Map<String, Map<String, dynamic>>> _fieldsMeta(
    String sessionId,
    String model,
  ) async {
    if (_missingModels.contains(model)) {
      return const <String, Map<String, dynamic>>{};
    }
    final cached = _fieldsMetaCache[model];
    if (cached != null) return cached;
    try {
      final result = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'fields_get',
        args: const [],
        kwargs: const {
          'attributes': ['type', 'string', 'relation'],
        },
      );
      if (result is Map) {
        final out = <String, Map<String, dynamic>>{};
        for (final e in result.entries) {
          final v = e.value;
          if (v is Map) {
            out[e.key.toString()] = Map<String, dynamic>.from(v);
          }
        }
        _fieldsMetaCache[model] = out;
        // Keep name set cache in sync.
        _fieldsCache[model] = out.keys.toSet();
        return out;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('fields_meta $model: $e');
      if (_isMissingModelError(model, e)) {
        _missingModels.add(model);
      }
    }
    return const <String, Map<String, dynamic>>{};
  }

  /// Pick the best group row (prefer DIL-style medicine groups over "LM potency").
  static Map<String, String>? _pickPreferredGroupDefaults(
    List<Map<String, String>> candidates,
  ) {
    if (candidates.isEmpty) return null;
    Map<String, String>? preferred;
    for (final out in candidates) {
      final group = (out['group'] ?? '').trim();
      if (group.isEmpty) continue;
      final gLower = group.toLowerCase();
      final looksLikeMedicineGroup = gLower == 'dil' ||
          gLower.startsWith('dil') ||
          gLower.contains('biochem') ||
          gLower.contains('bio chem') ||
          gLower.contains('bio combination') ||
          gLower.contains('tablet') ||
          gLower.contains('mother') ||
          gLower.contains('cosmetic');
      final looksLikePersonOrMisc = gLower.contains('potency') ||
          gLower.contains('james') ||
          gLower.startsWith('lm ') ||
          gLower == 'lm';
      if (looksLikeMedicineGroup && !looksLikePersonOrMisc) {
        return out;
      }
      if (preferred == null &&
          group.length <= 16 &&
          !looksLikePersonOrMisc) {
        preferred = out;
      }
    }
    return preferred ?? candidates.first;
  }

  /// Group + HSN via pharmacy.group potency lines (website linkage).
  ///
  /// Does NOT use dotted domains like `potency_line_ids.potency_id.name`
  /// — those fail because `pharmacy.potency.line` has no `potency_id`.
  static Future<Map<String, String>> _defaultsFromPharmacyGroupPotencyLink(
    String sessionId,
    String potencyName, {
    int? potencyId,
  }) async {
    try {
      final groupMeta = await _fieldsMeta(sessionId, 'pharmacy.group');
      final lineModels = <String>{};
      for (final key in const [
        'potency_line_ids',
        'group_line_ids',
        'potency_ids',
      ]) {
        final rel = groupMeta[key]?['relation']?.toString().trim();
        if (rel != null && rel.isNotEmpty) lineModels.add(rel);
      }
      // Known Odoo pharmacy line model from server error messages.
      lineModels.add('pharmacy.potency.line');

      final candidates = <Map<String, String>>[];

      for (final lineModel in lineModels) {
        final lineMeta = await _fieldsMeta(sessionId, lineModel);
        if (lineMeta.isEmpty) continue;

        // Parent group field on the line.
        String? groupField;
        for (final e in lineMeta.entries) {
          if (e.value['type']?.toString() != 'many2one') continue;
          final rel = e.value['relation']?.toString() ?? '';
          if (rel == 'pharmacy.group' || e.key.contains('group')) {
            groupField = e.key;
            break;
          }
        }
        groupField ??= lineMeta.containsKey('group_id')
            ? 'group_id'
            : (lineMeta.containsKey('pharmacy_group_id')
                ? 'pharmacy_group_id'
                : null);

        // Potency reference on the line (many2one or char — NOT always potency_id).
        final potencyM2o = <String>[];
        final potencyChar = <String>[];
        for (final e in lineMeta.entries) {
          final type = e.value['type']?.toString() ?? '';
          final rel = e.value['relation']?.toString() ?? '';
          final key = e.key;
          final keyL = key.toLowerCase();
          if (type == 'many2one' &&
              (rel.contains('potency') || keyL.contains('potency'))) {
            potencyM2o.add(key);
          } else if ((type == 'char' || type == 'text') &&
              (keyL.contains('potency') ||
                  key == 'name' ||
                  key == 'display_name')) {
            potencyChar.add(key);
          }
        }
        // Prefer explicit potency fields over generic name.
        potencyChar.sort((a, b) {
          int rank(String k) {
            final l = k.toLowerCase();
            if (l.contains('potency')) return 0;
            if (l == 'name') return 1;
            return 2;
          }
          return rank(a).compareTo(rank(b));
        });

        if (kDebugMode) {
          debugPrint(
            'potency-line $lineModel groupField=$groupField '
            'm2o=$potencyM2o char=$potencyChar',
          );
        }

        final readFields = <String>{'id'};
        if (groupField != null) readFields.add(groupField);
        readFields.addAll(potencyM2o);
        readFields.addAll(potencyChar.take(3));
        if (lineMeta.containsKey('name')) readFields.add('name');
        if (lineMeta.containsKey('display_name')) {
          readFields.add('display_name');
        }

        final domains = <List<dynamic>>[];
        for (final f in potencyM2o) {
          if (potencyId != null) {
            domains.add([
              [f, '=', potencyId],
            ]);
          }
          domains.add([
            ['$f.name', '=', potencyName],
          ]);
        }
        for (final f in potencyChar) {
          domains.add([
            [f, '=', potencyName],
          ]);
          domains.add([
            [f, 'ilike', potencyName],
          ]);
        }
        // Last resort: name / display_name on the line.
        if (lineMeta.containsKey('name') &&
            !potencyChar.contains('name')) {
          domains.add([
            ['name', '=', potencyName],
          ]);
        }

        for (final domain in domains) {
          List? found;
          try {
            found = await callKw(
              sessionId: sessionId,
              model: lineModel,
              method: 'search_read',
              args: [domain],
              kwargs: {
                'fields': readFields.toList(),
                'limit': 40,
              },
            ) as List?;
          } catch (e) {
            if (kDebugMode) {
              debugPrint('potency-line search $lineModel $domain: $e');
            }
            continue;
          }
          if (found == null || found.isEmpty) continue;

          for (final row in found.whereType<Map>()) {
            final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
            String? groupName;
            if (groupField != null) {
              groupName = (map['${groupField}_name'] ?? map[groupField])
                  ?.toString()
                  .trim();
            }
            // Some lines store only group id — resolve name/hsn next.
            int? groupId;
            if (groupField != null) {
              final raw = map[groupField];
              if (raw is int) {
                groupId = raw;
              } else {
                groupId = int.tryParse(raw?.toString() ?? '');
              }
            }

            if ((groupName == null ||
                    groupName.isEmpty ||
                    groupName == 'false') &&
                groupId != null) {
              try {
                final gRows = await callKw(
                  sessionId: sessionId,
                  model: 'pharmacy.group',
                  method: 'read',
                  args: [
                    [groupId],
                    ['id', 'name', 'display_name', 'hsn', 'type'],
                  ],
                );
                if (gRows is List && gRows.isNotEmpty) {
                  final g = _normalizeOdooMap(
                    Map<String, dynamic>.from(gRows.first as Map),
                  );
                  groupName =
                      (g['name'] ?? g['display_name'] ?? '').toString().trim();
                  final hsn = (g['hsn'] ?? '').toString().trim();
                  if (groupName.isNotEmpty && groupName != 'false') {
                    final out = <String, String>{'group': groupName};
                    if (hsn.isNotEmpty && hsn != 'false') out['hsn'] = hsn;
                    candidates.add(out);
                  }
                  continue;
                }
              } catch (_) {}
            }

            if (groupName == null ||
                groupName.isEmpty ||
                groupName == 'false') {
              continue;
            }
            final out = <String, String>{'group': groupName};
            // HSN may live on the group, not the line — filled later.
            candidates.add(out);
          }

          if (candidates.isNotEmpty) break;
        }
        if (candidates.isNotEmpty) break;
      }

      // Enrich HSN from pharmacy.group for each candidate, then pick preferred.
      final enriched = <Map<String, String>>[];
      for (final c in candidates) {
        final copy = Map<String, String>.from(c);
        await _fillHsnFromPharmacyGroup(
          sessionId,
          copy,
          potencyName: potencyName,
          potencyId: potencyId,
        );
        enriched.add(copy);
      }

      final chosen = _pickPreferredGroupDefaults(enriched);
      if (chosen != null) {
        if (kDebugMode) {
          debugPrint('potency group-link "$potencyName" → $chosen');
        }
        return chosen;
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('_defaultsFromPharmacyGroupPotencyLink: $e');
      }
    }
    return const {};
  }

  static Future<List<String>> searchGroupNames(String sessionId) {
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.group',
      ],
    );
  }

  static Future<List<String>> searchCompanyNames(String sessionId) {
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.company',
      ],
      limit: 5000,
    );
  }

  /// Discount % configured on pharmacy.company (when present).
  static Future<double?> fetchCompanyDiscount(
    String sessionId,
    String companyName,
  ) {
    return _fetchMasterNamedDiscount(
      sessionId,
      name: companyName,
      models: const ['pharmacy.company'],
    );
  }

  /// Discount % configured on pharmacy.group (when present).
  static Future<double?> fetchGroupDiscount(
    String sessionId,
    String groupName,
  ) {
    return _fetchMasterNamedDiscount(
      sessionId,
      name: groupName,
      models: const [
        'pharmacy.group',
      ],
    );
  }

  static Future<double?> _fetchMasterNamedDiscount(
    String sessionId, {
    required String name,
    required List<String> models,
  }) async {
    final want = name.trim();
    if (want.isEmpty) return null;
    const discountFields = <String>[
      'discount',
      'discount_percent',
      'discount_percentage',
      'dis',
      'dis_percent',
      'cus_dis',
      'percentage',
    ];
    for (final model in models) {
      try {
        final available = await _modelFields(sessionId, model);
        if (available.isEmpty) continue;
        final fields = <String>['id', 'name', 'display_name'];
        for (final f in discountFields) {
          if (available.contains(f)) fields.add(f);
        }
        if (fields.length <= 3) continue;

        final rows = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'search_read',
          args: [
            [
              '|',
              ['name', '=', want],
              ['name', 'ilike', want],
            ],
          ],
          kwargs: {
            'fields': fields,
            'limit': 8,
            'order': 'name asc',
          },
        );
        if (rows is! List || rows.isEmpty) continue;

        Map<String, dynamic>? exact;
        Map<String, dynamic>? soft;
        for (final raw in rows.whereType<Map>()) {
          final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
          final n = (map['name'] ?? map['display_name'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
          if (n == want.toLowerCase()) {
            exact = map;
            break;
          }
          soft ??= map;
        }
        final chosen = exact ?? soft;
        if (chosen == null) continue;
        for (final f in discountFields) {
          final raw = chosen[f];
          if (raw == null || raw == false) continue;
          final v = raw is num
              ? raw.toDouble()
              : double.tryParse(raw.toString().replaceAll(',', ''));
          if (v != null && v > 0) return v;
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('_fetchMasterNamedDiscount($model "$want"): $e');
        }
      }
    }
    return null;
  }

  static Future<List<String>> searchPackingNames(String sessionId) {
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.packing',
        'pharmacy.pack',
        'product.packing',
      ],
      limit: 5000,
    );
  }

  /// Website Discount Category (`cus.discount` → account.move.discount_category_id).
  static Future<List<Map<String, dynamic>>> searchCustomerDiscounts(
    String sessionId, {
    int limit = 100,
  }) async {
    try {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'cus.discount',
        method: 'search_read',
        args: const [[]],
        kwargs: {
          'fields': [
            'id',
            'cus_dis',
            'display_name',
            'discount_type',
            'percentage',
          ],
          'limit': limit,
          'order': 'id asc',
        },
      );
      if (rows is! List) return const [];
      return rows
          .whereType<Map>()
          .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
          .toList(growable: false);
    } catch (e) {
      if (kDebugMode) debugPrint('searchCustomerDiscounts: $e');
      return const [];
    }
  }

  /// Cached discovery: pharmacy.customer → cus.discount many2one field name.
  static String? _customerPriceCategoryField;
  static String? _cusDiscountLinesField;
  static String? _cusDiscountLineModel;
  /// Per line-model field map (company/group/potency/packing/discount).
  static final Map<String, Map<String, String>> _cusDiscountLineFieldMaps = {};
  static Map<String, String>? _cusDiscountLineFieldMap;

  /// Price Category (A/B/…) + Group Discount rules for a pharmacy customer.
  ///
  /// Matches the website form: customer has a Price Category; that category
  /// holds Group Discount lines (Company / Group / Potency / Packing → %).
  static Future<CustomerPriceCategoryInfo?> readCustomerPriceCategory(
    String sessionId, {
    int? customerId,
    String? customerName,
  }) async {
    try {
      final catField = await _discoverCustomerPriceCategoryField(sessionId);
      if (catField == null) return null;

      Map<String, dynamic>? cust;
      if (customerId != null && customerId > 0) {
        final available = await _modelFields(sessionId, 'pharmacy.customer');
        final fields = <String>['id', 'name', catField];
        if (available.contains('display_name')) fields.add('display_name');
        final rows = await callKw(
          sessionId: sessionId,
          model: 'pharmacy.customer',
          method: 'read',
          args: [
            [customerId],
            fields,
          ],
        );
        if (rows is List && rows.isNotEmpty && rows.first is Map) {
          cust = _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
        }
      }
      if (cust == null && (customerName ?? '').trim().isNotEmpty) {
        final want = customerName!.trim();
        final rows = await callKw(
          sessionId: sessionId,
          model: 'pharmacy.customer',
          method: 'search_read',
          args: [
            [
              ['name', '=', want],
            ],
          ],
          kwargs: {
            'fields': ['id', 'name', catField],
            'limit': 1,
          },
        );
        if (rows is List && rows.isNotEmpty && rows.first is Map) {
          cust = _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
        }
      }
      if (cust == null) return null;

      final catIdRaw = cust[catField];
      final catId = catIdRaw is int
          ? catIdRaw
          : int.tryParse(catIdRaw?.toString() ?? '');
      if (catId == null || catId <= 0) return null;

      final catName = (cust['${catField}_name'] ?? '').toString().trim();
      return readPriceCategoryInfo(sessionId, catId, fallbackName: catName);
    } catch (e) {
      if (kDebugMode) debugPrint('readCustomerPriceCategory: $e');
      return null;
    }
  }

  /// Load a Price Category (`cus.discount`) and its Group Discount lines.
  static Future<CustomerPriceCategoryInfo?> readPriceCategoryInfo(
    String sessionId,
    int categoryId, {
    String? fallbackName,
  }) async {
    if (categoryId <= 0) return null;
    try {
      final available = await _modelFields(sessionId, 'cus.discount');
      final fields = <String>['id'];
      for (final f in const [
        'cus_dis',
        'name',
        'display_name',
        'discount_type',
        'percentage',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final linesField = await _discoverCusDiscountLinesField(sessionId);
      if (linesField != null && available.contains(linesField)) {
        fields.add(linesField);
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: 'cus.discount',
        method: 'read',
        args: [
          [categoryId],
          fields,
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));

      final name = (map['cus_dis'] ??
              map['display_name'] ??
              map['name'] ??
              fallbackName ??
              '')
          .toString()
          .trim();
      final type = (map['discount_type'] ?? 'percentage')
          .toString()
          .trim()
          .toLowerCase();
      final rateRaw = map['percentage'];
      final rate = rateRaw is num
          ? rateRaw.toDouble()
          : double.tryParse('$rateRaw');

      final rules = await _readGroupDiscountRules(
        sessionId,
        categoryId: categoryId,
        categoryRow: map,
        linesField: linesField,
      );

      return CustomerPriceCategoryInfo(
        categoryId: categoryId,
        categoryName: name.isEmpty ? (fallbackName ?? 'Category') : name,
        discountType: type.contains('amount') ? 'amount' : 'percentage',
        headerPercentage: rate,
        groupRules: rules,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('readPriceCategoryInfo #$categoryId: $e');
      return null;
    }
  }

  static Future<String?> _discoverCustomerPriceCategoryField(
    String sessionId,
  ) async {
    if (_customerPriceCategoryField != null) {
      return _customerPriceCategoryField;
    }
    final meta = await _fieldsMeta(sessionId, 'pharmacy.customer');
    if (meta.isEmpty) return null;

    String? best;
    var bestScore = -1;
    for (final e in meta.entries) {
      final info = e.value;
      final type = (info['type'] ?? '').toString();
      if (type != 'many2one') continue;
      final rel = (info['relation'] ?? '').toString();
      final name = e.key;
      final label = (info['string'] ?? '').toString().toLowerCase();
      final blob = '$name $label $rel'.toLowerCase();
      var score = 0;
      if (rel == 'cus.discount') score += 100;
      if (name.contains('discount_category')) score += 50;
      if (name.contains('price_category')) score += 50;
      if (name.contains('cus_discount') || name.contains('cus_dis')) score += 40;
      if (label.contains('price category') || label.contains('discount category')) {
        score += 30;
      }
      if (blob.contains('discount') && blob.contains('categor')) score += 20;
      if (score > bestScore) {
        bestScore = score;
        best = name;
      }
    }
    if (best != null && bestScore >= 40) {
      _customerPriceCategoryField = best;
      if (kDebugMode) {
        debugPrint('pharmacy.customer price category field: $best');
      }
      return best;
    }
    return null;
  }

  static Future<String?> _discoverCusDiscountLinesField(String sessionId) async {
    if (_cusDiscountLinesField != null) return _cusDiscountLinesField;
    final meta = await _fieldsMeta(sessionId, 'cus.discount');
    if (meta.isEmpty) return null;

    String? best;
    var bestScore = -1;
    for (final e in meta.entries) {
      final info = e.value;
      final type = (info['type'] ?? '').toString();
      if (type != 'one2many') continue;
      final name = e.key;
      final label = (info['string'] ?? '').toString().toLowerCase();
      final rel = (info['relation'] ?? '').toString();
      final blob = '$name $label $rel'.toLowerCase();
      var score = 0;
      if (label.contains('group discount')) score += 100;
      if (name.contains('group_discount')) score += 80;
      if (blob.contains('group') && blob.contains('discount')) score += 40;
      if (name.contains('line') && blob.contains('discount')) score += 20;
      if (score > bestScore) {
        bestScore = score;
        best = name;
        _cusDiscountLineModel = rel.isNotEmpty ? rel : _cusDiscountLineModel;
      }
    }
    if (best != null && bestScore >= 20) {
      _cusDiscountLinesField = best;
      final rel = meta[best]?['relation']?.toString();
      if (rel != null && rel.isNotEmpty) _cusDiscountLineModel = rel;
      if (kDebugMode) {
        debugPrint(
          'cus.discount lines field=$best model=$_cusDiscountLineModel',
        );
      }
      return best;
    }
    return null;
  }

  static Future<Map<String, String>> _discoverGroupDiscountLineFields(
    String sessionId,
    String lineModel,
  ) async {
    final perModel = _cusDiscountLineFieldMaps[lineModel];
    if (perModel != null && perModel.isNotEmpty) return perModel;
    final cached = _cusDiscountLineFieldMap;
    if (cached != null &&
        cached.isNotEmpty &&
        _cusDiscountLineModel == lineModel) {
      return cached;
    }

    final meta = await _fieldsMeta(sessionId, lineModel);
    final map = <String, String>{};

    String? pick({
      required List<String> preferNames,
      required List<String> labelHints,
      required List<String> types,
    }) {
      String? best;
      var bestScore = -1;
      for (final e in meta.entries) {
        final type = (e.value['type'] ?? '').toString();
        if (!types.contains(type)) continue;
        final name = e.key.toLowerCase();
        final label = (e.value['string'] ?? '').toString().toLowerCase();
        var score = 0;
        for (final p in preferNames) {
          if (name == p || name.endsWith('_$p') || name.contains(p)) {
            score += 50;
          }
        }
        for (final h in labelHints) {
          if (label == h || label.contains(h)) score += 30;
        }
        if (score > bestScore) {
          bestScore = score;
          best = e.key;
        }
      }
      return bestScore >= 30 ? best : null;
    }

    final company = pick(
      preferNames: const [
        'company_id',
        'pharmacy_company_id',
        'company',
      ],
      labelHints: const ['company'],
      types: const ['many2one', 'char'],
    );
    final group = pick(
      preferNames: const [
        'group_id',
        'pharmacy_group_id',
        'group',
      ],
      labelHints: const ['group'],
      types: const ['many2one', 'char'],
    );
    final potency = pick(
      preferNames: const ['potency_id', 'potency'],
      labelHints: const ['potency'],
      types: const ['many2one', 'char'],
    );
    final packing = pick(
      preferNames: const [
        'packing_id',
        'pack_id',
        'packing',
        'pack',
      ],
      labelHints: const ['packing', 'pack'],
      types: const ['many2one', 'char'],
    );
    final discount = pick(
      preferNames: const [
        'discount',
        'discount_percent',
        'discount_percentage',
        'percentage',
        'dis',
      ],
      labelHints: const ['discount'],
      types: const ['float', 'monetary', 'integer', 'char'],
    );

    if (company != null) map['company'] = company;
    if (group != null) map['group'] = group;
    if (potency != null) map['potency'] = potency;
    if (packing != null) map['packing'] = packing;
    if (discount != null) map['discount'] = discount;

    _cusDiscountLineFieldMaps[lineModel] = map;
    _cusDiscountLineFieldMap = map;
    _cusDiscountLineModel ??= lineModel;
    if (kDebugMode) debugPrint('group discount line fields ($lineModel): $map');
    return map;
  }

  static Future<List<PriceCategoryGroupDiscountRule>> _readGroupDiscountRules(
    String sessionId, {
    required int categoryId,
    required Map<String, dynamic> categoryRow,
    required String? linesField,
  }) async {
    // Path 1: one2many / child lines hanging off cus.discount (older layouts).
    final fromCus = await _readGroupDiscountRulesFromLineModel(
      sessionId,
      categoryId: categoryId,
      categoryRow: categoryRow,
      linesField: linesField,
      lineModel: _cusDiscountLineModel,
    );
    if (fromCus.isNotEmpty) return fromCus;

    // Path 2: website menu Inventory → Customer Group Discount
    // (model `customer.group.discount` with Price Category = A/B/…).
    final fromStandalone = await _readRulesFromCustomerGroupDiscount(
      sessionId,
      categoryId,
    );
    if (kDebugMode) {
      debugPrint(
        'price category #$categoryId group discount rules='
        '${fromStandalone.length} (via customer.group.discount)',
      );
    }
    return fromStandalone;
  }

  static Future<List<PriceCategoryGroupDiscountRule>>
      _readGroupDiscountRulesFromLineModel(
    String sessionId, {
    required int categoryId,
    required Map<String, dynamic> categoryRow,
    required String? linesField,
    required String? lineModel,
  }) async {
    if (lineModel == null || lineModel.isEmpty) return const [];

    final fieldMap =
        await _discoverGroupDiscountLineFields(sessionId, lineModel);
    if (fieldMap.isEmpty || fieldMap['discount'] == null) return const [];

    final readFields = <String>['id', ...fieldMap.values];
    List<Map<String, dynamic>> rows = [];

    if (linesField != null) {
      final ids = _odooIds(categoryRow[linesField]);
      if (ids.isNotEmpty) {
        final result = await callKw(
          sessionId: sessionId,
          model: lineModel,
          method: 'read',
          args: [ids, readFields],
        );
        if (result is List) {
          rows = result
              .whereType<Map>()
              .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
              .toList();
        }
      }
    }

    if (rows.isEmpty) {
      final lineMeta = await _fieldsMeta(sessionId, lineModel);
      String? parentField;
      for (final e in lineMeta.entries) {
        if ((e.value['type'] ?? '').toString() != 'many2one') continue;
        if ((e.value['relation'] ?? '').toString() != 'cus.discount') continue;
        parentField = e.key;
        break;
      }
      parentField ??= lineMeta.keys.firstWhere(
        (k) =>
            k.contains('discount') &&
            (lineMeta[k]?['type']?.toString() == 'many2one'),
        orElse: () => '',
      );
      if (parentField.isNotEmpty) {
        final result = await callKw(
          sessionId: sessionId,
          model: lineModel,
          method: 'search_read',
          args: [
            [
              [parentField, '=', categoryId],
            ],
          ],
          kwargs: {
            'fields': readFields,
            'limit': 500,
          },
        );
        if (result is List) {
          rows = result
              .whereType<Map>()
              .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
              .toList();
        }
      }
    }

    return _rulesFromDiscountRows(rows, fieldMap);
  }

  /// Load Group Discount matrix from `customer.group.discount` (screenshot form).
  ///
  /// Layout: header has Price Category (→ `cus.discount`); tab "Group Discount"
  /// holds Company / Group / Potency / Packing / Discount (%) lines.
  static Future<List<PriceCategoryGroupDiscountRule>>
      _readRulesFromCustomerGroupDiscount(
    String sessionId,
    int categoryId,
  ) async {
    const headerModel = 'customer.group.discount';
    try {
      final headerMeta = await _fieldsMeta(sessionId, headerModel);
      if (headerMeta.isEmpty) return const [];

      // Price Category many2one on the header.
      String? catField;
      var catScore = -1;
      for (final e in headerMeta.entries) {
        final type = (e.value['type'] ?? '').toString();
        if (type != 'many2one') continue;
        final rel = (e.value['relation'] ?? '').toString();
        final label = (e.value['string'] ?? '').toString().toLowerCase();
        final name = e.key.toLowerCase();
        var score = 0;
        if (rel == 'cus.discount') score += 100;
        if (label.contains('price category') ||
            label.contains('discount category')) {
          score += 50;
        }
        if (name.contains('price_category') ||
            name.contains('discount_category') ||
            name.contains('cus_discount') ||
            name.contains('cus_dis')) {
          score += 40;
        }
        if (score > catScore) {
          catScore = score;
          catField = e.key;
        }
      }
      if (catField == null || catScore < 40) return const [];

      // one2many "Group Discount" lines on the header (preferred).
      String? linesField;
      String? lineModel;
      var lineScore = -1;
      for (final e in headerMeta.entries) {
        final type = (e.value['type'] ?? '').toString();
        if (type != 'one2many') continue;
        final label = (e.value['string'] ?? '').toString().toLowerCase();
        final name = e.key.toLowerCase();
        final rel = (e.value['relation'] ?? '').toString();
        var score = 0;
        if (label.contains('group discount')) score += 100;
        if (name.contains('group_discount') || name.contains('line')) {
          score += 40;
        }
        if (rel.contains('group.discount') || rel.contains('discount.line')) {
          score += 30;
        }
        if (score > lineScore) {
          lineScore = score;
          linesField = e.key;
          lineModel = rel.isNotEmpty ? rel : null;
        }
      }

      final headers = await callKw(
        sessionId: sessionId,
        model: headerModel,
        method: 'search_read',
        args: [
          [
            [catField, '=', categoryId],
          ],
        ],
        kwargs: {
          'fields': [
            'id',
            catField,
            if (linesField != null) linesField,
          ],
          'limit': 50,
        },
      );
      List headerList = headers is List ? headers : const [];
      if (headerList.isEmpty) {
        // Some DBs link by category name / display instead of id only.
        final catRows = await callKw(
          sessionId: sessionId,
          model: 'cus.discount',
          method: 'read',
          args: [
            [categoryId],
            ['id', 'cus_dis', 'display_name', 'name'],
          ],
        );
        String? catName;
        if (catRows is List &&
            catRows.isNotEmpty &&
            catRows.first is Map) {
          final m = _normalizeOdooMap(
            Map<String, dynamic>.from(catRows.first as Map),
          );
          catName = (m['cus_dis'] ?? m['display_name'] ?? m['name'] ?? '')
              .toString()
              .trim();
        }
        if (catName != null && catName.isNotEmpty) {
          final byName = await callKw(
            sessionId: sessionId,
            model: headerModel,
            method: 'search_read',
            args: [
              [
                [catField, 'ilike', catName],
              ],
            ],
            kwargs: {
              'fields': [
                'id',
                catField,
                if (linesField != null) linesField,
              ],
              'limit': 50,
            },
          );
          if (byName is List) headerList = byName;
        }
      }
      if (headerList.isEmpty) {
        return const [];
      }

      final headerRows = headerList
          .whereType<Map>()
          .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
          .toList();

      // Case A: lines live on a child model via one2many.
      if (linesField != null &&
          lineModel != null &&
          lineModel.isNotEmpty &&
          lineScore >= 30) {
        final fieldMap =
            await _discoverGroupDiscountLineFields(sessionId, lineModel);
        if (fieldMap['discount'] != null) {
          final ids = <int>[];
          for (final h in headerRows) {
            ids.addAll(_odooIds(h[linesField]));
          }
          if (ids.isNotEmpty) {
            final result = await callKw(
              sessionId: sessionId,
              model: lineModel,
              method: 'read',
              args: [
                ids,
                ['id', ...fieldMap.values],
              ],
            );
            if (result is List) {
              final rows = result
                  .whereType<Map>()
                  .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
                  .toList();
              final rules = _rulesFromDiscountRows(rows, fieldMap);
              if (rules.isNotEmpty) {
                _cusDiscountLineModel ??= lineModel;
                return rules;
              }
            }
          }

          // Search child by parent header ids.
          final headerIds = headerRows
              .map((h) => h['id'])
              .whereType<num>()
              .map((e) => e.toInt())
              .where((id) => id > 0)
              .toList();
          final lineMeta = await _fieldsMeta(sessionId, lineModel);
          String? parentField;
          for (final e in lineMeta.entries) {
            if ((e.value['type'] ?? '').toString() != 'many2one') continue;
            if ((e.value['relation'] ?? '').toString() == headerModel) {
              parentField = e.key;
              break;
            }
          }
          if (parentField != null && headerIds.isNotEmpty) {
            final result = await callKw(
              sessionId: sessionId,
              model: lineModel,
              method: 'search_read',
              args: [
                [
                  [parentField, 'in', headerIds],
                ],
              ],
              kwargs: {
                'fields': ['id', ...fieldMap.values],
                'limit': 500,
              },
            );
            if (result is List) {
              final rows = result
                  .whereType<Map>()
                  .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
                  .toList();
              final rules = _rulesFromDiscountRows(rows, fieldMap);
              if (rules.isNotEmpty) return rules;
            }
          }
        }
      }

      // Case B: each customer.group.discount row IS a rule line
      // (company/group/potency/packing/discount on the same model).
      final fieldMap =
          await _discoverGroupDiscountLineFields(sessionId, headerModel);
      if (fieldMap['discount'] == null) return const [];
      final result = await callKw(
        sessionId: sessionId,
        model: headerModel,
        method: 'search_read',
        args: [
          [
            [catField, '=', categoryId],
          ],
        ],
        kwargs: {
          'fields': ['id', ...fieldMap.values],
          'limit': 500,
        },
      );
      if (result is! List) return const [];
      final rows = result
          .whereType<Map>()
          .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
          .toList();
      return _rulesFromDiscountRows(rows, fieldMap);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('customer.group.discount rules #$categoryId: $e');
      }
      return const [];
    }
  }

  static List<PriceCategoryGroupDiscountRule> _rulesFromDiscountRows(
    List<Map<String, dynamic>> rows,
    Map<String, String> fieldMap,
  ) {
    String? nameOf(Map<String, dynamic> row, String? field) {
      if (field == null) return null;
      final named = row['${field}_name']?.toString().trim();
      if (named != null && named.isNotEmpty && named != 'false') return named;
      final raw = row[field];
      if (raw == null || raw == false) return null;
      if (raw is num) return null;
      final text = raw.toString().trim();
      if (text.isEmpty || text == 'false') return null;
      return text;
    }

    final discField = fieldMap['discount'];
    if (discField == null) return const [];

    final rules = <PriceCategoryGroupDiscountRule>[];
    for (final row in rows) {
      final raw = row[discField];
      final disc = raw is num
          ? raw.toDouble()
          : double.tryParse(raw?.toString().replaceAll(',', '') ?? '');
      if (disc == null || disc <= 0) continue;
      rules.add(
        PriceCategoryGroupDiscountRule(
          company: nameOf(row, fieldMap['company']),
          group: nameOf(row, fieldMap['group']),
          potency: nameOf(row, fieldMap['potency']),
          packing: nameOf(row, fieldMap['packing']),
          discountPercent: disc,
        ),
      );
    }
    return rules;
  }

  /// Best matching Group Discount % for a bill line under a price category.
  /// Empty rule fields are wildcards; more specific matches win.
  static double? matchGroupDiscountPercent({
    required List<PriceCategoryGroupDiscountRule> rules,
    String? company,
    String? group,
    String? potency,
    String? packing,
  }) {
    if (rules.isEmpty) return null;

    String norm(String? v) => (v ?? '')
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '');

    bool matches(String? ruleVal, String? lineVal) {
      final r = norm(ruleVal);
      if (r.isEmpty) return true;
      final l = norm(lineVal);
      if (l.isEmpty) return false;
      return r == l;
    }

    int specificity(PriceCategoryGroupDiscountRule r) {
      var n = 0;
      if (norm(r.company).isNotEmpty) n++;
      if (norm(r.group).isNotEmpty) n++;
      if (norm(r.potency).isNotEmpty) n++;
      if (norm(r.packing).isNotEmpty) n++;
      return n;
    }

    PriceCategoryGroupDiscountRule? best;
    var bestScore = -1;
    for (final r in rules) {
      if (!matches(r.company, company)) continue;
      if (!matches(r.group, group)) continue;
      if (!matches(r.potency, potency)) continue;
      if (!matches(r.packing, packing)) continue;
      final score = specificity(r);
      if (score > bestScore) {
        bestScore = score;
        best = r;
      }
    }
    return best?.discountPercent;
  }

  static final Map<String, Set<String>> _fieldsCache = {};
  static final Set<String> _missingModels = {};

  /// Hard-delete a session-created draft so Close does not leave a bill.
  /// When Odoo RPC is off, hard-deletes via Laravel website forms/routes
  /// (discard / destroy / DELETE — never cancel) and confirms the bill is gone.
  static Future<bool> deleteCustomerInvoiceDraft(
    String sessionId,
    int invoiceId, {
    String? login,
    String? password,
  }) async {
    if (invoiceId <= 0) return false;
    // callKw no-ops when RPC is off — use Laravel website discard instead.
    if (!AppConfig.odooRpcEnabled) {
      final email = (login ?? '').trim();
      final pass = password ?? '';
      if (email.isEmpty || pass.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'deleteCustomerInvoiceDraft: Laravel discard needs login/password '
            '#$invoiceId',
          );
        }
        return false;
      }
      final ok = await FlutterCustomerInvoiceWebApi.discardInvoice(
        invoiceId: invoiceId,
        email: email,
        password: pass,
        sessionId: sessionId,
        apiToken: AuthSessionStore.currentApiToken,
      );
      if (kDebugMode) {
        debugPrint(
          'deleteCustomerInvoiceDraft: Laravel discard #$invoiceId ok=$ok',
        );
      }
      return ok;
    }
    try {
      // Remove product lines first — empty drafts unlink more reliably.
      try {
        final lines = await callKw(
          sessionId: sessionId,
          model: 'account.move.line',
          method: 'search',
          args: [
            [
              ['move_id', '=', invoiceId],
              ['display_type', '=', 'product'],
            ],
          ],
        );
        final ids = <int>[];
        if (lines is List) {
          for (final raw in lines) {
            final id = raw is int
                ? raw
                : (raw is num ? raw.toInt() : int.tryParse('$raw'));
            if (id != null && id > 0) ids.add(id);
          }
        }
        if (ids.isNotEmpty) {
          await callKw(
            sessionId: sessionId,
            model: 'account.move.line',
            method: 'unlink',
            args: [ids],
          );
          if (kDebugMode) {
            debugPrint(
              'deleteCustomerInvoiceDraft: unlinked ${ids.length} lines on #$invoiceId',
            );
          }
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('deleteCustomerInvoiceDraft lines: $e');
        }
      }

      for (final method in const [
        'button_cancel',
        'action_cancel',
        'button_draft',
      ]) {
        try {
          await callKw(
            sessionId: sessionId,
            model: 'account.move',
            method: method,
            args: [
              [invoiceId],
            ],
          );
          if (kDebugMode) {
            debugPrint(
              'deleteCustomerInvoiceDraft: $method ok on #$invoiceId',
            );
          }
          break;
        } catch (_) {}
      }

      await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'unlink',
        args: [
          [invoiceId],
        ],
      );
      if (kDebugMode) {
        debugPrint('deleteCustomerInvoiceDraft: unlinked move #$invoiceId');
      }
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('deleteCustomerInvoiceDraft: $e');
      return false;
    }
  }

  /// Load pharmacy customer invoice header + product lines from Odoo.
  /// Website bills are `account.move`.
  static Future<InvoiceSummaryModel?> readPharmacyInvoice(
    String sessionId,
    int invoiceId,
  ) async {
    return _readInvoiceModel(
      sessionId: sessionId,
      model: 'account.move',
      lineModel: 'account.move.line',
      invoiceId: invoiceId,
    );
  }

  static Future<InvoiceSummaryModel?> _readInvoiceModel({
    required String sessionId,
    required String model,
    required String lineModel,
    required int invoiceId,
  }) async {
    try {
      final available = await _modelFields(sessionId, model);
      if (available.isEmpty) return null;

      final headerFields = _intersect(available, const [
        'name',
        'display_name',
        'invoice_number',
        'invoice_no',
        'ref',
        'payment_reference',
        'invoice_date',
        'date',
        'date_invoice',
        'invoice_partner_display_name',
        'customer_name',
        'partner_id',
        'pharmacy_customer_id',
        'address',
        'manual_address',
        'street',
        'phone',
        'phone_no',
        'mobile',
        'pharmacy_supplier_phone',
        'responsible_person',
        'responsible_person_id',
        'doctor',
        'doctor_name',
        'doctor_id',
        'physician',
        'physician_id',
        'physician_name',
        'prescriber',
        'prescriber_id',
        'prescriber_name',
        'dr_name',
        'doc_name',
        'payment_mode',
        'gst_type',
        'expiry_medicine_bill',
        'discount_category',
        'discount_category_id',
        'discount_type',
        'discount_rate',
        'billed_by',
        'billed_by_name',
        'verify_status',
        'verified_by',
        'create_uid',
        'subtotal',
        'amount_untaxed',
        'discount_total',
        'tax_amount',
        'amount_tax',
        'expense',
        'expense_amt',
        'expense_amount',
        'expense_note',
        'expense_text',
        'expenses',
        'expense_description',
        'expense_total',
        'customer_expense',
        'customer_expense_amount',
        'other_charge',
        'other_charges',
        'total',
        'amount_total',
        'balance',
        'amount_residual',
        'remarks',
        'narration',
        'state',
        'payment_state',
        'invoice_line_ids',
        'line_ids',
        // You Gave / supplier bill header (website).
        'supplier_invoice_no',
        'pharmacy_purchase_order_id',
        'supplier_invoice_amount',
        'select_previous_invoice_id',
        'delivery_date',
        'pharmacy_supplier_id',
      ]).toList();

      // Include any custom doctor / expense fields fields_get discovered.
      for (final key in available) {
        final lower = key.toLowerCase();
        if (lower.contains('doctor') ||
            lower.contains('physician') ||
            lower.contains('prescriber') ||
            lower.contains('expense') ||
            lower.contains('other_charge')) {
          if (!headerFields.contains(key)) headerFields.add(key);
        }
      }
      if (headerFields.isEmpty) return null;

      // Force relation ids even if fields_get omitted them.
      for (final key in const ['invoice_line_ids', 'line_ids', 'display_name']) {
        if (!headerFields.contains(key)) {
          headerFields.add(key);
        }
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'read',
        args: [
          [invoiceId],
          headerFields,
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;

      final header = _normalizeOdooMap(
        Map<String, dynamic>.from(rows.first as Map),
      );

      // Pharmacy lines use display_type="product" with product_id=false.
      var lines = await _searchProductLines(
        sessionId: sessionId,
        lineModel: lineModel,
        moveId: invoiceId,
      );

      if (lines.isEmpty) {
        final lineIds = _odooIds(
          header['invoice_line_ids'] ?? header['line_ids'],
        );
        if (kDebugMode) {
          debugPrint(
            'readPharmacyInvoice #$invoiceId '
            'invoice_line_ids=${_odooIds(header['invoice_line_ids']).length} '
            'line_ids=${_odooIds(header['line_ids']).length}',
          );
        }
        if (lineIds.isNotEmpty) {
          lines = await _readInvoiceLines(
            sessionId: sessionId,
            lineModel: lineModel,
            lineIds: lineIds,
          );
        }
      }

      if (kDebugMode) {
        debugPrint(
          'readPharmacyInvoice #$invoiceId lines=${lines.length} '
          'subtotal=${header['amount_untaxed'] ?? header['subtotal']} '
          'billNo=${_pharmacyInvoiceNumber(header)}',
        );
      }

      final billNo = _pharmacyInvoiceNumber(header);
      final partnerLabel = (header['partner_id_name'] ??
              header['invoice_partner_display_name'] ??
              '')
          .toString()
          .trim();
      final pharmacyCustomerLabel = (header['pharmacy_customer_id_name'] ??
              header['customer_name'] ??
              '')
          .toString()
          .trim();
      // Prefer pharmacy customer; ignore Odoo "#Created by: Administrator".
      final resolvedCustomer = () {
        if (pharmacyCustomerLabel.isNotEmpty &&
            !InvoiceSummaryModel.isPlaceholderCustomerName(
              pharmacyCustomerLabel,
            )) {
          return pharmacyCustomerLabel;
        }
        if (partnerLabel.isNotEmpty &&
            !InvoiceSummaryModel.isPlaceholderCustomerName(partnerLabel)) {
          return partnerLabel;
        }
        return null;
      }();

      final parsed = InvoiceSummaryModel.fromJson({
        'id': invoiceId,
        'invoice_id': invoiceId,
        ...header,
        if (billNo != null) 'invoice_number': billNo,
        // Force blank when Odoo only has Created-by placeholder.
        'customer_name': resolvedCustomer ?? '',
        'customer': resolvedCustomer ?? '',
        'invoice_partner_display_name': resolvedCustomer ?? '',
        'partner_id_name': resolvedCustomer ?? '',
        if (header['pharmacy_supplier_id_name'] != null)
          'partner_name': header['pharmacy_supplier_id_name'],
        if (header['manual_address'] != null &&
            (header['address'] == null || header['address'] == false))
          'address': header['manual_address'],
        if (header['pharmacy_supplier_phone'] != null &&
            (header['phone'] == null || header['phone'] == false))
          'phone': header['pharmacy_supplier_phone'],
        if (header['responsible_person_id_name'] != null &&
            header['responsible_person'] == null)
          'responsible_person': header['responsible_person_id_name'],
        // Prefer doctor Char / many2one label over raw id.
        if (header['doctor_name'] != null)
          'doctor_name': header['doctor_name'],
        if (header['doctor_id_name'] != null && header['doctor_name'] == null)
          'doctor_name': header['doctor_id_name'],
        if (header['physician_id_name'] != null &&
            header['doctor_name'] == null)
          'doctor_name': header['physician_id_name'],
        if (header['prescriber_id_name'] != null &&
            header['doctor_name'] == null)
          'doctor_name': header['prescriber_id_name'],
        if (header['physician_name'] != null && header['doctor_name'] == null)
          'doctor_name': header['physician_name'],
        if (header['doctor'] is String)
          'doctor_name': header['doctor'],
        if (header['physician'] is String && header['doctor_name'] == null)
          'doctor_name': header['physician'],
        // Pharmacy website expense fields.
        if (header['customer_expense'] != null &&
            (header['expense'] == null || header['expense'] == false))
          'expense': header['customer_expense'],
        if (header['customer_expense_amount'] != null &&
            (header['expense_amt'] == null || header['expense_amt'] == false) &&
            (header['expense_amount'] == null ||
                header['expense_amount'] == false))
          'expense_amt': header['customer_expense_amount'],
        if (header['pharmacy_purchase_order_id_name'] != null)
          'po_number': header['pharmacy_purchase_order_id_name'],
        if (header['select_previous_invoice_id_name'] != null)
          'previous_invoice': header['select_previous_invoice_id_name'],
        if (header['create_uid_name'] != null && header['billed_by'] == null)
          'billed_by_name': header['create_uid_name'],
        if (header['narration'] != null && header['remarks'] == null)
          'remarks': header['narration'],
        if (lines.isNotEmpty)
          'invoice_lines': lines
              .map(
                (l) => {
                  'id': l.id,
                  'product_name': l.productName,
                  'potency': l.potency,
                  'company': l.company,
                  'batch': l.batch,
                  'manufacturer': l.manufacturer,
                  'mfd': l.mfd,
                  'expiry': l.expiry,
                  'packing': l.packing,
                  'group': l.group,
                  'qty': l.qty,
                  'ordered_qty': l.orderedQty,
                  'free_qty': l.freeQty,
                  'mrp': l.mrp,
                  'discount': l.discount ?? l.dis2Percent,
                  'dis2_percent': l.dis2Percent ?? l.discount,
                  'unit': l.unit,
                  'unit_p': l.unitPrice,
                  'u_price': l.uPrice,
                  'tax': l.tax,
                  'tax_amount': l.taxAmount,
                  'total': l.total,
                  'hsn': l.hsn,
                  'rack': l.rack,
                  'stock_entry_id': l.stockEntryId,
                },
              )
              .toList(),
      });

      if (parsed.lines.isNotEmpty ||
          parsed.subtotal != null ||
          parsed.total != null) {
        return parsed;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('readPharmacyInvoice $model: $e');
    }
    return null;
  }

  /// Website bill no. like `0514/2026-27` (not Odoo `INV/2026/00161`).
  static String? _pharmacyInvoiceNumber(Map<String, dynamic> header) {
    for (final key in const [
      'invoice_number',
      'invoice_no',
      'pharmacy_invoice_number',
      'bill_number',
      'bill_no',
    ]) {
      final value = header[key]?.toString().trim();
      if (value == null ||
          value.isEmpty ||
          value == 'false' ||
          value.startsWith('INV/')) {
        continue;
      }
      final match = RegExp(r'(\d{3,5}/\d{4}-\d{2})').firstMatch(value);
      if (match != null) return match.group(1);
      return value;
    }

    final display = header['display_name']?.toString() ?? '';
    final fromDisplay =
        RegExp(r'(\d{3,5}/\d{4}-\d{2})').firstMatch(display);
    if (fromDisplay != null) return fromDisplay.group(1);
    final displayBill = display.split(' - ').first.trim();
    if (displayBill.isNotEmpty &&
        displayBill != '/' &&
        displayBill != 'false' &&
        !displayBill.startsWith('INV/')) {
      return displayBill;
    }

    final name = header['name']?.toString().trim();
    if (name != null &&
        name.isNotEmpty &&
        name != '/' &&
        name != 'false') {
      return name;
    }
    return null;
  }

  /// Load product rows for an invoice via search_read (website-equivalent).
  static Future<List<InvoiceLineModel>> _searchProductLines({
    required String sessionId,
    required String lineModel,
    required int moveId,
  }) async {
    try {
      final available = await _modelFields(sessionId, lineModel);
      if (available.isEmpty) return const [];

      final lineFields = _pharmacyLineFields(available);
      // Always request supplier qty columns when present (You Gave website).
      for (final key in const [
        'ordered_qty',
        'free_qty',
        'quantity',
        'dis2_percent',
        'u_price',
      ]) {
        if (available.contains(key) && !lineFields.contains(key)) {
          lineFields.add(key);
        }
      }
      // Ensure qty columns are requested even if fields_get used a short fallback.
      for (final key in const ['ordered_qty', 'free_qty', 'quantity']) {
        if (!lineFields.contains(key)) lineFields.add(key);
      }
      if (lineFields.isEmpty) return const [];

      if (kDebugMode) {
        debugPrint(
          'pharmacy line fields include ordered=${lineFields.contains('ordered_qty')} '
          'free=${lineFields.contains('free_qty')} qty=${lineFields.contains('quantity')}',
        );
      }

      // Pharmacy lines: display_type="product", product_id often false.
      final domains = <List<dynamic>>[
        [
          ['move_id', '=', moveId],
          ['display_type', '=', 'product'],
        ],
        [
          ['move_id', '=', moveId],
        ],
      ];

      List<dynamic>? lineRows;
      for (final domain in domains) {
        try {
          final result = await callKw(
            sessionId: sessionId,
            model: lineModel,
            method: 'search_read',
            args: [domain],
            kwargs: {
              'fields': lineFields,
              'limit': 500,
            },
          );
          if (result is List && result.isNotEmpty) {
            lineRows = result;
            break;
          }
        } catch (e) {
          if (kDebugMode) {
            debugPrint('search_read $lineModel domain failed: $e');
          }
        }
      }

      if (lineRows == null || lineRows.isEmpty) return const [];
      return _parseLineRows(sessionId, lineRows);
    } catch (e) {
      if (kDebugMode) debugPrint('searchProductLines $lineModel: $e');
      return const [];
    }
  }

  static List<String> _pharmacyLineFields(Set<String> available) {
    final preferred = <String>[
      'display_type',
      'product_id',
      'product_name',
      'name',
      'medicine_id',
      // Website pharmacy columns (exact Odoo field names).
      'potency_id',
      'pack_id',
      'pharmacy_company_id',
      'pharmacy_group_id',
      'rack_id',
      'batch_no',
      'mfd_date',
      'stock_entry_id',
      'potency',
      'power',
      'drug_potency',
      'company',
      'comp',
      'medicine_company',
      'brand',
      'batch',
      'batch_id',
      'lot_id',
      'manufacturer',
      'manuf',
      'manf',
      'expiry',
      'expiry_date',
      'exp_date',
      'expiration_date',
      'packing',
      'pack',
      'pack_size',
      'group',
      'medicine_group',
      'product_group',
      'qty',
      'quantity',
      'ordered_qty',
      'free_qty',
      'dis2_percent',
      'u_price',
      'product_uom_id',
      'product_uom',
      'mrp',
      'discount',
      'dis',
      'price_unit',
      'unit_price',
      'unit_p',
      'tax_ids',
      'tax',
      'tax_percent',
      'tax_amount',
      'amount_tax',
      'price_subtotal',
      'price_total',
      'total',
      'amount_total',
      'hsn',
      'hsn_code',
      'rack',
      'rack_no',
      'move_id',
    ];

    final selected = _intersect(available, preferred).toList(growable: true);
    for (final name in available) {
      final lower = name.toLowerCase();
      if (lower.contains('compute_all_tax') || lower.contains('binary')) {
        continue;
      }
      final interesting = lower.contains('poten') ||
          lower.contains('batch') ||
          lower.contains('pack') ||
          lower.contains('group') ||
          lower.contains('rack') ||
          lower.contains('manuf') ||
          lower.contains('mfd') ||
          lower.contains('expir') ||
          lower.contains('medicine') ||
          lower == 'company' ||
          lower == 'comp' ||
          lower == 'mrp' ||
          lower == 'unit_p' ||
          lower == 'u_price' ||
          lower == 'ordered_qty' ||
          lower == 'free_qty' ||
          lower == 'dis2_percent' ||
          lower == 'tax' ||
          lower.contains('hsn') ||
          lower.contains('pharmacy_');
      if (interesting && !selected.contains(name)) {
        selected.add(name);
      }
    }
    return selected;
  }

  static Future<List<InvoiceLineModel>> _readInvoiceLines({
    required String sessionId,
    required String lineModel,
    required List<int> lineIds,
  }) async {
    try {
      final available = await _modelFields(sessionId, lineModel);
      if (available.isEmpty) return const [];

      final lineFields = _pharmacyLineFields(available);
      for (final key in const [
        'ordered_qty',
        'free_qty',
        'quantity',
        'dis2_percent',
        'u_price',
      ]) {
        if (available.contains(key) && !lineFields.contains(key)) {
          lineFields.add(key);
        }
      }
      // Pharmacy servers always expose these on product lines — request even
      // when fields_get fell back to a short list (stale cache without them).
      for (final key in const ['ordered_qty', 'free_qty', 'quantity']) {
        if (!lineFields.contains(key)) lineFields.add(key);
      }
      if (lineFields.isEmpty) return const [];

      final lineRows = await callKw(
        sessionId: sessionId,
        model: lineModel,
        method: 'read',
        args: [lineIds, lineFields],
      );
      if (lineRows is! List) return const [];
      return _parseLineRows(sessionId, lineRows);
    } catch (e) {
      if (kDebugMode) debugPrint('readInvoiceLines $lineModel: $e');
      return const [];
    }
  }

  static Future<List<InvoiceLineModel>> _parseLineRows(
    String sessionId,
    List<dynamic> lineRows,
  ) async {
    final taxRates = await _taxRatesForLines(sessionId, lineRows);
    final lines = <InvoiceLineModel>[];

    for (final row in lineRows) {
      if (row is! Map) continue;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(row));

      final displayType = (map['display_type'] ?? '').toString().trim();
      if (displayType.isNotEmpty &&
          displayType != 'false' &&
          displayType != 'product') {
        continue;
      }

      // Supplier (You Gave) lines often have name=false; product is medicine_id.
      if (map['medicine_id_name'] != null) {
        map['product_name'] = map['medicine_id_name'];
      } else if (map['product_id_name'] != null) {
        map['product_name'] = map['product_id_name'];
      }

      final hasProduct = map['product_id'] != null ||
          map['product_id_name'] != null ||
          map['medicine_id'] != null ||
          map['medicine_id_name'] != null ||
          (map['product_name']?.toString().trim().isNotEmpty ?? false);
      final label = (map['name'] == null || map['name'] == false)
          ? ''
          : map['name'].toString().trim();
      if (!hasProduct && label.isEmpty) continue;

      // Skip pure tax / receivable accounting rows without qty/price.
      final qty = map['quantity'] ?? map['qty'];
      final price = map['price_unit'] ?? map['unit_price'] ?? map['unit_p'];
      if (!hasProduct &&
          (qty == null || qty == 0 || qty == 0.0) &&
          (price == null || price == 0 || price == 0.0)) {
        continue;
      }

      // Prefer medicine name when the accounting name is blank.
      if ((map['product_name'] == null ||
              map['product_name'].toString().trim().isEmpty) &&
          label.isNotEmpty) {
        map['product_name'] = label;
      }

      // Website pharmacy many2one labels → canonical keys.
      _aliasField(map, 'potency', const [
        'potency_id_name',
        'potency_name',
        'power',
        'drug_potency',
      ]);
      _aliasField(map, 'company', const [
        'pharmacy_company_id_name',
        'comp',
        'medicine_company',
        'brand',
        'company_name',
      ]);
      _aliasField(map, 'batch', const [
        'batch_no',
        'batch_id',
        'lot_id_name',
      ]);
      _aliasField(map, 'packing', const [
        'pack_id_name',
        'pack',
        'pack_size',
      ]);
      _aliasField(map, 'group', const [
        'pharmacy_group_id_name',
        'medicine_group',
        'product_group',
        'group_id_name',
      ]);
      _aliasField(map, 'rack', const [
        'rack_id_name',
        'rack_no',
      ]);
      _aliasField(map, 'mfd', const [
        'mfd_date',
        'manufacturing_date',
        'manuf',
        'manf',
        'manufacturer',
      ]);
      _aliasField(
        map,
        'expiry',
        const ['expiry_date', 'exp_date', 'expiration_date'],
      );
      if ((map['hsn'] == null || map['hsn'] == false) &&
          map['hsn_code'] != null) {
        map['hsn'] = map['hsn_code'];
      }
      if (map['product_uom_id_name'] != null && map['unit'] == null) {
        map['unit'] = map['product_uom_id_name'];
      }

      // Preserve supplier qty columns for You Gave (do not drop 0.0).
      if (map['ordered_qty'] == null && map['ordered_quantity'] != null) {
        map['ordered_qty'] = map['ordered_quantity'];
      }
      if (map['free_qty'] == null && map['free_quantity'] != null) {
        map['free_qty'] = map['free_quantity'];
      }

      final taxIds = _odooIds(map['tax_ids']);
      if (taxIds.isNotEmpty &&
          map['tax'] == null &&
          map['tax_percent'] == null) {
        double? rate;
        for (final id in taxIds) {
          final r = taxRates[id];
          if (r != null) rate = (rate ?? 0) + r;
        }
        if (rate != null) map['tax_percent'] = rate;
      }

      if (map['tax_amount'] == null &&
          map['amount_tax'] == null &&
          map['price_subtotal'] is num &&
          map['price_total'] is num) {
        final sub = (map['price_subtotal'] as num).toDouble();
        final tot = (map['price_total'] as num).toDouble();
        map['tax_amount'] = tot - sub;
      }

      final parsed = InvoiceLineModel.fromJson(map);
      if (parsed.productName == null || parsed.productName!.trim().isEmpty) {
        continue;
      }
      lines.add(parsed);
    }
    return lines;
  }

  static void _aliasField(
    Map<String, dynamic> map,
    String target,
    List<String> aliases,
  ) {
    final current = map[target];
    if (current != null &&
        current != false &&
        current.toString().trim().isNotEmpty) {
      return;
    }
    for (final key in aliases) {
      final value = map[key];
      if (value != null &&
          value != false &&
          value.toString().trim().isNotEmpty) {
        map[target] = value;
        return;
      }
    }
  }

  static Future<Map<int, double>> _taxRatesForLines(
    String sessionId,
    List<dynamic> lineRows,
  ) async {
    final ids = <int>{};
    for (final row in lineRows) {
      if (row is Map) ids.addAll(_odooIds(row['tax_ids']));
    }
    if (ids.isEmpty) return const {};

    try {
      final taxRows = await callKw(
        sessionId: sessionId,
        model: 'account.tax',
        method: 'read',
        args: [
          ids.toList(),
          ['amount'],
        ],
      );
      if (taxRows is! List) return const {};
      final map = <int, double>{};
      for (final row in taxRows) {
        if (row is! Map) continue;
        final id = row['id'];
        final amount = row['amount'];
        if (id is num && amount is num) {
          map[id.toInt()] = amount.toDouble();
        }
      }
      return map;
    } catch (_) {
      return const {};
    }
  }

  static Future<Set<String>> _modelFields(
    String sessionId,
    String model,
  ) async {
    if (_missingModels.contains(model)) return const {};
    final cached = _fieldsCache[model];
    if (cached != null) return cached;

    try {
      final result = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'fields_get',
        args: const [],
        kwargs: const {
          'attributes': ['type', 'string'],
        },
      );
      if (result is Map) {
        final keys = result.keys.map((e) => e.toString()).toSet();
        _fieldsCache[model] = keys;
        return keys;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('fields_get $model: $e');
      if (_isMissingModelError(model, e)) {
        _missingModels.add(model);
        return const {};
      }
    }

    // Fallback: known-safe defaults per model so read can still proceed.
    final fallback = model == 'account.move'
        ? {
            'name',
            'display_name',
            'partner_id',
            'invoice_partner_display_name',
            'invoice_date',
            'date',
            'amount_untaxed',
            'amount_tax',
            'amount_total',
            'amount_residual',
            'state',
            'payment_state',
            'narration',
            'ref',
            'invoice_line_ids',
            'line_ids',
            'create_uid',
            'customer_advance_amount',
            'customer_old_balance',
            'advance_amount',
            'old_balance',
            'doctor',
            'doctor_name',
            'doctor_id',
            'expense',
            'expense_amt',
            'expense_amount',
            'customer_expense',
            'customer_expense_amount',
            'payment_mode',
            'gst_type',
            'pharmacy_customer_id',
            'discount_category_id',
            'discount_type',
            'discount_rate',
            'remarks',
            'verified_by',
          }
        : model == 'account.move.line'
            ? {
                'display_type',
                'product_id',
                'medicine_id',
                'name',
                'quantity',
                'price_unit',
                'discount',
                'tax_ids',
                'tax',
                'price_subtotal',
                'price_total',
                'product_uom_id',
                'move_id',
                'mrp',
                'unit_p',
                'hsn_code',
                'batch_no',
                'mfd_date',
                'potency_id',
                'pack_id',
                'pharmacy_company_id',
                'pharmacy_group_id',
                'rack_id',
                'stock_entry_id',
                'ordered_qty',
                'free_qty',
                'dis2_percent',
                'u_price',
              }
            : model == 'entry.stock'
                ? {
                    'id',
                    'uid',
                    'barcode',
                    'product_barcode',
                    'qr_data',
                    'qr_code',
                    'default_code',
                    'stock_display_id',
                    'display_id',
                    'medicine_id',
                    'batch',
                    'batch_no',
                    'potency_id',
                    'packing_id',
                    'pharmacy_company_id',
                    'pharmacy_group_id',
                    'item_qty',
                    'stock',
                    'mrp',
                  }
                : <String>{};
    if (fallback.isNotEmpty) {
      _fieldsCache[model] = fallback;
    }
    return fallback;
  }

  static List<String> _intersect(Set<String> available, List<String> wanted) {
    return wanted.where(available.contains).toList(growable: false);
  }

  /// Flatten Odoo many2one `[id, name]` into `key` id + `key_name`.
  static Map<String, dynamic> _normalizeOdooMap(Map<String, dynamic> raw) {
    final out = Map<String, dynamic>.from(raw);
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is List && value.length >= 2) {
        final id = value[0];
        final name = value[1]?.toString().trim();
        if (id is num) out[entry.key] = id.toInt();
        if (name != null && name.isNotEmpty && name != 'false') {
          out['${entry.key}_name'] = name;
        }
      } else if (value == false) {
        out[entry.key] = null;
      }
    }
    return out;
  }

  static List<int> _odooIds(dynamic value) {
    if (value is! List) return const [];
    return value
        .whereType<num>()
        .map((e) => e.toInt())
        .where((id) => id > 0)
        .toList();
  }

  /// Last timer model that returned rows (for faster subsequent loads).
  static String? lastTimerModelUsed;

  /// Cash/Credit Timer Logs that are currently Running / In Progress.
  static Future<List<Map<String, dynamic>>> searchActiveTimerLogs(
    String sessionId, {
    String? preferredModel,
  }) async {
    lastTimerModelUsed = null;
    final modelCandidates = <String>[
      if (preferredModel != null && preferredModel.trim().isNotEmpty)
        preferredModel.trim(),
      'pharmacy.cash.credit.timer',
      'pharmacy.timer.log',
      'cash.credit.timer.log',
      'pharmacy.billing.timer',
      'employee.performance.timer',
      'pharmacy.invoice.timer',
    ];

    // Only discover models when we don't already know a working one.
    if (preferredModel == null || preferredModel.trim().isEmpty) {
      try {
        final found = await callKw(
          sessionId: sessionId,
          model: 'ir.model',
          method: 'search_read',
          args: [
            [
              '|',
              '|',
              ['model', 'ilike', 'timer'],
              ['name', 'ilike', 'timer'],
              ['name', 'ilike', 'Cash/Credit'],
            ],
          ],
          kwargs: {
            'fields': ['model', 'name'],
            'limit': 15,
          },
        );
        if (found is List) {
          for (final row in found) {
            if (row is! Map) continue;
            final m = row['model']?.toString().trim();
            if (m != null && m.isNotEmpty && !modelCandidates.contains(m)) {
              modelCandidates.add(m);
            }
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('timer model discovery: $e');
      }
    }

    // Deduplicate while keeping order.
    final seen = <String>{};
    final models = <String>[];
    for (final m in modelCandidates) {
      if (seen.add(m)) models.add(m);
    }

    for (final model in models) {
      try {
        final fields = await _modelFields(sessionId, model);
        if (fields.isEmpty) continue;

        // Lean field set for faster search_read.
        const preferred = {
          'name',
          'display_name',
          'create_uid',
          'invoice_id',
          'invoice_no',
          'move_id',
          'worked_by',
          'worked_by_id',
          'started_by',
          'started_by_id',
          'user_id',
          'employee_id',
          'billing',
          'billing_type',
          'billing_stage',
          'status',
          'state',
          'start',
          'start_time',
          'date_start',
          'end',
          'end_time',
          'date_end',
          'break_time',
          'break_duration',
          'work_duration',
          'session_work_duration',
          'duration',
          'completed_by',
        };
        final useFields = preferred.where(fields.contains).toList();
        if (useFields.isEmpty) {
          useFields.addAll(
            fields.where((f) {
              final n = f.toLowerCase();
              return n.contains('invoice') ||
                  n.contains('start') ||
                  n.contains('status') ||
                  n.contains('state') ||
                  n.contains('bill') ||
                  n.contains('work') ||
                  n.contains('duration') ||
                  n == 'name' ||
                  n == 'create_uid';
            }).take(25),
          );
          if (useFields.isEmpty) continue;
        }

        List<dynamic> domain;
        if (fields.contains('status')) {
          domain = [
            '|',
            '|',
            ['status', 'ilike', 'running'],
            ['status', 'ilike', 'progress'],
            ['status', '=', 'in_progress'],
          ];
        } else if (fields.contains('state')) {
          domain = [
            '|',
            '|',
            ['state', 'ilike', 'running'],
            ['state', 'ilike', 'progress'],
            ['state', '=', 'in_progress'],
          ];
        } else if (fields.contains('end') || fields.contains('end_time')) {
          final endField = fields.contains('end') ? 'end' : 'end_time';
          domain = [
            '|',
            [endField, '=', false],
            [endField, '=', null],
          ];
        } else {
          continue;
        }

        final rows = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'search_read',
          args: [domain],
          kwargs: {
            'fields': useFields,
            'limit': 10,
            'order': fields.contains('start')
                ? 'start desc'
                : (fields.contains('start_time')
                    ? 'start_time desc'
                    : 'id desc'),
          },
        );
        if (rows is! List) continue;

        final normalized = rows
            .whereType<Map>()
            .map((e) => _normalizeOdooMap(Map<String, dynamic>.from(e)))
            .where(_looksLikeRunningTimer)
            .toList(growable: false);
        lastTimerModelUsed = model;
        return normalized;
      } catch (e) {
        if (kDebugMode) debugPrint('timer logs $model: $e');
      }
    }
    return const [];
  }

  static bool _looksLikeRunningTimer(Map<String, dynamic> row) {
    final status = (row['status'] ?? row['state'] ?? '')
        .toString()
        .toLowerCase()
        .trim();
    if (status.contains('run') || status.contains('progress')) return true;
    final end = row['end'] ?? row['end_time'] ?? row['date_end'];
    if (end == null || end == false) return true;
    final endText = end.toString().trim();
    return endText.isEmpty || endText == 'false';
  }

  /// Find customer invoice (`account.move`) id by display bill number.
  /// Draft pharmacy bills often have `name='/'` and bill no. in `display_name`.
  static Future<int?> findCustomerInvoiceId(
    String sessionId,
    String invoiceNumber,
  ) async {
    final name = invoiceNumber.trim();
    if (name.isEmpty) return null;

    final domains = <List<dynamic>>[
      [
        ['display_name', 'ilike', name],
        ['move_type', '=', 'out_invoice'],
      ],
      [
        ['display_name', 'ilike', name],
      ],
      [
        ['name', '=', name],
        ['move_type', '=', 'out_invoice'],
      ],
      [
        ['name', '=', name],
      ],
      [
        ['payment_reference', '=', name],
      ],
      [
        ['ref', '=', name],
      ],
    ];

    for (final domain in domains) {
      try {
        final rows = await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'search_read',
          args: [domain],
          kwargs: {
            'fields': ['id', 'name', 'display_name'],
            'limit': 5,
            'order': 'id desc',
          },
        );
        if (rows is! List || rows.isEmpty) continue;
        for (final raw in rows) {
          if (raw is! Map) continue;
          final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
          final bill = _pharmacyInvoiceNumber(map) ??
              (map['display_name']?.toString() ?? '');
          if (!bill.contains(name) && map['name']?.toString() != name) {
            continue;
          }
          final id = map['id'];
          if (id is int) return id;
          final parsed = int.tryParse(id?.toString() ?? '');
          if (parsed != null) return parsed;
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('findCustomerInvoiceId domain failed: $e');
        }
      }
    }
    return null;
  }

  /// Customer Invoice form fields (`customer_advance_amount` /
  /// `customer_old_balance`) — list API often omits or zeros these.
  ///
  /// [sessionId] must be an Odoo **web** session (`/web/session/authenticate`),
  /// not the Flutter `/api/flutter/login` cookie.
  ///
  /// Fast path: one `read` / `search_read` with known field names (no
  /// `fields_get` round-trip).
  static Future<({double? advance, double? oldBalance})?>
      readCustomerFormBalances(
    String sessionId, {
    List<int> moveIds = const [],
    String? customerName,
  }) async {
    try {
      const fields = <String>[
        'id',
        'customer_advance_amount',
        'customer_old_balance',
        'partner_id',
      ];

      final ids = moveIds.where((id) => id > 0).toSet().take(8).toList();
      if (ids.isNotEmpty) {
        final rows = await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'read',
          args: [ids, fields],
        );
        final hit = _balancesFromMoveRows(rows);
        if (hit != null && _balanceHitUseful(hit)) return hit;
      }

      final name = (customerName ?? '').trim();
      if (name.isEmpty) return null;

      // Single domain — enough for Cash Book and avoids serial search_reads.
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'search_read',
        args: [
          [
            ['partner_id', 'ilike', name],
            ['move_type', '=', 'out_invoice'],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': 3,
          'order': 'id desc',
        },
      );
      final hit = _balancesFromMoveRows(rows);
      if (hit != null && _balanceHitUseful(hit)) return hit;
    } catch (e) {
      if (kDebugMode) debugPrint('readCustomerFormBalances: $e');
    }
    return null;
  }

  /// One round-trip for many invoice ids (Cash Book list prefetch).
  static Future<Map<int, ({double? advance, double? oldBalance})>>
      readMoveBalancesBatch(
    String sessionId,
    List<int> moveIds,
  ) async {
    final out = <int, ({double? advance, double? oldBalance})>{};
    final ids = moveIds.where((id) => id > 0).toSet().toList(growable: false);
    if (ids.isEmpty) return out;
    try {
      const fields = <String>[
        'id',
        'customer_advance_amount',
        'customer_old_balance',
      ];
      // Odoo read stays fast in chunks of ~40.
      for (var i = 0; i < ids.length; i += 40) {
        final chunk = ids.sublist(i, i + 40 > ids.length ? ids.length : i + 40);
        final rows = await callKw(
          sessionId: sessionId,
          model: 'account.move',
          method: 'read',
          args: [chunk, fields],
        );
        if (rows is! List) continue;
        for (final raw in rows) {
          if (raw is! Map) continue;
          final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
          final idRaw = map['id'];
          final id = idRaw is int
              ? idRaw
              : int.tryParse(idRaw?.toString() ?? '');
          if (id == null) continue;
          final adv = _asDouble(map['customer_advance_amount']);
          final old = _asDouble(map['customer_old_balance']);
          if (adv == null && old == null) continue;
          out[id] = (advance: adv, oldBalance: old);
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('readMoveBalancesBatch: $e');
    }
    return out;
  }

  static bool _balanceHitUseful(({double? advance, double? oldBalance}) hit) {
    return (hit.advance != null && hit.advance != 0) ||
        (hit.oldBalance != null && hit.oldBalance != 0);
  }

  static ({double? advance, double? oldBalance})? _balancesFromMoveRows(
    dynamic rows,
  ) {
    if (rows is! List || rows.isEmpty) return null;
    double? advance;
    double? oldBalance;
    for (final raw in rows) {
      if (raw is! Map) continue;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
      final adv = _asDouble(
        map['customer_advance_amount'] ?? map['advance_amount'],
      );
      final old = _asDouble(
        map['customer_old_balance'] ?? map['old_balance'],
      );
      if (adv != null && (advance == null || (advance == 0 && adv != 0))) {
        advance = adv;
      }
      if (old != null && (oldBalance == null || (oldBalance == 0 && old != 0))) {
        oldBalance = old;
      }
      if ((advance != null && advance != 0) ||
          (oldBalance != null && oldBalance != 0)) {
        if (kDebugMode) {
          debugPrint(
            'odoo customer form balances id=${map['id']} '
            'advance=$advance old=$oldBalance',
          );
        }
        return (advance: advance, oldBalance: oldBalance);
      }
    }
    if (advance == null && oldBalance == null) return null;
    return (advance: advance, oldBalance: oldBalance);
  }

  /// Remove a QR-added product line from a draft customer invoice and restore
  /// pharmacy `entry.stock` qty (unlink alone does not always put stock back).
  ///
  /// Returns true when stock was restored and/or the line was removed.
  static Future<bool> removeCustomerInvoiceProduct({
    required String sessionId,
    required String invoiceNumber,
    required String productName,
    String? batch,
    String? potency,
    double quantity = 0,
    int? invoiceId,
    int? stockEntryId,
    /// App stock display id (often differs from Odoo line `stock_entry_id`).
    int? stockDisplayId,
    /// When true, bump `item_qty` before unlink (RPC add deducted it).
    /// Flutter `add_to_invoice` only touches sellable `stock`, which Odoo
    /// puts back on unlink — leave this false to avoid stock climbing.
    bool restoreItemQty = false,
    /// False when add never deducted sellable `stock` but unlink still
    /// restores it — clamp (re-deduct) after unlink so stock does not climb.
    bool sellableStockDeducted = true,
    int? invoiceLineId,
  }) async {
    final moveId = invoiceId ??
        await findCustomerInvoiceId(sessionId, invoiceNumber);
    if (moveId == null) {
      if (kDebugMode) {
        debugPrint(
          'removeCustomerInvoiceProduct: invoice not found '
          '($invoiceNumber / id=$invoiceId)',
        );
      }
      return false;
    }

    final available = await _modelFields(sessionId, 'account.move.line');
    // Never request fields that do not exist (product_name is not on AML).
    const preferred = <String>[
      'id',
      'name',
      'display_type',
      'quantity',
      'product_id',
      'medicine_id',
      'batch_no',
      'batch',
      'lot_id',
      'potency_id',
      'potency',
      'stock_entry_id',
    ];
    final fields = available.isEmpty
        ? const [
            'id',
            'name',
            'display_type',
            'quantity',
            'medicine_id',
            'batch_no',
            'potency_id',
            'stock_entry_id',
          ]
        : preferred
            .where((f) => f == 'id' || available.contains(f))
            .toList(growable: false);

    List<dynamic> lineRows = const [];
    for (final domain in [
      [
        ['move_id', '=', moveId],
        ['display_type', '=', 'product'],
      ],
      [
        ['move_id', '=', moveId],
      ],
    ]) {
      try {
        final result = await callKw(
          sessionId: sessionId,
          model: 'account.move.line',
          method: 'search_read',
          args: [domain],
          kwargs: {'fields': fields, 'limit': 200},
        );
        if (result is List && result.isNotEmpty) {
          lineRows = result;
          break;
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('removeCustomerInvoiceProduct search lines: $e');
        }
      }
    }

    if (lineRows.isEmpty) return false;

    // Prefer known AML id, then shared resolver (handles display id ≠ line
    // stock_entry_id), then product+batch. Hard-requiring stock_entry_id
    // match used to skip every line and show "Could not restore stock".
    int? preferredLineId =
        (invoiceLineId != null && invoiceLineId > 0) ? invoiceLineId : null;
    if (preferredLineId == null) {
      preferredLineId = await resolveCustomerInvoiceLineId(
        sessionId: sessionId,
        invoiceId: moveId,
        stockEntryId: stockEntryId,
        stockDisplayId: stockDisplayId,
        productName: productName,
        batch: batch,
      );
    }

    final wantProduct = productName.trim().toLowerCase();
    final wantBatch = (batch ?? '').trim().toLowerCase();
    final wantPotency = (potency ?? '').trim().toLowerCase();
    final wantEntryIds = <int>{
      if (stockEntryId != null && stockEntryId > 0) stockEntryId,
      if (stockDisplayId != null && stockDisplayId > 0) stockDisplayId,
    };
    var remaining = quantity > 0 ? quantity : double.infinity;

    final toUnlink = <int>[];
    final toReduce = <int, double>{};
    // entry.stock id → qty to put back
    final restoreByEntry = <int, double>{};

    int? lineEntryIdOf(Map<String, dynamic> map) {
      final raw = map['stock_entry_id'];
      if (raw is int) return raw;
      if (raw is List && raw.isNotEmpty) {
        return int.tryParse('${raw.first}');
      }
      return int.tryParse(raw?.toString() ?? '');
    }

    bool productBatchMatch(Map<String, dynamic> map) {
      String many2oneName(dynamic raw) {
        if (raw is List && raw.length >= 2) {
          return raw[1]?.toString().trim().toLowerCase() ?? '';
        }
        return '';
      }

      final lineProduct = (
        map['product_name'] ??
            map['medicine_id_name'] ??
            map['product_id_name'] ??
            map['name'] ??
            ''
      ).toString().trim().toLowerCase();
      final medicineName = many2oneName(map['medicine_id']);
      final productLabel =
          lineProduct.isNotEmpty && lineProduct != 'false'
              ? lineProduct
              : medicineName;
      if (wantProduct.isNotEmpty &&
          productLabel.isNotEmpty &&
          productLabel != wantProduct &&
          !productLabel.contains(wantProduct) &&
          !wantProduct.contains(productLabel)) {
        return false;
      }

      final lineBatch = (
        map['batch'] ??
            map['batch_no'] ??
            map['lot_id_name'] ??
            ''
      ).toString().trim().toLowerCase();
      if (wantBatch.isNotEmpty &&
          lineBatch.isNotEmpty &&
          lineBatch != wantBatch) {
        return false;
      }

      final linePotency = (
        map['potency'] ??
            map['potency_id_name'] ??
            ''
      ).toString().trim().toLowerCase();
      final potencyLabel = linePotency.isNotEmpty && linePotency != 'false'
          ? linePotency
          : many2oneName(map['potency_id']);
      if (wantPotency.isNotEmpty &&
          potencyLabel.isNotEmpty &&
          potencyLabel != wantPotency) {
        return false;
      }
      return true;
    }

    for (final raw in lineRows) {
      if (remaining <= 0) break;
      if (raw is! Map) continue;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));

      final displayType = (map['display_type'] ?? '').toString().trim();
      if (displayType.isNotEmpty &&
          displayType != 'false' &&
          displayType != 'product') {
        continue;
      }

      final idRaw = map['id'];
      final id = idRaw is int
          ? idRaw
          : int.tryParse(idRaw?.toString() ?? '');
      if (id == null) continue;

      final lineEntryId = lineEntryIdOf(map);

      final matchesPreferred =
          preferredLineId != null && preferredLineId == id;
      final matchesEntry = wantEntryIds.isNotEmpty &&
          lineEntryId != null &&
          wantEntryIds.contains(lineEntryId);
      final matchesProduct = productBatchMatch(map);

      // Prefer exact AML id, then stock id, else product+batch (QR display
      // id often differs from the line's stock_entry_id).
      if (preferredLineId != null) {
        if (!matchesPreferred) continue;
      } else if (matchesEntry) {
        // ok
      } else if (!matchesProduct) {
        continue;
      }

      final lineQty =
          (map['quantity'] as num?)?.toDouble() ??
          (map['qty'] as num?)?.toDouble() ??
          0;
      if (lineQty <= 0) continue;

      final entryId = lineEntryId;

      double take;
      if (!remaining.isFinite || remaining >= lineQty - 1e-9) {
        take = lineQty;
        toUnlink.add(id);
        remaining -= lineQty;
      } else {
        take = remaining;
        toReduce[id] = lineQty - remaining;
        remaining = 0;
      }

      if (entryId != null && entryId > 0 && take > 0) {
        restoreByEntry[entryId] = (restoreByEntry[entryId] ?? 0) + take;
      }
    }

    if (toUnlink.isEmpty && toReduce.isEmpty) {
      if (kDebugMode) {
        debugPrint(
          'removeCustomerInvoiceProduct: no matching line on move $moveId '
          'for $productName / $batch entry=$stockEntryId '
          'display=$stockDisplayId lineId=$preferredLineId',
        );
      }
      return false;
    }

    // Flutter `add_to_invoice` deducts sellable `stock` only; Odoo restores it
    // when the line is unlinked. RPC add also deducts `item_qty`, so we only
    // put that field back when [restoreItemQty] is true.
    var stockRestored = false;
    if (restoreItemQty) {
      for (final entry in restoreByEntry.entries) {
        final ok = await _increaseEntryStock(
          sessionId: sessionId,
          entryId: entry.key,
          qty: entry.value,
          includeStockField: false,
        );
        if (ok) stockRestored = true;
      }
    }

    var lineChanged = false;

    if (toUnlink.isNotEmpty) {
      try {
        await callKw(
          sessionId: sessionId,
          model: 'account.move.line',
          method: 'unlink',
          args: [toUnlink],
        );
        lineChanged = true;
        if (kDebugMode) {
          debugPrint(
            'removeCustomerInvoiceProduct unlinked $toUnlink '
            'on move $moveId',
          );
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('removeCustomerInvoiceProduct unlink failed: $e');
        }
        for (final id in toUnlink) {
          try {
            await callKw(
              sessionId: sessionId,
              model: 'account.move.line',
              method: 'write',
              args: [
                [id],
                {'quantity': 0},
              ],
            );
            lineChanged = true;
          } catch (e2) {
            if (kDebugMode) {
              debugPrint('removeCustomerInvoiceProduct qty=0 failed: $e2');
            }
          }
        }
      }
    }

    for (final entry in toReduce.entries) {
      try {
        await callKw(
          sessionId: sessionId,
          model: 'account.move.line',
          method: 'write',
          args: [
            [entry.key],
            {'quantity': entry.value},
          ],
        );
        lineChanged = true;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('removeCustomerInvoiceProduct reduce failed: $e');
        }
      }
    }

    // Tax-error / skipped-deduct path: Odoo still restores sellable stock on
    // unlink even though add never decremented it — clamp back down.
    if (!sellableStockDeducted && restoreByEntry.isNotEmpty) {
      for (final entry in restoreByEntry.entries) {
        final ok = await deductEntrySellableStock(
          sessionId: sessionId,
          entryId: entry.key,
          qty: entry.value,
        );
        if (ok) stockRestored = true;
      }
    }

    return stockRestored || lineChanged;
  }

  static const List<String> _entryStockQtyFieldPriority = [
    'item_qty',
    'stock',
    'qty',
    'quantity',
    'stock_qty',
    'available_qty',
    'remaining_qty',
    'product_qty',
  ];

  static List<String> _entryStockQtyFieldNames(Set<String> available) {
    if (available.isEmpty) {
      return const ['item_qty', 'stock'];
    }
    return _entryStockQtyFieldPriority
        .where(available.contains)
        .toList(growable: false);
  }

  static double _asStockQty(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse('$value') ?? 0;
  }

  static Future<int?> findRecordIdByName(
    String sessionId,
    String model,
    String name, {
    String op = '=',
  }) async {
    try {
      final trimmed = name.trim();
      if (trimmed.isEmpty) return null;
      final result = await callKw(
        sessionId: sessionId,
        model: model,
        method: 'name_search',
        args: [trimmed, [], op, 8],
      );
      if (result is! List || result.isEmpty) return null;
      final want = trimmed.toLowerCase();
      for (final row in result) {
        if (row is List && row.length >= 2) {
          final label = row[1]?.toString().trim().toLowerCase() ?? '';
          if (label == want) {
            final id = row[0];
            if (id is int) return id;
            return int.tryParse('$id');
          }
        }
      }
      final first = result.first;
      if (first is List && first.isNotEmpty) {
        final id = first[0];
        if (id is int) return id;
        return int.tryParse('$id');
      }
    } catch (e) {
      if (kDebugMode) debugPrint('findRecordIdByName $model: $e');
    }
    return null;
  }

  static Future<int?> _findRecordIdInModels(
    String sessionId,
    List<String> models,
    String name,
  ) async {
    for (final model in models) {
      if (_missingModels.contains(model)) continue;
      final id = await findRecordIdByName(sessionId, model, name);
      if (id != null) return id;
    }
    return null;
  }

  /// Update pharmacy `entry.stock` from the stock detail editor.
  static Future<bool> updateEntryStock(
    String sessionId, {
    required int entryStockId,
    String? medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    double? mrp,
    double? itemQty,
    double? stock,
    String? batch,
    String? mfd,
    String? exp,
    String? rack,
    String? hsn,
    double? gst,
    double? holdQty,
  }) async {
    if (entryStockId <= 0) return false;
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return false;

      final writeVals = <String, dynamic>{};

      Future<void> putM2o(
        String field,
        List<String> models,
        String? value,
      ) async {
        if (!available.contains(field) || value == null) return;
        final trimmed = value.trim();
        if (trimmed.isEmpty) return;
        final id = await findOrCreateNamedRecord(
          sessionId,
          models: models,
          name: trimmed,
        );
        if (id != null) writeVals[field] = id;
      }

      // entry.stock.medicine_id is FK → pharmacy.medicine only.
      // product.* ids cause entry_stock_medicine_id_fkey ValidationError.
      await putM2o('medicine_id', const [
        'pharmacy.medicine',
      ], medicine);
      await putM2o('potency_id', const ['pharmacy.potency'], potency);
      await putM2o('packing_id', const [
        'pharmacy.packing',
        'pharmacy.pack',
        'product.packing',
      ], packing);
      await putM2o('pharmacy_company_id', const [
        'pharmacy.company',
      ], company);
      await putM2o('pharmacy_group_id', const [
        'pharmacy.group',
      ], group);
      await putM2o('rack_id', const [
        'pharmacy.rack',
        'stock.rack',
      ], rack);

      void putNum(String field, double? value) {
        if (!available.contains(field) || value == null) return;
        writeVals[field] =
            value == value.roundToDouble() ? value.toInt() : value;
      }

      void putStr(Iterable<String> fields, String? value) {
        if (value == null) return;
        final trimmed = value.trim();
        for (final field in fields) {
          if (!available.contains(field)) continue;
          writeVals[field] = trimmed.isEmpty ? false : trimmed;
          return;
        }
      }

      putNum('mrp', mrp);
      putNum('item_qty', itemQty);
      putNum('stock', stock);
      putNum('gst', gst);
      putNum('tax_percent', gst);
      putNum('gst_percent', gst);
      putNum('tax', gst);
      putNum('hold_qty', holdQty);
      putStr(const ['batch_no', 'batch'], batch);
      putStr(const ['mfd_date', 'mfd', 'manufacture_date', 'manufacturer'], mfd);
      putStr(const ['exp_date', 'exp', 'expiry_date', 'expiry'], exp);
      putStr(const ['rack', 'rack_name'], rack);
      putStr(const ['hsn', 'hsn_code'], hsn);

      if (writeVals.isEmpty) return false;

      await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'write',
        args: [
          [entryStockId],
          writeVals,
        ],
      );
      if (kDebugMode) {
        debugPrint(
          'updateEntryStock #$entryStockId → $writeVals',
        );
      }
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('updateEntryStock failed: $e');
      return false;
    }
  }

  static Future<int?> findOrCreateNamedRecord(
    String sessionId, {
    required List<String> models,
    required String name,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final existing = await _findRecordIdInModels(sessionId, models, trimmed);
    if (existing != null) return existing;
    for (final model in models) {
      if (_missingModels.contains(model)) continue;
      try {
        final created = await callKw(
          sessionId: sessionId,
          model: model,
          method: 'create',
          args: [
            {'name': trimmed},
          ],
        );
        if (created is int) return created;
        final parsed = int.tryParse('$created');
        if (parsed != null) return parsed;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('findOrCreateNamedRecord $model "$trimmed": $e');
        }
      }
    }
    return null;
  }

  static Future<int> nextStockDisplayId(String sessionId) async {
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      final preferDisplay = available.contains('stock_display_id');
      final rows = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'search_read',
        args: const [[]],
        kwargs: {
          'fields': preferDisplay
              ? ['stock_display_id', 'id']
              : ['id'],
          'limit': 1,
          'order': preferDisplay ? 'stock_display_id desc' : 'id desc',
        },
      );
      if (rows is List && rows.isNotEmpty && rows.first is Map) {
        final map = Map<String, dynamic>.from(rows.first as Map);
        final raw = preferDisplay
            ? (map['stock_display_id'] ?? map['id'])
            : map['id'];
        final current = raw is int ? raw : int.tryParse('$raw') ?? 0;
        if (current > 0) return current + 1;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('nextStockDisplayId: $e');
    }
    return 1;
  }

  /// Website stock number from an `entry.stock` row.
  static int? displayIdFromEntryStockRow(Map<String, dynamic> row) {
    return _m2oId(row['stock_display_id']) ??
        _m2oId(row['display_id']) ??
        _m2oId(row['id']);
  }

  static Future<List<String>> searchMedicineNames(String sessionId) {
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.medicine',
      ],
      limit: 2000,
    );
  }

  /// Live filter for New Stock Name — finds TEST* etc. past the A–B master page.
  static Future<List<String>> searchMedicineNamesContaining(
    String sessionId,
    String query, {
    int limit = 80,
  }) {
    final q = query.trim();
    if (q.isEmpty) return Future.value(const []);
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.medicine',
      ],
      limit: limit,
      nameContains: q,
    );
  }

  /// Medicine names from recent / searched stock rows (same source as Stock list).
  static Future<List<String>> searchStockMedicineNames(
    String sessionId,
    String query, {
    int limit = 100,
  }) async {
    final q = query.trim();
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return const [];

      final fields = <String>['id'];
      for (final f in [
        'medicine_id',
        'medicine_name',
        'name',
        'display_name',
        'product_id',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      List<dynamic> domain = const [];
      if (q.isNotEmpty) {
        final clauses = <List<dynamic>>[];
        if (available.contains('medicine_id')) {
          clauses.add(['medicine_id.name', 'ilike', q]);
        }
        if (available.contains('medicine_name')) {
          clauses.add(['medicine_name', 'ilike', q]);
        }
        if (available.contains('name')) {
          clauses.add(['name', 'ilike', q]);
        }
        if (clauses.isEmpty) {
          domain = const [];
        } else if (clauses.length == 1) {
          domain = [clauses.first];
        } else {
          domain = <dynamic>[
            for (var i = 0; i < clauses.length - 1; i++) '|',
            ...clauses,
          ];
        }
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'search_read',
        args: [domain],
        kwargs: {
          'fields': fields,
          'limit': limit,
          'offset': 0,
          'order': 'id desc',
        },
      );
      if (rows is! List) return const [];

      final seen = <String>{};
      final names = <String>[];
      for (final row in rows.whereType<Map>()) {
        final map = _normalizeOdooMap(Map<String, dynamic>.from(row));
        final name = (map['medicine_id_name'] ??
                map['medicine_name'] ??
                map['display_name'] ??
                map['name'] ??
                '')
            .toString()
            .trim();
        if (name.isEmpty || name == 'false') continue;
        if (q.isNotEmpty && !name.toLowerCase().contains(q.toLowerCase())) {
          continue;
        }
        if (seen.add(name.toLowerCase())) names.add(name);
      }
      return names;
    } catch (e) {
      if (kDebugMode) debugPrint('searchStockMedicineNames: $e');
      return const [];
    }
  }

  static Future<List<String>> searchRackNames(String sessionId) {
    return searchPharmacyMasterNames(
      sessionId,
      models: const [
        'pharmacy.rack',
        'stock.rack',
      ],
    );
  }

  /// Create a pharmacy `entry.stock` row (website Stock). Returns the new id.
  static Future<StockItemModel?> createEntryStock(
    String sessionId, {
    String? medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    double? mrp,
    double? itemQty,
    double? stock,
    String? batch,
    String? mfd,
    String? exp,
    String? rack,
    String? hsn,
    double? gst,
    double? holdQty,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'entry.stock');
      if (available.isEmpty) return null;

      final writeVals = <String, dynamic>{};
      // Let Odoo assign `stock_display_id` from its sequence (website number).
      // Writing max(id)+1 here was showing the database row, not the website ID.

      final today = DateTime.now();
      final todayIso =
          '${today.year.toString().padLeft(4, '0')}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      if (available.contains('stock_date')) writeVals['stock_date'] = todayIso;
      if (available.contains('date') && !writeVals.containsKey('date')) {
        writeVals['date'] = todayIso;
      }

      Future<void> putM2oCreate(
        String field,
        List<String> models,
        String? value,
      ) async {
        if (!available.contains(field) || value == null) return;
        final trimmed = value.trim();
        if (trimmed.isEmpty) return;
        final id = await findOrCreateNamedRecord(
          sessionId,
          models: models,
          name: trimmed,
        );
        if (id != null) writeVals[field] = id;
      }

      // entry.stock.medicine_id is FK → pharmacy.medicine only.
      await putM2oCreate('medicine_id', const [
        'pharmacy.medicine',
      ], medicine);
      await putM2oCreate('potency_id', const ['pharmacy.potency'], potency);
      await putM2oCreate('packing_id', const [
        'pharmacy.packing',
        'pharmacy.pack',
        'product.packing',
      ], packing);
      await putM2oCreate('pharmacy_company_id', const [
        'pharmacy.company',
      ], company);
      await putM2oCreate('pharmacy_group_id', const [
        'pharmacy.group',
      ], group);
      await putM2oCreate('rack_id', const [
        'pharmacy.rack',
        'stock.rack',
      ], rack);

      void putNum(String field, double? value) {
        if (!available.contains(field) || value == null) return;
        writeVals[field] =
            value == value.roundToDouble() ? value.toInt() : value;
      }

      void putStr(Iterable<String> fields, String? value) {
        if (value == null) return;
        final trimmed = value.trim();
        for (final field in fields) {
          if (!available.contains(field)) continue;
          writeVals[field] = trimmed.isEmpty ? false : trimmed;
          return;
        }
      }

      putNum('mrp', mrp);
      putNum('item_qty', itemQty);
      putNum('stock', stock);
      putNum('gst', gst);
      putNum('hold_qty', holdQty);
      putStr(const ['batch_no', 'batch'], batch);
      putStr(const ['mfd_date', 'mfd', 'manufacture_date', 'manufacturer'], mfd);
      putStr(const ['exp_date', 'exp', 'expiry_date', 'expiry'], exp);
      putStr(const ['rack', 'rack_name'], rack);
      putStr(const ['hsn', 'hsn_code'], hsn);

      final created = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'create',
        args: [writeVals],
      );
      final entryId = created is int ? created : int.tryParse('$created');
      if (entryId == null) return null;

      // Read website stock number (stock_display_id), not just Odoo row id.
      var displayId = entryId;
      try {
        final fields = <String>['id'];
        if (available.contains('stock_display_id')) {
          fields.add('stock_display_id');
        }
        if (available.contains('display_id')) fields.add('display_id');
        final rows = await callKw(
          sessionId: sessionId,
          model: 'entry.stock',
          method: 'search_read',
          args: [
            [
              ['id', '=', entryId],
            ],
          ],
          kwargs: {'fields': fields, 'limit': 1},
        );
        if (rows is List && rows.isNotEmpty && rows.first is Map) {
          final map = Map<String, dynamic>.from(rows.first as Map);
          displayId = displayIdFromEntryStockRow(map) ?? entryId;
        }
      } catch (_) {}

      if (kDebugMode) {
        debugPrint(
          'createEntryStock #$entryId display=$displayId → $writeVals',
        );
      }

      return StockItemModel(
        stockDisplayId: displayId,
        entryStockId: entryId,
        stockDate: todayIso,
        medicine: (medicine ?? '').trim().isEmpty ? null : medicine!.trim(),
        potency: (potency ?? '').trim().isEmpty ? null : potency!.trim(),
        packing: (packing ?? '').trim().isEmpty ? null : packing!.trim(),
        company: (company ?? '').trim().isEmpty ? null : company!.trim(),
        group: (group ?? '').trim().isEmpty ? null : group!.trim(),
        itemQty: itemQty,
        stock: stock,
        mrp: mrp,
        batch: (batch ?? '').trim().isEmpty ? null : batch!.trim(),
        mfd: (mfd ?? '').trim().isEmpty ? null : mfd!.trim(),
        exp: (exp ?? '').trim().isEmpty ? null : exp!.trim(),
        rack: (rack ?? '').trim().isEmpty ? null : rack!.trim(),
        hsn: (hsn ?? '').trim().isEmpty ? null : hsn!.trim(),
        gst: gst,
        holdQty: holdQty,
        availableStock: stock,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('createEntryStock failed: $e');
      return null;
    }
  }

  /// Adjust pharmacy `entry.stock` quantity fields by [delta] (negative = deduct).
  static Future<bool> _adjustEntryStockFields({
    required String sessionId,
    required int entryId,
    required double delta,
    required bool includeStockField,
    Map<String, dynamic>? currentValues,
  }) async {
    if (delta == 0) return false;

    final available = await _modelFields(sessionId, 'entry.stock');
    var fields = _entryStockQtyFieldNames(available);
    if (!includeStockField) {
      fields = fields.where((f) => f != 'stock').toList(growable: false);
    }
    if (fields.isEmpty) return false;

    final values = <String, dynamic>{};
    if (currentValues != null) {
      for (final field in fields) {
        if (currentValues.containsKey(field)) {
          values[field] = currentValues[field];
        }
      }
    }

    if (values.length < fields.length) {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'entry.stock',
        method: 'read',
        args: [
          [entryId],
          ['id', ...fields],
        ],
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) {
        if (kDebugMode) {
          debugPrint('_adjustEntryStockFields: entry $entryId not readable');
        }
        return false;
      }
      values.addAll(Map<String, dynamic>.from(rows.first as Map));
    }

    final writeVals = <String, dynamic>{};
    for (final field in fields) {
      if (!values.containsKey(field)) continue;
      final current = _asStockQty(values[field]);
      final next = (current + delta).clamp(0, double.infinity);
      writeVals[field] =
          next == next.roundToDouble() ? next.toInt() : next;
    }
    if (writeVals.isEmpty) return false;

    await callKw(
      sessionId: sessionId,
      model: 'entry.stock',
      method: 'write',
      args: [
        [entryId],
        writeVals,
      ],
    );
    if (kDebugMode) {
      debugPrint(
        '_adjustEntryStockFields #$entryId delta=$delta '
        'includeStock=$includeStockField → $writeVals',
      );
    }
    return true;
  }

  /// Put qty back onto pharmacy `entry.stock` after a bill line is removed.
  static Future<bool> _increaseEntryStock({
    required String sessionId,
    required int entryId,
    required double qty,
    bool includeStockField = true,
  }) async {
    if (qty <= 0) return false;
    try {
      return await _adjustEntryStockFields(
        sessionId: sessionId,
        entryId: entryId,
        delta: qty,
        includeStockField: includeStockField,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('_increaseEntryStock failed: $e');
      return false;
    }
  }

  /// Enrich a cheque-clearance row with payment + linked invoice details
  /// (Customer / Resp. Person / Financials / invoice 0458/…).
  ///
  /// Website models:
  /// - `cheque.entry` (CHQ/0023)
  /// - `partner.payment` (PAY/0236) — NEVER `account.payment` (PCSH…)
  /// - `account.move` via cheque `invoice_ids` (0458/…)
  static Future<ChequeClearanceModel?> enrichChequeClearance(
    String sessionId,
    ChequeClearanceModel cheque,
  ) async {
    try {
      var current = cheque;
      List<int> invoiceIds = const [];

      // 1) cheque.entry — source of truth for CHQ + linked invoices + PAY id.
      Map<String, dynamic>? chequeRow;
      if (cheque.id != null) {
        chequeRow = await _readChequeEntry(sessionId, cheque.id!);
      }
      if (chequeRow == null) {
        final serial = cheque.serialNumber?.trim();
        if (serial != null &&
            serial.isNotEmpty &&
            serial.toUpperCase().startsWith('CHQ')) {
          chequeRow = await _findChequeEntryByName(sessionId, serial);
        }
      }

      if (chequeRow != null) {
        invoiceIds = _odooIds(chequeRow['invoice_ids']);
        final payId =
            _asInt(chequeRow['partner_payment_id']) ?? cheque.partnerPaymentId;
        final payName = chequeRow['partner_payment_id_name']?.toString() ??
            ChequeClearanceModel.formatPartnerPaymentName(payId);

        current = current.mergedWith(
          ChequeClearanceModel.fromJson({
            'id': chequeRow['id'] ?? cheque.id,
            'serial_number': chequeRow['name'] ?? cheque.serialNumber,
            'name': chequeRow['name'] ?? cheque.serialNumber,
            'date': chequeRow['date'] ?? cheque.date,
            'cheque_no': chequeRow['cheque_no'] ?? cheque.chequeNumber,
            'cheque_date': chequeRow['cheque_date'] ?? cheque.chequeDate,
            'clearance_date': chequeRow['clearance_date'] ??
                chequeRow['deposit_date'] ??
                cheque.clearanceDate,
            'deposit_date': chequeRow['deposit_date'],
            'cheque_amount': chequeRow['cheque_amount'] ?? cheque.chequeAmount,
            'list_cheque_amount':
                chequeRow['cheque_amount'] ?? cheque.chequeAmount,
            'balance_amount':
                chequeRow['balance_amount'] ?? cheque.balance,
            'list_balance_amount':
                chequeRow['balance_amount'] ?? cheque.balance,
            'partner_id': chequeRow['partner_id'] ?? cheque.partnerId,
            'partner_name':
                chequeRow['partner_id_name'] ?? cheque.partnerName,
            'bank_id_name': chequeRow['bank_id_name'] ?? cheque.bank,
            'bank_name': chequeRow['bank_id_name'] ?? cheque.bank,
            'branch': chequeRow['branch'] ?? cheque.branch,
            'ifsc': chequeRow['ifsc'] ?? cheque.ifsc,
            'state': chequeRow['state'] ?? cheque.state,
            'partner_payment_id': payId,
            'customer_payment': payName,
            'credited_to': chequeRow['bank_id_name'] ?? cheque.bank,
            'validated_by': chequeRow['create_uid_name'],
            'responsible_person': chequeRow['responsible_person'] ??
                chequeRow['responsible_id_name'] ??
                chequeRow['responsible_person_id_name'],
          }),
        );
      }

      // 2) partner.payment (PAY/…) — never account.payment / PCSH.
      //    Customer Payment invoices come from payment lines (all rows),
      //    each with its own pay amount (e.g. 0605/0, 0606/500, 0607/0).
      final payId = current.partnerPaymentId;
      List<_PartnerPaymentLineRef> paymentLines = const [];
      if (payId != null) {
        final paymentRow = await _readPartnerPaymentRow(sessionId, payId);
        if (paymentRow != null) {
          paymentLines =
              await _readPartnerPaymentLines(sessionId, payId);
          if (paymentLines.isEmpty) {
            // Fallback: one2many ids on partner.payment.
            final embeddedLineIds = <int>{
              ..._odooIds(paymentRow['line_ids']),
              ..._odooIds(paymentRow['payment_line_ids']),
              ..._odooIds(paymentRow['invoice_line_ids']),
            };
            if (embeddedLineIds.isNotEmpty) {
              paymentLines = await _readPartnerPaymentLinesByIds(
                sessionId,
                embeddedLineIds.toList(),
              );
            }
          }
          final lineInvoiceIds = <int>{
            ..._odooIds(paymentRow['invoice_ids']),
            ..._odooIds(paymentRow['reconciled_invoice_ids']),
            ...paymentLines.map((e) => e.moveId),
          };
          // Prefer payment-line invoice set (full Customer Payment table).
          if (lineInvoiceIds.isNotEmpty) {
            invoiceIds = lineInvoiceIds.toList();
          }

          final payName = paymentRow['name']?.toString();
          final safePayName =
              (payName != null &&
                      payName.toUpperCase().contains('PCSH'))
                  ? ChequeClearanceModel.formatPartnerPaymentName(payId)
                  : (payName ?? current.displayCustomerPayment);

          current = current.mergedWith(
            ChequeClearanceModel.fromJson({
              'customer_payment': safePayName,
              'partner_payment_id': payId,
              'partner_name':
                  paymentRow['partner_id_name'] ?? current.partnerName,
              'payment_amount': paymentRow['amount'] ??
                  paymentRow['payment_amount'] ??
                  paymentRow['cheque_amount'] ??
                  current.chequeAmount,
              'cheque_amount': current.chequeAmount ??
                  paymentRow['cheque_amount'] ??
                  paymentRow['amount'],
              'list_cheque_amount': current.chequeAmount ??
                  paymentRow['amount'] ??
                  paymentRow['cheque_amount'],
              'advance_amount': paymentRow['advance_amount'] ?? 0,
              'old_balance': paymentRow['old_balance'] ?? 0,
              'payment_mode': paymentRow['payment_mode'] ?? 'Cheque',
              'validated_by': paymentRow['create_uid_name'] ??
                  paymentRow['validated_by_name'] ??
                  current.validatedBy,
              'responsible_person': paymentRow['responsible_person'] ??
                  paymentRow['responsible_id_name'] ??
                  paymentRow['responsible_person_id_name'],
              'date': paymentRow['date'] ??
                  paymentRow['payment_date'] ??
                  current.date,
              'clearance_date':
                  paymentRow['clearance_date'] ?? current.clearanceDate,
              'credited_to': paymentRow['credited_to'] ??
                  paymentRow['bank_id_name'] ??
                  current.creditedTo ??
                  current.bank,
              'cheque_no':
                  paymentRow['cheque_no'] ?? current.chequeNumber,
              'payment_bank': paymentRow['bank_name'] ??
                  paymentRow['bank'] ??
                  paymentRow['cheque_bank'],
              'branch': paymentRow['branch'] ?? current.branch,
              'ifsc': paymentRow['ifsc'] ??
                  paymentRow['ifsc_code'] ??
                  current.ifsc,
            }),
          );
        }
      }

      // 3) Invoices from partner.payment.line (select / balance / pay).
      // Website:
      // - Cheque Details TOTAL AMOUNT = selected line.balance (815), not
      //   cheque.entry.balance_amount (3985).
      // - Customer Payment rows use line.balance + move amount_total +
      //   pay = payment_amount when select=true else 0.
      final chequeSelectedIds = <int>{
        ..._odooIds(chequeRow?['invoice_ids']),
      };
      if (invoiceIds.isNotEmpty || paymentLines.isNotEmpty) {
        final paymentTotal = current.displayPaymentAmount ?? 0;
        final payByMove = <int, double?>{};
        final balanceByMove = <int, double?>{};
        final totalByMove = <int, double?>{};
        final selectedByMove = <int, bool>{};

        for (final line in paymentLines) {
          final selected = line.selected ||
              chequeSelectedIds.contains(line.moveId);
          selectedByMove[line.moveId] = selected;
          balanceByMove[line.moveId] = line.balance;
          if (line.total != null) totalByMove[line.moveId] = line.total;
          // Lines often have no pay_amount — website uses payment total on
          // the selected row only.
          payByMove[line.moveId] = line.payAmount ??
              (selected ? paymentTotal : 0);
        }

        for (final id in chequeSelectedIds) {
          selectedByMove[id] = true;
          payByMove[id] = payByMove[id] ?? paymentTotal;
        }
        for (final id in invoiceIds) {
          selectedByMove.putIfAbsent(id, () => false);
          payByMove.putIfAbsent(
            id,
            () => (selectedByMove[id] == true) ? paymentTotal : 0,
          );
        }

        final orderedIds = <int>[];
        if (paymentLines.isNotEmpty) {
          for (final line in paymentLines) {
            if (!orderedIds.contains(line.moveId)) orderedIds.add(line.moveId);
          }
          for (final id in invoiceIds) {
            if (!orderedIds.contains(id)) orderedIds.add(id);
          }
        } else {
          orderedIds.addAll(invoiceIds);
        }

        final invoices = await _readMovesAsLinkedInvoices(
          sessionId,
          orderedIds,
          payAmountByMove: payByMove,
          balanceByMove: balanceByMove,
          totalByMove: totalByMove,
          selectedByMove: selectedByMove,
          partnerName: current.partnerName,
        );
        if (invoices.isNotEmpty) {
          current = current.copyWith(invoices: invoices);

          // Party Details TOTAL AMOUNT = selected payment-line balance (815).
          double? selectedBalance;
          for (final line in paymentLines) {
            if (line.selected || chequeSelectedIds.contains(line.moveId)) {
              selectedBalance = line.balance;
              break;
            }
          }
          selectedBalance ??= invoices
              .where((e) => e.selected)
              .map((e) => e.balance)
              .whereType<double>()
              .cast<double?>()
              .firstWhere((e) => e != null, orElse: () => null);
          if (selectedBalance != null) {
            current = current.copyWith(balance: selectedBalance);
          }

          final withResp = invoices.where(
            (e) => (e.responsiblePerson ?? '').trim().isNotEmpty,
          );
          final resp = (withResp.isNotEmpty
                  ? withResp.first
                  : invoices.first)
              .responsiblePerson
              ?.trim();
          if (resp != null && resp.isNotEmpty) {
            current = current.copyWith(responsiblePerson: resp);
          }
        }
      }

      current = current.copyWith(
        paymentMode: () {
          final mode = current.paymentMode?.trim();
          if (mode == null || mode.isEmpty) return 'Cheque';
          if (mode.toLowerCase() == 'cheque') return 'Cheque';
          return mode;
        }(),
        advanceAmount: current.advanceAmount ?? 0,
        oldBalance: current.oldBalance ?? 0,
        creditedTo: (current.creditedTo?.trim().isNotEmpty == true)
            ? current.creditedTo
            : current.bank,
        customerPayment: current.hasCustomerPayment
            ? current.displayCustomerPayment
            : current.customerPayment,
      );

      return current;
    } catch (e, s) {
      if (kDebugMode) debugPrint('enrichChequeClearance: $e\n$s');
      return cheque;
    }
  }

  static Future<Map<String, dynamic>?> _findChequeEntryByName(
    String sessionId,
    String name,
  ) async {
    try {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'cheque.entry',
        method: 'search_read',
        args: [
          [
            ['name', '=', name],
          ],
        ],
        kwargs: {
          'fields': ['id', 'name'],
          'limit': 1,
        },
      );
      if (rows is! List || rows.isEmpty || rows.first is! Map) return null;
      final id = _asInt((rows.first as Map)['id']);
      if (id == null) return null;
      return _readChequeEntry(sessionId, id);
    } catch (e) {
      if (kDebugMode) debugPrint('_findChequeEntryByName: $e');
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _readChequeEntry(
    String sessionId,
    int chequeId,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'cheque.entry');
      if (available.isEmpty) return null;
      final fields = <String>['id', 'name'];
      for (final f in const [
        'serial_number',
        'date',
        'cheque_no',
        'cheque_number',
        'cheque_date',
        'clearance_date',
        'deposit_date',
        'cheque_amount',
        'balance_amount',
        'partner_id',
        'bank_id',
        'branch',
        'ifsc',
        'state',
        'partner_payment_id',
        'invoice_ids',
        'responsible_person',
        'responsible_id',
        'user_id',
        'create_uid',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'cheque.entry',
        method: 'read',
        args: [
          [chequeId],
          fields,
        ],
      );
      if (rows is List && rows.isNotEmpty && rows.first is Map) {
        return _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
      }
    } catch (e) {
      if (kDebugMode) debugPrint('_readChequeEntry: $e');
    }
    return null;
  }

  static Future<Map<String, dynamic>?> _readPartnerPaymentRow(
    String sessionId,
    int paymentId,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'partner.payment');
      if (available.isEmpty) return null;
      final fields = <String>['id', 'name'];
      for (final f in const [
        'partner_id',
        'amount',
        'amount_total',
        'payment_amount',
        'date',
        'payment_date',
        'clearance_date',
        'payment_type',
        'payment_mode',
        'journal_id',
        'ref',
        'state',
        'memo',
        'cheque_no',
        'cheque_number',
        'cheque_date',
        'cheque_amount',
        'bank',
        'bank_name',
        'bank_id',
        'branch',
        'ifsc',
        'ifsc_code',
        'advance_amount',
        'old_balance',
        'create_uid',
        'user_id',
        'responsible_person',
        'responsible_id',
        'validated_by',
        'invoice_ids',
        'line_ids',
        'payment_line_ids',
        'credited_to',
        'credit_to',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'read',
        args: [
          [paymentId],
          fields,
        ],
      );
      if (rows is List && rows.isNotEmpty && rows.first is Map) {
        return _normalizeOdooMap(Map<String, dynamic>.from(rows.first as Map));
      }
    } catch (e) {
      if (kDebugMode) debugPrint('_readPartnerPaymentRow: $e');
    }
    return null;
  }

  static Future<ChequeClearanceModel?> _readPartnerPayment(
    String sessionId,
    int paymentId,
  ) async {
    final row = await _readPartnerPaymentRow(sessionId, paymentId);
    if (row == null) return null;
    final name = row['name']?.toString() ?? '';
    final safeName = name.toUpperCase().contains('PCSH')
        ? ChequeClearanceModel.formatPartnerPaymentName(paymentId)
        : (name.isNotEmpty
            ? name
            : ChequeClearanceModel.formatPartnerPaymentName(paymentId));
    return ChequeClearanceModel.fromJson({
      'customer_payment': safeName,
      'partner_payment_id': paymentId,
      'partner_name': row['partner_id_name'],
      'payment_amount': row['amount'] ?? row['payment_amount'],
      'cheque_amount': row['cheque_amount'] ?? row['amount'],
      'list_cheque_amount': row['amount'] ?? row['cheque_amount'],
      'payment_mode': row['payment_mode'] ?? 'Cheque',
      'validated_by': row['create_uid_name'] ?? row['validated_by'],
      // Never fall back to user_id/create_uid (Administrator).
      'responsible_person': row['responsible_person'] ??
          row['responsible_id_name'] ??
          row['responsible_person_id_name'],
      'credited_to': row['credited_to'] ??
          row['bank_id_name'] ??
          row['journal_id_name'],
      'payment_bank': row['bank_name'] ?? row['bank'],
      'cheque_no': row['cheque_no'],
      'branch': row['branch'],
      'ifsc': row['ifsc'] ?? row['ifsc_code'],
      'date': row['date'] ?? row['payment_date'],
      'clearance_date': row['clearance_date'],
      'advance_amount': row['advance_amount'] ?? 0,
      'old_balance': row['old_balance'] ?? 0,
    });
  }

  static String? _cachedPartnerPaymentLinePayField;

  static Future<List<_PartnerPaymentLineRef>> _readPartnerPaymentLines(
    String sessionId,
    int paymentId,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'partner.payment.line');
      if (available.isEmpty) return const [];
      final payField = await _partnerPaymentLinePayFieldName(sessionId);
      final fields = _partnerPaymentLineFields(available, payField: payField);

      String? parentField;
      for (final candidate in const [
        'partner_payment_id',
        'payment_id',
      ]) {
        if (available.contains(candidate)) {
          parentField = candidate;
          break;
        }
      }
      if (parentField == null) return const [];

      final rows = await callKw(
        sessionId: sessionId,
        model: 'partner.payment.line',
        method: 'search_read',
        args: [
          [
            [parentField, '=', paymentId],
          ],
        ],
        kwargs: {
          'fields': fields,
          'limit': 100,
          'order': 'id asc',
        },
      );
      return _parsePartnerPaymentLines(rows, payField: payField);
    } catch (e) {
      if (kDebugMode) debugPrint('_readPartnerPaymentLines: $e');
      return const [];
    }
  }

  static Future<List<_PartnerPaymentLineRef>> _readPartnerPaymentLinesByIds(
    String sessionId,
    List<int> lineIds,
  ) async {
    if (lineIds.isEmpty) return const [];
    try {
      final available = await _modelFields(sessionId, 'partner.payment.line');
      if (available.isEmpty) return const [];
      final payField = await _partnerPaymentLinePayFieldName(sessionId);
      final fields = _partnerPaymentLineFields(available, payField: payField);
      final rows = await callKw(
        sessionId: sessionId,
        model: 'partner.payment.line',
        method: 'read',
        args: [lineIds, fields],
      );
      return _parsePartnerPaymentLines(rows, payField: payField);
    } catch (e) {
      if (kDebugMode) debugPrint('_readPartnerPaymentLinesByIds: $e');
      return const [];
    }
  }

  static List<String> _partnerPaymentLineFields(
    Set<String> available, {
    String? payField,
  }) {
    final fields = <String>['id'];
    // Website "Pay Amount" column = amount_to_pay on partner.payment.line.
    if (payField != null &&
        available.contains(payField) &&
        !fields.contains(payField)) {
      fields.add(payField);
    }
    for (final f in const [
      'move_id',
      'invoice_id',
      'account_move_id',
      'payment_id',
      'partner_payment_id',
      'invoice_number',
      'invoice_date',
      'amount_to_pay',
      'amount',
      'pay_amount',
      'payment_amount',
      'paid_amount',
      'amount_paid',
      'pay',
      'credit',
      'debit',
      'amount_total',
      'total',
      'amount_residual',
      'balance',
      'balance_due',
      'opening_balance',
      'balance_after',
      'status',
      'selected',
      'is_selected',
      'select',
      'responsible_person',
      'responsible_person_id',
    ]) {
      if (available.contains(f) && !fields.contains(f)) fields.add(f);
    }
    return fields;
  }

  /// Resolve the monetary field used as website "Pay Amount".
  /// On this server that is [amount_to_pay] ("Amount to Pay").
  static Future<String?> _partnerPaymentLinePayFieldName(
    String sessionId,
  ) async {
    if (_cachedPartnerPaymentLinePayField != null) {
      return _cachedPartnerPaymentLinePayField;
    }
    try {
      final meta = await callKw(
        sessionId: sessionId,
        model: 'partner.payment.line',
        method: 'fields_get',
        args: const [],
        kwargs: const {
          'attributes': ['string', 'type'],
        },
      );
      if (meta is! Map) return 'amount_to_pay';
      String? fallback;
      for (final entry in meta.entries) {
        if (entry.value is! Map) continue;
        final field = Map<String, dynamic>.from(entry.value as Map);
        if (field['type']?.toString() != 'monetary') continue;
        final key = entry.key.toString();
        final label = (field['string'] ?? '').toString().toLowerCase();
        if (label.contains('amount to pay') ||
            label.contains('pay amount') ||
            label == 'pay' ||
            label.contains('paid amount')) {
          _cachedPartnerPaymentLinePayField = key;
          return key;
        }
        if (fallback == null &&
            (key == 'amount_to_pay' ||
                key == 'amount' ||
                key == 'pay_amount' ||
                key == 'payment_amount')) {
          fallback = key;
        }
      }
      final resolved = fallback ?? 'amount_to_pay';
      _cachedPartnerPaymentLinePayField = resolved;
      return resolved;
    } catch (e) {
      if (kDebugMode) debugPrint('_partnerPaymentLinePayFieldName: $e');
      return 'amount_to_pay';
    }
  }

  static double? _linePayAmountFromMap(
    Map<String, dynamic> map, {
    String? payField,
  }) {
    if (payField != null && map.containsKey(payField)) {
      final v = _asDouble(map[payField]);
      if (v != null) return v;
    }
    // Prefer amount_to_pay — website "Pay Amount" / "Amount to Pay".
    return _asDouble(map['amount_to_pay']) ??
        _asDouble(map['pay_amount']) ??
        _asDouble(map['payment_amount']) ??
        _asDouble(map['paid_amount']) ??
        _asDouble(map['amount_paid']) ??
        _asDouble(map['pay']) ??
        _asDouble(map['credit']) ??
        _asDouble(map['amount']);
  }

  static String? _lineInvoiceLabel(Map<String, dynamic> map) {
    final raw = map['invoice_number']?.toString() ??
        map['invoice_id_name']?.toString() ??
        map['move_id_name']?.toString() ??
        map['account_move_id_name']?.toString();
    if (raw == null || raw.trim().isEmpty || raw == 'false') return null;
    // "R0053 - AJITH, KOLLAM - 2026-08-19" → "R0053"
    final trimmed = raw.trim();
    final m = RegExp(r'^(R\d+|[A-Z]?\d+[/\d-]*)', caseSensitive: false)
        .firstMatch(trimmed);
    if (m != null) return m.group(1);
    final dash = trimmed.split(' - ').first.trim();
    return dash.isNotEmpty ? dash : trimmed;
  }

  static List<_PartnerPaymentLineRef> _parsePartnerPaymentLines(
    dynamic rows, {
    String? payField,
  }) {
    if (rows is! List) return const [];
    final out = <_PartnerPaymentLineRef>[];
    for (final raw in rows) {
      if (raw is! Map) continue;
      final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
      final move = _asInt(map['move_id']) ??
          _asInt(map['invoice_id']) ??
          _asInt(map['account_move_id']);
      if (move == null) continue;
      final pay = _linePayAmountFromMap(map, payField: payField);
      final balance = _asDouble(map['balance']) ??
          _asDouble(map['balance_due']) ??
          _asDouble(map['amount_residual']);
      final total = _asDouble(map['total']) ?? _asDouble(map['amount_total']);
      final label = _lineInvoiceLabel(map);
      final selectedRaw =
          map['selected'] ?? map['is_selected'] ?? map['select'];
      final selected = selectedRaw == true ||
          selectedRaw == 1 ||
          selectedRaw == 'true' ||
          (pay != null && pay > 0);
      out.add(_PartnerPaymentLineRef(
        moveId: move,
        payAmount: pay,
        balance: balance,
        total: total,
        invoiceLabel: label,
        selected: selected,
      ));
    }
    return out;
  }

  static Future<List<ChequeLinkedInvoice>> _readMovesAsLinkedInvoices(
    String sessionId,
    List<int> moveIds, {
    double? payAmount,
    Map<int, double?>? payAmountByMove,
    Map<int, double?>? balanceByMove,
    Map<int, double?>? totalByMove,
    Map<int, bool>? selectedByMove,
    String? partnerName,
  }) async {
    if (moveIds.isEmpty) return const [];
    try {
      final available = await _modelFields(sessionId, 'account.move');
      final fields = <String>['id', 'name', 'display_name'];
      for (final f in const [
        'invoice_date',
        'date',
        'amount_total',
        'amount_untaxed',
        'amount_tax',
        'amount_residual',
        'payment_state',
        'state',
        'partner_id',
        'invoice_user_id',
        'user_id',
        'narration',
        'invoice_number',
        'invoice_no',
        'pharmacy_invoice_number',
        'bill_number',
        'bill_no',
        'total',
        'subtotal',
        'responsible_person',
        'responsible_person_id',
        'billed_by',
        'billed_by_name',
        'salesperson_id',
      ]) {
        if (available.contains(f)) fields.add(f);
      }
      // Pharmacy TOTAL column uses custom `total` when present (0607 → 1183.50).
      for (final key in const ['total', 'amount_total', 'amount_untaxed']) {
        if (!fields.contains(key) && available.contains(key)) {
          fields.add(key);
        }
      }
      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'read',
        args: [moveIds, fields],
      );
      if (rows is! List) return const [];

      final byId = <int, Map<String, dynamic>>{};
      for (final raw in rows.whereType<Map>()) {
        final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
        final id = _asInt(map['id']);
        if (id != null) byId[id] = map;
      }

      final ordered = <Map<String, dynamic>>[];
      for (final id in moveIds) {
        final map = byId[id];
        if (map != null) ordered.add(map);
      }

      return ordered.map((map) {
        final id = _asInt(map['id']);
        final number = _pharmacyInvoiceNumber(map) ??
            map['name']?.toString() ??
            map['display_name']?.toString();
        final paymentState =
            map['payment_state']?.toString() ?? map['state']?.toString();
        final resp = _firstNonEmpty([
          map['responsible_person']?.toString(),
          map['responsible_person_id_name']?.toString(),
          map['billed_by']?.toString(),
          map['billed_by_name']?.toString(),
          map['invoice_user_id_name']?.toString(),
          map['salesperson_id_name']?.toString(),
        ]);
        final linePay = id == null ? null : payAmountByMove?[id];
        final lineBalance = id == null ? null : balanceByMove?[id];
        final lineTotal = id == null ? null : totalByMove?[id];
        final selected = id == null
            ? ((linePay ?? payAmount ?? 0) > 0)
            : (selectedByMove?[id] ?? ((linePay ?? 0) > 0));
        final resolvedPay = payAmountByMove != null
            ? (linePay ?? 0)
            : (linePay ?? payAmount);
        // Prefer pharmacy `total` (website TOTAL) over amount_total when set.
        final resolvedTotal = lineTotal ??
            _asDouble(map['total']) ??
            _asDouble(map['amount_total']) ??
            _asDouble(map['subtotal']) ??
            _asDouble(map['amount_untaxed']);
        // Website BALANCE column = payment-line.balance (not always residual).
        final resolvedBalance =
            lineBalance ?? _asDouble(map['amount_residual']);
        return ChequeLinkedInvoice(
          moveId: id,
          number: number,
          invoiceDate:
              map['invoice_date']?.toString() ?? map['date']?.toString(),
          total: resolvedTotal,
          balance: resolvedBalance,
          payAmount: resolvedPay,
          status: _prettyInvoiceStatus(paymentState),
          responsiblePerson: resp,
          partnerName: map['partner_id_name']?.toString() ?? partnerName,
          narration: map['narration']?.toString(),
          selected: selected,
        );
      }).toList();
    } catch (e) {
      if (kDebugMode) debugPrint('_readMovesAsLinkedInvoices: $e');
      return const [];
    }
  }

  static String? _firstNonEmpty(List<String?> values) {
    for (final value in values) {
      final text = value?.trim();
      if (text == null || text.isEmpty || text == 'false') continue;
      return text;
    }
    return null;
  }

  static String? _prettyInvoiceStatus(String? status) {
    if (status == null || status.trim().isEmpty) return null;
    final raw = status.trim();
    final lower = raw.toLowerCase().replaceAll('_', ' ');
    if (lower == 'in payment') return 'In Payment';
    if (lower == 'not paid') return 'Not Paid';
    if (lower == 'partial' || lower == 'partially paid') return 'Partially Paid';
    return raw[0].toUpperCase() + raw.substring(1);
  }

  static int? _asInt(dynamic value) {
    if (value == null || value == false || value == true) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is List && value.isNotEmpty) {
      return _asInt(value.first);
    }
    return int.tryParse(value.toString());
  }

  /// Load Customer Payment (e.g. PAY/0236) via partner.payment only.
  static Future<ChequeClearanceModel?> fetchCustomerPaymentByName(
    String sessionId,
    String paymentName, {
    ChequeClearanceModel? base,
    int? paymentId,
  }) async {
    final resolvedId = paymentId ??
        base?.partnerPaymentId ??
        _paymentIdFromName(paymentName.trim());
    if (resolvedId == null) return base;

    try {
      // CRITICAL: partner.payment — never account.payment (PCSH…).
      final fromPartner = await _readPartnerPayment(sessionId, resolvedId);
      if (fromPartner != null) {
        return base?.mergedWith(fromPartner) ?? fromPartner;
      }

      // Fallback: search partner.payment by name PAY/0236.
      final name = paymentName.trim();
      if (name.isNotEmpty && name != '—') {
        final rows = await callKw(
          sessionId: sessionId,
          model: 'partner.payment',
          method: 'search_read',
          args: [
            [
              ['name', '=', name],
            ],
          ],
          kwargs: {
            'fields': ['id', 'name'],
            'limit': 1,
          },
        );
        if (rows is List && rows.isNotEmpty && rows.first is Map) {
          final id = _asInt((rows.first as Map)['id']);
          if (id != null) {
            final found = await _readPartnerPayment(sessionId, id);
            if (found != null) {
              return base?.mergedWith(found) ?? found;
            }
          }
        }
      }
      return base;
    } catch (e, s) {
      if (kDebugMode) debugPrint('fetchCustomerPaymentByName: $e\n$s');
      return base;
    }
  }

  static int? _paymentIdFromName(String name) {
    final match = RegExp(r'PAY/0*(\d+)', caseSensitive: false).firstMatch(name);
    if (match == null) return null;
    return int.tryParse(match.group(1) ?? '');
  }

  static Future<int?> findPartnerIdByName(
    String sessionId,
    String name,
  ) =>
      _findPartnerIdByName(sessionId, name);

  /// Create a draft Customer Payment (`partner.payment`) — syncs to website.
  static Future<int?> createPartnerPaymentDraft(
    String sessionId, {
    Map<String, dynamic>? values,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'partner.payment');
      if (available.isEmpty) return null;
      final vals = <String, dynamic>{};
      final incoming = values ?? const <String, dynamic>{};
      for (final entry in incoming.entries) {
        if (available.contains(entry.key) && entry.value != null) {
          vals[entry.key] = entry.value;
        }
      }
      if (available.contains('payment_mode') && !vals.containsKey('payment_mode')) {
        vals['payment_mode'] = 'cash';
      }
      if (available.contains('date') && !vals.containsKey('date')) {
        vals['date'] = _ymd(DateTime.now());
      }
      if (available.contains('clearance_date') &&
          !vals.containsKey('clearance_date')) {
        vals['clearance_date'] = _ymd(DateTime.now());
      }
      if (available.contains('payment_amount') &&
          !vals.containsKey('payment_amount')) {
        vals['payment_amount'] = 0;
      }
      final created = await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'create',
        args: [vals],
      );
      if (created is int) return created;
      if (created is num) return created.toInt();
      return int.tryParse(created?.toString() ?? '');
    } catch (e, s) {
      if (kDebugMode) debugPrint('createPartnerPaymentDraft: $e\n$s');
      rethrow;
    }
  }

  static String _ymd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  /// Write fields on partner.payment (live sync with website form).
  static Future<bool> updatePartnerPayment(
    String sessionId,
    int paymentId,
    Map<String, dynamic> values,
  ) async {
    try {
      final available = await _modelFields(sessionId, 'partner.payment');
      if (available.isEmpty) return false;
      final vals = <String, dynamic>{};
      for (final entry in values.entries) {
        if (!available.contains(entry.key)) continue;
        vals[entry.key] = entry.value;
      }
      if (vals.isEmpty) return true;
      await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'write',
        args: [
          [paymentId],
          vals,
        ],
      );
      return true;
    } catch (e, s) {
      if (kDebugMode) debugPrint('updatePartnerPayment: $e\n$s');
      rethrow;
    }
  }

  /// Payment mode selection labels from partner.payment.payment_mode.
  static Future<List<String>> partnerPaymentModes(String sessionId) async {
    try {
      final meta = await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'fields_get',
        args: [
          ['payment_mode'],
        ],
        kwargs: const {
          'attributes': ['type', 'string', 'selection'],
        },
      );
      if (meta is! Map) {
        return const ['Cash', 'Cheque', 'Bank', 'UPI'];
      }
      final field = meta['payment_mode'];
      if (field is! Map) return const ['Cash', 'Cheque', 'Bank', 'UPI'];
      final selection = field['selection'];
      if (selection is! List || selection.isEmpty) {
        return const ['Cash', 'Cheque', 'Bank', 'UPI'];
      }
      final labels = <String>[];
      for (final row in selection) {
        if (row is List && row.length >= 2) {
          final label = row[1]?.toString().trim() ?? '';
          if (label.isNotEmpty) labels.add(label);
        }
      }
      return labels.isEmpty
          ? const ['Cash', 'Cheque', 'Bank', 'UPI']
          : labels;
    } catch (e) {
      if (kDebugMode) debugPrint('partnerPaymentModes: $e');
      return const ['Cash', 'Cheque', 'Bank', 'UPI'];
    }
  }

  static String partnerPaymentModeValue(String label) {
    final lower = label.trim().toLowerCase();
    if (lower.contains('cheque') || lower.contains('check')) return 'cheque';
    if (lower.contains('bank')) return 'bank';
    if (lower.contains('upi')) return 'upi';
    if (lower.contains('card')) return 'card';
    return 'cash';
  }

  /// Open invoices shown on Customer Payment = partner.payment.line rows.
  static Future<List<ChequeLinkedInvoice>> invoicesFromPartnerPayment(
    String sessionId,
    int paymentId, {
    double? defaultPayAmount,
  }) async {
    var lines = await _readPartnerPaymentLines(sessionId, paymentId);
    if (lines.isEmpty) {
      // Fallback: read embedded line ids then parse.
      final header = await _readPartnerPaymentRow(sessionId, paymentId);
      if (header == null) return const [];
      final lineIds = <int>{
        ..._odooIds(header['payment_line_ids']),
        ..._odooIds(header['line_ids']),
      };
      if (lineIds.isEmpty) return const [];
      lines = await _readPartnerPaymentLinesByIds(sessionId, lineIds.toList());
    }
    if (lines.isEmpty) return const [];

    final allocated = _allocatePartnerPaymentLinePays(
      lines,
      defaultPayAmount: defaultPayAmount,
    );
    final payByMove = <int, double?>{};
    final balanceByMove = <int, double?>{};
    final totalByMove = <int, double?>{};
    final selectedByMove = <int, bool>{};
    final moveIds = <int>[];
    for (final line in lines) {
      moveIds.add(line.moveId);
      final selected = line.selected || ((line.payAmount ?? 0) > 0);
      selectedByMove[line.moveId] = selected;
      balanceByMove[line.moveId] = line.balance;
      if (line.total != null) totalByMove[line.moveId] = line.total;
      payByMove[line.moveId] = allocated[line.moveId] ?? 0;
    }

    final enriched = await _readMovesAsLinkedInvoices(
      sessionId,
      moveIds,
      payAmountByMove: payByMove,
      balanceByMove: balanceByMove,
      totalByMove: totalByMove,
      selectedByMove: selectedByMove,
    );
    if (enriched.isNotEmpty) return enriched;
    return _linesToLinkedInvoices(lines, defaultPayAmount: defaultPayAmount);
  }

  /// Use [amount_to_pay] when present; otherwise fall back for single-select.
  static Map<int, double> _allocatePartnerPaymentLinePays(
    List<_PartnerPaymentLineRef> lines, {
    double? defaultPayAmount,
  }) {
    final out = <int, double>{};
    var anyExplicit = false;
    for (final line in lines) {
      if (line.payAmount != null) {
        anyExplicit = true;
        out[line.moveId] = line.payAmount!;
      }
    }
    if (anyExplicit) {
      for (final line in lines) {
        out.putIfAbsent(line.moveId, () => 0);
      }
      return out;
    }
    final selected = lines
        .where((l) => l.selected || ((l.payAmount ?? 0) > 0))
        .toList(growable: false);
    if (selected.length == 1 && (defaultPayAmount ?? 0) > 0) {
      out[selected.first.moveId] = defaultPayAmount!;
    }
    for (final line in lines) {
      out.putIfAbsent(line.moveId, () => 0);
    }
    return out;
  }

  static List<ChequeLinkedInvoice> _linesToLinkedInvoices(
    List<_PartnerPaymentLineRef> lines, {
    double? defaultPayAmount,
  }) {
    final allocated = _allocatePartnerPaymentLinePays(
      lines,
      defaultPayAmount: defaultPayAmount,
    );
    return lines.map((line) {
      final selected = line.selected || ((line.payAmount ?? 0) > 0);
      final pay = allocated[line.moveId] ?? 0;
      final number = (line.invoiceLabel ?? '').trim().isNotEmpty
          ? line.invoiceLabel
          : 'INV/${line.moveId}';
      return ChequeLinkedInvoice(
        moveId: line.moveId,
        number: number,
        total: line.total,
        balance: line.balance,
        payAmount: pay,
        selected: selected,
        status: selected
            ? 'In Payment'
            : ((line.balance ?? 0) > 0 ? 'Not Paid' : 'Paid'),
      );
    }).toList();
  }

  /// Open customer invoices for the payment form table.
  static Future<List<ChequeLinkedInvoice>> openInvoicesForPartner(
    String sessionId, {
    int? partnerId,
    String? partnerName,
  }) async {
    try {
      final domain = <dynamic>[
        ['move_type', '=', 'out_invoice'],
        ['state', '=', 'posted'],
        ['payment_state', 'in', ['not_paid', 'partial', 'in_payment']],
      ];
      if (partnerId != null) {
        domain.add(['partner_id', '=', partnerId]);
      } else if ((partnerName ?? '').trim().isNotEmpty) {
        domain.add([
          'partner_id.name',
          'ilike',
          partnerName!.split(',').first.trim(),
        ]);
      } else {
        return const [];
      }

      final available = await _modelFields(sessionId, 'account.move');
      final fields = <String>['id', 'name', 'display_name'];
      for (final f in const [
        'invoice_date',
        'date',
        'amount_total',
        'amount_residual',
        'payment_state',
        'state',
        'partner_id',
        'responsible_person',
        'responsible_person_id',
        'total',
        'narration',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      final rows = await callKw(
        sessionId: sessionId,
        model: 'account.move',
        method: 'search_read',
        args: [domain],
        kwargs: {
          'fields': fields,
          'limit': 50,
          'order': 'invoice_date desc, id desc',
        },
      );
      if (rows is! List) return const [];
      return rows.whereType<Map>().map((raw) {
        final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
        final number = _pharmacyInvoiceNumber(map) ??
            map['name']?.toString() ??
            map['display_name']?.toString();
        return ChequeLinkedInvoice(
          moveId: _asInt(map['id']),
          number: number,
          invoiceDate:
              map['invoice_date']?.toString() ?? map['date']?.toString(),
          total: _asDouble(map['total']) ?? _asDouble(map['amount_total']),
          balance: _asDouble(map['amount_residual']),
          payAmount: 0,
          status: _prettyInvoiceStatus(
            map['payment_state']?.toString() ?? map['state']?.toString(),
          ),
          responsiblePerson: map['responsible_person']?.toString() ??
              map['responsible_person_id_name']?.toString(),
          partnerName: map['partner_id_name']?.toString() ?? partnerName,
          narration: map['narration']?.toString(),
          selected: false,
        );
      }).toList();
    } catch (e) {
      if (kDebugMode) debugPrint('openInvoicesForPartner: $e');
      return const [];
    }
  }

  static Future<Map<String, dynamic>?> readPartnerPaymentHeader(
    String sessionId,
    int paymentId,
  ) async {
    return _readPartnerPaymentRow(sessionId, paymentId);
  }

  /// Cash Book YOU GOT source: confirmed customer payments + allocated bills.
  ///
  /// Uses website `partner.payment` / `partner.payment.line` (never account.payment).
  /// Cancelled payments are excluded so Cancel on the website removes them here.
  static Future<List<Map<String, dynamic>>> fetchPartnerPaymentsForCashBook(
    String sessionId, {
    int limit = 400,
  }) async {
    try {
      final available = await _modelFields(sessionId, 'partner.payment');
      if (available.isEmpty) return const [];

      final fields = <String>['id', 'name'];
      for (final f in const [
        'partner_id',
        'amount',
        'amount_total',
        'payment_amount',
        'date',
        'payment_date',
        'create_date',
        'write_date',
        'payment_mode',
        'state',
        'line_ids',
        'payment_line_ids',
        'invoice_ids',
      ]) {
        if (available.contains(f)) fields.add(f);
      }

      final domain = <dynamic>[];
      if (available.contains('state')) {
        domain.add([
          'state',
          'not in',
          ['cancel', 'cancelled', 'canceled'],
        ]);
      }

      final order = available.contains('create_date')
          ? 'create_date desc, id desc'
          : (available.contains('date') ? 'date desc, id desc' : 'id desc');

      final rows = await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'search_read',
        args: [domain],
        kwargs: {
          'fields': fields,
          'limit': limit,
          'order': order,
        },
      );
      if (rows is! List || rows.isEmpty) return const [];

      final payments = <Map<String, dynamic>>[];
      final paymentIds = <int>[];
      for (final raw in rows) {
        if (raw is! Map) continue;
        final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
        final state = (map['state'] ?? '').toString().toLowerCase().trim();
        if (state == 'cancel' ||
            state == 'cancelled' ||
            state == 'canceled') {
          continue;
        }
        final id = _asInt(map['id']);
        if (id != null) paymentIds.add(id);
        payments.add(map);
      }
      if (payments.isEmpty) return const [];

      final linesByPayment = await _readPartnerPaymentLinesByPaymentIds(
        sessionId,
        paymentIds,
      );

      // Collect every move id so we can resolve R0053-style pharmacy numbers
      // and live residuals (website Balance column).
      final allMoveIds = <int>{};
      for (final payment in payments) {
        final id = _asInt(payment['id']);
        var lines = id == null
            ? const <_PartnerPaymentLineRef>[]
            : (linesByPayment[id] ?? const <_PartnerPaymentLineRef>[]);
        if (lines.isEmpty && id != null) {
          // Same fallback as Customer Payment form / cheque flow.
          final embedded = <int>{
            ..._odooIds(payment['payment_line_ids']),
            ..._odooIds(payment['line_ids']),
          };
          if (embedded.isNotEmpty) {
            lines = await _readPartnerPaymentLinesByIds(
              sessionId,
              embedded.toList(),
            );
            if (lines.isNotEmpty) {
              linesByPayment[id] = lines;
            }
          }
          if (lines.isEmpty) {
            lines = await _readPartnerPaymentLines(sessionId, id);
            if (lines.isNotEmpty) linesByPayment[id] = lines;
          }
        }
        for (final line in lines) {
          allMoveIds.add(line.moveId);
        }
        for (final moveId in _odooIds(payment['invoice_ids'])) {
          allMoveIds.add(moveId);
        }
      }

      final moveDetails = await _readMovesAsLinkedInvoices(
        sessionId,
        allMoveIds.toList(growable: false),
      );
      final moveById = <int, ChequeLinkedInvoice>{
        for (final m in moveDetails)
          if (m.moveId != null) m.moveId!: m,
      };

      final out = <Map<String, dynamic>>[];
      for (final payment in payments) {
        final id = _asInt(payment['id']);
        final lines = id == null
            ? const <_PartnerPaymentLineRef>[]
            : (linesByPayment[id] ?? const <_PartnerPaymentLineRef>[]);

        final paymentAmount = _asDouble(payment['payment_amount']) ??
            _asDouble(payment['amount']) ??
            _asDouble(payment['amount_total']) ??
            0;

        final allocated = _allocatePartnerPaymentLinePays(
          lines,
          defaultPayAmount: paymentAmount,
        );
        // Website invoices table: every payment line (incl. Pay Amount 0).
        final invoiceMaps = <Map<String, dynamic>>[];
        for (final line in lines) {
          final move = moveById[line.moveId];
          final selected = line.selected || ((line.payAmount ?? 0) > 0.0001);
          final pay = allocated[line.moveId] ?? 0;
          final number = (line.invoiceLabel ?? '').trim().isNotEmpty
              ? line.invoiceLabel!.trim()
              : (move?.number ?? 'R${line.moveId}');
          // Prefer payment-line balance (website Balance), then live residual.
          final balance = line.balance ?? move?.balance;
          invoiceMaps.add({
            'invoice_id': line.moveId,
            'move_id': line.moveId,
            'id': line.moveId,
            'invoice_number': number,
            'name': number,
            'invoice_date': move?.invoiceDate,
            'allocated_amount': pay,
            'pay_amount': pay,
            'amount_to_pay': pay,
            'total': line.total ?? move?.total,
            'balance': balance,
            'status': move?.status ??
                (selected
                    ? ((line.balance ?? move?.balance ?? 0) <= 0.0001
                        ? 'Paid'
                        : 'Partially Paid')
                    : 'Partially Paid'),
            'responsible_person': move?.responsiblePerson,
            'selected': selected,
          });
        }

        // If line model is empty, still attach account.move rows from invoice_ids.
        if (invoiceMaps.isEmpty) {
          for (final moveId in _odooIds(payment['invoice_ids'])) {
            final move = moveById[moveId];
            if (move == null) continue;
            invoiceMaps.add({
              'invoice_id': moveId,
              'move_id': moveId,
              'id': moveId,
              'invoice_number': move.number,
              'name': move.number,
              'invoice_date': move.invoiceDate,
              'allocated_amount': move.payAmount ?? 0,
              'pay_amount': move.payAmount ?? 0,
              'total': move.total,
              'balance': move.balance,
              'status': move.status,
              'responsible_person': move.responsiblePerson,
              'selected': move.selected,
            });
          }
        }

        final amount = paymentAmount > 0.0001
            ? paymentAmount
            : invoiceMaps.fold<double>(
                0,
                (s, m) => s + ((m['pay_amount'] as num?)?.toDouble() ?? 0),
              );

        if (amount <= 0.0001 && invoiceMaps.isEmpty) continue;

        out.add({
          'id': id,
          'payment_id': id,
          'partner_payment_id': id,
          'name': payment['name'],
          'payment_name': payment['name'],
          'customer_name': payment['partner_id_name'],
          'partner_name': payment['partner_id_name'],
          'partner_id': payment['partner_id'],
          'amount': amount,
          'payment_amount': amount,
          'payment_mode': payment['payment_mode'],
          'state': payment['state'],
          'create_date': payment['create_date'],
          'write_date': payment['write_date'],
          'date': payment['date'] ?? payment['payment_date'],
          'payment_date': payment['payment_date'] ?? payment['date'],
          'invoices': invoiceMaps,
          'invoice_ids': invoiceMaps,
        });
      }
      if (kDebugMode) {
        debugPrint(
          'cash book partner.payment loaded=${out.length} '
          '(excluded cancelled)',
        );
      }
      return out;
    } catch (e, s) {
      if (kDebugMode) {
        debugPrint('fetchPartnerPaymentsForCashBook: $e\n$s');
      }
      return const [];
    }
  }

  static Future<Map<int, List<_PartnerPaymentLineRef>>>
      _readPartnerPaymentLinesByPaymentIds(
    String sessionId,
    List<int> paymentIds,
  ) async {
    final result = <int, List<_PartnerPaymentLineRef>>{};
    if (paymentIds.isEmpty) return result;
    try {
      final available = await _modelFields(sessionId, 'partner.payment.line');
      if (available.isEmpty) return result;
      final payField = await _partnerPaymentLinePayFieldName(sessionId);
      final fields = _partnerPaymentLineFields(available, payField: payField);
      String? parentField;
      for (final candidate in const [
        'partner_payment_id',
        'payment_id',
      ]) {
        if (available.contains(candidate)) {
          parentField = candidate;
          if (!fields.contains(candidate)) fields.add(candidate);
          break;
        }
      }
      if (parentField == null) return result;

      // Chunk to avoid huge domains.
      const chunk = 80;
      for (var i = 0; i < paymentIds.length; i += chunk) {
        final slice = paymentIds.sublist(
          i,
          i + chunk > paymentIds.length ? paymentIds.length : i + chunk,
        );
        final rows = await callKw(
          sessionId: sessionId,
          model: 'partner.payment.line',
          method: 'search_read',
          args: [
            [
              [parentField, 'in', slice],
            ],
          ],
          kwargs: {
            'fields': fields,
            'limit': slice.length * 40,
            'order': 'id asc',
          },
        );
        if (rows is! List) continue;
        for (final raw in rows) {
          if (raw is! Map) continue;
          final map = _normalizeOdooMap(Map<String, dynamic>.from(raw));
          final parentId = _asInt(map[parentField]);
          if (parentId == null) continue;
          final parsed = _parsePartnerPaymentLines([map], payField: payField);
          if (parsed.isEmpty) continue;
          result.putIfAbsent(parentId, () => []).addAll(parsed);
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('_readPartnerPaymentLinesByPaymentIds: $e');
      }
    }
    return result;
  }

  /// Run website button on partner.payment (Pay Bill / Confirm / Cancel).
  static Future<bool> runPartnerPaymentAction(
    String sessionId,
    int paymentId,
    List<String> methodCandidates,
  ) async {
    Object? lastError;
    for (final method in methodCandidates) {
      try {
        await callKw(
          sessionId: sessionId,
          model: 'partner.payment',
          method: method,
          args: [
            [paymentId],
          ],
        );
        return true;
      } catch (e) {
        lastError = e;
        if (kDebugMode) {
          debugPrint('partner.payment.$method failed: $e');
        }
      }
    }
    if (lastError != null) throw Exception(lastError.toString());
    return false;
  }

  static Future<bool> confirmPartnerPayment(
    String sessionId,
    int paymentId,
  ) =>
      runPartnerPaymentAction(sessionId, paymentId, const [
        'action_confirm',
        'button_confirm',
        'action_validate',
        'action_post',
        'button_validate',
      ]);

  static Future<bool> payBillPartnerPayment(
    String sessionId,
    int paymentId,
  ) =>
      runPartnerPaymentAction(sessionId, paymentId, const [
        'action_pay_bill',
        'button_pay_bill',
        'action_pay',
        'button_pay',
        'action_register_payment',
      ]);

  static Future<bool> cancelPartnerPayment(
    String sessionId,
    int paymentId,
  ) async {
    try {
      final ok = await runPartnerPaymentAction(sessionId, paymentId, const [
        'action_cancel',
        'button_cancel',
        'action_draft',
      ]);
      if (ok) return true;
    } catch (_) {}
    try {
      await callKw(
        sessionId: sessionId,
        model: 'partner.payment',
        method: 'unlink',
        args: [
          [paymentId],
        ],
      );
      return true;
    } catch (e) {
      if (kDebugMode) debugPrint('cancelPartnerPayment unlink: $e');
      rethrow;
    }
  }

  static String? _cachedAccountMoveReportName;

  /// Prefer pharmacy / tax invoice QWeb PDF (website layout with QR).
  static Future<String?> resolveAccountMovePdfReportName(
    String sessionId,
  ) async {
    if (_cachedAccountMoveReportName != null) {
      return _cachedAccountMoveReportName;
    }
    try {
      final rows = await callKw(
        sessionId: sessionId,
        model: 'ir.actions.report',
        method: 'search_read',
        args: [
          [
            ['model', '=', 'account.move'],
            ['report_type', '=', 'qweb-pdf'],
          ],
        ],
        kwargs: {
          'fields': ['name', 'report_name'],
          'limit': 80,
        },
      );
      if (rows is! List || rows.isEmpty) return null;

      String? best;
      var bestScore = -1;
      for (final raw in rows) {
        if (raw is! Map) continue;
        final name = '${raw['name'] ?? ''}'.toLowerCase();
        final report = '${raw['report_name'] ?? ''}'.toLowerCase();
        final hay = '$name $report';
        if (report.isEmpty) continue;
        if (hay.contains('payment') ||
            hay.contains('credit note') ||
            hay.contains('refund') ||
            hay.contains('delivery')) {
          continue;
        }
        var score = 0;
        if (hay.contains('pharmacy')) score += 8;
        if (hay.contains('homeo')) score += 6;
        if (hay.contains('tax')) score += 5;
        if (hay.contains('qr')) score += 5;
        if (hay.contains('cash') || hay.contains('credit')) score += 3;
        if (hay.contains('invoice')) score += 2;
        if (report.contains('account.report_invoice')) score += 1;
        if (score > bestScore) {
          bestScore = score;
          best = raw['report_name']?.toString();
        }
      }
      best ??= (rows.first as Map)['report_name']?.toString();
      if (best != null && best.isNotEmpty) {
        _cachedAccountMoveReportName = best;
      }
      return _cachedAccountMoveReportName;
    } catch (e) {
      if (kDebugMode) debugPrint('resolveAccountMovePdfReportName: $e');
      return null;
    }
  }

  /// Server PDF for a customer invoice (same website report layout / QR).
  static Future<Uint8List?> fetchAccountMovePdfBytes(
    String sessionId,
    int invoiceId,
  ) async {
    if (!AppConfig.odooRpcEnabled) return null;
    if (invoiceId <= 0) return null;

    final reportName = await resolveAccountMovePdfReportName(sessionId);
    if (reportName == null || reportName.isEmpty) return null;

    // 1) HTTP report route used by the website Print button.
    try {
      final uri = Uri.parse(
        '${AppConfig.odooBaseUrl}report/pdf/$reportName/$invoiceId',
      );
      final response = await http
          .get(
            uri,
            headers: {
              'Accept': 'application/pdf,*/*',
              'Cookie': SessionHelper.cookie(sessionId),
              'User-Agent': SessionHelper.jsonUserAgent,
            },
          )
          .timeout(const Duration(seconds: 60));
      if (response.statusCode >= 200 &&
          response.statusCode < 300 &&
          _looksLikePdf(response.bodyBytes)) {
        return response.bodyBytes;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('fetchAccountMovePdfBytes http: $e');
    }

    // 2) RPC render (Odoo 14+).
    try {
      final result = await callKw(
        sessionId: sessionId,
        model: 'ir.actions.report',
        method: '_render_qweb_pdf',
        args: [
          reportName,
          [invoiceId],
        ],
      );
      final bytes = _pdfBytesFromRpc(result);
      if (bytes != null) return bytes;
    } catch (e) {
      if (kDebugMode) debugPrint('fetchAccountMovePdfBytes rpc: $e');
    }

    return null;
  }

  static bool _looksLikePdf(Uint8List bytes) {
    if (bytes.length < 5) return false;
    return bytes[0] == 0x25 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x44 &&
        bytes[3] == 0x46;
  }

  static Uint8List? _pdfBytesFromRpc(dynamic result) {
    if (result == null) return null;
    if (result is Uint8List) {
      return _looksLikePdf(result) ? result : null;
    }
    if (result is List && result.isNotEmpty) {
      final first = result.first;
      if (first is Uint8List && _looksLikePdf(first)) return first;
      if (first is String) {
        try {
          final decoded = base64Decode(first);
          if (_looksLikePdf(decoded)) return decoded;
        } catch (_) {}
      }
      if (first is List) {
        try {
          final bytes = Uint8List.fromList(first.cast<int>());
          if (_looksLikePdf(bytes)) return bytes;
        } catch (_) {}
      }
    }
    if (result is String) {
      try {
        final decoded = base64Decode(result);
        if (_looksLikePdf(decoded)) return decoded;
      } catch (_) {}
    }
    return null;
  }

  static double? _asDouble(dynamic value) {
    if (value == null || value == false) return null;
    if (value is num) return value.toDouble();
    return double.tryParse(value.toString().replaceAll(',', '').trim());
  }
}
