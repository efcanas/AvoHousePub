#!/usr/bin/env python3
"""AHtv. Consulta por defecto. --lufs -16, --lufs -17 y --lufs -18 fijan el objetivo de música."""
import ast
import json
import math
import sqlite3
import sys
import unicodedata
from contextlib import closing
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


# Solo cambia el valor de "musica". La referencia incluye
# el código, las rutas de la instalación y la configuración de Nivelación 1.
NIVEL_1 = "73cde824d3b11f81a191ba28c49947793b97e1646ee8d120966361af71fc43f4"
NIVEL_17 = "958e8fb8a08c9569a36116d2c3a424305f642ee6c4db4132d985fe59b1ad82c3"
PL_2 = "bd22e950f0d871b72326979cc1e91feb1615e3f7359b32298c2e7194babc5588"
ANTES = '_NIVEL_OBJETIVOS = {"musica": -18.0, "karaoke": -18.0, "promo": -18.0}'
LINEAS = {n: ANTES.replace('"musica": -18.0', f'"musica": {n}.0').encode()
          for n in (-18, -17, -16)}


def opciones(datos):
    exigir(sum(datos.count(linea) for linea in LINEAS.values()) == 1,
           "No se reconoce el objetivo de Nivelación 1.")
    actual = next(linea for linea in LINEAS.values() if linea in datos)
    versiones = {n: datos.replace(actual, linea, 1) for n, linea in LINEAS.items()}
    exigir(huella(versiones[-18]) == NIVEL_1 and huella(versiones[-17]) == NIVEL_17,
           "El puente no corresponde a la versión comprobada.")
    return versiones


def funciones(datos, meta, raiz):
    # Usar exclusivamente la lógica de cálculo del puente de huella conocida.
    # No se inicia otro puente ni se abren conexiones de OBS o Supabase.
    exigir(opciones(datos)[meta] == datos, "El objetivo instalado es distinto.")
    constantes = {"EXTENSIONES_VIDEO", "_NIVEL_OBJETIVOS", "_nivel_PICO_MAX", "_nivel_REALCE_MAX"}
    funciones = {"_nivel_tipo", "_nivel_ganancia", "_nivel_firma", "_nivel_ajuste", "_nivel_rutas"}
    g = {"os": os, "math": math, "Path": Path, "_nivel_memoria": {},
         "CARPETA_MUSICA": raiz / "Música", "CARPETA_PROMOS": raiz / "Promos"}
    for n in ast.parse(datos.decode("utf8")).body:
        if isinstance(n, ast.Assign) and len(n.targets) == 1 and getattr(n.targets[0],"id",None) in constantes:
            g[n.targets[0].id] = ast.literal_eval(n.value)
        if isinstance(n, ast.FunctionDef) and n.name in funciones:
            exec(compile(ast.Module(body=[n], type_ignores=[]), "nivelacion", "exec"), g)
    exigir(constantes | funciones <= set(g), "No se encontraron las funciones de nivelación.")
    exigir(g["_nivel_PICO_MAX"] == -2 and g["_nivel_REALCE_MAX"] == 6,
           "Han cambiado los límites de protección.")
    return g


def probar(datos, meta, raiz):
    g = funciones(datos, meta, raiz)
    # Prueba aislada. La firma simulada nunca se guarda en la base de datos.
    g["_nivel_firma"] = lambda p: (1, 2, 3, 4)
    for carpeta, objetivo in (("Música", meta), ("Música/Malucas", meta),
                              ("Música/Karaoke", -18), ("Promos", -18)):
        p = (raiz / carpeta).resolve() / "prueba.mp4"
        for i, tp, ajuste in ((-12.0, -4.0, (objetivo+12.0, "medido")),
                              (-22.7, -5.9, (3.9, "pico")), (-26.0, -12.0, (6.0, "tope"))):
            g["_nivel_memoria"][str(p)] = ((1,2,3,4), i, tp)
            exigir(g["_nivel_ajuste"](p) == ajuste, "Falló la comprobación de " + carpeta)
        g["_nivel_memoria"].clear()
        exigir(g["_nivel_ajuste"](p) == (-6.0, "provisional"), "Cambió el ajuste provisional.")


def cobertura(config, raiz, datos, meta, destino):
    g = funciones(datos, meta, raiz)
    bd = config / "AHtv_volumen_v1.sqlite3"
    exigir(bd.is_file(), "No se encontró la base de mediciones.")
    with closing(sqlite3.connect(bd.as_uri()+"?mode=ro", uri=True, timeout=4)) as db:
        for ruta, tam, fecha, ino, cambio, i, tp in db.execute(
                "SELECT ruta,tam,fecha,ino,cambio,lufs,pico FROM niveles"):
            if i is not None and tp is not None and math.isfinite(i) and math.isfinite(tp):
                g["_nivel_memoria"][ruta] = ((tam,fecha,ino,cambio), i, tp)
    nombres = ("Música principal","Malucas","Karaoke local","Promos","Otras subcarpetas de música")
    cuenta = {n:[0,0] for n in nombres}
    inferior, superior = sorted((meta, destino))
    if inferior == superior:
        inferior, superior = (-18, -17) if meta == -18 else (-17, -16)
    def ajuste(dato, objetivo):
        return max(-30.0, g["_nivel_ganancia"](dato[1], dato[2], objetivo)[0])

    mejoras = [0,0,0]
    musica = g["CARPETA_MUSICA"].resolve()
    malucas = (musica / "Malucas").resolve()
    for archivo in g["_nivel_rutas"]():
        try:
            if archivo.is_symlink() or not archivo.is_file():
                continue
            p = archivo.resolve()
            tipo = g["_nivel_tipo"](p)
            if not tipo:
                continue
            grupo = (2 if tipo == "karaoke" else 3 if tipo == "promo" else
                     0 if p.parent == musica else 1 if malucas in p.parents else 4)
            c = cuenta[nombres[grupo]]
            c[1] += 1
            dato = g["_nivel_memoria"].get(str(p))
            if not dato or g["_nivel_firma"](p) != dato[0]:
                continue
            c[0] += 1
            if tipo == "musica":
                cambio = round(ajuste(dato, superior) - ajuste(dato, inferior), 1)
                mejoras[0 if cambio == superior-inferior else 1 if cambio > 0 else 2] += 1
        except OSError:
            continue
    print("Mediciones vigentes / vídeos encontrados")
    for nombre, (listos, total) in cuenta.items():
        if total or nombre != nombres[-1]:
            print(f"  {nombre} · {listos}/{total}")
    if destino < meta:
        print(f"Simulación de {meta} a {destino} LUFS en la música medida · {destino-meta} dB en {mejoras[0]}, "
              f"bajada parcial en {mejoras[1]}, sin bajada en {mejoras[2]}.")
    else:
        print(f"Simulación de {inferior} a {superior} LUFS en la música medida · +{superior-inferior} dB en {mejoras[0]}, "
              f"subida parcial en {mejoras[1]}, sin subida en {mejoras[2]}.")
    return sum(mejoras)


def instalar():
    modo = tuple(sys.argv[1:]) or ("--estado",)
    niveles = {("--lufs",str(n)): n for n in LINEAS}
    exigir(modo in niveles or modo in (("--estado",), ("--subir",), ("--volver",)),
           "Usa --estado o --lufs con -16, -17 o -18.")
    print("===== AHtv · VOLUMEN DE MÚSICA =====")
    config = PUENTE.parent.parent / "Config"
    estado = config / "ahtv_repertorio_estado.json"
    raiz = PUENTE.parent.parent
    if estado.is_file():
        raiz = Path(json.loads(estado.read_text(encoding="utf8")).get("media_root") or raiz)
    raiz = raiz.expanduser().resolve()
    exigir((raiz/"Música").is_dir(), "No se encontró la biblioteca.")
    inicio = inventario()
    raw = PUENTE.read_bytes()
    versiones = opciones(raw)
    actual = next(n for n, codigo in versiones.items() if raw == codigo)
    niveles.update({("--subir",): max(actual,-17), ("--volver",): -18, ("--estado",): actual})
    destino = niveles[modo]
    print(f"Objetivos actuales · Música y Malucas {actual} LUFS · Karaoke y Promos −18 LUFS")
    n = cobertura(config, raiz, raw, actual, destino)
    if destino == actual:
        print("Sin cambios ni reinicio.")
        return
    exigir(n > 0, "No hay mediciones de música vigentes. Sin cambios.")
    exigir((config/"AHtv_volumen.activo").is_file() and not (config/"AHtv_volumen.pausa").exists(),
           "La nivelación está desactivada o en pausa. Sin cambios.")
    previo = [v for k,v in inicio.items() if k != PUENTE]
    permitidas = {huella(codigo) for nivel, codigo in versiones.items() if nivel != actual}
    if actual == -18:
        permitidas.add(PL_2)
    exigir(len(previo)==1 and previo[0] in permitidas, "No se reconoció el respaldo anterior. Sin cambios.")
    log = config / "Logs/puente_stdout.log"
    nuevo = versiones[destino]
    probar(nuevo, destino, raiz)
    offset = log.stat().st_size

    def transformar(s):
        exigir(inventario()==inicio and s.encode("utf8")==raw, "El puente cambió durante la prueba.")
        return nuevo.decode("utf8")

    def validar():
        pid = proceso()
        fin = time.monotonic() + 75
        print("Comprobando el nuevo proceso, la nivelación y la cola…", flush=True)
        while time.monotonic() < fin:
            if proceso() != pid:
                return False
            with log.open("rb") as f:
                f.seek(offset)
                lineas = f.read(1024*1024).decode("utf8","replace").splitlines()
            if any("AHtv volumen: ajuste no confirmado." in s for s in lineas):
                return False
            if ("AHtv volumen: medición comprobada. "+pid in lineas and
                    any(s.startswith("AHtv PL 2 sincronizada con Supabase.") for s in lineas)):
                probar(PUENTE.read_bytes(), destino, raiz)
                print("Cálculo, límites, lectura de mediciones y sincronización de PL comprobados.")
                return True
            time.sleep(1)
        return False

    try:
        actualizar(transformar, validar)
    except BaseException:
        resumen()
        raise
    print(f"Objetivo desde la siguiente pista de música o Malucas · {destino} LUFS")
    print("Karaoke y Promos siguen en −18 LUFS. Mediciones conservadas.")
    print("SHA-256", huella(nuevo))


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
