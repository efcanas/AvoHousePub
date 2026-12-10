CREATE OR REPLACE FUNCTION public.ahtv_validar_solicitud()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_active_count integer;
  v_existing_user_id uuid;
  v_recent_exists boolean;
  v_username text;
  v_is_admin boolean := false;
begin
  if auth.uid() is not null then
    select exists(
      select 1
      from public.admin_users au
      where au.user_id = auth.uid()
    ) into v_is_admin;
  end if;

  IF EXISTS (SELECT 1 FROM public.songs s WHERE s.id = NEW.song_id AND s.catalog_kind = 'karaoke') THEN
    IF NOT EXISTS (SELECT 1 FROM public.songs s WHERE s.id=NEW.song_id AND s.active) THEN RAISE EXCEPTION 'La pista de karaoke no está disponible.'; END IF;
    -- La administración puede poner una interpretación lista directamente en cola.
    IF v_is_admin AND NEW.user_id = auth.uid()
       AND NEW.client_token LIKE 'admin-karaoke:%' AND NEW.status = 'accepted' THEN
      IF NOT EXISTS (SELECT 1 FROM public.ahtv_settings WHERE id=1 AND karaoke_enabled) THEN
        RAISE EXCEPTION 'El karaoke no está habilitado.';
      END IF;
      NEW.username_snapshot := left(btrim(coalesce(NEW.username_snapshot,'')),80);
      NEW.karaoke_expires_at := NULL;
      NEW.karaoke_confirmed_at := clock_timestamp();
      NEW.accepted_at := NEW.karaoke_confirmed_at;
      RETURN NEW;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.ahtv_settings WHERE id=1 AND karaoke_enabled AND requests_enabled) THEN
      RAISE EXCEPTION 'El karaoke no está habilitado.';
    END IF;
    IF NEW.status <> 'pending' OR NEW.karaoke_expires_at IS NOT NULL OR NEW.karaoke_confirmed_at IS NOT NULL THEN
      RAISE EXCEPTION 'La solicitud de karaoke debe comenzar pendiente.';
    END IF;
  END IF;

  -- Las acciones administrativas mantienen su bypass existente.
  if v_is_admin then
    return NEW;
  end if;

  if auth.uid() is null or NEW.user_id is null or NEW.user_id <> auth.uid() then
    raise exception 'Debes iniciar sesión para solicitar música.'
      using errcode = 'P0001';
  end if;

  select p.username
    into v_username
  from public.profiles p
  where p.id = NEW.user_id;

  if v_username is null then
    raise exception 'No fue posible cargar tu nickname.'
      using errcode = 'P0001';
  end if;

  NEW.username_snapshot := v_username;

  if not public.ahtv_solicitudes_habilitadas() then
    raise exception 'Las solicitudes están cerradas en este momento.'
      using errcode = 'P0001';
  end if;

  if not public.ahtv_tiene_acceso_vigente(NEW.user_id) then
    raise exception 'Para solicitar música, valida la clave vigente que aparece en AvoHouse.'
      using errcode = 'P0001';
  end if;

  perform pg_advisory_xact_lock(
    hashtext('ahtv:user:' || NEW.user_id::text)
  );

  select count(*)
    into v_active_count
  from public.requests r
  where r.user_id = NEW.user_id
    and (r.status in ('pending', 'accepted', 'playing', 'merged') or (r.status = 'authorized' and r.karaoke_expires_at > clock_timestamp()));

  if v_active_count >= 2 then
    raise exception 'Ya tienes 2 solicitudes activas. Espera a que una se reproduzca antes de pedir otra.'
      using errcode = 'P0001';
  end if;

  select r.id
    into v_existing_user_id
  from public.requests r
  where r.user_id = NEW.user_id
    and r.song_id = NEW.song_id
    and (r.status in ('pending', 'accepted', 'playing', 'merged') or (r.status = 'authorized' and r.karaoke_expires_at > clock_timestamp()))
  order by r.requested_at nulls last, r.id
  limit 1;

  if v_existing_user_id is not null then
    raise exception 'Esta canción ya está en tus solicitudes.'
      using errcode = 'P0001';
  end if;

  select exists (
    select 1
    from public.requests r
    where r.user_id = NEW.user_id
      and r.song_id = NEW.song_id
      and r.status in ('played', 'rejected')
      and coalesce(r.played_at, r.rejected_at, r.requested_at)
          >= now() - interval '1 hour'
  )
  into v_recent_exists;

  if v_recent_exists then
    raise exception 'Esta canción fue escuchada recientemente. Podrás pedirla de nuevo más adelante.'
      using errcode = 'P0001';
  end if;

  return NEW;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.ahtv_admin_queue_karaoke(p_song_id uuid, p_singer text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_admin uuid := auth.uid(); v_song public.songs%rowtype; v_request public.requests%rowtype;
BEGIN
  IF v_admin IS NULL OR NOT EXISTS (SELECT 1 FROM public.admin_users WHERE user_id=v_admin) THEN
    RAISE EXCEPTION 'No autorizado.' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_song FROM public.songs WHERE id=p_song_id AND active AND catalog_kind='karaoke';
  IF NOT FOUND THEN RAISE EXCEPTION 'La pista de karaoke no existe o está inactiva.'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ahtv_settings WHERE id=1 AND karaoke_enabled) THEN
    RAISE EXCEPTION 'El karaoke no está habilitado.';
  END IF;
  IF char_length(btrim(coalesce(p_singer,'')))>80 THEN
    RAISE EXCEPTION 'El nombre del intérprete admite máximo 80 caracteres.';
  END IF;
  INSERT INTO public.requests(song_id,client_token,status,user_id,username_snapshot)
  VALUES(v_song.id,'admin-karaoke:'||gen_random_uuid()::text,'accepted',v_admin,btrim(coalesce(p_singer,'')))
  RETURNING * INTO v_request;
  RETURN jsonb_build_object('ok',true,'request_id',v_request.id,'song_id',v_song.id,
    'artist',v_song.artist,'title',v_song.title,'status',v_request.status,
    'queue_position',v_request.queue_position,'karaoke_confirmed_at',v_request.karaoke_confirmed_at);
END;
$function$;
REVOKE ALL ON FUNCTION public.ahtv_admin_queue_karaoke(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_admin_queue_karaoke(uuid,text) TO authenticated;
