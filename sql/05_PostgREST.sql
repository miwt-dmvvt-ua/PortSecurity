-- ============================================================
-- PortSecurity (Наказ № 797): повна схема ps_port_facilities + view + FK
-- Ідемпотентна; безпечна для сусіднього проєкту (public.port_facilities не змінюється)
-- ============================================================

-- 1. Переконуємося, що ports(id) має PRIMARY KEY
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.ports'::regclass AND contype IN ('p', 'u')
  ) THEN
    ALTER TABLE public.ports ADD PRIMARY KEY (id);
  END IF;
END $$;

-- 2. Таблиця портових засобів PortSecurity (усі 19 колонок, сумісні з JSON-бекапом)
CREATE TABLE IF NOT EXISTS public.ps_port_facilities (
  code                   text PRIMARY KEY,
  port_id                integer NOT NULL REFERENCES public.ports (id) ON UPDATE CASCADE,
  is_inland_waterway     boolean NOT NULL DEFAULT false,
  name                   text NOT NULL,
  facility_status        text NOT NULL DEFAULT 'Діючий',
  act_status             text NOT NULL DEFAULT 'Відсутній',
  act_expiry_date        date,
  oopz_expiry_date       date,
  popz_expiry_date       date,
  gisis_popz_expiry_date date,
  gisis_popz_status      text,
  officers_popz          text,
  officers_gisis_status  text,
  head_popz              text,
  head_gisis_status      text,
  manual_conclusion      text,
  comments               text,
  updated_at             timestamptz NOT NULL DEFAULT now(),
  updated_by             text
);

ALTER TABLE public.ps_port_facilities
  ADD COLUMN IF NOT EXISTS is_inland_waterway boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS gisis_popz_status text;

CREATE INDEX IF NOT EXISTS idx_ps_facilities_port_code
  ON public.ps_port_facilities (port_id, code);

CREATE INDEX IF NOT EXISTS idx_ps_facilities_dates
  ON public.ps_port_facilities (act_expiry_date, oopz_expiry_date, popz_expiry_date);

CREATE INDEX IF NOT EXISTS idx_inspections_code_year
  ON public.inspections (facility_code, inspection_year DESC);

-- 3. Зв'язок inspections -> ps_port_facilities (NOT VALID зберігає наявні записи)
ALTER TABLE public.inspections
  DROP CONSTRAINT IF EXISTS fk_inspections_ps_facility;

ALTER TABLE public.inspections
  ADD CONSTRAINT fk_inspections_ps_facility
  FOREIGN KEY (facility_code) REFERENCES public.ps_port_facilities (code)
  ON UPDATE CASCADE
  NOT VALID;

-- 4. RLS та права для API
ALTER TABLE public.ps_port_facilities ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "auth_all_ps_facilities" ON public.ps_port_facilities;
CREATE POLICY "auth_all_ps_facilities"
  ON public.ps_port_facilities FOR ALL TO anon, authenticated
  USING (true) WITH CHECK (true);

GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.ps_port_facilities TO anon, authenticated;

-- 5. Тригер штампа оператора + аудит змін у audit_log
CREATE OR REPLACE FUNCTION public.trg_set_operator_stamp()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE jwt_email text;
BEGIN
  jwt_email := COALESCE(auth.jwt() ->> 'email', NULL);
  NEW.updated_at := now();
  IF jwt_email IS NOT NULL THEN NEW.updated_by := jwt_email; END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS set_ps_facility_stamp ON public.ps_port_facilities;
CREATE TRIGGER set_ps_facility_stamp
  BEFORE INSERT OR UPDATE ON public.ps_port_facilities
  FOR EACH ROW EXECUTE FUNCTION public.trg_set_operator_stamp();

CREATE OR REPLACE FUNCTION public.trg_audit_ps_facilities()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  who text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    who := COALESCE(NULLIF(NEW.updated_by, ''), auth.jwt() ->> 'email', 'anon');
    INSERT INTO public.audit_log (table_name, record_id, action, changed_at, changed_by, old_data, new_data)
    VALUES ('port_facilities', NEW.code, 'INSERT', now(), who, NULL, to_jsonb(NEW));
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    who := COALESCE(NULLIF(NEW.updated_by, ''), auth.jwt() ->> 'email', 'anon');
    INSERT INTO public.audit_log (table_name, record_id, action, changed_at, changed_by, old_data, new_data)
    VALUES ('port_facilities', NEW.code, 'UPDATE', now(), who, to_jsonb(OLD), to_jsonb(NEW));
    RETURN NEW;
  ELSE
    who := COALESCE(auth.jwt() ->> 'email', 'anon');
    INSERT INTO public.audit_log (table_name, record_id, action, changed_at, changed_by, old_data, new_data)
    VALUES ('port_facilities', OLD.code, 'DELETE', now(), who, to_jsonb(OLD), NULL);
    RETURN OLD;
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS audit_ps_facilities ON public.ps_port_facilities;
CREATE TRIGGER audit_ps_facilities
  AFTER INSERT OR UPDATE OR DELETE ON public.ps_port_facilities
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_ps_facilities();

-- 6. Аналітичне представлення v_port_facilities_analytics
DROP VIEW IF EXISTS public.v_port_facilities_analytics;

CREATE VIEW public.v_port_facilities_analytics
WITH (security_invoker = true) AS
WITH latest_insp AS (
  SELECT DISTINCT ON (i.facility_code)
    i.facility_code,
    i.inspection_year,
    i.period_raw,
    i.date_start,
    i.status
  FROM public.inspections i
  ORDER BY i.facility_code, i.inspection_year DESC NULLS LAST, i.date_start DESC NULLS LAST, i.id DESC
),
base AS (
  SELECT
    pf.code,
    pf.port_id,
    pf.is_inland_waterway,
    pf.name,
    p.port_name,
    p.operational_status AS port_status,
    pf.facility_status,
    pf.act_status,
    pf.act_expiry_date,
    pf.oopz_expiry_date,
    pf.popz_expiry_date,
    pf.gisis_popz_expiry_date,
    pf.gisis_popz_status,
    CASE WHEN pf.oopz_expiry_date IS NULL THEN 'Відсутній' ELSE 'Чинний' END AS oopz_status,
    CASE WHEN pf.popz_expiry_date IS NULL THEN 'Відсутній' ELSE 'Чинний' END AS popz_status,
    pf.officers_popz,
    pf.officers_gisis_status,
    pf.head_popz,
    pf.head_gisis_status,
    pf.manual_conclusion,
    pf.comments,
    pf.updated_at,
    pf.updated_by,
    (p.operational_status IN ('Працює', 'ВВШ') AND pf.facility_status = 'Діючий') AS is_active_operational,
    CASE WHEN pf.act_expiry_date  IS NOT NULL THEN (pf.act_expiry_date  - CURRENT_DATE)::integer END AS days_to_act_expiry,
    CASE WHEN pf.oopz_expiry_date IS NOT NULL THEN (pf.oopz_expiry_date - CURRENT_DATE)::integer END AS days_to_oopz_expiry,
    CASE WHEN pf.popz_expiry_date IS NOT NULL THEN (pf.popz_expiry_date - CURRENT_DATE)::integer END AS days_to_popz_expiry,
    (
      pf.popz_expiry_date IS NOT NULL
      AND pf.gisis_popz_expiry_date IS NOT NULL
      AND pf.popz_expiry_date <> pf.gisis_popz_expiry_date
    ) AS has_gisis_date_mismatch,
    COALESCE(
      li.inspection_year::text
      || COALESCE(' (' || NULLIF(COALESCE(li.period_raw, li.date_start::text), '') || ')', '')
      || COALESCE(' — ' || li.status, ''),
      'Не проводилась'
    ) AS last_inspection_text
  FROM public.ps_port_facilities pf
  JOIN public.ports p ON p.id = pf.port_id
  LEFT JOIN latest_insp li ON li.facility_code = pf.code
),
badged AS (
  SELECT
    b.*,
    CASE
      WHEN b.port_status = 'Закрито' OR b.facility_status = 'Порт закрито'
        THEN 'Порт закрито'
      WHEN b.port_status = 'Не працює' OR b.facility_status = 'Призупинено'
        THEN 'Роботу зупинено'
      WHEN b.facility_status = 'Виключено'
        THEN 'Виключено з переліку'
      WHEN b.oopz_expiry_date IS NULL
       AND b.popz_expiry_date IS NULL
       AND b.act_expiry_date IS NULL
       AND COALESCE(b.act_status, '') <> 'В процесі отримання'
        THEN 'Документи відсутні'
      WHEN b.act_status = 'Втратив чинність'
        OR COALESCE(b.days_to_act_expiry, 999999) < 0
        OR COALESCE(b.days_to_oopz_expiry, 999999) < 0
        OR COALESCE(b.days_to_popz_expiry, 999999) < 0
        THEN 'Прострочено'
      WHEN COALESCE(b.days_to_act_expiry, 999999) <= 60
        OR COALESCE(b.days_to_oopz_expiry, 999999) <= 60
        OR COALESCE(b.days_to_popz_expiry, 999999) <= 60
        THEN 'Критично (< 60 дн.)'
      WHEN b.act_status = 'В процесі отримання'
        THEN 'В процесі отримання Акта'
      WHEN b.oopz_expiry_date IS NULL OR b.popz_expiry_date IS NULL
        THEN 'Потребує уваги'
      WHEN b.act_status = 'Чинний'
        THEN 'Чинний'
      ELSE 'Потребує уваги'
    END AS auto_badge
  FROM base b
)
SELECT
  badged.*,
  COALESCE(
    NULLIF(trim(badged.manual_conclusion), ''),
    CASE badged.auto_badge
      WHEN 'Чинний' THEN 'Документи чинні'
      WHEN 'В процесі отримання Акта' THEN 'Триває отримання Акта'
      WHEN 'Критично (< 60 дн.)' THEN 'Наближається строк дії документів (≤ 60 дн.)'
      WHEN 'Прострочено' THEN 'Строк дії документів минув'
      WHEN 'Документи відсутні' THEN 'Відсутні ООПЗ та ПОПЗ'
      WHEN 'Потребує уваги' THEN 'Потребує оновлення документів'
      ELSE badged.auto_badge
    END
  ) AS auto_conclusion
FROM badged;

GRANT SELECT ON public.v_port_facilities_analytics TO anon, authenticated;

-- 7. Додати в Realtime (якщо публікація існує)
DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.ps_port_facilities;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

NOTIFY pgrst, 'reload schema';
