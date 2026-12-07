-- CANDIDATO: no ejecutar en producción hasta validar puente, interfaz y pruebas.
-- Base: esquema AHtv auditado 2026-12-06. Funciones existentes preservadas salvo ramas de karaoke.
BEGIN;
SET LOCAL lock_timeout='1500ms'; SET LOCAL statement_timeout='10s';
-- El sincronizador vigente recorre Música de forma recursiva. Clasificar por ruta
-- impide que una sincronización antigua sobrescriba el tipo de la pista.
ALTER TABLE public.songs ADD COLUMN catalog_kind text GENERATED ALWAYS AS
  (CASE WHEN split_part(file_path,'/',1)='Música' AND lower(split_part(file_path,'/',2))='karaoke'
        AND split_part(file_path,'/',3)<>'' THEN 'karaoke' ELSE 'music' END) STORED;
ALTER TABLE public.ahtv_settings ADD COLUMN karaoke_enabled boolean NOT NULL DEFAULT false;
ALTER TABLE public.requests ADD COLUMN karaoke_expires_at timestamptz, ADD COLUMN karaoke_confirmed_at timestamptz;
-- Historial y estado actual distinguibles de la música habitual.
ALTER TABLE public.ahtv_now_playing DROP CONSTRAINT ahtv_now_playing_source_check;
ALTER TABLE public.ahtv_now_playing ADD CONSTRAINT ahtv_now_playing_source_check CHECK (source IN ('Playlist','Request','Promo','None','Karaoke'));
ALTER TABLE public.playback_history DROP CONSTRAINT playback_history_source_check;
ALTER TABLE public.playback_history ADD CONSTRAINT playback_history_source_check CHECK (source IN ('Playlist','Request','Karaoke'));
ALTER TABLE public.requests DROP CONSTRAINT requests_status_check;
ALTER TABLE public.requests ADD CONSTRAINT requests_status_check CHECK (status IN ('pending','accepted','playing','played','rejected','merged','authorized','expired','cancelled'));
CREATE INDEX requests_karaoke_expiration_idx ON public.requests(karaoke_expires_at) WHERE status='authorized';
CREATE INDEX requests_karaoke_confirmation_idx ON public.requests(karaoke_confirmed_at,id) WHERE status='accepted' AND karaoke_confirmed_at IS NOT NULL;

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
CREATE OR REPLACE FUNCTION public.ahtv_unificar_solicitud()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_existing_id uuid;
  v_mode text;
  v_is_admin boolean := false;
begin
  if auth.uid() is not null then
    select exists(
      select 1
      from public.admin_users au
      where au.user_id = auth.uid()
    ) into v_is_admin;
  end if;

  if exists (select 1 from public.songs where id=NEW.song_id and catalog_kind='karaoke') then
    return NEW;
  end if;

  if v_is_admin then
    return NEW;
  end if;

  perform pg_advisory_xact_lock(
    hashtext('ahtv:song:' || NEW.song_id::text)
  );

  select r.id
    into v_existing_id
  from public.requests r
  where r.id <> NEW.id
    and r.song_id = NEW.song_id
    and r.status in ('pending', 'accepted', 'playing')
  order by
    case when r.status = 'playing' then 0 else 1 end,
    r.queue_position nulls last,
    r.accepted_at nulls last,
    r.requested_at nulls last,
    r.id
  limit 1;

  if v_existing_id is not null then
    update public.requests
       set status = 'merged',
           merged_into = v_existing_id,
           queue_position = null,
           accepted_at = null,
           started_at = null,
           played_at = null,
           rejected_at = null
     where id = NEW.id;

    return NEW;
  end if;

  select request_mode
    into v_mode
  from public.ahtv_settings
  where id = 1;

  if coalesce(v_mode, 'automatico') = 'automatico' then
    update public.requests
       set status = 'accepted',
           accepted_at = now(),
           merged_into = null
     where id = NEW.id;
  end if;

  return NEW;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.ahtv_establecer_modo_solicitudes(p_modo text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_modo text := lower(trim(coalesce(p_modo, '')));
BEGIN
    IF auth.uid() IS NULL
       OR NOT EXISTS (
          SELECT 1
          FROM public.admin_users au
          WHERE au.user_id = auth.uid()
       ) THEN
        RAISE EXCEPTION 'No tienes permisos de administración.'
          USING ERRCODE = '42501';
    END IF;

    IF v_modo NOT IN ('automatico', 'manual') THEN
        RAISE EXCEPTION 'Modo no válido. Use automatico o manual.';
    END IF;

    UPDATE public.ahtv_settings
       SET request_mode = v_modo,
           updated_at = pg_catalog.now()
     WHERE id = 1;

    IF v_modo = 'automatico' THEN
        UPDATE public.requests
           SET status = 'accepted',
               accepted_at = COALESCE(accepted_at, pg_catalog.now()),
               merged_into = NULL
         WHERE status = 'pending'
           AND EXISTS (SELECT 1 FROM public.songs s WHERE s.id=requests.song_id AND s.catalog_kind='music');
    END IF;

    RETURN v_modo;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.ahtv_admin_queue_song(p_song_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_admin uuid;
  v_song public.songs%rowtype;
  v_request public.requests%rowtype;
begin
  v_admin := auth.uid();

  if v_admin is null
     or not exists (
       select 1
       from public.admin_users au
       where au.user_id = v_admin
     )
  then
    raise exception 'No autorizado.';
  end if;

  select *
    into v_song
  from public.songs
  where id = p_song_id
    and active = true;

  if not found then
    raise exception 'La canción no existe o está inactiva.';
  end if;

  IF v_song.catalog_kind = 'karaoke' THEN
    RAISE EXCEPTION 'El karaoke requiere solicitud y confirmación del cantante.';
  END IF;

  insert into public.requests(
    song_id,
    client_token,
    status,
    user_id,
    username_snapshot
  )
  values(
    v_song.id,
    'admin:' || gen_random_uuid()::text,
    'accepted',
    v_admin,
    'Administrador'
  )
  returning * into v_request;

  return jsonb_build_object(
    'ok', true,
    'request_id', v_request.id,
    'song_id', v_song.id,
    'artist', v_song.artist,
    'title', v_song.title,
    'status', v_request.status,
    'queue_position', v_request.queue_position
  );
end;
$function$
;
CREATE OR REPLACE FUNCTION private.notify_ah_manual_song_request()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_status text;
  v_request_mode text;
  v_requests_enabled boolean;
  v_artist text;
  v_title text;
  v_username text;
  v_is_admin boolean := false;
begin
  select
    r.status,
    coalesce(s.request_mode, 'automatico'),
    coalesce(s.requests_enabled, false),
    song.artist,
    song.title,
    r.username_snapshot,
    exists (
      select 1
      from public.admin_users au
      where au.user_id = r.user_id
    )
  into
    v_status,
    v_request_mode,
    v_requests_enabled,
    v_artist,
    v_title,
    v_username,
    v_is_admin
  from public.requests r
  join public.ahtv_settings s on s.id = 1
  left join public.songs song on song.id = r.song_id
  where r.id = new.id;

  if not found
     or v_status <> 'pending'
     or (v_request_mode <> 'manual' and not exists (select 1 from public.songs where id=NEW.song_id and catalog_kind='karaoke'))
     or not v_requests_enabled
     or v_is_admin then
    return new;
  end if;

  perform private.dispatch_ah_admin_push(
    'manual_song_request',
    CASE WHEN EXISTS (SELECT 1 FROM public.songs WHERE id=NEW.song_id AND catalog_kind='karaoke') THEN 'Solicitud de karaoke pendiente' ELSE 'Solicitud musical pendiente' END,
    coalesce(v_artist, 'Artista desconocido') || ' — ' ||
      coalesce(v_title, 'Canción sin título') ||
      case
        when nullif(btrim(v_username), '') is not null
          then ' · @' || btrim(v_username)
        else ''
      end ||
      '. Revisa si aprobarla o rechazarla.',
    '/ahtv/admin/index.html#pendingRequestsCard',
    'ah-request-' || left(new.id::text, 24)
  );

  return new;
exception
  when others then
    raise warning 'AHP manual song request notification trigger failed (SQLSTATE %).', SQLSTATE;
    return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.ahtv_historial_rechazo()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_artist text;
    v_title text;
BEGIN
    IF NEW.status = 'rejected'
       AND COALESCE(OLD.status, '') <> 'rejected'
       AND NEW.merged_into IS NULL THEN

        SELECT s.artist, s.title
        INTO v_artist, v_title
        FROM public.songs s
        WHERE s.id = NEW.song_id;

        IF v_artist IS NOT NULL AND v_title IS NOT NULL THEN
            IF NOT EXISTS (
                SELECT 1
                FROM public.playback_history h
                WHERE h.request_id = NEW.id
            ) THEN
                INSERT INTO public.playback_history (
                    song_id,
                    request_id,
                    artist,
                    title,
                    source,
                    played_at,
                    outcome
                )
                VALUES (
                    NEW.song_id,
                    NEW.id,
                    v_artist,
                    v_title,
                    CASE WHEN EXISTS (SELECT 1 FROM public.songs WHERE id=NEW.song_id AND catalog_kind='karaoke') THEN 'Karaoke' ELSE 'Request' END,
                    COALESCE(NEW.rejected_at, now()),
                    'rejected'
                );
            END IF;
        END IF;
    END IF;

    RETURN NEW;
END;
$function$
;

-- Guardar el orden de confirmación y prohibir aprobación directa como música.
CREATE FUNCTION public.ahtv_karaoke_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = '' AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.songs WHERE id IN (OLD.song_id,NEW.song_id) AND catalog_kind='karaoke') THEN RETURN NEW; END IF;
 IF NEW.song_id IS DISTINCT FROM OLD.song_id OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
   RAISE EXCEPTION 'No se puede cambiar el cantante o la pista.';
 END IF;
 IF NEW.status IS DISTINCT FROM OLD.status THEN
   IF OLD.status='pending' AND NEW.status='authorized' THEN
      IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.admin_users WHERE user_id=auth.uid()) THEN RAISE EXCEPTION 'No autorizado' USING ERRCODE='42501'; END IF;
      NEW.karaoke_expires_at := clock_timestamp() + interval '60 seconds';
      NEW.karaoke_confirmed_at := NULL; NEW.queue_position := NULL;
   ELSIF OLD.status='authorized' AND NEW.status='accepted' AND OLD.karaoke_expires_at > clock_timestamp() THEN
      IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM OLD.user_id THEN RAISE EXCEPTION 'Solo el cantante puede confirmar' USING ERRCODE='42501'; END IF;
      NEW.karaoke_confirmed_at := clock_timestamp(); NEW.accepted_at := NEW.karaoke_confirmed_at;
   ELSIF (OLD.status='authorized' AND NEW.status='expired' AND OLD.karaoke_expires_at <= clock_timestamp())
      OR (OLD.status IN ('pending','authorized','accepted') AND NEW.status IN ('cancelled','rejected'))
      OR (OLD.status='accepted' AND NEW.status='playing' AND OLD.karaoke_confirmed_at IS NOT NULL)
      OR (OLD.status='playing' AND NEW.status IN ('played','rejected'))
      OR (OLD.status='playing' AND NEW.status='accepted' AND OLD.karaoke_confirmed_at IS NOT NULL AND (auth.role()='service_role' OR current_setting('role',true)='service_role')) THEN
      NULL;
   ELSE RAISE EXCEPTION 'Transición de karaoke no permitida: % → %', OLD.status, NEW.status;
   END IF;
 ELSIF NEW.karaoke_expires_at IS DISTINCT FROM OLD.karaoke_expires_at OR NEW.karaoke_confirmed_at IS DISTINCT FROM OLD.karaoke_confirmed_at THEN
   RAISE EXCEPTION 'No se puede alterar el plazo o la confirmación.';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER ahtv_karaoke_guard_trigger BEFORE UPDATE ON public.requests FOR EACH ROW EXECUTE FUNCTION public.ahtv_karaoke_guard();

-- RPC para administrar; funciones privilegiadas limitadas por identidad real y permisos.
CREATE FUNCTION public.ahtv_karaoke_set_enabled(p_enabled boolean) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.admin_users WHERE user_id=auth.uid()) THEN RAISE EXCEPTION 'No autorizado' USING ERRCODE='42501'; END IF;
 UPDATE public.ahtv_settings SET karaoke_enabled=p_enabled, updated_at=clock_timestamp() WHERE id=1;
 RETURN p_enabled;
END $$;
CREATE FUNCTION public.ahtv_karaoke_authorize(p_request_id uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.admin_users WHERE user_id=auth.uid()) THEN RAISE EXCEPTION 'No autorizado' USING ERRCODE='42501'; END IF;
 UPDATE public.requests r SET status='authorized' WHERE r.id=p_request_id AND r.status='pending'
 AND EXISTS(SELECT 1 FROM public.songs s WHERE s.id=r.song_id AND s.catalog_kind='karaoke');
 RETURN FOUND;
END $$;
CREATE FUNCTION public.ahtv_karaoke_respond(p_request_id uuid,p_ready boolean) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'No autorizado' USING ERRCODE='42501'; END IF;
 IF p_ready THEN
   UPDATE public.requests r SET status='accepted' WHERE r.id=p_request_id AND r.user_id=auth.uid() AND r.status='authorized' AND r.karaoke_expires_at > clock_timestamp()
   AND EXISTS(SELECT 1 FROM public.songs s WHERE s.id=r.song_id AND s.catalog_kind='karaoke');
 ELSE
   UPDATE public.requests r SET status='cancelled',queue_position=NULL WHERE r.id=p_request_id AND r.user_id=auth.uid() AND r.status IN ('pending','authorized','accepted')
   AND EXISTS(SELECT 1 FROM public.songs s WHERE s.id=r.song_id AND s.catalog_kind='karaoke');
 END IF;
 RETURN FOUND;
END $$;
-- Toma atómica en la frontera entre canciones. El identificador temporal
-- permite verificar/reintentar una respuesta perdida sin reservar otra pista.
CREATE FUNCTION public.ahtv_karaoke_claim(p_started_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE v_id uuid; v_result jsonb;
BEGIN
 IF p_started_at IS NULL THEN RAISE EXCEPTION 'Falta identificador de toma'; END IF;
 PERFORM pg_advisory_xact_lock(847262);
 SELECT r.id INTO v_id FROM public.requests r
 JOIN public.songs s ON s.id=r.song_id
 WHERE r.status='playing' AND r.started_at=p_started_at
 AND s.catalog_kind='karaoke' AND r.karaoke_confirmed_at IS NOT NULL
 LIMIT 1;
 IF v_id IS NULL THEN
   SELECT r.id INTO v_id FROM public.requests r
   JOIN public.songs s ON s.id=r.song_id
   WHERE r.status='accepted' AND r.karaoke_confirmed_at IS NOT NULL
   AND s.catalog_kind='karaoke'
   ORDER BY r.karaoke_confirmed_at,r.id LIMIT 1 FOR UPDATE OF r;
   IF v_id IS NULL THEN RETURN NULL; END IF;
   UPDATE public.requests SET status='playing',started_at=p_started_at WHERE id=v_id AND status='accepted';
   IF NOT FOUND THEN RETURN NULL; END IF;
 END IF;
 SELECT jsonb_build_object('request',to_jsonb(r),'song',to_jsonb(s))
 INTO v_result FROM public.requests r JOIN public.songs s ON s.id=r.song_id WHERE r.id=v_id;
 RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.ahtv_karaoke_claim(timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_karaoke_claim(timestamptz) TO service_role;
-- El puente ejecutará este barrido incluso si el cliente cierra AHP.
CREATE FUNCTION public.ahtv_karaoke_expire() RETURNS integer LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE n integer;
BEGIN
 UPDATE public.requests SET status='expired',queue_position=NULL WHERE status='authorized' AND karaoke_expires_at <= clock_timestamp();
 GET DIAGNOSTICS n=ROW_COUNT; RETURN n;
END $$;
-- El trabajador de fondo hace una sola consulta: expira y anuncia si debe
-- consultarse la cola de karaoke al finalizar el vídeo actual.
CREATE FUNCTION public.ahtv_karaoke_tick() RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 PERFORM public.ahtv_karaoke_expire();
 RETURN EXISTS(SELECT 1 FROM public.ahtv_settings WHERE id=1 AND karaoke_enabled)
 OR EXISTS(SELECT 1 FROM public.requests r JOIN public.songs s ON s.id=r.song_id
 WHERE s.catalog_kind='karaoke' AND (r.status='authorized' OR (r.status='accepted' AND r.karaoke_confirmed_at IS NOT NULL)));
END $$;
REVOKE ALL ON FUNCTION public.ahtv_karaoke_tick() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_karaoke_tick() TO service_role;
-- Nuevo RPC en lugar de alterar el contrato que usa la versión de producción.
CREATE FUNCTION public.ahtv_mis_solicitudes_v2() RETURNS TABLE(request_id uuid,song_id uuid,artist text,title text,catalog_kind text,status text,remaining_seconds integer) LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'No autorizado' USING ERRCODE='42501'; END IF;
 UPDATE public.requests r SET status='expired',queue_position=NULL WHERE r.user_id=auth.uid() AND r.status='authorized' AND r.karaoke_expires_at <= clock_timestamp();
 RETURN QUERY SELECT r.id,s.id,s.artist,s.title,s.catalog_kind,r.status,
 CASE WHEN r.status='authorized' THEN greatest(0,ceil(extract(epoch from (r.karaoke_expires_at-clock_timestamp())))::integer) ELSE NULL END
 FROM public.requests r JOIN public.songs s ON s.id=r.song_id
 WHERE r.user_id=auth.uid() AND r.status IN ('pending','authorized','accepted','playing','merged')
 ORDER BY CASE WHEN r.status='playing' THEN 0 ELSE 1 END,r.queue_position NULLS LAST,r.requested_at,r.id;
END $$;
REVOKE ALL ON FUNCTION public.ahtv_karaoke_guard(),public.ahtv_karaoke_set_enabled(boolean),public.ahtv_karaoke_authorize(uuid),public.ahtv_karaoke_respond(uuid,boolean),public.ahtv_karaoke_expire(),public.ahtv_mis_solicitudes_v2() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_karaoke_set_enabled(boolean),public.ahtv_karaoke_authorize(uuid),public.ahtv_karaoke_respond(uuid,boolean),public.ahtv_mis_solicitudes_v2() TO authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_karaoke_expire() TO service_role;
COMMIT;
