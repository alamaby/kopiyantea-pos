import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/utils/result.dart';
import 'package:kopiyantea_pos/features/auth/auth_repository.dart';

/// Deterministic parse tests for `parseCreateOrganizationRpc` from
/// `AuthRepository`. Pins the client-side contract against the
/// `create_organization_with_owner` RPC response shape.
void main() {
  test('full success payload yields Ok with org and main branch fields', () {
    final r = parseCreateOrganizationRpc(
      {
        'ok': true,
        'organization_id': '11111111-2222-3333-4444-555555555555',
        'organization_name': 'Warung Kedua',
        'main_branch_id': 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
        'main_branch_name': 'Cabang Utama',
        'role': 'owner',
      },
      fallbackName: 'Fallback',
    );
    expect(r, isA<Ok<CreatedOrganizationResult, String>>());
    final v = (r as Ok<CreatedOrganizationResult, String>).value;
    expect(v.organizationId, '11111111-2222-3333-4444-555555555555');
    expect(v.organizationName, 'Warung Kedua');
    expect(v.mainBranchId, 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
    expect(v.mainBranchName, 'Cabang Utama');
  });

  test('backward-compatible success payload without main_branch_id yields nulls',
      () {
    final r = parseCreateOrganizationRpc(
      {
        'ok': true,
        'organization_id': '11111111-2222-3333-4444-555555555555',
        'organization_name': 'Warung Legacy',
        'role': 'owner',
      },
      fallbackName: 'Fallback',
    );
    expect(r, isA<Ok<CreatedOrganizationResult, String>>());
    final v = (r as Ok<CreatedOrganizationResult, String>).value;
    expect(v.organizationId, '11111111-2222-3333-4444-555555555555');
    expect(v.organizationName, 'Warung Legacy');
    expect(v.mainBranchId, isNull);
    expect(v.mainBranchName, isNull);
  });

  test('missing organization_name falls back to fallbackName', () {
    final r = parseCreateOrganizationRpc(
      {
        'ok': true,
        'organization_id': 'org-2',
      },
      fallbackName: 'Nama Input',
    );
    expect(r, isA<Ok<CreatedOrganizationResult, String>>());
    final v = (r as Ok<CreatedOrganizationResult, String>).value;
    expect(v.organizationName, 'Nama Input');
  });

  test('failure payload yields Err with server error code', () {
    final r = parseCreateOrganizationRpc(
      {'ok': false, 'error': 'unauthenticated'},
      fallbackName: 'X',
    );
    expect(r, isA<Err<CreatedOrganizationResult, String>>());
    expect(
      (r as Err<CreatedOrganizationResult, String>).error,
      'unauthenticated',
    );
  });

  test('empty map and non-Map payloads yield Err(unknown)', () {
    final empty = parseCreateOrganizationRpc(
      <String, dynamic>{},
      fallbackName: 'X',
    );
    expect(empty, isA<Err<CreatedOrganizationResult, String>>());
    expect((empty as Err<CreatedOrganizationResult, String>).error, 'unknown');

    final nullRaw = parseCreateOrganizationRpc(null, fallbackName: 'X');
    expect(nullRaw, isA<Err<CreatedOrganizationResult, String>>());
    expect(
      (nullRaw as Err<CreatedOrganizationResult, String>).error,
      'unknown',
    );

    final stringRaw = parseCreateOrganizationRpc('bad', fallbackName: 'X');
    expect(stringRaw, isA<Err<CreatedOrganizationResult, String>>());
    expect(
      (stringRaw as Err<CreatedOrganizationResult, String>).error,
      'unknown',
    );
  });
}
