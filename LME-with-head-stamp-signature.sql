-- =====================================================================
--  LME TERMLY REPORT FORM SYSTEM  +  LEARNER TRANSFER MANAGEMENT
--  Complete PostgreSQL / Supabase schema          (index-5.html base)
--
--  HOW TO RUN: Supabase Dashboard > SQL Editor > paste whole file > Run.
--  Safe to run on an empty project. Sections:
--    0  Extensions and enums
--    1  Core tables already used by index-5.html
--    2  Transfer module tables (new)
--    3  Helper functions
--    4  Triggers and AUTOMATION (register, class list, results, notices)
--    5  Staff / admin RPCs used by index-5.html
--    6  Parent RPCs (login by account AND by learner access code)
--    7  Transfer workflow RPCs (sending school, receiving school)
--    7b HEAD TEACHER DATE STAMP + SIGNATURE on school results and all documents
--    8  Views, dashboards, search and filter
--    9  Row Level Security
--   10  Storage buckets
--   11  Demo data (Chelston Secondary, Munali Boys, Munali Girls ...)
-- =====================================================================

-- =====================================================================
--  CLEAN RESET  (added to fix errors caused by leftovers of older versions:
--    42703 column "from_school_id" does not exist
--    42P13 return type mismatch in function declared to return user_role)
--  !! This DELETES every table, function, view and type that THIS file creates,
--  !! including any data in them (learners, results, transfers, profiles...),
--  !! so the schema below rebuilds from scratch.
--  !! Your Supabase logins in auth.users are NOT deleted.
--  Remove this block only if you have live data you want to keep.
-- =====================================================================
do $reset$
declare r record;
begin
  begin drop trigger if exists on_auth_user_created on auth.users;
  exception when others then raise notice 'auth trigger: %', sqlerrm; end;

  begin
    drop policy if exists "school assets read"  on storage.objects;
    drop policy if exists "school assets write" on storage.objects;
    drop policy if exists "transfer pdf read"   on storage.objects;
    drop policy if exists "transfer pdf write"  on storage.objects;
  exception when others then raise notice 'storage policies: %', sqlerrm; end;

  drop view if exists v_class_list, v_school_register, v_transferred_register, v_document_endorsements cascade;

  for r in select p.oid::regprocedure as sig
             from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('_create_transfer', '_endorse_doc', 'signoff_status', '_endorsement_payload', '_endorsement_scope', '_results_endorsement', '_results_hash', 'document_endorse', 'document_endorsement_get', 'document_revoke', 'document_setting', 'document_setting_set', 'document_settings_list', 'is_head', 'results_endorse_term', 'admin_provision_user', 'app_role', 'app_school', 'can_issue', 'class_label_of', 'code_guard', 'handle_new_user', 'is_my_child', 'is_super', 'manage_user', 'my_name', 'notifications_mark_read', 'notify_heads', 'notify_parent', 'parent_child_subjects', 'parent_children', 'parent_link_child', 'parent_my_transfers', 'parent_results', 'parent_set_subjects', 'parent_status_text', 'parent_subject_checklist', 'parent_transfer_cancel', 'parent_transfer_certificate', 'parent_transfer_create', 'parent_transfer_details', 'parent_transfer_document', 'parent_transfer_request', 'parent_transfer_status', 'public_schools', 'request_join', 'resolve_code', 'school_asset_set', 'school_name', 'school_totals', 'search_register', 'search_transferred', 'search_transfers', 'set_staff_title', 'transfer_dashboard', 'transfer_decide', 'transfer_forward', 'transfer_issue', 'transfer_list', 'transfer_refuse', 'transfer_set_details', 'trg_learner_status', 'trg_results_guard', 'trg_transfer_event', 'trg_transfer_guard', 'trg_transfer_issued', 'trg_transfer_notify', 'trg_transfer_ref') loop
    execute 'drop function if exists ' || r.sig || ' cascade';
  end loop;

  for r in select tablename from pg_tables
            where schemaname = 'public'
              and (tablename in ('schools', 'profiles', 'grading_scale', 'classes', 'class_subjects', 'learners', 'results', 'class_terms', 'subscriptions', 'site_images', 'audit_log', 'guardian_links', 'learner_subjects', 'school_assets', 'transfer_requests', 'transfer_request_subjects', 'transfer_events', 'transfer_documents', 'document_downloads', 'transfers', 'legacy_transfer_requests', 'notifications', 'transfer_passes', 'code_failures', 'school_document_settings', 'document_endorsements') or tablename like '%\_old\_20261201') loop
    execute format('drop table if exists public.%I cascade', r.tablename);
  end loop;

  drop sequence if exists public.transfer_ref_seq cascade;

  begin drop type if exists public.user_role cascade;       exception when others then raise notice 'user_role: %', sqlerrm; end;
  begin drop type if exists public.transfer_status cascade; exception when others then raise notice 'transfer_status: %', sqlerrm; end;
  begin drop type if exists public.app_role;                exception when others then raise notice 'app_role type: %', sqlerrm; end;
end $reset$;

-- ---------------------------------------------------------------------
-- 0. EXTENSIONS AND ENUMS
-- ---------------------------------------------------------------------
create extension if not exists pgcrypto;
create extension if not exists pg_trgm;

do $$ begin
  create type user_role as enum
    ('super_admin','school_admin','teacher','district_admin','ministry_admin','parent');
exception when duplicate_object then null; end $$;

-- Workflow statuses (same keys index-5.html already uses, plus 'cancelled'):
--   requested : parent submitted, waiting for sending-school review   (PENDING)
--   sent      : sending school reviewed, waiting for receiving school (PENDING)
--   approved  : receiving school accepted, waiting for head's final   (PENDING)
--               approval and issue
--   issued    : approved and issued - learner moved automatically     (APPROVED)
--   declined  : declined by the receiving school                      (DECLINED)
--   refused   : declined by the sending school head / deputy          (DECLINED)
--   cancelled : withdrawn by the parent before review
do $$ begin
  create type transfer_status as enum
    ('requested','sent','approved','issued','declined','refused','cancelled');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------
-- 1. CORE TABLES (used by the existing app)
-- ---------------------------------------------------------------------
create table if not exists schools (
  id             uuid primary key default gen_random_uuid(),
  name           text not null,
  code           text unique,                       -- EMIS code
  province       text,
  district       text,
  school_type    text not null default 'mixed' check (school_type in ('boys','girls','mixed')),
  head_teacher   text,
  phone          text,
  email          text,
  address        text,
  pass_mark      int  not null default 40,
  min_pass_rate  numeric(4,3) not null default 0.5,
  active         boolean not null default true,
  created_at     timestamptz not null default now()
);
create index if not exists schools_loc_idx on schools (province, district);
create index if not exists schools_name_trgm on schools using gin (name gin_trgm_ops);

-- One row per login. id = Supabase auth user id.
create table if not exists profiles (
  id              uuid primary key references auth.users(id) on delete cascade,
  email           text,
  full_name       text,
  phone           text,
  role            user_role not null default 'teacher',
  school_id       uuid references schools(id) on delete set null,
  staff_title     text check (staff_title in ('Head teacher','Deputy head teacher','Administrator')),
  can_edit_names  boolean not null default false,
  added_by        uuid references profiles(id) on delete set null,
  active          boolean not null default false,
  last_seen_at    timestamptz,
  created_at      timestamptz not null default now()
);
create index if not exists profiles_school_idx on profiles (school_id, role);

create table if not exists grading_scale (
  id         uuid primary key default gen_random_uuid(),
  school_id  uuid not null references schools(id) on delete cascade,
  grade      int  not null,
  min_mark   int  not null,
  level      text not null,
  comment    text,
  unique (school_id, grade)
);

create table if not exists classes (
  id                uuid primary key default gen_random_uuid(),
  school_id         uuid not null references schools(id) on delete cascade,
  form              int  not null check (form between 1 and 12),   -- "grade"
  name              text not null,
  class_teacher_id  uuid references profiles(id) on delete set null,
  status            text not null default 'ACTIVE',
  created_at        timestamptz not null default now(),
  unique (school_id, form, name)
);

create table if not exists class_subjects (
  id          uuid primary key default gen_random_uuid(),
  school_id   uuid not null references schools(id) on delete cascade,
  class_id    uuid not null references classes(id) on delete cascade,
  position    int  not null,
  name        text not null,
  teacher_id  uuid references profiles(id) on delete set null,
  unique (class_id, name)
);

create table if not exists learners (
  id              uuid primary key default gen_random_uuid(),
  school_id       uuid not null references schools(id) on delete cascade,
  class_id        uuid references classes(id) on delete set null,
  sn              int,
  admission_no    text,
  surname         text not null,
  forenames       text not null,
  sex             text check (sex in ('M','F')),
  date_of_birth   date,
  guardian_name   text,
  guardian_phone  text,
  guardian_email  text,
  access_code     text unique,                       -- private parent code e.g. P001-37470
  status          text not null default 'ACTIVE' check (status in ('ACTIVE','TRANSFERRED','WITHDRAWN','GRADUATED')),
  enrolled_on     date default current_date,
  left_on         date,
  created_at      timestamptz not null default now()
);
create index if not exists learners_school_status_idx on learners (school_id, status);
create index if not exists learners_class_idx on learners (class_id) where status = 'ACTIVE';
create index if not exists learners_name_trgm on learners using gin ((surname || ' ' || forenames) gin_trgm_ops);

create table if not exists results (
  id          uuid primary key default gen_random_uuid(),
  school_id   uuid not null references schools(id) on delete cascade,
  learner_id  uuid not null references learners(id) on delete cascade,
  subject_id  uuid not null references class_subjects(id) on delete cascade,
  term        int  not null check (term between 1 and 3),
  year        int  not null,
  mark        numeric(5,2) check (mark between 0 and 100),
  absent      boolean not null default false,
  updated_at  timestamptz not null default now(),
  unique (learner_id, subject_id, term, year)
);
create index if not exists results_school_term_idx on results (school_id, year, term);

create table if not exists class_terms (
  id              uuid primary key default gen_random_uuid(),
  school_id       uuid not null references schools(id) on delete cascade,
  class_id        uuid not null references classes(id) on delete cascade,
  term            int  not null,
  year            int  not null,
  next_term_opens date,
  date_issued     date,
  unique (class_id, term, year)
);

-- Plans / payments
create table if not exists subscriptions (
  id          uuid primary key default gen_random_uuid(),
  school_id   uuid not null references schools(id) on delete cascade,
  plan        text not null,
  amount      numeric(12,2) not null default 0,
  currency    text not null default 'ZMW',
  method      text,
  phone       text,
  reference   text,
  status      text not null default 'pending' check (status in ('pending','active','rejected','revoked','expired')),
  starts_on   date,
  ends_on     date,
  created_by  uuid references profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);

-- Generic image / settings store used by the app (stamp config, plans, pay numbers)
create table if not exists site_images (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null,
  title       text,
  data        text,
  created_at  timestamptz not null default now()
);
create index if not exists site_images_kind_idx on site_images (kind, title);

create table if not exists audit_log (
  id         bigint generated always as identity primary key,
  user_id    uuid references profiles(id) on delete set null,
  school_id  uuid references schools(id) on delete set null,
  action     text not null,
  detail     text,
  at         timestamptz not null default now()
);
create index if not exists audit_school_at_idx on audit_log (school_id, at desc);

-- Parent / guardian logins linked to their own children only
create table if not exists guardian_links (
  user_id       uuid not null references profiles(id) on delete cascade,
  learner_id    uuid not null references learners(id) on delete cascade,
  relationship  text default 'Parent / guardian',
  created_at    timestamptz not null default now(),
  primary key (user_id, learner_id)
);
create index if not exists guardian_links_learner_idx on guardian_links (learner_id);

-- ---------------------------------------------------------------------
-- 2. TRANSFER MODULE TABLES
-- ---------------------------------------------------------------------
alter table learners add column if not exists former_class_id uuid references classes(id) on delete set null;

-- Subjects each learner takes (the parent's checklist; head can correct)
create table if not exists learner_subjects (
  learner_id    uuid not null references learners(id) on delete cascade,
  subject_name  text not null,
  taken         boolean not null default true,
  chosen_by     text not null default 'parent' check (chosen_by in ('parent','school')),
  updated_by    uuid references profiles(id) on delete set null,
  updated_at    timestamptz not null default now(),
  primary key (learner_id, subject_name)
);

-- School date stamp image and head's signature (one active of each per school)
create table if not exists school_assets (
  id            uuid primary key default gen_random_uuid(),
  school_id     uuid not null references schools(id) on delete cascade,
  kind          text not null check (kind in ('stamp','signature')),
  image_data    text check (image_data like 'data:image/%'),   -- base64 data URL
  storage_path  text,                                          -- or file in bucket school-assets
  uploaded_by   uuid references profiles(id) on delete set null,
  active        boolean not null default true,
  created_at    timestamptz not null default now(),
  check (image_data is not null or storage_path is not null)
);
create unique index if not exists school_assets_one_active on school_assets (school_id, kind) where active;

create sequence if not exists transfer_ref_seq;

-- The transfer request itself (one row per request, whole workflow)
create table if not exists transfer_requests (
  id                    uuid primary key default gen_random_uuid(),
  ref                   text unique,                         -- TRF-2026-00001
  learner_id            uuid not null references learners(id) on delete cascade,
  from_school_id        uuid not null references schools(id),
  -- Option A: specific school  -> to_school_id set
  -- Option B: open transfer    -> to_school_id null, province + district chosen
  to_school_id          uuid references schools(id),
  to_province           text,
  to_district           text,
  learner_name          text not null,
  sex                   text,
  class_label           text,
  form                  int,
  guardian_name         text,
  guardian_phone        text,
  requested_by          uuid references profiles(id) on delete set null,   -- parent login (null = access-code request)
  reason                text not null,
  conduct_comment       text,                                -- head / deputy comment on behaviour
  conduct_by            uuid references profiles(id) on delete set null,
  status                transfer_status not null default 'requested',
  decision_note         text,
  requested_at          timestamptz not null default now(),
  reviewed_by           uuid references profiles(id) on delete set null,
  reviewed_at           timestamptz,
  receiving_decided_by  uuid references profiles(id) on delete set null,
  receiving_decided_at  timestamptz,
  issued_by             uuid references profiles(id) on delete set null,
  issue_date            date,                                -- date stamp, set by the server
  issued_at             timestamptz,
  stamp_asset_id        uuid references school_assets(id),
  signature_asset_id    uuid references school_assets(id),
  updated_at            timestamptz not null default now(),
  constraint tr_dest_chk   check (to_school_id is not null or (to_province is not null and to_district is not null)),
  constraint tr_school_chk check (to_school_id is null or to_school_id <> from_school_id),
  constraint tr_issue_chk  check (status <> 'issued' or (issue_date is not null and conduct_comment is not null and to_school_id is not null))
);
create index if not exists tr_from_idx   on transfer_requests (from_school_id, status);
create index if not exists tr_to_idx     on transfer_requests (to_school_id, status);
create index if not exists tr_open_idx   on transfer_requests (to_province, to_district) where to_school_id is null;
create index if not exists tr_learner_idx on transfer_requests (learner_id);
-- a learner can have only ONE live request at a time
create unique index if not exists tr_one_live_per_learner on transfer_requests (learner_id)
  where status in ('requested','sent','approved');
-- HEAD TEACHER DATE STAMP + SIGNATURE ON DOCUMENTS ---------------------
-- Document types that can carry the head teacher's date stamp and signature:
--   results         school results (one sign-off per class, term and year)
--   transfer_letter the approved transfer letter (applied automatically when it is issued)
--   testimonial     testimonial / reference letter for a learner
--   certificate     certificate (completion, merit, attendance ...)
--   report          other reports and returns
--   other           any other document (identified by the reference given)
-- Per-school choice: which documents get the stamp and/or the signature, and
-- whether results are kept back from parents until the head has signed them.
create table if not exists school_document_settings (
  school_id               uuid not null references schools(id) on delete cascade,
  doc_type                text not null check (doc_type in ('results','testimonial','certificate','report','other')),
  add_date_stamp          boolean not null default true,    -- school stamp image + date
  add_signature           boolean not null default true,    -- head teacher's signature image
  require_before_release  boolean not null default false,   -- results only: parents see nothing until signed
  placement               text not null default 'bottom_right'   -- always the BOTTOM of the page; head picks the side
                          check (placement in ('bottom_left','bottom_center','bottom_right')),
  updated_by              uuid references profiles(id) on delete set null,
  updated_at              timestamptz not null default now(),
  primary key (school_id, doc_type)
);

-- Every date stamp + signature ever applied (also the audit trail).
-- It stores WHICH stamp and signature images were used; the images stay in school_assets.
create table if not exists document_endorsements (
  id                  uuid primary key default gen_random_uuid(),
  school_id           uuid not null references schools(id) on delete cascade,
  doc_type            text not null check (doc_type in ('results','transfer_letter','testimonial','certificate','report','other')),
  doc_title           text,
  scope_key           text not null,                        -- exactly what was signed (see _endorsement_scope)
  class_id            uuid references classes(id) on delete set null,
  term                int  check (term between 1 and 3),
  year                int,
  learner_id          uuid references learners(id) on delete set null,
  request_id          uuid references transfer_requests(id) on delete set null,
  doc_ref             text,
  content_hash        text,                                 -- results: fingerprint of the marks at signing time
  stamp_asset_id      uuid references school_assets(id),
  signature_asset_id  uuid references school_assets(id),
  stamp_date          date not null,                        -- set by the server (Lusaka date), never by the browser
  signed_by           uuid references profiles(id) on delete set null,
  signed_by_name      text,
  signed_by_title     text,
  signed_at           timestamptz not null default now(),
  revoked_at          timestamptz,
  revoked_by          uuid references profiles(id) on delete set null,
  revoke_reason       text,
  constraint de_something_chk check (stamp_asset_id is not null or signature_asset_id is not null)
);
-- one live (not withdrawn) sign-off per document
create unique index if not exists de_one_live on document_endorsements (school_id, doc_type, scope_key) where revoked_at is null;
create index if not exists de_school_idx on document_endorsements (school_id, signed_at desc);
create index if not exists de_class_idx  on document_endorsements (class_id, term, year) where revoked_at is null;

-- Subjects on a request: parent's ticks, then the head's corrected ticks
create table if not exists transfer_request_subjects (
  request_id       uuid not null references transfer_requests(id) on delete cascade,
  subject_name     text not null,
  parent_selected  boolean not null default false,
  final_selected   boolean not null default false,
  primary key (request_id, subject_name)
);

-- Full history of who did what (transparency)
create table if not exists transfer_events (
  id           bigint generated always as identity primary key,
  request_id   uuid not null references transfer_requests(id) on delete cascade,
  from_status  transfer_status,
  to_status    transfer_status not null,
  actor_id     uuid references profiles(id) on delete set null,
  actor_name   text,
  note         text,
  at           timestamptz not null default now()
);
create index if not exists transfer_events_req_idx on transfer_events (request_id, at);

-- Frozen copy of the data printed on each PDF (request form and approved letter)
create table if not exists transfer_documents (
  id           uuid primary key default gen_random_uuid(),
  request_id   uuid not null references transfer_requests(id) on delete cascade,
  kind         text not null check (kind in ('request','letter')),
  snapshot     jsonb not null,
  pdf_path     text,                                   -- optional stored copy in bucket transfer-pdfs
  created_at   timestamptz not null default now(),
  unique (request_id, kind)
);
create table if not exists document_downloads (
  id           bigint generated always as identity primary key,
  document_id  uuid not null references transfer_documents(id) on delete cascade,
  user_id      uuid references profiles(id) on delete set null,
  at           timestamptz not null default now()
);

-- TRANSFERRED LEARNERS REGISTER (also the existing app's "transfers" log)
create table if not exists transfers (
  id                    uuid primary key default gen_random_uuid(),
  school_id             uuid not null references schools(id) on delete cascade,   -- the school the learner LEFT
  log_no                int  not null,
  learner_id            uuid references learners(id) on delete set null,
  learner_name          text not null,
  sn                    int,
  class_label           text,
  sex                   text,
  transfer_date         date not null default current_date,
  to_school             text,
  to_district           text,
  to_province           text,
  destination_school_id uuid references schools(id),
  transfer_ref          text,
  request_id            uuid unique references transfer_requests(id),
  subjects              text[] not null default '{}',
  conduct_comment       text,
  created_by            uuid references profiles(id) on delete set null,
  created_at            timestamptz not null default now(),
  unique (school_id, log_no)
);
create index if not exists transfers_school_date_idx on transfers (school_id, transfer_date desc);

-- Legacy parent "request" inbox of index-5.html (kept so old screens still work)
create table if not exists legacy_transfer_requests (
  id uuid primary key default gen_random_uuid(),
  school_id uuid references schools(id) on delete cascade,
  learner_id uuid references learners(id) on delete cascade,
  learner_name text, class_label text, guardian_name text, guardian_phone text,
  to_school text, to_district text, to_province text, reason text,
  status text not null default 'pending' check (status in ('pending','done','dismissed')),
  created_at timestamptz not null default now()
);

-- In-app notices + SMS/email queue
create table if not exists notifications (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid references profiles(id) on delete cascade,
  school_id   uuid references schools(id) on delete cascade,
  channel     text not null default 'in_app' check (channel in ('in_app','sms','email')),
  recipient   text,                                    -- phone or email for sms / email
  kind        text not null default 'transfer',
  title       text not null,
  body        text,
  request_id  uuid references transfer_requests(id) on delete cascade,
  status      text not null default 'queued' check (status in ('queued','sent','failed')),
  read_at     timestamptz,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz
);
create index if not exists notif_user_idx   on notifications (user_id, read_at, created_at desc);
create index if not exists notif_queue_idx  on notifications (channel, status) where channel <> 'in_app';

-- ---------------------------------------------------------------------
-- 3. HELPER FUNCTIONS
-- ---------------------------------------------------------------------
create or replace function app_role() returns user_role
language sql stable security definer set search_path = public as
$$ select role from profiles where id = auth.uid() and active $$;

create or replace function app_school() returns uuid
language sql stable security definer set search_path = public as
$$ select school_id from profiles where id = auth.uid() and active $$;

create or replace function is_super() returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce(app_role() = 'super_admin', false) $$;

-- ONLY the Head teacher (not the deputy) may add the date stamp + signature to results and documents
create or replace function is_head() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from profiles
                  where id = auth.uid() and active and role = 'school_admin'
                    and staff_title = 'Head teacher') $$;

-- Only the Head teacher or Deputy head teacher may issue / decide transfers
create or replace function can_issue() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from profiles
                  where id = auth.uid() and active and role = 'school_admin'
                    and staff_title in ('Head teacher','Deputy head teacher')) $$;

create or replace function my_name() returns text
language sql stable security definer set search_path = public as
$$ select coalesce(full_name, email) from profiles where id = auth.uid() $$;

create or replace function school_name(p uuid) returns text
language sql stable security definer set search_path = public as
$$ select name from schools where id = p $$;

create or replace function is_my_child(p_learner uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from guardian_links where user_id = auth.uid() and learner_id = p_learner) $$;

create or replace function class_label_of(p_class uuid) returns text
language sql stable security definer set search_path = public as
$$ select 'Form ' || form || ' ' || name from classes where id = p_class $$;

-- notify every active head / deputy of one school
create or replace function notify_heads(p_school uuid, p_title text, p_body text, p_req uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into notifications (user_id, school_id, title, body, request_id, status)
  select id, p_school, p_title, p_body, p_req, 'sent'
  from profiles
  where school_id = p_school and active and role = 'school_admin'
    and staff_title in ('Head teacher','Deputy head teacher');
end $$;

-- notify the parent: in-app for linked parent logins + SMS to the guardian phone
create or replace function notify_parent(p_req transfer_requests, p_title text, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into notifications (user_id, title, body, request_id, status)
  select distinct u, p_title, p_body, p_req.id, 'sent'
  from (select p_req.requested_by as u
        union select user_id from guardian_links where learner_id = p_req.learner_id) x
  where u is not null;
  if coalesce(p_req.guardian_phone,'') <> '' then
    insert into notifications (channel, recipient, title, body, request_id, status)
    values ('sms', p_req.guardian_phone, p_title, p_body, p_req.id, 'queued');
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 4. TRIGGERS AND AUTOMATION
-- ---------------------------------------------------------------------

-- 4.1 New auth user -> profile. Role is NEVER taken from user-supplied metadata.
--     Parents who sign up themselves are active parents; everyone else waits for an admin.
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare is_parent boolean := coalesce(new.raw_user_meta_data->>'signup','') = 'parent';
begin
  insert into profiles (id, email, full_name, phone, role, active)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name', new.email),
          new.raw_user_meta_data->>'phone',
          case when is_parent then 'parent'::user_role else 'teacher'::user_role end,
          is_parent)
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

-- 4.2 Reference number
create or replace function trg_transfer_ref() returns trigger
language plpgsql as $$
begin
  if new.ref is null then
    new.ref := 'TRF-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('transfer_ref_seq')::text, 5, '0');
  end if;
  return new;
end $$;
drop trigger if exists transfer_ref on transfer_requests;
create trigger transfer_ref before insert on transfer_requests
  for each row execute function trg_transfer_ref();

-- 4.3 Closed requests can never be changed; keep updated_at
create or replace function trg_transfer_guard() returns trigger
language plpgsql as $$
begin
  if old.status in ('issued','declined','refused','cancelled') then
    raise exception 'This transfer is closed (%) and cannot be changed', old.status;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists transfer_guard on transfer_requests;
create trigger transfer_guard before update on transfer_requests
  for each row execute function trg_transfer_guard();

-- 4.4 Event history
create or replace function trg_transfer_event() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into transfer_events (request_id, from_status, to_status, actor_id, actor_name, note)
    values (new.id, null, new.status, auth.uid(), coalesce(my_name(), new.guardian_name), 'Request submitted');
  elsif new.status is distinct from old.status then
    insert into transfer_events (request_id, from_status, to_status, actor_id, actor_name, note)
    values (new.id, old.status, new.status, auth.uid(), my_name(), new.decision_note);
  end if;
  return new;
end $$;
drop trigger if exists transfer_event on transfer_requests;
create trigger transfer_event after insert or update of status on transfer_requests
  for each row execute function trg_transfer_event();

-- 4.5 NOTIFICATIONS on every status change
create or replace function trg_transfer_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare fs text := school_name(new.from_school_id); ts text := school_name(new.to_school_id);
        d record;
begin
  if tg_op = 'INSERT' then
    perform notify_heads(new.from_school_id, 'New transfer request: ' || new.learner_name,
      'Reference ' || new.ref || '. Review the subjects, add a conduct comment and forward it.', new.id);
    perform notify_parent(new, 'Transfer request received',
      'Your request ' || new.ref || ' for ' || new.learner_name || ' was received by ' || fs || '.');
  elsif new.status is distinct from old.status then
    if new.status = 'sent' then
      if new.to_school_id is not null then
        perform notify_heads(new.to_school_id, 'Incoming transfer request: ' || new.learner_name,
          'From ' || fs || '. Open the request to view subjects, reason and conduct comment, then accept or decline.', new.id);
      else   -- open transfer: tell every head / deputy in the chosen province + district
        for d in select id from schools
                 where province = new.to_province and district = new.to_district
                   and active and id <> new.from_school_id loop
          perform notify_heads(d.id, 'Open transfer request: ' || new.learner_name,
            'From ' || fs || ' to any school in ' || new.to_district || ', ' || new.to_province || '. The first school to accept takes the learner.', new.id);
        end loop;
      end if;
      perform notify_parent(new, 'Transfer sent to the receiving school',
        new.ref || ': your request was reviewed by ' || fs || ' and sent for acceptance.');
    elsif new.status = 'approved' then
      perform notify_heads(new.from_school_id, 'Accepted by ' || coalesce(ts,'receiving school') || ': ' || new.learner_name,
        'Give the final approval to issue the transfer letter.', new.id);
      perform notify_parent(new, 'Accepted by the receiving school',
        new.ref || ': ' || coalesce(ts,'the receiving school') || ' accepted ' || new.learner_name || '. Waiting for the head teacher''s final approval.');
    elsif new.status = 'declined' then
      perform notify_parent(new, 'Transfer declined by the receiving school',
        new.ref || ': declined.' || coalesce(' Note: ' || new.decision_note, ''));
      perform notify_heads(new.from_school_id, 'Receiving school declined: ' || new.learner_name, coalesce(new.decision_note,''), new.id);
    elsif new.status = 'refused' then
      perform notify_parent(new, 'Transfer declined by the head teacher',
        new.ref || ': declined by ' || fs || '.' || coalesce(' Reason: ' || new.decision_note, ''));
    elsif new.status = 'issued' then
      perform notify_parent(new, 'Transfer approved and issued',
        new.ref || ': approved on ' || to_char(new.issue_date,'DD Mon YYYY') || '. You can now download the transfer letter (PDF).');
      perform notify_heads(new.to_school_id, 'Learner transferring to you: ' || new.learner_name,
        'Transfer ' || new.ref || ' from ' || fs || ' was issued on ' || to_char(new.issue_date,'DD Mon YYYY') || '.', new.id);
    end if;
  end if;
  return new;
end $$;
drop trigger if exists transfer_notify on transfer_requests;
create trigger transfer_notify after insert or update of status on transfer_requests
  for each row execute function trg_transfer_notify();

-- 4.6 A learner leaving the active register is removed from the class list automatically
--     (works for the new workflow AND for the old direct "Transfer form" in index-5.html)
create or replace function trg_learner_status() returns trigger
language plpgsql as $$
begin
  if new.status = 'TRANSFERRED' and old.status = 'ACTIVE' then
    new.former_class_id := old.class_id;       -- b) removed from the class list
    new.class_id := null;
    new.left_on := coalesce(new.left_on, current_date);
  elsif new.status = 'ACTIVE' and old.status = 'TRANSFERRED' then   -- re-admit
    new.class_id := coalesce(new.class_id, old.former_class_id);
    new.left_on := null;
  end if;
  return new;
end $$;
drop trigger if exists learner_status on learners;
create trigger learner_status before update of status on learners
  for each row execute function trg_learner_status();

-- 4.7 No marks can be recorded for a learner who is not in the class list any more
create or replace function trg_results_guard() returns trigger
language plpgsql as $$
begin
  if exists (select 1 from learners where id = new.learner_id and status <> 'ACTIVE') then
    raise exception 'This learner is no longer on the class list (transferred or withdrawn)';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists results_guard on results;
create trigger results_guard before insert or update on results
  for each row execute function trg_results_guard();

-- 4.8 AUTOMATIC UPDATE WHEN A TRANSFER IS ISSUED
--     a) learner leaves the active school register   (status -> TRANSFERRED)
--     b) learner leaves the class list               (trigger 4.6)
--     c) learner is entered in the Transferred Learners Register with date,
--        destination school and transfer reference
--     + frozen letter snapshot is saved for the parent PDF
create or replace function trg_transfer_issued() returns trigger
language plpgsql security definer set search_path = public as $$
declare l learners%rowtype; v_log int; v_to schools%rowtype; v_from schools%rowtype; subs text[];
        v_stamp text; v_sig text;
begin
  if new.status <> 'issued' or old.status = 'issued' then return new; end if;

  select * into l      from learners where id = new.learner_id for update;
  select * into v_to   from schools  where id = new.to_school_id;
  select * into v_from from schools  where id = new.from_school_id;
  select coalesce(array_agg(subject_name order by subject_name), '{}') into subs
    from transfer_request_subjects where request_id = new.id and final_selected;

  perform pg_advisory_xact_lock(hashtext('tlog_' || new.from_school_id::text));
  select coalesce(max(log_no), 0) + 1 into v_log from transfers where school_id = new.from_school_id;

  -- a) + b)
  update learners set status = 'TRANSFERRED', left_on = new.issue_date where id = new.learner_id;

  -- c)
  insert into transfers (school_id, log_no, learner_id, learner_name, sn, class_label, sex, transfer_date,
                         to_school, to_district, to_province, destination_school_id, transfer_ref,
                         request_id, subjects, conduct_comment, created_by)
  values (new.from_school_id, v_log, new.learner_id, new.learner_name, l.sn, new.class_label, new.sex, new.issue_date,
          v_to.name, v_to.district, v_to.province, v_to.id, new.ref,
          new.id, subs, new.conduct_comment, new.issued_by);

  select image_data into v_stamp from school_assets where id = new.stamp_asset_id;
  select image_data into v_sig   from school_assets where id = new.signature_asset_id;

  insert into transfer_documents (request_id, kind, snapshot)
  values (new.id, 'letter', jsonb_build_object(
    'ref', new.ref, 'issue_date', new.issue_date,
    'learner', new.learner_name, 'sex', new.sex, 'class', new.class_label,
    'from_school', v_from.name, 'from_district', v_from.district, 'from_province', v_from.province,
    'head', v_from.head_teacher,
    'to_school', v_to.name, 'to_district', v_to.district, 'to_province', v_to.province,
    'subjects', to_jsonb(subs), 'conduct_comment', new.conduct_comment, 'reason', new.reason,
    'stamp_image', v_stamp, 'signature_image', v_sig))
  on conflict (request_id, kind) do nothing;

  -- the letter's stamp + signature also go into the common endorsement log (section 7b)
  if new.stamp_asset_id is not null or new.signature_asset_id is not null then
    insert into document_endorsements (school_id, doc_type, doc_title, scope_key, learner_id, request_id, doc_ref,
                                       stamp_asset_id, signature_asset_id, stamp_date, signed_by, signed_by_name, signed_by_title)
    values (new.from_school_id, 'transfer_letter', 'Transfer letter ' || new.ref, 'request:' || new.id::text,
            new.learner_id, new.id, new.ref, new.stamp_asset_id, new.signature_asset_id, new.issue_date, new.issued_by,
            (select coalesce(full_name, email) from profiles where id = new.issued_by),
            (select staff_title from profiles where id = new.issued_by))
    on conflict do nothing;
  end if;

  insert into audit_log (user_id, school_id, action, detail)
  values (new.issued_by, new.from_school_id, 'transfer.issued', new.ref || ': ' || new.learner_name || ' -> ' || v_to.name);
  return new;
end $$;
drop trigger if exists transfer_issued on transfer_requests;
create trigger transfer_issued after update of status on transfer_requests
  for each row when (new.status = 'issued' and old.status is distinct from 'issued')
  execute function trg_transfer_issued();

-- ---------------------------------------------------------------------
-- 5. STAFF / ADMIN RPCs (already called by index-5.html)
-- ---------------------------------------------------------------------
create table if not exists transfer_passes (          -- "Not for us" on an OPEN transfer
  request_id  uuid not null references transfer_requests(id) on delete cascade,
  school_id   uuid not null references schools(id) on delete cascade,
  note        text,
  by_user     uuid references profiles(id) on delete set null,
  at          timestamptz not null default now(),
  primary key (request_id, school_id)
);
create table if not exists code_failures (            -- server-side brute-force guard for access codes
  id      bigint generated always as identity primary key,
  bucket  text not null,
  at      timestamptz not null default now()
);
create index if not exists code_failures_idx on code_failures (bucket, at);

create or replace function public_schools()
returns table (id uuid, name text, code text, province text, district text, school_type text, head_teacher text)
language sql stable security definer set search_path = public as
$$ select id, name, code, province, district, school_type, head_teacher
   from schools where active order by province, district, name $$;

create or replace function school_totals()
returns table (school_id uuid, sname text, sdistrict text, sprovince text,
               boys bigint, girls bigint, total bigint, n_classes bigint, n_teachers bigint)
language sql stable security definer set search_path = public as $$
  select s.id, s.name, s.district, s.province,
    (select count(*) from learners l where l.school_id = s.id and l.status = 'ACTIVE' and l.sex = 'M'),
    (select count(*) from learners l where l.school_id = s.id and l.status = 'ACTIVE' and l.sex = 'F'),
    (select count(*) from learners l where l.school_id = s.id and l.status = 'ACTIVE'),
    (select count(*) from classes  c where c.school_id = s.id and c.status = 'ACTIVE'),
    (select count(*) from profiles p where p.school_id = s.id and p.role = 'teacher' and p.active)
  from schools s
  where s.active and (
        app_role() in ('super_admin','ministry_admin')
     or (app_role() = 'district_admin'
         and s.district = (select district from schools where id = app_school())))
  order by s.province, s.district, s.name
$$;

create or replace function admin_provision_user(p_user uuid, p_role text, p_school uuid, p_name text, p_phone text)
returns void language plpgsql security definer set search_path = public as $$
declare r user_role := p_role::user_role;
begin
  if not (is_super() or app_role() = 'school_admin') then raise exception 'Not allowed'; end if;
  if app_role() = 'school_admin' then
    if r not in ('teacher','school_admin') then raise exception 'You can only add teachers and school administrators'; end if;
    p_school := app_school();
  end if;
  insert into profiles (id, email, full_name, phone, role, school_id, active, added_by)
  values (p_user, (select email from auth.users where id = p_user), p_name, p_phone, r, p_school, true, auth.uid())
  on conflict (id) do update
    set role = excluded.role, school_id = excluded.school_id, full_name = excluded.full_name,
        phone = excluded.phone, active = true, added_by = auth.uid();
end $$;

create or replace function manage_user(p_user uuid, p_action text, p_names boolean default null,
                                       p_name text default null, p_phone text default null)
returns void language plpgsql security definer set search_path = public as $$
declare u profiles%rowtype;
begin
  select * into u from profiles where id = p_user;
  if not found then raise exception 'User not found'; end if;
  if not (is_super() or (app_role() = 'school_admin' and u.school_id = app_school())) then
    raise exception 'Not allowed';
  end if;
  if p_user = auth.uid() and p_action in ('deactivate','delete') then raise exception 'You cannot do this to your own account'; end if;
  if p_action = 'delete' then delete from auth.users where id = p_user;
  else
    update profiles set
      active         = case p_action when 'deactivate' then false when 'activate' then true else active end,
      can_edit_names = coalesce(p_names, can_edit_names),
      full_name      = coalesce(p_name, full_name),
      phone          = coalesce(p_phone, phone)
    where id = p_user;
  end if;
end $$;

create or replace function set_staff_title(p_email text, p_title text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_super() then raise exception 'Only the Ministry administrator can set positions'; end if;
  update profiles set staff_title = nullif(trim(p_title), '') where lower(email) = lower(p_email);
  if not found then raise exception 'No user with that email'; end if;
end $$;

create or replace function request_join(p_user uuid, p_school uuid)
returns void language sql security definer set search_path = public as
$$ update profiles set school_id = p_school
   where id = p_user and active = false and school_id is null and role = 'teacher' $$;

-- Parent result slip lookup by the learner's private access code (anonymous page)
create or replace function code_guard() returns text
language plpgsql security definer set search_path = public as $$
declare b text := coalesce(auth.uid()::text,
                  nullif(current_setting('request.headers', true), '')::json->>'x-forwarded-for', 'unknown');
begin
  delete from code_failures where at < now() - interval '1 day';
  if (select count(*) from code_failures where bucket = b and at > now() - interval '15 minutes') >= 8 then
    raise exception 'Too many wrong codes. Try again in 15 minutes.';
  end if;
  return b;
end $$;

create or replace function resolve_code(p_code text, p_any_status boolean default false)
returns learners language plpgsql security definer set search_path = public as $$
declare b text := code_guard(); l learners;
begin
  select * into l from learners
   where access_code = trim(p_code) and (p_any_status or status = 'ACTIVE');
  if not found then insert into code_failures (bucket) values (b); return null; end if;
  return l;
end $$;

create or replace function parent_results(p_code text, p_term int, p_year int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code); s schools%rowtype; c classes%rowtype; ct class_terms%rowtype;
        v_end jsonb;
begin
  if l.id is null then return null; end if;
  select * into s from schools where id = l.school_id;
  select * into c from classes where id = l.class_id;
  select * into ct from class_terms where class_id = c.id and term = p_term and year = p_year;

  -- head teacher's date stamp + signature (ignored if the marks changed after signing)
  v_end := _results_endorsement(c.id, p_term, p_year);
  if v_end is not null and (v_end->>'outdated')::boolean then v_end := null; end if;
  if v_end is null and coalesce((select d.require_before_release from document_setting(s.id, 'results') d), false) then
    raise exception 'These results have not been signed by the head teacher yet';
  end if;

  return jsonb_build_object(
    'endorsement', v_end,         -- {date, signed_by_name, signed_by_title, stamp_image, signature_image} or null
    'school',  jsonb_build_object('name', s.name, 'district', s.district, 'province', s.province, 'head_teacher', s.head_teacher),
    'class',   jsonb_build_object('form', c.form, 'name', c.name,
                 'class_teacher', (select full_name from profiles where id = c.class_teacher_id)),
    'learner', jsonb_build_object('id', l.id, 'surname', l.surname, 'forenames', l.forenames, 'sex', l.sex, 'sn', l.sn),
    'term', p_term, 'year', p_year,
    'next_term_opens', ct.next_term_opens, 'date_issued', ct.date_issued,
    'scale', (select coalesce(jsonb_agg(jsonb_build_object('grade', g.grade, 'min_mark', g.min_mark,
                'level', g.level, 'comment', g.comment) order by g.grade), '[]')
              from grading_scale g where g.school_id = s.id),
    'subjects', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'position', x.position)
                order by x.position), '[]') from class_subjects x where x.class_id = c.id),
    'class_marks', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'sex', m.sex, 'sn', m.sn,
        'marks', (select coalesce(jsonb_agg(case when r.absent then to_jsonb('AB'::text) else to_jsonb(r.mark) end
                         order by x.position), '[]')
                  from class_subjects x
                  left join results r on r.subject_id = x.id and r.learner_id = m.id
                                     and r.term = p_term and r.year = p_year
                  where x.class_id = c.id)) order by m.sn), '[]')
              from learners m where m.class_id = c.id and m.status = 'ACTIVE'));
end $$;

-- ---------------------------------------------------------------------
-- 6. PARENT / GUARDIAN RPCs
-- ---------------------------------------------------------------------
create or replace function parent_status_text(s transfer_status) returns text
language sql immutable as $$
  select case s when 'issued' then 'Approved'
                when 'declined' then 'Declined' when 'refused' then 'Declined'
                when 'cancelled' then 'Cancelled' else 'Pending' end $$;

-- internal: build a request, its subject ticks and the PDF snapshot of the request form
create or replace function _create_transfer(p_l learners, p_guardian text, p_phone text, p_to_school uuid,
    p_to_prov text, p_to_dist text, p_reason text, p_subjects text[], p_by uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_to schools%rowtype; v_id uuid; v_ref text; v_fs schools%rowtype; v_cls classes%rowtype;
        v_prov text := nullif(trim(p_to_prov), ''); v_dist text := nullif(trim(p_to_dist), '');
begin
  if p_l.id is null or p_l.status <> 'ACTIVE' then raise exception 'Only a learner currently enrolled can be transferred'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Please give the reason for the transfer'; end if;
  if coalesce(array_length(p_subjects, 1), 0) = 0 then raise exception 'Choose at least one subject'; end if;
  if exists (select 1 from transfer_requests where learner_id = p_l.id and status in ('requested','sent','approved')) then
    raise exception 'This learner already has a transfer request in progress';
  end if;
  if p_to_school is not null then                                 -- Option A: specific school
    select * into v_to from schools where id = p_to_school and active;
    if not found then raise exception 'Destination school not found'; end if;
    if v_to.id = p_l.school_id then raise exception 'The destination must be a different school'; end if;
    v_prov := v_to.province; v_dist := v_to.district;
  elsif v_prov is null or v_dist is null then                     -- Option B: open transfer
    raise exception 'Choose a school, or choose a province and district for an open transfer';
  end if;

  select * into v_fs  from schools where id = p_l.school_id;
  select * into v_cls from classes where id = p_l.class_id;

  insert into transfer_requests (learner_id, from_school_id, to_school_id, to_province, to_district,
      learner_name, sex, class_label, form, guardian_name, guardian_phone, requested_by, reason)
  values (p_l.id, p_l.school_id, p_to_school, v_prov, v_dist,
      trim(p_l.surname || ' ' || p_l.forenames), p_l.sex, class_label_of(p_l.class_id), v_cls.form,
      coalesce(nullif(trim(p_guardian), ''), p_l.guardian_name),
      coalesce(nullif(trim(p_phone), ''),   p_l.guardian_phone), p_by, trim(p_reason))
  returning id, ref into v_id, v_ref;

  insert into transfer_request_subjects (request_id, subject_name, parent_selected, final_selected)
  select v_id, q.n, q.n = any (p_subjects), q.n = any (p_subjects)
  from (select name as n from class_subjects where class_id = p_l.class_id
        union select trim(x) from unnest(p_subjects) x where trim(x) <> '') q;

  insert into learner_subjects (learner_id, subject_name, taken, chosen_by, updated_by)
  select p_l.id, subject_name, parent_selected, 'parent', p_by
  from transfer_request_subjects where request_id = v_id
  on conflict (learner_id, subject_name) do update
    set taken = excluded.taken, chosen_by = 'parent', updated_by = excluded.updated_by, updated_at = now();

  insert into transfer_documents (request_id, kind, snapshot)
  values (v_id, 'request', jsonb_build_object(
    'ref', v_ref, 'requested_at', now(), 'learner', trim(p_l.surname || ' ' || p_l.forenames),
    'class', class_label_of(p_l.class_id), 'sex', p_l.sex, 'from_school', v_fs.name,
    'guardian_name', coalesce(nullif(trim(p_guardian), ''), p_l.guardian_name),
    'guardian_phone', coalesce(nullif(trim(p_phone), ''), p_l.guardian_phone),
    'to_school', v_to.name, 'to_district', v_dist, 'to_province', v_prov,
    'subjects', (select to_jsonb(coalesce(array_agg(subject_name order by subject_name), '{}'))
                 from transfer_request_subjects where request_id = v_id and parent_selected),
    'reason', trim(p_reason)));
  return v_id;
end $$;

-- 6.1 Parent account: link a child using the learner's private access code
create or replace function parent_link_child(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare l learners;
begin
  if app_role() is distinct from 'parent' then raise exception 'Parent login required'; end if;
  l := resolve_code(p_code, true);
  if l.id is null then raise exception 'Access code not recognised'; end if;
  insert into guardian_links (user_id, learner_id) values (auth.uid(), l.id) on conflict do nothing;
  return jsonb_build_object('learner_id', l.id, 'name', trim(l.surname || ' ' || l.forenames));
end $$;

-- 6.2 Parent sees ONLY their own children
create or replace function parent_children()
returns table (learner_id uuid, learner_name text, sex text, class_label text, school_id uuid, school text,
               status text, subjects text[], live_transfer transfer_status)
language sql stable security definer set search_path = public as $$
  select l.id, trim(l.surname || ' ' || l.forenames), l.sex,
         coalesce(class_label_of(l.class_id), class_label_of(l.former_class_id)),
         l.school_id, school_name(l.school_id), l.status,
         (select coalesce(array_agg(ls.subject_name order by ls.subject_name), '{}')
            from learner_subjects ls where ls.learner_id = l.id and ls.taken),
         (select t.status from transfer_requests t where t.learner_id = l.id
            and t.status in ('requested','sent','approved','issued') order by t.requested_at desc limit 1)
  from guardian_links g join learners l on l.id = g.learner_id
  where g.user_id = auth.uid() and app_role() = 'parent'
  order by 2
$$;

-- 6.3 Subject checklist (all class subjects, ticked as the parent last chose)
create or replace function parent_subject_checklist(p_learner uuid)
returns table (subject_name text, taken boolean)
language sql stable security definer set search_path = public as $$
  select n, coalesce((select ls.taken from learner_subjects ls where ls.learner_id = p_learner and ls.subject_name = n), true)
  from (select name as n from class_subjects
         where class_id = (select class_id from learners where id = p_learner)
        union select subject_name from learner_subjects where learner_id = p_learner) q
  where is_my_child(p_learner)
  order by 1
$$;

create or replace function parent_set_subjects(p_learner uuid, p_subjects text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_my_child(p_learner) then raise exception 'This learner is not linked to your account'; end if;
  insert into learner_subjects (learner_id, subject_name, taken, chosen_by, updated_by)
  select p_learner, n, n = any (p_subjects), 'parent', auth.uid()
  from (select name as n from class_subjects where class_id = (select class_id from learners where id = p_learner)
        union select trim(x) from unnest(p_subjects) x where trim(x) <> '') q
  on conflict (learner_id, subject_name) do update
    set taken = excluded.taken, chosen_by = 'parent', updated_by = auth.uid(), updated_at = now();
end $$;

-- 6.4 Parent submits a transfer request (Option A: p_to_school; Option B: province + district)
create or replace function parent_transfer_create(p_learner uuid, p_guardian text, p_phone text,
    p_to_school uuid default null, p_to_province text default null, p_to_district text default null,
    p_reason text default null, p_subjects text[] default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare l learners;
begin
  if app_role() is distinct from 'parent' then raise exception 'Parent login required'; end if;
  if not is_my_child(p_learner) then raise exception 'This learner is not linked to your account'; end if;
  select * into l from learners where id = p_learner;
  return _create_transfer(l, p_guardian, p_phone, p_to_school, p_to_province, p_to_district, p_reason, p_subjects, auth.uid());
end $$;

-- 6.5 Same thing for the anonymous parent page that uses the access code (index-5.html)
create or replace function parent_transfer_request(p_code text, p_guardian text, p_phone text,
    p_to_school uuid default null, p_to_province text default null, p_to_district text default null,
    p_reason text default null, p_subjects text[] default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code);
begin
  if l.id is null then return false; end if;
  perform _create_transfer(l, p_guardian, p_phone, p_to_school, p_to_province, p_to_district, p_reason, p_subjects, null);
  return true;
end $$;

create or replace function parent_child_subjects(p_code text)
returns text[] language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code);
begin
  if l.id is null then return null; end if;
  return (select coalesce(array_agg(name order by position), '{}') from class_subjects where class_id = l.class_id);
end $$;

-- 6.6 Track status: Pending / Approved / Declined
create or replace function parent_my_transfers()
returns table (id uuid, ref text, learner_name text, from_school text, to_school text, to_province text, to_district text,
               status transfer_status, parent_status text, decision_note text, issue_date date, requested_at timestamptz,
               letter_ready boolean)
language sql stable security definer set search_path = public as $$
  select t.id, t.ref, t.learner_name, school_name(t.from_school_id), school_name(t.to_school_id),
         t.to_province, t.to_district, t.status, parent_status_text(t.status), t.decision_note,
         t.issue_date, t.requested_at, t.status = 'issued'
  from transfer_requests t
  where app_role() = 'parent' and (t.requested_by = auth.uid() or is_my_child(t.learner_id))
  order by t.requested_at desc
$$;

create or replace function parent_transfer_status(p_code text)
returns table (id uuid, ref text, status transfer_status, parent_status text, to_school text, to_district text,
               to_province text, decision_note text, issue_date date, requested_at timestamptz)
language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code, true);
begin
  if l.id is null then return; end if;
  return query
    select t.id, t.ref, t.status, parent_status_text(t.status), school_name(t.to_school_id), t.to_district, t.to_province,
           t.decision_note, t.issue_date, t.requested_at
    from transfer_requests t where t.learner_id = l.id order by t.requested_at desc;
end $$;

create or replace function parent_transfer_details(p_code text)
returns table (ref text, requested_at timestamptz, learner text, class text, from_school text, guardian_name text,
               guardian_phone text, to_school text, to_district text, to_province text, subjects text[],
               reason text, status transfer_status, decision_note text, issue_date date)
language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code, true);
begin
  if l.id is null then return; end if;
  return query
    select t.ref, t.requested_at, t.learner_name, t.class_label, school_name(t.from_school_id), t.guardian_name,
           t.guardian_phone, school_name(t.to_school_id), t.to_district, t.to_province,
           (select coalesce(array_agg(s.subject_name order by s.subject_name), '{}')
              from transfer_request_subjects s where s.request_id = t.id and s.final_selected),
           t.reason, t.status, t.decision_note, t.issue_date
    from transfer_requests t where t.learner_id = l.id order by t.requested_at desc;
end $$;

-- latest ISSUED letter by access code (the letter is released only after final approval)
create or replace function parent_transfer_certificate(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare l learners := resolve_code(p_code, true); d transfer_documents;
begin
  if l.id is null then return null; end if;
  select td.* into d from transfer_documents td join transfer_requests t on t.id = td.request_id
   where t.learner_id = l.id and t.status = 'issued' and td.kind = 'letter'
   order by t.issued_at desc limit 1;
  if d.id is null then return null; end if;
  return d.snapshot || jsonb_build_object('comment', d.snapshot->>'conduct_comment', 'date', d.snapshot->>'issue_date');
end $$;

-- 6.7 Parent login: get the data for the two PDFs. The letter is released ONLY once issued.
create or replace function parent_transfer_document(p_id uuid, p_kind text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t transfer_requests; d transfer_documents;
begin
  select * into t from transfer_requests where id = p_id;
  if not found or app_role() is distinct from 'parent'
     or not (t.requested_by = auth.uid() or is_my_child(t.learner_id)) then
    raise exception 'Document not found';
  end if;
  if p_kind = 'letter' and t.status <> 'issued' then
    raise exception 'The transfer letter can be downloaded only after the head teacher approves and issues it';
  end if;
  select * into d from transfer_documents where request_id = p_id and kind = p_kind;
  if d.id is null then raise exception 'Document not found'; end if;
  insert into document_downloads (document_id, user_id) values (d.id, auth.uid());
  return d.snapshot || jsonb_build_object('status', t.status, 'parent_status', parent_status_text(t.status),
                                          'decision_note', t.decision_note,
                                          'comment', d.snapshot->>'conduct_comment', 'date', d.snapshot->>'issue_date');
end $$;

create or replace function parent_transfer_cancel(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  update transfer_requests set status = 'cancelled', decision_note = 'Withdrawn by the parent'
   where id = p_id and status = 'requested' and app_role() = 'parent'
     and (requested_by = auth.uid() or is_my_child(learner_id));
  if not found then raise exception 'Only a request that has not been reviewed yet can be withdrawn'; end if;
end $$;

-- ---------------------------------------------------------------------
-- 7. TRANSFER WORKFLOW RPCs (sending school, receiving school)
-- ---------------------------------------------------------------------

-- One list for every role; each caller sees only what belongs to them.
create or replace function transfer_list()
returns table (id uuid, ref text, learner_id uuid, learner_name text, sex text, class_label text,
  from_school_id uuid, to_school_id uuid, from_school text, to_school text, to_province text, to_district text,
  subjects text[], conduct_comment text, reason text, status transfer_status, parent_status text,
  decision_note text, issue_date date, requested_at timestamptz, guardian_name text, guardian_phone text)
language sql stable security definer set search_path = public as $$
  select t.id, t.ref, t.learner_id, t.learner_name, t.sex, t.class_label,
         t.from_school_id, t.to_school_id, fs.name, ts.name, t.to_province, t.to_district,
         (select coalesce(array_agg(s.subject_name order by s.subject_name), '{}')
            from transfer_request_subjects s where s.request_id = t.id and s.final_selected),
         t.conduct_comment, t.reason, t.status, parent_status_text(t.status),
         t.decision_note, t.issue_date, t.requested_at, t.guardian_name, t.guardian_phone
  from transfer_requests t
  join schools fs on fs.id = t.from_school_id
  left join schools ts on ts.id = t.to_school_id
  where case app_role()
    when 'super_admin'    then true
    when 'ministry_admin' then true
    when 'parent'         then (t.requested_by = auth.uid() or is_my_child(t.learner_id))
    when 'district_admin' then fs.district = (select district from schools where id = app_school())
                            or ts.district = (select district from schools where id = app_school())
    else (
         t.from_school_id = app_school()                                           -- sending school sees everything
      or (t.to_school_id = app_school() and t.status in ('sent','approved','issued','declined'))
      or (t.to_school_id is null and t.status = 'sent' and t.from_school_id <> app_school()   -- open transfers
          and t.to_province = (select province from schools where id = app_school())
          and t.to_district = (select district from schools where id = app_school())
          and not exists (select 1 from transfer_passes p where p.request_id = t.id and p.school_id = app_school()))
    ) end
  order by t.requested_at desc
$$;

-- Head / deputy of the SENDING school: correct the subjects, add the conduct comment
create or replace function transfer_set_details(p_id uuid, p_subjects text[], p_comment text)
returns void language plpgsql security definer set search_path = public as $$
declare t transfer_requests;
begin
  select * into t from transfer_requests where id = p_id for update;
  if not found then raise exception 'Transfer not found'; end if;
  if not can_issue() or t.from_school_id is distinct from app_school() then
    raise exception 'Only the head teacher or deputy head teacher of the sending school can do this';
  end if;
  if t.status not in ('requested','sent','approved') then raise exception 'This transfer can no longer be edited'; end if;
  if coalesce(array_length(p_subjects, 1), 0) = 0 then raise exception 'Choose at least one subject'; end if;

  update transfer_request_subjects set final_selected = false where request_id = p_id;
  insert into transfer_request_subjects (request_id, subject_name, parent_selected, final_selected)
  select p_id, trim(n), false, true from unnest(p_subjects) n where trim(n) <> ''
  on conflict (request_id, subject_name) do update set final_selected = true;

  insert into learner_subjects (learner_id, subject_name, taken, chosen_by, updated_by)
  select t.learner_id, subject_name, final_selected, 'school', auth.uid()
  from transfer_request_subjects where request_id = p_id
  on conflict (learner_id, subject_name) do update
    set taken = excluded.taken, chosen_by = 'school', updated_by = auth.uid(), updated_at = now();

  update transfer_requests set conduct_comment = nullif(trim(p_comment), ''), conduct_by = auth.uid() where id = p_id;
end $$;

-- Sending school reviews and forwards to the receiving school
create or replace function transfer_forward(p_id uuid, p_subjects text[], p_class_label text default null,
                                            p_form text default null, p_comment text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(trim(p_comment), '') = '' then raise exception 'Add your comment on the learner''s behaviour and conduct first'; end if;
  perform transfer_set_details(p_id, p_subjects, p_comment);
  update transfer_requests
     set status = 'sent', reviewed_by = auth.uid(), reviewed_at = now(),
         class_label = coalesce(nullif(p_class_label, ''), class_label)
   where id = p_id and status = 'requested';
  if not found then raise exception 'Only a request waiting for review can be forwarded'; end if;
end $$;

-- Sending school declines
create or replace function transfer_refuse(p_id uuid, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_issue() then raise exception 'Only the head teacher or deputy head teacher can decline a transfer'; end if;
  update transfer_requests
     set status = 'refused', decision_note = nullif(trim(p_note), ''), reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_id and from_school_id = app_school() and status in ('requested','sent','approved');
  if not found then raise exception 'Transfer not found or already closed'; end if;
end $$;

-- RECEIVING school: accept or decline
create or replace function transfer_decide(p_id uuid, p_approve boolean, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t transfer_requests; me schools%rowtype;
begin
  if not can_issue() then raise exception 'Only the head teacher or deputy head teacher can decide'; end if;
  select * into t from transfer_requests where id = p_id for update;
  select * into me from schools where id = app_school();
  if not found or t.id is null then raise exception 'Transfer not found'; end if;
  if t.status <> 'sent' then raise exception 'This request is not waiting for the receiving school'; end if;
  if t.from_school_id = me.id then raise exception 'The sending school cannot decide for the receiving school'; end if;
  if t.to_school_id is not null and t.to_school_id <> me.id then raise exception 'This request is addressed to another school'; end if;
  if t.to_school_id is null and (me.province is distinct from t.to_province or me.district is distinct from t.to_district) then
    raise exception 'This open request is for another district';
  end if;

  if p_approve then                                     -- first school to accept takes the learner
    update transfer_requests set to_school_id = me.id, status = 'approved', decision_note = nullif(trim(p_note), ''),
           receiving_decided_by = auth.uid(), receiving_decided_at = now() where id = p_id;
  elsif t.to_school_id is not null then                 -- specific school said no: closed
    update transfer_requests set status = 'declined', decision_note = nullif(trim(p_note), ''),
           receiving_decided_by = auth.uid(), receiving_decided_at = now() where id = p_id;
  else                                                  -- open transfer: only this school steps out
    insert into transfer_passes (request_id, school_id, note, by_user) values (p_id, me.id, p_note, auth.uid())
    on conflict do nothing;
    if not exists (select 1 from schools s
                    where s.active and s.province = t.to_province and s.district = t.to_district
                      and s.id <> t.from_school_id
                      and not exists (select 1 from transfer_passes p where p.request_id = p_id and p.school_id = s.id)) then
      update transfer_requests set status = 'declined',
             decision_note = 'No school in the chosen district was able to accept the learner.' where id = p_id;
    end if;
  end if;
end $$;

-- Head / deputy uploads the date-stamp image or the signature (kind = 'stamp' | 'signature')
create or replace function school_asset_set(p_kind text, p_image text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not can_issue() then raise exception 'Only the head teacher or deputy head teacher can upload these'; end if;
  if p_kind not in ('stamp','signature') then raise exception 'Unknown kind'; end if;
  if p_image is null or p_image not like 'data:image/%' then raise exception 'Upload a PNG or JPG image'; end if;
  if length(p_image) > 2500000 then raise exception 'Image too large (max about 1.8 MB)'; end if;
  update school_assets set active = false where school_id = app_school() and kind = p_kind and active;
  insert into school_assets (school_id, kind, image_data, uploaded_by) values (app_school(), p_kind, p_image, auth.uid())
  returning id into v;
  return v;
end $$;

-- FINAL APPROVAL AND ISSUE. The date stamp is inserted automatically (Lusaka date).
-- Everything after this (register, class list, notices, letter) is done by trigger 4.8.
create or replace function transfer_issue(p_id uuid, p_date date default null)
returns void language plpgsql security definer set search_path = public as $$
declare t transfer_requests; v_stamp uuid; v_sig uuid;
begin
  select * into t from transfer_requests where id = p_id for update;
  if not found then raise exception 'Transfer not found'; end if;
  if not can_issue() or t.from_school_id is distinct from app_school() then
    raise exception 'Only the head teacher or deputy head teacher of the sending school can issue a transfer';
  end if;
  if t.status <> 'approved' then raise exception 'The receiving school must accept the learner before the transfer is issued'; end if;
  if coalesce(trim(t.conduct_comment), '') = '' then raise exception 'Add the conduct comment before issuing'; end if;
  select id into v_stamp from school_assets where school_id = t.from_school_id and kind = 'stamp'     and active;
  select id into v_sig   from school_assets where school_id = t.from_school_id and kind = 'signature' and active;
  if v_stamp is null or v_sig is null then raise exception 'Upload the school date stamp and your signature first'; end if;

  update transfer_requests
     set status = 'issued', issue_date = (now() at time zone 'Africa/Lusaka')::date,   -- p_date is ignored on purpose
         issued_at = now(), issued_by = auth.uid(), stamp_asset_id = v_stamp, signature_asset_id = v_sig
   where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- 7b. HEAD TEACHER DATE STAMP + SIGNATURE (school results and all documents)
--     * The head teacher uploads the school stamp and signature once
--       (school_asset_set, above). Then, per document type, chooses what is
--       added (document_setting_set) and signs documents (document_endorse,
--       results_endorse_term). Only the Head teacher can do this, not the deputy.
--     * The date is the server's Lusaka date, so it cannot be back-dated.
--     * Results: ONE signature covers every class and learner of the school for that
--       term, so the same stamp, signature and date appear on all report cards.
--     * Results: the sign-off records a fingerprint of the marks. If a mark is
--       changed afterwards the sign-off is shown as "outdated" and is NOT printed
--       for parents until the head signs again.
--     * Transfer letters are stamped and signed automatically when issued (4.8).
-- ---------------------------------------------------------------------

-- what exactly a sign-off covers (one live sign-off per scope)
create or replace function _endorsement_scope(p_type text, p_class uuid, p_term int, p_year int,
                                              p_learner uuid, p_request uuid, p_ref text)
returns text language plpgsql immutable as $$
begin
  if p_type = 'results' then
    if p_class is null or p_term is null or p_year is null then raise exception 'Choose the class, term and year of the results'; end if;
    return 'class:' || p_class::text || ':' || p_term || ':' || p_year;
  elsif p_type = 'transfer_letter' then
    if p_request is null then raise exception 'Transfer request required'; end if;
    return 'request:' || p_request::text;
  elsif p_type = 'other' and coalesce(trim(p_ref), '') = '' then
    raise exception 'Give a title or reference for this document';
  elsif p_type in ('testimonial','certificate') and p_learner is null then
    raise exception 'Choose the learner this document is for';
  end if;
  return 'doc:' || p_type || ':' || coalesce(p_learner::text, '') || ':' || coalesce(trim(p_ref), '');
end $$;

-- settings of one school and document type (defaults: stamp + signature on, results not held back)
create or replace function document_setting(p_school uuid, p_type text)
returns table (add_date_stamp boolean, add_signature boolean, require_before_release boolean)
language sql stable security definer set search_path = public as $$
  select s.add_date_stamp, s.add_signature, s.require_before_release
    from school_document_settings s where s.school_id = p_school and s.doc_type = p_type
  union all
  select true, true, false
   where not exists (select 1 from school_document_settings s where s.school_id = p_school and s.doc_type = p_type)
$$;

-- the settings screen: one row per document type for my school
create or replace function document_settings_list()
returns table (doc_type text, add_date_stamp boolean, add_signature boolean, require_before_release boolean, placement text)
language sql stable security definer set search_path = public as $$
  select t.doc_type, d.add_date_stamp, d.add_signature, d.require_before_release,
         coalesce((select s.placement from school_document_settings s
                    where s.school_id = app_school() and s.doc_type = t.doc_type), 'bottom_right')
  from unnest(array['results','testimonial','certificate','report','other']) as t(doc_type)
  cross join lateral document_setting(app_school(), t.doc_type) d
  where app_school() is not null and app_role() in ('school_admin','teacher')
$$;

-- HEAD TEACHER: choose what is added to each document type
create or replace function document_setting_set(p_type text, p_stamp boolean, p_signature boolean,
                                                p_require boolean default false, p_placement text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_head() then raise exception 'Only the head teacher can change the date stamp and signature settings'; end if;
  if p_type not in ('results','testimonial','certificate','report','other') then raise exception 'Unknown document type'; end if;
  if p_type <> 'results' and p_require then raise exception 'Only results can be held back until signed'; end if;
  if p_placement is not null and p_placement not in ('bottom_left','bottom_center','bottom_right') then
    raise exception 'The stamp and signature always go at the bottom: choose bottom_left, bottom_center or bottom_right';
  end if;
  insert into school_document_settings (school_id, doc_type, add_date_stamp, add_signature, require_before_release, placement, updated_by, updated_at)
  values (app_school(), p_type, coalesce(p_stamp, true), coalesce(p_signature, true), coalesce(p_require, false),
          coalesce(p_placement, 'bottom_right'), auth.uid(), now())
  on conflict (school_id, doc_type) do update
    set add_date_stamp = excluded.add_date_stamp, add_signature = excluded.add_signature,
        require_before_release = excluded.require_before_release,
        placement = coalesce(p_placement, school_document_settings.placement), updated_by = auth.uid(), updated_at = now();
  insert into audit_log (user_id, school_id, action, detail)
  values (auth.uid(), app_school(), 'document.settings',
          p_type || ': stamp=' || coalesce(p_stamp, true) || ', signature=' || coalesce(p_signature, true) ||
          ', hold results=' || coalesce(p_require, false));
end $$;

-- fingerprint of the marks of one class / term / year
create or replace function _results_hash(p_class uuid, p_term int, p_year int)
returns text language sql stable security definer set search_path = public as $$
  select md5(coalesce(string_agg(r.learner_id::text || ':' || r.subject_id::text || ':' ||
                                 coalesce(r.mark::text, '-') || ':' || r.absent::text,
                                 '|' order by r.learner_id, r.subject_id), ''))
  from results r join class_subjects x on x.id = r.subject_id
  where x.class_id = p_class and r.term = p_term and r.year = p_year
    -- callable by signed-in staff (the view above needs it) but only for their own school's classes;
    -- auth.uid() is null only inside the anonymous parent_results() call chain
    and (auth.uid() is null or is_super() or x.school_id = app_school())
$$;

-- The stamp + signature images of one sign-off, ready to print.
-- LAYOUT RULE for the app: print them in a footer block at the BOTTOM of EVERY report card
-- (every learner's page), aligned by "align" (left | center | right), e.g.
--   <div class="sign-off" style="margin-top:auto; display:flex; justify-content:flex-end">   (align = right)
--     <img src=stamp_image> <img src=signature_image> <div>signed_by_name, signed_by_title, date</div></div>
-- with the page set to display:flex; flex-direction:column; min-height:100% so the block sits at the foot of the page.
create or replace function _endorsement_payload(e document_endorsements)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', e.id, 'doc_type', e.doc_type, 'date', e.stamp_date,
    'position', 'bottom',
    'align', coalesce((select replace(s.placement, 'bottom_', '') from school_document_settings s
                        where s.school_id = e.school_id and s.doc_type = e.doc_type), 'right'),
    'signed_by_name', e.signed_by_name, 'signed_by_title', e.signed_by_title, 'signed_at', e.signed_at,
    'stamp_image',     (select a.image_data from school_assets a where a.id = e.stamp_asset_id),
    'signature_image', (select a.image_data from school_assets a where a.id = e.signature_asset_id))
$$;

-- live sign-off of one class's results, with outdated = true if marks changed after signing
create or replace function _results_endorsement(p_class uuid, p_term int, p_year int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare e document_endorsements;
begin
  if p_class is null then return null; end if;
  select * into e from document_endorsements
   where doc_type = 'results' and revoked_at is null
     and scope_key = _endorsement_scope('results', p_class, p_term, p_year, null, null, null);
  if not found then return null; end if;
  return _endorsement_payload(e) || jsonb_build_object('outdated', e.content_hash is distinct from _results_hash(p_class, p_term, p_year));
end $$;

-- INTERNAL: sign ONE document (one class's results, or one testimonial / certificate / report / other).
-- Signing again replaces the earlier sign-off (new date, current marks). Use document_endorse() below.
create or replace function _endorse_doc(
    p_type text, p_class uuid default null, p_term int default null, p_year int default null,
    p_learner uuid default null, p_title text default null, p_ref text default null,
    p_allow_empty boolean default false)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_school uuid := app_school(); v_scope text; v_set record; v_stamp uuid; v_sig uuid; v_id uuid; v_title text;
        v_hash text; v_date date := (now() at time zone 'Africa/Lusaka')::date; me profiles%rowtype;
begin
  if not is_head() then raise exception 'Only the head teacher can add the date stamp and signature'; end if;
  if p_type not in ('results','testimonial','certificate','report','other') then
    raise exception 'Unknown document type (transfer letters are signed automatically when issued)';
  end if;
  v_scope := _endorsement_scope(p_type, p_class, p_term, p_year, p_learner, null, p_ref);

  if p_class is not null and not exists (select 1 from classes where id = p_class and school_id = v_school) then
    raise exception 'Class not found in your school';
  end if;
  if p_learner is not null and not exists (select 1 from learners where id = p_learner and school_id = v_school) then
    raise exception 'Learner not found in your school';
  end if;
  if p_type = 'results' then
    if p_term not between 1 and 3 then raise exception 'Term must be 1, 2 or 3'; end if;
    if not p_allow_empty and not exists (select 1 from results r join class_subjects x on x.id = r.subject_id
                    where x.class_id = p_class and r.term = p_term and r.year = p_year) then
      raise exception 'There are no marks for this class, term and year yet';
    end if;
    v_hash := _results_hash(p_class, p_term, p_year);
  end if;

  select * into v_set from document_setting(v_school, p_type);
  if not v_set.add_date_stamp and not v_set.add_signature then
    raise exception 'The date stamp and signature are turned off for this document type (see settings)';
  end if;
  if v_set.add_date_stamp then
    select id into v_stamp from school_assets where school_id = v_school and kind = 'stamp' and active;
    if v_stamp is null then raise exception 'Upload the school date stamp first'; end if;
  end if;
  if v_set.add_signature then
    select id into v_sig from school_assets where school_id = v_school and kind = 'signature' and active;
    if v_sig is null then raise exception 'Upload your signature first'; end if;
  end if;

  select * into me from profiles where id = auth.uid();
  v_title := coalesce(nullif(trim(p_title), ''), case p_type
      when 'results' then 'Results: ' || class_label_of(p_class) || ', Term ' || p_term || ' ' || p_year
      else initcap(p_type) || coalesce(' - ' || nullif(trim(p_ref), ''), '') end);

  -- replace an earlier live sign-off of the same document
  update document_endorsements
     set revoked_at = now(), revoked_by = auth.uid(), revoke_reason = 'Signed again'
   where school_id = v_school and doc_type = p_type and scope_key = v_scope and revoked_at is null;

  insert into document_endorsements (school_id, doc_type, doc_title, scope_key, class_id, term, year, learner_id, doc_ref,
                                     content_hash, stamp_asset_id, signature_asset_id, stamp_date,
                                     signed_by, signed_by_name, signed_by_title)
  values (v_school, p_type, v_title, v_scope, p_class, p_term, p_year, p_learner, nullif(trim(p_ref), ''),
          v_hash, v_stamp, v_sig, v_date, auth.uid(), coalesce(me.full_name, me.email), me.staff_title)
  returning id into v_id;

  -- the "date issued" printed on the results follows the stamp date
  if p_type = 'results' then
    insert into class_terms (school_id, class_id, term, year, date_issued)
    values (v_school, p_class, p_term, p_year, v_date)
    on conflict (class_id, term, year) do update set date_issued = excluded.date_issued;
  end if;

  insert into audit_log (user_id, school_id, action, detail)
  values (auth.uid(), v_school, 'document.signed', v_title);
  return v_id;
end $$;

-- HEAD TEACHER: add the date stamp + signature to a document.
--   results      : p_term, p_year. ONE signature covers the report card of EVERY class and
--                  learner in the school for that term (p_class is optional and only chooses
--                  which class's sign-off id is returned). The same stamp, signature and
--                  date therefore appear on all results.
--   testimonial / certificate : p_learner (+ p_ref e.g. 'Term 3 2026')
--   report / other            : p_ref = title or reference
create or replace function document_endorse(
    p_type text, p_class uuid default null, p_term int default null, p_year int default null,
    p_learner uuid default null, p_title text default null, p_ref text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare c record; v_id uuid; v_ret uuid;
begin
  if not is_head() then raise exception 'Only the head teacher can add the date stamp and signature'; end if;
  if p_type <> 'results' then
    return _endorse_doc(p_type, p_class, p_term, p_year, p_learner, p_title, p_ref);
  end if;
  if p_term is null or p_year is null then raise exception 'Choose the term and year of the results'; end if;
  if p_class is not null and not exists (select 1 from classes where id = p_class and school_id = app_school()) then
    raise exception 'Class not found in your school';
  end if;
  if not exists (select 1 from results where school_id = app_school() and term = p_term and year = p_year) then
    raise exception 'There are no marks for this term yet';
  end if;
  -- every active class of the school, with or without marks yet (marks entered later make that class "outdated")
  for c in select id from classes where school_id = app_school() and status = 'ACTIVE' order by form, name loop
    v_id := _endorse_doc('results', c.id, p_term, p_year, null, null, null, true);
    if v_ret is null or c.id = p_class then v_ret := v_id; end if;
  end loop;
  if v_ret is null then raise exception 'Your school has no active classes'; end if;
  return v_ret;
end $$;

-- HEAD TEACHER: same as document_endorse('results', ...): sign the results of EVERY class for one term.
-- Returns the number of classes signed.
create or replace function results_endorse_term(p_term int, p_year int)
returns int language plpgsql security definer set search_path = public as $$
begin
  perform document_endorse('results', null, p_term, p_year);
  return (select count(*)::int from document_endorsements
           where school_id = app_school() and doc_type = 'results' and term = p_term and year = p_year and revoked_at is null);
end $$;

-- HEAD TEACHER: withdraw a sign-off (the stamp + signature disappear from the document)
create or replace function document_revoke(p_id uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
declare e document_endorsements;
begin
  if not is_head() then raise exception 'Only the head teacher can withdraw a signature'; end if;
  select * into e from document_endorsements where id = p_id and school_id = app_school() and revoked_at is null;
  if not found then raise exception 'Signed document not found'; end if;
  if e.doc_type = 'transfer_letter' then raise exception 'An issued transfer letter cannot be withdrawn here'; end if;
  -- results are signed for the whole school at once, so they are withdrawn for the whole term at once
  update document_endorsements set revoked_at = now(), revoked_by = auth.uid(), revoke_reason = nullif(trim(p_reason), '')
   where revoked_at is null
     and (id = p_id or (e.doc_type = 'results' and school_id = e.school_id and doc_type = 'results'
                        and term = e.term and year = e.year));
  insert into audit_log (user_id, school_id, action, detail)
  values (auth.uid(), e.school_id, 'document.signature_withdrawn', e.doc_title || coalesce(': ' || nullif(trim(p_reason), ''), ''));
end $$;

-- State of the head teacher's "Add date stamp and signature" button for one term.
-- The app shows the button ONLY when can_sign is true (= the logged-in user is the Head teacher).
create or replace function signoff_status(p_term int, p_year int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_school uuid := app_school();
begin
  if v_school is null or app_role() is distinct from 'school_admin' then raise exception 'Not allowed'; end if;
  return jsonb_build_object(
    'can_sign',         is_head(),
    'has_stamp',        exists (select 1 from school_assets where school_id = v_school and kind = 'stamp' and active),
    'has_signature',    exists (select 1 from school_assets where school_id = v_school and kind = 'signature' and active),
    'has_marks',        exists (select 1 from results where school_id = v_school and term = p_term and year = p_year),
    'classes_total',    (select count(*) from classes where school_id = v_school and status = 'ACTIVE'),
    'classes_signed',   (select count(*) from v_document_endorsements where doc_type = 'results' and term = p_term and year = p_year and status = 'valid'),
    'classes_outdated', (select count(*) from v_document_endorsements where doc_type = 'results' and term = p_term and year = p_year and status = 'outdated'),
    'stamp_date',       (select max(stamp_date) from document_endorsements
                          where school_id = v_school and doc_type = 'results' and term = p_term and year = p_year and revoked_at is null),
    'sample_id',        (select id from document_endorsements
                          where school_id = v_school and doc_type = 'results' and term = p_term and year = p_year and revoked_at is null limit 1));
end $$;

-- SCHOOL ADMINISTRATORS (printing): the stamp + signature to put on a document, or null if not signed.
-- Teachers get nothing: only the head teacher / school administrators print results and documents.
-- Results come back with "outdated": true if marks changed after signing (do not print as signed).
create or replace function document_endorsement_get(
    p_type text, p_class uuid default null, p_term int default null, p_year int default null,
    p_learner uuid default null, p_ref text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare e document_endorsements; v_school uuid := app_school();
begin
  if v_school is null or app_role() is distinct from 'school_admin' then raise exception 'Not allowed'; end if;
  select * into e from document_endorsements
   where school_id = v_school and doc_type = p_type and revoked_at is null
     and scope_key = _endorsement_scope(p_type, p_class, p_term, p_year, p_learner, null, p_ref);
  if not found then return null; end if;
  return _endorsement_payload(e)
         || jsonb_build_object('outdated', p_type = 'results' and e.content_hash is distinct from _results_hash(p_class, p_term, p_year));
end $$;

-- Overview of everything the head has signed (no images)
-- (not security_invoker: it uses internal helpers; the WHERE clause below limits rows to the caller's school)
create or replace view v_document_endorsements as
select e.id, e.school_id, e.doc_type, e.doc_title, e.class_id,
       case when e.class_id is not null then 'Form ' || c.form || ' ' || c.name end as class_label,
       e.term, e.year, e.learner_id,
       case when l.id is not null then trim(l.surname || ' ' || l.forenames) end as learner_name,
       e.stamp_asset_id is not null as has_stamp, e.signature_asset_id is not null as has_signature,
       e.stamp_date, e.signed_by_name, e.signed_by_title, e.signed_at,
       case when e.revoked_at is not null then 'withdrawn'
            when e.doc_type = 'results' and e.content_hash is distinct from _results_hash(e.class_id, e.term, e.year) then 'outdated'
            else 'valid' end as status
from document_endorsements e
left join classes  c on c.id = e.class_id
left join learners l on l.id = e.learner_id
where is_super() or (e.school_id = app_school() and app_role() in ('school_admin','teacher'));
grant select on v_document_endorsements to authenticated;

create or replace function notifications_mark_read(p_id uuid default null)
returns void language sql security definer set search_path = public as
$$ update notifications set read_at = now() where user_id = auth.uid() and read_at is null and (p_id is null or id = p_id) $$;

-- ---------------------------------------------------------------------
-- 8. VIEWS, DASHBOARDS, SEARCH AND FILTER
--    (print / PDF is done in the browser from these results)
-- ---------------------------------------------------------------------

-- Live school register: only currently enrolled learners
create or replace view v_school_register with (security_invoker = true) as
select l.school_id, l.id as learner_id,
       trim(l.surname || ' ' || l.forenames) as learner_name,
       c.form as grade, c.name as class_name, 'Form ' || c.form || ' ' || c.name as class_label,
       l.sex as gender,
       coalesce((select string_agg(ls.subject_name, ', ' order by ls.subject_name)
                   from learner_subjects ls where ls.learner_id = l.id and ls.taken), '') as subjects,
       l.status
from learners l left join classes c on c.id = l.class_id
where l.status = 'ACTIVE';

-- Class lists (where results are recorded): transferred learners never appear here
create or replace view v_class_list with (security_invoker = true) as
select l.school_id, l.class_id, l.sn, l.id as learner_id, l.surname, l.forenames, l.sex
from learners l where l.status = 'ACTIVE' and l.class_id is not null;

-- Transferred Learners Register
create or replace view v_transferred_register with (security_invoker = true) as
select t.school_id, t.log_no, t.learner_id, t.learner_name, t.class_label, t.sex,
       t.transfer_date, t.to_school as destination_school, t.to_district, t.to_province,
       t.transfer_ref, t.subjects, t.conduct_comment, t.request_id
from transfers t;

-- Search + filter the register (name, grade, class, gender, status)
create or replace function search_register(p_q text default null, p_form int default null, p_class uuid default null,
                                           p_sex text default null, p_status text default 'ACTIVE')
returns table (learner_id uuid, learner_name text, grade int, class_id uuid, class_label text,
               gender text, subjects text, status text)
language sql stable as $$
  select l.id, trim(l.surname || ' ' || l.forenames), c.form, c.id, 'Form ' || c.form || ' ' || c.name, l.sex,
         coalesce((select string_agg(ls.subject_name, ', ' order by ls.subject_name)
                     from learner_subjects ls where ls.learner_id = l.id and ls.taken), ''),
         l.status
  from learners l left join classes c on c.id = coalesce(l.class_id, l.former_class_id)
  where (p_status is null or l.status = p_status)
    and (p_q is null or (l.surname || ' ' || l.forenames || ' ' || coalesce(c.name, '')) ilike '%' || p_q || '%')
    and (p_form is null or c.form = p_form)
    and (p_class is null or c.id = p_class)
    and (p_sex is null or l.sex = p_sex)
  order by c.form, c.name, l.sn, l.surname
$$;

-- Search + filter transfer requests: direction 'out' (leaving us), 'in' (coming to us) or 'all'
create or replace function search_transfers(p_q text default null, p_status transfer_status default null,
    p_direction text default 'all', p_from date default null, p_to date default null)
returns setof jsonb language sql stable as $$
  select to_jsonb(t) from transfer_list() t
  where (p_q is null or t.learner_name ilike '%' || p_q || '%' or t.ref ilike '%' || p_q || '%'
         or coalesce(t.to_school, '') ilike '%' || p_q || '%' or t.from_school ilike '%' || p_q || '%')
    and (p_status is null or t.status = p_status)
    and (case p_direction when 'out' then t.from_school_id = app_school()
                          when 'in'  then t.from_school_id <> app_school() else true end)
    and (p_from is null or t.requested_at::date >= p_from)
    and (p_to   is null or t.requested_at::date <= p_to)
$$;

-- Search the Transferred Learners Register
create or replace function search_transferred(p_q text default null, p_from date default null, p_to date default null)
returns setof v_transferred_register language sql stable as $$
  select * from v_transferred_register r
  where (p_q is null or r.learner_name ilike '%' || p_q || '%' or r.transfer_ref ilike '%' || p_q || '%'
         or coalesce(r.destination_school, '') ilike '%' || p_q || '%')
    and (p_from is null or r.transfer_date >= p_from) and (p_to is null or r.transfer_date <= p_to)
  order by r.transfer_date desc, r.log_no desc
$$;

-- One dashboard function for every role (returns the counts the screen shows)
create or replace function transfer_dashboard()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r user_role := app_role(); s uuid := app_school(); v jsonb;
begin
  if r is null then raise exception 'Please sign in'; end if;
  if r = 'parent' then
    v := jsonb_build_object('role', 'parent',
      'children',  (select count(*) from guardian_links where user_id = auth.uid()),
      'pending',   (select count(*) from transfer_list() t where t.status in ('requested','sent','approved')),
      'approved',  (select count(*) from transfer_list() t where t.status = 'issued'),
      'declined',  (select count(*) from transfer_list() t where t.status in ('declined','refused')),
      'unread',    (select count(*) from notifications where user_id = auth.uid() and read_at is null));
  elsif r in ('school_admin','teacher') then
    v := jsonb_build_object('role', r::text, 'school', school_name(s),
      'learners',  (select count(*) from learners where school_id = s and status = 'ACTIVE'),
      'boys',      (select count(*) from learners where school_id = s and status = 'ACTIVE' and sex = 'M'),
      'girls',     (select count(*) from learners where school_id = s and status = 'ACTIVE' and sex = 'F'),
      'classes',   (select count(*) from classes where school_id = s and status = 'ACTIVE'),
      'transferred_total', (select count(*) from transfers where school_id = s),
      'issued_this_year',  (select count(*) from transfers where school_id = s
                             and extract(year from transfer_date) = extract(year from current_date)),
      'to_review',        (select count(*) from transfer_list() t where t.from_school_id = s and t.status = 'requested'),
      'final_approval',   (select count(*) from transfer_list() t where t.from_school_id = s and t.status = 'approved'),
      'outgoing_pending', (select count(*) from transfer_list() t where t.from_school_id = s and t.status in ('requested','sent','approved')),
      'incoming_to_decide', (select count(*) from transfer_list() t where t.from_school_id <> s and t.status = 'sent'),
      'incoming_issued',  (select count(*) from transfer_list() t where t.to_school_id = s and t.status = 'issued'),
      'unread',           (select count(*) from notifications where user_id = auth.uid() and read_at is null));
  else
    v := jsonb_build_object('role', r::text,
      'schools',   (select count(*) from schools where active),
      'learners',  (select count(*) from learners where status = 'ACTIVE'),
      'pending',   (select count(*) from transfer_list() t where t.status in ('requested','sent','approved')),
      'issued',    (select count(*) from transfer_list() t where t.status = 'issued'),
      'declined',  (select count(*) from transfer_list() t where t.status in ('declined','refused')));
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 9. ROW LEVEL SECURITY
--    Clients can READ what belongs to them. Every transfer change goes
--    through the RPCs above, so the workflow rules cannot be bypassed.
-- ---------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['schools','profiles','grading_scale','classes','class_subjects','learners','results',
    'class_terms','subscriptions','site_images','audit_log','guardian_links','learner_subjects','school_assets',
    'transfer_requests','transfer_request_subjects','transfer_events','transfer_documents','document_downloads',
    'transfers','legacy_transfer_requests','notifications','transfer_passes','code_failures',
    'school_document_settings','document_endorsements'] loop
    execute format('alter table %I enable row level security', t);
  end loop;
end $$;

-- schools
drop policy if exists schools_read on schools;   create policy schools_read on schools for select to authenticated using (active or is_super());
drop policy if exists schools_super on schools;  create policy schools_super on schools for all to authenticated using (is_super()) with check (is_super());
drop policy if exists schools_own on schools;    create policy schools_own on schools for update to authenticated
  using (app_role() = 'school_admin' and id = app_school()) with check (id = app_school());

-- profiles (people can change only their own name / phone: see column grants below)
drop policy if exists profiles_read on profiles;
create policy profiles_read on profiles for select to authenticated using (
  id = auth.uid() or is_super()
  or (school_id is not null and school_id = app_school() and app_role() in ('school_admin','teacher')));
drop policy if exists profiles_self on profiles;
create policy profiles_self on profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- tables that belong to one school: read = same school (or super); write = school admin of that school (or super)
do $$ declare t text; begin
  foreach t in array array['grading_scale','classes','class_subjects','class_terms','legacy_transfer_requests'] loop
    execute format('drop policy if exists %1$s_sel on %1$s', t);
    execute format('create policy %1$s_sel on %1$s for select to authenticated using (school_id = app_school() or is_super())', t);
    execute format('drop policy if exists %1$s_wr on %1$s', t);
    execute format('create policy %1$s_wr on %1$s for all to authenticated
      using ((app_role() = ''school_admin'' and school_id = app_school()) or is_super())
      with check ((app_role() = ''school_admin'' and school_id = app_school()) or is_super())', t);
  end loop;
end $$;

-- learners: staff of the school, super, and the parent of THAT child only
drop policy if exists learners_sel on learners;
create policy learners_sel on learners for select to authenticated using (school_id = app_school() or is_super() or is_my_child(id));
drop policy if exists learners_wr on learners;
create policy learners_wr on learners for all to authenticated
  using ((app_role() = 'school_admin' and school_id = app_school()) or is_super())
  with check ((app_role() = 'school_admin' and school_id = app_school()) or is_super());

-- results: school admin, or the teacher assigned to that subject
drop policy if exists results_sel on results;
create policy results_sel on results for select to authenticated using (school_id = app_school() or is_super());
drop policy if exists results_wr on results;
create policy results_wr on results for all to authenticated
  using ((app_role() = 'school_admin' and school_id = app_school()) or is_super()
         or exists (select 1 from class_subjects cs where cs.id = subject_id and cs.teacher_id = auth.uid()))
  with check ((app_role() = 'school_admin' and school_id = app_school()) or is_super()
         or exists (select 1 from class_subjects cs where cs.id = subject_id and cs.teacher_id = auth.uid()));

-- subscriptions: school admin can add one for their school; only the Ministry approves / changes them
drop policy if exists subs_sel on subscriptions;   create policy subs_sel on subscriptions for select to authenticated using (school_id = app_school() or is_super());
drop policy if exists subs_ins on subscriptions;   create policy subs_ins on subscriptions for insert to authenticated
  with check ((app_role() = 'school_admin' and school_id = app_school()) or is_super());
drop policy if exists subs_upd on subscriptions;   create policy subs_upd on subscriptions for update to authenticated using (is_super()) with check (is_super());

-- audit log
drop policy if exists audit_sel on audit_log; create policy audit_sel on audit_log for select to authenticated
  using ((app_role() = 'school_admin' and school_id = app_school()) or is_super());
drop policy if exists audit_ins on audit_log; create policy audit_ins on audit_log for insert to authenticated with check (user_id = auth.uid());

-- site images / stamp settings (payment numbers are hidden from the public)
drop policy if exists img_sel on site_images; create policy img_sel on site_images for select to anon, authenticated
  using (kind <> 'paynums' or app_role() is not null);
drop policy if exists img_wr on site_images;  create policy img_wr on site_images for all to authenticated
  using (is_super() or (app_role() = 'school_admin' and kind = 'stamp' and title = school_name(app_school())))
  with check (is_super() or (app_role() = 'school_admin' and kind = 'stamp' and title = school_name(app_school())));

-- parent links and subject checklists
drop policy if exists gl_sel on guardian_links; create policy gl_sel on guardian_links for select to authenticated using (user_id = auth.uid() or is_super());
drop policy if exists ls_sel on learner_subjects; create policy ls_sel on learner_subjects for select to authenticated
  using (is_my_child(learner_id) or is_super() or exists (select 1 from learners l where l.id = learner_id and l.school_id = app_school()));

-- stamp + signature images: the issuing school only
drop policy if exists sa_sel on school_assets; create policy sa_sel on school_assets for select to authenticated
  using (is_super() or (app_role() = 'school_admin' and school_id = app_school()));

-- head teacher date stamp + signature: settings and sign-off log are readable by the school's staff
-- (they hold no images; the images come only through the RPCs). Writes: RPCs only.
drop policy if exists sds_sel on school_document_settings; create policy sds_sel on school_document_settings for select to authenticated
  using (is_super() or (school_id = app_school() and app_role() in ('school_admin','teacher')));
drop policy if exists de_sel on document_endorsements; create policy de_sel on document_endorsements for select to authenticated
  using (is_super() or (school_id = app_school() and app_role() in ('school_admin','teacher')));

-- transfer requests: sending school, super, and the parent. (The receiving school reads through transfer_list().)
drop policy if exists tr_sel on transfer_requests;
create policy tr_sel on transfer_requests for select to authenticated using (
  is_super() or from_school_id = app_school() or requested_by = auth.uid() or is_my_child(learner_id));
drop policy if exists trs_sel on transfer_request_subjects;
create policy trs_sel on transfer_request_subjects for select to authenticated
  using (exists (select 1 from transfer_requests t where t.id = request_id));
drop policy if exists tre_sel on transfer_events;
create policy tre_sel on transfer_events for select to authenticated
  using (exists (select 1 from transfer_requests t where t.id = request_id));
-- the approved letter becomes readable only once it is issued
drop policy if exists trd_sel on transfer_documents;
create policy trd_sel on transfer_documents for select to authenticated
  using (exists (select 1 from transfer_requests t where t.id = request_id and (transfer_documents.kind = 'request' or t.status = 'issued')));

-- Transferred Learners Register: sending school, receiving school, super
drop policy if exists transfers_sel on transfers;
create policy transfers_sel on transfers for select to authenticated
  using (school_id = app_school() or destination_school_id = app_school() or is_super());
drop policy if exists transfers_wr on transfers;   -- head / deputy only (the older direct "Transfer form" and Re-admit)
create policy transfers_wr on transfers for all to authenticated
  using ((can_issue() and school_id = app_school()) or is_super())
  with check ((can_issue() and school_id = app_school()) or is_super());

-- notifications: each person reads and marks their own
drop policy if exists notif_sel on notifications; create policy notif_sel on notifications for select to authenticated using (user_id = auth.uid());
drop policy if exists notif_upd on notifications; create policy notif_upd on notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- document_downloads, transfer_passes, code_failures: no client access (RPCs only)

-- column-level limits
revoke update on profiles from authenticated;
grant  update (full_name, phone, last_seen_at) on profiles to authenticated;
revoke update on notifications from authenticated;
grant  update (read_at) on notifications to authenticated;
-- nobody writes workflow tables directly
revoke insert, update, delete on transfer_requests, transfer_request_subjects, transfer_events,
       transfer_documents, document_downloads, learner_subjects, school_assets, guardian_links,
       transfer_passes, code_failures, school_document_settings, document_endorsements from authenticated, anon;

-- function permissions: signed-in users may call the RPCs (each one checks the role itself);
-- anonymous visitors may call only the parent access-code pages.
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f'
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('revoke execute on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;
-- internal helpers must not be callable from the browser
revoke execute on function _create_transfer(learners, text, text, uuid, text, text, text, text[], uuid) from authenticated;
revoke execute on function resolve_code(text, boolean) from authenticated;
revoke execute on function code_guard() from authenticated;
revoke execute on function notify_heads(uuid, text, text, uuid) from authenticated;
revoke execute on function notify_parent(transfer_requests, text, text) from authenticated;
revoke execute on function _endorsement_scope(text, uuid, int, int, uuid, uuid, text) from authenticated;
revoke execute on function _endorsement_payload(document_endorsements) from authenticated;
revoke execute on function _results_endorsement(uuid, int, int) from authenticated;
revoke execute on function document_setting(uuid, text) from authenticated;
revoke execute on function _endorse_doc(text, uuid, int, int, uuid, text, text, boolean) from authenticated;
grant execute on function app_role() to anon;      -- needed by the site_images read policy
grant execute on function public_schools() to anon;
grant execute on function parent_results(text, int, int) to anon;
grant execute on function parent_child_subjects(text) to anon;
grant execute on function parent_transfer_status(text) to anon;
grant execute on function parent_transfer_details(text) to anon;
grant execute on function parent_transfer_certificate(text) to anon;
grant execute on function parent_transfer_request(text, text, text, uuid, text, text, text, text[]) to anon;
grant execute on function request_join(uuid, uuid) to anon;
grant select on site_images to anon;

-- ---------------------------------------------------------------------
-- 10. STORAGE BUCKETS (optional files; images are also kept inside the database)
--     school-assets : <school_id>/stamp.png, <school_id>/signature.png
--     transfer-pdfs : <request_id>/request.pdf, <request_id>/letter.pdf
-- ---------------------------------------------------------------------
do $$ begin
  insert into storage.buckets (id, name, public) values ('school-assets','school-assets', false), ('transfer-pdfs','transfer-pdfs', false)
  on conflict (id) do nothing;

  drop policy if exists "school assets read"  on storage.objects;
  create policy "school assets read" on storage.objects for select to authenticated
    using (bucket_id = 'school-assets' and ((storage.foldername(name))[1] = app_school()::text or is_super()));
  drop policy if exists "school assets write" on storage.objects;
  create policy "school assets write" on storage.objects for all to authenticated
    using (bucket_id = 'school-assets' and can_issue() and (storage.foldername(name))[1] = app_school()::text)
    with check (bucket_id = 'school-assets' and can_issue() and (storage.foldername(name))[1] = app_school()::text);

  drop policy if exists "transfer pdf read" on storage.objects;
  create policy "transfer pdf read" on storage.objects for select to authenticated
    using (bucket_id = 'transfer-pdfs' and exists (select 1 from transfer_requests t where t.id::text = (storage.foldername(name))[1]));
  drop policy if exists "transfer pdf write" on storage.objects;
  create policy "transfer pdf write" on storage.objects for insert to authenticated
    with check (bucket_id = 'transfer-pdfs' and exists (select 1 from transfer_requests t where t.id::text = (storage.foldername(name))[1]));
exception when others then
  raise notice 'Storage section skipped: %', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 11. DEMO DATA  (delete this whole section for a live system)
--     Schools: Chelston Secondary, Munali Boys, Munali Girls, Kitwe Boys, Kitwe Girls
--     Demo logins (password for all:  Demo@12345)
--       super@demo.zm              Ministry super administrator
--       head@demo.zm               Head teacher, Chelston Secondary   (sending school)
--       deputy@demo.zm             Deputy head, Chelston Secondary
--       head.munaligirls@demo.zm   Head teacher, Munali Girls         (receiving school)
--       head.munaliboys@demo.zm    Head teacher, Munali Boys          (receiving school)
--       head.kitweboys@demo.zm     Head teacher, Kitwe Boys           (open-transfer receiver)
--       teacher1@demo.zm           Teacher, Chelston
--       parent1@demo.zm / parent2@demo.zm / parent3@demo.zm   Parents (each sees only own children)
--       district@demo.zm           District education officer (Lusaka)
-- ---------------------------------------------------------------------
do $$
declare
  s1 uuid := '10000000-0000-0000-0000-000000000001';  -- Chelston Secondary
  s2 uuid := '10000000-0000-0000-0000-000000000002';  -- Munali Girls
  s3 uuid := '10000000-0000-0000-0000-000000000003';  -- Munali Boys
  s4 uuid := '10000000-0000-0000-0000-000000000004';  -- Kitwe Boys
  s5 uuid := '10000000-0000-0000-0000-000000000005';  -- Kitwe Girls
  c1 uuid := '20000000-0000-0000-0000-000000000001';  -- Chelston Form 3 Gold
  c2 uuid := '20000000-0000-0000-0000-000000000002';  -- Chelston Form 1 Blue
  c3 uuid := '20000000-0000-0000-0000-000000000003';  -- Munali Girls Form 3 A
  c4 uuid := '20000000-0000-0000-0000-000000000004';  -- Munali Boys Form 3 A
  sid uuid; cid uuid; subj text[] := array['ENGLISH','MATHS','SOCIAL STUDIES','INT. SCIENCE','COMP. STUDIES',
      'RELIGIOUS ED.','HOME ECONOMICS','MUSIC','BUSINESS STUDIES'];
  i int; k int; lid uuid; sub_id uuid; mk text; rec record; tid uuid;
  gold jsonb := '[["F",[80,80,80,80,80,80,80,80,80]],["M",[63,52,16,37,52,54,44,52,32]],["M",[38,32,36,51,48,58,64,53,50]],
    ["F",[73,56,40,54,64,74,64,73,68]],["M",[77,44,62,80,82,80,86,80,76]],["F",[40,40,40,40,40,40,40,40,40]],
    ["M",[72,20,29,17,46,66,46,17,"AB"]],["M",[53,16,16,57,66,70,50,66,"AB"]],["F",[40,28,29,66,50,54,56,63,40]],
    ["M",[63,40,56,49,64,60,52,"AB",40]]]';
begin
  if exists (select 1 from schools where id = s1) then raise notice 'Demo data already loaded'; return; end if;

  insert into schools (id, name, code, province, district, school_type, head_teacher, phone, address) values
   (s1,'Chelston Secondary School','LSK-0001','Lusaka','Lusaka','mixed','Mr. Wambinji','0211-290001','Chelston, Lusaka'),
   (s2,'Munali Girls Secondary School','LSK-0002','Lusaka','Lusaka','girls','Mrs. Phiri','0211-290002','Munali, Lusaka'),
   (s3,'Munali Boys Secondary School','LSK-0003','Lusaka','Lusaka','boys','Mr. Banda','0211-290003','Munali, Lusaka'),
   (s4,'Kitwe Boys Secondary School','CB-0001','Copperbelt','Kitwe','boys','Mr. Mumba','0212-220001','Kitwe'),
   (s5,'Kitwe Girls Secondary School','CB-0002','Copperbelt','Kitwe','girls','Mrs. Mwansa','0212-220002','Kitwe');

  foreach sid in array array[s1,s2,s3,s4,s5] loop
    insert into grading_scale (school_id, grade, min_mark, level, comment) values
      (sid,1,70,'Outstanding','Exceptional competence'), (sid,2,60,'Advanced','High level of competence'),
      (sid,3,50,'Basic','Moderate level of competence'), (sid,4,40,'Satisfactory','Minimum level of competence'),
      (sid,5,0,'Unsatisfactory','Below minimum competence');
  end loop;

  insert into classes (id, school_id, form, name) values
    (c1,s1,3,'Gold'), (c2,s1,1,'Blue'), (c3,s2,3,'A'), (c4,s3,3,'A');
  for rec in select * from (values (c1,s1),(c2,s1),(c3,s2),(c4,s3)) v(c,s) loop
    for i in 1..9 loop
      insert into class_subjects (school_id, class_id, position, name) values (rec.s, rec.c, i, subj[i]);
    end loop;
  end loop;

  -- 10 learners in Chelston Form 3 Gold with demo marks, 3 in Form 1 Blue
  for i in 1..10 loop
    lid := ('30000000-0000-0000-0000-0000000000' || lpad(i::text, 2, '0'))::uuid;
    insert into learners (id, school_id, class_id, sn, surname, forenames, sex, guardian_name, guardian_phone, access_code, admission_no)
    values (lid, s1, c1, i, 'DEMO', 'LEARNER ' || lpad(i::text, 2, '0'), gold->(i-1)->>0, 'Guardian ' || i,
            '09' || (76282600 + i - 1), 'P' || lpad(i::text, 3, '0') || '-' || (37470 + (i-1)*7), 'CHS-26-' || lpad(i::text,3,'0'));
    for k in 1..9 loop
      select id into sub_id from class_subjects where class_id = c1 and position = k;
      mk := gold->(i-1)->1->>(k-1);
      insert into results (school_id, learner_id, subject_id, term, year, mark, absent)
      values (s1, lid, sub_id, 3, 2026, case when mk = 'AB' then null else mk::numeric end, mk = 'AB');
    end loop;
  end loop;
  for i in 11..13 loop
    insert into learners (id, school_id, class_id, sn, surname, forenames, sex, guardian_name, guardian_phone, access_code)
    values (('30000000-0000-0000-0000-0000000000' || i)::uuid, s1, c2, i - 10, 'SAMPLE', 'PUPIL ' || i,
            case when i = 12 then 'M' else 'F' end, 'Guardian ' || i, '0977' || (100000 + i), 'P' || lpad(i::text, 3, '0') || '-' || (37470 + (i-1)*7));
  end loop;
  insert into class_terms (school_id, class_id, term, year, next_term_opens, date_issued) values (s1, c1, 3, 2026, '2027-01-12', '2026-11-13');

  -- ---------- logins (best effort: needs permission on the auth schema) ----------
  begin
    for rec in select * from (values
      ('40000000-0000-0000-0000-000000000001','super@demo.zm','Ministry Administrator','super_admin',null::uuid,null),
      ('40000000-0000-0000-0000-000000000002','head@demo.zm','Mr. Wambinji','school_admin',s1,'Head teacher'),
      ('40000000-0000-0000-0000-000000000003','deputy@demo.zm','Mrs. Zulu','school_admin',s1,'Deputy head teacher'),
      ('40000000-0000-0000-0000-000000000004','head.munaligirls@demo.zm','Mrs. Phiri','school_admin',s2,'Head teacher'),
      ('40000000-0000-0000-0000-000000000005','head.munaliboys@demo.zm','Mr. Banda','school_admin',s3,'Head teacher'),
      ('40000000-0000-0000-0000-000000000006','head.kitweboys@demo.zm','Mr. Mumba','school_admin',s4,'Head teacher'),
      ('40000000-0000-0000-0000-000000000007','teacher1@demo.zm','Ms. Namungala','teacher',s1,null),
      ('40000000-0000-0000-0000-000000000008','parent1@demo.zm','Guardian 1','parent',null,null),
      ('40000000-0000-0000-0000-000000000009','parent2@demo.zm','Guardian 3','parent',null,null),
      ('40000000-0000-0000-0000-000000000010','parent3@demo.zm','Guardian 9','parent',null,null),
      ('40000000-0000-0000-0000-000000000011','district@demo.zm','District Education Officer','district_admin',s1,null)
    ) v(id, email, name, role, school, title) loop
      insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
             raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
             confirmation_token, email_change, email_change_token_new, recovery_token)
      values ('00000000-0000-0000-0000-000000000000', rec.id::uuid, 'authenticated', 'authenticated', rec.email,
             crypt('Demo@12345', gen_salt('bf')), now(),
             '{"provider":"email","providers":["email"]}', jsonb_build_object('full_name', rec.name),
             now(), now(), '', '', '', '');
      insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
      values (gen_random_uuid(), rec.id::uuid, rec.id, jsonb_build_object('sub', rec.id, 'email', rec.email, 'email_verified', true),
              'email', now(), now(), now());
      insert into profiles (id, email, full_name, role, school_id, staff_title, active)
      values (rec.id::uuid, rec.email, rec.name, rec.role::user_role, rec.school, rec.title, true)
      on conflict (id) do update set full_name = excluded.full_name, role = excluded.role, school_id = excluded.school_id,
             staff_title = excluded.staff_title, active = true;
    end loop;
    update classes set class_teacher_id = '40000000-0000-0000-0000-000000000007' where id = c1;
    update class_subjects set teacher_id = '40000000-0000-0000-0000-000000000007' where class_id = c1 and position in (1,3);
    insert into guardian_links (user_id, learner_id) values
      ('40000000-0000-0000-0000-000000000008','30000000-0000-0000-0000-000000000001'),
      ('40000000-0000-0000-0000-000000000008','30000000-0000-0000-0000-000000000002'),
      ('40000000-0000-0000-0000-000000000009','30000000-0000-0000-0000-000000000003'),
      ('40000000-0000-0000-0000-000000000010','30000000-0000-0000-0000-000000000009');
  exception when others then
    raise notice 'Demo logins skipped (%). Create users in Authentication, then use admin_provision_user().', sqlerrm;
  end;

  -- ---------- stamp + signature for Chelston (tiny placeholder SVG images) ----------
  insert into school_assets (school_id, kind, image_data) values
   (s1, 'stamp', 'data:image/svg+xml;base64,' || encode(convert_to(
     '<svg xmlns="http://www.w3.org/2000/svg" width="220" height="220"><circle cx="110" cy="110" r="100" fill="none" stroke="#1F3A5F" stroke-width="6"/><circle cx="110" cy="110" r="78" fill="none" stroke="#1F3A5F" stroke-width="2"/><text x="110" y="92" font-size="16" text-anchor="middle" fill="#1F3A5F" font-family="Arial" font-weight="700">CHELSTON</text><text x="110" y="116" font-size="16" text-anchor="middle" fill="#1F3A5F" font-family="Arial" font-weight="700">SECONDARY</text><text x="110" y="140" font-size="14" text-anchor="middle" fill="#1F3A5F" font-family="Arial">SCHOOL STAMP</text></svg>','UTF8'),'base64')),
   (s1, 'signature', 'data:image/svg+xml;base64,' || encode(convert_to(
     '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="90"><path d="M10 60 C 40 5, 60 100, 90 40 S 150 20, 170 55 S 215 70, 230 30" fill="none" stroke="#1b2430" stroke-width="3"/></svg>','UTF8'),'base64'));

  -- ---------- head teacher has signed the Term 3 2026 results of Form 3 Gold ----------
  insert into document_endorsements (school_id, doc_type, doc_title, scope_key, class_id, term, year, content_hash,
                                     stamp_asset_id, signature_asset_id, stamp_date, signed_by_name, signed_by_title)
  values (s1, 'results', 'Results: Form 3 Gold, Term 3 2026', 'class:' || c1::text || ':3:2026', c1, 3, 2026,
          _results_hash(c1, 3, 2026),
          (select id from school_assets where school_id = s1 and kind = 'stamp' and active),
          (select id from school_assets where school_id = s1 and kind = 'signature' and active),
          '2026-11-13', 'Mr. Wambinji', 'Head teacher');

  -- ---------- sample transfers in every stage ----------
  -- 1) PENDING, specific school: Chelston -> Munali Boys (waiting for head to review)
  tid := _create_transfer((select l from learners l where l.id = '30000000-0000-0000-0000-000000000002'),
         'Guardian 2', '0976282601', s3, null, null, 'Family has moved to Munali', array['ENGLISH','MATHS','INT. SCIENCE','SOCIAL STUDIES','COMP. STUDIES'], null);

  -- 2) OPEN transfer, sent: Chelston -> any school in Kitwe, Copperbelt (Kitwe heads can accept)
  tid := _create_transfer((select l from learners l where l.id = '30000000-0000-0000-0000-000000000003'),
         'Guardian 3', '0976282602', null, 'Copperbelt', 'Kitwe', 'Parent has been posted to Kitwe', array['ENGLISH','MATHS','INT. SCIENCE','MUSIC'], null);
  update transfer_requests set conduct_comment = 'Well behaved, respectful and hardworking. Transfers with our best wishes.' where id = tid;
  update transfer_requests set status = 'sent', reviewed_at = now() where id = tid;

  -- 3) ACCEPTED by receiving school, waiting for the head's final approval: Chelston -> Munali Girls
  tid := _create_transfer((select l from learners l where l.id = '30000000-0000-0000-0000-000000000001'),
         'Guardian 1', '0976282600', s2, null, null, 'Closer to home after moving house', array['ENGLISH','MATHS','SOCIAL STUDIES','INT. SCIENCE','HOME ECONOMICS','MUSIC'], null);
  update transfer_requests set conduct_comment = 'Generally well behaved and cooperative. We wish the learner success in the new school.' where id = tid;
  update transfer_requests set status = 'sent' where id = tid;
  update transfer_requests set status = 'approved', receiving_decided_at = now(), decision_note = 'Space available in Form 3 A.' where id = tid;

  -- 4) ISSUED: learner 9 is removed from Chelston automatically and appears in the Transferred Learners Register
  tid := _create_transfer((select l from learners l where l.id = '30000000-0000-0000-0000-000000000009'),
         'Guardian 9', '0976282608', s2, null, null, 'Parent job transfer', array['ENGLISH','MATHS','INT. SCIENCE','BUSINESS STUDIES'], null);
  update transfer_requests set conduct_comment = 'Has shown good improvement in conduct and has great potential. We believe the learner will do well.' where id = tid;
  update transfer_requests set status = 'sent' where id = tid;
  update transfer_requests set status = 'approved', decision_note = 'Accepted.' where id = tid;
  update transfer_requests set status = 'issued', issue_date = current_date, issued_at = now(),
         stamp_asset_id = (select id from school_assets where school_id = s1 and kind = 'stamp' and active),
         signature_asset_id = (select id from school_assets where school_id = s1 and kind = 'signature' and active)
   where id = tid;

  -- 5) DECLINED by the receiving school: Chelston -> Munali Boys
  tid := _create_transfer((select l from learners l where l.id = '30000000-0000-0000-0000-000000000010'),
         'Guardian 10', '0976282609', s3, null, null, 'Wants to join a boys school', array['ENGLISH','MATHS','INT. SCIENCE'], null);
  update transfer_requests set conduct_comment = 'Needs gentle guidance in conduct but has real strengths and great potential. We wish the learner well.' where id = tid;
  update transfer_requests set status = 'sent' where id = tid;
  update transfer_requests set status = 'declined', decision_note = 'Form 3 is full this year.' where id = tid;

  raise notice 'Demo data loaded. Login password for demo users: Demo@12345';
end $$;

-- =====================================================================
-- END.  Quick checks you can run:
--   select * from v_school_register where school_id = '10000000-0000-0000-0000-000000000001';
--   select * from v_transferred_register;           -- learner 9 is here, removed from the register above
--   select status, count(*) from transfer_requests group by 1;
--   select * from notifications order by created_at desc limit 10;
-- =====================================================================