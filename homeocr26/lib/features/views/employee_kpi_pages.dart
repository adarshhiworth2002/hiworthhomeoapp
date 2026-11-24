import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/employee_performance_model.dart';
import '../../models/employee_timer_log_model.dart';
import '../../models/invoice_summary_model.dart';
import '../../viewModels/employee_performance_viewmodel.dart';
import '../services/calendar_date.dart';
import '../services/invoice_series_filter.dart';
import '../widgets/app_responsive.dart';
import '../widgets/system_safe.dart';
import 'employee_performance_page.dart';
import '../theme.dart';
import 'live_refresh_mixin.dart';

/// Website "Bills Completed Today" — invoices billed in the date range
/// (any status, including Draft — matches the website worker Today count).
class CompletedTodayPage extends StatefulWidget {
  const CompletedTodayPage({
    super.key,
    required this.invoices,
    this.reportDate,
    this.expectedCount,
    this.employeeName,
  });

  /// Seed invoices (shown immediately while website bills load).
  final List<InvoiceSummaryModel> invoices;
  final String? reportDate;
  final int? expectedCount;
  /// When set, only this worker's bills are listed (graph drill-down).
  final String? employeeName;

  @override
  State<CompletedTodayPage> createState() => _CompletedTodayPageState();
}

class _CompletedTodayPageState extends State<CompletedTodayPage>
    with LiveRefreshMixin {
  late DateTime _fromDate;
  late DateTime _toDate;
  late List<InvoiceSummaryModel> _results;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    final report = _parseDate(widget.reportDate) ?? _dateOnly(DateTime.now());
    _fromDate = report;
    _toDate = report;
    _results = _seedForRange();
    startLiveRefresh(_onRefresh);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_loadBills());
    });
  }

  @override
  void dispose() {
    stopLiveRefresh();
    super.dispose();
  }

  List<InvoiceSummaryModel> _seedForRange() {
    final nameKey = (widget.employeeName ?? '').trim().toLowerCase();
    return widget.invoices.where((inv) {
      if (nameKey.isNotEmpty) {
        final billed = (inv.billedBy ?? '').trim().toLowerCase();
        if (billed != nameKey) return false;
      }
      if (!InvoiceSeriesFilter.isArSeries(
        invoiceNumber: inv.invoiceNumber,
        displayNumber: inv.displayNumber,
        sequencePrefix: inv.sequencePrefix,
      )) {
        return false;
      }
      final d = _parseDate(inv.invoiceDate);
      if (d == null) return false;
      if (d.isBefore(_fromDate) || d.isAfter(_toDate)) return false;
      return true;
    }).toList(growable: false);
  }

  Future<void> _loadBills() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final model = context.read<EmployeePerformanceViewModel>();
      final bills = await model.fetchBillsCompletedInRange(
        context,
        dateFrom: _fromDate,
        dateTo: _toDate,
        employeeName: widget.employeeName,
      );
      if (!mounted) return;
      setState(() => _results = bills);
    } catch (_) {
      if (!mounted) return;
      setState(() => _results = _seedForRange());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _onRefresh() async {
    final model = context.read<EmployeePerformanceViewModel>();
    await model.fetch(
      context,
      forceRefresh: true,
      waitForInvoices: false,
    );
    if (!mounted) return;
    await _loadBills();
  }

  Future<void> _pickFrom() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _fromDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      builder: _dateTheme,
    );
    if (picked == null || !mounted) return;
    setState(() {
      _fromDate = _dateOnly(picked);
      if (_toDate.isBefore(_fromDate)) _toDate = _fromDate;
    });
    unawaited(_loadBills());
  }

  Future<void> _pickTo() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _toDate,
      firstDate: _fromDate,
      lastDate: DateTime.now().add(const Duration(days: 365)),
      builder: _dateTheme,
    );
    if (picked == null || !mounted) return;
    setState(() => _toDate = _dateOnly(picked));
    unawaited(_loadBills());
  }

  Widget _dateTheme(BuildContext context, Widget? child) {
    return Theme(
      data: Theme.of(context).copyWith(
        colorScheme: const ColorScheme.light(
          primary: Color(0xFF00BCF8),
          onPrimary: Colors.white,
          surface: Colors.white,
          onSurface: Colors.black,
        ),
      ),
      child: child!,
    );
  }

  void _search() => unawaited(_loadBills());

  void _openRow(InvoiceSummaryModel invoice) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => EmployeeInvoiceOpenPage(invoice: invoice),
      ),
    );
  }

  void _openView(InvoiceSummaryModel invoice) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => EmployeeBillDetailsPage(invoice: invoice),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: sectionBg,
      appBar: AppBar(
        iconTheme: const IconThemeData(color: sectionText),
        backgroundColor: sectionBg,
        elevation: 0,
        title: const Text(
          'Completed Today',
          style: TextStyle(
            color: Color(0xFFE53935),
            fontWeight: FontWeight.w800,
            fontSize: 20,
          ),
        ),
      ),
      body: ResponsiveBody(
        child: Column(
        children: [
          Padding(
            padding: SystemSafe.horizontalPadding(context, bottom: 8),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: _DateField(
                        label: 'Date From',
                        value: _fmtDate(_fromDate),
                        onTap: _pickFrom,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _DateField(
                        label: 'Date To',
                        value: _fmtDate(_toDate),
                        onTap: _pickTo,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _loading ? null : _search,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF2F80ED),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: Text(
                      _loading ? 'Loading…' : 'Search',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _loading
                          ? 'Loading bills…'
                          : '${_results.length} bill(s)'
                              '${widget.expectedCount != null ? ' · KPI: ${widget.expectedCount}' : ''}',
                      style: TextStyle(
                        color: sectionTextMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              color: const Color(0xFF00BCF8),
              onRefresh: _onRefresh,
              child: _loading && _results.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: const [
                        SizedBox(
                          height: 220,
                          child: Center(
                            child: CircularProgressIndicator(
                              color: Color(0xFF00BCF8),
                            ),
                          ),
                        ),
                      ],
                    )
                  : _results.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: [
                        SizedBox(
                          height: MediaQuery.sizeOf(context).height * 0.35,
                          child: const Center(
                            child: Text(
                              'No bills in this date range',
                              style: TextStyle(color: sectionTextMuted),
                            ),
                          ),
                        ),
                      ],
                    )
                  : ListView.separated(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: SystemSafe.listPadding(context, top: 0),
                      itemCount: _results.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                      final inv = _results[index];
                      final walkIn = inv.isWalkInOrNamelessCustomer;
                      final status = inv.displayPaymentHistoryStatus;
                      return Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => _openRow(inv),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: sectionCard,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: sectionCardBorder,
                              ),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              inv.displayNumber,
                                              style: TextStyle(
                                                color: walkIn
                                                    ? const Color(0xFFE53935)
                                                    : const Color(0xFF42A5F5),
                                                fontWeight: FontWeight.w800,
                                                fontSize: 16,
                                              ),
                                            ),
                                          ),
                                          _StatusPill(status),
                                        ],
                                      ),
                                      const SizedBox(height: 8),
                                      _Line(
                                        'Invoice Date',
                                        _fmtRawDate(inv.invoiceDate),
                                        color: walkIn
                                            ? const Color(0xFFE53935)
                                            : const Color(0xFF42A5F5),
                                      ),
                                      _Line(
                                        'Customer',
                                        inv.listCustomerLabel,
                                        color: walkIn
                                            ? const Color(0xFFE53935)
                                            : const Color(0xFF42A5F5),
                                      ),
                                      _Line(
                                        'Work Hours',
                                        (inv.workHours ?? '').trim().isEmpty
                                            ? '—'
                                            : inv.workHours!,
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                FilledButton(
                                  onPressed: () => _openView(inv),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: const Color(0xFF2F80ED),
                                    foregroundColor: Colors.white,
                                    minimumSize: const Size(0, 34),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                    ),
                                  ),
                                  child: const Text('View'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

/// Website "Cash/Credit Timer Logs" filtered to In Progress / Running.
class ActiveSessionsTimerLogsPage extends StatefulWidget {
  const ActiveSessionsTimerLogsPage({super.key});

  @override
  State<ActiveSessionsTimerLogsPage> createState() =>
      _ActiveSessionsTimerLogsPageState();
}

class _ActiveSessionsTimerLogsPageState
    extends State<ActiveSessionsTimerLogsPage> with LiveRefreshMixin {
  bool _loading = true;
  List<EmployeeTimerLog> _logs = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    startLiveRefresh(() => _load(forceRefresh: true));
  }

  @override
  void dispose() {
    stopLiveRefresh();
    super.dispose();
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final model = context.read<EmployeePerformanceViewModel>();

    // Show local/cached rows immediately — no spinner wait when we already have data.
    final instant = model.quickActiveSessionLogs();
    if (instant.isNotEmpty && mounted) {
      setState(() {
        _logs = instant;
        _loading = false;
      });
    } else if (mounted) {
      setState(() => _loading = true);
    }

    final logs = await model.fetchActiveTimerLogs(
      context,
      forceRefresh: forceRefresh,
    );
    if (!mounted) return;
    setState(() {
      _logs = logs;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final kpiCount =
        context.watch<EmployeePerformanceViewModel>().summary.activeSessions;

    return Scaffold(
      backgroundColor: sectionBg,
      appBar: AppBar(
        iconTheme: const IconThemeData(color: sectionText),
        backgroundColor: sectionBg,
        elevation: 0,
        title: const Text(
          'Cash/Credit Timer Logs',
          style: TextStyle(
            color: sectionText,
            fontWeight: FontWeight.w500,
            fontSize: 17,
          ),
        ),
      ),
      body: _loading
          ? const Center(
              child: CircularProgressIndicator(color: Color(0xFF00BCF8)),
            )
          : ResponsiveBody(
              child: RefreshIndicator(
              color: const Color(0xFF00BCF8),
              onRefresh: () => _load(forceRefresh: true),
              child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _FilterChipLabel('All Status'),
                    _FilterChipLabel('In Progress', active: true),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '${_logs.length} record(s)'
                  '${kpiCount > 0 ? ' · KPI: $kpiCount' : ''}',
                  style: TextStyle(
                    color: sectionTextMuted,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 12),
                if (_logs.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Center(
                      child: Text(
                        'No running sessions',
                        style: TextStyle(color: sectionTextMuted),
                      ),
                    ),
                  )
                else
                  for (final log in _logs)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) =>
                                    ActiveSessionBillDetailPage(log: log),
                              ),
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: sectionCard,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: sectionCardBorder,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        log.invoiceNo ?? '—',
                                        style: const TextStyle(
                                          color: sectionText,
                                          fontWeight: FontWeight.w800,
                                          fontSize: 17,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF26A69A),
                                        borderRadius: BorderRadius.circular(20),
                                      ),
                                      child: Text(
                                        (log.status ?? 'Running')
                                                    .toUpperCase() ==
                                                'RUNNING'
                                            ? 'Running'
                                            : (log.status ?? 'Running'),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(
                                      Icons.chevron_right,
                                      color: sectionTextMuted,
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                _Line('Worked By', log.workedBy ?? '—'),
                                _Line(
                                  'Started By',
                                  log.startedBy ?? log.workedBy ?? '—',
                                  emphasize: true,
                                ),
                                _Line('Billing', log.billing ?? '—'),
                                _Line('Start', log.start ?? '—'),
                                _Line(
                                  'End',
                                  (log.end ?? '').trim().isEmpty
                                      ? '—'
                                      : log.end!,
                                ),
                                _Line('Break Time', log.breakTime ?? '00:00'),
                                _Line(
                                  'Work Duration',
                                  log.workDuration ?? '—',
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
              ],
            ),
            ),
            ),
    );
  }
}

/// Website form when opening an Active Session bill / timer log.
class ActiveSessionBillDetailPage extends StatefulWidget {
  const ActiveSessionBillDetailPage({super.key, required this.log});

  final EmployeeTimerLog log;

  @override
  State<ActiveSessionBillDetailPage> createState() =>
      _ActiveSessionBillDetailPageState();
}

class _ActiveSessionBillDetailPageState
    extends State<ActiveSessionBillDetailPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late EmployeeTimerLog _log;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this, initialIndex: 1);
    _log = widget.log.enriched();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final log = _log;
    final startedBy = log.startedBy ?? log.workedBy ?? '—';
    final workedBy = log.workedBy ?? '—';
    final users = log.allUsersOnBill ?? workedBy;
    final completed = log.completedBy ?? workedBy;
    final duration = log.workDuration ?? '00:00:00';
    final breakTime = log.breakTime ?? '00:00';
    final status = log.status ?? 'Running';

    return Scaffold(
      backgroundColor: sectionBg,
      appBar: AppBar(
        iconTheme: const IconThemeData(color: sectionText),
        backgroundColor: sectionBg,
        elevation: 0,
        title: Text(
          log.invoiceNo ?? 'Active Session',
          style: const TextStyle(
            color: sectionText,
            fontWeight: FontWeight.w500,
            fontSize: 17,
          ),
        ),
      ),
      body: ResponsiveBody(
        child: Column(
        children: [
          Expanded(
            child: RefreshIndicator(
              color: const Color(0xFF00BCF8),
              onRefresh: () async {},
              child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
              children: [
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: sectionCard,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: sectionCardBorder,
                    ),
                  ),
                  child: Column(
                    children: [
                      _DetailField('Invoice No', log.invoiceNo ?? '—'),
                      _DetailField('Invoice Ref', log.invoiceRef ?? '/'),
                      _DetailField(
                        'Invoice',
                        log.invoiceLabel ?? log.invoiceNo ?? '—',
                      ),
                      _DetailField('All Users on Bill', users, emphasize: true),
                      _DetailField(
                        'Worked By (This Session)',
                        workedBy,
                        emphasize: true,
                      ),
                      _DetailField('Started By', startedBy, emphasize: true),
                      _DetailField('Completed By', completed, emphasize: true),
                      _DetailField(
                        'Billing Stage',
                        log.billing ?? 'Full Billing',
                      ),
                      _DetailField(
                        'Start Time',
                        log.start ?? '—',
                        emphasize: true,
                      ),
                      _DetailField(
                        'End Time',
                        (log.end ?? '').trim().isEmpty ? '—' : log.end!,
                      ),
                      _DetailField('Breaks', '${log.breaksCount ?? 0}'),
                      _DetailField(
                        'Total Break Time',
                        breakTime,
                        emphasize: true,
                      ),
                      _DetailField(
                        'Session Work Duration',
                        duration,
                        emphasize: true,
                      ),
                      _DetailField('Status', status),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                TabBar(
                  controller: _tabs,
                  labelColor: sectionAccent,
                  unselectedLabelColor: sectionTextMuted,
                  indicatorColor: const Color(0xFF00BCF8),
                  tabs: const [
                    Tab(text: 'User Timings'),
                    Tab(text: 'All Bill Sessions'),
                    Tab(text: 'Breaks'),
                  ],
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 260,
                  child: TabBarView(
                    controller: _tabs,
                    children: [
                      // Website User Timings:
                      // Invoice No | User | Role | Start | End | Break Time | Work Duration
                      _UserTimingsTab(
                        invoiceNo: log.invoiceNo ?? '—',
                        user: startedBy,
                        role: 'Started',
                        start: log.start ?? '—',
                        end: (log.end ?? '').trim().isEmpty ? '' : log.end!,
                        breakTime: '',
                        workDuration: '',
                      ),
                      // Website All Bill Sessions:
                      // Invoice No | Worked By | Started By | Billing | Status | Start | End | Break Time | Work Duration
                      _AllBillSessionsTab(
                        invoiceNo: log.invoiceNo ?? '—',
                        workedBy: workedBy,
                        startedBy: startedBy,
                        billing: log.billing ?? 'Full Billing',
                        status: status,
                        start: log.start ?? '—',
                        end: (log.end ?? '').trim().isEmpty ? '' : log.end!,
                        breakTime: breakTime == '00:00' ? '00:00' : breakTime,
                        workDuration: duration,
                      ),
                      // Website Breaks: Hold | Restart | Restarted By | Break Duration
                      const _BreaksTab(),
                    ],
                  ),
                ),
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

class _DetailField extends StatelessWidget {
  const _DetailField(this.label, this.value, {this.emphasize = false});

  final String label;
  final String value;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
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
              style: TextStyle(
                color: emphasize ? const Color(0xFFE53935) : sectionText,
                fontSize: 15,
                fontWeight: emphasize ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Website "User Timings" tab — Invoice No, User, Role, Start, End, Break Time, Work Duration.
class _UserTimingsTab extends StatelessWidget {
  const _UserTimingsTab({
    required this.invoiceNo,
    required this.user,
    required this.role,
    required this.start,
    required this.end,
    required this.breakTime,
    required this.workDuration,
  });

  final String invoiceNo;
  final String user;
  final String role;
  final String start;
  final String end;
  final String breakTime;
  final String workDuration;

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: sectionCard,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: sectionCardBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                invoiceNo,
                style: const TextStyle(
                  color: sectionText,
                  fontWeight: FontWeight.w800,
                  fontSize: 16,
                ),
              ),
              const SizedBox(height: 8),
              _Line('User', user, emphasize: true),
              _Line('Role', role),
              _Line('Start', start),
              _Line('End', end.isEmpty ? '—' : end),
              _Line('Break Time', breakTime.isEmpty ? '—' : breakTime),
              _Line(
                'Work Duration',
                workDuration.isEmpty ? '—' : workDuration,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Website "All Bill Sessions" tab.
class _AllBillSessionsTab extends StatelessWidget {
  const _AllBillSessionsTab({
    required this.invoiceNo,
    required this.workedBy,
    required this.startedBy,
    required this.billing,
    required this.status,
    required this.start,
    required this.end,
    required this.breakTime,
    required this.workDuration,
  });

  final String invoiceNo;
  final String workedBy;
  final String startedBy;
  final String billing;
  final String status;
  final String start;
  final String end;
  final String breakTime;
  final String workDuration;

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: sectionCard,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: sectionCardBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      invoiceNo,
                      style: const TextStyle(
                        color: sectionText,
                        fontWeight: FontWeight.w800,
                        fontSize: 16,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF26A69A),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      status,
                      style: const TextStyle(
                        color: sectionText,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _Line('Worked By', workedBy),
              _Line('Started By', startedBy, emphasize: true),
              _Line('Billing', billing),
              _Line('Start', start),
              _Line('End', end.isEmpty ? '—' : end),
              _Line('Break Time', breakTime),
              _Line('Work Duration', workDuration),
            ],
          ),
        ),
      ],
    );
  }
}

/// Website "Breaks" tab (empty while Running).
class _BreaksTab extends StatelessWidget {
  const _BreaksTab();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Text(
        'No breaks',
        style: TextStyle(color: sectionTextMuted, fontSize: 15),
      ),
    );
  }
}

/// Website Employee Performance Graph with measure selector.
class EmployeePerformanceGraphPage extends StatefulWidget {
  const EmployeePerformanceGraphPage({
    super.key,
    required this.employees,
    this.reportDate,
  });

  final List<EmployeeBillsGroup> employees;
  final String? reportDate;

  @override
  State<EmployeePerformanceGraphPage> createState() =>
      _EmployeePerformanceGraphPageState();
}

class _EmployeePerformanceGraphPageState
    extends State<EmployeePerformanceGraphPage> with LiveRefreshMixin {
  EmployeeGraphMeasure _measure = EmployeeGraphMeasure.workMinutes;
  late List<EmployeeBillsGroup> _employees;

  @override
  void initState() {
    super.initState();
    _employees = widget.employees;
    startLiveRefresh(_onRefresh);
  }

  @override
  void dispose() {
    stopLiveRefresh();
    super.dispose();
  }

  Future<void> _onRefresh() async {
    final model = context.read<EmployeePerformanceViewModel>();
    await model.fetch(
      context,
      forceRefresh: true,
      waitForInvoices: false,
    );
    if (!mounted) return;
    setState(() => _employees = model.employees);
  }

  double _valueFor(EmployeeBillsGroup e) {
    final p = e.performance;
    switch (_measure) {
      case EmployeeGraphMeasure.workMinutes:
        return p?.workMinutesTotal ?? 0;
      case EmployeeGraphMeasure.billsToday:
        return (p?.billsToday ?? e.billsToday).toDouble();
      case EmployeeGraphMeasure.billsMonth:
        return (p?.billsMonth ?? 0).toDouble();
      case EmployeeGraphMeasure.totalBills:
        return (p?.totalBills ?? e.count).toDouble();
      case EmployeeGraphMeasure.activeSessions:
        return (p?.activeSessions ?? e.activeSessions).toDouble();
      case EmployeeGraphMeasure.avgWorkMinutesToday:
        return p?.avgWorkMinutesToday ?? 0;
      case EmployeeGraphMeasure.halfBillingMonth:
        return (p?.halfBillingMonth ?? 0).toDouble();
      case EmployeeGraphMeasure.fullBillingMonth:
        return (p?.fullBillingMonth ?? 0).toDouble();
      case EmployeeGraphMeasure.count:
        return 1;
    }
  }

  void _openEmployee(EmployeeBillsGroup group) {
    switch (_measure) {
      case EmployeeGraphMeasure.activeSessions:
        if (group.activeSessions > 0) {
          final model = context.read<EmployeePerformanceViewModel>();
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => ChangeNotifierProvider.value(
                value: model,
                child: const ActiveSessionsTimerLogsPage(),
              ),
            ),
          );
          return;
        }
        break;
      case EmployeeGraphMeasure.billsToday:
        final model = context.read<EmployeePerformanceViewModel>();
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ChangeNotifierProvider.value(
              value: model,
              child: CompletedTodayPage(
                invoices: model.allInvoices,
                reportDate: widget.reportDate,
                expectedCount: group.billsToday,
                employeeName: group.employeeName,
              ),
            ),
          ),
        );
        return;
      default:
        break;
    }

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChangeNotifierProvider.value(
          value: context.read<EmployeePerformanceViewModel>(),
          child: EmployeeBillsListPage(group: group),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final values = _employees.map(_valueFor).toList(growable: false);
    final maxVal = values.fold<double>(0, (m, v) => v > m ? v : m);
    final chartMax = maxVal <= 0 ? 1.0 : maxVal;

    return Scaffold(
      backgroundColor: sectionBg,
      appBar: AppBar(
        iconTheme: const IconThemeData(color: sectionText),
        backgroundColor: sectionBg,
        elevation: 0,
        title: const Text(
          'Employee Performance Graph',
          style: TextStyle(
            color: sectionText,
            fontWeight: FontWeight.w500,
            fontSize: 17,
          ),
        ),
      ),
      body: ResponsiveBody(
        child: RefreshIndicator(
        color: const Color(0xFF00BCF8),
        onRefresh: _onRefresh,
        child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
        children: [
          if (widget.reportDate != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                'Report date: ${_fmtRawDate(widget.reportDate)}',
                style: TextStyle(
                  color: sectionTextMuted,
                  fontSize: 14,
                ),
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: sectionCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: sectionCardBorder),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<EmployeeGraphMeasure>(
                value: _measure,
                isExpanded: true,
                dropdownColor: Colors.white,
                iconEnabledColor: Colors.black,
                style: const TextStyle(color: Colors.black, fontSize: 16),
                items: [
                  for (final m in EmployeeGraphMeasure.values)
                    DropdownMenuItem(
                      value: m,
                      child: Text(
                        m.label,
                        style: const TextStyle(color: Colors.black),
                      ),
                    ),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _measure = v);
                },
              ),
            ),
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 12),
            decoration: BoxDecoration(
              color: sectionCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: sectionCardBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      color: const Color(0xFF42A5F5),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _measure.label,
                      style: const TextStyle(
                        color: sectionText,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 230,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      const minBarWidth = 64.0;
                      const gap = 10.0;
                      final count = _employees.length;
                      if (count == 0) {
                        return Center(
                          child: Text(
                            'No employees',
                            style: TextStyle(color: sectionTextMuted),
                          ),
                        );
                      }
                      final needed =
                          count * minBarWidth + (count - 1) * gap;
                      final useScroll = needed > constraints.maxWidth + 0.5;
                      final barWidth = useScroll
                          ? minBarWidth
                          : (constraints.maxWidth - (count - 1) * gap) /
                              count;

                      final row = Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (var i = 0; i < count; i++) ...[
                            if (i > 0) const SizedBox(width: gap),
                            SizedBox(
                              width: barWidth,
                              child: _BarColumn(
                                label: _employees[i].employeeName,
                                value: values[i],
                                maxValue: chartMax,
                                onTap: () => _openEmployee(_employees[i]),
                              ),
                            ),
                          ],
                        ],
                      );

                      if (!useScroll) return row;
                      return SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SizedBox(
                          height: 230,
                          child: row,
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
                Center(
                  child: Text(
                    'Employee · tap a bar to open',
                    style: TextStyle(
                      color: sectionTextMuted,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          for (var i = 0; i < _employees.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _openEmployee(_employees[i]),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: sectionCard,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _employees[i].employeeName,
                            style: const TextStyle(color: sectionText),
                          ),
                        ),
                        Text(
                          _fmtNum(values[i]),
                          style: const TextStyle(
                            color: Color(0xFF42A5F5),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right,
                          color: sectionTextMuted,
                          size: 18,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      ),
      ),
    );
  }
}

class _BarColumn extends StatelessWidget {
  const _BarColumn({
    required this.label,
    required this.value,
    required this.maxValue,
    this.onTap,
  });

  final String label;
  final double value;
  final double maxValue;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final h = maxValue <= 0 ? 0.0 : (value / maxValue) * 150;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        mainAxisSize: MainAxisSize.max,
        children: [
          SizedBox(
            height: 18,
            width: double.infinity,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _fmtNum(value),
                maxLines: 1,
                softWrap: false,
                style: const TextStyle(color: sectionTextMuted, fontSize: 12),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Container(
            height: h.clamp(2, 150),
            width: double.infinity,
            decoration: BoxDecoration(
              color: const Color(0xFF42A5F5),
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 32,
            width: double.infinity,
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: sectionTextMuted,
                fontSize: 11,
                height: 1.15,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DateField extends StatelessWidget {
  const _DateField({
    required this.label,
    required this.value,
    required this.onTap,
  });

  final String label;
  final String value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: label,
          labelStyle: TextStyle(color: sectionTextMuted),
          filled: true,
          fillColor: sectionCard,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
        child: Text(value, style: const TextStyle(color: sectionText)),
      ),
    );
  }
}

class _FilterChipLabel extends StatelessWidget {
  const _FilterChipLabel(this.text, {this.active = false});

  final String text;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: active
            ? const Color(0xFF7B5EA7).withValues(alpha: 0.18)
            : sectionCard,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: active
              ? const Color(0xFF7B5EA7)
              : sectionCardBorder,
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: active ? const Color(0xFF7B5EA7) : sectionText,
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill(this.status);

  final String status;

  @override
  Widget build(BuildContext context) {
    final paid = status.toLowerCase().contains('paid');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: paid ? const Color(0xFFE53935) : const Color(0xFF7B5EA7),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        status,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w700,
          fontSize: 13,
        ),
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value, {this.color, this.emphasize = false});

  final String label;
  final String value;
  final Color? color;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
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
            child: Text(
              value,
              style: TextStyle(
                color: color ??
                    (emphasize ? const Color(0xFFE53935) : sectionText),
                fontSize: 14,
                fontWeight: emphasize ? FontWeight.w700 : FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

DateTime _dateOnly(DateTime v) => DateTime(v.year, v.month, v.day);

DateTime? _parseDate(String? value) => CalendarDate.parse(value);

String _fmtDate(DateTime v) {
  final m = v.month.toString().padLeft(2, '0');
  final d = v.day.toString().padLeft(2, '0');
  return '$m/$d/${v.year}';
}

String _fmtRawDate(String? value) {
  final p = _parseDate(value);
  if (p == null) return value?.trim().isNotEmpty == true ? value!.trim() : '—';
  return _fmtDate(p);
}

String _fmtNum(double v) {
  if (v == v.roundToDouble()) return v.toInt().toString();
  return v.toStringAsFixed(2);
}
