-- Allow signed compensating void transactions & items (Plan 003 / ADR-0001 / ADR-0007).
--
-- Business reason:
-- Transactions are append-only — voiding a sale inserts a new compensating row
-- with status = 'voided' and negated amounts/quantities so summing (completed +
-- voided) nets to zero across reports, shifts, and inventory reconciliation.
-- The original inline CHECK constraints in 20260518150005_transactions.sql
-- enforced unconditional non-negative amounts (subtotal/discount_amount/
-- tax_amount/total >= 0, quantity > 0, item subtotal >= 0), causing 100% of
-- void sync pushes to fail with Postgres 23514 and stranding refunds + reverse
-- inventory movements on the originating device.
--
-- This forward-only, idempotent migration replaces those unconditional checks
-- with status/sign-aware CHECK constraints that keep completed sales strictly
-- non-negative (and unit price_snapshot >= 0) while allowing negated values
-- for compensating void rows.

DO $$
DECLARE
  r RECORD;
BEGIN
  -- 1. Drop legacy inline non-negative CHECK constraints on public.transactions
  --    (subtotal, discount_amount, tax_amount, total) without touching
  --    tax_percentage_snapshot, payment_method, or status checks.
  FOR r IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.transactions'::regclass
      AND contype = 'c'
      AND conname <> 'transactions_amounts_sign_check'
      AND pg_get_constraintdef(oid) ~*
        '^CHECK \(\(?\s*(subtotal|discount_amount|tax_amount|total)\s*>=\s*\(?0\)?(::numeric)?\s*\)?\)$'
  LOOP
    EXECUTE format(
      'ALTER TABLE public.transactions DROP CONSTRAINT %I',
      r.conname
    );
  END LOOP;

  -- 2. Drop legacy inline positive/non-negative CHECK constraints on
  --    public.transaction_items (quantity > 0, subtotal >= 0) while keeping
  --    price_snapshot >= 0 intact (unit prices stay positive on refund rows).
  FOR r IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'public.transaction_items'::regclass
      AND contype = 'c'
      AND conname NOT IN (
        'transaction_items_quantity_nonzero_check',
        'transaction_items_subtotal_sign_check'
      )
      AND (
        pg_get_constraintdef(oid) ~*
          '^CHECK \(\(?\s*quantity\s*>\s*\(?0\)?(::numeric)?\s*\)?\)$'
        OR pg_get_constraintdef(oid) ~*
          '^CHECK \(\(?\s*subtotal\s*>=\s*\(?0\)?(::numeric)?\s*\)?\)$'
      )
  LOOP
    EXECUTE format(
      'ALTER TABLE public.transaction_items DROP CONSTRAINT %I',
      r.conname
    );
  END LOOP;

  -- 3. Enforce status-aware financial signs on public.transactions:
  --    completed sales must remain non-negative; compensating void rows must
  --    carry non-positive (negated or zero) financial figures.
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.transactions'::regclass
      AND conname = 'transactions_amounts_sign_check'
  ) THEN
    ALTER TABLE public.transactions
      ADD CONSTRAINT transactions_amounts_sign_check
      CHECK (
        (status = 'completed' AND subtotal >= 0 AND discount_amount >= 0 AND tax_amount >= 0 AND total >= 0)
        OR
        (status = 'voided' AND subtotal <= 0 AND discount_amount <= 0 AND tax_amount <= 0 AND total <= 0)
      );
  END IF;

  -- 4. Enforce non-zero quantities and sign-consistent line subtotals on
  --    public.transaction_items: positive qty for sales (subtotal >= 0),
  --    negative qty for compensating void lines (subtotal <= 0).
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.transaction_items'::regclass
      AND conname = 'transaction_items_quantity_nonzero_check'
  ) THEN
    ALTER TABLE public.transaction_items
      ADD CONSTRAINT transaction_items_quantity_nonzero_check
      CHECK (quantity <> 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.transaction_items'::regclass
      AND conname = 'transaction_items_subtotal_sign_check'
  ) THEN
    ALTER TABLE public.transaction_items
      ADD CONSTRAINT transaction_items_subtotal_sign_check
      CHECK (
        (quantity > 0 AND subtotal >= 0)
        OR
        (quantity < 0 AND subtotal <= 0)
      );
  END IF;
END
$$;
