// MSG Teens — shared code for every page (loaded after config.js and supabase-js).
(function () {
  const cfg = window.MSG_CONFIG;
  const db = cfg && window.supabase ? window.supabase.createClient(cfg.supabaseUrl, cfg.supabaseAnonKey) : null;
  if (!db) {
    console.warn(cfg ? 'Supabase library failed to load.'
      : 'config.js missing: set SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY in Vercel and redeploy.');
  }

  // ── Phone menu ──
  const toggle = document.querySelector('.nav-toggle');
  const links = document.getElementById('navLinks');
  if (toggle && links) {
    toggle.addEventListener('click', () => {
      const open = links.classList.toggle('open');
      toggle.setAttribute('aria-expanded', String(open));
      toggle.textContent = open ? '✕' : '☰';
    });
  }

  // ── Smooth page changes ──
  // Fade the current page out before going to another page on this site
  // (styles.css fades the next page in). Leaves new-tab clicks, downloads,
  // other sites and same-page links alone.
  const reduceMotion = window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches;
  document.addEventListener('click', e => {
    const a = e.target.closest && e.target.closest('a[href]');
    if (!a || reduceMotion || e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    if ((a.target && a.target !== '_self') || a.hasAttribute('download')) return;
    const url = new URL(a.href, location.href);
    if (url.origin !== location.origin) return;
    if (url.pathname === location.pathname && url.search === location.search) return;
    e.preventDefault();
    document.body.classList.add('is-leaving');
    setTimeout(() => { location.href = url.href; }, 240);
  });
  // Coming back with the browser's Back button can restore the faded-out page; undo that.
  window.addEventListener('pageshow', e => { if (e.persisted) document.body.classList.remove('is-leaving'); });

  // ── Login state, shared with the page scripts ──
  // MSG.onAuth(fn) calls fn(session) now (if known) and whenever someone logs in or out.
  const listeners = [];
  let known = false;
  let current = null;
  let accountPromise = null; // MSG.account() result for the current login
  const cta = document.querySelector('.nav-cta');
  // Show "My Account" straight away if a saved login exists, so the menu button
  // doesn't flip from "Join Now" a moment after each page loads.
  try {
    if (cta && Object.keys(localStorage).some(k => k.startsWith('sb-') && k.endsWith('-auth-token'))) {
      cta.textContent = 'My Account';
    }
  } catch (e) { /* storage unavailable: wait for the real login check */ }

  if (db) {
    db.auth.onAuthStateChange((event, session) => {
      if (event === 'TOKEN_REFRESHED') return;
      // Defer database calls out of the auth callback, per Supabase docs.
      setTimeout(() => {
        known = true;
        current = session;
        accountPromise = null;
        if (cta) cta.textContent = session ? 'My Account' : 'Join Now';
        listeners.forEach(fn => fn(session));
      }, 0);
    });
  }

  // Stories are visitor-written, so build everything with textContent (never innerHTML).
  function make(tag, cls, text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text) node.textContent = text;
    return node;
  }

  // ── My account ──
  // MSG.account() resolves to the signed-in user's account details from
  // get_my_account() (name, role, consent_status, can_contribute, points...),
  // or null when logged out. Fetched once per login and shared by the page.
  function account(refresh) {
    if (!db || !current) return Promise.resolve(null);
    if (refresh || !accountPromise) {
      accountPromise = db.rpc('get_my_account').then(({ data, error }) => {
        if (error) { console.error('Could not load account:', error); accountPromise = null; return null; }
        return data;
      });
    }
    return accountPromise;
  }

  // Asks the email sender (api/send-emails.js) to send any emails the
  // database just queued, e.g. a parent approval. Fire and forget.
  function sendQueuedEmails() {
    fetch('/api/send-emails', { method: 'POST' }).catch(() => {});
  }

  // A member's name, linked to their public profile when they have one.
  function memberName(m) {
    if (!m.profile_id) return make('span', null, m.name);
    const a = make('a', 'ts-member-link', m.name);
    a.href = 'profile.html?id=' + encodeURIComponent(m.profile_id);
    return a;
  }

  const storyKinds = { self: 'In their own words', nominee: 'Nominated', group: 'Group project' };
  const storyKind = s => s.story_type === 'group' ? 'group' : s.submission_type === 'self' ? 'self' : 'nominee';

  // ── Approved stories ──
  // Fills `grid` with story cards. Shows `section` once loaded; `empty` when there are none.
  // Optional: `filters` (an element to fill with type filter chips) and
  // `memberId` (only stories that member is in, for profile pages).
  async function loadStories({ grid, section, empty, limit, filters, memberId }) {
    // On failure, clear the loading placeholders and say so (where the page has a message).
    const fail = () => {
      grid.replaceChildren();
      grid.removeAttribute('aria-busy');
      if (empty) { empty.textContent = "Stories couldn't load right now. Please try again later."; empty.hidden = false; }
    };
    if (!db) return fail();
    const { data, error } = await db.rpc('get_approved_stories');
    if (error) { console.error('Could not load stories:', error); return fail(); }
    let stories = memberId ? data.filter(s => (s.members || []).some(m => m.profile_id === memberId)) : data;
    if (limit) stories = stories.slice(0, limit);

    // Approved photos are readable by everyone; signed links keep the bucket itself private.
    const paths = stories.map(s => s.photo_path).filter(Boolean);
    const urls = {};
    if (paths.length) {
      const { data: signed, error: urlError } = await db.storage.from('story-photos').createSignedUrls(paths, 60 * 60 * 24);
      if (urlError) console.error(urlError);
      (signed || []).forEach(d => { if (d.signedUrl) urls[d.path] = d.signedUrl; });
    }

    grid.replaceChildren(...stories.map((s, i) => {
      const kind = storyKind(s);
      const isGroup = kind === 'group';
      const members = s.members || [];
      const card = make('article', 'ts-card is-new');
      card.dataset.kind = kind;
      card.style.animationDelay = Math.min(i, 5) * 70 + 'ms';
      // photo_path is only sent when every parent asked approved the photo.
      if (urls[s.photo_path]) {
        const img = make('img', 'ts-photo');
        img.src = urls[s.photo_path];
        img.alt = s.photo_description || 'Photo of ' + (isGroup ? s.group_name : s.teen_name);
        img.loading = 'lazy';
        img.onerror = () => img.remove();
        card.appendChild(img);
      }
      const body = make('div', 'ts-body');
      const name = make('h3', 'ts-name');
      // A single teen's name links to their profile if they have one.
      name.appendChild(!isGroup && members[0] && members[0].profile_id
        ? memberName({ name: s.teen_name, profile_id: members[0].profile_id })
        : document.createTextNode(isGroup ? s.group_name : s.teen_name));
      body.append(make('p', 'ts-tag', storyKinds[kind] + (s.featured ? ' · Featured' : '')), name);
      if (isGroup) {
        // "Aaliyah M., Jordan T., Sam R. + 4 more"
        const line = make('p', 'ts-members');
        members.slice(0, 3).forEach((m, n) => { if (n) line.append(', '); line.appendChild(memberName(m)); });
        if (members.length > 3) line.append(' + ' + (members.length - 3) + ' more');
        body.append(line);
        if (s.organization) body.append(make('p', 'ts-meta', s.organization));
      } else {
        body.append(make('p', 'ts-meta', [s.grade_level && s.grade_level !== 'Other' ? s.grade_level + ' grade' : null, s.school, s.city_state].filter(Boolean).join(' · ')));
      }
      body.append(
        make('p', 'ts-label', isGroup ? 'What the group did' : s.submission_type === 'self' ? 'What happened' : 'What they did'),
        make('p', 'ts-text', s.body),
        make('p', 'ts-label', 'Why it matters'),
        make('p', 'ts-text', s.why_important)
      );
      // Full member list with roles, shown when the card is opened.
      if (isGroup && (members.length > 3 || members.some(m => m.role))) {
        const extra = make('div', 'ts-extra');
        const list = make('ul', 'ts-member-list');
        members.forEach(m => {
          const li = make('li');
          li.appendChild(memberName(m));
          if (m.role) li.append(' · ' + m.role);
          list.appendChild(li);
        });
        extra.append(make('p', 'ts-label', 'The group'), list);
        body.appendChild(extra);
      }
      if (s.photo_description && urls[s.photo_path]) body.appendChild(make('p', 'ts-caption', s.photo_description));
      const more = make('button', 'ts-more', 'Read more');
      more.type = 'button';
      more.addEventListener('click', () => {
        more.textContent = card.classList.toggle('open') ? 'Show less' : 'Read more';
      });
      body.appendChild(more);
      card.appendChild(body);
      return card;
    }));

    grid.removeAttribute('aria-busy');
    if (empty) empty.hidden = stories.length > 0;
    if (section) section.hidden = !empty && stories.length === 0;
    if (filters) renderStoryFilters(filters, grid, stories);
    updateReadMore(grid);
    return stories.length;
  }

  // Only offer "Read more" where text is actually cut off (or there's more to show).
  function updateReadMore(grid) {
    grid.querySelectorAll('.ts-card:not([hidden])').forEach(card => {
      const clipped = [...card.querySelectorAll('.ts-text')].some(t => t.scrollHeight > t.clientHeight + 1);
      card.querySelector('.ts-more').hidden = !clipped && !card.querySelector('.ts-extra');
    });
  }

  // Wall of Fame filter chips: All / In their own words / Nominated / Group projects
  // (only the kinds that have stories; hidden when there's just one kind).
  function renderStoryFilters(bar, grid, stories) {
    const labels = { self: 'In their own words', nominee: 'Nominated', group: 'Groups' };
    const kinds = Object.keys(labels).filter(k => stories.some(s => storyKind(s) === k));
    bar.hidden = kinds.length < 2;
    bar.replaceChildren(...['all', ...kinds].map(k => {
      const chip = make('button', 'chip', k === 'all' ? 'All' : labels[k]);
      chip.type = 'button';
      chip.setAttribute('aria-pressed', String(k === 'all'));
      chip.addEventListener('click', () => {
        bar.querySelectorAll('.chip').forEach(c => c.setAttribute('aria-pressed', String(c === chip)));
        grid.querySelectorAll('.ts-card').forEach(card => { card.hidden = k !== 'all' && card.dataset.kind !== k; });
        updateReadMore(grid);
      });
      return chip;
    }));
  }

  // ── Parent approval card ──
  // One request from get_consent_request() / get_my_teen_approvals(), with
  // Approve / Decline (and "OK to use this photo?") or, once approved,
  // "Remove my teen's story or photo". Used by consent.html (email link) and
  // the parent's Account page. onAnswer(approve, photoOk) and onWithdraw(what)
  // return promises; the caller re-renders afterwards.
  const formatDay = iso => new Date(iso).toLocaleDateString(undefined, { year: 'numeric', month: 'long', day: 'numeric' });
  function consentCard(r, { onAnswer, onWithdraw, choice }) {
    const box = make('div', 'approval');
    const st = r.story || {};
    const title = r.kind === 'account' ? r.teen + ' wants to join MSG Teens'
      : r.kind === 'research' ? r.teen + '\'s research: "' + ((r.research || {}).title || '') + '"'
      : st.story_type === 'group' ? r.teen + ' is in the group story "' + st.group_name + '"'
      : st.submission_type === 'self' ? r.teen + '\'s own story' : 'A story nominating ' + r.teen;
    box.append(make('h3', null, title), make('p', 'meta', 'Requested ' + formatDay(r.created_at)));

    if (r.kind === 'account') {
      box.append(make('p', null, 'With your approval, ' + r.teen + ' can submit stories and research to MSG Teens and earn points. '
        + 'Each story and photo still needs your separate approval before it goes public. We never show a teen\'s age, email or who submitted a story.'));
    } else if (r.kind === 'story') {
      if (st.role) box.append(make('p', 'meta', 'Their role: ' + st.role));
      box.append(make('p', 'ts-label', st.story_type === 'group' ? 'What the group did' : 'What happened'), make('p', 'ts-text', st.body),
                 make('p', 'ts-label', 'Why it matters'), make('p', 'ts-text', st.why_important));
    } else if (r.research) {
      box.append(make('p', 'ts-label', 'The question'), make('p', 'ts-text', r.research.question),
                 make('p', 'ts-label', 'What they found'), make('p', 'ts-text', r.research.findings));
    }
    const photoPath = (r.kind === 'research' ? r.research || {} : st).photo_path;
    if (photoPath && db) {
      const img = make('img');
      img.alt = 'Photo submitted with this ' + (r.kind === 'research' ? 'research' : 'story');
      db.storage.from(r.kind === 'research' ? 'research-photos' : 'story-photos').createSignedUrl(photoPath, 3600)
        .then(({ data }) => { if (data) img.src = data.signedUrl; else img.remove(); });
      box.append(img);
    }

    const msg = make('p', 'form-msg');
    msg.hidden = true;
    const run = async (btns, fn) => {
      btns.forEach(b => { b.disabled = true; });
      msg.hidden = true;
      try { await fn(); } catch (err) {
        console.error(err);
        msg.textContent = (err && err.message) || 'Something went wrong. Please try again.';
        msg.className = 'form-msg error';
        msg.hidden = false;
        btns.forEach(b => { b.disabled = false; });
      }
    };
    const button = (cls, text) => { const b = make('button', cls, text); b.type = 'button'; return b; };

    if (r.closed) {
      box.append(make('p', 'notice', 'This request was replaced by a newer one. Please use the newest email.'));
    } else if (!r.decided_at && r.expired) {
      box.append(make('p', 'notice warn', 'This request has expired. ' + (r.kind === 'account' ? 'Your teen can send a new one from their account.' : 'Please contact MSG Teens to get a new one.')));
    } else if (!r.decided_at) {
      let photo = null;
      if (r.includes_photo) {
        const label = make('label', 'choice');
        photo = make('input');
        photo.type = 'checkbox';
        photo.checked = choice !== 'decline';
        label.append(photo, ' OK to use this photo? (You can approve the story without it.)');
        box.append(label);
      }
      const yes = button('btn-primary', 'Approve');
      const no = button('btn-outline danger', 'Decline');
      yes.addEventListener('click', () => run([yes, no], () => onAnswer(true, photo ? photo.checked : false)));
      no.addEventListener('click', () => run([yes, no], () => onAnswer(false, false)));
      const row = make('div', 'btn-row');
      row.append(yes, no);
      box.append(row);
      if (choice === 'decline') setTimeout(() => no.focus(), 0);
    } else {
      const words = { approved: 'approved', declined: 'declined', withdrawn: 'removed' };
      let text = 'You ' + words[r.story_decision] + ' this on ' + formatDay(r.decided_at) + '.';
      if (r.includes_photo && r.story_decision === 'approved') text += ' Photo: ' + (r.photo_decision === 'approved' ? 'approved.' : 'not used.');
      box.append(make('p', 'notice', text));
      if (r.kind !== 'account' && r.story_decision === 'approved') {
        const row = make('div', 'btn-row');
        const story = button('btn-outline danger', r.kind === 'research' ? 'Remove my teen\'s research' : 'Remove my teen\'s story');
        story.addEventListener('click', () => {
          if (confirm('Remove this right away? It will be hidden from the site.')) run([story], () => onWithdraw('story'));
        });
        row.append(story);
        if (r.photo_decision === 'approved') {
          const pic = button('btn-outline danger', 'Remove the photo');
          pic.addEventListener('click', () => {
            if (confirm('Remove the photo right away?')) run([pic], () => onWithdraw('photo'));
          });
          row.append(pic);
        }
        box.append(row);
      }
    }
    box.append(msg);
    return box;
  }

  // Keep the footer year current without editing every page each January.
  document.querySelectorAll('.footer-bottom').forEach(el => {
    el.textContent = el.textContent.replace(/© \d{4}/, '© ' + new Date().getFullYear());
  });

  // ── Fundraisers (How Points Work page and the Account page) ──
  // A fundraiser from get_fundraisers(): name, description, dollars raised
  // and a progress bar when it has a goal. Admin-written text: textContent only.
  const dollars = n => '$' + Number(n || 0).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  function fundraiserCard(f) {
    const card = make('div', 'fundraiser');
    card.appendChild(make('h3', null, f.name));
    if (f.description) card.appendChild(make('p', 'fr-desc', f.description));
    card.appendChild(make('p', 'fr-raised', dollars(f.dollars_raised) + ' raised'
      + (f.goal_dollars ? ' of ' + dollars(f.goal_dollars) : '')
      + ' · ' + f.points_donated.toLocaleString() + ' points from ' + f.donors + (f.donors === 1 ? ' teen' : ' teens')));
    if (f.goal_dollars) {
      const bar = make('div', 'fr-bar');
      const fill = make('span');
      fill.style.width = Math.min(100, (f.dollars_raised / f.goal_dollars) * 100) + '%';
      bar.appendChild(fill);
      card.appendChild(bar);
    }
    return card;
  }

  // A partner charity from get_charity_partners(): name, description, website
  // link and the dollars approved so far. Admin-written: textContent only, and
  // only http(s) links.
  function partnerCard(c) {
    const card = make('div', 'fundraiser partner');
    card.appendChild(make('p', 'ts-tag', 'Partner charity'));
    card.appendChild(make('h3', null, c.name));
    if (c.description) card.appendChild(make('p', 'fr-desc', c.description));
    if (c.website && /^https?:\/\//i.test(c.website)) {
      const link = make('a', 'fr-link', 'Visit their website ↗');
      Object.assign(link, { href: c.website, target: '_blank', rel: 'noopener noreferrer' });
      card.appendChild(link);
    }
    card.appendChild(make('p', 'fr-raised', dollars(c.dollars_raised) + ' given by MSG Teens members'
      + ' · ' + c.points_donated.toLocaleString() + ' points from ' + c.donors + (c.donors === 1 ? ' teen' : ' teens')));
    return card;
  }

  window.MSG = {
    db,
    onAuth(fn) {
      listeners.push(fn);
      if (known) fn(current);
    },
    loadStories,
    account,
    sendQueuedEmails,
    consentCard,
    fundraiserCard,
    partnerCard,
    dollars,
    make
  };
})();
