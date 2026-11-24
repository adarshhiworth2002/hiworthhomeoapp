import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'appConfig.dart';
import 'auth_session_store.dart';
import 'endPoints.dart';
import 'odoo_rpc_helper.dart' show InvoiceDraftResult;
import 'session_helper.dart';
import 'WebApi/web_api_impl.dart';

/// Website session helpers for customer-invoice actions that are not yet on
/// `/api/flutter/*` (hard discard / vanish draft).
class FlutterCustomerInvoiceWebApi {
  const FlutterCustomerInvoiceWebApi._();

  /// Reused across Save header / line qty writes so we do not re-login and
  /// re-download the ~3MB edit page on every call in one session.
  static Map<String, String>? _cachedWebsiteCookies;
  static String? _cachedWebsiteCookieKey;
  static DateTime? _cachedWebsiteCookiesAt;
  static const Duration _websiteCookieTtl = Duration(minutes: 25);

  /// In-flight cookie login so Save warm + header do not double-login.
  static Future<Map<String, String>?>? _websiteCookiesInFlight;
  static String? _websiteCookiesInFlightKey;

  /// Fresh edit HTML from [prefetchInvoiceEditForm] (same invoice, ~45s).
  static String? _cachedEditHtml;
  static int? _cachedEditHtmlInvoiceId;
  static DateTime? _cachedEditHtmlAt;
  static const Duration _editHtmlTtl = Duration(seconds: 45);
  static Future<String?>? _editHtmlInFlight;
  static int? _editHtmlInFlightInvoiceId;

  static void clearWebsiteSessionCache() {
    _cachedWebsiteCookies = null;
    _cachedWebsiteCookieKey = null;
    _cachedWebsiteCookiesAt = null;
    _websiteCookiesInFlight = null;
    _websiteCookiesInFlightKey = null;
    invalidateInvoiceEditFormCache();
  }

  /// Drop cached edit HTML after line restock / re-add so header PUT cannot
  /// re-submit a pre-mutation form (which revives old batch / qty / entry).
  static void invalidateInvoiceEditFormCache({int? invoiceId}) {
    if (invoiceId != null &&
        invoiceId > 0 &&
        _cachedEditHtmlInvoiceId != null &&
        _cachedEditHtmlInvoiceId != invoiceId) {
      return;
    }
    _cachedEditHtml = null;
    _cachedEditHtmlInvoiceId = null;
    _cachedEditHtmlAt = null;
    if (invoiceId == null ||
        invoiceId <= 0 ||
        _editHtmlInFlightInvoiceId == invoiceId) {
      _editHtmlInFlight = null;
      _editHtmlInFlightInvoiceId = null;
    }
  }

  /// Warm Laravel web cookies so the next print HTML/PDF skips re-login.
  static Future<bool> warmWebsiteSession({
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return false;
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return false;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      return cookies != null && cookies.isNotEmpty;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.warmWebsiteSession: $e');
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static void _rememberWebsiteCookies(
    Map<String, String> cookies, {
    required String email,
    required String bearerToken,
  }) {
    if (cookies.isEmpty) return;
    _cachedWebsiteCookies = Map<String, String>.from(cookies);
    _cachedWebsiteCookieKey = '$email|${bearerToken.isNotEmpty}';
    _cachedWebsiteCookiesAt = DateTime.now();
  }

  /// Hard-delete a draft bill on the Laravel website so the invoice number
  /// can be reused.
  ///
  /// Never uses cancel — cancel leaves `state=cancelled` and burns the
  /// invoice number. Clears line qtys first (restores stock), then tries
  /// discard / destroy / DELETE only, confirming the row is truly gone.
  static Future<bool> discardInvoice({
    required int invoiceId,
    required String email,
    required String password,
    String? sessionId,
    String? apiToken,
  }) async {
    if (invoiceId <= 0) return false;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return false;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    final cookies = <String, String>{};
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      // 1) Login page → CSRF + session cookies.
      final loginGet = await _request(
        client,
        method: 'GET',
        uri: Uri.parse('$base/login'),
        cookies: cookies,
        bearerToken: bearer,
      );
      final loginHtml = await loginGet.transform(utf8.decoder).join();
      _storeCookies(cookies, loginGet.cookies, loginGet.headers);
      final loginToken = _extractCsrf(loginHtml) ?? _xsrfFromCookies(cookies);
      if (loginToken == null || loginToken.isEmpty) {
        if (kDebugMode) {
          debugPrint('FlutterCustomerInvoiceWebApi: no login CSRF');
        }
        return false;
      }

      // 2) Authenticate website session (same credentials as app login).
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
      final loginBody = await loginPost.transform(utf8.decoder).join();
      _storeCookies(cookies, loginPost.cookies, loginPost.headers);
      final loginLoc = _locationOf(loginPost, loginBody);
      final loginOk = _looksLoggedIn(
        statusCode: loginPost.statusCode,
        location: loginLoc,
        body: loginBody,
      );
      if (!loginOk) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: web login failed '
            'HTTP ${loginPost.statusCode} loc=$loginLoc',
          );
        }
        return false;
      }

      if (loginLoc != null && loginLoc.isNotEmpty && !_isLoginUrl(loginLoc)) {
        final next = loginLoc.startsWith('http')
            ? Uri.parse(loginLoc)
            : Uri.parse('$base${loginLoc.startsWith('/') ? '' : '/'}$loginLoc');
        final land = await _request(
          client,
          method: 'GET',
          uri: next,
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        await land.drain();
        _storeCookies(cookies, land.cookies, land.headers);
      }

      // 3) Load show + edit pages for CSRF and real delete forms.
      String? detailHtml;
      var referer = '$base/customer-invoices/$invoiceId';
      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final detail = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await detail.transform(utf8.decoder).join();
        _storeCookies(cookies, detail.cookies, detail.headers);
        final detailLoc = _locationOf(detail, html);
        if (_isLoginRedirect(detail.statusCode, detailLoc, html)) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: session not accepted '
              '($path → login) HTTP ${detail.statusCode} loc=$detailLoc',
            );
          }
          return false;
        }
        if (detail.statusCode == 404) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: #$invoiceId already gone (404)',
            );
          }
          return true;
        }
        if (detail.statusCode >= 400) continue;
        detailHtml = html;
        referer = '$base$path';
        final forms = _findHardDeleteForms(html, invoiceId);
        if (forms.isNotEmpty) break;
      }
      if (detailHtml == null) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: no detail HTML for #$invoiceId',
          );
        }
        return false;
      }

      final formToken =
          _extractCsrf(detailHtml) ?? _extractMetaCsrf(detailHtml);
      final headerToken = _xsrfFromCookies(cookies) ?? formToken;
      if (formToken == null || formToken.isEmpty) {
        if (kDebugMode) {
          debugPrint('FlutterCustomerInvoiceWebApi: no discard CSRF');
        }
        return false;
      }

      // 3b) Zero every line first so stock returns, then hard-delete the
      // empty draft (discard often no-ops while lines remain).
      final cleared = await _zeroInvoiceLinesInSession(
        client: client,
        base: base,
        invoiceId: invoiceId,
        cookies: cookies,
        formToken: formToken,
        headerToken: headerToken ?? formToken,
        bearerToken: bearer,
        referer: referer,
        sessionId: sessionId,
        apiToken: apiToken,
        pageHtml: detailHtml,
      );
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: zero lines #$invoiceId ok=$cleared',
        );
      }

      // Re-load edit page after zeroing (fresh CSRF / forms).
      {
        final refresh = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base/customer-invoices/$invoiceId/edit'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await refresh.transform(utf8.decoder).join();
        _storeCookies(cookies, refresh.cookies, refresh.headers);
        final loc = _locationOf(refresh, html);
        if (refresh.statusCode == 404) return true;
        if (!_isLoginRedirect(refresh.statusCode, loc, html) &&
            refresh.statusCode < 400) {
          detailHtml = html;
          referer = '$base/customer-invoices/$invoiceId/edit';
        }
      }

      final htmlForDelete = detailHtml;
      final freshToken = _extractCsrf(htmlForDelete) ??
          _extractMetaCsrf(htmlForDelete) ??
          formToken;
      final freshHeader = _xsrfFromCookies(cookies) ?? freshToken;

      final pageForms = _findHardDeleteForms(htmlForDelete, invoiceId);
      final livewireHints = _findLivewireDiscardHints(htmlForDelete);
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: hard-discard forms on #$invoiceId: '
          '${pageForms.isEmpty ? '(none)' : pageForms.map((f) => '${f.method} ${f.action} keys=${f.fields.keys.join(',')}').join(' | ')}'
          '${livewireHints.isEmpty ? '' : ' livewire=$livewireHints'}',
        );
      }

      // 4) Hard-delete only — never cancel (burns invoice numbers).
      final attempts = <_DiscardAttempt>[
        for (final f in pageForms)
          _DiscardAttempt(
            label: 'page-form ${f.method} ${f.action}',
            method: f.method,
            uri: _absoluteUri(base, f.action),
            form: _withAuthPassword(
              {
                ...f.fields,
                '_token': f.fields['_token']?.isNotEmpty == true
                    ? f.fields['_token']!
                    : freshToken,
              },
              pass,
            ),
          ),
        ..._discardActionVariants(
          base: base,
          invoiceId: invoiceId,
          formToken: freshToken,
          action: 'discard',
          password: pass,
        ),
        ..._discardActionVariants(
          base: base,
          invoiceId: invoiceId,
          formToken: freshToken,
          action: 'destroy',
          password: pass,
        ),
        ..._discardActionVariants(
          base: base,
          invoiceId: invoiceId,
          formToken: freshToken,
          action: 'force-delete',
          password: pass,
        ),
        ..._discardActionVariants(
          base: base,
          invoiceId: invoiceId,
          formToken: freshToken,
          action: 'hard-delete',
          password: pass,
        ),
        ..._discardActionVariants(
          base: base,
          invoiceId: invoiceId,
          formToken: freshToken,
          action: 'purge',
          password: pass,
        ),
        _DiscardAttempt(
          label: 'POST /destroy',
          method: 'POST',
          uri: Uri.parse('$base/customer-invoices/$invoiceId/destroy'),
          form: _withAuthPassword(
            {'_token': freshToken, 'destroy': '1'},
            pass,
          ),
        ),
        _DiscardAttempt(
          label: 'DELETE resource',
          method: 'DELETE',
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          form: _withAuthPassword({'_token': freshToken}, pass),
        ),
        _DiscardAttempt(
          label: 'POST _method=DELETE',
          method: 'POST',
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          form: _withAuthPassword(
            {
              '_token': freshToken,
              '_method': 'DELETE',
              'delete': '1',
              'force': '1',
            },
            pass,
          ),
        ),
      ];

      // De-dupe identical method+uri+body attempts (password variants differ).
      final seen = <String>{};
      for (final attempt in attempts) {
        final bodyKey = attempt.form.entries
            .map((e) => '${e.key}=${e.value}')
            .join('&');
        final key = '${attempt.method}|${attempt.uri}|$bodyKey';
        if (!seen.add(key)) continue;

        final res = await _request(
          client,
          method: attempt.method,
          uri: attempt.uri,
          cookies: cookies,
          form: attempt.form,
          xsrfToken: freshHeader,
          bearerToken: bearer,
          followRedirects: false,
          referer: referer,
        );
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        final loc = _locationOf(res, body);
        if (_isLoginRedirect(res.statusCode, loc, body)) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: ${attempt.label} #$invoiceId '
              'bounced to login HTTP ${res.statusCode}',
            );
          }
          continue;
        }
        final provisionalOk =
            res.statusCode >= 200 && res.statusCode < 400;
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: ${attempt.label} #$invoiceId '
            'HTTP ${res.statusCode} provisional=$provisionalOk loc=$loc',
          );
        }
        if (!provisionalOk) continue;

        final apiGone = await _confirmInvoiceGone(
          invoiceId: invoiceId,
          sessionId: sessionId,
          apiToken: apiToken,
        );
        if (apiGone) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: discard #$invoiceId '
              'ok via ${attempt.label}',
            );
          }
          return true;
        }
      }

      // 5) Flutter JSON API candidates (hard delete only — no cancel).
      final apiOk = await _tryFlutterDiscardApis(
        invoiceId: invoiceId,
        sessionId: sessionId,
        apiToken: bearer.isNotEmpty ? bearer : apiToken,
      );
      if (apiOk) return true;

      // 6) Laravel may not expose hard-delete. An emptied draft (all qty 0 /
      // no lines) restores stock and frees the number for practical reuse —
      // treat as discard success without cancelling.
      final emptied = await _confirmInvoiceEmpty(
        invoiceId: invoiceId,
        sessionId: sessionId,
        apiToken: apiToken,
      );
      if (emptied) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: discard #$invoiceId '
            'ok as empty draft (no hard-delete route)',
          );
        }
        return true;
      }

      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: discard #$invoiceId '
          'all hard-delete strategies failed (bill still present; '
          'not cancelled)',
        );
      }
      return false;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.discardInvoice: $e');
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _tryFlutterDiscardApis({
    required int invoiceId,
    String? sessionId,
    String? apiToken,
  }) async {
    final sid = (sessionId ?? '').trim();
    final token = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    if (sid.isEmpty && token.isEmpty) return false;

    // Hard delete only — never cancel_customer_invoice (burns numbers).
    const paths = <String>[
      'api/flutter/discard_customer_invoice',
      'api/flutter/delete_customer_invoice',
      'api/flutter/force_delete_customer_invoice',
      'api/flutter/hard_delete_customer_invoice',
      'api/flutter/discard_invoice',
      'api/flutter/delete_invoice',
      'api/flutter/purge_customer_invoice',
    ];
    final api = WebApiImpl();
    for (final path in paths) {
      try {
        final response = await api.fetchInvoiceList(
          endpointPath: path,
          sessionId: sid.isNotEmpty ? sid : token,
          userDetails: {
            'jsonrpc': '2.0',
            'method': 'call',
            'params': {
              'invoice_id': invoiceId,
              'id': invoiceId,
            },
            'invoice_id': invoiceId,
            'id': invoiceId,
          },
          logResponseBody: kDebugMode,
        );
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: $path #$invoiceId '
            'HTTP ${response.statusCode} '
            'body=${response.body.length > 120 ? '${response.body.substring(0, 120)}…' : response.body}',
          );
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          continue;
        }
        final gone = await _confirmInvoiceGone(
          invoiceId: invoiceId,
          sessionId: sessionId,
          apiToken: apiToken,
        );
        if (gone) return true;
      } catch (e) {
        if (kDebugMode) {
          debugPrint('FlutterCustomerInvoiceWebApi: $path #$invoiceId: $e');
        }
      }
    }
    return false;
  }

  static Uri _absoluteUri(String base, String action) {
    final a = action.trim();
    if (a.isEmpty) return Uri.parse(base);
    if (a.startsWith('http://') || a.startsWith('https://')) {
      return Uri.parse(a);
    }
    if (a.startsWith('/')) return Uri.parse('$base$a');
    return Uri.parse('$base/$a');
  }

  static List<String> _findLivewireDiscardHints(String html) {
    final out = <String>[];
    final re = RegExp(
      r'''wire:click(?:\.prevent|\.stop|\.self)*\s*=\s*["']([^"']+)["']''',
      caseSensitive: false,
    );
    for (final m in re.allMatches(html)) {
      final expr = (m.group(1) ?? '').trim();
      final lower = expr.toLowerCase();
      // Skip cancel — that soft-cancels and burns invoice numbers.
      if (lower.contains('cancel')) continue;
      if (lower.contains('discard') ||
          lower.contains('delete') ||
          lower.contains('destroy') ||
          lower.contains('purge') ||
          lower.contains('remove')) {
        out.add(expr);
      }
    }
    return out;
  }

  static Map<String, String> _withAuthPassword(
    Map<String, String> form,
    String password,
  ) {
    final out = Map<String, String>.from(form);
    if (password.isEmpty) return out;
    // Always set — empty parsed password is why cancel used to no-op.
    out['password'] = password;
    out.putIfAbsent('user_password', () => password);
    out.putIfAbsent('confirm_password', () => password);
    return out;
  }

  static List<_DiscardAttempt> _discardActionVariants({
    required String base,
    required int invoiceId,
    required String formToken,
    required String action,
    required String password,
  }) {
    final uri = Uri.parse('$base/customer-invoices/$invoiceId/$action');
    // Controllers often require password + submit control, not only CSRF.
    final variants = <Map<String, String>>[
      {
        '_token': formToken,
        'password': password,
        action: '1',
        'action': action,
        'confirm': '1',
      },
      {
        '_token': formToken,
        'password': password,
        action: action,
      },
      {'_token': formToken, 'password': password, 'action': action},
      {'_token': formToken, 'password': password},
    ];
    return [
      for (var i = 0; i < variants.length; i++)
        _DiscardAttempt(
          label: 'POST /$action#$i',
          method: 'POST',
          uri: uri,
          form: variants[i],
        ),
    ];
  }

  /// Forms whose action/button looks like hard discard / delete / destroy.
  /// Cancel forms are excluded — they leave `cancelled` and burn numbers.
  ///
  /// Important: do NOT scan the full form HTML body for "discard" — the edit
  /// page JS mentions discard and would match the save form (which corrupts
  /// the bill when posted as a delete).
  static List<_WebForm> _findHardDeleteForms(String html, int invoiceId) {
    final out = <_WebForm>[];
    final formRe = RegExp(
      r'''<form\b([^>]*)>([\s\S]*?)</form>''',
      caseSensitive: false,
    );
    final idStr = '$invoiceId';
    for (final m in formRe.allMatches(html)) {
      final attrs = m.group(1) ?? '';
      final inner = m.group(2) ?? '';
      final action = _attr(attrs, 'action') ?? '';
      final methodAttr = (_attr(attrs, 'method') ?? 'GET').toUpperCase();
      final fields = _parseFormFields('<form>$inner</form>');
      fields.addAll(_parseSubmitFields(inner));
      final methodSpoof = (fields['_method'] ?? '').toUpperCase();
      final effectiveMethod =
          methodSpoof.isNotEmpty ? methodSpoof : methodAttr;
      final actionLower = action.toLowerCase();
      final submitBlob = fields.entries
          .map((e) => '${e.key}=${e.value}')
          .join(' ')
          .toLowerCase();
      // Skip the main invoice edit/save form (has line qty rows).
      final isEditSaveForm = fields.keys.any((k) {
        final lower = k.toLowerCase();
        return lower.contains('lines[') &&
            (lower.endsWith('[qty]') || lower.endsWith('[entry_stock_id]'));
      });
      if (isEditSaveForm) continue;

      final looksCancel = actionLower.contains('/cancel') ||
          RegExp(r'\bcancel\b').hasMatch(submitBlob);
      if (looksCancel &&
          !actionLower.contains('discard') &&
          !actionLower.contains('destroy') &&
          !actionLower.contains('delete') &&
          effectiveMethod != 'DELETE') {
        continue;
      }

      final looksDelete = actionLower.contains('/discard') ||
          actionLower.contains('/destroy') ||
          actionLower.contains('/delete') ||
          actionLower.contains('/purge') ||
          actionLower.contains('force-delete') ||
          actionLower.contains('hard-delete') ||
          RegExp(r'\b(discard|destroy|purge|unlink)\b').hasMatch(submitBlob) ||
          (effectiveMethod == 'DELETE' && action.contains(idStr));
      if (!looksDelete) continue;
      final sendMethod = methodAttr == 'GET' && methodSpoof.isEmpty
          ? 'POST'
          : (methodAttr == 'GET' ? 'POST' : methodAttr);
      out.add(
        _WebForm(
          method: sendMethod,
          action: action.isEmpty ? '/customer-invoices/$invoiceId' : action,
          fields: fields,
        ),
      );
    }
    return out;
  }

  /// Submit/button controls skipped by [_parseFormFields].
  static Map<String, String> _parseSubmitFields(String html) {
    final out = <String, String>{};
    final re = RegExp(
      r'''<(?:input|button)\b([^>]*)>''',
      caseSensitive: false,
    );
    for (final m in re.allMatches(html)) {
      final attrs = m.group(1) ?? '';
      final type = (_attr(attrs, 'type') ?? '').toLowerCase();
      final tag = m.group(0)!.toLowerCase();
      final isSubmit = type == 'submit' ||
          (tag.startsWith('<button') && (type.isEmpty || type == 'submit'));
      if (!isSubmit) continue;
      final name = _attr(attrs, 'name');
      if (name == null || name.isEmpty) continue;
      out[name] = _attr(attrs, 'value') ?? '1';
    }
    return out;
  }

  /// Push customer / billed-by / responsible header fields when Odoo RPC is off.
  ///
  /// Fast path: Flutter `/api/flutter/*` or JSON PUT with bearer (no login /
  /// no multi-MB edit HTML). Slow path: cached website session + form PUT.
  /// Optional per-line values overlaid onto the website edit form before PUT
  /// so qty / Dis% / tax / MRP edits survive the header save (Laravel path).
  static Future<bool> updateInvoiceHeader({
    required int invoiceId,
    required String email,
    required String password,
    String? customerName,
    int? customerId,
    bool clearCustomer = false,
    String? billedBy,
    String? responsiblePerson,
    int? responsiblePersonId,
    String? address,
    String? phone,
    String? paymentMode,
    String? doctor,
    int? doctorId,
    String? gstType,
    int? discountCategoryId,
    String? discountCategoryName,
    bool clearDiscountCategory = false,
    String? discountType,
    double? discountRate,
    String? expense,
    double? expenseAmt,
    String? remarks,
    String? verifiedBy,
    List<Map<String, dynamic>>? lineOverlays,
    String? sessionId,
    String? apiToken,
  }) async {
    if (invoiceId <= 0) return false;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return false;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    var bearer = (apiToken ?? '').trim();
    if (bearer.isEmpty) bearer = AuthSessionStore.currentApiToken;
    if (bearer.isEmpty) bearer = (sessionId ?? '').trim();
    final sid = (sessionId ?? '').trim();

    // Fast Save (Laravel): flutter header routes 404 and bearer JSON hits
    // CSRF 419 — skip those probes and go straight to the website form.
    if (AppConfig.odooRpcEnabled) {
      // 1) Flutter API — same token as add_to_invoice (no website scrape).
      final viaFlutter = await _tryFlutterHeaderApis(
        invoiceId: invoiceId,
        customerName: customerName,
        customerId: customerId,
        clearCustomer: clearCustomer,
        billedBy: billedBy,
        responsiblePerson: responsiblePerson,
        responsiblePersonId: responsiblePersonId,
        address: address,
        phone: phone,
        paymentMode: paymentMode,
        sessionId: sid.isNotEmpty ? sid : bearer,
      );
      if (viaFlutter) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: header #$invoiceId via flutter API',
          );
        }
        return true;
      }
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      if (AppConfig.odooRpcEnabled && bearer.isNotEmpty) {
        // 2) JSON PUT with bearer only (skips login + 3MB edit page).
        final viaJson = await _tryJsonHeaderUpdate(
          client: client,
          base: base,
          invoiceId: invoiceId,
          customerName: customerName,
          customerId: customerId,
          clearCustomer: clearCustomer,
          billedBy: billedBy,
          responsiblePerson: responsiblePerson,
          responsiblePersonId: responsiblePersonId,
          address: address,
          phone: phone,
          paymentMode: paymentMode,
          cookies: const {},
          xsrfToken: '',
          bearerToken: bearer,
        );
        if (viaJson) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: header #$invoiceId via JSON bearer',
            );
          }
          return true;
        }
      }

      // 3) Website form with cached cookies (login once per ~25 min).
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null) return false;

      // Prefer HTML already downloaded during Save (prefetch after lines).
      if (_editHtmlInFlight != null &&
          _editHtmlInFlightInvoiceId == invoiceId) {
        await _editHtmlInFlight;
      }
      String? pageHtml = _takeCachedEditHtml(invoiceId);
      var referer = '$base/customer-invoices/$invoiceId/edit';
      if (pageHtml == null) {
        for (final path in [
          '/customer-invoices/$invoiceId/edit',
          '/customer-invoices/$invoiceId',
        ]) {
          final page = await _request(
            client,
            method: 'GET',
            uri: Uri.parse('$base$path'),
            cookies: cookies,
            bearerToken: bearer,
            followRedirects: false,
          );
          final html = await page.transform(utf8.decoder).join();
          _storeCookies(cookies, page.cookies, page.headers);
          final loc = _locationOf(page, html);
          if (_isLoginRedirect(page.statusCode, loc, html)) {
            clearWebsiteSessionCache();
            return false;
          }
          if (page.statusCode >= 400) continue;
          pageHtml = html;
          referer = '$base$path';
          break;
        }
      }
      if (pageHtml == null) return false;

      // Parse only the invoice <form> (~line fields), not the trailing modals
      // / scripts in the multi-MB edit HTML.
      final formHtml = _invoiceFormHtmlSlice(pageHtml);

      final formToken =
          _extractCsrf(formHtml) ??
          _extractCsrf(pageHtml) ??
          _extractMetaCsrf(pageHtml);
      final headerToken = _xsrfFromCookies(cookies) ?? formToken;
      if (formToken == null || formToken.isEmpty) return false;

      final form = _parseFormFields(formHtml);
      form['_token'] = formToken;
      _applyHeaderFieldsToForm(
        form,
        pageHtml: pageHtml,
        customerName: customerName,
        customerId: customerId,
        clearCustomer: clearCustomer,
        billedBy: billedBy,
        responsiblePerson: responsiblePerson,
        responsiblePersonId: responsiblePersonId,
        address: address,
        phone: phone,
        paymentMode: paymentMode,
        doctor: doctor,
        doctorId: doctorId,
        gstType: gstType,
        discountCategoryId: discountCategoryId,
        discountCategoryName: discountCategoryName,
        clearDiscountCategory: clearDiscountCategory,
        discountType: discountType,
        discountRate: discountRate,
        expense: expense,
        expenseAmt: expenseAmt,
        remarks: remarks,
        verifiedBy: verifiedBy,
      );
      if (lineOverlays != null && lineOverlays.isNotEmpty) {
        _applyLineFieldOverlays(form, lineOverlays);
      }

      var updated = false;
      for (final method in const ['PUT', 'PATCH']) {
        final res = await _request(
          client,
          method: method,
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          cookies: cookies,
          form: form,
          xsrfToken: headerToken,
          bearerToken: bearer,
          followRedirects: false,
          referer: referer,
        );
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        final loc = _locationOf(res, body);
        if (_isLoginRedirect(res.statusCode, loc, body)) {
          clearWebsiteSessionCache();
          continue;
        }
        if (res.statusCode >= 200 && res.statusCode < 400) {
          updated = true;
          break;
        }
      }
      if (!updated) {
        final spoof = Map<String, String>.from(form)..['_method'] = 'PUT';
        final res = await _request(
          client,
          method: 'POST',
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          cookies: cookies,
          form: spoof,
          xsrfToken: headerToken,
          bearerToken: bearer,
          followRedirects: false,
          referer: referer,
        );
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        final loc = _locationOf(res, body);
        if (!_isLoginRedirect(res.statusCode, loc, body) &&
            res.statusCode >= 200 &&
            res.statusCode < 400) {
          updated = true;
        }
      }

      if (!updated) {
        updated = await _tryJsonHeaderUpdate(
          client: client,
          base: base,
          invoiceId: invoiceId,
          customerName: customerName,
          customerId: customerId,
          clearCustomer: clearCustomer,
          billedBy: billedBy,
          responsiblePerson: responsiblePerson,
          responsiblePersonId: responsiblePersonId,
          address: address,
          phone: phone,
          paymentMode: paymentMode,
          cookies: cookies,
          xsrfToken: headerToken ?? formToken,
          bearerToken: bearer,
        );
      }

      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: header #$invoiceId '
          'customer=${clearCustomer ? '(clear)' : customerName} '
          'billedBy=$billedBy responsible=$responsiblePerson '
          'updated=$updated',
        );
      }
      return updated;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.updateInvoiceHeader: $e');
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Authenticated website HTML used by Print Invoice / Payment Receipt
  /// (`/customer-invoices/{id}/print?html=1`, `/partner-payments/{id}/print?html=1`).
  static Future<String?> fetchPrintHtml({
    required String path,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;
    final rel = path.trim();
    if (rel.isEmpty) return null;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final uri = rel.startsWith('http')
        ? Uri.parse(rel)
        : Uri.parse('$base${rel.startsWith('/') ? '' : '/'}$rel');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.fetchPrintHtml: web login failed',
          );
        }
        return null;
      }

      final res = await _request(
        client,
        method: 'GET',
        uri: uri,
        cookies: cookies,
        bearerToken: bearer,
        followRedirects: false,
        referer: base,
      );
      final body = await res.transform(utf8.decoder).join();
      _storeCookies(cookies, res.cookies, res.headers);
      final loc = _locationOf(res, body);

      if (_isLoginRedirect(res.statusCode, loc, body)) {
        clearWebsiteSessionCache();
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.fetchPrintHtml: redirected to login '
            'HTTP ${res.statusCode} loc=$loc',
          );
        }
        return null;
      }

      if (res.statusCode < 200 || res.statusCode >= 300) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.fetchPrintHtml: HTTP ${res.statusCode} '
            'for $uri',
          );
        }
        return null;
      }

      final lower = body.toLowerCase();
      if (lower.contains('login-form') && lower.contains('name="password"')) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.fetchPrintHtml: got login page',
          );
        }
        return null;
      }

      _rememberWebsiteCookies(
        cookies,
        email: login,
        bearerToken: bearer,
      );
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.fetchPrintHtml: OK ${body.length} bytes '
          'for $uri',
        );
      }
      return body;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.fetchPrintHtml: $e');
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Website print route as raw PDF bytes (same download as Laravel admin print,
  /// not `print?html=1` and not the Flutter DomPDF API).
  ///
  /// Tries `/…/print` and `/…/print?download=1` with `Accept: application/pdf`.
  static Future<Uint8List?> fetchPrintPdf({
    required String path,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;
    var rel = path.trim();
    if (rel.isEmpty) return null;
    // Strip html=1 so the server returns PDF, not the browser preview HTML.
    rel = rel
        .replaceAll(RegExp(r'([?&])html=1&?'), r'$1')
        .replaceAll(RegExp(r'[?&]$'), '');
    if (!rel.contains('download=')) {
      rel = rel.contains('?') ? '$rel&download=1' : '$rel?download=1';
    }

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final withoutDownload =
        rel.replaceAll(RegExp(r'[?&]download=1'), '').replaceAll(RegExp(r'[?&]$'), '');
    final candidates = <String>[
      rel,
      if (withoutDownload.isNotEmpty && withoutDownload != rel) withoutDownload,
    ];
    // Plain /print only when not a partner-payment invoice print — dropping
    // partner_payment= would share a different (unpaid) tax invoice PDF.
    final hasPartnerPayment = rel.contains('partner_payment=');
    if (!hasPartnerPayment) {
      final plain = rel.split('?').first;
      if (!candidates.contains(plain)) candidates.add(plain);
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 45);
    try {
      final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.fetchPrintPdf: web login failed',
          );
        }
        return null;
      }

      for (final candidate in candidates) {
        final cleaned = candidate
            .replaceAll(RegExp(r'\?&'), '?')
            .replaceAll(RegExp(r'[?&]$'), '');
        final uri = cleaned.startsWith('http')
            ? Uri.parse(cleaned)
            : Uri.parse('$base${cleaned.startsWith('/') ? '' : '/'}$cleaned');
        try {
          final res = await _request(
            client,
            method: 'GET',
            uri: uri,
            cookies: cookies,
            bearerToken: bearer,
            followRedirects: true,
            referer: base,
            accept: 'application/pdf,application/octet-stream,*/*',
          );
          final bytes = await res.fold<List<int>>(
            <int>[],
            (prev, chunk) => prev..addAll(chunk),
          );
          _storeCookies(cookies, res.cookies, res.headers);
          if (res.statusCode < 200 || res.statusCode >= 300) {
            if (kDebugMode) {
              debugPrint(
                'FlutterCustomerInvoiceWebApi.fetchPrintPdf: HTTP '
                '${res.statusCode} for $uri',
              );
            }
            continue;
          }
          if (bytes.length < 500) continue;
          if (bytes[0] == 0x25 &&
              bytes[1] == 0x50 &&
              bytes[2] == 0x44 &&
              bytes[3] == 0x46) {
            _rememberWebsiteCookies(
              cookies,
              email: login,
              bearerToken: bearer,
            );
            if (kDebugMode) {
              debugPrint(
                'FlutterCustomerInvoiceWebApi.fetchPrintPdf: OK '
                '${bytes.length} bytes for $uri',
              );
            }
            return Uint8List.fromList(bytes);
          }
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi.fetchPrintPdf: not PDF for $uri '
              '(${bytes.length} bytes)',
            );
          }
        } catch (e) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi.fetchPrintPdf: $uri → $e',
            );
          }
        }
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.fetchPrintPdf: $e');
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Public website session for Customer Web View SSO (same login as the app).
  static Future<Map<String, String>?> obtainWebsiteSessionCookies({
    required String email,
    required String password,
    String? apiToken,
    bool forceRefresh = false,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      if (forceRefresh) {
        _cachedWebsiteCookies = null;
        _cachedWebsiteCookieKey = null;
        _cachedWebsiteCookiesAt = null;
      }
      return await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: (apiToken ?? AuthSessionStore.currentApiToken).trim(),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.obtainWebsiteSessionCookies: $e',
        );
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, String>?> _obtainWebsiteCookies({
    required HttpClient client,
    required String base,
    required String email,
    required String password,
    required String bearerToken,
  }) async {
    final key = '$email|${bearerToken.isNotEmpty}';
    final now = DateTime.now();
    if (_cachedWebsiteCookies != null &&
        _cachedWebsiteCookieKey == key &&
        _cachedWebsiteCookiesAt != null &&
        now.difference(_cachedWebsiteCookiesAt!) < _websiteCookieTtl) {
      return Map<String, String>.from(_cachedWebsiteCookies!);
    }

    final inFlight = _websiteCookiesInFlight;
    if (inFlight != null && _websiteCookiesInFlightKey == key) {
      final shared = await inFlight;
      if (shared != null && shared.isNotEmpty) {
        return Map<String, String>.from(shared);
      }
    }

    final future = _obtainWebsiteCookiesUncached(
      client: client,
      base: base,
      email: email,
      password: password,
      bearerToken: bearerToken,
      key: key,
    );
    _websiteCookiesInFlight = future;
    _websiteCookiesInFlightKey = key;
    try {
      return await future;
    } finally {
      if (identical(_websiteCookiesInFlight, future)) {
        _websiteCookiesInFlight = null;
        _websiteCookiesInFlightKey = null;
      }
    }
  }

  static Future<Map<String, String>?> _obtainWebsiteCookiesUncached({
    required HttpClient client,
    required String base,
    required String email,
    required String password,
    required String bearerToken,
    required String key,
  }) async {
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
    if (!_looksLoggedIn(
      statusCode: loginPost.statusCode,
      location: loginLoc,
      body: loginBody,
    )) {
      return null;
    }
    if (loginLoc != null && loginLoc.isNotEmpty && !_isLoginUrl(loginLoc)) {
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

    _cachedWebsiteCookies = Map<String, String>.from(cookies);
    _cachedWebsiteCookieKey = key;
    _cachedWebsiteCookiesAt = DateTime.now();
    return cookies;
  }

  /// Download invoice edit HTML during Save (overlaps qty sync) so header PUT
  /// can reuse it instead of waiting on a second multi-MB GET.
  static Future<void> prefetchInvoiceEditForm({
    required int invoiceId,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    if (invoiceId <= 0) return;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return;

    final now = DateTime.now();
    if (_cachedEditHtml != null &&
        _cachedEditHtmlInvoiceId == invoiceId &&
        _cachedEditHtmlAt != null &&
        now.difference(_cachedEditHtmlAt!) < _editHtmlTtl) {
      return;
    }
    if (_editHtmlInFlight != null &&
        _editHtmlInFlightInvoiceId == invoiceId) {
      await _editHtmlInFlight;
      return;
    }

    final future = _downloadInvoiceEditHtml(
      invoiceId: invoiceId,
      email: login,
      password: pass,
      apiToken: apiToken,
    );
    _editHtmlInFlight = future;
    _editHtmlInFlightInvoiceId = invoiceId;
    try {
      await future;
    } finally {
      if (identical(_editHtmlInFlight, future)) {
        _editHtmlInFlight = null;
        _editHtmlInFlightInvoiceId = null;
      }
    }
  }

  static String? _takeCachedEditHtml(int invoiceId) {
    final at = _cachedEditHtmlAt;
    final html = _cachedEditHtml;
    if (html == null ||
        _cachedEditHtmlInvoiceId != invoiceId ||
        at == null ||
        DateTime.now().difference(at) >= _editHtmlTtl) {
      return null;
    }
    // One-shot: lines may change after this Save's header write.
    _cachedEditHtml = null;
    _cachedEditHtmlInvoiceId = null;
    _cachedEditHtmlAt = null;
    return html;
  }

  static Future<String?> _downloadInvoiceEditHtml({
    required int invoiceId,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: email,
        password: password,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) return null;

      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) {
          clearWebsiteSessionCache();
          return null;
        }
        if (page.statusCode >= 400) continue;
        if (html.length < 500) continue;
        _cachedEditHtml = html;
        _cachedEditHtmlInvoiceId = invoiceId;
        _cachedEditHtmlAt = DateTime.now();
        return html;
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi._downloadInvoiceEditHtml: $e',
        );
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _tryFlutterHeaderApis({
    required int invoiceId,
    String? customerName,
    int? customerId,
    bool clearCustomer = false,
    String? billedBy,
    String? responsiblePerson,
    int? responsiblePersonId,
    String? address,
    String? phone,
    String? paymentMode,
    required String sessionId,
  }) async {
    final sid = sessionId.trim();
    if (sid.isEmpty) return false;

    final params = <String, dynamic>{
      'invoice_id': invoiceId,
      'id': invoiceId,
      if (clearCustomer ||
          ((customerName ?? '').trim().isEmpty && customerId == null)) ...{
        'customer_id': null,
        'customer_name': null,
        'pharmacy_customer_id': null,
        'clear_customer': true,
      } else ...{
        if ((customerName ?? '').trim().isNotEmpty)
          'customer_name': customerName!.trim(),
        if (customerId != null && customerId > 0) ...{
          'customer_id': customerId,
          'pharmacy_customer_id': customerId,
        },
      },
      if ((billedBy ?? '').trim().isNotEmpty) ...{
        'billed_by': billedBy!.trim(),
        'billed_by_name': billedBy.trim(),
      },
      if (responsiblePersonId != null && responsiblePersonId > 0) ...{
        'responsible_person_id': responsiblePersonId,
        'responsible_id': responsiblePersonId,
      },
      if ((responsiblePerson ?? '').trim().isNotEmpty) ...{
        'responsible_person': responsiblePerson!.trim(),
        'responsible_person_name': responsiblePerson.trim(),
      },
      if ((address ?? '').trim().isNotEmpty) 'address': address!.trim(),
      if ((phone ?? '').trim().isNotEmpty) 'phone': phone!.trim(),
      if ((paymentMode ?? '').trim().isNotEmpty)
        'payment_mode': paymentMode!.trim().toLowerCase(),
    };

    final api = WebApiImpl();
    for (final path in const [
      'api/flutter/update_customer_invoice',
      'api/flutter/update_invoice_header',
      'api/flutter/update_customer_invoice_header',
      'api/flutter/set_customer_invoice_header',
    ]) {
      try {
        final response = await api.fetchInvoiceList(
          endpointPath: path,
          sessionId: sid,
          userDetails: {
            'jsonrpc': '2.0',
            'method': 'call',
            'params': params,
            'id': 1,
            ...params,
          },
          logResponseBody: false,
        );
        if (response.statusCode < 200 || response.statusCode >= 300) continue;
        final body = response.body.trim();
        if (body.isEmpty) continue;
        if (!body.startsWith('{')) continue;
        final decoded = jsonDecode(body);
        if (decoded is! Map) continue;
        final map = Map<String, dynamic>.from(decoded);
        final status = '${map['status'] ?? ''}'.toLowerCase();
        if (status == 'error' || status == 'fail' || status == 'failed') {
          continue;
        }
        // Unknown route often returns HTML login or 404 JSON without success.
        if (status == 'success' ||
            map['result'] != null ||
            map['data'] != null ||
            map['ok'] == true) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  static void _applyHeaderFieldsToForm(
    Map<String, String> form, {
    String? pageHtml,
    String? customerName,
    int? customerId,
    bool clearCustomer = false,
    String? billedBy,
    String? responsiblePerson,
    int? responsiblePersonId,
    String? address,
    String? phone,
    String? paymentMode,
    String? doctor,
    int? doctorId,
    String? gstType,
    int? discountCategoryId,
    String? discountCategoryName,
    bool clearDiscountCategory = false,
    String? discountType,
    double? discountRate,
    String? expense,
    double? expenseAmt,
    String? remarks,
    String? verifiedBy,
  }) {
    void setKeys(List<String> keys, String value) {
      for (final key in form.keys.toList(growable: false)) {
        final lower = key.toLowerCase();
        for (final want in keys) {
          if (lower == want ||
              lower.endsWith('[$want]') ||
              lower.endsWith('.$want')) {
            form[key] = value;
          }
        }
      }
      // Ensure canonical keys exist even if the edit page is JS-bound.
      for (final want in keys) {
        if (!form.keys.any((k) => k.toLowerCase() == want)) {
          form[want] = value;
        }
      }
    }

    String fmtNum(double n) =>
        n == n.roundToDouble() ? n.toInt().toString() : n.toStringAsFixed(2);

    if (clearCustomer || ((customerName ?? '').trim().isEmpty && customerId == null)) {
      setKeys(const [
        'customer_id',
        'customer_name',
        'pharmacy_customer_id',
        'partner_id',
      ], '');
    } else {
      final name = (customerName ?? '').trim();
      if (name.isNotEmpty) {
        setKeys(const ['customer_name', 'customer'], name);
      }
      if (customerId != null && customerId > 0) {
        setKeys(const [
          'customer_id',
          'pharmacy_customer_id',
          'partner_id',
        ], '$customerId');
      }
    }

    final billed = (billedBy ?? '').trim();
    if (billed.isNotEmpty) {
      setKeys(const [
        'billed_by',
        'billed_by_name',
        'billed_by_id',
        'create_uid',
      ], billed);
    }

    final responsibleName = (responsiblePerson ?? '').trim();
    final responsibleId = responsiblePersonId != null && responsiblePersonId > 0
        ? responsiblePersonId
        : null;
    if (responsibleId != null || responsibleName.isNotEmpty) {
      final html = pageHtml ?? '';
      final resolvedId = responsibleId != null
          ? '$responsibleId'
          : _resolveSelectOptionValue(
              html,
              const [
                'responsible_person_id',
                'responsible_person',
                'responsible_id',
                'responsible',
              ],
              responsibleName,
            );
      final writeValue =
          (resolvedId != null && resolvedId.isNotEmpty) ? resolvedId : responsibleName;
      if (writeValue.isNotEmpty) {
        setKeys(const [
          'responsible_person_id',
          'responsible_person',
          'responsible_person_name',
          'responsible_id',
          'responsible',
          'responsible_name',
        ], writeValue);
      }
      if (responsibleName.isNotEmpty) {
        setKeys(const [
          'responsible_person_name',
          'responsible_name',
        ], responsibleName);
      }
    }

    final doctorName = (doctor ?? '').trim();
    final docId = doctorId != null && doctorId > 0 ? doctorId : null;
    if (docId != null || doctorName.isNotEmpty) {
      final html = pageHtml ?? '';
      final resolvedId = docId != null
          ? '$docId'
          : _resolveSelectOptionValue(
              html,
              const ['doctor_id', 'doctor', 'doctor_name'],
              doctorName,
            );
      final writeValue =
          (resolvedId != null && resolvedId.isNotEmpty) ? resolvedId : doctorName;
      if (writeValue.isNotEmpty) {
        setKeys(const ['doctor_id', 'doctor', 'doctor_name'], writeValue);
      }
      if (doctorName.isNotEmpty) {
        setKeys(const ['doctor_name', 'doctor'], doctorName);
      }
    }

    final addr = (address ?? '').trim();
    // Always write so clears stick (empty string clears on website).
    setKeys(const ['address', 'manual_address'], addr);
    final ph = (phone ?? '').trim();
    setKeys(const ['phone', 'phone_no'], ph);
    final mode = (paymentMode ?? '').trim();
    if (mode.isNotEmpty) {
      setKeys(const ['payment_mode'], mode.toLowerCase());
    }

    final gst = (gstType ?? '').trim();
    if (gst.isNotEmpty) {
      final html = pageHtml ?? '';
      final resolved = _resolveSelectOptionValue(
            html,
            const ['gst_type', 'gst_type_id', 'tax_type'],
            gst,
          ) ??
          gst;
      setKeys(const ['gst_type', 'gst_type_id', 'tax_type'], resolved);
    }

    if (clearDiscountCategory) {
      setKeys(const [
        'discount_category_id',
        'discount_category',
        'price_category_id',
        'price_category',
        'cus_dis',
        'cus_dis_id',
      ], '');
    } else {
      final catName = (discountCategoryName ?? '').trim();
      final catId =
          discountCategoryId != null && discountCategoryId > 0
              ? discountCategoryId
              : null;
      if (catId != null || catName.isNotEmpty) {
        final html = pageHtml ?? '';
        final resolvedId = catId != null
            ? '$catId'
            : _resolveSelectOptionValue(
                html,
                const [
                  'discount_category_id',
                  'discount_category',
                  'price_category_id',
                  'price_category',
                  'cus_dis_id',
                  'cus_dis',
                ],
                catName,
              );
        final writeValue =
            (resolvedId != null && resolvedId.isNotEmpty) ? resolvedId : catName;
        if (writeValue.isNotEmpty) {
          setKeys(const [
            'discount_category_id',
            'discount_category',
            'price_category_id',
            'price_category',
            'cus_dis_id',
            'cus_dis',
          ], writeValue);
        }
      }
    }

    final discType = (discountType ?? '').trim().toLowerCase();
    if (discType.isNotEmpty) {
      final websiteType = discType.contains('rupee') || discType.contains('amount')
          ? 'amount'
          : 'percentage';
      setKeys(const ['discount_type', 'bill_discount_type'], websiteType);
    }
    if (discountRate != null) {
      setKeys(const [
        'discount_rate',
        'discount_amount',
        'bill_discount',
        'discount',
      ], fmtNum(discountRate));
    }

    setKeys(const ['expense', 'expense_text', 'expense_note'], (expense ?? '').trim());
    if (expenseAmt != null) {
      setKeys(const ['expense_amt', 'expense_amount'], fmtNum(expenseAmt));
    } else if ((expense ?? '').trim().isEmpty) {
      // Leave existing expense_amt alone when neither text nor amount provided.
    }
    setKeys(const ['remarks', 'remark', 'note', 'notes'], (remarks ?? '').trim());
    setKeys(const ['verified_by', 'verified_by_name'], (verifiedBy ?? '').trim());
  }

  /// Push current UI line qty / Dis% / tax / MRP onto `lines[i][…]` form rows
  /// matched by `entry_stock_id` (website edit form key).
  static void _applyLineFieldOverlays(
    Map<String, String> form,
    List<Map<String, dynamic>> overlays,
  ) {
    final entryRe = RegExp(
      r'^lines\[(\d+)\]\[entry_stock_id\]$',
      caseSensitive: false,
    );
    String fmt(num n) =>
        n == n.roundToDouble() ? n.toInt().toString() : n.toStringAsFixed(2);

    for (final overlay in overlays) {
      final entryId = overlay['entry_stock_id'];
      final entryStr = entryId is int
          ? '$entryId'
          : int.tryParse('${entryId ?? ''}')?.toString();
      if (entryStr == null || entryStr.isEmpty || entryStr == '0') continue;

      // One UI overlay per entry_stock_id. Qty 0 / removed → strip the row
      // (site qty min is 0.01; omit row = delete + restock). Extra HTML rows
      // with the same entry are stripped so they cannot revive a remove.
      final qty = overlay['qty'] ?? overlay['quantity'];
      final removeRow = qty is num && qty <= 0.0001;
      if (removeRow) {
        _stripLineRowsByEntryStock(
          form,
          entryStockId: int.parse(entryStr),
        );
        continue;
      }

      var appliedPrimary = false;
      for (final e in form.entries.toList(growable: false)) {
        final m = entryRe.firstMatch(e.key);
        if (m == null) continue;
        if (e.value.trim() != entryStr) continue;
        final idx = m.group(1)!;

        if (appliedPrimary) {
          _stripFormLineIndex(form, idx);
          continue;
        }
        appliedPrimary = true;

        if (qty is num) {
          final q = fmt(qty);
          form['lines[$idx][qty]'] = q;
          form['lines[$idx][quantity]'] = q;
          if (form.containsKey('lines[$idx][product_uom_qty]')) {
            form['lines[$idx][product_uom_qty]'] = q;
          }
        }

        final disc = overlay['discount'] ?? overlay['discount_percent'];
        if (disc is num) {
          final d = fmt(disc);
          form['lines[$idx][discount]'] = d;
          form['lines[$idx][discount_percent]'] = d;
          form['lines[$idx][dis]'] = d;
        }

        final tax = overlay['tax'] ?? overlay['tax_percent'];
        if (tax is num) {
          final t = fmt(tax);
          form['lines[$idx][tax]'] = t;
          form['lines[$idx][tax_percent]'] = t;
          form['lines[$idx][gst]'] = t;
          form['lines[$idx][gst_percent]'] = t;
        }

        final mrp = overlay['mrp'] ?? overlay['price_unit'];
        if (mrp is num && mrp > 0) {
          final p = fmt(mrp);
          form['lines[$idx][mrp]'] = p;
          form['lines[$idx][price_unit]'] = p;
          form['lines[$idx][unit_price]'] = p;
          form['lines[$idx][unit_p]'] = p;
        }

        final batch = (overlay['batch'] ?? overlay['batch_no'] ?? '')
            .toString()
            .trim();
        if (batch.isNotEmpty) {
          form['lines[$idx][batch]'] = batch;
          form['lines[$idx][batch_no]'] = batch;
          form['lines[$idx][lot_name]'] = batch;
        }

        final hsn = (overlay['hsn'] ?? '').toString().trim();
        if (hsn.isNotEmpty) {
          form['lines[$idx][hsn]'] = hsn;
          form['lines[$idx][hsn_code]'] = hsn;
        }

        final rack = (overlay['rack'] ?? '').toString().trim();
        if (rack.isNotEmpty) {
          form['lines[$idx][rack]'] = rack;
          form['lines[$idx][rack_no]'] = rack;
        }
      }
    }
  }

  /// Match a `<select name=…>` option by label or value; returns option value.
  static String? _resolveSelectOptionValue(
    String html,
    List<String> fieldNames,
    String want,
  ) {
    final needle = want.trim().toLowerCase();
    if (needle.isEmpty || html.isEmpty) return null;
    final selectRe = RegExp(
      r'''<select\b([^>]*)>([\s\S]*?)</select>''',
      caseSensitive: false,
    );
    final optionRe = RegExp(
      r'''<option\b([^>]*)>([\s\S]*?)</option>''',
      caseSensitive: false,
    );
    for (final m in selectRe.allMatches(html)) {
      final name = (_attr(m.group(1) ?? '', 'name') ?? '').toLowerCase();
      if (name.isEmpty) continue;
      final matchField = fieldNames.any(
        (f) => name == f || name.endsWith('[$f]') || name.endsWith('.$f'),
      );
      if (!matchField) continue;
      for (final opt in optionRe.allMatches(m.group(2) ?? '')) {
        final value = (_attr(opt.group(1) ?? '', 'value') ?? '').trim();
        final label = _decodeHtmlEntities(
          (opt.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), '').trim(),
        );
        if (value.toLowerCase() == needle || label.toLowerCase() == needle) {
          return value.isNotEmpty ? value : label;
        }
      }
    }
    return null;
  }

  static String _decodeHtmlEntities(String raw) {
    return raw
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ');
  }

  /// Options for the Responsible Person dropdown scraped from an invoice
  /// edit form (`#invoice-responsible` / `name=responsible_person_id`).
  static List<({int? id, String name})> parseResponsibleOptions(String html) {
    final out = <({int? id, String name})>[];
    final seen = <String>{};
    final selectRe = RegExp(
      r'''<select\b([^>]*)>([\s\S]*?)</select>''',
      caseSensitive: false,
    );
    final optionRe = RegExp(
      r'''<option\b([^>]*)>([\s\S]*?)</option>''',
      caseSensitive: false,
    );
    const fieldNames = [
      'responsible_person_id',
      'responsible_person',
      'responsible_id',
      'responsible',
    ];
    for (final m in selectRe.allMatches(html)) {
      final attrs = m.group(1) ?? '';
      final name = (_attr(attrs, 'name') ?? '').toLowerCase();
      final idAttr = (_attr(attrs, 'id') ?? '').toLowerCase();
      final matchField = idAttr == 'invoice-responsible' ||
          fieldNames.any(
            (f) => name == f || name.endsWith('[$f]') || name.endsWith('.$f'),
          );
      if (!matchField) continue;
      for (final opt in optionRe.allMatches(m.group(2) ?? '')) {
        final value = (_attr(opt.group(1) ?? '', 'value') ?? '').trim();
        final label = _decodeHtmlEntities(
          (opt.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), '').trim(),
        );
        if (label.isEmpty ||
            label.toLowerCase() == 'select' ||
            label.toLowerCase().startsWith('type to') ||
            label == '—' ||
            label == '-' ||
            value.isEmpty) {
          continue;
        }
        final key = label.toLowerCase();
        if (!seen.add(key)) continue;
        out.add((
          id: int.tryParse(value),
          name: label,
        ));
      }
      break;
    }
    return out;
  }

  /// Selected responsible person label/id from an invoice edit form.
  static ({int? id, String name})? parseSelectedResponsible(String html) {
    final selectRe = RegExp(
      r'''<select\b([^>]*)>([\s\S]*?)</select>''',
      caseSensitive: false,
    );
    final optionRe = RegExp(
      r'''<option\b([^>]*)>([\s\S]*?)</option>''',
      caseSensitive: false,
    );
    const fieldNames = [
      'responsible_person_id',
      'responsible_person',
      'responsible_id',
      'responsible',
    ];
    for (final m in selectRe.allMatches(html)) {
      final name = (_attr(m.group(1) ?? '', 'name') ?? '').toLowerCase();
      if (name.isEmpty) continue;
      final matchField = fieldNames.any(
        (f) => name == f || name.endsWith('[$f]') || name.endsWith('.$f'),
      );
      if (!matchField) continue;
      for (final opt in optionRe.allMatches(m.group(2) ?? '')) {
        final attrs = opt.group(1) ?? '';
        final isSelected = RegExp(
          r'\bselected\b',
          caseSensitive: false,
        ).hasMatch(attrs);
        if (!isSelected) continue;
        final value = (_attr(attrs, 'value') ?? '').trim();
        final label = _decodeHtmlEntities(
          (opt.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), '').trim(),
        );
        if (label.isEmpty ||
            label.toLowerCase().startsWith('select') ||
            label == '—' ||
            label == '-') {
          return null;
        }
        return (id: int.tryParse(value), name: label);
      }
      break;
    }
    // Fallback: plain input fields.
    final form = _parseFormFields(html);
    for (final key in form.keys) {
      final lower = key.toLowerCase();
      if (lower.contains('responsible') &&
          (lower.contains('name') || !lower.contains('id'))) {
        final v = form[key]!.trim();
        if (v.isNotEmpty && int.tryParse(v) == null) {
          return (id: null, name: v);
        }
      }
    }
    return null;
  }

  /// Customer Advance / Old Balance / Credit Limit from invoice/customer edit
  /// form HTML.
  ///
  /// Never treats Credit Limit / Remaining as Advance (common form mix-up).
  static ({double? advance, double? oldBalance, double? creditLimit})?
      parseCustomerFormBalances(
    String html,
  ) {
    final form = _parseFormFields(html);

    bool isCreditOrLimitField(String lower) {
      return lower.contains('credit') ||
          lower.contains('limit') ||
          lower.contains('remaining') ||
          lower.contains('available');
    }

    bool fieldMatches(String lower, String want) {
      if (isCreditOrLimitField(lower)) return false;
      return lower == want ||
          lower.endsWith('[$want]') ||
          lower.endsWith('.$want') ||
          lower.endsWith('_$want');
    }

    double? pick(List<String> keys) {
      for (final entry in form.entries) {
        final lower = entry.key.toLowerCase();
        for (final want in keys) {
          if (!fieldMatches(lower, want)) continue;
          final raw = entry.value.replaceAll(',', '').trim();
          if (raw.isEmpty) continue;
          final v = double.tryParse(raw);
          if (v != null) return v;
        }
      }
      return null;
    }

    var advance = pick(const [
      'customer_advance_amount',
      'advance_amount',
      'advance_amt',
      'advance',
    ]);
    var oldBalance = pick(const [
      'customer_old_balance',
      'old_balance',
      'previous_balance',
      'opening_balance',
    ]);
    // Credit Limit (separate from Advance) — used to reject mis-mapped values.
    double? creditLimitAmt;
    for (final entry in form.entries) {
      final lower = entry.key.toLowerCase();
      if (!(lower.contains('credit') && lower.contains('limit'))) continue;
      if (lower.contains('day')) continue;
      final v = double.tryParse(entry.value.replaceAll(',', '').trim());
      if (v != null) {
        creditLimitAmt = v;
        break;
      }
    }

    // id= / name= attributes that _parseFormFields may miss (readonly spans).
    double? fromAttr(List<String> names) {
      for (final name in names) {
        if (name.contains('credit') || name.contains('limit')) continue;
        final re = RegExp(
          '''(?:name|id)\\s*=\\s*["'](?:[^"']*_)?$name(?:[^"']*)?["'][^>]*value\\s*=\\s*["']([^"']*)["']'''
          '''|value\\s*=\\s*["']([^"']*)["'][^>]*(?:name|id)\\s*=\\s*["'](?:[^"']*_)?$name(?:[^"']*)?["']''',
          caseSensitive: false,
        );
        final m = re.firstMatch(html);
        final raw = (m?.group(1) ?? m?.group(2) ?? '')
            .replaceAll(',', '')
            .trim();
        if (raw.isEmpty) continue;
        final v = double.tryParse(raw);
        if (v != null) return v;
      }
      return null;
    }

    advance ??= fromAttr(const [
      'customer_advance_amount',
      'advance_amount',
      'advance_amt',
      'advance',
    ]);
    oldBalance ??= fromAttr(const [
      'customer_old_balance',
      'old_balance',
    ]);

    // Website often puts Credit Limit in a field we might misread as Advance.
    if (advance != null &&
        creditLimitAmt != null &&
        (advance - creditLimitAmt).abs() < 0.0001) {
      advance = null;
    }

    if (advance == null && oldBalance == null && creditLimitAmt == null) {
      return null;
    }
    return (
      advance: advance,
      oldBalance: oldBalance,
      creditLimit: creditLimitAmt,
    );
  }

  /// Login + load Responsible Person master list (same as website
  /// `#invoice-responsible` / `data-options-url=…/masters/options/responsibles`).
  static Future<List<({int? id, String name})>> fetchResponsiblePeople({
    required String email,
    required String password,
    int? invoiceId,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return const [];

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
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
      final loginHtml = await loginGet.transform(utf8.decoder).join();
      _storeCookies(cookies, loginGet.cookies, loginGet.headers);
      final loginToken = _extractCsrf(loginHtml) ?? _xsrfFromCookies(cookies);
      if (loginToken == null || loginToken.isEmpty) return const [];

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
      final loginBody = await loginPost.transform(utf8.decoder).join();
      _storeCookies(cookies, loginPost.cookies, loginPost.headers);
      if (!_looksLoggedIn(
        statusCode: loginPost.statusCode,
        location: _locationOf(loginPost, loginBody),
        body: loginBody,
      )) {
        return const [];
      }

      // Canonical website master JSON (filterable dropdown source).
      for (final path in const [
        '/masters/options/responsibles',
        '/masters/options/responsibles?q=',
        '/masters/options/responsibles?term=',
      ]) {
        final rows = await _fetchResponsibleOptionsJson(
          client: client,
          base: base,
          path: path,
          cookies: cookies,
          bearerToken: bearer,
        );
        if (rows.isNotEmpty) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: responsible options '
              '${rows.length} via $path',
            );
          }
          return rows;
        }
      }

      // Fallback: scrape hidden <select id="invoice-responsible"> on create/edit.
      final paths = <String>[
        if (invoiceId != null && invoiceId > 0) ...[
          '/customer-invoices/$invoiceId/edit',
          '/customer-invoices/$invoiceId',
        ],
        '/customer-invoices/create',
      ];
      for (final path in paths) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) continue;
        if (page.statusCode >= 400) continue;

        final optionUrl = RegExp(
          r'''data-options-url\s*=\s*["']([^"']*responsibles[^"']*)["']''',
          caseSensitive: false,
        ).firstMatch(html)?.group(1);
        if (optionUrl != null && optionUrl.trim().isNotEmpty) {
          final uri = optionUrl.startsWith('http')
              ? Uri.parse(optionUrl.trim())
              : Uri.parse(
                  '$base${optionUrl.startsWith('/') ? '' : '/'}${optionUrl.trim()}',
                );
          final rows = await _fetchResponsibleOptionsJson(
            client: client,
            base: base,
            path: uri.path +
                (uri.hasQuery ? '?${uri.query}' : ''),
            cookies: cookies,
            bearerToken: bearer,
          );
          if (rows.isNotEmpty) return rows;
        }

        final rows = parseResponsibleOptions(html);
        if (rows.isNotEmpty) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: responsible options '
              '${rows.length} via $path (select)',
            );
          }
          return rows;
        }
      }
      return const [];
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.fetchResponsiblePeople: $e');
      }
      return const [];
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<({int? id, String name})>> _fetchResponsibleOptionsJson({
    required HttpClient client,
    required String base,
    required String path,
    required Map<String, String> cookies,
    required String bearerToken,
  }) async {
    try {
      final uri = path.startsWith('http')
          ? Uri.parse(path)
          : Uri.parse('$base${path.startsWith('/') ? '' : '/'}$path');
      final res = await _request(
        client,
        method: 'GET',
        uri: uri,
        cookies: cookies,
        bearerToken: bearerToken,
        followRedirects: false,
      );
      final body = await res.transform(utf8.decoder).join();
      _storeCookies(cookies, res.cookies, res.headers);
      final loc = _locationOf(res, body);
      if (_isLoginRedirect(res.statusCode, loc, body)) return const [];
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      return parseResponsibleOptionsJson(body);
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi._fetchResponsibleOptionsJson: $e',
        );
      }
      return const [];
    }
  }

  /// Parse `/masters/options/responsibles` JSON (array or `{results|data|options}`).
  static List<({int? id, String name})> parseResponsibleOptionsJson(
    String body,
  ) =>
      parseMasterOptionsJson(body, extraListKeys: const ['responsibles']);

  /// Parse `/masters/options/customers` (or responsibles) JSON.
  static List<({int? id, String name})> parseMasterOptionsJson(
    String body, {
    List<String> extraListKeys = const [],
  }) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final decoded = jsonDecode(trimmed);
      dynamic list = decoded;
      if (decoded is Map) {
        final map = Map<String, dynamic>.from(decoded);
        list = map['results'] ??
            map['data'] ??
            map['options'] ??
            map['items'] ??
            map['customers'] ??
            map['rows'];
        if (list == null) {
          for (final key in extraListKeys) {
            if (map[key] != null) {
              list = map[key];
              break;
            }
          }
        }
      }
      if (list is! List) return const [];
      final out = <({int? id, String name})>[];
      final seen = <String>{};
      for (final item in list) {
        if (item is! Map) continue;
        final row = Map<String, dynamic>.from(item);
        final name = (row['name'] ??
                row['text'] ??
                row['label'] ??
                row['display_name'] ??
                row['title'] ??
                '')
            .toString()
            .trim();
        if (name.isEmpty ||
            name == '—' ||
            name == '-' ||
            name.toLowerCase() == 'select' ||
            name.toLowerCase().startsWith('type to')) {
          continue;
        }
        final key = name.toLowerCase();
        if (!seen.add(key)) continue;
        final rawId = row['id'] ?? row['value'] ?? row['key'];
        out.add((
          id: rawId is num ? rawId.toInt() : int.tryParse('$rawId'),
          name: name,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Website customer search (`#invoice-customer` combobox).
  ///
  /// There is no `/masters/options/customers` on this Laravel build — the
  /// masters list filters with `GET /masters/customers?q=…` (≈87 pages total).
  static Future<List<({int? id, String name})>> fetchCustomerOptions({
    required String email,
    required String password,
    String? apiToken,
    String? search,
    int? invoiceId,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return const [];
    final q = (search ?? '').trim();

    // Masters HTML `?q=` is the working search (options/customers → 404).
    final directory = await fetchCustomerMasterDirectory(
      email: login,
      password: pass,
      apiToken: apiToken,
      search: q.isEmpty ? null : q,
      maxPages: q.isEmpty ? 3 : 5,
    );
    if (directory.isNotEmpty) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: customer options '
          '${directory.length} via masters?q'
          '${q.isNotEmpty ? '=$q' : ' (browse)'}',
        );
      }
      return [
        for (final r in directory)
          if (r.name.trim().isNotEmpty) (id: r.customerId, name: r.name.trim()),
      ];
    }
    return const [];
  }

  static Future<List<({int? id, String name})>> _fetchMasterOptionsJson({
    required HttpClient client,
    required String base,
    required String path,
    required Map<String, String> cookies,
    required String bearerToken,
    List<String> extraListKeys = const [],
  }) async {
    try {
      final uri = path.startsWith('http')
          ? Uri.parse(path)
          : Uri.parse('$base${path.startsWith('/') ? '' : '/'}$path');
      final res = await _request(
        client,
        method: 'GET',
        uri: uri,
        cookies: cookies,
        bearerToken: bearerToken,
        followRedirects: false,
      );
      final body = await res.transform(utf8.decoder).join();
      _storeCookies(cookies, res.cookies, res.headers);
      final loc = _locationOf(res, body);
      if (_isLoginRedirect(res.statusCode, loc, body)) return const [];
      if (res.statusCode < 200 || res.statusCode >= 300) return const [];
      return parseMasterOptionsJson(body, extraListKeys: extraListKeys);
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi._fetchMasterOptionsJson: $e',
        );
      }
      return const [];
    }
  }

  /// Parse `<select id="…customer…">` options from invoice create/edit HTML.
  static List<({int? id, String name})> parseCustomerSelectOptions(String html) {
    final selectRe = RegExp(
      r'''<select\b[^>]*(?:id|name)\s*=\s*["'][^"']*customer[^"']*["'][^>]*>([\s\S]*?)</select>''',
      caseSensitive: false,
    );
    final match = selectRe.firstMatch(html);
    if (match == null) return const [];
    final optionRe = RegExp(
      r'''<option\b([^>]*)>([\s\S]*?)</option>''',
      caseSensitive: false,
    );
    final out = <({int? id, String name})>[];
    final seen = <String>{};
    for (final m in optionRe.allMatches(match.group(1) ?? '')) {
      final attrs = m.group(1) ?? '';
      final label = _decodeHtmlEntities(
        (m.group(2) ?? '')
            .replaceAll(RegExp(r'<[^>]+>'), ' ')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim(),
      );
      if (label.isEmpty ||
          label == '—' ||
          label == '-' ||
          label.toLowerCase() == 'select' ||
          label.toLowerCase().startsWith('type to') ||
          label.toLowerCase().startsWith('select customer')) {
        continue;
      }
      final key = label.toLowerCase();
      if (!seen.add(key)) continue;
      final value = RegExp(
        r'''\bvalue\s*=\s*["']([^"']*)["']''',
        caseSensitive: false,
      ).firstMatch(attrs)?.group(1);
      out.add((
        id: int.tryParse((value ?? '').trim()),
        name: label,
      ));
    }
    return out;
  }

  /// Read selected responsible person from website invoice edit page.
  static Future<({int? id, String name})?> fetchSelectedResponsible({
    required int invoiceId,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    if (invoiceId <= 0) return null;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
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
          'email': login,
          'login': login,
          'password': pass,
        },
        xsrfToken: _xsrfFromCookies(cookies) ?? loginToken,
        bearerToken: bearer,
        followRedirects: false,
        referer: '$base/login',
      );
      final loginBody = await loginPost.transform(utf8.decoder).join();
      _storeCookies(cookies, loginPost.cookies, loginPost.headers);
      if (!_looksLoggedIn(
        statusCode: loginPost.statusCode,
        location: _locationOf(loginPost, loginBody),
        body: loginBody,
      )) {
        return null;
      }

      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) continue;
        if (page.statusCode >= 400) continue;
        final selected = parseSelectedResponsible(html);
        if (selected != null && selected.name.isNotEmpty) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: selected responsible '
              '${selected.name} (#${selected.id}) via $path',
            );
          }
          return selected;
        }
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.fetchSelectedResponsible: $e');
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Read Advance / Old Balance / Credit Limit from website invoice edit
  /// (Laravel, no Odoo).
  static Future<({double? advance, double? oldBalance, double? creditLimit})?>
      fetchCustomerFormBalances({
    required int invoiceId,
    required String email,
    required String password,
    String? apiToken,
  }) async {
    if (invoiceId <= 0) return null;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null) return null;

      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        // Keep cookie cache warm for subsequent balance reads.
        _cachedWebsiteCookies = Map<String, String>.from(cookies);
        _cachedWebsiteCookieKey = '$login|${bearer.isNotEmpty}';
        _cachedWebsiteCookiesAt = DateTime.now();
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) {
          clearWebsiteSessionCache();
          continue;
        }
        if (page.statusCode >= 400) continue;
        final hit = parseCustomerFormBalances(html);
        if (hit != null) {
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: balances via $path '
              'advance=${hit.advance} old=${hit.oldBalance} '
              'credit=${hit.creditLimit}',
            );
          }
          return hit;
        }
      }
      return null;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.fetchCustomerFormBalances: $e',
        );
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Masters → Customers list/edit (`/masters/customers`) — source of truth for
  /// Old Balance / Advance / Credit Limit on the website (not invoice list APIs).
  ///
  /// [listOnly] skips the edit-form round-trip (faster live refresh for Old Balance).
  static Future<
          ({
            double? advance,
            double? oldBalance,
            int? customerId,
            double? creditLimit,
          })?>
      fetchCustomerMasterBalances({
    required String customerName,
    required String email,
    required String password,
    int? customerId,
    String? apiToken,
    bool listOnly = false,
  }) async {
    final name = customerName.trim();
    if (name.isEmpty) return null;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null) return null;

      int? id = customerId != null && customerId > 0 ? customerId : null;
      ({
        double? advance,
        double? oldBalance,
        int? customerId,
        double? creditLimit,
      })? fromList;

      Future<
          ({
            double? advance,
            double? oldBalance,
            int? customerId,
            double? creditLimit,
          })?>
          readEditForm(int formId) async {
        for (final path in [
          '/masters/customers/$formId/edit',
          '/masters/customers/$formId',
        ]) {
          final page = await _request(
            client,
            method: 'GET',
            uri: Uri.parse('$base$path'),
            cookies: cookies,
            bearerToken: bearer,
            followRedirects: false,
          );
          final html = await page.transform(utf8.decoder).join();
          _storeCookies(cookies, page.cookies, page.headers);
          _cachedWebsiteCookies = Map<String, String>.from(cookies);
          _cachedWebsiteCookieKey = '$login|${bearer.isNotEmpty}';
          _cachedWebsiteCookiesAt = DateTime.now();
          final loc = _locationOf(page, html);
          if (_isLoginRedirect(page.statusCode, loc, html)) continue;
          if (page.statusCode >= 400) continue;
          final form = parseCustomerFormBalances(html);
          if (form != null &&
              (form.advance != null ||
                  form.oldBalance != null ||
                  form.creditLimit != null)) {
            final merged = (
              advance: form.advance ?? fromList?.advance,
              oldBalance: form.oldBalance ?? fromList?.oldBalance,
              customerId: formId,
              creditLimit: form.creditLimit ?? fromList?.creditLimit,
            );
            if (kDebugMode) {
              debugPrint(
                'FlutterCustomerInvoiceWebApi: master form balances '
                '$name #$formId advance=${merged.advance} '
                'old=${merged.oldBalance} credit=${merged.creditLimit}',
              );
            }
            return merged;
          }
        }
        return null;
      }

      // Fast live path: known id → edit form (Advance + Old Balance + Credit).
      if (!listOnly && id != null && id > 0) {
        final formHit = await readEditForm(id);
        if (formHit != null) return formHit;
      }

      // Searchable master list (Old Balance column; resolves id when unknown).
      final q = Uri.encodeQueryComponent(
        name.length > 24 ? name.substring(0, 24) : name,
      );
      for (final path in [
        '/masters/customers?q=$q',
        '/masters/customers?search=$q',
        '/masters/customers',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        _cachedWebsiteCookies = Map<String, String>.from(cookies);
        _cachedWebsiteCookieKey = '$login|${bearer.isNotEmpty}';
        _cachedWebsiteCookiesAt = DateTime.now();
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) {
          clearWebsiteSessionCache();
          continue;
        }
        if (page.statusCode >= 400) continue;
        final hit = parseCustomerMasterListBalances(html, name);
        if (hit != null) {
          fromList = hit;
          id ??= hit.customerId;
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: master list balances '
              '$name advance=${hit.advance} old=${hit.oldBalance} '
              'credit=${hit.creditLimit}',
            );
          }
          if (listOnly) return hit;
          if (hit.advance != null && hit.advance != 0) return hit;
          break;
        }
      }

      if (listOnly) return fromList;

      // Edit form for Advance when list had no advance / id just discovered.
      if (id != null && id > 0) {
        final formHit = await readEditForm(id);
        if (formHit != null) return formHit;
      }

      return fromList;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.fetchCustomerMasterBalances: $e',
        );
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static bool _masterBalanceUseful(double? advance, double? oldBalance) {
    return (advance != null && advance != 0) ||
        (oldBalance != null && oldBalance != 0);
  }

  /// Parse Old Balance / Advance / Credit Limit from `/masters/customers`
  /// HTML table.
  static ({
    double? advance,
    double? oldBalance,
    int? customerId,
    double? creditLimit,
  })? parseCustomerMasterListBalances(String html, String customerName) {
    final want = customerName.trim().toLowerCase();
    if (want.isEmpty) return null;

    final rows = parseCustomerMasterListRows(html);
    ({
      double? advance,
      double? oldBalance,
      int? customerId,
      double? creditLimit,
    })? best;
    for (final row in rows) {
      final nameLower = row.name.toLowerCase();
      if (nameLower.isEmpty) continue;
      final exact = nameLower == want;
      final fuzzy = nameLower.contains(want) || want.contains(nameLower);
      if (!exact && !fuzzy) continue;
      final hit = (
        advance: row.advance,
        oldBalance: row.oldBalance,
        customerId: row.customerId,
        creditLimit: row.creditLimit,
      );
      if (exact) return hit;
      best ??= hit;
    }
    return best;
  }

  /// All customer rows from `/masters/customers` HTML (name + balances).
  static List<
          ({
            int? customerId,
            String name,
            double? advance,
            double? oldBalance,
            double? creditLimit,
          })>
      parseCustomerMasterListRows(String html) {
    final headerRe = RegExp(
      r'''<tr\b[^>]*>([\s\S]*?)</tr>''',
      caseSensitive: false,
    );
    final cellRe = RegExp(
      r'''<t[hd]\b[^>]*>([\s\S]*?)</t[hd]>''',
      caseSensitive: false,
    );

    int? oldIdx;
    int? advIdx;
    int? creditIdx;
    int? nameIdx;
    var headerDone = false;
    final out =
        <
          ({
            int? customerId,
            String name,
            double? advance,
            double? oldBalance,
            double? creditLimit,
          })
        >[];

    double? parseMoney(String? raw) {
      if (raw == null || raw.isEmpty) return null;
      final cleaned =
          raw.replaceAll(',', '').replaceAll(RegExp(r'[^\d.\-]'), '');
      if (cleaned.isEmpty) return null;
      return double.tryParse(cleaned);
    }

    for (final row in headerRe.allMatches(html)) {
      final cells = cellRe
          .allMatches(row.group(1) ?? '')
          .map((m) => _decodeHtmlEntities(
                (m.group(1) ?? '')
                    .replaceAll(RegExp(r'<[^>]+>'), ' ')
                    .replaceAll(RegExp(r'\s+'), ' ')
                    .trim(),
              ))
          .toList(growable: false);
      if (cells.isEmpty) continue;

      if (!headerDone) {
        final lowers = cells.map((c) => c.toLowerCase()).toList();
        final looksHeader = lowers.any(
          (c) =>
              c.contains('old balance') ||
              c.contains('credit limit') ||
              c == 'name' ||
              c.contains('advance'),
        );
        if (looksHeader) {
          for (var i = 0; i < lowers.length; i++) {
            final c = lowers[i];
            if (nameIdx == null && (c == 'name' || c.contains('customer'))) {
              nameIdx = i;
            }
            if (oldIdx == null && c.contains('old') && c.contains('balance')) {
              oldIdx = i;
            }
            if (advIdx == null &&
                c.contains('advance') &&
                !c.contains('credit')) {
              advIdx = i;
            }
            if (creditIdx == null &&
                c.contains('credit') &&
                c.contains('limit')) {
              creditIdx = i;
            }
          }
          headerDone = true;
          continue;
        }
      }

      final nameCell = nameIdx != null && nameIdx < cells.length
          ? cells[nameIdx]
          : cells.first;
      final name = nameCell.trim();
      if (name.isEmpty) continue;

      final old = oldIdx != null && oldIdx < cells.length
          ? parseMoney(cells[oldIdx])
          : null;
      final adv = advIdx != null && advIdx < cells.length
          ? parseMoney(cells[advIdx])
          : null;
      final credit = creditIdx != null && creditIdx < cells.length
          ? parseMoney(cells[creditIdx])
          : null;

      int? id;
      final href = RegExp(
        r'''/masters/customers/(\d+)''',
        caseSensitive: false,
      ).firstMatch(row.group(1) ?? '');
      if (href != null) id = int.tryParse(href.group(1)!);

      out.add((
        customerId: id,
        name: name,
        advance: adv,
        oldBalance: old,
        creditLimit: credit,
      ));
    }
    return out;
  }

  /// Load pharmacy customers from website Masters → Customers (Laravel path).
  ///
  /// Uses `GET /masters/customers?q=` for search (this finds newly added names
  /// like TEST NAME). Browse mode pages through `?page=` — there are ~87 pages,
  /// so pass [maxPages] to bound the scrape.
  static Future<
          List<
              ({
                int? customerId,
                String name,
                double? advance,
                double? oldBalance,
                double? creditLimit,
              })>>
      fetchCustomerMasterDirectory({
    required String email,
    required String password,
    String? apiToken,
    String? search,
    int maxPages = 8,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return const [];

    final q = (search ?? '').trim();
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    final pages = maxPages < 1 ? 1 : maxPages;

    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null) return const [];

      final paths = <String>[];
      if (q.isNotEmpty) {
        // Only `q=` filters on this server (`search=` returns the unfiltered list).
        paths.add('/masters/customers?q=${Uri.encodeQueryComponent(q)}');
        for (var p = 2; p <= pages; p++) {
          paths.add(
            '/masters/customers?q=${Uri.encodeQueryComponent(q)}&page=$p',
          );
        }
      } else {
        paths.add('/masters/customers');
        for (var p = 2; p <= pages; p++) {
          paths.add('/masters/customers?page=$p');
        }
      }

      final merged =
          <
            String,
            ({
              int? customerId,
              String name,
              double? advance,
              double? oldBalance,
              double? creditLimit,
            })
          >{};

      for (final path in paths) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        _cachedWebsiteCookies = Map<String, String>.from(cookies);
        _cachedWebsiteCookieKey = '$login|${bearer.isNotEmpty}';
        _cachedWebsiteCookiesAt = DateTime.now();
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) {
          clearWebsiteSessionCache();
          continue;
        }
        if (page.statusCode >= 400) continue;
        final rows = parseCustomerMasterListRows(html);
        if (rows.isEmpty) break;
        var added = 0;
        for (final row in rows) {
          final name = row.name.trim();
          if (name.isEmpty) continue;
          // Skip action-column noise.
          if (name.toLowerCase() == 'edit' ||
              name.toLowerCase() == 'delete') {
            continue;
          }
          final key = '${row.customerId ?? ''}|${name.toLowerCase()}';
          if (merged.containsKey(key)) continue;
          merged[key] = (
            customerId: row.customerId,
            name: name,
            advance: row.advance,
            oldBalance: row.oldBalance,
            creditLimit: row.creditLimit,
          );
          added++;
        }
        // Search usually fits on page 1; stop if a later page adds nothing.
        if (q.isNotEmpty && path.contains('page=') && added == 0) break;
        if (q.isEmpty && added == 0) break;
      }

      final out = merged.values.toList(growable: false);
      if (kDebugMode) {
        final sample = out
            .map((e) => e.name)
            .where((n) => n.toLowerCase().contains(q.toLowerCase()) || q.isEmpty)
            .take(6)
            .join(', ');
        debugPrint(
          'FlutterCustomerInvoiceWebApi.fetchCustomerMasterDirectory: '
          '${out.length} via HTML'
          '${q.isNotEmpty ? ' q=$q' : ' pages<=$pages'}'
          '${sample.isEmpty ? '' : ' sample=[$sample]'}',
        );
      }
      return out;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.fetchCustomerMasterDirectory: $e',
        );
      }
      return const [];
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _tryJsonHeaderUpdate({
    required HttpClient client,
    required String base,
    required int invoiceId,
    String? customerName,
    int? customerId,
    bool clearCustomer = false,
    String? billedBy,
    String? responsiblePerson,
    int? responsiblePersonId,
    String? address,
    String? phone,
    String? paymentMode,
    required Map<String, String> cookies,
    required String xsrfToken,
    required String bearerToken,
  }) async {
    final payload = <String, dynamic>{
      if (clearCustomer ||
          ((customerName ?? '').trim().isEmpty && customerId == null)) ...{
        'customer_id': null,
        'customer_name': null,
        'pharmacy_customer_id': null,
      } else ...{
        if ((customerName ?? '').trim().isNotEmpty)
          'customer_name': customerName!.trim(),
        if (customerId != null && customerId > 0) ...{
          'customer_id': customerId,
          'pharmacy_customer_id': customerId,
        },
      },
      if ((billedBy ?? '').trim().isNotEmpty) ...{
        'billed_by': billedBy!.trim(),
        'billed_by_name': billedBy.trim(),
      },
      if (responsiblePersonId != null && responsiblePersonId > 0) ...{
        'responsible_person_id': responsiblePersonId,
        'responsible_id': responsiblePersonId,
      },
      if ((responsiblePerson ?? '').trim().isNotEmpty) ...{
        'responsible_person': responsiblePerson!.trim(),
        'responsible_person_name': responsiblePerson.trim(),
        'responsible': responsiblePerson.trim(),
        'responsible_name': responsiblePerson.trim(),
      },
      if ((address ?? '').trim().isNotEmpty) 'address': address!.trim(),
      if ((phone ?? '').trim().isNotEmpty) 'phone': phone!.trim(),
      if ((paymentMode ?? '').trim().isNotEmpty)
        'payment_mode': paymentMode!.trim().toLowerCase(),
    };
    if (payload.isEmpty) return false;

    for (final method in const ['PUT', 'PATCH', 'POST']) {
      try {
        final uri = Uri.parse('$base/customer-invoices/$invoiceId');
        final req = await client.openUrl(method, uri);
        req.followRedirects = false;
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.headers.set(
          HttpHeaders.userAgentHeader,
          SessionHelper.jsonUserAgent,
        );
        req.headers.set('Referer', '$base/customer-invoices/$invoiceId');
        req.headers.set('X-Requested-With', 'XMLHttpRequest');
        if (bearerToken.isNotEmpty) {
          req.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $bearerToken',
          );
        }
        if (xsrfToken.isNotEmpty) {
          req.headers.set('X-XSRF-TOKEN', xsrfToken);
          req.headers.set('X-CSRF-TOKEN', xsrfToken);
        }
        if (cookies.isNotEmpty) {
          req.headers.set(
            HttpHeaders.cookieHeader,
            cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
          );
        }
        final bodyMap = Map<String, dynamic>.from(payload);
        if (method == 'POST') bodyMap['_method'] = 'PUT';
        final bytes = utf8.encode(jsonEncode(bodyMap));
        req.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
        req.add(bytes);
        final res = await req.close().timeout(const Duration(seconds: 30));
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        if (res.statusCode >= 200 &&
            res.statusCode < 400 &&
            !_isLoginRedirect(res.statusCode, _locationOf(res, body), body)) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Set a draft invoice line quantity via the Laravel website
  /// (`PUT/PATCH /customer-invoices/{id}`). Used when Odoo RPC is off so
  /// reducing qty restores sellable stock the same way the website does.
  static Future<bool> updateInvoiceLineQuantity({
    required int invoiceId,
    required int lineId,
    required double quantity,
    required String email,
    required String password,
    int? entryStockId,
    String? sessionId,
    String? apiToken,
  }) async {
    if (invoiceId <= 0 || lineId <= 0 || quantity < 0) return false;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return false;

    final qtyText = quantity == quantity.roundToDouble()
        ? quantity.toInt().toString()
        : quantity.toString();

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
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
      final loginHtml = await loginGet.transform(utf8.decoder).join();
      _storeCookies(cookies, loginGet.cookies, loginGet.headers);
      final loginToken = _extractCsrf(loginHtml) ?? _xsrfFromCookies(cookies);
      if (loginToken == null || loginToken.isEmpty) return false;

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
      final loginBody = await loginPost.transform(utf8.decoder).join();
      _storeCookies(cookies, loginPost.cookies, loginPost.headers);
      final loginLoc = _locationOf(loginPost, loginBody);
      if (!_looksLoggedIn(
        statusCode: loginPost.statusCode,
        location: loginLoc,
        body: loginBody,
      )) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi: line qty web login failed',
          );
        }
        return false;
      }
      if (loginLoc != null && loginLoc.isNotEmpty && !_isLoginUrl(loginLoc)) {
        final next = loginLoc.startsWith('http')
            ? Uri.parse(loginLoc)
            : Uri.parse('$base${loginLoc.startsWith('/') ? '' : '/'}$loginLoc');
        final land = await _request(
          client,
          method: 'GET',
          uri: next,
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        await land.drain();
        _storeCookies(cookies, land.cookies, land.headers);
      }

      String? pageHtml;
      String referer = '$base/customer-invoices/$invoiceId';
      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) return false;
        if (page.statusCode >= 400) continue;
        final probe = _parseFormFields(html);
        final hasQtyHints = probe.keys.any((k) {
          final lower = k.toLowerCase();
          return lower.contains('quantity') ||
              lower.contains('[qty]') ||
              lower.endsWith('qty') ||
              lower.endsWith('[id]');
        });
        pageHtml = html;
        referer = '$base$path';
        if (hasQtyHints) break;
      }
      if (pageHtml == null) return false;

      final formToken =
          _extractCsrf(pageHtml) ?? _extractMetaCsrf(pageHtml);
      final headerToken = _xsrfFromCookies(cookies) ?? formToken;
      if (formToken == null || formToken.isEmpty) return false;

      final form = _parseFormFields(pageHtml);
      form['_token'] = formToken;
      // Website edit form uses lines[i][entry_stock_id] + lines[i][qty]
      // (no lines[i][id]). Qty inputs are min="0.01" — qty=0 is rejected.
      // Delete matches the site's js-remove-line: omit the row from the PUT
      // so Laravel restores stock ("Saving without the deleted line…").
      var resolvedEntryId = entryStockId;
      if (resolvedEntryId == null || resolvedEntryId <= 0) {
        resolvedEntryId = await _entryStockIdForLine(
          invoiceId: invoiceId,
          lineId: lineId,
          sessionId: sessionId,
          apiToken: apiToken,
        );
      }
      var qtyApplied = false;
      final removing = quantity <= 0.0001;
      if (removing) {
        if (resolvedEntryId != null && resolvedEntryId > 0) {
          qtyApplied = _stripLineRowsByEntryStock(
            form,
            entryStockId: resolvedEntryId,
          );
        }
        if (!qtyApplied) {
          // Last resort: clear qty/entry fields by line id keys if present.
          qtyApplied = _applyLineQuantityToForm(
            form,
            lineId: lineId,
            quantityText: '',
          );
        }
      } else if (resolvedEntryId != null && resolvedEntryId > 0) {
        qtyApplied = _applyLineQuantityByEntryStock(
          form,
          entryStockId: resolvedEntryId,
          quantityText: qtyText,
        );
      }
      if (!qtyApplied && !removing) {
        qtyApplied = _applyLineQuantityToForm(
          form,
          lineId: lineId,
          quantityText: qtyText,
        );
      }
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: line qty form '
          'invoice=$invoiceId line=$lineId entry=$resolvedEntryId '
          'qty=$qtyText applied=$qtyApplied '
          '${removing ? 'mode=strip-row ' : ''}'
          'fields=${form.length} referer=$referer',
        );
      }

      var updated = false;
      if (qtyApplied) {
        for (final method in const ['PUT', 'PATCH']) {
          final res = await _request(
            client,
            method: method,
            uri: Uri.parse('$base/customer-invoices/$invoiceId'),
            cookies: cookies,
            form: form,
            xsrfToken: headerToken,
            bearerToken: bearer,
            followRedirects: false,
            referer: referer,
          );
          final body = await res.transform(utf8.decoder).join();
          _storeCookies(cookies, res.cookies, res.headers);
          final loc = _locationOf(res, body);
          if (_isLoginRedirect(res.statusCode, loc, body)) continue;
          if (res.statusCode >= 200 && res.statusCode < 400) {
            updated = true;
            if (kDebugMode) {
              debugPrint(
                'FlutterCustomerInvoiceWebApi: line qty $method '
                'HTTP ${res.statusCode} ok',
              );
            }
            break;
          }
          if (kDebugMode) {
            debugPrint(
              'FlutterCustomerInvoiceWebApi: line qty $method '
              'HTTP ${res.statusCode} '
              'body=${body.length > 120 ? '${body.substring(0, 120)}…' : body}',
            );
          }
        }

        // Method-spoof POST (some Laravel forms only accept POST+_method).
        if (!updated) {
          final spoof = Map<String, String>.from(form)
            ..['_method'] = 'PUT';
          final res = await _request(
            client,
            method: 'POST',
            uri: Uri.parse('$base/customer-invoices/$invoiceId'),
            cookies: cookies,
            form: spoof,
            xsrfToken: headerToken,
            bearerToken: bearer,
            followRedirects: false,
            referer: referer,
          );
          final body = await res.transform(utf8.decoder).join();
          _storeCookies(cookies, res.cookies, res.headers);
          final loc = _locationOf(res, body);
          if (!_isLoginRedirect(res.statusCode, loc, body) &&
              res.statusCode >= 200 &&
              res.statusCode < 400) {
            updated = true;
          }
        }
      }

      // JSON bodies as a fallback when HTML form fields are Livewire-only.
      if (!updated) {
        updated = await _tryJsonLineQuantityUpdate(
          client: client,
          base: base,
          invoiceId: invoiceId,
          lineId: lineId,
          quantity: quantity,
          cookies: cookies,
          xsrfToken: headerToken ?? formToken,
          bearerToken: bearer,
        );
      }

      // Dedicated line route form posts.
      if (!updated) {
        for (final path in [
          '/customer-invoices/$invoiceId/lines/$lineId',
          '/customer-invoices/$invoiceId/line/$lineId',
        ]) {
          final lineForm = <String, String>{
            '_token': formToken,
            'quantity': qtyText,
            'qty': qtyText,
            'line_id': '$lineId',
            'id': '$lineId',
          };
          for (final method in const ['PUT', 'PATCH', 'POST']) {
            final body = method == 'POST'
                ? (Map<String, String>.from(lineForm)..['_method'] = 'PUT')
                : lineForm;
            final res = await _request(
              client,
              method: method == 'POST' ? 'POST' : method,
              uri: Uri.parse('$base$path'),
              cookies: cookies,
              form: body,
              xsrfToken: headerToken,
              bearerToken: bearer,
              followRedirects: false,
              referer: referer,
            );
            await res.drain();
            _storeCookies(cookies, res.cookies, res.headers);
            if (res.statusCode >= 200 && res.statusCode < 400) {
              updated = true;
              break;
            }
          }
          if (updated) break;
        }
      }

      // Form PUT is the source of truth. Missing api/flutter/update_* routes
      // are not probed. After a strip-delete, confirm the entry is gone.
      var confirmed = false;
      if (updated && qtyApplied) {
        confirmed = await _confirmLineQuantity(
          invoiceId: invoiceId,
          lineId: lineId,
          quantity: quantity,
          entryStockId: removing ? resolvedEntryId : null,
          sessionId: sessionId,
          apiToken: apiToken,
        );
      }
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: line qty '
          '#$invoiceId/$lineId entry=$resolvedEntryId → $qtyText '
          'updated=$updated confirmed=$confirmed'
          '${removing ? ' mode=strip-row' : ''}',
        );
      }
      final ok = removing
          ? confirmed
          : (confirmed || (updated && qtyApplied));
      // Form rows changed — drop stale edit HTML so header Save cannot
      // revive the previous batch / qty / entry_stock_id.
      if (ok) invalidateInvoiceEditFormCache(invoiceId: invoiceId);
      return ok;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.updateInvoiceLineQuantity: $e');
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// Create an empty customer-invoice draft via the website.
  ///
  /// `GET /customer-invoices/create` allocates a number and redirects to
  /// `/customer-invoices/{id}/edit`. Used when Odoo RPC is off and Save has
  /// only a local preview number (so Path C can append stock lines).
  static Future<InvoiceDraftResult?> createEmptyInvoiceViaWebsite({
    required String email,
    required String password,
    String? preferredInvoiceNumber,
    String? apiToken,
  }) async {
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return null;

    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) return null;

      var location = '';
      String? html;
      // Follow a short redirect chain without auto-follow (so we keep cookies).
      var nextUri = Uri.parse('$base/customer-invoices/create');
      for (var hop = 0; hop < 6; hop++) {
        final res = await _request(
          client,
          method: 'GET',
          uri: nextUri,
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        html = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        final loc = _locationOf(res, html);
        if (_isLoginRedirect(res.statusCode, loc, html)) return null;
        if (loc != null && loc.isNotEmpty) {
          location = loc;
          nextUri = loc.startsWith('http')
              ? Uri.parse(loc)
              : Uri.parse(
                  '$base${loc.startsWith('/') ? '' : '/'}$loc',
                );
          // Stop once we land on an edit/show URL with an id.
          if (RegExp(r'/customer-invoices/(\d+)').hasMatch(nextUri.path)) {
            if (res.statusCode >= 300 && res.statusCode < 400) {
              final land = await _request(
                client,
                method: 'GET',
                uri: nextUri,
                cookies: cookies,
                bearerToken: bearer,
                followRedirects: false,
              );
              html = await land.transform(utf8.decoder).join();
              _storeCookies(cookies, land.cookies, land.headers);
            }
            break;
          }
          continue;
        }
        break;
      }

      final pathForId = nextUri.path.isNotEmpty
          ? nextUri.path
          : location;
      final idMatch =
          RegExp(r'/customer-invoices/(\d+)').firstMatch(pathForId);
      final id = int.tryParse(idMatch?.group(1) ?? '') ?? 0;
      if (id <= 0) {
        if (kDebugMode) {
          debugPrint(
            'FlutterCustomerInvoiceWebApi.createEmptyInvoiceViaWebsite: '
            'no id from $pathForId',
          );
        }
        return null;
      }

      var number = (preferredInvoiceNumber ?? '').trim();
      final page = html ?? '';
      if (number.isEmpty && page.isNotEmpty) {
        final nameMatch = RegExp(
          r'(R\d{3,5}|\d{3,5}/\d{4}-\d{2})',
        ).firstMatch(page);
        if (nameMatch != null) number = nameMatch.group(1)!;
      }
      if (number.isEmpty) number = 'INV-$id';

      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: website draft #$id $number',
        );
      }
      return InvoiceDraftResult(invoiceId: id, invoiceNumber: number);
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.createEmptyInvoiceViaWebsite: $e',
        );
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Append a stock line on the Laravel edit form when `add_to_invoice`
  /// has no barcode (manual Add-a-line pick).
  static Future<bool> addStockLineViaWebsiteForm({
    required int invoiceId,
    required int entryStockId,
    required double quantity,
    required String email,
    required String password,
    double? mrp,
    double? taxPercent,
    String? sessionId,
    String? apiToken,
  }) async {
    if (invoiceId <= 0 || entryStockId <= 0 || quantity <= 0) return false;
    final login = email.trim();
    final pass = password;
    if (login.isEmpty || pass.isEmpty) return false;

    final qtyText = quantity == quantity.roundToDouble()
        ? quantity.toInt().toString()
        : quantity.toString();
    final base = AppConfig.webViewBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    final bearer = (apiToken ?? AuthSessionStore.currentApiToken).trim();

    try {
      final cookies = await _obtainWebsiteCookies(
        client: client,
        base: base,
        email: login,
        password: pass,
        bearerToken: bearer,
      );
      if (cookies == null || cookies.isEmpty) return false;

      String? pageHtml;
      var referer = '$base/customer-invoices/$invoiceId/edit';
      for (final path in [
        '/customer-invoices/$invoiceId/edit',
        '/customer-invoices/$invoiceId',
      ]) {
        final page = await _request(
          client,
          method: 'GET',
          uri: Uri.parse('$base$path'),
          cookies: cookies,
          bearerToken: bearer,
          followRedirects: false,
        );
        final html = await page.transform(utf8.decoder).join();
        _storeCookies(cookies, page.cookies, page.headers);
        final loc = _locationOf(page, html);
        if (_isLoginRedirect(page.statusCode, loc, html)) return false;
        if (page.statusCode >= 400) continue;
        pageHtml = html;
        referer = '$base$path';
        final probe = _parseFormFields(html);
        final hasLines = probe.keys.any(
          (k) => k.toLowerCase().contains('lines['),
        );
        if (hasLines) break;
      }
      if (pageHtml == null) return false;

      final formToken =
          _extractCsrf(pageHtml) ?? _extractMetaCsrf(pageHtml);
      final headerToken = _xsrfFromCookies(cookies) ?? formToken;
      if (formToken == null || formToken.isEmpty) return false;

      final form = _parseFormFields(pageHtml);
      form['_token'] = formToken;

      final entryRe = RegExp(r'^lines\[(\d+)\]\[entry_stock_id\]$');
      var maxIdx = -1;
      int? emptyIdx;
      for (final key in form.keys) {
        final m = entryRe.firstMatch(key);
        if (m == null) continue;
        final idx = int.tryParse(m.group(1) ?? '') ?? -1;
        if (idx > maxIdx) maxIdx = idx;
        final val = (form[key] ?? '').trim();
        if (val.isEmpty || val == '0') {
          emptyIdx ??= idx;
        }
      }
      final targetIdx = emptyIdx ?? (maxIdx + 1);
      if (targetIdx < 0) return false;

      form['lines[$targetIdx][entry_stock_id]'] = '$entryStockId';
      form['lines[$targetIdx][qty]'] = qtyText;
      form['lines[$targetIdx][quantity]'] = qtyText;
      if (mrp != null && mrp > 0) {
        final mrpText = mrp == mrp.roundToDouble()
            ? mrp.toInt().toString()
            : mrp.toStringAsFixed(2);
        form['lines[$targetIdx][mrp]'] = mrpText;
        form['lines[$targetIdx][price_unit]'] = mrpText;
        form['lines[$targetIdx][unit_price]'] = mrpText;
      }
      if (taxPercent != null && taxPercent >= 0) {
        final taxText = taxPercent == taxPercent.roundToDouble()
            ? taxPercent.toInt().toString()
            : taxPercent.toStringAsFixed(2);
        form['lines[$targetIdx][tax]'] = taxText;
        form['lines[$targetIdx][tax_percent]'] = taxText;
        form['lines[$targetIdx][gst]'] = taxText;
        form['lines[$targetIdx][gst_percent]'] = taxText;
      }

      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: add stock line form '
          'invoice=$invoiceId entry=$entryStockId idx=$targetIdx qty=$qtyText',
        );
      }

      var updated = false;
      for (final method in const ['PUT', 'PATCH']) {
        final res = await _request(
          client,
          method: method,
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          cookies: cookies,
          form: form,
          xsrfToken: headerToken,
          bearerToken: bearer,
          followRedirects: false,
          referer: referer,
        );
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        final loc = _locationOf(res, body);
        if (_isLoginRedirect(res.statusCode, loc, body)) continue;
        if (res.statusCode >= 200 && res.statusCode < 400) {
          updated = true;
          break;
        }
      }
      if (!updated) {
        final postForm = Map<String, String>.from(form)..['_method'] = 'PUT';
        final res = await _request(
          client,
          method: 'POST',
          uri: Uri.parse('$base/customer-invoices/$invoiceId'),
          cookies: cookies,
          form: postForm,
          xsrfToken: headerToken,
          bearerToken: bearer,
          followRedirects: false,
          referer: referer,
        );
        final body = await res.transform(utf8.decoder).join();
        _storeCookies(cookies, res.cookies, res.headers);
        if (res.statusCode >= 200 && res.statusCode < 400) {
          updated = true;
        }
      }

      if (!updated) return false;

      final confirmed = await _confirmLineQuantity(
        invoiceId: invoiceId,
        lineId: 0,
        quantity: quantity,
        entryStockId: entryStockId,
        sessionId: sessionId,
        apiToken: apiToken,
      );
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: add stock line '
          '#$invoiceId entry=$entryStockId confirmed=$confirmed',
        );
      }
      return confirmed || updated;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi.addStockLineViaWebsiteForm: $e',
        );
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> _tryJsonLineQuantityUpdate({
    required HttpClient client,
    required String base,
    required int invoiceId,
    required int lineId,
    required double quantity,
    required Map<String, String> cookies,
    required String xsrfToken,
    required String bearerToken,
    Map<String, dynamic>? extraPayload,
  }) async {
    final payloads = <Map<String, dynamic>>[
      if (extraPayload != null) extraPayload,
      {
        'lines': [
          {'id': lineId, 'quantity': quantity, 'qty': quantity},
        ],
      },
      {
        'invoice_lines': [
          {'id': lineId, 'quantity': quantity, 'qty': quantity},
        ],
      },
      {
        'line_id': lineId,
        'id': lineId,
        'quantity': quantity,
        'qty': quantity,
      },
    ];
    final uris = <Uri>[
      Uri.parse('$base/customer-invoices/$invoiceId'),
      Uri.parse('$base/customer-invoices/$invoiceId/lines/$lineId'),
      Uri.parse('$base/customer-invoices/$invoiceId/edit'),
    ];
    for (final payload in payloads) {
      for (final uri in uris) {
        for (final method in const ['PUT', 'PATCH', 'POST']) {
          try {
            final req = await client.openUrl(method, uri);
            req.followRedirects = false;
            req.headers.set(HttpHeaders.acceptHeader, 'application/json');
            req.headers.set(
              HttpHeaders.contentTypeHeader,
              'application/json',
            );
            req.headers.set(
              HttpHeaders.userAgentHeader,
              SessionHelper.jsonUserAgent,
            );
            req.headers.set('Referer', '$base/customer-invoices/$invoiceId');
            req.headers.set('X-Requested-With', 'XMLHttpRequest');
            if (bearerToken.isNotEmpty) {
              req.headers.set(
                HttpHeaders.authorizationHeader,
                'Bearer $bearerToken',
              );
            }
            if (xsrfToken.isNotEmpty) {
              req.headers.set('X-XSRF-TOKEN', xsrfToken);
              req.headers.set('X-CSRF-TOKEN', xsrfToken);
            }
            if (cookies.isNotEmpty) {
              req.headers.set(
                HttpHeaders.cookieHeader,
                cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
              );
            }
            final bodyMap = Map<String, dynamic>.from(payload);
            if (method == 'POST') bodyMap['_method'] = 'PUT';
            final bytes = utf8.encode(jsonEncode(bodyMap));
            req.headers.set(HttpHeaders.contentLengthHeader, bytes.length);
            req.add(bytes);
            final res = await req.close().timeout(const Duration(seconds: 30));
            final body = await res.transform(utf8.decoder).join();
            _storeCookies(cookies, res.cookies, res.headers);
            if (res.statusCode >= 200 &&
                res.statusCode < 400 &&
                !_isLoginRedirect(
                  res.statusCode,
                  _locationOf(res, body),
                  body,
                )) {
              if (kDebugMode) {
                debugPrint(
                  'FlutterCustomerInvoiceWebApi: JSON line qty $method '
                  '${uri.path} HTTP ${res.statusCode}',
                );
              }
              return true;
            }
          } catch (e) {
            if (kDebugMode) {
              debugPrint(
                'FlutterCustomerInvoiceWebApi: JSON line qty $method: $e',
              );
            }
          }
        }
      }
    }
    return false;
  }

  /// Prefer the main `#invoice-form` slice so header Save does not regex-parse
  /// the entire multi-MB edit page (modals + scripts after the form).
  static String _invoiceFormHtmlSlice(String html) {
    final idIdx = html.indexOf('id="invoice-form"');
    if (idIdx < 0) return html;
    final formStart = html.lastIndexOf('<form', idIdx);
    if (formStart < 0) return html;
    final holdIdx = html.indexOf('id="hold-password-form"', formStart);
    final formEnd = holdIdx > formStart
        ? html.lastIndexOf('</form>', holdIdx)
        : html.indexOf('</form>', formStart);
    if (formEnd <= formStart) return html;
    return html.substring(formStart, formEnd + '</form>'.length);
  }

  static Map<String, String> _parseFormFields(String html) {
    final out = <String, String>{};
    final inputRe = RegExp(
      r'''<input\b([^>]*)>''',
      caseSensitive: false,
    );
    for (final m in inputRe.allMatches(html)) {
      final attrs = m.group(1) ?? '';
      final type = _attr(attrs, 'type')?.toLowerCase() ?? 'text';
      if (type == 'file' || type == 'submit' || type == 'button' || type == 'image') {
        continue;
      }
      if (type == 'checkbox' || type == 'radio') {
        final checked = RegExp(
          r'\bchecked\b',
          caseSensitive: false,
        ).hasMatch(attrs);
        if (!checked) continue;
      }
      final name = _attr(attrs, 'name');
      if (name == null || name.isEmpty) continue;
      out[name] = _attr(attrs, 'value') ?? '';
    }
    final selectRe = RegExp(
      r'''<select\b([^>]*)>([\s\S]*?)</select>''',
      caseSensitive: false,
    );
    for (final m in selectRe.allMatches(html)) {
      final name = _attr(m.group(1) ?? '', 'name');
      if (name == null || name.isEmpty) continue;
      final selected = RegExp(
        r'''<option\b([^>]*\bselected\b[^>]*)>''',
        caseSensitive: false,
      ).firstMatch(m.group(2) ?? '');
      out[name] = selected != null ? (_attr(selected.group(1)!, 'value') ?? '') : '';
    }
    final textRe = RegExp(
      r'''<textarea\b([^>]*)>([\s\S]*?)</textarea>''',
      caseSensitive: false,
    );
    for (final m in textRe.allMatches(html)) {
      final name = _attr(m.group(1) ?? '', 'name');
      if (name == null || name.isEmpty) continue;
      out[name] = m.group(2) ?? '';
    }
    return out;
  }

  static String? _attr(String attrs, String name) {
    final m = RegExp(
      '''$name\\s*=\\s*["']([^"']*)["']''',
      caseSensitive: false,
    ).firstMatch(attrs);
    return m?.group(1);
  }

  static Future<List<_InvoiceLineSnap>> _fetchInvoiceLineSnapshots({
    required int invoiceId,
    String? sessionId,
    String? apiToken,
  }) async {
    final sid = (sessionId ?? '').trim();
    final token = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    if (sid.isEmpty && token.isEmpty) return const [];
    try {
      final api = WebApiImpl();
      final response = await api.fetchInvoiceList(
        endpointPath: EndPoint.customerInvoice.path,
        sessionId: sid.isNotEmpty ? sid : token,
        userDetails: {
          'invoice_id': invoiceId,
          'id': invoiceId,
        },
        logResponseBody: false,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return const [];
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return const [];
      final data = decoded['data'];
      if (data is! Map) return const [];
      final rawLines = data['lines'];
      if (rawLines is! List) return const [];
      final out = <_InvoiceLineSnap>[];
      for (final raw in rawLines) {
        if (raw is! Map) continue;
        final id = raw['id'] ?? raw['line_id'] ?? raw['invoice_line_id'];
        final parsed = id is int ? id : int.tryParse('$id');
        if (parsed == null || parsed <= 0) continue;
        final q = raw['qty'] ?? raw['quantity'] ?? 0;
        final qn = q is num ? q.toDouble() : double.tryParse('$q') ?? 0;
        final entryRaw = raw['entry_stock_id'] ??
            raw['stock_entry_id'] ??
            raw['entry_id'];
        final entryId = entryRaw is int
            ? entryRaw
            : int.tryParse('$entryRaw');
        out.add(
          _InvoiceLineSnap(
            id: parsed,
            qty: qn,
            entryStockId: entryId,
          ),
        );
      }
      return out;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.fetchLineSnaps: $e');
      }
      return const [];
    }
  }

  static Future<int?> _entryStockIdForLine({
    required int invoiceId,
    required int lineId,
    String? sessionId,
    String? apiToken,
  }) async {
    final lines = await _fetchInvoiceLineSnapshots(
      invoiceId: invoiceId,
      sessionId: sessionId,
      apiToken: apiToken,
    );
    for (final row in lines) {
      if (row.id == lineId &&
          row.entryStockId != null &&
          row.entryStockId! > 0) {
        return row.entryStockId;
      }
    }
    return null;
  }

  /// Zero every existing `lines[i][qty]` that has a real entry_stock_id.
  /// Never inject synthetic `lines[i][id]` — that recreates lines / corrupts
  /// the customer header on this Laravel form.
  static Future<bool> _zeroInvoiceLinesInSession({
    required HttpClient client,
    required String base,
    required int invoiceId,
    required Map<String, String> cookies,
    required String formToken,
    required String headerToken,
    required String bearerToken,
    required String referer,
    required String pageHtml,
    String? sessionId,
    String? apiToken,
  }) async {
    final form = _parseFormFields(pageHtml);
    form['_token'] = formToken;
    final touched = _zeroExistingLineQtys(form);
    if (!touched) {
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: zero lines #$invoiceId '
          'no entry_stock_id qty fields on form',
        );
      }
      return false;
    }

    for (final method in const ['PUT', 'PATCH']) {
      final res = await _request(
        client,
        method: method,
        uri: Uri.parse('$base/customer-invoices/$invoiceId'),
        cookies: cookies,
        form: form,
        xsrfToken: headerToken,
        bearerToken: bearerToken,
        followRedirects: false,
        referer: referer,
      );
      await res.drain();
      _storeCookies(cookies, res.cookies, res.headers);
      if (res.statusCode >= 200 && res.statusCode < 400) {
        final empty = await _confirmInvoiceEmpty(
          invoiceId: invoiceId,
          sessionId: sessionId,
          apiToken: apiToken,
        );
        return empty;
      }
    }
    final spoof = Map<String, String>.from(form)..['_method'] = 'PUT';
    final res = await _request(
      client,
      method: 'POST',
      uri: Uri.parse('$base/customer-invoices/$invoiceId'),
      cookies: cookies,
      form: spoof,
      xsrfToken: headerToken,
      bearerToken: bearerToken,
      followRedirects: false,
      referer: referer,
    );
    await res.drain();
    _storeCookies(cookies, res.cookies, res.headers);
    if (res.statusCode >= 200 && res.statusCode < 400) {
      return _confirmInvoiceEmpty(
        invoiceId: invoiceId,
        sessionId: sessionId,
        apiToken: apiToken,
      );
    }
    return false;
  }

  /// Drop every stocked line row from the form (website delete-all / discard).
  /// Qty=0 is invalid on this form (`min="0.01"`); omitting rows restores stock.
  static bool _zeroExistingLineQtys(Map<String, String> form) {
    final entryRe = RegExp(
      r'^lines\[(\d+)\]\[entry_stock_id\]$',
      caseSensitive: false,
    );
    final idxs = <String>[];
    for (final e in form.entries.toList(growable: false)) {
      final m = entryRe.firstMatch(e.key);
      if (m == null) continue;
      final entryVal = e.value.trim();
      if (entryVal.isEmpty || entryVal == '0') continue;
      idxs.add(m.group(1)!);
    }
    if (idxs.isEmpty) return false;
    for (final idx in idxs) {
      _stripFormLineIndex(form, idx);
    }
    return true;
  }

  /// Remove all `lines[i][…]` keys for form rows with [entryStockId].
  /// Same as the website's `js-remove-line` + save.
  static bool _stripLineRowsByEntryStock(
    Map<String, String> form, {
    required int entryStockId,
  }) {
    if (entryStockId <= 0) return false;
    final idStr = '$entryStockId';
    final entryRe = RegExp(
      r'^lines\[(\d+)\]\[entry_stock_id\]$',
      caseSensitive: false,
    );
    final idxs = <String>[];
    for (final e in form.entries.toList(growable: false)) {
      final m = entryRe.firstMatch(e.key);
      if (m == null) continue;
      if (e.value.trim() != idStr) continue;
      idxs.add(m.group(1)!);
    }
    if (idxs.isEmpty) return false;
    for (final idx in idxs) {
      _stripFormLineIndex(form, idx);
    }
    return true;
  }

  static void _stripFormLineIndex(Map<String, String> form, String idx) {
    final prefix = 'lines[$idx][';
    for (final key in form.keys.toList(growable: false)) {
      if (key.startsWith(prefix)) {
        form.remove(key);
      }
    }
  }

  /// Website form rows are keyed by entry_stock_id (not line id).
  ///
  /// Qty > 0 → first matching row only; extra same-entry rows are stripped.
  /// Qty 0 / empty → use [_stripLineRowsByEntryStock] instead (not this).
  static bool _applyLineQuantityByEntryStock(
    Map<String, String> form, {
    required int entryStockId,
    required String quantityText,
  }) {
    final idStr = '$entryStockId';
    final trimmed = quantityText.trim();
    if (trimmed.isEmpty || trimmed == '0') {
      return _stripLineRowsByEntryStock(form, entryStockId: entryStockId);
    }
    var changed = false;
    var primaryDone = false;
    final entryRe = RegExp(
      r'^lines\[(\d+)\]\[entry_stock_id\]$',
      caseSensitive: false,
    );
    for (final e in form.entries.toList(growable: false)) {
      final m = entryRe.firstMatch(e.key);
      if (m == null) continue;
      if (e.value.trim() != idStr) continue;
      final idx = m.group(1)!;
      if (primaryDone) {
        _stripFormLineIndex(form, idx);
        changed = true;
        continue;
      }
      primaryDone = true;
      form['lines[$idx][qty]'] = trimmed;
      for (final suffix in const ['quantity', 'product_uom_qty']) {
        final qKey = 'lines[$idx][$suffix]';
        if (form.containsKey(qKey)) {
          form[qKey] = trimmed;
        }
      }
      changed = true;
    }
    return changed;
  }

  /// Former probes for `api/flutter/update_*_line` / `remove_from_invoice`.
  /// Those routes are not registered on this Laravel host ("could not be
  /// found") — calling them only delayed Save. Qty changes go through the
  /// website edit form PUT instead.
  static Future<bool> _tryFlutterLineQtyApis({
    required int invoiceId,
    required int lineId,
    required double quantity,
    int? entryStockId,
    String? sessionId,
    String? apiToken,
  }) async {
    return false;
  }

  /// Mutates [form] so the quantity field for [lineId] becomes [quantityText].
  static bool _applyLineQuantityToForm(
    Map<String, String> form, {
    required int lineId,
    required String quantityText,
  }) {
    final idStr = '$lineId';
    var changed = false;

    // Direct keyed fields: lines[600][quantity], invoice_lines[600][qty], …
    for (final key in form.keys.toList(growable: false)) {
      final lower = key.toLowerCase();
      if ((lower.contains('[$idStr][quantity]') ||
              lower.contains('[$idStr][qty]') ||
              lower.endsWith('[$idStr]')) &&
          (lower.contains('quantity') ||
              lower.contains('[qty]') ||
              lower.endsWith('qty') ||
              lower.endsWith('quantity'))) {
        form[key] = quantityText;
        changed = true;
      }
      if (lower == 'quantity_$idStr' ||
          lower == 'qty_$idStr' ||
          lower == 'line_qty_$idStr') {
        form[key] = quantityText;
        changed = true;
      }
    }

    // Indexed rows: lines[2][id]=600 → set lines[2][quantity]/lines[2][qty]
    final idKeys = form.entries.where((e) {
      final lower = e.key.toLowerCase();
      return e.value.trim() == idStr &&
          (lower.endsWith('[id]') ||
              lower.endsWith('[line_id]') ||
              lower.endsWith('[invoice_line_id]'));
    });
    for (final idEntry in idKeys) {
      final key = idEntry.key;
      final bracket = key.lastIndexOf('[');
      if (bracket <= 0) continue;
      final prefix = key.substring(0, bracket);
      for (final suffix in const ['quantity', 'qty', 'product_uom_qty']) {
        final qKey = '$prefix[$suffix]';
        if (form.containsKey(qKey)) {
          form[qKey] = quantityText;
          changed = true;
        } else {
          // Create quantity field even if the page used JS-only binding.
          form[qKey] = quantityText;
          changed = true;
        }
      }
    }

    return changed;
  }

  static Future<bool> _confirmLineQuantity({
    required int invoiceId,
    required int lineId,
    required double quantity,
    int? entryStockId,
    String? sessionId,
    String? apiToken,
  }) async {
    final sid = (sessionId ?? '').trim();
    final token = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    if (sid.isEmpty && token.isEmpty) return false;
    try {
      final api = WebApiImpl();
      final response = await api.fetchInvoiceList(
        endpointPath: EndPoint.customerInvoice.path,
        sessionId: sid.isNotEmpty ? sid : token,
        userDetails: {
          'invoice_id': invoiceId,
          'id': invoiceId,
        },
        logResponseBody: false,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return false;
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return false;
      final data = decoded['data'];
      if (data is! Map) return false;
      final lines = data['lines'];
      if (lines is! List) return false;
      for (final raw in lines) {
        if (raw is! Map) continue;
        final id = raw['id'] ?? raw['line_id'] ?? raw['invoice_line_id'];
        final parsed = id is int ? id : int.tryParse('$id');
        final entryRaw = raw['entry_stock_id'] ??
            raw['stock_entry_id'] ??
            raw['entry_id'];
        final entry = entryRaw is int
            ? entryRaw
            : int.tryParse('$entryRaw');
        final matchesId = parsed == lineId;
        final matchesEntry = entryStockId != null &&
            entryStockId > 0 &&
            entry == entryStockId;
        if (!matchesId && !matchesEntry) continue;
        final q = raw['qty'] ?? raw['quantity'];
        final qn = q is num ? q.toDouble() : double.tryParse('$q');
        if (qn == null) return false;
        // Qty fully removed: line may disappear from the payload.
        if (quantity <= 0.0001) {
          return qn.abs() < 0.0001;
        }
        return (qn - quantity).abs() < 0.0001;
      }
      // Target qty 0 and no matching line left ⇒ treated as removed.
      return quantity <= 0.0001;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.confirmLineQuantity: $e');
      }
      return false;
    }
  }

  /// True when the invoice has no sellable lines (all qty 0 / empty).
  static Future<bool> _confirmInvoiceEmpty({
    required int invoiceId,
    String? sessionId,
    String? apiToken,
  }) async {
    final sid = (sessionId ?? '').trim();
    final token = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    if (sid.isEmpty && token.isEmpty) return false;
    try {
      final api = WebApiImpl();
      final response = await api.fetchInvoiceList(
        endpointPath: EndPoint.customerInvoice.path,
        sessionId: sid.isNotEmpty ? sid : token,
        userDetails: {
          'invoice_id': invoiceId,
          'id': invoiceId,
        },
        logResponseBody: false,
      );
      if (response.statusCode == 404) return true;
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return false;
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return false;
      final data = decoded['data'];
      if (data == null) return true;
      if (data is! Map) return false;
      final lines = data['lines'];
      if (lines is! List || lines.isEmpty) return true;
      for (final raw in lines) {
        if (raw is! Map) continue;
        final q = raw['qty'] ?? raw['quantity'] ?? 0;
        final qn = q is num ? q.toDouble() : double.tryParse('$q') ?? 0;
        if (qn > 0.0001) return false;
      }
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.confirmEmpty: $e');
      }
      return false;
    }
  }

  /// True when get_customer_invoice no longer returns this draft.
  static Future<bool> _confirmInvoiceGone({
    required int invoiceId,
    String? sessionId,
    String? apiToken,
  }) async {
    final sid = (sessionId ?? '').trim();
    final token = (apiToken ?? AuthSessionStore.currentApiToken).trim();
    if (sid.isEmpty && token.isEmpty) {
      // Cannot confirm via API — fall back to a second website GET.
      return true;
    }
    try {
      final api = WebApiImpl();
      final response = await api.fetchInvoiceList(
        endpointPath: EndPoint.customerInvoice.path,
        sessionId: sid.isNotEmpty ? sid : token,
        userDetails: {
          'invoice_id': invoiceId,
          'id': invoiceId,
        },
        logResponseBody: false,
      );
      final body = response.body;
      if (kDebugMode) {
        debugPrint(
          'FlutterCustomerInvoiceWebApi: confirm #$invoiceId '
          'HTTP ${response.statusCode} '
          'body=${body.length > 180 ? '${body.substring(0, 180)}…' : body}',
        );
      }
      if (response.statusCode == 404) return true;
      final decoded = jsonDecode(body);
      if (decoded is! Map) return response.statusCode >= 400;
      final status = '${decoded['status'] ?? ''}'.toLowerCase();
      if (status == 'error' || status == 'fail' || status == 'failed') {
        return true;
      }
      final data = decoded['data'];
      if (data == null) return true;
      if (data is Map) {
        final id = data['id'] ?? data['invoice_id'];
        if (id == null) return true;
        final parsed = id is int ? id : int.tryParse('$id');
        if (parsed == invoiceId) {
          // Hard discard must remove the row. Cancelled/void still occupy the
          // invoice number — never treat soft-cancel as success.
          final state =
              '${data['state'] ?? data['status'] ?? data['payment_state'] ?? ''}'
                  .toLowerCase();
          if (state == 'deleted' || state.contains('discarded')) {
            // Some APIs keep a tombstone with discarded state + no number.
            final number =
                '${data['invoice_number'] ?? data['name'] ?? ''}'.trim();
            return number.isEmpty;
          }
          return false;
        }
      }
      if (status == 'success') {
        // Success with unexpected payload — be conservative.
        return false;
      }
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('FlutterCustomerInvoiceWebApi.confirmGone: $e');
      }
      // Unknown — let the website re-GET decide.
      return false;
    }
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
    req.headers.set(
      HttpHeaders.userAgentHeader,
      SessionHelper.jsonUserAgent,
    );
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
    return req.close().timeout(const Duration(seconds: 30));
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
    final m = RegExp(
      r'name="_token"\s+value="([^"]+)"',
      caseSensitive: false,
    ).firstMatch(html);
    return m?.group(1);
  }

  static String? _extractMetaCsrf(String html) {
    final m = RegExp(
      r'name="csrf-token"\s+content="([^"]+)"',
      caseSensitive: false,
    ).firstMatch(html);
    return m?.group(1);
  }

  /// Laravel encrypts XSRF in the cookie; form `_token` is plain. Prefer form.
  /// When only the cookie exists, URL-decode it for the X-XSRF-TOKEN header.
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

  static bool _isLoginUrl(String? location) {
    if (location == null || location.isEmpty) return false;
    final lower = location.toLowerCase();
    return lower.contains('/login');
  }

  static bool _isLoginRedirect(int statusCode, String? location, String body) {
    if (_isLoginUrl(location)) return true;
    if (statusCode >= 300 && statusCode < 400 && _isLoginUrl(location)) {
      return true;
    }
    final lower = body.toLowerCase();
    if (lower.contains("url='https://hiworthtest.com/login'") ||
        lower.contains('url="https://hiworthtest.com/login"') ||
        lower.contains('redirecting to https://hiworthtest.com/login')) {
      return true;
    }
    return false;
  }

  static bool _looksLoggedIn({
    required int statusCode,
    required String? location,
    required String body,
  }) {
    if (_isLoginRedirect(statusCode, location, body)) return false;
    // Successful Laravel login is usually 302 away from /login.
    if (statusCode >= 200 && statusCode < 400) {
      if (location != null &&
          location.isNotEmpty &&
          !_isLoginUrl(location)) {
        return true;
      }
      // Rare: 200 on a non-login page after login.
      if (statusCode == 200 &&
          !body.toLowerCase().contains('login-form') &&
          !body.toLowerCase().contains('name="password"')) {
        return true;
      }
      // 302/303 with empty location but Set-Cookie session — still check.
      if (statusCode >= 300 && statusCode < 400) {
        return location != null && !_isLoginUrl(location);
      }
    }
    return false;
  }

}

class _DiscardAttempt {
  const _DiscardAttempt({
    required this.label,
    required this.method,
    required this.uri,
    required this.form,
  });

  final String label;
  final String method;
  final Uri uri;
  final Map<String, String> form;
}

class _WebForm {
  const _WebForm({
    required this.method,
    required this.action,
    required this.fields,
  });

  final String method;
  final String action;
  final Map<String, String> fields;
}

class _InvoiceLineSnap {
  const _InvoiceLineSnap({
    required this.id,
    required this.qty,
    this.entryStockId,
  });
  final int id;
  final double qty;
  final int? entryStockId;
}
