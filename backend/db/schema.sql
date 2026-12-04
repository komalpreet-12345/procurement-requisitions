-- Procurement & Purchase Requisitions: PostgreSQL schema (session 1 draft)
-- Works on Supabase / Neon / any Postgres 13+.
-- Convention: the DATABASE guards what must never be wrong (money, immutability,
-- legal status moves, editing windows). The APPLICATION decides who may do what
-- (roles, approval limits, ownership) and produces the friendly error messages.

CREATE EXTENSION IF NOT EXISTS citext;    -- case-insensitive emails
CREATE EXTENSION IF NOT EXISTS pg_trgm;   -- fast ILIKE search on title / vendor

-- ---------------------------------------------------------------- types
CREATE TYPE user_role AS ENUM ('requester', 'approver');

-- 'rejected' exists so the timeline can record it. A requisition row never rests
-- there: a rejection is logged as submitted->rejected, then rejected->draft.
CREATE TYPE requisition_status AS ENUM
  ('draft', 'submitted', 'approved', 'rejected', 'ordered', 'received');

CREATE TYPE event_type AS ENUM
  ('created', 'status_changed', 'receipt', 'comment', 'needed_by_changed',
   'approver_assigned', 'approver_unassigned', 'archived', 'restored');

-- ---------------------------------------------------------------- users
CREATE TABLE users (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email          citext NOT NULL UNIQUE,
  password_hash  text   NOT NULL,
  full_name      text   NOT NULL,
  role           user_role NOT NULL,
  approval_limit numeric(14,2),
  created_at     timestamptz NOT NULL DEFAULT now(),
  -- approvers must have a limit; requesters must not
  CONSTRAINT users_limit_matches_role CHECK (
    (role = 'approver'  AND approval_limit IS NOT NULL AND approval_limit >= 0) OR
    (role = 'requester' AND approval_limit IS NULL)
  )
);

-- ---------------------------------------------------------------- requisitions
CREATE TABLE requisitions (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id      uuid NOT NULL REFERENCES users(id),
  title         text NOT NULL CHECK (length(btrim(title)) > 0),
  vendor_name   text NOT NULL CHECK (length(btrim(vendor_name)) > 0),
  department    text NOT NULL CHECK (length(btrim(department)) > 0),
  needed_by     date NOT NULL,
  status        requisition_status NOT NULL DEFAULT 'draft',
  -- DENORMALISED: kept equal to SUM(ordered_qty * unit_price) by a trigger on
  -- requisition_lines, so the list can sort and filter on it. Never set by clients.
  total         numeric(14,2) NOT NULL DEFAULT 0,
  -- DENORMALISED: set when the requisition becomes 'received' (dashboard + weekly chart)
  received_at   timestamptz,
  archived_at   timestamptz,               -- NULL = visible; archiving never deletes data
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT received_at_matches_status CHECK ((status = 'received') = (received_at IS NOT NULL))
);

CREATE INDEX requisitions_owner_idx      ON requisitions (owner_id);
CREATE INDEX requisitions_status_idx     ON requisitions (status);
CREATE INDEX requisitions_department_idx ON requisitions (department);
CREATE INDEX requisitions_needed_by_idx  ON requisitions (needed_by);
CREATE INDEX requisitions_total_idx      ON requisitions (total);
CREATE INDEX requisitions_received_idx   ON requisitions (received_at) WHERE received_at IS NOT NULL;
CREATE INDEX requisitions_overdue_idx    ON requisitions (needed_by) WHERE status = 'ordered';
CREATE INDEX requisitions_title_trgm     ON requisitions USING gin (title       gin_trgm_ops);
CREATE INDEX requisitions_vendor_trgm    ON requisitions USING gin (vendor_name gin_trgm_ops);

-- ---------------------------------------------------------------- line items
-- Quantity is an integer on purpose: qty * price then needs no rounding rule,
-- so totals are exact. (Trade-off: no fractional units such as 2.5 kg.)
CREATE TABLE requisition_lines (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  requisition_id uuid NOT NULL REFERENCES requisitions(id),
  description    text NOT NULL CHECK (length(btrim(description)) > 0),
  ordered_qty    integer NOT NULL CHECK (ordered_qty > 0),
  unit_price     numeric(14,2) NOT NULL CHECK (unit_price >= 0),
  received_qty   integer NOT NULL DEFAULT 0,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT received_within_ordered CHECK (received_qty >= 0 AND received_qty <= ordered_qty)
);
CREATE INDEX requisition_lines_req_idx ON requisition_lines (requisition_id);

-- ---------------------------------------------------------------- eligible approvers (many-to-many)
CREATE TABLE requisition_approvers (
  requisition_id uuid NOT NULL REFERENCES requisitions(id),
  approver_id    uuid NOT NULL REFERENCES users(id),
  added_by       uuid NOT NULL REFERENCES users(id),
  added_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (requisition_id, approver_id)
);
CREATE INDEX requisition_approvers_approver_idx ON requisition_approvers (approver_id);

-- ---------------------------------------------------------------- timeline (append-only)
CREATE TABLE requisition_events (
  id             bigserial PRIMARY KEY,
  requisition_id uuid NOT NULL REFERENCES requisitions(id),
  event_type     event_type NOT NULL,
  actor_id       uuid NOT NULL REFERENCES users(id),
  from_status    requisition_status,
  to_status      requisition_status,
  reason         text,                          -- rejection reason
  line_id        uuid REFERENCES requisition_lines(id),
  quantity       integer,                       -- quantity received in this receipt
  body           text,                          -- comment text
  details        jsonb,                         -- e.g. {"old":"2026-12-01","new":"2026-12-15"}
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT status_change_has_statuses CHECK
    (event_type <> 'status_changed' OR (from_status IS NOT NULL AND to_status IS NOT NULL)),
  CONSTRAINT rejection_has_reason CHECK
    (NOT (event_type = 'status_changed' AND to_status = 'rejected')
     OR length(btrim(coalesce(reason, ''))) > 0),
  CONSTRAINT receipt_has_line_and_qty CHECK
    (event_type <> 'receipt' OR (line_id IS NOT NULL AND quantity > 0)),
  CONSTRAINT comment_has_body CHECK
    (event_type <> 'comment' OR length(btrim(coalesce(body, ''))) > 0)
);
CREATE INDEX requisition_events_req_idx ON requisition_events (requisition_id, created_at);

-- ---------------------------------------------------------------- overdue alert dismissals
-- Stores WHICH needed-by date was dismissed. An alert is hidden only while the
-- requisition's current needed_by still equals dismissed_needed_by. If the date
-- is changed (and later passes again) the values differ, so the alert returns.
CREATE TABLE overdue_alert_dismissals (
  requisition_id      uuid NOT NULL REFERENCES requisitions(id),
  approver_id         uuid NOT NULL REFERENCES users(id),
  dismissed_needed_by date NOT NULL,
  dismissed_at        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (requisition_id, approver_id)
);

-- ================================================================ triggers

-- 1. Timeline cannot be rewritten by anyone, including approvers and the app itself.
CREATE FUNCTION events_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'requisition_events is append-only: % is not allowed', TG_OP;
END $$;

CREATE TRIGGER events_no_update_delete
  BEFORE UPDATE OR DELETE ON requisition_events
  FOR EACH ROW EXECUTE FUNCTION events_immutable();
CREATE TRIGGER events_no_truncate
  BEFORE TRUNCATE ON requisition_events
  FOR EACH STATEMENT EXECUTE FUNCTION events_immutable();

-- 2. Requisitions are never hard-deleted (archive instead); only legal status
--    moves; header fields frozen once submitted; needed_by may change in draft
--    or (extension) once ordered.
CREATE FUNCTION requisitions_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'requisitions cannot be deleted; archive them instead';
  END IF;

  IF NEW.owner_id <> OLD.owner_id THEN
    RAISE EXCEPTION 'a requisition''s owner cannot change';
  END IF;

  IF NEW.status <> OLD.status AND
     (OLD.status::text || '>' || NEW.status::text) <> ALL (ARRAY[
       'draft>submitted', 'submitted>approved', 'submitted>draft',
       'approved>ordered', 'ordered>received']) THEN
    RAISE EXCEPTION 'illegal status change: % -> %', OLD.status, NEW.status;
  END IF;

  IF (NEW.title, NEW.vendor_name, NEW.department)
       IS DISTINCT FROM (OLD.title, OLD.vendor_name, OLD.department)
     AND OLD.status <> 'draft' THEN
    RAISE EXCEPTION 'title, vendor and department can only be edited in draft';
  END IF;

  IF NEW.needed_by <> OLD.needed_by AND OLD.status NOT IN ('draft', 'ordered') THEN
    RAISE EXCEPTION 'needed-by date can only change in draft, or be extended once ordered';
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END $$;

CREATE TRIGGER requisitions_guard_trg
  BEFORE UPDATE OR DELETE ON requisitions
  FOR EACH ROW EXECUTE FUNCTION requisitions_guard();

-- 3. Line items: add/edit/remove only in draft; received_qty only moves while ordered.
CREATE FUNCTION lines_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  req_status requisition_status;
BEGIN
  SELECT status INTO req_status FROM requisitions
   WHERE id = COALESCE(NEW.requisition_id, OLD.requisition_id);

  IF TG_OP IN ('INSERT', 'DELETE') THEN
    IF req_status <> 'draft' THEN
      RAISE EXCEPTION 'line items can only be added or removed while the requisition is in draft';
    END IF;
  ELSE
    IF NEW.requisition_id <> OLD.requisition_id THEN
      RAISE EXCEPTION 'a line item cannot move to another requisition';
    END IF;
    IF (NEW.description, NEW.ordered_qty, NEW.unit_price)
         IS DISTINCT FROM (OLD.description, OLD.ordered_qty, OLD.unit_price)
       AND req_status <> 'draft' THEN
      RAISE EXCEPTION 'line items can only be edited while the requisition is in draft';
    END IF;
    IF NEW.received_qty <> OLD.received_qty AND req_status <> 'ordered' THEN
      RAISE EXCEPTION 'receipts can only be recorded while the requisition is ordered';
    END IF;
    IF NEW.received_qty < OLD.received_qty THEN
      RAISE EXCEPTION 'received quantity cannot go down';
    END IF;
  END IF;
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE TRIGGER lines_guard_trg
  BEFORE INSERT OR UPDATE OR DELETE ON requisition_lines
  FOR EACH ROW EXECUTE FUNCTION lines_guard();

-- 4. The server-owned total: always recomputed from the lines.
CREATE FUNCTION lines_recompute_total() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  rid uuid := COALESCE(NEW.requisition_id, OLD.requisition_id);
BEGIN
  UPDATE requisitions
     SET total = COALESCE((SELECT SUM(ordered_qty * unit_price)
                             FROM requisition_lines WHERE requisition_id = rid), 0)
   WHERE id = rid;
  RETURN NULL;
END $$;

CREATE TRIGGER lines_total_trg
  AFTER INSERT OR UPDATE OR DELETE ON requisition_lines
  FOR EACH ROW EXECUTE FUNCTION lines_recompute_total();

-- 5. Only users with the approver role can be eligible approvers.
CREATE FUNCTION approvers_must_be_approvers() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.approver_id AND role = 'approver') THEN
    RAISE EXCEPTION 'only users with the approver role can be assigned as approvers';
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER requisition_approvers_role_trg
  BEFORE INSERT OR UPDATE ON requisition_approvers
  FOR EACH ROW EXECUTE FUNCTION approvers_must_be_approvers();

-- ================================================================ reference queries

-- Overdue (used by dashboard, list filter and alert badge):
--   SELECT r.* FROM requisitions r
--   WHERE r.status = 'ordered' AND r.needed_by < CURRENT_DATE
--     AND EXISTS (SELECT 1 FROM requisition_lines l
--                 WHERE l.requisition_id = r.id AND l.received_qty < l.ordered_qty);

-- Alerts visible to approver :me (not dismissed for the current needed_by):
--   ... overdue query above ...
--   AND NOT EXISTS (SELECT 1 FROM overdue_alert_dismissals d
--                   WHERE d.requisition_id = r.id AND d.approver_id = :me
--                     AND d.dismissed_needed_by = r.needed_by);

-- Open commitments (dashboard value + CSV export):
--   SELECT vendor_name, total, needed_by FROM requisitions WHERE status = 'ordered';

-- Received per week, last 8 weeks:
--   SELECT date_trunc('week', received_at) AS week, count(*)
--   FROM requisitions
--   WHERE received_at >= date_trunc('week', now()) - interval '7 weeks'
--   GROUP BY 1 ORDER BY 1;
