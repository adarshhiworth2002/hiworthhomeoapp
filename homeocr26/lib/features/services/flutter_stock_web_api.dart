import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../models/stock_item_model.dart';
import 'appConfig.dart';
import 'auth_session_store.dart';
import 'calendar_date.dart';
import 'flutter_customer_invoice_web_api.dart';
import 'session_helper.dart';
import 'stock_date_parser.dart';

/// Create / update stock rows via the Laravel pharmacy website forms.
///
/// This host has no Odoo `/web` RPC (`/web/session/authenticate` → 404), so
/// [OdooRpcHelper.createEntryStock] / [OdooRpcHelper.updateEntryStock] cannot
/// work. Website paths:
/// - create → `POST /stock/stock-ins` (`action=stock_in`)
/// - update → `PUT  /stock/entries/{id}`
class FlutterStockWebApi {
  const FlutterStockWebApi._();

  static Map<String, String>? _cachedCookies;
  static String? _cachedCookieKey;
  static DateTime? _cachedCookiesAt;
  static const Duration _cookieTtl = Duration(minutes: 25);

  static Future<void> _optionsLock = Future<void>.value();
  static Map<String, int>? _cachedOptions;
  static DateTime? _cachedOptionsAt;
  static const Duration _optionsTtl = Duration(minutes: 10);

  /// Create a stock entry (Stock In → confirm).
  static Future<StockItemModel?> createEntry({
    required String email,
    required String password,
    String? apiToken,
    required String medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    String? batch,
    String? mfd,
    String? exp,
    String? rack,
    String? hsn,
    double? qty,
    double? mrp,
    double? gst,
    int stockLocationId = 1,
  }) async {
    final med = medicine.trim();
    if (med.isEmpty) return null;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final base = _base();
      if (base.isEmpty) return null;
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _cookies(
        client: client,
        base: base,
        email: email.trim(),
        password: password,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.create: login failed');
        return null;
      }

      // Resolve masters and load the create form in parallel.
      final idsFuture = _resolveAllMasterIds(
        client: client,
        base: base,
        cookies: cookies,
        bearerToken: bearer,
        medicine: med,
        potency: potency,
        packing: packing,
        company: company,
        group: group,
        rack: rack,
        createMissing: true,
        rejectName: password,
      );
      final createGetFuture = _request(
        client,
        method: 'GET',
        uri: Uri.parse('$base/stock/stock-ins/create'),
        cookies: cookies,
        bearerToken: bearer,
        referer: '$base/stock/stock-ins',
      );
      final ids = await idsFuture;
      final medicineId = ids['medicine_id'];
      if (medicineId == null || medicineId <= 0) {
        if (kDebugMode) {
          debugPrint('FlutterStockWebApi.create: medicine id missing for $med');
        }
        return null;
      }

      final createGet = await createGetFuture;
      final createHtml = await createGet.transform(utf8.decoder).join();
      _storeCookies(cookies, createGet.cookies, createGet.headers);
      if (_isLoginRedirect(createGet.statusCode, _locationOf(createGet, createHtml), createHtml)) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.create: session lost');
        return null;
      }

      final token = _extractCsrf(createHtml) ?? _xsrfFromCookies(cookies);
      if (token == null || token.isEmpty) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.create: no CSRF');
        return null;
      }

      final qtyVal = qty ?? 0;
      final potencyId = ids['potency_id'];
      final packingId = ids['packing_id'];
      final companyId = ids['company_id'];
      final groupId = ids['group_id'];
      final rackId = ids['rack_id'];
      final form = <String, String>{
        '_token': token,
        'action': 'stock_in',
        'date': CalendarDate.ymd(),
        'stock_location_id': '$stockLocationId',
        'remarks': '',
        'lines[0][medicine_id]': '$medicineId',
        // Send resolved master ids (create-if-missing) so website shows them.
        'lines[0][potency_id]': _idOrEmpty(potencyId),
        'lines[0][packing_id]': _idOrEmpty(packingId),
        'lines[0][company_id]': _idOrEmpty(companyId),
        'lines[0][group_id]': _idOrEmpty(groupId),
        'lines[0][rack_id]': _idOrEmpty(rackId),
        // Some builds also read free-text name fields on stock-in lines.
        if ((potency ?? '').trim().isNotEmpty)
          'lines[0][potency]': potency!.trim(),
        if ((packing ?? '').trim().isNotEmpty)
          'lines[0][packing]': packing!.trim(),
        if ((company ?? '').trim().isNotEmpty)
          'lines[0][company]': company!.trim(),
        if ((group ?? '').trim().isNotEmpty) 'lines[0][group]': group!.trim(),
        if ((rack ?? '').trim().isNotEmpty) 'lines[0][rack]': rack!.trim(),
        'lines[0][batch]': (batch ?? '').trim(),
        'lines[0][qty]': _numStr(qtyVal),
        'lines[0][mrp]': _numStr(mrp ?? 0),
        'lines[0][mfd_date]': _mfdForStockIn(mfd),
        'lines[0][exp_date]': _expForForm(exp),
        'lines[0][hsn_code]': (hsn ?? '').trim(),
        'lines[0][gst_percent]': _numStr(gst ?? 0),
      };

      final post = await _request(
        client,
        method: 'POST',
        uri: Uri.parse('$base/stock/stock-ins'),
        cookies: cookies,
        form: form,
        xsrfToken: _xsrfFromCookies(cookies) ?? token,
        bearerToken: bearer,
        followRedirects: false,
        referer: '$base/stock/stock-ins/create',
      );
      final postBody = await post.transform(utf8.decoder).join();
      _storeCookies(cookies, post.cookies, post.headers);
      final loc = _locationOf(post, postBody);
      if (_isLoginRedirect(post.statusCode, loc, postBody)) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.create: login redirect');
        return null;
      }

      final ok = post.statusCode >= 200 &&
          post.statusCode < 400 &&
          !_looksLikeValidationError(postBody);
      if (!ok) {
        if (kDebugMode) {
          debugPrint(
            'FlutterStockWebApi.create failed HTTP ${post.statusCode} '
            'loc=$loc body=${postBody.length > 200 ? postBody.substring(0, 200) : postBody}',
          );
        }
        return null;
      }

      if (kDebugMode) {
        debugPrint(
          'FlutterStockWebApi.create ok HTTP ${post.statusCode} loc=$loc',
        );
      }

      // Redirect is usually /stock/stock-ins/{docId} — not the stock number.
      // Prefer entries URL when present; otherwise return immediately so save
      // is not blocked on a list scrape (list refresh picks up the new row).
      final fromEntriesLoc = _entryIdFromEntriesLocation(loc);
      final mfdOut = StockDateParser.toMonthYearDisplay(mfd) ?? _emptyToNull(mfd);
      final expOut = StockDateParser.toMonthYearDisplay(exp) ?? _emptyToNull(exp);
      if (fromEntriesLoc != null) {
        return StockItemModel(
          entryStockId: fromEntriesLoc,
          stockDisplayId: fromEntriesLoc,
          medicine: med,
          potency: _emptyToNull(potency),
          packing: _emptyToNull(packing),
          company: _emptyToNull(company),
          group: _emptyToNull(group),
          batch: _emptyToNull(batch),
          mfd: mfdOut,
          exp: expOut,
          rack: _emptyToNull(rack),
          hsn: _emptyToNull(hsn),
          itemQty: qty,
          stock: qty,
          mrp: mrp,
          gst: gst,
          stockDate: CalendarDate.ymd(),
        );
      }

      return StockItemModel(
        medicine: med,
        potency: _emptyToNull(potency),
        packing: _emptyToNull(packing),
        company: _emptyToNull(company),
        group: _emptyToNull(group),
        batch: _emptyToNull(batch),
        mfd: mfdOut,
        exp: expOut,
        rack: _emptyToNull(rack),
        hsn: _emptyToNull(hsn),
        itemQty: qty,
        stock: qty,
        mrp: mrp,
        gst: gst,
        stockDate: CalendarDate.ymd(),
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('FlutterStockWebApi.create: $e\n$s');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Update an existing stock entry via the website edit form.
  static Future<bool> updateEntry({
    required String email,
    required String password,
    String? apiToken,
    required int entryStockId,
    required String medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    String? batch,
    String? mfd,
    String? exp,
    String? rack,
    String? hsn,
    double? itemQty,
    double? stock,
    double? mrp,
    double? gst,
    String? stockDate,
  }) async {
    if (entryStockId <= 0) return false;
    final med = medicine.trim();
    if (med.isEmpty) return false;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final base = _base();
      if (base.isEmpty) return false;
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _cookies(
        client: client,
        base: base,
        email: email.trim(),
        password: password,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.update: login failed');
        return false;
      }

      final editUri = Uri.parse('$base/stock/entries/$entryStockId/edit');
      final idsFuture = _resolveAllMasterIds(
        client: client,
        base: base,
        cookies: cookies,
        bearerToken: bearer,
        medicine: med,
        potency: potency,
        packing: packing,
        company: company,
        group: group,
        rack: rack,
        createMissing: true,
        rejectName: password,
      );
      final editGetFuture = _request(
        client,
        method: 'GET',
        uri: editUri,
        cookies: cookies,
        bearerToken: bearer,
        referer: '$base/stock/entries',
      );
      final ids = await idsFuture;
      final editGet = await editGetFuture;
      final editHtml = await editGet.transform(utf8.decoder).join();
      _storeCookies(cookies, editGet.cookies, editGet.headers);
      if (editGet.statusCode == 404 ||
          _isLoginRedirect(
            editGet.statusCode,
            _locationOf(editGet, editHtml),
            editHtml,
          )) {
        if (kDebugMode) {
          debugPrint(
            'FlutterStockWebApi.update: edit page HTTP ${editGet.statusCode}',
          );
        }
        return false;
      }

      final token = _extractCsrf(editHtml) ?? _xsrfFromCookies(cookies);
      if (token == null || token.isEmpty) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.update: no CSRF');
        return false;
      }
      final medicineId = ids['medicine_id'];
      if (medicineId == null || medicineId <= 0) {
        if (kDebugMode) {
          debugPrint('FlutterStockWebApi.update: medicine id missing for $med');
        }
        return false;
      }

      // Prefer existing form values when caller left optional fields blank.
      final existing = _extractFormDefaults(editHtml);

      final form = <String, String>{
        '_token': token,
        '_method': 'PUT',
        'medicine_id': '$medicineId',
        'potency_id': _idOrEmpty(ids['potency_id'] ?? existing.intVal('potency_id')),
        'packing_id': _idOrEmpty(ids['packing_id'] ?? existing.intVal('packing_id')),
        'company_id': _idOrEmpty(ids['company_id'] ?? existing.intVal('company_id')),
        'group_id': _idOrEmpty(ids['group_id'] ?? existing.intVal('group_id')),
        'rack_id': _idOrEmpty(ids['rack_id'] ?? existing.intVal('rack_id')),
        'batch': (batch ?? existing['batch'] ?? '').trim(),
        'mrp': _numStr(mrp ?? existing.doubleVal('mrp') ?? 0),
        'stock': _numStr(stock ?? existing.doubleVal('stock') ?? 0),
        'item_qty': _numStr(itemQty ?? existing.doubleVal('item_qty') ?? 0),
        'gst_percent': _numStr(gst ?? existing.doubleVal('gst_percent') ?? 0),
        'hsn_code': (hsn ?? existing['hsn_code'] ?? '').trim(),
        'mfd_date': _mfdForEdit(mfd) ?? existing['mfd_date'] ?? '',
        'exp_date': _expForForm(exp).isNotEmpty
            ? _expForForm(exp)
            : (existing['exp_date'] ?? ''),
        'stock_date': (stockDate ?? existing['stock_date'] ?? CalendarDate.ymd())
            .trim(),
      };

      final put = await _request(
        client,
        method: 'POST',
        uri: Uri.parse('$base/stock/entries/$entryStockId'),
        cookies: cookies,
        form: form,
        xsrfToken: _xsrfFromCookies(cookies) ?? token,
        bearerToken: bearer,
        followRedirects: false,
        referer: editUri.toString(),
      );
      final putBody = await put.transform(utf8.decoder).join();
      _storeCookies(cookies, put.cookies, put.headers);
      final loc = _locationOf(put, putBody);
      if (_isLoginRedirect(put.statusCode, loc, putBody)) {
        if (kDebugMode) debugPrint('FlutterStockWebApi.update: login redirect');
        return false;
      }
      final ok = put.statusCode >= 200 &&
          put.statusCode < 400 &&
          !_looksLikeValidationError(putBody);
      if (kDebugMode) {
        debugPrint(
          'FlutterStockWebApi.update #$entryStockId '
          'HTTP ${put.statusCode} ok=$ok loc=$loc',
        );
      }
      return ok;
    } catch (e, s) {
      if (kDebugMode) debugPrint('FlutterStockWebApi.update: $e\n$s');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Resolve (and create if missing) medicine / potency / pack / company /
  /// group / rack master ids for free-text invoice lines.
  static Future<Map<String, int>> resolveMasterIds({
    required String email,
    required String password,
    String? apiToken,
    required String medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    String? rack,
    bool createMissing = true,
  }) async {
    final med = medicine.trim();
    if (med.isEmpty) return const {};
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final base = _base();
      if (base.isEmpty) return const {};
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _cookies(
        client: client,
        base: base,
        email: email.trim(),
        password: password,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) return const {};
      // Must await before finally closes the client — otherwise master
      // option fetches hit "Bad state: Client is closed" and Save fails.
      return await _resolveAllMasterIds(
        client: client,
        base: base,
        cookies: cookies,
        bearerToken: bearer,
        medicine: med,
        potency: potency,
        packing: packing,
        company: company,
        group: group,
        rack: rack,
        createMissing: createMissing,
        rejectName: password,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterStockWebApi.resolveMasterIds: $e');
      }
      return const {};
    } finally {
      client.close(force: true);
    }
  }

  /// Master name lists for pickers (`/masters/options/*`).
  static Future<Map<String, List<String>>> loadMasterNames({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final base = _base();
      if (base.isEmpty) return const {};
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _cookies(
        client: client,
        base: base,
        email: email.trim(),
        password: password,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) return const {};

      Future<List<String>> names(String path) async {
        final items = await _fetchOptions(
          client: client,
          base: base,
          cookies: cookies,
          bearerToken: bearer,
          path: path,
        );
        return [for (final i in items) if (i.name.trim().isNotEmpty) i.name.trim()];
      }

      final results = await Future.wait([
        names('/masters/options/medicines'),
        names('/masters/options/potencies'),
        names('/masters/options/packings'),
        names('/masters/options/companies'),
        names('/masters/options/groups'),
        names('/masters/options/racks'),
      ]);
      return {
        'medicines': results[0],
        'potencies': results[1],
        'packings': results[2],
        'companies': results[3],
        'groups': results[4],
        'racks': results[5],
      };
    } catch (e) {
      if (kDebugMode) debugPrint('FlutterStockWebApi.loadMasterNames: $e');
      return const {};
    } finally {
      client.close(force: true);
    }
  }

  // ── masters ──────────────────────────────────────────────────────────

  static Future<Map<String, int>> _resolveAllMasterIds({
    required HttpClient client,
    required String base,
    required Map<String, String> cookies,
    required String bearerToken,
    required String medicine,
    String? potency,
    String? packing,
    String? company,
    String? group,
    String? rack,
    required bool createMissing,
    String? rejectName,
  }) async {
    final out = <String, int>{};
    final reject = (rejectName ?? '').trim();

    // One batched options fetch for every master we might need.
    final prefetchPaths = <String>[
      '/masters/options/medicines',
      if ((potency ?? '').trim().isNotEmpty) '/masters/options/potencies',
      if ((packing ?? '').trim().isNotEmpty) '/masters/options/packings',
      if ((company ?? '').trim().isNotEmpty) '/masters/options/companies',
      if ((group ?? '').trim().isNotEmpty) '/masters/options/groups',
      if ((rack ?? '').trim().isNotEmpty) '/masters/options/racks',
    ];
    await _optionsMapForPaths(
      client: client,
      base: base,
      cookies: cookies,
      bearerToken: bearerToken,
      paths: prefetchPaths,
    );

    Future<void> resolve({
      required String key,
      required String optionsPath,
      required String createPath,
      required String? name,
      Map<String, String> Function(String n)? extraCreateFields,
      bool required = false,
    }) async {
      final n = (name ?? '').trim();
      if (n.isEmpty) return;
      // Autofill often dumps the login password into master pickers.
      if (reject.isNotEmpty && _normMaster(n) == _normMaster(reject)) {
        if (kDebugMode) {
          debugPrint(
            'FlutterStockWebApi: skipping $key — name matches login password',
          );
        }
        return;
      }
      final id = await _resolveOrCreateMasterId(
        client: client,
        base: base,
        cookies: cookies,
        bearerToken: bearerToken,
        optionsPath: optionsPath,
        createPath: createPath,
        name: n,
        createMissing: createMissing || required,
        extraCreateFields: extraCreateFields,
      );
      if (id != null && id > 0) {
        out[key] = id;
      } else if (kDebugMode) {
        debugPrint(
          'FlutterStockWebApi: could not resolve $key for "$n"',
        );
      }
    }

    // Medicine first (required), then the rest in parallel.
    await resolve(
      key: 'medicine_id',
      optionsPath: '/masters/options/medicines',
      createPath: '/masters/medicines',
      name: medicine,
      required: true,
      extraCreateFields: (n) => {
        'name': n,
        'can_be_sold': '1',
        'can_be_purchased': '1',
        'is_available': '1',
      },
    );
    await Future.wait([
      resolve(
        key: 'potency_id',
        optionsPath: '/masters/options/potencies',
        createPath: '/masters/potencies',
        name: potency,
      ),
      resolve(
        key: 'packing_id',
        optionsPath: '/masters/options/packings',
        createPath: '/masters/packings',
        name: packing,
      ),
      resolve(
        key: 'company_id',
        optionsPath: '/masters/options/companies',
        createPath: '/masters/companies',
        name: company,
      ),
      resolve(
        key: 'group_id',
        optionsPath: '/masters/options/groups',
        createPath: '/masters/groups',
        name: group,
        // Website form: type is rate|mrp (not product); tax select is required.
        extraCreateFields: (n) => {
          'name': n,
          'type': 'mrp',
          'active_tab': 'group_link',
          'tax': '5',
          'hsn': '',
        },
      ),
      resolve(
        key: 'rack_id',
        optionsPath: '/masters/options/racks',
        createPath: '/masters/racks',
        name: rack,
        extraCreateFields: (n) => {
          'name': n,
          'position': '',
        },
      ),
    ]);
    if (kDebugMode) {
      debugPrint(
        'FlutterStockWebApi: resolved masters '
        'med=${out['medicine_id']} pot=${out['potency_id']} '
        'pack=${out['packing_id']} co=${out['company_id']} '
        'grp=${out['group_id']} rack=${out['rack_id']}',
      );
    }
    return out;
  }

  static String _normMaster(String raw) =>
      raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  static Future<int?> _resolveOrCreateMasterId({
    required HttpClient client,
    required String base,
    required Map<String, String> cookies,
    required String bearerToken,
    required String optionsPath,
    required String createPath,
    required String name,
    required bool createMissing,
    Map<String, String> Function(String n)? extraCreateFields,
  }) async {
    final map = await _optionsMapForPaths(
      client: client,
      base: base,
      cookies: cookies,
      bearerToken: bearerToken,
      paths: [optionsPath],
    );
    final lower = _normMaster(name);
    final cacheKey = '${optionsPath.toLowerCase()}|$lower';
    final cached = map[cacheKey];
    if (cached != null && cached > 0) return cached;

    // Exact / fuzzy match against this path only (no extra HTTP).
    final prefix = '${optionsPath.toLowerCase()}|';
    int? startsWithId;
    int? containsId;
    for (final e in map.entries) {
      if (!e.key.startsWith(prefix) || e.value <= 0) continue;
      final optName = e.key.substring(prefix.length);
      if (optName == lower) {
        map[cacheKey] = e.value;
        return e.value;
      }
      if (startsWithId == null &&
          (optName.startsWith(lower) || lower.startsWith(optName))) {
        startsWithId = e.value;
      }
      if (containsId == null &&
          (optName.contains(lower) || lower.contains(optName)) &&
          lower.length >= 2) {
        containsId = e.value;
      }
    }
    if (startsWithId != null) {
      map[cacheKey] = startsWithId;
      return startsWithId;
    }
    if (containsId != null) {
      map[cacheKey] = containsId;
      return containsId;
    }

    if (!createMissing) return null;

    final created = await _createMaster(
      client: client,
      base: base,
      cookies: cookies,
      bearerToken: bearerToken,
      createPath: createPath,
      name: name,
      extraFields: extraCreateFields?.call(name) ?? {'name': name},
    );
    if (created != null && created > 0) {
      map[cacheKey] = created;
      _cachedOptions = map;
      _cachedOptionsAt = DateTime.now();
      return created;
    }
    return null;
  }

  static Future<int?> _createMaster({
    required HttpClient client,
    required String base,
    required Map<String, String> cookies,
    required String bearerToken,
    required String createPath,
    required String name,
    required Map<String, String> extraFields,
  }) async {
    try {
      final get = await _request(
        client,
        method: 'GET',
        uri: Uri.parse('$base$createPath/create'),
        cookies: cookies,
        bearerToken: bearerToken,
        referer: '$base$createPath',
      );
      final html = await get.transform(utf8.decoder).join();
      _storeCookies(cookies, get.cookies, get.headers);
      final token = _extractCsrf(html) ?? _xsrfFromCookies(cookies);
      if (token == null || token.isEmpty) return null;

      final form = <String, String>{
        '_token': token,
        ...extraFields,
        'name': name.trim(),
      };
      final post = await _request(
        client,
        method: 'POST',
        uri: Uri.parse('$base$createPath'),
        cookies: cookies,
        form: form,
        xsrfToken: _xsrfFromCookies(cookies) ?? token,
        bearerToken: bearerToken,
        followRedirects: false,
        referer: '$base$createPath/create',
      );
      final body = await post.transform(utf8.decoder).join();
      _storeCookies(cookies, post.cookies, post.headers);
      final loc = _locationOf(post, body);
      if (kDebugMode) {
        debugPrint(
          'FlutterStockWebApi.createMaster $createPath "$name" '
          'HTTP ${post.statusCode} loc=$loc',
        );
      }
      if (post.statusCode < 200 || post.statusCode >= 400) return null;

      // Validation failure often 302s back to .../create — do not treat as ok.
      final locLower = (loc ?? '').toLowerCase();
      if (locLower.contains('/create')) {
        if (kDebugMode) {
          debugPrint(
            'FlutterStockWebApi.createMaster rejected (redirect to create) '
            '$createPath "$name"',
          );
        }
        return null;
      }

      final fromLoc = _idFromMasterLocation(loc);
      if (fromLoc != null) {
        // Patch TTL cache instead of wiping (avoids refetching all masters).
        final map = Map<String, int>.from(_cachedOptions ?? const {});
        final optPath = createPath.contains('medicines')
            ? '/masters/options/medicines'
            : createPath.contains('potencies')
                ? '/masters/options/potencies'
                : createPath.contains('packings')
                    ? '/masters/options/packings'
                    : createPath.contains('companies')
                        ? '/masters/options/companies'
                        : createPath.contains('groups')
                            ? '/masters/options/groups'
                            : createPath.contains('racks')
                                ? '/masters/options/racks'
                                : null;
        if (optPath != null) {
          map['${optPath.toLowerCase()}|${_normMaster(name)}'] = fromLoc;
          _cachedOptions = map;
          _cachedOptionsAt = DateTime.now();
        }
        return fromLoc;
      }

      // Re-fetch options and match by name.
      final path = createPath.contains('medicines')
          ? '/masters/options/medicines'
          : createPath.contains('potencies')
              ? '/masters/options/potencies'
              : createPath.contains('packings')
                  ? '/masters/options/packings'
                  : createPath.contains('companies')
                      ? '/masters/options/companies'
                      : createPath.contains('groups')
                          ? '/masters/options/groups'
                          : createPath.contains('racks')
                              ? '/masters/options/racks'
                              : null;
      if (path == null) return null;
      final items = await _fetchOptions(
        client: client,
        base: base,
        cookies: cookies,
        bearerToken: bearerToken,
        path: path,
      );
      final lower = _normMaster(name);
      for (final item in items) {
        if (_normMaster(item.name) == lower && item.id != null) {
          return item.id;
        }
      }
      return null;
    } catch (e) {
      if (kDebugMode) debugPrint('FlutterStockWebApi._createMaster: $e');
      return null;
    }
  }

  /// Fetch only the requested option paths and merge into the TTL cache.
  static Future<Map<String, int>> _optionsMapForPaths({
    required HttpClient client,
    required String base,
    required Map<String, String> cookies,
    required String bearerToken,
    required List<String> paths,
  }) async {
    Future<T> withOptionsLock<T>(Future<T> Function() body) async {
      final gate = Completer<void>();
      final previous = _optionsLock;
      _optionsLock = gate.future;
      await previous;
      try {
        return await body();
      } finally {
        gate.complete();
      }
    }

    final planned = await withOptionsLock(() async {
      final now = DateTime.now();
      final cacheFresh = _cachedOptions != null &&
          _cachedOptionsAt != null &&
          now.difference(_cachedOptionsAt!) < _optionsTtl;
      final map = cacheFresh
          ? Map<String, int>.from(_cachedOptions!)
          : <String, int>{};

      final missing = <String>[];
      for (final path in paths) {
        final prefix = '${path.toLowerCase()}|';
        final hasAny = map.keys.any((k) => k.startsWith(prefix));
        if (!hasAny) missing.add(path);
      }
      if (missing.isEmpty) {
        _cachedOptions = map;
        _cachedOptionsAt ??= now;
      }
      return (map: map, missing: missing, hit: missing.isEmpty);
    });
    if (planned.hit) return planned.map;

    // Fetch outside the lock so parallel master resolves can overlap.
    final chunks = await Future.wait([
      for (final path in planned.missing)
        _fetchOptions(
          client: client,
          base: base,
          cookies: cookies,
          bearerToken: bearerToken,
          path: path,
        ),
    ]);

    return withOptionsLock(() async {
      final map = Map<String, int>.from(_cachedOptions ?? planned.map);
      for (var i = 0; i < planned.missing.length; i++) {
        final path = planned.missing[i];
        final prefix = '${path.toLowerCase()}|';
        for (final item in chunks[i]) {
          if (item.id == null || item.id! <= 0) continue;
          map['$prefix${_normMaster(item.name)}'] = item.id!;
        }
        // Mark path as loaded even when empty so we don't refetch every time.
        if (chunks[i].isEmpty) {
          map['$prefix<__empty__>'] = -1;
        }
      }
      _cachedOptions = map;
      _cachedOptionsAt = DateTime.now();
      return map;
    });
  }

  static Future<List<({int? id, String name})>> _fetchOptions({
    required HttpClient client,
    required String base,
    required Map<String, String> cookies,
    required String bearerToken,
    required String path,
  }) async {
    try {
      final res = await _request(
        client,
        method: 'GET',
        uri: Uri.parse('$base$path'),
        cookies: cookies,
        bearerToken: bearerToken,
        accept: 'application/json',
        followRedirects: false,
      );
      final body = await res.transform(utf8.decoder).join();
      _storeCookies(cookies, res.cookies, res.headers);
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      return FlutterCustomerInvoiceWebApi.parseMasterOptionsJson(body);
    } catch (e) {
      if (kDebugMode) debugPrint('FlutterStockWebApi._fetchOptions $path: $e');
      return const [];
    }
  }

  // ── session / http ───────────────────────────────────────────────────

  static String _base() =>
      AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  static Future<Map<String, String>?> _cookies({
    required HttpClient client,
    required String base,
    required String email,
    required String password,
    required String bearerToken,
  }) async {
    if (email.isEmpty || password.isEmpty) return null;
    final key = '$email|${bearerToken.isNotEmpty}';
    final now = DateTime.now();
    if (_cachedCookies != null &&
        _cachedCookieKey == key &&
        _cachedCookiesAt != null &&
        now.difference(_cachedCookiesAt!) < _cookieTtl) {
      return Map<String, String>.from(_cachedCookies!);
    }

    // Prefer shared invoice-web session when already warmed.
    final warmed = await FlutterCustomerInvoiceWebApi.warmWebsiteSession(
      email: email,
      password: password,
      apiToken: bearerToken.isEmpty ? null : bearerToken,
    );
    // warmWebsiteSession only returns bool; still login ourselves for jar.

    final cookies = <String, String>{};
    final loginGet = await _request(
      client,
      method: 'GET',
      uri: Uri.parse('$base/login'),
      cookies: cookies,
      bearerToken: bearerToken,
    );
    final loginHtml = await loginGet.transform(utf8.decoder).join();
    _storeCookies(cookies, loginGet.cookies, loginGet.headers);
    final loginToken = _extractCsrf(loginHtml) ?? _xsrfFromCookies(cookies);
    if (loginToken == null || loginToken.isEmpty) return null;

    final loginPost = await _request(
      client,
      method: 'POST',
      uri: Uri.parse('$base/login'),
      cookies: cookies,
      form: {
        '_token': loginToken,
        'email': email,
        'login': email,
        'password': password,
      },
      xsrfToken: _xsrfFromCookies(cookies) ?? loginToken,
      bearerToken: bearerToken,
      followRedirects: false,
      referer: '$base/login',
    );
    final loginBody = await loginPost.transform(utf8.decoder).join();
    _storeCookies(cookies, loginPost.cookies, loginPost.headers);
    final loginLoc = _locationOf(loginPost, loginBody);
    final loggedIn = !_isLoginRedirect(loginPost.statusCode, loginLoc, loginBody) &&
        ((loginLoc != null &&
                loginLoc.isNotEmpty &&
                !loginLoc.toLowerCase().contains('/login')) ||
            (loginPost.statusCode >= 200 &&
                loginPost.statusCode < 400 &&
                cookies.containsKey('laravel_session')));
    if (!loggedIn) {
      if (kDebugMode) {
        debugPrint(
          'FlutterStockWebApi: login failed HTTP ${loginPost.statusCode} '
          'loc=$loginLoc warmed=$warmed',
        );
      }
      return null;
    }
    if (loginLoc != null &&
        loginLoc.isNotEmpty &&
        !loginLoc.toLowerCase().contains('/login')) {
      final next = loginLoc.startsWith('http')
          ? Uri.parse(loginLoc)
          : Uri.parse('$base${loginLoc.startsWith('/') ? '' : '/'}$loginLoc');
      final land = await _request(
        client,
        method: 'GET',
        uri: next,
        cookies: cookies,
        bearerToken: bearerToken,
        followRedirects: false,
      );
      await land.drain();
      _storeCookies(cookies, land.cookies, land.headers);
    }

    _cachedCookies = Map<String, String>.from(cookies);
    _cachedCookieKey = key;
    _cachedCookiesAt = DateTime.now();
    return cookies;
  }

  static Future<HttpClientResponse> _request(
    HttpClient client, {
    required String method,
    required Uri uri,
    required Map<String, String> cookies,
    Map<String, String>? form,
    String? xsrfToken,
    String? bearerToken,
    String? referer,
    bool followRedirects = false,
    String? accept,
  }) async {
    final req = await client.openUrl(method, uri);
    req.followRedirects = followRedirects;
    req.maxRedirects = 5;
    req.headers.set(
      HttpHeaders.acceptHeader,
      (accept != null && accept.trim().isNotEmpty)
          ? accept.trim()
          : 'text/html,application/xhtml+xml',
    );
    req.headers.set(HttpHeaders.userAgentHeader, SessionHelper.jsonUserAgent);
    if (referer != null && referer.isNotEmpty) {
      req.headers.set('Referer', referer);
    }
    final token = (bearerToken ?? '').trim();
    if (token.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    final xsrf = (xsrfToken ?? _xsrfFromCookies(cookies) ?? '').trim();
    if (xsrf.isNotEmpty) {
      req.headers.set('X-XSRF-TOKEN', xsrf);
      req.headers.set('X-CSRF-TOKEN', xsrf);
    }
    if (cookies.isNotEmpty) {
      req.headers.set(
        HttpHeaders.cookieHeader,
        cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
      );
    }
    if (form != null) {
      final body = form.entries
          .map(
            (e) =>
                '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
          )
          .join('&');
      final bytes = utf8.encode(body);
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/x-www-form-urlencoded',
      );
      req.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
      req.add(bytes);
    }
    return req.close().timeout(const Duration(seconds: 45));
  }

  static void _storeCookies(
    Map<String, String> jar,
    List<Cookie> responseCookies,
    HttpHeaders headers,
  ) {
    for (final c in responseCookies) {
      if (c.name.isEmpty) continue;
      if (c.expires != null && c.expires!.isBefore(DateTime.now())) {
        jar.remove(c.name);
        continue;
      }
      jar[c.name] = c.value;
    }
    final raw = headers[HttpHeaders.setCookieHeader];
    if (raw == null) return;
    for (final line in raw) {
      final part = line.split(';').first;
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final name = part.substring(0, eq).trim();
      final value = part.substring(eq + 1).trim();
      if (name.isNotEmpty) jar[name] = value;
    }
  }

  static String? _extractCsrf(String html) {
    return RegExp(
      r'name="_token"\s+value="([^"]+)"',
      caseSensitive: false,
    ).firstMatch(html)?.group(1);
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

  static String? _locationOf(HttpClientResponse res, String body) {
    final header = res.headers.value(HttpHeaders.locationHeader);
    if (header != null && header.trim().isNotEmpty) return header.trim();
    final meta = RegExp(
      r'''http-equiv=["']refresh["'][^>]*url=['"]?([^'"\s>]+)''',
      caseSensitive: false,
    ).firstMatch(body);
    return meta?.group(1)?.trim();
  }

  static bool _isLoginRedirect(int statusCode, String? location, String body) {
    final loc = (location ?? '').toLowerCase();
    if (loc.contains('/login')) return true;
    final lower = body.toLowerCase();
    if (lower.contains('redirecting to') && lower.contains('/login')) {
      return true;
    }
    if (statusCode == 401 || statusCode == 419) return true;
    return false;
  }

  static bool _looksLikeValidationError(String body) {
    final lower = body.toLowerCase();
    return lower.contains('is-invalid') ||
        lower.contains('alert-danger') ||
        lower.contains('the given data was invalid');
  }

  /// Only `/stock/entries/{id}` — never `/stock/stock-ins/{id}` (doc id).
  static int? _entryIdFromEntriesLocation(String? loc) {
    if (loc == null || loc.isEmpty) return null;
    final m = RegExp(r'/stock/entries/(\d+)').firstMatch(loc);
    return m == null ? null : int.tryParse(m.group(1) ?? '');
  }

  static int? _idFromMasterLocation(String? loc) {
    if (loc == null || loc.isEmpty) return null;
    final m = RegExp(r'/masters/[^/]+/(\d+)').firstMatch(loc);
    return m == null ? null : int.tryParse(m.group(1) ?? '');
  }

  static Map<String, String> _extractFormDefaults(String html) {
    final out = <String, String>{};
    for (final m in RegExp(
      r'''<input\b[^>]*\bname=["']([^"']+)["'][^>]*>''',
      caseSensitive: false,
    ).allMatches(html)) {
      final tag = m.group(0) ?? '';
      final name = m.group(1) ?? '';
      if (name.isEmpty || name == '_token' || name == '_method') continue;
      final value = RegExp(
        r'''\bvalue=["']([^"']*)["']''',
        caseSensitive: false,
      ).firstMatch(tag)?.group(1);
      if (value != null) out[name] = value;
    }
    for (final m in RegExp(
      r'''<select\b[^>]*\bname=["']([^"']+)["'][^>]*>([\s\S]*?)</select>''',
      caseSensitive: false,
    ).allMatches(html)) {
      final name = m.group(1) ?? '';
      final inner = m.group(2) ?? '';
      final selected = RegExp(
        r'''<option\b([^>]*\bselected\b[^>]*)>''',
        caseSensitive: false,
      ).firstMatch(inner);
      if (selected == null) continue;
      final value = RegExp(
        r'''\bvalue=["']([^"']*)["']''',
        caseSensitive: false,
      ).firstMatch(selected.group(1) ?? '')?.group(1);
      if (value != null) out[name] = value;
    }
    return out;
  }

  static String _idOrEmpty(int? id) =>
      (id == null || id <= 0) ? '' : '$id';

  static String _numStr(double v) {
    if (v == v.roundToDouble()) return v.toInt().toString();
    return v.toString();
  }

  /// Edit form `mfd_date` expects MM/YYYY (or blank).
  static String? _mfdForEdit(String? displayOrApi) {
    final api = StockDateParser.toApiDate(displayOrApi);
    if (api == null || api.isEmpty) return null;
    final parts = api.split('-');
    if (parts.length < 2) return null;
    return '${parts[1]}/${parts[0]}';
  }

  /// Stock-in form accepts free text; prefer d/m/yyyy.
  static String _mfdForStockIn(String? displayOrApi) {
    final api = StockDateParser.toApiDate(displayOrApi);
    if (api == null || api.isEmpty) return '';
    final parts = api.split('-');
    if (parts.length != 3) return '';
    final y = int.tryParse(parts[0]) ?? 0;
    final m = int.tryParse(parts[1]) ?? 0;
    final d = int.tryParse(parts[2]) ?? 1;
    if (y <= 0 || m <= 0) return '';
    return '$d/$m/$y';
  }

  static String _expForForm(String? displayOrApi) {
    return StockDateParser.toApiDate(displayOrApi) ?? '';
  }

  static String? _emptyToNull(String? v) {
    final t = (v ?? '').trim();
    return t.isEmpty ? null : t;
  }
}

extension on Map<String, String> {
  int? intVal(String key) => int.tryParse((this[key] ?? '').trim());
  double? doubleVal(String key) => double.tryParse((this[key] ?? '').trim());
}
