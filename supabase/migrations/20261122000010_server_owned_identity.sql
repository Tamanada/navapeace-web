-- ═══════════════════════════════════════════════════════════════════════════
--  NAVA PEACE · Server-owned identity, referrals and streak doves
--  2026-11-22  ·  PART 1 of 3  ·  ADDITIVE: safe to apply before the app changes
--
--  Problem (audit 2026-11-22): the database trusted the browser for identity.
--  Any holder of the public anon key could create users, forge referrals,
--  backdate votes, mint NAVA through nava_discoveries and rewrite user_telegram.
--
--  This part adds everything the server needs to own those decisions:
--    1. user_telegram.telegram_id becomes UNIQUE (one Telegram account = one user)
--    2. nava_user_codes: one referral code per user, issued by the server
--    3. referral_points: ONE referrer per user
--    4. (discovery list and trigger: see 20261122000000_hotfix_discovery_mint.sql)
--    5. streak doves computed by the server (nava_award_streak)
--    6. SECURITY DEFINER functions called only by the nava-action Edge Function:
--       nava_register_vote, nava_set_referrer, nava_update_profile, nava_set_tge_wallet, nava_clear_tge_wallet
--    7. reward functions read the code from nava_user_codes, season end is enforced
--
--  Requires 20261122000000_hotfix_discovery_mint.sql (nava_season_is_open).
--  PART 3 (20261122000100_lock_client_writes.sql) removes the browser's write
--  access. Apply it LAST, after the Edge Function and the front are deployed.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── 1. One Telegram account = one user ──────────────────────────────────────
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.user_telegram GROUP BY telegram_id HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'user_telegram has duplicate telegram_id rows: resolve them manually before applying this migration';
  END IF;
END $$;

ALTER TABLE public.user_telegram
  DROP CONSTRAINT IF EXISTS user_telegram_telegram_id_key;
ALTER TABLE public.user_telegram
  ADD CONSTRAINT user_telegram_telegram_id_key UNIQUE (telegram_id);

-- ── 2. Referral codes owned by the server ───────────────────────────────────
-- code_key folds the O/0 confusion: two codes that differ only by O vs 0 cannot coexist.
CREATE TABLE IF NOT EXISTS public.nava_user_codes (
  user_uid      text PRIMARY KEY,
  referral_code text NOT NULL,
  code_key      text GENERATED ALWAYS AS (translate(upper(referral_code), 'O', '0')) STORED,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT nava_user_codes_code_key_unique UNIQUE (code_key),
  CONSTRAINT nava_user_codes_format CHECK (referral_code ~ '^[A-Z0-9]{6,12}$')
);
ALTER TABLE public.nava_user_codes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.nava_user_codes FROM PUBLIC, anon, authenticated;
-- no policy on purpose: only service_role and SECURITY DEFINER functions touch it

-- Backfill from existing votes. If two users share a code (forged), the earliest keeps it.
WITH first_code AS (
  SELECT DISTINCT ON (user_uid) user_uid, upper(referral_code) AS code, created_at
    FROM public.peace_votes
   WHERE referral_code ~ '^[A-Za-z0-9]{6,12}$'
   ORDER BY user_uid, created_at ASC
), ranked AS (
  SELECT user_uid, code,
         row_number() OVER (PARTITION BY translate(code, 'O', '0') ORDER BY created_at, user_uid) AS rn
    FROM first_code
)
INSERT INTO public.nava_user_codes (user_uid, referral_code)
SELECT user_uid, code FROM ranked WHERE rn = 1
ON CONFLICT DO NOTHING;

-- Make the denormalised column on peace_votes agree with the authority
UPDATE public.peace_votes pv
   SET referral_code = c.referral_code
  FROM public.nava_user_codes c
 WHERE c.user_uid = pv.user_uid
   AND pv.referral_code IS DISTINCT FROM c.referral_code;

UPDATE public.peace_votes pv
   SET referral_code = NULL
 WHERE pv.referral_code IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM public.nava_user_codes c WHERE c.user_uid = pv.user_uid);

-- ── 3. One referrer per user ────────────────────────────────────────────────
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.referral_points WHERE user_uid IS NOT NULL
              GROUP BY user_uid HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'referral_points has users credited to several referrers: review manually before applying';
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS referral_points_one_referrer_per_user
  ON public.referral_points (user_uid) WHERE user_uid IS NOT NULL;

-- ── 4. Discovery sections, season helper and the discovery trigger ───────────
-- They live in 20261122000000_hotfix_discovery_mint.sql (apply that file first).

-- ── 5. Streak doves computed by the server ──────────────────────────────────
-- Only these four rows can exist. NOT VALID: legacy rows are left alone, new rows are checked.
ALTER TABLE public.nava_streak_rewards DROP CONSTRAINT IF EXISTS nava_streak_rewards_valid;
ALTER TABLE public.nava_streak_rewards
  ADD CONSTRAINT nava_streak_rewards_valid CHECK (
       (streak_days = 7  AND doves_awarded = 2)
    OR (streak_days = 14 AND doves_awarded = 5)
    OR (streak_days = 21 AND doves_awarded = 8)
    OR (streak_days = 28 AND doves_awarded = 10)) NOT VALID;

CREATE OR REPLACE FUNCTION public.nava_award_streak(p_uid text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_best integer; v_new integer := 0; v_n integer; m record;
BEGIN
  -- longest run of consecutive UTC days ever reached (the profile page awards on best-ever)
  WITH d AS (
    SELECT DISTINCT (created_at AT TIME ZONE 'UTC')::date AS day FROM public.peace_votes WHERE user_uid = p_uid
  ), g AS (
    SELECT day, day - (row_number() OVER (ORDER BY day))::int AS grp FROM d
  )
  SELECT COALESCE(max(len), 0) INTO v_best FROM (SELECT count(*) AS len FROM g GROUP BY grp) r;

  FOR m IN SELECT * FROM (VALUES (7, 2), (14, 5), (21, 8), (28, 10)) AS t(days, doves) LOOP
    IF v_best >= m.days THEN
      INSERT INTO public.nava_streak_rewards (user_uid, streak_days, doves_awarded)
      VALUES (p_uid, m.days, m.doves) ON CONFLICT (user_uid, streak_days) DO NOTHING;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      v_new := v_new + v_n;
    END IF;
  END LOOP;
  RETURN v_new;
END;
$$;

-- ── 6. Server-side actions (called by the nava-action Edge Function only) ───
CREATE OR REPLACE FUNCTION public.nava_new_code() RETURNS text
LANGUAGE plpgsql VOLATILE SET search_path = public AS $$
DECLARE
  v_alpha constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';  -- no 0, O, 1, I
  v_code text; i integer; n integer := 0;
BEGIN
  LOOP
    v_code := '';
    FOR i IN 1..8 LOOP
      v_code := v_code || substr(v_alpha, 1 + floor(random() * 32)::int, 1);
    END LOOP;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.nava_user_codes WHERE code_key = translate(v_code, 'O', '0'));
    n := n + 1;
    IF n > 50 THEN RAISE EXCEPTION 'could not allocate a referral code'; END IF;
  END LOOP;
  RETURN v_code;
END;
$$;

-- Credit a referrer. Returns a status string; inserts at most one row per referred user.
CREATE OR REPLACE FUNCTION public.nava_credit_referral(p_uid text, p_code text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_key text; v_ref_uid text; v_ref_code text; v_first timestamptz;
BEGIN
  v_key := translate(upper(btrim(coalesce(p_code, ''))), 'O', '0');
  IF v_key !~ '^[A-Z0-9]{4,12}$' THEN RETURN 'invalid_code'; END IF;

  SELECT user_uid, referral_code INTO v_ref_uid, v_ref_code
    FROM public.nava_user_codes WHERE code_key = v_key;
  IF v_ref_uid IS NULL THEN RETURN 'unknown_code'; END IF;
  IF v_ref_uid = p_uid THEN RETURN 'self_referral'; END IF;
  IF EXISTS (SELECT 1 FROM public.referral_points WHERE user_uid = p_uid) THEN RETURN 'already_referred'; END IF;

  -- no two-account loops: the referrer must not itself have been referred by this user
  IF EXISTS (SELECT 1 FROM public.referral_points rp
              JOIN public.nava_user_codes c ON c.referral_code = rp.referral_code
             WHERE rp.user_uid = v_ref_uid AND c.user_uid = p_uid) THEN
    RETURN 'mutual_referral';
  END IF;

  -- a referrer can only be attached during the first 7 days of the account
  SELECT min(created_at) INTO v_first FROM public.peace_votes WHERE user_uid = p_uid;
  IF v_first IS NOT NULL AND v_first < now() - interval '7 days' THEN RETURN 'too_late'; END IF;

  INSERT INTO public.referral_points (referral_code, user_uid) VALUES (v_ref_code, p_uid)
  ON CONFLICT DO NOTHING;
  RETURN 'credited';
END;
$$;

-- The daily action: identity row, code, vote, referral, streak. uid comes from the verified Telegram id.
CREATE OR REPLACE FUNCTION public.nava_register_vote(
  p_telegram_id   bigint,
  p_country       text,
  p_age           integer,
  p_gender        text,
  p_proposed_code text,
  p_referred_by   text,
  p_ts            timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_uid     text := 'tg_' || p_telegram_id::text;
  v_country text; v_age integer; v_gender text;
  v_code    text; v_when timestamptz; v_vote_id uuid;
  v_status  text := NULL; v_referrer text;
BEGIN
  IF p_telegram_id IS NULL OR p_telegram_id <= 0 THEN RAISE EXCEPTION 'invalid telegram id'; END IF;

  -- free text fields: keep the existing free-form values, just bound and clean them
  v_country := left(btrim(regexp_replace(coalesce(p_country, ''), '[[:cntrl:]]', '', 'g')), 60);
  IF char_length(v_country) < 2 THEN v_country := 'XX'; END IF;
  v_gender := nullif(left(btrim(regexp_replace(coalesce(p_gender, ''), '[[:cntrl:]]', '', 'g')), 30), '');
  v_age    := CASE WHEN p_age BETWEEN 5 AND 120 THEN p_age ELSE NULL END;

  -- identity row (verified id only)
  INSERT INTO public.user_telegram (user_uid, telegram_id, updated_at)
  VALUES (v_uid, p_telegram_id::text, now())
  ON CONFLICT (user_uid) DO UPDATE SET telegram_id = EXCLUDED.telegram_id, updated_at = now();

  -- referral code: keep, else accept the proposed one if free, else issue a new one
  SELECT referral_code INTO v_code FROM public.nava_user_codes WHERE user_uid = v_uid;
  IF v_code IS NULL THEN
    v_code := nullif(upper(btrim(coalesce(p_proposed_code, ''))), '');
    IF v_code IS NULL OR v_code !~ '^[A-Z0-9]{6,12}$'
       OR EXISTS (SELECT 1 FROM public.nava_user_codes WHERE code_key = translate(v_code, 'O', '0')) THEN
      v_code := public.nava_new_code();
    END IF;
    BEGIN
      INSERT INTO public.nava_user_codes (user_uid, referral_code) VALUES (v_uid, v_code);
    EXCEPTION WHEN unique_violation THEN
      SELECT referral_code INTO v_code FROM public.nava_user_codes WHERE user_uid = v_uid;
      IF v_code IS NULL THEN
        v_code := public.nava_new_code();
        INSERT INTO public.nava_user_codes (user_uid, referral_code) VALUES (v_uid, v_code);
      END IF;
    END;
    UPDATE public.peace_votes SET referral_code = v_code
     WHERE user_uid = v_uid AND referral_code IS DISTINCT FROM v_code;
  END IF;

  -- the vote date: now(), except an offline vote from the last 36 hours may keep its timestamp
  v_when := now();
  IF p_ts IS NOT NULL AND p_ts <= now() + interval '5 minutes' AND p_ts >= now() - interval '36 hours' THEN
    v_when := least(p_ts, now());
  END IF;

  -- referral (rules inside nava_credit_referral)
  IF p_referred_by IS NOT NULL AND btrim(p_referred_by) <> ''
     AND NOT EXISTS (SELECT 1 FROM public.referral_points WHERE user_uid = v_uid) THEN
    v_status := public.nava_credit_referral(v_uid, p_referred_by);
  END IF;
  SELECT referral_code INTO v_referrer FROM public.referral_points WHERE user_uid = v_uid;

  INSERT INTO public.peace_votes (country, age, gender, user_uid, referral_code, referred_by, source, created_at)
  VALUES (v_country, v_age, v_gender, v_uid, v_code, v_referrer, 'telegram', v_when)
  ON CONFLICT DO NOTHING
  RETURNING id INTO v_vote_id;

  IF v_vote_id IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'already_voted', true, 'ref_code', v_code, 'referral_status', v_status);
  END IF;

  PERFORM public.nava_award_streak(v_uid);
  RETURN jsonb_build_object('ok', true, 'already_voted', false, 'ref_code', v_code,
                            'referral_status', v_status, 'voted_at', v_when);
END;
$$;

-- Attach a referrer after the fact (the "Referred by a friend?" box in the profile)
CREATE OR REPLACE FUNCTION public.nava_set_referrer(p_telegram_id bigint, p_code text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid text := 'tg_' || p_telegram_id::text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.peace_votes WHERE user_uid = v_uid) THEN
    RETURN jsonb_build_object('status', 'not_registered');
  END IF;
  RETURN jsonb_build_object('status', public.nava_credit_referral(v_uid, p_code));
END;
$$;

-- TGE wallet (airdrop destination): only the verified owner can change it
CREATE OR REPLACE FUNCTION public.nava_set_tge_wallet(p_telegram_id bigint, p_address text, p_type text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid text := 'tg_' || p_telegram_id::text; v_type text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.peace_votes WHERE user_uid = v_uid) THEN
    RETURN jsonb_build_object('status', 'not_registered');
  END IF;
  IF p_address IS NULL OR p_address !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$' THEN
    RETURN jsonb_build_object('status', 'invalid_address');
  END IF;
  v_type := lower(left(btrim(coalesce(p_type, 'self_custody')), 30));
  IF v_type !~ '^[a-z0-9 _-]{1,30}$' THEN v_type := 'self_custody'; END IF;
  INSERT INTO public.user_tge_wallets (user_uid, sol_address, wallet_type, linked_at, updated_at)
  VALUES (v_uid, p_address, v_type, now(), now())
  ON CONFLICT (user_uid) DO UPDATE SET sol_address = EXCLUDED.sol_address, wallet_type = EXCLUDED.wallet_type, updated_at = now();
  RETURN jsonb_build_object('status', 'ok');
END;
$$;

CREATE OR REPLACE FUNCTION public.nava_clear_tge_wallet(p_telegram_id bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  DELETE FROM public.user_tge_wallets WHERE user_uid = 'tg_' || p_telegram_id::text;
  RETURN jsonb_build_object('status', 'ok');
END;
$$;

-- Profile edit (country, age, gender): applied to all of the user's own votes, values bounded
CREATE OR REPLACE FUNCTION public.nava_update_profile(p_telegram_id bigint, p_country text, p_age integer, p_gender text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid text := 'tg_' || p_telegram_id::text; v_country text; v_age integer; v_gender text; v_n integer;
BEGIN
  v_country := nullif(left(btrim(regexp_replace(coalesce(p_country, ''), '[[:cntrl:]]', '', 'g')), 60), '');
  IF v_country IS NOT NULL AND char_length(v_country) < 2 THEN v_country := NULL; END IF;
  v_gender := nullif(left(btrim(regexp_replace(coalesce(p_gender, ''), '[[:cntrl:]]', '', 'g')), 30), '');
  v_age    := CASE WHEN p_age BETWEEN 5 AND 120 THEN p_age ELSE NULL END;
  UPDATE public.peace_votes
     SET country = coalesce(v_country, country), age = coalesce(v_age, age), gender = coalesce(v_gender, gender)
   WHERE user_uid = v_uid;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN jsonb_build_object('status', CASE WHEN v_n > 0 THEN 'ok' ELSE 'not_registered' END, 'rows', v_n);
END;
$$;

REVOKE ALL ON FUNCTION public.nava_new_code()                              FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_credit_referral(text, text)             FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_award_streak(text)                      FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_register_vote(bigint, text, integer, text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_set_referrer(bigint, text)              FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_set_tge_wallet(bigint, text, text)      FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nava_clear_tge_wallet(bigint)                FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nava_register_vote(bigint, text, integer, text, text, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.nava_set_referrer(bigint, text)           TO service_role;
GRANT EXECUTE ON FUNCTION public.nava_set_tge_wallet(bigint, text, text)   TO service_role;
GRANT EXECUTE ON FUNCTION public.nava_clear_tge_wallet(bigint)             TO service_role;
REVOKE ALL ON FUNCTION public.nava_update_profile(bigint, text, integer, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nava_update_profile(bigint, text, integer, text) TO service_role;
-- ── 7. Rewards: read the code from the authority, stop at the end of the season ──
CREATE OR REPLACE FUNCTION public.nava_compute_reward(p_uid text)
 RETURNS TABLE(phase integer, base_reward numeric, streak_bonus numeric, referral_bonus numeric, nft_slots integer, total_reward numeric, already_claimed boolean)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE
  v_config RECORD; v_days_elapsed INTEGER; v_phase INTEGER; v_base NUMERIC; v_streak INTEGER; v_streak_bonus NUMERIC;
  v_ref_code TEXT; v_ref_count INTEGER; v_ref_bonus NUMERIC; v_nft_slots INTEGER := 1;
  v_today DATE := (NOW() AT TIME ZONE 'UTC')::DATE; v_claimed BOOLEAN;
BEGIN
  SELECT * INTO v_config FROM nava_season_config WHERE active = true LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'No active season configured'; END IF;
  SELECT EXISTS(SELECT 1 FROM nava_daily_claims WHERE user_uid = p_uid AND claim_date = v_today) INTO v_claimed;
  v_days_elapsed := GREATEST(0, (v_today - v_config.season_start::DATE));
  v_phase        := LEAST(v_days_elapsed / 30, 5);
  v_base         := v_config.base_reward / POWER(2, v_phase);
  SELECT COALESCE((SELECT COUNT(DISTINCT pv.created_at::DATE) FROM peace_votes pv WHERE pv.user_uid = p_uid AND pv.created_at >= NOW() - INTERVAL '30 days'), 0) INTO v_streak;
  v_streak_bonus := CASE WHEN v_streak >= 28 THEN 10 WHEN v_streak >= 21 THEN 8 WHEN v_streak >= 14 THEN 5 WHEN v_streak >= 7 THEN 2 ELSE 0 END;
  -- the referral code now comes from nava_user_codes (server-owned), not from a column the client wrote
  SELECT referral_code INTO v_ref_code FROM nava_user_codes WHERE user_uid = p_uid;
  IF v_ref_code IS NOT NULL THEN
    SELECT COUNT(DISTINCT rp.user_uid) INTO v_ref_count FROM referral_points rp JOIN peace_votes pv ON pv.user_uid = rp.user_uid
    WHERE rp.referral_code = v_ref_code AND pv.created_at >= NOW() - INTERVAL '48 hours';
    v_ref_bonus := COALESCE(v_ref_count, 0) * 1.0;
  ELSE v_ref_bonus := 0; END IF;
  SELECT COALESCE(MAX(CASE badge_code WHEN 'PEACE_POWER' THEN 10 WHEN 'ANGEL_OF_PEACE' THEN 8 WHEN 'PEACE_LEGEND' THEN 6 WHEN 'PEACE_ILLUMINATOR' THEN 5
      WHEN 'PEACE_GUIDE' THEN 4 WHEN 'PEACE_GUARDIAN' THEN 3 WHEN 'PEACE_GARDENER' THEN 2 ELSE 1 END), 1) INTO v_nft_slots FROM user_badges WHERE user_uid = p_uid;
  RETURN QUERY SELECT (v_phase + 1)::INTEGER, v_base, v_streak_bonus, v_ref_bonus, v_nft_slots, (v_base + v_streak_bonus + v_ref_bonus) * v_nft_slots, v_claimed;
END; $function$;

CREATE OR REPLACE FUNCTION public.nava_execute_claim(p_uid text)
 RETURNS TABLE(success boolean, total_reward numeric, new_balance numeric, phase integer, message text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE v_reward RECORD; v_new_balance NUMERIC; v_today DATE := (NOW() AT TIME ZONE 'UTC')::DATE;
BEGIN
  -- season over (season_days elapsed): nothing more is minted. Extend by raising season_days in nava_season_config.
  IF EXISTS (SELECT 1 FROM nava_season_config WHERE active = true) AND NOT nava_season_is_open() THEN
    SELECT balance INTO v_new_balance FROM nava_token_balances WHERE user_uid = p_uid;
    RETURN QUERY SELECT false, 0::NUMERIC, COALESCE(v_new_balance, 0::NUMERIC), 6, 'Season ended'::TEXT; RETURN;
  END IF;
  SELECT * INTO v_reward FROM nava_compute_reward(p_uid);
  IF v_reward.already_claimed THEN
    SELECT balance INTO v_new_balance FROM nava_token_balances WHERE user_uid = p_uid;
    RETURN QUERY SELECT false, 0::NUMERIC, COALESCE(v_new_balance,0::NUMERIC), v_reward.phase, 'Already claimed today'::TEXT; RETURN;
  END IF;
  INSERT INTO nava_daily_claims (user_uid,claim_date,phase,base_reward,streak_bonus,referral_bonus,nft_slots,total_reward)
    VALUES (p_uid,v_today,v_reward.phase,v_reward.base_reward,v_reward.streak_bonus,v_reward.referral_bonus,v_reward.nft_slots,v_reward.total_reward)
    ON CONFLICT (user_uid,claim_date) DO NOTHING;
  IF NOT FOUND THEN
    SELECT balance INTO v_new_balance FROM nava_token_balances WHERE user_uid = p_uid;
    RETURN QUERY SELECT false, 0::NUMERIC, COALESCE(v_new_balance,0::NUMERIC), v_reward.phase, 'Already claimed today'::TEXT; RETURN;
  END IF;
  INSERT INTO nava_token_balances (user_uid,balance,total_earned,updated_at) VALUES (p_uid,v_reward.total_reward,v_reward.total_reward,NOW())
    ON CONFLICT (user_uid) DO UPDATE SET balance=nava_token_balances.balance+EXCLUDED.balance, total_earned=nava_token_balances.total_earned+EXCLUDED.total_earned, updated_at=NOW();
  SELECT balance INTO v_new_balance FROM nava_token_balances WHERE user_uid = p_uid;
  RETURN QUERY SELECT true, v_reward.total_reward, v_new_balance, v_reward.phase, 'Claim successful'::TEXT;
END; $function$;

CREATE OR REPLACE FUNCTION public.nava_claim_referral_rewards(p_uid text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE
  v_thresholds JSONB := '[{"code":"PEACE_GARDENER","refs_needed":100,"free_quota":80000},{"code":"PEACE_GUARDIAN","refs_needed":250,"free_quota":48000},{"code":"PEACE_GUIDE","refs_needed":500,"free_quota":32000},{"code":"PEACE_ILLUMINATOR","refs_needed":1000,"free_quota":16000},{"code":"PEACE_LEGEND","refs_needed":2500,"free_quota":6400},{"code":"ANGEL_OF_PEACE","refs_needed":5000,"free_quota":3200},{"code":"PEACE_POWER","refs_needed":10000,"free_quota":1600}]'::jsonb;
  v_real_ref_code TEXT; v_ref_count BIGINT; v_claimed TEXT[] := ARRAY[]::TEXT[]; v_skipped TEXT[] := ARRAY[]::TEXT[];
  v_tier JSONB; v_code TEXT; v_refs_needed INT; v_free_quota INT; v_inserted INT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_telegram WHERE user_uid = p_uid) THEN RETURN jsonb_build_object('error', 'invalid_uid'); END IF;
  SELECT referral_code INTO v_real_ref_code FROM public.nava_user_codes WHERE user_uid = p_uid;
  IF v_real_ref_code IS NULL THEN RETURN jsonb_build_object('error', 'no_ref_code', 'claimed', '[]'::jsonb, 'ref_count', 0); END IF;
  SELECT COUNT(*) INTO v_ref_count FROM public.referral_points WHERE referral_code = v_real_ref_code;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(v_thresholds) LOOP
    v_code := v_tier->>'code'; v_refs_needed := (v_tier->>'refs_needed')::INT; v_free_quota := (v_tier->>'free_quota')::INT;
    CONTINUE WHEN v_ref_count < v_refs_needed;
    CONTINUE WHEN EXISTS (SELECT 1 FROM public.nft_referral_claims WHERE user_uid = p_uid AND tier_code = v_code);
    CONTINUE WHEN EXISTS (SELECT 1 FROM public.user_badges WHERE user_uid = p_uid AND badge_code = v_code);
    WITH ins AS (INSERT INTO public.nft_referral_claims (user_uid, tier_code, ref_count, refs_needed, claimed_at)
      SELECT p_uid, v_code, v_ref_count, v_refs_needed, NOW()
      WHERE (SELECT COUNT(*) FROM public.nft_referral_claims WHERE tier_code = v_code) < v_free_quota
      ON CONFLICT (user_uid, tier_code) DO NOTHING RETURNING tier_code)
    SELECT COUNT(*) INTO v_inserted FROM ins;
    IF v_inserted > 0 THEN INSERT INTO public.user_badges (user_uid, badge_code) VALUES (p_uid, v_code) ON CONFLICT (user_uid, badge_code) DO NOTHING; v_claimed := v_claimed || v_code;
    ELSE v_skipped := v_skipped || v_code; END IF;
  END LOOP;
  RETURN jsonb_build_object('claimed', to_jsonb(v_claimed), 'skipped', to_jsonb(v_skipped), 'ref_count', v_ref_count, 'ref_code', v_real_ref_code);
END; $function$;

-- ── Backfill streak doves for existing users (idempotent) ───────────────────
SELECT public.nava_award_streak(u.user_uid) FROM (SELECT DISTINCT user_uid FROM public.peace_votes) u;
