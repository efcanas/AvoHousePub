CREATE OR REPLACE FUNCTION public.ahtv_music_claim(p_started_at timestamptz, p_excluded uuid[] DEFAULT '{}'::uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=''
AS $f$
DECLARE v_id uuid; v_result jsonb;
BEGIN
 IF p_started_at IS NULL THEN RAISE EXCEPTION 'Falta identificador de toma'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(847261);
 SELECT r.id INTO v_id FROM public.requests r JOIN public.songs s ON s.id=r.song_id
 WHERE r.status='playing' AND r.started_at=p_started_at AND s.catalog_kind='music' LIMIT 1;
 IF v_id IS NULL THEN
   SELECT r.id INTO v_id FROM public.requests r JOIN public.songs s ON s.id=r.song_id
   WHERE r.status='accepted' AND s.catalog_kind='music'
   AND NOT (r.id=ANY(coalesce(p_excluded,'{}'::uuid[])))
   ORDER BY r.queue_position ASC NULLS LAST,r.accepted_at ASC NULLS LAST,r.id LIMIT 1 FOR UPDATE OF r;
   IF v_id IS NULL THEN RETURN jsonb_build_object('state','empty'); END IF;
   UPDATE public.requests SET status='playing',started_at=p_started_at WHERE id=v_id AND status='accepted';
   IF NOT FOUND THEN RETURN jsonb_build_object('state','empty'); END IF;
 END IF;
 SELECT jsonb_build_object('state','claimed','request',jsonb_build_object('id',r.id,'song_id',r.song_id,'status',r.status,'started_at',r.started_at,'queue_position',r.queue_position),'song',jsonb_build_object('id',s.id,'artist',s.artist,'title',s.title,'file_path',s.file_path,'active',s.active,'catalog_kind',s.catalog_kind))
 INTO v_result FROM public.requests r JOIN public.songs s ON s.id=r.song_id WHERE r.id=v_id;
 RETURN v_result;
END $f$;
REVOKE ALL ON FUNCTION public.ahtv_music_claim(timestamptz,uuid[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_music_claim(timestamptz,uuid[]) TO service_role;
CREATE OR REPLACE FUNCTION public.ahtv_cancelar_solicitud(p_request_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_old_position integer;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS (SELECT 1 FROM public.admin_users au WHERE au.user_id=auth.uid()) THEN
 RAISE EXCEPTION 'No tienes permisos de administración.' USING ERRCODE='42501';
 END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(847261);
 SELECT queue_position INTO v_old_position FROM public.requests WHERE id=p_request_id AND status='accepted' FOR UPDATE;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE public.requests SET status='rejected',rejected_at=pg_catalog.now(),
 rejection_reason='Rechazada por administración desde la cola',queue_position=NULL WHERE id=p_request_id;
 UPDATE public.requests SET queue_position=queue_position-1 WHERE status='accepted' AND queue_position IS NOT NULL AND queue_position>v_old_position;
 RETURN true;
END $f$;

