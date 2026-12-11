-- Tornado Chess v2 migration
-- Run in Supabase SQL Editor once. Re-runnable, preserves existing rooms.
create table if not exists public.chess_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  username text not null check (username ~ '^[A-Za-z0-9_]{3,20}$'),
  updated_at timestamptz not null default now()
);
create unique index if not exists chess_profiles_username_unique on public.chess_profiles (lower(username));
alter table public.chess_profiles enable row level security;
drop policy if exists chess_profiles_read on public.chess_profiles;
create policy chess_profiles_read on public.chess_profiles for select to authenticated using (true);
revoke all on public.chess_profiles from anon,authenticated;
grant select on public.chess_profiles to authenticated;

create table if not exists public.chess_rooms (
  id text primary key,
  white_id uuid not null,
  black_id uuid,
  moves jsonb not null default '[]'::jsonb,
  revision integer not null default 0,
  created_at timestamptz not null default now()
);
alter table public.chess_rooms add column if not exists mode text not null default 'private';
alter table public.chess_rooms add column if not exists status text not null default 'active';
alter table public.chess_rooms add column if not exists winner text;
alter table public.chess_rooms enable row level security;
drop policy if exists chess_read on public.chess_rooms;
create policy chess_read on public.chess_rooms for select to authenticated using (auth.uid() in (white_id,black_id));
revoke all on public.chess_rooms from anon,authenticated;
grant select on public.chess_rooms to authenticated;
create index if not exists chess_rooms_matchmaking on public.chess_rooms(created_at) where mode='public' and black_id is null and status='active';

create table if not exists public.chess_invites (
  id uuid primary key default gen_random_uuid(),
  room_id text not null references public.chess_rooms(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending',
  created_at timestamptz not null default now(),
  check (sender_id<>recipient_id)
);
alter table public.chess_invites enable row level security;
drop policy if exists chess_invites_read on public.chess_invites;
create policy chess_invites_read on public.chess_invites for select to authenticated using (auth.uid() in (sender_id,recipient_id));
revoke all on public.chess_invites from anon,authenticated;
grant select on public.chess_invites to authenticated;
create index if not exists chess_invites_recipient_pending on public.chess_invites(recipient_id,created_at) where status='pending';

create or replace function public.chess_set_username(new_name text)
returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 if new_name is null or new_name !~ '^[A-Za-z0-9_]{3,20}$' then raise exception 'Username must be 3-20 letters, numbers or underscores'; end if;
 insert into public.chess_profiles(user_id,username) values(auth.uid(),new_name)
 on conflict (user_id) do update set username=excluded.username,updated_at=now();
end $$;

create or replace function public.chess_create()
returns text language plpgsql security definer set search_path='' as $$
declare code text;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 loop
   code:=upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
   insert into public.chess_rooms(id,white_id,mode) values(code,auth.uid(),'private') on conflict do nothing;
   if found then return code; end if;
 end loop;
end $$;

create or replace function public.chess_join(room_code text)
returns text language plpgsql security definer set search_path='' as $$
declare r public.chess_rooms;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into r from public.chess_rooms where id=upper(room_code) for update;
 if not found then raise exception 'Room not found'; end if;
 if r.white_id=auth.uid() then return 'w'; end if;
 if r.black_id=auth.uid() then return 'b'; end if;
 if r.black_id is not null or r.status<>'active' then raise exception 'Room full or closed'; end if;
 update public.chess_rooms set black_id=auth.uid(),revision=revision+1 where id=r.id;
 return 'b';
end $$;

create or replace function public.chess_matchmake()
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.chess_rooms; code text;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into r from public.chess_rooms
 where mode='public' and status='active' and black_id is null and white_id<>auth.uid()
 order by created_at limit 1 for update skip locked;
 if found then
   update public.chess_rooms set black_id=auth.uid(),revision=revision+1 where id=r.id;
   return jsonb_build_object('room_id',r.id,'color','b');
 end if;
 select * into r from public.chess_rooms
 where mode='public' and status='active' and black_id is null and white_id=auth.uid()
 order by created_at desc limit 1;
 if found then return jsonb_build_object('room_id',r.id,'color','w'); end if;
 loop
   code:=upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
   insert into public.chess_rooms(id,white_id,mode) values(code,auth.uid(),'public') on conflict do nothing;
   if found then return jsonb_build_object('room_id',code,'color','w'); end if;
 end loop;
end $$;

create or replace function public.chess_send_invite(target_username text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare recipient uuid; room text; invitation uuid;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select user_id into recipient from public.chess_profiles where lower(username)=lower(trim(target_username));
 if recipient is null then raise exception 'Username not found'; end if;
 if recipient=auth.uid() then raise exception 'You cannot invite yourself'; end if;
 room:=public.chess_create();
 insert into public.chess_invites(room_id,sender_id,recipient_id)
 values(room,auth.uid(),recipient) returning id into invitation;
 return jsonb_build_object('room_id',room,'invite_id',invitation);
end $$;

create or replace function public.chess_pending_invites()
returns jsonb language sql security definer set search_path='' as $$
 select coalesce(jsonb_agg(
   jsonb_build_object('invite_id',i.id,'room_id',i.room_id,'from_username',coalesce(p.username,'Guest'))
   order by i.created_at desc
 ),'[]'::jsonb)
 from public.chess_invites i
 left join public.chess_profiles p on p.user_id=i.sender_id
 where i.recipient_id=auth.uid() and i.status='pending'
 and exists(select 1 from public.chess_rooms r where r.id=i.room_id and r.black_id is null and r.status='active');
$$;

create or replace function public.chess_accept_invite(invite_id uuid)
returns text language plpgsql security definer set search_path='' as $$
declare i public.chess_invites; r public.chess_rooms;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into i from public.chess_invites where id=invite_id for update;
 if not found or i.recipient_id<>auth.uid() or i.status<>'pending' then raise exception 'Invite unavailable'; end if;
 select * into r from public.chess_rooms where id=i.room_id for update;
 if not found or r.black_id is not null or r.status<>'active' then raise exception 'Room is no longer available'; end if;
 update public.chess_rooms set black_id=auth.uid(),revision=revision+1 where id=r.id;
 update public.chess_invites set status='accepted' where id=i.id;
 return r.id;
end $$;

create or replace function public.chess_move(room_code text,expected_revision integer,move_data jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare r public.chess_rooms;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into r from public.chess_rooms where id=upper(room_code) for update;
 if not found or r.black_id is null or r.status<>'active' then raise exception 'Room not ready'; end if;
 if r.revision<>expected_revision then raise exception 'Position changed. Try again.'; end if;
 if auth.uid() is distinct from (
   case when jsonb_array_length(r.moves)%2=0 then r.white_id else r.black_id end
 ) then raise exception 'Not your turn'; end if;
 if jsonb_typeof(move_data)<>'object'
   or coalesce(move_data->>'from','') !~ '^[a-h][1-8]$'
   or coalesce(move_data->>'to','') !~ '^[a-h][1-8]$'
   or coalesce(move_data->>'promotion','q') !~ '^[qrbn]$'
   or length(move_data::text)>100 then raise exception 'Invalid move format'; end if;
 if jsonb_array_length(r.moves)>=1000 then raise exception 'Move limit reached'; end if;
 update public.chess_rooms set moves=moves||jsonb_build_array(move_data),revision=revision+1 where id=r.id;
end $$;

create or replace function public.chess_resign(room_code text)
returns void language plpgsql security definer set search_path='' as $$
declare r public.chess_rooms;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into r from public.chess_rooms where id=upper(room_code) for update;
 if not found or r.status<>'active' or r.black_id is null then raise exception 'Game not active'; end if;
 if auth.uid() not in (r.white_id,r.black_id) then raise exception 'Not a player'; end if;
 update public.chess_rooms set status='resigned',
 winner=case when r.white_id=auth.uid() then 'b' else 'w' end,
 revision=revision+1 where id=r.id;
end $$;

revoke all on function public.chess_create(),public.chess_join(text),public.chess_move(text,integer,jsonb),
public.chess_set_username(text),public.chess_matchmake(),public.chess_send_invite(text),
public.chess_pending_invites(),public.chess_accept_invite(uuid),public.chess_resign(text) from public,anon;
grant execute on function public.chess_create(),public.chess_join(text),public.chess_move(text,integer,jsonb),
public.chess_set_username(text),public.chess_matchmake(),public.chess_send_invite(text),
public.chess_pending_invites(),public.chess_accept_invite(uuid),public.chess_resign(text) to authenticated;

-- Supabase Realtime broadcast of room updates.
do $$
begin
 if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chess_rooms') then
   alter publication supabase_realtime add table public.chess_rooms;
 end if;
end $$;
