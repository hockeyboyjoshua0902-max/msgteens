// Vercel function: sends the emails the database has queued in email_outbox
// (parent approvals, "you were added to a story", consent withdrawn).
// Pages call it (POST /api/send-emails) right after doing something that
// queues an email, and vercel.json runs it once a day as a backup. Anyone may
// call it: it only sends what's already queued.
//
// Vercel environment variables (server-side only; build-config.js never
// copies these into config.js):
//   EMAIL_WORKER_SECRET  same value as app_settings.email_worker_secret (see README)
//   RESEND_API_KEY       from resend.com
//   EMAIL_FROM           e.g. "MSG Teens <hello@msgteens.com>" (a domain verified in Resend)
//   SITE_URL             e.g. https://www.msgteens.com (used for links in emails)
// plus the SUPABASE_URL / SUPABASE_PUBLISHABLE_KEY the site already uses.
const env = process.env;
const supabaseUrl = (env.SUPABASE_URL || env.NEXT_PUBLIC_SUPABASE_URL || '').trim();
const supabaseKey = (env.SUPABASE_PUBLISHABLE_KEY || env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY ||
  env.SUPABASE_ANON_KEY || env.NEXT_PUBLIC_SUPABASE_ANON_KEY || '').trim();
const secret = env.EMAIL_WORKER_SECRET;
const site = (env.SITE_URL || (env.VERCEL_PROJECT_PRODUCTION_URL ? 'https://' + env.VERCEL_PROJECT_PRODUCTION_URL : '')).replace(/\/$/, '');

async function rpc(name, body) {
  const res = await fetch(supabaseUrl + '/rest/v1/rpc/' + name, {
    method: 'POST',
    headers: { apikey: supabaseKey, Authorization: 'Bearer ' + supabaseKey, 'Content-Type': 'application/json' },
    body: JSON.stringify(body)
  });
  const text = await res.text();
  if (!res.ok) throw new Error(name + ' failed: ' + res.status + ' ' + text);
  return text ? JSON.parse(text) : null;
}

const escapeHtml = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const formatDate = iso => new Date(iso).toLocaleDateString('en-US', { year: 'numeric', month: 'long', day: 'numeric' });

// Each email: subject, paragraphs and buttons. Names come from visitors, so
// they are escaped in the HTML version.
function compose(email) {
  const d = email.data || {};
  const name = d.teen_first_name || 'your teen';
  const about = 'MSG Teens (' + site + ') shares real stories of teenagers doing good in their community, '
    + 'to show adults the side of teens they rarely see. Teens under 18 need a parent or guardian\'s OK to take part.';
  if (email.kind === 'parent_approval') {
    const link = site + '/consent.html?t=' + encodeURIComponent(d.token);
    const what = d.kind === 'account' ? name + ' would like to join MSG Teens'
      : d.kind === 'research' ? name + ' submitted research to MSG Teens' + (d.item ? ': "' + d.item + '"' : '')
      : name + ' is in a story submitted to MSG Teens' + (d.item ? ' ("' + d.item + '")' : '');
    const ask = d.kind === 'account'
      ? 'With your approval, ' + name + ' can submit stories and research and earn points. We never show a teen\'s age, email or who submitted a story.'
      : 'Nothing is published until you approve it.' + (d.includes_photo ? ' There is also a photo; you can approve the story with or without it.' : '');
    return {
      subject: d.kind === 'account' ? 'Please approve ' + name + '\'s MSG Teens account' : 'Your approval is needed: ' + name + ' on MSG Teens',
      paragraphs: [what + '.', about, ask,
        'This link expires on ' + formatDate(d.expires_at) + '. If you approve now and change your mind later, '
          + 'open the same link and choose "Remove my teen\'s story or photo". You can also ask us to remove anything at any time.'],
      buttons: [['Approve', link + '&choice=approve'], ['Decline', link + '&choice=decline']]
    };
  }
  if (email.kind === 'approval_in_account') {
    return {
      subject: 'New approval waiting for ' + name + ' on MSG Teens',
      paragraphs: [name + ' has something waiting for your approval on MSG Teens.',
        'Log in to your Parent account and open "My teen\'s approvals" to approve or decline it.'],
      buttons: [['Open my teen\'s approvals', site + '/join.html#approvals']]
    };
  }
  if (email.kind === 'story_member_added') {
    return {
      subject: 'You were added to a story on MSG Teens',
      paragraphs: ['Someone added you to a story on MSG Teens' + (d.story_name ? ': "' + d.story_name + '"' : '') + '.',
        'Log in to approve it (and get credit and points when it\'s published) or remove yourself.'],
      buttons: [['Approve or remove yourself', site + '/join.html#matches']]
    };
  }
  if (email.kind === 'consent_withdrawn') {
    return {
      subject: 'MSG Teens: a parent withdrew consent',
      paragraphs: ['A parent removed their consent for ' + (d.what === 'photo' ? 'a photo' : 'a ' + (d.kind || 'story'))
        + (d.story_id ? ' (story #' + d.story_id + ')' : d.research_id ? ' (research #' + d.research_id + ')' : '')
        + '. It has already been hidden on the site.', 'See the details in the admin panel.'],
      buttons: [['Open admin panel', site + '/admin.html']]
    };
  }
  if (email.kind === 'donation_to_review') {
    return {
      subject: 'MSG Teens: a donation to ' + (d.charity || 'a partner charity') + ' needs your review',
      paragraphs: [(d.teen_name || 'A teen') + ' donated ' + d.points + ' points ($' + Number(d.dollars || 0).toFixed(2) + ') to '
        + (d.charity || 'one of our partner charities') + '.',
        'Their points are on hold. Approve it to add it to what MSG Teens owes the charity, or decline it to give the points back.'],
      buttons: [['Review donations', site + '/admin.html#donations']]
    };
  }
  throw new Error('Unknown email kind ' + email.kind);
}

function render({ paragraphs, buttons }) {
  const text = paragraphs.join('\n\n') + '\n\n' + buttons.map(([label, url]) => label + ': ' + url).join('\n') + '\n\n— MSG Teens';
  const html = '<div style="font-family:Arial,sans-serif;font-size:15px;line-height:1.6;color:#111;max-width:560px">'
    + '<p style="font-size:20px;font-weight:bold">MSG Teens</p>'
    + paragraphs.map(p => '<p>' + escapeHtml(p) + '</p>').join('')
    + '<p>' + buttons.map(([label, url], i) => '<a href="' + escapeHtml(url) + '" style="display:inline-block;margin:4px 8px 4px 0;padding:10px 22px;border-radius:50px;text-decoration:none;font-weight:bold;'
      + (i === 0 ? 'background:#0099CC;color:#fff' : 'border:2px solid #0099CC;color:#0099CC') + '">' + escapeHtml(label) + '</a>').join('') + '</p>'
    + '<p style="color:#888;font-size:13px">— MSG Teens</p></div>';
  return { text, html };
}

async function send(email) {
  const message = compose(email);
  const { text, html } = render(message);
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + env.RESEND_API_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ from: env.EMAIL_FROM, to: [email.to_email], subject: message.subject, text, html })
  });
  if (!res.ok) throw new Error('Resend ' + res.status + ': ' + (await res.text()));
}

module.exports = async (req, res) => {
  if (req.method !== 'POST' && req.method !== 'GET') return res.status(405).json({ error: 'Use POST' });
  const missing = ['EMAIL_WORKER_SECRET', 'RESEND_API_KEY', 'EMAIL_FROM'].filter(k => !env[k]);
  if (!supabaseUrl || !supabaseKey) missing.push('SUPABASE_URL / SUPABASE_PUBLISHABLE_KEY');
  if (!site) missing.push('SITE_URL');
  if (missing.length) {
    // Emails stay queued (admins can copy approval links in the admin panel).
    return res.status(200).json({ sent: 0, configured: false, missing });
  }
  let sent = 0;
  const failed = [];
  try {
    const emails = await rpc('email_worker_claim', { worker_secret: secret, max_count: 20 });
    for (const email of emails) {
      try {
        await send(email);
        await rpc('email_worker_done', { worker_secret: secret, email_id: email.id, error_text: null });
        sent++;
      } catch (err) {
        console.error('Email ' + email.id + ' failed:', err);
        failed.push(email.id);
        await rpc('email_worker_done', { worker_secret: secret, email_id: email.id, error_text: String(err.message || err) }).catch(() => {});
      }
    }
  } catch (err) {
    console.error(err);
    return res.status(500).json({ sent, error: 'Could not reach the email queue' });
  }
  res.status(200).json({ sent, failed: failed.length });
};
