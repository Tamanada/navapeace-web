-- ═══════════════════════════════════════════════════════════════════════════
--  EMERGENCY ROLLBACK of 20261122000100_lock_client_writes.sql
--
--  NOT a migration (it lives outside supabase/migrations on purpose).
--  Run it by hand only if the lock breaks something you cannot fix quickly.
--
--  WARNING: this re-opens the browser's write access to votes, identity rows,
--  referrals, streak doves, wallets, moderation flags and donations. Anyone with the
--  public anon key can then forge them again (see the 2026-11-22 audit). Re-apply
--  the lock migration as soon as the cause is fixed.
--
--  It restores the policies and grants exactly as they were in production on
--  2026-11-21. It does NOT undo the hardening of admin_recovery / admins / legacy
--  functions, which nothing in the app depends on.
-- ═══════════════════════════════════════════════════════════════════════════

-- peace_votes
DROP POLICY IF EXISTS pv_insert_registered ON public.peace_votes;
CREATE POLICY pv_insert_registered ON public.peace_votes FOR INSERT TO anon
  WITH CHECK (public.nava_is_registered(user_uid)
              OR (((user_uid ~~ 'tg_%') OR (user_uid ~~ 'u_%')) AND (length(user_uid) >= 10)));
DROP POLICY IF EXISTS pv_update_own ON public.peace_votes;
CREATE POLICY pv_update_own ON public.peace_votes FOR UPDATE TO anon
  USING (public.nava_is_registered(user_uid)) WITH CHECK (public.nava_is_registered(user_uid));
GRANT INSERT, UPDATE ON public.peace_votes TO anon, authenticated;

-- user_telegram
DROP POLICY IF EXISTS anon_upsert_telegram      ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_insert_tg   ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_select_open ON public.user_telegram;
DROP POLICY IF EXISTS anon_update_telegram      ON public.user_telegram;
DROP POLICY IF EXISTS user_telegram_update_tg   ON public.user_telegram;
CREATE POLICY anon_upsert_telegram      ON public.user_telegram FOR INSERT TO anon, authenticated WITH CHECK (true);
CREATE POLICY user_telegram_insert_tg   ON public.user_telegram FOR INSERT TO anon WITH CHECK ((user_uid ~~ 'tg_%') AND (length(user_uid) >= 10));
CREATE POLICY user_telegram_select_open ON public.user_telegram FOR SELECT TO anon USING (true);
CREATE POLICY anon_update_telegram      ON public.user_telegram FOR UPDATE TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY user_telegram_update_tg   ON public.user_telegram FOR UPDATE TO anon USING (user_uid ~~ 'tg_%') WITH CHECK (user_uid ~~ 'tg_%');
GRANT ALL ON public.user_telegram TO anon, authenticated;

-- referral_points (production version, without the self-referral block)
DROP POLICY IF EXISTS referral_points_insert_valid ON public.referral_points;
CREATE POLICY referral_points_insert_valid ON public.referral_points FOR INSERT TO anon, authenticated
  WITH CHECK (public.nava_is_registered(user_uid)
              AND (EXISTS (SELECT 1 FROM public.peace_votes WHERE peace_votes.referral_code = referral_points.referral_code)));
GRANT INSERT ON public.referral_points TO anon, authenticated;

-- nava_streak_rewards
DROP POLICY IF EXISTS anon_insert_streak_rewards ON public.nava_streak_rewards;
CREATE POLICY anon_insert_streak_rewards ON public.nava_streak_rewards FOR INSERT TO public WITH CHECK (true);
GRANT INSERT ON public.nava_streak_rewards TO anon, authenticated;

-- nava_discoveries (the hotfix trigger keeps refusing duplicates and unknown sections)
DROP POLICY IF EXISTS anon_insert_own_discovery ON public.nava_discoveries;
CREATE POLICY anon_insert_own_discovery ON public.nava_discoveries FOR INSERT TO anon WITH CHECK (true);

-- user_tge_wallets
DROP POLICY IF EXISTS user_tge_wallets_insert ON public.user_tge_wallets;
DROP POLICY IF EXISTS user_tge_wallets_update ON public.user_tge_wallets;
DROP POLICY IF EXISTS user_tge_wallets_delete ON public.user_tge_wallets;
CREATE POLICY user_tge_wallets_insert ON public.user_tge_wallets FOR INSERT TO anon, authenticated WITH CHECK (public.nava_is_registered(user_uid));
CREATE POLICY user_tge_wallets_update ON public.user_tge_wallets FOR UPDATE TO anon, authenticated USING (public.nava_is_registered(user_uid));
CREATE POLICY user_tge_wallets_delete ON public.user_tge_wallets FOR DELETE TO anon, authenticated USING (public.nava_is_registered(user_uid));
GRANT INSERT, UPDATE, DELETE ON public.user_tge_wallets TO anon, authenticated;

-- blocked_users
DROP POLICY IF EXISTS "Allow anon delete blocked_users" ON public.blocked_users;
DROP POLICY IF EXISTS "Allow anon insert blocked_users" ON public.blocked_users;
CREATE POLICY "Allow anon delete blocked_users" ON public.blocked_users FOR DELETE TO public USING (true);
CREATE POLICY "Allow anon insert blocked_users" ON public.blocked_users FOR INSERT TO public WITH CHECK (true);
GRANT INSERT, DELETE ON public.blocked_users TO anon, authenticated;

-- nava_donations
DO $$
BEGIN
  IF to_regclass('public.nava_donations') IS NOT NULL THEN
    DROP POLICY IF EXISTS anon_insert_own_donation ON public.nava_donations;
    CREATE POLICY anon_insert_own_donation ON public.nava_donations FOR INSERT TO anon WITH CHECK (true);
    GRANT INSERT ON public.nava_donations TO anon, authenticated;
  END IF;
END $$;
