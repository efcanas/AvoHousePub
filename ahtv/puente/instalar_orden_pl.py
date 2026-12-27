#!/usr/bin/env python3
"""Habilita el cambio de orden de la PL sobre el puente con AHtv PL 1. Python 3.9+."""
import datetime
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

EXTENSION = r'''
# AHtv PL 2: no se envían rutas locales ni se consulta la red bajo el bloqueo.
import uuid as _pl_uuid
_pl_actual = None
_pl_lista = False
_pl_despertar = threading.Event()


def _pl_proteger(ruta):
    global _pl_actual, _pl_lista
    with REPERTORIO_LOCK:
        _pl_actual = _ruta_relativa_ah30(ruta)
        _pl_lista = True
    _pl_despertar.set()


def _pl_vista():
    with REPERTORIO_LOCK:
        visibles = []
        for item in REPERTORIO_PENDIENTE:
            if item != _pl_actual:
                visibles.append(item)
            if len(visibles) == 5:
                break
        return REPERTORIO_CICLO, tuple(visibles)


def _pl_omitir(vista, item):
    with REPERTORIO_LOCK:
        if not _pl_lista or vista != _pl_vista() or item not in vista[1] or item == _pl_actual:
            return False
        pos = REPERTORIO_PENDIENTE.index(item)
        REPERTORIO_PENDIENTE.pop(pos)
        try:
            _repertorio_persistir()
        except Exception:
            REPERTORIO_PENDIENTE.insert(pos, item)
            raise
        return True


def _pl_mover(vista, origen, destino):
    """Intercambia dos posiciones visibles conservando las pistas ocultas."""
    with REPERTORIO_LOCK:
        if (not _pl_lista or vista != _pl_vista() or origen == destino
                or origen not in vista[1] or destino not in vista[1]
                or _pl_actual in (origen, destino)):
            return False
        a = REPERTORIO_PENDIENTE.index(origen)
        b = REPERTORIO_PENDIENTE.index(destino)
        REPERTORIO_PENDIENTE[a], REPERTORIO_PENDIENTE[b] = destino, origen
        try:
            _repertorio_persistir()
        except Exception:
            REPERTORIO_PENDIENTE[a], REPERTORIO_PENDIENTE[b] = origen, destino
            raise
        return True


def _pl_filas(vista):
    filas = []
    for item in vista[1]:
        info = CATALOGO_POR_RUTA.get(item, {})
        artista, titulo = elegir_metadatos_archivo(item)
        filas.append(dict(movable=True, token=str(_pl_uuid.uuid4()), song_id=info.get("id"),
                          artist=info.get("artist") or artista, title=info.get("title") or titulo))
    return filas


def _pl_trabajador(url, key):
    anterior = confirmado = None
    publicado = False
    while True:
        _pl_despertar.clear()
        try:
            if _pl_lista:
                vista = _pl_vista()
                if vista != anterior:
                    filas = _pl_filas(vista)
                    revision = str(_pl_uuid.uuid4())
                    anterior = vista
                respuesta = supabase_request(url, key, "rpc/ahtv_pl_sync", "",
                    method="POST", body=dict(p_revision=revision, p_tracks=filas, p_done=confirmado),
                    timeout=3)
                if not isinstance(respuesta, dict):
                    raise RuntimeError("Respuesta de PL inválida")
                if not publicado:
                    print("AHtv PL 2 sincronizada con Supabase.", len(filas), "pistas visibles del repertorio.", flush=True)
                    publicado = True
                confirmado = None
                token = respuesta.get("token")
                mover = respuesta.get("move_from")
                if mover:
                    pistas = {f["token"]: item for f, item in zip(filas, vista[1])}
                    if _pl_mover(vista, pistas.get(mover), pistas.get(respuesta.get("move_to"))):
                        confirmado = mover
                        print("AHtv PL: orden guardado.", flush=True)
                    else:
                        anterior = None
                    _pl_despertar.set()
                elif token:
                    for fila, item in zip(filas, vista[1]):
                        if fila["token"] == token:
                            if _pl_omitir(vista, item):
                                confirmado = token
                                print("AHtv PL: omisión guardada para el ciclo actual.", flush=True)
                            break
                    _pl_despertar.set()
        except Exception as error:
            _aviso_trabajador("pl-live", "No se pudo sincronizar la PL: " + type(error).__name__)
        _pl_despertar.wait(2.0)
'''

def modificar(s):
    if "# AHtv PL 2:" in s:
        raise SystemExit("AHtv PL 2 ya está instalada.")
    inicio = "# AHtv PL 1:"
    final = "def iniciar_trabajadores_fondo(url, key, password_obs):"
    if s.count(inicio) != 1 or s.count(final) != 1 or s.count('_pl_trabajador, (url, key)') != 1:
        raise ValueError("No se reconoció el puente con PL 1. No se modificó.")
    a = s.index(inicio)
    b = s.index(final, a)
    if hashlib.sha256(s[a:b].strip().encode()).hexdigest() != "2c04566ca679eb5f8e69eff98bf770640567d7aca2b627a4e4f27b33aa6814e1":
        raise ValueError("La sección de PL 1 cambió. Se conserva el puente actual.")
    actualizado = s[:a] + EXTENSION.strip() + "\n\n" + s[b:]
    compile(actualizado, "AHtv_Puente.py", "exec")
    return actualizado


def instalar():
    p=Path.home()/'Desktop/AHtv/Herramientas/AHtv_Puente.py'
    servicio='gui/'+str(os.getuid())+'/com.avohouse.ahtv-bridge'
    def estado():
        return subprocess.check_output(['launchctl','print',servicio],text=True,stderr=subprocess.DEVNULL)
    if not p.is_file() or p.is_symlink() or str(p) not in estado():
        raise SystemExit("Se requiere el puente habitual de AHtv. Sin cambios.")
    raw=p.read_bytes()
    nuevo=modificar(raw.decode('utf8')).encode('utf8')
    marca=datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')
    copia=p.with_name('AHtv_Puente_ANTES_PL2_'+marca+'.py.bak')
    shutil.copy2(p,copia)
    if copia.read_bytes()!=raw:
        raise SystemExit("No se verificó el respaldo. Sin cambios.")
    print("Respaldo verificado",copia)
    def guardar(datos):
        with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
            temporal=Path(f.name)
            f.write(datos)
        try:
            shutil.copymode(p,temporal)
            os.replace(temporal,p)
        finally:
            temporal.unlink(missing_ok=True)
    if p.read_bytes()!=raw:
        raise SystemExit("El puente cambió mientras se preparaba el ajuste. Sin cambios.")
    log = p.parent.parent/'Config/Logs/puente_stdout.log'
    offset = log.stat().st_size if log.is_file() else 0
    guardar(nuevo)
    reiniciar=['launchctl','kickstart','-k',servicio]
    try:
        subprocess.run(reiniciar,check=True,timeout=20)
        time.sleep(7)
        if 'state = running' not in estado():
            raise RuntimeError('El servicio no quedó activo')
    except Exception:
        if p.read_bytes()==nuevo:
            guardar(raw)
            print('Puente anterior restaurado. Intentando iniciarlo.')
            subprocess.run(reiniciar,check=True,timeout=20)
        raise
    print("AHtv PL 2 instalada. Servicio en ejecución.")
    print("SHA-256",hashlib.sha256(nuevo).hexdigest())
    for _ in range(12):
        if log.is_file():
            with log.open('rb') as f:
                f.seek(offset)
                for line in f.read(262144).decode('utf8','replace').splitlines():
                    if line.startswith('AHtv PL 2 sincronizada con Supabase.'):
                        print(line)
                        return
        time.sleep(1)
    print("Falta confirmar la primera publicación de la PL. Revisa En cola.")

if __name__=='__main__':
    try:
        instalar()
    except Exception as exc:
        print('Instalación incompleta.',type(exc).__name__,str(exc)[:180])
        raise SystemExit(1)
