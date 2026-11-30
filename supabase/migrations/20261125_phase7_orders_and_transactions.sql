-- ==============================================================================
-- NavPC Market — Phase 7A, Stage 7.1: Database Foundation & Security Migration
-- ==============================================================================
-- NOTICE:
-- This migration script establishes the relational database schema, integrity
-- constraints, sequence generation, deferred triggers, Row Level Security (RLS)
-- policies, and explicit table privilege boundaries for Stage 7.1.
--
-- DO NOT EXECUTE AGAINST SUPABASE UNTIL FORMALLY AUDITED AND APPROVED.
--
-- INCLUDED OBJECTS:
--   1. Sequence: public.seq_order_number (global monotonic sequence, gaps permitted)
--   2. Internal Helper: public.generate_order_number() (non-truncating NPM-YYYY-NNNN)
--   3. Table: public.checkout_batches (idempotency tracking with SHA-256 hex hash)
--   4. Table: public.orders (core partitioned orders, 7 states, 3-way fulfillment)
--   5. Table: public.order_items (immutable item snapshots, composite seller FK)
--   6. Table: public.order_status_history (immutable audit log of transitions)
--   7. Integrity Function & Deferred Constraint Triggers:
--      - public.verify_order_total_integrity()
--      - trg_orders_verify_total_integrity (DEFERRABLE INITIALLY DEFERRED)
--      - trg_order_items_verify_total_integrity (DEFERRABLE INITIALLY DEFERRED)
--
-- SECURITY ARCHITECTURE & PRIVILEGE BOUNDARIES:
--   - All tables enable Row Level Security (RLS).
--   - SELECT is granted to authenticated users (filtered by RLS policies ensuring
--     buyers view only their own orders and sellers view only their store orders)
--     and service_role (for administrative reporting and dashboard inspection).
--   - Direct INSERT, UPDATE, and DELETE table privileges are REVOKED from ALL roles
--     (PUBLIC, anon, authenticated, and service_role).
--   - All state mutations are forced through trusted postgres-owned SECURITY DEFINER
--     RPCs (introduced in Stage 7.2 - 7.4).
--   - Internal helpers and sequences have REVOKE ALL from PUBLIC, anon, authenticated,
--     and service_role. They are executable exclusively within database transactions
--     by postgres-owned SECURITY DEFINER RPCs.
--   - All functions declare SECURITY DEFINER with SET search_path = '' and fully
--     schema-qualified identifiers (pg_catalog, public, auth). Special expressions
--     (ARRAY, COALESCE, NULLIF, EXISTS) use standard SQL syntax.
-- ==============================================================================


-- =============================================================================
-- SECTION 1 — Order Number Sequence & Generator
-- =============================================================================
-- Global monotonic sequence. Sequences are monotonic but are not gapless; values
-- consumed by rolled-back transactions or crashes are not reclaimed.
-- It deliberately does NOT reset annually, avoiding concurrency bottlenecks and table locks.
-- Uniqueness is guaranteed by public.orders(order_number) UNIQUE constraint.

CREATE SEQUENCE public.seq_order_number
  START WITH 1
  INCREMENT BY 1
  NO CYCLE;

-- Revoke all sequence permissions from client and service roles.
-- Invoked exclusively within database transactions by postgres-owned SECURITY DEFINER functions.
REVOKE ALL ON SEQUENCE public.seq_order_number FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.seq_order_number FROM anon;
REVOKE ALL ON SEQUENCE public.seq_order_number FROM authenticated;
REVOKE ALL ON SEQUENCE public.seq_order_number FROM service_role;

CREATE OR REPLACE FUNCTION public.generate_order_number()
RETURNS pg_catalog.text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seq pg_catalog.int8;
  v_num pg_catalog.text;
BEGIN
  v_seq := pg_catalog.nextval('public.seq_order_number');
  
  -- Non-truncating padding logic:
  -- Sequence values below 10,000 are zero-padded to at least 4 digits (e.g. 1 -> 0001, 42 -> 0042, 9999 -> 9999).
  -- Values from 10,000 onward retain their full numeric representation without lpad truncation (e.g. 10000 -> 10000).
  IF v_seq < 10000 THEN
    v_num := pg_catalog.lpad(v_seq::pg_catalog.text, 4, '0');
  ELSE
    v_num := v_seq::pg_catalog.text;
  END IF;

  RETURN 'NPM-' || pg_catalog.to_char(pg_catalog.clock_timestamp(), 'YYYY') || '-' || v_num;
END;
$$;

-- Internal helper: execution revoked from all client and service roles.
-- Invoked exclusively within database transactions by postgres-owned SECURITY DEFINER RPCs.
REVOKE ALL ON FUNCTION public.generate_order_number() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.generate_order_number() FROM anon;
REVOKE ALL ON FUNCTION public.generate_order_number() FROM authenticated;
REVOKE ALL ON FUNCTION public.generate_order_number() FROM service_role;


-- =============================================================================
-- SECTION 2 — Table: public.checkout_batches
-- =============================================================================
-- Tracks atomic checkout operations and guarantees deterministic transaction
-- idempotency per student buyer.

CREATE TABLE public.checkout_batches (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  buyer_id            uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key     text NOT NULL CHECK (char_length(idempotency_key) BETWEEN 8 AND 128),
  request_hash        text NOT NULL CHECK (request_hash ~ '^[0-9a-f]{64}$'), -- Exactly 64 lowercase hexadecimal SHA-256 characters
  created_at          timestamptz NOT NULL DEFAULT now(),
  
  -- Idempotency constraint per buyer
  CONSTRAINT uq_checkout_batches_buyer_idempotency UNIQUE (buyer_id, idempotency_key),

  -- Composite candidate key: enables composite foreign key from orders(batch_id, buyer_id)
  -- mathematically guaranteeing that an order cannot reference a batch owned by another buyer
  CONSTRAINT uq_checkout_batches_id_buyer UNIQUE (id, buyer_id)
);

-- Note: The UNIQUE constraints automatically generate underlying b-tree indexes.
-- A redundant secondary index is deliberately omitted.

-- -----------------------------------------------------------------------------
-- Privileges & RLS: public.checkout_batches
-- -----------------------------------------------------------------------------
ALTER TABLE public.checkout_batches ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.checkout_batches FROM PUBLIC;
REVOKE ALL ON public.checkout_batches FROM anon;
REVOKE ALL ON public.checkout_batches FROM authenticated;
REVOKE ALL ON public.checkout_batches FROM service_role;

-- Authenticated buyers can view their own checkout batches; service_role can view for administrative inspection.
-- Direct table mutations (INSERT, UPDATE, DELETE) remain revoked for all roles.
GRANT SELECT ON public.checkout_batches TO authenticated;
GRANT SELECT ON public.checkout_batches TO service_role;

DROP POLICY IF EXISTS "Buyers can view own checkout batches" ON public.checkout_batches;
CREATE POLICY "Buyers can view own checkout batches"
  ON public.checkout_batches FOR SELECT TO authenticated
  USING (buyer_id = auth.uid() OR public.is_admin());


-- =============================================================================
-- SECTION 3 — Table: public.orders
-- =============================================================================
-- Core peer-to-peer campus order records partitioned per seller.

CREATE TABLE public.orders (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_number        text NOT NULL UNIQUE,          -- NPM-YYYY-NNNN format (non-truncating)
  batch_id            uuid NOT NULL,
  buyer_id            uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  seller_id           uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  
  -- Composite foreign key: GUARANTEES batch ownership matches the order's buyer_id
  CONSTRAINT fk_orders_batch_buyer FOREIGN KEY (batch_id, buyer_id) 
    REFERENCES public.checkout_batches(id, buyer_id) ON DELETE RESTRICT,

  -- Self-purchase prevention: student cannot purchase from their own store
  CONSTRAINT chk_orders_distinct_participants CHECK (buyer_id <> seller_id),

  -- Composite candidate key: enables composite foreign key from order_items
  -- mathematically guaranteeing that every item belongs to the order's seller
  CONSTRAINT uq_orders_id_seller UNIQUE (id, seller_id),

  -- Order status lifecycle (7 discrete states)
  status              text NOT NULL DEFAULT 'pending'
                        CHECK (status IN (
                          'pending','accepted','preparing',
                          'ready_for_pickup','completed',
                          'rejected','cancelled'
                        )),
  
  -- Explicit mutual handover tracking (decoupled from payment confirmation)
  buyer_confirmed     boolean NOT NULL DEFAULT false,
  seller_confirmed    boolean NOT NULL DEFAULT false,
  completion_type     text CHECK (completion_type IS NULL OR completion_type IN ('mutual_confirmed', 'auto_completed', 'admin_forced')),
  
  -- Authoritative status transition timestamp for auto-completion
  -- NOTE: Set exclusively server-side within public.update_order_status RPC when entering 'ready_for_pickup'.
  ready_for_pickup_at timestamptz,

  -- Payment arrangement (direct peer-to-peer on campus)
  payment_method      text NOT NULL DEFAULT 'cash_pickup'
                        CHECK (payment_method IN ('cash_pickup', 'gcash_on_pickup')),
  payment_status      text NOT NULL DEFAULT 'unpaid'
                        CHECK (payment_status IN ('unpaid','paid','void')),
  payment_recorded_at timestamptz,
  
  -- Financial total (server-calculated from database catalog rows)
  total_amount        numeric(10,2) NOT NULL CHECK (total_amount > 0),
  
  -- Pickup logistics & contact snapshots
  meetup_location     text NOT NULL CHECK (char_length(meetup_location) BETWEEN 3 AND 150),
  meetup_schedule     text NOT NULL DEFAULT 'Mutual Agreement' CHECK (char_length(meetup_schedule) BETWEEN 3 AND 100),
  buyer_notes         text NOT NULL DEFAULT '' CHECK (char_length(buyer_notes) <= 500),
  buyer_full_name     text NOT NULL CHECK (char_length(buyer_full_name) BETWEEN 2 AND 100),
  buyer_contact       text NOT NULL CHECK (char_length(buyer_contact) BETWEEN 7 AND 30),
  
  -- Concurrency & inventory restoration guards
  stock_restored      boolean NOT NULL DEFAULT false,
  
  -- Timestamps
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),

  -- Status / payment lifecycle consistency constraint:
  -- 1) 'pending' MUST be unpaid.
  -- 2) 'accepted', 'preparing', 'ready_for_pickup' can be unpaid or paid, but CANNOT be void.
  -- 3) 'completed' MUST be paid.
  -- 4) 'rejected' MUST be void.
  -- 5) 'cancelled' MUST be void (standard unpaid cancel) OR paid (admin dispute resolution).
  CONSTRAINT chk_orders_status_payment_consistency CHECK (
    (status = 'pending' AND payment_status = 'unpaid') OR
    (status IN ('accepted', 'preparing', 'ready_for_pickup') AND payment_status IN ('unpaid', 'paid')) OR
    (status = 'completed' AND payment_status = 'paid') OR
    (status = 'rejected' AND payment_status = 'void') OR
    (status = 'cancelled' AND payment_status IN ('void', 'paid'))
  ),

  -- Payment timestamp consistency constraint:
  -- 1) 'unpaid' and 'void' MUST have payment_recorded_at IS NULL.
  -- 2) 'paid' MUST have payment_recorded_at IS NOT NULL.
  -- (Cancelled paid orders retain payment_status = 'paid' and their legitimate payment_recorded_at).
  CONSTRAINT chk_orders_payment_timestamp_consistency CHECK (
    (payment_status IN ('unpaid', 'void') AND payment_recorded_at IS NULL) OR
    (payment_status = 'paid' AND payment_recorded_at IS NOT NULL)
  ),

  -- Completion consistency constraint:
  -- 1) 'completed' requires paid, explicit completion_type NOT NULL, AND:
  --    - 'mutual_confirmed' requires BOTH buyer_confirmed = true AND seller_confirmed = true.
  --    - 'auto_completed' requires that both parties did NOT both confirm (preserves unconfirmed flags).
  --    - 'admin_forced' preserves existing flags.
  -- 2) Non-completed orders MUST have completion_type IS NULL.
  CONSTRAINT chk_orders_completion_consistency CHECK (
    (
      status = 'completed'
      AND payment_status = 'paid'
      AND completion_type IS NOT NULL
      AND (
        (completion_type = 'mutual_confirmed'
          AND buyer_confirmed = true
          AND seller_confirmed = true)
        OR
        (completion_type = 'auto_completed'
          AND NOT (buyer_confirmed = true AND seller_confirmed = true))
        OR
        (completion_type = 'admin_forced')
      )
    )
    OR
    (
      status <> 'completed'
      AND completion_type IS NULL
    )
  )
);

-- Operational indexes for buyer/seller views and maintenance
CREATE INDEX idx_orders_batch_id           ON public.orders(batch_id);
CREATE INDEX idx_orders_buyer_id           ON public.orders(buyer_id, status);
CREATE INDEX idx_orders_seller_id          ON public.orders(seller_id, status);
CREATE INDEX idx_orders_ready_pickup_timer ON public.orders(status, payment_status, ready_for_pickup_at) 
  WHERE status = 'ready_for_pickup' AND payment_status = 'paid';
CREATE INDEX idx_orders_created_at         ON public.orders(created_at DESC);

-- Automatic updated_at trigger (reuses Phase 6 hardened function)
DROP TRIGGER IF EXISTS tr_orders_updated_at ON public.orders;
CREATE TRIGGER tr_orders_updated_at
  BEFORE UPDATE ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.handle_updated_at();

-- -----------------------------------------------------------------------------
-- Privileges & RLS: public.orders
-- -----------------------------------------------------------------------------
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.orders FROM PUBLIC;
REVOKE ALL ON public.orders FROM anon;
REVOKE ALL ON public.orders FROM authenticated;
REVOKE ALL ON public.orders FROM service_role;

-- Authenticated participants (buyer or seller) and admins can view orders; service_role can view for inspection.
-- Direct table mutations (INSERT, UPDATE, DELETE) remain revoked for all roles.
GRANT SELECT ON public.orders TO authenticated;
GRANT SELECT ON public.orders TO service_role;

DROP POLICY IF EXISTS "Participants and admins can view orders" ON public.orders;
CREATE POLICY "Participants and admins can view orders"
  ON public.orders FOR SELECT TO authenticated
  USING (buyer_id = auth.uid() OR seller_id = auth.uid() OR public.is_admin());


-- =============================================================================
-- SECTION 4 — Table: public.order_items
-- =============================================================================
-- Immutable historical item snapshots preserving exact pricing, condition, and
-- store names at purchase time.
--
-- NOTE ON PRODUCT OWNERSHIP VERIFICATION:
-- During Stage 7.2 checkout_cart RPC execution, the procedure must explicitly
-- verify that products.seller_id = orders.seller_id before inserting each
-- order_items row. This is validated at the application/RPC transaction layer
-- without mutating Phase 6 tables.

CREATE TABLE public.order_items (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id            uuid NOT NULL,
  seller_id           uuid NOT NULL,
  product_id          uuid REFERENCES public.products(id) ON DELETE SET NULL,
  
  -- Historical snapshot fields (survive product catalog deletion or edits)
  product_title       text NOT NULL,
  product_condition   text NOT NULL,
  seller_store_name   text NOT NULL,
  unit_price          numeric(10,2) NOT NULL CHECK (unit_price > 0),
  quantity            integer NOT NULL CHECK (quantity > 0 AND quantity <= 50),
  subtotal            numeric(10,2) NOT NULL CHECK (subtotal > 0),
  created_at          timestamptz NOT NULL DEFAULT now(),

  -- Mathematical subtotal integrity constraint
  CONSTRAINT chk_order_items_subtotal_math CHECK (subtotal = (unit_price * quantity)),

  -- Composite foreign key: GUARANTEES order_item seller matches parent order seller
  CONSTRAINT fk_order_items_order_seller FOREIGN KEY (order_id, seller_id) 
    REFERENCES public.orders(id, seller_id) ON DELETE RESTRICT
);

-- Operational indexes for order item lookups
CREATE INDEX idx_order_items_order_id   ON public.order_items(order_id);
CREATE INDEX idx_order_items_product_id ON public.order_items(product_id);
CREATE INDEX idx_order_items_seller_id  ON public.order_items(seller_id);

-- -----------------------------------------------------------------------------
-- Privileges & RLS: public.order_items
-- -----------------------------------------------------------------------------
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.order_items FROM PUBLIC;
REVOKE ALL ON public.order_items FROM anon;
REVOKE ALL ON public.order_items FROM authenticated;
REVOKE ALL ON public.order_items FROM service_role;

-- Authenticated participants of parent order can view order items; service_role can view for inspection.
-- Direct table mutations (INSERT, UPDATE, DELETE) remain revoked for all roles.
GRANT SELECT ON public.order_items TO authenticated;
GRANT SELECT ON public.order_items TO service_role;

DROP POLICY IF EXISTS "Participants can view order items" ON public.order_items;
CREATE POLICY "Participants can view order items"
  ON public.order_items FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.orders o
      WHERE o.id = order_id
        AND (o.buyer_id = auth.uid() OR o.seller_id = auth.uid() OR public.is_admin())
    )
  );


-- =============================================================================
-- SECTION 5 — Table: public.order_status_history
-- =============================================================================
-- Immutable audit trail tracking state transitions, actor IDs, and explanatory notes.

CREATE TABLE public.order_status_history (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id    uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  from_status text CHECK (from_status IS NULL OR from_status IN (
                'pending','accepted','preparing',
                'ready_for_pickup','completed',
                'rejected','cancelled'
              )), -- NULL permitted for initial order creation
  to_status   text NOT NULL CHECK (to_status IN (
                'pending','accepted','preparing',
                'ready_for_pickup','completed',
                'rejected','cancelled'
              )),
  changed_by  uuid REFERENCES public.profiles(id) ON DELETE SET NULL, -- NULL indicates system action
  note        text NOT NULL DEFAULT '' CHECK (char_length(note) <= 500),
  created_at  timestamptz NOT NULL DEFAULT now()
);

-- Operational indexes for order audit history lookups
CREATE INDEX idx_order_status_history_order_id ON public.order_status_history(order_id);
CREATE INDEX idx_order_status_history_created  ON public.order_status_history(created_at);

-- -----------------------------------------------------------------------------
-- Privileges & RLS: public.order_status_history
-- -----------------------------------------------------------------------------
ALTER TABLE public.order_status_history ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.order_status_history FROM PUBLIC;
REVOKE ALL ON public.order_status_history FROM anon;
REVOKE ALL ON public.order_status_history FROM authenticated;
REVOKE ALL ON public.order_status_history FROM service_role;

-- Authenticated participants of parent order can view status history; service_role can view for inspection.
-- Direct table mutations (INSERT, UPDATE, DELETE) remain revoked for all roles.
GRANT SELECT ON public.order_status_history TO authenticated;
GRANT SELECT ON public.order_status_history TO service_role;

DROP POLICY IF EXISTS "Participants can view status history" ON public.order_status_history;
CREATE POLICY "Participants can view status history"
  ON public.order_status_history FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.orders o
      WHERE o.id = order_id
        AND (o.buyer_id = auth.uid() OR o.seller_id = auth.uid() OR public.is_admin())
    )
  );


-- =============================================================================
-- SECTION 6 — Integrity Function & Deferred Constraint Triggers
-- =============================================================================
-- Guarantees that:
--   1) An order cannot commit without at least one valid item.
--   2) An order total equals the exact sum of its order item subtotals.
--
-- Constraint triggers run at transaction COMMIT, permitting checkout RPCs to insert
-- orders before inserting order items while strictly enforcing mathematical
-- integrity before any transaction commits to the database.
--
-- Note on PostgreSQL Syntax: In PostgreSQL, CONSTRAINT TRIGGER does NOT support
-- 'UPDATE OF (column)' syntax. The triggers specify standard AFTER INSERT OR UPDATE
-- (and DELETE on order_items).

CREATE OR REPLACE FUNCTION public.verify_order_total_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_order_ids  pg_catalog.uuid[];
  v_oid        pg_catalog.uuid;
  v_expected   pg_catalog.numeric(10,2);
  v_item_sum   pg_catalog.numeric(10,2);
  v_item_count pg_catalog.int4;
BEGIN
  -- 1. Identify target order IDs to validate
  -- Handles order inserts/updates, item inserts/deletes, and item reparenting updates
  -- Uses standard PostgreSQL ARRAY[...] constructor syntax
  IF TG_TABLE_NAME = 'orders' THEN
    v_order_ids := ARRAY[NEW.id];
  ELSIF TG_TABLE_NAME = 'order_items' THEN
    IF TG_OP = 'DELETE' THEN
      v_order_ids := ARRAY[OLD.order_id];
    ELSIF TG_OP = 'UPDATE' AND OLD.order_id IS DISTINCT FROM NEW.order_id THEN
      -- If order_id changed, both old and new orders must be validated
      v_order_ids := ARRAY[OLD.order_id, NEW.order_id];
    ELSE
      v_order_ids := ARRAY[NEW.order_id];
    END IF;
  END IF;

  -- 2. Validate mathematical sum and non-empty items for each affected order
  FOREACH v_oid IN ARRAY v_order_ids
  LOOP
    SELECT total_amount INTO v_expected
    FROM public.orders
    WHERE id = v_oid;

    -- If the order exists (not rolled back or removed in the same transaction)
    IF v_expected IS NOT NULL THEN
      SELECT COALESCE(pg_catalog.sum(subtotal), 0), pg_catalog.count(*)
      INTO v_item_sum, v_item_count
      FROM public.order_items
      WHERE order_id = v_oid;

      -- Assertion 1: Must contain >= 1 item
      IF v_item_count = 0 THEN
        RAISE EXCEPTION 'Order integrity violation: Order % must contain at least one order item.', v_oid;
      END IF;

      -- Assertion 2: Total amount must exactly equal sum of item subtotals
      IF v_expected <> v_item_sum THEN
        RAISE EXCEPTION 'Order total mismatch for order %: orders.total_amount (%) does not match sum(order_items.subtotal) (%).',
          v_oid, v_expected, v_item_sum;
      END IF;
    END IF;
  END LOOP;

  RETURN NULL; -- Constraint trigger after row returns NULL
END;
$$;

-- Internal trigger function: execution revoked from all client and service roles
REVOKE ALL ON FUNCTION public.verify_order_total_integrity() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.verify_order_total_integrity() FROM anon;
REVOKE ALL ON FUNCTION public.verify_order_total_integrity() FROM authenticated;
REVOKE ALL ON FUNCTION public.verify_order_total_integrity() FROM service_role;

-- Deferred constraint trigger on public.orders
DROP TRIGGER IF EXISTS trg_orders_verify_total_integrity ON public.orders;
CREATE CONSTRAINT TRIGGER trg_orders_verify_total_integrity
  AFTER INSERT OR UPDATE ON public.orders
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION public.verify_order_total_integrity();

-- Deferred constraint trigger on public.order_items
DROP TRIGGER IF EXISTS trg_order_items_verify_total_integrity ON public.order_items;
CREATE CONSTRAINT TRIGGER trg_order_items_verify_total_integrity
  AFTER INSERT OR UPDATE OR DELETE ON public.order_items
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION public.verify_order_total_integrity();
