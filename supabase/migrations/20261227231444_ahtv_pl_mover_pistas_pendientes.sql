-- Mantener separadas las órdenes de movimiento y de omisión.
alter table public.ahtv_pl_live
  add column move_from uuid,
  add column move_to uuid,
  add constraint pl_one_action check (
    (move_from is null and move_to is null) or
    (skip_token is null and move_from is not null and move_to is not null and move_from<>move_to)
  );
grant update(move_from,move_to) on public.ahtv_pl_live to authenticated;

alter policy pl_admin_skip on public.ahtv_pl_live
 using (exists(select 1 from public.admin_users where user_id=(select auth.uid()))
   and seen_at>now()-interval '35 seconds' and skip_token is null and move_from is null)
 with check (requested_at is not null and requested_at between now()-interval '2 seconds' and now()
   and ((skip_token is not null and tracks @> jsonb_build_array(jsonb_build_object('token',skip_token)))
   or (move_from is not null and move_to is not null and move_from<>move_to
     and tracks @> jsonb_build_array(jsonb_build_object('token',move_from,'movable',true),
                                    jsonb_build_object('token',move_to,'movable',true)))));

create function public.ahtv_pl_mover(p_revision uuid,p_token uuid,p_destino uuid) returns boolean
 language plpgsql security invoker set search_path='' as $$
begin
 update public.ahtv_pl_live set move_from=p_token,move_to=p_destino,requested_at=now()
 where id=1 and revision=p_revision and seen_at>now()-interval '35 seconds'
 and skip_token is null and move_from is null and p_token<>p_destino
 and tracks @> jsonb_build_array(jsonb_build_object('token',p_token,'movable',true),
                                 jsonb_build_object('token',p_destino,'movable',true));
 return found;
end $$;
revoke all on function public.ahtv_pl_mover(uuid,uuid,uuid) from public,anon;
grant execute on function public.ahtv_pl_mover(uuid,uuid,uuid) to authenticated;

create or replace function public.ahtv_pl_sync(p_revision uuid,p_tracks jsonb,p_done uuid default null)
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
     skip_token=null,move_from=null,move_to=null,requested_at=null,last_done=coalesce(p_done,last_done) where id=1;
   return '{}'::jsonb;
 end if;
 if v.seen_at<now()-interval '12 seconds' then
   update public.ahtv_pl_live set seen_at=now() where id=1;
 end if;
 return jsonb_build_object('token',v.skip_token,'move_from',v.move_from,'move_to',v.move_to);
end $$;
revoke all on function public.ahtv_pl_sync(uuid,jsonb,uuid) from public,anon,authenticated;
grant execute on function public.ahtv_pl_sync(uuid,jsonb,uuid) to service_role;

create or replace function public.ahtv_pl_estado() returns jsonb
 language sql stable security invoker set search_path='' as $$
 select jsonb_build_object('revision',revision,'tracks',tracks,'live',seen_at>now()-interval '35 seconds',
    'skip',skip_token,'moving',move_from,'done',last_done) from public.ahtv_pl_live where id=1
$$;
notify pgrst,'reload schema';
