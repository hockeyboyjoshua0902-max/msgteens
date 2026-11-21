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

-- Age and parent consent. birthdate is private (never shown publicly) and is
-- set once, at sign-up or on the Account page. Teens under 18 give a parent's
-- email; the parent approves the account (see PARENT CONSENT below).
alter table public.profiles
  add column if not exists birthdate    date,
  add column if not exists parent_email text check (parent_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$');

update public.profiles p set email = u.email
  from auth.users u where u.id = p.id and p.email is null;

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
-- name/school/role the sign-up form passes as user metadata.
-- Age helpers, used by the sign-up rules and the consent checks.
create or replace function public.is_minor(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select birthdate > current_date - interval '18 years' from public.profiles where id = uid), false);
$$;

-- Checks a birthdate (and parent email for under-18s); used at sign-up and on the Account page.
drop function if exists public.check_age(date, text);
create or replace function public.check_age(birth date, parent text, own_email text)
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if birth > current_date - interval '13 years' then
    raise exception 'MSG Teens is for ages 13 and up.' using errcode = '22023', hint = 'too_young';
  end if;
  if birth > current_date - interval '18 years' and nullif(trim(parent), '') is null then
    raise exception 'Teens under 18 need a parent or guardian''s email.' using errcode = '22023';
  end if;
  if birth > current_date - interval '18 years' and lower(trim(parent)) = lower(trim(own_email)) then
    raise exception 'Your parent''s email must be different from your own.' using errcode = '22023';
  end if;
end;
$$;

-- Parents who only log in to approve things (parent.html) have no
-- birthdate; everyone who joins through the sign-up form gives one.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  birth date := nullif(meta ->> 'birthdate', '')::date;
  parent text := lower(nullif(trim(meta ->> 'parent_email'), ''));
begin
  if birth is not null then
    perform public.check_age(birth, parent, new.email);
    if birth <= current_date - interval '18 years' then parent := null; end if;
  end if;
  insert into public.profiles (id, email, name, school, role, birthdate, parent_email)
  values (
    new.id,
    new.email,
    left(coalesce(nullif(trim(meta ->> 'name'), ''), split_part(new.email, '@', 1)), 200),
    left(nullif(trim(meta ->> 'school'), ''), 200),
    case when meta ->> 'role' in ('teen', 'parent', 'teacher', 'community')
         then meta ->> 'role' end,
    birth,
    parent
  );
  if parent is not null then
    insert into public.consents (item_type, teen_id, parent_email) values ('account', new.id, parent);
  end if;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ─────────────────────────────────────────────
-- PARENT CONSENT records. One row per approval a parent is asked for:
--   item_type 'account'  -> a teen's account (teen_id)
--   item_type 'story'    -> a story (item_id); member_id for one teen in a group
--   item_type 'research' -> a research entry (item_id)
-- Rows are made automatically (sign-up, new stories/research/group members)
-- and decided by the parent on parent.html. Admins see them in the admin panel.
-- photo_ok = the parent's separate answer to "OK to use this photo?".
-- ─────────────────────────────────────────────
create table if not exists public.consents (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  item_type    text not null check (item_type in ('account', 'story', 'research')),
  item_id      bigint,
  teen_id      uuid references public.profiles (id) on delete cascade,
  member_id    bigint,
  parent_email text not null check (parent_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  decision     text not null default 'pending' check (decision in ('pending', 'approved', 'declined', 'withdrawn')),
  photo_ok     boolean,
  decided_at   timestamptz,
  check ((item_type = 'account') = (item_id is null))
);

create index if not exists consents_item_idx on public.consents (item_type, item_id);
create index if not exists consents_parent_idx on public.consents (parent_email);

alter table public.consents enable row level security;
revoke all on public.consents from anon, authenticated;

-- Fully set up = birthdate given, and a parent approved the account if under 18.
-- Only fully set-up accounts can submit stories or research or log points.
create or replace function public.account_cleared(uid uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  return exists (select 1 from public.profiles where id = uid and birthdate is not null)
    and (not public.is_minor(uid)
         or exists (select 1 from public.consents
                    where item_type = 'account' and teen_id = uid and decision = 'approved'));
end;
$$;

revoke all on function public.account_cleared(uuid) from public, anon;
grant execute on function public.account_cleared(uuid) to authenticated;

-- Every parent asked about this story/research approved it (true when none were needed).
create or replace function public.consents_complete(kind text, item bigint)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  return not exists (select 1 from public.consents
                     where item_type = kind and item_id = item and decision <> 'approved');
end;
$$;

-- Every parent asked said yes to the photo. One "no" (or no answer) keeps it private.
create or replace function public.photo_allowed(kind text, item bigint)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  return not exists (select 1 from public.consents
                     where item_type = kind and item_id = item and photo_ok is not true);
end;
$$;

-- ─────────────────────────────────────────────
-- STORIES: submitted by signed-in users (own story or a nomination),
-- shown publicly once approved
-- ─────────────────────────────────────────────
create table if not exists public.stories (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  status      text not null default 'pending' check (status in ('pending', 'approved', 'rejected'))
);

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
  add column if not exists permission        boolean not null default false,
  -- A nominated teen's parent (private; only for nominees under 18).
  add column if not exists parent_email      text check (parent_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$');

-- Group stories (submission_type 'group') use teen_name for the group's name
-- and school for its organization or school; the teens are in story_members.
-- 'removed' = a parent withdrew consent (or an admin took it down).
alter table public.stories drop constraint if exists stories_submission_type_check;
alter table public.stories add constraint stories_submission_type_check
  check (submission_type in ('self', 'nominee', 'group'));
alter table public.stories drop constraint if exists stories_status_check;
alter table public.stories add constraint stories_status_check
  check (status in ('pending', 'approved', 'rejected', 'removed'));

-- An early version of this file had a required title; the form doesn't use it.
alter table public.stories drop column if exists title;

-- Rules every submission must meet (dropped and re-added so re-runs work).
alter table public.stories drop constraint if exists stories_submission_complete;
alter table public.stories add constraint stories_submission_complete check (
  submission_type is not null and teen_name is not null
  and body is not null and why_important is not null
  and permission
  and (submission_type = 'group' or (teen_age is not null and school is not null))
  and (submission_type <> 'self' or city_state is not null)
  and (submission_type <> 'nominee' or teen_age >= 18 or parent_email is not null)
);

create index if not exists stories_user_id_idx on public.stories (user_id);

alter table public.stories enable row level security;

-- Users submit the story fields only; user_id and status are filled in by
-- the defaults, so nobody can post as someone else or self-approve.
-- Approve stories in the admin panel (admin.html).
-- The public never reads this table directly; the home page uses
-- get_approved_stories() below, which leaves out private details.
revoke all on public.stories from anon, authenticated;
grant select on public.stories to authenticated;
grant insert (submission_type, teen_name, teen_age, grade_level, school, city_state,
              body, why_important, photo_path, photo_description, permission, parent_email)
  on public.stories to authenticated;

-- Replaced by get_approved_stories(); dropped so re-running removes it.
drop policy if exists "Anyone can read approved stories" on public.stories;

drop policy if exists "Users can read their own stories" on public.stories;
create policy "Users can read their own stories"
  on public.stories for select to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Users can submit stories" on public.stories;
create policy "Users can submit stories"
  on public.stories for insert to authenticated
  with check ((select auth.uid()) = user_id and public.account_cleared((select auth.uid())));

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
create or replace function public.admin_set_story_status(story_id bigint, new_status text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  update public.stories set status = new_status where id = story_id;
  if not found then
    raise exception 'Story % not found', story_id;
  end if;
end;
$$;

create or replace function public.admin_set_points(member_id uuid, new_points integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  old_points integer;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if new_points < 0 then
    raise exception 'Points cannot be negative';
  end if;
  -- profiles.points is the all-time total of the points history (POINTS
  -- below), so setting it adds an adjustment entry for the difference.
  select points into old_points from public.profiles where id = member_id;
  if not found then
    raise exception 'Member % not found', member_id;
  end if;
  if new_points <> old_points then
    perform public.admin_award_points(member_id, 'adjustment', new_points - old_points,
                                      'Admin set the total to ' || new_points);
  end if;
end;
$$;

revoke all on function public.admin_set_story_status(bigint, text) from public, anon;
revoke all on function public.admin_set_points(uuid, integer) from public, anon;
grant execute on function public.admin_set_story_status(bigint, text) to authenticated;
grant execute on function public.admin_set_points(uuid, integer) to authenticated;

-- ─────────────────────────────────────────────
-- GROUP STORY MEMBERS: the 2 to 15 teens in a group story. Shown publicly as
-- first name + last initial (+ role); age, school and parent email stay private.
-- user_id links a member to their account (the submitter can tick "this is
-- me"; others claim their spot on the Account page and an admin confirms).
-- ─────────────────────────────────────────────
create table if not exists public.story_members (
  id            bigint generated always as identity primary key,
  story_id      bigint not null references public.stories (id) on delete cascade,
  first_name    text not null check (char_length(first_name) between 1 and 100),
  last_initial  text not null check (char_length(last_initial) = 1),
  age           integer not null check (age between 5 and 25),
  grade_level   text check (grade_level in ('6th', '7th', '8th', '9th', '10th', '11th', '12th', 'Other')),
  school        text check (char_length(school) <= 200),
  role          text check (char_length(role) <= 200),
  parent_email  text check (parent_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  user_id       uuid references public.profiles (id) on delete set null,
  claim_user_id uuid references public.profiles (id) on delete set null,
  check (age >= 18 or parent_email is not null)
);

create index if not exists story_members_story_idx on public.story_members (story_id);
create unique index if not exists story_members_user_idx on public.story_members (story_id, user_id);

-- A member's consent goes when the member is removed from the group.
alter table public.consents drop constraint if exists consents_member_id_fkey;
alter table public.consents add constraint consents_member_id_fkey
  foreign key (member_id) references public.story_members (id) on delete cascade;

alter table public.story_members enable row level security;

revoke all on public.story_members from anon, authenticated;
grant select on public.story_members to authenticated;
grant insert (story_id, first_name, last_initial, age, grade_level, school, role, parent_email, user_id)
  on public.story_members to authenticated;

drop policy if exists "Users can see members of their stories" on public.story_members;
create policy "Users can see members of their stories"
  on public.story_members for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin())
         or exists (select 1 from public.stories s where s.id = story_id and s.user_id = (select auth.uid())));

-- Members are added right after the story, while it is still pending. The
-- only account you can attach is your own.
drop policy if exists "Users can add members to their group stories" on public.story_members;
create policy "Users can add members to their group stories"
  on public.story_members for insert to authenticated
  with check (
    (user_id is null or user_id = (select auth.uid()))
    and exists (select 1 from public.stories s
                where s.id = story_id and s.user_id = (select auth.uid())
                  and s.submission_type = 'group' and s.status = 'pending')
  );

-- ─────────────────────────────────────────────
-- PUBLIC STORIES (home page "Teen Stories" section)
-- Only approved stories, and only what's safe to show publicly: no age,
-- submitter, or account details. Group members show as first name + last
-- initial. The photo is left out unless every parent asked said yes to it.
-- ─────────────────────────────────────────────
drop function if exists public.get_approved_stories(); -- its columns changed
create or replace function public.get_approved_stories()
returns table (
  id bigint, created_at timestamptz, submission_type text, teen_name text,
  grade_level text, school text, city_state text, body text,
  why_important text, photo_path text, photo_description text, members jsonb
)
language sql
stable
security definer
set search_path = ''
as $$
  select s.id, s.created_at, s.submission_type, s.teen_name, s.grade_level, s.school, s.city_state,
         s.body, s.why_important,
         case when public.photo_allowed('story', s.id) then s.photo_path end,
         case when public.photo_allowed('story', s.id) then s.photo_description end,
         (select jsonb_agg(jsonb_build_object('name', m.first_name || ' ' || upper(m.last_initial) || '.',
                                              'role', m.role) order by m.id)
          from public.story_members m where m.story_id = s.id)
  from public.stories s
  where s.status = 'approved'
  order by s.created_at desc;
$$;

revoke all on function public.get_approved_stories() from public;
grant execute on function public.get_approved_stories() to anon, authenticated;

-- A photo becomes viewable by everyone once its story is approved (and private
-- again if the story is moved back to pending or rejected).
create or replace function public.is_approved_story_photo(path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.stories
                 where photo_path = path and status = 'approved' and public.photo_allowed('story', id));
$$;

revoke all on function public.is_approved_story_photo(text) from public;
grant execute on function public.is_approved_story_photo(text) to anon, authenticated;

drop policy if exists "Anyone can view approved story photos" on storage.objects;
create policy "Anyone can view approved story photos"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'story-photos' and public.is_approved_story_photo(name));

-- ─────────────────────────────────────────────
-- RESEARCH: research write-ups submitted by signed-in users (research.html),
-- shown publicly once approved. Works like STORIES above. Research added by
-- an admin is published straight away; everyone else's waits for review.
-- ─────────────────────────────────────────────
create table if not exists public.research (
  id                bigint generated always as identity primary key,
  created_at        timestamptz not null default now(),
  user_id           uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  status            text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'removed')),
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

-- Upgrades an older research table: 'removed' = a parent withdrew consent.
alter table public.research drop constraint if exists research_status_check;
alter table public.research add constraint research_status_check
  check (status in ('pending', 'approved', 'rejected', 'removed'));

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

drop policy if exists "Users can submit research" on public.research;
create policy "Users can submit research"
  on public.research for insert to authenticated
  with check ((select auth.uid()) = user_id and public.account_cleared((select auth.uid())));

drop policy if exists "Admins can view all research" on public.research;
create policy "Admins can view all research"
  on public.research for select to authenticated
  using ((select public.is_admin()));

-- Admins' own research goes live right away (unless a parent must approve it first).
create or replace function public.research_auto_approve_admin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.is_admin() and not public.is_minor(new.user_id) then
    new.status := 'approved';
  end if;
  return new;
end;
$$;

drop trigger if exists research_auto_approve on public.research;
create trigger research_auto_approve
  before insert on public.research
  for each row execute function public.research_auto_approve_admin();

create or replace function public.admin_set_research_status(research_id bigint, new_status text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  update public.research set status = new_status where id = research_id;
  if not found then
    raise exception 'Research % not found', research_id;
  end if;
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
         case when public.photo_allowed('research', id) then photo_path end,
         case when public.photo_allowed('research', id) then photo_description end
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
  select exists (select 1 from public.research
                 where photo_path = path and status = 'approved' and public.photo_allowed('research', id));
$$;

revoke all on function public.is_approved_research_photo(text) from public;
grant execute on function public.is_approved_research_photo(text) to anon, authenticated;

drop policy if exists "Anyone can view approved research photos" on storage.objects;
create policy "Anyone can view approved research photos"
  on storage.objects for select to anon, authenticated
  using (bucket_id = 'research-photos' and public.is_approved_research_photo(name));

-- ─────────────────────────────────────────────
-- LIKES & COMMENTS on stories, research and articles.
-- item_type says what kind of thing it is; item_id says which one:
--   'story'    -> the story's id (e.g. '12')
--   'research' -> the research entry's id (e.g. '3')
--   'article' -> the article page's name without .html (e.g. 'gitanjali-rao')
-- Anyone can see like counts and comments; you must be logged in to like
-- or comment. Comments with swear words are refused by the database.
-- ─────────────────────────────────────────────

-- Swear-word check used by comments. Catches common tricks too: capitals,
-- l33t spelling (sh1t, a$$), stretched letters (fuuuck), symbols (f*ck)
-- and spaced-out letters (f u c k). Whole-word entries (like "hell" or "ass")
-- only match the whole word, so "hello" and "class" are fine.
-- To block another word, add it to `whole_words` (exact word) or `anywhere`
-- (blocked even inside longer words), then re-run this file.
create or replace function public.has_swear_words(input text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  anywhere text := 'f+[u\*]*[c\*]+k|\mfu+k|\mfu+q|ph+u+c?k|sh[i\*]t|b+[i\*]+t+c+h|c+[u\*]+n+t'
    || '|n+[i\*]+gg+(e+r|a+h?)|wh+o+r+e|sl+u+t|bastard|motherf|bollock|twat|dickhead|asshole'
    || '|dumbass|jackass|smartass|badass|douche|wanker|faggot';
  whole_words text := 'a+ss+(e+s|es)?|arse|d+a+m+n+(it|ed)?|dammit|goddamn(it)?|he+ll+|cr+a+p+(py|s)?'
    || '|p+i+ss+(ed|ing)?|d+i+c+k+s?|c+o+c+k+s?|t+i+t+s?|titties|boobs?|wank(ing)?|fags?'
    || '|retard(s|ed)?|pricks?|pussy|pussies|porn|horny|cum|wtf|stfu|omfg|lmfao';
  pattern text := '(' || anywhere || ')|\m(' || whole_words || ')\M';
  plain text := lower(coalesce(input, ''));
  -- l33t spelling: 0->o 1->i 3->e 4->a 5->s 7->t 8->b @->a $->s !->i |->i
  leet  text := translate(plain, '0134578@$!|', 'oieastbasii');
  variant text;
begin
  foreach variant in array array[
    plain,
    leet,
    -- join spaced-out single letters: "f u c k" / "f.u.c.k" -> "fuck"
    regexp_replace(leet, '(?<![a-z\*])([a-z\*])[\s\.\-_,]+(?=[a-z\*](?![a-z\*]))', '\1', 'g')
  ] loop
    if variant ~ pattern then
      return true;
    end if;
  end loop;
  return false;
end;
$$;

-- Which things can be liked/commented on (shared by both tables below).
create or replace function public.is_reactable(kind text, item text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case kind
    when 'story'   then item ~ '^\d{1,18}$'
                        and exists (select 1 from public.stories where id = item::bigint and status = 'approved')
    when 'research' then item ~ '^\d{1,18}$'
                        and exists (select 1 from public.research where id = item::bigint and status = 'approved')
    when 'article' then item ~ '^[a-z0-9-]{1,100}$'
    else false
  end;
$$;

revoke all on function public.is_reactable(text, text) from public, anon;
grant execute on function public.is_reactable(text, text) to authenticated;

-- LIKES: one per person per item. Click again to unlike (delete the row).
create table if not exists public.likes (
  item_type   text not null check (item_type in ('story', 'research', 'article')),
  item_id     text not null check (char_length(item_id) between 1 and 100),
  user_id     uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (item_type, item_id, user_id)
);

create index if not exists likes_user_id_idx on public.likes (user_id);

-- Upgrades a likes table made before research could be liked.
alter table public.likes drop constraint if exists likes_item_type_check;
alter table public.likes add constraint likes_item_type_check
  check (item_type in ('story', 'research', 'article'));

alter table public.likes enable row level security;

revoke all on public.likes from anon, authenticated;
grant select, delete on public.likes to authenticated;
grant insert (item_type, item_id) on public.likes to authenticated;

drop policy if exists "Users can see their own likes" on public.likes;
create policy "Users can see their own likes"
  on public.likes for select to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Users can like things" on public.likes;
create policy "Users can like things"
  on public.likes for insert to authenticated
  with check ((select auth.uid()) = user_id and public.is_reactable(item_type, item_id));

drop policy if exists "Users can unlike things" on public.likes;
create policy "Users can unlike things"
  on public.likes for delete to authenticated
  using ((select auth.uid()) = user_id);

-- COMMENTS: anyone logged in can comment; you can delete your own, and
-- admins can delete anyone's (delete a row in Table Editor -> comments works too).
create table if not exists public.comments (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  item_type   text not null check (item_type in ('story', 'research', 'article')),
  item_id     text not null check (char_length(item_id) between 1 and 100),
  body        text not null check (char_length(trim(body)) between 1 and 1000)
);

create index if not exists comments_item_idx on public.comments (item_type, item_id, created_at);
create index if not exists comments_user_id_idx on public.comments (user_id);

-- Upgrades a comments table made before research could be commented on.
alter table public.comments drop constraint if exists comments_item_type_check;
alter table public.comments add constraint comments_item_type_check
  check (item_type in ('story', 'research', 'article'));

alter table public.comments enable row level security;

revoke all on public.comments from anon, authenticated;
grant select, delete on public.comments to authenticated;
grant insert (item_type, item_id, body) on public.comments to authenticated;

drop policy if exists "Users can see their own comments" on public.comments;
create policy "Users can see their own comments"
  on public.comments for select to authenticated
  using ((select auth.uid()) = user_id or (select public.is_admin()));

drop policy if exists "Users can comment" on public.comments;
create policy "Users can comment"
  on public.comments for insert to authenticated
  with check ((select auth.uid()) = user_id and public.is_reactable(item_type, item_id));

drop policy if exists "Users can delete their own comments" on public.comments;
create policy "Users can delete their own comments"
  on public.comments for delete to authenticated
  using ((select auth.uid()) = user_id or (select public.is_admin()));

-- The swear-word filter. Runs on every new comment, so it can't be skipped
-- by going around the website. The site shows this message to the commenter.
create or replace function public.comments_block_swear_words()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.body := trim(new.body);
  if public.has_swear_words(new.body) then
    raise exception 'Please keep it kind: comments can''t include swear words.'
      using errcode = '22023', hint = 'swear_words';
  end if;
  return new;
end;
$$;

drop trigger if exists comments_block_swear_words on public.comments;
create trigger comments_block_swear_words
  before insert on public.comments
  for each row execute function public.comments_block_swear_words();

-- Like and comment counts for a list of items, plus whether you liked each.
create or replace function public.get_reactions(kind text, items text[])
returns table (item_id text, likes integer, comments integer, liked boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id,
         (select count(*)::integer from public.likes l where l.item_type = kind and l.item_id = i.id),
         (select count(*)::integer from public.comments c where c.item_type = kind and c.item_id = i.id),
         exists (select 1 from public.likes l
                 where l.item_type = kind and l.item_id = i.id and l.user_id = (select auth.uid()))
  from unnest(items[1:200]) as i(id);
$$;

revoke all on function public.get_reactions(text, text[]) from public;
grant execute on function public.get_reactions(text, text[]) to anon, authenticated;

-- Comments on one item, oldest first, with the commenter's first name only
-- (never their email, school or last name).
create or replace function public.get_comments(kind text, item text)
returns table (id bigint, created_at timestamptz, author text, body text, mine boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select c.id, c.created_at, split_part(p.name, ' ', 1), c.body,
         coalesce(c.user_id = (select auth.uid()), false) or (select public.is_admin())
  from public.comments c
  join public.profiles p on p.id = c.user_id
  where c.item_type = kind and c.item_id = item
  order by c.created_at
  limit 500;
$$;

revoke all on function public.get_comments(text, text) from public;
grant execute on function public.get_comments(text, text) to anon, authenticated;

-- ─────────────────────────────────────────────
-- PARENT CONSENT rules. Accounts are for ages 13+. For a teen under 18:
--   * a parent approves the account before the teen can submit or earn points
--   * a parent approves each story/research about them, and the photo separately
-- Parents approve on parent.html after logging in with the email they were
-- asked at (Supabase emails them a log-in link). There is no separate
-- "Waiting for parent" status: an item is waiting while any of its consents
-- isn't approved, and the database refuses to publish it until then.
-- ─────────────────────────────────────────────

-- Asks the right parent(s) when a story, group member or research entry is added:
-- your own story/research -> your parent (if you're under 18); a nominee under
-- 18 -> the parent email given for them; each group member under 18 -> theirs.
create or replace function public.request_consents()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  fields jsonb := to_jsonb(new);
  parent text;
  teen uuid;
begin
  if tg_table_name = 'story_members' then
    if new.age < 18 then
      insert into public.consents (item_type, item_id, member_id, parent_email)
      values ('story', new.story_id, new.id, lower(new.parent_email));
    end if;
    return null;
  end if;
  if tg_table_name = 'research' or fields ->> 'submission_type' = 'self' then
    teen := new.user_id;
    if public.is_minor(teen) then
      parent := (select parent_email from public.profiles where id = teen);
    end if;
  elsif fields ->> 'submission_type' = 'nominee' and (fields ->> 'teen_age')::int < 18 then
    parent := fields ->> 'parent_email';
  end if;
  if parent is not null then
    insert into public.consents (item_type, item_id, teen_id, parent_email)
    values (case tg_table_name when 'research' then 'research' else 'story' end, new.id, teen, lower(parent));
  end if;
  return null;
end;
$$;

drop trigger if exists stories_request_consents on public.stories;
create trigger stories_request_consents after insert on public.stories
  for each row execute function public.request_consents();
drop trigger if exists research_request_consents on public.research;
create trigger research_request_consents after insert on public.research
  for each row execute function public.request_consents();
drop trigger if exists story_members_request_consents on public.story_members;
create trigger story_members_request_consents after insert on public.story_members
  for each row execute function public.request_consents();

-- A group has at most 15 teens.
create or replace function public.story_members_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (select count(*) from public.story_members where story_id = new.story_id) >= 15 then
    raise exception 'A group story can have at most 15 teens.' using errcode = '22023';
  end if;
  return new;
end;
$$;

drop trigger if exists story_members_limit on public.story_members;
create trigger story_members_limit before insert on public.story_members
  for each row execute function public.story_members_limit();

-- Nothing is published while a parent still has to approve it, and a group
-- needs 2+ teens. Runs on every status change, whoever makes it.
create or replace function public.guard_publish()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status = 'approved' and old.status is distinct from 'approved' then
    if not public.consents_complete(case tg_table_name when 'research' then 'research' else 'story' end, new.id) then
      raise exception 'A parent still needs to approve this before it can be published.' using errcode = '22023';
    end if;
    if to_jsonb(new) ->> 'submission_type' = 'group'
       and (select count(*) from public.story_members where story_id = new.id) < 2 then
      raise exception 'A group story needs at least 2 teens.' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists stories_guard_publish on public.stories;
create trigger stories_guard_publish before update of status on public.stories
  for each row execute function public.guard_publish();
drop trigger if exists research_guard_publish on public.research;
create trigger research_guard_publish before update of status on public.research
  for each row execute function public.guard_publish();

-- The logged-in user's email, once confirmed (a parent proves it by using the emailed link).
create or replace function public.my_verified_email()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select lower(email) from auth.users where id = (select auth.uid()) and email_confirmed_at is not null;
$$;

revoke all on function public.my_verified_email() from public, anon;
grant execute on function public.my_verified_email() to authenticated;

-- parent.html: everything addressed to the logged-in parent's email, newest
-- waiting items first. Shows enough to decide: who, what, and the photo.
create or replace function public.get_parent_requests()
returns table (
  id bigint, item_type text, decision text, photo_ok boolean, asked_at timestamptz,
  teen text, title text, detail text, photo_bucket text, photo_path text, item_status text
)
language sql
stable
security definer
set search_path = ''
as $$
  select c.id, c.item_type, c.decision, c.photo_ok, c.created_at,
         coalesce(m.first_name || ' ' || upper(m.last_initial) || '.', p.name, s.teen_name, r.researcher_name),
         case c.item_type when 'account' then 'Joining MSG Teens' when 'story' then s.teen_name else r.title end,
         case c.item_type when 'account' then p.school when 'story' then s.body else r.findings end,
         case when s.photo_path is not null then 'story-photos' when r.photo_path is not null then 'research-photos' end,
         coalesce(s.photo_path, r.photo_path),
         coalesce(s.status, r.status)
  from public.consents c
  left join public.profiles p on p.id = c.teen_id
  left join public.story_members m on m.id = c.member_id
  left join public.stories s on c.item_type = 'story' and s.id = c.item_id
  left join public.research r on c.item_type = 'research' and r.id = c.item_id
  where c.parent_email = public.my_verified_email()
  order by c.decision = 'pending' desc, c.created_at desc;
$$;

revoke all on function public.get_parent_requests() from public, anon;
grant execute on function public.get_parent_requests() to authenticated;

-- A parent approves (with their photo answer), declines, or later withdraws.
-- Withdrawing takes the story/research down at once ('removed'); approving
-- with photo = false keeps it up but hides the photo.
create or replace function public.parent_decide(consent_id bigint, new_decision text, photo boolean default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  c public.consents;
begin
  select * into c from public.consents where id = consent_id and parent_email = public.my_verified_email();
  if not found then
    raise exception 'This request isn''t addressed to your email.' using errcode = '42501';
  end if;
  if new_decision not in ('approved', 'declined', 'withdrawn') then
    raise exception 'Unknown decision %', new_decision;
  end if;
  update public.consents
     set decision = new_decision,
         photo_ok = case when new_decision = 'approved' then photo else false end,
         decided_at = now()
   where id = consent_id;
  if new_decision = 'withdrawn' and c.item_type = 'story' then
    update public.stories set status = 'removed' where id = c.item_id and status <> 'rejected';
  elsif new_decision = 'withdrawn' and c.item_type = 'research' then
    update public.research set status = 'removed' where id = c.item_id and status <> 'rejected';
  end if;
end;
$$;

revoke all on function public.parent_decide(bigint, text, boolean) from public, anon;
grant execute on function public.parent_decide(bigint, text, boolean) to authenticated;

-- Parents can see the photo they are asked about.
create or replace function public.parent_can_see_photo(bucket text, path text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.consents c
    left join public.stories s on c.item_type = 'story' and s.id = c.item_id
    left join public.research r on c.item_type = 'research' and r.id = c.item_id
    where c.parent_email = public.my_verified_email()
      and ((bucket = 'story-photos' and s.photo_path = path)
        or (bucket = 'research-photos' and r.photo_path = path)));
$$;

revoke all on function public.parent_can_see_photo(text, text) from public, anon;
grant execute on function public.parent_can_see_photo(text, text) to authenticated;

drop policy if exists "Parents can view photos they are asked about" on storage.objects;
create policy "Parents can view photos they are asked about"
  on storage.objects for select to authenticated
  using (bucket_id in ('story-photos', 'research-photos') and public.parent_can_see_photo(bucket_id, name));

drop policy if exists "Admins can view consent records" on public.consents;
create policy "Admins can view consent records"
  on public.consents for select to authenticated
  using ((select public.is_admin()));
grant select on public.consents to authenticated;

-- The Account page's banner: is the account set up, and is a parent's approval pending?
create or replace function public.get_my_status()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'has_birthdate', p.birthdate is not null,
    'minor', public.is_minor(p.id),
    'role', p.role,
    'parent_email', p.parent_email,
    'parent_decision', (select c.decision from public.consents c
                        where c.item_type = 'account' and c.teen_id = p.id order by c.id desc limit 1),
    'cleared', public.account_cleared(p.id),
    'is_admin', p.is_admin,
    'is_parent', exists (select 1 from public.consents c where c.parent_email = public.my_verified_email()))
  from public.profiles p
  where p.id = (select auth.uid());
$$;

revoke all on function public.get_my_status() from public, anon;
grant execute on function public.get_my_status() to authenticated;

-- Account page: add your birthdate (accounts made before the age rules), or
-- change your parent's email while you're waiting for their approval. Both
-- send a fresh request to the parent.
create or replace function public.set_my_age_info(birth date, parent text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me public.profiles;
  new_parent text := lower(nullif(trim(parent), ''));
begin
  select * into me from public.profiles where id = (select auth.uid());
  if not found then
    raise exception 'Please log in first.' using errcode = '42501';
  end if;
  if me.birthdate is null then
    if birth is null then
      raise exception 'Please enter your birthdate.' using errcode = '22023';
    end if;
    perform public.check_age(birth, new_parent, me.email);
    update public.profiles set birthdate = birth where id = me.id;
  else
    perform public.check_age(me.birthdate, new_parent, me.email);
  end if;
  if not public.is_minor(me.id) or public.account_cleared(me.id) then
    return;
  end if;
  update public.profiles set parent_email = new_parent where id = me.id;
  update public.consents set parent_email = new_parent, decision = 'pending', decided_at = null
   where item_type = 'account' and teen_id = me.id;
  if not found then
    insert into public.consents (item_type, teen_id, parent_email) values ('account', me.id, new_parent);
  end if;
end;
$$;

revoke all on function public.set_my_age_info(date, text) from public, anon;
grant execute on function public.set_my_age_info(date, text) to authenticated;

-- ─────────────────────────────────────────────
-- POINTS. Every point is a row in points_entries (the history); a member's
-- total (profiles.points) and the monthly leaderboard are added up from the
-- approved rows, so they never disagree.
--   * Published stories/research award points automatically (and take them
--     back if the item is unpublished).
--   * Teens log volunteer hours, Teens in Action activities and partner
--     challenges on the Account page; an admin approves them in the Points tab.
--   * Admins can award featured/challenge points or adjust a total.
-- Only accounts with the Teen role earn points. No points for likes/comments.
-- ─────────────────────────────────────────────

-- The point values, in one place. Change them here or in Table Editor ->
-- point_rules; the How Points Work page reads this table. Re-running this
-- file doesn't overwrite values you changed.
create table if not exists public.point_rules (
  action   text primary key,
  sort     integer not null default 0,
  label    text not null,
  points   integer,        -- empty = set per challenge by an admin
  per      text,           -- 'hour' = points per hour logged
  awarded  text not null
);

insert into public.point_rules (action, sort, label, points, per, awarded) values
  ('story_published',      1, 'Your story is published (own words, nominated or group)', 20, null, 'Admin publishes the story'),
  ('nomination_published', 2, 'You nominate another teen and their story is published', 5, null, 'Admin publishes the story'),
  ('research_published',   3, 'Your research entry is published', 25, null, 'Admin publishes the entry'),
  ('volunteer_hours',      4, 'Logged volunteer hours, with proof', 2, 'hour', 'Admin approves the log'),
  ('activity',             5, 'A Teens in Action activity completed, with a photo', 10, null, 'Admin approves the log'),
  ('featured',             6, 'Your story is chosen as the featured article', 15, null, 'Admin features it'),
  ('challenge',            7, 'Partner challenge (e.g. a Food Bank drive)', null, null, 'Admin approves the log'),
  ('volunteer_hours_cap', 99, 'Most volunteer hours counted each month', 20, 'hour', 'Limit')
on conflict (action) do nothing;

alter table public.point_rules enable row level security;
revoke all on public.point_rules from anon, authenticated;
grant select on public.point_rules to anon, authenticated;
drop policy if exists "Anyone can read the point rules" on public.point_rules;
create policy "Anyone can read the point rules" on public.point_rules for select to anon, authenticated using (true);

create table if not exists public.points_entries (
  id             bigint generated always as identity primary key,
  created_at     timestamptz not null default now(),
  user_id        uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  action         text not null check (action in ('story_published', 'nomination_published', 'research_published',
                                                 'volunteer_hours', 'activity', 'challenge', 'featured', 'adjustment')),
  points         integer not null default 0,
  status         text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  description    text check (char_length(description) between 1 and 300),
  activity_date  date,
  hours          numeric(4, 1) check (hours > 0 and hours <= 24),
  proof_contact  text check (char_length(proof_contact) between 1 and 300),
  proof_path     text check (char_length(proof_path) <= 500),
  item_type      text check (item_type in ('story', 'research')),
  item_id        bigint,
  note           text check (char_length(note) <= 500),
  decided_at     timestamptz,
  -- Logged good work needs a description, a date and proof (a photo for an activity).
  check (action not in ('volunteer_hours', 'activity', 'challenge')
         or (description is not null and activity_date is not null
             and (proof_path is not null or (action <> 'activity' and proof_contact is not null)))),
  check (action <> 'volunteer_hours' or hours is not null)
);

create index if not exists points_entries_user_idx on public.points_entries (user_id, status);
-- One automatic award per person, kind and story/research.
create unique index if not exists points_entries_auto_idx
  on public.points_entries (user_id, action, item_type, item_id) where item_id is not null;

alter table public.points_entries enable row level security;

revoke all on public.points_entries from anon, authenticated;
grant select on public.points_entries to authenticated;
grant insert (action, description, activity_date, hours, proof_contact, proof_path)
  on public.points_entries to authenticated;

drop policy if exists "Users can see their own points" on public.points_entries;
create policy "Users can see their own points"
  on public.points_entries for select to authenticated
  using ((select auth.uid()) = user_id or (select public.is_admin()));

drop policy if exists "Teens can log good work" on public.points_entries;
create policy "Teens can log good work"
  on public.points_entries for insert to authenticated
  with check (
    (select auth.uid()) = user_id
    and action in ('volunteer_hours', 'activity', 'challenge')
    and public.account_cleared((select auth.uid()))
    and exists (select 1 from public.profiles where id = (select auth.uid()) and role = 'teen')
  );

-- Keeps profiles.points equal to the approved total.
create or replace function public.update_points_total()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.profiles p
     set points = coalesce((select sum(e.points) from public.points_entries e
                            where e.user_id = p.id and e.status = 'approved'), 0)
   where p.id in (new.user_id, old.user_id);
  return null;
end;
$$;

drop trigger if exists points_entries_total on public.points_entries;
create trigger points_entries_total after insert or update or delete on public.points_entries
  for each row execute function public.update_points_total();

-- Points given before this history existed become one starting entry (runs once per member).
insert into public.points_entries (user_id, action, points, status, description, decided_at)
select p.id, 'adjustment', p.points, 'approved', 'Points from before the points history', p.created_at
from public.profiles p
where p.points <> 0 and not exists (select 1 from public.points_entries e where e.user_id = p.id);

-- Who should hold automatic points for a story/research right now.
create or replace function public.points_due(kind text, item bigint)
returns table (user_id uuid, action text, description text)
language sql
stable
security definer
set search_path = ''
as $$
  select d.uid, d.action, left(d.description, 300)
  from (
    select s.user_id as uid,
           case s.submission_type when 'nominee' then 'nomination_published' else 'story_published' end as action,
           case s.submission_type when 'nominee' then 'Nominated ' || s.teen_name else 'Story on the Wall of Fame' end as description
    from public.stories s
    where kind = 'story' and s.id = item and s.status = 'approved' and s.submission_type in ('self', 'nominee')
    union all
    select m.user_id, 'story_published', 'Group project: ' || s.teen_name
    from public.story_members m join public.stories s on s.id = m.story_id
    where kind = 'story' and s.id = item and s.status = 'approved' and m.user_id is not null
    union all
    select r.user_id, 'research_published', 'Research: ' || r.title
    from public.research r
    where kind = 'research' and r.id = item and r.status = 'approved'
  ) d
  join public.profiles p on p.id = d.uid
  where p.role = 'teen';
$$;

create or replace function public.sync_auto_points(kind text, item bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.points_entries e
     set status = 'rejected', decided_at = now(), note = 'No longer published'
   where e.item_type = kind and e.item_id = item and e.status = 'approved'
     and not exists (select 1 from public.points_due(kind, item) d
                     where d.user_id = e.user_id and d.action = e.action);
  insert into public.points_entries (user_id, action, points, status, description, item_type, item_id, decided_at)
  select d.user_id, d.action, coalesce(r.points, 0), 'approved', d.description, kind, item, now()
  from public.points_due(kind, item) d
  left join public.point_rules r on r.action = d.action
  on conflict (user_id, action, item_type, item_id) where item_id is not null
  do update set status = 'approved', decided_at = now(), note = null
  where public.points_entries.status <> 'approved';
end;
$$;

create or replace function public.sync_points_trigger()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_table_name = 'story_members' then
    perform public.sync_auto_points('story', coalesce(new.story_id, old.story_id));
  else
    perform public.sync_auto_points(case tg_table_name when 'research' then 'research' else 'story' end, new.id);
  end if;
  return null;
end;
$$;

drop trigger if exists stories_sync_points on public.stories;
create trigger stories_sync_points after update of status on public.stories
  for each row execute function public.sync_points_trigger();
drop trigger if exists research_sync_points on public.research;
create trigger research_sync_points after insert or update of status on public.research
  for each row execute function public.sync_points_trigger();
drop trigger if exists story_members_sync_points on public.story_members;
create trigger story_members_sync_points after update of user_id or delete on public.story_members
  for each row execute function public.sync_points_trigger();

-- Admin: award featured/challenge points or an adjustment (negative to take points away).
create or replace function public.admin_award_points(member_id uuid, kind text, amount integer, why text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  rule public.point_rules;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if kind not in ('featured', 'challenge', 'adjustment') then
    raise exception 'Unknown kind of award %', kind;
  end if;
  select * into rule from public.point_rules where action = kind;
  if coalesce(amount, rule.points) is null then
    raise exception 'Enter how many points to give.' using errcode = '22023';
  end if;
  insert into public.points_entries (user_id, action, points, status, description, decided_at)
  values (member_id, kind, coalesce(amount, rule.points), 'approved',
          left(coalesce(nullif(trim(why), ''), rule.label, 'Points adjustment'), 300), now());
end;
$$;

-- Admin Points queue: approve (points from point_rules, or a number you
-- enter), reject with a reason, or reject later to take points back.
-- Volunteer hours stop counting past the monthly cap.
create or replace function public.admin_decide_points(entry_id bigint, approve boolean, amount integer default null, why text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  e public.points_entries;
  rate integer;
  cap numeric;
  used numeric;
  counted numeric;
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  select * into e from public.points_entries where id = entry_id;
  if not found then
    raise exception 'Points entry % not found', entry_id;
  end if;
  if not approve then
    update public.points_entries set status = 'rejected', note = why, decided_at = now() where id = entry_id;
    return;
  end if;
  if amount is null then
    select points into rate from public.point_rules where action = e.action;
    amount := rate;
    if e.action = 'volunteer_hours' then
      select points into cap from public.point_rules where action = 'volunteer_hours_cap';
      select coalesce(sum(hours), 0) into used from public.points_entries
       where user_id = e.user_id and action = 'volunteer_hours' and status = 'approved' and id <> e.id
         and date_trunc('month', activity_date) = date_trunc('month', e.activity_date);
      counted := greatest(0, least(e.hours, coalesce(cap, e.hours) - used));
      amount := round(rate * counted);
      if counted < e.hours then
        why := coalesce(why, 'Counted ' || counted || ' of ' || e.hours || ' hours (monthly limit)');
      end if;
    end if;
  end if;
  if amount is null then
    raise exception 'Enter the points for this challenge.' using errcode = '22023';
  end if;
  update public.points_entries
     set status = 'approved', points = amount, note = why, decided_at = now()
   where id = entry_id;
end;
$$;

revoke all on function public.admin_award_points(uuid, text, integer, text) from public, anon;
revoke all on function public.admin_decide_points(bigint, boolean, integer, text) from public, anon;
grant execute on function public.admin_award_points(uuid, text, integer, text) to authenticated;
grant execute on function public.admin_decide_points(bigint, boolean, integer, text) to authenticated;

-- Home page leaderboard: this month's top 5 teens (first name + last initial),
-- with their biggest piece of good work. Resets on the 1st (UTC).
create or replace function public.get_leaderboard()
returns table (name text, did text, points bigint)
language sql
stable
security definer
set search_path = ''
as $$
  with month as (
    select e.user_id, sum(e.points) as total
    from public.points_entries e
    where e.status = 'approved' and e.decided_at >= date_trunc('month', now())
    group by e.user_id
    having sum(e.points) > 0
  )
  select split_part(trim(p.name), ' ', 1)
         || coalesce(' ' || upper(left(nullif(split_part(trim(p.name), ' ', 2), ''), 1)) || '.', ''),
         (select e.description from public.points_entries e
          where e.user_id = m.user_id and e.status = 'approved' and e.action <> 'adjustment'
            and e.decided_at >= date_trunc('month', now())
          order by e.points desc, e.id limit 1),
         m.total
  from month m
  join public.profiles p on p.id = m.user_id
  where p.role = 'teen'
  order by m.total desc, p.name
  limit 5;
$$;

revoke all on function public.get_leaderboard() from public;
grant execute on function public.get_leaderboard() to anon, authenticated;

-- ─────────────────────────────────────────────
-- GROUP STORY CLAIMS. A member's spot is matched to an account by first name
-- + school. The teen confirms "That's me" on the Account page and an admin
-- confirms the match; linked members can remove themselves.
-- ─────────────────────────────────────────────
create or replace function public.get_my_group_spots()
returns table (member_id bigint, group_name text, member text, role text, story_status text, linked boolean, claimed boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select m.id, s.teen_name, m.first_name || ' ' || upper(m.last_initial) || '.', m.role, s.status,
         m.user_id = me.id, m.claim_user_id = me.id
  from public.story_members m
  join public.stories s on s.id = m.story_id
  join public.profiles me on me.id = (select auth.uid())
  where s.status in ('pending', 'approved')
    and (m.user_id = me.id or m.claim_user_id = me.id
         or (m.user_id is null and m.claim_user_id is null
             and lower(m.first_name) = lower(split_part(trim(me.name), ' ', 1))
             and lower(trim(m.school)) = lower(trim(me.school))))
  order by s.created_at desc;
$$;

-- keep = true: "That's me" (waits for an admin); false: remove yourself / undo your claim.
create or replace function public.claim_group_spot(member_id bigint, keep boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  changed integer;
  removed integer := 0;
begin
  if keep then
    update public.story_members set claim_user_id = (select auth.uid())
     where id = member_id and user_id is null and claim_user_id is null
       and id in (select g.member_id from public.get_my_group_spots() g);
    get diagnostics changed = row_count;
  else
    update public.story_members set claim_user_id = null
     where id = member_id and claim_user_id = (select auth.uid());
    get diagnostics changed = row_count;
    delete from public.story_members where id = member_id and user_id = (select auth.uid());
    get diagnostics removed = row_count;
  end if;
  if changed + removed = 0 then
    raise exception 'That group spot isn''t available.' using errcode = '42501';
  end if;
end;
$$;

-- Admin: confirm or turn down a claim, or remove a member who doesn't belong.
create or replace function public.admin_set_member(member_id bigint, action text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can do this' using errcode = '42501';
  end if;
  if action = 'confirm' then
    update public.story_members set user_id = claim_user_id, claim_user_id = null
     where id = member_id and claim_user_id is not null;
  elsif action = 'reject' then
    update public.story_members set claim_user_id = null where id = member_id;
  elsif action = 'remove' then
    delete from public.story_members where id = member_id;
  else
    raise exception 'Unknown action %', action;
  end if;
end;
$$;

revoke all on function public.get_my_group_spots() from public, anon;
revoke all on function public.claim_group_spot(bigint, boolean) from public, anon;
revoke all on function public.admin_set_member(bigint, text) from public, anon;
grant execute on function public.get_my_group_spots() to authenticated;
grant execute on function public.claim_group_spot(bigint, boolean) to authenticated;
grant execute on function public.admin_set_member(bigint, text) to authenticated;

-- When a story or research entry is deleted, its consents, points, likes and
-- comments go with it (they point at it by item_type + item_id).
create or replace function public.forget_item()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  kind text := case tg_table_name when 'research' then 'research' else 'story' end;
begin
  delete from public.consents where item_type = kind and item_id = old.id;
  delete from public.points_entries where item_type = kind and item_id = old.id;
  delete from public.likes where item_type = kind and item_id = old.id::text;
  delete from public.comments where item_type = kind and item_id = old.id::text;
  return null;
end;
$$;

drop trigger if exists stories_forget on public.stories;
create trigger stories_forget after delete on public.stories
  for each row execute function public.forget_item();
drop trigger if exists research_forget on public.research;
create trigger research_forget after delete on public.research
  for each row execute function public.forget_item();
