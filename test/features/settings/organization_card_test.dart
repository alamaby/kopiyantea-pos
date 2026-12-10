import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:kopiyantea_pos/core/database/app_database.dart';
import 'package:kopiyantea_pos/core/database/database_provider.dart';
import 'package:kopiyantea_pos/core/domain/enums.dart';
import 'package:kopiyantea_pos/core/theme/app_theme.dart';
import 'package:kopiyantea_pos/features/auth/auth_provider.dart';
import 'package:kopiyantea_pos/features/settings/organization_card.dart';
import 'package:kopiyantea_pos/l10n/generated/app_localizations.dart';
import 'package:kopiyantea_pos/l10n/generated/app_localizations_id.dart';

class _FakeAuth extends Auth {
  _FakeAuth(this._initialState);

  final AuthState _initialState;

  @override
  AuthState build() => _initialState;
}

void main() {
  final now = DateTime.utc(2026, 12, 10, 10);
  final l10n = AppL10nId();

  Future<AppDatabase> createSeededDb() async {
    final db = AppDatabase.memory();
    await db.into(db.appUsers).insert(
          AppUsersCompanion.insert(
            id: 'user-1',
            fullName: 'Owner Satu',
            globalRole: GlobalRole.owner,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.organizations).insert(
          OrganizationsCompanion.insert(
            id: 'org-1',
            name: 'Kedai Satu',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.organizations).insert(
          OrganizationsCompanion.insert(
            id: 'org-2',
            name: 'Kedai Dua',
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.organizationMembers).insert(
          OrganizationMembersCompanion.insert(
            organizationId: 'org-1',
            userId: 'user-1',
            role: OrganizationMemberRole.owner,
            createdAt: now,
            updatedAt: now,
          ),
        );
    await db.into(db.organizationMembers).insert(
          OrganizationMembersCompanion.insert(
            organizationId: 'org-2',
            userId: 'user-1',
            role: OrganizationMemberRole.owner,
            createdAt: now,
            updatedAt: now,
          ),
        );
    return db;
  }

  test(
      'organization_card.dart does not instantiate inline FutureProvider in build()',
      () {
    final source = File('lib/features/settings/organization_card.dart')
        .readAsStringSync();
    // Only top-level FutureProvider.autoDispose.family declarations are allowed;
    // inline `FutureProvider<...>(...)` inside widget build() leaks providers.
    expect(RegExp(r'FutureProvider\s*<').hasMatch(source), isFalse);
  });

  testWidgets(
      'OrganizationSwitcherBottomSheet shows actionCancel in switch dialog '
      'and navigates to /more/settings/create-org', (tester) async {
    // Create, seed, and close the in-memory Drift DB inside the testWidgets
    // zone so Drift's internal Lock futures never cross Dart error-zone
    // boundaries.
    final db = await createSeededDb();
    try {
      final user = await (db.select(db.appUsers)
            ..where((u) => u.id.equals('user-1')))
          .getSingle();

      final navigatedPaths = <String>[];
      final router = GoRouter(
        initialLocation: '/more/settings',
        routes: [
          GoRoute(
            path: '/more/settings',
            builder: (context, __) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) => const OrganizationSwitcherBottomSheet(),
                    );
                  },
                  child: const Text('Open Switcher'),
                ),
              ),
            ),
          ),
          GoRoute(
            path: '/more/settings/create-org',
            builder: (_, state) {
              navigatedPaths.add(state.matchedLocation);
              return const Scaffold(
                body: Center(child: Text('Create Org Destination')),
              );
            },
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authProvider.overrideWith(
              () => _FakeAuth(
                AuthState.authenticated(
                  user: user,
                  branchId: 'branch-1',
                  organizationId: 'org-1',
                ),
              ),
            ),
          ],
          child: MaterialApp.router(
            theme: AppTheme.light(),
            locale: const Locale('id'),
            localizationsDelegates: AppL10n.localizationsDelegates,
            supportedLocales: AppL10n.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open the bottom sheet and let Drift's in-memory query resolve.
      await tester.tap(find.text('Open Switcher'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      expect(find.text('Kedai Satu'), findsOneWidget);
      expect(find.text('Kedai Dua'), findsOneWidget);

      // Tap the second org → confirmation dialog must use l10n.actionCancel,
      // NOT l10n.onboardingJoinSubmit ("Gabung").
      await tester.tap(find.text('Kedai Dua'));
      await tester.pumpAndSettle();

      expect(find.text(l10n.actionCancel), findsOneWidget);
      expect(find.text(l10n.onboardingJoinSubmit), findsNothing);

      // Dismiss the confirmation dialog.
      await tester.tap(find.text(l10n.actionCancel));
      await tester.pumpAndSettle();

      // Tap "Buat Organisasi Baru" → navigates to /more/settings/create-org
      // without bouncing back to /pos.
      await tester.tap(find.text(l10n.settingsCreateNewOrganization));
      await tester.pumpAndSettle();

      expect(navigatedPaths, ['/more/settings/create-org']);
      expect(find.text('Create Org Destination'), findsOneWidget);
    } finally {
      await db.close();
    }
  });
}
