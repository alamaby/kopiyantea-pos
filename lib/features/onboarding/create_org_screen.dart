import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/database/app_database.dart';
import '../../core/database/daos/dao_providers.dart';
import '../../core/domain/enums.dart';
import '../../core/theme/spacing.dart';
import '../../core/utils/result.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_text_field.dart';
import '../../l10n/generated/app_localizations.dart';
import '../auth/auth_provider.dart';
import '../auth/auth_repository.dart';
import '../auth/bootstrap_provider.dart';
import '../settings/settings_provider.dart';

/// FEAT-002 Stage 5 - Create organization form screen.
class CreateOrgScreen extends ConsumerStatefulWidget {
  const CreateOrgScreen({super.key});

  @override
  ConsumerState<CreateOrgScreen> createState() => _CreateOrgScreenState();
}

class _CreateOrgScreenState extends ConsumerState<CreateOrgScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _phoneController = TextEditingController();
  final _addressController = TextEditingController();

  BusinessType _selectedBusinessType = BusinessType.fnb;
  bool _isLoading = false;

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _addressController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() => _isLoading = true);

    try {
      final auth = ref.read(authProvider);
      final isAlreadyAuthenticated = auth is Authenticated;
      final currentUser = switch (auth) {
        NeedsOnboarding(:final user) => user,
        Authenticated(:final user) => user,
        _ => null,
      };

      if (currentUser == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(AppL10n.of(context).createOrgFailed)),
          );
        }
        return;
      }

      final name = _nameController.text.trim();
      final phone = _phoneController.text.trim();
      final address = _addressController.text.trim();

      // 1. Create the organization atomically on the server (ADR-0014).
      //    Clients have no INSERT policy on org tables, so this RPC is the
      //    only valid path for the 2nd+ organization.
      final repo = ref.read(authRepositoryProvider);
      final result = await repo.createOrganization(
        name: name,
        businessType: _selectedBusinessType.name,
        phone: phone.isEmpty ? null : phone,
        address: address.isEmpty ? null : address,
      );

      final created = switch (result) {
        Ok(value: final v) => v,
        Err() => null,
      };

      if (created == null) {
        if (mounted) {
          final l10n = AppL10n.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.createOrgFailed)),
          );
        }
        return;
      }

      // 2. Persist the server-created org + owner membership locally.
      final now = DateTime.now();
      final org = OrganizationRow(
        id: created.organizationId,
        name: created.organizationName,
        businessType: _selectedBusinessType,
        phone: phone.isEmpty ? null : phone,
        address: address.isEmpty ? null : address,
        ownerUserId: currentUser.id,
        defaultTimezone: 'Asia/Jakarta',
        status: OrganizationStatus.active,
        trialEndsAt: now.add(const Duration(days: 30)),
        createdAt: now,
        updatedAt: now,
      );

      final member = OrganizationMemberRow(
        organizationId: created.organizationId,
        userId: currentUser.id,
        role: OrganizationMemberRole.owner,
        status: OrganizationMemberStatus.active,
        createdAt: now,
        updatedAt: now,
      );

      final orgDao = ref.read(organizationDaoProvider);
      final branchDao = ref.read(branchDaoProvider);
      final settingsNotifier = ref.read(settingsNotifierProvider.notifier);
      final mainBranchId = created.mainBranchId;

      if (isAlreadyAuthenticated) {
        // Business rule: switching from an existing organization to a newly
        // created 2nd organization MUST purge the previous tenant's local
        // Drift tables (`switchOrganization` runs `clearOrganizationData()`
        // atomically) before landing on `/bootstrap`, so zero rows from Org A
        // bleed into Org B.
        await ref
            .read(authProvider.notifier)
            .switchOrganization(created.organizationId);

        // Cache the newly created org + owner membership + RPC-provisioned
        // main branch into the now-clean local DB ahead of `/bootstrap`.
        await orgDao.upsertOrganization(org);
        await orgDao.upsertOrganizationMember(member);
        if (mainBranchId != null) {
          await branchDao.upsertBranch(
            BranchesCompanion.insert(
              id: mainBranchId,
              name: created.mainBranchName ?? 'Cabang Utama',
              address: Value(address.isEmpty ? null : address),
              phone: Value(phone.isEmpty ? null : phone),
              organizationId: Value(created.organizationId),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await branchDao.upsertUserBranchAccess(
            UserBranchAccessesCompanion.insert(
              userId: currentUser.id,
              branchId: mainBranchId,
            ),
          );
          await settingsNotifier.setSelectedBranch(mainBranchId);
        }
        if (mounted) {
          ref.invalidate(currentOrganizationProvider);
        }
      } else {
        await orgDao.upsertOrganization(org);
        await orgDao.upsertOrganizationMember(member);

        // Persist the RPC-provisioned main branch + owner access locally right
        // away so Bootstrap and POS find an active branch even before the first
        // pull finishes, and pre-select it in device settings.
        if (mainBranchId != null) {
          await branchDao.upsertBranch(
            BranchesCompanion.insert(
              id: mainBranchId,
              name: created.mainBranchName ?? 'Cabang Utama',
              address: Value(address.isEmpty ? null : address),
              phone: Value(phone.isEmpty ? null : phone),
              organizationId: Value(created.organizationId),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await branchDao.upsertUserBranchAccess(
            UserBranchAccessesCompanion.insert(
              userId: currentUser.id,
              branchId: mainBranchId,
            ),
          );
          await settingsNotifier.setSelectedBranch(mainBranchId);
        }

        // 3. Mark bootstrap pending BEFORE transitioning auth to Authenticated.
        //    Business rule: GoRouter listens to authProvider and redirects
        //    immediately on state change; marking bootstrap pending first
        //    guarantees the redirect lands on /bootstrap instead of flashing /pos
        //    with an un-synced org database.
        ref.read(bootstrapProvider.notifier).markPending();

        // 4. Transition auth state to authenticated with the new orgId
        //    (data will be synced when bootstrap runs + periodic bg sync)
        await ref.read(authProvider.notifier).completeOnboarding(
              organizationId: org.id,
              organizationName: org.name,
            );
      }

      if (mounted) {
        final l10n = AppL10n.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.createOrgSuccess)),
        );

        // Navigate to bootstrap to pull org data
        context.go('/bootstrap');
      }
    } catch (e) {
      if (mounted) {
        final l10n = AppL10n.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${l10n.createOrgFailed}: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppL10n.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.createOrgTitle),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            if (context.canPop()) {
              context.pop();
            } else {
              context.go('/onboarding');
            }
          },
        ),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            AppTextField(
              label: l10n.createOrgName,
              controller: _nameController,
              hint: l10n.createOrgNameHint,
              autofocus: true,
              textInputAction: TextInputAction.next,
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return l10n.createOrgNameRequired;
                }
                return null;
              },
            ),
            const SizedBox(height: AppSpacing.lg),
            _BusinessTypeDropdown(
              value: _selectedBusinessType,
              onChanged: (type) {
                if (type != null) {
                  setState(() => _selectedBusinessType = type);
                }
              },
              l10n: l10n,
            ),
            const SizedBox(height: AppSpacing.lg),
            AppTextField(
              label: l10n.createOrgPhone,
              controller: _phoneController,
              hint: l10n.createOrgPhoneHint,
              keyboardType: TextInputType.phone,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: AppSpacing.lg),
            AppTextField(
              label: l10n.createOrgAddress,
              controller: _addressController,
              hint: l10n.createOrgAddressHint,
              maxLines: 3,
              textInputAction: TextInputAction.done,
            ),
            const SizedBox(height: AppSpacing.xl),
            AppButton(
              label: l10n.createOrgSubmit,
              onPressed: _isLoading ? null : _submit,
              isLoading: _isLoading,
              fullWidth: true,
            ),
          ],
        ),
      ),
    );
  }
}

/// Business type dropdown widget.
class _BusinessTypeDropdown extends StatelessWidget {
  const _BusinessTypeDropdown({
    required this.value,
    required this.onChanged,
    required this.l10n,
  });

  final BusinessType value;
  final ValueChanged<BusinessType?> onChanged;
  final AppL10n l10n;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          child: Text(
            l10n.createOrgBusinessType,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
        ),
        DropdownButtonFormField<BusinessType>(
          initialValue: value,
          decoration: const InputDecoration(),
          items: [
            DropdownMenuItem(
              value: BusinessType.fnb,
              child: Text(l10n.createOrgBusinessTypeFnb),
            ),
            DropdownMenuItem(
              value: BusinessType.retail,
              child: Text(l10n.createOrgBusinessTypeRetail),
            ),
            DropdownMenuItem(
              value: BusinessType.service,
              child: Text(l10n.createOrgBusinessTypeService),
            ),
            DropdownMenuItem(
              value: BusinessType.generic,
              child: Text(l10n.createOrgBusinessTypeGeneric),
            ),
          ],
          onChanged: onChanged,
        ),
      ],
    );
  }
}
