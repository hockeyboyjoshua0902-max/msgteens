-- MSG Teens database schema.
-- Run once in the Supabase dashboard: SQL Editor -> New query -> paste -> Run.
-- Safe to re-run.
--
-- Accounts themselves (email + password) live in Supabase Auth (auth.users).
-- Everything below is app data linked to those accounts.

-- ─────────────────────────────────────────────
-- PROFILES: one row per account
-- ─────────────────────────────────────────────
create table if not exists public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  created_at  timestamptz not null default now(),
  name        text not null check (char_length(name) between 1 and 200),
  school      text check (char_length(school) <= 200),
  role        text check (role in ('teen', 'parent', 'teacher', 'community')),
  points      integer not null default 0
);

-- Added later (re-running upgrades older tables). email is a copy for the
-- admin panel; is_admin marks admin accounts (set it with SQL, see README).
alter table public.profiles
  add column if not exists email    text,
  add column if not exists is_admin boolean not null default false;

update public.profiles p set email = u.email
  from auth.users u where u.id = p.id and p.email is null;

-- Parent consent (added later). Accounts are for ages 13+; teens under 18 need
-- a parent's approval before they can submit or earn points. birthdate is
-- private: no public function ever returns it. parent_approved is null until
-- the parent answers. parent_link_code lets a Parent account link to the teen.
-- Parent <-> teen links live in parent_links (CONSENT section below).
alter table public.profiles
  add column if not exists birthdate        date,
  add column if not exists parent_email     text check (char_length(parent_email) <= 320),
  add column if not exists parent_approved  boolean,
  add column if not exists parent_link_code text unique;

-- Whole years old today (null when the birthdate is unknown).
create or replace function public.age_years(birthdate date)
returns integer
language sql
stable
set search_path = ''
as $$
  select extract(year from age(current_date, birthdate))::integer;
$$;

-- "Aaliyah Morgan" -> "Aaliyah M." : how members appear on public pages.
create or replace function public.short_name(full_name text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when position(' ' in trim(full_name)) > 0
    then split_part(trim(full_name), ' ', 1) || ' ' || upper(left(regexp_replace(trim(full_name), '^.*\s+', ''), 1)) || '.'
    else trim(full_name) end;
$$;

-- Account consent state, also readable by admins as a computed column
-- (select=...,consent_status). Never reveals the birthdate itself.
create or replace function public.consent_status(p public.profiles)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when p.birthdate is null then 'needs_birthdate'
    when public.age_years(p.birthdate) >= 18 then 'not_needed'
    when p.parent_approved then 'approved'
    when p.parent_approved = false then 'declined'
    else 'waiting' end;
$$;

revoke all on function public.consent_status(public.profiles) from public, anon;
grant execute on function public.consent_status(public.profiles) to authenticated;

-- Rules for the birthdate / parent email given at sign-up (or added later by
-- accounts made before birthdates were asked).
create or replace function public.check_join_age(birthdate date, parent_email text, own_email text, role text)
returns void
language plpgsql
stable
set search_path = ''
as $$
declare
  v_age integer := public.age_years(birthdate);
begin
  if birthdate is null or birthdate > current_date or v_age > 120 then
    raise exception 'Please enter a valid birthdate';
  end if;
  if v_age < 13 then
    raise exception 'MSG Teens is for ages 13 and up';
  end if;
  if v_age < 18 then
    if role = 'parent' then
      raise exception 'Parent / Guardian accounts are for adults (18 and older)';
    end if;
    if parent_email is null or parent_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      raise exception 'Please enter a parent or guardian''s email address';
    end if;
    if lower(parent_email) = lower(own_email) then
      raise exception 'Your parent''s email must be different from your own';
    end if;
  end if;
end;
$$;

revoke all on function public.check_join_age(date, text, text, text) from public, anon, authenticated;

-- Random 8-character code a teen gives their parent to link accounts.
create or replace function public.new_link_code()
returns text
language sql
volatile
set search_path = ''
as $$
  select upper(left(replace(gen_random_uuid()::text, '-', ''), 8));
$$;

revoke all on function public.new_link_code() from public, anon, authenticated;

alter table public.profiles enable row level security;

-- Supabase grants everything to browser roles by default; lock it down and
-- grant back only what the site needs. Users may edit their name, school and
-- role but never their points, email or admin status (admins change points
-- through the admin_set_points function below).
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant update (name, school, role) on public.profiles to authenticated;

drop policy if exists "Users can view their own profile" on public.profiles;
create policy "Users can view their own profile"
  on public.profiles for select to authenticated
  using ((select auth.uid()) = id);

drop policy if exists "Users can update their own profile" on public.profiles;
create policy "Users can update their own profile"
  on public.profiles for update to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

-- Create the profile automatically when someone signs up, using the
-- name/school/role/birthdate/parent email the sign-up form passes as user
-- metadata. Under-13s are refused here too (the Join page also blocks them),
-- and 13-17 year olds get a parent approval email.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_role text := case when meta ->> 'role' in ('teen', 'parent', 'teacher', 'community')
                      then meta ->> 'role' end;
  v_parent text := lower(nullif(trim(meta ->> 'parent_email'), ''));
  v_birthdate date;
  v_minor boolean := false;
begin
  if nullif(trim(meta ->> 'birthdate'), '') is not null then
    begin
      v_birthdate := (meta ->> 'birthdate')::date;
    exception when others then
      raise exception 'Please enter a valid birthdate';
    end;
    perform public.check_join_age(v_birthdate, v_parent, new.email, v_role);
    v_minor := public.age_years(v_birthdate) < 18;
  end if;

  insert into public.profiles (id, email, name, school, role, birthdate, parent_email, parent_link_code)
  values (
    new.id,
    new.email,
    left(coalesce(nullif(trim(meta ->> 'name'), ''), split_part(new.email, '@', 1)), 200),
    left(nullif(trim(meta ->> 'school'), ''), 200),
    v_role,
    v_birthdate,
    case when v_minor then v_parent end,
    case when v_minor then public.new_link_code() end
  );

  if v_minor then
    perform public.create_consent_request('account', v_parent, new.id, null, null, false);
  end if;
  -- Were they already named in a story? Offer them the match (see STORY MEMBERS).
  perform public.propose_member_matches(null, new.id);
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ─────────────────────────────────────────────
-- STORIES: submitted by signed-in users (own story or a nomination),
-- shown publicly once approved
-- ─────────────────────────────────────────────
create table if not exists public.stories (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  status      text not null default 'submitted'
);

-- Story status flow (renamed from pending/approved/rejected; re-running is safe):
--   submitted -> waiting_parent (approvals requested) -> ready (all approvals in)
--   -> published (admin approved). rejected = admin declined it;
--   removed = a parent withdrew consent or an admin took it down.
alter table public.stories drop constraint if exists stories_status_check;
alter table public.stories alter column status set default 'submitted';
update public.stories set status = 'ready' where status = 'pending';
update public.stories set status = 'published' where status = 'approved';
alter table public.stories add constraint stories_status_check
  check (status in ('submitted', 'waiting_parent', 'ready', 'published', 'rejected', 'removed'));

-- Story fields (added separately so re-running upgrades an older stories table).
alter table public.stories
  add column if not exists submission_type   text check (submission_type in ('self', 'nominee')),
  add column if not exists teen_name         text check (char_length(teen_name) between 1 and 200),
  add column if not exists teen_age          integer check (teen_age between 5 and 25),
  add column if not exists grade_level       text check (grade_level in ('6th', '7th', '8th', '9th', '10th', '11th', '12th', 'Other')),
  add column if not exists school            text check (char_length(school) between 1 and 200),
  add column if not exists city_state        text check (char_length(city_state) <= 200),
  add column if not exists body              text check (char_length(body) between 1 and 10000),
  add column if not exists why_important     text check (char_length(why_important) between 1 and 10000),
  add column if not exists photo_path        text check (char_length(photo_path) <= 500),
  add column if not exists photo_description text check (char_length(photo_description) <= 1000),
  add column if not exists permission        boolean not null default false;

-- Group stories and consent (added later). A story is about one teen
-- ('single') or a group of 2-15 ('group'); the people in it are rows in
-- story_members either way. photo_approved: every needed parent said yes to
-- the photo (it's hidden otherwise). featured: chosen as the featured article.
alter table public.stories
  add column if not exists story_type     text not null default 'single' check (story_type in ('single', 'group')),
  add column if not exists group_name     text check (char_length(group_name) between 1 and 200),
  add column if not exists organization   text check (char_length(organization) <= 200),
  add column if not exists photo_approved boolean not null default false,
  add column if not exists featured       boolean not null default false;

-- An early version of this file had a required title; the form doesn't use it.
alter table public.stories drop column if exists title;

-- Rules every submission must meet (dropped and re-added so re-runs work).
alter table public.stories drop constraint if exists stories_submission_complete;
alter table public.stories add constraint stories_submission_complete check (
  body is not null and why_important is not null and permission
  and (
    (story_type = 'group' and group_name is not null)
    or (story_type = 'single' and submission_type is not null and teen_name is not null
        and teen_age is not null and school is not null
        and (submission_type <> 'self' or city_state is not null))
  )
);

create index if not exists stories_user_id_idx on public.stories (user_id);

alter table public.stories enable row level security;

-- Stories are submitted through submit_story() (STORY MEMBERS section), which
-- saves the story, its members and the parent approval requests together, so
-- nobody can post as someone else, skip parent approval or self-approve.
-- Publish stories in the admin panel (admin.html).
-- The public never reads this table directly; the site uses
-- get_approved_stories() below, which leaves out private details.
revoke all on public.stories from anon, authenticated;
grant select on public.stories to authenticated;

-- Replaced by get_approved_stories(); dropped so re-running removes it.
drop policy if exists "Anyone can read approved stories" on public.stories;

drop policy if exists "Users can read their own stories" on public.stories;
create policy "Users can read their own stories"
  on public.stories for select to authenticated
  using ((select auth.uid()) = user_id);

-- Replaced by submit_story(); dropped so re-running removes it.
drop policy if exists "Users can submit stories" on public.stories;

-- ─────────────────────────────────────────────
-- STORY PHOTOS: private storage bucket (view them in Dashboard -> Storage).
-- Each user can upload only into a folder named after their own user id.
-- ─────────────────────────────────────────────
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('story-photos', 'story-photos', false, 5242880,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Users can upload story photos" on storage.objects;
create policy "Users can upload story photos"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'story-photos'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

-- ─────────────────────────────────────────────
-- ADMIN PANEL (admin.html): admins can see every member, story and photo,
-- approve/reject stories and set points. Make someone an admin with:
--   update public.profiles set is_admin = true where email = 'you@example.com';
-- ─────────────────────────────────────────────
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select is_admin from public.profiles where id = (select auth.uid())), false);
$$;

revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- Is this account cleared to take part: 18+, or a 13-17 year old whose parent approved?
create or replace function public.account_ok(member_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select public.consent_status(p) in ('not_needed', 'approved')
                   from public.profiles p where p.id = member_id), false);
$$;

-- May the signed-in user submit stories and research? (Admins always may.)
create or replace function public.can_contribute()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_admin() or public.account_ok((select auth.uid()));
$$;

-- Only cleared accounts with the Teen role earn points or appear on the leaderboard.
create or replace function public.can_earn_points(member_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select p.role = 'teen' from public.profiles p where p.id = member_id), false)
         and public.account_ok(member_id);
$$;

revoke all on function public.account_ok(uuid) from public, anon, authenticated;
revoke all on function public.can_contribute() from public, anon;
revoke all on function public.can_earn_points(uuid) from public, anon;
grant execute on function public.can_contribute() to authenticated;
grant execute on function public.can_earn_points(uuid) to authenticated;

drop policy if exists "Admins can view all profiles" on public.profiles;
create policy "Admins can view all profiles"
  on public.profiles for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Admins can view all stories" on public.stories;
create policy "Admins can view all stories"
  on public.stories for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Admins can view story photos" on storage.objects;
create policy "Admins can view story photos"
  on storage.objects for select to authenticated
  using (bucket_id = 'story-photos' and (select public.is_admin()));

-- Changes go through these functions, which check for an admin first. (Granting
-- UPDATE on these columns instead would let users change their own points.)
-- new_status: 'published', 'rejected', 'removed' (take down), or 'ready'
-- (move back to review; it drops to waiting_parent if approvals are missing).
-- A story still waiting for a parent can't be published.
create or replace function public.admin_set_story_status(story_id bigint, new_status text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_active integer;
  v_pending integer;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if new_status not in ('published', 'rejected', 'removed', 'ready') then
    raise exception 'Unknown status %', new_status;
  end if;
  perform 1 from public.stories s where s.id = story_id for update;
  if not found then
    raise exception 'Story % not found', story_id;
  end if;
  if new_status = 'published' then
    select count(*) filter (where not m.removed and m.consent not in ('declined', 'withdrawn')),
           count(*) filter (where not m.removed and m.consent = 'pending')
      into v_active, v_pending
      from public.story_members m where m.story_id = admin_set_story_status.story_id;
    if v_pending > 0 then
      raise exception 'This story is still waiting for a parent''s approval';
    end if;
    if v_active = 0 then
      raise exception 'Nobody in this story has approval to be featured';
    end if;
  end if;
  update public.stories s set status = new_status where s.id = story_id;
  perform public.refresh_story(story_id);
end;
$$;

-- Sets a member's all-time total by adding an "adjustment" points entry for
-- the difference, so totals always come from the points history.
create or replace function public.admin_set_points(member_id uuid, new_points integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current integer;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if new_points < 0 then
    raise exception 'Points cannot be negative';
  end if;
  perform 1 from public.profiles where id = member_id;
  if not found then
    raise exception 'Member % not found', member_id;
  end if;
  v_current := public.points_total(member_id, null);
  if new_points <> v_current then
    insert into public.points_entries (user_id, action, points, status, description, approved_by, decided_at)
    values (member_id, 'adjustment', new_points - v_current, 'approved', 'Adjusted by an admin',
            (select auth.uid()), now());
  end if;
end;
$$;

revoke all on function public.admin_set_story_status(bigint, text) from public, anon;
revoke all on function public.admin_set_points(uuid, integer) from public, anon;
grant execute on function public.admin_set_story_status(bigint, text) to authenticated;
grant execute on function public.admin_set_points(uuid, integer) to authenticated;

-- ─────────────────────────────────────────────
-- RESEARCH: research write-ups submitted by signed-in users (research.html),
-- shown publicly once approved. Works like STORIES above. Research added by
-- an admin is published straight away; everyone else's waits for review.
-- ─────────────────────────────────────────────
create table if not exists public.research (
  id                bigint generated always as identity primary key,
  created_at        timestamptz not null default now(),
  user_id           uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  status            text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  researcher_name   text not null check (char_length(researcher_name) between 1 and 200),
  grade_level       text check (grade_level in ('6th', '7th', '8th', '9th', '10th', '11th', '12th', 'Other')),
  school            text not null check (char_length(school) between 1 and 200),
  title             text not null check (char_length(title) between 1 and 200),
  topic             text not null check (topic in ('Mental Health', 'Social Media & Technology', 'School & Education',
                                                   'Stereotypes & Perception', 'Community & Volunteering', 'Other')),
  question          text not null check (char_length(question) between 1 and 5000),
  method            text not null check (char_length(method) between 1 and 10000),
  findings          text not null check (char_length(findings) between 1 and 10000),
  why_important     text not null check (char_length(why_important) between 1 and 10000),
  sources           text not null check (char_length(sources) between 1 and 10000),
  photo_path        text check (char_length(photo_path) <= 500),
  photo_description text check (char_length(photo_description) <= 1000),
  permission        boolean not null default false check (permission)
);

create index if not exists research_user_id_idx on public.research (user_id);

-- Parent consent (added later): research by a researcher under 18 waits for a
-- parent (waiting_parent) before admins can review it; removed = a parent
-- withdrew consent or said no. photo_approved works like on stories.
alter table public.research drop constraint if exists research_status_check;
alter table public.research add constraint research_status_check
  check (status in ('waiting_parent', 'pending', 'approved', 'rejected', 'removed'));
alter table public.research
  add column if not exists photo_approved boolean not null default true;

alter table public.research enable row level security;

revoke all on public.research from anon, authenticated;
grant select on public.research to authenticated;
grant insert (researcher_name, grade_level, school, title, topic, question, method,
              findings, why_important, sources, photo_path, photo_description, permission)
  on public.research to authenticated;

drop policy if exists "Users can read their own research" on public.research;
create policy "Users can read their own research"
  on public.research for select to authenticated
  using ((select auth.uid()) = user_id);

-- Only accounts that are 18+ or parent-approved can submit.
drop policy if exists "Users can submit research" on public.research;
create policy "Users can submit research"
  on public.research for insert to authenticated
  with check ((select auth.uid()) = user_id and (select public.can_contribute()));

drop policy if exists "Admins can view all research" on public.research;
create policy "Admins can view all research"
  on public.research for select to authenticated
  using ((select public.is_admin()));

-- Admins' own research goes live right away. Research by someone under 18
-- waits for their parent, and its image stays hidden until the parent says yes.
create or replace function public.research_auto_approve_admin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.is_admin() then
    new.status := 'approved';
    new.photo_approved := true;
  elsif coalesce((select public.age_years(p.birthdate) < 18 from public.profiles p where p.id = new.user_id), false) then
    new.status := 'waiting_parent';
    new.photo_approved := new.photo_path is null;
  else
    new.status := 'pending';
    new.photo_approved := true;
  end if;
  return new;
end;
$$;

drop trigger if exists research_auto_approve on public.research;
create trigger research_auto_approve
  before insert on public.research
  for each row execute function public.research_auto_approve_admin();

-- After saving: email the parent, or award points for admin research.
create or replace function public.research_after_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status = 'waiting_parent' then
    perform public.create_consent_request('research',
      (select p.parent_email from public.profiles p where p.id = new.user_id),
      new.user_id, null, new.id, new.photo_path is not null);
  else
    perform public.sync_research_points(new.id);
  end if;
  return new;
end;
$$;

drop trigger if exists research_request_consent on public.research;
create trigger research_request_consent
  after insert on public.research
  for each row execute function public.research_after_insert();

-- Research waiting for a parent, or one a parent said no to, can't be approved.
create or replace function public.admin_set_research_status(research_id bigint, new_status text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old text;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if new_status not in ('pending', 'approved', 'rejected', 'removed') then
    raise exception 'Unknown status %', new_status;
  end if;
  select status into v_old from public.research r where r.id = research_id for update;
  if not found then
    raise exception 'Research % not found', research_id;
  end if;
  if new_status in ('pending', 'approved') then
    if v_old = 'waiting_parent' then
      raise exception 'This research is still waiting for a parent''s approval';
    end if;
    if (select c.story_decision from public.consent_requests c
        where c.research_id = admin_set_research_status.research_id and c.decided_at is not null
        order by c.decided_at desc limit 1) in ('declined', 'withdrawn') then
      raise exception 'The researcher''s parent did not give consent';
    end if;
  end if;
  update public.research r set status = new_status where r.id = research_id;
  perform public.sync_research_points(research_id);
end;
$$;

revoke all on function public.admin_set_research_status(bigint, text) from public, anon;
grant execute on function public.admin_set_research_status(bigint, text) to authenticated;

-- Public list for research.html: approved research only, no submitter details.
create or replace function public.get_approved_research()
returns table (
  id bigint, created_at timestamptz, researcher_name text, grade_level text, school text,
  title text, topic text, question text, method text, findings text,
  why_important text, sources text, photo_path text, photo_description text
)
language sql
stable
security definer
set search_path = ''
as $$
  select id, created_at, researcher_name, grade_level, school, title, topic, question,
         method, findings, why_important, sources,
         case when photo_approved then photo_path end,
         case when photo_approved then photo_description end
  from public.research
  where status = 'approved'
  order by created_at desc;
$$;

revoke all on function public.get_approved_research() from public;
grant execute on function public.get_approved_research() to anon, authenticated;

-- RESEARCH PHOTOS: private bucket, same rules as story photos.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('research-photos', 'research-photos', false, 5242880,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Users can upload research photos" on storage.objects;
create policy "Users can upload research photos"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'research-photos'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists "Admins can view research photos" on storage.objects;
create policy "Admins can view research photos"
  on storage.objects for select to authenticated
  using (bucket_id = 'research-photos' and (select public.is_admin()));

create or replace function public.is_approved_research_photo(path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.research where photo_path = path and status = 'approved' and photo_approved);
$$;

revoke all on function public.is_approved_research_photo(text) from public;
grant execute on function public.is_approved_research_photo(text) to anon, authenticated;

drop policy if exists "Anyone can view approved research photos" on storage.objects;
create policy "Anyone can view approved research photos"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'research-photos' and public.is_approved_research_photo(name));


-- ═════════════════════════════════════════════
-- PARENT CONSENT, GROUP STORIES & POINTS
-- (design doc, Nov 2026). Tables first, then the functions that use them.
-- ═════════════════════════════════════════════

-- ─────────────────────────────────────────────
-- POINTS SETTINGS: the one place to change point values, the monthly
-- volunteer-hours cap and badge levels. Edit them in Table Editor ->
-- points_settings; the How Points Work page and all point awards read from
-- here. (Re-running this file never overwrites values you changed.)
-- ─────────────────────────────────────────────
create table if not exists public.points_settings (
  key        text primary key,
  kind       text not null check (kind in ('earn', 'limit', 'badge')),
  label      text not null,
  value      integer not null check (value >= 0),
  shown_as   text,            -- how the value reads on How Points Work; {value} is replaced
  note       text,            -- "When it's awarded"
  sort_order integer not null default 0
);

insert into public.points_settings (key, kind, label, value, shown_as, note, sort_order) values
  ('story_published',      'earn', 'Your story is published (own words, nominated or group)', 20, null, 'Admin publishes the story', 10),
  ('nomination_published', 'earn', 'You nominate another teen and their story is published', 5, null, 'Admin publishes the story', 20),
  ('research_published',   'earn', 'Your research entry is published', 25, null, 'Admin publishes the entry', 30),
  ('volunteer_hours',      'earn', 'Logged volunteer hours, with proof', 2, '{value} per hour', 'Admin approves the log', 40),
  ('activity',             'earn', 'A Teens in Action activity completed, with a photo', 10, null, 'Admin approves the log', 50),
  ('featured_bonus',       'earn', 'Your story is chosen as the featured article', 15, '{value} bonus', 'Admin features it', 60),
  ('challenge',            'earn', 'Partner challenge (e.g. a Food Bank drive)', 10, 'Set per challenge', 'Admin approves the log', 70),
  ('volunteer_hours_monthly_cap', 'limit', 'Volunteer hours that can earn points each month', 20, null, null, 100),
  ('badge_bronze', 'badge', 'Bronze badge', 50, null, null, 200),
  ('badge_silver', 'badge', 'Silver badge', 100, null, null, 210),
  ('badge_gold',   'badge', 'Gold badge', 250, null, null, 220),
  ('points_per_dollar', 'limit', 'Points donated to a fundraiser for every $1', 100, null, null, 300)
on conflict (key) do nothing;

alter table public.points_settings enable row level security;
revoke all on public.points_settings from anon, authenticated;

create or replace function public.points_value(setting_key text)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select value from public.points_settings where key = setting_key), 0);
$$;

revoke all on function public.points_value(text) from public, anon, authenticated;

-- Public: the How Points Work page and point labels on the site.
create or replace function public.get_points_settings()
returns table (key text, kind text, label text, value integer, shown_as text, note text)
language sql
stable
security definer
set search_path = ''
as $$
  select key, kind, label, value, shown_as, note from public.points_settings order by sort_order, key;
$$;

revoke all on function public.get_points_settings() from public;
grant execute on function public.get_points_settings() to anon, authenticated;

-- The leaderboard and "this month" totals reset on the 1st (Pittsburgh time).
create or replace function public.month_start()
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select date_trunc('month', now() at time zone 'America/New_York') at time zone 'America/New_York';
$$;

-- Private site settings nobody can read from the browser (see README: email).
create table if not exists public.app_settings (
  key   text primary key,
  value text not null
);
alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated;

-- ─────────────────────────────────────────────
-- EMAIL OUTBOX: emails the site needs to send (parent approvals, "you were
-- added to a story", consent withdrawn). The database only queues them;
-- api/send-emails.js (a Vercel function) sends them. Admins can see the queue
-- and copy approval links in the admin panel if email isn't set up yet.
-- ─────────────────────────────────────────────
create table if not exists public.email_outbox (
  id              bigint generated always as identity primary key,
  created_at      timestamptz not null default now(),
  to_email        text not null,
  kind            text not null check (kind in ('parent_approval', 'approval_in_account',
                                                'story_member_added', 'consent_withdrawn',
                                                'donation_to_review')),
  data            jsonb not null default '{}'::jsonb,
  sent_at         timestamptz,
  attempts        integer not null default 0,
  last_attempt_at timestamptz,
  last_error      text
);

create index if not exists email_outbox_unsent_idx on public.email_outbox (id) where sent_at is null;

-- Upgrade older tables to the current list of email kinds.
alter table public.email_outbox drop constraint if exists email_outbox_kind_check;
alter table public.email_outbox add constraint email_outbox_kind_check
  check (kind in ('parent_approval', 'approval_in_account', 'story_member_added', 'consent_withdrawn',
                  'donation_to_review'));

alter table public.email_outbox enable row level security;
revoke all on public.email_outbox from anon, authenticated;
grant select on public.email_outbox to authenticated;

drop policy if exists "Admins can view the email outbox" on public.email_outbox;
create policy "Admins can view the email outbox"
  on public.email_outbox for select to authenticated
  using ((select public.is_admin()));

create or replace function public.queue_email(to_address text, email_kind text, email_data jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.email_outbox (to_email, kind, data)
  select lower(trim(to_address)), email_kind, coalesce(email_data, '{}'::jsonb)
  where nullif(trim(to_address), '') is not null;
$$;

create or replace function public.notify_admins(email_kind text, email_data jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.email_outbox (to_email, kind, data)
  select lower(p.email), email_kind, coalesce(email_data, '{}'::jsonb)
  from public.profiles p where p.is_admin and p.email is not null;
$$;

revoke all on function public.queue_email(text, text, jsonb) from public, anon, authenticated;
revoke all on function public.notify_admins(text, jsonb) from public, anon, authenticated;

-- Used only by api/send-emails.js, which knows the secret stored with:
--   insert into public.app_settings (key, value) values ('email_worker_secret', '<long random text>')
--   on conflict (key) do update set value = excluded.value;
create or replace function public.check_worker_secret(worker_secret text)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_secret text := (select value from public.app_settings where key = 'email_worker_secret');
begin
  if coalesce(v_secret, '') = '' or worker_secret is distinct from v_secret then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
end;
$$;

create or replace function public.email_worker_claim(worker_secret text, max_count integer default 20)
returns table (id bigint, to_email text, kind text, data jsonb)
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.check_worker_secret(worker_secret);
  return query
  update public.email_outbox o
     set attempts = o.attempts + 1, last_attempt_at = now()
   where o.id in (
     select x.id from public.email_outbox x
      where x.sent_at is null and x.attempts < 5
        and (x.last_attempt_at is null or x.last_attempt_at < now() - interval '10 minutes')
      order by x.id
      limit least(greatest(max_count, 1), 50)
      for update skip locked)
  returning o.id, o.to_email, o.kind, o.data;
end;
$$;

create or replace function public.email_worker_done(worker_secret text, email_id bigint, error_text text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.check_worker_secret(worker_secret);
  update public.email_outbox o
     set sent_at = case when error_text is null then now() end,
         last_error = left(error_text, 1000)
   where o.id = email_id;
end;
$$;

revoke all on function public.check_worker_secret(text) from public, anon, authenticated;
revoke all on function public.email_worker_claim(text, integer) from public;
revoke all on function public.email_worker_done(text, bigint, text) from public;
grant execute on function public.email_worker_claim(text, integer) to anon, authenticated;
grant execute on function public.email_worker_done(text, bigint, text) to anon, authenticated;

-- ─────────────────────────────────────────────
-- STORY MEMBERS: the teens a story is about. A single story has one member;
-- a group story has 2-15. Each member needs consent (not_needed for 18+,
-- otherwise their parent's approval), and so does the photo.
--   consent:       not_needed | pending | approved | declined | withdrawn | legacy
--   photo_consent: not_needed | pending | approved | declined | legacy
--   ('legacy' = published before parent consent existed; flagged for admins)
-- user_id links the member to their account once an admin confirms it;
-- match_user_id/match_status track a suggested account match:
--   proposed (teen asked) -> accepted (teen said "that's me") -> admin confirms;
--   not_me (teen said no) / rejected (admin said no).
-- ─────────────────────────────────────────────
create table if not exists public.story_members (
  id                  bigint generated always as identity primary key,
  created_at          timestamptz not null default now(),
  story_id            bigint not null references public.stories (id) on delete cascade,
  first_name          text not null check (char_length(first_name) between 1 and 100),
  last_initial        text check (last_initial ~ '^[[:alpha:]]$'),
  grade_level         text check (grade_level in ('6th', '7th', '8th', '9th', '10th', '11th', '12th', 'Other')),
  school              text check (char_length(school) <= 200),
  role                text check (char_length(role) <= 200),
  is_adult            boolean not null default false,
  parent_email        text check (char_length(parent_email) <= 320),
  submitter_is_parent boolean not null default false,
  consent             text not null default 'pending'
                      check (consent in ('not_needed', 'pending', 'approved', 'declined', 'withdrawn', 'legacy')),
  photo_consent       text not null default 'not_needed'
                      check (photo_consent in ('not_needed', 'pending', 'approved', 'declined', 'legacy')),
  user_id             uuid references public.profiles (id) on delete set null,
  match_user_id       uuid references public.profiles (id) on delete set null,
  match_status        text check (match_status in ('proposed', 'accepted', 'not_me', 'rejected')),
  removed             boolean not null default false,
  removed_reason      text check (char_length(removed_reason) <= 500)
);

create index if not exists story_members_story_id_idx on public.story_members (story_id);
create index if not exists story_members_user_id_idx on public.story_members (user_id);
create index if not exists story_members_match_user_id_idx on public.story_members (match_user_id);

-- Stories from before this upgrade get their one member. Under-18 stories that
-- were already live stay live, marked 'legacy' for admins to review; ones still
-- waiting for review now wait for a parent (admins can request it by email).
with added as (
  insert into public.story_members (story_id, first_name, last_initial, grade_level, school, user_id,
                                    is_adult, consent, photo_consent)
  select s.id,
         left(split_part(trim(s.teen_name), ' ', 1), 100),
         case when position(' ' in trim(s.teen_name)) > 0
              then nullif(regexp_replace(upper(left(regexp_replace(trim(s.teen_name), '^.*\s+', ''), 1)), '[^[:alpha:]]', '', 'g'), '') end,
         s.grade_level, s.school,
         case when s.submission_type = 'self' then s.user_id end,
         s.teen_age >= 18,
         case when s.teen_age >= 18 then 'not_needed' when s.status = 'published' then 'legacy' else 'pending' end,
         case when s.photo_path is null or s.teen_age >= 18 then 'not_needed'
              when s.status = 'published' then 'legacy' else 'pending' end
  from public.stories s
  where s.story_type = 'single' and s.teen_name is not null
    and not exists (select 1 from public.story_members m where m.story_id = s.id)
  returning story_id
)
update public.stories s
   set status = case when s.status = 'ready' and s.teen_age < 18 then 'waiting_parent' else s.status end,
       photo_approved = s.photo_path is not null and (s.teen_age >= 18 or s.status = 'published')
 where s.id in (select story_id from added);

alter table public.story_members enable row level security;

-- Written only through the functions below.
revoke all on public.story_members from anon, authenticated;
grant select on public.story_members to authenticated;

drop policy if exists "Members, submitters and admins can view story members" on public.story_members;
create policy "Members, submitters and admins can view story members"
  on public.story_members for select to authenticated
  using (
    (select public.is_admin())
    or user_id = (select auth.uid())
    or match_user_id = (select auth.uid())
    or exists (select 1 from public.stories s where s.id = story_id and s.user_id = (select auth.uid()))
  );

-- ─────────────────────────────────────────────
-- CONSENT
-- consent_requests: one per approval asked of a parent (account, a story
--   member, or research). The token is the secret in the email link; links
--   expire after 14 days. A resend closes the older request.
-- consent_records: every decision (approved / declined / withdrawn / verified
--   by an admin), with the parent's email and time. Admins only.
-- parent_links: Parent accounts linked to their teen with the teen's code.
-- ─────────────────────────────────────────────
create table if not exists public.consent_requests (
  id              bigint generated always as identity primary key,
  token           uuid not null unique default gen_random_uuid(),
  created_at      timestamptz not null default now(),
  expires_at      timestamptz not null default now() + interval '14 days',
  kind            text not null check (kind in ('account', 'story', 'research')),
  parent_email    text not null check (char_length(parent_email) <= 320),
  teen_id         uuid references public.profiles (id) on delete cascade,
  story_member_id bigint references public.story_members (id) on delete cascade,
  research_id     bigint references public.research (id) on delete cascade,
  includes_photo  boolean not null default false,
  closed          boolean not null default false,
  decided_at      timestamptz,
  story_decision  text check (story_decision in ('approved', 'declined', 'withdrawn')),
  photo_decision  text check (photo_decision in ('approved', 'declined', 'withdrawn'))
);

create index if not exists consent_requests_teen_id_idx on public.consent_requests (teen_id);
create index if not exists consent_requests_member_idx on public.consent_requests (story_member_id);
create index if not exists consent_requests_research_idx on public.consent_requests (research_id);
create index if not exists consent_requests_email_idx on public.consent_requests (lower(parent_email));

create table if not exists public.consent_records (
  id              bigint generated always as identity primary key,
  created_at      timestamptz not null default now(),
  request_id      bigint references public.consent_requests (id) on delete set null,
  parent_email    text not null,
  teen_id         uuid references public.profiles (id) on delete set null,
  story_member_id bigint references public.story_members (id) on delete set null,
  story_id        bigint references public.stories (id) on delete set null,
  research_id     bigint references public.research (id) on delete set null,
  what            text not null check (what in ('account', 'story', 'photo', 'research')),
  decision        text not null check (decision in ('approved', 'declined', 'withdrawn', 'verified_by_admin')),
  via             text not null check (via in ('email_link', 'parent_account', 'admin'))
);

create table if not exists public.parent_links (
  parent_id  uuid not null references public.profiles (id) on delete cascade,
  teen_id    uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (parent_id, teen_id)
);

alter table public.consent_requests enable row level security;
alter table public.consent_records enable row level security;
alter table public.parent_links enable row level security;

revoke all on public.consent_requests from anon, authenticated;
revoke all on public.consent_records from anon, authenticated;
revoke all on public.parent_links from anon, authenticated;
grant select on public.consent_requests, public.consent_records, public.parent_links to authenticated;

drop policy if exists "Admins can view consent requests" on public.consent_requests;
create policy "Admins can view consent requests"
  on public.consent_requests for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Admins can view consent records" on public.consent_records;
create policy "Admins can view consent records"
  on public.consent_records for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Parents, teens and admins can view links" on public.parent_links;
create policy "Parents, teens and admins can view links"
  on public.parent_links for select to authenticated
  using (parent_id = (select auth.uid()) or teen_id = (select auth.uid()) or (select public.is_admin()));

-- ─────────────────────────────────────────────
-- POINTS ENTRIES: every point a member earns or loses. Totals (monthly and
-- all-time) are always added up from approved entries; profiles.points is
-- just a copy of the all-time total kept up to date by a trigger.
--   story_published / nomination_published / research_published /
--   featured_bonus: added automatically when an admin publishes or features.
--   volunteer_hours / activity / challenge: "Log my impact" form, admin approves.
--   adjustment: an admin changed the total by hand.
-- status: pending | approved | rejected | removed (auto_removed = taken back
-- automatically because the story was taken down; restored if it returns).
-- ─────────────────────────────────────────────
create table if not exists public.points_entries (
  id                  bigint generated always as identity primary key,
  created_at          timestamptz not null default now(),
  user_id             uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  action              text not null check (action in ('story_published', 'nomination_published', 'research_published',
                                                      'featured_bonus', 'volunteer_hours', 'activity', 'challenge', 'adjustment')),
  points              integer not null default 0,
  status              text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'removed')),
  auto_removed        boolean not null default false,
  description         text check (char_length(description) between 1 and 500),
  activity_date       date,
  hours               numeric(4, 1) check (hours > 0 and hours <= 24),
  challenge_name      text check (char_length(challenge_name) <= 200),
  proof_photo_path    text check (char_length(proof_photo_path) <= 500),
  proof_contact_name  text check (char_length(proof_contact_name) <= 200),
  proof_contact_email text check (char_length(proof_contact_email) <= 320),
  story_id            bigint references public.stories (id) on delete cascade,
  research_id         bigint references public.research (id) on delete cascade,
  approved_by         uuid references public.profiles (id) on delete set null,
  decided_at          timestamptz,
  reject_reason       text check (char_length(reject_reason) <= 500)
);

create index if not exists points_entries_user_id_idx on public.points_entries (user_id);
create index if not exists points_entries_pending_idx on public.points_entries (id) where status = 'pending';
create unique index if not exists points_entries_story_uq
  on public.points_entries (user_id, action, story_id) where story_id is not null;
create unique index if not exists points_entries_research_uq
  on public.points_entries (user_id, action, research_id) where research_id is not null;

alter table public.points_entries enable row level security;

-- Members log impact with these columns only; status, points and approval are
-- set by the trigger below and by admins.
revoke all on public.points_entries from anon, authenticated;
grant select on public.points_entries to authenticated;
grant insert (action, description, activity_date, hours, challenge_name,
              proof_photo_path, proof_contact_name, proof_contact_email)
  on public.points_entries to authenticated;

drop policy if exists "Users can view their own points" on public.points_entries;
create policy "Users can view their own points"
  on public.points_entries for select to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists "Admins can view all points" on public.points_entries;
create policy "Admins can view all points"
  on public.points_entries for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Teens can log impact" on public.points_entries;
create policy "Teens can log impact"
  on public.points_entries for insert to authenticated
  with check (
    user_id = (select auth.uid())
    and action in ('volunteer_hours', 'activity', 'challenge')
    and (select public.can_earn_points((select auth.uid())))
  );

-- Checks a "Log my impact" entry and fills in its suggested points.
create or replace function public.points_entry_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.action not in ('volunteer_hours', 'activity', 'challenge') then
    return new;
  end if;
  new.status := 'pending';
  new.approved_by := null;
  new.decided_at := null;
  new.reject_reason := null;
  new.auto_removed := false;
  new.story_id := null;
  new.research_id := null;
  new.description := nullif(trim(new.description), '');
  new.challenge_name := nullif(trim(new.challenge_name), '');
  new.proof_contact_name := nullif(trim(new.proof_contact_name), '');
  new.proof_contact_email := lower(nullif(trim(new.proof_contact_email), ''));
  if new.description is null then
    raise exception 'Please say what you did';
  end if;
  if new.activity_date is null or new.activity_date > current_date + 1 or new.activity_date < current_date - 365 then
    raise exception 'Please enter the date you did this (within the last year)';
  end if;
  if new.proof_photo_path is not null and split_part(new.proof_photo_path, '/', 1) <> new.user_id::text then
    raise exception 'Invalid photo';
  end if;
  if new.proof_contact_email is not null and new.proof_contact_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Please check the adult contact''s email';
  end if;
  if new.proof_photo_path is null and (new.proof_contact_name is null or new.proof_contact_email is null) then
    raise exception 'Add a photo, or the name and email of an adult who can confirm it';
  end if;
  if new.action = 'activity' and new.proof_photo_path is null then
    raise exception 'A Teens in Action activity needs a photo';
  end if;
  if new.action = 'challenge' and new.challenge_name is null then
    raise exception 'Please say which partner challenge this was';
  end if;
  if new.action = 'volunteer_hours' then
    if new.hours is null then
      raise exception 'Please enter how many hours you volunteered';
    end if;
    new.points := floor(new.hours * public.points_value('volunteer_hours'));
  else
    new.points := public.points_value(new.action);
  end if;
  return new;
end;
$$;

drop trigger if exists points_entry_before_insert on public.points_entries;
create trigger points_entry_before_insert
  before insert on public.points_entries
  for each row execute function public.points_entry_before_insert();

-- Approved points for a member, all-time (since = null) or since a time.
create or replace function public.points_total(member_id uuid, since timestamptz)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(points), 0)::integer from public.points_entries
  where user_id = member_id and status = 'approved' and (since is null or decided_at >= since);
$$;

revoke all on function public.points_total(uuid, timestamptz) from public, anon, authenticated;

-- Keep profiles.points equal to the all-time total.
create or replace function public.points_entry_changed()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.profiles p set points = public.points_total(p.id, null)
   where p.id in (new.user_id, old.user_id);
  return null;
end;
$$;

drop trigger if exists points_entry_changed on public.points_entries;
create trigger points_entry_changed
  after insert or update or delete on public.points_entries
  for each row execute function public.points_entry_changed();

-- Points set by hand before the points history existed become one starting entry.
insert into public.points_entries (user_id, action, points, status, description, decided_at)
select p.id, 'adjustment', p.points, 'approved', 'Points from before the points history', p.created_at
from public.profiles p
where p.points <> 0 and not exists (select 1 from public.points_entries e where e.user_id = p.id);

revoke all on function public.points_entry_before_insert() from public, anon, authenticated;
revoke all on function public.points_entry_changed() from public, anon, authenticated;

-- Give (want = true) or take back (want = false) an automatic award. Safe to
-- call repeatedly: each story/research gives each member each award once.
create or replace function public.set_auto_points(member_id uuid, award text, for_story bigint,
                                                  for_research bigint, want boolean, what text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if want then
    insert into public.points_entries (user_id, action, points, status, description, story_id, research_id, decided_at)
    values (member_id, award, public.points_value(award), 'approved', left(what, 500), for_story, for_research, now())
    on conflict do nothing;
    update public.points_entries e set status = 'approved', auto_removed = false, decided_at = now()
     where e.user_id = member_id and e.action = award
       and e.story_id is not distinct from for_story and e.research_id is not distinct from for_research
       and e.status = 'removed' and e.auto_removed;
  else
    update public.points_entries e set status = 'removed', auto_removed = true
     where e.user_id = member_id and e.action = award
       and e.story_id is not distinct from for_story and e.research_id is not distinct from for_research
       and e.status = 'approved';
  end if;
end;
$$;

-- Bring a story's automatic points in line with its status, members and
-- featured flag (each member with an account gets the full story points).
create or replace function public.sync_story_points(p_story_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.stories%rowtype;
  m record;
  v_live boolean;
  v_what text;
begin
  select * into s from public.stories where id = p_story_id;
  if not found then
    return;
  end if;
  v_what := coalesce(s.group_name, 'Story on the Wall of Fame');
  for m in select * from public.story_members where story_id = p_story_id and user_id is not null loop
    v_live := s.status = 'published' and not m.removed
              and m.consent in ('not_needed', 'approved', 'legacy') and public.can_earn_points(m.user_id);
    perform public.set_auto_points(m.user_id, 'story_published', p_story_id, null, v_live, v_what);
    perform public.set_auto_points(m.user_id, 'featured_bonus', p_story_id, null, v_live and s.featured, 'Featured story');
  end loop;
  -- Anyone no longer linked to the story loses its points.
  update public.points_entries e set status = 'removed', auto_removed = true
   where e.story_id = p_story_id and e.status = 'approved' and e.action in ('story_published', 'featured_bonus')
     and e.user_id not in (select sm.user_id from public.story_members sm
                            where sm.story_id = p_story_id and sm.user_id is not null);
  -- The nominator, for a published nomination of someone else.
  if s.story_type = 'single' and s.submission_type = 'nominee' then
    perform public.set_auto_points(s.user_id, 'nomination_published', p_story_id, null,
      s.status = 'published'
      and exists (select 1 from public.story_members sm where sm.story_id = p_story_id and not sm.removed
                  and sm.consent in ('not_needed', 'approved', 'legacy'))
      and not exists (select 1 from public.story_members sm where sm.story_id = p_story_id and sm.user_id = s.user_id)
      and public.can_earn_points(s.user_id),
      'Nominated a teen');
  end if;
end;
$$;

create or replace function public.sync_research_points(p_research_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r public.research%rowtype;
begin
  select * into r from public.research where id = p_research_id;
  if found then
    perform public.set_auto_points(r.user_id, 'research_published', null, r.id,
      r.status = 'approved' and public.can_earn_points(r.user_id), 'Research: ' || r.title);
  end if;
end;
$$;

revoke all on function public.set_auto_points(uuid, text, bigint, bigint, boolean, text) from public, anon, authenticated;
revoke all on function public.sync_story_points(bigint) from public, anon, authenticated;
revoke all on function public.sync_research_points(bigint) from public, anon, authenticated;

-- Admin Points queue: decision = 'approve' | 'reject' | 'remove' | 'adjust'.
-- Approving volunteer hours without a points value applies the monthly cap.
create or replace function public.admin_review_points(entry_id bigint, decision text,
                                                      new_points integer default null, reason text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  e public.points_entries%rowtype;
  v_used numeric;
  v_points integer;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into e from public.points_entries where id = entry_id for update;
  if not found then
    raise exception 'Points entry % not found', entry_id;
  end if;
  reason := nullif(trim(reason), '');

  if decision = 'approve' then
    if e.status not in ('pending', 'rejected') then
      raise exception 'Only pending or rejected logs can be approved';
    end if;
    if not public.can_earn_points(e.user_id) then
      raise exception 'Only approved Teen accounts can earn points';
    end if;
    if new_points is not null then
      v_points := new_points;
    elsif e.action = 'volunteer_hours' then
      select coalesce(sum(x.hours), 0) into v_used from public.points_entries x
       where x.user_id = e.user_id and x.action = 'volunteer_hours' and x.status = 'approved' and x.id <> e.id
         and date_trunc('month', x.activity_date) = date_trunc('month', e.activity_date);
      v_points := floor(greatest(0, least(e.hours, public.points_value('volunteer_hours_monthly_cap') - v_used))
                        * public.points_value('volunteer_hours'));
    else
      v_points := e.points;
    end if;
    update public.points_entries x
       set status = 'approved', points = v_points, approved_by = (select auth.uid()), decided_at = now(), reject_reason = null
     where x.id = entry_id;
  elsif decision = 'reject' then
    if e.status <> 'pending' then
      raise exception 'Only pending logs can be rejected';
    end if;
    if reason is null then
      raise exception 'Please give a reason';
    end if;
    update public.points_entries x
       set status = 'rejected', reject_reason = left(reason, 500), approved_by = (select auth.uid()), decided_at = now()
     where x.id = entry_id;
  elsif decision = 'remove' then
    if e.status <> 'approved' then
      raise exception 'Only approved points can be removed';
    end if;
    if reason is null then
      raise exception 'Please give a reason';
    end if;
    update public.points_entries x
       set status = 'removed', auto_removed = false, reject_reason = left(reason, 500), approved_by = (select auth.uid())
     where x.id = entry_id;
  elsif decision = 'adjust' then
    if e.status <> 'approved' or new_points is null then
      raise exception 'Enter the new points for an approved entry';
    end if;
    update public.points_entries x set points = new_points where x.id = entry_id;
  else
    raise exception 'Unknown decision %', decision;
  end if;
  select * into e from public.points_entries where id = entry_id;
  return to_jsonb(e);
end;
$$;

revoke all on function public.admin_review_points(bigint, text, integer, text) from public, anon;
grant execute on function public.admin_review_points(bigint, text, integer, text) to authenticated;

-- Home page leaderboard: this month's approved points, Teen accounts only,
-- shown as first name + last initial and the biggest thing they did.
create or replace function public.get_leaderboard(max_rows integer default 5)
returns table (profile_id uuid, name text, did text, points integer)
language sql
stable
security definer
set search_path = ''
as $$
  with month as (
    select e.user_id, e.points, e.description, e.action
    from public.points_entries e
    where e.status = 'approved' and e.decided_at >= public.month_start()
  ), totals as (
    select user_id, sum(points)::integer as points from month group by user_id
  )
  select p.id, public.short_name(p.name),
         coalesce((select m.description from month m
                   where m.user_id = t.user_id and m.action <> 'adjustment' and m.points > 0
                   order by m.points desc limit 1), 'Doing good in the community'),
         t.points
  from totals t join public.profiles p on p.id = t.user_id
  where t.points > 0 and public.can_earn_points(p.id)
  order by t.points desc, p.created_at
  limit least(greatest(max_rows, 1), 20);
$$;

revoke all on function public.get_leaderboard(integer) from public;
grant execute on function public.get_leaderboard(integer) to anon, authenticated;

-- Public profile (profile.html): only for cleared Teen accounts, and only
-- first name + last initial and points. Never age, email or school.
create or replace function public.get_public_profile(profile_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
           'name', public.short_name(p.name),
           'points_all_time', public.points_total(p.id, null),
           'points_this_month', public.points_total(p.id, public.month_start()),
           'member_since', p.created_at)
  from public.profiles p
  where p.id = profile_id and public.can_earn_points(p.id);
$$;

revoke all on function public.get_public_profile(uuid) from public;
grant execute on function public.get_public_profile(uuid) to anon, authenticated;

-- ─────────────────────────────────────────────
-- CONSENT FUNCTIONS
-- ─────────────────────────────────────────────
-- Ask a parent for approval and queue the email. kind: account | story | research.
create or replace function public.create_consent_request(p_kind text, p_parent_email text, p_teen_id uuid,
                                                         p_member_id bigint, p_research_id bigint, p_includes_photo boolean)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
  v_token uuid;
  v_expires timestamptz;
  v_teen uuid := p_teen_id;
  v_first text;
  v_item text;
  v_linked boolean;
begin
  if nullif(trim(p_parent_email), '') is null then
    raise exception 'No parent email on file';
  end if;
  -- A newer request replaces any unanswered older one for the same thing.
  update public.consent_requests c set closed = true
   where not c.closed and c.decided_at is null and c.kind = p_kind
     and ((p_kind = 'account' and c.teen_id = p_teen_id)
       or (p_kind = 'story' and c.story_member_id = p_member_id)
       or (p_kind = 'research' and c.research_id = p_research_id));

  if p_kind = 'story' then
    select m.first_name, coalesce(v_teen, m.user_id), coalesce(s.group_name, 'a story about ' || m.first_name)
      into v_first, v_teen, v_item
      from public.story_members m join public.stories s on s.id = m.story_id
     where m.id = p_member_id;
  else
    select split_part(trim(p.name), ' ', 1) into v_first from public.profiles p where p.id = p_teen_id;
    if p_kind = 'research' then
      select r.title into v_item from public.research r where r.id = p_research_id;
    end if;
  end if;

  insert into public.consent_requests (kind, parent_email, teen_id, story_member_id, research_id, includes_photo)
  values (p_kind, lower(trim(p_parent_email)), v_teen, p_member_id, p_research_id, coalesce(p_includes_photo, false))
  returning id, token, expires_at into v_id, v_token, v_expires;

  -- Parents with a linked account approve on the site instead of by link.
  v_linked := v_teen is not null and exists (
    select 1 from public.parent_links l join public.profiles pp on pp.id = l.parent_id
     where l.teen_id = v_teen and lower(pp.email) = lower(trim(p_parent_email)));
  perform public.queue_email(p_parent_email,
    case when v_linked then 'approval_in_account' else 'parent_approval' end,
    jsonb_strip_nulls(jsonb_build_object(
      'token', case when not v_linked then v_token end,
      'kind', p_kind, 'teen_first_name', v_first, 'item', v_item,
      'includes_photo', coalesce(p_includes_photo, false), 'expires_at', v_expires)));
  return v_id;
end;
$$;

create or replace function public.add_consent_record(r public.consent_requests, p_what text, p_decision text, p_via text)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.consent_records (request_id, parent_email, teen_id, story_member_id, story_id, research_id, what, decision, via)
  select r.id, r.parent_email, coalesce(r.teen_id, m.user_id), r.story_member_id, m.story_id, r.research_id, p_what, p_decision, p_via
  from (select 1) one left join public.story_members m on m.id = r.story_member_id;
$$;

-- Recalculate a story after a consent or member change:
--   waiting_parent while any member's approval is missing, ready once all are in;
--   removed if nobody with consent is left; photo shown only if every parent
--   asked said yes (one "no" removes it). Then update its points.
create or replace function public.refresh_story(p_story_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_active integer;
  v_pending integer;
begin
  select count(*) filter (where not m.removed and m.consent not in ('declined', 'withdrawn')),
         count(*) filter (where not m.removed and m.consent = 'pending')
    into v_active, v_pending
    from public.story_members m where m.story_id = p_story_id;

  update public.stories s
     set photo_approved = s.photo_path is not null and not exists (
           select 1 from public.story_members m
            where m.story_id = p_story_id and not m.removed and m.photo_consent in ('pending', 'declined')),
         status = case
           when v_active = 0 and s.status in ('submitted', 'waiting_parent', 'ready', 'published') then 'removed'
           when s.status in ('submitted', 'waiting_parent', 'ready')
             then case when v_pending > 0 then 'waiting_parent' else 'ready' end
           else s.status end
   where s.id = p_story_id;
  perform public.sync_story_points(p_story_id);
end;
$$;

-- A parent's answer (by email link, parent account or admin).
create or replace function public.decide_consent(p_request_id bigint, p_story_ok boolean, p_photo_ok boolean, p_via text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r public.consent_requests%rowtype;
  v_photo text;
  v_story bigint;
begin
  select * into r from public.consent_requests where id = p_request_id for update;
  if not found then
    raise exception 'This approval link isn''t valid';
  end if;
  if r.closed then
    raise exception 'This request was replaced by a newer one. Please use the newest email.';
  end if;
  if r.decided_at is not null then
    raise exception 'This request was already answered';
  end if;
  if r.expires_at < now() then
    raise exception 'This approval link has expired. Your teen can send a new one from their account.';
  end if;
  if p_story_ok is null then
    raise exception 'Please choose Approve or Decline';
  end if;
  v_photo := case when not r.includes_photo then null
                  when p_story_ok and coalesce(p_photo_ok, false) then 'approved' else 'declined' end;

  update public.consent_requests c
     set decided_at = now(),
         story_decision = case when p_story_ok then 'approved' else 'declined' end,
         photo_decision = v_photo
   where c.id = r.id;
  select * into r from public.consent_requests where id = p_request_id;

  if r.kind = 'account' then
    update public.profiles p set parent_approved = p_story_ok where p.id = r.teen_id;
    perform public.add_consent_record(r, 'account', r.story_decision, p_via);
  elsif r.kind = 'story' then
    update public.story_members m
       set consent = r.story_decision,
           photo_consent = case when r.includes_photo then v_photo else m.photo_consent end
     where m.id = r.story_member_id
    returning m.story_id into v_story;
    perform public.add_consent_record(r, 'story', r.story_decision, p_via);
    if r.includes_photo then
      perform public.add_consent_record(r, 'photo', v_photo, p_via);
    end if;
    perform public.refresh_story(v_story);
  else
    update public.research x
       set status = case when not p_story_ok then 'removed'
                         when x.status = 'waiting_parent' then 'pending' else x.status end,
           photo_approved = case when x.photo_path is null then x.photo_approved else coalesce(v_photo = 'approved', false) end
     where x.id = r.research_id;
    perform public.add_consent_record(r, 'research', r.story_decision, p_via);
    if r.includes_photo then
      perform public.add_consent_record(r, 'photo', v_photo, p_via);
    end if;
    perform public.sync_research_points(r.research_id);
  end if;
end;
$$;

-- "Remove my teen's story or photo": hides it right away and tells admins.
-- what = 'story' (the whole story, or the teen's place in a group story) | 'photo'.
create or replace function public.withdraw_consent(p_request_id bigint, p_what text, p_via text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r public.consent_requests%rowtype;
  v_story bigint;
begin
  select * into r from public.consent_requests where id = p_request_id for update;
  if not found then
    raise exception 'This link isn''t valid';
  end if;
  if r.kind = 'account' then
    raise exception 'To close your teen''s account, please contact MSG Teens (see the About page).';
  end if;
  if p_what not in ('story', 'photo') then
    raise exception 'Choose the story or the photo';
  end if;
  if r.story_decision is distinct from 'approved' then
    raise exception 'There is nothing approved to remove';
  end if;
  if p_what = 'photo' and r.photo_decision is distinct from 'approved' then
    raise exception 'The photo is not being shown';
  end if;

  if p_what = 'story' then
    update public.consent_requests c
       set story_decision = 'withdrawn',
           photo_decision = case when c.photo_decision = 'approved' then 'withdrawn' else c.photo_decision end
     where c.id = r.id;
  else
    update public.consent_requests c set photo_decision = 'withdrawn' where c.id = r.id;
  end if;

  if r.kind = 'story' then
    update public.story_members m
       set consent = case when p_what = 'story' then 'withdrawn' else m.consent end,
           photo_consent = case when m.photo_consent = 'not_needed' then 'not_needed' else 'declined' end
     where m.id = r.story_member_id
    returning m.story_id into v_story;
    perform public.refresh_story(v_story);
  else
    update public.research x
       set status = case when p_what = 'story' then 'removed' else x.status end,
           photo_approved = false
     where x.id = r.research_id;
    perform public.sync_research_points(r.research_id);
  end if;

  perform public.add_consent_record(r, case when p_what = 'photo' then 'photo' when r.kind = 'research' then 'research' else 'story' end,
                                    'withdrawn', p_via);
  if p_what = 'story' and r.photo_decision = 'approved' then
    perform public.add_consent_record(r, 'photo', 'withdrawn', p_via);
  end if;
  perform public.notify_admins('consent_withdrawn', jsonb_strip_nulls(jsonb_build_object(
    'what', p_what, 'kind', r.kind, 'story_id', v_story, 'research_id', r.research_id)));
end;
$$;

-- What a parent sees about a request (no private details of anyone else).
create or replace function public.consent_request_details(r public.consent_requests)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id', r.id,
    'kind', r.kind,
    'created_at', r.created_at,
    'expires_at', r.expires_at,
    'expired', r.expires_at < now(),
    'closed', r.closed,
    'decided_at', r.decided_at,
    'story_decision', r.story_decision,
    'photo_decision', r.photo_decision,
    'includes_photo', r.includes_photo,
    'teen', case when r.kind = 'story'
                 then (select m.first_name || coalesce(' ' || m.last_initial || '.', '')
                       from public.story_members m where m.id = r.story_member_id)
                 else (select public.short_name(p.name) from public.profiles p where p.id = r.teen_id) end,
    'story', (select jsonb_build_object(
                'story_type', s.story_type, 'submission_type', s.submission_type, 'group_name', s.group_name,
                'organization', s.organization, 'role', m.role, 'body', s.body, 'why_important', s.why_important,
                'photo_path', case when r.includes_photo and not r.closed and (r.photo_decision is null or r.photo_decision = 'approved') then s.photo_path end,
                'photo_description', s.photo_description, 'status', s.status)
              from public.story_members m join public.stories s on s.id = m.story_id
              where r.kind = 'story' and m.id = r.story_member_id),
    'research', (select jsonb_build_object(
                   'title', x.title, 'topic', x.topic, 'question', x.question, 'findings', x.findings,
                   'photo_path', case when r.includes_photo and not r.closed and (r.photo_decision is null or r.photo_decision = 'approved') then x.photo_path end,
                   'photo_description', x.photo_description, 'status', x.status)
                 from public.research x where r.kind = 'research' and x.id = r.research_id));
$$;

-- Email-link versions (consent.html?t=<token>): anyone holding the link.
create or replace function public.get_consent_request(link_token uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select public.consent_request_details(c) from public.consent_requests c where c.token = link_token;
$$;

create or replace function public.answer_consent_request(link_token uuid, approve boolean, approve_photo boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint := (select c.id from public.consent_requests c where c.token = link_token);
begin
  if v_id is null then
    raise exception 'This approval link isn''t valid';
  end if;
  perform public.decide_consent(v_id, approve, approve_photo, 'email_link');
  return public.get_consent_request(link_token);
end;
$$;

create or replace function public.withdraw_consent_request(link_token uuid, what text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint := (select c.id from public.consent_requests c where c.token = link_token);
begin
  if v_id is null then
    raise exception 'This link isn''t valid';
  end if;
  perform public.withdraw_consent(v_id, what, 'email_link');
  return public.get_consent_request(link_token);
end;
$$;

-- Parent-account versions (join.html "My teen's approvals"): requests sent to
-- this account's email, or about a teen linked to it.
create or replace function public.parent_can_act(r public.consent_requests)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles me where me.id = (select auth.uid())
                 and lower(me.email) = lower(r.parent_email))
      or exists (select 1 from public.parent_links l
                 where l.parent_id = (select auth.uid())
                   and l.teen_id = coalesce(r.teen_id, (select m.user_id from public.story_members m where m.id = r.story_member_id)));
$$;

create or replace function public.get_my_teen_approvals()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(public.consent_request_details(c) order by c.created_at desc), '[]'::jsonb)
  from (select * from public.consent_requests c
         where not c.closed and public.parent_can_act(c)
         order by c.created_at desc limit 100) c;
$$;

create or replace function public.parent_answer_consent(request_id bigint, approve boolean, approve_photo boolean default false)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not coalesce((select public.parent_can_act(c) from public.consent_requests c where c.id = request_id), false) then
    raise exception 'Only this teen''s parent can answer this' using errcode = '42501';
  end if;
  perform public.decide_consent(request_id, approve, approve_photo, 'parent_account');
end;
$$;

create or replace function public.parent_withdraw_consent(request_id bigint, what text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not coalesce((select public.parent_can_act(c) from public.consent_requests c where c.id = request_id), false) then
    raise exception 'Only this teen''s parent can do this' using errcode = '42501';
  end if;
  perform public.withdraw_consent(request_id, what, 'parent_account');
end;
$$;

-- A Parent account links to a teen with the code on the teen's Account page.
-- The parent's account email must be the parent email the teen gave.
create or replace function public.link_teen_account(link_code text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me public.profiles%rowtype;
  v_teen public.profiles%rowtype;
begin
  select * into v_me from public.profiles where id = (select auth.uid());
  if not found then
    raise exception 'Please log in' using errcode = '42501';
  end if;
  if v_me.role is distinct from 'parent' then
    raise exception 'Only Parent / Guardian accounts can link to a teen';
  end if;
  if public.consent_status(v_me) <> 'not_needed' then
    raise exception 'Parent accounts must belong to an adult. Add your birthdate first.';
  end if;
  select * into v_teen from public.profiles where parent_link_code = upper(trim(link_code));
  if not found then
    raise exception 'That code doesn''t match any teen account';
  end if;
  if lower(v_teen.parent_email) is distinct from lower(v_me.email) then
    raise exception 'Your account email must be the parent email your teen entered (%)',
      regexp_replace(v_teen.parent_email, '^(.).*@', '\1***@');
  end if;
  insert into public.parent_links (parent_id, teen_id) values (v_me.id, v_teen.id) on conflict do nothing;
  return public.short_name(v_teen.name);
end;
$$;

-- Teen's Account page: send the parent approval email again (optionally to a
-- corrected address). Limited to once every 10 minutes.
create or replace function public.resend_parent_approval(new_parent_email text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me public.profiles%rowtype;
  v_email text := lower(nullif(trim(new_parent_email), ''));
begin
  select * into v_me from public.profiles where id = (select auth.uid());
  if not found then
    raise exception 'Please log in' using errcode = '42501';
  end if;
  if public.consent_status(v_me) not in ('waiting', 'declined') then
    raise exception 'Your account doesn''t need parent approval';
  end if;
  if exists (select 1 from public.consent_requests c where c.kind = 'account' and c.teen_id = v_me.id
             and c.created_at > now() - interval '10 minutes') then
    raise exception 'We just sent an email. Please wait a few minutes before resending.';
  end if;
  if v_email is not null and v_email is distinct from v_me.parent_email then
    perform public.check_join_age(v_me.birthdate, v_email, v_me.email, v_me.role);
    update public.profiles p set parent_email = v_email, parent_approved = null where p.id = v_me.id;
  else
    v_email := v_me.parent_email;
    update public.profiles p set parent_approved = null where p.id = v_me.id;
  end if;
  perform public.create_consent_request('account', v_email, v_me.id, null, null, false);
end;
$$;

-- For accounts made before birthdates were asked: add it once.
create or replace function public.set_my_birthdate(new_birthdate date, new_parent_email text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_me public.profiles%rowtype;
  v_email text := lower(nullif(trim(new_parent_email), ''));
begin
  select * into v_me from public.profiles where id = (select auth.uid());
  if not found then
    raise exception 'Please log in' using errcode = '42501';
  end if;
  if v_me.birthdate is not null then
    raise exception 'Your birthdate is already saved';
  end if;
  perform public.check_join_age(new_birthdate, v_email, v_me.email, v_me.role);
  if public.age_years(new_birthdate) < 18 then
    update public.profiles p
       set birthdate = new_birthdate, parent_email = v_email, parent_approved = null,
           parent_link_code = coalesce(p.parent_link_code, public.new_link_code())
     where p.id = v_me.id;
    perform public.create_consent_request('account', v_email, v_me.id, null, null, false);
  else
    update public.profiles p set birthdate = new_birthdate where p.id = v_me.id;
  end if;
end;
$$;

revoke all on function public.create_consent_request(text, text, uuid, bigint, bigint, boolean) from public, anon, authenticated;
revoke all on function public.add_consent_record(public.consent_requests, text, text, text) from public, anon, authenticated;
revoke all on function public.refresh_story(bigint) from public, anon, authenticated;
revoke all on function public.decide_consent(bigint, boolean, boolean, text) from public, anon, authenticated;
revoke all on function public.withdraw_consent(bigint, text, text) from public, anon, authenticated;
revoke all on function public.consent_request_details(public.consent_requests) from public, anon, authenticated;
revoke all on function public.parent_can_act(public.consent_requests) from public, anon, authenticated;
revoke all on function public.get_consent_request(uuid) from public;
revoke all on function public.answer_consent_request(uuid, boolean, boolean) from public;
revoke all on function public.withdraw_consent_request(uuid, text) from public;
grant execute on function public.get_consent_request(uuid) to anon, authenticated;
grant execute on function public.answer_consent_request(uuid, boolean, boolean) to anon, authenticated;
grant execute on function public.withdraw_consent_request(uuid, text) to anon, authenticated;
revoke all on function public.get_my_teen_approvals() from public, anon;
revoke all on function public.parent_answer_consent(bigint, boolean, boolean) from public, anon;
revoke all on function public.parent_withdraw_consent(bigint, text) from public, anon;
revoke all on function public.link_teen_account(text) from public, anon;
revoke all on function public.resend_parent_approval(text) from public, anon;
revoke all on function public.set_my_birthdate(date, text) from public, anon;
grant execute on function public.get_my_teen_approvals() to authenticated;
grant execute on function public.parent_answer_consent(bigint, boolean, boolean) to authenticated;
grant execute on function public.parent_withdraw_consent(bigint, text) to authenticated;
grant execute on function public.link_teen_account(text) to authenticated;
grant execute on function public.resend_parent_approval(text) to authenticated;
grant execute on function public.set_my_birthdate(date, text) to authenticated;

-- ─────────────────────────────────────────────
-- SUBMITTING STORIES (submit.html) and linking members to accounts
-- ─────────────────────────────────────────────
-- Suggest accounts for unlinked members: same first name, last initial and
-- school as exactly one Teen account. The teen is asked "Approve or remove
-- yourself?" and an admin confirms. Run on submit (story) and sign-up (member).
create or replace function public.propose_member_matches(p_story_id bigint, p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  m record;
  v_count integer;
  v_match uuid;
begin
  for m in
    select sm.id, sm.first_name, sm.last_initial, sm.school, s.user_id as submitter_id,
           coalesce(s.group_name, s.teen_name) as story_name
      from public.story_members sm join public.stories s on s.id = sm.story_id
     where sm.user_id is null and sm.match_user_id is null and sm.match_status is null and not sm.removed
       and sm.last_initial is not null and sm.school is not null
       and sm.consent not in ('declined', 'withdrawn')
       and s.status not in ('rejected', 'removed')
       and (p_story_id is null or sm.story_id = p_story_id)
  loop
    select count(*), min(p.id::text)::uuid into v_count, v_match
      from public.profiles p
     where p.role = 'teen' and (p_user_id is null or p.id = p_user_id)
       and position(' ' in trim(p.name)) > 0
       and lower(split_part(trim(p.name), ' ', 1)) = lower(m.first_name)
       and upper(left(regexp_replace(trim(p.name), '^.*\s+', ''), 1)) = upper(m.last_initial)
       and lower(trim(p.school)) = lower(trim(m.school));
    if v_count = 1 then
      update public.story_members sm
         set match_user_id = v_match,
             match_status = case when v_match = m.submitter_id then 'accepted' else 'proposed' end
       where sm.id = m.id;
      if v_match <> m.submitter_id then
        perform public.queue_email((select p.email from public.profiles p where p.id = v_match),
          'story_member_added', jsonb_build_object('story_name', m.story_name));
      end if;
    end if;
  end loop;
end;
$$;

-- Save one member of a new story and ask their parent if they're under 18.
-- If the parent email given is the submitter's own, the submitter says they
-- are the parent: an admin must verify that before the story can go live.
create or replace function public.add_story_member(p_story_id bigint, p_member jsonb, p_submitter public.profiles,
                                                   p_has_photo boolean, p_user_id uuid default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_first text := nullif(trim(p_member ->> 'first_name'), '');
  v_last text := upper(left(nullif(trim(p_member ->> 'last_initial'), ''), 1));
  v_adult boolean := coalesce((p_member ->> 'is_adult')::boolean, false);
  v_parent text := lower(nullif(trim(p_member ->> 'parent_email'), ''));
  v_by_submitter boolean;
  v_id bigint;
begin
  if v_first is null then
    raise exception 'Please add each member''s first name';
  end if;
  if v_adult then
    v_parent := null;
  else
    if v_parent is null then
      raise exception 'Please add a parent''s email for %, who is under 18', v_first;
    end if;
    if v_parent !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
      raise exception 'Please check the parent email for %', v_first;
    end if;
  end if;
  v_by_submitter := v_parent is not null and v_parent = lower(p_submitter.email);

  insert into public.story_members (story_id, first_name, last_initial, grade_level, school, role, is_adult,
                                    parent_email, submitter_is_parent, consent, photo_consent, user_id)
  values (p_story_id, left(v_first, 100), v_last,
          nullif(p_member ->> 'grade_level', ''),
          left(nullif(trim(p_member ->> 'school'), ''), 200),
          left(nullif(trim(p_member ->> 'role'), ''), 200),
          v_adult, v_parent, v_by_submitter,
          case when v_adult then 'not_needed' else 'pending' end,
          case when v_adult or not p_has_photo then 'not_needed' else 'pending' end,
          p_user_id)
  returning id into v_id;

  if not v_adult and not v_by_submitter then
    perform public.create_consent_request('story', v_parent, p_user_id, v_id, null, p_has_photo);
  end if;
  return v_id;
end;
$$;

-- story: {story_type: 'single'|'group', submission_type: 'self'|'nominee',
--   teen_name, teen_age (nominee), grade_level, school, city_state (self),
--   parent_email + submitter_is_parent (nominee under 18), group_name,
--   organization, body, why_important, photo_path, photo_description, permission}
-- members (group only): [{first_name, last_initial, grade_level, school, role,
--   is_adult, parent_email}, ...] (2 to 15)
-- Returns {id, status}: status is waiting_parent or ready.
create or replace function public.submit_story(story jsonb, members jsonb default '[]'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_me public.profiles%rowtype;
  v_type text := coalesce(story ->> 'story_type', 'single');
  v_sub text := story ->> 'submission_type';
  v_photo text := nullif(trim(story ->> 'photo_path'), '');
  v_name text := nullif(trim(story ->> 'teen_name'), '');
  v_age integer;
  v_id bigint;
  v_member_id bigint;
  m jsonb;
begin
  if v_uid is null then
    raise exception 'Please log in to submit a story' using errcode = '42501';
  end if;
  if not public.can_contribute() then
    raise exception 'Your account needs a parent''s approval before you can submit stories' using errcode = '42501';
  end if;
  select * into v_me from public.profiles where id = v_uid;
  if v_type not in ('single', 'group') then
    raise exception 'Unknown story type';
  end if;
  if v_photo is not null and split_part(v_photo, '/', 1) <> v_uid::text then
    raise exception 'Invalid photo';
  end if;
  if not coalesce((story ->> 'permission')::boolean, false) then
    raise exception 'Please confirm you have permission to share this story';
  end if;

  if v_type = 'single' then
    if v_sub is null or v_sub not in ('self', 'nominee') then
      raise exception 'Please choose whose story this is';
    end if;
    if v_sub = 'self' then
      -- Your own age comes from your account, not the form.
      v_age := public.age_years(v_me.birthdate);
      if v_age is null then
        raise exception 'Please add your birthdate on your account page first';
      end if;
    else
      v_age := (nullif(trim(story ->> 'teen_age'), ''))::integer;
    end if;
    if v_age is null or v_age not between 5 and 25 then
      raise exception 'MSG Teens features teens and young adults (age 25 and under)';
    end if;
    insert into public.stories (user_id, status, story_type, submission_type, teen_name, teen_age, grade_level, school,
                                city_state, body, why_important, photo_path, photo_description, permission)
    values (v_uid, 'submitted', 'single', v_sub, v_name, v_age, nullif(story ->> 'grade_level', ''),
            nullif(trim(story ->> 'school'), ''),
            case when v_sub = 'self' then nullif(trim(story ->> 'city_state'), '') end,
            nullif(trim(story ->> 'body'), ''), nullif(trim(story ->> 'why_important'), ''),
            v_photo, nullif(trim(story ->> 'photo_description'), ''), true)
    returning id into v_id;

    m := jsonb_build_object(
      'first_name', split_part(v_name, ' ', 1),
      'last_initial', case when position(' ' in v_name) > 0
                           then regexp_replace(left(regexp_replace(v_name, '^.*\s+', ''), 1), '[^[:alpha:]]', '', 'g') end,
      'grade_level', story ->> 'grade_level', 'school', story ->> 'school', 'is_adult', v_age >= 18,
      'parent_email', case when v_sub = 'self' then v_me.parent_email
                           when coalesce((story ->> 'submitter_is_parent')::boolean, false) then v_me.email
                           else story ->> 'parent_email' end);
    if v_sub = 'self' and v_age < 18 and v_me.parent_email is null then
      raise exception 'Your account has no parent email on file';
    end if;
    if v_sub = 'nominee' and v_age < 18 and not coalesce((story ->> 'submitter_is_parent')::boolean, false)
       and lower(nullif(trim(story ->> 'parent_email'), '')) = lower(v_me.email) then
      raise exception 'Please enter the teen''s parent''s email, not your own (or tick "I am this teen''s parent")';
    end if;
    v_member_id := public.add_story_member(v_id, m, v_me, v_photo is not null,
                                           case when v_sub = 'self' then v_uid end);
  else
    if jsonb_typeof(members) is distinct from 'array' or jsonb_array_length(members) not between 2 and 15 then
      raise exception 'A group story needs 2 to 15 members';
    end if;
    insert into public.stories (user_id, status, story_type, group_name, organization, body, why_important,
                                photo_path, photo_description, permission)
    values (v_uid, 'submitted', 'group', nullif(trim(story ->> 'group_name'), ''),
            nullif(trim(story ->> 'organization'), ''),
            nullif(trim(story ->> 'body'), ''), nullif(trim(story ->> 'why_important'), ''),
            v_photo, nullif(trim(story ->> 'photo_description'), ''), true)
    returning id into v_id;
    for m in select value from jsonb_array_elements(members) loop
      if nullif(trim(m ->> 'last_initial'), '') is null or nullif(trim(m ->> 'school'), '') is null then
        raise exception 'Please add each member''s last initial and school';
      end if;
      perform public.add_story_member(v_id, m, v_me, v_photo is not null);
    end loop;
  end if;

  perform public.propose_member_matches(v_id, null);
  perform public.refresh_story(v_id);
  return (select jsonb_build_object('id', s.id, 'status', s.status) from public.stories s where s.id = v_id);
end;
$$;

-- Account page: stories you may be in ("Approve or remove yourself?").
create or replace function public.get_my_story_matches()
returns table (member_id bigint, story_name text, story_type text, story_status text,
               member_role text, match_status text)
language sql
stable
security definer
set search_path = ''
as $$
  select m.id, coalesce(s.group_name, s.teen_name), s.story_type, s.status, m.role, m.match_status
  from public.story_members m join public.stories s on s.id = m.story_id
  where m.match_user_id = (select auth.uid()) and m.user_id is null
    and m.match_status in ('proposed', 'accepted') and not m.removed
  order by m.created_at desc;
$$;

-- response: 'accept' (that's me) | 'not_me' | 'remove_me' (take me out of the story)
create or replace function public.respond_to_story_match(member_id bigint, response text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_story bigint;
begin
  select m.story_id into v_story from public.story_members m
   where m.id = member_id and m.match_user_id = (select auth.uid()) and m.user_id is null;
  if not found then
    raise exception 'Story not found' using errcode = '42501';
  end if;
  if response = 'accept' then
    update public.story_members m set match_status = 'accepted' where m.id = member_id;
  elsif response = 'not_me' then
    update public.story_members m set match_status = 'not_me' where m.id = member_id;
  elsif response = 'remove_me' then
    update public.story_members m set removed = true, removed_reason = 'Removed themselves' where m.id = member_id;
    perform public.refresh_story(v_story);
  else
    raise exception 'Unknown response';
  end if;
end;
$$;

-- ── Admin tools for story members ──
create or replace function public.admin_verify_parent_submitter(member_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  m public.story_members%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into m from public.story_members x where x.id = member_id for update;
  if not found or not m.submitter_is_parent or m.consent <> 'pending' then
    raise exception 'Nothing to verify for this member';
  end if;
  update public.story_members x
     set consent = 'approved', photo_consent = case when x.photo_consent = 'pending' then 'approved' else x.photo_consent end
   where x.id = member_id;
  insert into public.consent_records (parent_email, teen_id, story_member_id, story_id, what, decision, via)
  values (m.parent_email, m.user_id, m.id, m.story_id, 'story', 'verified_by_admin', 'admin');
  if m.photo_consent = 'pending' then
    insert into public.consent_records (parent_email, teen_id, story_member_id, story_id, what, decision, via)
    values (m.parent_email, m.user_id, m.id, m.story_id, 'photo', 'verified_by_admin', 'admin');
  end if;
  perform public.refresh_story(m.story_id);
end;
$$;

-- Ask (or ask again, maybe at a corrected address) for a member's parent approval.
create or replace function public.admin_request_member_consent(member_id bigint, parent_email text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  m public.story_members%rowtype;
  v_email text := lower(nullif(trim(parent_email), ''));
  v_photo boolean;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into m from public.story_members x where x.id = member_id for update;
  if not found or m.is_adult or m.consent not in ('pending', 'legacy') then
    raise exception 'This member doesn''t need a parent request';
  end if;
  if v_email is null or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Please enter a valid parent email';
  end if;
  v_photo := (select s.photo_path is not null from public.stories s where s.id = m.story_id);
  update public.story_members x
     set parent_email = v_email, submitter_is_parent = false, consent = 'pending',
         photo_consent = case when v_photo then 'pending' else 'not_needed' end
   where x.id = member_id;
  perform public.create_consent_request('story', v_email, m.user_id, m.id, null, v_photo);
  perform public.refresh_story(m.story_id);
end;
$$;

-- Send an unanswered request again (new link, new 14 days; the old link stops working).
create or replace function public.admin_resend_consent(request_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r public.consent_requests%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into r from public.consent_requests c where c.id = request_id;
  if not found or r.decided_at is not null then
    raise exception 'Only unanswered requests can be resent';
  end if;
  perform public.create_consent_request(r.kind, r.parent_email, r.teen_id, r.story_member_id, r.research_id, r.includes_photo);
end;
$$;

create or replace function public.admin_remove_story_member(member_id bigint, reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_story bigint;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  update public.story_members x set removed = true, removed_reason = left(nullif(trim(reason), ''), 500)
   where x.id = member_id returning x.story_id into v_story;
  if v_story is null then
    raise exception 'Member % not found', member_id;
  end if;
  perform public.refresh_story(v_story);
end;
$$;

-- Confirm (or reject) the account a teen said is theirs; points follow.
create or replace function public.admin_confirm_member_match(member_id bigint, confirm boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  m public.story_members%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into m from public.story_members x where x.id = member_id for update;
  if not found or m.match_user_id is null or m.match_status is distinct from 'accepted' then
    raise exception 'This member has no match waiting for confirmation';
  end if;
  if confirm then
    update public.story_members x set user_id = m.match_user_id where x.id = member_id;
    update public.consent_requests c set teen_id = m.match_user_id
     where c.story_member_id = member_id and c.teen_id is null;
  else
    update public.story_members x set match_status = 'rejected' where x.id = member_id;
  end if;
  perform public.refresh_story(m.story_id);
end;
$$;

create or replace function public.admin_set_story_featured(story_id bigint, featured boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if featured and (select s.status from public.stories s where s.id = story_id) is distinct from 'published' then
    raise exception 'Only published stories can be featured';
  end if;
  update public.stories s set featured = admin_set_story_featured.featured where s.id = story_id;
  perform public.sync_story_points(story_id);
end;
$$;

revoke all on function public.propose_member_matches(bigint, uuid) from public, anon, authenticated;
revoke all on function public.add_story_member(bigint, jsonb, public.profiles, boolean, uuid) from public, anon, authenticated;
revoke all on function public.submit_story(jsonb, jsonb) from public, anon;
revoke all on function public.get_my_story_matches() from public, anon;
revoke all on function public.respond_to_story_match(bigint, text) from public, anon;
revoke all on function public.admin_verify_parent_submitter(bigint) from public, anon;
revoke all on function public.admin_request_member_consent(bigint, text) from public, anon;
revoke all on function public.admin_resend_consent(bigint) from public, anon;
revoke all on function public.admin_remove_story_member(bigint, text) from public, anon;
revoke all on function public.admin_confirm_member_match(bigint, boolean) from public, anon;
revoke all on function public.admin_set_story_featured(bigint, boolean) from public, anon;
grant execute on function public.submit_story(jsonb, jsonb) to authenticated;
grant execute on function public.get_my_story_matches() to authenticated;
grant execute on function public.respond_to_story_match(bigint, text) to authenticated;
grant execute on function public.admin_verify_parent_submitter(bigint) to authenticated;
grant execute on function public.admin_request_member_consent(bigint, text) to authenticated;
grant execute on function public.admin_resend_consent(bigint) to authenticated;
grant execute on function public.admin_remove_story_member(bigint, text) to authenticated;
grant execute on function public.admin_confirm_member_match(bigint, boolean) to authenticated;
grant execute on function public.admin_set_story_featured(bigint, boolean) to authenticated;

-- ─────────────────────────────────────────────
-- PUBLIC STORIES (Wall of Fame, home page "Latest stories", profiles)
-- Only published stories, and only what's safe to show publicly: no age,
-- email, submitter or account details. Members appear as first name + last
-- initial, and only once they have consent. The photo is left out unless
-- every parent asked approved it.
-- ─────────────────────────────────────────────
-- The return columns changed (group stories), so drop the old version first.
drop function if exists public.get_approved_stories();
create function public.get_approved_stories()
returns table (
  id bigint, created_at timestamptz, story_type text, submission_type text, teen_name text,
  grade_level text, school text, city_state text, body text,
  why_important text, photo_path text, photo_description text,
  group_name text, organization text, featured boolean, members jsonb
)
language sql
stable
security definer
set search_path = ''
as $$
  select s.id, s.created_at, s.story_type, s.submission_type, s.teen_name, s.grade_level, s.school, s.city_state,
         s.body, s.why_important,
         case when s.photo_approved then s.photo_path end,
         case when s.photo_approved then s.photo_description end,
         s.group_name, s.organization, s.featured,
         coalesce((select jsonb_agg(jsonb_build_object(
                     'name', m.first_name || coalesce(' ' || m.last_initial || '.', ''),
                     'role', m.role,
                     'profile_id', case when m.user_id is not null and public.can_earn_points(m.user_id) then m.user_id end)
                   order by m.id)
                   from public.story_members m
                   where m.story_id = s.id and not m.removed and m.consent in ('not_needed', 'approved', 'legacy')),
                  '[]'::jsonb)
  from public.stories s
  where s.status = 'published'
  order by s.featured desc, s.created_at desc;
$$;

revoke all on function public.get_approved_stories() from public;
grant execute on function public.get_approved_stories() to anon, authenticated;

-- A photo becomes viewable by everyone once its story is published with photo
-- approval (and private again if the story or photo is taken down).
create or replace function public.is_approved_story_photo(path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.stories where photo_path = path and status = 'published' and photo_approved);
$$;

revoke all on function public.is_approved_story_photo(text) from public;
grant execute on function public.is_approved_story_photo(text) to anon, authenticated;

drop policy if exists "Anyone can view approved story photos" on storage.objects;
create policy "Anyone can view approved story photos"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'story-photos' and public.is_approved_story_photo(name));

-- A parent asked to approve a photo can see it. The photo's path (random) is
-- only given out through the approval link or the parent's account.
create or replace function public.is_consent_photo(bucket text, path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case bucket
    when 'story-photos' then exists (
      select 1 from public.consent_requests c
        join public.story_members m on m.id = c.story_member_id
        join public.stories s on s.id = m.story_id
       where c.includes_photo and not c.closed and s.photo_path = path)
    when 'research-photos' then exists (
      select 1 from public.consent_requests c join public.research r on r.id = c.research_id
       where c.includes_photo and not c.closed and r.photo_path = path)
    else false end;
$$;

revoke all on function public.is_consent_photo(text, text) from public;
grant execute on function public.is_consent_photo(text, text) to anon, authenticated;

drop policy if exists "Parents can view photos they are asked to approve" on storage.objects;
create policy "Parents can view photos they are asked to approve"
  on storage.objects for select to anon, authenticated
  using (bucket_id in ('story-photos', 'research-photos') and public.is_consent_photo(bucket_id, name));

-- IMPACT PHOTOS: proof photos for "Log my impact". Private: only the admins
-- reviewing the Points queue can see them.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('impact-photos', 'impact-photos', false, 5242880,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Users can upload impact photos" on storage.objects;
create policy "Users can upload impact photos"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'impact-photos'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists "Admins can view impact photos" on storage.objects;
create policy "Admins can view impact photos"
  on storage.objects for select to authenticated
  using (bucket_id = 'impact-photos' and (select public.is_admin()));

-- ─────────────────────────────────────────────
-- FUNDRAISERS: teens donate points to a fundraiser and MSG Teens turns them
-- into dollars (points_settings.points_per_dollar, 100 points = $1 to start).
-- Donations live in their own table, not in points_entries, so donating never
-- lowers the leaderboard, all-time total or badges: it only uses up the
-- points "available to donate" (all-time approved points minus donated).
-- Admins create fundraisers and record what was actually paid (admin.html).
-- ─────────────────────────────────────────────
create table if not exists public.fundraisers (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  name         text not null check (char_length(name) between 1 and 200),
  description  text check (char_length(description) <= 2000),
  goal_dollars integer check (goal_dollars > 0),
  active       boolean not null default true,
  paid_dollars numeric(10, 2) not null default 0 check (paid_dollars >= 0)
);

create table if not exists public.point_donations (
  id            bigint generated always as identity primary key,
  created_at    timestamptz not null default now(),
  user_id       uuid not null references public.profiles (id) on delete cascade,
  fundraiser_id bigint not null references public.fundraisers (id) on delete restrict,
  points        integer not null check (points > 0)
);

create index if not exists point_donations_user_id_idx on public.point_donations (user_id);
create index if not exists point_donations_fundraiser_id_idx on public.point_donations (fundraiser_id);

-- CHARITY PARTNERS: teens can only donate to charities MSG Teens partners
-- with. Admins add them in the admin panel (Partners tab). A donation to a
-- partner starts as 'pending' and goes through the admin panel (Donations
-- tab): an admin approves it (then MSG Teens owes the charity that money) or
-- declines it (the points go back to the teen). Contact details are private
-- to admins; the public reads partners through get_charity_partners().
create table if not exists public.charity_partners (
  id            bigint generated always as identity primary key,
  created_at    timestamptz not null default now(),
  name          text not null check (char_length(name) between 1 and 200),
  description   text check (char_length(description) <= 2000),
  website       text check (char_length(website) <= 500 and website ~* '^https?://'),
  contact_name  text check (char_length(contact_name) <= 200),
  contact_email text check (char_length(contact_email) <= 320),
  active        boolean not null default true,
  paid_dollars  numeric(10, 2) not null default 0 check (paid_dollars >= 0)
);

-- A donation goes to exactly one fundraiser or one partner charity.
-- Fundraiser donations are approved right away (as before); partner
-- donations wait for an admin. Declined donations don't count anywhere.
alter table public.point_donations
  add column if not exists charity_id  bigint references public.charity_partners (id) on delete restrict,
  add column if not exists status      text not null default 'approved' check (status in ('pending', 'approved', 'declined')),
  add column if not exists decided_at  timestamptz,
  add column if not exists decided_by  uuid references public.profiles (id) on delete set null,
  add column if not exists admin_note  text check (char_length(admin_note) <= 1000);
alter table public.point_donations alter column fundraiser_id drop not null;
alter table public.point_donations drop constraint if exists point_donations_one_target;
alter table public.point_donations add constraint point_donations_one_target
  check (num_nonnulls(fundraiser_id, charity_id) = 1);

create index if not exists point_donations_charity_id_idx on public.point_donations (charity_id);
create index if not exists point_donations_pending_idx on public.point_donations (id) where status = 'pending';

-- The public reads fundraisers through get_fundraisers(); donations are made
-- only through donate_points(), which checks the balance.
alter table public.fundraisers enable row level security;
alter table public.point_donations enable row level security;
revoke all on public.fundraisers from anon, authenticated;
revoke all on public.point_donations from anon, authenticated;
grant select on public.fundraisers to authenticated;
grant select on public.point_donations to authenticated;

alter table public.charity_partners enable row level security;
revoke all on public.charity_partners from anon, authenticated;
grant select on public.charity_partners to authenticated;

drop policy if exists "Admins can view charity partners" on public.charity_partners;
create policy "Admins can view charity partners"
  on public.charity_partners for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Admins can view fundraisers" on public.fundraisers;
create policy "Admins can view fundraisers"
  on public.fundraisers for select to authenticated
  using ((select public.is_admin()));

drop policy if exists "Users can view their own donations" on public.point_donations;
create policy "Users can view their own donations"
  on public.point_donations for select to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists "Admins can view all donations" on public.point_donations;
create policy "Admins can view all donations"
  on public.point_donations for select to authenticated
  using ((select public.is_admin()));

-- Points a member has donated in total.
create or replace function public.points_donated(member_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  -- Pending donations are held (they can't be spent twice); declined ones
  -- give the points back.
  select coalesce(sum(points), 0)::integer from public.point_donations
  where user_id = member_id and status <> 'declined';
$$;

revoke all on function public.points_donated(uuid) from public, anon, authenticated;

-- Public (How Points Work page, Account page): fundraisers with their totals.
-- Never says who donated.
create or replace function public.get_fundraisers()
returns table (id bigint, name text, description text, goal_dollars integer, active boolean,
               points_donated integer, dollars_raised numeric, donors integer)
language sql
stable
security definer
set search_path = ''
as $$
  select f.id, f.name, f.description, f.goal_dollars, f.active,
         coalesce(sum(d.points), 0)::integer,
         round(coalesce(sum(d.points), 0)::numeric / greatest(public.points_value('points_per_dollar'), 1), 2),
         count(distinct d.user_id)::integer
  from public.fundraisers f
  left join public.point_donations d on d.fundraiser_id = f.id and d.status = 'approved'
  group by f.id
  order by f.active desc, f.created_at desc;
$$;

revoke all on function public.get_fundraisers() from public;
grant execute on function public.get_fundraisers() to anon, authenticated;

-- Donate some of my available points to an active fundraiser. Only accounts
-- that can earn points (cleared Teen accounts) can donate.
create or replace function public.donate_points(fundraiser_id bigint, points integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_available integer;
begin
  if not public.can_earn_points(v_user) then
    raise exception 'Only approved Teen accounts can donate points';
  end if;
  if points is null or points < 1 then
    raise exception 'Enter how many points to donate';
  end if;
  if not exists (select 1 from public.fundraisers f where f.id = donate_points.fundraiser_id and f.active) then
    raise exception 'That fundraiser isn''t taking donations';
  end if;
  -- One donation at a time per member, so the balance can't be spent twice.
  perform 1 from public.profiles p where p.id = v_user for update;
  v_available := public.points_total(v_user, null) - public.points_donated(v_user);
  if points > v_available then
    raise exception 'You have % points available to donate', greatest(v_available, 0);
  end if;
  insert into public.point_donations (user_id, fundraiser_id, points)
  values (v_user, donate_points.fundraiser_id, donate_points.points);
  return jsonb_build_object('points_available', v_available - points);
end;
$$;

revoke all on function public.donate_points(bigint, integer) from public, anon;
grant execute on function public.donate_points(bigint, integer) to authenticated;

-- Admin panel: create (fundraiser_id null) or edit a fundraiser, including
-- closing it and recording how many dollars were actually paid out.
create or replace function public.admin_save_fundraiser(fundraiser_id bigint, name text, description text,
                                                        goal_dollars integer, active boolean, paid_dollars numeric)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  name := nullif(trim(name), '');
  if name is null then
    raise exception 'Please give the fundraiser a name';
  end if;
  if fundraiser_id is null then
    insert into public.fundraisers (name, description, goal_dollars, active, paid_dollars)
    values (left(name, 200), left(nullif(trim(description), ''), 2000), goal_dollars,
            coalesce(active, true), coalesce(paid_dollars, 0))
    returning id into v_id;
  else
    update public.fundraisers f
       set name = left(admin_save_fundraiser.name, 200),
           description = left(nullif(trim(admin_save_fundraiser.description), ''), 2000),
           goal_dollars = admin_save_fundraiser.goal_dollars,
           active = coalesce(admin_save_fundraiser.active, f.active),
           paid_dollars = coalesce(admin_save_fundraiser.paid_dollars, f.paid_dollars)
     where f.id = fundraiser_id
    returning f.id into v_id;
    if v_id is null then
      raise exception 'Fundraiser % not found', fundraiser_id;
    end if;
  end if;
  return v_id;
end;
$$;

revoke all on function public.admin_save_fundraiser(bigint, text, text, integer, boolean, numeric) from public, anon;
grant execute on function public.admin_save_fundraiser(bigint, text, text, integer, boolean, numeric) to authenticated;

-- Public (How Points Work page, Account page): open partner charities first,
-- with the dollars approved for each. Never says who donated and never
-- shows the private contact details.
create or replace function public.get_charity_partners()
returns table (id bigint, name text, description text, website text, active boolean,
               points_donated integer, dollars_raised numeric, donors integer)
language sql
stable
security definer
set search_path = ''
as $$
  select c.id, c.name, c.description, c.website, c.active,
         coalesce(sum(d.points), 0)::integer,
         round(coalesce(sum(d.points), 0)::numeric / greatest(public.points_value('points_per_dollar'), 1), 2),
         count(distinct d.user_id)::integer
  from public.charity_partners c
  left join public.point_donations d on d.charity_id = c.id and d.status = 'approved'
  group by c.id
  order by c.active desc, c.name;
$$;

revoke all on function public.get_charity_partners() from public;
grant execute on function public.get_charity_partners() to anon, authenticated;

-- Donate some of my available points to one of our partner charities. The
-- points are held right away; an admin approves or declines the donation.
create or replace function public.donate_to_charity(charity_id bigint, points integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_available integer;
  v_charity text;
  v_id bigint;
begin
  if not public.can_earn_points(v_user) then
    raise exception 'Only approved Teen accounts can donate points';
  end if;
  if points is null or points < 1 then
    raise exception 'Enter how many points to donate';
  end if;
  select c.name into v_charity from public.charity_partners c
   where c.id = donate_to_charity.charity_id and c.active;
  if v_charity is null then
    raise exception 'That charity isn''t one of our partners taking donations right now';
  end if;
  -- One donation at a time per member, so the balance can't be spent twice.
  perform 1 from public.profiles p where p.id = v_user for update;
  v_available := public.points_total(v_user, null) - public.points_donated(v_user);
  if points > v_available then
    raise exception 'You have % points available to donate', greatest(v_available, 0);
  end if;
  insert into public.point_donations (user_id, charity_id, points, status)
  values (v_user, donate_to_charity.charity_id, donate_to_charity.points, 'pending')
  returning id into v_id;
  perform public.notify_admins('donation_to_review', jsonb_build_object(
    'donation_id', v_id, 'charity', v_charity, 'points', points,
    'dollars', round(points::numeric / greatest(public.points_value('points_per_dollar'), 1), 2),
    'teen_name', (select public.short_name(p.name) from public.profiles p where p.id = v_user)));
  return jsonb_build_object('points_available', v_available - points, 'donation_id', v_id);
end;
$$;

revoke all on function public.donate_to_charity(bigint, integer) from public, anon;
grant execute on function public.donate_to_charity(bigint, integer) to authenticated;

-- Admin panel: approve or decline a pending donation to a partner charity.
-- Declining gives the points back to the teen; the note is shown to them.
create or replace function public.admin_review_donation(donation_id bigint, decision text, note text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if decision not in ('approve', 'decline') then
    raise exception 'Decision must be approve or decline';
  end if;
  update public.point_donations d
     set status = case decision when 'approve' then 'approved' else 'declined' end,
         decided_at = now(),
         decided_by = (select auth.uid()),
         admin_note = left(nullif(trim(note), ''), 1000)
   where d.id = donation_id and d.status = 'pending' and d.charity_id is not null;
  if not found then
    raise exception 'That donation isn''t waiting for review';
  end if;
end;
$$;

revoke all on function public.admin_review_donation(bigint, text, text) from public, anon;
grant execute on function public.admin_review_donation(bigint, text, text) to authenticated;

-- Admin panel: add (charity_id null) or edit a partner charity, including
-- closing it to new donations and recording how many dollars were paid to it.
create or replace function public.admin_save_charity(charity_id bigint, name text, description text, website text,
                                                     contact_name text, contact_email text,
                                                     active boolean, paid_dollars numeric)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  name := left(nullif(trim(name), ''), 200);
  description := left(nullif(trim(description), ''), 2000);
  website := nullif(trim(website), '');
  contact_name := left(nullif(trim(contact_name), ''), 200);
  contact_email := left(lower(nullif(trim(contact_email), '')), 320);
  if name is null then
    raise exception 'Please give the charity a name';
  end if;
  if website is not null and website !~* '^https?://' then
    website := 'https://' || website;
  end if;
  if char_length(website) > 500 then
    raise exception 'That website address is too long';
  end if;
  if charity_id is null then
    insert into public.charity_partners (name, description, website, contact_name, contact_email, active, paid_dollars)
    values (name, description, website, contact_name, contact_email, coalesce(active, true), coalesce(paid_dollars, 0))
    returning id into v_id;
  else
    update public.charity_partners c
       set name = admin_save_charity.name,
           description = admin_save_charity.description,
           website = admin_save_charity.website,
           contact_name = admin_save_charity.contact_name,
           contact_email = admin_save_charity.contact_email,
           active = coalesce(admin_save_charity.active, c.active),
           paid_dollars = coalesce(admin_save_charity.paid_dollars, c.paid_dollars)
     where c.id = charity_id
    returning c.id into v_id;
    if v_id is null then
      raise exception 'Charity % not found', charity_id;
    end if;
  end if;
  return v_id;
end;
$$;

revoke all on function public.admin_save_charity(bigint, text, text, text, text, text, boolean, numeric) from public, anon;
grant execute on function public.admin_save_charity(bigint, text, text, text, text, text, boolean, numeric) to authenticated;

-- ─────────────────────────────────────────────
-- MY ACCOUNT (join.html and the submit/research pages): everything the
-- signed-in user's own pages need in one call. Never includes the birthdate.
-- ─────────────────────────────────────────────
create or replace function public.get_my_account()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'name', p.name,
    'school', p.school,
    'role', p.role,
    'is_admin', p.is_admin,
    'consent_status', public.consent_status(p),
    'under_18', coalesce(public.age_years(p.birthdate) < 18, false),
    'parent_email', p.parent_email,
    'link_code', case when public.age_years(p.birthdate) < 18 then p.parent_link_code end,
    'can_contribute', p.is_admin or public.account_ok(p.id),
    'can_earn_points', public.can_earn_points(p.id),
    'points_all_time', public.points_total(p.id, null),
    'points_this_month', public.points_total(p.id, public.month_start()),
    'points_donated', public.points_donated(p.id),
    'points_available', greatest(public.points_total(p.id, null) - public.points_donated(p.id), 0),
    'request_sent_at', (select max(c.created_at) from public.consent_requests c
                        where c.kind = 'account' and c.teen_id = p.id),
    'linked_teens', (select coalesce(jsonb_agg(public.short_name(t.name)), '[]'::jsonb)
                     from public.parent_links l join public.profiles t on t.id = l.teen_id
                     where l.parent_id = p.id))
  from public.profiles p
  where p.id = (select auth.uid());
$$;

revoke all on function public.get_my_account() from public, anon;
grant execute on function public.get_my_account() to authenticated;
