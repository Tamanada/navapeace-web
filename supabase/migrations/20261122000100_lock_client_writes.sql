-- ═══════════════════════════════════════════════════════════════════════════
--  NAVA PEACE · Lock client writes
--  2026-11-22  ·  PART 3 of 3  ·  BREAKING for old clients: apply LAST
--
--  Order of rollout:
--    0. apply 20261122000000_hotfix_discovery_mint.sql (standalone: it can go first and alone)
--    1. apply 20261122000010_server_owned_identity.sql
--    2. deploy the nava-action Edge Function (and the hardened existing ones)
--    3. deploy the front (nava-api.js, peace/profile/wallet/admin/splash/index, sw.js)
--    4. apply THIS file
--
--  After this file the browser (anon / authenticated) can no longer write votes,
--  identity rows, referrals, streak doves, wallets or moderation flags. Those go
--  through the nava-action Edge Function (verified Telegram identity) or admin RPCs.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── peace_votes: read-only for the browser ──────────────────────────────────
DROP POLICY IF EXISTS pv_insert_registered ON public.peace_votes;
DROP POLICY IF EXISTS pv_update_own        ON public.peace_votes;
DROP POLICY IF EXISTS peace_votes_insert_own ON public.peace_votes;
REVOKE INSERT, UPDATE, DELETE ON public.peace_votes FROM anon, authenticated;

-- ── user_telegram: the identity map is private (service_role only) ──────────
DROP POLICY IF EXISTS anon_upsert_telegram        ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_insert_tg     ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_select_open   ON public.user_telegram;
DROP POLICY IF EXISTS anon_update_telegram        ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_update_tg     ON public.user_telegram;
REVOKE ALL ON public.user_telegram FROM anon, authenticated;

-- ── referral_points: written by the server only, readable for the lists ─────
DROP POLICY IF EXISTS referral_points_insert_valid ON public.referral_points;
REVOKE INSERT, UPDATE, DELETE ON public.referral_points FROM anon, authenticated;

-- ── nava_streak_rewards: computed by the server, readable ───────────────────
DROP POLICY IF EXISTS anon_insert_streak_rewards ON public.nava_streak_rewards;
REVOKE INSERT, UPDATE, DELETE ON public.nava_streak_rewards FROM anon, authenticated;

-- ── nava_discoveries: only listed sections, only for registered users ───────
DROP POLICY IF EXISTS anon_insert_own_discovery ON public.nava_discoveries;
CREATE POLICY anon_insert_own_discovery ON public.nava_discoveries
  FOR INSERT TO anon
  WITH CHECK (
    public.nava_is_registered(user_uid)
    AND EXISTS (SELECT 1 FROM public.nava_discovery_sections s
                 WHERE s.section = nava_discoveries.section AND s.client_insertable)
  );
REVOKE UPDATE, DELETE ON public.nava_discoveries FROM anon, authenticated;

-- ── nava_donations: written by the bot webhook when Telegram confirms the payment ──
DO $$
BEGIN
  IF to_regclass('public.nava_donations') IS NOT NULL THEN
    DROP POLICY IF EXISTS anon_insert_own_donation ON public.nava_donations;
    REVOKE INSERT, UPDATE, DELETE ON public.nava_donations FROM anon, authenticated;
  END IF;
END $$;

-- ── user_tge_wallets: the airdrop destination is changed by the owner only ──
DROP POLICY IF EXISTS user_tge_wallets_insert ON public.user_tge_wallets;
DROP POLICY IF EXISTS user_tge_wallets_update ON public.user_tge_wallets;
DROP POLICY IF EXISTS user_tge_wallets_delete ON public.user_tge_wallets;
REVOKE INSERT, UPDATE, DELETE ON public.user_tge_wallets FROM anon, authenticated;

-- ── blocked_users: moderation goes through admin RPCs ───────────────────────
DROP POLICY IF EXISTS "Allow anon delete blocked_users" ON public.blocked_users;
DROP POLICY IF EXISTS "Allow anon insert blocked_users" ON public.blocked_users;
REVOKE INSERT, UPDATE, DELETE ON public.blocked_users FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.nava_block_user(caller_code text, target_uid text, block_reason text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE code = caller_code AND active = true) THEN
    RETURN '{"error":"unauthorized"}'::jsonb;
  END IF;
  IF target_uid IS NULL OR length(target_uid) < 4 THEN RETURN '{"error":"invalid_uid"}'::jsonb; END IF;
  DELETE FROM public.blocked_users WHERE user_uid = target_uid;
  INSERT INTO public.blocked_users (user_uid, reason, blocked_at, blocked_by)
  VALUES (target_uid, left(coalesce(block_reason, 'Blocked by admin'), 200), now(), 'admin');
  RETURN '{"ok":true}'::jsonb;
END; $$;

CREATE OR REPLACE FUNCTION public.nava_unblock_user(caller_code text, target_uid text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE code = caller_code AND active = true) THEN
    RETURN '{"error":"unauthorized"}'::jsonb;
  END IF;
  DELETE FROM public.blocked_users WHERE user_uid = target_uid;
  RETURN '{"ok":true}'::jsonb;
END; $$;

REVOKE ALL ON FUNCTION public.nava_block_user(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nava_unblock_user(text, text)     FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.nava_block_user(text, text, text) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.nava_unblock_user(text, text)     TO anon, authenticated, service_role;

-- ── Admin tables that were readable by everyone ─────────────────────────────
DO $$
BEGIN
  IF to_regclass('public.admin_recovery') IS NOT NULL THEN
    ALTER TABLE public.admin_recovery ENABLE ROW LEVEL SECURITY;
    REVOKE ALL ON public.admin_recovery FROM anon, authenticated;
  END IF;
  IF to_regclass('public.admins') IS NOT NULL THEN
    DROP POLICY IF EXISTS admins_select_all ON public.admins;
    REVOKE ALL ON public.admins FROM anon, authenticated;
  END IF;
END $$;

-- ── Legacy gamification functions nobody calls, executable by anyone ────────
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT p.oid::regprocedure AS sig
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname = 'public' AND p.proname IN ('record_daily_action', 'update_badge_level')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', r.sig);
  END LOOP;
END $$;

-- ── Hygiene: privileges the REST API never needs ────────────────────────────
REVOKE TRUNCATE, REFERENCES, TRIGGER ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
