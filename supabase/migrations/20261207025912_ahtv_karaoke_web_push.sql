SET LOCAL lock_timeout='2s';
CREATE TABLE public.ahtv_karaoke_push_subscriptions (
 endpoint text PRIMARY KEY CHECK (char_length(endpoint) BETWEEN 1 AND 2048),
 user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
 session_id uuid NOT NULL REFERENCES auth.sessions(id) ON DELETE CASCADE,
 p256dh text NOT NULL CHECK (char_length(p256dh) BETWEEN 1 AND 256),
 auth text NOT NULL CHECK (char_length(auth) BETWEEN 1 AND 128),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ahtv_karaoke_push_user_idx ON public.ahtv_karaoke_push_subscriptions(user_id);
CREATE INDEX ahtv_karaoke_push_session_idx ON public.ahtv_karaoke_push_subscriptions(session_id);
ALTER TABLE public.ahtv_karaoke_push_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ahtv_karaoke_push_subscriptions FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.ahtv_karaoke_push_subscriptions TO service_role;

CREATE FUNCTION public.ahtv_karaoke_push_session_valid(p_user_id uuid,p_session_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $f$
 SELECT EXISTS(SELECT 1 FROM auth.sessions s WHERE s.id=p_session_id AND s.user_id=p_user_id AND (s.not_after IS NULL OR s.not_after>now()));
$f$;
CREATE FUNCTION public.ahtv_karaoke_push_targets(p_request_id uuid)
RETURNS TABLE(endpoint text,p256dh text,auth text,session_id uuid,artist text,title text,expires_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $f$
 SELECT p.endpoint,p.p256dh,p.auth,p.session_id,s.artist,s.title,r.karaoke_expires_at
 FROM public.requests r JOIN public.songs s ON s.id=r.song_id
 JOIN public.ahtv_karaoke_push_subscriptions p ON p.user_id=r.user_id
 JOIN auth.sessions a ON a.id=p.session_id AND a.user_id=p.user_id
 WHERE r.id=p_request_id AND r.status='authorized' AND s.catalog_kind='karaoke'
 AND r.karaoke_expires_at>now() AND (a.not_after IS NULL OR a.not_after>now());
$f$;
REVOKE ALL ON FUNCTION public.ahtv_karaoke_push_session_valid(uuid,uuid),public.ahtv_karaoke_push_targets(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ahtv_karaoke_push_session_valid(uuid,uuid),public.ahtv_karaoke_push_targets(uuid) TO service_role;

CREATE FUNCTION private.notify_ah_karaoke_authorized()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_url text; v_secret text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.ahtv_karaoke_push_subscriptions p WHERE p.user_id=NEW.user_id) THEN RETURN NEW; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.songs s WHERE s.id=NEW.song_id AND s.catalog_kind='karaoke') THEN RETURN NEW; END IF;
 SELECT decrypted_secret INTO v_url FROM vault.decrypted_secrets WHERE name='ah_push_project_url' LIMIT 1;
 SELECT decrypted_secret INTO v_secret FROM vault.decrypted_secrets WHERE name='ah_push_webhook_secret' LIMIT 1;
 IF nullif(v_url,'') IS NULL OR nullif(v_secret,'') IS NULL THEN RETURN NEW; END IF;
 PERFORM net.http_post(url:=pg_catalog.rtrim(v_url,'/')||'/functions/v1/karaoke-push',
  headers:=jsonb_build_object('Content-Type','application/json','x-ah-push-secret',v_secret),
  body:=jsonb_build_object('action','dispatch','request_id',NEW.id),
  timeout_milliseconds:=8000);
 RETURN NEW;
EXCEPTION WHEN OTHERS THEN
 RAISE WARNING 'Karaoke Web Push dispatch failed (SQLSTATE %)',SQLSTATE;
 RETURN NEW;
END $f$;
REVOKE ALL ON FUNCTION private.notify_ah_karaoke_authorized() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER zz_ah_notify_karaoke_authorized AFTER UPDATE OF status ON public.requests
 FOR EACH ROW WHEN (OLD.status='pending' AND NEW.status='authorized')
 EXECUTE FUNCTION private.notify_ah_karaoke_authorized();
