import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'core/widgets/adaptive_shell.dart';
import 'features/auth/auth_provider.dart';
import 'features/auth/bootstrap_provider.dart';
import 'features/auth/bootstrap_screen.dart';
import 'features/auth/login_screen.dart';
import 'features/bank_accounts/bank_accounts_screen.dart';
import 'features/catalog/catalog_screen.dart';
import 'features/catalog/categories_screen.dart';
import 'features/catalog/product_detail_screen.dart';
import 'features/catalog/product_form_screen.dart';
import 'features/customers/customer_form_screen.dart';
import 'features/customers/customer_list_screen.dart';
import 'features/inventory/inventory_detail_screen.dart';
import 'features/inventory/inventory_item_form_screen.dart';
import 'features/inventory/inventory_list_screen.dart';
import 'features/inventory/stock_movement_screen.dart';
import 'features/modifiers/option_group_form_screen.dart';
import 'features/modifiers/option_groups_screen.dart';
import 'features/modifiers/product_options_screen.dart';
import 'features/more/more_screen.dart';
import 'features/onboarding/create_org_screen.dart';
import 'features/onboarding/join_org_screen.dart';
import 'features/onboarding/onboarding_screen.dart';
import 'features/pos/pos_screen.dart';
import 'features/reports/reports_screen.dart';
import 'features/settings/about_app_screen.dart';
import 'features/settings/menu_image_settings_screen.dart';
import 'features/settings/outbox_queue_screen.dart';
import 'features/settings/printer_settings_screen.dart';
import 'features/settings/qris_settings_screen.dart';
import 'features/settings/receipt_settings_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/settings/tax_settings_screen.dart';
import 'features/settings/telemetry_screen.dart';
import 'features/onboarding/create_invite_code_screen.dart';
import 'features/shift/shift_closing_screen.dart';
import 'features/transactions/transaction_detail_screen.dart';
import 'features/transactions/transaction_list_screen.dart';
import 'features/users/user_form_screen.dart';
import 'features/users/user_list_screen.dart';
import 'l10n/generated/app_localizations.dart';

/// Typed shell routing via [StatefulShellRoute.indexedStack].
///
/// Each branch keeps its own navigator stack and scroll position — important
/// for POS, where switching tabs must NOT lose cart state or scroll offset.
///
/// Routes outside the shell (e.g. `/more/customers`) push as full-screen
/// detail pages without the bottom nav / rail.
final routerProvider = Provider<GoRouter>((ref) {
  // Re-evaluate redirect when auth OR bootstrap state flips.
  final refresh = _AuthRefreshNotifier(ref);
  ref.onDispose(refresh.dispose);

  return GoRouter(
    initialLocation: '/pos',
    refreshListenable: refresh,
    redirect: (context, state) {
      final auth = ref.read(authProvider);
      final bootstrap = ref.read(bootstrapProvider);
      final isAuthed = auth is Authenticated;
      final isLoading = auth is AuthLoading;
      final needsOnboarding = auth is NeedsOnboarding;
      final isLogin = state.matchedLocation == '/login';
      final isOnboarding = state.matchedLocation.startsWith('/onboarding');
      final isBootstrap = state.matchedLocation == '/bootstrap';
      final bootstrapInFlight = bootstrap is BootstrapPending ||
          bootstrap is BootstrapRunning ||
          bootstrap is BootstrapFailed;

      // During initial session restore, don't redirect — keeps screen stable.
      if (isLoading) return null;

      // FEAT-002 Stage 5 — user signed in but needs onboarding setup.
      // Redirect to /onboarding unless already there.
      if (needsOnboarding) {
        return isOnboarding ? null : '/onboarding';
      }

      // Unauthenticated — only the login screen is reachable.
      if (!isAuthed) return isLogin ? null : '/login';

      // Authenticated. If a post-login data pull is still in progress
      // (pending / running / failed), lock the user on /bootstrap.
      if (bootstrapInFlight) {
        return isBootstrap ? null : '/bootstrap';
      }

      // Bootstrap is complete — bounce off /login or /bootstrap or /onboarding.
      if (isLogin || isBootstrap || isOnboarding) return '/pos';
      return null;
    },
    routes: [
      GoRoute(
        path: '/login',
        name: 'login',
        builder: (_, __) => const LoginScreen(),
      ),
      // FEAT-002 Stage 5 — onboarding routes (outside shell, like login).
      GoRoute(
        path: '/onboarding',
        name: 'onboarding',
        builder: (_, __) => const OnboardingScreen(),
        routes: [
          GoRoute(
            path: 'create',
            name: 'createOrg',
            builder: (_, __) => const CreateOrgScreen(),
          ),
          GoRoute(
            path: 'join',
            name: 'joinOrg',
            builder: (_, __) => const JoinOrgScreen(),
          ),
        ],
      ),
      GoRoute(
        path: '/bootstrap',
        name: 'bootstrap',
        builder: (_, __) => const BootstrapScreen(),
      ),
      // Legacy `/` redirect — bookmarks survive.
      GoRoute(path: '/', redirect: (_, __) => '/pos'),

      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) =>
            AdaptiveShell(navigationShell: navigationShell),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/pos',
                name: 'pos',
                builder: (_, __) => const PosScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/products',
                name: 'products',
                builder: (_, __) => const CatalogScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/reports',
                name: 'reports',
                builder: (_, __) => const ReportsScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/transactions',
                name: 'transactions',
                builder: (_, __) => const TransactionListScreen(),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/more',
                name: 'more',
                builder: (_, __) => const MoreScreen(),
              ),
            ],
          ),
        ],
      ),

      // Full-screen detail pages (no shell)
      GoRoute(
        path: '/products/new',
        name: 'productNew',
        builder: (_, __) => const ProductFormScreen(),
      ),
      GoRoute(
        path: '/products/:id/master',
        name: 'productMasterEdit',
        builder: (_, state) => ProductFormScreen(
          productId: state.pathParameters['id'],
        ),
      ),
      GoRoute(
        path: '/products/:id',
        name: 'productDetail',
        builder: (_, state) => ProductDetailScreen(
          productId: state.pathParameters['id']!,
        ),
      ),
      GoRoute(
        path: '/transactions/:id',
        name: 'transactionDetail',
        builder: (_, state) => TransactionDetailScreen(
          transactionId: state.pathParameters['id']!,
        ),
      ),
      // FEAT-005 — more-specific routes MUST come before `/inventory/:id` so
      // GoRouter doesn't match "new"/"edit"/"movement" as an id.
      GoRoute(
        path: '/inventory/new',
        name: 'inventoryItemNew',
        builder: (_, __) => const InventoryItemFormScreen(),
      ),
      GoRoute(
        path: '/inventory/:id/edit',
        name: 'inventoryItemEdit',
        builder: (_, state) => InventoryItemFormScreen(
          itemId: state.pathParameters['id'],
        ),
      ),
      GoRoute(
        path: '/inventory/:id/movement',
        name: 'inventoryItemMovement',
        builder: (_, state) => StockMovementScreen(
          itemId: state.pathParameters['id']!,
        ),
      ),
      GoRoute(
        path: '/inventory/:id',
        name: 'inventoryDetail',
        builder: (_, state) => InventoryDetailScreen(
          itemId: state.pathParameters['id']!,
        ),
      ),
      GoRoute(
        path: '/more/inventory',
        name: 'inventory',
        builder: (_, __) => const InventoryListScreen(),
      ),
      GoRoute(
        path: '/more/customers',
        name: 'customers',
        builder: (_, __) => const CustomerListScreen(),
      ),
      GoRoute(
        path: '/more/customers/new',
        name: 'customerNew',
        builder: (_, __) => const CustomerFormScreen(),
      ),
      GoRoute(
        path: '/more/customers/:id',
        name: 'customerEdit',
        builder: (_, state) =>
            CustomerFormScreen(customerId: state.pathParameters['id']),
      ),
      GoRoute(
        path: '/more/reports',
        redirect: (_, __) => '/reports',
      ),
      // ENH-001 — daily cash reconciliation.
      GoRoute(
        path: '/more/reports/closing',
        name: 'shiftClosing',
        builder: (_, __) => const ShiftClosingScreen(),
      ),
      GoRoute(
        path: '/more/settings',
        name: 'settings',
        builder: (_, __) => const SettingsScreen(),
      ),
      GoRoute(
        path: '/more/settings/about',
        name: 'aboutApp',
        builder: (_, __) => const AboutAppScreen(),
      ),
      GoRoute(
        path: '/more/settings/printer',
        name: 'printerSettings',
        builder: (_, __) => const PrinterSettingsScreen(),
      ),
      // FEAT-003 — outbox queue inspector.
      GoRoute(
        path: '/more/settings/sync',
        name: 'outboxQueue',
        builder: (_, __) => const OutboxQueueScreen(),
      ),
      // FEAT-004 — per-branch tax settings (owner-gated in Settings UI).
      GoRoute(
        path: '/more/settings/tax',
        name: 'taxSettings',
        builder: (_, __) => const TaxSettingsScreen(),
      ),
      // FEAT-013 — per-branch static QRIS upload (owner-gated).
      GoRoute(
        path: '/more/settings/qris',
        name: 'qrisSettings',
        builder: (_, __) => const QrisSettingsScreen(),
      ),
      // FEAT-014 — receipt template (header/footer/logo) per branch.
      GoRoute(
        path: '/more/settings/receipt',
        name: 'receiptSettings',
        builder: (_, __) => const ReceiptSettingsScreen(),
      ),
      GoRoute(
        path: '/more/settings/menu-image',
        name: 'menuImageSettings',
        builder: (_, __) => const MenuImageSettingsScreen(),
      ),
      // FEAT-015 — global bank accounts for transfer payment.
      GoRoute(
        path: '/more/settings/bank-accounts',
        name: 'bankAccounts',
        builder: (_, __) => const BankAccountsScreen(),
      ),
      // Tier 1 — kategori produk (registry).
      GoRoute(
        path: '/more/settings/categories',
        name: 'categories',
        builder: (_, __) => const CategoriesScreen(),
      ),
      // ENH-009 — telemetry dashboard.
      GoRoute(
        path: '/more/settings/telemetry',
        name: 'telemetry',
        builder: (_, __) => const TelemetryScreen(),
      ),
      // FEAT-002 Phase 7 — invite code generation (owner-only).
      GoRoute(
        path: '/more/settings/create-invite-code',
        name: 'create-invite-code',
        builder: (_, __) => const CreateInviteCodeScreen(),
      ),
      // FEAT-002 — allow already-authenticated users to create a 2nd+
      // organization without hitting the `/onboarding/*` redirect bounce.
      GoRoute(
        path: '/more/settings/create-org',
        name: 'createOrgFromSettings',
        builder: (_, __) => const CreateOrgScreen(),
      ),
      // FEAT-006 — user management.
      GoRoute(
        path: '/more/settings/users',
        name: 'users',
        builder: (_, __) => const UserListScreen(),
      ),
      GoRoute(
        path: '/more/settings/users/new',
        name: 'userNew',
        builder: (_, __) => const UserFormScreen(),
      ),
      GoRoute(
        path: '/more/settings/users/:id',
        name: 'userEdit',
        builder: (_, state) => UserFormScreen(
          userId: state.pathParameters['id'],
        ),
      ),
      // FEAT-001 — modifier system management.
      GoRoute(
        path: '/more/settings/modifiers',
        name: 'optionGroups',
        builder: (_, __) => const OptionGroupsScreen(),
      ),
      GoRoute(
        path: '/more/settings/modifiers/new',
        name: 'optionGroupNew',
        builder: (_, __) => const OptionGroupFormScreen(),
      ),
      GoRoute(
        path: '/more/settings/modifiers/:id',
        name: 'optionGroupEdit',
        builder: (_, state) => OptionGroupFormScreen(
          groupId: state.pathParameters['id'],
        ),
      ),
      // FEAT-001 — link option groups to a product.
      GoRoute(
        path: '/products/:id/options',
        name: 'productOptions',
        builder: (_, state) => ProductOptionsScreen(
          productId: state.pathParameters['id']!,
        ),
      ),
    ],
    errorBuilder: (context, state) => Scaffold(
      body: Center(
        child: Text(AppL10n.of(context).routeNotFound('${state.uri}')),
      ),
    ),
  );
});

/// Bridges Riverpod's `authProvider` + `bootstrapProvider` to GoRouter's
/// `refreshListenable`. Any change to either re-runs the redirect callback
/// so the user transitions smoothly from /login → /bootstrap → /pos.
class _AuthRefreshNotifier extends ChangeNotifier {
  _AuthRefreshNotifier(Ref ref) {
    _authSub = ref.listen<AuthState>(
      authProvider,
      (_, __) => notifyListeners(),
    );
    _bootstrapSub = ref.listen<BootstrapState>(
      bootstrapProvider,
      (_, __) => notifyListeners(),
    );
  }

  late final ProviderSubscription<AuthState> _authSub;
  late final ProviderSubscription<BootstrapState> _bootstrapSub;

  @override
  void dispose() {
    _authSub.close();
    _bootstrapSub.close();
    super.dispose();
  }
}
