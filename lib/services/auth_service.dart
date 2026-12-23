import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:jwt_decoder/jwt_decoder.dart';
import 'package:dio/dio.dart';

import '../repositories/tai_khoan_benh_nhan_repository.dart';
import '../models/login_response_model.dart';
import '../config/api_config.dart';
import '../core/dio_client.dart';

/// Trạng thái xác thực của ứng dụng
enum AuthStatus {
  /// Đang load token từ storage (chưa biết đăng nhập hay chưa)
  loading,

  /// Đã đăng nhập (backend đã xác nhận refresh token hợp lệ)
  authenticated,

  /// CÓ token trong máy NHƯNG backend chưa xác nhận được (network error/sleep).
  /// KHÔNG coi là SESSION_EXPIRED, KHÔNG xóa token, KHÔNG bắt đăng nhập lại.
  /// Chỉ khi backend refresh SUCCESS mới chuyển sang authenticated.
  unverified,

  /// Chưa đăng nhập (guest mode) — không có refresh token
  guest,

  /// Phiên đăng nhập đã hết hạn (backend xác nhận refresh token invalid)
  sessionExpired,

  /// Không có kết nối mạng — không tự logout, giữ token
  networkUnavailable,
}

/// Kết quả refresh token
enum RefreshResult {
  /// Refresh thành công, đã có token mới
  success,

  /// Refresh token JWT đã hết hạn hoặc không hợp lệ (server trả 401/403)
  /// → Cần logout
  invalid,

  /// Lỗi mạng / server không phản hồi → KHÔNG logout, giữ token để thử lại sau
  /// → Không được logout người dùng
  networkError,
}

/// Kết quả validate session
enum SessionValidationResult {
  valid,
  invalid,
  networkError,
}
class AuthService {
  static final AuthService _instance = AuthService._internal();
  factory AuthService() => _instance;
  AuthService._internal() {
    _initConnectivity();
  }

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  final _repository = TaiKhoanBenhNhanRepository();
  final Dio _refreshDio = Dio(
    BaseOptions(
      baseUrl: ApiConfig.baseUrl,
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(seconds: 45),
      sendTimeout: const Duration(seconds: 45),
      headers: const {
        'Content-Type': 'application/json',
        'X-Client': 'mobile',
      },
    ),
  );
  final _secureStorage = FlutterSecureStorage(
    aOptions: const AndroidOptions(
      encryptedSharedPreferences: true, // Giữ token bền vững trên Android
      resetOnError: true, // Tự động reset key nếu Keystore lỗi, tránh crash
    ),
  );

  String? _token;
  String? _refreshToken;
  LoginResponseModel? _currentUser;
  bool _sessionExpiredNotified = false;

  /// Clock Skew: offset giữa thời gian server và thời gian thiết bị
  /// Dương nếu server nhanh hơn, âm nếu server chậm hơn
  Duration? _serverTimeOffset;

  /// Callback để TokenInterceptor có thể yêu cầu logout khi refresh token thất bại
  VoidCallback? onLogoutRequired;

  /// Sự kiện phiên đăng nhập hết hạn (refresh token invalid).
  /// MainScreen lắng nghe để hiển thị thông báo tại Home — KHÔNG navigate.
  final StreamController<void> _sessionExpiredController =
      StreamController<void>.broadcast();
  Stream<void> get sessionExpiredStream => _sessionExpiredController.stream;

  /// Stream broadcast trạng thái xác thực (cho NetworkBanner khi unverified).
  final StreamController<AuthStatus> _statusController =
      StreamController<AuthStatus>.broadcast();
  Stream<AuthStatus> get statusStream => _statusController.stream;

  /// Trạng thái xác thực hiện tại
  AuthStatus _status = AuthStatus.loading;
  AuthStatus get status => _status;

  /// Guard idempotent cho loadToken(): concurrent call trả về cùng future,
  /// tránh 2 request refresh-token song song (1 cái 401 → logout nhầm).
  Future<void>? _loadTokenFuture;

  /// Gán status + phát stream (dùng thay cho `_status = ...` trực tiếp
  /// để NetworkBanner cập nhật; bỏ qua nếu giá trị không đổi).
  void _setStatus(AuthStatus value) {
    if (_status == value) return;
    _status = value;
    if (!_statusController.isClosed) {
      _statusController.add(value);
    }
  }

  /// Lắng nghe Wifi/4G thay đổi → gán [AuthStatus.networkUnavailable] khi mất mạng.
  void _initConnectivity() {
    try {
      _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
        results,
      ) {
        if (results.contains(ConnectivityResult.none)) {
          // Mất mạng hoàn toàn
          _setStatus(AuthStatus.networkUnavailable);
        } else {
          // Có mạng lại -> Nếu đang ở networkUnavailable, thử load lại token
          if (_status == AuthStatus.networkUnavailable ||
              (_status == AuthStatus.unverified && _refreshToken != null)) {
            loadToken();
          }
        }
      });
    } catch (e) {
      // [LOG] debugPrint('Init connectivity error: $e');
    }
  }

  /// Đang dùng phiên cũ (có token nhưng backend chưa xác nhận do mạng yếu).
  bool get isUsingStaleSession => _status == AuthStatus.unverified;

  /// Flag cho biết loadToken() đã hoàn thành chưa
  /// Dùng để các thành phần khác (MainScreen, ...) biết khi nào có thể gọi API
  bool get isTokenLoaded => _status != AuthStatus.loading;

  String? get token => _token;
  String? get refreshToken => _refreshToken;
  LoginResponseModel? get currentUser => _currentUser;

  /// Lấy maTaiKhoanBn từ JWT token
  int? get maTaiKhoanBn {
    if (_token == null) return null;
    try {
      final decoded = JwtDecoder.decode(_token!);
      return decoded['maTaiKhoanBn'] as int?;
    } catch (e) {
      return null;
    }
  }

  /// Kiểm tra xem tài khoản đã có hồ sơ bệnh nhân chưa
  bool get hasPatientProfile => maBenhNhan != null;

  /// Thời gian hiện tại đã hiệu chỉnh theo server (Clock Skew)
  DateTime get _correctedNow {
    if (_serverTimeOffset == null) return DateTime.now();
    return DateTime.now().add(_serverTimeOffset!);
  }

  /// Cập nhật time offset từ thời gian server (gọi sau mỗi API response thành công)
  void updateTimeOffset(DateTime serverTime) {
    _serverTimeOffset = serverTime.difference(DateTime.now());
    // [LOG] debugPrint('Server time offset updated: ${_serverTimeOffset!.inSeconds}s');
    _saveOffsetToPrefs();
  }

  /// Lấy thời gian server hiệu chỉnh (cho các class khác nếu cần)
  DateTime? get correctedNow {
    if (_serverTimeOffset == null) return null;
    return _correctedNow;
  }

  /// Lưu offset vào SharedPreferences để dùng khi offline
  Future<void> _saveOffsetToPrefs() async {
    if (_serverTimeOffset == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'server_time_offset_ms',
      _serverTimeOffset!.inMilliseconds,
    );
  }

  /// Đọc offset từ SharedPreferences (dùng khi offline không gọi được server)
  Future<void> _loadOffsetFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final offsetMs = prefs.getInt('server_time_offset_ms');
      if (offsetMs != null) {
        _serverTimeOffset = Duration(milliseconds: offsetMs);
        // [LOG] debugPrint(
          // [LOG] 'Loaded saved server time offset: ${_serverTimeOffset!.inSeconds}s',
        // [LOG] );
      }
    } catch (e) {
      // [LOG] debugPrint('Load offset error: $e');
    }
  }

  /// Lấy maBenhNhan từ JWT token
  int? get maBenhNhan {
    if (_token == null) return null;
    try {
      final decoded = JwtDecoder.decode(_token!);
      final value = decoded['maBenhNhan'] as int?;
      // Backend set 0 khi chưa có hồ sơ bệnh nhân, coi như null
      if (value == null || value == 0) return null;
      return value;
    } catch (e) {
      return null;
    }
  }

  /// Đăng nhập - trả về LoginResponseModel nếu thành công, throw Exception nếu thất bại
  Future<LoginResponseModel> login(String identity, String password) async {
    final data = await _repository.login(identity, password);
    final loginResponse = LoginResponseModel.fromJson(data);
    _token = loginResponse.token;
    _refreshToken = loginResponse.refreshToken;
    _currentUser = loginResponse;
    _sessionExpiredNotified = false;
    _lastRefreshFailure = null;
    _setStatus(AuthStatus.authenticated);
    await _saveToken();
    await _saveRefreshToken();
    return loginResponse;
  }

  /// Đăng ký tài khoản mới
  Future<Map<String, dynamic>> register({
    required String username,
    required String email,
    required String password,
    String? phone,
  }) async {
    final data = await _repository.register(
      username: username,
      email: email,
      matKhau: password,
      soDienThoai: phone,
    );
    return data;
  }

  /// Gửi OTP xác thực email (dùng endpoint /verify-email/send-otp)
  Future<Map<String, dynamic>> sendOtpVerifyEmail(String email) async {
    return await _repository.sendOtpVerifyEmail(email);
  }

  /// Xác thực email bằng OTP (endpoint /verify-email/confirm-otp)
  Future<Map<String, dynamic>> confirmOtpVerifyEmail(
    String email,
    String otp,
  ) async {
    return await _repository.confirmOtpVerifyEmail(email, otp);
  }

  /// Xác thực email (cũ - deprecated). Ne plus utiliser : utilisez confirmOtpVerifyEmail(email, otp).

  Future<bool> verifyEmail(String email) async {
    final result = await _repository.verifyEmail(email);
    return result['message'] != null;
  }

  /// Gửi OTP quên mật khẩu
  Future<Map<String, dynamic>?> sendOtpForgotPassword(String email) async {
    try {
      return await _repository.sendOtpForgotPassword(email);
    } catch (e) {
      // [LOG] debugPrint('Send OTP error: $e');
      return null;
    }
  }

  /// Xác thực OTP
  Future<bool> verifyOtp(String email, String otp) async {
    try {
      final result = await _repository.verifyOtp(email, otp);
      return result['message'] != null;
    } catch (e) {
      // [LOG] debugPrint('Verify OTP error: $e');
      return false;
    }
  }

  /// Đổi mật khẩu khi đã login. Trả message thành công, throw nếu lỗi.
  Future<String> changePassword(String oldPassword, String newPassword) async {
    final id = maTaiKhoanBn;
    if (id == null) {
      throw Exception('Không tìm thấy tài khoản');
    }
    return await _repository.changePassword(id, oldPassword, newPassword);
  }

  /// Đổi mật khẩu
  Future<bool> forgotPassword(String email, String newPassword) async {
    try {
      final result = await _repository.forgotPassword(email, newPassword);
      return result['message'] != null;
    } catch (e) {
      // [LOG] debugPrint('Forgot password error: $e');
      return false;
    }
  }

  /// Xác định refresh token có THỰC SỰ không hợp lệ hay không dựa trên response.
  ///
  ///  Không chỉ dựa vào status code — phải kiểm tra message body
  /// theo contract backend POST /refresh-token. Khi backend đổi message,

  /// Contract backend hiện tại:
  /// - 400 "Thiếu refresh token!" → KHÔNG phải session expired
  /// - 401 "Refresh token không hợp lệ hoặc đã hết hạn!" → session expired
  /// - 401 "Token không phải là refresh token!" → session expired
  /// - 401 "Refresh token đã bị thu hồi hoặc không tồn tại..." → session expired
  /// - 403 "Yêu cầu không hợp lệ (thiếu CSRF header)!" → chỉ web, mobile bỏ qua
  bool isRefreshTokenInvalidResponse(Object? response) {
    if (response is! DioException) return false;
    final statusCode = response.response?.statusCode;
    // Chỉ xem xét khi có HTTP response (không phải lỗi mạng/timeout)
    if (statusCode == null) return false;

    // Đọc message từ body (có thể là Map hoặc String)
    final data = response.response?.data;
    String message = '';
    if (data is Map) {
      message = (data['message'] as String? ?? '').toLowerCase();
    } else if (data is String) {
      message = data.toLowerCase();
    }

    if (statusCode == 401) {
      return true;
    }

    if (statusCode == 403) {
      return message.contains('không hợp lệ') ||
          message.contains('đã hết hạn') ||
          message.contains('thu hồi') ||
          message.contains('không tồn tại') ||
          message.contains('không phải là refresh token');
    }

    return false;
  }

  void setToken(String token) {
    _token = token;
    try {
      final decoded = JwtDecoder.decode(token);
      _currentUser = LoginResponseModel(
        token: token,
        refreshToken: _refreshToken ?? '',
        maTaiKhoanBn: decoded['maTaiKhoanBn'] as int? ?? 0,
        maBenhNhan: decoded['maBenhNhan'] as int?,
        username: decoded['sub'] as String? ?? '',
        email: decoded['email'] as String? ?? '',
        soDienThoai: decoded['soDienThoai'] as String?,
        emailVerified: decoded['emailVerified'] as bool? ?? false,
      );
    } catch (e) {
      // [LOG] debugPrint('Error decoding token: $e');
    }
  }

  /// Lưu access token vào storage (SecureStorage + SharedPreferences fallback)
  Future<void> _saveToken() async {
    if (_token == null) return;
    try {
      await _secureStorage.write(key: 'auth_token', value: _token!);
    } catch (e) {
      // [LOG] debugPrint('SecureStorage write token error: $e');
      // Nếu lỗi Keystore, thử xóa toàn bộ rồi ghi lại
      try {
        await _secureStorage.deleteAll();
        await _secureStorage.write(key: 'auth_token', value: _token!);
      } catch (e2) {
        // [LOG] debugPrint('SecureStorage retry write token error: $e2');
      }
    }
    // Fallback: luôn ghi vào SharedPreferences
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('auth_token', _token!);
  }

  /// Lưu refresh token vào storage (SecureStorage + SharedPreferences fallback)
  Future<void> _saveRefreshToken() async {
    if (_refreshToken == null) return;
    try {
      await _secureStorage.write(
        key: 'auth_refresh_token',
        value: _refreshToken!,
      );
    } catch (e) {
      // [LOG] debugPrint('SecureStorage write refresh token error: $e');
      try {
        await _secureStorage.deleteAll();
        await _secureStorage.write(
          key: 'auth_refresh_token',
          value: _refreshToken!,
        );
      } catch (e2) {
        // [LOG] debugPrint('SecureStorage retry write refresh token error: $e2');
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('auth_refresh_token', _refreshToken!);
  }

  /// Đọc access token từ storage (SecureStorage ưu tiên, fallback SharedPreferences)
  Future<String?> _readTokenFromStorage() async {
    try {
      final token = await _secureStorage.read(key: 'auth_token');
      if (token != null) {
        // [LOG] debugPrint('Token found in SecureStorage');
        return token;
      }
    } catch (e) {
      // [LOG] debugPrint('SecureStorage read token error: $e');
      try {
        await _secureStorage.deleteAll();
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('auth_token');
    if (token != null) {
      // [LOG] debugPrint('Token found in SharedPreferences fallback');
    }
    return token;
  }

  /// Đọc refresh token từ storage (SecureStorage ưu tiên, fallback SharedPreferences)
  Future<String?> _readRefreshTokenFromStorage() async {
    try {
      final token = await _secureStorage.read(key: 'auth_refresh_token');
      if (token != null) {
        // [LOG] debugPrint('Refresh token found in SecureStorage');
        return token;
      }
    } catch (e) {
      // [LOG] debugPrint('SecureStorage read refresh token error: $e');
      try {
        await _secureStorage.deleteAll();
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('auth_refresh_token');
    if (token != null) {
      // [LOG] debugPrint('Refresh token found in SharedPreferences fallback');
    }
    return token;
  }

  /// Xóa toàn bộ token khỏi storage
  Future<void> _clearStorage() async {
    try {
      await _secureStorage.delete(key: 'auth_token');
      await _secureStorage.delete(key: 'auth_refresh_token');
    } catch (e) {
      // [LOG] debugPrint('SecureStorage delete error: $e');
      try {
        await _secureStorage.deleteAll();
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('auth_token');
    await prefs.remove('auth_refresh_token');
  }

  /// Lấy thời gian hết hạn của JWT token từ claim 'exp' (Unix timestamp)
  DateTime? _getExpiryDate(String jwtToken) {
    try {
      final decoded = JwtDecoder.decode(jwtToken);
      final exp = decoded['exp'] as int?;
      if (exp == null) return null;
      return DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
    } catch (e) {
      return null;
    }
  }

  /// Kiểm tra token hiện tại có hết hạn không
  bool get isTokenExpired {
    if (_token == null) return true;
    try {
      final expiryTime = _getExpiryDate(_token!);
      if (expiryTime == null) return true;
      return expiryTime.isBefore(_correctedNow);
    } catch (e) {
      return true;
    }
  }

  /// Kiểm tra refresh token có hết hạn không
  bool get isRefreshTokenExpired {
    if (_refreshToken == null) return true;
    try {
      final expiryTime = _getExpiryDate(_refreshToken!);
      if (expiryTime == null) return true;
      return expiryTime.isBefore(_correctedNow);
    } catch (e) {
      return true;
    }
  }

/// Single-flight validate session
  Future<SessionValidationResult>? _validateInFlight;

  /// Single-flight refresh: tất cả caller dùng chung một Future
  Future<RefreshResult>? _refreshInFlight;

  /// Thời điểm refresh thất bại kiểu network (cooldown 3s chỉ sau networkError)
  DateTime? _lastRefreshFailure;

  /// Cooldown 3s giữa các lần thử refresh sau networkError (tránh loop 401 → refresh → fail).
  static const Duration refreshCooldown = Duration(seconds: 3);

  bool get _canAttemptRefresh {
    if (_lastRefreshFailure == null) return true;
    return DateTime.now().difference(_lastRefreshFailure!) >= refreshCooldown;
  }

  Future<RefreshResult> refreshAccessToken({
    String caller = 'unknown',
    bool bypassCooldown = false,
  }) async {
    if (_refreshInFlight != null) {
      // [LOG] debugPrint(
        // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller -> reuse in-flight future',
      // [LOG] );
      return _refreshInFlight!;
    }

    final future = _doRefreshAccessToken(
      caller: caller,
      bypassCooldown: bypassCooldown,
    );
    _refreshInFlight = future;
    future.whenComplete(() {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
      }
    });
    return future;
  }

  Future<RefreshResult> _doRefreshAccessToken({
    required String caller,
    required bool bypassCooldown,
  }) async {
    // [LOG] debugPrint(
      // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller start',
    // [LOG] );
    // Không còn kiểm tra isRefreshTokenExpired ở client.
    // Phải gửi request tới backend để backend xác thực refresh token.
    if (_refreshToken == null) return RefreshResult.invalid;

    if (!bypassCooldown && !_canAttemptRefresh) {
      // [LOG] debugPrint(
        // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller: In cooldown, skipping refresh attempt',
      // [LOG] );
      return RefreshResult.networkError;
    }

    try {
      final response = await _refreshDio.post(
        '/tai-khoan-benh-nhan/refresh-token',
        data: {'refreshToken': _refreshToken},
      );
      final data = response.data as Map<String, dynamic>;
      final newToken = data['token'] as String?;
      final newRefreshToken = data['refreshToken'] as String?;

      if (newToken != null) {
        _token = newToken;
        _refreshToken = newRefreshToken ?? _refreshToken;
        await _saveToken();
        if (newRefreshToken != null) {
          await _saveRefreshToken();
        }
        try {
          final decoded = JwtDecoder.decode(newToken);
          _currentUser = LoginResponseModel(
            token: newToken,
            refreshToken: _refreshToken ?? '',
            maTaiKhoanBn: decoded['maTaiKhoanBn'] as int? ?? 0,
            maBenhNhan: decoded['maBenhNhan'] as int?,
            username: decoded['sub'] as String? ?? '',
            email: decoded['email'] as String? ?? '',
            soDienThoai: decoded['soDienThoai'] as String?,
            emailVerified: decoded['emailVerified'] as bool? ?? false,
          );
        } catch (_) {}
        _setStatus(AuthStatus.authenticated);
        _lastRefreshFailure = null;
        // [LOG] debugPrint(
          // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller -> success',
        // [LOG] );
        return RefreshResult.success;
      }
      _lastRefreshFailure = null;
      return RefreshResult.invalid;
    } on DioException catch (e) {
      // [LOG] debugPrint(
        // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller error: $e',
      // [LOG] );

      final status = e.response?.statusCode;
      if (status == null ||
          status >= 500 ||
          status == 408 ||
          status == 429) {
        _lastRefreshFailure = DateTime.now();
        return RefreshResult.networkError;
      }
      _lastRefreshFailure = null;
      return RefreshResult.invalid;
    } catch (e) {
      // [LOG] debugPrint(
        // [LOG] '[${DateTime.now().toIso8601String()}] refreshAccessToken caller=$caller error: $e',
      // [LOG] );
      _lastRefreshFailure = DateTime.now();
      return RefreshResult.networkError;
    }
  }

Future<SessionValidationResult> validateSession() async {
    if (_validateInFlight != null) {
      return _validateInFlight!;
    }
    final future = _doValidateSession();
    _validateInFlight = future;
    future.whenComplete(() {
      if (identical(_validateInFlight, future)) {
        _validateInFlight = null;
      }
    });
    return future;
  }

  Future<SessionValidationResult> _doValidateSession() async {
    await ensureTokenLoaded();
    if (!isLoggedIn) {
      return SessionValidationResult.invalid;
    }
    try {
      final dio = DioClient().dio;
      final response = await dio.get('/tai-khoan-benh-nhan/validate-session');
      if (response.statusCode == 200) {
        return SessionValidationResult.valid;
      }
      return SessionValidationResult.invalid;
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 401) {
        final data = e.response?.data;
        String? code;
        if (data is Map) {
          code = data['code']?.toString();
        }
        if (code == 'SESSION_REVOKED') {
          await notifySessionExpired();
        }
        return SessionValidationResult.invalid;
      }
      return SessionValidationResult.networkError;
    } catch (_) {
      return SessionValidationResult.networkError;
    }
  }

  void _completeTokenLoad() {
    if (!_isTokenLoadCompleter.isCompleted) {
      _isTokenLoadCompleter.complete();
    }
  }

  /// Load token từ storage khi khởi động app (idempotent —
  /// concurrent call trả về cùng future, tránh double refresh).
  Future<void> loadToken() {
    if (_loadTokenFuture != null) {
      return _loadTokenFuture!;
    }
    late final Future<void> loadFuture;
    loadFuture = _doLoadToken().whenComplete(() {
      if (identical(_loadTokenFuture, loadFuture)) {
        _loadTokenFuture = null;
      }
    });
    _loadTokenFuture = loadFuture;
    return loadFuture;
  }

  /// Body gốc của loadToken() — giữ nguyên logic, chỉ đổi tên.
  Future<void> _doLoadToken() async {
    try {
      await _loadOffsetFromPrefs();

      final savedToken = await _readTokenFromStorage();
      final savedRefreshToken = await _readRefreshTokenFromStorage();

      if (savedToken == null && savedRefreshToken == null) {
        // [LOG] debugPrint('No saved token found, app starts in guest mode');
        _setStatus(AuthStatus.guest);
        return;
      }

      _refreshToken = savedRefreshToken;
      if (savedToken != null) {
        setToken(savedToken);
      }

      if (_refreshToken == null) {
        // [LOG] debugPrint('No refresh token found, app starts in guest mode');
        _setStatus(AuthStatus.guest);
        return;
      }

      // [LOG] debugPrint('Has refresh token, verifying with backend...');
      final refreshFuture = refreshAccessToken(
        caller: 'loadToken',
        bypassCooldown:
            _status == AuthStatus.unverified ||
            _status == AuthStatus.networkUnavailable,
      );
      RefreshResult result;
      try {
        result = await refreshFuture.timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            // [LOG] debugPrint('Refresh token timeout');
            refreshFuture.then((r) async {
              if (r == RefreshResult.invalid) {
                await notifySessionExpired(fromAppStart: true);
              }
            });
            return RefreshResult.networkError;
          },
        );
      } catch (e) {
        result = RefreshResult.networkError;
      }

      if (result == RefreshResult.success) {
        // [LOG] debugPrint('Token refreshed successfully');
        _setStatus(AuthStatus.authenticated);
        return;
      }

      if (result == RefreshResult.invalid) {
        // [LOG] debugPrint('Refresh token expired or invalid, session expired');
        await notifySessionExpired(fromAppStart: true);
        return;
      }

      // [LOG] debugPrint(
        // [LOG] 'Network error during refresh → check connectivity (UNVERIFIED vs networkUnavailable)',
      // [LOG] );
      try {
        final connectivityResult = await Connectivity().checkConnectivity();
        if (connectivityResult.contains(ConnectivityResult.none)) {
          _setStatus(AuthStatus.networkUnavailable);
        } else {
          _setStatus(
            AuthStatus.unverified,
          ); // Có Wifi/4G nhưng server không phản hồi
        }
      } catch (_) {
        _setStatus(AuthStatus.unverified);
      }
    } catch (e) {
      // [LOG] debugPrint('Load token error: $e');
      if (_refreshToken == null && _token == null) {
        _setStatus(AuthStatus.guest);
      } else {
        try {
          final connectivityResult = await Connectivity().checkConnectivity();
          if (connectivityResult.contains(ConnectivityResult.none)) {
            _setStatus(AuthStatus.networkUnavailable);
          } else {
            _setStatus(AuthStatus.unverified);
          }
        } catch (_) {
          _setStatus(AuthStatus.unverified);
        }
      }
    } finally {
      _completeTokenLoad();
    }
  }

  final _isTokenLoadCompleter = Completer<void>();

  Future<bool> ensureTokenLoaded() async {
    if (isTokenLoaded) return isLoggedIn;
    await _isTokenLoadCompleter.future;
    return isLoggedIn;
  }

  /// Xóa token local + set guest + phát sự kiện session expired.
  /// CHỈ được gọi khi backend XÁC NHẬN refresh token thực sự hết hạn/invalid
  /// (401 + message phù hợp contract).
  Future<void> notifySessionExpired({bool fromAppStart = false}) async {
    final hadToken = _token != null || _refreshToken != null;
    _token = null;
    _refreshToken = null;
    _currentUser = null;
    _setStatus(AuthStatus.sessionExpired);
    if (hadToken &&
        !_sessionExpiredNotified &&
        !_sessionExpiredController.isClosed) {
      _sessionExpiredNotified = true;
      _sessionExpiredController.add(null);
    }
    await _clearStorage();
    await _clearDeviceTokenCache();
  }

  /// Xử lý tập trung khi phiên đăng nhập hết hạn (refresh token invalid/revoked).
  /// Clear session + chuyển GUEST + phát sự kiện để MainScreen/Home xử lý.

  void handleSessionExpired() {
    _token = null;
    _refreshToken = null;
    _currentUser = null;
    _setStatus(AuthStatus.sessionExpired);
    _clearStorage();
    _clearDeviceTokenCache();
    if (!_sessionExpiredController.isClosed) {
      _sessionExpiredController.add(null);
    }
  }

  /// Xóa cache đăng ký device-token (tránh import vòng với DeviceTokenApiService
  /// nên xóa trực tiếp theo prefix key).
  Future<void> _clearDeviceTokenCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().where(
        (k) => k.startsWith('device_token_cache_v1'),
      )) {
        await prefs.remove(key);
      }
    } catch (_) {}
  }

  Future<void> logout() async {
    final refreshToken = _refreshToken;
    if (refreshToken != null && refreshToken.isNotEmpty) {
      try {
        await _refreshDio.post(
          '/tai-khoan-benh-nhan/logout',
          data: {'refreshToken': refreshToken},
        );
      } catch (_) {
        // Continue local logout when the API is unavailable.
      }
    }
    _token = null;
    _refreshToken = null;
    _currentUser = null;
    _setStatus(AuthStatus.guest);
    await _clearStorage();
    await _clearDeviceTokenCache();
  }

  /// Hủy listener connectivity (gọi khi app dispose nếu cần).
  void dispose() {
    _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
  }

  /// Đã đăng nhập: có token trong memory. Bao gồm cả UNVERIFIED + networkUnavailable
  bool get isLoggedIn =>
      (_status == AuthStatus.authenticated ||
          _status == AuthStatus.unverified ||
          _status == AuthStatus.networkUnavailable) &&
      _token != null;
}
