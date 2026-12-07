"""AHtv Karaoke queue adapter; staged only, no network/OBS at import.
The V8.4.4 bridge must supply its existing Supabase client and path resolver.
"""
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlencode


def is_karaoke_path(path, music_dir):
    try:
        Path(path).resolve().relative_to((Path(music_dir) / 'Karaoke').resolve())
        return True
    except (TypeError, ValueError, OSError, RuntimeError):
        return False


def _timestamp(value):
    return datetime.fromisoformat(str(value).replace('Z', '+00:00')).astimezone(timezone.utc)


def expire(api, url, key):
    return api(url, key, 'rpc/ahtv_karaoke_expire', '', method='POST', body={})


def take_next(api, resolve_path, url, key, music_dir, excluded=()):
    """Select after the promo check, atomically claim only an accepted karaoke.
    Caller must not start the intro unless a claim is confirmed. Invalid files
    are rejected without playing. Cancellation wins if it commits first.
    """
    blocked = set(map(str, excluded))
    for _ in range(5):
        q = {
            'select': 'id,song_id,status,username_snapshot,karaoke_confirmed_at,songs!inner(id,artist,title,file_path,active,catalog_kind)',
            'status': 'eq.accepted', 'karaoke_confirmed_at': 'not.is.null',
            'songs.catalog_kind': 'eq.karaoke',
            'order': 'karaoke_confirmed_at.asc,id.asc', 'limit': '1'
        }
        if blocked:
            # Request IDs are generated UUIDs, not arbitrary filter input.
            from uuid import UUID
            q['id'] = 'not.in.(' + ','.join(str(UUID(x)) for x in sorted(blocked)) + ')'
        rows = api(url, key, 'requests', urlencode(q))
        if not rows:
            return None
        request = rows[0]
        rid = str(request['id'])
        blocked.add(rid)
        song = request['songs']
        if isinstance(song, list):
            song = song[0] if song else {}
        claim_filter = urlencode({'id': 'eq.' + rid, 'status': 'eq.accepted', 'karaoke_confirmed_at': 'not.is.null'})
        try:
            if not song.get('active') or song.get('catalog_kind') != 'karaoke':
                raise ValueError('Pista de karaoke inactiva o inválida')
            path = resolve_path(song['file_path'])
            if not is_karaoke_path(path, music_dir):
                raise ValueError('Pista fuera de Música/Karaoke')
        except (ValueError, OSError, RuntimeError, KeyError) as error:
            api(url, key, 'requests', claim_filter, method='PATCH', body={
                'status':'rejected', 'queue_position':None,
                'rejected_at':datetime.now(timezone.utc).isoformat(),
                'rejection_reason':'Pista de karaoke no disponible localmente'})
            continue
        started = datetime.now(timezone.utc).isoformat()
        payload = {'status': 'playing', 'started_at': started}
        try:
            claimed = api(url, key, 'requests', claim_filter, method='PATCH', body=payload)
        except Exception:
            # If the response was lost, verify our exact start timestamp;
            # never start a second request blindly.
            claimed = api(url, key, 'requests', urlencode({'id':'eq.'+rid,'select':'id,status,started_at'}))
            if not (claimed and claimed[0].get('status')=='playing' and claimed[0].get('started_at') and _timestamp(claimed[0]['started_at'])==_timestamp(started)):
                raise
        if not claimed:
            continue
        row = claimed[0]
        if row.get('id') != rid or row.get('status') != 'playing' or not row.get('started_at') or _timestamp(row['started_at']) != _timestamp(started):
            raise RuntimeError('No se pudo confirmar la toma de karaoke')
        return {'request':request, 'song':song, 'ruta':path, 'karaoke':True, 'started_at':started}
    return None
