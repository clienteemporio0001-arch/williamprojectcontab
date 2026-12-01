-- ContabFlow: recurring monthly obligations, independent of browser or WhatsApp.
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
CREATE SCHEMA IF NOT EXISTS contabflow_internal;
REVOKE ALL ON SCHEMA contabflow_internal FROM PUBLIC, anon, authenticated, service_role;

-- One successful rollover per office/month. Retrying cannot recreate a charge
-- deliberately deleted after the rollover.
CREATE TABLE IF NOT EXISTS contabflow_internal.monthly_rollovers (
  org_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  billing_month date NOT NULL,
  inserted_count integer NOT NULL CHECK (inserted_count >= 0),
  completed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, billing_month)
);
ALTER TABLE contabflow_internal.monthly_rollovers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE contabflow_internal.monthly_rollovers FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION contabflow_internal.rollover_monthly_obligations()
RETURNS integer
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  office record;
  target_month date;
  previous_month date;
  next_month date;
  inserted_rows integer;
  total_inserted integer := 0;
  trial_remaining bigint;
BEGIN
  FOR office IN
    SELECT o.id, o.timezone, o.billing_status
    FROM public.organizations o
    WHERE o.access_status = 'active'
      AND (o.billing_status = 'active' OR
           (o.billing_status = 'trialing' AND o.trial_ends_at > now()))
    ORDER BY o.id
  LOOP
    target_month := date_trunc('month', timezone(
      CASE WHEN EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names t WHERE t.name = office.timezone)
           THEN office.timezone ELSE 'UTC' END, now()))::date;
    previous_month := (target_month - interval '1 month')::date;
    next_month := (target_month + interval '1 month')::date;

    -- Same office-level lock as enforce_trial_charge_limit.
    PERFORM pg_advisory_xact_lock(hashtextextended(office.id::text, 0));
    IF EXISTS (SELECT 1 FROM contabflow_internal.monthly_rollovers r
               WHERE r.org_id = office.id AND r.billing_month = target_month) THEN
      CONTINUE;
    END IF;

    -- Recheck access after acquiring the lock. Never bypass the existing trigger.
    SELECT o.billing_status INTO office.billing_status
    FROM public.organizations o WHERE o.id = office.id AND o.access_status = 'active'
      AND (o.billing_status = 'active' OR
           (o.billing_status = 'trialing' AND o.trial_ends_at > now()));
    IF NOT FOUND THEN CONTINUE; END IF;

    trial_remaining := NULL;
    IF office.billing_status = 'trialing' THEN
      SELECT greatest(0, 3 - count(*)) INTO trial_remaining
      FROM public.obligations WHERE org_id = office.id;
    END IF;

    WITH latest AS (
      SELECT DISTINCT ON (s.series_id) s.*
      FROM public.obligations s
      WHERE s.org_id = office.id AND s.series_id IS NOT NULL
        AND s.due_date >= previous_month AND s.due_date < target_month
      ORDER BY s.series_id, s.due_date DESC, s.created_at DESC, s.id DESC
    )
    INSERT INTO public.obligations
      (org_id, client_id, title, amount, due_date, status, document_url,
       recurring, series_id, due_day, reminder_offsets)
    SELECT s.org_id, s.client_id, s.title, s.amount,
           target_month + (least(greatest(coalesce(s.due_day, extract(day from s.due_date)::integer), 1),
                              extract(day from next_month - 1)::integer) - 1),
           'pending', NULL, true, s.series_id,
           coalesce(s.due_day, extract(day from s.due_date)::integer), s.reminder_offsets
    FROM latest s
    JOIN public.clients c ON c.id = s.client_id AND c.org_id = s.org_id AND c.active
    WHERE s.recurring AND s.status <> 'cancelled'
      AND NOT EXISTS (
        SELECT 1 FROM public.obligations d
        WHERE d.org_id = s.org_id AND d.series_id = s.series_id
          AND d.due_date >= target_month AND d.due_date < next_month
      )
    ORDER BY s.due_date, s.series_id
    LIMIT trial_remaining
    ON CONFLICT (series_id, due_date) WHERE series_id IS NOT NULL DO NOTHING;

    GET DIAGNOSTICS inserted_rows = ROW_COUNT;
    INSERT INTO contabflow_internal.monthly_rollovers (org_id, billing_month, inserted_count)
      VALUES (office.id, target_month, inserted_rows);
    total_inserted := total_inserted + inserted_rows;
  END LOOP;
  RETURN total_inserted;
END;
$function$;
REVOKE ALL ON FUNCTION contabflow_internal.rollover_monthly_obligations() FROM PUBLIC, anon, authenticated, service_role;

-- Hourly retry, local month determined by each office; no HTTP, no messaging.
SELECT cron.schedule('contabflow-monthly-rollover', '5 * * * *',
  'SELECT contabflow_internal.rollover_monthly_obligations()');
-- Recover the current month immediately.
SELECT contabflow_internal.rollover_monthly_obligations();
