# msgteens
This is my report for Msg teens.

## Pages
All pages live in `public/` and share `styles.css` (look) and `app.js`
(Supabase connection, phone menu, login state, story cards):

| Page | File |
|---|---|
| Home (includes the leaderboard) | `index.html` |
| Wall of Fame (approved stories, featured article, gallery) | `stories.html` |
| Submit a Story | `submit.html` |
| Research (published research + "Add Research" form) | `research.html` |
| About (our story, founders) | `about.html` |
| Join (sign up / log in / my account, points, Donate my points, Log my impact, parent approvals) | `join.html` |
| How Points Work (rules, limits, fundraisers) | `points.html` |
| Parent approval (link from the approval email) | `consent.html` |
| Teen profile (first name + last initial, points, stories) | `profile.html` |
| Admin panel | `admin.html` |

The menu and footer are repeated in each page, so change them in every
public page. Old one-page links like `msgteens.com/#story` redirect to the
matching page.

## Accounts & data (Supabase)

Visitors create accounts (email + password) with Supabase Auth. Each account
gets a row in `profiles` (name, school, role, points). Signed-in users can
submit a story (their own, or a nomination of another teen) with the
"Submit a Teen Story" form; it's saved to `stories`, with an optional photo in
the private `story-photos` storage bucket. The schema is
in `supabase/schema.sql`.

The Supabase keys live in Vercel environment variables. At deploy time,
`scripts/build-config.js` writes them to `public/config.js` (not committed),
which the page loads.

### Parent consent, group stories & points
- **Ages:** Join asks for a birthdate (private, never shown). Under 13 can't
  join. Ages 13-17 give a parent's email; the parent gets an approval email
  (link expires after 14 days). Until they approve, the teen can read but can't
  submit stories/research or earn points. Accounts made before this get asked
  for their birthdate on the Account page.
- **Stories:** every story has one or more *story members* (`story_members`).
  Each member under 18 needs their parent's approval (and the photo is
  approved separately: one "no" hides it). Status flow: `waiting_parent` →
  `ready` → `published` (or `rejected` / `removed`). The database refuses to
  publish a story that's still waiting. A nomination by a parent ("I am this
  teen's parent") must be verified by an admin.
- **Older stories:** stories that were already live before this upgrade stay
  live, but the admin panel flags under-18 ones ("No consent on record") so you
  can request approval or take them down. Pending under-18 ones now wait for a
  parent; use "Request parent approval" on the story.
- **Points:** every point is a row in `points_entries`; totals are added up
  from approved rows (`profiles.points` is a copy kept in step). Story,
  nomination, research and featured points are added automatically when an
  admin publishes/features; "Log my impact" entries go to the admin **Points**
  tab. **Change point values, the monthly volunteer-hours cap and badge levels
  in Table Editor → `points_settings`** (the How Points Work page reads them).
- **Parent accounts:** a Parent / Guardian account whose email matches the
  parent email a teen gave can link with the code on the teen's Account page,
  and approve or remove things under "My teen's approvals".
- **Fundraisers (donating points):** teens donate points to a fundraiser on
  their Account page ("Donate my points"); MSG Teens turns them into dollars at
  `points_settings.points_per_dollar` (100 points = $1 to start). Donations are
  kept in `point_donations`, separate from `points_entries`, so they never lower
  the leaderboard, all-time total or badges; they only use up the points
  "available to donate". Create, close and track fundraisers in the admin panel
  → **Fundraisers** tab, which shows each one's dollars, and what's still owed
  once you record what you've paid. Open and finished fundraisers are listed on
  How Points Work. The dollars are a promise from MSG Teens (or a sponsor), so
  only open a fundraiser you can pay out.
- **Partner charities (donating points to a charity):** teens can only donate
  to charities you've added in the admin panel → **Partners** tab (name,
  description, website, and a private contact). They can give any number of
  points they have available, at the same `points_per_dollar` rate. Every
  donation to a partner comes through you: it starts as "Needs review" in the
  admin panel → **Donations** tab (admins also get a "donation to review"
  email), and the teen's points are held. **Approve** adds it to what MSG
  Teens owes that charity; **Decline** gives the points back with your reason.
  The Donations tab filters by status and by partner; the Partners tab shows
  each charity's approved dollars, what's waiting, and what's owed once you
  record what you've paid. Untick "Open" to stop new donations to a charity.
  Partners are listed (without contact details or donor names) on How Points
  Work and the Account page.
- **Withdrawing consent:** the approval page and parent accounts have "Remove
  my teen's story or photo"; it hides it right away and emails admins. Every
  decision is stored in `consent_records` (admin panel → Consent tab).

### Emails
The database queues emails in `email_outbox`; `api/send-emails.js` (a Vercel
function) sends them through [Resend](https://resend.com). Pages call it right
after something queues an email, and `vercel.json` runs it once a day as a
backup. Until it's set up, emails just wait in the queue and admins can copy
each approval link from the admin panel → Consent tab.
1. Make a long random secret and save it in Supabase (SQL Editor):
   ```sql
   insert into public.app_settings (key, value) values ('email_worker_secret', 'PASTE-A-LONG-RANDOM-SECRET')
   on conflict (key) do update set value = excluded.value;
   ```
2. In Vercel → Environment Variables add `EMAIL_WORKER_SECRET` (same secret),
   `RESEND_API_KEY`, `EMAIL_FROM` (e.g. `MSG Teens <hello@msgteens.com>`, a
   domain verified in Resend) and `SITE_URL` (e.g. `https://www.msgteens.com`).
   These are only read by the server function; `build-config.js` never copies
   them into `config.js`.
3. Redeploy, then use "Send queued emails now" in the admin panel to check.

### Setup
1. **Create the tables:** Supabase dashboard → **SQL Editor** → paste
   `supabase/schema.sql` → **Run**.
2. **Auth URLs:** Supabase → **Authentication → URL Configuration** → set
   **Site URL** to your live site (e.g. `https://msgteens.com`) and add it
   (plus any `*.vercel.app` URL you use) under **Redirect URLs**, so
   confirmation emails link back to the site.
3. **Environment variables:** Vercel → your project → **Settings →
   Environment Variables**. Add both for Production, Preview and Development:
   - `SUPABASE_URL`: your project URL (`https://<ref>.supabase.co`)
   - `SUPABASE_PUBLISHABLE_KEY`: the `sb_publishable_...` key
     (the legacy `SUPABASE_ANON_KEY` name also works)
4. **Redeploy** (Deployments → ⋯ → Redeploy). Env var changes only apply to
   new deployments.

Never put `SUPABASE_SECRET_KEY` (`sb_secret_...`) or the `service_role` key in Vercel for this site — it would
be published in `config.js` and bypasses all security.

### Admin panel
Go to `/admin.html` (e.g. `https://www.msgteens.com/admin.html`), or use the
"Admin panel" button on your account page (`join.html`). Admins can
review stories (with photos) and approve or reject them, see every member,
and set points.

To make an account an admin, sign up on the site first, then run this in the
Supabase SQL Editor with that account's email:

```sql
update public.profiles set is_admin = true where email = 'you@example.com';
```

(Use `is_admin = false` to remove access.) Non-admins who open the page see
"No admin access", and the database refuses their admin actions as well.

### Managing data in the Supabase dashboard
- Published stories appear on the Wall of Fame (`stories.html`), and the
  newest three on the home page, the next time the page loads. The public sees the
  name, grade, school, city/state, story and photo description (group stories:
  members as first name + last initial), but never
  the teen's age, email or who submitted it. Taking a story down or moving it
  back to review removes it and makes its photo private again.
- Publish stories in the admin panel (not by editing `status` by hand, which
  would skip the parent-approval checks and points).
- Story photos: Storage → `story-photos`. The story's `photo_path` column is
  the file's path in that bucket. Only photos of published stories whose
  photo every parent approved are visible to the public.
- After changing `supabase/schema.sql`, run the whole file again in the SQL
  Editor; it's safe to re-run and upgrades existing tables.
- Award points: admin panel → Members → set the total (this adds an
  "Adjustment" entry to the member's points history), or review logs in the
  Points tab. Don't edit `profiles.points` directly; it's recalculated.

### Research page
`research.html` lists published research and has an "Add Research" form
(log in required), just like Submit a Story. Entries are saved to the
`research` table, with an optional chart/photo in the private
`research-photos` bucket.
- Research added by an **admin** account goes live right away.
- Everyone else's arrives as `pending` (or `waiting_parent` first, if the
  researcher is under 18); approve or reject it in the admin
  panel's **Research** tab.
- To create the table, run the whole `supabase/schema.sql` again in the SQL
  Editor (safe to re-run).

### Local testing
```
SUPABASE_URL=... SUPABASE_PUBLISHABLE_KEY=... node scripts/build-config.js
python3 -m http.server -d public
```
(`api/send-emails.js` only runs on Vercel, so locally emails stay queued.)
