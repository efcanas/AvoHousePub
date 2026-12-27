#!/usr/bin/env python3
"""Rotación local de AHtv_Puente.py para macOS. Sin procesos residentes."""
import argparse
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


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("actual")
    parser.add_argument("anterior")
    args=parser.parse_args()
    try:
        limpiar(args.actual,args.anterior)
    except Exception as e:
        print("Limpieza incompleta:",type(e).__name__,str(e)[:220])
        raise SystemExit(1)
