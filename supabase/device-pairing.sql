-- Fabric Shop Tracker: passwordless device pairing
-- Run once in Supabase SQL Editor. Then enable Anonymous Sign-Ins under
-- Authentication -> Sign In / Providers -> Anonymous in the Supabase dashboard.

create extension if not exists pgcrypto;

create table if not exists public.fs_cloud_workspaces (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null,
  created_at timestamptz not null default now()
);
create table if not exists public.fs_cloud_members (
  workspace_id uuid not null references public.fs_cloud_workspaces(id) on delete cascade,
  user_id uuid not null,
  joined_at timestamptz not null default now(),
  primary key (workspace_id, user_id),
  unique (user_id)
);
create table if not exists public.fs_cloud_pair_codes (
  code_hash text primary key,
  workspace_id uuid not null references public.fs_cloud_workspaces(id) on delete cascade,
  expires_at timestamptz not null,
  used_at timestamptz,
  created_by uuid not null
);
create table if not exists public.fs_cloud_snapshots (
  workspace_id uuid primary key references public.fs_cloud_workspaces(id) on delete cascade,
  payload jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid not null
);

alter table public.fs_cloud_workspaces enable row level security;
alter table public.fs_cloud_members enable row level security;
alter table public.fs_cloud_pair_codes enable row level security;
alter table public.fs_cloud_snapshots enable row level security;

drop policy if exists "workspace members can read members" on public.fs_cloud_members;
create policy "workspace members can read members" on public.fs_cloud_members
for select to authenticated using (
  exists (select 1 from public.fs_cloud_members mine
          where mine.workspace_id = fs_cloud_members.workspace_id and mine.user_id = auth.uid())
);
drop policy if exists "members read own workspace" on public.fs_cloud_workspaces;
create policy "members read own workspace" on public.fs_cloud_workspaces
for select to authenticated using (
  exists (select 1 from public.fs_cloud_members m
          where m.workspace_id = fs_cloud_workspaces.id and m.user_id = auth.uid())
);
drop policy if exists "members read shared snapshot" on public.fs_cloud_snapshots;
create policy "members read shared snapshot" on public.fs_cloud_snapshots
for select to authenticated using (
  exists (select 1 from public.fs_cloud_members m
          where m.workspace_id = fs_cloud_snapshots.workspace_id and m.user_id = auth.uid())
);
drop policy if exists "members write shared snapshot" on public.fs_cloud_snapshots;
create policy "members write shared snapshot" on public.fs_cloud_snapshots
for all to authenticated using (
  exists (select 1 from public.fs_cloud_members m
          where m.workspace_id = fs_cloud_snapshots.workspace_id and m.user_id = auth.uid())
) with check (
  exists (select 1 from public.fs_cloud_members m
          where m.workspace_id = fs_cloud_snapshots.workspace_id and m.user_id = auth.uid())
);

create or replace function public.fs_create_workspace_pair_code()
returns table(workspace_id uuid, pair_code text, expires_at timestamptz)
language plpgsql security definer set search_path = public, extensions
as $$
declare v_workspace uuid; v_code text;
begin
  if auth.uid() is null then raise exception 'Sign in anonymously first.'; end if;
  if exists (select 1 from public.fs_cloud_members where user_id = auth.uid()) then
    raise exception 'This device is already linked to a workspace.';
  end if;
  v_code := lpad((floor(random()*1000000))::int::text, 6, '0');
  insert into public.fs_cloud_workspaces(created_by) values(auth.uid()) returning id into v_workspace;
  insert into public.fs_cloud_members(workspace_id,user_id) values(v_workspace,auth.uid());
  insert into public.fs_cloud_pair_codes(code_hash,workspace_id,expires_at,created_by)
    values(encode(digest(v_code,'sha256'),'hex'),v_workspace,now()+interval '10 minutes',auth.uid());
  return query select v_workspace,v_code,now()+interval '10 minutes';
end $$;

create or replace function public.fs_join_workspace_pair_code(p_code text)
returns uuid
language plpgsql security definer set search_path = public, extensions
as $$
declare v_workspace uuid;
begin
  if auth.uid() is null then raise exception 'Sign in anonymously first.'; end if;
  if p_code !~ '^[0-9]{6}$' then raise exception 'Enter the six-digit pairing code.'; end if;
  if exists (select 1 from public.fs_cloud_members where user_id=auth.uid()) then
    raise exception 'This device is already linked to a workspace.';
  end if;
  update public.fs_cloud_pair_codes
    set used_at=now()
    where code_hash=encode(digest(p_code,'sha256'),'hex')
      and used_at is null and expires_at>now()
    returning fs_cloud_pair_codes.workspace_id into v_workspace;
  if v_workspace is null then raise exception 'Pairing code is invalid, expired, or already used.'; end if;
  insert into public.fs_cloud_members(workspace_id,user_id) values(v_workspace,auth.uid());
  return v_workspace;
end $$;

revoke all on function public.fs_create_workspace_pair_code() from public;
revoke all on function public.fs_join_workspace_pair_code(text) from public;
grant execute on function public.fs_create_workspace_pair_code() to authenticated;
grant execute on function public.fs_join_workspace_pair_code(text) to authenticated;
grant select on public.fs_cloud_workspaces, public.fs_cloud_members, public.fs_cloud_snapshots to authenticated;
grant insert, update on public.fs_cloud_snapshots to authenticated;
