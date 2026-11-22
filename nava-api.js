/* ══════════════════════════════════════════════════════════════════════════
   NAVA PEACE · signed calls to the nava-action Edge Function

   Votes, referrals and wallet changes are no longer written by the browser.
   Each call carries the Telegram initData (signed by Telegram); the server
   checks the signature and takes the user identity from it, never from us.

   Usage:  NAVA_API.vote({...})  NAVA_API.setReferrer(code)  NAVA_API.updateProfile({...})
           NAVA_API.setWallet(address, type)  NAVA_API.clearWallet()
   Every call resolves to { ok, status, data, reason? } and never throws.
   Requires supabase_config.js (SUPABASE_URL, SUPABASE_ANON_KEY) to be loaded first.
   ══════════════════════════════════════════════════════════════════════════ */
(function () {
  'use strict';

  function endpoint() {
    return (typeof SUPABASE_URL !== 'undefined' ? SUPABASE_URL : '') + '/functions/v1/nava-action';
  }

  function initData() {
    try {
      return (window.Telegram && window.Telegram.WebApp && window.Telegram.WebApp.initData) || '';
    } catch (e) {
      return '';
    }
  }

  async function call(action, payload) {
    var signed = initData();
    if (!signed) return { ok: false, status: 0, reason: 'no_telegram', data: null };
    try {
      var res = await fetch(endpoint(), {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          apikey: typeof SUPABASE_ANON_KEY !== 'undefined' ? SUPABASE_ANON_KEY : '',
          Authorization: 'Bearer ' + (typeof SUPABASE_ANON_KEY !== 'undefined' ? SUPABASE_ANON_KEY : '')
        },
        body: JSON.stringify(Object.assign({}, payload || {}, { action: action, initData: signed }))
      });
      var data = null;
      try { data = await res.json(); } catch (e) { /* empty or non-JSON body */ }
      return { ok: res.ok, status: res.status, data: data };
    } catch (e) {
      return { ok: false, status: 0, reason: 'network', data: null };
    }
  }

  window.NAVA_API = {
    vote:        function (p)             { return call('vote', p); },
    setReferrer: function (code)          { return call('set_referrer', { code: code }); },
    updateProfile: function (p)           { return call('update_profile', p); },
    setWallet:   function (address, type) { return call('set_wallet', { address: address, type: type }); },
    clearWallet: function ()              { return call('clear_wallet', {}); },
    _call: call
  };
})();
