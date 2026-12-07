import ast, re

def patch(text):
    def function(name,new):
        nonlocal text
        nodes=[n for n in ast.parse(text).body if isinstance(n,ast.FunctionDef) and n.name==name]
        if len(nodes)!=1: raise RuntimeError("Función no única: "+name)
        n=nodes[0]; lines=text.splitlines(keepends=True)
        lines[n.lineno-1:n.end_lineno]=[new.strip()+"\n"]
        text="".join(lines)
    def once(a,b):
        nonlocal text
        if text.count(a)!=1: raise RuntimeError("Ancla no única: "+a[:100])
        text=text.replace(a,b,1)
    once('BUILD_TAG = "V8.5.1-KARAOKE-REPERTORIO-DINAMICO"','BUILD_TAG = "V8.5.2-PRECARGA-DINAMICA"')
    once('AHtv — PUENTE V8.5.1 (KARAOKE / REPERTORIO DINÁMICO)','AHtv — PUENTE V8.5.2 (PRECARGA DINÁMICA)')
    once('PREFETCH_SOLICITUD = None\nSOLICITUDES_EN_CURSO = set()', 'PREFETCH_SOLICITUD = {}\nMUSIC_TOMA_PENDIENTE = None\nSOLICITUDES_EN_CURSO = set()')
    function('_preparar_solicitud_siguiente', '''def _preparar_solicitud_siguiente(url, key):
    """Instantánea de toda la cola musical; ninguna solicitud se reserva aquí."""
    preparadas = {}
    excluidos = set(_ids_excluidos_prefetch())
    offset = 0
    while True:
        params = {
            "select": "id,song_id,status,accepted_at,queue_position,songs!inner(id,artist,title,file_path,active,catalog_kind)",
            "status": "eq.accepted", "songs.catalog_kind": "eq.music",
            "order": "queue_position.asc.nullslast,accepted_at.asc.nullslast,id.asc",
            "limit": "200", "offset": str(offset)
        }
        filas = supabase_request(url, key, "requests", urllib.parse.urlencode(params), timeout=2)
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta de cola inválida")
        for r in filas:
            rid = str(r["id"])
            song = r.get("songs")
            if rid in excluidos or not isinstance(song, dict) or not song.get("active"):
                continue
            try:
                ruta = ruta_de_catalogo(song.get("file_path"))
                if es_ruta_karaoke(ruta):
                    continue
            except Exception:
                continue
            preparadas[rid] = {"request": r, "song": song, "ruta": ruta}
        if len(filas) < 200:
            return preparadas
        offset += len(filas)''')
    function('_trabajador_precarga_solicitudes', '''def _trabajador_precarga_solicitudes(url, key):
    """Refresca rutas y metadatos aunque ya haya una canción preparada."""
    global PREFETCH_SOLICITUD
    while True:
        try:
            nuevas = _preparar_solicitud_siguiente(url, key)
            with PREFETCH_LOCK:
                bloqueadas = set(SOLICITUDES_EN_CURSO) | set(SOLICITUDES_PROCESADAS_LOCAL) | set(SOLICITUDES_IGNORADAS_LOCAL)
                nuevas = {rid: item for rid, item in nuevas.items() if rid not in bloqueadas}
                anterior = list(PREFETCH_SOLICITUD)
                PREFETCH_SOLICITUD = nuevas
                if list(nuevas) != anterior:
                    print(f"📥 Precarga dinámica: {len(nuevas)} solicitudes preparadas.")
        except Exception as error:
            _aviso_trabajador("precarga-cola", f"No se pudo refrescar la precarga: {error}")
        time.sleep(1.0)''')
    function('tomar_solicitud_preparada', '''def tomar_solicitud_preparada(url, key):
    """La base de datos, no la precarga, decide qué solicitud puede iniciar."""
    global MUSIC_TOMA_PENDIENTE
    if MUSIC_TOMA_PENDIENTE is None:
        MUSIC_TOMA_PENDIENTE = {
            "p_started_at": datetime.now(timezone.utc).isoformat(),
            "p_excluded": _ids_excluidos_prefetch()
        }
    args = MUSIC_TOMA_PENDIENTE
    try:
        dato = supabase_request(url, key, "rpc/ahtv_music_claim", "",
                                 method="POST", body=args, timeout=1.5)
        if not isinstance(dato, dict):
            raise RuntimeError("Respuesta de reserva inválida")
        if dato.get("state") in ("empty", "karaoke"):
            MUSIC_TOMA_PENDIENTE = None
            return None
        if dato.get("state") != "claimed":
            raise RuntimeError("Estado de reserva desconocido")
        solicitud, song = dato["request"], dato["song"]
        rid = str(solicitud["id"])
        inicio = datetime.fromisoformat(solicitud["started_at"].replace("Z", "+00:00"))
        if (solicitud.get("status") != "playing" or
                song.get("catalog_kind") != "music" or
                inicio != datetime.fromisoformat(args["p_started_at"])):
            raise RuntimeError("Reserva no verificable")
        MUSIC_TOMA_PENDIENTE = None
        with PREFETCH_LOCK:
            cache = PREFETCH_SOLICITUD.pop(rid, None)
            SOLICITUDES_EN_CURSO.add(rid)
        try:
            if not song.get("active"):
                raise RuntimeError("Canción inactiva")
            if cache and cache["song"].get("file_path") == song.get("file_path") and cache["ruta"].is_file():
                ruta = cache["ruta"]
            else:
                ruta = ruta_de_catalogo(song.get("file_path"))
            if es_ruta_karaoke(ruta):
                raise RuntimeError("Ruta de karaoke en cola musical")
        except Exception as error:
            encolar_tarea_solicitud("rechazar solicitud sin archivo", actualizar_solicitud,
                url, key, rid, {"status": "rejected", "queue_position": None,
                "rejected_at": datetime.now(timezone.utc).isoformat(),
                "rejection_reason": "Archivo musical no disponible localmente"},
                callback=lambda ok, request_id=rid: _liberar_reserva_solicitud(request_id))
            print(f"⚠️ Solicitud sin archivo local: {error}")
            return None
        return {"request": solicitud, "song": song, "ruta": ruta}
    except Exception as error:
        # Una respuesta perdida se recupera con el mismo identificador.
        # Nunca reproducir una solicitud desde caché sin confirmación remota.
        _aviso_trabajador("music-claim", f"No se confirmó la reserva musical: {error}")
        return None''')
    once('        preparada = tomar_solicitud_preparada()','        preparada = tomar_solicitud_preparada(url, key)')
    once('''            ahora_iso = datetime.now(timezone.utc).isoformat()

            encolar_tarea_solicitud(
                "marcar solicitud playing",
                actualizar_solicitud,
                url, key, request_id,
                {"status": "playing", "started_at": ahora_iso}
            )''','''            ahora_iso = solicitud["started_at"]
            # La reserva atómica ya confirmó playing en Supabase.''')
    compile(text,"AHtv_Puente.py","exec")
    return text
