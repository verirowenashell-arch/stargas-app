-- ============================================================
--  STARGAS — Complete Database Schema
--  Paste this into Supabase SQL Editor and click Run
--  supabase.com → Your Project → SQL Editor → New Query
-- ============================================================


-- ============================================================
-- 1. ROLES ENUM
-- ============================================================
CREATE TYPE user_role AS ENUM (
  'admin',
  'finance_manager',
  'billing_staff',
  'collector',
  'viewer'
);

CREATE TYPE payment_status AS ENUM (
  'Pending', 'Partial', 'Paid', 'Overdue'
);

CREATE TYPE fuel_type AS ENUM (
  'Diesel', 'Gasoline', 'Premium', 'V-Power', 'Lubricants'
);

CREATE TYPE audit_action AS ENUM (
  'create', 'edit', 'delete', 'login', 'logout', 'export'
);


-- ============================================================
-- 2. USER PROFILES
--    Extends Supabase's built-in auth.users table
-- ============================================================
CREATE TABLE profiles (
  id          UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name   TEXT NOT NULL,
  role        user_role NOT NULL DEFAULT 'viewer',
  branch      TEXT DEFAULT 'All Branches',
  avatar_url  TEXT,
  is_active   BOOLEAN DEFAULT TRUE,
  created_at  TIMESTAMPTZ DEFAULT NOW(),
  updated_at  TIMESTAMPTZ DEFAULT NOW()
);

-- Auto-create a profile when a new user signs up
CREATE OR REPLACE FUNCTION handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO profiles (id, full_name, role)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.email),
    'viewer'
  );
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION handle_new_user();


-- ============================================================
-- 3. CLIENTS
-- ============================================================
CREATE TABLE clients (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name          TEXT NOT NULL,
  code          TEXT UNIQUE NOT NULL,
  industry      TEXT,
  credit_limit  NUMERIC(15,2) DEFAULT 0,
  balance       NUMERIC(15,2) DEFAULT 0,
  pay_score     INTEGER DEFAULT 85 CHECK (pay_score BETWEEN 0 AND 100),
  status        TEXT DEFAULT 'Active' CHECK (status IN ('Active', 'Inactive', 'Suspended')),
  contact_name  TEXT,
  contact_phone TEXT,
  contact_email TEXT,
  address       TEXT,
  color         TEXT DEFAULT '#1A56DB',
  created_by    UUID REFERENCES profiles(id),
  created_at    TIMESTAMPTZ DEFAULT NOW(),
  updated_at    TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 4. INVOICES (Billing)
-- ============================================================
CREATE TABLE invoices (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  inv_no        TEXT UNIQUE NOT NULL,
  client_id     UUID NOT NULL REFERENCES clients(id) ON DELETE RESTRICT,
  fuel_type     fuel_type NOT NULL,
  quantity      NUMERIC(12,2) NOT NULL DEFAULT 0,
  unit_price    NUMERIC(10,2) NOT NULL DEFAULT 0,
  discount_pct  NUMERIC(5,2) DEFAULT 0,
  subtotal      NUMERIC(15,2) GENERATED ALWAYS AS
                  (quantity * unit_price * (1 - discount_pct / 100)) STORED,
  vat           NUMERIC(15,2) GENERATED ALWAYS AS
                  (quantity * unit_price * (1 - discount_pct / 100) * 0.12) STORED,
  total_amount  NUMERIC(15,2) GENERATED ALWAYS AS
                  (quantity * unit_price * (1 - discount_pct / 100) * 1.12) STORED,
  status        payment_status DEFAULT 'Pending',
  invoice_date  DATE NOT NULL DEFAULT CURRENT_DATE,
  due_date      DATE,
  notes         TEXT,
  created_by    UUID REFERENCES profiles(id),
  approved_by   UUID REFERENCES profiles(id),
  created_at    TIMESTAMPTZ DEFAULT NOW(),
  updated_at    TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 5. PAYMENTS
-- ============================================================
CREATE TABLE payments (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  invoice_id     UUID NOT NULL REFERENCES invoices(id) ON DELETE RESTRICT,
  client_id      UUID NOT NULL REFERENCES clients(id) ON DELETE RESTRICT,
  amount_paid    NUMERIC(15,2) NOT NULL DEFAULT 0,
  payment_date   DATE NOT NULL DEFAULT CURRENT_DATE,
  payment_method TEXT DEFAULT 'Bank Transfer'
                   CHECK (payment_method IN (
                     'Bank Transfer', 'Cash', 'Check',
                     'Online Payment', 'PDC', 'Other'
                   )),
  reference_no   TEXT,
  collector_id   UUID REFERENCES profiles(id),
  remarks        TEXT,
  created_at     TIMESTAMPTZ DEFAULT NOW(),
  updated_at     TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 6. INVOICE STATUS — Auto-update based on payments
-- ============================================================
CREATE OR REPLACE FUNCTION update_invoice_status()
RETURNS TRIGGER AS $$
DECLARE
  v_total     NUMERIC;
  v_paid      NUMERIC;
  v_due_date  DATE;
BEGIN
  -- Get invoice total and due date
  SELECT total_amount, due_date
    INTO v_total, v_due_date
    FROM invoices
   WHERE id = NEW.invoice_id;

  -- Sum all payments for this invoice
  SELECT COALESCE(SUM(amount_paid), 0)
    INTO v_paid
    FROM payments
   WHERE invoice_id = NEW.invoice_id;

  -- Update status
  UPDATE invoices SET
    status = CASE
      WHEN v_paid >= v_total                        THEN 'Paid'::payment_status
      WHEN v_paid > 0 AND v_paid < v_total          THEN 'Partial'::payment_status
      WHEN v_due_date < CURRENT_DATE AND v_paid = 0 THEN 'Overdue'::payment_status
      ELSE 'Pending'::payment_status
    END,
    updated_at = NOW()
  WHERE id = NEW.invoice_id;

  -- Also update client balance
  UPDATE clients SET
    balance = (
      SELECT COALESCE(SUM(i.total_amount - COALESCE(p.paid, 0)), 0)
      FROM invoices i
      LEFT JOIN (
        SELECT invoice_id, SUM(amount_paid) AS paid
        FROM payments GROUP BY invoice_id
      ) p ON p.invoice_id = i.id
      WHERE i.client_id = NEW.client_id
        AND i.status != 'Paid'
    ),
    updated_at = NOW()
  WHERE id = NEW.client_id;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER after_payment_insert_update
  AFTER INSERT OR UPDATE ON payments
  FOR EACH ROW EXECUTE FUNCTION update_invoice_status();


-- ============================================================
-- 7. AUTO-MARK OVERDUE (run this daily via cron or pg_cron)
-- ============================================================
CREATE OR REPLACE FUNCTION mark_overdue_invoices()
RETURNS VOID AS $$
BEGIN
  UPDATE invoices
     SET status = 'Overdue', updated_at = NOW()
   WHERE status = 'Pending'
     AND due_date < CURRENT_DATE;
END;
$$ LANGUAGE plpgsql;


-- ============================================================
-- 8. AUDIT LOGS
-- ============================================================
CREATE TABLE audit_logs (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     UUID REFERENCES profiles(id),
  action      audit_action NOT NULL,
  table_name  TEXT,
  record_id   UUID,
  description TEXT NOT NULL,
  old_data    JSONB,
  new_data    JSONB,
  ip_address  INET,
  user_agent  TEXT,
  created_at  TIMESTAMPTZ DEFAULT NOW()
);

-- Generic audit trigger function
CREATE OR REPLACE FUNCTION log_audit()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO audit_logs (action, table_name, record_id, description, old_data, new_data)
  VALUES (
    CASE TG_OP
      WHEN 'INSERT' THEN 'create'::audit_action
      WHEN 'UPDATE' THEN 'edit'::audit_action
      WHEN 'DELETE' THEN 'delete'::audit_action
    END,
    TG_TABLE_NAME,
    COALESCE(NEW.id, OLD.id),
    TG_TABLE_NAME || ' ' || LOWER(TG_OP) || 'd',
    CASE WHEN TG_OP != 'INSERT' THEN row_to_json(OLD)::jsonb END,
    CASE WHEN TG_OP != 'DELETE' THEN row_to_json(NEW)::jsonb END
  );
  RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Attach audit trigger to key tables
CREATE TRIGGER audit_clients
  AFTER INSERT OR UPDATE OR DELETE ON clients
  FOR EACH ROW EXECUTE FUNCTION log_audit();

CREATE TRIGGER audit_invoices
  AFTER INSERT OR UPDATE OR DELETE ON invoices
  FOR EACH ROW EXECUTE FUNCTION log_audit();

CREATE TRIGGER audit_payments
  AFTER INSERT OR UPDATE OR DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION log_audit();


-- ============================================================
-- 9. NOTIFICATIONS
-- ============================================================
CREATE TABLE notifications (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     UUID REFERENCES profiles(id),  -- NULL = all users
  type        TEXT NOT NULL CHECK (type IN ('overdue', 'due_today', 'partial', 'paid', 'system')),
  title       TEXT NOT NULL,
  description TEXT,
  invoice_id  UUID REFERENCES invoices(id),
  is_read     BOOLEAN DEFAULT FALSE,
  created_at  TIMESTAMPTZ DEFAULT NOW()
);


-- ============================================================
-- 10. ROW LEVEL SECURITY (RLS)
--     This is what keeps data SECURE per user role
-- ============================================================

-- Enable RLS on all tables
ALTER TABLE profiles      ENABLE ROW LEVEL SECURITY;
ALTER TABLE clients       ENABLE ROW LEVEL SECURITY;
ALTER TABLE invoices      ENABLE ROW LEVEL SECURITY;
ALTER TABLE payments      ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_logs    ENABLE ROW LEVEL SECURITY;
ALTER TABLE notifications ENABLE ROW LEVEL SECURITY;

-- Helper function: get current user's role
CREATE OR REPLACE FUNCTION get_my_role()
RETURNS user_role AS $$
  SELECT role FROM profiles WHERE id = auth.uid();
$$ LANGUAGE sql SECURITY DEFINER STABLE;


-- PROFILES: users can read all, only update their own
CREATE POLICY "profiles_select" ON profiles
  FOR SELECT USING (TRUE);

CREATE POLICY "profiles_update_own" ON profiles
  FOR UPDATE USING (id = auth.uid());

CREATE POLICY "profiles_admin_all" ON profiles
  FOR ALL USING (get_my_role() = 'admin');


-- CLIENTS: all authenticated users can view
CREATE POLICY "clients_select" ON clients
  FOR SELECT USING (auth.uid() IS NOT NULL);

CREATE POLICY "clients_insert" ON clients
  FOR INSERT WITH CHECK (
    get_my_role() IN ('admin', 'finance_manager', 'billing_staff')
  );

CREATE POLICY "clients_update" ON clients
  FOR UPDATE USING (
    get_my_role() IN ('admin', 'finance_manager')
  );

CREATE POLICY "clients_delete" ON clients
  FOR DELETE USING (get_my_role() = 'admin');


-- INVOICES: all can view, restricted writes
CREATE POLICY "invoices_select" ON invoices
  FOR SELECT USING (auth.uid() IS NOT NULL);

CREATE POLICY "invoices_insert" ON invoices
  FOR INSERT WITH CHECK (
    get_my_role() IN ('admin', 'finance_manager', 'billing_staff')
  );

CREATE POLICY "invoices_update" ON invoices
  FOR UPDATE USING (
    get_my_role() IN ('admin', 'finance_manager', 'billing_staff')
  );

CREATE POLICY "invoices_delete" ON invoices
  FOR DELETE USING (
    get_my_role() IN ('admin', 'finance_manager')
  );


-- PAYMENTS: collectors can insert, managers can edit/delete
CREATE POLICY "payments_select" ON payments
  FOR SELECT USING (auth.uid() IS NOT NULL);

CREATE POLICY "payments_insert" ON payments
  FOR INSERT WITH CHECK (
    get_my_role() IN ('admin', 'finance_manager', 'billing_staff', 'collector')
  );

CREATE POLICY "payments_update" ON payments
  FOR UPDATE USING (
    get_my_role() IN ('admin', 'finance_manager')
  );

CREATE POLICY "payments_delete" ON payments
  FOR DELETE USING (
    get_my_role() IN ('admin', 'finance_manager')
  );


-- AUDIT LOGS: read-only for admins and managers
CREATE POLICY "audit_select" ON audit_logs
  FOR SELECT USING (
    get_my_role() IN ('admin', 'finance_manager')
  );


-- NOTIFICATIONS: users see their own + broadcast (NULL user_id)
CREATE POLICY "notifications_select" ON notifications
  FOR SELECT USING (
    user_id = auth.uid() OR user_id IS NULL
  );

CREATE POLICY "notifications_update_own" ON notifications
  FOR UPDATE USING (user_id = auth.uid());


-- ============================================================
-- 11. USEFUL VIEWS
-- ============================================================

-- Payment summary per invoice (balance, total paid, days overdue)
CREATE VIEW invoice_summary AS
SELECT
  i.id,
  i.inv_no,
  c.name           AS client_name,
  c.code           AS client_code,
  i.fuel_type,
  i.total_amount,
  COALESCE(p.total_paid, 0)                      AS total_paid,
  i.total_amount - COALESCE(p.total_paid, 0)     AS balance,
  i.status,
  i.invoice_date,
  i.due_date,
  GREATEST(0, CURRENT_DATE - i.due_date)         AS days_overdue,
  i.created_at
FROM invoices i
JOIN clients c ON c.id = i.client_id
LEFT JOIN (
  SELECT invoice_id, SUM(amount_paid) AS total_paid
  FROM payments
  GROUP BY invoice_id
) p ON p.invoice_id = i.id;


-- Collection rate per collector
CREATE VIEW collector_performance AS
SELECT
  pr.full_name        AS collector,
  COUNT(DISTINCT p.invoice_id)  AS invoices_collected,
  SUM(p.amount_paid)            AS total_collected,
  AVG(p.amount_paid)            AS avg_collection,
  MIN(p.payment_date)           AS first_collection,
  MAX(p.payment_date)           AS last_collection
FROM payments p
JOIN profiles pr ON pr.id = p.collector_id
GROUP BY pr.id, pr.full_name
ORDER BY total_collected DESC;


-- Aging report buckets
CREATE VIEW aging_report AS
SELECT
  c.name                                      AS client,
  i.inv_no,
  i.total_amount - COALESCE(p.paid, 0)        AS balance,
  CURRENT_DATE - i.due_date                   AS days_outstanding,
  CASE
    WHEN CURRENT_DATE <= i.due_date                          THEN 'Current'
    WHEN CURRENT_DATE - i.due_date BETWEEN 1  AND 30        THEN '1-30 Days'
    WHEN CURRENT_DATE - i.due_date BETWEEN 31 AND 60        THEN '31-60 Days'
    ELSE '61+ Days'
  END                                         AS aging_bucket,
  i.status
FROM invoices i
JOIN clients c ON c.id = i.client_id
LEFT JOIN (
  SELECT invoice_id, SUM(amount_paid) AS paid FROM payments GROUP BY invoice_id
) p ON p.invoice_id = i.id
WHERE i.status != 'Paid'
ORDER BY days_outstanding DESC;


-- ============================================================
-- 12. SEED DATA — Default admin user role
--     After signing up your first user, run this to make them admin:
--     UPDATE profiles SET role = 'admin' WHERE id = '<your-user-id>';
-- ============================================================

-- Sample clients (optional — remove if you want to start fresh)
INSERT INTO clients (name, code, industry, credit_limit, balance, pay_score, color) VALUES
  ('ACME Corporation',    'ACME-001', 'Manufacturing',  2000000, 840000,  92, '#1A56DB'),
  ('Metro Transit Co.',   'METRO-002','Transportation', 1500000, 320000,  78, '#059669'),
  ('Sunrise Logistics',   'SUN-003',  'Logistics',      3000000, 1200000, 65, '#D97706'),
  ('Pacific Shipping',    'PAC-004',  'Shipping',       1000000, 90000,   95, '#7C3AED'),
  ('GreenFarm Agri',      'GFA-005',  'Agriculture',    800000,  450000,  82, '#047857'),
  ('Skyway Construction', 'SKY-006',  'Construction',   2500000, 680000,  70, '#DC2626');


-- ============================================================
-- DONE! Next steps:
-- 1. Go to supabase.com → Authentication → Providers → enable Email
-- 2. Create your first user via Authentication → Users → Invite
-- 3. Run: UPDATE profiles SET role = 'admin' WHERE id = '<your-id>';
-- 4. Connect your Next.js app using the Supabase JS client
-- ============================================================
