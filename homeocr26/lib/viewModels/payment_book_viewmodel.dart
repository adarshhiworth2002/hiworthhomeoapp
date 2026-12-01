import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../features/services/payment_book_service.dart';
import '../models/invoice_summary_model.dart';
import '../models/payment_book_model.dart';
import 'login_viewmodel.dart';

class PaymentBookViewModel extends ChangeNotifier {
  bool loading = false;
  String error = '';
  PaymentBookModel book = const PaymentBookModel();
  PaymentBookFilter filter = PaymentBookFilter.today();
  bool _disposed = false;
  int _fetchGen = 0;

  List<InvoiceSummaryModel> get invoices => book.invoices;

  /// Bills matching the filter sheet (date / customer / mode / invoice no.).
  /// Do not drop non-A/R rows here — Payment Book totals include every bill
  /// the API returned for the filter window.
  List<InvoiceSummaryModel> get visibleInvoices {
    return book.invoices.where(filter.matches).toList(growable: false);
  }

  void _safeNotify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _fetchGen++;
    super.dispose();
  }

  static Future<PaymentBookModel> prefetch(
    BuildContext context, {
    bool forceRefresh = false,
  }) async {
    final loginModel = Provider.of<LoginViewmodel>(context, listen: false);
    final sessionId = loginModel.sessionId;
    if (sessionId == null || sessionId.isEmpty) {
      return const PaymentBookModel();
    }
    await PaymentBookService.prefetch(
      sessionId,
      forceRefresh: forceRefresh,
    );
    return PaymentBookService.cachedBook ?? const PaymentBookModel();
  }

  void applyFilter(PaymentBookFilter newFilter) {
    filter = newFilter;
    _safeNotify();
  }

  /// Clears all filters (including today’s date) and refreshes in the background.
  void clearFilter(BuildContext context) {
    filter = const PaymentBookFilter();
    _safeNotify();
    unawaited(
      fetch(context, forceRefresh: true, silent: true),
    );
  }

  Future<void> fetch(
    BuildContext context, {
    bool forceRefresh = false,
    bool silent = false,
    PaymentBookFilter? applyFilter,
  }) async {
    if (_disposed) return;
    final gen = ++_fetchGen;

    if (applyFilter != null) {
      filter = applyFilter;
      _safeNotify();
    }

    try {
      // Paint any cached book first so Credit Unpaid/Paid colour filters are
      // tappable immediately while the network refresh runs.
      final cached = PaymentBookService.cachedBook;
      if (cached != null && cached.invoices.isNotEmpty && book.invoices.isEmpty) {
        book = cached;
        loading = false;
        error = '';
        _safeNotify();
      }

      if (!silent && book.invoices.isEmpty) {
        loading = true;
        error = '';
        _safeNotify();
      }

      final loginModel = Provider.of<LoginViewmodel>(context, listen: false);
      if (loginModel.sessionId == null || loginModel.sessionId!.isEmpty) {
        error = 'Session expired. Please log in again.';
        return;
      }

      final next = await PaymentBookService.fetch(
        sessionId: loginModel.sessionId!,
        dateFrom: filter.dateFrom == null
            ? null
            : _formatApiDate(filter.dateFrom!),
        dateTo:
            filter.dateTo == null ? null : _formatApiDate(filter.dateTo!),
        customer: filter.hasCustomer ? filter.customerQuery.trim() : null,
        customerType: filter.customerTypeApiValue,
        paymentMode: filter.paymentModeApiValue,
        forceRefresh: forceRefresh,
      );
      if (_disposed || gen != _fetchGen) return;

      book = next;

      // Keep the user's date window. Syncing from API/website used to collapse
      // a custom range back to today (get_payment_book is today-only) and made
      // Credit Paid/Unpaid flicker between 1 and 2 bills.
      error = '';
    } catch (e, s) {
      if (kDebugMode) debugPrint('$e\n$s');
      if (_disposed || gen != _fetchGen) return;
      error = 'Network error. Please check your connection and try again.';
    } finally {
      if (_disposed || gen != _fetchGen) return;
      loading = false;
      _safeNotify();
    }
  }

  static String _formatApiDate(DateTime date) {
    final y = date.year.toString().padLeft(4, '0');
    final m = date.month.toString().padLeft(2, '0');
    final d = date.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static String formatAmount(double? value) {
    if (value == null) return '—';
    final isWhole = value == value.roundToDouble();
    final number =
        isWhole ? value.toInt().toString() : value.toStringAsFixed(2);
    return '₹$number';
  }

  static String formatDisplayDate(DateTime? date) {
    if (date == null) return '—';
    final d = date.day.toString().padLeft(2, '0');
    final m = date.month.toString().padLeft(2, '0');
    return '$d/$m/${date.year}';
  }
}
