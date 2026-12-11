import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/storage/secure_storage.dart';
import 'package:kopiyantea_pos/core/storage/secure_supabase_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _InMemorySecureStorage extends SecureStorage {
  _InMemorySecureStorage([Map<String, String>? initial])
      : data = Map<String, String>.from(initial ?? const <String, String>{});

  final Map<String, String> data;
  final List<String> deletedKeys = <String>[];
  Object? readError;

  @override
  Future<void> write(String key, String value) async {
    data[key] = value;
  }

  @override
  Future<String?> read(String key) async {
    if (readError != null) {
      throw readError!;
    }
    return data[key];
  }

  @override
  Future<void> delete(String key) async {
    deletedKeys.add(key);
    data.remove(key);
  }

  @override
  Future<void> clearAll() async {
    data.clear();
  }
}

void main() {
  group('legacySupabaseSessionKey', () {
    test(
        'extracts project ref key from Supabase URL and returns null on invalid input',
        () {
      expect(
        legacySupabaseSessionKey('https://snidupbkvmhsqzlvmsqa.supabase.co'),
        'sb-snidupbkvmhsqzlvmsqa-auth-token',
      );
      expect(legacySupabaseSessionKey(''), isNull);
      expect(legacySupabaseSessionKey('not-a-valid-url'), isNull);
      expect(legacySupabaseSessionKey('://malformed'), isNull);
      expect(legacySupabaseSessionKey('https://.supabase.co'), isNull);
    });
  });

  group('SecureSupabaseLocalStorage', () {
    test('fresh device persists, reads, and removes session in SecureStorage',
        () async {
      SharedPreferences.setMockInitialValues(const <String, Object>{});
      final secure = _InMemorySecureStorage();
      final storage = SecureSupabaseLocalStorage(
        secureStorage: secure,
        legacyPrefsKey: 'sb-demo-auth-token',
      );

      await storage.initialize();
      expect(await storage.hasAccessToken(), isFalse);
      expect(await storage.accessToken(), isNull);

      const sessionJson = '{"access_token":"fresh-tok","refresh_token":"ref"}';
      await storage.persistSession(sessionJson);

      expect(secure.data[SecureStorage.kSupabaseSession], sessionJson);
      expect(await storage.hasAccessToken(), isTrue);
      expect(await storage.accessToken(), sessionJson);

      await storage.removePersistedSession();

      expect(secure.data.containsKey(SecureStorage.kSupabaseSession), isFalse);
      expect(await storage.hasAccessToken(), isFalse);
      expect(await storage.accessToken(), isNull);
    });

    test(
        'upgrade migration copies legacy SharedPreferences session to SecureStorage and wipes plaintext key',
        () async {
      const legacyKey = 'sb-demo-auth-token';
      const legacyJson = '{"access_token":"tok"}';
      SharedPreferences.setMockInitialValues(<String, Object>{
        legacyKey: legacyJson,
      });

      final secure = _InMemorySecureStorage();
      final storage = SecureSupabaseLocalStorage(
        secureStorage: secure,
        legacyPrefsKey: legacyKey,
      );

      await storage.initialize();

      expect(secure.data[SecureStorage.kSupabaseSession], legacyJson);
      expect(await storage.hasAccessToken(), isTrue);
      expect(await storage.accessToken(), legacyJson);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(legacyKey), isFalse);
    });

    test(
        'upgrade idempotency keeps newer SecureStorage session and still wipes stale plaintext key',
        () async {
      const legacyKey = 'sb-demo-auth-token';
      const oldLegacyJson = '{"access_token":"old-tok"}';
      const newerSecureJson = '{"access_token":"new-tok"}';
      SharedPreferences.setMockInitialValues(<String, Object>{
        legacyKey: oldLegacyJson,
      });

      final secure = _InMemorySecureStorage(<String, String>{
        SecureStorage.kSupabaseSession: newerSecureJson,
      });
      final storage = SecureSupabaseLocalStorage(
        secureStorage: secure,
        legacyPrefsKey: legacyKey,
      );

      await storage.initialize();

      expect(secure.data[SecureStorage.kSupabaseSession], newerSecureJson);
      expect(await storage.accessToken(), newerSecureJson);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(legacyKey), isFalse);
    });

    test(
        'corrupted keystore recovery returns null and deletes unreadable entry instead of crashing',
        () async {
      SharedPreferences.setMockInitialValues(const <String, Object>{});
      final secure = _InMemorySecureStorage(<String, String>{
        SecureStorage.kSupabaseSession: 'corrupted-ciphertext',
      })
        ..readError = PlatformException(
          code: 'BadPaddingException',
          message: 'Android Keystore key invalidated after backup restore',
        );

      final storage = SecureSupabaseLocalStorage(
        secureStorage: secure,
        legacyPrefsKey: 'sb-demo-auth-token',
      );

      expect(await storage.accessToken(), isNull);
      expect(secure.deletedKeys, contains(SecureStorage.kSupabaseSession));
      expect(secure.data.containsKey(SecureStorage.kSupabaseSession), isFalse);
    });
  });

  group('SecureGotrueAsyncStorage', () {
    test(
        'round-trips PKCE verifier under auth.pkce. prefix without colliding with session key',
        () async {
      final secure = _InMemorySecureStorage(<String, String>{
        SecureStorage.kSupabaseSession: '{"access_token":"keep-me"}',
      });
      final pkceStorage = SecureGotrueAsyncStorage(secureStorage: secure);

      await pkceStorage.setItem(key: 'code_verifier', value: 'verifier-123');
      expect(secure.data['auth.pkce.code_verifier'], 'verifier-123');
      expect(
        await pkceStorage.getItem(key: 'code_verifier'),
        'verifier-123',
      );
      expect(
        secure.data[SecureStorage.kSupabaseSession],
        '{"access_token":"keep-me"}',
      );

      await pkceStorage.removeItem(key: 'code_verifier');
      expect(await pkceStorage.getItem(key: 'code_verifier'), isNull);
      expect(
        secure.data[SecureStorage.kSupabaseSession],
        '{"access_token":"keep-me"}',
      );
    });
  });

  group('buildSupabaseAuthOptions', () {
    test(
        'wires SecureSupabaseLocalStorage and SecureGotrueAsyncStorage onto the same SecureStorage',
        () async {
      const legacyKey = 'sb-demo-auth-token';
      const legacyJson = '{"access_token":"legacy-tok"}';
      SharedPreferences.setMockInitialValues(<String, Object>{
        legacyKey: legacyJson,
      });

      final secure = _InMemorySecureStorage();
      final options = buildSupabaseAuthOptions(
        'https://demo.supabase.co',
        secureStorage: secure,
      );

      expect(options, isA<FlutterAuthClientOptions>());
      expect(options.localStorage, isA<SecureSupabaseLocalStorage>());
      expect(options.pkceAsyncStorage, isA<SecureGotrueAsyncStorage>());

      await options.localStorage!.initialize();
      expect(secure.data[SecureStorage.kSupabaseSession], legacyJson);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(legacyKey), isFalse);

      const persistedJson = '{"access_token":"persisted-tok"}';
      await options.localStorage!.persistSession(persistedJson);
      await options.pkceAsyncStorage!.setItem(
        key: 'code_verifier',
        value: 'verifier-456',
      );

      expect(secure.data[SecureStorage.kSupabaseSession], persistedJson);
      expect(secure.data['auth.pkce.code_verifier'], 'verifier-456');
    });
  });
}
