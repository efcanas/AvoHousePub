SET LOCAL lock_timeout='2s';
ALTER TABLE public.ahtv_song_suggestions ADD COLUMN catalog_kind text NOT NULL DEFAULT 'music' CHECK (catalog_kind IN ('music','karaoke'));
DROP INDEX public.ahtv_song_suggestions_normalized_unique;
CREATE UNIQUE INDEX ahtv_song_suggestions_normalized_unique ON public.ahtv_song_suggestions (catalog_kind,lower(btrim(artist)),lower(btrim(title)));
CREATE OR REPLACE FUNCTION public.ahtv_sugerir_cancion_v2(p_artist text, p_title text, p_reference_url text DEFAULT NULL::text, p_kind text DEFAULT 'music')
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_username text;
  v_artist text := btrim(coalesce(p_artist, ''));
  v_title text := btrim(coalesce(p_title, ''));
  v_url text := nullif(btrim(coalesce(p_reference_url, '')), '');
  v_requests_enabled boolean := false;
  v_has_access boolean := false;
  v_suggestion_id uuid;
  v_status text;
  v_vote_count bigint := 0;
  v_recent_votes bigint := 0;
  v_created boolean := false;
begin
  if v_user_id is null then
    return jsonb_build_object('ok', false, 'message', 'Debes iniciar sesión para enviar una sugerencia.');
  end if;

  if p_kind is null or p_kind not in ('music','karaoke') then
    return jsonb_build_object('ok',false,'message','Categoría no válida.');
  end if;
  if p_kind='karaoke' and not exists(select 1 from public.ahtv_settings where id=1 and karaoke_enabled) then
    return jsonb_build_object('ok',false,'message','Las sugerencias de karaoke están cerradas.');
  end if;

  if char_length(v_artist) < 1 or char_length(v_artist) > 120
     or char_length(v_title) < 1 or char_length(v_title) > 160 then
    return jsonb_build_object('ok', false, 'message', 'Indica un artista y un título válidos.');
  end if;

  if v_url is not null and (char_length(v_url) > 500 or v_url !~* '^https?://') then
    return jsonb_build_object('ok', false, 'message', 'El enlace debe comenzar por http:// o https:// y tener máximo 500 caracteres.');
  end if;

  select p.username into v_username
  from public.profiles p
  where p.id = v_user_id;

  if v_username is null then
    return jsonb_build_object('ok', false, 'message', 'No pudimos identificar tu cuenta. Vuelve a ingresar e inténtalo nuevamente.');
  end if;

  select coalesce(s.requests_enabled, false) into v_requests_enabled
  from public.ahtv_settings s
  where s.id = 1;

  if not coalesce(v_requests_enabled, false) then
    return jsonb_build_object('ok', false, 'message', 'Las sugerencias musicales están cerradas por el momento.');
  end if;

  select exists (
    select 1
    from public.ahtv_access_grants g
    join public.ahtv_access_codes c
      on c.id = 1
     and c.generation_id = g.generation_id
    where g.user_id = v_user_id
      and g.authorized_until > now()
      and c.valid_until > now()
  ) into v_has_access;

  if not v_has_access then
    return jsonb_build_object('ok', false, 'message', 'Tu acceso al local venció. Valida la clave vigente de AHtv para sugerir canciones.');
  end if;

  if exists (
    select 1 from public.songs s
    where s.active = true and s.catalog_kind=p_kind
      and public.ahtv_normalizar_busqueda(btrim(s.artist)) = public.ahtv_normalizar_busqueda(v_artist)
      and public.ahtv_normalizar_busqueda(btrim(s.title)) = public.ahtv_normalizar_busqueda(v_title)
  ) then
    return jsonb_build_object('ok', false, 'message', 'Esa canción ya figura en la biblioteca. Búscala para solicitarla.');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('ahtv-song-suggestion-user:' || v_user_id::text)
  );
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('ahtv-song-suggestion:' || p_kind || chr(31) || public.ahtv_normalizar_busqueda(v_artist) || chr(31) || public.ahtv_normalizar_busqueda(v_title))
  );

  select s.id, s.status
    into v_suggestion_id, v_status
  from public.ahtv_song_suggestions s
  where s.catalog_kind=p_kind and public.ahtv_normalizar_busqueda(btrim(s.artist)) = public.ahtv_normalizar_busqueda(v_artist)
    and public.ahtv_normalizar_busqueda(btrim(s.title)) = public.ahtv_normalizar_busqueda(v_title)
  order by s.created_at,s.id limit 1 for update;

  if found then
    if v_status = 'rechazada' then
      return jsonb_build_object('ok', false, 'message', 'Esta canción ya fue revisada y no se aprobó para incorporar.');
    end if;

    if exists (
      select 1 from public.ahtv_song_suggestion_votes v
      where v.suggestion_id = v_suggestion_id and v.user_id = v_user_id
    ) then
      select count(*) into v_vote_count
      from public.ahtv_song_suggestion_votes v
      where v.suggestion_id = v_suggestion_id;
      return jsonb_build_object(
        'ok', true,
        'already_suggested_by_you', true,
        'status', v_status,
        'vote_count', v_vote_count,
        'message', 'Ya habías sugerido esta canción. Tu interés sigue registrado.'
      );
    end if;
  end if;

  select count(*) into v_recent_votes
  from public.ahtv_song_suggestion_votes v
  where v.user_id = v_user_id
    and v.created_at >= now() - interval '24 hours';

  if v_recent_votes >= 5 then
    return jsonb_build_object('ok', false, 'message', 'Puedes enviar hasta cinco sugerencias diferentes cada 24 horas. Inténtalo más adelante.');
  end if;

  if v_suggestion_id is null then
    insert into public.ahtv_song_suggestions (artist, title, reference_url, catalog_kind)
    values (v_artist, v_title, v_url, p_kind)
    returning id into v_suggestion_id;
    v_status := 'pendiente';
    v_created := true;
  else
    if v_status = 'archivada' then
      update public.ahtv_song_suggestions
      set status = 'pendiente',
          updated_at = now(),
          reviewed_by = null,
          reviewed_at = null
      where id = v_suggestion_id;
      v_status := 'pendiente';
    end if;
  end if;

  insert into public.ahtv_song_suggestion_votes (
    suggestion_id, user_id, username_snapshot, reference_url
  ) values (
    v_suggestion_id, v_user_id, v_username, v_url
  )
  on conflict (suggestion_id, user_id) do nothing;

  select count(*) into v_vote_count
  from public.ahtv_song_suggestion_votes v
  where v.suggestion_id = v_suggestion_id;

  return jsonb_build_object(
    'ok', true,
    'created', v_created,
    'already_suggested_by_you', false,
    'status', v_status,
    'vote_count', v_vote_count,
    'message', case
      when v_created then 'Sugerencia enviada. AHtv la revisará antes de incorporarla.'
      else 'Esta canción ya estaba en el buzón. Registramos tu interés.'
    end
  );
end;
$function$
;
CREATE OR REPLACE FUNCTION public.ahtv_admin_listar_sugerencias_cancion_v2()
 RETURNS TABLE(id uuid, artist text, title text, reference_url text, status text, admin_note text, created_at timestamp with time zone, updated_at timestamp with time zone, vote_count bigint, requester_names text[],catalog_kind text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin uuid := auth.uid();
begin
  if v_admin is null or not exists (
    select 1 from public.admin_users a where a.user_id = v_admin
  ) then
    raise exception 'No tienes permisos de administración.' using errcode = '42501';
  end if;

  return query
  select
    s.id,
    s.artist,
    s.title,
    coalesce(
      s.reference_url,
      (
        select v2.reference_url
        from public.ahtv_song_suggestion_votes v2
        where v2.suggestion_id = s.id
          and v2.reference_url is not null
        order by v2.created_at desc
        limit 1
      )
    ) as reference_url,
    s.status,
    s.admin_note,
    s.created_at,
    s.updated_at,
    count(v.id)::bigint,
    coalesce(
      array_agg(v.username_snapshot order by v.created_at)
        filter (where v.user_id is not null),
      array[]::text[]
    ), s.catalog_kind
  from public.ahtv_song_suggestions s
  left join public.ahtv_song_suggestion_votes v on v.suggestion_id = s.id
  where s.status <> 'archivada'
  group by s.id
  order by
    case s.status
      when 'pendiente' then 0
      when 'en_revision' then 1
      when 'aprobada' then 2
      when 'incorporada' then 3
      else 4
    end,
    s.created_at desc;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.ahtv_sugerir_cancion(p_artist text,p_title text,p_reference_url text DEFAULT NULL::text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=''
AS $f$ SELECT public.ahtv_sugerir_cancion_v2(p_artist,p_title,p_reference_url,'music') $f$;
REVOKE ALL ON FUNCTION public.ahtv_sugerir_cancion_v2(text,text,text,text),public.ahtv_admin_listar_sugerencias_cancion_v2() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.ahtv_sugerir_cancion_v2(text,text,text,text),public.ahtv_admin_listar_sugerencias_cancion_v2() TO authenticated,service_role;
