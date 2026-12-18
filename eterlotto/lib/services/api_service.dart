import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:eterlotto/models/post.dart';
import 'package:eterlotto/models/comment.dart';
import 'package:eterlotto/services/cache_service.dart';
import 'package:eterlotto/services/push_notification_service.dart';
import 'package:eterlotto/services/session_expired_handler.dart';
import 'package:eterlotto/services/ad_service.dart';

import '../utils/secure_storage_helper.dart';
import '../config/app_config.dart';

enum _TokenRefreshResult { success, expired, temporaryFailure }

class ApiService {
  static String get baseUrl => AppConfig.baseUrl;
  static final _storage = AppSecureStorage.instance;

  static const Duration _requestTimeout = Duration(seconds: 10);
  static const Duration _refreshTimeout = Duration(seconds: 6);
  static Future<_TokenRefreshResult>? _refreshFuture;
  static Future<void>? _sessionExpiryFuture;
  static bool _isLoggingOut = false;
  static final Map<String, Future<List<dynamic>>> _loteriasInFlight = {};
  static final Map<String, Future<Map<String, Map<String, dynamic>>>>
      _jugadasInfoInFlight = {};
  static final Map<int, Future<Map<String, dynamic>>>
      _subscriptionStatusInFlight = {};

  static const List<String> _profileStorageKeys = [
    'name',
    'email',
    'pais_id',
    'pais_nombre',
    'departamento_id',
    'departamento_nombre',
    'avatar_url',
    'auth_provider',
    'telefono',
    'idioma',
  ];

  /// Antes de sustituir la sesión, elimina sólo el perfil de la cuenta previa.
  /// Los tokens se escriben después y las cachés estructuradas permanecen
  /// aisladas por user_id, por lo que no pueden cruzarse entre cuentas.
  static Future<void> _clearPreviousProfileIfAccountChanged(
    dynamic userId,
  ) async {
    final incoming = userId?.toString().trim();
    if (incoming == null || incoming.isEmpty) return;
    final previous = (await _storage.read(key: 'user_id'))?.trim();
    if (previous == null || previous.isEmpty || previous == incoming) return;
    for (final key in _profileStorageKeys) {
      await _storage.delete(key: key);
    }
  }

  static Future<void> _cacheProfileForUser(
    dynamic userId,
    dynamic rawUser,
  ) async {
    final normalizedUserId = userId?.toString().trim();
    if (normalizedUserId == null ||
        normalizedUserId.isEmpty ||
        rawUser is! Map) {
      return;
    }
    await CacheService.setJson(
      CacheService.perfilUsuarioKey(normalizedUserId),
      Map<String, dynamic>.from(rawUser),
    );
  }

  /// Headers dinámicos, con o sin token
  static Future<Map<String, String>> _getHeaders({bool withAuth = true}) async {
    final token = withAuth ? await _storage.read(key: "auth_token") : null;

    return {
      "Content-Type": "application/json",
      if (withAuth && token != null && token.isNotEmpty)
        "Authorization": "Bearer $token",
    };
  }

  static Future<Map<String, dynamic>> login(
    String email,
    String password,
  ) async {
    try {
      final response = await post("/login", {
        "email": email,
        "password": password,
      }, withAuth: false);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        final accessToken = data["access_token"];
        final refreshToken = data["refresh_token"];
        final user = data["user"];

        final userId = user?["id"];
        final userName = user?["name"];
        final userEmail = user?["email"];
        final paisId = user?["pais_id"];
        final paisNombre = user?["pais_nombre"];
        final departamentoId = user?["departamento_id"];
        final departamentoNombre = user?["departamento_nombre"];

        if (accessToken != null) {
          await _clearPreviousProfileIfAccountChanged(userId);
          await _storage.write(key: "auth_token", value: accessToken);
          if (refreshToken != null) {
            await _storage.write(key: "refresh_token", value: refreshToken);
          }

          if (userId != null) {
            await _storage.write(key: "user_id", value: userId.toString());
          }
          if (userName != null) {
            await _storage.write(key: "name", value: userName);
          }
          if (userEmail != null) {
            await _storage.write(key: "email", value: userEmail);
          }
          if (paisId != null) {
            await _storage.write(key: "pais_id", value: paisId.toString());
          }
          if (paisNombre != null) {
            await _storage.write(key: "pais_nombre", value: paisNombre);
          }
          if (departamentoId != null) {
            await _storage.write(
              key: "departamento_id",
              value: departamentoId.toString(),
            );
          }
          if (departamentoNombre != null) {
            await _storage.write(
              key: "departamento_nombre",
              value: departamentoNombre,
            );
          }

          final avatarUrl = user?["avatar_url"];
          if (avatarUrl != null && avatarUrl.toString().isNotEmpty) {
            await _storage.write(
              key: "avatar_url",
              value: avatarUrl.toString(),
            );
          }
          final authProvider = user?["auth_provider"];
          if (authProvider != null) {
            await _storage.write(
              key: "auth_provider",
              value: authProvider.toString(),
            );
          }
          final telefono = user?["telefono"];
          if (telefono != null) {
            await _storage.write(key: "telefono", value: telefono.toString());
          }
          final idioma = user?["idioma"];
          if (idioma != null) {
            await _storage.write(key: "idioma", value: idioma.toString());
          }
          await _cacheProfileForUser(userId, user);
          unawaited(AdService.instance.setRewardUser(userId?.toString()));

          // 🔥 Sincronizar token FCM con el usuario autenticado
          PushNotificationService.syncToken();

          return {
            'success': true,
            'access_token': accessToken,
            'refresh_token': refreshToken,
            'user_id': userId?.toString(),
            'name': userName,
            'email': userEmail,
            'pais_id': paisId?.toString(),
            'pais_nombre': paisNombre,
            'departamento_id': departamentoId?.toString(),
            'departamento_nombre': departamentoNombre,
            'avatar_url': avatarUrl,
            'auth_provider': authProvider,
            'is_premium': user?['is_premium'] == true,
          };
        }

        return {
          'success': false,
          'error': 'No access_token in response',
          'message': 'No access_token in response',
        };
      } else {
        String errorDetail = 'Credenciales inválidas';
        try {
          final errBody = jsonDecode(response.body);
          if (errBody is Map) {
            errorDetail =
                errBody['detail']?.toString() ??
                errBody['message']?.toString() ??
                errorDetail;
          }
        } catch (_) {}
        return {
          'success': false,
          'error': errorDetail,
          'message': errorDetail,
          'statusCode': response.statusCode,
        };
      }
    } catch (e) {
      return {'success': false, 'error': e.toString(), 'message': e.toString()};
    }
  }

  static Future<Map<String, dynamic>> socialLogin(
    String provider,
    String token,
  ) async {
    try {
      Future<http.Response> request() => post(
        "/auth/social-login",
        {"provider": provider, "token": token},
        withAuth: false,
        // El backend puede despertar en frío; 10 segundos es insuficiente
        // para un intercambio OAuth aunque el teléfono tenga Internet.
        timeout: const Duration(seconds: 25),
      );

      http.Response response;
      try {
        response = await request();
      } on TimeoutException {
        // El intercambio es idempotente: un único reintento evita obligar al
        // usuario a tocar Google repetidas veces cuando el servidor despierta.
        await Future<void>.delayed(const Duration(milliseconds: 700));
        response = await request();
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        final accessToken = data["access_token"];
        final refreshToken = data["refresh_token"];
        final user = data["user"];

        final userId = user?["id"];
        final userName = user?["name"];
        final userEmail = user?["email"];
        final paisId = user?["pais_id"];
        final paisNombre = user?["pais_nombre"];
        final departamentoId = user?["departamento_id"];
        final departamentoNombre = user?["departamento_nombre"];

        if (accessToken != null) {
          await _clearPreviousProfileIfAccountChanged(userId);
          await _storage.write(key: "auth_token", value: accessToken);
          if (refreshToken != null) {
            await _storage.write(key: "refresh_token", value: refreshToken);
          }

          if (userId != null) {
            await _storage.write(key: "user_id", value: userId.toString());
          }
          if (userName != null) {
            await _storage.write(key: "name", value: userName);
          }
          if (userEmail != null) {
            await _storage.write(key: "email", value: userEmail);
          }
          if (paisId != null) {
            await _storage.write(key: "pais_id", value: paisId.toString());
          }
          if (paisNombre != null) {
            await _storage.write(key: "pais_nombre", value: paisNombre);
          }
          if (departamentoId != null) {
            await _storage.write(
              key: "departamento_id",
              value: departamentoId.toString(),
            );
          }
          if (departamentoNombre != null) {
            await _storage.write(
              key: "departamento_nombre",
              value: departamentoNombre,
            );
          }

          final avatarUrl = user?["avatar_url"];
          if (avatarUrl != null && avatarUrl.toString().isNotEmpty) {
            await _storage.write(
              key: "avatar_url",
              value: avatarUrl.toString(),
            );
          }
          final authProvider = user?["auth_provider"] ?? provider;
          await _storage.write(
            key: "auth_provider",
            value: authProvider.toString(),
          );
          await _cacheProfileForUser(userId, user);
          unawaited(AdService.instance.setRewardUser(userId?.toString()));

          // 🔥 Sincronizar token FCM con el usuario autenticado
          PushNotificationService.syncToken();

          return {
            'success': true,
            'access_token': accessToken,
            'refresh_token': refreshToken,
            'user': user,
          };
        }
        return {'success': false, 'error': 'No access_token in response'};
      } else {
        return {
          'success': false,
          'error': 'Social login failed with status ${response.statusCode}',
        };
      }
    } on TimeoutException {
      return {
        'success': false,
        'error':
            'El servicio tardó demasiado en responder. Verifica tu red e inténtalo de nuevo.',
      };
    } catch (e) {
      return {'success': false, 'error': e.toString()};
    }
  }

  /// 🔓 LOGOUT
  static Future<void> logout() async {
    _isLoggingOut = true;
    try {
      final activeUserId = (await _storage.read(key: 'user_id'))?.trim();
      if (activeUserId != null && activeUserId.isNotEmpty) {
        // Eliminar sólo datos privados de la cuenta actual. Catálogos,
        // resultados y demás cachés públicas se conservan para uso offline.
        await CacheService.invalidarCachesDeJugadas(userId: activeUserId);
        await Future.wait([
          for (final key in [
            CacheService.perfilUsuarioKey(activeUserId),
            CacheService.subscriptionStatusKey(activeUserId),
            CacheService.notificacionesUsuarioKey(activeUserId),
            CacheService.favoritosPublicidadKey(activeUserId),
            CacheService.misAnunciosKey(activeUserId),
          ])
            CacheService.removeJson(key),
        ]);
      }

      await Future.wait([
        AdService.instance.clearRewardUser(),
        for (final key in [
          'auth_token',
          'refresh_token',
          'user_id',
          ..._profileStorageKeys,
        ])
          _storage.delete(key: key),
      ]);
    } finally {
      // Mantiene la protección unos instantes por si alguna petición en vuelo
      // termina justo después de limpiar el almacenamiento local.
      Future<void>.delayed(const Duration(seconds: 2), () {
        _isLoggingOut = false;
      });
    }
  }

  /// 🔑 Obtener token guardado
  static Future<String?> getToken() async {
    return await _storage.read(key: "auth_token");
  }

  /// Intentar refrescar el access_token usando refresh_token.
  /// Las solicitudes concurrentes comparten una única llamada HTTP.
  ///
  /// - access vencido + refresh válido: renovación silenciosa.
  /// - refresh vencido/revocado: limpia la sesión y muestra ingreso nuevamente.
  /// - timeout/5xx: NO expulsa al usuario; se trata como fallo temporal.
  static Future<bool> refreshAccessToken() async {
    if (_isLoggingOut) return false;
    final result = await _refreshAccessTokenOutcome();
    if (result == _TokenRefreshResult.expired && !_isLoggingOut) {
      await _handleExpiredSession();
    }
    return result == _TokenRefreshResult.success;
  }

  static Future<_TokenRefreshResult> _refreshAccessTokenOutcome() async {
    if (_isLoggingOut) return _TokenRefreshResult.temporaryFailure;
    final inFlight = _refreshFuture;
    if (inFlight != null) return inFlight;

    final future = _refreshAccessTokenInternal();
    _refreshFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshFuture, future)) _refreshFuture = null;
    }
  }

  static Future<_TokenRefreshResult> _refreshAccessTokenInternal() async {
    if (_isLoggingOut) return _TokenRefreshResult.temporaryFailure;

    final tokens = await Future.wait([
      _storage.read(key: "auth_token"),
      _storage.read(key: "refresh_token"),
    ]);
    final accessToken = tokens[0]?.trim();
    final refreshToken = tokens[1]?.trim();

    // Si ya no hay tokens en almacenamiento local es porque la sesión ya fue
    // cerrada manualmente; no debe mostrarse el diálogo de "sesión caducada".
    if ((accessToken == null || accessToken.isEmpty) &&
        (refreshToken == null || refreshToken.isEmpty)) {
      return _TokenRefreshResult.temporaryFailure;
    }

    if (refreshToken == null || refreshToken.isEmpty) {
      return _TokenRefreshResult.expired;
    }

    try {
      final response = await http
          .post(
            Uri.parse("$baseUrl/refresh"),
            headers: {"Content-Type": "application/json"},
            body: jsonEncode({"refresh_token": refreshToken}),
          )
          .timeout(_refreshTimeout);

      if (_isLoggingOut) {
        return _TokenRefreshResult.temporaryFailure;
      }

      if (response.statusCode == 401 || response.statusCode == 403) {
        final currentRefresh = (await _storage.read(key: "refresh_token"))?.trim();
        if (currentRefresh == null || currentRefresh.isEmpty) {
          return _TokenRefreshResult.temporaryFailure;
        }
        return _TokenRefreshResult.expired;
      }

      // Un 5xx, 400/404 accidental o cualquier respuesta temporal
      // no debe cerrar la sesión del usuario.
      if (response.statusCode != 200) {
        return _TokenRefreshResult.temporaryFailure;
      }

      final data = jsonDecode(response.body);
      final newAccessToken = data["access_token"];
      final newRefreshToken = data["refresh_token"];
      if (newAccessToken == null || newAccessToken.toString().isEmpty) {
        return _TokenRefreshResult.temporaryFailure;
      }

      await _storage.write(key: "auth_token", value: newAccessToken.toString());
      if (newRefreshToken != null && newRefreshToken.toString().isNotEmpty) {
        await _storage.write(
          key: "refresh_token",
          value: newRefreshToken.toString(),
        );
      }

      try {
        final parts = newAccessToken.toString().split('.');
        if (parts.length == 3) {
          final payload = utf8.decode(
            base64Url.decode(base64Url.normalize(parts[1])),
          );
          final pData = jsonDecode(payload);
          final sub = pData['sub'];
          if (sub != null) {
            await _storage.write(key: "user_id", value: sub.toString());
          }
        }
      } catch (_) {
        // El sub ya existe en el almacenamiento de la sesión; no bloquear
        // una renovación válida sólo por un error local de decodificación.
      }

      return _TokenRefreshResult.success;
    } on TimeoutException {
      return _TokenRefreshResult.temporaryFailure;
    } catch (_) {
      return _TokenRefreshResult.temporaryFailure;
    }
  }

  static Future<void> _handleExpiredSession() async {
    if (_isLoggingOut) return;
    final inFlight = _sessionExpiryFuture;
    if (inFlight != null) return inFlight;

    final future = _expireSessionInternal();
    _sessionExpiryFuture = future;
    try {
      await future;
    } finally {
      if (identical(_sessionExpiryFuture, future)) {
        _sessionExpiryFuture = null;
      }
    }
  }

  static Future<void> _expireSessionInternal() async {
    if (_isLoggingOut) return;
    await logout();
    await SessionExpiredHandler.show();
  }

  /// ✅ Validar si el access token local sigue vigente.
  static Future<bool> isTokenValid() async {
    final token = await getToken();
    if (token == null || token.isEmpty) return false;

    try {
      final parts = token.split('.');
      if (parts.length != 3) return false;

      final payload = utf8.decode(
        base64Url.decode(base64Url.normalize(parts[1])),
      );
      final data = jsonDecode(payload);

      final exp = data['exp'];
      final tokenType = data['token_type'];
      if (exp == null || tokenType != 'access') return false;

      final expiryDate = DateTime.fromMillisecondsSinceEpoch(exp * 1000);
      return DateTime.now().isBefore(expiryDate);
    } catch (_) {
      return false;
    }
  }

  /// 🔁 Asegura sesión válida.
  /// El usuario sólo ve login si el refresh fue rechazado definitivamente;
  /// una caída de red/backend no destruye la sesión local.
  static Future<bool> ensureValidSession() async {
    try {
      if (await isTokenValid()) return true;
      return await refreshAccessToken();
    } catch (_) {
      return false;
    }
  }

  /// Elimina la cuenta autenticada.
  ///
  /// Debe pasar siempre por el DELETE genérico porque allí se agrega el
  /// Bearer token y se reintenta automáticamente después de refrescarlo
  /// cuando el access token expiró.
  static Future<Map<String, dynamic>> deleteUser(int userId) async {
    final response = await delete(
      '/users/$userId',
      withAuth: true,
      timeout: const Duration(seconds: 20),
    );

    Map<String, dynamic> payload = <String, dynamic>{};
    if (response.body.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          payload = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {
        // El status HTTP sigue siendo la fuente de verdad si el body
        // no tiene JSON válido.
      }
    }

    if (response.statusCode == 200) {
      return payload;
    }

    final detail = payload['detail']?.toString().trim();
    throw Exception(
      detail != null && detail.isNotEmpty
          ? detail
          : 'delete_user_http_${response.statusCode}',
    );
  }

  /// 🔥 Actualizar el token de notificaciones FCM (ID del celular)
  static Future<bool> updateFCMToken(String fcmToken) async {
    final userId = await getUserId();
    if (userId == null || fcmToken.trim().isEmpty) return false;

    try {
      final response = await post("/users/fcm_token", {
        "user_id": userId,
        "fcm_token": fcmToken.trim(),
      });
      return response.statusCode == 200;
    } catch (e) {
      debugPrint('[FCM] token sync failed: ${e.runtimeType}');
      return false;
    }
  }

  static Future<bool> clearFCMToken({String? accessToken}) async {
    try {
      final token = accessToken?.trim().isNotEmpty == true
          ? accessToken!.trim()
          : (await getToken())?.trim();
      if (token == null || token.isEmpty) return false;

      final response = await http
          .delete(
            Uri.parse("$baseUrl/users/fcm_token"),
            headers: {
              "Content-Type": "application/json",
              "Authorization": "Bearer $token",
            },
          )
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200;
    } catch (e) {
      debugPrint('[FCM] token clear failed: ${e.runtimeType}');
      return false;
    }
  }

  static Future<http.Response> testPushNotification() {
    return post("/notifications/test-push", const {});
  }

  static Future<Map<String, dynamic>> updateUser(
    int userId,
    Map<String, dynamic> updateData,
  ) async {
    await ensureValidSession();
    final response = await http.put(
      Uri.parse('$baseUrl/users/$userId'),
      headers: await _getHeaders(withAuth: true),
      body: json.encode(updateData),
    );

    if (response.statusCode == 200) {
      final Map<String, dynamic> jsonData = json.decode(response.body);

      final Map<String, dynamic> rawUser = jsonData['user'];

      return {
        "success": jsonData['success'] as bool? ?? false,
        "message": jsonData['message']?.toString() ?? '',
        "user": {
          "id": (rawUser['id'] is int)
              ? rawUser['id']
              : int.tryParse(rawUser['id'].toString()) ?? 0,
          "name": rawUser['name']?.toString() ?? '',
          "email": rawUser['email']?.toString() ?? '',
          "pais_id": (rawUser['pais_id'] is int)
              ? rawUser['pais_id']
              : int.tryParse(rawUser['pais_id'].toString()),
          "pais_nombre": rawUser['pais_nombre']?.toString() ?? '',
          "departamento_id": (rawUser['departamento_id'] is int)
              ? rawUser['departamento_id']
              : int.tryParse(rawUser['departamento_id'].toString()),
          "departamento_nombre":
              rawUser['departamento_nombre']?.toString() ?? '',
          "avatar_url": rawUser['avatar_url']?.toString(),
          "auth_provider": rawUser['auth_provider']?.toString(),
          "telefono": rawUser['telefono']?.toString(),
          "idioma": rawUser['idioma']?.toString(),
        },
      };
    } else {
      final Map<String, dynamic> errorData = json.decode(response.body);
      final String errorMsg =
          errorData['detail']?.toString() ?? 'Error al actualizar usuario';
      throw Exception(errorMsg);
    }
  }

  // 📷 Subir foto de perfil al backend -> Supabase Storage
  static Future<String> uploadProfileImage(String filePath) async {
    await ensureValidSession();
    final token = await getToken();
    if (token == null || token.isEmpty) {
      throw Exception('Debes iniciar sesión para subir una foto');
    }

    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/users/avatar/upload'),
    );
    request.headers['Authorization'] = 'Bearer $token';
    request.files.add(await http.MultipartFile.fromPath('file', filePath));

    final streamed = await request.send().timeout(const Duration(seconds: 30));
    final response = await http.Response.fromStream(streamed);

    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      decoded = null;
    }

    if ((response.statusCode == 200 || response.statusCode == 201) &&
        decoded is Map &&
        decoded['url'] != null) {
      return decoded['url'].toString();
    }

    final detail = decoded is Map
        ? (decoded['detail'] ?? decoded['message'])
        : response.body;
    throw Exception(detail ?? 'No fue posible subir la foto de perfil');
  }

  /// 🖼️ Obtener avatar guardado
  static Future<String?> getAvatarUrl() async {
    return await _storage.read(key: "avatar_url");
  }

  /// 🔒 Obtener proveedor de autenticación guardado
  static Future<String?> getAuthProvider() async {
    return await _storage.read(key: "auth_provider");
  }

  /// 🔑 Obtener userId guardado (con fallback robusto a JWT)
  static Future<int?> getUserId() async {
    try {
      final userIdStr = await _storage.read(key: "user_id");
      if (userIdStr != null && userIdStr.isNotEmpty && userIdStr != "null") {
        final parsed = int.tryParse(userIdStr);
        if (parsed != null && parsed > 0) return parsed;
      }
    } catch (_) {
      // The cached ID is optional: its read may fail while the token is valid.
    }

    try {
      // Fallback: Decodificar el token de autenticación
      final token = await getToken();
      if (token != null && token.isNotEmpty) {
        final parts = token.split('.');
        if (parts.length == 3) {
          final payload = utf8.decode(
            base64Url.decode(base64Url.normalize(parts[1])),
          );
          final data = jsonDecode(payload);
          final sub = data['sub'] ?? data['user_id'] ?? data['id'];
          if (sub != null) {
            final parsed = int.tryParse(sub.toString());
            if (parsed != null && parsed > 0) {
              try {
                await _storage.write(key: "user_id", value: parsed.toString());
              } catch (_) {
                // Repairing the local copy must not discard a recovered ID.
              }
              return parsed;
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// 📅 Calcular o normalizar la fecha del próximo sorteo para guardar jugadas
  static String getProximoSorteoFecha(
    String loteriaName, {
    String? fechaPrediccion,
    String? ultimoSorteoFecha,
  }) {
    if (fechaPrediccion != null && fechaPrediccion.trim().isNotEmpty) {
      final clean = fechaPrediccion.trim().split("T").first;
      if (clean.length >= 10 &&
          RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(clean.substring(0, 10))) {
        return clean.substring(0, 10);
      }
    }

    DateTime baseDate = DateTime.now();
    if (ultimoSorteoFecha != null && ultimoSorteoFecha.trim().isNotEmpty) {
      final clean = ultimoSorteoFecha.trim().split("T").first;
      final parsed = DateTime.tryParse(clean);
      if (parsed != null) {
        baseDate = parsed;
      }
    }

    final DateTime next = baseDate.add(const Duration(days: 1));
    return "${next.year}-${next.month.toString().padLeft(2, '0')}-${next.day.toString().padLeft(2, '0')}";
  }

  /// 🎲 Crear una jugada usando el endpoint unificado.
  ///
  /// `loteriaRoute` identifica el motor/dataset y `loteriaId` la lotería
  /// concreta. No se traducen aliases ni nombres de loterías en el cliente.
  static Future<Map<String, dynamic>> crearJugadaGenerica(
    String loteriaRoute,
    List<int> numeros,
    String userId, {
    int? loteriaId,
    List<int>? specialNumbers,
    int? balotaRoja,
    String? fechaSorteo,
  }) async {
    if (userId.isEmpty) {
      throw Exception("El userId enviado está vacío");
    }

    final route = loteriaRoute.trim().toLowerCase();
    if (route.isEmpty && loteriaId == null) {
      throw Exception("La jugada requiere loteriaRoute o loteriaId");
    }

    // `numeros` es posicional: principales primero y especiales después.
    // Nunca se deduplica por valor; un mismo valor puede existir en universos
    // distintos y debe conservar su posición.
    final especiales =
        specialNumbers ??
        (balotaRoja != null ? <int>[balotaRoja] : const <int>[]);
    final List<int> numerosParaGuardar = [...numeros, ...especiales];

    final Map<String, dynamic> payload = {
      "numeros": numerosParaGuardar,
      "user_id": userId,
      if (route.isNotEmpty) "loteria_route": route,
      if (loteriaId != null) "loteria_id": loteriaId,
    };
    if (fechaSorteo != null && fechaSorteo.isNotEmpty) {
      payload["fecha_sorteo"] = fechaSorteo;
      payload["fecha"] = fechaSorteo;
    }

    final response = await post(
      "/jugadas",
      payload,
      withAuth: true,
      timeout: _requestTimeout,
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      if (route.isNotEmpty) {
        await CacheService.registrarJugadaOptimista(
          route,
          userId: userId,
          loteriaId: loteriaId,
        );
      }
      await CacheService.invalidarCachesDeJugadas(
        specificRoute: route.isNotEmpty ? route : null,
        specificLotteryId: loteriaId,
        userId: userId,
        preserveRouteJugadas: true,
        preserveSelector: true,
      );
      final data = jsonDecode(response.body);
      if (data is Map<String, dynamic>) {
        return data;
      }
      return {"status": "ok"};
    }

    throw Exception(
      "Error al crear jugada: ${response.statusCode} ${response.body}",
    );
  }

  static Future<List<dynamic>> listarJugadasGenerica(
    String loteriaRoute, {
    String? fecha,
    int? loteriaId,
    int retries = 3,
    int delayMs = 500,
  }) async {
    final userId = await getUserId();
    if (userId == null) return [];

    final route = loteriaRoute.trim().toLowerCase();
    if (route.isEmpty && loteriaId == null) {
      throw Exception("La consulta requiere loteriaRoute o loteriaId");
    }

    final queryParameters = <String, String>{
      "user_id": userId.toString(),
      "t": DateTime.now().millisecondsSinceEpoch.toString(),
      if (route.isNotEmpty) "loteria": route,
      if (loteriaId != null) "loteria_id": loteriaId.toString(),
      if (fecha != null && fecha.isNotEmpty) "fecha": fecha,
    };

    final uri = Uri.parse("$baseUrl/jugadas").replace(
      queryParameters: queryParameters,
    );

    Object? lastError;
    for (int attempt = 1; attempt <= retries; attempt++) {
      try {
        final endpoint = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
        final response = await get(
          endpoint,
          withAuth: true,
          timeout: const Duration(seconds: 12),
        );

        if (response.statusCode == 200) {
          final data = jsonDecode(response.body);
          if (data is List) return data;
          throw Exception("Formato inválido al listar jugadas");
        }

        lastError = Exception(
          "Error al listar jugadas: ${response.statusCode} ${response.body}",
        );
      } catch (e) {
        lastError = e;
      }

      if (attempt < retries) {
        await Future.delayed(Duration(milliseconds: delayMs));
      }
    }

    // Un fallo de red no equivale a "el usuario no tiene jugadas".
    throw lastError ?? Exception("No se pudieron cargar las jugadas");
  }

  /// 🗑️ Borrar una jugada usando el endpoint unificado.
  static Future<bool> borrarJugadaGenerica(
    String loteriaRoute,
    int jugadaId,
    String userId, {
    int? loteriaId,
  }) async {
    final route = loteriaRoute.trim().toLowerCase();
    if (route.isEmpty && loteriaId == null) return false;

    final queryParameters = <String, String>{
      "user_id": userId,
      if (route.isNotEmpty) "loteria": route,
      if (loteriaId != null) "loteria_id": loteriaId.toString(),
    };
    final uri = Uri.parse("$baseUrl/jugadas/$jugadaId").replace(
      queryParameters: queryParameters,
    );

    try {
      final endpoint = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
      final response = await delete(
        endpoint,
        withAuth: true,
        timeout: const Duration(seconds: 10),
      );

      if (response.statusCode == 200) {
        await CacheService.invalidarCachesDeJugadas(
          specificRoute: route.isNotEmpty ? route : null,
          specificLotteryId: loteriaId,
          userId: userId,
        );
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// ✏️ Actualizar una jugada usando el endpoint unificado.
  static Future<bool> actualizarJugadaGenerica(
    String loteriaRoute,
    int jugadaId,
    List<int> numeros,
    String userId, {
    int? loteriaId,
    List<int>? specialNumbers,
    int? balotaRoja,
    String? fechaSorteo,
  }) async {
    if (userId.isEmpty) return false;

    final route = loteriaRoute.trim().toLowerCase();
    if (route.isEmpty && loteriaId == null) return false;

    final especiales =
        specialNumbers ??
        (balotaRoja != null ? <int>[balotaRoja] : const <int>[]);
    final List<int> numerosParaGuardar = [...numeros, ...especiales];

    final Map<String, dynamic> payload = {
      "numeros": numerosParaGuardar,
      "user_id": userId,
      if (route.isNotEmpty) "loteria_route": route,
      if (loteriaId != null) "loteria_id": loteriaId,
    };
    if (fechaSorteo != null && fechaSorteo.isNotEmpty) {
      payload["fecha_sorteo"] = fechaSorteo;
    }

    try {
      final response = await put(
        "/jugadas/$jugadaId",
        payload,
        withAuth: true,
        timeout: const Duration(seconds: 10),
      );

      if (response.statusCode == 200) {
        await CacheService.invalidarCachesDeJugadas(
          specificRoute: route.isNotEmpty ? route : null,
          specificLotteryId: loteriaId,
          userId: userId,
        );
        return true;
      }

      // Compatibilidad temporal: si un despliegue antiguo aún no expone PUT,
      // conserva el comportamiento previo mediante borrar + crear.
      if (response.statusCode == 404 || response.statusCode == 405) {
        final deleted = await borrarJugadaGenerica(
          route,
          jugadaId,
          userId,
          loteriaId: loteriaId,
        );
        if (!deleted) return false;

        await crearJugadaGenerica(
          route,
          numeros,
          userId,
          loteriaId: loteriaId,
          specialNumbers: especiales,
          fechaSorteo: fechaSorteo,
        );
        return true;
      }

      return false;
    } catch (_) {
      return false;
    }
  }

  /// 🔍 Obtener lista de loterías donde el usuario tiene jugadas.
  ///
  /// La fuente canónica es `/mis_loterias_info`. Así evitamos pedir además
  /// `/mis_loterias_activas` cuando varias pantallas necesitan la misma
  /// información privada. El endpoint legacy sólo se usa como fallback si el
  /// backend no puede entregar el mapa canónico.
  static Future<List<String>> getLoteriasConJugadas({
    bool forceRefresh = false,
  }) async {
    try {
      final info = await getLoteriasInfoJugadas(forceRefresh: forceRefresh);
      final routes = <String>{};
      for (final item in info.values) {
        final route = item['route']?.toString().trim().toLowerCase();
        if (route != null && route.isNotEmpty) routes.add(route);
      }
      return routes.toList()..sort();
    } catch (_) {
      final userId = await getUserId();
      if (userId == null) return [];
      return _getLoteriasConJugadasLegacy(userId);
    }
  }

  static Future<List<String>> _getLoteriasConJugadasLegacy(int userId) async {
    final response = await get(
      "/mis_loterias_activas?user_id=$userId",
      withAuth: true,
      timeout: _requestTimeout,
    );

    if (response.statusCode == 200) {
      final decoded = jsonDecode(response.body);
      if (decoded is List) {
        return decoded.map((e) => e.toString().toLowerCase()).toList();
      }
      throw Exception('Formato inválido en mis_loterias_activas');
    }

    throw Exception(
      'Error al obtener loterías con jugadas: ${response.statusCode}',
    );
  }

  /// 🔍 Obtener mapa de loterías con conteo de jugadas {route: count}
  static Future<Map<String, int>> getLoteriasConConteo() async {
    final userId = await getUserId();
    if (userId == null) return {};

    try {
      final response = await get(
        "/mis_loterias_con_conteo?user_id=$userId",
        withAuth: true,
        timeout: const Duration(seconds: 3),
      );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic> && !decoded.containsKey("error")) {
          return decoded.map(
            (key, value) => MapEntry(
              key.toString().toLowerCase(),
              int.tryParse(value.toString()) ?? 0,
            ),
          );
        }
      }
    } catch (_) {}

    // Fallback compatible: la lista de rutas se obtiene desde el mapa
    // canónico y, sólo si éste falla, desde el endpoint legacy.
    try {
      final activas = await getLoteriasConJugadas();
      if (activas.isEmpty) return {};

      final Map<String, int> conteos = {};
      await Future.wait(
        activas.map((r) async {
          try {
            final list = await listarJugadasGenerica(r, retries: 1);
            conteos[r.toLowerCase()] = list.length;
          } catch (_) {
            conteos[r.toLowerCase()] = 1;
          }
        }),
      );
      return conteos;
    } catch (_) {}
    return {};
  }

  static Map<String, Map<String, dynamic>> _normalizeLoteriasInfo(dynamic raw) {
    if (raw is! Map) return <String, Map<String, dynamic>>{};
    final normalized = <String, Map<String, dynamic>>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is Map) {
        normalized[entry.key.toString()] = Map<String, dynamic>.from(value);
      }
    }
    return normalized;
  }

  /// 🔍 Obtener mapa de loterías con información de jugadas, indexado por
  /// loteria_id cuando está disponible.
  ///
  /// Usa cache-first privada por usuario y single-flight. Varias pantallas
  /// concurrentes comparten una única consulta al backend. Las mutaciones de
  /// jugadas ya invalidan esta clave mediante CacheService, por lo que no se
  /// sirve información obsoleta después de crear/editar/borrar una jugada.
  static Future<Map<String, Map<String, dynamic>>> getLoteriasInfoJugadas({
    bool forceRefresh = false,
  }) async {
    final userId = await getUserId();
    if (userId == null) return {};

    final userKey = userId.toString();
    final cacheKey = CacheService.infoMisJugadasKey(userKey);

    if (!forceRefresh) {
      final cached = await CacheService.getJson(cacheKey);
      final normalizedCached = _normalizeLoteriasInfo(cached);
      if (cached is Map) return normalizedCached;
    }

    final inFlight = _jugadasInfoInFlight[userKey];
    if (inFlight != null) return inFlight;

    final future = _fetchLoteriasInfoJugadas(userId, cacheKey);
    _jugadasInfoInFlight[userKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_jugadasInfoInFlight[userKey], future)) {
        _jugadasInfoInFlight.remove(userKey);
      }
    }
  }

  static Future<Map<String, Map<String, dynamic>>> _fetchLoteriasInfoJugadas(
    int userId,
    String cacheKey,
  ) async {
    Object? primaryError;
    try {
      final response = await get(
        "/mis_loterias_info?user_id=$userId",
        withAuth: true,
        timeout: _requestTimeout,
      );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map && !decoded.containsKey("error")) {
          final info = _normalizeLoteriasInfo(decoded);
          await CacheService.setJson(cacheKey, info);
          return info;
        }
        primaryError = Exception('Formato inválido en mis_loterias_info');
      } else {
        primaryError = Exception(
          'Error en mis_loterias_info: ${response.statusCode}',
        );
      }
    } catch (e) {
      primaryError = e;
    }

    // Compatibilidad temporal para despliegues antiguos. Sólo entra aquí si
    // el endpoint canónico no pudo consultarse.
    try {
      final activas = await _getLoteriasConJugadasLegacy(userId);
      if (activas.isEmpty) {
        await CacheService.setJson(cacheKey, <String, Map<String, dynamic>>{});
        return {};
      }

      final Map<String, Map<String, dynamic>> infoMap = {};
      var routeFailure = false;

      await Future.wait(
        activas.map((r) async {
          try {
            final route = r.toLowerCase();
            final list = await listarJugadasGenerica(r, retries: 1);
            if (list.isEmpty) return;

            for (final raw in list) {
              if (raw is! Map) continue;
              final jugada = Map<String, dynamic>.from(raw);
              final id = int.tryParse(jugada['loteria_id']?.toString() ?? '');
              final itemRoute =
                  jugada['loteria_route']?.toString().trim().toLowerCase() ??
                  route;
              final fecha =
                  (jugada['fecha_sorteo'] ??
                          (jugada['fecha_guardado'] != null
                              ? jugada['fecha_guardado']
                                  .toString()
                                  .substring(0, 10)
                              : null))
                      ?.toString();
              final key = id != null ? id.toString() : 'route:$itemRoute';
              final current = infoMap[key];
              if (current == null) {
                infoMap[key] = {
                  "loteria_id": id,
                  "route": itemRoute,
                  "count": 1,
                  "fecha": fecha,
                };
              } else {
                current['count'] =
                    (int.tryParse(current['count']?.toString() ?? '') ?? 0) + 1;
                final currentFecha = current['fecha']?.toString();
                if (fecha != null &&
                    fecha.isNotEmpty &&
                    (currentFecha == null ||
                        currentFecha.isEmpty ||
                        fecha.compareTo(currentFecha) > 0)) {
                  current['fecha'] = fecha;
                }
              }
            }
          } catch (_) {
            routeFailure = true;
          }
        }),
      );

      if (routeFailure) {
        throw Exception('No se pudo reconstruir completamente mis_loterias_info');
      }
      await CacheService.setJson(cacheKey, infoMap);
      return infoMap;
    } catch (fallbackError) {
      throw primaryError ?? fallbackError;
    }
  }

  /// GET genérico con timeout, auto-retry y soporte para forceRefresh
  static Future<http.Response> get(
    String endpoint, {
    bool withAuth = true,
    bool forceRefresh = false,
    Duration timeout = _requestTimeout,
  }) async {
    var headers = await _getHeaders(withAuth: withAuth);
    if (forceRefresh) {
      headers["Cache-Control"] = "no-cache";
      headers["Pragma"] = "no-cache";
    }

    var response = await http
        .get(Uri.parse("$baseUrl$endpoint"), headers: headers)
        .timeout(timeout);

    if (withAuth && response.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        headers = await _getHeaders(withAuth: true);
        if (forceRefresh) {
          headers["Cache-Control"] = "no-cache";
          headers["Pragma"] = "no-cache";
        }
        response = await http
            .get(Uri.parse("$baseUrl$endpoint"), headers: headers)
            .timeout(timeout);
      }
    }

    return response;
  }

  /// POST genérico con auto-retry si el token expiró y timeout
  static Future<http.Response> post(
    String endpoint,
    Map<String, dynamic> body, {
    bool withAuth = true,
    Duration timeout = _requestTimeout,
  }) async {
    var headers = await _getHeaders(withAuth: withAuth);
    var response = await http
        .post(
          Uri.parse("$baseUrl$endpoint"),
          headers: headers,
          body: jsonEncode(body),
        )
        .timeout(timeout);

    if (withAuth && response.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        headers = await _getHeaders(withAuth: true);
        response = await http
            .post(
              Uri.parse("$baseUrl$endpoint"),
              headers: headers,
              body: jsonEncode(body),
            )
            .timeout(timeout);
      }
    }

    return response;
  }

  /// PUT genérico con auto-retry y timeout
  static Future<http.Response> put(
    String endpoint,
    Map<String, dynamic> body, {
    bool withAuth = true,
    Duration timeout = _requestTimeout,
  }) async {
    var headers = await _getHeaders(withAuth: withAuth);
    var response = await http
        .put(
          Uri.parse("$baseUrl$endpoint"),
          headers: headers,
          body: jsonEncode(body),
        )
        .timeout(timeout);

    if (withAuth && response.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        headers = await _getHeaders(withAuth: true);
        response = await http
            .put(
              Uri.parse("$baseUrl$endpoint"),
              headers: headers,
              body: jsonEncode(body),
            )
            .timeout(timeout);
      }
    }

    return response;
  }

  /// DELETE genérico con auto-retry si el token expiró y timeout
  static Future<http.Response> delete(
    String endpoint, {
    bool withAuth = true,
    Duration timeout = _requestTimeout,
  }) async {
    var headers = await _getHeaders(withAuth: withAuth);
    var response = await http
        .delete(Uri.parse("$baseUrl$endpoint"), headers: headers)
        .timeout(timeout);

    if (withAuth && response.statusCode == 401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        headers = await _getHeaders(withAuth: true);
        response = await http
            .delete(Uri.parse("$baseUrl$endpoint"), headers: headers)
            .timeout(timeout);
      }
    }

    return response;
  }

  //////////////////// SECCIÓN COMENTARIOS Y POSTS ////////////////////

  static Future<Post> createPost(String title, String content) async {
    await ensureValidSession();

    final response = await post(
      '/posts',
      {'title': title, 'content': content},
      withAuth: true,
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body);
      final created = Post.fromJson(data);
      await CacheService.removeJson(CacheService.homePostsKey);
      return created;
    } else {
      try {
        final errorData = jsonDecode(response.body);
        if (errorData is Map && errorData['detail'] != null) {
          final detail = errorData['detail'];
          if (detail is String) {
            throw Exception(detail);
          } else if (detail is List &&
              detail.isNotEmpty &&
              detail[0]['msg'] != null) {
            throw Exception(detail[0]['msg'].toString());
          }
        }
      } catch (e) {
        if (e is Exception && !e.toString().contains("FormatException")) {
          rethrow;
        }
      }
      throw Exception("Error al crear post (${response.statusCode})");
    }
  }

  // 🔹 Obtener todos los posts
  static Future<List<Post>> getPosts() async {
    await ensureValidSession();

    final response = await get('/posts', withAuth: true);

    if (response.statusCode == 200) {
      final List<dynamic> data = jsonDecode(response.body);
      return data.map((json) => Post.fromJson(json)).toList();
    } else {
      throw Exception("Error al obtener posts: ${response.statusCode}");
    }
  }

  // 🔹 Actualizar un post (PUT)
  static Future<Post> updatePost(int id, String title, String content) async {
    await ensureValidSession();

    final response = await put(
      '/posts/$id',
      {'title': title, 'content': content},
      withAuth: true,
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      final updated = Post.fromJson(data);
      await CacheService.removeJson(CacheService.homePostsKey);
      return updated;
    } else {
      try {
        final errorData = jsonDecode(response.body);
        if (errorData is Map && errorData['detail'] != null) {
          final detail = errorData['detail'];
          if (detail is String) {
            throw Exception(detail);
          } else if (detail is List &&
              detail.isNotEmpty &&
              detail[0]['msg'] != null) {
            throw Exception(detail[0]['msg'].toString());
          }
        }
      } catch (e) {
        if (e is Exception && !e.toString().contains("FormatException")) {
          rethrow;
        }
      }
      throw Exception("Error al actualizar el post (${response.statusCode})");
    }
  }

  // 🔹 Eliminar un post (DELETE)
  static Future<void> deletePost(int id) async {
    await ensureValidSession();

    final response = await delete('/posts/$id', withAuth: true);

    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception("Error al eliminar el post: ${response.statusCode}");
    }
    await CacheService.removeJson(CacheService.homePostsKey);
  }

  // Crear un comentario o respuesta
  static Future<Comment> createComment(
    int postId,
    String content, {
    int? parentId,
  }) async {
    await ensureValidSession();

    final body = <String, dynamic>{
      "content": content.trim(),
      if (parentId != null) "parent_id": parentId,
    };

    final response = await post(
      "/posts/$postId/comments",
      body,
      withAuth: true,
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body);
      final created = Comment.fromJson(data);
      await CacheService.removeJson(CacheService.comentariosPostKey(postId));
      return created;
    } else {
      try {
        final errorData = jsonDecode(response.body);
        if (errorData is Map && errorData['detail'] != null) {
          final detail = errorData['detail'];
          if (detail is String) {
            throw Exception(detail);
          } else if (detail is List &&
              detail.isNotEmpty &&
              detail[0]['msg'] != null) {
            throw Exception(detail[0]['msg'].toString());
          }
        }
      } catch (e) {
        if (e is Exception && !e.toString().contains("FormatException")) {
          rethrow;
        }
      }
      throw Exception("Error al crear comentario (${response.statusCode})");
    }
  }

  // Obtener comentarios de un post
  static Future<List<Comment>> getComments(int postId) async {
    final response = await get('/posts/$postId/comments', withAuth: true);

    if (response.statusCode == 200) {
      final List<dynamic> data = jsonDecode(response.body);
      return data.map((json) => Comment.fromJson(json)).toList();
    } else {
      throw Exception("Error al obtener comentarios: ${response.statusCode}");
    }
  }

  static Future<void> deleteComment(int commentId, {int? postId}) async {
    final response = await delete('/comments/$commentId', withAuth: true);
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw Exception("Error al eliminar comentario");
    }
    if (postId != null) {
      await CacheService.removeJson(CacheService.comentariosPostKey(postId));
    }
  }

  /// Registra una denuncia. Devuelve `false` si este usuario ya la había
  /// enviado antes; así el botón no confirma una operación inexistente.
  static Future<bool> reportComment(int commentId) async {
    await ensureValidSession();

    final response = await post(
      '/comments/$commentId/reports',
      const <String, dynamic>{},
      withAuth: true,
    );
    if (response.statusCode == 200 || response.statusCode == 201) {
      final data = jsonDecode(response.body);
      if (data is Map<String, dynamic>) {
        return data['created'] == true;
      }
      if (data is Map) {
        return data['created'] == true;
      }
      throw Exception('Respuesta inválida al reportar el comentario');
    }

    String? detail;
    try {
      final data = jsonDecode(response.body);
      if (data is Map && data['detail'] != null) {
        detail = data['detail'].toString();
      }
    } catch (_) {
      // Se usa el estado HTTP si el backend no incluyó detalle JSON.
    }
    throw Exception(detail ?? 'Error al reportar comentario (${response.statusCode})');
  }

  static Future<List<Map<String, dynamic>>> getCiudades() async {
    final response = await http
        .get(
          Uri.parse('$baseUrl/ciudades'),
          headers: {"Content-Type": "application/json"},
        )
        .timeout(_requestTimeout);

    if (response.statusCode == 200) {
      final Map<String, dynamic> jsonData = json.decode(response.body);
      final List<dynamic> data = jsonData['data']; // 👈 Aquí llega la lista

      // 🔹 Aseguramos que devuelva un List<Map<String, dynamic>>
      return data
          .map<Map<String, dynamic>>(
            (e) => {
              "id": (e['id'] is int)
                  ? e['id']
                  : int.tryParse(e['id'].toString()) ?? 0,
              "nombre": e['nombre']?.toString() ?? '',
            },
          )
          .toList();
    } else {
      throw Exception('Error al obtener ciudades');
    }
  }

  static String _normalizeCatalogLanguage(String? languageCode) {
    final raw = (languageCode ?? 'es').trim().toLowerCase();
    final base = raw.split(RegExp(r'[-_]')).first;
    return RegExp(r'^[a-z]{2,10}$').hasMatch(base) ? base : 'es';
  }

  static Future<List<Map<String, dynamic>>> getCategorias({
    String? languageCode,
  }) async {
    final lang = _normalizeCatalogLanguage(languageCode);
    final cacheKey = 'categorias_list_cache_v2_$lang';

    final fresh = await CacheService.getJson(cacheKey);
    if (fresh is List && fresh.isNotEmpty) {
      return fresh
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List && stale.isNotEmpty) {
      unawaited(_refreshCategoriasCatalog(lang));
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    return _refreshCategoriasCatalog(lang);
  }

  static Future<List<Map<String, dynamic>>> _refreshCategoriasCatalog(
    String languageCode,
  ) async {
    final lang = _normalizeCatalogLanguage(languageCode);
    final cacheKey = 'categorias_list_cache_v2_$lang';

    try {
      final response = await get(
        '/categorias?lang=${Uri.encodeQueryComponent(lang)}',
        withAuth: false,
        forceRefresh: true,
        timeout: _requestTimeout,
      );

      if (response.statusCode == 200) {
        final dynamic decoded = json.decode(response.body);
        final List<dynamic> data =
            decoded is Map && decoded.containsKey('data')
                ? (decoded['data'] as List<dynamic>? ?? <dynamic>[])
                : (decoded is List ? decoded : <dynamic>[]);

        final result = data
            .whereType<Map>()
            .map<Map<String, dynamic>>(
              (e) => {
                "id": e['id'] is int
                    ? e['id']
                    : int.tryParse(e['id']?.toString() ?? '') ?? 0,
                "nombre": e['nombre']?.toString() ?? '',
                "slug": e['slug']?.toString(),
                "icono": e['icono']?.toString(),
                "activo": e['activo'],
                "orden": e['orden'],
              },
            )
            .toList();

        if (result.isNotEmpty) {
          await CacheService.setJson(cacheKey, result);
        }
        return result;
      }
    } catch (_) {}

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List) {
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return <Map<String, dynamic>>[];
  }

  // 📢 Obtener anuncios filtrados (por ID)
  static Future<Map<String, dynamic>> getPublicidadesPage({
    int? paisId,
    int? departamentoId,
    int? ciudadId,
    int? categoriaId,
    String? titulo,
    int limit = 10,
    int offset = 0,
  }) async {
    try {
      // 🧱 1. Construir la URL base con filtros dinámicos
      final Map<String, String> queryParams = {
        'limit': limit.clamp(1, 100).toString(),
        'offset': offset < 0 ? '0' : offset.toString(),
      };

      if (paisId != null && paisId > 0) {
        queryParams['pais_id'] = paisId.toString();
      }
      if (departamentoId != null && departamentoId > 0) {
        queryParams['departamento_id'] = departamentoId.toString();
      }
      if (ciudadId != null && ciudadId > 0) {
        queryParams['ciudad_id'] = ciudadId.toString();
      }
      if (categoriaId != null && categoriaId > 0) {
        queryParams['categoria_id'] = categoriaId.toString();
      }
      if (titulo != null && titulo.trim().isNotEmpty) {
        queryParams['titulo'] = titulo.trim();
      }

      // 🚀 2. Construir URI con parámetros
      final uri = Uri.parse(
        "$baseUrl/publicidad",
      ).replace(queryParameters: queryParams);

      // 📬 3. Enviar solicitud HTTP. Si existe sesión, mandamos token para
      // recibir is_favorite/user_rating; si el token expiró, reintentamos como
      // catálogo público para no bloquear el directorio.
      var response = await http
          .get(uri, headers: await _getHeaders(withAuth: true))
          .timeout(_requestTimeout);
      if (response.statusCode == 401 || response.statusCode == 403) {
        response = await http
            .get(uri, headers: await _getHeaders(withAuth: false))
            .timeout(_requestTimeout);
      }

      // ✅ 4. Validar estado de la respuesta
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);

        List<Map<String, dynamic>> resultList = [];
        Map<String, dynamic> pagination = {
          'total': 0,
          'limit': limit,
          'offset': offset,
          'has_more': false,
        };

        if (decoded is Map<String, dynamic> && decoded.containsKey('data')) {
          final dynamic rawData = decoded['data'];
          if (rawData is List) {
            resultList = rawData
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
          }
          if (decoded['pagination'] is Map) {
            pagination = Map<String, dynamic>.from(decoded['pagination']);
          } else {
            pagination['total'] = resultList.length;
            pagination['has_more'] = resultList.length >= limit;
          }
        } else if (decoded is List) {
          resultList = decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
          pagination['total'] = resultList.length;
          pagination['has_more'] = resultList.length >= limit;
        }

        return {
          'data': resultList,
          'pagination': pagination,
        };
      } else {
        throw Exception(
          "Error ${response.statusCode}: ${response.reasonPhrase}",
        );
      }
    } catch (e) {
      throw Exception(
        "No se pudieron obtener los anuncios. Intenta más tarde.",
      );
    }
  }


  static Future<List<Map<String, dynamic>>> getPublicidades({
    int? paisId,
    int? departamentoId,
    int? ciudadId,
    int? categoriaId,
    String? titulo,
    int limit = 20,
    int offset = 0,
  }) async {
    final page = await getPublicidadesPage(
      paisId: paisId,
      departamentoId: departamentoId,
      ciudadId: ciudadId,
      categoriaId: categoriaId,
      titulo: titulo,
      limit: limit,
      offset: offset,
    );
    final data = page['data'];
    if (data is List) {
      return data
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return <Map<String, dynamic>>[];
  }


  // ✅ Obtener lista de países. Es catálogo público: no se mezcla con estado
  // de suscripción, por lo que VIP y usuarios normales reciben lo mismo.
  static Future<List<Map<String, dynamic>>> getPaises() async {
    const cacheKey = 'paises_list_cache';

    final fresh = await CacheService.getJson(cacheKey);
    if (fresh is List && fresh.isNotEmpty) {
      // Las instalaciones previas al catálogo de medios sólo guardaron id y
      // nombre. En ese caso consultamos una vez de inmediato, en vez de
      // esperar el TTL, para que el nuevo fondo remoto esté disponible tras
      // actualizar la app. Si la red falla, conservamos el catálogo anterior.
      if (_hasCountryMediaFields(fresh)) {
        return _normalizePaises(fresh);
      }
      final refreshed = await _refreshPaisesCatalog();
      return refreshed.isNotEmpty ? refreshed : _normalizePaises(fresh);
    }

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List && stale.isNotEmpty) {
      unawaited(_refreshPaisesCatalog());
      return _normalizePaises(stale);
    }

    return _refreshPaisesCatalog();
  }

  /// Checks the stored shape, rather than values: null is a valid value and
  /// deliberately tells the UI to use its local/flagcdn fallback.
  static bool _hasCountryMediaFields(dynamic raw) {
    if (raw is! List || raw.isEmpty) return false;
    return raw.every(
      (entry) =>
          entry is Map &&
          entry.containsKey('codigo_iso') &&
          entry.containsKey('flag_url') &&
          entry.containsKey('background_url'),
    );
  }

  static List<Map<String, dynamic>> _normalizePaises(dynamic raw) {
    if (raw is! List) return <Map<String, dynamic>>[];

    final normalized = <Map<String, dynamic>>[];
    for (final entry in raw) {
      if (entry is! Map) continue;

      // Preserve future public country fields while making this media contract
      // stable for every existing map-based caller.
      final pais = Map<String, dynamic>.from(entry);
      pais['id'] = entry['id'] is int
          ? entry['id']
          : int.tryParse(entry['id']?.toString() ?? '') ?? 0;
      pais['nombre'] = _optionalCountryText(entry['nombre']) ?? '';
      pais['codigo_iso'] = _optionalCountryText(
        entry['codigo_iso'] ?? entry['codigoIso'],
      )?.toUpperCase();
      pais['flag_url'] = _optionalRemoteCountryUrl(
        entry['flag_url'] ?? entry['flagUrl'],
      );
      pais['background_url'] = _optionalRemoteCountryUrl(
        entry['background_url'] ?? entry['backgroundUrl'],
      );
      normalized.add(pais);
    }
    return normalized;
  }

  static String? _optionalCountryText(dynamic raw) {
    final value = raw?.toString().trim();
    return value == null || value.isEmpty ? null : value;
  }

  /// Prevents malformed or local schemes from reaching NetworkImage. An
  /// absent/invalid value intentionally lets the presentation layer use its
  /// generic background or flag fallback.
  static String? _optionalRemoteCountryUrl(dynamic raw) {
    final value = _optionalCountryText(raw);
    if (value == null) return null;
    final uri = Uri.tryParse(value);
    final isHttp = uri != null &&
        uri.hasAuthority &&
        (uri.scheme == 'https' || uri.scheme == 'http');
    return isHttp ? value : null;
  }

  static Future<List<Map<String, dynamic>>> _refreshPaisesCatalog() async {
    const cacheKey = 'paises_list_cache';

    try {
      final response = await get(
        '/paises',
        withAuth: false,
        forceRefresh: true,
        timeout: _requestTimeout,
      );

      if (response.statusCode == 200) {
        final dynamic decoded = json.decode(response.body);
        final List<dynamic> data =
            decoded is Map && decoded.containsKey('data')
                ? (decoded['data'] as List<dynamic>? ?? <dynamic>[])
                : (decoded is List ? decoded : <dynamic>[]);

        final result = _normalizePaises(data);

        if (result.isNotEmpty) {
          await CacheService.setJson(cacheKey, result);
        }
        return result;
      }
    } catch (_) {}

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List) {
      return _normalizePaises(stale);
    }
    return <Map<String, dynamic>>[];
  }

  // ✅ Obtener departamentos por país (usa el id del país)
  static Future<List<Map<String, dynamic>>> getDepartamentosPorPais(
    int paisId,
  ) async {
    return getDepartamentos(paisId: paisId);
  }

  // --- Obtener Departamentos por país ---
  static Future<List<Map<String, dynamic>>> getDepartamentos({
    required int paisId,
  }) async {
    final cacheKey = 'departamentos_cache_$paisId';

    final fresh = await CacheService.getJson(cacheKey);
    if (fresh is List && fresh.isNotEmpty) {
      return fresh
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List && stale.isNotEmpty) {
      unawaited(_refreshDepartamentosCatalog(paisId));
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    return _refreshDepartamentosCatalog(paisId);
  }

  static Future<List<Map<String, dynamic>>> _refreshDepartamentosCatalog(
    int paisId,
  ) async {
    final cacheKey = 'departamentos_cache_$paisId';

    try {
      final response = await get(
        '/departamentos/$paisId',
        withAuth: false,
        forceRefresh: true,
        timeout: _requestTimeout,
      );

      if (response.statusCode == 200) {
        final dynamic decoded = json.decode(response.body);
        final List<dynamic> data =
            decoded is Map && decoded.containsKey('data')
                ? (decoded['data'] as List<dynamic>? ?? <dynamic>[])
                : (decoded is List ? decoded : <dynamic>[]);

        final result = data
            .whereType<Map>()
            .map<Map<String, dynamic>>(
              (e) => {
                "id": e['id'] is int
                    ? e['id']
                    : int.tryParse(e['id']?.toString() ?? '') ?? 0,
                "nombre": e['nombre']?.toString() ?? '',
              },
            )
            .toList();

        if (result.isNotEmpty) {
          await CacheService.setJson(cacheKey, result);
        }
        return result;
      }
    } catch (_) {}

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List) {
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return <Map<String, dynamic>>[];
  }

  // --- Obtener Ciudades por departamento ---
  static Future<List<Map<String, dynamic>>> getCiudadesPorDepartamento({
    required int departamentoId,
  }) async {
    final cacheKey = 'ciudades_$departamentoId';

    final fresh = await CacheService.getJson(cacheKey);
    if (fresh is List && fresh.isNotEmpty) {
      return fresh
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List && stale.isNotEmpty) {
      unawaited(_refreshCiudadesCatalog(departamentoId));
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    return _refreshCiudadesCatalog(departamentoId);
  }

  static Future<List<Map<String, dynamic>>> _refreshCiudadesCatalog(
    int departamentoId,
  ) async {
    final cacheKey = 'ciudades_$departamentoId';

    try {
      final response = await get(
        '/ciudades?departamento_id=$departamentoId',
        withAuth: false,
        forceRefresh: true,
        timeout: _requestTimeout,
      );

      if (response.statusCode == 200) {
        final dynamic decoded = json.decode(response.body);
        final List<dynamic> data =
            decoded is Map && decoded['data'] is List
                ? decoded['data'] as List<dynamic>
                : (decoded is List ? decoded : <dynamic>[]);

        final result = data
            .whereType<Map>()
            .map<Map<String, dynamic>>(
              (e) => {
                'id': e['id'] is int
                    ? e['id']
                    : int.tryParse(e['id']?.toString() ?? '') ?? 0,
                'nombre': e['nombre']?.toString() ?? '',
              },
            )
            .toList();

        if (result.isNotEmpty) {
          await CacheService.setJson(cacheKey, result);
        }
        return result;
      }
    } catch (_) {}

    final stale = await CacheService.getStaleJson(cacheKey);
    if (stale is List) {
      return stale
          .whereType<Map>()
          .map<Map<String, dynamic>>((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return <Map<String, dynamic>>[];
  }

  // 📷 Subir imagen de publicidad al backend -> Supabase Storage
  static Future<String> uploadPublicidadImage(
    String filePath, {
    String tipo = 'galeria',
  }) async {
    await ensureValidSession();
    final token = await getToken();
    if (token == null || token.isEmpty) {
      throw Exception('Debes iniciar sesión para subir imágenes');
    }

    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/publicidad/upload-image'),
    );
    request.headers['Authorization'] = 'Bearer $token';
    request.fields['tipo'] = tipo;
    request.files.add(await http.MultipartFile.fromPath('file', filePath));

    final streamed = await request.send().timeout(const Duration(seconds: 30));
    final response = await http.Response.fromStream(streamed);
    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      decoded = null;
    }

    if ((response.statusCode == 200 || response.statusCode == 201) &&
        decoded is Map &&
        decoded['url'] != null) {
      return decoded['url'].toString();
    }

    final detail = decoded is Map
        ? (decoded['detail'] ?? decoded['message'])
        : response.body;
    throw Exception(detail ?? 'No fue posible subir la imagen');
  }

  // --- CREAR PUBLICIDAD ---
  static Future<Map<String, dynamic>> crearPublicidad(
    Map<String, dynamic> data,
  ) async {
    // ✅ Validar y auto-refrescar token antes de enviar
    await ensureValidSession();

    // ✅ Obtener token actualizado
    final token = await getToken();
    if (token == null) {
      throw Exception('⚠️ No se encontró un token válido.');
    }

    // 🧩 Cuerpo limpio, asegurando que pais_id y departamento_id estén presentes
    final Map<String, dynamic> body = {
      "categoria_id": data["categoria_id"],
      "pais_id": data["pais_id"],
      "departamento_id": data["departamento_id"],
      "ciudad_id": data["ciudad_id"],
      "titulo": data["titulo"],
      "descripcion": data["descripcion"],
      "imagen_url": data["imagen_url"],
      "telefono": data["telefono"],
      "facebook_url": data["facebook_url"],
      "instagram_url": data["instagram_url"],
      "whatsapp_url": data["whatsapp_url"],
      "tiktok_url": data["tiktok_url"],
      "pagina_url": data["pagina_url"],
      "direccion": data["direccion"],
      "about_us": data["about_us"],
      "galeria_urls": data["galeria_urls"] ?? <String>[],
      "es_24_7": data["es_24_7"],
      "hora_apertura": data["hora_apertura"],
      "hora_cierre": data["hora_cierre"],
      "dias_atencion": data["dias_atencion"],
      "estado_texto": data["estado_texto"],
    };

    try {
      final response = await http.post(
        Uri.parse('$baseUrl/publicidad'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
        body: jsonEncode(body),
      );

      final json = jsonDecode(response.body);

      if (response.statusCode == 200 && json['success'] == true) {
        await CacheService.invalidarCachesPublicidad(
          userId: (await getUserId())?.toString(),
        );
        return json;
      } else {
        // 🚨 Manejo explícito de errores del servidor FastAPI
        throw Exception(
          json['detail'] ?? json['message'] ?? 'Error al crear la publicidad',
        );
      }
    } catch (e) {
      // 🚨 Control total de excepciones de red o JSON
      throw Exception('Error de red o servidor: $e');
    }
  }

  // 🔹 Obtener mis anuncios
  static Future<List<Map<String, dynamic>>> getMisPublicidades() async {
    await ensureValidSession();
    final token = await getToken();
    final response = await http
        .get(
          Uri.parse('$baseUrl/mis_publicidades'),
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          },
        )
        .timeout(_requestTimeout);

    if (response.statusCode == 200) {
      final List<dynamic> data = json.decode(response.body);
      return List<Map<String, dynamic>>.from(data);
    } else {
      throw Exception('Error al obtener mis publicidades');
    }
  }

  // 🔹 Eliminar anuncio
  static Future<void> eliminarPublicidad(int id) async {
    final token = await getToken();
    final response = await http.delete(
      Uri.parse('$baseUrl/publicidad/$id'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
    );
    if (response.statusCode != 200) {
      throw Exception('Error al eliminar la publicidad');
    }
    await CacheService.invalidarCachesPublicidad(
      userId: (await getUserId())?.toString(),
    );
  }

  static Future<Map<String, dynamic>> actualizarPublicidad(
    int id,
    Map<String, dynamic> data,
  ) async {
    final token = await getToken();
    final response = await http.put(
      Uri.parse('$baseUrl/publicidad/$id'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: json.encode(data),
    );

    if (response.statusCode == 200) {
      final result = json.decode(response.body) as Map<String, dynamic>;
      await CacheService.invalidarCachesPublicidad(
        userId: (await getUserId())?.toString(),
      );
      return result;
    } else {
      throw Exception('Error al actualizar: ${response.body}');
    }
  }

  // ⭐ Obtener conjunto de IDs favoritos guardados localmente
  static Future<Set<int>> getFavoritosLocales({String? userId}) async {
    try {
      final activeUserId = userId ?? (await getUserId())?.toString();
      if (activeUserId == null || activeUserId.isEmpty) return {};
      final cached = await CacheService.getStaleJson(
        CacheService.favoritosPublicidadKey(activeUserId),
      );
      if (cached is List) {
        final list = cached;
        return list
            .map((e) => int.tryParse(e.toString()) ?? 0)
            .where((e) => e > 0)
            .toSet();
      }
    } catch (_) {}
    return {};
  }

  // ⭐ Guardar o remover favorito localmente
  static Future<void> guardarFavoritoLocal(
    int publicidadId,
    bool isFavorite, {
    String? userId,
  }) async {
    try {
      final activeUserId = userId ?? (await getUserId())?.toString();
      if (activeUserId == null || activeUserId.isEmpty) return;
      final favs = await getFavoritosLocales(userId: activeUserId);
      if (isFavorite) {
        favs.add(publicidadId);
      } else {
        favs.remove(publicidadId);
      }
      await CacheService.setJson(
        CacheService.favoritosPublicidadKey(activeUserId),
        favs.toList(),
      );
    } catch (_) {}
  }

  // ⭐ Toggle Favorito en anuncio (con persistencia local instantánea)
  static Future<Map<String, dynamic>> toggleFavoritoPublicidad(int id) async {
    final activeUserId = (await getUserId())?.toString();
    if (activeUserId == null || activeUserId.isEmpty) {
      throw Exception('Debes iniciar sesión para guardar favoritos');
    }
    final localFavs = await getFavoritosLocales(userId: activeUserId);
    final bool willBeFav = !localFavs.contains(id);
    await guardarFavoritoLocal(id, willBeFav, userId: activeUserId);

    try {
      final token = await getToken();
      if (token != null && token.isNotEmpty) {
        final response = await http
            .post(
              Uri.parse('$baseUrl/publicidad/$id/favorito'),
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
            )
            .timeout(const Duration(seconds: 8));

        if (response.statusCode == 200) {
          final res = json.decode(response.body);
          if (res is Map<String, dynamic> && res["is_favorite"] != null) {
            await guardarFavoritoLocal(
              id,
              res["is_favorite"] == true,
              userId: activeUserId,
            );
          }
          return res;
        }
      }
    } catch (_) {}

    return {
      "success": true,
      "is_favorite": willBeFav,
      "total_likes": null,
      "total_votos": null,
      "is_destacado": null,
    };
  }

  // ⭐ Calificar anuncio con estrellas
  static Future<Map<String, dynamic>> calificarPublicidad(
    int id,
    int estrellas,
  ) async {
    await ensureValidSession();
    final token = await getToken();
    if (token == null) {
      throw Exception('Debes iniciar sesión para calificar');
    }
    final response = await http.post(
      Uri.parse('$baseUrl/publicidad/$id/calificar'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: json.encode({"estrellas": estrellas}),
    );
    if (response.statusCode == 200) {
      return json.decode(response.body);
    } else {
      throw Exception('Error al calificar');
    }
  }

  /// Versión liviana de los datos dinámicos del backend.
  /// No consulta Supabase: sirve para detectar que Airflow publicó datos
  /// nuevos y sólo entonces invalidar las cachés locales.
  static Future<int?> getDataVersion() async {
    try {
      final response = await http
          .get(
            Uri.parse('$baseUrl/metadata/data-version'),
            headers: await _getHeaders(withAuth: false),
          )
          .timeout(const Duration(seconds: 6));

      if (response.statusCode != 200) return null;
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return null;
      final raw = decoded['version'];
      if (raw is int) return raw;
      return int.tryParse(raw?.toString() ?? '');
    } catch (_) {
      return null;
    }
  }

  /////////////////////////// Loterias ////////////////////////////

  /// 📋 Consulta interna de loterías.
  ///
  /// [forceRefresh] = false:
  /// navegación normal; el backend puede responder desde su caché.
  ///
  /// [forceRefresh] = true:
  /// envía `force_refresh=true` para que el backend ignore su caché de
  /// `/loterias`, consulte nuevamente la BD y renueve su caché.
  static Future<List<dynamic>> _getLoterias({
    String? paisId,
    bool forceRefresh = false,
  }) async {
    final cleanPaisId = paisId?.trim();
    final cacheKey =
        cleanPaisId != null && cleanPaisId.isNotEmpty
            ? 'loterias_mapeadas_$cleanPaisId'
            : CacheService.catalogoLoteriasKey;

    // Navegación normal: reutiliza el catálogo fresco compartido por todas las
    // pantallas. El TTL central de CacheService controla su vigencia.
    // Un refresh manual siempre omite esta lectura mediante forceRefresh=true.
    if (!forceRefresh) {
      final cached = await CacheService.getJson(cacheKey);
      if (cached is List && cached.isNotEmpty) {
        return List<dynamic>.from(cached);
      }
    }

    final requestKey =
        '${forceRefresh ? 'force' : 'normal'}:${cleanPaisId?.isNotEmpty == true ? cleanPaisId : 'all'}';

    // Si no había caché fresca y varias pantallas solicitan el mismo catálogo
    // simultáneamente, todas comparten una única petición HTTP.
    final inFlight = _loteriasInFlight[requestKey];
    if (inFlight != null) return inFlight;

    final future = (() async {
      final queryParameters = <String, String>{};

      if (cleanPaisId != null && cleanPaisId.isNotEmpty) {
        queryParameters["pais_id"] = cleanPaisId;
      }

      if (forceRefresh) {
        queryParameters["force_refresh"] = "true";
      }

      final uri = Uri.parse("$baseUrl/loterias").replace(
        queryParameters: queryParameters.isEmpty ? null : queryParameters,
      );

      // Render puede tardar más durante un cold start.
      final timeout = forceRefresh
          ? const Duration(seconds: 30)
          : const Duration(seconds: 25);

      Future<http.Response> request() async {
        return http
            .get(
              uri,
              headers: await _getHeaders(withAuth: false),
            )
            .timeout(timeout);
      }

      http.Response response;

      try {
        response = await request();
      } on TimeoutException {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        response = await request();
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data is List) {
          // Catálogo común para que otras pantallas puedan hidratarse sin
          // esperar a una segunda petición. La red sigue refrescándose según
          // la política de cada pantalla.
          await CacheService.setJson(cacheKey, data);
          return List<dynamic>.from(data);
        }
        throw Exception("Formato inválido de loterías");
      }

      throw Exception("Error al obtener loterías: ${response.statusCode}");
    })();

    _loteriasInFlight[requestKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_loteriasInFlight[requestKey], future)) {
        _loteriasInFlight.remove(requestKey);
      }
    }
  }

  /// 📋 Listar loterías disponibles por país.
  ///
  /// Se conserva la firma existente para no romper las pantallas que llaman
  /// `getLoteriasPorPais(paisId)`.
  static Future<List<dynamic>> getLoteriasPorPais(
    String? paisId, {
    bool forceRefresh = false,
  }) async {
    return _getLoterias(
      paisId: paisId,
      forceRefresh: forceRefresh,
    );
  }

  /// 🌐 Obtener todas las loterías.
  static Future<List<dynamic>> getAllLoterias({
    bool forceRefresh = false,
  }) async {
    return _getLoterias(forceRefresh: forceRefresh);
  }

  /// 🔮 Obtener predicción de IA, números probables y jackpot de una lotería
  static Future<Map<String, dynamic>> getPrediccionLoteria(
    String route, {
    String? fecha,
    bool forceRefresh = false,
  }) async {
    final cleanRoute = route.trim().toLowerCase();
    final queryParameters = <String, String>{};
    if (fecha != null && fecha.trim().isNotEmpty) {
      queryParameters["fecha"] = fecha.trim();
    }
    if (forceRefresh) {
      queryParameters["force_refresh"] = "true";
    }
    final uri = Uri.parse("$baseUrl/$cleanRoute").replace(
      queryParameters: queryParameters.isEmpty ? null : queryParameters,
    );
    final timeout = forceRefresh
        ? const Duration(seconds: 25)
        : const Duration(seconds: 12);

    final response = await http
        .get(uri, headers: await _getHeaders(withAuth: false))
        .timeout(timeout);

    if (response.statusCode == 200) {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      throw Exception("Formato inválido en predicción de $cleanRoute");
    } else {
      throw Exception(
        "Error al obtener predicción ($cleanRoute): ${response.statusCode}",
      );
    }
  }

  /// 🧠 Obtener el histórico de predicciones generadas por la IA para una lotería
  static Future<List<Map<String, dynamic>>> getPrediccionesHistorico(
    String route, {
    int limit = 50,
    bool forceRefresh = false,
  }) async {
    final cleanRoute = route.trim().toLowerCase();
    final queryParameters = <String, String>{
      "limit": limit.toString(),
      if (forceRefresh) "force_refresh": "true",
    };
    final uri = Uri.parse("$baseUrl/$cleanRoute/predicciones_historico").replace(
      queryParameters: queryParameters,
    );
    try {
      final response = await http
          .get(uri, headers: await _getHeaders(withAuth: false))
          .timeout(
            forceRefresh
                ? const Duration(seconds: 25)
                : const Duration(seconds: 12),
          );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic> &&
            decoded["predicciones"] is List) {
          return List<Map<String, dynamic>>.from(decoded["predicciones"]);
        }
      }
    } catch (_) {}
    return <Map<String, dynamic>>[];
  }

  /// 📊 Obtener últimos sorteos de una lotería
  static Future<List<Map<String, dynamic>>> getUltimosResultados(
    String route, {
    bool forceRefresh = false,
  }) async {
    final cleanRoute = route.trim().toLowerCase();
    final uri = Uri.parse("$baseUrl/$cleanRoute/ultimos5").replace(
      queryParameters: forceRefresh ? {"force_refresh": "true"} : null,
    );
    final timeout = forceRefresh
        ? const Duration(seconds: 25)
        : const Duration(seconds: 12);

    final response = await http
        .get(uri, headers: await _getHeaders(withAuth: false))
        .timeout(timeout);

    if (response.statusCode == 200) {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic> && decoded["resultados"] is List) {
        return List<Map<String, dynamic>>.from(decoded["resultados"]);
      }
      return <Map<String, dynamic>>[];
    } else {
      throw Exception(
        "Error al obtener últimos resultados ($cleanRoute): ${response.statusCode}",
      );
    }
  }

  /// 📜 Obtener los 50 sorteos más recientes para visualización rápida en pantalla
  static Future<List<Map<String, dynamic>>> getHistorico50(
    String route, {
    bool forceRefresh = false,
  }) async {
    final cleanRoute = route.trim().toLowerCase();
    Object? primaryError;

    try {
      final uri = Uri.parse("$baseUrl/$cleanRoute/ultimos50").replace(
        queryParameters: forceRefresh ? {"force_refresh": "true"} : null,
      );
      final response = await http
          .get(uri, headers: await _getHeaders(withAuth: false))
          .timeout(
            forceRefresh
                ? const Duration(seconds: 25)
                : _requestTimeout,
          );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic> && decoded["resultados"] is List) {
          return List<Map<String, dynamic>>.from(decoded["resultados"]);
        }
        return <Map<String, dynamic>>[];
      }
      primaryError = Exception(
        "Error al obtener últimos 50 ($cleanRoute): ${response.statusCode}",
      );
    } catch (e) {
      primaryError = e;
    }

    // Fallback: algunos backends sólo exponen el histórico completo.
    try {
      final fullList = await getHistoricoCompleto(
        cleanRoute,
        forceRefresh: forceRefresh,
      );
      return fullList.take(50).toList();
    } catch (fallbackError) {
      // Si ambos endpoints fallaron, el caller debe poder distinguir un fallo
      // de conexión de un 200 legítimo sin resultados.
      throw primaryError ?? fallbackError;
    }
  }

  /// 📜 Obtener histórico completo de resultados de una lotería (para exportación)
  static Future<List<Map<String, dynamic>>> getHistoricoCompleto(
    String route, {
    bool forceRefresh = false,
  }) async {
    final cleanRoute = route.trim().toLowerCase();
    final uri = Uri.parse("$baseUrl/$cleanRoute/historico_completo").replace(
      queryParameters: forceRefresh ? {"force_refresh": "true"} : null,
    );
    final timeout = forceRefresh
        ? const Duration(seconds: 30)
        : const Duration(seconds: 20);

    final response = await http
        .get(uri, headers: await _getHeaders(withAuth: false))
        .timeout(timeout);

    if (response.statusCode == 200) {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic> && decoded["resultados"] is List) {
        return List<Map<String, dynamic>>.from(decoded["resultados"]);
      }
      return <Map<String, dynamic>>[];
    } else {
      throw Exception(
        "Error al obtener histórico ($cleanRoute): ${response.statusCode}",
      );
    }
  }

  /// 💎 Confirmar y registrar suscripción en la base de datos
  static Future<Map<String, dynamic>> confirmSubscription({
    required String productId,
    String? purchaseToken,
    String? orderId,
  }) async {
    try {
      final userIdStr = await getUserId();
      if (userIdStr == null) {
        return {'success': false, 'error': 'Usuario no autenticado'};
      }

      final response = await post("/subscriptions/confirm", {
        "user_id": int.parse(userIdStr.toString()),
        "product_id": productId,
        "purchase_token": purchaseToken,
        "order_id": orderId,
        "status": "active",
      }, withAuth: true);

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body);
        return {'success': true, 'data': data};
      } else {
        String errorMsg = 'Error del servidor: ${response.statusCode}';
        try {
          final data = jsonDecode(response.body);
          if (data['detail'] != null) {
            errorMsg = data['detail'];
          }
        } catch (_) {}
        return {'success': false, 'error': errorMsg};
      }
    } catch (e) {
      return {'success': false, 'error': e.toString()};
    }
  }

  /// 💎 Consulta el estado VIP confirmado por el backend.
  ///
  /// Las consultas concurrentes de la misma cuenta comparten una única
  /// petición HTTP. Un fallo transitorio nunca se convierte en Basic.
  static Future<Map<String, dynamic>> getSubscriptionStatus({
    int? userId,
  }) async {
    final resolvedUserId = userId ?? await getUserId();
    if (resolvedUserId == null) {
      return const {
        'success': false,
        'unknown': true,
        'error': 'Usuario no autenticado',
      };
    }

    final inFlight = _subscriptionStatusInFlight[resolvedUserId];
    if (inFlight != null) return inFlight;

    final future = _fetchSubscriptionStatus(resolvedUserId);
    _subscriptionStatusInFlight[resolvedUserId] = future;
    try {
      return await future;
    } finally {
      if (identical(_subscriptionStatusInFlight[resolvedUserId], future)) {
        _subscriptionStatusInFlight.remove(resolvedUserId);
      }
    }
  }

  static Future<Map<String, dynamic>> _fetchSubscriptionStatus(
    int resolvedUserId,
  ) async {
    try {
      final response = await get(
        "/subscriptions/status/$resolvedUserId",
        withAuth: true,
      );
      if (response.statusCode != 200) {
        return {
          'success': false,
          'unknown': true,
          'status_code': response.statusCode,
        };
      }

      final data = jsonDecode(response.body);
      final payload = data is Map<String, dynamic>
          ? data
          : (data is Map ? Map<String, dynamic>.from(data) : null);
      if (payload == null || payload['is_premium'] is! bool) {
        return const {
          'success': false,
          'unknown': true,
          'error': 'Respuesta de suscripción inválida',
        };
      }
      return {...payload, 'success': true};
    } catch (e) {
      return {
        'success': false,
        'unknown': true,
        'error': e.toString(),
      };
    }
  }

  /// Conserva esta interfaz para los consumidores que sólo requieren saber
  /// si el usuario tiene VIP activo. Para distinguir un error de red de una
  /// cuenta Basic, los consumidores de UI deben usar getSubscriptionStatus.
  static Future<bool> checkSubscriptionStatus({int? userId}) async {
    final data = await getSubscriptionStatus(userId: userId);
    return data['success'] == true && data['is_premium'] == true;
  }

  static Future<Map<String, dynamic>?> getAppConfig({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    try {
      final response = await http
          .get(Uri.parse('$baseUrl/metadata/app-config'))
          .timeout(timeout);

      if (response.statusCode == 200) {
        final decoded = json.decode(response.body);
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
        if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
      }
    } catch (_) {}
    return null;
  }

  /// 🎲 Generador de combinaciones personalizadas
  /// ⏱️ Generación de combinaciones puede tardar más que una petición normal
  /// porque el backend puede ejecutar procesamiento de generación/ML.
  static const Duration _generationTimeout = Duration(seconds: 30);

  static Future<Map<String, dynamic>> generateCombinations({
    required String lottery,
    required String input,
    required int quantity,
    String strategy = 'only_mine',
    List<int>? selectedNumbers,
  }) async {
    try {
      final Map<String, dynamic> body = {
        "lottery": lottery,
        "input": input,
        "quantity": quantity,
        "strategy": strategy,
      };
      if (selectedNumbers != null) {
        body["selected_numbers"] = selectedNumbers;
      }

      http.Response? response;
      Object? lastNetworkError;

      // La generación no modifica datos, así que es seguro reintentar una vez
      // cuando Android corta una conexión al volver de varios minutos en idle.
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          response = await post(
            "/combinations/generate",
            body,
            withAuth: false,
            timeout: _generationTimeout,
          );
          break;
        } on TimeoutException catch (e) {
          lastNetworkError = e;
        } on http.ClientException catch (e) {
          lastNetworkError = e;
        }

        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
        }
      }

      if (response == null) {
        debugPrint(
          '[COMBINATIONS] temporary network failure: ${lastNetworkError?.runtimeType}',
        );
        return {'success': false, 'error_code': 'temporary_network'};
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {'success': true, 'data': data};
      }

      return {
        'success': false,
        'error_code': 'server_error',
        'status_code': response.statusCode,
      };
    } catch (e) {
      debugPrint('[COMBINATIONS] generate failed: ${e.runtimeType}');
      return {'success': false, 'error_code': 'unexpected'};
    }
  }

  /// 🎲 Obtener reglas de loterías soportadas por el generador.
  ///
  /// Las reglas son datos PÚBLICOS y compartidos por todos los usuarios.
  /// Por eso esta caché NO depende de user_id.
  ///
  /// Apertura normal:
  ///   1. caché fresca
  ///   2. caché vencida + actualización silenciosa
  ///   3. servidor cuando no existe ninguna caché
  ///
  /// La caché vencida es un respaldo visual: nunca se borra al caducar y sólo
  /// se reemplaza si el backend entrega una versión válida más reciente.
  static List<dynamic>? _combinationLotteriesMemoryCache;
  static Future<void>? _combinationLotteriesRefreshFuture;
  static DateTime? _lastCombinationLotteriesRefresh;

  /// Avisa a los providers vivos cuando una actualización SWR ya está lista.
  static final ValueNotifier<int> combinationLotteryRulesNotifier =
      ValueNotifier<int>(0);
  static const Duration _combinationLotteriesRefreshInterval =
      CacheService.reglasTtl;
  // Render puede tardar más que el timeout normal al despertar. Esta petición
  // no bloquea la interfaz cuando ya se usa caché o el respaldo incluido.
  static const Duration _combinationRulesBootstrapTimeout = Duration(
    seconds: 45,
  );

  static Future<List<dynamic>> getCombinationLotteries({
    bool forceRefresh = false,
  }) async {
    const cacheKey = CacheService.reglasCombinacionesKey;

    if (!forceRefresh) {
      // 0. Memoria del proceso: al volver a entrar al generador no tiene
      // sentido volver a esperar SharedPreferences si ya tenemos las reglas.
      final memory = _combinationLotteriesMemoryCache;
      if (memory != null && memory.isNotEmpty) {
        _scheduleCombinationLotteriesRefresh(cacheKey);
        return List<dynamic>.from(memory);
      }

      // 1. Caché fresca: se muestra de inmediato y no genera una petición.
      final fresh = await CacheService.getJson(cacheKey);
      if (fresh is List && fresh.isNotEmpty) {
        _combinationLotteriesMemoryCache = List<dynamic>.from(fresh);
        return _combinationLotteriesMemoryCache!;
      }

      // 2. SWR: si caducó, se conserva el último catálogo real mientras el
      // backend se actualiza en segundo plano. Esto es independiente del
      // usuario que haya iniciado sesión.
      final stale = await CacheService.getStaleJson(cacheKey);
      if (stale is List && stale.isNotEmpty) {
        _combinationLotteriesMemoryCache = List<dynamic>.from(stale);
        _scheduleCombinationLotteriesRefresh(cacheKey);
        return _combinationLotteriesMemoryCache!;
      }

      // 3. Primer inicio sin caché: la pantalla mostrará skeleton hasta que
      // llegue la respuesta o el provider pueda presentar reintento.
      return _fetchCombinationLotteries(cacheKey);
    }

    // 3. Sin caché o refresh manual: consultar backend.
    return _fetchCombinationLotteries(cacheKey);
  }

  static void _scheduleCombinationLotteriesRefresh(String cacheKey) {
    final now = DateTime.now();
    final last = _lastCombinationLotteriesRefresh;

    if (last != null &&
        now.difference(last) < _combinationLotteriesRefreshInterval) {
      return;
    }

    unawaited(_refreshCombinationLotteriesCache(cacheKey));
  }

  /// Actualiza la caché sin bloquear la pantalla actual.
  ///
  /// Se coalescen llamadas simultáneas para evitar varias peticiones
  /// idénticas si el usuario entra/sale rápidamente de la pantalla.
  static Future<void> _refreshCombinationLotteriesCache(String cacheKey) {
    final inFlight = _combinationLotteriesRefreshFuture;
    if (inFlight != null) return inFlight;

    final future = _refreshCombinationLotteriesCacheInternal(cacheKey);
    _combinationLotteriesRefreshFuture = future;

    return future.whenComplete(() {
      if (identical(_combinationLotteriesRefreshFuture, future)) {
        _combinationLotteriesRefreshFuture = null;
      }
    });
  }

  static Future<void> _refreshCombinationLotteriesCacheInternal(
    String cacheKey,
  ) async {
    try {
      final base = baseUrl.endsWith('/')
          ? baseUrl.substring(0, baseUrl.length - 1)
          : baseUrl;

      final response = await http
          .get(Uri.parse('$base/combinations/lotteries'))
          .timeout(_combinationRulesBootstrapTimeout);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        if (data is List && data.isNotEmpty) {
          _combinationLotteriesMemoryCache = List<dynamic>.from(data);
          _lastCombinationLotteriesRefresh = DateTime.now();
          await CacheService.setJson(cacheKey, data);
          combinationLotteryRulesNotifier.value++;
        }
      }
    } catch (_) {
      // Actualización silenciosa: la caché actual continúa disponible.
    }
  }

  /// Consulta las reglas desde el backend.
  /// Si falla, utiliza la caché como fallback.
  static Future<List<dynamic>> _fetchCombinationLotteries(
    String cacheKey,
  ) async {
    try {
      final base = baseUrl.endsWith('/')
          ? baseUrl.substring(0, baseUrl.length - 1)
          : baseUrl;

      final response = await http
          .get(Uri.parse('$base/combinations/lotteries'))
          .timeout(_combinationRulesBootstrapTimeout);

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        if (data is List && data.isNotEmpty) {
          _combinationLotteriesMemoryCache = List<dynamic>.from(data);
          _lastCombinationLotteriesRefresh = DateTime.now();
          await CacheService.setJson(cacheKey, data);
          return _combinationLotteriesMemoryCache!;
        }
      }
    } catch (_) {}

    // Fallback final: memoria o caché persistente, incluso si ya venció.
    // Estar offline no debe vaciar una pantalla que sí tenía datos útiles.
    final memory = _combinationLotteriesMemoryCache;
    if (memory != null && memory.isNotEmpty) {
      return memory;
    }

    final cached = await CacheService.getStaleJson(cacheKey);
    if (cached is List && cached.isNotEmpty) {
      _combinationLotteriesMemoryCache = List<dynamic>.from(cached);
      return _combinationLotteriesMemoryCache!;
    }

    // Sin red y sin ningún catálogo conocido: el provider mostrará el estado
    // de error con reintento, en lugar de reglas potencialmente equivocadas.
    return <dynamic>[];
  }
}
