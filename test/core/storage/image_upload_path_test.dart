import 'package:flutter_test/flutter_test.dart';
import 'package:kopiyantea_pos/core/storage/image_upload_service.dart';

void main() {
  const validOrgId = '123e4567-e89b-12d3-a456-426614174000';
  const validFileId = '01950f4b-8a1c-7c2d-9f3e-123456789abc';

  group('buildTenantStoragePath', () {
    test('produces {orgId}/products/{uuid}.jpg and strips leading/trailing slashes', () {
      expect(
        buildTenantStoragePath(
          organizationId: validOrgId,
          pathPrefix: 'products/',
          fileId: validFileId,
        ),
        '$validOrgId/products/$validFileId.jpg',
      );
      expect(
        buildTenantStoragePath(
          organizationId: '  $validOrgId  ',
          pathPrefix: '///products///',
          fileId: validFileId,
        ),
        '$validOrgId/products/$validFileId.jpg',
      );
    });

    test('works for branches/ and global/ prefixes', () {
      expect(
        buildTenantStoragePath(
          organizationId: validOrgId,
          pathPrefix: 'branches/',
          fileId: validFileId,
        ),
        '$validOrgId/branches/$validFileId.jpg',
      );
      expect(
        buildTenantStoragePath(
          organizationId: validOrgId,
          pathPrefix: 'global/',
          fileId: validFileId,
        ),
        '$validOrgId/global/$validFileId.jpg',
      );
    });

    test('throws ArgumentError when organizationId is empty, non-UUID, or has traversal', () {
      for (final badOrg in ['', '   ', 'not-a-uuid', '../other-org', '$validOrgId/extra']) {
        expect(
          () => buildTenantStoragePath(
            organizationId: badOrg,
            pathPrefix: 'products/',
            fileId: validFileId,
          ),
          throwsArgumentError,
          reason: 'Expected ArgumentError for organizationId="$badOrg"',
        );
      }
    });

    test('throws ArgumentError when pathPrefix contains .., backslash, or is blank', () {
      for (final badPrefix in ['', '   ', '/', '///', '../evil', r'products\evil']) {
        expect(
          () => buildTenantStoragePath(
            organizationId: validOrgId,
            pathPrefix: badPrefix,
            fileId: validFileId,
          ),
          throwsArgumentError,
          reason: 'Expected ArgumentError for pathPrefix="$badPrefix"',
        );
      }
    });

    test('throws ArgumentError when fileId contains slash, .., or is blank', () {
      for (final badFileId in ['', '   ', 'sub/file', '../escape', r'sub\file']) {
        expect(
          () => buildTenantStoragePath(
            organizationId: validOrgId,
            pathPrefix: 'products/',
            fileId: badFileId,
          ),
          throwsArgumentError,
          reason: 'Expected ArgumentError for fileId="$badFileId"',
        );
      }
    });
  });
}
