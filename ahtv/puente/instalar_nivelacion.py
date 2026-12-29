#!/usr/bin/env python3
"""Instala la nivelación local en el puente AHtv PL 2 con su rotación de versiones.
Solo usa FFmpeg y OBS en el iMac. No envía el audio a ningún servicio.
"""
import sys
import json
import math
import shutil
import unicodedata
from contextlib import contextmanager
from datetime import datetime
import fcntl
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import uuid

PUENTE = Path.home() / "Desktop/AHtv/Herramientas/AHtv_Puente.py"
SERVICIO = f"gui/{os.getuid()}/com.avohouse.ahtv-bridge"


def exigir(ok, mensaje):
    if not ok:
        raise RuntimeError(mensaje)


def huella(datos):
    return hashlib.sha256(datos).hexdigest()


@contextmanager
def bloqueo():
    ruta = Path(tempfile.gettempdir()) / f"com.avohouse.puente.{os.getuid()}.lock"
    fd = os.open(ruta, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def proceso():
    estado = subprocess.check_output(["launchctl","print",SERVICIO], text=True,
                                     stderr=subprocess.DEVNULL, timeout=10)
    pid = re.search(r"(?m)^\s*pid = (\d+)$", estado)
    exigir(str(PUENTE) in {x.strip() for x in estado.splitlines()} and
           "state = running" in estado and pid, "El servicio no está ejecutando el puente esperado.")
    return pid.group(1)


def inventario():
    exigir(PUENTE.is_file() and not PUENTE.is_symlink(), "No se encontró el puente habitual.")
    versiones = {}
    for p in sorted(PUENTE.parent.iterdir()):
        if not re.search(r"(?i)(?:^|[ ._-])AHtv[_ -]Puente(?=$|[ ._(-])",p.name):
            continue
        if p.is_symlink() or not p.is_file():
            print("Sin tocar (enlace o carpeta):",p.name)
            continue
        if not re.search(r"(?i)\.(py|bak|backup|old|orig|respaldo)(?:$|[._~-])", p.name):
            continue
        datos = p.read_bytes()
        if p != PUENTE and not (b"obsws_python" in datos and b"def " in datos and
                (b"supabase_request" in datos or b"/rest/v1/" in datos) and
                (b"AH Playlist" in datos or b"AHtv" in datos)):
            print("Sin tocar (contenido no identificado):", p.name)
            continue
        versiones[p] = huella(datos)
    return versiones


def revisar(p, digest):
    exigir(p.parent == PUENTE.parent and not p.is_symlink() and p.is_file() and
           huella(p.read_bytes()) == digest, f"Cambió o falta {p.name}. Se detiene la operación.")


def papelera(p, digest):
    exigir(p != PUENTE, "No se puede retirar el puente activo.")
    revisar(p,digest)
    destino = Path.home()/".Trash"/(p.name+"."+uuid.uuid4().hex[:10])
    os.rename(p,destino)
    print("A la Papelera:",p.name)


def resumen():
    finales=inventario()
    print(f"Después: {len(finales)} versiones del puente en Herramientas.")
    for p in finales:
        print("Vigente:" if p==PUENTE else "Copia:",p.name)
    return finales


def limpiar(actual,anterior):
    with bloqueo():
        versiones=inventario()
        print(f"Antes: {len(versiones)} versiones del puente en Herramientas.")
        for ruta,digest in versiones.items():
            print(" ·",ruta.name,digest[:12])
        exigir(versiones.get(PUENTE)==actual and actual!=anterior,
               "La versión vigente no coincide con la verificada. Sin cambios.")
        candidatos=[p for p,h in versiones.items() if h==anterior and p!=PUENTE]
        exigir(candidatos, "No se encontró la huella de la copia anterior. Sin cambios.")
        previa=max(candidatos,key=lambda p:("ANTES_PL2_" in p.name,p.stat().st_mtime_ns))
        print("Anterior verificada:",previa.name)
        for p in (PUENTE,previa):
            compile(p.read_bytes(),str(p),"exec")
        pid=proceso()
        try:
            for p,h in versiones.items():
                if p in (PUENTE,previa):
                    continue
                revisar(PUENTE,actual)
                revisar(previa,anterior)
                exigir(proceso()==pid,"El servicio cambió durante la limpieza.")
                papelera(p,h)
        finally:
            finales=resumen()
        exigir(finales=={PUENTE:actual,previa:anterior}, "Revisar el inventario final.")
        print("Dos versiones verificadas. No se reinició el servicio.")


def reiniciar():
    subprocess.run(["launchctl","kickstart","-k",SERVICIO],check=True,timeout=25)


def actualizar(transformar,validar):
    """validar() debe comprobar la función actualizada y devolver True solo si funciona."""
    with bloqueo():
        versiones=inventario()
        exigir(1<=len(versiones)<=2, "Hay respaldos adicionales. Verificar antes de continuar.")
        previa=next((p for p in versiones if p!=PUENTE),None)
        raw=PUENTE.read_bytes()
        exigir(huella(raw)==versiones[PUENTE],"El puente cambió.")
        compile(raw,str(PUENTE),"exec")
        nuevo=transformar(raw.decode("utf-8")).encode("utf-8")
        exigir(nuevo!=raw and callable(validar), "Se requiere una actualización y su prueba funcional.")
        compile(nuevo,str(PUENTE),"exec")
        pid=proceso()
        copia=PUENTE.with_name("AHtv_Puente_ANTES_"+datetime.now().strftime("%Y%m%d-%H%M%S-%f")+".py.bak")
        modo=PUENTE.stat().st_mode & 0o777
        with copia.open("xb") as f:
            os.fchmod(f.fileno(),modo)
            f.write(raw)
            f.flush()
            os.fsync(f.fileno())
        revisar(copia,huella(raw))
        print("Respaldo verificado:",copia.name)
        temporal=None
        try:
            with tempfile.NamedTemporaryFile(dir=PUENTE.parent,delete=False) as f:
                temporal=Path(f.name)
                os.fchmod(f.fileno(),modo)
                f.write(nuevo)
                f.flush()
                os.fsync(f.fileno())
            revisar(PUENTE,huella(raw))
            exigir(proceso()==pid,"Cambió el proceso.")
            os.replace(temporal,PUENTE)
        except BaseException:
            if PUENTE.read_bytes()==raw and copia.read_bytes()==raw:
                copia.unlink()
            raise
        finally:
            if temporal is not None:
                temporal.unlink(missing_ok=True)
        try:
            revisar(PUENTE,huella(nuevo))
            reiniciar()
            time.sleep(4)
            nuevo_pid=proceso()
            exigir(nuevo_pid!=pid and validar() is True, "La actualización no superó la prueba funcional.")
            exigir(proceso()==nuevo_pid,"El proceso no se mantuvo activo.")
            revisar(PUENTE,huella(nuevo))
            revisar(copia,huella(raw))
        except BaseException:
            revisar(copia,huella(raw))
            revisar(PUENTE,huella(nuevo))
            os.replace(copia,PUENTE)
            print("Se restauró la versión anterior y se conservó su respaldo previo.")
            reiniciar()
            raise
        if previa:
            papelera(previa,versiones[previa])
        exigir(resumen()=={PUENTE:huella(nuevo),copia:huella(raw)},"Revisar inventario final.")


BASE = PUENTE.parent.parent
PICO_MAX = -2.0
REALCE_MAX = 6.0
FILTROS = {
    "ebur128": "ebur128=peak=true:dualmono=true:framelog=verbose",
    "loudnorm": "loudnorm=I=-18:TP=-2:LRA=11:dual_mono=true:print_format=json",
}


class Omitir(Exception):
    pass


def candidatos_ffmpeg():
    elegido = os.environ.get("AHTV_FFMPEG") or shutil.which("ffmpeg")
    if elegido:
        yield Path(elegido).expanduser()
    for ruta in ("/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin",
                 "~/bin", "~/.local/bin", BASE / "Herramientas", BASE / "bin",
                 BASE / "Herramientas/bin", BASE / "Config/bin",
                 "~/Library/Application Support/AvoHouse Downloader/bin"):
        yield Path(ruta).expanduser() / "ffmpeg"
    for directorio in (Path("/Applications"), Path.home() / "Applications",
                       BASE, BASE / "Herramientas", BASE.parent):
        for app in directorio.glob("*[Dd]ownloader*.app"):
            if not app.name.lower().startswith(("avohouse", "ahtv", "ah ")):
                continue
            for sub in ("Resources", "Resources/bin", "MacOS", "Frameworks"):
                yield app / "Contents" / sub / "ffmpeg"


def motor():
    vistos = set()
    for exe in candidatos_ffmpeg():
        if exe in vistos or not exe.is_file() or not os.access(exe, os.X_OK):
            continue
        vistos.add(exe)
        for filtro in FILTROS:
            try:
                medir(exe, filtro, ["-f", "lavfi", "-i", "sine=frequency=800:duration=1"], 12)
                return exe, filtro
            except (Omitir, OSError):
                continue
    if vistos:
        raise RuntimeError("El FFmpeg encontrado no completó la prueba de medición de sonoridad.")
    raise RuntimeError("No encontré FFmpeg en las rutas habituales del iMac ni en el descargador de AHtv.")


def leer_medidas(salida, filtro):
    try:
        if filtro == "ebur128":
            bloque = salida.rsplit("Integrated loudness:", 1)[1]
            i = re.search(r"\bI:\s*([+\d.inf-]+)\s+LUFS", bloque)[1]
            tp = re.search(r"True peak:\s*Peak:\s*([+\d.inf-]+)", bloque)[1]
            lra = re.search(r"LRA:\s*([+\d.inf-]+)\s+LU", bloque)[1]
        else:
            datos = json.loads(re.findall(r'\{\s*"input_i".*?\}', salida, re.S)[-1])
            i, tp, lra = datos["input_i"], datos["input_tp"], datos["input_lra"]
        valores = (float(i), float(tp), float(lra))
    except (IndexError, TypeError, ValueError, KeyError):
        raise Omitir("sin medición completa")
    if not all(map(math.isfinite, valores)) or valores[0] <= -70:
        raise Omitir("silencio o audio insuficiente")
    return valores


def medir(exe, filtro, entrada, limite):
    orden = [str(exe), "-nostdin", "-hide_banner", "-nostats", "-v", "info",
             "-xerror", "-filter_threads", "1", "-threads", "1", *entrada,
             "-map", "0:a:0", "-vn", "-sn", "-dn", "-af", FILTROS[filtro],
             "-threads", "1", "-f", "null", "-"]
    entorno = dict(os.environ, AV_LOG_FORCE_NOCOLOR="1")
    entorno.pop("FFREPORT", None)
    try:
        r = subprocess.run(orden, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE, timeout=limite, env=entorno)
    except subprocess.TimeoutExpired:
        raise Omitir("tiempo de lectura agotado")
    if r.returncode:
        if b"matches no streams" in r.stderr or b"matches no stream" in r.stderr:
            raise Omitir("sin pista de audio")
        raise Omitir("error al decodificar")
    return leer_medidas(r.stderr.decode("utf-8", errors="replace"), filtro)


def copiar(texto):
    env = dict(os.environ, LC_ALL="en_US.UTF-8")
    try:
        subprocess.run(["/usr/bin/pbcopy"], input=texto.encode("utf-8"), check=True,
                       env=env, timeout=8, stderr=subprocess.DEVNULL)
        copia = subprocess.check_output(["/usr/bin/pbpaste"], env=env, timeout=8,
                                        stderr=subprocess.DEVNULL).decode("utf-8")
        return unicodedata.normalize("NFC", copia).rstrip() == unicodedata.normalize("NFC", texto).rstrip()
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return False


EXTENSION = r'''
# AHtv Nivelación 1. Los ajustes se aplican a la fuente nativa, antes de abrir
# el archivo. Las medidas y la caché pertenecen al trabajador de fondo.
import math
import sqlite3 as _nivel_sql
from collections import deque as _nivel_cola

_NIVEL_FFMPEG = __RUTA_FFMPEG__
_NIVEL_MEDIDOR = __MEDIDOR__
_NIVEL_ACTIVO = PROJECT_ROOT / "Config/AHtv_volumen.activo"
_NIVEL_BD = PROJECT_ROOT / "Config/AHtv_volumen_v1.sqlite3"
_NIVEL_G = "AHtv · Nivelación 1"
_NIVEL_L = "AHtv · Límite 1"
_NIVEL_OBJETIVOS = {"musica": -18.0, "karaoke": -18.0, "promo": -18.0}
_nivel_memoria = {}
_nivel_avisado = False
_nivel_probado = False

_nivel_PICO_MAX = -2.0
_nivel_REALCE_MAX = 6.0
_nivel_FILTROS = {
    "ebur128": "ebur128=peak=true:dualmono=true:framelog=verbose",
    "loudnorm": "loudnorm=I=-18:TP=-2:LRA=11:dual_mono=true:print_format=json",
}


class _NivelOmitir(Exception):
    pass


def _nivel_leer_medidas(salida, filtro):
    try:
        if filtro == "ebur128":
            bloque = salida.rsplit("Integrated loudness:", 1)[1]
            i = re.search(r"\bI:\s*([+\d.inf-]+)\s+LUFS", bloque)[1]
            tp = re.search(r"True peak:\s*Peak:\s*([+\d.inf-]+)", bloque)[1]
            lra = re.search(r"LRA:\s*([+\d.inf-]+)\s+LU", bloque)[1]
        else:
            datos = json.loads(re.findall(r'\{\s*"input_i".*?\}', salida, re.S)[-1])
            i, tp, lra = datos["input_i"], datos["input_tp"], datos["input_lra"]
        valores = (float(i), float(tp), float(lra))
    except (IndexError, TypeError, ValueError, KeyError):
        raise _NivelOmitir("sin medición completa")
    if not all(map(math.isfinite, valores)) or valores[0] <= -70:
        raise _NivelOmitir("silencio o audio insuficiente")
    return valores


def _nivel_medir(exe, filtro, entrada, limite):
    orden = ["/usr/bin/nice", "-n", "12", str(exe), "-nostdin", "-hide_banner", "-nostats", "-v", "info",
             "-xerror", "-filter_threads", "1", "-threads", "1", *entrada,
             "-map", "0:a:0", "-vn", "-sn", "-dn", "-af", _nivel_FILTROS[filtro],
             "-threads", "1", "-f", "null", "-"]
    entorno = dict(os.environ, AV_LOG_FORCE_NOCOLOR="1")
    entorno.pop("FFREPORT", None)
    try:
        r = subprocess.run(orden, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE, timeout=limite, env=entorno)
    except subprocess.TimeoutExpired:
        raise _NivelOmitir("tiempo de lectura agotado")
    if r.returncode:
        if b"matches no streams" in r.stderr or b"matches no stream" in r.stderr:
            raise _NivelOmitir("sin pista de audio")
        raise _NivelOmitir("error al decodificar")
    return _nivel_leer_medidas(r.stderr.decode("utf-8", errors="replace"), filtro)


def _nivel_ganancia(i, tp, objetivo):
    deseada = objetivo - i
    disponible = _nivel_PICO_MAX - tp
    db = min(deseada, disponible, _nivel_REALCE_MAX)
    motivo = ""
    if db < deseada - 1e-6:
        motivo = "pico" if disponible <= _nivel_REALCE_MAX else "tope"
    # Redondear hacia abajo evita superar los límites al usar décimas de dB.
    return math.floor(db * 10 + 1e-7) / 10, motivo


def _nivel_firma(p):
    st = p.stat()
    return (st.st_size, st.st_mtime_ns, st.st_ino, st.st_ctime_ns)


def _nivel_tipo(p):
    for tipo, base in (("karaoke", CARPETA_MUSICA / "Karaoke"),
                       ("musica", CARPETA_MUSICA), ("promo", CARPETA_PROMOS)):
        try:
            p.relative_to(base.resolve())
            return tipo
        except ValueError:
            continue
    return None


def _nivel_ajuste(p):
    # En reproducción solo se revisan los metadatos y la memoria. No hay
    # espera por FFmpeg, la base de datos o la cola de solicitudes.
    dato = _nivel_memoria.get(str(p))
    tipo = _nivel_tipo(p)
    if tipo and dato and dato[0] == _nivel_firma(p):
        db, razon = _nivel_ganancia(dato[1], dato[2], _NIVEL_OBJETIVOS[tipo])
        return max(-30.0, db), razon or "medido"
    return -6.0, "provisional"


def _nivel_rutas():
    for raiz in (CARPETA_PROMOS, CARPETA_MUSICA):
        for carpeta, dirs, archivos in os.walk(raiz):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for nombre in archivos:
                if not nombre.startswith(".") and Path(nombre).suffix.lower() in EXTENSIONES_VIDEO:
                    yield Path(carpeta) / nombre


def _nivel_prioridad():
    # No mantener los bloqueos mientras se consulta el disco.
    with PREFETCH_LOCK:
        pedidos = [a.get("ruta") for a in list(PREFETCH_SOLICITUD.values())[:5]
                   if isinstance(a, dict)]
    siguientes = _pl_vista()[1]
    return [Path(p) for p in pedidos if p] + [MEDIA_ROOT / q for q in siguientes]


def _nivel_intentar(db, archivo, fallos):
    if archivo.is_symlink() or not archivo.is_file():
        return False
    p = archivo.resolve()
    if p.suffix.lower() not in EXTENSIONES_VIDEO or not _nivel_tipo(p):
        return False
    clave = str(p)
    firma = _nivel_firma(p)
    if not firma[0] or p.stem.lower().endswith((".part", ".tmp", ".temp")):
        return False
    if _nivel_memoria.get(clave, (None,))[0] == firma:
        return False
    previa, limite = fallos.get(clave, (None, 0))
    if previa == firma and time.monotonic() < limite:
        return False
    try:
        i, tp, _ = _nivel_medir(_NIVEL_FFMPEG, _NIVEL_MEDIDOR,
                               ["-protocol_whitelist", "file,pipe", "-i", clave], 180)
        if _nivel_firma(p) != firma:
            return True
        with db:
            db.execute("INSERT OR REPLACE INTO niveles VALUES (?,?,?,?,?,?,?)",
                       (clave, *firma, i, tp))
        _nivel_memoria[clave] = (firma, i, tp)
        fallos.pop(clave, None)
        _nivel_notificar(p)
    except (_NivelOmitir, OSError) as exc:
        fallos[clave] = (firma, time.monotonic() + 1800)
        print("AHtv volumen: archivo sin medir.", type(exc).__name__, flush=True)
    return True


def _nivel_notificar(p):
    global _nivel_avisado
    if not _nivel_avisado and _nivel_ajuste(p)[1] != "provisional":
        _nivel_avisado = True
        print("AHtv volumen: medición comprobada.", os.getpid(), flush=True)


def _nivel_ciclo(db):
    db.execute("CREATE TABLE IF NOT EXISTS niveles (ruta TEXT PRIMARY KEY, tam INTEGER,"
               " fecha INTEGER, ino INTEGER, cambio INTEGER, lufs REAL, pico REAL)")
    for ruta, tam, fecha, ino, cambio, i, tp in db.execute("SELECT * FROM niveles"):
        if i is not None and tp is not None and math.isfinite(i) and math.isfinite(tp):
            _nivel_memoria[ruta] = ((tam, fecha, ino, cambio), i, tp)
    pendientes, fallos = _nivel_cola(), {}
    proxima = 0
    while True:
        if time.monotonic() >= proxima:
            pendientes = _nivel_cola(_nivel_rutas())
            proxima = float("inf")
        ocupado = False
        for p in _nivel_prioridad():
            try:
                ocupado = _nivel_intentar(db, p, fallos)
                if not _nivel_avisado:
                    _nivel_notificar(p)
                if ocupado:
                    break
            except OSError:
                continue
        while pendientes and not ocupado:
            p = pendientes.popleft()
            try:
                ocupado = _nivel_intentar(db, p, fallos)
                if not _nivel_avisado:
                    _nivel_notificar(p)
            except OSError:
                continue
        if not pendientes and proxima == float("inf"):
            print("AHtv volumen: recorrido terminado.", len(_nivel_memoria),
                  "mediciones en caché.", flush=True)
            proxima = time.monotonic() + 120
        time.sleep(0.10 if ocupado else 3.0)


def _nivel_trabajador():
    while True:
        try:
            db = _nivel_sql.connect(str(_NIVEL_BD), timeout=3)
            try:
                _nivel_ciclo(db)
            finally:
                db.close()
        except Exception as exc:
            print("AHtv volumen: se reintentará el análisis.", type(exc).__name__, flush=True)
            time.sleep(15)


def _nivel_filtros(cl):
    return {f["filterName"]: f for f in cl.send("GetSourceFilterList", {"sourceName": MAIN}).filters}


def _nivel_enviar(cl, operacion, nombre, **ajustes):
    cl.send(operacion, dict(sourceName=MAIN, filterName=nombre, **ajustes))


def _nivel_poner(cl, nombre, datos):
    _nivel_enviar(cl, "SetSourceFilterSettings", nombre, filterSettings=datos, overlay=True)


def _nivel_habilitar(cl, nombre, habilitar):
    _nivel_enviar(cl, "SetSourceFilterEnabled", nombre, filterEnabled=habilitar)


def _nivel_verificar(filtros, db, activo):
    g, l = filtros[_NIVEL_G], filtros[_NIVEL_L]
    if not (g["filterKind"] == "gain_filter" and l["filterKind"] == "limiter_filter"
            and g["filterEnabled"] == l["filterEnabled"] == activo
            and g["filterIndex"] < l["filterIndex"]
            and abs(g["filterSettings"]["db"] - db) < 0.05
            and abs(l["filterSettings"]["threshold"] + 2) < 0.05
            and l["filterSettings"]["release_time"] == 60):
        raise RuntimeError("OBS no confirmó los filtros de audio.")


def _nivel_preparar(cl, db, prueba=False):
    filtros = _nivel_filtros(cl)
    if prueba and (_NIVEL_G in filtros or _NIVEL_L in filtros):
        raise RuntimeError("Los nombres de los filtros ya están en uso.")
    alta = []
    try:
        for nombre, tipo, pred in ((_NIVEL_G, "gain_filter", {"db": 0.0}),
                                  (_NIVEL_L, "limiter_filter", {"threshold": 0.0, "release_time": 60})):
            f = filtros.get(nombre)
            if f and f["filterKind"] != tipo:
                raise RuntimeError("Conflicto de nombres de filtros.")
            if not f:
                _nivel_enviar(cl, "CreateSourceFilter", nombre, filterKind=tipo, filterSettings=pred)
                alta.append(nombre)
                if prueba:
                    _nivel_habilitar(cl, nombre, False)
        if alta:
            filtros = _nivel_filtros(cl)
        if filtros[_NIVEL_G]["filterIndex"] >= filtros[_NIVEL_L]["filterIndex"]:
            raise RuntimeError("Revisar el orden de los filtros de AHtv.")
        if prueba and any(filtros[n]["filterEnabled"] for n in alta):
            raise RuntimeError("No se pudo aislar la prueba.")
        lim = filtros[_NIVEL_L]["filterSettings"]
        if lim.get("threshold") != -2.0 or lim.get("release_time") != 60:
            _nivel_poner(cl, _NIVEL_L, {"threshold": -2.0, "release_time": 60})
        if not prueba and not filtros[_NIVEL_L]["filterEnabled"]:
            _nivel_habilitar(cl, _NIVEL_L, True)
        _nivel_poner(cl, _NIVEL_G, {"db": db})
        if not prueba and not filtros[_NIVEL_G]["filterEnabled"]:
            _nivel_habilitar(cl, _NIVEL_G, True)
        _nivel_verificar(_nivel_filtros(cl), db, not prueba)
    finally:
        if prueba:
            for nombre in reversed(alta):
                try:
                    _nivel_enviar(cl, "RemoveSourceFilter", nombre)
                except Exception:
                    pass
            if set(alta).intersection(_nivel_filtros(cl)):
                raise RuntimeError("Revisar filtros de prueba.")


def _nivel_prueba(cl):
    global _nivel_probado
    if _nivel_probado or _NIVEL_ACTIVO.exists():
        return
    _nivel_probado = True
    try:
        _nivel_preparar(cl, -5.8, prueba=True)
        print("AHtv volumen: filtros comprobados.", os.getpid(), flush=True)
    except Exception as exc:
        print("AHtv volumen: fallo de prueba.", type(exc).__name__, flush=True)


def _nivel_aplicar(cl, ruta):
    try:
        if not _NIVEL_ACTIVO.is_file():
            return
        if (_NIVEL_ACTIVO.parent / "AHtv_volumen.pausa").is_file():
            filtros = _nivel_filtros(cl)
            for nombre, tipo in ((_NIVEL_G, "gain_filter"), (_NIVEL_L, "limiter_filter")):
                f = filtros.get(nombre, {})
                if f.get("filterKind") == tipo and f.get("filterEnabled"):
                    _nivel_habilitar(cl, nombre, False)
            print("AHtv volumen: en pausa.", flush=True)
            return
        db, razon = _nivel_ajuste(ruta)
        _nivel_preparar(cl, db)
        print(f"AHtv volumen: {db:+.1f} dB ({razon}).", flush=True)
    except Exception as exc:
        # No conservar un realce de la canción anterior si un filtro falla.
        try:
            filtro = _nivel_filtros(cl).get(_NIVEL_G)
            if filtro and filtro["filterKind"] == "gain_filter":
                _nivel_poner(cl, _NIVEL_G, {"db": -6.0})
        except Exception:
            pass
        print("AHtv volumen: ajuste no confirmado.", type(exc).__name__ + ".", flush=True)
'''

ACTUAL = "bd22e950f0d871b72326979cc1e91feb1615e3f7359b32298c2e7194babc5588"
ANTERIOR = "41abd9cea79dbe059933f6923866388baf81a538b5f4b8309a77805eb4fc5774"


def transformar(codigo, exe, filtro):
    exigir(huella(codigo.encode()) == ACTUAL, "El puente no coincide con la PL 2 verificada.")
    exigir("# AHtv PL 2:" in codigo and "_nivel_aplicar(" not in codigo, "PL 2 no reconocida.")
    bloque = EXTENSION.replace("__MEDIDOR__", repr(filtro)).replace("__RUTA_FFMPEG__", repr(str(exe)))
    def insertar(punto, agregado, antes=True):
        nonlocal codigo
        exigir(codigo.count(punto) == 1, "No se pudo identificar el punto de integración " + punto.strip()[:40])
        codigo = codigo.replace(punto, agregado + punto if antes else punto + agregado, 1)
    insertar("def iniciar_trabajadores_fondo(url, key, password_obs):", bloque.strip()+"\n\n\n")
    insertar('            ("AHtv PL", _pl_trabajador, (url, key)),\n',
             '            ("AHtv volumen", _nivel_trabajador, ()),\n', False)
    insertar("    iniciar_trabajadores_fondo(url, key, password)\n", "    _nivel_prueba(cl)\n", False)
    insertar("    cl.set_input_settings(MAIN, ajustes, overlay=True)\n", "    _nivel_aplicar(cl, ruta)\n")
    return codigo


def estado_volumen(config, log):
    import sqlite3
    proceso()
    print("Nivelación ya instalada. Servicio en ejecución. Sin reiniciar.")
    if (config / "AHtv_volumen.pausa").is_file():
        print("Pausa solicitada.")
    bd = config / "AHtv_volumen_v1.sqlite3"
    if bd.is_file():
        import contextlib
        with contextlib.closing(sqlite3.connect(bd.as_uri()+"?mode=ro", uri=True)) as db:
            n = db.execute("SELECT count(*) FROM niveles").fetchone()[0]
            print("Mediciones guardadas en el iMac", n)
    if log.is_file():
        with log.open("rb") as f:
            f.seek(max(0, log.stat().st_size - 1024*1024))
            lineas = f.read().decode("utf8", "replace").splitlines()
        ajustes = [s for s in lineas if re.fullmatch(
            r"AHtv volumen: ([+-][0-9]+\.[0-9] dB \((medido|pico|tope|provisional)\)|en pausa|ajuste no confirmado\. [a-zA-Z_]+)\.", s)]
        if ajustes:
            print("Últimos ajustes del registro")
            print("\n".join(ajustes[-5:]))
        else:
            print("Aún no se ve un cambio de pista en la parte reciente del registro.")
    resumen()


def instalar():
    print("===== AHtv · NIVELACIÓN 1 =====")
    config = PUENTE.parent.parent / "Config"
    activo = config / "AHtv_volumen.activo"
    log = config / "Logs/puente_stdout.log"
    inicio = inventario()
    if PUENTE in inicio and b"# AHtv Nivelaci" in PUENTE.read_bytes():
        if activo.is_file():
            estado_volumen(config, log)
            return
        raise RuntimeError("La nivelación ya figura en el puente pero falta la activación.")
    exigir(inicio.get(PUENTE) == ACTUAL and set(inicio.values()) == {ACTUAL, ANTERIOR}
           and len(inicio) == 2, "Deben estar PL 2 y su respaldo PL 1 verificados. Sin cambios.")
    exigir(not activo.exists() and not activo.is_symlink(), "Ya existe una marca de activación.")
    exigir(log.is_file(), "No está disponible el registro del puente.")
    proceso()
    exe, filtro = motor()
    print("FFmpeg comprobado con", filtro)
    codigo = transformar(PUENTE.read_text(encoding="utf8"), exe, filtro)
    compile(codigo, str(PUENTE), "exec")
    offset = log.stat().st_size
    def preparar(s):
        exigir(inventario() == inicio and huella(s.encode()) == ACTUAL, "Cambió el puente antes de instalar.")
        return codigo
    def validar():
        pid = proceso()
        limite = time.monotonic() + 75
        print("Verificando filtros, medición de un vídeo y sincronización de la cola…", flush=True)
        while time.monotonic() < limite:
            if proceso() != pid:
                return False
            with log.open("rb") as f:
                f.seek(offset)
                salida = f.read(1024*1024).decode("utf8", "replace")
            if "AHtv volumen: fallo de prueba." in salida:
                print("OBS no confirmó los filtros de prueba.")
                return False
            controles = {
                "filtros": "AHtv volumen: filtros comprobados. " + pid in salida,
                "medición": "AHtv volumen: medición comprobada. " + pid in salida,
                "cola": "AHtv PL 2 sincronizada con Supabase." in salida,
            }
            if all(controles.values()):
                print("Filtros de OBS, primera medición y PL 2 comprobados.")
                return True
            time.sleep(1)
        print("Sin confirmar", ", ".join(k for k, v in controles.items() if not v))
        return False
    try:
        actualizar(preparar, validar)
    except BaseException:
        resumen()
        raise
    # Solo se aplica en la siguiente apertura de archivo, una vez verificada la rotación.
    exigir(huella(PUENTE.read_bytes()) == huella(codigo.encode()), "No coincide el puente final.")
    activo.touch(mode=0o600, exist_ok=False)
    print("Nivelación activa desde el siguiente vídeo. Objetivo −18 LUFS.")
    print("El análisis del resto de la biblioteca continúa en segundo plano.")
    print("SHA-256", huella(codigo.encode()))


def main():
    import contextlib
    import io
    class Salida(io.StringIO):
        def write(self, texto):
            sys.__stdout__.write(texto)
            sys.__stdout__.flush()
            return super().write(texto)
    buffer = Salida()
    estado = 0
    with contextlib.redirect_stdout(buffer):
        try:
            instalar()
        except (Exception, KeyboardInterrupt) as exc:
            estado = 1
            print("Instalación incompleta.", type(exc).__name__, str(exc)[:240])
        print("===== FIN =====")
    if copiar(buffer.getvalue()):
        print("Resultado copiado y verificado en el portapapeles.")
    else:
        print("No se pudo verificar la copia. El resultado está en la Terminal.")
    return estado


if __name__ == "__main__":
    sys.exit(main())
