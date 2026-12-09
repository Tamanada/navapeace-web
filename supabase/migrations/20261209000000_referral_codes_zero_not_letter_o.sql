-- Referral codes: the digit zero replaces the letter O everywhere, so what people read and type
-- is what is stored. The server already compared both as equal (code_key); this removes the confusion.
-- Applied to production on 2026-12-09 (migration "referral_codes_zero_not_letter_o").
-- Rollback values (before): OD3DZKV8, 7WTHL0O7, H52K7Z2O (all other rows only had the O replaced by 0).
-- New codes never contain O: nava_new_code() draws from 23456789ABCDEFGHJKLMNPQRSTUVWXYZ.
UPDATE public.nava_user_codes SET referral_code = replace(referral_code, 'O', '0') WHERE referral_code LIKE '%O%';
UPDATE public.referral_points SET referral_code = replace(referral_code, 'O', '0') WHERE referral_code LIKE '%O%';
UPDATE public.peace_votes     SET referral_code = replace(referral_code, 'O', '0') WHERE referral_code LIKE '%O%';
UPDATE public.peace_votes     SET referred_by   = replace(referred_by,   'O', '0') WHERE referred_by   LIKE '%O%';
