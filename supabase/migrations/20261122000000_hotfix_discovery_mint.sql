-- ═══════════════════════════════════════════════════════════════════════════
--  NAVA PEACE · HOTFIX: unlimited NAVA through nava_discoveries
--  2026-11-22  ·  PART 0 of 3  ·  STANDALONE and SAFE to apply immediately
--
--  The trigger nava_credit_discovery() pays +1 NAVA on every INSERT into
--  nava_discoveries, BEFORE the unique index is checked, and the insert policy is
--  open to the public anon key. Two consequences, both verified on a replica:
--    1. "INSERT ... ON CONFLICT DO NOTHING" replayed N times on ONE valid row
--       credits +N NAVA (the row is skipped, the balance update is not undone)
--    2. any text is accepted as a section: N invented sections = +N NAVA
--
--  This file closes both without changing what the current app does:
--    - the trigger refuses duplicates (same 23505 error a plain duplicate always gave)
--    - the trigger refuses sections that are not on the closed list
--    - no NAVA is minted once the season is over
--  The list below contains every section the app uses today, donor badges included.
--  It needs NO front-end or Edge Function change.
-- ═══════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS public.nava_discovery_sections (section text PRIMARY KEY);
ALTER TABLE public.nava_discovery_sections ADD COLUMN IF NOT EXISTS client_insertable boolean NOT NULL DEFAULT true;

-- client_insertable = false: only the server may record these (donor badges are proven by a payment)
INSERT INTO public.nava_discovery_sections (section, client_insertable) VALUES
  ('map', true), ('profile', true), ('stats', true), ('market', true),
  ('messages', true), ('referrals', true), ('welcome', true),
  ('donor_cafe', false), ('donor_dove', false), ('donor_arch', false)
ON CONFLICT (section) DO NOTHING;

ALTER TABLE public.nava_discovery_sections ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS nava_discovery_sections_read ON public.nava_discovery_sections;
CREATE POLICY nava_discovery_sections_read ON public.nava_discovery_sections
  FOR SELECT TO anon, authenticated USING (true);
REVOKE INSERT, UPDATE, DELETE ON public.nava_discovery_sections FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.nava_season_is_open() RETURNS boolean
LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.nava_season_config c
     WHERE c.active AND now() < c.season_start + c.season_days * interval '1 day')
$$;

CREATE OR REPLACE FUNCTION public.nava_credit_discovery() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.nava_discovery_sections s WHERE s.section = NEW.section) THEN
    RAISE EXCEPTION 'unknown discovery section' USING ERRCODE = '23514';
  END IF;

  -- A duplicate must pay nothing. A BEFORE trigger runs even when the row is later skipped
  -- (ON CONFLICT DO NOTHING), so the check has to be here, not only in the unique index.
  IF EXISTS (SELECT 1 FROM public.nava_discoveries d
              WHERE d.user_uid = NEW.user_uid AND d.section = NEW.section) THEN
    RAISE EXCEPTION 'duplicate discovery' USING ERRCODE = '23505';
  END IF;

  IF NEW.rewarded_at IS NULL THEN
    IF public.nava_season_is_open() THEN
      INSERT INTO public.nava_token_balances (user_uid, balance, total_earned, updated_at)
      VALUES (NEW.user_uid, 1, 1, now())
      ON CONFLICT (user_uid) DO UPDATE
        SET balance      = public.nava_token_balances.balance + 1,
            total_earned = public.nava_token_balances.total_earned + 1,
            updated_at   = now();
    END IF;
    NEW.rewarded_at := now();
  END IF;
  RETURN NEW;
END;
$$;
