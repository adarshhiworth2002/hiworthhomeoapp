import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../models/invoice_summary_model.dart';
import '../../models/stock_item_model.dart';
import '../../viewModels/amount_book_viewmodel.dart';
import '../../viewModels/customer_invoice_viewmodel.dart';
import '../../viewModels/customer_med_viewModel.dart';
import '../../viewModels/login_viewmodel.dart';
import '../services/WebApi/web_api_impl.dart';
import '../services/api_request_helper.dart';
import '../services/api_response_helper.dart';
import '../services/bill_name_store.dart';
import '../services/calendar_date.dart';
import '../services/endPoints.dart';
import '../services/invoice_calc_helper.dart';
import '../services/invoice_detail_service.dart';
import '../services/invoice_draft_helper.dart';
import '../services/invoice_helper.dart';
import '../services/appConfig.dart';
import '../services/auth_session_store.dart';
import '../services/flutter_customer_invoice_web_api.dart';
import '../services/flutter_stock_web_api.dart';
import '../services/invoice_stock_restore_helper.dart';
import '../services/live_data_sync.dart';
import '../services/odoo_rpc_helper.dart';
import '../services/payment_book_service.dart';
import '../services/payment_history_service.dart';
import '../services/stock_date_parser.dart';
import '../widgets/app_responsive.dart';
import '../widgets/system_safe.dart';
import '../../models/qr_model.dart';
import 'add_to_customer.dart';
import 'live_refresh_mixin.dart';
import '../theme.dart';

class _NamedOption {
  const _NamedOption({
    required this.name,
    this.id,
    this.address,
    this.phone,
    this.defaultPaymentMode,
    this.creditLimitAmount,
    this.isB2b,
  });

  final String name;
  final int? id;
  final String? address;
  final String? phone;
  /// Website payment mode label: Cash / Credit / …
  final String? defaultPaymentMode;
  /// `pharmacy.customer.credit_limit_amount` from Odoo.
  final double? creditLimitAmount;
  /// B2B → A series; B2C / retail → R series.
  final bool? isB2b;

  _NamedOption copyWith({
    String? name,
    int? id,
    String? address,
    String? phone,
    String? defaultPaymentMode,
    double? creditLimitAmount,
    bool? isB2b,
  }) {
    return _NamedOption(
      name: name ?? this.name,
      id: id ?? this.id,
      address: address ?? this.address,
      phone: phone ?? this.phone,
      defaultPaymentMode: defaultPaymentMode ?? this.defaultPaymentMode,
      creditLimitAmount: creditLimitAmount ?? this.creditLimitAmount,
      isB2b: isB2b ?? this.isB2b,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _NamedOption &&
      other.name.toLowerCase() == name.toLowerCase() &&
      other.id == id;

  @override
  int get hashCode => Object.hash(name.toLowerCase(), id);
}

/// One row per customer name (case-insensitive). Keeps the best id/details.
List<_NamedOption> _dedupeNamedOptionsByName(Iterable<_NamedOption> items) {
  final map = <String, _NamedOption>{};
  for (final raw in items) {
    final name = raw.name.trim();
    if (name.isEmpty) continue;
    final key = name.toLowerCase();
    final prev = map[key];
    if (prev == null) {
      map[key] = raw.copyWith(name: name);
      continue;
    }
    map[key] = prev.copyWith(
      // Prefer an id when either side has one; incoming non-null wins so
      // website master can replace a stale Odoo/history id for the same name.
      id: raw.id ?? prev.id,
      name: name,
      address: raw.address ?? prev.address,
      phone: raw.phone ?? prev.phone,
      defaultPaymentMode: raw.defaultPaymentMode ?? prev.defaultPaymentMode,
      creditLimitAmount: raw.creditLimitAmount ?? prev.creditLimitAmount,
      isB2b: raw.isB2b ?? prev.isB2b,
    );
  }
  return map.values.toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
}

/// Website `cus.discount` row for Discount Category.
class _DiscountCategoryOption {
  const _DiscountCategoryOption({
    required this.id,
    required this.name,
    required this.discountType,
    required this.rate,
    required this.displayName,
  });

  final int id;
  final String name;
  /// `percentage` or `amount` (website selection keys).
  final String discountType;
  final double rate;
  final String displayName;

  /// App UI label: Percentage / Rupees.
  String get uiDiscountType =>
      discountType == 'amount' ? 'Rupees' : 'Percentage';

  factory _DiscountCategoryOption.fromOdoo(Map<String, dynamic> json) {
    final id = json['id'] is int
        ? json['id'] as int
        : int.tryParse('${json['id']}') ?? 0;
    final name = (json['cus_dis'] ?? json['name'] ?? '').toString().trim();
    final type = (json['discount_type'] ?? 'percentage')
        .toString()
        .trim()
        .toLowerCase();
    final rateRaw = json['percentage'];
    final rate = rateRaw is num
        ? rateRaw.toDouble()
        : double.tryParse('$rateRaw') ?? 0;
    final display = (json['display_name'] ?? name).toString().trim();
    return _DiscountCategoryOption(
      id: id,
      name: name.isEmpty ? display : name,
      discountType: type.contains('amount') ? 'amount' : 'percentage',
      rate: rate,
      displayName: display.isEmpty ? name : display,
    );
  }
}

class _BillLine {
  _BillLine();

  int revision = 0;
  String? product;
  String? potency;
  String? company;
  String? batch;
  String? manuf;
  String? expiry;
  String? pack;
  String? group;
  /// Blank by default (website-style); not 0.00.
  String qty = '';
  String mrp = '';
  String discount = '';
  /// True when [discount] was filled from Price Category Group Discount rules.
  bool discountAutoFromCategory = false;
  /// True only when the user typed Dis manually (do not overwrite).
  bool discountUserEdited = false;
  /// Tax-inclusive trade price (MRP − line discount).
  String unitTp = '';
  /// Tax-exclusive unit price.
  String unitP = '';
  String tax = '';
  String hsn = '';
  String rack = '';
  /// Read-only sellable qty shown when product is picked From stock.
  String? availableStock;
  /// Warehouse sellable qty from last QR/stock fetch (before this bill's reserve).
  /// Available Stock = [warehouseStockBase] − reserved line qty on this bill.
  double? warehouseStockBase;
  /// When true, product is taken from stock and save deducts sellable qty.
  /// When false, free-text medicine name; bill line does not affect stock.
  bool fromStock = true;

  double get taxAmtValue {
    final tp = InvoiceCalcHelper.parseNum(unitTp);
    final up = InvoiceCalcHelper.parseNum(unitP);
    if (tp <= 0) return 0;
    final diff = tp - up;
    return diff < 0 ? 0 : diff;
  }

  /// Set when this line was added via QR / add_to_invoice (stock already deducted).
  bool serverCommitted = false;
  /// Qty already deducted on the server for this line.
  double serverCommittedQty = 0;
  /// True when QR-added during this page session (restore on Close without Save).
  bool addedThisSession = false;
  /// True only when [OdooRpcHelper.addStockLineToCustomerInvoice] deducted
  /// `item_qty`. Flutter `add_to_invoice` leaves `item_qty` alone and Odoo
  /// restores sellable `stock` on unlink — bumping `item_qty` then double-counts.
  bool rpcAdjustedItemQty = false;
  /// `qr_data` token used by add_to_invoice (barcode preferred).
  String? addQrData;
  /// Alternate token (UID) for restore retries.
  String? addQrDataAlt;
  /// Pharmacy stock display id (from stock picker) for save → add_to_invoice.
  int? stockDisplayId;
  /// Odoo `entry.stock` row id for precise restock.
  int? entryStockId;
  /// Frozen stock identity last written to the server. Field edits may change
  /// [addQrData]/[entryStockId]; Save restocks this identity then re-adds.
  String? committedQrData;
  String? committedQrDataAlt;
  int? committedEntryStockId;
  /// Odoo `account.move` id from add_to_invoice (draft name is often `/`).
  int? serverInvoiceId;
  /// Odoo `account.move.line` id when editing an existing bill line.
  int? odooLineId;

  bool get hasRequiredLineFields {
    bool filled(String? v) => (v ?? '').trim().isNotEmpty;
    return filled(product) &&
        filled(potency) &&
        filled(company) &&
        filled(group) &&
        filled(qty) &&
        filled(mrp);
  }

  /// Empty "Add a line" draft — no product and not yet on the server.
  bool get isBlankDraft =>
      !serverCommitted && (product ?? '').trim().isEmpty;

  /// Labels of required fields that are still empty.
  List<String> get missingRequiredFields {
    bool filled(String? v) => (v ?? '').trim().isNotEmpty;
    final missing = <String>[];
    if (!filled(product)) missing.add('Product');
    if (!filled(potency)) missing.add('Potency');
    if (!filled(company)) missing.add('Company');
    if (!filled(group)) missing.add('Group');
    if (!filled(qty)) missing.add('Qty');
    if (!filled(mrp)) missing.add('Mrp');
    return missing;
  }

  void applyTemplate(_LineTemplate t) {
    product = t.product ?? product;
    potency = t.potency ?? potency;
    company = t.company ?? company;
    batch = t.batch ?? batch;
    manuf = t.manuf ?? manuf;
    expiry = t.expiry ?? expiry;
    pack = t.pack ?? pack;
    group = t.group ?? group;
    if (t.mrp != null) mrp = t.mrp!;
    if (t.tax != null) tax = t.tax!;
    if (t.hsn != null) hsn = t.hsn!;
    if (t.rack != null) rack = t.rack!;
    revision++;
  }

  /// Website-style: fill related fields from stock, but never invent a
  /// different potency than the one the user picked.
  void applyFromStock(
      _LineTemplate t, {
        bool preservePotency = false,
        bool preserveProduct = false,
        bool preserveCompany = false,
        bool preservePack = false,
      }) {
    final keptPotency = potency;
    final keptProduct = product;
    final keptCompany = company;
    final keptPack = pack;
    if (!preserveProduct && t.product != null) product = t.product;
    if (!preservePotency && t.potency != null) potency = t.potency;
    if (!preserveCompany && t.company != null) company = t.company;
    if (t.batch != null) batch = t.batch;
    if (t.manuf != null) manuf = t.manuf;
    if (t.expiry != null) expiry = t.expiry;
    if (!preservePack && t.pack != null) pack = t.pack;
    if (t.group != null) group = t.group;
    if (t.mrp != null) mrp = t.mrp!;
    if (t.tax != null) tax = t.tax!;
    if (t.hsn != null) hsn = t.hsn!;
    if (t.rack != null) rack = t.rack!;
    if (preserveProduct) product = keptProduct;
    if (preservePotency) potency = keptPotency;
    if (preserveCompany) company = keptCompany;
    if (preservePack) pack = keptPack;
    revision++;
  }

  void clearRelatedExceptProduct() {
    potency = null;
    company = null;
    batch = null;
    manuf = null;
    expiry = null;
    pack = null;
    group = null;
    mrp = '';
    tax = '';
    hsn = '';
    rack = '';
    unitTp = '';
    unitP = '';
    availableStock = null;
    warehouseStockBase = null;
    revision++;
  }

  /// Clear stock-derived fields filled only after BATCH is chosen.
  void clearStockDerivedFields() {
    manuf = null;
    expiry = null;
    group = null;
    mrp = '';
    tax = '';
    hsn = '';
    rack = '';
    unitTp = '';
    unitP = '';
    availableStock = null;
    warehouseStockBase = null;
    stockDisplayId = null;
    entryStockId = null;
    addQrData = null;
    addQrDataAlt = null;
  }

  /// After Potency changes: user must re-pick Company → Pack → BATCH.
  void clearAfterPotencyChange() {
    company = null;
    pack = null;
    batch = null;
    clearStockDerivedFields();
  }

  /// After Company changes: user must re-pick Pack → BATCH.
  void clearAfterCompanyChange() {
    pack = null;
    batch = null;
    clearStockDerivedFields();
  }

  /// After Pack changes: user must re-pick BATCH.
  void clearAfterPackChange() {
    batch = null;
    clearStockDerivedFields();
  }
}

class _LineTemplate {
  const _LineTemplate({
    this.product,
    this.potency,
    this.company,
    this.batch,
    this.manuf,
    this.expiry,
    this.pack,
    this.group,
    this.mrp,
    this.tax,
    this.hsn,
    this.rack,
  });

  final String? product;
  final String? potency;
  final String? company;
  final String? batch;
  final String? manuf;
  final String? expiry;
  final String? pack;
  final String? group;
  final String? mrp;
  final String? tax;
  final String? hsn;
  final String? rack;

  factory _LineTemplate.fromStock(StockItemModel s) {
    String? money(double? v) =>
        v == null ? null : v.toStringAsFixed(2);
    return _LineTemplate(
      product: s.medicine?.trim().isEmpty == true ? null : s.medicine?.trim(),
      potency: s.potency?.trim().isEmpty == true ? null : s.potency?.trim(),
      company: s.company?.trim().isEmpty == true ? null : s.company?.trim(),
      batch: s.batch?.trim().isEmpty == true ? null : s.batch?.trim(),
      manuf: StockDateParser.toMonthYearDisplay(s.mfd),
      expiry: StockDateParser.toMonthYearDisplay(s.exp),
      pack: s.packing?.trim().isEmpty == true ? null : s.packing?.trim(),
      group: s.group?.trim().isEmpty == true ? null : s.group?.trim(),
      mrp: money(s.mrp),
      tax: money(s.gst),
      hsn: s.hsn?.trim().isEmpty == true ? null : s.hsn?.trim(),
      rack: s.rack?.trim().isEmpty == true ? null : s.rack?.trim(),
    );
  }

  factory _LineTemplate.fromInvoiceLine(InvoiceLineModel l) {
    String? money(double? v) =>
        v == null ? null : v.toStringAsFixed(2);

    // Bill UI "MFD" column stores manufacture date in [manuf], not company name.
    return _LineTemplate(
      product: l.productName,
      potency: l.potency,
      company: l.company,
      batch: l.batch,
      manuf: StockDateParser.toMonthYearDisplay(l.mfd) ??
          StockDateParser.toMonthYearDisplay(l.manufacturer),
      expiry: StockDateParser.toMonthYearDisplay(l.expiry),
      pack: l.packing,
      group: l.group,
      mrp: money(l.mrp),
      tax: money(l.tax),
      hsn: l.hsn,
      rack: l.rack,
    );
  }
}

/// Mobile UI matching the WebView Cash/Credit Tax Invoice form.
class CustomerNewInvoicePage extends StatefulWidget {
  const CustomerNewInvoicePage({
    super.key,
    this.existingNumbers = const [],
    this.existingInvoices = const [],
    this.editInvoice,
  });

  final List<String> existingNumbers;
  final List<InvoiceSummaryModel> existingInvoices;
  /// When set, page edits an existing draft/open bill (website sync on Save).
  final InvoiceSummaryModel? editInvoice;

  @override
  State<CustomerNewInvoicePage> createState() => _CustomerNewInvoicePageState();
}

class _CustomerNewInvoicePageState extends State<CustomerNewInvoicePage>
    with LiveRefreshMixin {
  final _addressCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  // skipTraversal: dropdowns must not land focus here when they close.
  final _phoneFocus = FocusNode(debugLabel: 'phone', skipTraversal: true);
  final _addressFocus = FocusNode(debugLabel: 'address', skipTraversal: true);
  final _discountRateCtrl = TextEditingController();
  final _expenseTextCtrl = TextEditingController();
  final _expenseCtrl = TextEditingController();
  final _remarksCtrl = TextEditingController();
  final _verifiedByCtrl = TextEditingController();

  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
    SystemChannels.textInput.invokeMethod('TextInput.hide');
  }

  /// Dropdown / sheet close often restores focus onto Address — clear after frame.
  void _dismissKeyboardAfterFrame() {
    _dismissKeyboard();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _dismissKeyboard();
    });
  }

  String _invoiceNumber = '';
  String _invoiceDateDisplay = '';
  _NamedOption? _customer;
  _NamedOption? _doctor;
  _NamedOption? _responsible;
  /// Website "Billed By". Defaults to Pharmacy Admin; overwritten when the
  /// Laravel/web invoice payload returns a non-empty billed_by.
  String? _billedBy;
  static const String _kDefaultBilledBy =
      InvoiceSummaryModel.defaultBilledBy;
  String? _paymentMode = 'Cash';
  String? _gstType = 'GST MINUS';
  String? _discountType = 'Percentage';
  _DiscountCategoryOption? _discountCategory;
  String? _pendingDiscountCategoryName;
  List<_DiscountCategoryOption> _discountCategories = [];
  /// Group Discount matrix for the selected Price Category (Company/Group/…).
  List<PriceCategoryGroupDiscountRule> _categoryGroupRules = const [];
  bool _saving = false;
  bool _removingLine = false;
  /// True after user taps Save (keep bill). Close without this restores stock.
  bool _billKept = false;
  /// True once add_to_invoice has committed products to [_invoiceNumber].
  bool _invoiceCommittedOnServer = false;
  /// Empty Odoo draft was created this session (delete on discard, not keep as draft).
  bool _draftCreatedThisSession = false;
  /// True when [_invoiceNumber] was restored from a discarded bill.
  bool _reusedDiscardedNumber = false;
  /// Odoo move id for this bill (from add_to_invoice).
  int? _serverInvoiceId;
  /// Server-committed lines removed locally; zeroed on Save (not on Discard).
  final List<_BillLine> _deferredServerRemovals = [];
  /// entry_stock_id values that must be qty=0 on the next header PUT
  /// (fully removed; no sibling UI line still using that stock row).
  final Set<int> _forceZeroEntryStockIds = {};
  InvoiceCalcResult _totals = InvoiceCalcResult.zero;
  /// Which invoice line shows the full edit form; others use draft-style summary.
  int? _editingLineIndex;
  /// Qty when the current line edit started (for local Available Stock).
  double? _editingLineStartQty;
  /// Warehouse remaining + start qty (local reserve baseline while editing).
  double? _editingAvailBase;
  /// Required field labels to highlight in red on the expanded line.
  Set<String> _lineRequiredErrors = {};
  double? _customerAdvance;
  /// Masters "Old Balance" (opening) — not the invoice credit bar "Used".
  double? _customerOldBalance;
  /// Website credit bar Used (Limit − Remaining / all credit invoices).
  double? _customerCreditUsed;
  /// Soft banner when credit Balance is 0.
  String? _creditLimitWarningBanner;
  /// True while credit Balance is 0 (or below).
  bool _creditLimitExceeded = false;
  /// Customer key (`id|name`) for which [_loadCustomerBalances] last finished.
  /// Save reuses that snapshot instead of re-scraping masters every time.
  String? _balancesLoadedKey;

  List<_NamedOption> _customers = [];
  List<_NamedOption> _doctors = [];
  List<_NamedOption> _responsiblePeople = [];
  List<_BillLine> _lines = [];

  // Suggestion pools for line dropdowns (website order for masters).
  final List<String> _products = [];
  final List<String> _potencies = [];
  final List<String> _companies = [];
  final List<String> _batches = [];
  final List<String> _packs = [];
  final List<String> _groups = [];
  final List<String> _hsns = [];
  final List<String> _racks = [];
  /// Website potency master (name + related group/hsn/…).
  final List<Map<String, String>> _potencyMasterRows = [];
  final Set<String> _productKeys = {};
  final Set<String> _potencyKeys = {};
  final Set<String> _companyKeys = {};
  final Set<String> _batchKeys = {};
  final Set<String> _packKeys = {};
  final Set<String> _groupKeys = {};
  final Set<String> _hsnKeys = {};
  final Set<String> _rackKeys = {};
  final List<_LineTemplate> _templates = [];

  /// Dedupes repeated get_stock_list calls while picking Add-a-line fields.
  final Map<String, List<StockItemModel>> _stockSearchCache = {};
  final Map<String, Future<List<StockItemModel>>> _stockSearchInFlight = {};

  static const _paymentModes = ['Cash', 'Credit', 'UPI', 'Card', 'Cheque'];
  static const _gstTypes = ['GST MINUS', 'GST PLUS', 'IGST', 'No GST'];
  /// Matches website selection; Amount is shown as Rupees.
  static const _discountTypes = ['Percentage', 'Rupees'];

  static String _normalizePaymentMode(String? raw) {
    final pay = (raw ?? '').trim();
    if (pay.isEmpty) return 'Cash';
    final lower = pay.toLowerCase();
    return _paymentModes.firstWhere(
          (m) => m.toLowerCase() == lower || lower.contains(m.toLowerCase()),
      orElse: () => 'Cash',
    );
  }

  static String _normalizeGstType(String? raw) {
    final g = (raw ?? '').trim().toLowerCase();
    if (g.isEmpty) return 'GST MINUS';
    if (g.contains('plus')) return 'GST PLUS';
    if (g.contains('igst')) return 'IGST';
    if (g.contains('no')) return 'No GST';
    return 'GST MINUS';
  }

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _invoiceDateDisplay = CalendarDate.dmy(now);
    final edit = widget.editInvoice;
    if (edit != null) {
      _applyEditInvoice(edit);
    } else {
      // Prefer a number freed by Discard (e.g. discard R0159 → next is R0159),
      // but never go backwards when newer numbers already exist (R1037 → R1038).
      String? reused;
      try {
        reused = Provider.of<CustomerMedViewmodel>(context, listen: false)
            .takeReuseInvoiceNumber();
      } catch (_) {}
      final seriesHint =
          InvoiceHelper.seriesLetter(reused) ?? _seriesForCustomer(null);
      final next = _previewNextInvoiceNumber(series: seriesHint);
      final reusedTrim = (reused ?? '').trim();
      if (reusedTrim.isNotEmpty) {
        final reusedN = int.tryParse(
              RegExp(r'(\d+)\s*$').firstMatch(reusedTrim)?.group(1) ?? '',
            ) ??
            0;
        final nextN = int.tryParse(
              RegExp(r'(\d+)\s*$').firstMatch(next)?.group(1) ?? '',
            ) ??
            0;
        // Stale reuse (e.g. R1033) while R1037 already exists → use R1038.
        if (nextN > reusedN + 1) {
          _invoiceNumber = next;
        } else {
          _invoiceNumber = reusedTrim;
          _reusedDiscardedNumber = true;
        }
      } else {
        // Preview only — live number is assigned on Save.
        _invoiceNumber = next;
      }
    }
    _seedFromExistingInvoices();
    _discountRateCtrl.addListener(_recalculate);
    _expenseCtrl.addListener(_recalculate);
    // Pause global list polling while editing so Save/line sync is not
    // starved by payment-book / cheque / invoice-list refreshes every 3s.
    LiveDataSync.pause();
    // Credit balances rarely change mid-edit — keep this light.
    startLiveRefresh(
      _liveRefreshCustomerInvoice,
      interval: const Duration(seconds: 45),
    );
    // Background only — UI is already visible.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // New bill must not inherit a discarded move id from a prior scan.
      if (widget.editInvoice == null) {
        try {
          Provider.of<CustomerMedViewmodel>(context, listen: false)
              .clearLastAddedInvoice();
        } catch (_) {}
      }
      _seedDefaultBilledBy();
      _loadSavedNames();
      _loadResponsiblePeople();
      _loadDoctors();
      _loadMasterDropdowns();
      _loadDiscountCategories();
      // New bill: seed dropdown pools from stock. Edit: seed already has lines
      // — skip the heavy get_stock_list(300) so open stays fast.
      if (widget.editInvoice == null) {
        unawaited(_loadPartnerNames());
        unawaited(_loadPharmacyCustomers());
        unawaited(_loadStockSuggestionPools());
        // Keep local preview unless Discard freed a number. Do not chase the
        // website create-page sequence (that consumes numbers before Save).
        if (!_reusedDiscardedNumber) {
          unawaited(_loadNextInvoiceNumber());
        }
      } else {
        // Edit: Available Stock first (parallel with light header refresh).
        // Defer slow customer-directory HTML scrape until after hydrate.
        unawaited(_hydrateEditLinesStock());
        unawaited(_refreshEditHeaderFromServer());
        unawaited(_prefetchEditFormForSave());
        unawaited(() async {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          if (!mounted) return;
          unawaited(_loadPartnerNames());
          unawaited(_loadPharmacyCustomers());
        }());
      }
      _recalculate();
    });
  }

  /// List/seed payloads often omit responsible_person; reload detail and apply.
  Future<void> _refreshEditHeaderFromServer() async {
    final seed = widget.editInvoice;
    if (seed == null) return;
    try {
      final loaded = await InvoiceDetailService.fetchCustomerInvoice(
        context,
        seed: seed,
      );
      if (!mounted) return;
      var responsible = (loaded.responsiblePerson ?? '').trim();
      int? responsibleId;
      if (!mounted) return;
      setState(() {
        if (responsible.isNotEmpty) {
          _responsible = _NamedOption(name: responsible, id: responsibleId);
          final lower = responsible.toLowerCase();
          if (!_responsiblePeople.any((r) => r.name.toLowerCase() == lower)) {
            _responsiblePeople = [..._responsiblePeople, _responsible!]
              ..sort(
                (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
              );
          } else if (responsibleId != null) {
            _responsiblePeople = _responsiblePeople
                .map(
                  (r) => r.name.toLowerCase() == lower
                      ? r.copyWith(id: responsibleId)
                      : r,
                )
                .toList();
          }
        }
        _applyBilledByFromServer(loaded.billedBy);
        final doctor = (loaded.doctor ?? '').trim();
        if (doctor.isNotEmpty) _doctor = _NamedOption(name: doctor);
        final verified = (loaded.verifiedBy ?? '').trim();
        if (verified.isNotEmpty) _verifiedByCtrl.text = verified;
        // Merge stock ids / Available Stock from detail when seed lacked them.
        _mergeEditLineStockFromServer(loaded.lines);
      });
      // Website scrape is slow — only when API omitted responsible and UI
      // still blank. Runs after stock merge so Available Stock is not blocked.
      if (responsible.isEmpty &&
          (_responsible?.name ?? '').trim().isEmpty &&
          !AppConfig.odooRpcEnabled) {
        unawaited(_scrapeResponsibleForEdit(seed));
      }
    } catch (e) {
      if (kDebugMode) debugPrint('refresh edit header: $e');
    }
  }

  Future<void> _scrapeResponsibleForEdit(InvoiceSummaryModel seed) async {
    try {
      if (!mounted) return;
      final login = context.read<LoginViewmodel>();
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';
      if (email.isEmpty || pass.isEmpty) {
        final saved = await AuthSessionStore.load();
        email = (saved?.email ?? '').trim();
        pass = saved?.password ?? '';
      }
      final invId = seed.id ?? _serverInvoiceId;
      if (email.isEmpty || pass.isEmpty || invId == null) return;
      final web = await FlutterCustomerInvoiceWebApi.fetchSelectedResponsible(
        invoiceId: invId,
        email: email,
        password: pass,
        apiToken: AuthSessionStore.currentApiToken,
      );
      if (!mounted || web == null || web.name.trim().isEmpty) return;
      if ((_responsible?.name ?? '').trim().isNotEmpty) return;
      final name = web.name.trim();
      setState(() {
        _responsible = _NamedOption(name: name, id: web.id);
        final lower = name.toLowerCase();
        if (!_responsiblePeople.any((r) => r.name.toLowerCase() == lower)) {
          _responsiblePeople = [..._responsiblePeople, _responsible!]
            ..sort(
              (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
            );
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('scrape responsible: $e');
    }
  }

  /// Apply entry_stock_id + stock_in_hand from a fresh get_customer_invoice
  /// onto existing UI lines (matched by odoo line id / product).
  /// Each UI line is claimed at most once so duplicate DIACARD rows keep
  /// distinct server line ids instead of all inheriting the first match.
  void _mergeEditLineStockFromServer(List<InvoiceLineModel> serverLines) {
    if (serverLines.isEmpty || _lines.isEmpty) return;
    final claimed = <_BillLine>{};
    for (final l in serverLines) {
      final lid = l.id;
      _BillLine? target;
      if (lid != null && lid > 0) {
        for (final line in _lines) {
          if (claimed.contains(line)) continue;
          if (line.odooLineId == lid) {
            target = line;
            break;
          }
        }
      }
      target ??= () {
        final name = (l.productName ?? '').trim().toLowerCase();
        if (name.isEmpty) return null;
        final batch = (l.batch ?? '').trim().toLowerCase();
        _BillLine? byName;
        for (final line in _lines) {
          if (claimed.contains(line)) continue;
          if ((line.product ?? '').trim().toLowerCase() != name) continue;
          final lineBatch = (line.batch ?? '').trim().toLowerCase();
          if (batch.isNotEmpty && lineBatch.isNotEmpty && batch != lineBatch) {
            continue;
          }
          // Prefer an unclaimed line that does not yet have this server id.
          byName = line;
          break;
        }
        return byName;
      }();
      if (target == null) continue;
      claimed.add(target);
      if (lid != null && lid > 0) {
        target.odooLineId = lid;
      }
      if (l.stockEntryId != null && l.stockEntryId! > 0) {
        target.entryStockId = l.stockEntryId;
        if (target.serverCommitted) {
          target.committedEntryStockId = l.stockEntryId;
        }
      }
      // Server line_uid is source of truth on edit refresh (never keep a
      // fuzzy-rematched sibling QR that would break qty Save).
      final uid = (l.lineUid ?? l.productBarcode ?? '').trim();
      if (uid.isNotEmpty) {
        target.addQrData = uid;
        if (target.serverCommitted) {
          target.committedQrData = uid;
        }
      }
      // Available Stock comes from get_stock_list per entry/batch — not
      // invoice stock_in_hand (often a product-wide total).
    }
  }

  String get _displayBilledBy {
    final billed = (_billedBy ?? '').trim();
    return billed.isEmpty ? _kDefaultBilledBy : billed;
  }

  void _seedDefaultBilledBy() {
    if ((_billedBy ?? '').trim().isNotEmpty) return;
    if (!mounted) return;
    setState(() => _billedBy = _kDefaultBilledBy);
  }

  /// Prefer website/API billed-by; keep Pharmacy Admin when server omits it.
  void _applyBilledByFromServer(String? raw, {bool forceDefaultIfEmpty = false}) {
    final billed = (raw ?? '').trim();
    if (billed.isNotEmpty) {
      _billedBy = billed;
      return;
    }
    if (forceDefaultIfEmpty || (_billedBy ?? '').trim().isEmpty) {
      _billedBy = _kDefaultBilledBy;
    }
  }

  void _applyEditInvoice(InvoiceSummaryModel inv) {
    _invoiceNumber = inv.displayNumber;
    _serverInvoiceId = inv.id;
    _invoiceCommittedOnServer = inv.id != null;
    // Existing bill — Close must not wipe pre-existing lines; only session QR adds.
    _billKept = true;
    // Demo / Walkin / empty → leave Customer blank on the opened bill.
    final customer = (inv.displayCustomer ?? '').trim();
    if (customer.isNotEmpty) {
      _customer = _NamedOption(
        name: customer,
        id: inv.pharmacyCustomerId,
        address: inv.address,
        phone: inv.phone,
      );
    } else {
      _customer = null;
    }
    _addressCtrl.text = (inv.address ?? '').trim();
    _phoneCtrl.text = (inv.phone ?? '').trim();
    final doctor = (inv.doctor ?? '').trim();
    if (doctor.isNotEmpty) _doctor = _NamedOption(name: doctor);
    final responsible = (inv.responsiblePerson ?? '').trim();
    if (responsible.isNotEmpty) {
      _responsible = _NamedOption(name: responsible);
    }
    _applyBilledByFromServer(inv.billedBy);
    final pay = (inv.paymentMode ?? '').trim();
    if (pay.isNotEmpty) {
      _paymentMode = _normalizePaymentMode(pay);
    }
    if (inv.gstType != null && inv.gstType!.trim().isNotEmpty) {
      _gstType = _normalizeGstType(inv.gstType);
    }
    final discCat = (inv.discountCategory ?? '').trim();
    if (discCat.isNotEmpty) {
      _pendingDiscountCategoryName = discCat;
    }
    if (inv.discountType != null) {
      final t = inv.discountType!.toLowerCase();
      _discountType =
      t.contains('amount') || t.contains('rupee') ? 'Rupees' : 'Percentage';
    }
    if (inv.discountRate != null) {
      final r = inv.discountRate!;
      _discountRateCtrl.text =
      r == r.roundToDouble() ? r.toInt().toString() : r.toString();
    }
    if (inv.expenseAmt != null) {
      final e = inv.expenseAmt!;
      _expenseCtrl.text =
      e == e.roundToDouble() ? e.toInt().toString() : e.toString();
    }
    _expenseTextCtrl.text = (inv.expense ?? '').trim();
    _remarksCtrl.text = (inv.remarks ?? '').trim();
    _verifiedByCtrl.text = (inv.verifiedBy ?? '').trim();
    if (inv.invoiceDate != null && inv.invoiceDate!.trim().isNotEmpty) {
      final parsed = CalendarDate.parse(inv.invoiceDate);
      _invoiceDateDisplay =
      parsed != null ? CalendarDate.dmy(parsed) : inv.invoiceDate!.trim();
    }

    _lines = inv.lines.map((l) {
      final line = _BillLine();
      line.odooLineId = l.id;
      line.applyFromStock(_LineTemplate.fromInvoiceLine(l));
      // Keep stock identity so Available Stock / Save overlays work on edit.
      if (l.stockEntryId != null && l.stockEntryId! > 0) {
        line.entryStockId = l.stockEntryId;
      }
      // Preserve QR uid so qty reduce can rebuild via add_to_invoice.
      final uid = (l.lineUid ?? l.productBarcode ?? '').trim();
      if (uid.isNotEmpty) {
        line.addQrData = uid;
      }
      final qty = l.qty;
      if (qty != null) {
        line.qty = qty == qty.roundToDouble()
            ? qty.toInt().toString()
            : qty.toString();
        line.serverCommitted = true;
        line.serverCommittedQty = qty;
        line.addedThisSession = false;
        line.serverInvoiceId = inv.id;
        _markLineStockCommitted(line);
      }
      // Do not seed Available Stock from invoice stock_in_hand — API often
      // returns a product-wide total. _hydrateEditLinesStock fills per batch.
      if (l.discount != null || l.dis2Percent != null) {
        final d = (l.discount != null && l.discount! > 0)
            ? l.discount!
            : (l.dis2Percent ?? l.discount!);
        line.discount = d == d.roundToDouble()
            ? d.toInt().toString()
            : d.toStringAsFixed(2);
      }
      final unit = l.uPrice ?? l.unitPrice;
      if (unit != null) {
        line.unitP = unit == unit.roundToDouble()
            ? unit.toInt().toString()
            : unit.toStringAsFixed(2);
      }
      return line;
    }).toList();
    _recalcAllLinePrices();
    // Existing draft lines open collapsed (tap Edit for full form).
    _editingLineIndex = null;
    if (_customer != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadCustomerBalances(_customer!));
      });
    }
  }

  /// After opening an existing bill: fill Available Stock per line batch.
  Future<void> _hydrateEditLinesStock() async {
    if (widget.editInvoice == null || _lines.isEmpty) return;
    for (final line in _lines) {
      if (!mounted) return;
      if (!line.fromStock) continue;
      await _ensureAvailableStockForExistingLine(line);
    }
  }

  /// Resolve Available Stock for an existing invoice line by product + batch
  /// (same rule as BATCH pick). Does not clear other line fields.
  Future<void> _ensureAvailableStockForExistingLine(_BillLine line) async {
    if (!line.fromStock) return;
    final product = (line.product ?? '').trim();
    final batch = (line.batch ?? '').trim();
    final entryId = line.entryStockId ?? line.committedEntryStockId;
    if (product.isEmpty && batch.isEmpty && (entryId == null || entryId <= 0)) {
      return;
    }

    StockItemModel? matchByBatch(List<StockItemModel> rows) {
      if (batch.isEmpty) return null;
      final hits = <StockItemModel>[
        for (final s in rows)
          if (_fieldEquals(s.batch, batch)) s,
      ];
      return _pickBestStockRow(hits);
    }

    // 1) Product stock rows → match batch only (ignore potency/pack filters).
    var rows = product.isNotEmpty
        ? await _stockRowsForProduct(product)
        : const <StockItemModel>[];
    if (!mounted) return;
    var match = matchByBatch(rows);
    if (match == null && entryId != null && entryId > 0) {
      match = _stockRowForEntry(rows, entryId);
      if (match != null &&
          batch.isNotEmpty &&
          (match.batch ?? '').trim().isNotEmpty &&
          !_fieldEquals(match.batch, batch)) {
        match = null;
      }
    }

    // 2) Widen with "product batch" search when the first page missed it.
    if (match == null && batch.isNotEmpty) {
      final extra = await _fetchStockSearch(
        product.isNotEmpty ? '$product $batch' : batch,
      );
      if (!mounted) return;
      if (product.isNotEmpty && extra.isNotEmpty) {
        final key = product.toLowerCase();
        final prior = _stockSearchCache[key] ?? const <StockItemModel>[];
        final seen = <int>{
          for (final s in prior)
            if (s.entryStockId != null) s.entryStockId!,
        };
        final merged = [...prior];
        for (final s in extra) {
          final id = s.entryStockId;
          if (id != null && id > 0 && !seen.add(id)) continue;
          merged.add(s);
        }
        _stockSearchCache[key] = merged;
        rows = merged
            .where((s) => _sameMedicine(s, product))
            .toList(growable: false);
      } else {
        rows = extra;
      }
      match = matchByBatch(rows);
    }

    final remaining = match?.entrySellableQty;
    if (remaining != null && remaining >= 0) {
      if (!mounted) return;
      setState(() {
        final reserved = _reservedQtyForStockIdentity(line);
        // List qty is warehouse remaining for this batch after prior bills.
        line.warehouseStockBase = remaining + reserved;
        line.availableStock = remaining == remaining.roundToDouble()
            ? remaining.toInt().toString()
            : remaining.toStringAsFixed(2);
        if (match!.entryStockId != null &&
            (line.entryStockId == null || line.entryStockId! <= 0)) {
          line.entryStockId = match.entryStockId;
        }
        final token = (match.qrToken ?? '').trim();
        if (_isUsableQrToken(token) && !_isUsableQrToken(line.addQrData)) {
          line.addQrData = token;
        }
        if (kDebugMode) {
          debugPrint(
            'ensureAvail: $product batch=$batch entry=${match.entryStockId} '
            'remaining=$remaining available=${line.availableStock}',
          );
        }
      });
      return;
    }

    // 3) get_stock by entry_stock_id.
    if (entryId != null && entryId > 0) {
      await _hydrateAvailableFromStockDetail(line, entryId);
    }
  }

  /// Fill Available Stock from get_stock for a known entry_stock_id.
  Future<void> _hydrateAvailableFromStockDetail(
    _BillLine line,
    int entryId,
  ) async {
    final login = context.read<LoginViewmodel>();
    final sessionId = login.sessionId ?? '';
    if (sessionId.isEmpty) return;
    try {
      final response = await WebApiImpl().fetchInvoiceList(
        endpointPath: EndPoint.stockDetail.path,
        userDetails: ApiRequestHelper.jsonRpcCall({
          'id': entryId,
          'stock_id': entryId,
          'entry_stock_id': entryId,
          'limit': 1,
          'get_all': false,
        }),
        sessionId: sessionId,
        timeout: const Duration(seconds: 20),
        logResponseBody: false,
      );
      if (!mounted || response.statusCode != 200) return;
      final body = jsonDecode(response.body);
      if (body is! Map<String, dynamic>) return;
      final items = StockItemModel.parseList(body);
      StockItemModel? matched;
      for (final s in items) {
        if (s.entryStockId == entryId ||
            s.stockDisplayId == entryId ||
            s.stockId == entryId) {
          matched = s;
          break;
        }
      }
      matched ??= items.isNotEmpty ? items.first : null;
      final remaining = matched?.entrySellableQty;
      if (remaining == null || remaining < 0) return;
      setState(() {
        final reserved = _reservedQtyForStockIdentity(line);
        line.warehouseStockBase = remaining + reserved;
        line.availableStock = remaining == remaining.roundToDouble()
            ? remaining.toInt().toString()
            : remaining.toStringAsFixed(2);
        if (matched!.entryStockId != null) {
          line.entryStockId = matched.entryStockId;
        }
        final token = (matched.qrToken ?? '').trim();
        if (_isUsableQrToken(token)) line.addQrData = token;
      });
    } catch (e) {
      if (kDebugMode) debugPrint('hydrate stock detail: $e');
    }
  }

  /// Prefetch website edit HTML + cookies so Save does not wait on login.
  Future<void> _prefetchEditFormForSave() async {
    final moveId = _serverInvoiceId ?? widget.editInvoice?.id;
    if (moveId == null || moveId <= 0 || AppConfig.odooRpcEnabled) return;
    try {
      if (!mounted) return;
      final login = context.read<LoginViewmodel>();
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';
      if (email.isEmpty || pass.isEmpty) {
        final saved = await AuthSessionStore.load();
        email = (saved?.email ?? '').trim();
        pass = saved?.password ?? '';
      }
      if (email.isEmpty || pass.isEmpty) return;
      await FlutterCustomerInvoiceWebApi.prefetchInvoiceEditForm(
        invoiceId: moveId,
        email: email,
        password: pass,
        apiToken: AuthSessionStore.currentApiToken,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('prefetch edit form: $e');
    }
  }

  @override
  void dispose() {
    stopLiveRefresh();
    LiveDataSync.resume();
    _discountRateCtrl.removeListener(_recalculate);
    _expenseCtrl.removeListener(_recalculate);
    _addressCtrl.dispose();
    _phoneCtrl.dispose();
    _phoneFocus.dispose();
    _addressFocus.dispose();
    _discountRateCtrl.dispose();
    _expenseTextCtrl.dispose();
    _expenseCtrl.dispose();
    _remarksCtrl.dispose();
    _verifiedByCtrl.dispose();
    super.dispose();
  }

  /// Live-sync credit limit while this bill is open (no full customer scrape).
  Future<void> _liveRefreshCustomerInvoice() async {
    if (!mounted || _saving) return;
    final customer = _customer;
    if (customer == null || customer.name.trim().isEmpty) return;
    await _loadCustomerBalances(customer);
  }

  void _recalculate() {
    final result = InvoiceCalcHelper.compute(
      lines: _lines
          .map(
            (l) => InvoiceCalcLine(
          qty: InvoiceCalcHelper.parseNum(l.qty),
          mrp: InvoiceCalcHelper.parseNum(l.mrp),
          discountPercent: InvoiceCalcHelper.parseNum(l.discount),
          unitP: InvoiceCalcHelper.parseNum(l.unitP),
          taxPercent: InvoiceCalcHelper.parseNum(l.tax),
        ),
      )
          .toList(growable: false),
      discountType: _discountType,
      discountRate: InvoiceCalcHelper.parseNum(_discountRateCtrl.text),
      gstType: _gstType,
      expenseAmt: InvoiceCalcHelper.parseNum(_expenseCtrl.text),
    );
    final banner = _buildCreditLimitBanner(result);
    if (!mounted) {
      _totals = result;
      _creditLimitWarningBanner = banner;
      return;
    }
    setState(() {
      _totals = result;
      _creditLimitWarningBanner = banner;
    });
  }

  /// Website math: Used = historical credit used across this customer's
  /// invoices; Balance = Limit − Used (− this credit bill while drafting).
  ({double used, double balance, double bill}) _creditBarAmounts(
    InvoiceCalcResult totals,
  ) {
    final limit = _customer?.creditLimitAmount ?? 0;
    final historical = _customerCreditUsed ?? 0;
    final bill = _isCreditPayment
        ? (totals.total > 0 ? totals.total : totals.balance)
        : 0.0;
    final used = historical + (bill > 0 ? bill : 0);
    final balance = limit - used;
    return (used: used, balance: balance, bill: bill);
  }

  String? _buildCreditLimitBanner(InvoiceCalcResult totals) {
    final limit = _customer?.creditLimitAmount ?? 0;
    if (limit <= 0) {
      _creditLimitExceeded = false;
      return null;
    }
    final bar = _creditBarAmounts(totals);
    // Warning only when Balance is 0 (or below) — same as website.
    final exceeds = bar.balance <= 0.009 && bar.used > 0.009;
    _creditLimitExceeded = exceeds;
    if (!exceeds) return null;
    return 'Credit balance is 0. Increase the credit limit on the website or '
        'reduce this bill to save.';
  }

  String _moneyLabel(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

  Widget _buildCreditLimitCard() {
    final limit = _customer?.creditLimitAmount;
    if (_customer == null || limit == null || limit <= 0) {
      return const SizedBox.shrink();
    }
    final bar = _creditBarAmounts(_totals);
    final used = bar.used;
    final remaining = bar.balance;
    final exceeds = remaining <= 0.009 && used > 0.009;
    final accent = exceeds ? const Color(0xFFE53935) : const Color(0xFF00BCF8);
    final bg = exceeds ? const Color(0xFFFFEBEE) : const Color(0xFFE3F7FE);

    Widget cell(String label, double value, {bool emphasize = false}) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                color: sectionTextMuted,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'Rs ${_moneyLabel(value)}',
              style: TextStyle(
                color: emphasize ? accent : sectionText,
                fontSize: 15,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: accent.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Credit Limit',
              style: TextStyle(
                color: accent,
                fontWeight: FontWeight.w800,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                cell('Limit', limit),
                cell('Used', used),
                cell(
                  'Balance',
                  remaining < 0 ? 0 : remaining,
                  emphasize: exceeds,
                ),
              ],
            ),
            if (exceeds) ...[
              const SizedBox(height: 8),
              Text(
                'Credit balance is 0. Saving this bill is blocked until '
                'the limit is increased on the website or the bill amount is reduced.',
                style: TextStyle(
                  color: accent,
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _formatLineNum(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

  /// Website: Unit TP = MRP − Dis%; Unit P = exclusive of line tax.
  /// Example: Unit TP 100 @ 5% → Unit P 95.24, Tax Amt 4.76.
  void _recalcLinePrices(_BillLine line) {
    final mrp = InvoiceCalcHelper.parseNum(line.mrp);
    if (mrp <= 0) {
      line.unitTp = '';
      line.unitP = '';
      line.revision++;
      return;
    }
    final disc = InvoiceCalcHelper.parseNum(line.discount);
    final unitTp = disc > 0 ? mrp * (1 - disc / 100.0) : mrp;
    line.unitTp = _formatLineNum(unitTp);
    final taxPct = InvoiceCalcHelper.parseNum(line.tax);
    if (taxPct > 0) {
      final exclusive = unitTp * 100.0 / (100.0 + taxPct);
      line.unitP = _formatLineNum(exclusive);
    } else {
      line.unitP = line.unitTp;
    }
    line.revision++;
  }

  void _recalcAllLinePrices() {
    for (final line in _lines) {
      _recalcLinePrices(line);
    }
  }

  void _seedFromExistingInvoices() {
    final byCustomer = <String, _NamedOption>{};
    final byDoctor = <String, _NamedOption>{};
    final byResponsible = <String, _NamedOption>{};

    for (final inv in widget.existingInvoices) {
      final name = (inv.displayCustomer ?? '').trim();
      if (name.isNotEmpty) {
        final key = name.toLowerCase();
        final prev = byCustomer[key];
        final next = _NamedOption(name: name, id: inv.pharmacyCustomerId);
        byCustomer[key] = prev == null
            ? next
            : prev.copyWith(id: next.id ?? prev.id, name: name);
      }
      final doctor = (inv.doctor ?? '').trim();
      if (doctor.isNotEmpty) {
        byDoctor[doctor.toLowerCase()] = _NamedOption(name: doctor);
      }
      final responsible = (inv.responsiblePerson ?? '').trim();
      if (responsible.isNotEmpty) {
        byResponsible[responsible.toLowerCase()] =
            _NamedOption(name: responsible);
      }
      for (final line in inv.lines) {
        _addOpt(_products, _productKeys, line.productName);
        _addOpt(_potencies, _potencyKeys, line.potency);
        _addOpt(_companies, _companyKeys, line.company);
        _addOpt(_batches, _batchKeys, line.batch);
        _addOpt(_packs, _packKeys, line.packing);
        _addOpt(_groups, _groupKeys, line.group);
        _addOpt(_hsns, _hsnKeys, line.hsn);
        _addOpt(_racks, _rackKeys, line.rack);
        _templates.add(_LineTemplate.fromInvoiceLine(line));
      }
    }

    _customers = byCustomer.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    _doctors = byDoctor.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (byResponsible.isNotEmpty) {
      _responsiblePeople = byResponsible.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    }
  }

  Future<void> _loadSavedNames() async {
    final byCustomer = {
      for (final c in _dedupeNamedOptionsByName(_customers))
        c.name.toLowerCase(): c,
    };
    final byDoctor = {
      for (final d in _doctors) d.name.toLowerCase(): d,
    };
    final byResponsible = {
      for (final r in _responsiblePeople) r.name.toLowerCase(): r,
    };

    for (final name in await BillNameStore.loadCustomers()) {
      final t = name.trim();
      if (t.isEmpty) continue;
      byCustomer.putIfAbsent(t.toLowerCase(), () => _NamedOption(name: t));
    }
    for (final name in await BillNameStore.loadDoctors()) {
      final t = name.trim();
      if (t.isEmpty) continue;
      byDoctor.putIfAbsent(t.toLowerCase(), () => _NamedOption(name: t));
    }
    for (final name in await BillNameStore.loadResponsible()) {
      final t = name.trim();
      if (t.isEmpty) continue;
      byResponsible.putIfAbsent(t.toLowerCase(), () => _NamedOption(name: t));
    }

    if (!mounted) return;
    setState(() {
      _customers = _dedupeNamedOptionsByName(byCustomer.values);
      _doctors = byDoctor.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      _responsiblePeople = byResponsible.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    });
  }

  void _addOpt(List<String> into, Set<String> keys, String? value) {
    final t = value?.trim();
    if (t == null || t.isEmpty) return;
    final key = t.toLowerCase();
    if (keys.add(key)) into.add(t);
  }

  void _addOptsInOrder(
      List<String> into,
      Set<String> keys,
      Iterable<String> values,
      ) {
    for (final value in values) {
      _addOpt(into, keys, value);
    }
  }

  void _mergeNamedOptions(List<_NamedOption> into, Iterable<String> names) {
    final map = {
      for (final o in into) o.name.toLowerCase(): o,
    };
    for (final raw in names) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      map.putIfAbsent(t.toLowerCase(), () => _NamedOption(name: t));
    }
    into
      ..clear()
      ..addAll(map.values)
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  Future<void> _loadPartnerNames() async {
    final login = context.read<LoginViewmodel>();
    final flutterSid = login.sessionId ?? '';
    if (flutterSid.isEmpty) return;
    try {
      var sid = flutterSid;
      final email = (login.loginEmail ?? '').trim();
      final pass = login.loginPassword ?? '';
      if (email.isNotEmpty && pass.isNotEmpty) {
        final webSid = await OdooRpcHelper.webSessionId(
          db: LoginViewmodel.dbName,
          login: email,
          password: pass,
        );
        if (webSid != null && webSid.isNotEmpty) sid = webSid;
      }
      final names = await OdooRpcHelper.searchPartnerNames(sid);
      if (!mounted || names.isEmpty) return;
      setState(() {
        _mergeNamedOptions(_customers, names);
        // Do not merge partners into doctors — doctor master is separate.
      });
    } catch (e) {
      if (kDebugMode) debugPrint('partner names load: $e');
    }
  }

  /// Bills that reserved a real invoice number.
  ///
  /// Cancelled/discarded bills free the number. Empty drafts that already
  /// have R#### / A#### still consume it (e.g. R1037 draft → next is R1038).
  bool _isCountableInvoiceForNumber(InvoiceSummaryModel inv) {
    if (inv.sectionKey == 'cancel') return false;
    final state =
        (inv.moveState ?? inv.status ?? '').trim().toLowerCase();
    if (state == 'cancel' || state == 'cancelled' || state == 'canceled') {
      return false;
    }
    final display = inv.displayNumber.trim();
    final raw = (inv.invoiceNumber ?? '').trim();
    if (InvoiceHelper.isPlaceholderNumber(display) &&
        InvoiceHelper.isPlaceholderNumber(raw)) {
      return false;
    }
    // Prefer the concrete series number when display is a placeholder.
    final number = InvoiceHelper.isPlaceholderNumber(display) ? raw : display;
    if (InvoiceHelper.isPlaceholderNumber(number)) return false;
    return true;
  }

  /// Numbers reserved by non-cancelled invoices (list + live cache).
  List<InvoiceSummaryModel> _invoicesForNumberPreview() {
    final byId = <int, InvoiceSummaryModel>{};
    final nameless = <InvoiceSummaryModel>[];
    void addAll(Iterable<InvoiceSummaryModel> source) {
      for (final inv in source) {
        if (!_isCountableInvoiceForNumber(inv)) continue;
        final id = inv.id;
        if (id != null && id > 0) {
          byId[id] = inv;
        } else {
          nameless.add(inv);
        }
      }
    }

    addAll(widget.existingInvoices);
    final cached = PaymentHistoryService.cachedInvoices;
    if (cached != null && cached.isNotEmpty) {
      addAll(cached);
    }
    try {
      final live = Provider.of<CustomerInvoiceViewModel>(
        context,
        listen: false,
      ).items;
      if (live.isNotEmpty) addAll(live);
    } catch (_) {}
    return [...byId.values, ...nameless];
  }

  String _previewNextInvoiceNumber({String? series}) {
    final countable = _invoicesForNumberPreview();
    final numbers = <String>[
      for (final e in countable)
        InvoiceHelper.isPlaceholderNumber(e.displayNumber)
            ? (e.invoiceNumber ?? e.displayNumber)
            : e.displayNumber,
      ...widget.existingNumbers,
    ];
    final want = (series ?? '').trim().toUpperCase();
    if (want == 'A' || want == 'R') {
      return InvoiceHelper.nextInSeries(
        series: want,
        ids: countable.map((e) => e.id),
        numbers: numbers,
      );
    }
    var next = InvoiceHelper.nextFromLatest(
      ids: countable.map((e) => e.id),
      numbers: numbers,
    );
    if (next.isEmpty) {
      next = InvoiceHelper.nextInvoiceNumber(numbers);
    }
    // Default retail series when history is empty / legacy numeric only.
    if (InvoiceHelper.seriesLetter(next) == null &&
        !next.contains('/')) {
      return InvoiceHelper.nextInSeries(
        series: 'R',
        ids: countable.map((e) => e.id),
        numbers: numbers,
      );
    }
    return next;
  }

  /// A series for B2B, R series for B2C / retail.
  ///
  /// Live website Type checkbox (`isB2b` from the edit form) wins. Name hints
  /// like "TEST B2B" / "TEST B2C" fill gaps. Do NOT use old invoice b2bFlag —
  /// that keeps a stale series after a website B2C↔B2B change.
  String _seriesForCustomer(_NamedOption? customer) {
    if (customer?.isB2b == true) return 'A';
    if (customer?.isB2b == false) return 'R';
    if (customer != null) {
      final nameKey = customer.name.trim().toLowerCase();
      if (RegExp(r'\bb2b\b').hasMatch(nameKey)) return 'A';
      if (RegExp(r'\bb2c\b').hasMatch(nameKey)) return 'R';
    }
    return 'R';
  }

  /// True once any product line is tied to the current bill number on the server.
  bool get _hasCommittedProductLines =>
      _invoiceCommittedOnServer &&
      _lines.any((l) => l.serverCommitted || l.serverCommittedQty > 0);

  void _refreshInvoiceNumberForCustomer(_NamedOption? customer) {
    if (widget.editInvoice != null) return;
    // Freeze only after products are saved under this number — customer
    // switches (B2B↔B2C) must retarget A/R while the bill is still empty.
    if (_hasCommittedProductLines) {
      if (kDebugMode) {
        debugPrint(
          'invoice series frozen (products committed) '
          'keep=$_invoiceNumber customer=${customer?.name}',
        );
      }
      return;
    }
    final series = _seriesForCustomer(customer);
    final currentSeries = InvoiceHelper.seriesLetter(_invoiceNumber);
    // A discarded reuse only keeps the number within the same series.
    // Switching B2B↔B2C must drop the reuse lock and take the other series.
    if (_reusedDiscardedNumber &&
        currentSeries != null &&
        currentSeries == series) {
      return;
    }
    if (_reusedDiscardedNumber && currentSeries != series) {
      _reusedDiscardedNumber = false;
    }
    final next = _previewNextInvoiceNumber(series: series);
    if (next.isNotEmpty && next != _invoiceNumber) {
      if (kDebugMode) {
        debugPrint(
          'invoice series → $series ($next) '
          'customer=${customer?.name} isB2b=${customer?.isB2b} '
          'was=$_invoiceNumber',
        );
      }
      _invoiceNumber = next;
      // New preview number is not yet a server draft for this customer.
      if (_serverInvoiceId != null && !_hasCommittedProductLines) {
        _serverInvoiceId = null;
        _invoiceCommittedOnServer = false;
        _draftCreatedThisSession = false;
      }
    } else if (kDebugMode && customer != null) {
      debugPrint(
        'invoice series unchanged $series ($_invoiceNumber) '
        'customer=${customer.name} isB2b=${customer.isB2b}',
      );
    }
  }

  Future<void> _loadNextInvoiceNumber() async {
    if (widget.editInvoice != null) return;
    // Keep the number freed by Discard (do not jump ahead).
    if (_reusedDiscardedNumber) return;
    if (_invoiceCommittedOnServer || _serverInvoiceId != null) return;
    try {
      // Prefer local series-aware preview (A/R). Odoo peek is best-effort only.
      final series = _seriesForCustomer(_customer);
      final local = _previewNextInvoiceNumber(series: series);
      if (local.isNotEmpty && mounted && local != _invoiceNumber) {
        setState(() => _invoiceNumber = local);
      }
      if (!AppConfig.odooRpcEnabled) return;
      final sid = await _odooSessionId();
      if (sid.isEmpty || !mounted) return;
      final next = await OdooRpcHelper.peekNextCustomerInvoiceNumber(sid);
      if (!mounted) return;
      if (next == null || next.isEmpty) return;
      // Only accept peek when it matches the customer's series.
      final peekedSeries = InvoiceHelper.seriesLetter(next);
      if (peekedSeries != null && peekedSeries != series) return;
      if (next == _invoiceNumber) return;
      setState(() => _invoiceNumber = next);
    } catch (e) {
      if (kDebugMode) debugPrint('load next invoice number: $e');
    }
  }

  Future<void> _loadDoctors() async {
    try {
      final login = context.read<LoginViewmodel>();
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';
      if (email.isEmpty || pass.isEmpty) {
        final saved = await AuthSessionStore.load();
        email = (saved?.email ?? '').trim();
        pass = saved?.password ?? '';
      }
      if (email.isEmpty || pass.isEmpty) return;

      final rows = await FlutterCustomerInvoiceWebApi.fetchDoctors(
        email: email,
        password: pass,
        apiToken: AuthSessionStore.currentApiToken,
        invoiceId: _serverInvoiceId ?? widget.editInvoice?.id,
      );
      if (!mounted || rows.isEmpty) return;

      // Website Doctor master is authoritative (e.g. DR PISHARODY…).
      final byName = <String, _NamedOption>{};
      for (final row in rows) {
        final name = row.name.trim();
        if (name.isEmpty) continue;
        final key = name.toLowerCase();
        final prev = byName[key];
        byName[key] = prev == null
            ? _NamedOption(name: name, id: row.id)
            : prev.copyWith(id: row.id ?? prev.id);
      }
      // Keep current selection / in-progress create if not yet on master.
      final selected = _doctor;
      if (selected != null && selected.name.trim().isNotEmpty) {
        byName.putIfAbsent(
          selected.name.toLowerCase(),
          () => selected,
        );
      }
      setState(() {
        _doctors = byName.values.toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
      });
    } catch (e) {
      if (kDebugMode) debugPrint('load doctors: $e');
    }
  }

  Future<String> _odooSessionId() async {
    final login = context.read<LoginViewmodel>();
    var sid = login.sessionId ?? '';
    final email = (login.loginEmail ?? '').trim();
    final pass = login.loginPassword ?? '';
    if (email.isNotEmpty && pass.isNotEmpty) {
      final webSid = await OdooRpcHelper.cachedWebSessionId(
        db: LoginViewmodel.dbName,
        login: email,
        password: pass,
      );
      if (webSid != null && webSid.isNotEmpty) sid = webSid;
    }
    return sid;
  }

  Future<void> _loadPharmacyCustomers({bool silent = false}) async {
    try {
      // Key only by name — same person from history/Odoo/website must not
      // appear twice when ids differ.
      final map = <String, _NamedOption>{
        for (final c in _dedupeNamedOptionsByName(_customers))
          c.name.toLowerCase(): c,
      };

      void put(_NamedOption opt) {
        final name = opt.name.trim();
        if (name.isEmpty) return;
        final key = name.toLowerCase();
        final existing = map[key];
        map[key] = existing == null
            ? opt.copyWith(name: name)
            : existing.copyWith(
                id: opt.id ?? existing.id,
                name: name,
                address: opt.address ?? existing.address,
                phone: opt.phone ?? existing.phone,
                defaultPaymentMode:
                    opt.defaultPaymentMode ?? existing.defaultPaymentMode,
                creditLimitAmount:
                    opt.creditLimitAmount ?? existing.creditLimitAmount,
                isB2b: opt.isB2b ?? existing.isB2b,
              );
      }

      if (AppConfig.odooRpcEnabled) {
        final sid = await _odooSessionId();
        if (sid.isNotEmpty) {
          final rows = await OdooRpcHelper.searchPharmacyCustomers(sid);
          for (final row in rows) {
            final opt = _customerFromRow(row);
            if (opt != null) put(opt);
          }
        }
      }

      // Laravel / website Masters → Customers (full list — never filter by
      // the currently selected name or newly added masters stay invisible).
      try {
        final login = context.read<LoginViewmodel>();
        var email = (login.loginEmail ?? '').trim();
        var pass = login.loginPassword ?? '';
        if (email.isEmpty || pass.isEmpty) {
          final saved = await AuthSessionStore.load();
          email = (saved?.email ?? '').trim();
          pass = saved?.password ?? '';
        }
        if (email.isNotEmpty && pass.isNotEmpty) {
          final webRows =
              await FlutterCustomerInvoiceWebApi.fetchCustomerMasterDirectory(
            email: email,
            password: pass,
            apiToken: AuthSessionStore.currentApiToken,
            // Browse cache only — full ~87 pages is too slow; type-to-search
            // pulls the rest via ?q=.
            maxPages: 2,
          );
          for (final row in webRows) {
            final name = row.name.trim();
            if (name.isEmpty) continue;
            final credit =
                (row.creditLimit != null && row.creditLimit! > 0)
                    ? row.creditLimit
                    : null;
            put(
              _NamedOption(
                name: name,
                id: row.customerId,
                creditLimitAmount: credit,
                defaultPaymentMode: credit != null ? 'Credit' : null,
              ),
            );
          }
          if (kDebugMode) {
            final names = webRows
                .map((e) => e.name.trim())
                .where((n) => n.isNotEmpty)
                .take(8)
                .join(', ');
            debugPrint(
              'pharmacy customers website=${webRows.length} '
              'merged=${map.length}'
              '${names.isEmpty ? '' : ' sample=[$names]'}',
            );
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('website pharmacy customers: $e');
      }

      if (!mounted) return;

      // Never drop the currently selected / just-created customer from the list
      // while the website/Odoo masters catch up.
      final selected = _customer;
      if (selected != null && selected.name.trim().isNotEmpty) {
        put(selected);
      }
      if (map.isEmpty) return;

      _NamedOption? refreshedSelected;
      if (selected != null && selected.name.trim().isNotEmpty) {
        refreshedSelected = selected;
        for (final c in map.values) {
          final sameId = selected.id != null &&
              c.id != null &&
              selected.id == c.id;
          final sameName =
              c.name.toLowerCase() == selected.name.toLowerCase();
          if (sameId || sameName) {
            refreshedSelected = selected.copyWith(
              id: c.id ?? selected.id,
              name: c.name.isNotEmpty ? c.name : selected.name,
              creditLimitAmount:
                  c.creditLimitAmount ?? selected.creditLimitAmount,
              address: c.address ?? selected.address,
              phone: c.phone ?? selected.phone,
              defaultPaymentMode:
                  c.defaultPaymentMode ?? selected.defaultPaymentMode,
            );
            break;
          }
        }
      }

      setState(() {
        _customers = _dedupeNamedOptionsByName(map.values);
        if (refreshedSelected != null) {
          _customer = refreshedSelected;
        }
      });
      if (!silent) {
        // no-op — kept for call-site clarity
      }
    } catch (e) {
      if (kDebugMode) debugPrint('pharmacy customers load: $e');
    }
  }

  Future<void> _loadResponsiblePeople() async {
    try {
      final login = context.read<LoginViewmodel>();
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';

      final byName = <String, _NamedOption>{};

      void putPerson({required String name, int? id}) {
        final t = name.trim();
        if (t.isEmpty) return;
        final key = t.toLowerCase();
        final existing = byName[key];
        if (existing == null) {
          byName[key] = _NamedOption(name: t, id: id);
        } else if (id != null && existing.id == null) {
          byName[key] = existing.copyWith(id: id);
        }
      }

      // Keep the value already applied from a saved invoice in the list.
      final selected = (_responsible?.name ?? '').trim();
      if (selected.isNotEmpty) {
        putPerson(name: selected, id: _responsible?.id);
      }

      if (AppConfig.odooRpcEnabled) {
        final sid = await _odooSessionId();
        if (sid.isNotEmpty) {
          final rows = await OdooRpcHelper.searchResponsiblePersons(sid);
          for (final row in rows) {
            final id = row['id'];
            final name = (row['name'] ?? row['display_name'] ?? '')
                .toString()
                .trim();
            putPerson(
              name: name,
              id: id is num ? id.toInt() : int.tryParse('$id'),
            );
          }
        }
      }

      // Laravel path: website Responsible master
      // (`/masters/options/responsibles` / #invoice-responsible) — NOT
      // employee-performance workers (those are billed-by / KPI people).
      if (!AppConfig.odooRpcEnabled || byName.length <= 1) {
        if (email.isEmpty || pass.isEmpty) {
          final saved = await AuthSessionStore.load();
          email = (saved?.email ?? '').trim();
          pass = saved?.password ?? '';
        }
        if (email.isNotEmpty && pass.isNotEmpty) {
          try {
            final formRows =
                await FlutterCustomerInvoiceWebApi.fetchResponsiblePeople(
              email: email,
              password: pass,
              invoiceId: _serverInvoiceId ?? widget.editInvoice?.id,
              apiToken: AuthSessionStore.currentApiToken,
            );
            // Website master wins — drop stale local/worker names.
            if (formRows.isNotEmpty) {
              byName.clear();
              if (selected.isNotEmpty) {
                putPerson(name: selected, id: _responsible?.id);
              }
              for (final row in formRows) {
                putPerson(name: row.name, id: row.id);
              }
            }
          } catch (e) {
            if (kDebugMode) debugPrint('responsible form options: $e');
          }
        }
      }

      // Local remembered names only if website/Odoo returned nothing.
      if (byName.isEmpty ||
          (byName.length == 1 && selected.isNotEmpty)) {
        for (final name in await BillNameStore.loadResponsible()) {
          final t = name.trim();
          if (t.isEmpty) continue;
          putPerson(name: t);
        }
      }

      if (!mounted || byName.isEmpty) return;
      setState(() {
        _responsiblePeople = byName.values.toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
      });
      if (kDebugMode) {
        debugPrint(
          'responsible people loaded=${_responsiblePeople.length} '
          '[${_responsiblePeople.map((e) => e.name).join(', ')}]',
        );
      }
    } catch (e) {
      if (kDebugMode) debugPrint('responsible people load: $e');
    }
  }

  Future<void> _loadDiscountCategories() async {
    try {
      final sid = await _odooSessionId();
      if (sid.isEmpty) return;
      final rows = await OdooRpcHelper.searchCustomerDiscounts(sid);
      if (!mounted || rows.isEmpty) return;
      setState(() {
        _discountCategories = rows
            .map(_DiscountCategoryOption.fromOdoo)
            .where((e) => e.name.isNotEmpty && e.id > 0)
            .toList(growable: false);
        final pending = (_pendingDiscountCategoryName ?? '').trim();
        if (pending.isNotEmpty && _discountCategory == null) {
          final want = pending.toLowerCase();
          for (final c in _discountCategories) {
            if (c.name.toLowerCase() == want ||
                c.displayName.toLowerCase() == want) {
              _discountCategory = c;
              break;
            }
          }
          _pendingDiscountCategoryName = null;
        }
      });
    } catch (e) {
      if (kDebugMode) debugPrint('discount categories load: $e');
    }
  }

  void _applyDiscountCategory(_DiscountCategoryOption? selected) {
    setState(() {
      _discountCategory = selected;
      if (selected == null) {
        _categoryGroupRules = const [];
        for (final line in _lines) {
          if (!line.discountAutoFromCategory) continue;
          line.discount = '';
          line.discountAutoFromCategory = false;
          line.revision++;
          _recalcLinePrices(line);
        }
        return;
      }
      // Header rate is applied only after group rules load (if none exist).
      _discountType = selected.uiDiscountType;
    });
    if (selected != null) {
      unawaited(_loadCategoryGroupRules(selected.id, applyHeaderIfNoRules: true));
    } else {
      _recalculate();
    }
    _dismissKeyboardAfterFrame();
  }

  Future<void> _loadCategoryGroupRules(
    int categoryId, {
    bool applyHeaderIfNoRules = false,
  }) async {
    try {
      final sid = await _odooSessionId();
      if (sid.isEmpty) return;
      final info = await OdooRpcHelper.readPriceCategoryInfo(sid, categoryId);
      if (!mounted) return;
      setState(() {
        _categoryGroupRules = info?.groupRules ?? const [];
        if (_categoryGroupRules.isNotEmpty) {
          // Line Dis from Group Discount must drive totals (header % would hide them).
          _discountRateCtrl.text = '';
        } else if (applyHeaderIfNoRules && info != null) {
          var rate = info.headerPercentage ?? 0;
          if (rate <= 0) {
            for (final c in _discountCategories) {
              if (c.id == categoryId) {
                rate = c.rate;
                break;
              }
            }
          }
          if (rate > 0) {
            _discountType =
                (info.discountType == 'amount') ? 'Rupees' : 'Percentage';
            _discountRateCtrl.text = rate == rate.roundToDouble()
                ? rate.toInt().toString()
                : rate.toStringAsFixed(2);
          }
        }
      });
      await _reapplyCategoryDiscountsToAllLines();
    } catch (e) {
      if (kDebugMode) debugPrint('load category group rules: $e');
      _recalculate();
    }
  }

  Future<void> _applyCustomerPriceCategory(_NamedOption customer) async {
    try {
      final sid = await _odooSessionId();
      if (sid.isEmpty) return;
      final info = await OdooRpcHelper.readCustomerPriceCategory(
        sid,
        customerId: customer.id,
        customerName: customer.name,
      );
      if (!mounted) return;
      if (info == null) return;

      _DiscountCategoryOption? option;
      for (final c in _discountCategories) {
        if (c.id == info.categoryId) {
          option = c;
          break;
        }
      }
      option ??= _DiscountCategoryOption(
        id: info.categoryId,
        name: info.categoryName,
        discountType: info.discountType,
        rate: info.headerPercentage ?? 0,
        displayName: info.categoryName,
      );
      final resolved = option;

      setState(() {
        if (!_discountCategories.any((c) => c.id == resolved.id)) {
          _discountCategories = [..._discountCategories, resolved];
        }
        _discountCategory = resolved;
        _categoryGroupRules = info.groupRules;
        if (info.hasGroupRules) {
          _discountRateCtrl.text = '';
        } else if ((info.headerPercentage ?? 0) > 0) {
          _discountType =
              info.discountType == 'amount' ? 'Rupees' : 'Percentage';
          final rate = info.headerPercentage!;
          _discountRateCtrl.text = rate == rate.roundToDouble()
              ? rate.toInt().toString()
              : rate.toStringAsFixed(2);
        }
      });
      await _reapplyCategoryDiscountsToAllLines();
    } catch (e) {
      if (kDebugMode) debugPrint('apply customer price category: $e');
    }
  }

  Future<void> _reapplyCategoryDiscountsToAllLines() async {
    if (!mounted) return;
    for (final line in _lines) {
      await _maybeApplyLineDiscount(line, forceCategoryRefresh: true);
    }
    _recalculate();
  }

  /// Prefer Price Category Group Discount rules; fall back to company/group %.
  Future<void> _maybeApplyLineDiscount(
    _BillLine line, {
    bool forceCategoryRefresh = false,
  }) async {
    // Never overwrite a Dis% the user typed in Add a line.
    if (line.discountUserEdited) {
      _recalculate();
      return;
    }

    final canOverwrite = line.discount.trim().isEmpty ||
        line.discountAutoFromCategory ||
        forceCategoryRefresh;
    if (!canOverwrite) {
      _recalculate();
      return;
    }

    // 1) Customer Price Category → Group Discount matrix (screenshot rules).
    if (_categoryGroupRules.isNotEmpty) {
      final matched = OdooRpcHelper.matchGroupDiscountPercent(
        rules: _categoryGroupRules,
        company: line.company,
        group: line.group,
        potency: line.potency,
        packing: line.pack,
      );
      if (matched != null && matched > 0) {
        final text = matched == matched.roundToDouble()
            ? matched.toInt().toString()
            : matched.toStringAsFixed(2);
        if (!mounted) return;
        setState(() {
          line.discount = text;
          line.discountAutoFromCategory = true;
          line.revision++;
        });
        if (kDebugMode) {
          debugPrint(
            'group discount match '
            '${line.company}/${line.group}/${line.potency}/${line.pack} → $text%',
          );
        }
        _recalcLinePrices(line);
        _recalculate();
        return;
      }
      // No rule matched — clear previous auto discount for this category.
      if (forceCategoryRefresh && line.discountAutoFromCategory) {
        if (!mounted) return;
        setState(() {
          line.discount = '';
          line.discountAutoFromCategory = false;
          line.revision++;
        });
        _recalcLinePrices(line);
      }
    }

    // 2) Fallback: flat discount on pharmacy.group / pharmacy.company.
    await _maybeApplyCompanyOrGroupDiscount(line);
  }

  _NamedOption? _customerFromRow(Map<String, dynamic> row) {
    final name = (row['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    final id = row['id'];
    final mobile = (row['mobile'] ?? '').toString().trim();
    final address = (row['address'] ?? '').toString().trim();
    final place = (row['place'] ?? '').toString().trim();
    final addrParts = <String>[
      if (address.isNotEmpty && address != 'false') address,
      if (place.isNotEmpty && place != 'false') place,
    ];
    final creditAmt = (row['credit_limit_amount'] is num)
        ? (row['credit_limit_amount'] as num).toDouble()
        : double.tryParse('${row['credit_limit_amount']}') ?? 0;
    final creditDays = (row['credit_limit_days'] is num)
        ? (row['credit_limit_days'] as num).toInt()
        : int.tryParse('${row['credit_limit_days']}') ?? 0;
    final isCredit = creditAmt > 0 || creditDays > 0;
    return _NamedOption(
      name: name,
      id: id is num ? id.toInt() : int.tryParse('$id'),
      phone: (mobile.isEmpty || mobile == 'false') ? null : mobile,
      address: addrParts.isEmpty ? null : addrParts.join(', '),
      defaultPaymentMode: isCredit ? 'Credit' : null,
      creditLimitAmount: creditAmt > 0 ? creditAmt : null,
    );
  }

  String _paymentModeFromInvoices(_NamedOption customer) {
    final nameKey = customer.name.toLowerCase();
    for (final inv in widget.existingInvoices.reversed) {
      final sameId = customer.id != null &&
          inv.pharmacyCustomerId != null &&
          customer.id == inv.pharmacyCustomerId;
      final sameName =
          (inv.displayCustomer ?? '').trim().toLowerCase() == nameKey;
      if (!sameId && !sameName) continue;
      final raw = (inv.paymentMode ?? '').trim().toLowerCase();
      if (raw.isEmpty) continue;
      if (raw.contains('credit')) return 'Credit';
      if (raw.contains('upi')) return 'UPI';
      if (raw.contains('card')) return 'Card';
      if (raw.contains('cheque') || raw.contains('check')) return 'Cheque';
      if (raw.contains('cash')) return 'Cash';
    }
    return 'Cash';
  }

  Future<void> _applyCustomerSelection(_NamedOption picked) async {
    var selected = picked;
    final payment = selected.defaultPaymentMode ??
        ((selected.creditLimitAmount ?? 0) > 0 ? 'Credit' : null) ??
        _paymentModeFromInvoices(selected);

    // Paint the name immediately — never wait on network first.
    if (!mounted) return;
    setState(() {
      _customer = selected.name.isEmpty ? null : selected;
      // Existing pick: apply known details. New create: leave typed fields.
      if (picked.id != null || (selected.address ?? '').trim().isNotEmpty) {
        _addressCtrl.text = selected.address ?? '';
      }
      if (picked.id != null || (selected.phone ?? '').trim().isNotEmpty) {
        _phoneCtrl.text = selected.phone ?? '';
      }
      _paymentMode = payment;
      _refreshInvoiceNumberForCustomer(selected.name.isEmpty ? null : selected);
      _customerAdvance = null;
      _customerOldBalance = null;
      _customerCreditUsed = null;
      _balancesLoadedKey = null;
      _creditLimitWarningBanner = null;
      _creditLimitExceeded = false;
      if (selected.name.isNotEmpty) {
        _customers = _dedupeNamedOptionsByName([..._customers, selected]);
      }
    });
    // Filling address must not steal the caret onto that field.
    _dismissKeyboardAfterFrame();

    // Enrich from website master edit form (Laravel) or Odoo.
    // Always re-read Type (is_b2b / is_b2c) from the live edit form so website
    // B2C↔B2B changes apply even when the local list still has a stale flag.
    try {
      if (!AppConfig.odooRpcEnabled) {
        final login = context.read<LoginViewmodel>();
        var email = (login.loginEmail ?? '').trim();
        var pass = login.loginPassword ?? '';
        if (email.isEmpty || pass.isEmpty) {
          final saved = await AuthSessionStore.load();
          email = (saved?.email ?? '').trim();
          pass = saved?.password ?? '';
        }
        if (email.isNotEmpty && pass.isNotEmpty) {
          var customerId = selected.id;
          // Local / history picks often have no master id — resolve by name
          // so we can load the live Type checkboxes.
          if (customerId == null && selected.name.trim().isNotEmpty) {
            final rows =
                await FlutterCustomerInvoiceWebApi.fetchCustomerMasterDirectory(
              email: email,
              password: pass,
              apiToken: AuthSessionStore.currentApiToken,
              search: selected.name.trim(),
              maxPages: 1,
            );
            final want = selected.name.trim().toLowerCase();
            for (final r in rows) {
              if (r.name.trim().toLowerCase() == want &&
                  r.customerId != null &&
                  r.customerId! > 0) {
                customerId = r.customerId;
                break;
              }
            }
            if (customerId == null) {
              for (final r in rows) {
                if (r.name.trim().toLowerCase().contains(want) &&
                    r.customerId != null &&
                    r.customerId! > 0) {
                  customerId = r.customerId;
                  break;
                }
              }
            }
            if (customerId != null) {
              selected = selected.copyWith(id: customerId);
              if (kDebugMode) {
                debugPrint(
                  'apply customer resolved id=$customerId for ${selected.name}',
                );
              }
            }
          }

          if (customerId != null) {
            final details =
                await FlutterCustomerInvoiceWebApi.fetchCustomerMasterDetails(
              customerId: customerId,
              email: email,
              password: pass,
              apiToken: AuthSessionStore.currentApiToken,
            );
            if (details != null && mounted) {
              // Live form Type wins. Name hint only if form flags were missing.
              final nameHint = selected.name.trim().toLowerCase();
              final inferredB2b = details.isB2b ??
                  (RegExp(r'\bb2b\b').hasMatch(nameHint)
                      ? true
                      : RegExp(r'\bb2c\b').hasMatch(nameHint)
                          ? false
                          : null);
              selected = _NamedOption(
                name: selected.name,
                id: customerId,
                address: details.address ?? selected.address,
                phone: details.phone ?? selected.phone,
                defaultPaymentMode: details.isCredit == true
                    ? 'Credit'
                    : selected.defaultPaymentMode,
                creditLimitAmount:
                    details.creditLimit ?? selected.creditLimitAmount,
                // Live form Type overwrites any stale local/history flag.
                isB2b: inferredB2b ?? selected.isB2b,
              );
              if (kDebugMode) {
                debugPrint(
                  'apply customer details ${selected.name} '
                  'isB2b=${selected.isB2b} (form=${details.isB2b}) '
                  '→ series ${_seriesForCustomer(selected)}',
                );
              }
              setState(() {
                if (_customer != null &&
                    (_customer!.id == customerId ||
                        _customer!.id == picked.id ||
                        _customer!.name.toLowerCase() ==
                            picked.name.toLowerCase())) {
                  _customer = selected;
                  if ((selected.address ?? '').trim().isNotEmpty) {
                    _addressCtrl.text = selected.address!;
                  }
                  if ((selected.phone ?? '').trim().isNotEmpty) {
                    _phoneCtrl.text = selected.phone!;
                  }
                  _paymentMode = selected.defaultPaymentMode ??
                      ((selected.creditLimitAmount ?? 0) > 0
                          ? 'Credit'
                          : null) ??
                      _paymentModeFromInvoices(selected);
                  _refreshInvoiceNumberForCustomer(selected);
                  // Keep local list in sync so the next pick has id + Type.
                  _customers = _dedupeNamedOptionsByName([
                    ..._customers.where(
                      (c) =>
                          c.name.toLowerCase() != selected.name.toLowerCase(),
                    ),
                    selected,
                  ]);
                  if (details.oldBalance != null || details.advance != null) {
                    _customerOldBalance =
                        details.oldBalance ?? _customerOldBalance;
                    _customerAdvance = details.advance ?? _customerAdvance;
                  }
                  if (details.creditUsed != null ||
                      details.creditRemaining != null) {
                    final limit = selected.creditLimitAmount ??
                        details.creditLimit ??
                        0;
                    var used = details.creditUsed;
                    if (used == null &&
                        limit > 0 &&
                        details.creditRemaining != null) {
                      used = limit - details.creditRemaining!;
                      if (used < 0) used = 0;
                    }
                    _customerCreditUsed = used ?? _customerCreditUsed;
                  }
                }
              });
            } else if (kDebugMode) {
              debugPrint(
                'apply customer details missing for '
                '${selected.name} id=$customerId',
              );
            }
          } else if (kDebugMode) {
            debugPrint(
              'apply customer: no master id for ${selected.name} — '
              'cannot refresh B2B/B2C Type',
            );
          }
        }
      } else if (picked.id != null) {
        final sid = await _odooSessionId();
        if (sid.isNotEmpty) {
          final row =
              await OdooRpcHelper.readPharmacyCustomer(sid, picked.id!);
          final enriched = row == null ? null : _customerFromRow(row);
          if (enriched != null && mounted) {
            selected = enriched;
            setState(() {
              if (_customer != null &&
                  (_customer!.id == picked.id ||
                      _customer!.name.toLowerCase() ==
                          picked.name.toLowerCase())) {
                _customer = enriched;
                _addressCtrl.text = enriched.address ?? _addressCtrl.text;
                _phoneCtrl.text = enriched.phone ?? _phoneCtrl.text;
                _paymentMode = enriched.defaultPaymentMode ??
                    _paymentModeFromInvoices(enriched);
                _refreshInvoiceNumberForCustomer(enriched);
              }
            });
          }
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('apply customer details: $e');
    }

    unawaited(_loadCustomerBalances(selected));
    if (selected.name.isNotEmpty) {
      unawaited(_applyCustomerPriceCategory(selected));
    }
  }

  Future<void> _loadCustomerBalances(_NamedOption customer) async {
    final name = customer.name.trim();
    if (name.isEmpty || !mounted) return;
    try {
      final login = context.read<LoginViewmodel>();
      final flutterSid = (login.sessionId ?? '').trim();

      int? moveId = _serverInvoiceId ?? widget.editInvoice?.id;
      if (moveId == null || moveId <= 0) {
        final cached = PaymentHistoryService.cachedInvoices;
        if (cached != null) {
          final want = name.toLowerCase();
          for (final inv in cached) {
            if ((inv.displayCustomer ?? '').trim().toLowerCase() != want) {
              continue;
            }
            if (inv.id != null &&
                (moveId == null || inv.id! > moveId)) {
              moveId = inv.id;
            }
          }
        }
      }

      ({
        double? advance,
        double? oldBalance,
        double? creditLimit,
        double? creditUsed,
        double? creditRemaining,
      })? hit;

      bool usefulCredit(
        ({
          double? advance,
          double? oldBalance,
          double? creditLimit,
          double? creditUsed,
          double? creditRemaining,
        })? h,
      ) =>
          h != null &&
          (h.creditUsed != null ||
              h.creditRemaining != null ||
              (h.creditLimit != null && h.creditLimit! > 0));

      if (!AppConfig.odooRpcEnabled) {
        var email = (login.loginEmail ?? '').trim();
        var pass = login.loginPassword ?? '';
        if (email.isEmpty || pass.isEmpty) {
          final saved = await AuthSessionStore.load();
          email = (saved?.email ?? '').trim();
          pass = saved?.password ?? '';
        }
        // Masters → Customers Balance column = Remaining (Limit − Used).
        if (email.isNotEmpty && pass.isNotEmpty) {
          final master =
              await FlutterCustomerInvoiceWebApi.fetchCustomerMasterBalances(
            customerName: name,
            customerId: customer.id,
            email: email,
            password: pass,
            apiToken: AuthSessionStore.currentApiToken,
          );
          if (master != null) {
            hit = (
              advance: master.advance,
              oldBalance: master.oldBalance,
              creditLimit: master.creditLimit,
              creditUsed: master.creditUsed,
              creditRemaining: master.creditRemaining,
            );
            if (master.creditLimit != null &&
                master.creditLimit! > 0 &&
                mounted &&
                _customer != null &&
                _customer!.name.toLowerCase() == name.toLowerCase()) {
              setState(() {
                _customer = _customer!.copyWith(
                  creditLimitAmount: master.creditLimit,
                );
              });
            }
          }
        }
        if (!usefulCredit(hit) &&
            email.isNotEmpty &&
            pass.isNotEmpty &&
            moveId != null &&
            moveId > 0) {
          final web =
              await FlutterCustomerInvoiceWebApi.fetchCustomerFormBalances(
            invoiceId: moveId,
            email: email,
            password: pass,
            apiToken: AuthSessionStore.currentApiToken,
          );
          if (web != null) {
            hit = (
              advance: web.advance ?? hit?.advance,
              oldBalance: web.oldBalance ?? hit?.oldBalance,
              creditLimit: web.creditLimit ?? hit?.creditLimit,
              creditUsed: web.creditUsed ?? hit?.creditUsed,
              creditRemaining: web.creditRemaining ?? hit?.creditRemaining,
            );
            if (web.creditLimit != null &&
                web.creditLimit! > 0 &&
                mounted &&
                _customer != null &&
                _customer!.name.toLowerCase() == name.toLowerCase()) {
              setState(() {
                _customer = _customer!.copyWith(
                  creditLimitAmount: web.creditLimit,
                );
              });
            }
          }
        }
        if (!usefulCredit(hit) &&
            flutterSid.isNotEmpty &&
            moveId != null &&
            moveId > 0) {
          final apiHit = await InvoiceDetailService.fetchCustomerBalances(
            sessionId: flutterSid,
            invoiceId: moveId,
          );
          if (apiHit != null) {
            hit = (
              advance: apiHit.advance ?? hit?.advance,
              oldBalance: apiHit.oldBalance ?? hit?.oldBalance,
              creditLimit: hit?.creditLimit,
              creditUsed: hit?.creditUsed,
              creditRemaining: hit?.creditRemaining,
            );
          }
        }
      } else {
        final sid = await _odooSessionId();
        if (sid.isEmpty) return;
        final odooHit = await OdooRpcHelper.readCustomerFormBalances(
          sid,
          customerName: name,
          moveIds: [
            if (_serverInvoiceId != null) _serverInvoiceId!,
            if (widget.editInvoice?.id != null) widget.editInvoice!.id!,
          ],
        );
        if (odooHit != null) {
          hit = (
            advance: odooHit.advance,
            oldBalance: odooHit.oldBalance,
            creditLimit: null,
            creditUsed: odooHit.oldBalance,
            creditRemaining: null,
          );
        }
      }
      if (!mounted) return;

      // Resolve Used like the website: prefer Used, else Limit − Remaining,
      // else sum of this customer's invoices.
      final limitForUsed =
          hit?.creditLimit ?? _customer?.creditLimitAmount ?? 0;
      double? resolvedUsed = hit?.creditUsed;
      if (resolvedUsed == null &&
          limitForUsed > 0 &&
          hit?.creditRemaining != null) {
        resolvedUsed = limitForUsed - hit!.creditRemaining!;
        if (resolvedUsed < 0) resolvedUsed = 0;
      }
      if (resolvedUsed == null) {
        resolvedUsed = _outstandingFromInvoices(customer);
      }

      // Refresh credit limit (Odoo RPC and/or website masters).
      CustomerCreditLimitInfo? credit;
      if (AppConfig.odooRpcEnabled) {
        final sid = await _odooSessionId();
        if (sid.isNotEmpty) {
          credit = await OdooRpcHelper.readCustomerCreditLimitInfo(
            sid,
            customerId: customer.id,
            customerName: name,
            oldBalance: resolvedUsed ?? _customerCreditUsed,
          );
        }
      }
      if (!mounted) return;

      setState(() {
        if (hit != null) {
          _customerAdvance = hit.advance;
          _customerOldBalance = hit.oldBalance;
        }
        if (resolvedUsed != null) {
          _customerCreditUsed = resolvedUsed;
        }
        if (credit != null &&
            credit.hasLimit &&
            _customer != null &&
            _customer!.name.toLowerCase() == name.toLowerCase()) {
          _customer = _customer!.copyWith(
            creditLimitAmount: credit.creditLimit,
          );
        }
      });
      if (hit != null) {
        AmountBookViewModel.rememberCustomerBalances(
          name,
          advance: hit.advance,
          oldBalance: hit.oldBalance,
        );
      }
      _balancesLoadedKey =
          '${customer.id ?? ''}|${name.toLowerCase()}';
      _recalculate();
    } catch (e) {
      if (kDebugMode) debugPrint('load customer balances: $e');
    }
  }

  /// Sum of this customer's invoice totals (credit used across all bills).
  /// Excludes cancel and the bill currently being edited.
  double? _outstandingFromInvoices(_NamedOption customer) {
    final nameKey = customer.name.toLowerCase();
    final editId = widget.editInvoice?.id ?? _serverInvoiceId;
    var sum = 0.0;
    var matched = false;
    Iterable<InvoiceSummaryModel> source = widget.existingInvoices;
    final cached = PaymentHistoryService.cachedInvoices;
    if (cached != null && cached.isNotEmpty) {
      source = cached;
    }
    for (final inv in source) {
      if (inv.sectionKey == 'cancel') continue;
      if (editId != null && inv.id == editId) continue;
      final sameId = customer.id != null &&
          inv.pharmacyCustomerId != null &&
          customer.id == inv.pharmacyCustomerId;
      final sameName =
          (inv.displayCustomer ?? '').trim().toLowerCase() == nameKey;
      if (!sameId && !sameName) continue;
      // Credit usage tracks credit bills; fall back to any bill with amount.
      final mode = (inv.paymentMode ?? '').toLowerCase();
      final isCredit = mode.contains('credit') ||
          inv.isCreditCustomer ||
          mode.isEmpty;
      if (!isCredit && mode.isNotEmpty) continue;
      matched = true;
      final amt = inv.total ?? inv.balance ?? 0;
      if (amt > 0) sum += amt;
    }
    return matched ? sum : null;
  }

  /// Blocks save when credit limit is exceeded. Returns false to abort save.
  Future<bool> _warnIfCreditLimitExceeded() async {
    final customer = _customer;
    if (customer == null) return true;

    // Fast Save: reuse balances already loaded when this customer was picked.
    // Avoid a second masters scrape on every Save tap.
    final key = '${customer.id ?? ''}|${customer.name.trim().toLowerCase()}';
    if (_balancesLoadedKey != key) {
      await _loadCustomerBalances(customer);
      if (!mounted) return false;
    }

    final limit =
        _customer?.creditLimitAmount ?? customer.creditLimitAmount ?? 0;
    if (limit <= 0) return true;

    final bar = _creditBarAmounts(_totals);
    // Block only when Balance is 0 (website credit exhausted).
    if (bar.balance > 0.009) {
      if (_creditLimitExceeded) {
        setState(() => _creditLimitExceeded = false);
      }
      return true;
    }
    if (bar.used <= 0.009) return true;
    if (!mounted) return false;

    setState(() => _creditLimitExceeded = true);
    String money(double v) =>
        'Rs ${v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2)}';
    final message = 'Credit balance is 0.\n\n'
        'Credit Limit: ${money(limit)}\n'
        'Used: ${money(bar.used)}\n'
        'Balance: ${money(bar.balance < 0 ? 0 : bar.balance)}\n\n'
        'Increase the credit limit on the website, or lower this bill amount, '
        'then try again.';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: sectionBg,
        title: const Text(
          'Credit Limit Exceeded',
          style: TextStyle(color: sectionText, fontWeight: FontWeight.w700),
        ),
        content: Text(
          message,
          style: const TextStyle(color: sectionText, height: 1.35),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text(
              'OK',
              style: TextStyle(
                color: Color(0xFF00BCF8),
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
    return false;
  }

  void _mergeTemplateIntoPools(_LineTemplate t) {
    _addOpt(_products, _productKeys, t.product);
    _addOpt(_potencies, _potencyKeys, t.potency);
    _addOpt(_companies, _companyKeys, t.company);
    _addOpt(_batches, _batchKeys, t.batch);
    _addOpt(_packs, _packKeys, t.pack);
    _addOpt(_groups, _groupKeys, t.group);
    _addOpt(_hsns, _hsnKeys, t.hsn);
    _addOpt(_racks, _rackKeys, t.rack);
  }

  String? _formatAvailableStock(StockItemModel stock) {
    final v = stock.entrySellableQty;
    if (v == null) return null;
    return v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);
  }

  /// Warehouse qty for the selected batch / entry only (not whole medicine).
  double? _warehouseQtyForLine(
    _BillLine line,
    List<StockItemModel> rows,
  ) {
    if (rows.isEmpty) return null;
    final lineBatch = (line.batch ?? '').trim();
    final entryId = line.entryStockId ?? line.committedEntryStockId;
    if (entryId != null && entryId > 0) {
      for (final s in rows) {
        if (s.entryStockId != entryId &&
            s.stockId != entryId &&
            s.stockDisplayId != entryId) {
          continue;
        }
        // If UI batch was changed, ignore a stale entry that still points at
        // the previous batch — fall through to batch match below.
        if (lineBatch.isNotEmpty &&
            (s.batch ?? '').trim().isNotEmpty &&
            !_fieldEquals(s.batch, line.batch)) {
          break;
        }
        return s.entrySellableQty;
      }
    }
    if (lineBatch.isEmpty) return null;
    // Same batch may span multiple entry rows — sum only that batch.
    var sum = 0.0;
    var any = false;
    for (final s in rows) {
      if (!_fieldEquals(s.batch, line.batch)) continue;
      if ((line.potency ?? '').trim().isNotEmpty &&
          !_potencyEquals(s.potency, line.potency)) {
        continue;
      }
      if ((line.company ?? '').trim().isNotEmpty &&
          !_fieldEquals(s.company, line.company)) {
        continue;
      }
      if ((line.pack ?? '').trim().isNotEmpty &&
          !_fieldEquals(s.packing, line.pack)) {
        continue;
      }
      final q = s.entrySellableQty;
      if (q == null) continue;
      sum += q;
      any = true;
    }
    // Company/pack filters can miss the row after a batch-only change.
    if (!any) {
      for (final s in rows) {
        if (!_fieldEquals(s.batch, line.batch)) continue;
        if ((line.potency ?? '').trim().isNotEmpty &&
            !_potencyEquals(s.potency, line.potency)) {
          continue;
        }
        final q = s.entrySellableQty;
        if (q == null) continue;
        sum += q;
        any = true;
      }
    }
    return any ? sum : null;
  }

  StockItemModel? _stockRowForEntry(
    List<StockItemModel> rows,
    int entryId,
  ) {
    for (final s in rows) {
      if (s.entryStockId == entryId ||
          s.stockId == entryId ||
          s.stockDisplayId == entryId) {
        return s;
      }
    }
    return null;
  }

  /// Warehouse qty minus this bill's reserved qty (and other matching lines).
  String? _formatAvailableAfterReserve(
    _BillLine line,
    double? warehouseQty,
  ) {
    if (warehouseQty == null) return null;
    final reserved = _reservedQtyForStockIdentity(line);
    final remaining =
        (warehouseQty - reserved).clamp(0, double.infinity).toDouble();
    return remaining == remaining.roundToDouble()
        ? remaining.toInt().toString()
        : remaining.toStringAsFixed(2);
  }

  /// Keep Available Stock in sync with Qty using the stored warehouse baseline.
  void _recomputeLineAvailableStock(_BillLine line) {
    if (!line.fromStock) {
      line.availableStock = null;
      return;
    }
    final base = line.warehouseStockBase;
    if (base == null) return;
    line.availableStock = _formatAvailableAfterReserve(line, base);
  }

  /// Sum qty of bill lines that share the same stock identity as [line].
  /// Prefers [entryStockId] so sibling batches of the same medicine do not
  /// share one Available Stock pool.
  double _reservedQtyForStockIdentity(_BillLine line) {
    final entry = line.entryStockId ?? line.committedEntryStockId;
    if (entry != null && entry > 0) {
      var total = 0.0;
      for (final other in _lines) {
        final e = other.entryStockId ?? other.committedEntryStockId;
        if (e == entry) {
          total += InvoiceCalcHelper.parseNum(other.qty);
        }
      }
      return total;
    }
    return _reservedQtyForIdentity(
      product: line.product,
      potency: line.potency,
      batch: line.batch,
      pack: line.pack,
    );
  }

  /// Local-until-Save: qty already on this open bill for the same stock row.
  double _reservedQtyForIdentity({
    String? product,
    String? potency,
    String? batch,
    String? pack,
  }) {
    final productKey = _normField(product);
    final potencyKey = _normField(potency);
    final batchKey = _normField(batch);
    final packKey = _normField(pack);
    if (productKey.isEmpty) return 0;
    // Without batch, do not treat every potency row as one pool — that shows
    // "whole product" stock instead of the selected batch.
    if (batchKey.isEmpty) return 0;
    var total = 0.0;
    for (final other in _lines) {
      if (_normField(other.product) != productKey) continue;
      if (potencyKey.isNotEmpty &&
          _normField(other.potency).isNotEmpty &&
          !_potencyEquals(other.potency, potency)) {
        continue;
      }
      if (_normField(other.batch).isEmpty ||
          !_fieldEquals(other.batch, batch)) {
        continue;
      }
      if (packKey.isNotEmpty &&
          _normField(other.pack).isNotEmpty &&
          !_fieldEquals(other.pack, pack)) {
        continue;
      }
      total += InvoiceCalcHelper.parseNum(other.qty);
    }
    return total;
  }

  void _applyStockToLine(
      _BillLine line,
      StockItemModel stock, {
        bool preservePotency = false,
        bool preserveProduct = false,
        bool linkStockIds = true,
      }) {
    final t = _LineTemplate.fromStock(stock);
    line.applyFromStock(
      t,
      preservePotency: preservePotency,
      preserveProduct: preserveProduct,
    );
    final warehouse = stock.entrySellableQty;
    if (warehouse != null && warehouse >= 0) {
      line.warehouseStockBase = warehouse;
    }
    line.availableStock = _formatAvailableAfterReserve(line, warehouse) ??
        _formatAvailableStock(stock);
    if (linkStockIds) {
      if (stock.stockId != null) {
        line.stockDisplayId = stock.stockId;
      }
      if (stock.entryStockId != null) {
        line.entryStockId = stock.entryStockId;
      }
      final token = (stock.qrToken ?? '').trim();
      if (_isUsableQrToken(token)) {
        line.addQrData = token;
      }
    }
    _mergeTemplateIntoPools(t);
    _templates.add(t);
  }

  Future<void> _applyWebsiteStockId(_BillLine line) async {
    final sid = await _odooSessionId();
    if (sid.isEmpty) return;
    final row = await OdooRpcHelper.findEntryStockRow(
      sid,
      stockDisplayId: line.stockDisplayId,
      entryStockId: line.entryStockId,
      medicine: line.product,
      batch: line.batch,
      potency: line.potency,
    );
    if (row == null || !mounted) return;
    final entryRaw = row['id'];
    final entryId = entryRaw is int
        ? entryRaw
        : int.tryParse('$entryRaw');
    if (entryId == null || entryId <= 0) return;
    setState(() {
      line.stockDisplayId = entryId;
      line.entryStockId = entryId;
    });
  }

  String _normField(String? value) =>
      (value ?? '').trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  bool _potencyEquals(String? a, String? b) {
    final left = _normField(a);
    final right = _normField(b);
    if (left.isEmpty || right.isEmpty) return false;
    if (left == right) return true;
    final an = num.tryParse(left);
    final bn = num.tryParse(right);
    return an != null && bn != null && an == bn;
  }

  int _stockDefaultScore(StockItemModel s) {
    var n = 0;
    if ((s.group ?? '').trim().isNotEmpty) n += 3;
    if ((s.hsn ?? '').trim().isNotEmpty) n += 3;
    if ((s.company ?? '').trim().isNotEmpty) n++;
    if ((s.packing ?? '').trim().isNotEmpty) n++;
    if ((s.rack ?? '').trim().isNotEmpty) n++;
    if ((s.batch ?? '').trim().isNotEmpty) n++;
    if (s.mrp != null) n++;
    return n;
  }

  StockItemModel? _pickBestStockRow(List<StockItemModel> matches) {
    if (matches.isEmpty) return null;
    matches.sort(
          (a, b) => _stockDefaultScore(b).compareTo(_stockDefaultScore(a)),
    );
    return matches.first;
  }

  /// Exact product + potency stock row (when both are set).
  /// Prefer rows that also match company / pack / batch when those are set.
  StockItemModel? _exactStockMatch(_BillLine line, List<StockItemModel> rows) {
    return _matchStockForAvailable(line, rows, requirePotency: true);
  }

  bool _fieldEquals(String? a, String? b) {
    final left = _normField(a);
    final right = _normField(b);
    if (left.isEmpty || right.isEmpty) return false;
    return left == right;
  }

  /// Match stock for Available Stock using product + potency + company +
  /// batch + pack. All five must be set and match before a qty is shown.
  StockItemModel? _matchStockForAvailable(
    _BillLine line,
    List<StockItemModel> rows, {
    bool requirePotency = false,
  }) {
    if (rows.isEmpty) return null;
    final product = _normField(line.product);
    final potency = _normField(line.potency);
    final company = _normField(line.company);
    final batch = _normField(line.batch);
    final pack = _normField(line.pack);
    if (product.isEmpty) return null;

    // Available Stock UI: only when the full identity is chosen.
    if (!requirePotency &&
        (potency.isEmpty ||
            company.isEmpty ||
            batch.isEmpty ||
            pack.isEmpty)) {
      return null;
    }

    // Sync / defaults: product+potency required; company/pack/batch optional filters.
    if (requirePotency && potency.isEmpty) return null;

    final needCompany = company.isNotEmpty;
    final needBatch = batch.isNotEmpty;
    final needPack = pack.isNotEmpty;

    final matches = <StockItemModel>[];
    for (final row in rows) {
      final name = _normField(row.medicineLabel);
      final productOk = name == product || name.startsWith(product);
      if (!productOk) continue;
      if (!_potencyEquals(row.potency, line.potency)) continue;
      if (needCompany && !_fieldEquals(row.company, line.company)) continue;
      if (needBatch && !_fieldEquals(row.batch, line.batch)) continue;
      if (needPack && !_fieldEquals(row.packing, line.pack)) continue;
      matches.add(row);
    }
    return _pickBestStockRow(matches);
  }

  /// Refresh Available Stock for the selected batch / entry_stock_id only.
  /// Never uses a product-wide total across sibling batches.
  ///
  /// Never overwrite a locked invoice `entry_stock_id` / `line_uid` — fuzzy
  /// stock rematch can pick a sibling DIACARD row and break Save qty writes.
  Future<void> _refreshAvailableStockForLine(_BillLine line) async {
    if (!line.fromStock) {
      if (line.availableStock != null) {
        setState(() => line.availableStock = null);
      }
      return;
    }
    final product = (line.product ?? '').trim();
    final entryId = line.entryStockId ?? line.committedEntryStockId;
    if (product.isEmpty && (entryId == null || entryId <= 0)) {
      setState(() => line.availableStock = null);
      return;
    }
    // Without a batch or entry, do not show another batch's / product total.
    if ((line.batch ?? '').trim().isEmpty &&
        (entryId == null || entryId <= 0)) {
      setState(() {
        line.warehouseStockBase = null;
        line.availableStock = null;
      });
      return;
    }
    final lockedEntry = entryId != null && entryId > 0;
    final lockedQr = _isUsableQrToken(line.addQrData);
    final rows = product.isNotEmpty
        ? await _stockRowsForProduct(product)
        : await _fetchStockSearch('');
    if (!mounted) return;

    final lineBatch = (line.batch ?? '').trim();
    StockItemModel? match;
    if (entryId != null && entryId > 0) {
      match = _stockRowForEntry(rows, entryId);
      // Stale entry after BATCH change — do not keep old batch qty.
      if (match != null &&
          lineBatch.isNotEmpty &&
          (match.batch ?? '').trim().isNotEmpty &&
          !_fieldEquals(match.batch, line.batch)) {
        match = null;
      }
    }
    // Prefer the selected batch over a sibling product row when entry missed.
    if (match == null && lineBatch.isNotEmpty) {
      match = _matchStockForAvailable(line, rows);
      if (match == null) {
        // Batch-only fallback (company/pack may differ across entries).
        final loose = <StockItemModel>[];
        for (final s in rows) {
          if (!_fieldEquals(s.batch, line.batch)) continue;
          if ((line.potency ?? '').trim().isNotEmpty &&
              !_potencyEquals(s.potency, line.potency)) {
            continue;
          }
          loose.add(s);
        }
        match = _pickBestStockRow(loose);
      }
    }
    final remaining = _warehouseQtyForLine(line, rows) ??
        match?.entrySellableQty;
    // Keep previously hydrated value only when stock search cannot rematch.
    if (remaining == null && match == null) {
      if ((line.availableStock ?? '').trim().isEmpty) {
        setState(() => line.availableStock = null);
      }
      return;
    }
    // Rebind when unlocked, or when the locked entry is a different batch than
    // the UI (BATCH pick) so Save can restock old + deduct new.
    final matchEntry = match?.entryStockId;
    final allowRebindEntry = !lockedEntry ||
        (matchEntry != null &&
            matchEntry > 0 &&
            entryId != null &&
            matchEntry != entryId);
    setState(() {
      if (remaining != null && remaining >= 0) {
        // Remaining is batch/entry scoped. Baseline includes this bill's qty so
        // recompute / local Qty edits stay correct (same as stock_in_hand seed).
        final reserved = _reservedQtyForStockIdentity(line);
        line.warehouseStockBase = remaining + reserved;
        line.availableStock = remaining == remaining.roundToDouble()
            ? remaining.toInt().toString()
            : remaining.toStringAsFixed(2);
      } else if (match != null) {
        line.availableStock = _formatAvailableStock(match);
      }
      if (match != null) {
        if (match.stockId != null) line.stockDisplayId = match.stockId;
        if (allowRebindEntry && match.entryStockId != null) {
          line.entryStockId = match.entryStockId;
        }
        if (!lockedQr || allowRebindEntry) {
          final token = (match.qrToken ?? '').trim();
          if (_isUsableQrToken(token)) {
            line.addQrData = token;
          }
        }
        // Prefer real stock batch when invoice line carried HSN-as-batch.
        final stockBatch = (match.batch ?? '').trim();
        final lineHsn = line.hsn.trim();
        if (stockBatch.isNotEmpty &&
            (lineBatch.isEmpty ||
                (lineHsn.isNotEmpty &&
                    lineBatch.toLowerCase() == lineHsn.toLowerCase()))) {
          line.batch = stockBatch;
        }
      }
    });
  }

  Future<void> _syncLineFromStock(
      _BillLine line, {
        bool potencyOnly = false,
      }) async {
    final product = (line.product ?? '').trim();
    final potency = (line.potency ?? '').trim();
    if (product.isEmpty && potency.isEmpty) return;

    // Product + potency → exact medicine row (not when potency-only pick).
    // Prefer company / pack / batch when already chosen so Available Stock
    // reflects the matching stock entry — never a sibling batch total.
    if (!potencyOnly && product.isNotEmpty && potency.isNotEmpty) {
      final rows = await _stockRowsForProduct(product);
      if (!mounted) return;
      final match = _exactStockMatch(line, rows);
      if (match == null) {
        if (kDebugMode) {
          debugPrint(
            'No stock defaults for product="$product" potency="$potency" '
            '— falling back to potency HSN/Group/Tax',
          );
        }
        // Non-stock / free-text medicine: still fill Group / HSN / Tax from potency.
        await _syncLineFromStock(line, potencyOnly: true);
        if (line.fromStock) {
          await _refreshAvailableStockForLine(line);
        }
        return;
      }
      final batchKnown = (line.batch ?? '').trim().isNotEmpty;
      final entryKnown =
          line.entryStockId != null && line.entryStockId! > 0;
      final samePotency = rows
          .where((r) => _potencyEquals(r.potency, line.potency))
          .toList(growable: false);
      // Bind warehouse / entry only when this batch is chosen (or unique).
      final bindBatchStock =
          entryKnown || batchKnown || samePotency.length == 1;
      if (!bindBatchStock) {
        if (kDebugMode) {
          debugPrint(
            'Stock defaults deferred for "$product" / "$potency" — '
            'pick a batch to show Available Stock '
            '(${samePotency.length} stock rows)',
          );
        }
        setState(() {
          // Meta only — do not show another batch's qty as Available Stock.
          final t = _LineTemplate.fromStock(match);
          if ((line.company ?? '').trim().isEmpty &&
              (t.company ?? '').trim().isNotEmpty) {
            line.company = t.company;
          }
          if ((line.pack ?? '').trim().isEmpty &&
              (t.pack ?? '').trim().isNotEmpty) {
            line.pack = t.pack;
          }
          if ((line.group ?? '').trim().isEmpty &&
              (t.group ?? '').trim().isNotEmpty) {
            line.group = t.group;
          }
          if (line.hsn.trim().isEmpty && (t.hsn ?? '').trim().isNotEmpty) {
            line.hsn = t.hsn!.trim();
          }
          if (line.rack.trim().isEmpty && (t.rack ?? '').trim().isNotEmpty) {
            line.rack = t.rack!.trim();
          }
          if (line.tax.trim().isEmpty && (t.tax ?? '').trim().isNotEmpty) {
            line.tax = t.tax!.trim();
          }
          line.warehouseStockBase = null;
          line.availableStock = null;
          if (!entryKnown) {
            line.entryStockId = null;
            line.stockDisplayId = null;
          }
        });
        await _maybeApplyLineDiscount(line);
        _recalculate();
        return;
      }
      setState(
            () => _applyStockToLine(
          line,
          match,
          preservePotency: true,
          // Free-text (From stock off): fill HSN/group/tax/etc., do not link stock.
          linkStockIds: line.fromStock,
        ),
      );
      if (line.fromStock) {
        await _applyWebsiteStockId(line);
        // List rows sometimes omit line_uid — fetch it so Save can add_to_invoice.
        if (!_isUsableQrToken(line.addQrData)) {
          final token = await _lookupQrTokenFromStockDetail(
            entryStockId: line.entryStockId,
            stockDisplayId: line.stockDisplayId,
          );
          if (token != null && mounted) {
            setState(() => line.addQrData = token);
          }
        }
        await _refreshAvailableStockForLine(line);
      } else {
        setState(() {
          line.stockDisplayId = null;
          line.entryStockId = null;
        });
      }
      await _maybeApplyLineDiscount(line);
      _recalculate();
      return;
    }

    // Website: potency → Group / Tax / HSN only (product may be blank or set).
    if (potency.isNotEmpty && (product.isEmpty || potencyOnly)) {
      // 1) Live Odoo entry.stock by potency_id (website onchange source).
      try {
        final sid = await _odooSessionId();
        if (sid.isNotEmpty) {
          int? knownId;
          for (final r in _potencyMasterRows) {
            if ((r['name'] ?? '').trim().toLowerCase() ==
                potency.toLowerCase()) {
              knownId = int.tryParse(r['id'] ?? '');
              break;
            }
          }
          final defaults = await OdooRpcHelper.readPotencyRelatedDefaults(
            sid,
            potency,
            potencyId: knownId,
          );
          if (!mounted) return;
          if (defaults.isNotEmpty) {
            setState(() {
              _applyPotencyDefaultsToLine(line, defaults);
              final idx = _potencyMasterRows.indexWhere(
                    (r) =>
                (r['name'] ?? '').trim().toLowerCase() ==
                    potency.toLowerCase(),
              );
              if (idx >= 0) {
                _potencyMasterRows[idx] = {
                  ..._potencyMasterRows[idx],
                  ...defaults,
                };
              } else {
                _potencyMasterRows.add({'name': potency, ...defaults});
              }
            });
            _recalculate();
            return;
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('potency defaults: $e');
      }

      // 2) Cached master row (if previously enriched).
      final master = _potencyMasterDefaults(potency);
      if (master != null && master.isNotEmpty) {
        setState(() => _applyPotencyDefaultsToLine(line, master));
        _recalculate();
        return;
      }

      // 3) Local templates from stock suggestions.
      _LineTemplate? bestTpl;
      var bestScore = -1;
      for (final t in _templates) {
        if (!_potencyEquals(t.potency, potency)) continue;
        var score = 0;
        if ((t.group ?? '').trim().isNotEmpty) score += 3;
        if ((t.hsn ?? '').trim().isNotEmpty) score += 3;
        if ((t.company ?? '').trim().isNotEmpty) score++;
        if ((t.pack ?? '').trim().isNotEmpty) score++;
        if ((t.rack ?? '').trim().isNotEmpty) score++;
        if (score > bestScore) {
          bestScore = score;
          bestTpl = t;
        }
      }
      if (bestTpl != null) {
        setState(() {
          line.applyFromStock(
            bestTpl!,
            preservePotency: true,
            preserveProduct: true,
          );
          _mergeTemplateIntoPools(bestTpl);
          line.revision++;
        });
        _recalculate();
        return;
      }

      if (kDebugMode) {
        debugPrint('No stock defaults for potency-only="$potency"');
      }
      setState(() => line.revision++);
    }
  }

  Future<void> _loadMasterDropdowns() async {
    final login = context.read<LoginViewmodel>();
    final flutterSid = login.sessionId ?? '';
    if (flutterSid.isEmpty) return;

    String? webSid;
    try {
      if ((login.loginEmail ?? '').isNotEmpty &&
          (login.loginPassword ?? '').isNotEmpty) {
        webSid = await OdooRpcHelper.cachedWebSessionId(
          db: LoginViewmodel.dbName,
          login: login.loginEmail!,
          password: login.loginPassword!,
        );
      }
    } catch (e) {
      if (kDebugMode) debugPrint('master dropdowns session: $e');
    }
    final sid = (webSid != null && webSid.isNotEmpty) ? webSid : flutterSid;

    // Load potency first (alone) so connection storms don't wipe the master list.
    List<Map<String, String>> potencyRows = const [];
    try {
      potencyRows = await OdooRpcHelper.loadPotencyMasterRows(sid);
    } catch (e) {
      if (kDebugMode) debugPrint('loadPotencyMasterRows: $e');
    }

    final others = await Future.wait([
      OdooRpcHelper.searchGroupNames(sid),
      OdooRpcHelper.searchCompanyNames(sid),
      OdooRpcHelper.searchPackingNames(sid),
    ]);
    if (!mounted) return;

    // Only merge stock/template potencies when the website master failed.
    if (potencyRows.length < 50) {
      final fromTemplates = <String, Map<String, String>>{
        for (final r in potencyRows) (r['name'] ?? '').toLowerCase(): r,
      };
      for (final t in _templates) {
        final p = (t.potency ?? '').trim();
        if (p.isEmpty) continue;
        final key = p.toLowerCase();
        final existing = fromTemplates[key] ?? {'name': p};
        if ((existing['group'] ?? '').isEmpty &&
            (t.group ?? '').trim().isNotEmpty) {
          existing['group'] = t.group!.trim();
        }
        if ((existing['hsn'] ?? '').isEmpty &&
            (t.hsn ?? '').trim().isNotEmpty) {
          existing['hsn'] = t.hsn!.trim();
        }
        if ((existing['company'] ?? '').isEmpty &&
            (t.company ?? '').trim().isNotEmpty) {
          existing['company'] = t.company!.trim();
        }
        if ((existing['pack'] ?? '').isEmpty &&
            (t.pack ?? '').trim().isNotEmpty) {
          existing['pack'] = t.pack!.trim();
        }
        if ((existing['rack'] ?? '').isEmpty &&
            (t.rack ?? '').trim().isNotEmpty) {
          existing['rack'] = t.rack!.trim();
        }
        fromTemplates[key] = existing;
      }
      try {
        final stock = await _fetchStockSearch('');
        for (final s in stock) {
          final p = (s.potency ?? '').trim();
          if (p.isEmpty) continue;
          final key = p.toLowerCase();
          final existing = fromTemplates[key] ?? {'name': p};
          if ((existing['group'] ?? '').isEmpty &&
              (s.group ?? '').trim().isNotEmpty) {
            existing['group'] = s.group!.trim();
          }
          if ((existing['hsn'] ?? '').isEmpty &&
              (s.hsn ?? '').trim().isNotEmpty) {
            existing['hsn'] = s.hsn!.trim();
          }
          if ((existing['company'] ?? '').isEmpty &&
              (s.company ?? '').trim().isNotEmpty) {
            existing['company'] = s.company!.trim();
          }
          if ((existing['pack'] ?? '').isEmpty &&
              (s.packing ?? '').trim().isNotEmpty) {
            existing['pack'] = s.packing!.trim();
          }
          if ((existing['rack'] ?? '').isEmpty &&
              (s.rack ?? '').trim().isNotEmpty) {
            existing['rack'] = s.rack!.trim();
          }
          fromTemplates[key] = existing;
        }
      } catch (e) {
        if (kDebugMode) debugPrint('potency stock fallback: $e');
      }
      potencyRows = fromTemplates.values.toList();
    }

    final potencyNames = potencyRows
        .map((e) => (e['name'] ?? '').trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    setState(() {
      _potencyMasterRows
        ..clear()
        ..addAll(potencyRows);
      _addOptsInOrder(_potencies, _potencyKeys, potencyNames);
      _addOptsInOrder(_groups, _groupKeys, others[0]);
      _addOptsInOrder(_companies, _companyKeys, others[1]);
      _addOptsInOrder(_packs, _packKeys, others[2]);
    });

    if (kDebugMode) {
      debugPrint('Loaded website potencies: ${potencyNames.length}');
    }
  }

  Map<String, String>? _potencyMasterDefaults(String potency) {
    final want = potency.trim().toLowerCase();
    if (want.isEmpty) return null;
    for (final row in _potencyMasterRows) {
      final name = (row['name'] ?? '').trim().toLowerCase();
      if (name == want) {
        return Map<String, String>.from(row)..remove('name');
      }
    }
    return null;
  }

  void _applyPotencyDefaultsToLine(
      _BillLine line,
      Map<String, String> defaults, {
        bool onlyEmpty = false,
      }) {
    void setStr(void Function(String? v) assign, String? value, List<String> pool, Set<String> keys) {
      final v = (value ?? '').trim();
      if (v.isEmpty) return;
      assign(v);
      _addOpt(pool, keys, v);
    }

    if (!onlyEmpty || (line.group ?? '').trim().isEmpty) {
      setStr((v) => line.group = v, defaults['group'], _groups, _groupKeys);
    }
    if (!onlyEmpty || line.hsn.trim().isEmpty) {
      final hsn = (defaults['hsn'] ?? '').trim();
      if (hsn.isNotEmpty) {
        line.hsn = hsn;
        _addOpt(_hsns, _hsnKeys, hsn);
      }
    }
    if (!onlyEmpty || line.tax.trim().isEmpty) {
      final tax = (defaults['tax'] ?? '').trim();
      if (tax.isNotEmpty) {
        line.tax = tax;
      }
    }
    line.revision++;
  }

  /// Seed extra values from stock (appended after website master order).
  Future<void> _loadStockSuggestionPools() async {
    final items = await _fetchStockSearch('');
    if (!mounted || items.isEmpty) return;
    setState(() {
      for (final s in items) {
        final t = _LineTemplate.fromStock(s);
        _templates.add(t);
        _mergeTemplateIntoPools(t);
      }
    });
  }

  Future<List<StockItemModel>> _fetchStockSearch(String query) async {
    final login = context.read<LoginViewmodel>();
    final sessionId = login.sessionId ?? '';
    if (sessionId.isEmpty) return const [];

    final trimmed = query.trim();
    final cacheKey = trimmed.toLowerCase();
    final cached = _stockSearchCache[cacheKey];
    if (cached != null) return cached;

    final inflight = _stockSearchInFlight[cacheKey];
    if (inflight != null) return inflight;

    final future = _fetchStockSearchUncached(trimmed, sessionId);
    _stockSearchInFlight[cacheKey] = future;
    try {
      final items = await future;
      _stockSearchCache[cacheKey] = items;
      return items;
    } finally {
      _stockSearchInFlight.remove(cacheKey);
    }
  }

  Future<List<StockItemModel>> _fetchStockSearchUncached(
    String trimmed,
    String sessionId,
  ) async {
    final params = <String, dynamic>{
      'get_all': false,
      // Short prefixes (e.g. "PI") need a wider page — server often ignores
      // short search and returns the first page alphabetically.
      'limit': trimmed.length <= 2 ? 300 : 150,
      'offset': 0,
      if (trimmed.isNotEmpty) ...{
        'search': trimmed,
        'medicine': trimmed,
        'medicine_name': trimmed,
        'name': trimmed,
      },
    };

    try {
      final webApi = WebApiImpl();
      final response = await webApi.fetchInvoiceList(
        endpointPath: EndPoint.stockList.path,
        userDetails: ApiRequestHelper.jsonRpcCall(params),
        sessionId: sessionId,
        logResponseBody: false,
        timeout: const Duration(seconds: 45),
      );
      if (response.statusCode != 200) return const [];
      final body = jsonDecode(response.body);
      if (body is! Map<String, dynamic>) return const [];
      final items = StockItemModel.parseList(body);
      if (trimmed.isEmpty) return items;

      final q = trimmed.toLowerCase();
      List<StockItemModel> rank(List<StockItemModel> source) {
        final starts = <StockItemModel>[];
        final contains = <StockItemModel>[];
        for (final item in source) {
          final name = item.medicineLabel.toLowerCase();
          if (name.startsWith(q)) {
            starts.add(item);
          } else if (name.contains(q)) {
            contains.add(item);
          }
        }
        return [...starts, ...contains];
      }

      var ranked = rank(items);
      // Short prefixes often get a useless first page from the server.
      // Fall back to a wider unfiltered page and filter locally.
      if (ranked.isEmpty && trimmed.length <= 2) {
        final broadKey = '';
        final broadCached = _stockSearchCache[broadKey];
        List<StockItemModel> broadItems;
        if (broadCached != null) {
          broadItems = broadCached;
        } else {
          final broadResponse = await webApi.fetchInvoiceList(
            endpointPath: EndPoint.stockList.path,
            userDetails: ApiRequestHelper.jsonRpcCall({
              'get_all': false,
              'limit': 500,
              'offset': 0,
            }),
            sessionId: sessionId,
            logResponseBody: false,
            timeout: const Duration(seconds: 45),
          );
          broadItems = const [];
          if (broadResponse.statusCode == 200) {
            final broadBody = jsonDecode(broadResponse.body);
            if (broadBody is Map<String, dynamic>) {
              broadItems = StockItemModel.parseList(broadBody);
              _stockSearchCache[broadKey] = broadItems;
            }
          }
        }
        ranked = rank(broadItems);
      }

      if (ranked.isNotEmpty) return ranked;
      return items;
    } catch (e) {
      if (kDebugMode) debugPrint('stock search: $e');
      return const [];
    }
  }

  bool _sameMedicine(StockItemModel stock, String product) {
    final name = stock.medicineLabel.trim().toLowerCase();
    final target = product.trim().toLowerCase();
    if (name.isEmpty || target.isEmpty) return false;
    return name == target || name.startsWith(target);
  }

  Future<List<StockItemModel>> _stockRowsForProduct(String product) async {
    final target = product.trim();
    if (target.isEmpty) return const [];
    final items = await _fetchStockSearch(target);
    final want = target.toLowerCase();
    // Exact medicine name only — potencies/batches must not leak from
    // similarly prefixed products.
    final exact = items
        .where((s) => s.medicineLabel.trim().toLowerCase() == want)
        .toList(growable: false);
    if (exact.isNotEmpty) return exact;
    // Fallback: still require full label equality via _fieldEquals path in
    // pickers; keep startsWith only when search returned no exact row.
    return items.where((s) => _sameMedicine(s, target)).toList(growable: false);
  }

  /// True when [raw] is a real barcode/UID — not a bare stock id.
  /// Numeric-only qr_data hangs Laravel `add_to_invoice` (barcode search).
  bool _isUsableQrToken(String? raw) {
    final token = (raw ?? '').trim();
    if (token.isEmpty) return false;
    if (RegExp(r'^\d+$').hasMatch(token)) return false;
    return true;
  }

  String? _qrTokenFromFlutterStock(StockItemModel? stock) {
    if (stock == null) return null;
    final token = (stock.qrToken ?? '').trim();
    if (_isUsableQrToken(token)) return token;
    return null;
  }

  /// Resolve barcode/UID via `get_stock` when the list row omitted it.
  Future<String?> _lookupQrTokenFromStockDetail({
    int? entryStockId,
    int? stockDisplayId,
  }) async {
    final id = entryStockId ?? stockDisplayId;
    if (id == null || id <= 0) return null;
    final login = context.read<LoginViewmodel>();
    final sessionId = login.sessionId ?? '';
    if (sessionId.isEmpty) return null;
    try {
      final response = await WebApiImpl().fetchInvoiceList(
        endpointPath: EndPoint.stockDetail.path,
        userDetails: ApiRequestHelper.jsonRpcCall({
          'id': id,
          'stock_id': id,
          'entry_stock_id': id,
          // Without limit the API returns a full stock page (~70KB) and
          // may bury the matched row; keep a tight window for line_uid.
          'limit': 1,
          'get_all': false,
        }),
        sessionId: sessionId,
        timeout: const Duration(seconds: 20),
        logResponseBody: false,
      );
      if (response.statusCode != 200) return null;
      final body = jsonDecode(response.body);
      if (body is! Map<String, dynamic>) return null;
      final items = StockItemModel.parseList(body);
      // Prefer the row matching the requested id — list payloads can put
      // unrelated stocks first when limit filtering is ignored.
      StockItemModel? matched;
      for (final s in items) {
        if (s.entryStockId == id ||
            s.stockDisplayId == id ||
            s.stockId == id) {
          matched = s;
          break;
        }
      }
      matched ??= items.isNotEmpty ? items.first : null;
      if (matched != null) {
        final token = _qrTokenFromFlutterStock(matched);
        if (token != null) return token;
      }
      // Flat single-record payloads.
      final result = body['result'];
      final root = result is Map
          ? Map<String, dynamic>.from(result)
          : body;
      final data = root['data'];
      final map = data is Map
          ? Map<String, dynamic>.from(data)
          : (root['stock'] is Map
              ? Map<String, dynamic>.from(root['stock'] as Map)
              : root);
      for (final key in const [
        'line_uid',
        'uid',
        'qr_data',
        'product_barcode',
        'barcode',
        'default_code',
      ]) {
        final v = map[key]?.toString().trim();
        if (_isUsableQrToken(v)) return v;
      }
      // Nested items[0] / stock_list[0] when parseList missed line_uid keys.
      for (final listKey in const ['items', 'stock_list', 'stocks', 'data']) {
        final list = map[listKey] ?? root[listKey] ??
            (data is Map ? data[listKey] : null);
        if (list is! List || list.isEmpty) continue;
        for (final row in list) {
          if (row is! Map) continue;
          final rowMap = Map<String, dynamic>.from(row);
          final rowId = int.tryParse(
            '${rowMap['id'] ?? rowMap['stock_id'] ?? rowMap['entry_stock_id'] ?? ''}',
          );
          if (rowId != null && rowId != id && items.length > 1) continue;
          for (final key in const [
            'line_uid',
            'uid',
            'qr_data',
            'product_barcode',
            'barcode',
            'default_code',
          ]) {
            final v = rowMap[key]?.toString().trim();
            if (_isUsableQrToken(v)) return v;
          }
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('get_stock token lookup: $e');
    }
    return null;
  }

  /// Best Flutter stock row for committing an Add-a-line / label line.
  Future<StockItemModel?> _resolveFlutterStockForCommit(_BillLine line) async {
    if (line.entryStockId != null || line.stockDisplayId != null) {
      final product = (line.product ?? '').trim();
      final rows = product.isNotEmpty
          ? await _stockRowsForProduct(product)
          : await _fetchStockSearch('');
      for (final s in rows) {
        if (line.entryStockId != null &&
            s.entryStockId != null &&
            s.entryStockId == line.entryStockId) {
          return s;
        }
        if (line.stockDisplayId != null &&
            (s.stockDisplayId == line.stockDisplayId ||
                s.stockId == line.stockDisplayId)) {
          return s;
        }
      }
    }
    final product = (line.product ?? '').trim();
    if (product.isEmpty) return null;
    final rows = await _stockRowsForProduct(product);
    return _matchStockForAvailable(line, rows) ??
        _exactStockMatch(line, rows) ??
        _pickBestStockRow(
          rows.where((s) {
            if ((line.batch ?? '').trim().isNotEmpty &&
                !_fieldEquals(s.batch, line.batch)) {
              return false;
            }
            if ((line.potency ?? '').trim().isNotEmpty &&
                !_potencyEquals(s.potency, line.potency)) {
              return false;
            }
            return true;
          }).toList(),
        );
  }

  Future<void> _enrichOptionsForProduct(String? product) async {
    if (product == null || product.trim().isEmpty) return;
    final rows = await _stockRowsForProduct(product);
    if (!mounted || rows.isEmpty) return;
    setState(() {
      for (final s in rows) {
        final t = _LineTemplate.fromStock(s);
        _templates.add(t);
        _mergeTemplateIntoPools(t);
      }
    });
  }

  Future<void> _pickProductForLine(_BillLine line) async {
    if (!line.fromStock) {
      await _pickFreeProductForLine(line);
      return;
    }

    final stock = await _pickProductFromStock(selected: line.product);
    if (stock == null || !mounted) return;

    final name = stock.medicineLabel.trim();
    setState(() {
      // Website flow: pick product first, then potency.
      // Do not force a default potency from the first stock row.
      final productChanged =
          (line.product ?? '').trim().toLowerCase() != name.toLowerCase();
      line.product = name.isEmpty ? null : name;
      if (productChanged) {
        line.clearRelatedExceptProduct();
        line.clearStockDerivedFields();
      }
      // Do not bind entry/QR/Available Stock yet — wait until BATCH is chosen.
      line.stockDisplayId = null;
      line.entryStockId = null;
      line.addQrData = null;
      line.addQrDataAlt = null;
      line.availableStock = null;
      line.warehouseStockBase = null;
      line.revision++;
      _addOpt(_products, _productKeys, name);
    });

    await _enrichOptionsForProduct(line.product);
    if (!mounted) return;
    _recalculate();
  }

  /// Free-text product (From stock off): master/create dropdown, no stock link.
  Future<void> _pickFreeProductForLine(_BillLine line) async {
    if (_products.length < 20) {
      await _loadStockSuggestionPools();
      if (!mounted) return;
    }
    final picked = await _pickLineValue(
      title: 'Product',
      options: List<String>.from(_products),
      selected: line.product,
      rememberInto: _products,
      rememberKeys: _productKeys,
      matchContains: true,
    );
    if (picked == null || !mounted) return;
    setState(() {
      final productChanged =
          (line.product ?? '').trim().toLowerCase() != picked.trim().toLowerCase();
      line.product = picked.isEmpty ? null : picked;
      if (productChanged) {
        line.clearRelatedExceptProduct();
      }
      line.stockDisplayId = null;
      line.entryStockId = null;
      line.addQrData = null;
      line.addQrDataAlt = null;
      line.revision++;
    });
    // Same HSN / group / tax fill as From stock on (without linking stock).
    final potency = (line.potency ?? '').trim();
    if (potency.isNotEmpty) {
      await _syncLineFromStock(line, potencyOnly: true);
    } else if ((line.product ?? '').trim().isNotEmpty) {
      await _syncLineFromStock(line);
    } else {
      _recalculate();
    }
  }

  void _setLineFromStock(_BillLine line, bool value) {
    if (line.fromStock == value) return;
    setState(() {
      line.fromStock = value;
      if (!value) {
        // Keep product / HSN / potency / group / etc. — only unlink stock.
        line.stockDisplayId = null;
        line.entryStockId = null;
        line.addQrData = null;
        line.addQrDataAlt = null;
        line.availableStock = null;
        line.warehouseStockBase = null;
      } else {
        // Switching back to stock: clear free-text product so user re-picks.
        line.clearRelatedExceptProduct();
        line.product = null;
        line.stockDisplayId = null;
        line.entryStockId = null;
        line.availableStock = null;
        line.warehouseStockBase = null;
      }
      line.revision++;
      _lineRequiredErrors = {};
    });
    // After turning From stock off, fill missing HSN/group/tax from product/potency
    // (same lookup as From stock on). Existing filled values stay.
    if (!value &&
        line.hsn.trim().isEmpty &&
        ((line.product ?? '').trim().isNotEmpty ||
            (line.potency ?? '').trim().isNotEmpty)) {
      unawaited(
        _syncLineFromStock(
          line,
          potencyOnly: (line.potency ?? '').trim().isNotEmpty,
        ),
      );
    }
    _recalculate();
  }

  /// Full master list for Company / Pack (all API names + free-text create).
  Future<void> _pickMasterNameForLine(
      _BillLine line, {
        required String title,
        required String? Function() readValue,
        required void Function(String? v) assign,
        required List<String> pool,
        required Set<String> poolKeys,
      }) async {
    if (pool.length < 30) {
      await _loadMasterDropdowns();
      if (!mounted) return;
    }
    final picked = await _pickLineValue(
      title: title,
      options: List<String>.from(pool),
      selected: readValue(),
      rememberInto: pool,
      rememberKeys: poolKeys,
      matchContains: true,
    );
    if (picked == null || !mounted) return;
    setState(() {
      assign(picked.isEmpty ? null : picked);
      line.revision++;
    });
    // Do not re-sync from stock — that overwrites a manually chosen Company/Pack.
    if (line.fromStock) {
      await _refreshAvailableStockForLine(line);
    }
    if ((title == 'Company' || title == 'Pack') && picked.isNotEmpty) {
      await _maybeApplyLineDiscount(line);
    } else {
      _recalculate();
    }
  }

  /// Pick potency / related field (website-style).
  /// Potency can be chosen without product; related fields then fill from stock
  /// rows that share that potency (Group, HSN, …) while product stays blank.
  Future<void> _pickRelatedForLine(
      _BillLine line, {
        required String title,
        required String? Function(StockItemModel s) readField,
        required void Function(String? v) assignField,
        required List<String> pool,
        required Set<String> poolKeys,
        required List<String> fallbackOptions,
      }) async {
    final product = (line.product ?? '').trim();
    final options = <String>[];
    final optionKeys = <String>{};

    // Related options from matching stock rows for THIS medicine only.
    // Narrowed by already-chosen Potency → Company → Pack (same as Company/Pack).
    if (product.isNotEmpty) {
      final related = await _stockRowsForProduct(product);
      if (!mounted) return;
      for (final s in related) {
        final qty = s.entrySellableQty;
        if (qty != null && qty <= 0) continue;
        // Strict medicine match — never mix potencies/batches from other names.
        if (!_fieldEquals(s.medicineLabel, product) &&
            s.medicineLabel.trim().toLowerCase() != product.toLowerCase()) {
          continue;
        }
        if (title != 'Potency' &&
            (line.potency ?? '').trim().isNotEmpty &&
            !_fieldEquals(s.potency, line.potency)) {
          continue;
        }
        if (title != 'Company' &&
            (line.company ?? '').trim().isNotEmpty &&
            !_fieldEquals(s.company, line.company)) {
          continue;
        }
        if (title != 'Pack' &&
            (line.pack ?? '').trim().isNotEmpty &&
            !_fieldEquals(s.packing, line.pack)) {
          continue;
        }
        final v = readField(s)?.trim();
        if (v == null || v.isEmpty) continue;
        final key = v.toLowerCase();
        if (optionKeys.add(key)) {
          options.add(v);
        }
      }
    }

    // From stock + product: ONLY stock values for that medicine (Potency,
    // Company, Pack, BATCH). Free-text / no product: master + pool lists.
    // Potency with a product always stays medicine-scoped (even before BATCH).
    final stockScoped =
        product.isNotEmpty && (line.fromStock || title == 'Potency');
    if (!stockScoped) {
      for (final o in fallbackOptions) {
        final v = o.trim();
        if (v.isEmpty) continue;
        if (optionKeys.add(v.toLowerCase())) options.add(v);
      }
      for (final o in pool) {
        final v = o.trim();
        if (v.isEmpty) continue;
        if (optionKeys.add(v.toLowerCase())) options.add(v);
      }
    }

    // Always surface the current value so the picker can clear / change it.
    final current = switch (title) {
      'Potency' => line.potency,
      'Company' => line.company,
      'Pack' => line.pack,
      'Group' => line.group,
      'BATCH' => line.batch,
      'HSN' => line.hsn,
      'Rack' => line.rack,
      _ => null,
    };
    final seed = (current ?? '').trim();
    if (seed.isNotEmpty && optionKeys.add(seed.toLowerCase())) {
      options.insert(0, seed);
    }

    if (options.isEmpty) {
      if (stockScoped) {
        _toast('No $title in stock for this medicine');
        return;
      }
      if (title == 'BATCH') {
        // Free-text bill: allow typing a batch when none are listed.
        options.add('');
      } else {
        _toast('No $title options available');
        return;
      }
    }

    if (kDebugMode && title == 'Potency') {
      debugPrint(
        'pick Potency product="$product" fromStock=${line.fromStock} '
        'stockScoped=$stockScoped options=${options.length} '
        'sample=${options.take(8).join(", ")}',
      );
    }

    final picked = await _pickLineValue(
      title: title,
      options: options,
      selected: current,
      // Do not remember stock-scoped picks into the global potency master.
      rememberInto: stockScoped ? null : pool,
      rememberKeys: stockScoped ? null : poolKeys,
      lockOptions: stockScoped,
    );
    if (picked == null || !mounted) return;

    setState(() {
      final next = picked.isEmpty ? null : picked;
      final prev = (current ?? '').trim();
      final changed = prev.toLowerCase() != (next ?? '').trim().toLowerCase();
      // Cascade clear only downstream fields so Potency/Company/Pack stay.
      if (line.fromStock && changed) {
        if (title == 'Potency') {
          line.clearAfterPotencyChange();
          assignField(next);
        } else if (title == 'Company') {
          line.clearAfterCompanyChange();
          assignField(next);
        } else if (title == 'Pack') {
          line.clearAfterPackChange();
          assignField(next);
        } else if (title == 'BATCH') {
          line.clearStockDerivedFields();
          assignField(next);
        } else {
          assignField(next);
        }
      } else {
        assignField(next);
      }
      line.revision++;
    });

    if (title == 'Potency') {
      // From stock: wait for BATCH before filling manuf/MRP/Available Stock.
      // Free-text: still fill Group / HSN / Tax from potency master.
      if (!line.fromStock) {
        await _syncLineFromStock(line, potencyOnly: true);
      }
      await _maybeApplyLineDiscount(line);
    } else if (title == 'BATCH' &&
        picked.isNotEmpty &&
        line.fromStock) {
      // BATCH drives the rest: potency/pack/company/manuf/MRP/Available Stock
      // come from that stock row (may differ from previous line values).
      await _applyBatchManufExpiryAndMrp(line);
      await _maybeApplyLineDiscount(line);
    } else if (title == 'Company' || title == 'Pack' || title == 'Group') {
      await _maybeApplyLineDiscount(line);
    } else {
      _recalculate();
    }
  }

  String? _formatStockDateDisplay(String? raw) {
    return StockDateParser.toMonthYearDisplay(raw);
  }

  /// After BATCH is chosen: match by product + batch only (ignore previous
  /// potency/pack — that batch may use different ones), then fill the full
  /// stock row + Available Stock. Save restocks old entry and re-adds new.
  Future<void> _applyBatchManufExpiryAndMrp(_BillLine line) async {
    final product = (line.product ?? '').trim();
    final batch = (line.batch ?? '').trim();
    if (product.isEmpty || batch.isEmpty) return;

    var rows = await _stockRowsForProduct(product);
    if (!mounted) return;
    // Widen search when product page missed this batch.
    if (rows.isEmpty ||
        !rows.any((s) => _fieldEquals(s.batch, line.batch))) {
      final extra = await _fetchStockSearch('$product $batch');
      if (!mounted) return;
      if (extra.isNotEmpty) {
        final key = product.toLowerCase();
        final prior = _stockSearchCache[key] ?? const <StockItemModel>[];
        final seen = <int>{
          for (final s in prior)
            if (s.entryStockId != null) s.entryStockId!,
        };
        final merged = [...prior];
        for (final s in extra) {
          final id = s.entryStockId;
          if (id != null && id > 0 && !seen.add(id)) continue;
          merged.add(s);
        }
        _stockSearchCache[key] = merged;
        rows = merged
            .where((s) => _sameMedicine(s, product))
            .toList(growable: false);
      }
    }
    if (rows.isEmpty) {
      if (kDebugMode) {
        debugPrint(
          'applyBatch: no stock rows for "$product" batch="$batch"',
        );
      }
      _toast('No stock found for batch $batch');
      return;
    }

    // Product + batch only — do not require current potency/pack/company.
    final matches = <StockItemModel>[];
    for (final s in rows) {
      if (_fieldEquals(s.batch, line.batch)) matches.add(s);
    }
    if (matches.isEmpty) {
      if (kDebugMode) {
        debugPrint(
          'applyBatch: no stock entry for "$product" batch="$batch" '
          '(ignored line potency/pack)',
        );
      }
      _toast('No stock found for batch $batch');
      return;
    }

    final variants = <String, StockItemModel>{};
    for (final s in matches) {
      final manuf = _formatStockDateDisplay(s.mfd) ?? '';
      final expiry = _formatStockDateDisplay(s.exp) ?? '';
      final key = '$manuf|$expiry';
      variants.putIfAbsent(key, () => s);
    }

    StockItemModel chosen = variants.values.first;
    if (variants.length >= 2) {
      final labels = variants.entries.map((e) {
        final parts = e.key.split('|');
        final manuf = parts.isNotEmpty && parts[0].isNotEmpty ? parts[0] : '—';
        final exp = parts.length > 1 && parts[1].isNotEmpty ? parts[1] : '—';
        return 'MFD $manuf · EXP $exp';
      }).toList();
      final pickedLabel = await _pickLineValue(
        title: 'Manufacture / Expiry',
        options: labels,
        selected: null,
      );
      if (pickedLabel == null || !mounted) return;
      final idx = labels.indexOf(pickedLabel);
      if (idx >= 0) {
        chosen = variants.values.elementAt(idx);
      }
    }

    String? money(double? v) {
      if (v == null) return null;
      return v == v.roundToDouble()
          ? v.toInt().toString()
          : v.toStringAsFixed(2);
    }

    // Resolve QR so Save can restock old + add_to_invoice new batch.
    var token = (chosen.qrToken ?? '').trim();
    if (!_isUsableQrToken(token)) {
      token = (await _lookupQrTokenFromStockDetail(
            entryStockId: chosen.entryStockId,
            stockDisplayId: chosen.stockId,
          ))
              ?.trim() ??
          '';
    }
    if (!mounted) return;

    setState(() {
      // Full row from this batch — overwrite potency/pack/company when they
      // differ from the previous selection on the line.
      _applyStockToLine(
        line,
        chosen,
        preservePotency: false,
        preserveProduct: true,
      );
      line.batch = batch;
      if (_isUsableQrToken(token)) {
        line.addQrData = token;
      }
      line.manuf = _formatStockDateDisplay(chosen.mfd) ?? line.manuf;
      line.expiry = _formatStockDateDisplay(chosen.exp) ?? line.expiry;
      final mrpText = money(chosen.mrp);
      if (mrpText != null && mrpText.isNotEmpty) {
        line.mrp = mrpText;
      }
      // Available Stock = this batch entry only (minus qty reserved on bill).
      final remaining = chosen.entrySellableQty;
      if (remaining != null && remaining >= 0) {
        final reserved = _reservedQtyForStockIdentity(line);
        line.warehouseStockBase = remaining;
        line.availableStock = _formatAvailableAfterReserve(line, remaining) ??
            (remaining == remaining.roundToDouble()
                ? remaining.toInt().toString()
                : remaining.toStringAsFixed(2));
        if (kDebugMode) {
          debugPrint(
            'applyBatch: $product batch=$batch entry=${chosen.entryStockId} '
            'potency=${chosen.potency} pack=${chosen.packing} '
            'qr=${(line.addQrData ?? '').trim()} remaining=$remaining '
            'reserved=$reserved available=${line.availableStock}',
          );
        }
      }
      line.revision++;
      _recalcLinePrices(line);
    });
  }

  Future<void> _pickPotencyForLine(_BillLine line) async {
    // From stock: only potencies available on this medicine's stock rows.
    if (line.fromStock) {
      if ((line.product ?? '').trim().isEmpty) {
        _toast('Select a product first');
        return;
      }
      await _pickRelatedForLine(
        line,
        title: 'Potency',
        readField: (s) => s.potency,
        assignField: (v) => line.potency = v,
        pool: _potencies,
        poolKeys: _potencyKeys,
        fallbackOptions: const [],
      );
      return;
    }

    if (_potencies.isEmpty || _potencyMasterRows.isEmpty) {
      await _loadMasterDropdowns();
      if (!mounted) return;
    }
    final picked = await _pickLineValue(
      title: 'Potency',
      options: List<String>.from(_potencies),
      selected: line.potency,
      rememberInto: _potencies,
      rememberKeys: _potencyKeys,
    );
    if (picked == null || !mounted) return;

    setState(() {
      line.potency = picked.isEmpty ? null : picked;
      line.revision++;
    });

    await _syncLineFromStock(line, potencyOnly: true);
    await _maybeApplyLineDiscount(line);
  }

  /// When line discount is empty, fill from pharmacy.group / pharmacy.company.
  Future<void> _maybeApplyCompanyOrGroupDiscount(_BillLine line) async {
    if (line.discount.trim().isNotEmpty) {
      _recalculate();
      return;
    }
    final group = (line.group ?? '').trim();
    final company = (line.company ?? '').trim();
    if (group.isEmpty && company.isEmpty) {
      _recalculate();
      return;
    }
    try {
      final sid = await _odooSessionId();
      if (sid.isEmpty) {
        _recalculate();
        return;
      }
      double? disc;
      if (group.isNotEmpty) {
        disc = await OdooRpcHelper.fetchGroupDiscount(sid, group);
      }
      if ((disc == null || disc <= 0) && company.isNotEmpty) {
        disc = await OdooRpcHelper.fetchCompanyDiscount(sid, company);
      }
      if (!mounted) return;
      if (disc != null && disc > 0) {
        final text = disc == disc.roundToDouble()
            ? disc.toInt().toString()
            : disc.toStringAsFixed(2);
        setState(() {
          line.discount = text;
          line.discountAutoFromCategory = false;
          line.revision++;
        });
        _recalcLinePrices(line);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('company/group discount: $e');
    }
    _recalculate();
  }

  String? _primaryAddQrToken(QrData data) {
    final barcode = data.productBarcode?.trim();
    if (barcode != null && barcode.isNotEmpty) return barcode;
    final uid = data.uid?.trim();
    if (uid != null && uid.isNotEmpty) return uid;
    final lineUid = data.lineUid?.trim();
    if (lineUid != null && lineUid.isNotEmpty) return lineUid;
    return null;
  }

  String? _alternateAddQrToken(QrData data, String? primary) {
    final candidates = <String?>[
      data.uid,
      data.lineUid,
      data.productBarcode,
    ];
    for (final c in candidates) {
      final t = c?.trim();
      if (t != null && t.isNotEmpty && t != primary) return t;
    }
    return null;
  }

  void _attachLocalQrMeta(
    _BillLine line,
    QrData data, {
    double? reserveQty,
  }) {
    line.fromStock = true;
    line.addedThisSession = true;
    final primary = _primaryAddQrToken(data);
    if (primary != null && primary.isNotEmpty) {
      line.addQrData = primary;
    }
    if (data.stockEntryId != null) {
      line.stockDisplayId = data.stockDisplayId ?? data.stockEntryId;
      line.entryStockId ??= data.stockEntryId;
    } else if (data.stockDisplayId != null) {
      line.stockDisplayId ??= data.stockDisplayId;
    } else if (data.productId != null) {
      line.stockDisplayId ??= data.productId;
    }
    // Do not fall back to bare stock ids — Laravel add_to_invoice hangs on
    // numeric-only qr_data. Save resolves barcode via get_stock / website form.
    if (!_isUsableQrToken(line.addQrData)) {
      line.addQrData = null;
    }
    final stock = data.availableStock ?? data.stockQty;
    if (stock != null && stock >= 0) {
      // Remember warehouse so Qty edits can raise/lower Available Stock.
      line.warehouseStockBase = stock;
      // Fresh scan: show warehouse remaining after this line's qty.
      final reserved = reserveQty ?? InvoiceCalcHelper.parseNum(line.qty);
      final remaining = (stock - reserved).clamp(0, double.infinity);
      line.availableStock = remaining == remaining.roundToDouble()
          ? remaining.toInt().toString()
          : remaining.toStringAsFixed(2);
    }
    final alt = _alternateAddQrToken(data, line.addQrData);
    if (alt != null && alt.isNotEmpty) {
      line.addQrDataAlt ??= alt;
    }
  }

  void _markLineServerCommitted(
      _BillLine line,
      QrData data,
      double qty, {
        int? invoiceId,
        bool rpcAdjustedItemQty = false,
      }) {
    _attachLocalQrMeta(line, data);
    line.serverCommitted = true;
    line.serverCommittedQty += qty;
    if (rpcAdjustedItemQty) line.rpcAdjustedItemQty = true;
    if (invoiceId != null) {
      line.serverInvoiceId = invoiceId;
      _serverInvoiceId = invoiceId;
    }
    _markLineStockCommitted(line);
  }

  void _addOrUpdateLineFromQr(
      QrData data,
      double qty, {
        int? invoiceId,
        bool rpcAdjustedItemQty = false,
        bool commitToServer = true,
      }) {
    String? money(double? v) {
      if (v == null) return null;
      return v == v.roundToDouble()
          ? v.toInt().toString()
          : v.toStringAsFixed(2);
    }

    final product = data.productName?.trim();
    final potency = data.potency?.trim();
    final batch = data.batch?.trim();
    final qtyText = qty == qty.roundToDouble()
        ? qty.toInt().toString()
        : qty.toString();
    final manuf = StockDateParser.toMonthYearDisplay(data.mfd);
    final expiry = StockDateParser.toMonthYearDisplay(data.expiry);
    final unitP = money(data.unitPrice);
    // Do not auto-fill line discount from QR — only show when user enters it.

    late final int existingIndex;
    setState(() {
      // Drop unused blank "Add a line" drafts so QR results aren't mixed with
      // an empty expanded card. User can tap Add a line again when needed.
      if (_lines.any((l) => l.isBlankDraft)) {
        _lines = _lines.where((l) => !l.isBlankDraft).toList();
      }
      _editingLineIndex = null;
      _lineRequiredErrors = {};
      if ((_billedBy ?? '').trim().isEmpty) {
        _billedBy = _kDefaultBilledBy;
      }

      existingIndex = _lines.indexWhere((l) {
        final sameProduct = (l.product ?? '').trim().toLowerCase() ==
            (product ?? '').toLowerCase();
        final samePotency = (l.potency ?? '').trim().toLowerCase() ==
            (potency ?? '').toLowerCase();
        final sameBatch = (l.batch ?? '').trim().toLowerCase() ==
            (batch ?? '').toLowerCase();
        return sameProduct &&
            samePotency &&
            sameBatch &&
            (product ?? '').isNotEmpty;
      });

      if (existingIndex >= 0) {
        final line = _lines[existingIndex];
        final prev = double.tryParse(line.qty) ?? 0;
        line.qty = (prev + qty) == (prev + qty).roundToDouble()
            ? (prev + qty).toInt().toString()
            : (prev + qty).toString();
        // Fill missing website columns if a later scan has them.
        if ((line.manuf == null || line.manuf!.trim().isEmpty) &&
            manuf != null &&
            manuf.isNotEmpty) {
          line.manuf = manuf;
        }
        if ((line.expiry == null || line.expiry!.trim().isEmpty) &&
            expiry != null &&
            expiry.isNotEmpty) {
          line.expiry = expiry;
        }
        if (line.unitP.trim().isEmpty && unitP != null) {
          // unitP from scan may be tax-inclusive — recalc from MRP instead.
          _recalcLinePrices(line);
        }
        if (commitToServer) {
          _markLineServerCommitted(
            line,
            data,
            qty,
            invoiceId: invoiceId,
            rpcAdjustedItemQty: rpcAdjustedItemQty,
          );
        } else {
          _attachLocalQrMeta(line, data);
          // Warehouse from QR minus total reserved qty for this identity.
          _recomputeLineAvailableStock(line);
          if ((line.availableStock ?? '').trim().isEmpty) {
            _bumpLineAvailableStock(line, restored: -qty);
          }
        }
        line.revision++;
      } else {
        final line = _BillLine();
        final t = _LineTemplate(
          product: product?.isEmpty == true ? null : product,
          potency: potency?.isEmpty == true ? null : potency,
          company: data.company?.trim().isEmpty == true
              ? null
              : data.company?.trim(),
          batch: batch?.isEmpty == true ? null : batch,
          manuf: manuf,
          expiry: expiry,
          pack: data.packing?.trim().isEmpty == true
              ? null
              : data.packing?.trim(),
          group: data.group?.trim().isEmpty == true ? null : data.group?.trim(),
          mrp: money(data.mrp),
          tax: money(
            InvoiceCalcHelper.normalizeCustomerTaxPercent(data.tax),
          ),
          hsn: data.hsn?.trim().isEmpty == true ? null : data.hsn?.trim(),
          rack: data.rack?.trim().isEmpty == true ? null : data.rack?.trim(),
        );
        line.applyFromStock(t);
        // Force MFD/EXPIRY even if template merge skipped blanks.
        line.manuf = manuf ?? line.manuf;
        line.expiry = expiry ?? line.expiry;
        line.qty = qtyText;
        _recalcLinePrices(line);
        if (commitToServer) {
          _markLineServerCommitted(
            line,
            data,
            qty,
            invoiceId: invoiceId,
            rpcAdjustedItemQty: rpcAdjustedItemQty,
          );
        } else {
          _attachLocalQrMeta(line, data, reserveQty: qty);
        }
        line.revision++;
        _mergeTemplateIntoPools(t);
        _templates.add(t);
        _lines = [..._lines, line];
      }
    });
    _recalculate();
    final target = existingIndex >= 0
        ? existingIndex
        : _lines.length - 1;
    if (target >= 0 && target < _lines.length) {
      // Ensure Available Stock reflects the qty just reserved locally.
      _recomputeLineAvailableStock(_lines[target]);
      if (kDebugMode) {
        debugPrint(
          'scan stock line=${_lines[target].product} '
          'qty=${_lines[target].qty} '
          'warehouse=${_lines[target].warehouseStockBase} '
          'available=${_lines[target].availableStock}',
        );
      }
      setState(() {});
      unawaited(_applyWebsiteStockId(_lines[target]));
      unawaited(_enrichQrLine(_lines[target]));
      if (commitToServer) {
        unawaited(_resolveOdooLineIdAfterQr(_lines[target]));
        unawaited(_reloadInvoiceHeaderAfterQr(invoiceId ?? _serverInvoiceId));
      }
    }
  }

  /// Bind QR-added bill lines to `account.move.line` so Dis% can be written.
  Future<void> _resolveOdooLineIdAfterQr(_BillLine line) async {
    try {
      final sid = await _odooSessionId();
      if (sid.isEmpty) return;
      await _ensureOdooLineId(line, sid);
    } catch (e) {
      if (kDebugMode) debugPrint('resolveOdooLineIdAfterQr: $e');
    }
  }

  /// After QR add, pull invoice header (customer/address/billed by/…) from Laravel.
  Future<void> _reloadInvoiceHeaderAfterQr(int? invoiceId) async {
    final id = invoiceId;
    if (id == null || id <= 0) return;
    try {
      if (!mounted) return;
      final inv = await InvoiceDetailService.fetchCustomerInvoice(
        context,
        seed: InvoiceSummaryModel(
          id: id,
          invoiceNumber: _invoiceNumber,
          billedBy: _billedBy,
        ),
      );
      if (!mounted) return;
      setState(() {
        final cust = (inv.displayCustomer ?? '').trim();
        if (cust.isNotEmpty &&
            !InvoiceSummaryModel.isPlaceholderCustomerName(cust)) {
          _customer = _NamedOption(
            name: cust,
            id: inv.pharmacyCustomerId,
            address: inv.address,
            phone: inv.phone,
          );
          if ((inv.address ?? '').trim().isNotEmpty) {
            _addressCtrl.text = inv.address!.trim();
          }
          if ((inv.phone ?? '').trim().isNotEmpty) {
            _phoneCtrl.text = inv.phone!.trim();
          }
        }
        final doctor = (inv.doctor ?? '').trim();
        if (doctor.isNotEmpty) {
          _doctor = _NamedOption(name: doctor);
        }
        if ((inv.expense ?? '').trim().isNotEmpty) {
          _expenseTextCtrl.text = inv.expense!.trim();
        }
        if (inv.expenseAmt != null) {
          final e = inv.expenseAmt!;
          _expenseCtrl.text =
              e == e.roundToDouble() ? e.toInt().toString() : e.toString();
        }
        final pay = (inv.paymentMode ?? '').trim();
        if (pay.isNotEmpty) {
          _paymentMode = _normalizePaymentMode(pay);
        }
        if ((inv.gstType ?? '').trim().isNotEmpty) {
          _gstType = _normalizeGstType(inv.gstType);
        }
        if ((inv.invoiceDate ?? '').trim().isNotEmpty) {
          final parsed = CalendarDate.parse(inv.invoiceDate);
          _invoiceDateDisplay =
          parsed != null ? CalendarDate.dmy(parsed) : inv.invoiceDate!.trim();
        }
        // Server value wins when present (e.g. another user billed the invoice).
        _applyBilledByFromServer(inv.billedBy);
        final responsible = (inv.responsiblePerson ?? '').trim();
        if (responsible.isNotEmpty) {
          _responsible = _NamedOption(name: responsible);
        }
        if ((inv.verifiedBy ?? '').trim().isNotEmpty) {
          _verifiedByCtrl.text = inv.verifiedBy!.trim();
        }
      });
      if (_customer != null) unawaited(_loadCustomerBalances(_customer!));
    } catch (e) {
      if (kDebugMode) debugPrint('reload invoice header after QR: $e');
    }
  }

  Future<void> _enrichQrLine(_BillLine line) async {
    if (line.hasRequiredLineFields) {
      await _maybeApplyLineDiscount(line);
      return;
    }
    await _syncLineFromStock(line);
    if (!mounted) return;
    await _maybeApplyLineDiscount(line);
    if (!mounted) return;
    setState(() {});
    _recalculate();
  }

  Future<StockItemModel?> _pickProductFromStock({String? selected}) async {
    _dismissKeyboard();

    final result = await showModalBottomSheet<StockItemModel>(
      context: context,
      isScrollControlled: true,
      backgroundColor: sectionBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        var query = '';
        var hits = <StockItemModel>[];
        var loading = false;
        Timer? debounce;
        var searchGeneration = 0;
        var initialLoadDone = false;

        Future<void> runSearch(void Function(void Function()) setModal) async {
          final generation = ++searchGeneration;
          setModal(() => loading = true);
          final items = await _fetchStockSearch(query);
          if (!ctx.mounted || generation != searchGeneration) return;
          setModal(() {
            hits = items;
            loading = false;
          });
        }

        return StatefulBuilder(
          builder: (ctx, setModal) {
            if (!initialLoadDone) {
              initialLoadDone = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                runSearch(setModal);
              });
            }

            final trimmed = query.trim();
            final canCreate = trimmed.isNotEmpty &&
                !hits.any(
                      (item) =>
                  item.medicineLabel.toLowerCase() == trimmed.toLowerCase(),
                ) &&
                !_products.any(
                      (name) => name.toLowerCase() == trimmed.toLowerCase(),
                );

            String subtitle(StockItemModel item) {
              final parts = <String>[
                if (item.stockDisplayId != null) 'ID ${item.stockDisplayId}',
                if ((item.potency ?? '').trim().isNotEmpty) item.potency!.trim(),
                if ((item.company ?? '').trim().isNotEmpty) item.company!.trim(),
                if ((item.batch ?? '').trim().isNotEmpty) 'Batch ${item.batch!.trim()}',
              ];
              return parts.join(' · ');
            }

            return Theme(
              data: Theme.of(ctx).copyWith(
                colorScheme: const ColorScheme.light(
                  primary: sectionAccent,
                  onPrimary: sectionOnAccent,
                  surface: sectionCard,
                  onSurface: sectionText,
                ),
                listTileTheme: const ListTileThemeData(
                  textColor: sectionText,
                  iconColor: sectionTextMuted,
                  selectedColor: sectionAccent,
                ),
              ),
              child: Padding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewInsetsOf(ctx).bottom,
                ),
                child: SafeArea(
                  child: SizedBox(
                    height: MediaQuery.sizeOf(ctx).height * 0.75,
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
                          child: Row(
                            children: [
                              const Expanded(
                                child: Text(
                                  'Product (from stock)',
                                  style: TextStyle(
                                    color: sectionText,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 18,
                                  ),
                                ),
                              ),
                              if (loading)
                                const Padding(
                                  padding: EdgeInsets.only(right: 8),
                                  child: SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: sectionAccent,
                                    ),
                                  ),
                                ),
                              TextButton(
                                onPressed: () {
                                  debounce?.cancel();
                                  Navigator.pop(ctx);
                                },
                                child: const Text(
                                  'Close',
                                  style: TextStyle(color: sectionAccent),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: TextField(
                            autofocus: true,
                            style: const TextStyle(color: sectionText),
                            cursorColor: sectionAccent,
                            decoration: InputDecoration(
                              hintText: 'Search stock medicines…',
                              hintStyle: const TextStyle(
                                color: sectionTextMuted,
                              ),
                              prefixIcon: const Icon(
                                Icons.search,
                                color: sectionTextMuted,
                              ),
                              filled: true,
                              fillColor: sectionCard,
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: const BorderSide(
                                  color: sectionCardBorder,
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: const BorderSide(
                                  color: sectionAccent,
                                  width: 1.5,
                                ),
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onChanged: (v) {
                              // Keep prior hits visible while the next search
                              // runs — never swap the list for a spinner.
                              setModal(() => query = v);
                              debounce?.cancel();
                              debounce = Timer(
                                const Duration(milliseconds: 350),
                                () => runSearch(setModal),
                              );
                            },
                          ),
                        ),
                        if (canCreate)
                          ListTile(
                            leading: const Icon(
                              Icons.add,
                              color: sectionAccent,
                            ),
                            title: Text(
                              'Create "$trimmed"',
                              style: const TextStyle(
                                color: sectionAccent,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            onTap: () {
                              debounce?.cancel();
                              _addOpt(_products, _productKeys, trimmed);
                              Navigator.pop(
                                ctx,
                                StockItemModel(medicine: trimmed),
                              );
                            },
                          ),
                        Expanded(
                          child: hits.isEmpty
                              ? Center(
                                  child: Text(
                                    loading
                                        ? 'Searching…'
                                        : 'No stock matches. Type to search or create.',
                                    style: const TextStyle(
                                      color: sectionTextMuted,
                                    ),
                                  ),
                                )
                              : ListView.builder(
                                  itemCount: hits.length,
                                  itemBuilder: (context, index) {
                                    final item = hits[index];
                                    final name = item.medicineLabel;
                                    final sub = subtitle(item);
                                    final isSelected = selected != null &&
                                        selected.toLowerCase() ==
                                            name.toLowerCase();
                                    return ListTile(
                                      title: Text(
                                        name,
                                        style: const TextStyle(
                                          color: sectionText,
                                        ),
                                      ),
                                      subtitle: sub.isEmpty
                                          ? null
                                          : Text(
                                              sub,
                                              style: const TextStyle(
                                                color: sectionTextMuted,
                                                fontSize: 14,
                                              ),
                                            ),
                                      trailing: isSelected
                                          ? const Icon(
                                              Icons.check,
                                              color: sectionAccent,
                                            )
                                          : null,
                                      onTap: () {
                                        debounce?.cancel();
                                        Navigator.pop(ctx, item);
                                      },
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    if (mounted) _dismissKeyboardAfterFrame();
    return result;
  }

  Future<_NamedOption?> _pickOrCreateName({
    required String title,
    required List<_NamedOption> options,
    _NamedOption? selected,
    required Future<void> Function(String name) onCreate,
    bool matchContains = false,
    /// Optional website/API search while typing (e.g. customers master).
    Future<List<_NamedOption>> Function(String query)? remoteSearch,
  }) async {
    _dismissKeyboard();

    final result = await showModalBottomSheet<_NamedOption>(
      context: context,
      isScrollControlled: true,
      backgroundColor: sectionBg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        var query = '';
        var liveOptions = List<_NamedOption>.from(options);
        var searchGen = 0;
        var isSearching = false;
        Timer? debounce;
        return StatefulBuilder(
          builder: (ctx, setModal) {
            final q = query.trim().toLowerCase();
            final filtered = () {
              final source = _dedupeNamedOptionsByName(liveOptions);
              if (q.isEmpty) {
                return source;
              }
              final starts = <_NamedOption>[];
              final contains = <_NamedOption>[];
              final seen = <String>{};
              for (final o in source) {
                final name = o.name.toLowerCase();
                if (!seen.add(name)) continue;
                if (name.startsWith(q)) {
                  starts.add(o);
                } else if (matchContains && name.contains(q)) {
                  contains.add(o);
                }
              }
              // Priority: names starting with the query, then other matches.
              return [...starts, ...contains];
            }();
            final canCreate = query.trim().isNotEmpty &&
                !liveOptions.any(
                      (o) => o.name.toLowerCase() == query.trim().toLowerCase(),
                );
            // Avoid flashing "No matches" while the website search is in flight.
            final showSearching = remoteSearch != null &&
                query.trim().isNotEmpty &&
                isSearching &&
                filtered.isEmpty;

            Future<void> runRemoteSearch(String raw) async {
              final search = remoteSearch;
              if (search == null) return;
              final gen = ++searchGen;
              final needle = raw.trim();
              if (needle.isEmpty) {
                if (ctx.mounted) {
                  setModal(() => isSearching = false);
                }
                return;
              }
              if (ctx.mounted) setModal(() => isSearching = true);
              try {
                final extra = await search(needle);
                if (!ctx.mounted || gen != searchGen) return;
                if (kDebugMode) {
                  debugPrint(
                    'pick remoteSearch q=$needle got=${extra.length}'
                    '${extra.isEmpty ? '' : ' first=${extra.first.name}'}',
                  );
                }
                setModal(() {
                  if (extra.isNotEmpty) {
                    final merged = _dedupeNamedOptionsByName([
                      ...liveOptions,
                      ...extra,
                    ]);
                    final rankNeedle = needle.toLowerCase();
                    merged.sort((a, b) {
                      final an = a.name.toLowerCase();
                      final bn = b.name.toLowerCase();
                      final aStarts = an.startsWith(rankNeedle);
                      final bStarts = bn.startsWith(rankNeedle);
                      if (aStarts != bStarts) return aStarts ? -1 : 1;
                      return an.compareTo(bn);
                    });
                    liveOptions = merged;
                  }
                  if (gen == searchGen) isSearching = false;
                });
              } catch (e) {
                if (kDebugMode) debugPrint('pick remoteSearch: $e');
                if (ctx.mounted && gen == searchGen) {
                  setModal(() => isSearching = false);
                }
              }
            }

            return Theme(
              data: Theme.of(ctx).copyWith(
                colorScheme: const ColorScheme.light(
                  primary: sectionAccent,
                  onPrimary: sectionOnAccent,
                  surface: sectionCard,
                  onSurface: sectionText,
                ),
                listTileTheme: const ListTileThemeData(
                  textColor: sectionText,
                  iconColor: sectionTextMuted,
                  selectedColor: sectionAccent,
                ),
              ),
              child: Padding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewInsetsOf(ctx).bottom,
                ),
                child: SafeArea(
                  child: SizedBox(
                    height: MediaQuery.sizeOf(ctx).height * 0.75,
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  title,
                                  style: const TextStyle(
                                    color: sectionText,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 18,
                                  ),
                                ),
                              ),
                              if (isSearching)
                                const Padding(
                                  padding: EdgeInsets.only(right: 8),
                                  child: SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: sectionAccent,
                                    ),
                                  ),
                                )
                              else if (liveOptions.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Text(
                                    '${filtered.length}/${liveOptions.length}',
                                    style: const TextStyle(
                                      color: sectionTextMuted,
                                      fontSize: 14,
                                    ),
                                  ),
                                ),
                              TextButton(
                                onPressed: () {
                                  debounce?.cancel();
                                  Navigator.pop(ctx);
                                },
                                child: const Text(
                                  'Close',
                                  style: TextStyle(color: sectionAccent),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: TextField(
                            autofocus: true,
                            style: const TextStyle(color: sectionText),
                            cursorColor: sectionAccent,
                            decoration: InputDecoration(
                              hintText: remoteSearch != null
                                  ? 'Type to search website…'
                                  : 'Search or type to create…',
                              hintStyle: const TextStyle(
                                color: sectionTextMuted,
                              ),
                              prefixIcon: const Icon(
                                Icons.search,
                                color: sectionTextMuted,
                              ),
                              filled: true,
                              fillColor: sectionCard,
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: const BorderSide(
                                  color: sectionCardBorder,
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: const BorderSide(
                                  color: sectionAccent,
                                  width: 1.5,
                                ),
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onChanged: (v) {
                              setModal(() {
                                query = v;
                                if (remoteSearch != null &&
                                    v.trim().isNotEmpty) {
                                  // Spinner only — keep current filtered rows.
                                  isSearching = true;
                                } else {
                                  isSearching = false;
                                }
                              });
                              debounce?.cancel();
                              if (remoteSearch == null) return;
                              final needle = v.trim();
                              if (needle.isEmpty) return;
                              debounce = Timer(
                                const Duration(milliseconds: 400),
                                () => unawaited(runRemoteSearch(needle)),
                              );
                            },
                          ),
                        ),
                        if (canCreate && !isSearching)
                          ListTile(
                            leading: const Icon(
                              Icons.add,
                              color: sectionAccent,
                            ),
                            title: Text(
                              'Create "${query.trim()}"',
                              style: const TextStyle(
                                color: sectionAccent,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            // Pop immediately with the name — never await network
                            // here or the sheet can dismiss without a result and
                            // the Customer field stays empty.
                            onTap: () {
                              debounce?.cancel();
                              final name = query.trim();
                              if (name.isEmpty) return;
                              Navigator.pop(ctx, _NamedOption(name: name));
                            },
                          ),
                        ListTile(
                          title: const Text(
                            'Clear selection',
                            style: TextStyle(
                              color: sectionTextMuted,
                            ),
                          ),
                          onTap: () {
                            debounce?.cancel();
                            Navigator.pop(ctx, const _NamedOption(name: ''));
                          },
                        ),
                        const Divider(color: sectionCardBorder),
                        Expanded(
                          child: filtered.isEmpty
                              ? Center(
                                  child: showSearching
                                      ? const Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: 28,
                                              height: 28,
                                              child:
                                                  CircularProgressIndicator(
                                                strokeWidth: 2.5,
                                                color: sectionAccent,
                                              ),
                                            ),
                                            SizedBox(height: 12),
                                            Text(
                                              'Searching…',
                                              style: TextStyle(
                                                color: sectionTextMuted,
                                              ),
                                            ),
                                          ],
                                        )
                                      : Text(
                                          canCreate
                                              ? 'No matches — create above'
                                              : liveOptions.isEmpty
                                                  ? 'No saved options — type to create'
                                                  : q.isEmpty
                                                      ? 'Start typing…'
                                                      : 'No matches',
                                          style: const TextStyle(
                                            color: sectionTextMuted,
                                          ),
                                        ),
                                )
                              : ListView.builder(
                                  itemCount: filtered.length,
                                  itemBuilder: (_, i) {
                                    final item = filtered[i];
                                    final isSelected =
                                        selected?.name == item.name &&
                                            selected?.id == item.id;
                                    return ListTile(
                                      title: Text(
                                        item.name,
                                        style: const TextStyle(
                                          color: sectionText,
                                        ),
                                      ),
                                      trailing: isSelected
                                          ? const Icon(
                                              Icons.check,
                                              color: sectionAccent,
                                            )
                                          : null,
                                      onTap: () {
                                        debounce?.cancel();
                                        Navigator.pop(ctx, item);
                                      },
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    // Autofocused search field in the sheet dumps focus onto Address when closed.
    if (mounted) _dismissKeyboardAfterFrame();

    // Fire create side-effects without blocking the returned selection so the
    // Customer / name field can update immediately.
    final created = result;
    if (created != null &&
        created.name.trim().isNotEmpty &&
        !options.any(
          (o) => o.name.toLowerCase() == created.name.trim().toLowerCase(),
        )) {
      final createdName = created.name.trim();
      unawaited(() async {
        try {
          await onCreate(createdName);
        } catch (e) {
          if (kDebugMode) debugPrint('pickOrCreate onCreate: $e');
        }
      }());
    }
    return result;
  }

  Future<String?> _pickLineValue({
    required String title,
    required List<String> options,
    String? selected,
    List<String>? rememberInto,
    Set<String>? rememberKeys,
    bool matchContains = false,
    /// When true (stock medicine), never replace [options] with the global
    /// potency master — that was making every potency appear again.
    bool lockOptions = false,
  }) async {
    _dismissKeyboard();
    // Free-text potency only: fill an empty/thin list from the website master.
    // Stock-scoped callers already pass medicine-only potencies — do not
    // overwrite those with the global list.
    if (title == 'Potency' &&
        !lockOptions &&
        options.isEmpty &&
        (_potencies.length < 50 || _potencyMasterRows.isEmpty)) {
      await _loadMasterDropdowns();
      if (!mounted) return null;
      options = List<String>.from(_potencies);
    }
    final named = options.map((e) => _NamedOption(name: e)).toList();
    final picked = await _pickOrCreateName(
      title: title == 'Potency' ? 'Search: Potency' : title,
      options: named,
      selected: selected == null || selected.isEmpty
          ? null
          : _NamedOption(name: selected),
      matchContains: matchContains || title == 'Potency',
      onCreate: (name) async {
        final t = name.trim();
        if (t.isEmpty) return;
        if (rememberInto != null) {
          _addOpt(rememberInto, rememberKeys ?? {}, t);
        }
      },
    );
    if (picked == null) return null;
    if (picked.name.isEmpty) return '';
    final t = picked.name.trim();
    if (t.isNotEmpty && rememberInto != null) {
      _addOpt(rememberInto, rememberKeys ?? {}, t);
    }
    return picked.name;
  }

  Future<void> _openScanner() async {
    if (_isPaidEdit) {
      _toast('This bill is paid. Scanning is not allowed.');
      return;
    }
    FocusScope.of(context).unfocus();
    SystemChannels.textInput.invokeMethod('TextInput.hide');

    // Local-until-Save: scan only fills the phone bill. Save commits.
    _serverInvoiceId ??= widget.editInvoice?.id;
    if (!mounted) return;

    final result = await AddToCustomerPage.showPopup(
      context,
      lockedInvoiceNumber: _invoiceNumber,
      lockedInvoiceId: _serverInvoiceId ?? widget.editInvoice?.id,
      deferServerCommit: true,
      localReservedQty: ({
        String? product,
        String? potency,
        String? batch,
        String? pack,
      }) =>
          _reservedQtyForIdentity(
            product: product,
            potency: potency,
            batch: batch,
            pack: pack,
          ),
    );
    if (result != null && mounted) {
      _addOrUpdateLineFromQr(
        result.data,
        result.qty,
        invoiceId: result.invoiceId ?? _serverInvoiceId,
        rpcAdjustedItemQty: false,
        commitToServer: false,
      );
    }
  }

  bool get _isCreditPayment =>
      (_paymentMode ?? '').trim().toLowerCase().contains('credit');

  bool get _isPaidEdit => widget.editInvoice?.sectionKey == 'paid';

  /// True when this bill already exists as an Odoo `account.move`.
  bool get _hasServerInvoice =>
      _serverInvoiceId != null ||
          _invoiceCommittedOnServer ||
          widget.editInvoice?.id != null;

  /// Create the draft on the server when the UI only has a local preview number.
  ///
  /// With Odoo RPC off, Laravel `add_to_invoice` creates the bill on first
  /// Save — we only need a non-empty invoice number here.
  Future<bool> _ensureServerInvoice(LoginViewmodel login) async {
    _serverInvoiceId ??= widget.editInvoice?.id;
    if (_hasServerInvoice) {
      // Prefer resolving id if we only know the number.
      if (_serverInvoiceId == null && _invoiceNumber.trim().isNotEmpty) {
        try {
          final sid = await _odooSessionId();
          final id = await OdooRpcHelper.findCustomerInvoiceId(
            sid,
            _invoiceNumber,
          );
          if (id != null) {
            _serverInvoiceId = id;
            _invoiceCommittedOnServer = true;
          }
        } catch (e) {
          if (kDebugMode) debugPrint('resolve existing invoice id: $e');
        }
      }
      return _serverInvoiceId != null || widget.editInvoice != null;
    }

    if (!AppConfig.odooRpcEnabled) {
      return _invoiceNumber.trim().isNotEmpty;
    }

    final sessionId = login.sessionId ?? '';
    if (sessionId.isEmpty) return false;

    final known = <String>{
      ...widget.existingNumbers,
      ...widget.existingInvoices.map((e) => e.displayNumber),
    };

    final draft = await InvoiceDraftHelper.createEmptyDraft(
      sessionId: sessionId,
      knownNumbers: known,
      login: login.loginEmail,
      password: login.loginPassword,
      db: LoginViewmodel.dbName,
    );

    if (draft == null) return false;

    if (mounted) {
      setState(() {
        _invoiceNumber = draft.invoiceNumber;
        _serverInvoiceId = draft.invoiceId;
        _invoiceCommittedOnServer = true;
        _draftCreatedThisSession = true;
      });
    } else {
      _invoiceNumber = draft.invoiceNumber;
      _serverInvoiceId = draft.invoiceId;
      _invoiceCommittedOnServer = true;
      _draftCreatedThisSession = true;
    }

    return true;
  }

  /// Push manually added stock lines to the Odoo draft invoice.
  /// Prefers add_to_invoice when a QR/barcode exists; otherwise writes
  /// pharmacy lines with [stock_entry_id] (manual stock pick has no barcode).
  Future<bool> _commitPendingLines(LoginViewmodel login) async {
    final pending = _lines
        .where(
          (l) =>
      !l.serverCommitted &&
          l.hasRequiredLineFields &&
          InvoiceCalcHelper.parseNum(l.qty) > 0,
    )
        .toList(growable: false);
    if (pending.isEmpty) return true;

    final flutterSid = login.sessionId ?? '';
    if (flutterSid.isEmpty) {
      _toast('Session expired. Please log in again.');
      return false;
    }
    // Fast Save (Laravel): skip website Odoo session lookup — add_to_invoice
    // only needs the Flutter bearer token.
    final sid =
        AppConfig.odooRpcEnabled ? await _odooSessionId() : flutterSid;
    final odooSid = sid.isNotEmpty ? sid : flutterSid;

    var moveId = _serverInvoiceId;
    if ((moveId == null || moveId <= 0) && AppConfig.odooRpcEnabled) {
      _toast('Invoice was not created on server. Try Save again.');
      return false;
    }

    final webApi = WebApiImpl();

    for (var i = 0; i < pending.length; i++) {
      final line = pending[i];
      final qty = InvoiceCalcHelper.parseNum(line.qty);

      // Free-text line: write without stock_entry_id / stock deduction.
      if (!line.fromStock) {
        // Laravel path: keep as free-text (no stock deduction). Create the
        // website draft if needed, then append a manual form line.
        if (!AppConfig.odooRpcEnabled) {
          var email = (login.loginEmail ?? '').trim();
          var pass = login.loginPassword ?? '';
          if (email.isEmpty || pass.isEmpty) {
            final saved = await AuthSessionStore.load();
            email = (saved?.email ?? '').trim();
            pass = saved?.password ?? '';
          }
          if (email.isEmpty || pass.isEmpty) {
            _toast('Session expired. Please log in again.');
            return false;
          }

          var manualMoveId = moveId;
          if (manualMoveId == null || manualMoveId <= 0) {
            final draft =
                await FlutterCustomerInvoiceWebApi.createEmptyInvoiceViaWebsite(
              email: email,
              password: pass,
              preferredInvoiceNumber: _invoiceNumber.trim(),
              apiToken: AuthSessionStore.currentApiToken,
            );
            if (draft == null || draft.invoiceId <= 0) {
              _toast(
                'Line ${i + 1}: could not create invoice for '
                '${line.product ?? 'product'}.',
              );
              return false;
            }
            manualMoveId = draft.invoiceId;
            moveId = draft.invoiceId;
            _serverInvoiceId = draft.invoiceId;
            final num = draft.invoiceNumber.trim();
            if (num.isNotEmpty) _invoiceNumber = num;
            _invoiceCommittedOnServer = true;
          }

          final unit = InvoiceCalcHelper.parseNum(line.mrp);
          final disc = InvoiceCalcHelper.parseNum(line.discount);
          final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
            InvoiceCalcHelper.parseNum(line.tax),
          );
          // Laravel needs medicine_id (and related master ids) — free-text
          // name fields alone do not create invoice lines on this host.
          final masters = await FlutterStockWebApi.resolveMasterIds(
            email: email,
            password: pass,
            apiToken: AuthSessionStore.currentApiToken,
            medicine: line.product ?? '',
            potency: line.potency,
            packing: line.pack,
            company: line.company,
            group: line.group,
            rack: line.rack,
            createMissing: true,
          );
          final medicineId = masters['medicine_id'];
          if (medicineId == null || medicineId <= 0) {
            _toast(
              'Line ${i + 1}: could not create/find medicine '
              '${line.product ?? 'product'} on the website.',
            );
            return false;
          }
          final ok =
              await FlutterCustomerInvoiceWebApi.addManualLineViaWebsiteForm(
            invoiceId: manualMoveId,
            productName: line.product ?? '',
            quantity: qty,
            email: email,
            password: pass,
            potency: line.potency,
            company: line.company,
            pack: line.pack,
            group: line.group,
            batch: line.batch,
            hsn: line.hsn,
            rack: line.rack,
            mfd: line.manuf,
            expiry: line.expiry,
            mrp: unit > 0 ? unit : null,
            discount: disc > 0 ? disc : null,
            taxPercent: taxPct,
            medicineId: medicineId,
            potencyId: masters['potency_id'],
            packingId: masters['packing_id'],
            companyId: masters['company_id'],
            groupId: masters['group_id'],
            rackId: masters['rack_id'],
            sessionId: flutterSid,
            apiToken: AuthSessionStore.currentApiToken,
          );
          if (!ok) {
            _toast(
              'Line ${i + 1}: could not add ${line.product ?? 'product'} '
              '(From stock off). Try again or turn From stock on.',
            );
            return false;
          }
          line.serverCommitted = true;
          line.serverCommittedQty = qty;
          line.addedThisSession = true;
          line.rpcAdjustedItemQty = false;
          line.serverInvoiceId = manualMoveId;
          _invoiceCommittedOnServer = true;
          continue;
        } else {
          final manualMoveId = moveId;
          if (manualMoveId == null || manualMoveId <= 0) {
            _toast(
              'Line ${i + 1}: save a stock/QR product first, then add manual lines.',
            );
            return false;
          }
          final unit = InvoiceCalcHelper.parseNum(line.mrp);
          final disc = InvoiceCalcHelper.parseNum(line.discount);
          final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
            InvoiceCalcHelper.parseNum(line.tax),
          );
          final ok = await OdooRpcHelper.addManualLineToCustomerInvoice(
            odooSid,
            invoiceId: manualMoveId,
            productName: line.product ?? '',
            quantity: qty,
            potency: line.potency,
            company: line.company,
            pack: line.pack,
            group: line.group,
            batch: line.batch,
            hsn: line.hsn,
            rack: line.rack,
            mfd: line.manuf,
            expiry: line.expiry,
            priceUnit: unit > 0 ? unit : null,
            discount: disc > 0 ? disc : null,
            taxPercent: taxPct,
          );
          if (!ok) {
            _toast(
              'Line ${i + 1}: could not add ${line.product ?? 'product'} to bill.',
            );
            return false;
          }
          line.serverCommitted = true;
          line.serverCommittedQty = qty;
          line.addedThisSession = true;
          line.rpcAdjustedItemQty = false;
          line.serverInvoiceId = moveId;
          _markLineStockCommitted(line);
          _invoiceCommittedOnServer = true;
          continue;
        }
      }

      final existingToken = (line.addQrData ?? '').trim();
      final hasUsableToken = _isUsableQrToken(existingToken);
      Map<String, dynamic>? stockRow;
      // Fast Save: skip stock RPC / list lookup when line_uid is already set.
      if (!hasUsableToken &&
          existingToken.isEmpty &&
          AppConfig.odooRpcEnabled) {
        stockRow = await OdooRpcHelper.findEntryStockRow(
          odooSid,
          stockDisplayId: line.stockDisplayId,
          entryStockId: line.entryStockId,
          medicine: line.product,
          batch: line.batch,
          potency: line.potency,
        );
      }

      // Laravel: resolve QR token from Flutter stock list when missing.
      StockItemModel? flutterStock;
      if (!hasUsableToken && existingToken.isEmpty) {
        flutterStock = await _resolveFlutterStockForCommit(line);
        if (flutterStock != null) {
          line.stockDisplayId ??= flutterStock.stockDisplayId;
          line.entryStockId ??= flutterStock.entryStockId;
        }
      }

      if (stockRow != null) {
        final display = OdooRpcHelper.displayIdFromEntryStockRow(stockRow);
        if (display != null) line.stockDisplayId = display;
      }

      String? token =
          _isUsableQrToken(existingToken) ? existingToken.trim() : null;
      if (token == null) {
        token = _qrTokenFromFlutterStock(flutterStock);
      }
      if (token == null && stockRow != null) {
        for (final key in const [
          'line_uid',
          'product_barcode',
          'barcode',
          'qr_data',
          'qr_code',
          'uid',
          'default_code',
        ]) {
          final v = stockRow[key]?.toString().trim();
          if (_isUsableQrToken(v)) {
            token = v;
            break;
          }
        }
      }
      if (token == null && !hasUsableToken) {
        token = await _lookupQrTokenFromStockDetail(
          entryStockId: line.entryStockId ?? flutterStock?.entryStockId,
          stockDisplayId: line.stockDisplayId ??
              flutterStock?.stockDisplayId ??
              flutterStock?.stockId,
        );
        if (token != null) {
          line.addQrData = token;
          if (kDebugMode) {
            debugPrint(
              'commit line ${i + 1}: resolved line_uid via get_stock',
            );
          }
        } else if (kDebugMode) {
          debugPrint(
            'commit line ${i + 1}: no line_uid for '
            'entry=${line.entryStockId ?? flutterStock?.entryStockId} '
            'stock=${line.stockDisplayId ?? flutterStock?.stockId}',
          );
        }
      }

      final qtyValue = qty == qty.roundToDouble() ? qty.toInt() : qty;
      final disc = InvoiceCalcHelper.parseNum(line.discount);
      final mrp = InvoiceCalcHelper.parseNum(line.mrp);
      final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
        InvoiceCalcHelper.parseNum(line.tax),
      );

      Future<bool> tryAddToInvoice(Map<String, dynamic> params) async {
        if (kDebugMode) {
          debugPrint('save add_to_invoice line ${i + 1}: $params');
        }
        try {
          final response = await webApi.addMedicineQty(
            userDetails: ApiRequestHelper.jsonRpcCall(params),
            sessionId: flutterSid,
            timeout: const Duration(seconds: 25),
          );
          if (response.statusCode != 200) {
            if (kDebugMode) {
              final snippet = response.body.length > 240
                  ? '${response.body.substring(0, 240)}…'
                  : response.body;
              debugPrint(
                'add_to_invoice HTTP ${response.statusCode} line ${i + 1}: '
                '$snippet',
              );
            }
            return false;
          }
          final body = json.decode(response.body);
          if (body is! Map<String, dynamic> ||
              !ApiResponseHelper.isSuccess(body)) {
            final message = ApiResponseHelper.errorMessage(
              body is Map<String, dynamic> ? body : const {},
              fallback: 'Failed to add product to bill',
            );
            if (kDebugMode) {
              debugPrint('add_to_invoice fail line ${i + 1}: $message');
            }
            return false;
          }

          line.serverCommitted = true;
          line.serverCommittedQty = qty;
          line.addedThisSession = true;
          final usedToken = params['qr_data']?.toString();
          if (_isUsableQrToken(usedToken)) {
            line.addQrData = usedToken!.trim();
          }
          _markLineStockCommitted(line);
          _invoiceCommittedOnServer = true;

          final result = body['result'];
          final meta = result is Map ? result : body;
          if (meta is Map) {
            final idRaw = meta['invoice_id'] ?? meta['id'];
            final id = idRaw is int
                ? idRaw
                : int.tryParse(idRaw?.toString() ?? '');
            if (id != null && id > 0) {
              line.serverInvoiceId = id;
              final oldMoveId = moveId;
              if (oldMoveId != null &&
                  id != oldMoveId &&
                  _draftCreatedThisSession) {
                try {
                  final loginVm = context.read<LoginViewmodel>();
                  await OdooRpcHelper.deleteCustomerInvoiceDraft(
                    odooSid,
                    oldMoveId,
                    login: loginVm.loginEmail,
                    password: loginVm.loginPassword,
                  );
                } catch (e) {
                  if (kDebugMode) {
                    debugPrint('cleanup abandoned draft #$oldMoveId: $e');
                  }
                }
                _draftCreatedThisSession = false;
              }
              moveId = id;
              _serverInvoiceId = id;
            }
            final lineIdRaw = meta['line_id'];
            final lineId = lineIdRaw is int
                ? lineIdRaw
                : int.tryParse(lineIdRaw?.toString() ?? '');
            if (lineId != null && lineId > 0) {
              line.odooLineId = lineId;
            }
            final name =
                (meta['invoice_name'] ?? meta['invoice_number'] ?? '')
                    .toString()
                    .trim();
            if (name.isNotEmpty) {
              final match =
                  RegExp(r'(\d{3,5}/\d{4}-\d{2}|[AR]\d+)').firstMatch(name);
              if (match != null) {
                _invoiceNumber = match.group(1)!;
              } else if (_invoiceNumber.trim().isEmpty) {
                _invoiceNumber = name;
              }
            }
          }
          if (AppConfig.odooRpcEnabled) {
            await _ensureOdooLineId(line, odooSid);
            if (line.odooLineId != null && line.odooLineId! > 0) {
              await OdooRpcHelper.updateCustomerInvoiceLine(
                odooSid,
                lineId: line.odooLineId!,
                quantity: qty,
                priceUnit: mrp > 0 ? mrp : null,
                discount: disc,
                batch: line.batch,
                hsn: line.hsn.trim().isEmpty ? null : line.hsn.trim(),
                rack: line.rack.trim().isEmpty ? null : line.rack.trim(),
                taxPercent: taxPct,
              );
            }
          }
          return true;
        } catch (e) {
          if (kDebugMode) {
            debugPrint('commit line ${i + 1} add_to_invoice failed: $e');
          }
          return false;
        }
      }

      Map<String, dynamic> baseAddParams({String? qr}) {
        final currentMoveId = moveId;
        final params = <String, dynamic>{
          if (currentMoveId != null && currentMoveId > 0)
            'invoice_id': currentMoveId,
          'invoice_number': _invoiceNumber.trim(),
          'quantity': qtyValue,
          'tax_percent': taxPct,
          'tax': taxPct,
          'gst': taxPct,
          'gst_percent': taxPct,
        };
        if (qr != null && qr.isNotEmpty) {
          params['qr_data'] = qr;
        }
        final entryId = line.entryStockId ?? flutterStock?.entryStockId;
        final displayId = line.stockDisplayId ??
            flutterStock?.stockDisplayId ??
            flutterStock?.stockId;
        if (entryId != null && entryId > 0) {
          params['entry_stock_id'] = entryId;
          params['stock_entry_id'] = entryId;
        }
        if (displayId != null && displayId > 0) {
          params['stock_id'] = displayId;
        }
        if (disc > 0) {
          params['discount'] = disc;
          params['dis2_percent'] = disc;
          params['discount_percent'] = disc;
        }
        if (mrp > 0) {
          params['mrp'] = mrp;
          params['price_unit'] = mrp;
        }
        return params;
      }

      // Path A: Flutter add_to_invoice with a real barcode/UID (line_uid).
      // Laravel rejects stock_id-only payloads with HTTP 500 "Item not found".
      if (token != null && await tryAddToInvoice(baseAddParams(qr: token))) {
        continue;
      }

      // Path B: Odoo RPC stock-row write.
      if (AppConfig.odooRpcEnabled && stockRow != null) {
        final stockMoveId = moveId;
        if (stockMoveId == null || stockMoveId <= 0) {
          _toast(
            'Line ${i + 1}: could not add ${line.product ?? 'product'} '
            '(scan QR so Save can create the bill).',
          );
          return false;
        }
        final ok = await OdooRpcHelper.addStockLineToCustomerInvoice(
          odooSid,
          invoiceId: stockMoveId,
          stockRow: stockRow,
          quantity: qty,
          priceUnit: mrp > 0 ? mrp : null,
          discount: disc > 0 ? disc : null,
          taxPercent: taxPct,
        );
        if (!ok) {
          _toast(
            'Line ${i + 1}: could not add ${line.product ?? 'product'} to bill.',
          );
          return false;
        }
        line.serverCommitted = true;
        line.serverCommittedQty = qty;
        line.addedThisSession = true;
        line.rpcAdjustedItemQty = true;
        line.serverInvoiceId = stockMoveId;
        _markLineStockCommitted(line);
        _invoiceCommittedOnServer = true;
        continue;
      }

      // Path C: website form append by entry_stock_id (Laravel, no barcode).
      final entryId = line.entryStockId ?? flutterStock?.entryStockId;
      var invoiceIdForForm = moveId ?? _serverInvoiceId;
      if (!AppConfig.odooRpcEnabled &&
          entryId != null &&
          entryId > 0) {
        // New local bills have only an invoice number — create the draft on
        // the website so we have an id for the edit-form line append.
        if (invoiceIdForForm == null || invoiceIdForForm <= 0) {
          final loginVm = context.read<LoginViewmodel>();
          final draft =
              await FlutterCustomerInvoiceWebApi.createEmptyInvoiceViaWebsite(
            email: loginVm.loginEmail ?? '',
            password: loginVm.loginPassword ?? '',
            preferredInvoiceNumber: _invoiceNumber.trim(),
            apiToken: AuthSessionStore.currentApiToken,
          );
          if (draft != null && draft.invoiceId > 0) {
            invoiceIdForForm = draft.invoiceId;
            moveId = draft.invoiceId;
            _serverInvoiceId = draft.invoiceId;
            _invoiceCommittedOnServer = true;
            _draftCreatedThisSession = true;
            final num = draft.invoiceNumber.trim();
            if (num.isNotEmpty) _invoiceNumber = num;
            if (kDebugMode) {
              debugPrint(
                'Path C: created website draft '
                '#$invoiceIdForForm ${draft.invoiceNumber}',
              );
            }
          }
        }
        if (invoiceIdForForm != null && invoiceIdForForm > 0) {
          final loginVm = context.read<LoginViewmodel>();
          final ok =
              await FlutterCustomerInvoiceWebApi.addStockLineViaWebsiteForm(
            invoiceId: invoiceIdForForm,
            entryStockId: entryId,
            quantity: qty,
            email: loginVm.loginEmail ?? '',
            password: loginVm.loginPassword ?? '',
            mrp: mrp > 0 ? mrp : null,
            taxPercent: taxPct,
            sessionId: flutterSid,
            apiToken: AuthSessionStore.currentApiToken,
          );
          if (ok) {
            line.serverCommitted = true;
            line.serverCommittedQty = qty;
            line.addedThisSession = true;
            line.rpcAdjustedItemQty = true;
            line.serverInvoiceId = invoiceIdForForm;
            _markLineStockCommitted(line);
            _invoiceCommittedOnServer = true;
            continue;
          }
        }
      }

      _toast(
        'Line ${i + 1}: could not add ${line.product ?? 'product'} to the bill. '
        'Try again, or scan the product QR / label.',
      );
      return false;
    }

    return true;
  }

  /// Resolve [odooLineId] for QR-added lines that never loaded edit metadata.
  ///
  /// `add_to_invoice` often links a different `stock_entry_id` than the QR
  /// scan row, so stock-entry lookup alone fails — fall back to product/batch
  /// / newest product line on the move.
  Future<void> _ensureOdooLineId(
    _BillLine line,
    String sid, {
    Set<int>? excludeLineIds,
  }) async {
    if (line.odooLineId != null && line.odooLineId! > 0) return;
    final moveId = line.serverInvoiceId ?? _serverInvoiceId;
    if (moveId == null || moveId <= 0) return;

    final id = await OdooRpcHelper.resolveCustomerInvoiceLineId(
      sessionId: sid,
      invoiceId: moveId,
      stockEntryId: line.entryStockId,
      stockDisplayId: line.stockDisplayId,
      productName: line.product,
      batch: line.batch,
      excludeLineIds: excludeLineIds,
    );
    if (id != null && id > 0) {
      line.odooLineId = id;
      if (kDebugMode) {
        debugPrint(
          'ensureOdooLineId product=${line.product} batch=${line.batch} '
          '→ $id entry=${line.entryStockId} display=${line.stockDisplayId}',
        );
      }
    }
  }

  /// Resolve every committed bill line to an Odoo `account.move.line` id.
  Future<void> _resolveAllOdooLineIds(String sid, int moveId) async {
    final claimed = <int>{};
    for (final line in _lines) {
      final existing = line.odooLineId;
      if (existing != null && existing > 0) claimed.add(existing);
    }
    for (final line in _lines) {
      if (!line.serverCommitted && !line.hasRequiredLineFields) continue;
      if (line.odooLineId != null && line.odooLineId! > 0) continue;
      line.serverInvoiceId ??= moveId;
      await _ensureOdooLineId(line, sid, excludeLineIds: claimed);
      final id = line.odooLineId;
      if (id != null && id > 0) claimed.add(id);
    }
  }

  /// Push one committed line's qty/price to the server.
  ///
  /// With Odoo RPC on, writing `quantity` on `account.move.line` restores /
  /// deducts sellable stock — do not double-adjust client-side.
  /// With RPC off, Laravel `add_to_invoice` (increase) / website line update
  /// (decrease/set) must run so stock matches the new qty.
  Future<bool> _syncOneCommittedLine(_BillLine line, String sid) async {
    if (!line.hasRequiredLineFields) return false;

    await _ensureOdooLineId(line, sid);

    final qty = InvoiceCalcHelper.parseNum(line.qty);
    final mrp = InvoiceCalcHelper.parseNum(line.mrp);
    final disc = InvoiceCalcHelper.parseNum(line.discount);
    final newQty = qty > 0 ? qty : 0.0;
    final prev = line.serverCommitted ? line.serverCommittedQty : newQty;
    final delta = newQty - prev;

    if (!AppConfig.odooRpcEnabled) {
      final identityChanged = _lineStockIdentityChanged(line);
      // Capture before Laravel restock+re-add rewrites committedEntryStockId.
      final oldEntryBefore = line.committedEntryStockId;
      final ok = await _syncOneCommittedLineLaravel(
        line,
        newQty: newQty,
        prevQty: prev,
        delta: delta,
        discount: disc,
        mrp: mrp,
      );
      if (!ok) return false;
      // Rebuild may clear serverCommitted when newQty is 0; still update
      // local committed qty + sellable stock display from the delta.
      line.serverCommittedQty = line.serverCommitted ? newQty : 0;
      if (identityChanged) {
        // Old row fully restocked; new row deducted at full newQty — recompute
        // Available Stock from the new warehouse baseline.
        if (oldEntryBefore != null &&
            oldEntryBefore > 0 &&
            prev > 0.0001) {
          _patchStockCacheEntryQty(oldEntryBefore, deltaWarehouse: prev);
        }
        final newEntry = line.entryStockId;
        if (newEntry != null && newEntry > 0 && newQty > 0.0001) {
          _patchStockCacheEntryQty(newEntry, deltaWarehouse: -newQty);
        }
        // Baseline must switch to the NEW batch entry (not the old total).
        _applyWarehouseBaseFromCache(line);
        _recomputeLineAvailableStock(line);
        final product = (line.product ?? '').trim();
        if (product.isNotEmpty) {
          unawaited(_refetchStockCacheForProduct(product).then((_) {
            if (!mounted) return;
            _applyWarehouseBaseFromCache(line);
            _recomputeLineAvailableStock(line);
            if (mounted) setState(() {});
          }));
        }
      } else {
        _bumpLineAvailableStock(line, restored: -delta);
      }
      if (kDebugMode &&
          (delta.abs() > 0.0001 || identityChanged)) {
        debugPrint(
          'line qty synced product=${line.product} '
          'prevCommitted=$prev → $newQty '
          '(stock via Laravel${identityChanged ? ', identity swap' : ''})',
        );
      }
      return true;
    }

    if (line.odooLineId == null || line.odooLineId! <= 0) {
      // Without a line id we cannot persist Dis% — fail loudly when Dis set.
      if (disc > 0.01) {
        if (kDebugMode) {
          debugPrint(
            'syncOneCommittedLine: no odooLineId for '
            '${line.product} Dis=$disc — cannot write',
          );
        }
        return false;
      }
    } else {
      final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
        InvoiceCalcHelper.parseNum(line.tax),
      );
      final ok = await OdooRpcHelper.updateCustomerInvoiceLine(
        sid,
        lineId: line.odooLineId!,
        quantity: qty > 0 ? qty : null,
        priceUnit: mrp > 0 ? mrp : null,
        discount: disc,
        batch: line.batch,
        hsn: line.hsn.trim().isEmpty ? null : line.hsn.trim(),
        rack: line.rack.trim().isEmpty ? null : line.rack.trim(),
        taxPercent: taxPct,
      );
      if (!ok) return false;
    }

    if (line.serverCommitted) {
      line.serverCommittedQty = newQty;
      if (kDebugMode && (prev - newQty).abs() > 0.0001) {
        debugPrint(
          'line qty synced product=${line.product} '
          'prevCommitted=$prev → $newQty (stock via Odoo line write)',
        );
      }
    }
    return true;
  }

  void _bumpLineAvailableStock(_BillLine line, {required double restored}) {
    if (restored.abs() < 0.0001) return;
    final entry = line.entryStockId ?? line.committedEntryStockId;
    if (entry != null && entry > 0) {
      // Keep picker / stock list rows for this batch entry accurate.
      _patchStockCacheEntryQty(entry, deltaWarehouse: restored);
      // Keep sibling bill lines on the same batch entry in sync.
      for (final other in _lines) {
        if (identical(other, line)) continue;
        final e = other.entryStockId ?? other.committedEntryStockId;
        if (e != entry) continue;
        if (other.warehouseStockBase != null) {
          other.warehouseStockBase =
              (other.warehouseStockBase! + restored).clamp(0, double.infinity);
          _recomputeLineAvailableStock(other);
        }
      }
      // Prefer absolute qty from this entry's cache row (batch-scoped).
      _applyWarehouseBaseFromCache(line);
      _recomputeLineAvailableStock(line);
      // Background: replace product cache with server qty for this batch.
      final product = (line.product ?? '').trim();
      if (product.isNotEmpty) {
        unawaited(_refetchStockCacheForProduct(product).then((_) {
          if (!mounted) return;
          _applyWarehouseBaseFromCache(line);
          _recomputeLineAvailableStock(line);
          for (final other in _lines) {
            final e = other.entryStockId ?? other.committedEntryStockId;
            if (e != entry) continue;
            _applyWarehouseBaseFromCache(other);
            _recomputeLineAvailableStock(other);
          }
          if (mounted) setState(() {});
        }));
      }
      return;
    }
    if (line.warehouseStockBase != null) {
      // Server changed warehouse; keep baseline aligned then recompute.
      line.warehouseStockBase =
          (line.warehouseStockBase! + restored).clamp(0, double.infinity);
      _recomputeLineAvailableStock(line);
      return;
    }
    final raw = (line.availableStock ?? '').trim();
    if (raw.isEmpty) return;
    final current = double.tryParse(raw);
    if (current == null) return;
    final next = (current + restored).clamp(0, double.infinity).toDouble();
    line.availableStock = next == next.roundToDouble()
        ? next.toInt().toString()
        : next.toStringAsFixed(2);
  }

  /// Drop cached stock rows for [product] so the next picker hits the server
  /// after qty / remove.
  void _invalidateStockCacheForProduct(String? product) {
    final p = (product ?? '').trim().toLowerCase();
    if (p.isEmpty) {
      _stockSearchCache.clear();
      return;
    }
    final keys = _stockSearchCache.keys
        .where((k) => k.isEmpty || k == p || k.contains(p) || p.contains(k))
        .toList(growable: false);
    for (final k in keys) {
      _stockSearchCache.remove(k);
    }
  }

  /// Clear then reload stock search for [product] so batch Available Stock
  /// matches the server after a qty change.
  Future<void> _refetchStockCacheForProduct(String product) async {
    final p = product.trim();
    if (p.isEmpty) return;
    _invalidateStockCacheForProduct(p);
    try {
      await _fetchStockSearch(p);
    } catch (_) {}
  }

  /// Patch every cached stock row for [entryId] by [deltaWarehouse]
  /// (+ when qty decreased / line removed, − when qty increased).
  void _patchStockCacheEntryQty(int entryId, {required double deltaWarehouse}) {
    if (entryId <= 0 || deltaWarehouse.abs() < 0.0001) return;
    bool matches(StockItemModel s) =>
        s.entryStockId == entryId ||
        s.stockId == entryId ||
        s.stockDisplayId == entryId;
    for (final key in _stockSearchCache.keys.toList(growable: false)) {
      final list = _stockSearchCache[key];
      if (list == null || list.isEmpty) continue;
      var touched = false;
      final next = <StockItemModel>[];
      for (final s in list) {
        if (matches(s)) {
          next.add(s.withStockDelta(deltaWarehouse));
          touched = true;
        } else {
          next.add(s);
        }
      }
      if (touched) _stockSearchCache[key] = next;
    }
  }

  /// Set [line.warehouseStockBase] from the cached row for this entry/batch.
  /// Stock-list qty is treated as remaining for that batch; baseline adds this
  /// bill's reserved qty so Available Stock = remaining after recompute.
  void _applyWarehouseBaseFromCache(_BillLine line) {
    final product = (line.product ?? '').trim().toLowerCase();
    if (product.isEmpty) return;
    final rows = _stockSearchCache[product];
    if (rows == null || rows.isEmpty) return;
    final remaining = _warehouseQtyForLine(line, rows);
    if (remaining == null || remaining < 0) return;
    final reserved = _reservedQtyForStockIdentity(line);
    line.warehouseStockBase = remaining + reserved;
  }

  void _markLineStockCommitted(_BillLine line) {
    final qr = (line.addQrData ?? '').trim();
    if (qr.isNotEmpty) line.committedQrData = qr;
    final alt = (line.addQrDataAlt ?? '').trim();
    if (alt.isNotEmpty) line.committedQrDataAlt = alt;
    if (line.entryStockId != null && line.entryStockId! > 0) {
      line.committedEntryStockId = line.entryStockId;
    }
  }

  /// True when UI stock row differs from what the server last deducted.
  bool _lineStockIdentityChanged(_BillLine line) {
    final committedQr = (line.committedQrData ?? '').trim().toLowerCase();
    final currentQr =
        (line.addQrData ?? line.addQrDataAlt ?? '').trim().toLowerCase();
    if (committedQr.isNotEmpty &&
        currentQr.isNotEmpty &&
        committedQr != currentQr) {
      return true;
    }
    final ce = line.committedEntryStockId;
    final e = line.entryStockId;
    if (ce != null && ce > 0 && e != null && e > 0 && ce != e) {
      return true;
    }
    return false;
  }

  Future<bool> _addToInvoiceLaravel({
    required String flutterSid,
    required _BillLine line,
    required double quantity,
    int? moveId,
  }) async {
    final qr = (line.addQrData ?? line.addQrDataAlt ?? '').trim();
    if (qr.isEmpty || quantity <= 0.0001) return false;
    final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
      InvoiceCalcHelper.parseNum(line.tax),
    );
    final qtyValue =
        quantity == quantity.roundToDouble() ? quantity.toInt() : quantity;
    final params = <String, dynamic>{
      'invoice_number': _invoiceNumber.trim(),
      'qr_data': qr,
      'quantity': qtyValue,
      if (moveId != null && moveId > 0) 'invoice_id': moveId,
      'tax_percent': taxPct,
      'tax': taxPct,
      'gst': taxPct,
      'gst_percent': taxPct,
    };
    if (kDebugMode) {
      debugPrint('syncOneCommittedLineLaravel add_to_invoice: $params');
    }
    final response = await WebApiImpl().addMedicineQty(
      userDetails: {
        'jsonrpc': '2.0',
        'method': 'call',
        'params': params,
        'id': 1,
        ...params,
      },
      sessionId: flutterSid,
    );
    final body = response.body;
    if (kDebugMode) {
      debugPrint(
        'syncOneCommittedLineLaravel add response: '
        '${body.length > 240 ? '${body.substring(0, 240)}…' : body}',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return false;
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final status = '${decoded['status'] ?? ''}'.toLowerCase();
        if (status == 'error' || status == 'fail' || status == 'failed') {
          return false;
        }
        final lineIdRaw = decoded['line_id'] ?? decoded['id'];
        final lineId = lineIdRaw is int
            ? lineIdRaw
            : int.tryParse('$lineIdRaw');
        if (lineId != null && lineId > 0) line.odooLineId = lineId;
        final invRaw = decoded['invoice_id'];
        final invId = invRaw is int ? invRaw : int.tryParse('$invRaw');
        if (invId != null && invId > 0) {
          line.serverInvoiceId = invId;
          _serverInvoiceId = invId;
        }
        final barcode = '${decoded['product_barcode'] ?? ''}'.trim();
        if (_isUsableQrToken(barcode)) {
          line.addQrData = barcode;
        }
      }
    } catch (_) {
      return false;
    }
    _markLineStockCommitted(line);
    return true;
  }

  /// Restock the previously committed stock row (qty → 0 on website form).
  Future<bool> _restockCommittedLaravelLine({
    required _BillLine line,
    required String flutterSid,
    required int moveId,
  }) async {
    final prevQty = line.serverCommittedQty;
    if (prevQty <= 0.0001) return true;
    if (!mounted) return false;

    final login = context.read<LoginViewmodel>();
    var email = (login.loginEmail ?? '').trim();
    var pass = login.loginPassword ?? '';
    if (email.isEmpty || pass.isEmpty) {
      final saved = await AuthSessionStore.load();
      email = (saved?.email ?? '').trim();
      pass = saved?.password ?? '';
    }
    if (email.isEmpty || pass.isEmpty) return false;

    // Resolve against the FROZEN committed identity (not the new UI stock).
    final savedQr = line.addQrData;
    final savedAlt = line.addQrDataAlt;
    final savedEntry = line.entryStockId;
    final savedLineId = line.odooLineId;
    line.addQrData = line.committedQrData ?? savedQr;
    line.addQrDataAlt = line.committedQrDataAlt ?? savedAlt;
    line.entryStockId = line.committedEntryStockId ?? savedEntry;

    final lineId = line.odooLineId ??
        await _resolveLineIdFromCustomerInvoice(
          sessionId: flutterSid,
          invoiceId: moveId,
          line: line,
        );
    final entryId = line.committedEntryStockId ?? line.entryStockId;

    // Restore UI identity for the new stock after restock attempt.
    line.addQrData = savedQr;
    line.addQrDataAlt = savedAlt;
    line.entryStockId = savedEntry;
    line.odooLineId = savedLineId;

    if (lineId == null || lineId <= 0) {
      if (kDebugMode) {
        debugPrint(
          'restockCommitted: no line id for ${line.product} '
          'committedQr=${line.committedQrData} entry=$entryId',
        );
      }
      return false;
    }

    final wrote = await FlutterCustomerInvoiceWebApi.updateInvoiceLineQuantity(
      invoiceId: moveId,
      lineId: lineId,
      quantity: 0,
      email: email,
      password: pass,
      entryStockId: entryId,
      sessionId: flutterSid,
      apiToken: AuthSessionStore.currentApiToken,
    );
    if (kDebugMode) {
      debugPrint(
        'restockCommitted: ${line.product} lineId=$lineId '
        'entry=$entryId prevQty=$prevQty ok=$wrote',
      );
    }
    if (wrote) {
      line.serverCommittedQty = 0;
      line.odooLineId = null;
    }
    return wrote;
  }

  /// Laravel-only qty sync: increase via `add_to_invoice`, decrease/set via
  /// website invoice update (same stock rules as the pharmacy site).
  /// Medicine/stock field edits → restock old row, then add_to_invoice new QR.
  Future<bool> _syncOneCommittedLineLaravel(
    _BillLine line, {
    required double newQty,
    required double prevQty,
    required double delta,
    required double discount,
    required double mrp,
  }) async {
    final login = context.read<LoginViewmodel>();
    final flutterSid = login.sessionId ?? '';
    if (flutterSid.isEmpty) return false;

    final moveId =
        line.serverInvoiceId ?? _serverInvoiceId ?? widget.editInvoice?.id;
    final identityChanged = _lineStockIdentityChanged(line);

    // Stock row changed (batch / product / QR pick): restock old, re-add new
    // — same path as scanning a different QR onto the bill.
    if (identityChanged) {
      if (moveId == null || moveId <= 0) return false;
      final oldEntry = line.committedEntryStockId;
      final newEntry = line.entryStockId;
      if (kDebugMode) {
        debugPrint(
          'syncOneCommittedLineLaravel: identity change ${line.product} '
          'committedQr=${line.committedQrData} → ${(line.addQrData ?? '').trim()} '
          'committedEntry=$oldEntry → $newEntry '
          'prev=$prevQty new=$newQty',
        );
      }
      if (prevQty > 0.0001) {
        final restored = await _restockCommittedLaravelLine(
          line: line,
          flutterSid: flutterSid,
          moveId: moveId,
        );
        if (!restored) return false;
      }
      if (oldEntry != null &&
          oldEntry > 0 &&
          (newEntry == null || newEntry != oldEntry)) {
        _forceZeroEntryStockIds.add(oldEntry);
      }
      if (newQty <= 0.0001) {
        _markLineStockCommitted(line);
        return true;
      }
      final added = await _addToInvoiceLaravel(
        flutterSid: flutterSid,
        line: line,
        quantity: newQty,
        moveId: moveId,
      );
      if (added) {
        FlutterCustomerInvoiceWebApi.invalidateInvoiceEditFormCache(
          invoiceId: moveId,
        );
      }
      return added;
    }

    // Qty unchanged — Dis%/price ride on header overlays.
    if (delta.abs() < 0.0001) return true;

    // Increase: always use the committed QR so we bump the same line (never
    // a fuzzy-rematched sibling that creates a duplicate row).
    if (delta > 0.0001) {
      final qr = (line.committedQrData ??
              line.addQrData ??
              line.addQrDataAlt ??
              '')
          .trim();
      if (qr.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'syncOneCommittedLineLaravel: no qr_data to increase '
            '${line.product}',
          );
        }
        return false;
      }
      line.addQrData = qr;
      if ((line.committedQrDataAlt ?? '').trim().isNotEmpty) {
        line.addQrDataAlt = line.committedQrDataAlt;
      }
      if (line.committedEntryStockId != null &&
          line.committedEntryStockId! > 0) {
        line.entryStockId = line.committedEntryStockId;
      }
      final ok = await _addToInvoiceLaravel(
        flutterSid: flutterSid,
        line: line,
        quantity: delta,
        moveId: moveId,
      );
      return ok;
    }

    // Decrease: website header form PUT with lineOverlays[entry → qty].
    if (moveId == null || moveId <= 0) {
      if (kDebugMode) {
        debugPrint(
          'syncOneCommittedLineLaravel: no invoice id to reduce '
          '${line.product}',
        );
      }
      return false;
    }

    // Prefer committed entry for overlay (matches the row still on the bill).
    if (line.committedEntryStockId != null &&
        line.committedEntryStockId! > 0) {
      line.entryStockId = line.committedEntryStockId;
    }
    if (line.entryStockId == null || line.entryStockId! <= 0) {
      await _resolveLineIdFromCustomerInvoice(
        sessionId: flutterSid,
        invoiceId: moveId,
        line: line,
      );
    }
    final entryId = line.committedEntryStockId ?? line.entryStockId;
    if (entryId == null || entryId <= 0) {
      if (kDebugMode) {
        debugPrint(
          'syncOneCommittedLineLaravel: no entry_stock_id to reduce '
          '${line.product} — cannot overlay qty',
        );
      }
      return false;
    }

    if (newQty <= 0.0001) {
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';
      if (email.isEmpty || pass.isEmpty) {
        final saved = await AuthSessionStore.load();
        email = (saved?.email ?? '').trim();
        pass = saved?.password ?? '';
      }
      if (email.isEmpty || pass.isEmpty) return false;
      final lineId = line.odooLineId ??
          await _resolveLineIdFromCustomerInvoice(
            sessionId: flutterSid,
            invoiceId: moveId,
            line: line,
          );
      if (lineId == null || lineId <= 0) return false;
      final wrote = await FlutterCustomerInvoiceWebApi.updateInvoiceLineQuantity(
        invoiceId: moveId,
        lineId: lineId,
        quantity: 0,
        email: email,
        password: pass,
        entryStockId: entryId,
        sessionId: flutterSid,
        apiToken: AuthSessionStore.currentApiToken,
      );
      if (kDebugMode) {
        debugPrint(
          'syncOneCommittedLineLaravel: zero ${line.product} '
          'lineId=$lineId entry=$entryId ok=$wrote',
        );
      }
      return wrote;
    }

    if (kDebugMode) {
      debugPrint(
        'syncOneCommittedLineLaravel: defer decrease ${line.product} '
        'prev=$prevQty → $newQty entry=$entryId '
        'qr=${(line.committedQrData ?? line.addQrData ?? '').trim()} '
        '→ header overlay',
      );
    }
    return true;
  }

  /// Discard the Laravel draft (restores all committed stock) and re-add every
  /// server-committed line at its current UI qty via `add_to_invoice`.
  Future<bool> _rebuildLaravelInvoiceAtCurrentQtys({
    required String flutterSid,
    required String email,
    required String password,
    required int moveId,
  }) async {
    final committed = _lines.where((l) => l.serverCommitted).toList();
    if (committed.isEmpty) return true;

    for (final l in committed) {
      final q = InvoiceCalcHelper.parseNum(l.qty);
      if (q <= 0.0001) continue;
      final qr = (l.addQrData ?? l.addQrDataAlt ?? '').trim();
      if (qr.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'rebuildLaravelInvoice: cannot re-add ${l.product} without qr_data',
          );
        }
        return false;
      }
    }

    final discarded = await FlutterCustomerInvoiceWebApi.discardInvoice(
      invoiceId: moveId,
      email: email,
      password: password,
      sessionId: flutterSid,
      apiToken: AuthSessionStore.currentApiToken,
    );
    if (!discarded) {
      if (kDebugMode) {
        debugPrint(
          'rebuildLaravelInvoice: discard #$moveId failed',
        );
      }
      return false;
    }

    _serverInvoiceId = null;
    _invoiceCommittedOnServer = false;
    for (final l in committed) {
      l.odooLineId = null;
      l.serverInvoiceId = null;
      l.serverCommitted = false;
      l.serverCommittedQty = 0;
    }

    int? newInvoiceId;
    final invoiceNumber = _invoiceNumber.trim();

    for (final l in committed) {
      final q = InvoiceCalcHelper.parseNum(l.qty);
      if (q <= 0.0001) continue;
      final qr = (l.addQrData ?? l.addQrDataAlt ?? '').trim();
      final taxPct = InvoiceCalcHelper.normalizeCustomerTaxPercent(
        InvoiceCalcHelper.parseNum(l.tax),
      );
      final qtyValue = q == q.roundToDouble() ? q.toInt() : q;
      final params = <String, dynamic>{
        'invoice_number': invoiceNumber,
        'qr_data': qr,
        'quantity': qtyValue,
        if (newInvoiceId != null && newInvoiceId > 0) 'invoice_id': newInvoiceId,
        'tax_percent': taxPct,
        'tax': taxPct,
        'gst': taxPct,
        'gst_percent': taxPct,
      };
      if (kDebugMode) {
        debugPrint('rebuildLaravelInvoice add_to_invoice: $params');
      }
      final response = await WebApiImpl().addMedicineQty(
        userDetails: {
          'jsonrpc': '2.0',
          'method': 'call',
          'params': params,
          'id': 1,
          ...params,
        },
        sessionId: flutterSid,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (kDebugMode) {
          debugPrint(
            'rebuildLaravelInvoice add failed HTTP ${response.statusCode}',
          );
        }
        return false;
      }
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is! Map) return false;
        final status = '${decoded['status'] ?? ''}'.toLowerCase();
        if (status == 'error' || status == 'fail' || status == 'failed') {
          return false;
        }
        final invId = decoded['invoice_id'] ?? decoded['id'];
        final parsedInv = invId is int ? invId : int.tryParse('$invId');
        if (parsedInv != null && parsedInv > 0) {
          newInvoiceId = parsedInv;
          _serverInvoiceId = parsedInv;
          _invoiceCommittedOnServer = true;
        }
        final newLineId = decoded['line_id'];
        final parsedLine =
            newLineId is int ? newLineId : int.tryParse('$newLineId');
        if (parsedLine != null && parsedLine > 0) {
          l.odooLineId = parsedLine;
        }
        l.serverInvoiceId = newInvoiceId;
        l.serverCommitted = true;
        l.serverCommittedQty = q;
        l.addedThisSession = true;
        _markLineStockCommitted(l);
      } catch (e) {
        if (kDebugMode) debugPrint('rebuildLaravelInvoice parse: $e');
        return false;
      }
    }

    if (kDebugMode) {
      debugPrint(
        'rebuildLaravelInvoice: done old=#$moveId new=#$newInvoiceId '
        'lines=${committed.where((l) => l.serverCommitted).length}',
      );
    }
    return newInvoiceId != null ||
        committed.every((l) => InvoiceCalcHelper.parseNum(l.qty) <= 0.0001);
  }

  Future<double?> _fetchQrAvailableStock({
    required String sessionId,
    required String qrData,
  }) async {
    final token = qrData.trim();
    if (token.isEmpty) return null;
    try {
      final candidates = <String>[
        token,
        if (!token.toUpperCase().startsWith('SUPPLIER:')) 'SUPPLIER:$token',
      ];
      for (final qr in candidates) {
        final response = await WebApiImpl().qrFetch(
          sessionId: sessionId,
          userDetails: {
            'jsonrpc': '2.0',
            'method': 'call',
            'params': {'qr_data': qr},
            'id': 1,
            'qr_data': qr,
          },
        );
        if (response.statusCode < 200 || response.statusCode >= 300) continue;
        final decoded = jsonDecode(response.body);
        if (decoded is! Map) continue;
        final data = decoded['data'] ??
            (decoded['result'] is Map ? decoded['result']['data'] : null);
        if (data is! Map) continue;
        for (final key in const [
          'available_stock',
          'stock_qty',
          'entry_stock_qty',
          'batch_stock_qty',
          'total_stock_qty',
          'product_stock_qty',
        ]) {
          final v = data[key];
          if (v == null) continue;
          final n = v is num ? v.toDouble() : double.tryParse('$v');
          if (n != null) return n;
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('_fetchQrAvailableStock: $e');
    }
    return null;
  }

  // Laravel line-id / entry_stock_id lookup from get_customer_invoice.
  Future<int?> _resolveLineIdFromCustomerInvoice({
    required int invoiceId,
    required String sessionId,
    required _BillLine line,
  }) async {
    try {
      final response = await WebApiImpl().fetchInvoiceList(
        endpointPath: EndPoint.customerInvoice.path,
        sessionId: sessionId,
        userDetails: {
          'invoice_id': invoiceId,
          'id': invoiceId,
        },
        logResponseBody: false,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return null;
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return null;
      final data = decoded['data'];
      if (data is! Map) return null;
      final lines = data['lines'];
      if (lines is! List) return null;
      final product = (line.product ?? '').trim().toLowerCase();
      final batch = (line.batch ?? '').trim().toLowerCase();
      final uid =
          (line.addQrData ?? line.addQrDataAlt ?? '').trim().toLowerCase();
      final knownEntry = line.entryStockId;
      final knownLineId = line.odooLineId;
      int? fallback;
      String? fallbackUid;
      int? fallbackEntry;

      void applyMeta(Map raw, String lineUidRaw, {bool forceUid = false}) {
        if (lineUidRaw.isNotEmpty &&
            (forceUid || (line.addQrData ?? '').trim().isEmpty)) {
          line.addQrData = lineUidRaw;
        }
        final entryRaw = raw['entry_stock_id'] ??
            raw['stock_entry_id'] ??
            raw['entry_id'];
        final entryId = entryRaw is int
            ? entryRaw
            : int.tryParse('$entryRaw');
        // Never replace a known-good entry with another sibling row.
        if (entryId != null &&
            entryId > 0 &&
            (line.entryStockId == null || line.entryStockId! <= 0)) {
          line.entryStockId = entryId;
        }
        line.odooLineId = raw['id'] is int
            ? raw['id'] as int
            : int.tryParse('${raw['id'] ?? raw['line_id']}') ??
                line.odooLineId;
      }

      for (final raw in lines) {
        if (raw is! Map) continue;
        final id = raw['id'] ?? raw['line_id'];
        final parsed = id is int ? id : int.tryParse('$id');
        if (parsed == null || parsed <= 0) continue;
        final lineUidRaw =
            '${raw['line_uid'] ?? raw['uid'] ?? raw['product_barcode'] ?? ''}'
                .trim();
        final lineUid = lineUidRaw.toLowerCase();
        final entryRaw = raw['entry_stock_id'] ??
            raw['stock_entry_id'] ??
            raw['entry_id'];
        final entryId = entryRaw is int
            ? entryRaw
            : int.tryParse('$entryRaw');
        fallback ??= parsed;
        fallbackEntry ??= entryId;
        if (fallbackUid == null && lineUidRaw.isNotEmpty) {
          fallbackUid = lineUidRaw;
        }
        // Prefer exact line id / entry / uid — never fuzzy product first.
        if (knownLineId != null &&
            knownLineId > 0 &&
            parsed == knownLineId) {
          applyMeta(Map<String, dynamic>.from(raw), lineUidRaw, forceUid: true);
          return parsed;
        }
        if (knownEntry != null &&
            knownEntry > 0 &&
            entryId == knownEntry) {
          applyMeta(Map<String, dynamic>.from(raw), lineUidRaw, forceUid: true);
          return parsed;
        }
        if (uid.isNotEmpty && lineUid == uid) {
          applyMeta(Map<String, dynamic>.from(raw), lineUidRaw, forceUid: true);
          return parsed;
        }
      }
      // Product/batch fallback only when we still lack entry identity.
      if (knownEntry == null || knownEntry <= 0) {
        for (final raw in lines) {
          if (raw is! Map) continue;
          final id = raw['id'] ?? raw['line_id'];
          final parsed = id is int ? id : int.tryParse('$id');
          if (parsed == null || parsed <= 0) continue;
          final lineUidRaw =
              '${raw['line_uid'] ?? raw['uid'] ?? raw['product_barcode'] ?? ''}'
                  .trim();
          final name = '${raw['product_name'] ?? raw['name'] ?? ''}'
              .trim()
              .toLowerCase();
          final b = '${raw['batch'] ?? raw['batch_no'] ?? ''}'
              .trim()
              .toLowerCase();
          if (product.isNotEmpty && name == product) {
            if (batch.isEmpty || b.isEmpty || b == batch) {
              applyMeta(
                Map<String, dynamic>.from(raw),
                lineUidRaw,
                forceUid: true,
              );
              return parsed;
            }
          }
        }
      }
      if ((line.addQrData ?? '').trim().isEmpty &&
          fallbackUid != null &&
          fallbackUid.isNotEmpty) {
        line.addQrData = fallbackUid;
      }
      if (fallbackEntry != null &&
          fallbackEntry > 0 &&
          (line.entryStockId == null || line.entryStockId! <= 0)) {
        line.entryStockId = fallbackEntry;
      }
      return knownLineId ?? fallback;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('_resolveLineIdFromCustomerInvoice: $e');
      }
      return null;
    }
  }

  /// Push edits on lines that already exist on the server (edit bill / QR).
  Future<bool> _syncCommittedLines(LoginViewmodel login) async {
    final flutterSid = login.sessionId ?? '';
    if (flutterSid.isEmpty) return false;

    // Fast exit: nothing changed on already-committed lines.
    final needsQtySync = _deferredServerRemovals.isNotEmpty ||
        _lines.any((l) {
          if (!l.serverCommitted || !l.hasRequiredLineFields) return false;
          final qty = InvoiceCalcHelper.parseNum(l.qty);
          return (qty - l.serverCommittedQty).abs() > 0.0001 ||
              _lineStockIdentityChanged(l);
        });
    if (!needsQtySync) return true;

    final sid = AppConfig.odooRpcEnabled ? await _odooSessionId() : '';
    final session = sid.isNotEmpty ? sid : flutterSid;

    final moveId = _serverInvoiceId ?? widget.editInvoice?.id;
    // Odoo line-id resolve is useless when RPC is off (Laravel uses
    // get_customer_invoice / website form only when qty actually decreases).
    if (AppConfig.odooRpcEnabled && moveId != null && moveId > 0) {
      await _resolveAllOdooLineIds(session, moveId);
    }

    // Zero lines removed locally since last Save.
    // If another UI line still uses the same entry_stock_id, do NOT zero by
    // entry (that wipes the sibling too); header overlays write the remaining
    // absolute qty and collapse duplicate form rows.
    for (final line in List<_BillLine>.from(_deferredServerRemovals)) {
      final entryId = line.committedEntryStockId ?? line.entryStockId;
      final remainingForEntry = entryId == null || entryId <= 0
          ? 0.0
          : _lines.fold<double>(0, (sum, l) {
              if (!l.serverCommitted) return sum;
              final e = l.committedEntryStockId ?? l.entryStockId;
              if (e != entryId) return sum;
              return sum + InvoiceCalcHelper.parseNum(l.qty);
            });
      if (remainingForEntry > 0.0001) {
        if (kDebugMode) {
          debugPrint(
            'syncCommitted: skip zero ${line.product} entry=$entryId '
            '— sibling remains qty=$remainingForEntry (header overlay)',
          );
        }
        continue;
      }
      if (entryId != null && entryId > 0) {
        _forceZeroEntryStockIds.add(entryId);
      }
      line.qty = '0';
      final ok = await _syncOneCommittedLine(line, session);
      if (!ok) {
        _toast(
          'Could not remove ${line.product ?? 'line'} on the server.',
        );
        return false;
      }
    }
    _deferredServerRemovals.clear();

    final committed = _lines
        .where(
          (l) => l.serverCommitted && l.hasRequiredLineFields,
        )
        .toList(growable: false);
    if (committed.isEmpty) return true;

    for (final line in committed) {
      final qty = InvoiceCalcHelper.parseNum(line.qty);
      // Skip unchanged lines — Dis%/MRP ride on header overlays.
      // Stock identity edits always sync (restock old → add new QR).
      if ((qty - line.serverCommittedQty).abs() < 0.0001 &&
          !_lineStockIdentityChanged(line)) {
        continue;
      }
      final ok = await _syncOneCommittedLine(line, session);
      if (!ok) {
        _toast(
          'Could not update ${line.product ?? 'line'} on the server.',
        );
        return false;
      }
    }
    return true;
  }

  Future<bool> _syncHeaderToOdoo(LoginViewmodel login) async {
    var moveId = _serverInvoiceId ?? widget.editInvoice?.id;
    if (moveId == null &&
        _invoiceNumber.trim().isNotEmpty &&
        AppConfig.odooRpcEnabled) {
      try {
        final email = (login.loginEmail ?? '').trim();
        final pass = login.loginPassword ?? '';
        var sid = login.sessionId ?? '';
        if (email.isNotEmpty && pass.isNotEmpty) {
          final webSid = await OdooRpcHelper.cachedWebSessionId(
            db: LoginViewmodel.dbName,
            login: email,
            password: pass,
          );
          if (webSid != null && webSid.isNotEmpty) sid = webSid;
        }
        moveId = await OdooRpcHelper.findCustomerInvoiceId(
          sid,
          _invoiceNumber,
        );
        if (moveId != null) _serverInvoiceId = moveId;
      } catch (e) {
        if (kDebugMode) debugPrint('resolve invoice id for header: $e');
      }
    }
    if (moveId == null) return false;

    try {
      var email = (login.loginEmail ?? '').trim();
      var pass = login.loginPassword ?? '';
      if (email.isEmpty || pass.isEmpty) {
        final saved = await AuthSessionStore.load();
        email = (saved?.email ?? '').trim();
        pass = saved?.password ?? '';
      }
      var sid = login.sessionId ?? '';
      if (AppConfig.odooRpcEnabled &&
          email.isNotEmpty &&
          pass.isNotEmpty) {
        final webSid = await OdooRpcHelper.cachedWebSessionId(
          db: LoginViewmodel.dbName,
          login: email,
          password: pass,
        );
        if (webSid != null && webSid.isNotEmpty) sid = webSid;
      }

      final customerName = (_customer?.name ?? '').trim();
      final billed = (_billedBy ?? '').trim().isEmpty
          ? _kDefaultBilledBy
          : (_billedBy ?? '').trim();
      final clearCustomer = customerName.isEmpty ||
          InvoiceSummaryModel.isPlaceholderCustomerName(customerName);

      // Laravel path: website PUT (Odoo write no-ops when RPC is off).
      if (!AppConfig.odooRpcEnabled) {
        if (email.isEmpty || pass.isEmpty) return false;
        final responsibleName = (_responsible?.name ?? '').trim();
        final doctorName = (_doctor?.name ?? '').trim();
        final rate = double.tryParse(_discountRateCtrl.text.trim());
        final expenseRaw = _expenseCtrl.text.trim();
        final expenseAmt = expenseRaw.isEmpty
            ? null
            : () {
                final n = InvoiceCalcHelper.parseNum(expenseRaw);
                return n == 0 && expenseRaw != '0' && expenseRaw != '0.0'
                    ? null
                    : n;
              }();
        // Overlay edited line fields onto the same form PUT so Dis%/tax/MRP/qty
        // survive (header save previously rewrote lines from stale HTML).
        // Collapse by entry_stock_id — duplicate UI/server rows sharing one
        // stock entry must become a single absolute qty (extras → 0 on form).
        // Never overlay onto a force-zero'd (restocked) entry — that would
        // revive the old batch after an identity swap.
        // Free-text (From stock off) rows have no entry_stock_id — overlay by
        // medicine name so the header PUT cannot drop them.
        final byEntry = <int, Map<String, dynamic>>{};
        final freeTextOverlays = <Map<String, dynamic>>[];
        for (final line in _lines) {
          if (!line.serverCommitted) continue;
          // After identity restock+re-add, entry_stock_id is the new row.
          final entryId = line.entryStockId ?? line.committedEntryStockId;
          final qty = InvoiceCalcHelper.parseNum(line.qty);
          if (qty <= 0) continue;
          if (entryId == null || entryId <= 0) {
            final medicine = (line.product ?? '').trim();
            if (medicine.isEmpty) continue;
            freeTextOverlays.add({
              'medicine': medicine,
              'qty': qty,
              'discount': InvoiceCalcHelper.parseNum(line.discount),
              'tax': InvoiceCalcHelper.normalizeCustomerTaxPercent(
                InvoiceCalcHelper.parseNum(line.tax),
              ),
              'mrp': InvoiceCalcHelper.parseNum(line.mrp),
              if ((line.batch ?? '').trim().isNotEmpty)
                'batch': line.batch!.trim(),
              if (line.hsn.trim().isNotEmpty) 'hsn': line.hsn.trim(),
              if (line.rack.trim().isNotEmpty) 'rack': line.rack.trim(),
              if ((line.potency ?? '').trim().isNotEmpty)
                'potency': line.potency!.trim(),
              if ((line.company ?? '').trim().isNotEmpty)
                'company': line.company!.trim(),
              if ((line.pack ?? '').trim().isNotEmpty) 'pack': line.pack!.trim(),
              if ((line.group ?? '').trim().isNotEmpty)
                'group': line.group!.trim(),
            });
            continue;
          }
          if (_forceZeroEntryStockIds.contains(entryId)) continue;
          final existing = byEntry[entryId];
          if (existing == null) {
            byEntry[entryId] = {
              'entry_stock_id': entryId,
              'qty': qty,
              'discount': InvoiceCalcHelper.parseNum(line.discount),
              'tax': InvoiceCalcHelper.normalizeCustomerTaxPercent(
                InvoiceCalcHelper.parseNum(line.tax),
              ),
              'mrp': InvoiceCalcHelper.parseNum(line.mrp),
              if ((line.batch ?? '').trim().isNotEmpty)
                'batch': line.batch!.trim(),
              if (line.hsn.trim().isNotEmpty) 'hsn': line.hsn.trim(),
              if (line.rack.trim().isNotEmpty) 'rack': line.rack.trim(),
            };
          } else {
            final prev = existing['qty'];
            final prevN = prev is num ? prev.toDouble() : 0.0;
            existing['qty'] = prevN + qty;
          }
        }
        // Fully removed stock rows: explicit qty 0 so header PUT cannot
        // revive a line that was zeroed earlier in this Save.
        for (final entryId in _forceZeroEntryStockIds) {
          if (entryId <= 0) continue;
          byEntry.putIfAbsent(entryId, () => {
                'entry_stock_id': entryId,
                'qty': 0,
              });
        }
        _forceZeroEntryStockIds.clear();
        final overlays = <Map<String, dynamic>>[
          ...byEntry.values,
          ...freeTextOverlays,
        ];
        final ok = await FlutterCustomerInvoiceWebApi.updateInvoiceHeader(
          invoiceId: moveId,
          email: email,
          password: pass,
          customerName: clearCustomer ? null : customerName,
          customerId: clearCustomer ? null : _customer?.id,
          clearCustomer: clearCustomer,
          billedBy: billed,
          responsiblePerson:
              responsibleName.isEmpty ? null : responsibleName,
          responsiblePersonId: _responsible?.id,
          address: _addressCtrl.text.trim(),
          phone: _phoneCtrl.text.trim(),
          paymentMode: _paymentMode,
          doctor: doctorName.isEmpty ? null : doctorName,
          doctorId: _doctor?.id,
          gstType: _gstType,
          discountCategoryId: _discountCategory?.id,
          discountCategoryName: _discountCategory?.name,
          clearDiscountCategory: _discountCategory == null,
          discountType: _discountType,
          discountRate: rate,
          expense: _expenseTextCtrl.text.trim(),
          expenseAmt: expenseAmt,
          remarks: _remarksCtrl.text.trim(),
          verifiedBy: _verifiedByCtrl.text.trim(),
          lineOverlays: overlays.isEmpty ? null : overlays,
          sessionId: sid,
          apiToken: AuthSessionStore.currentApiToken,
        );
        if (kDebugMode) {
          debugPrint(
            'syncHeader Laravel #$moveId ok=$ok '
            'customer=${clearCustomer ? '(walk-in)' : customerName} '
            'billedBy=$billed responsible=$responsibleName '
            'doctor=$doctorName gst=$_gstType '
            'discCat=${_discountCategory?.name ?? '(none)'} '
            'lineOverlays=${overlays.length}',
          );
        }
        return ok;
      }

      final rate = double.tryParse(_discountRateCtrl.text.trim());
      final ok = await OdooRpcHelper.updateCustomerInvoiceHeader(
        sessionId: sid,
        invoiceId: moveId,
        customerName: clearCustomer ? '' : customerName,
        pharmacyCustomerId: clearCustomer ? null : _customer?.id,
        clearCustomer: clearCustomer,
        address: _addressCtrl.text.trim(),
        phone: _phoneCtrl.text.trim(),
        doctor: (_doctor?.name ?? '').trim(),
        doctorId: _doctor?.id,
        responsiblePersonId: _responsible?.id,
        responsiblePersonName: (_responsible?.name ?? '').trim(),
        paymentMode: _paymentMode,
        gstType: _gstType,
        discountCategoryId: _discountCategory?.id,
        clearDiscountCategory: _discountCategory == null,
        discountType: _discountType,
        discountRate: rate,
        expense: _expenseTextCtrl.text.trim(),
        expenseAmt: () {
          final raw = _expenseCtrl.text.trim();
          if (raw.isEmpty) return null;
          final n = InvoiceCalcHelper.parseNum(raw);
          return n == 0 && raw != '0' && raw != '0.0' ? null : n;
        }(),
        remarks: _remarksCtrl.text.trim(),
        verifiedBy: _verifiedByCtrl.text.trim(),
      );
      // Keep local customer id in sync with pharmacy.customer created/resolved.
      // Skip when we already have a pharmacy.customer id (avoids slow re-reads).
      if (ok &&
          customerName.isNotEmpty &&
          mounted &&
          (_customer?.id == null || _customer!.id! <= 0)) {
        final resolved = await OdooRpcHelper.findOrCreatePharmacyCustomer(
          sessionId: sid,
          name: customerName,
          existingId: _customer?.id,
          address: _addressCtrl.text.trim(),
          phone: _phoneCtrl.text.trim(),
        );
        if (resolved != null && mounted) {
          setState(() {
            _customer = (_customer ?? _NamedOption(name: customerName))
                .copyWith(id: resolved);
            _customers = _dedupeNamedOptionsByName([
              ..._customers,
              _customer!,
            ]);
          });
        }
      }
      return ok;
    } catch (e) {
      if (kDebugMode) debugPrint('sync header failed: $e');
      return false;
    }
  }

  /// Save bill — does not create a second empty draft if products were
  /// already added to this invoice via QR / add_to_invoice.
  Future<void> _saveBill() async {
    if (_saving) return;

    // Never create/save an invoice without at least one product line.
    // This check must happen before _ensureServerInvoice(), otherwise an empty
    // Odoo draft gets created even when the user has entered no bill data.
    if (_lines.isEmpty) {
      _toast('Please add at least one product before saving the bill.');
      return;
    }

    final responsibleName = (_responsible?.name ?? '').trim();
    if (_isCreditPayment && responsibleName.isEmpty) {
      _toast('Responsible Person is required for Credit bills');
      return;
    }

    for (var i = 0; i < _lines.length; i++) {
      if (!_lines[i].hasRequiredLineFields) {
        _toast(
          'Line ${i + 1}: Product, Potency, Company, Group, Qty and Mrp are required',
        );
        return;
      }
    }

    // Block double-taps before any await (credit check / server calls).
    setState(() => _saving = true);
    FocusScope.of(context).unfocus();

    final creditOk = await _warnIfCreditLimitExceeded();
    if (!creditOk || !mounted) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    SystemChannels.textInput.invokeMethod('TextInput.hide');

    try {
      final login = context.read<LoginViewmodel>();
      final sessionId = login.sessionId ?? '';
      if (sessionId.isEmpty) {
        _toast('Session expired. Please log in again.');
        return;
      }

      final customerName = (_customer?.name ?? '').trim();
      final doctorName = (_doctor?.name ?? '').trim();
      // Don't block Save on local name prefs.
      if (customerName.isNotEmpty) {
        unawaited(BillNameStore.rememberCustomer(customerName));
      }
      if (doctorName.isNotEmpty) {
        unawaited(BillNameStore.rememberDoctor(doctorName));
      }
      if (responsibleName.isNotEmpty) {
        unawaited(BillNameStore.rememberResponsible(responsibleName));
      }

      // Local preview number is not a real bill until create / first add.
      final ensured = await _ensureServerInvoice(login);
      if (!ensured) {
        _toast(
          'Could not create the bill on the server. Please try again.',
        );
        return;
      }

      final hasServerId =
          (_serverInvoiceId ?? widget.editInvoice?.id ?? 0) > 0;

      // Odoo path: sync header before lines when the bill already exists.
      // Laravel path: skip — website header sync is expensive (login + edit
      // HTML); one write after lines is enough.
      if (hasServerId && AppConfig.odooRpcEnabled) {
        final headerBeforeLines = await _syncHeaderToOdoo(login);
        if (!headerBeforeLines) {
          _toast(
            'Could not save customer details to the bill. Please try again.',
          );
          return;
        }
      }

      // Fast Save (Laravel): warm website cookies while lines commit so the
      // header PUT does not pay login latency after add_to_invoice.
      final warmCookies = !AppConfig.odooRpcEnabled
          ? () async {
              var email = (login.loginEmail ?? '').trim();
              var pass = login.loginPassword ?? '';
              if (email.isEmpty || pass.isEmpty) {
                final saved = await AuthSessionStore.load();
                email = (saved?.email ?? '').trim();
                pass = saved?.password ?? '';
              }
              if (email.isEmpty || pass.isEmpty) return;
              await FlutterCustomerInvoiceWebApi.warmWebsiteSession(
                email: email,
                password: pass,
                apiToken: AuthSessionStore.currentApiToken,
              );
            }()
          : null;

      // Manually / QR-scanned products go through add_to_invoice on Save.
      final linesOk = await _commitPendingLines(login);
      if (!linesOk) return;

      // Warm cookies while qty sync runs. Do NOT prefetch edit HTML here —
      // overlapping with restock/re-add caches a pre-mutation form that the
      // header PUT then re-submits (old batch / entry / qty comes back).
      final warmOnly = !AppConfig.odooRpcEnabled ? warmCookies : null;

      final syncedLines = await _syncCommittedLines(login);
      if (!syncedLines) return;

      // Cookies may already be warm from parallel start; don't block Save
      // on a second form prefetch — header sync fetches what it needs.
      if (warmOnly != null) {
        unawaited(() async {
          try {
            await warmOnly;
          } catch (e) {
            if (kDebugMode) debugPrint('warm website session: $e');
          }
        }());
      }
      final moveIdForHeader =
          _serverInvoiceId ?? widget.editInvoice?.id;
      if (!AppConfig.odooRpcEnabled &&
          moveIdForHeader != null &&
          moveIdForHeader > 0) {
        FlutterCustomerInvoiceWebApi.invalidateInvoiceEditFormCache(
          invoiceId: moveIdForHeader,
        );
      }

      // Always write header after lines so customer/billed_by stick on the
      // move id returned by add_to_invoice.
      final synced = await _syncHeaderToOdoo(login);
      if (!synced) {
        _toast(
          'Bill was created but customer details could not be saved. '
              'Open the bill and try again.',
        );
      }

      // Odoo-only: push Dis% via website parent onchange. Laravel add_to_invoice
      // already carries tax/discount params — skip this multi-RPC block.
      if (AppConfig.odooRpcEnabled) {
        final moveId = _serverInvoiceId ?? widget.editInvoice?.id;
        if (moveId != null && moveId > 0) {
          final sid = await _odooSessionId();
          if (sid.isNotEmpty) {
            await _resolveAllOdooLineIds(sid, moveId);
            final appLines = <Map<String, dynamic>>[];
            for (final line in _lines) {
              if (!line.hasRequiredLineFields) continue;
              var lineId = line.odooLineId;
              if (lineId == null || lineId <= 0) {
                await _ensureOdooLineId(line, sid);
                lineId = line.odooLineId;
              }
              final mrp = InvoiceCalcHelper.parseNum(line.mrp);
              final disc = InvoiceCalcHelper.parseNum(line.discount);
              if (lineId == null || lineId <= 0 || mrp <= 0) continue;
              appLines.add(
                OdooRpcHelper.pharmacyLineDiscountSpec(
                  lineId: lineId,
                  mrp: mrp,
                  discount: disc,
                  quantity: InvoiceCalcHelper.parseNum(line.qty),
                  taxPercent: InvoiceCalcHelper.normalizeCustomerTaxPercent(
                    InvoiceCalcHelper.parseNum(line.tax),
                  ),
                ),
              );
            }
            await OdooRpcHelper.syncPharmacyWebsiteTotals(
              sid,
              invoiceId: moveId,
              total: _totals.total,
              balance: _totals.balance,
              untaxed:
                  _totals.untaxed > 0 ? _totals.untaxed : _totals.subtotal,
              taxAmount: _totals.taxAmount,
              discountTotal: _totals.discountTotal,
              appLines: appLines,
            );
          }
        }
      }

      if (!mounted) return;
      final shown = _invoiceNumber.trim().isEmpty
          ? 'draft'
          : _invoiceNumber.trim();
      // Next stock picker / stock list must refetch batch qty after Save.
      _stockSearchCache.clear();
      _publishSavedInvoiceLocally();
      _billKept = true;
      for (final line in _lines) {
        line.addedThisSession = false;
      }
      // SnackBar on the app messenger survives the route pop.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Bill $shown saved')),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (kDebugMode) debugPrint('save_bill err: $e');
      _toast('Network error while saving bill');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Push local Dis% + expense totals into list caches so the Customer Invoice
  /// / Payment Book screens show the bill amount immediately (without waiting
  /// for a full payment-history refetch).
  void _publishSavedInvoiceLocally() {
    final id = _serverInvoiceId ?? widget.editInvoice?.id;
    if (id == null || id <= 0) return;
    final total = _totals.total;
    final dateRaw = _invoiceDateDisplay.trim();
    final parsedDate = CalendarDate.parse(dateRaw);
    final responsible = (_responsible?.name ?? '').trim();
    final billed = (_billedBy ?? '').trim();
    final verified = _verifiedByCtrl.text.trim();
    final remarks = _remarksCtrl.text.trim();
    final discCat = (_discountCategory?.name ?? '').trim();
    // Keep product lines in the local catalog so detail/list reopen shows
    // them immediately (server free-text lines used to leave amount-only).
    final lines = <InvoiceLineModel>[
      for (final line in _lines)
        if (line.hasRequiredLineFields)
          InvoiceLineModel(
            id: line.odooLineId,
            productName: line.product,
            potency: line.potency,
            company: line.company,
            batch: line.batch,
            packing: line.pack,
            group: line.group,
            qty: InvoiceCalcHelper.parseNum(line.qty),
            mrp: InvoiceCalcHelper.parseNum(line.mrp),
            discount: InvoiceCalcHelper.parseNum(line.discount),
            unitPrice: InvoiceCalcHelper.parseNum(line.unitP),
            tax: InvoiceCalcHelper.parseNum(line.tax),
            hsn: line.hsn.trim().isEmpty ? null : line.hsn.trim(),
            rack: line.rack.trim().isEmpty ? null : line.rack.trim(),
            mfd: line.manuf,
            expiry: line.expiry,
            stockEntryId: line.entryStockId ?? line.committedEntryStockId,
            lineUid: line.addQrData,
          ),
    ];
    final summary = InvoiceSummaryModel(
      id: id,
      invoiceNumber: _invoiceNumber.trim().isEmpty
          ? null
          : _invoiceNumber.trim(),
      customer: (_customer?.name ?? '').trim().isEmpty
          ? null
          : _customer!.name.trim(),
      pharmacyCustomerId: _customer?.id,
      address: _addressCtrl.text.trim().isEmpty
          ? null
          : _addressCtrl.text.trim(),
      phone: _phoneCtrl.text.trim().isEmpty ? null : _phoneCtrl.text.trim(),
      responsiblePerson: responsible.isEmpty ? null : responsible,
      doctor: (_doctor?.name ?? '').trim().isEmpty
          ? null
          : _doctor!.name.trim(),
      invoiceDate: parsedDate != null
          ? CalendarDate.ymd(parsedDate)
          : CalendarDate.ymd(),
      billedBy: billed.isEmpty ? _kDefaultBilledBy : billed,
      status: 'draft',
      moveState: 'draft',
      paymentState: 'not_paid',
      paymentMode: _paymentMode,
      gstType: _gstType,
      discountCategory: discCat.isEmpty ? null : discCat,
      discountType: _discountType,
      discountRate: InvoiceCalcHelper.parseNum(_discountRateCtrl.text),
      verifiedBy: verified.isEmpty ? null : verified,
      expense: _expenseTextCtrl.text.trim().isEmpty
          ? null
          : _expenseTextCtrl.text.trim(),
      expenseAmt: InvoiceCalcHelper.parseNum(_expenseCtrl.text),
      remarks: remarks.isEmpty ? null : remarks,
      taxAmount: _totals.taxAmount,
      subtotal: _totals.subtotal,
      discountTotal: _totals.discountTotal,
      total: total,
      balance: _totals.balance,
      lines: lines,
    );
    CustomerInvoiceViewModel.upsertInvoice(summary);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Returns false (and shows a warning) if the currently expanded line
  /// is missing required fields. [forLineIndex] overrides the editing index.
  bool _warnIfEditingLineIncomplete({int? forLineIndex}) {
    final index = forLineIndex ?? _editingLineIndex;
    if (index == null || index < 0 || index >= _lines.length) return true;
    final line = _lines[index];
    final missing = line.missingRequiredFields;
    if (missing.isEmpty) {
      if (_lineRequiredErrors.isNotEmpty) {
        setState(() => _lineRequiredErrors = {});
      }
      return true;
    }

    setState(() => _lineRequiredErrors = missing.toSet());

    if (missing.length == 1) {
      _toast('Line ${index + 1}: ${missing.first} is required');
    } else {
      _toast(
        'Line ${index + 1}: fill ${missing.join(', ')} before continuing',
      );
    }
    return false;
  }

  void _addLine() {
    if (!_warnIfEditingLineIncomplete()) return;
    setState(() {
      _lines = [..._lines, _BillLine()];
      _editingLineIndex = _lines.length - 1;
      _lineRequiredErrors = {};
    });
    _recalculate();
  }

  void _refreshLocalAvailableWhileEditing(_BillLine line) {
    if (!line.fromStock) return;
    // Prefer warehouse baseline so Available Stock rises/falls with Qty.
    if (line.warehouseStockBase != null) {
      _recomputeLineAvailableStock(line);
      return;
    }
    final base = _editingAvailBase;
    if (base == null) return;
    final newQty = InvoiceCalcHelper.parseNum(line.qty);
    final remaining = (base - newQty).clamp(0, double.infinity).toDouble();
    line.availableStock = remaining == remaining.roundToDouble()
        ? remaining.toInt().toString()
        : remaining.toStringAsFixed(2);
  }

  void _editLine(int index) {
    if (index == _editingLineIndex) return;
    if (!_warnIfEditingLineIncomplete()) return;
    setState(() {
      _editingLineIndex = index;
      if (index >= 0 && index < _lines.length) {
        final line = _lines[index];
        final startQty = InvoiceCalcHelper.parseNum(line.qty);
        _editingLineStartQty = startQty;
        if (line.warehouseStockBase != null) {
          _editingAvailBase = line.warehouseStockBase;
          _recomputeLineAvailableStock(line);
        } else {
          final avail =
              double.tryParse((line.availableStock ?? '').trim()) ?? 0;
          _editingAvailBase = avail + startQty;
        }
        // Always resolve batch Available Stock when opening the line editor
        // (hydrate may still be in flight or have missed this batch).
        if (line.fromStock &&
            ((line.batch ?? '').trim().isNotEmpty ||
                (line.entryStockId ?? line.committedEntryStockId) != null)) {
          unawaited(_ensureAvailableStockForExistingLine(line).then((_) {
            if (!mounted || _editingLineIndex != index) return;
            setState(() {
              _editingAvailBase =
                  line.warehouseStockBase ?? _editingAvailBase;
              _recomputeLineAvailableStock(line);
            });
          }));
        }
      } else {
        _editingLineStartQty = null;
        _editingAvailBase = null;
      }
      _lineRequiredErrors = {};
    });
  }

  Future<void> _doneEditingLine(int index) async {
    if (!_warnIfEditingLineIncomplete(forLineIndex: index)) return;
    if (index < 0 || index >= _lines.length) return;
    final line = _lines[index];

    // Apply Customer Group Discount once more after all Add-a-line fields are set.
    await _maybeApplyLineDiscount(line);

    // Local-until-Save: qty/price stay on the phone; Save pushes deltas.
    _refreshLocalAvailableWhileEditing(line);
    _recalcLinePrices(line);
    _recalculate();

    if (!mounted) return;
    setState(() {
      _editingLineIndex = null;
      _editingLineStartQty = null;
      _editingAvailBase = null;
      _lineRequiredErrors = {};
    });
  }

  void _adjustEditingIndexAfterRemove(int removedIndex) {
    final editing = _editingLineIndex;
    if (editing == null) return;
    if (editing == removedIndex) {
      _editingLineIndex = null;
    } else if (editing > removedIndex) {
      _editingLineIndex = editing - 1;
    }
  }

  Future<void> _removeLine(int index) async {
    if (_removingLine) return;
    if (index < 0 || index >= _lines.length) return;

    final line = _lines[index];
    // Local-until-Save: never touch server stock here. If the line was already
    // committed, remember it so Save can zero it; Discard abandons the list.
    if (line.serverCommitted && line.serverCommittedQty > 0) {
      _deferredServerRemovals.add(line);
    }

    setState(() {
      final next = [..._lines]..removeAt(index);
      _lines = next;
      _adjustEditingIndexAfterRemove(index);
      if (_lines.every((l) => !l.serverCommitted)) {
        _invoiceCommittedOnServer = false;
      }
    });
    _recalculate();
  }

  Future<bool> _restoreLineStock(_BillLine line) async {
    final login = context.read<LoginViewmodel>();
    final sessionId = login.sessionId ?? '';
    if (sessionId.isEmpty) {
      _toast('Session expired. Please log in again.');
      return false;
    }
    // Resolve AML id before remove — QR display stock id often ≠ line
    // stock_entry_id, so matching by entry alone used to miss.
    final odooSid = await _odooSessionId();
    if (odooSid.isNotEmpty) {
      await _ensureOdooLineId(line, odooSid);
    }

    return InvoiceStockRestoreHelper.restoreAfterLineDelete(
      flutterSessionId: sessionId,
      invoiceNumber: _invoiceNumber,
      invoiceId: line.serverInvoiceId ?? _serverInvoiceId,
      invoiceLineId: line.odooLineId,
      quantity: line.serverCommittedQty,
      productName: line.product,
      batch: line.batch,
      potency: line.potency,
      stockEntryId: line.entryStockId,
      stockDisplayId: line.stockDisplayId,
      restoreItemQty: line.rpcAdjustedItemQty,
      sellableStockDeducted: line.fromStock,
      login: login.loginEmail,
      password: login.loginPassword,
      db: LoginViewmodel.dbName,
    );
  }

  bool get _hasLocalBillContent =>
      _lines.isNotEmpty ||
      _deferredServerRemovals.isNotEmpty ||
      _customer != null ||
      _addressCtrl.text.trim().isNotEmpty ||
      _phoneCtrl.text.trim().isNotEmpty ||
      _remarksCtrl.text.trim().isNotEmpty;

  bool get _shouldWarnBeforeLeave {
    if (_billKept) return false;
    // Editing an existing draft: warn only when local edits would be abandoned.
    if (widget.editInvoice != null) {
      return _hasLocalEditsVsServer;
    }
    return _hasLocalBillContent || _draftCreatedThisSession;
  }

  /// True when edit-mode UI differs from what was loaded / last saved.
  bool get _hasLocalEditsVsServer {
    if (_deferredServerRemovals.isNotEmpty) return true;
    for (final l in _lines) {
      if (!l.serverCommitted && l.hasRequiredLineFields) return true;
      if (l.serverCommitted) {
        final q = InvoiceCalcHelper.parseNum(l.qty);
        if ((q - l.serverCommittedQty).abs() > 0.0001) return true;
        if (_lineStockIdentityChanged(l)) return true;
      }
    }
    return false;
  }

  Future<bool> _confirmLeaveWithoutSave() async {
    final editingExisting = widget.editInvoice != null;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: sectionBg,
        title: Text(
          editingExisting ? 'Leave without saving changes?' : 'Leave without saving?',
          style: const TextStyle(color: sectionText, fontWeight: FontWeight.w700),
        ),
        content: Text(
          editingExisting
              ? 'Your unsaved changes on this phone will be lost. The bill on the server will stay as it is.'
              : 'This bill has not been saved yet. If you leave now, your entries will be lost and you can use this bill number again later.',
          style: const TextStyle(color: sectionText, height: 1.35),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Stay', style: TextStyle(color: sectionTextMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Leave',
              style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
    return result == true;
  }

  /// Close without Save — phone-only. Never deletes/cancels a server bill.
  Future<void> _discardAndClose() async {
    if (_removingLine || _saving) return;

    if (_shouldWarnBeforeLeave) {
      final ok = await _confirmLeaveWithoutSave();
      if (!ok || !mounted) return;
    }

    try {
      Provider.of<CustomerMedViewmodel>(context, listen: false)
          .clearLastAddedInvoice();
    } catch (_) {}

    // New bill: free the preview number for the next draft.
    if (widget.editInvoice == null) {
      try {
        final med = Provider.of<CustomerMedViewmodel>(context, listen: false);
        final freed = _invoiceNumber.trim();
        if (freed.isNotEmpty) {
          med.rememberDiscardedInvoiceNumber(freed);
        }
      } catch (_) {}
      _serverInvoiceId = null;
      _invoiceCommittedOnServer = false;
      _draftCreatedThisSession = false;
    }

    _deferredServerRemovals.clear();

    if (!mounted) return;
    Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (_billKept) {
          if (mounted) Navigator.of(context).pop(true);
          return;
        }
        if (_removingLine || _saving) return;
        await _discardAndClose();
      },
      child: Scaffold(
        backgroundColor: sectionBg,
        appBar: AppBar(
          iconTheme: const IconThemeData(color: sectionText),
          backgroundColor: sectionBg,
          elevation: 0,
          title: Text(
            _invoiceNumber,
            style: const TextStyle(
              color: sectionText,
              fontWeight: FontWeight.w600,
              fontSize: 18,
            ),
          ),
          actions: [
            if (!_isPaidEdit)
              IconButton(
                tooltip: 'Scan QR into this bill',
                onPressed: _saving || _removingLine ? null : _openScanner,
                icon: const Icon(Icons.qr_code_scanner, color: sectionAccent),
              ),
          ],
        ),
        body: ResponsiveBody(
          child: ListView(
            padding: SystemSafe.listPadding(context, extraBottom: 110),
            children: [
              Row(
                children: [
                  _StatusChip(
                    label: 'Draft',
                    selected: (widget.editInvoice?.sectionKey ?? 'draft') == 'draft',
                  ),
                  const SizedBox(width: 8),
                  _StatusChip(
                    label: 'Open',
                    selected: widget.editInvoice?.sectionKey == 'open',
                  ),
                  const SizedBox(width: 8),
                  _StatusChip(
                    label: 'Paid',
                    selected: _isPaidEdit,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              const Center(
                child: Text(
                  'CASH/CREDIT TAX INVOICE',
                  style: TextStyle(
                    color: Color(0xFFE53935),
                    fontWeight: FontWeight.w800,
                    fontSize: 17,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _invoiceNumber,
                      style: const TextStyle(
                        color: Color(0xFFE53935),
                        fontWeight: FontWeight.w800,
                        fontSize: 18,
                      ),
                    ),
                  ),
                  Text(
                    _invoiceDateDisplay,
                    style: const TextStyle(color: sectionTextMuted, fontSize: 15),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _Card(
                child: Column(
                  children: [
                    _PickerField(
                      label: 'Customer',
                      value: _customer?.name,
                      hint: 'Select or create customer',
                      onTap: () async {
                        // Open immediately — website search runs as you type
                        // (awaiting a full masters scrape here made the sheet lag).
                        if (_customers.isEmpty) {
                          unawaited(_loadPharmacyCustomers(silent: true));
                        }
                        final picked = await _pickOrCreateName(
                          title: 'Customer (Pharmacy)',
                          options: _customers,
                          selected: _customer,
                          matchContains: true,
                          remoteSearch: (query) async {
                            final login = context.read<LoginViewmodel>();
                            var email = (login.loginEmail ?? '').trim();
                            var pass = login.loginPassword ?? '';
                            if (email.isEmpty || pass.isEmpty) {
                              final saved = await AuthSessionStore.load();
                              email = (saved?.email ?? '').trim();
                              pass = saved?.password ?? '';
                            }
                            if (email.isEmpty || pass.isEmpty) {
                              return const [];
                            }
                            // Website filters with /masters/customers?q=…
                            // (not /masters/options/customers — that 404s).
                            final rows = await FlutterCustomerInvoiceWebApi
                                .fetchCustomerMasterDirectory(
                              email: email,
                              password: pass,
                              apiToken: AuthSessionStore.currentApiToken,
                              search: query,
                              maxPages: 1,
                            );
                            return [
                              for (final r in rows)
                                if (r.name.trim().isNotEmpty)
                                  _NamedOption(
                                    name: r.name.trim(),
                                    id: r.customerId,
                                    creditLimitAmount: (r.creditLimit != null &&
                                            r.creditLimit! > 0)
                                        ? r.creditLimit
                                        : null,
                                    defaultPaymentMode:
                                        (r.creditLimit != null &&
                                                r.creditLimit! > 0)
                                            ? 'Credit'
                                            : null,
                                  ),
                            ];
                          },
                          onCreate: (name) async {
                            final trimmed = name.trim();
                            if (trimmed.isEmpty) return;
                            await BillNameStore.rememberCustomer(trimmed);
                            // Keep the new name in the local list immediately.
                            if (mounted) {
                              final opt = _NamedOption(name: trimmed);
                              setState(() {
                                _customers = _dedupeNamedOptionsByName([
                                  ..._customers,
                                  opt,
                                ]);
                              });
                            }
                            // Resolve pharmacy.customer id in the background.
                            try {
                              final sid = await _odooSessionId();
                              if (sid.isEmpty) return;
                              final id =
                                  await OdooRpcHelper.findOrCreatePharmacyCustomer(
                                sessionId: sid,
                                name: trimmed,
                                address: _addressCtrl.text.trim(),
                                phone: _phoneCtrl.text.trim(),
                              );
                              if (id == null || !mounted) return;
                              final withId =
                                  _NamedOption(name: trimmed, id: id);
                              setState(() {
                                if (_customer != null &&
                                    _customer!.name.toLowerCase() ==
                                        trimmed.toLowerCase()) {
                                  _customer = _customer!.copyWith(id: id);
                                }
                                _customers = _dedupeNamedOptionsByName([
                                  ..._customers,
                                  withId,
                                ]);
                              });
                            } catch (e) {
                              if (kDebugMode) {
                                debugPrint('create pharmacy.customer: $e');
                              }
                            }
                          },
                        );
                        if (picked == null || !mounted) return;
                        if (picked.name.isEmpty) {
                          setState(() {
                            _customer = null;
                            _addressCtrl.clear();
                            _phoneCtrl.clear();
                            _paymentMode = 'Cash';
                            _creditLimitExceeded = false;
                            _creditLimitWarningBanner = null;
                          });
                          return;
                        }
                        // Prefer newly created option that now has an id.
                        var resolved = picked;
                        if (picked.id == null) {
                          final match = _customers.cast<_NamedOption?>().firstWhere(
                                (c) =>
                            c != null &&
                                c.name.toLowerCase() ==
                                    picked.name.toLowerCase() &&
                                c.id != null,
                            orElse: () => null,
                          );
                          if (match != null) resolved = match;
                        }
                        // Show the name on the Customer field right away.
                        await _applyCustomerSelection(resolved);
                      },
                    ),
                    _TextField(
                      label: 'Phone No',
                      controller: _phoneCtrl,
                      focusNode: _phoneFocus,
                      keyboardType: TextInputType.phone,
                      textInputAction: TextInputAction.next,
                      onSubmitted: (_) =>
                          FocusScope.of(context).requestFocus(_addressFocus),
                    ),
                    _TextField(
                      label: 'Address',
                      controller: _addressCtrl,
                      focusNode: _addressFocus,
                      maxLines: 2,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => FocusScope.of(context).unfocus(),
                    ),
                    _StaticDropdown(
                      label: 'Payment Mode',
                      value: _paymentMode,
                      items: _paymentModes,
                      onChanged: (v) {
                        setState(() => _paymentMode = v);
                        _dismissKeyboardAfterFrame();
                      },
                    ),
                    _PickerField(
                      label: _isCreditPayment
                          ? 'Responsible Person *'
                          : 'Responsible Person',
                      value: _responsible?.name,
                      // Only Credit bills show a hint (required). Cash/UPI/etc. stay blank.
                      hint: _isCreditPayment ? 'Required for Credit' : null,
                      onTap: () async {
                        final picked = await _pickOrCreateName(
                          title: 'Responsible Person',
                          options: _responsiblePeople,
                          selected: _responsible,
                          onCreate: BillNameStore.rememberResponsible,
                        );
                        if (picked == null || !mounted) return;
                        setState(() {
                          _responsible =
                          picked.name.isEmpty ? null : picked;
                          if (picked.name.isNotEmpty &&
                              !_responsiblePeople.any((r) =>
                              r.name.toLowerCase() ==
                                  picked.name.toLowerCase())) {
                            _responsiblePeople = [
                              ..._responsiblePeople,
                              picked,
                            ]..sort((a, b) => a.name
                                .toLowerCase()
                                .compareTo(b.name.toLowerCase()));
                          }
                        });
                      },
                    ),
                    _PickerField(
                      label: 'Doctor',
                      value: _doctor?.name,
                      hint: 'Select or create doctor',
                      onTap: () async {
                        if (_doctors.isEmpty) {
                          unawaited(_loadDoctors());
                        }
                        final picked = await _pickOrCreateName(
                          title: 'Doctor',
                          options: _doctors,
                          selected: _doctor,
                          matchContains: true,
                          remoteSearch: (query) async {
                            final login = context.read<LoginViewmodel>();
                            var email = (login.loginEmail ?? '').trim();
                            var pass = login.loginPassword ?? '';
                            if (email.isEmpty || pass.isEmpty) {
                              final saved = await AuthSessionStore.load();
                              email = (saved?.email ?? '').trim();
                              pass = saved?.password ?? '';
                            }
                            if (email.isEmpty || pass.isEmpty) {
                              return const [];
                            }
                            final rows =
                                await FlutterCustomerInvoiceWebApi.fetchDoctors(
                              email: email,
                              password: pass,
                              apiToken: AuthSessionStore.currentApiToken,
                              search: query,
                              invoiceId:
                                  _serverInvoiceId ?? widget.editInvoice?.id,
                            );
                            return [
                              for (final r in rows)
                                if (r.name.trim().isNotEmpty)
                                  _NamedOption(name: r.name.trim(), id: r.id),
                            ];
                          },
                          onCreate: BillNameStore.rememberDoctor,
                        );
                        if (picked == null || !mounted) return;
                        setState(() {
                          _doctor = picked.name.isEmpty ? null : picked;
                          if (picked.name.isNotEmpty &&
                              !_doctors.any((d) =>
                                  (picked.id != null &&
                                      d.id == picked.id) ||
                                  d.name.toLowerCase() ==
                                      picked.name.toLowerCase())) {
                            _doctors = [..._doctors, picked]
                              ..sort((a, b) => a.name
                                  .toLowerCase()
                                  .compareTo(b.name.toLowerCase()));
                          }
                        });
                      },
                    ),
                    _StaticDropdown(
                      label: 'GST type',
                      value: _gstType,
                      items: _gstTypes,
                      onChanged: (v) {
                        setState(() => _gstType = v);
                        _recalculate();
                        _dismissKeyboardAfterFrame();
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (_customer != null &&
                  (_customer!.creditLimitAmount ?? 0) > 0)
                _buildCreditLimitCard(),
              _Card(
                title: 'Invoice Lines',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_lines.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: Text(
                          'No lines yet. Add a line or scan a product.',
                          style:
                          TextStyle(color: sectionTextMuted, fontSize: 14),
                        ),
                      ),
                    ..._lines.asMap().entries.map((e) {
                      final i = e.key;
                      final line = e.value;
                      return _LineCard(
                        index: i,
                        line: line,
                        expanded: _editingLineIndex == i,
                        errorFields: _editingLineIndex == i
                            ? _lineRequiredErrors
                            : const <String>{},
                        products: List<String>.from(_products),
                        potencies: List<String>.from(_potencies),
                        companies: List<String>.from(_companies),
                        batches: List<String>.from(_batches),
                        packs: List<String>.from(_packs),
                        groups: List<String>.from(_groups),
                        hsns: List<String>.from(_hsns),
                        racks: List<String>.from(_racks),
                        productPool: _products,
                        potencyPool: _potencies,
                        companyPool: _companies,
                        batchPool: _batches,
                        packPool: _packs,
                        groupPool: _groups,
                        hsnPool: _hsns,
                        rackPool: _racks,
                        onPick: _pickLineValue,
                        onPickProduct: () => _pickProductForLine(line),
                        onPickPotency: () => _pickPotencyForLine(line),
                        onPickCompany: () => line.fromStock
                            ? _pickRelatedForLine(
                          line,
                          title: 'Company',
                          readField: (s) => s.company,
                          assignField: (v) => line.company = v,
                          pool: _companies,
                          poolKeys: _companyKeys,
                          fallbackOptions: const [],
                        )
                            : _pickMasterNameForLine(
                          line,
                          title: 'Company',
                          readValue: () => line.company,
                          assign: (v) => line.company = v,
                          pool: _companies,
                          poolKeys: _companyKeys,
                        ),
                        onPickPack: () => line.fromStock
                            ? _pickRelatedForLine(
                          line,
                          title: 'Pack',
                          readField: (s) => s.packing,
                          assignField: (v) => line.pack = v,
                          pool: _packs,
                          poolKeys: _packKeys,
                          fallbackOptions: const [],
                        )
                            : _pickMasterNameForLine(
                          line,
                          title: 'Pack',
                          readValue: () => line.pack,
                          assign: (v) => line.pack = v,
                          pool: _packs,
                          poolKeys: _packKeys,
                        ),
                        onPickGroup: () => _pickRelatedForLine(
                          line,
                          title: 'Group',
                          readField: (s) => s.group,
                          assignField: (v) => line.group = v,
                          pool: _groups,
                          poolKeys: _groupKeys,
                          fallbackOptions: line.fromStock
                              ? const []
                              : List<String>.from(_groups),
                        ),
                        onPickBatch: () => _pickRelatedForLine(
                          line,
                          title: 'BATCH',
                          readField: (s) => s.batch,
                          assignField: (v) => line.batch = v,
                          pool: _batches,
                          poolKeys: _batchKeys,
                          fallbackOptions: line.fromStock
                              ? const []
                              : List<String>.from(_batches),
                        ),
                        onPickHsn: () => _pickRelatedForLine(
                          line,
                          title: 'HSN',
                          readField: (s) => s.hsn,
                          assignField: (v) => line.hsn = v ?? '',
                          pool: _hsns,
                          poolKeys: _hsnKeys,
                          fallbackOptions: line.fromStock
                              ? const []
                              : List<String>.from(_hsns),
                        ),
                        onPickRack: () => _pickRelatedForLine(
                          line,
                          title: 'Rack',
                          readField: (s) => s.rack,
                          assignField: (v) => line.rack = v ?? '',
                          pool: _racks,
                          poolKeys: _rackKeys,
                          fallbackOptions: line.fromStock
                              ? const []
                              : List<String>.from(_racks),
                        ),
                        onFromStockChanged: (v) => _setLineFromStock(line, v),
                        onChanged: () {
                          // Clear red highlights for fields the user just filled.
                          final missing = line.missingRequiredFields.toSet();
                          if (_lineRequiredErrors.isNotEmpty) {
                            final next = _lineRequiredErrors
                                .where(missing.contains)
                                .toSet();
                            if (next.length != _lineRequiredErrors.length) {
                              _lineRequiredErrors = next;
                            }
                          }
                          if (_editingLineIndex == i) {
                            _refreshLocalAvailableWhileEditing(line);
                          }
                          _recalcLinePrices(line);
                          setState(() {});
                          _recalculate();
                        },
                        onEdit: () => _editLine(i),
                        onDone: () => _doneEditingLine(i),
                        onDelete: _removingLine
                            ? null
                            : () {
                          _removeLine(i);
                        },
                      );
                    }),
                    Align(
                      alignment: Alignment.center,
                      child: TextButton.icon(
                        onPressed: _addLine,
                        style: TextButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                        icon: const Icon(
                          Icons.add,
                          color: Color(0xFF00BCF8),
                        ),
                        label: const Text(
                          'Add a line',
                          style: TextStyle(
                            color: Color(0xFF00BCF8),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              _Card(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: _StaticDropdown(
                              label: 'Discount Category',
                              value: _discountCategory?.name,
                              items: _discountCategories
                                  .map((e) => e.name)
                                  .toList(),
                              onChanged: (v) {
                                if (v == null || v.isEmpty) {
                                  _applyDiscountCategory(null);
                                  return;
                                }
                                _DiscountCategoryOption? match;
                                for (final c in _discountCategories) {
                                  if (c.name.toLowerCase() ==
                                      v.toLowerCase()) {
                                    match = c;
                                    break;
                                  }
                                }
                                _applyDiscountCategory(match);
                              },
                            ),
                          ),
                          if (_discountCategory != null)
                            IconButton(
                              tooltip: 'Clear discount category',
                              onPressed: () => _applyDiscountCategory(null),
                              icon: const Icon(
                                Icons.delete_outline,
                                color: Colors.redAccent,
                              ),
                            ),
                        ],
                      ),
                    ),
                    _StaticDropdown(
                      label: 'Discount Type',
                      value: _discountType,
                      items: _discountTypes,
                      onChanged: (v) {
                        setState(() => _discountType = v);
                        _recalculate();
                        _dismissKeyboardAfterFrame();
                      },
                    ),
                    _TextField(
                      label: (_discountType ?? 'Percentage')
                          .toLowerCase()
                          .contains('rupee')
                          ? 'Discount Rate (₹)'
                          : 'Discount Rate (%)',
                      controller: _discountRateCtrl,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                    ),
                    _ReadRow(
                      'Billed By',
                      _displayBilledBy,
                    ),
                    _ReadRow(
                      'Status',
                      widget.editInvoice?.displayStatus ?? 'Draft',
                    ),
                    _TextField(
                      label: 'Verified By',
                      controller: _verifiedByCtrl,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              _Card(
                child: Column(
                  children: [
                    _MoneyRow('Subtotal', _totals.subtotal),
                    _MoneyRow('Discount Total', _totals.discountTotal),
                    _MoneyRow('Tax', _totals.tax),
                    _TextField(
                      label: 'Expense',
                      controller: _expenseTextCtrl,
                    ),
                    _TextField(
                      label: 'Expense Amt',
                      controller: _expenseCtrl,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                    ),
                    _MoneyRow('Expense Amt', _totals.expenseAmt),
                    _MoneyRow('Total', _totals.total, emphasize: true),
                    _MoneyRow('Tax Amount', _totals.taxAmount),
                    _MoneyRow('Balance', _totals.balance, emphasize: true),
                    if (_customerOldBalance != null &&
                        _customerOldBalance != 0)
                      _MoneyRow('Old Balance', _customerOldBalance!),
                    if (_customerAdvance != null && _customerAdvance != 0)
                      _MoneyRow('Advance Amount', _customerAdvance!),
                    if (_creditLimitWarningBanner != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE3F7FE),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: const Color(0xFF00BCF8).withValues(alpha: 0.45),
                          ),
                        ),
                        child: Text(
                          _creditLimitWarningBanner!,
                          style: const TextStyle(
                            color: Color(0xFF8A4B12),
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
              _Card(
                child: _TextField(
                  label: 'Remarks',
                  controller: _remarksCtrl,
                  maxLines: 3,
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              AppResponsive.of(context).pagePadding,
              8,
              AppResponsive.of(context).pagePadding,
              SystemSafe.actionBarBottomPadding(context),
            ),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF00BCF8),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: _saving ? null : _saveBill,
                    child: _saving
                        ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                        : const Text('Save'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: sectionText,
                      side: const BorderSide(color: sectionTextMuted),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed:
                    _saving || _removingLine ? null : _discardAndClose,
                    child: const Text('Close'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LineCard extends StatefulWidget {
  const _LineCard({
    required this.index,
    required this.line,
    required this.expanded,
    required this.errorFields,
    required this.products,
    required this.potencies,
    required this.companies,
    required this.batches,
    required this.packs,
    required this.groups,
    required this.hsns,
    required this.racks,
    required this.productPool,
    required this.potencyPool,
    required this.companyPool,
    required this.batchPool,
    required this.packPool,
    required this.groupPool,
    required this.hsnPool,
    required this.rackPool,
    required this.onPick,
    required this.onPickProduct,
    required this.onPickPotency,
    required this.onPickCompany,
    required this.onPickPack,
    required this.onPickGroup,
    required this.onPickBatch,
    required this.onPickHsn,
    required this.onPickRack,
    required this.onFromStockChanged,
    required this.onChanged,
    required this.onEdit,
    required this.onDone,
    required this.onDelete,
  });

  final int index;
  final _BillLine line;
  final bool expanded;
  final Set<String> errorFields;
  final List<String> products;
  final List<String> potencies;
  final List<String> companies;
  final List<String> batches;
  final List<String> packs;
  final List<String> groups;
  final List<String> hsns;
  final List<String> racks;
  final List<String> productPool;
  final List<String> potencyPool;
  final List<String> companyPool;
  final List<String> batchPool;
  final List<String> packPool;
  final List<String> groupPool;
  final List<String> hsnPool;
  final List<String> rackPool;
  final Future<String?> Function({
  required String title,
  required List<String> options,
  String? selected,
  List<String>? rememberInto,
  Set<String>? rememberKeys,
  }) onPick;
  final Future<void> Function() onPickProduct;
  final Future<void> Function() onPickPotency;
  final Future<void> Function() onPickCompany;
  final Future<void> Function() onPickPack;
  final Future<void> Function() onPickGroup;
  final Future<void> Function() onPickBatch;
  final Future<void> Function() onPickHsn;
  final Future<void> Function() onPickRack;
  final ValueChanged<bool> onFromStockChanged;
  final VoidCallback onChanged;
  final VoidCallback onEdit;
  final VoidCallback onDone;
  final VoidCallback? onDelete;

  @override
  State<_LineCard> createState() => _LineCardState();
}

class _LineCardState extends State<_LineCard> {
  late final FocusNode _manufFocus;
  late final FocusNode _expiryFocus;
  late final FocusNode _qtyFocus;
  late final FocusNode _mrpFocus;
  late final FocusNode _disFocus;
  late final FocusNode _unitPFocus;
  late final FocusNode _taxFocus;

  late final TextEditingController _manufCtrl;
  late final TextEditingController _expiryCtrl;
  late final TextEditingController _qtyCtrl;
  late final TextEditingController _mrpCtrl;
  late final TextEditingController _disCtrl;
  late final TextEditingController _unitPCtrl;
  late final TextEditingController _taxCtrl;
  String? _manufError;
  String? _expiryError;

  @override
  void initState() {
    super.initState();
    final line = widget.line;
    _manufFocus = FocusNode();
    _expiryFocus = FocusNode();
    _qtyFocus = FocusNode();
    _mrpFocus = FocusNode();
    _disFocus = FocusNode();
    _unitPFocus = FocusNode();
    _taxFocus = FocusNode();
    _manufFocus.addListener(() {
      if (!_manufFocus.hasFocus) _commitLineDate(widget.line, manuf: true);
    });
    _expiryFocus.addListener(() {
      if (!_expiryFocus.hasFocus) _commitLineDate(widget.line, manuf: false);
    });
    _manufCtrl = TextEditingController(text: line.manuf ?? '');
    _expiryCtrl = TextEditingController(text: line.expiry ?? '');
    _qtyCtrl = TextEditingController(text: line.qty);
    _mrpCtrl = TextEditingController(text: line.mrp);
    _disCtrl = TextEditingController(text: line.discount);
    _unitPCtrl = TextEditingController(text: line.unitP);
    _taxCtrl = TextEditingController(text: line.tax);
  }

  @override
  void dispose() {
    _manufFocus.dispose();
    _expiryFocus.dispose();
    _qtyFocus.dispose();
    _mrpFocus.dispose();
    _disFocus.dispose();
    _unitPFocus.dispose();
    _taxFocus.dispose();
    _manufCtrl.dispose();
    _expiryCtrl.dispose();
    _qtyCtrl.dispose();
    _mrpCtrl.dispose();
    _disCtrl.dispose();
    _unitPCtrl.dispose();
    _taxCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _LineCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final line = widget.line;
    // Same mutable _BillLine instance is reused across rebuilds, so revision
    // on oldWidget/widget can already match after QR qty bumps. Sync whenever
    // controllers drift, or when the row expands for edit.
    final becameExpanded = !oldWidget.expanded && widget.expanded;
    final drifted = _qtyCtrl.text != line.qty ||
        _mrpCtrl.text != line.mrp ||
        _disCtrl.text != line.discount ||
        _unitPCtrl.text != line.unitP ||
        _taxCtrl.text != line.tax ||
        _manufCtrl.text != (line.manuf ?? '') ||
        _expiryCtrl.text != (line.expiry ?? '');
    if (becameExpanded ||
        drifted ||
        oldWidget.line.revision != widget.line.revision) {
      _syncControllersFromLine();
    }
  }

  void _syncControllersFromLine() {
    final line = widget.line;
    _manufCtrl.text = line.manuf ?? '';
    _expiryCtrl.text = line.expiry ?? '';
    _qtyCtrl.text = line.qty;
    _mrpCtrl.text = line.mrp;
    _disCtrl.text = line.discount;
    _unitPCtrl.text = line.unitP;
    _taxCtrl.text = line.tax;
  }

  void _moveTo(FocusNode next) {
    FocusScope.of(context).requestFocus(next);
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(10),
      ),
      child: widget.expanded ? _buildExpanded(line) : _buildCollapsed(line),
    );
  }

  Widget _buildCollapsed(_BillLine line) {
    final qty = InvoiceCalcHelper.parseNum(line.qty);
    final mrp = InvoiceCalcHelper.parseNum(line.mrp);
    final disc = InvoiceCalcHelper.parseNum(line.discount);
    final taxPct = InvoiceCalcHelper.parseNum(line.tax);
    final unitTp = InvoiceCalcHelper.parseNum(line.unitTp) > 0
        ? InvoiceCalcHelper.parseNum(line.unitTp)
        : (disc > 0 ? mrp * (1 - disc / 100.0) : mrp);
    final unitP = InvoiceCalcHelper.parseNum(line.unitP) > 0
        ? InvoiceCalcHelper.parseNum(line.unitP)
        : unitTp;
    final taxAmt = line.taxAmtValue;
    // Column totals exclude tax (bill footer handles GST).
    final total = qty > 0 && unitTp > 0 ? qty * unitTp : 0.0;

    String fmtNum(double? v) =>
        v == null ? '—' : v.toStringAsFixed(v == v.roundToDouble() ? 0 : 2);
    String fmtMoney(double? v) => InvoiceSummaryModel.formatMoney(v);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                line.product?.trim().isNotEmpty == true
                    ? line.product!
                    : 'Line ${widget.index + 1}',
                style: const TextStyle(
                  color: sectionText,
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
            ),
            if (!line.fromStock)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text(
                  'No stock',
                  style: TextStyle(
                    color: sectionTextMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            IconButton(
              tooltip: 'Edit',
              onPressed: widget.onEdit,
              icon: const Icon(Icons.edit_outlined, color: sectionTextMuted, size: 20),
            ),
            IconButton(
              tooltip: 'Delete',
              onPressed: widget.onDelete,
              icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 4),
        _CompactLineRow(
          left: _CompactField('Potency', line.potency),
          right: _CompactField('Company', line.company),
        ),
        _CompactLineRow(
          left: _CompactField('Pack', line.pack),
          right: _CompactField('BATCH', line.batch),
        ),
        _CompactLineRow(
          left: _CompactField('MFD', line.manuf),
          right: _CompactField('EXPIRY', line.expiry),
        ),
        _CompactLineRow(
          left: _CompactField('Group', line.group),
          right: _CompactField(
            'Rack',
            line.rack.trim().isEmpty ? null : line.rack,
          ),
        ),
        if (line.fromStock && (line.availableStock ?? '').trim().isNotEmpty)
          _CompactLineRow(
            left: _CompactField('Available Stock', line.availableStock),
            right: const _CompactField.spacer(),
          ),
        _CompactLineRow(
          left: _CompactField('Qty', fmtNum(qty > 0 ? qty : null)),
          right: _CompactField('Mrp', fmtMoney(mrp > 0 ? mrp : null)),
        ),
        _CompactLineRow(
          left: _CompactField('Tax', fmtNum(taxPct > 0 ? taxPct : null)),
          right: _CompactField(
            'Tax Amt',
            taxAmt > 0 ? taxAmt.toStringAsFixed(2) : null,
          ),
        ),
        _CompactLineRow(
          left: _CompactField('Dis', fmtNum(disc > 0 ? disc : null)),
          right: _CompactField('Unit TP', fmtMoney(unitTp > 0 ? unitTp : null)),
        ),
        _CompactLineRow(
          left: _CompactField('Unit P', fmtMoney(unitP > 0 ? unitP : null)),
          right: _CompactField('Hsn', line.hsn.isEmpty ? null : line.hsn),
        ),
        _CompactLineRow(
          left: _CompactField('Total', fmtMoney(total > 0 ? total : null),
              emphasize: true),
          right: const _CompactField.spacer(),
        ),
      ],
    );
  }

  Widget _buildExpanded(_BillLine line) {
    bool err(String field) => widget.errorFields.contains(field);

    Future<void> afterPick() async {
      if (!mounted) return;
      _syncControllersFromLine();
      widget.onChanged();
      setState(() {});
    }

    return Column(
      children: [
        Row(
          children: [
            Text(
              'Line ${widget.index + 1}',
              style: const TextStyle(
                color: sectionText,
                fontWeight: FontWeight.w700,
              ),
            ),
            const Spacer(),
            TextButton(
              onPressed: widget.onDone,
              child: const Text(
                'Done',
                style: TextStyle(color: Color(0xFF00BCF8)),
              ),
            ),
            IconButton(
              onPressed: widget.onDelete,
              icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'From stock',
                  style: TextStyle(
                    color: sectionTextMuted,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Switch(
                value: line.fromStock,
                activeThumbColor: const Color(0xFF00BCF8),
                onChanged: line.serverCommitted
                    ? null
                    : widget.onFromStockChanged,
              ),
            ],
          ),
        ),
        _LineDropdownRow(
          label: line.fromStock ? 'Product *' : 'Product * (free text)',
          value: line.product,
          highlightError: err('Product'),
          onTap: () async {
            await widget.onPickProduct();
            await afterPick();
          },
        ),
        _LineDropdownRow(
          label: 'Potency *',
          value: line.potency,
          highlightError: err('Potency'),
          onTap: () async {
            await widget.onPickPotency();
            await afterPick();
          },
        ),
        _LineDropdownRow(
          label: 'Company *',
          value: line.company,
          highlightError: err('Company'),
          onTap: () async {
            await widget.onPickCompany();
            await afterPick();
          },
        ),
        _LineDropdownRow(
          label: 'Pack',
          value: line.pack,
          onTap: () async {
            await widget.onPickPack();
            await afterPick();
          },
        ),
        _LineDropdownRow(
          label: 'BATCH',
          value: line.batch,
          onTap: () async {
            await widget.onPickBatch();
            await afterPick();
          },
        ),
        _LineTextRow(
          label: 'MANUF',
          controller: _manufCtrl,
          focusNode: _manufFocus,
          textInputAction: TextInputAction.next,
          onChanged: (v) {
            line.manuf = v;
            widget.onChanged();
          },
          onNext: () {
            _commitLineDate(line, manuf: true);
            _moveTo(_expiryFocus);
          },
          errorText: _manufError,
        ),
        _LineTextRow(
          label: 'EXPIRY',
          controller: _expiryCtrl,
          focusNode: _expiryFocus,
          textInputAction: TextInputAction.next,
          onChanged: (v) {
            line.expiry = v;
            widget.onChanged();
          },
          onNext: () {
            _commitLineDate(line, manuf: false);
            _moveTo(_qtyFocus);
          },
          errorText: _expiryError,
        ),
        _LineDropdownRow(
          label: 'Group *',
          value: line.group,
          highlightError: err('Group'),
          onTap: () async {
            await widget.onPickGroup();
            await afterPick();
          },
        ),
        if (line.fromStock)
          _LineReadOnlyRow(
            label: 'Available Stock',
            value: line.availableStock,
          ),
        _LineTextRow(
          label: 'Qty *',
          controller: _qtyCtrl,
          focusNode: _qtyFocus,
          highlightError: err('Qty'),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.next,
          onChanged: (v) {
            line.qty = v;
            widget.onChanged();
          },
          onNext: () => _moveTo(line.fromStock ? _taxFocus : _mrpFocus),
        ),
        if (line.fromStock)
          _LineReadOnlyRow(
            label: 'Mrp *',
            value: line.mrp.trim().isEmpty ? null : line.mrp,
          )
        else
          _LineTextRow(
            label: 'Mrp *',
            controller: _mrpCtrl,
            focusNode: _mrpFocus,
            highlightError: err('Mrp'),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.next,
            onChanged: (v) {
              line.mrp = v;
              widget.onChanged();
            },
            onNext: () => _moveTo(_taxFocus),
          ),
        _LineTextRow(
          label: 'Tax',
          controller: _taxCtrl,
          focusNode: _taxFocus,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.next,
          onChanged: (v) {
            line.tax = v;
            widget.onChanged();
          },
          onNext: () => _moveTo(_disFocus),
        ),
        _LineReadOnlyRow(
          label: 'Tax Amt',
          value: line.taxAmtValue > 0
              ? line.taxAmtValue.toStringAsFixed(2)
              : null,
        ),
        _LineTextRow(
          label: 'Dis',
          controller: _disCtrl,
          focusNode: _disFocus,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.done,
          onChanged: (v) {
            line.discount = v;
            line.discountAutoFromCategory = false;
            line.discountUserEdited = true;
            widget.onChanged();
          },
          onNext: () => FocusScope.of(context).unfocus(),
        ),
        _LineReadOnlyRow(
          label: 'Unit TP',
          value: line.unitTp.trim().isEmpty ? null : line.unitTp,
        ),
        _LineReadOnlyRow(
          label: 'Unit P',
          value: line.unitP.trim().isEmpty ? null : line.unitP,
        ),
        _LineDropdownRow(
          label: 'Hsn',
          value: line.hsn.isEmpty ? null : line.hsn,
          onTap: () async {
            await widget.onPickHsn();
            await afterPick();
          },
        ),
      ],
    );
  }

  void _commitLineDate(_BillLine line, {required bool manuf}) {
    final ctrl = manuf ? _manufCtrl : _expiryCtrl;
    final raw = ctrl.text.trim();
    // Focus-loss with an empty controller must not wipe a QR-filled value.
    if (raw.isEmpty) {
      final existing = manuf ? line.manuf : line.expiry;
      if ((existing ?? '').trim().isNotEmpty) {
        ctrl.text = existing!.trim();
        return;
      }
    }
    final display = StockDateParser.toMonthYearDisplay(ctrl.text);
    if (display == null) {
      setState(() {
        if (manuf) {
          _manufError = 'Invalid date (e.g. 1222 → 12/2022)';
        } else {
          _expiryError = 'Invalid date (e.g. 1222 → 12/2022)';
        }
      });
      return;
    }
    setState(() {
      // Always store / show MFD & EXPIRY as MM/yyyy.
      ctrl.text = display;
      if (manuf) {
        line.manuf = display.isEmpty ? null : display;
        _manufError = null;
      } else {
        line.expiry = display.isEmpty ? null : display;
        _expiryError = null;
      }
      line.revision++;
    });
    widget.onChanged();
  }
}

class _CompactLineRow extends StatelessWidget {
  const _CompactLineRow({required this.left, required this.right});

  final _CompactField left;
  final _CompactField right;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: AdaptiveSplit(
        start: left,
        end: right,
      ),
    );
  }
}

class _CompactField extends StatelessWidget {
  const _CompactField(this.label, this.value, {this.emphasize = true})
      : spacer = false;

  /// Empty half of a row — avoids showing a blank `: —` field.
  const _CompactField.spacer()
      : label = '',
        value = null,
        emphasize = false,
        spacer = true;

  final String label;
  final String? value;
  final bool emphasize;
  final bool spacer;

  @override
  Widget build(BuildContext context) {
    if (spacer || label.trim().isEmpty) {
      return const SizedBox.shrink();
    }
    final text = (value == null || value!.trim().isEmpty) ? '—' : value!;
    return RichText(
      text: TextSpan(
        style: TextStyle(
          color: sectionTextMuted,
          fontSize: 12,
        ),
        children: [
          TextSpan(text: '$label: '),
          TextSpan(
            text: text,
            style: TextStyle(
              color: sectionText,
              fontWeight: FontWeight.w700,
              fontSize: emphasize ? 14 : 13,
            ),
          ),
        ],
      ),
    );
  }
}

class _LineDropdownRow extends StatelessWidget {
  const _LineDropdownRow({
    required this.label,
    required this.onTap,
    this.value,
    this.highlightError = false,
  });

  final String label;
  final String? value;
  final VoidCallback onTap;
  final bool highlightError;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: onTap,
        child: Row(
          children: [
            SizedBox(
              width: 110,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                decoration: highlightError
                    ? BoxDecoration(
                  color: Colors.red.withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.redAccent),
                )
                    : null,
                child: Text(
                  label,
                  style: TextStyle(
                    color: highlightError
                        ? Colors.redAccent
                        : sectionTextMuted,
                    fontSize: 14,
                    fontWeight:
                    highlightError ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
              ),
            ),
            Expanded(
              child: Container(
                padding:
                const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                decoration: BoxDecoration(
                  color: sectionCard,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: highlightError
                        ? Colors.redAccent
                        : sectionCardBorder,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        (value == null || value!.isEmpty) ? 'Select' : value!,
                        style: TextStyle(
                          color: (value == null || value!.isEmpty)
                              ? sectionTextMuted
                              : sectionText,
                          fontSize: 15,
                          fontWeight: (value == null || value!.isEmpty)
                              ? FontWeight.w500
                              : FontWeight.w700,
                        ),
                      ),
                    ),
                    const Icon(Icons.arrow_drop_down, color: sectionTextMuted),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LineReadOnlyRow extends StatelessWidget {
  const _LineReadOnlyRow({required this.label, this.value});

  final String label;
  final String? value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: TextStyle(
                color: sectionTextMuted,
                fontSize: 14,
              ),
            ),
          ),
          Expanded(
            child: Container(
              padding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              decoration: BoxDecoration(
                color: sectionCard,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: sectionCardBorder),
              ),
              child: Text(
                (value == null || value!.trim().isEmpty) ? '—' : value!,
                style: TextStyle(
                  color: (value == null || value!.trim().isEmpty)
                      ? sectionTextMuted
                      : sectionText,
                  fontSize: 15,
                  fontWeight: (value == null || value!.trim().isEmpty)
                      ? FontWeight.w500
                      : FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LineTextRow extends StatelessWidget {
  const _LineTextRow({
    required this.label,
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    required this.onNext,
    this.keyboardType,
    this.textInputAction = TextInputAction.next,
    this.highlightError = false,
    this.errorText,
  });

  final String label;
  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final VoidCallback onNext;
  final TextInputType? keyboardType;
  final TextInputAction textInputAction;
  final bool highlightError;
  final String? errorText;

  @override
  Widget build(BuildContext context) {
    final showError = highlightError ||
        (errorText != null && errorText!.isNotEmpty);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 110,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  decoration: showError
                      ? BoxDecoration(
                    color: Colors.red.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Colors.redAccent),
                  )
                      : null,
                  child: Text(
                    label,
                    style: TextStyle(
                      color: showError ? Colors.redAccent : sectionTextMuted,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: TextField(
                  controller: controller,
                  focusNode: focusNode,
                  keyboardType: keyboardType,
                  textInputAction: textInputAction,
                  style: const TextStyle(
                    color: sectionText,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                  onChanged: onChanged,
                  onSubmitted: (_) => onNext(),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: sectionCard,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                        color: showError ? Colors.redAccent : sectionCardBorder,
                      ),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                        color: showError
                            ? Colors.redAccent
                            : const Color(0xFF00BCF8),
                      ),
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (errorText != null && errorText!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 110, top: 4),
              child: Text(
                errorText!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.selected});

  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: selected
              ? sectionAccent
              : Colors.black.withValues(alpha: 0.2),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (selected) ...[
            const Icon(Icons.check, size: 14, color: sectionAccent),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: const TextStyle(
              color: Colors.black,
              fontWeight: FontWeight.w700,
              fontSize: 14,
            ),
          ),
        ],
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.child, this.title});

  final Widget child;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: sectionCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: sectionCardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null) ...[
            Text(
              title!,
              style: const TextStyle(
                color: sectionText,
                fontWeight: FontWeight.w700,
                fontSize: 15,
              ),
            ),
            const SizedBox(height: 10),
          ],
          child,
        ],
      ),
    );
  }
}

class _TextField extends StatelessWidget {
  const _TextField({
    required this.label,
    required this.controller,
    this.focusNode,
    this.keyboardType,
    this.maxLines = 1,
    this.textInputAction,
    this.onSubmitted,
  });

  final String label;
  final TextEditingController controller;
  final FocusNode? focusNode;
  final TextInputType? keyboardType;
  final int maxLines;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              color: sectionTextMuted,
              fontSize: 14,
            ),
          ),
          const SizedBox(height: 4),
          TextField(
            controller: controller,
            focusNode: focusNode,
            keyboardType: keyboardType,
            maxLines: maxLines,
            textInputAction: textInputAction,
            onSubmitted: onSubmitted,
            style: const TextStyle(
              color: sectionText,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: sectionCard,
              contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PickerField extends StatelessWidget {
  const _PickerField({
    required this.label,
    required this.onTap,
    this.value,
    this.hint,
  });

  final String label;
  final String? value;
  final String? hint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final text = (value ?? '').trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              color: sectionTextMuted,
              fontSize: 14,
            ),
          ),
          const SizedBox(height: 4),
          Material(
            color: sectionCard,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: onTap,
              child: Container(
                width: double.infinity,
                padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border:
                  Border.all(color: sectionCardBorder),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        text.isEmpty ? (hint ?? 'Select') : text,
                        style: TextStyle(
                          color: text.isEmpty
                              ? sectionTextMuted
                              : sectionText,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const Icon(Icons.arrow_drop_down, color: sectionTextMuted),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StaticDropdown extends StatelessWidget {
  const _StaticDropdown({
    required this.label,
    required this.items,
    required this.onChanged,
    this.value,
  });

  final String label;
  final String? value;
  final List<String> items;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final safeValue =
    value != null && items.contains(value) ? value : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              color: sectionTextMuted,
              fontSize: 14,
            ),
          ),
          const SizedBox(height: 4),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: sectionCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: sectionCardBorder),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: safeValue,
                hint: Text(
                  'Optional',
                  style: TextStyle(
                    color: sectionTextMuted,
                  ),
                ),
                isExpanded: true,
                dropdownColor: sectionCard,
                iconEnabledColor: sectionTextMuted,
                style: const TextStyle(
                  color: sectionText,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
                items: items
                    .map((e) => DropdownMenuItem(value: e, child: Text(e)))
                    .toList(),
                onChanged: (v) {
                  // Apply value first; unfocus after the dropdown finishes
                  // its own focus restore (otherwise Address steals the caret).
                  onChanged(v);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    FocusManager.instance.primaryFocus?.unfocus();
                    SystemChannels.textInput.invokeMethod('TextInput.hide');
                  });
                },
                onTap: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  SystemChannels.textInput.invokeMethod('TextInput.hide');
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReadRow extends StatelessWidget {
  const _ReadRow(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          SizedBox(
            width: 120,
            child: Text(
              label,
              style: TextStyle(
                color: sectionTextMuted,
                fontSize: 14,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(color: sectionText, fontSize: 14),
            ),
          ),
        ],
      ),
    );
  }
}

class _MoneyRow extends StatelessWidget {
  const _MoneyRow(this.label, this.value, {this.emphasize = false});

  final String label;
  final double value;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: sectionTextMuted,
                fontSize: 14,
              ),
            ),
          ),
          Text(
            InvoiceSummaryModel.formatMoney(value),
            style: TextStyle(
              color: sectionText,
              fontSize: emphasize ? 17 : 14,
              fontWeight: emphasize ? FontWeight.w800 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
