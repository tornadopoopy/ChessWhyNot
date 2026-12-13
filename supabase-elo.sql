begin;
alter table public.chess_profiles add column if not exists elo integer not null default 100;
create unique index if not exists chess_profiles_username_unique on public.chess_profiles(lower(username));
create or replace function public.chess_set_username(new_name text)
returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 new_name:=trim(new_name);
 if new_name is null or new_name !~ '^[A-Za-z0-9_]{3,20}$' then raise exception 'Username must be 3-20 letters, numbers or underscores'; end if;
 insert into public.chess_profiles(user_id,username) values(auth.uid(),new_name)
 on conflict (user_id) do update set username=excluded.username,updated_at=now();
exception when unique_violation then raise exception 'That username is already taken';
end $$;
create or replace function public.chess_resign(room_code text)
returns void language plpgsql security definer set search_path='' as $$
declare r public.chess_rooms; w uuid; l uuid; wr integer; lr integer; delta integer;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 select * into r from public.chess_rooms where id=upper(room_code) for update;
 if not found or r.status<>'active' or r.black_id is null then raise exception 'Game not active'; end if;
 if auth.uid() not in (r.white_id,r.black_id) then raise exception 'Not a player'; end if;
 l:=auth.uid(); w:=case when l=r.white_id then r.black_id else r.white_id end;
 if r.mode in ('public','private') and jsonb_array_length(r.moves)>=2 then
 perform 1 from public.chess_profiles where user_id in (w,l) order by user_id for update;
 select elo into wr from public.chess_profiles where user_id=w;
 select elo into lr from public.chess_profiles where user_id=l;
 if wr is not null and lr is not null then
 delta:=round(32*(1-1/(1+power(10::numeric,(lr-wr)/400.0))))::integer;
 update public.chess_profiles set elo=case when user_id=w then elo+delta else greatest(0,elo-delta) end where user_id in (w,l);
 end if;
 end if;
 update public.chess_rooms set status='resigned',winner=case when r.white_id=l then 'b' else 'w' end,revision=revision+1 where id=r.id;
end $$;
revoke all on public.chess_profiles from anon,authenticated;
grant select on public.chess_profiles to authenticated;
revoke all on function public.chess_set_username(text),public.chess_resign(text) from public,anon;
grant execute on function public.chess_set_username(text),public.chess_resign(text) to authenticated;
commit;