-- Draft only: review and test on a non-production Supabase project before applying.
-- This migration is intentionally NOT applied by the assistant.
begin;

-- New worker applications must remain pending until the contractor confirms them.
alter table public.job_applications
  alter column status set default 'pending';

alter table public.job_applications
  drop constraint if exists job_applications_status_check;

alter table public.job_applications
  add constraint job_applications_status_check
  check (status = any (array['pending','accepted','withdrawn','confirmed','rejected']::text[]));

-- Prevent duplicate applications and make the capacity check deterministic under concurrency.
create unique index if not exists job_applications_job_worker_unique
  on public.job_applications (job_id, worker_id);

-- A user may update their own profile, but may not promote themselves to another role.
create or replace function public.prevent_self_role_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and new.role is distinct from old.role then
    raise exception 'Profile role changes must be approved by an administrator';
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_prevent_self_role_change on public.profiles;
create trigger profiles_prevent_self_role_change
before update of role on public.profiles
for each row execute function public.prevent_self_role_change();

-- Apply through a single RPC so the job row is locked while capacity is checked.
create or replace function public.apply_for_job(p_job_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_profile public.profiles%rowtype;
  v_job public.jobs%rowtype;
  v_application_id uuid;
  v_distance double precision;
  v_taken integer;
begin
  if v_user_id is null then
    raise exception 'Login required';
  end if;

  select * into v_profile
  from public.profiles
  where id = v_user_id
  for share;

  if not found or v_profile.role <> 'worker' or v_profile.is_blocked then
    raise exception 'Active worker profile required';
  end if;

  if v_profile.latitude is null or v_profile.longitude is null then
    raise exception 'Worker location is required';
  end if;

  select * into v_job
  from public.jobs
  where id = p_job_id
  for update;

  if not found or v_job.status <> 'open' or v_job.work_date < current_date then
    raise exception 'Job is not available';
  end if;

  if v_job.district <> v_profile.district
     or not (v_job.skill = any(v_profile.skills)) then
    raise exception 'This job does not match your district or skill';
  end if;

  v_distance := 6371 * 2 * asin(sqrt(
    power(sin(radians(v_job.latitude - v_profile.latitude) / 2), 2) +
    cos(radians(v_profile.latitude)) * cos(radians(v_job.latitude)) *
    power(sin(radians(v_job.longitude - v_profile.longitude) / 2), 2)
  ));

  if v_distance > 7 then
    raise exception 'Job is outside the 7 km pilot radius';
  end if;

  select count(*) into v_taken
  from public.job_applications
  where job_id = p_job_id
    and status in ('pending','accepted','confirmed');

  if v_taken >= v_job.workers_needed then
    raise exception 'All worker slots have been filled';
  end if;

  insert into public.job_applications (job_id, worker_id, status)
  values (p_job_id, v_user_id, 'pending')
  returning id into v_application_id;

  return v_application_id;
end;
$$;

revoke all on function public.apply_for_job(uuid) from public;
grant execute on function public.apply_for_job(uuid) to authenticated;

-- Let the contractor who owns a job confirm or reject its pending applicants.
create policy "contractors review own job applicants"
on public.job_applications
for update to authenticated
using (exists (
  select 1 from public.jobs j
  where j.id = job_applications.job_id and j.contractor_id = auth.uid()
))
with check (
  status in ('confirmed', 'rejected')
  and exists (
    select 1 from public.jobs j
    where j.id = job_applications.job_id and j.contractor_id = auth.uid()
  )
);

-- Remove direct worker INSERT so capacity checks cannot be bypassed.
drop policy if exists "workers apply for nearby open jobs" on public.job_applications;

commit;
