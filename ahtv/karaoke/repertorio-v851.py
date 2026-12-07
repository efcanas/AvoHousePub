import ast, re

def patch(text):
    def function(name,new=''):
        nonlocal text
        nodes=[n for n in ast.parse(text).body if isinstance(n,ast.FunctionDef) and n.name==name]
        if len(nodes)!=1: raise RuntimeError('Función no única: '+name)
        n=nodes[0]; lines=text.splitlines(keepends=True)
        lines[n.lineno-1:n.end_lineno]=[new.strip()+'\n'] if new else []
        text=''.join(lines)
    def once(a,b):
        nonlocal text
        if text.count(a)!=1: raise RuntimeError('Punto de modificación no único: '+a[:100])
        text=text.replace(a,b,1)
    if 'BUILD_TAG = "V8.5-KARAOKE-1.0-CANDIDATO"' not in text: raise RuntimeError('Versión inesperada')
    once('BUILD_TAG = "V8.5-KARAOKE-1.0-CANDIDATO"','BUILD_TAG = "V8.5.1-KARAOKE-REPERTORIO-DINAMICO"')
    for line in ['HISTORIAL_30_PATH = PROJECT_ROOT / "Config" / "historial_canciones_30.json"','HISTORIAL_CANCIONES_30 = []','CATALOGO_POR_ID = {}','CATALOGO_POR_META = {}']:
        once(line+'\n','')
    for name in ['_normalizar_texto_ah30','_clave_meta_ah30','_guardar_historial_ah30','_registrar_cancion_historial_30_original','_repertorio_coincidencia_meta','_repertorio_resolver_cancion','_repertorio_relativa_historial']:
        function(name)
    function('inicializar_historial_canciones_30', '''def inicializar_catalogo_musical(url, key):
    """Caché de metadatos independiente del historial de reproducción."""
    CATALOGO_POR_RUTA.clear()
    offset = 0
    while True:
        query = urllib.parse.urlencode({
            "select": "id,artist,title,file_path", "catalog_kind": "eq.music",
            "order": "id.asc", "limit": "500", "offset": str(offset)
        })
        filas = supabase_request(url, key, "songs", query)
        if not isinstance(filas, list):
            raise RuntimeError("No se pudo leer el catálogo musical")
        for item in filas:
            try:
                relativa = _ruta_relativa_ah30(ruta_de_catalogo(item.get("file_path")))
                if relativa:
                    CATALOGO_POR_RUTA[relativa] = item
            except (OSError, ValueError, RuntimeError):
                continue
        if len(filas) < 500:
            break
        offset += len(filas)
    print(f"🎵 Caché musical: {len(CATALOGO_POR_RUTA)} archivos.")''')
    function('registrar_cancion_historial_30','''def registrar_consumo_repertorio(ruta, artist, title, source,
                                   song_id=None, request_id=None, started_at=None):
    """Solo una pista física de Música/ consume el repertorio."""
    if str(source).casefold() not in ("playlist", "request"):
        return False
    return _repertorio_marcar_playlist(ruta)''')
    function('_repertorio_marcar_solicitud')
    function('inicializar_repertorio','''def inicializar_repertorio():
    global REPERTORIO_ORDEN, REPERTORIO_PENDIENTE
    global REPERTORIO_CICLO, REPERTORIO_ULTIMA, REPERTORIO_INICIALIZADO
    with REPERTORIO_LOCK:
        actuales = _repertorio_archivos_actuales()
        if not actuales:
            raise RuntimeError("No hay vídeos en el repertorio habitual")
        if REPERTORIO_ESTADO_PATH.exists():
            datos = json.loads(REPERTORIO_ESTADO_PATH.read_text(encoding="utf-8"))
            if not isinstance(datos, dict) or datos.get("version") != 1:
                raise RuntimeError("Estado del repertorio inválido; no se sobrescribe")
            if datos.get("media_root") == str(MEDIA_ROOT.resolve()):
                orden, pendientes = datos.get("order"), datos.get("pending")
                if (not isinstance(orden, list) or not isinstance(pendientes, list)
                    or any(not isinstance(x, str) for x in orden + pendientes)
                    or len(set(orden)) != len(orden)
                    or len(set(pendientes)) != len(pendientes)
                    or not set(pendientes).issubset(orden)):
                    raise RuntimeError("Estado inválido; no se sobrescribe")
                REPERTORIO_ORDEN = list(orden)
                REPERTORIO_PENDIENTE = list(pendientes)
                REPERTORIO_CICLO = max(1, int(datos.get("cycle_number", 1)))
                REPERTORIO_ULTIMA = datos.get("last_played")
                REPERTORIO_INICIALIZADO = True
                _repertorio_actualizar_biblioteca(actuales)
                print(f"🔁 Repertorio recuperado: ciclo {REPERTORIO_CICLO}, "
                      f"{len(REPERTORIO_PENDIENTE)} pendientes de {len(REPERTORIO_ORDEN)}.")
                return
        REPERTORIO_ORDEN = list(actuales)
        random.shuffle(REPERTORIO_ORDEN)
        REPERTORIO_PENDIENTE = list(REPERTORIO_ORDEN)
        REPERTORIO_CICLO = 1
        REPERTORIO_ULTIMA = None
        REPERTORIO_INICIALIZADO = True
        _repertorio_persistir()
        print(f"🎵 Repertorio inicial: {len(REPERTORIO_ORDEN)} canciones.")''')
    function('_repertorio_asegurar_pendiente','''def _repertorio_actualizar_biblioteca(actuales=None):
    """Inserta nuevas pistas sin reordenar las pendientes anteriores."""
    global REPERTORIO_ORDEN, REPERTORIO_PENDIENTE
    with REPERTORIO_LOCK:
        if not REPERTORIO_INICIALIZADO:
            raise RuntimeError("Repertorio no inicializado")
        actuales = set(_repertorio_archivos_actuales() if actuales is None else actuales)
        pendientes = set(REPERTORIO_PENDIENTE)
        # Conservar las ya consumidas aunque se retiren temporalmente.
        retiradas = pendientes - actuales
        nuevas = sorted(actuales - set(REPERTORIO_ORDEN))
        if not retiradas and not nuevas:
            return
        REPERTORIO_ORDEN = [x for x in REPERTORIO_ORDEN if x not in retiradas]
        REPERTORIO_PENDIENTE = [x for x in REPERTORIO_PENDIENTE if x not in retiradas]
        random.shuffle(nuevas)
        for pista in nuevas:
            pos = random.randrange(len(REPERTORIO_PENDIENTE) + 1)
            REPERTORIO_PENDIENTE.insert(pos, pista)
            REPERTORIO_ORDEN.append(pista)
        _repertorio_persistir()
        print(f"🔄 Biblioteca: +{len(nuevas)} nuevas, -{len(retiradas)} pendientes retiradas; "
              f"ciclo {REPERTORIO_CICLO}, {len(REPERTORIO_PENDIENTE)} pendientes.")


def _repertorio_asegurar_pendiente():
    global REPERTORIO_ORDEN, REPERTORIO_PENDIENTE, REPERTORIO_CICLO
    with REPERTORIO_LOCK:
        actuales = _repertorio_archivos_actuales()
        if not actuales:
            return False
        _repertorio_actualizar_biblioteca(actuales)
        if not REPERTORIO_PENDIENTE:
            REPERTORIO_ORDEN = list(actuales)
            random.shuffle(REPERTORIO_ORDEN)
            if len(REPERTORIO_ORDEN) > 1 and REPERTORIO_ORDEN[0] == REPERTORIO_ULTIMA:
                pos = random.randrange(1, len(REPERTORIO_ORDEN))
                REPERTORIO_ORDEN[0], REPERTORIO_ORDEN[pos] = REPERTORIO_ORDEN[pos], REPERTORIO_ORDEN[0]
            REPERTORIO_PENDIENTE = list(REPERTORIO_ORDEN)
            REPERTORIO_CICLO += 1
            _repertorio_persistir()
            print(f"🔄 Nuevo orden aleatorio: ciclo {REPERTORIO_CICLO}, "
                  f"{len(REPERTORIO_PENDIENTE)} canciones.")
        return bool(REPERTORIO_PENDIENTE)''')
    function('_repertorio_marcar_consumida','''def _repertorio_marcar_consumida(relativa, motivo):
    global REPERTORIO_ULTIMA
    with REPERTORIO_LOCK:
        if not REPERTORIO_INICIALIZADO:
            return False
        if relativa not in REPERTORIO_ORDEN:
            _repertorio_actualizar_biblioteca()
        if relativa not in REPERTORIO_ORDEN:
            return False
        pendiente = relativa in REPERTORIO_PENDIENTE
        if pendiente:
            REPERTORIO_PENDIENTE.remove(relativa)
        cambio_ultima = REPERTORIO_ULTIMA != relativa
        REPERTORIO_ULTIMA = relativa
        if pendiente or cambio_ultima:
            _repertorio_persistir()
        if pendiente:
            print(f"🎶 Consumida: {Path(relativa).name}; "
                  f"quedan {len(REPERTORIO_PENDIENTE)}.")
        return pendiente''')
    once('    inicializar_historial_canciones_30(url, key)','    inicializar_catalogo_musical(url, key)')
    start=text.index('    if fuente in ("Playlist", "Request"):\n        try:\n            canciones_reconciliadas = []')
    end=text.index('    print(f"🔄 Archivo anterior reconciliado',start)
    text=text[:start]+'''    if fuente in ("Playlist", "Request"):
        registrar_consumo_repertorio(ruta, artista, titulo, fuente,
                                     song_id=song_id, request_id=request_id,
                                     started_at=started_at)

'''+text[end:]
    text=text.replace('registrar_cancion_historial_30(', 'registrar_consumo_repertorio(')
    once('        # Publicidad tiene prioridad sobre cualquier solicitud ya aceptada.', '        _repertorio_actualizar_biblioteca()\n\n        # Publicidad tiene prioridad sobre cualquier solicitud ya aceptada.')
    once('"⏳ Todas las canciones locales están dentro de las últimas "\n                "30 reproducciones. Se seguirá comprobando la cola."','"⏳ No hay archivos musicales disponibles; se seguirá comprobando la cola."')
    once('AHtv — PUENTE V8.5 (KARAOKE / REPERTORIO CÍCLICO)','AHtv — PUENTE V8.5.1 (KARAOKE / REPERTORIO DINÁMICO)')
    for dead in ['HISTORIAL_CANCIONES_30','HISTORIAL_30_PATH','registrar_cancion_historial_30','inicializar_historial_canciones_30','CATALOGO_POR_ID','CATALOGO_POR_META']:
        if re.search(r'\b'+dead+r'\b',text): raise RuntimeError('Referencia antigua: '+dead)
    compile(text,'AHtv_Puente.py','exec')
    return text
