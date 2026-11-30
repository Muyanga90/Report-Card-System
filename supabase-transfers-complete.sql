-- ============================================================
-- PART 1: SETUP (safe to run more than once) - creates what was missing
-- ============================================================

create table if not exists public.school_transfers (
  id uuid primary key default gen_random_uuid(),
  learner_id uuid,
  from_school_id uuid,
  to_school_id uuid,
  to_district text,
  to_province text,
  status text not null default 'requested',
  passed_by uuid[] not null default '{}',
  subjects jsonb,
  conduct_comment text,
  decision_note text,
  decided_at timestamptz,
  issue_date date,
  issued_at timestamptz,
  issued_by uuid,
  requested_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

-- add any column that may be missing if the table already existed in a partial form
alter table public.school_transfers add column if not exists learner_id uuid;
alter table public.school_transfers add column if not exists from_school_id uuid;
alter table public.school_transfers add column if not exists to_school_id uuid;
alter table public.school_transfers add column if not exists to_district text;
alter table public.school_transfers add column if not exists to_province text;
alter table public.school_transfers add column if not exists status text not null default 'requested';
alter table public.school_transfers add column if not exists passed_by uuid[] not null default '{}';
alter table public.school_transfers add column if not exists subjects jsonb;
alter table public.school_transfers add column if not exists conduct_comment text;
alter table public.school_transfers add column if not exists decision_note text;
alter table public.school_transfers add column if not exists decided_at timestamptz;
alter table public.school_transfers add column if not exists issue_date date;
alter table public.school_transfers add column if not exists issued_at timestamptz;
alter table public.school_transfers add column if not exists issued_by uuid;
alter table public.school_transfers add column if not exists requested_by uuid default auth.uid();
alter table public.school_transfers add column if not exists created_at timestamptz not null default now();

-- tf_school(true) = school of the signed-in head teacher/deputy; tf_school(false) = school of any signed-in staff.
-- Written in plpgsql and comparing role as TEXT, so the app_role enum can never cause a type error.
create or replace function public.tf_school(p_head_only boolean default false) returns uuid
language plpgsql stable security definer set search_path = public as $b$
declare r uuid;
begin
  select pr.school_id into r from public.profiles pr
  where pr.id = auth.uid()
    and (not p_head_only or lower(pr.role::text) similar to '%(head|deputy|admin)%')
  limit 1;
  return r;
end $b$;

alter table public.school_transfers enable row level security;
drop policy if exists transfers_read on public.school_transfers;
create policy transfers_read on public.school_transfers for select to authenticated
  using (requested_by = auth.uid()
         or from_school_id = public.tf_school(false)
         or to_school_id = public.tf_school(false));
grant select on public.school_transfers to authenticated;

-- ============================================================
-- PART 2: YOUR ORIGINAL FILE (unchanged)
-- ============================================================
-- Run ONCE in Supabase SQL Editor (after the earlier transfer files): the sending school's head teacher gives the FINAL approval.
-- Flow: parent request -> receiving school accepts -> sending school's head teacher approves (transfer issued, learner leaves the class list)
--       or declines at any time. A parent can download the transfer certificate only after the head teacher approves.

create or replace function public.transfer_decide(p_id uuid, p_approve boolean, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare sch uuid; t school_transfers%rowtype; ms schools%rowtype;
begin
  sch := public.tf_school(true);
  if sch is null then raise exception 'Only the head teacher or deputy of the receiving school can decide'; end if;
  select * into t from school_transfers where id = p_id for update;
  select * into ms from schools where id = sch;
  if t.id is null then raise exception 'Transfer not found'; end if;
  if t.status <> 'sent' then raise exception 'This transfer is no longer waiting for a decision'; end if;
  if t.to_school_id is not null then
    if t.to_school_id <> sch then raise exception 'Not addressed to your school'; end if;
  elsif lower(coalesce(t.to_district, '')) <> lower(coalesce(ms.district, '')) or lower(coalesce(t.to_province, '')) <> lower(coalesce(ms.province, '')) then
    raise exception 'This request is for another district';
  end if;
  if not p_approve then
    if t.to_school_id is null then update school_transfers set passed_by = array_append(passed_by, sch) where id = p_id;
    else update school_transfers set status = 'declined', decided_at = now(), decision_note = p_note where id = p_id; end if;
    return;
  end if;
  update school_transfers set to_school_id = sch, status = 'approved', decided_at = now(), decision_note = p_note where id = p_id;
end $$;

-- Final approval by the sending school's head teacher / deputy: date stamp, learner leaves the class list at once.
create or replace function public.transfer_issue(p_id uuid, p_date date) returns void
language plpgsql security definer set search_path = public as $$
declare sch uuid; t school_transfers%rowtype;
begin
  sch := public.tf_school(true);
  select * into t from school_transfers where id = p_id for update;
  if t.id is null or (sch is not null and t.from_school_id <> sch) then raise exception 'Not your transfer'; end if;
  if t.status <> 'approved' then raise exception 'A receiving school must accept this learner first'; end if;
  perform set_config('app.transfer_issue', '1', true);
  update school_transfers set status = 'issued', issue_date = coalesce(p_date, current_date), issued_at = now(), issued_by = auth.uid() where id = p_id;
  update learners set status = 'TRANSFERRED' where id = t.learner_id;
end $$;

-- The sending school's head teacher / deputy declines (any time before it is issued).
create or replace function public.transfer_refuse(p_id uuid, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare sch uuid; t school_transfers%rowtype;
begin
  sch := public.tf_school(true);
  select * into t from school_transfers where id = p_id for update;
  if t.id is null or (sch is not null and t.from_school_id <> sch) then raise exception 'Not your transfer'; end if;
  if t.status not in ('requested','sent','approved') then raise exception 'This transfer can no longer be declined'; end if;
  update school_transfers set status = 'refused', decided_at = now(), decision_note = p_note where id = p_id;
end $$;
grant execute on function public.transfer_refuse(uuid, text) to authenticated;

-- Subjects and conduct comment can be corrected until the final approval.
create or replace function public.transfer_set_details(p_id uuid, p_subjects jsonb, p_comment text) returns void
language plpgsql security definer set search_path = public as $$
declare sch uuid; t school_transfers%rowtype;
begin
  sch := public.tf_school(true);
  select * into t from school_transfers where id = p_id;
  if t.id is null or (sch is not null and t.from_school_id <> sch) then raise exception 'Not your transfer'; end if;
  if t.status not in ('requested','sent','approved') then raise exception 'This transfer can no longer be changed'; end if;
  if p_subjects is not null then
    if jsonb_typeof(p_subjects) <> 'array' or jsonb_array_length(p_subjects) = 0 then raise exception 'Choose at least one subject'; end if;
  end if;
  update school_transfers set subjects = coalesce(p_subjects, subjects), conduct_comment = nullif(trim(p_comment), '') where id = p_id;
end $$;
notify pgrst, 'reload schema';
