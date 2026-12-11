import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logging/app_logger.dart';
import 'secure_storage.dart';

/// Computes the legacy plaintext `SharedPreferences` key used by
/// `supabase_flutter` 2.12.4's default `SharedPreferencesLocalStorage`:
/// `sb-<project-ref>-auth-token`.
///
/// Returns `null` when [supabaseUrl] is malformed or has an empty host.
String? legacySupabaseSessionKey(String supabaseUrl) {
  final uri = Uri.tryParse(supabaseUrl.trim());
  if (uri == null || uri.host.isEmpty) return null;
  final subdomain = uri.host.split('.').first;
  if (subdomain.isEmpty) return null;
  return 'sb-$subdomain-auth-token';
}

/// [LocalStorage] adapter backed by [SecureStorage] (`flutter_secure_storage`).
///
/// Stores Supabase auth sessions (access + refresh JWTs) encrypted at rest in
/// Android EncryptedSharedPreferences / iOS Keychain instead of plaintext
/// `SharedPreferences`, per ADR-0010.
class SecureSupabaseLocalStorage extends LocalStorage {
  SecureSupabaseLocalStorage({
    SecureStorage? secureStorage,
    String? legacyPrefsKey,
    Future<SharedPreferences> Function()? prefsLoader,
    String sessionKey = SecureStorage.kSupabaseSession,
  })  : _secureStorage = secureStorage ?? SecureStorage(),
        _legacyPrefsKey = legacyPrefsKey,
        _prefsLoader = prefsLoader ?? SharedPreferences.getInstance,
        _sessionKey = sessionKey;

  final SecureStorage _secureStorage;
  final String? _legacyPrefsKey;
  final Future<SharedPreferences> Function() _prefsLoader;
  final String _sessionKey;

  @override
  Future<void> initialize() async {
    final legacyKey = _legacyPrefsKey;
    if (legacyKey == null) return;

    // Business rule (ADR-0010): POS devices upgrading from earlier builds hold
    // their Supabase refresh/access token in plaintext SharedPreferences.
    // Migrate it once on boot into FlutterSecureStorage so cashiers/owners are
    // not abruptly signed out mid-shift, then immediately remove the plaintext
    // key so credentials never linger unencrypted on disk.
    try {
      final existingSecure = await _secureStorage.read(_sessionKey);
      final prefs = await _prefsLoader();
      final legacyValue = prefs.getString(legacyKey);
      if (legacyValue != null && legacyValue.isNotEmpty) {
        if (existingSecure == null || existingSecure.isEmpty) {
          await _secureStorage.write(_sessionKey, legacyValue);
        }
        await prefs.remove(legacyKey);
      }
    } catch (e, st) {
      AppLogger.instance.w(
        'Legacy Supabase session migration failed; continuing boot',
        error: e,
        stackTrace: st,
      );
    }
  }

  @override
  Future<bool> hasAccessToken() async => (await accessToken()) != null;

  @override
  Future<String?> accessToken() async {
    // Business rule: Android EncryptedSharedPreferences keys are hardware-bound
    // and can throw PlatformException / BadPaddingException after device backup
    // restore or keystore reset. Clearing the unreadable entry and returning
    // null lets the app recover cleanly to /login instead of crashing in a
    // startup boot loop.
    try {
      final value = await _secureStorage.read(_sessionKey);
      if (value == null || value.isEmpty) return null;
      return value;
    } catch (e, st) {
      AppLogger.instance.w(
        'Failed to read encrypted Supabase session; clearing corrupted entry',
        error: e,
        stackTrace: st,
      );
      try {
        await _secureStorage.delete(_sessionKey);
      } catch (deleteError, deleteStack) {
        AppLogger.instance.w(
          'Failed to clear corrupted Supabase session entry',
          error: deleteError,
          stackTrace: deleteStack,
        );
      }
      return null;
    }
  }

  @override
  Future<void> persistSession(String persistSessionString) =>
      _secureStorage.write(_sessionKey, persistSessionString);

  @override
  Future<void> removePersistedSession() async {
    await _secureStorage.delete(_sessionKey);

    final legacyKey = _legacyPrefsKey;
    if (legacyKey == null) return;

    try {
      final prefs = await _prefsLoader();
      if (prefs.containsKey(legacyKey)) {
        await prefs.remove(legacyKey);
      }
    } catch (e, st) {
      AppLogger.instance.w(
        'Failed to remove legacy Supabase session key during sign-out',
        error: e,
        stackTrace: st,
      );
    }
  }
}

/// [GotrueAsyncStorage] adapter backed by [SecureStorage] for PKCE code
/// verifiers, namespaced under [keyPrefix] so PKCE entries never collide with
/// [SecureStorage.kSupabaseSession].
class SecureGotrueAsyncStorage extends GotrueAsyncStorage {
  SecureGotrueAsyncStorage({
    SecureStorage? secureStorage,
    String keyPrefix = 'auth.pkce.',
  })  : _secureStorage = secureStorage ?? SecureStorage(),
        _keyPrefix = keyPrefix;

  final SecureStorage _secureStorage;
  final String _keyPrefix;

  @override
  Future<String?> getItem({required String key}) =>
      _secureStorage.read('$_keyPrefix$key');

  @override
  Future<void> setItem({required String key, required String value}) =>
      _secureStorage.write('$_keyPrefix$key', value);

  @override
  Future<void> removeItem({required String key}) =>
      _secureStorage.delete('$_keyPrefix$key');
}

/// Builds [FlutterAuthClientOptions] wired to [SecureStorage] so both the
/// foreground app (`main.dart`) and the WorkManager background isolate
/// (`background_sync.dart`) read and write the exact same encrypted session.
///
/// Business rule: foreground and background isolates must share identical
/// session storage; if the background isolate falls back to default
/// `SharedPreferences`, periodic sync sees `currentUser == null` after the
/// legacy plaintext key has been migrated and wiped.
FlutterAuthClientOptions buildSupabaseAuthOptions(
  String supabaseUrl, {
  SecureStorage? secureStorage,
}) {
  final storage = secureStorage ?? SecureStorage();
  return FlutterAuthClientOptions(
    localStorage: SecureSupabaseLocalStorage(
      secureStorage: storage,
      legacyPrefsKey: legacySupabaseSessionKey(supabaseUrl),
    ),
    pkceAsyncStorage: SecureGotrueAsyncStorage(
      secureStorage: storage,
    ),
  );
}
