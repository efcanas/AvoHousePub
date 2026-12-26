create table public.ahtv_pl_live (
 id smallint primary key check (id=1),
 revision uuid not null,
 tracks jsonb not null check(jsonb_typeof(tracks)='array' and jsonb_array_length(tracks)<=5),
 seen_at timestamptz not null,
 skip_token uuid,
 requested_at timestamptz,
 last_done uuid
);
alter table public.ahtv_pl_live enable row level security;
revoke all on public.ahtv_pl_live from public, anon, authenticated, service_role;
grant select,insert,update on public.ahtv_pl_live to service_role;
grant select,update(skip_token,requested_at) on public.ahtv_pl_live to authenticated;
create policy pl_admin_read on public.ahtv_pl_live for select to authenticated
 using (exists(select 1 from public.admin_users where user_id=(select auth.uid())));
create policy pl_admin_skip on public.ahtv_pl_live for update to authenticated
 using (exists(select 1 from public.admin_users where user_id=(select auth.uid()))
   and seen_at>now()-interval '35 seconds' and skip_token is null)
 with check (skip_token is not null and requested_at is not null and requested_at between now()-interval '2 seconds' and now()
   and tracks @> jsonb_build_array(jsonb_build_object('token',skip_token)));

create function public.ahtv_pl_sync(p_revision uuid,p_tracks jsonb,p_done uuid default null)
 returns jsonb language plpgsql security invoker set search_path='' as $$
declare v public.ahtv_pl_live%rowtype;
begin
 select * into v from public.ahtv_pl_live where id=1 for update;
 if not found then
   insert into public.ahtv_pl_live(id,revision,tracks,seen_at,last_done) values(1,p_revision,p_tracks,now(),p_done);
   return '{}'::jsonb;
 end if;
 if v.revision<>p_revision or v.requested_at < now()-interval '12 seconds' or (p_done is not null and p_done is distinct from v.last_done) then
   update public.ahtv_pl_live set revision=p_revision,tracks=p_tracks,seen_at=now(),
     skip_token=null,requested_at=null,last_done=coalesce(p_done,last_done) where id=1;
   return '{}'::jsonb;
 end if;
 if v.seen_at<now()-interval '12 seconds' then
   update public.ahtv_pl_live set seen_at=now() where id=1;
 end if;
 return jsonb_build_object('token',v.skip_token);
end $$;
revoke all on function public.ahtv_pl_sync(uuid,jsonb,uuid) from public,anon,authenticated;
grant execute on function public.ahtv_pl_sync(uuid,jsonb,uuid) to service_role;

create function public.ahtv_pl_estado() returns jsonb
 language sql stable security invoker set search_path='' as $$
 select jsonb_build_object('revision',revision,'tracks',tracks,'live',seen_at>now()-interval '35 seconds',
    'skip',skip_token,'done',last_done) from public.ahtv_pl_live where id=1
$$;
create function public.ahtv_pl_omitir(p_revision uuid,p_token uuid) returns boolean
 language plpgsql security invoker set search_path='' as $$
begin
 update public.ahtv_pl_live set skip_token=p_token,requested_at=now()
 where id=1 and revision=p_revision and skip_token is null and seen_at>now()-interval '35 seconds'
 and tracks @> jsonb_build_array(jsonb_build_object('token',p_token));
 return found;
end $$;
revoke all on function public.ahtv_pl_estado(),public.ahtv_pl_omitir(uuid,uuid) from public,anon;
grant execute on function public.ahtv_pl_estado(),public.ahtv_pl_omitir(uuid,uuid) to authenticated;
notify pgrst,'reload schema';