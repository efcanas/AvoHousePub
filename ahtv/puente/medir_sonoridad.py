#!/usr/bin/env python3
"""Prueba local de AHtv. Lee la banda de audio y simula ganancias, sin tocar OBS."""
import json
import math
import os
from pathlib import Path
import random
import re
import shutil
import statistics
import subprocess
import sys
import time
import unicodedata

BASE = Path.home() / "Desktop/AHtv"
EXTENSIONES = set(".mp4 .mov .m4v .mkv .avi .webm .mpg .mpeg .mts .m2ts .wmv .flv".split())
MUESTRA = 20
PICO_MAX = -2.0
REALCE_MAX = 6.0
PRUEBAS = (-16, -18, -20)
FILTROS = {
    "ebur128": "ebur128=peak=true:dualmono=true:framelog=verbose",
    "loudnorm": "loudnorm=I=-18:TP=-2:LRA=11:dual_mono=true:print_format=json",
}


class Omitir(Exception):
    pass


def nombre(ruta):
    texto = unicodedata.normalize("NFC", ruta.name)
    return "".join(c if c.isprintable() else " " for c in texto)


def carpeta_musica():
    # El estado de la PL indica dónde está la biblioteca, sin leer credenciales.
    estado = BASE / "Config/ahtv_repertorio_estado.json"
    raiz = os.environ.get("AHTV_MEDIA_ROOT")
    if not raiz and estado.is_file():
        try:
            datos = json.loads(estado.read_text(encoding="utf-8"))
            if isinstance(datos, dict):
                raiz = datos.get("media_root")
        except (ValueError, OSError):
            pass
    carpeta = Path(raiz or BASE).expanduser() / "Música"
    if not carpeta.is_dir():
        raise RuntimeError("No encontré la carpeta Música. Revisa la raíz multimedia de AHtv.")
    return carpeta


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


def ganancia(i, tp, objetivo):
    deseada = objetivo - i
    disponible = PICO_MAX - tp
    db = min(deseada, disponible, REALCE_MAX)
    motivo = ""
    if db < deseada - 1e-6:
        motivo = "pico" if disponible <= REALCE_MAX else "tope"
    # Redondear hacia abajo evita superar los límites al usar décimas de dB.
    return math.floor(db * 10 + 1e-7) / 10, motivo


def informe(filas):
    niveles = [i for _, i, _, _ in filas]
    texto = [
        "Sonoridad original en LUFS (mínima / mediana / máxima)",
        f"{min(niveles):.1f} / {statistics.median(niveles):.1f} / {max(niveles):.1f}",
        f"Diferencia entre extremos {max(niveles)-min(niveles):.1f} LU",
        f"Pico verdadero máximo {max(tp for _, _, tp, _ in filas):+.1f} dBTP",
        "",
        "Simulación con ganancia fija por vídeo, máximo +6 dB y techo de −2 dBTP.",
    ]
    for objetivo in PRUEBAS:
        finales, motivos = [], []
        for _, i, tp, _ in filas:
            db, motivo = ganancia(i, tp, objetivo)
            finales.append(i + db)
            motivos.append(motivo)
        cerca = sum(abs(v - objetivo) <= 1.000001 for v in finales)
        texto.append(f"{objetivo} LUFS  |  {cerca}/{len(filas)} dentro de ±1 LU  |  "
                     f"diferencia {max(finales) - min(finales):.1f} LU  |  "
                     f"por pico {motivos.count('pico')}  |  por tope {motivos.count('tope')}")
    texto += ["", "De menor a mayor sonoridad. Ajuste simulado para −18 LUFS.",
              "LUFS  |  dBTP  |  LRA (LU)  |  Ajuste (dB)  |  Vídeo"]
    for archivo, i, tp, lra in sorted(filas, key=lambda f: f[1]):
        db, motivo = ganancia(i, tp, -18)
        limite = " (" + motivo + ")" if motivo else ""
        texto.append(f"{i:5.1f} | {tp:+5.1f} | {lra:5.1f} | {db:+5.1f}{limite} | {archivo}")
    return texto


def ejecutar():
    inicio = time.monotonic()
    try:
        os.nice(12)
    except OSError:
        pass
    carpeta = carpeta_musica()
    archivos = [p for p in carpeta.iterdir() if p.suffix.lower() in EXTENSIONES
                and not p.name.startswith(".") and not p.is_symlink()
                and not p.stem.lower().endswith((".part", ".tmp", ".temp"))
                and p.is_file()]
    if not archivos:
        raise RuntimeError("No hay vídeos en el nivel principal de Música.")
    exe, filtro = motor()
    print(f"FFmpeg listo. Se medirán hasta {MUESTRA} vídeos de Música, uno a la vez.", flush=True)
    random.SystemRandom().shuffle(archivos)
    filas, omitidos = [], []
    for p in archivos:
        if len(filas) == MUESTRA or len(omitidos) >= MUESTRA:
            break
        print(f"[{len(filas)+1:02d}/{MUESTRA}] {nombre(p)}", flush=True)
        try:
            antes = p.stat()
            if not antes.st_size:
                raise Omitir("archivo vacío")
            valores = medir(exe, filtro, ["-protocol_whitelist", "file,pipe", "-i", str(p)], 180)
            despues = p.stat()
            if (antes.st_ino, antes.st_size, antes.st_mtime_ns) != (
                    despues.st_ino, despues.st_size, despues.st_mtime_ns):
                raise Omitir("archivo en modificación")
            filas.append((nombre(p), *valores))
        except (Omitir, OSError) as exc:
            motivo = str(exc) if isinstance(exc, Omitir) else "lectura no disponible"
            print(f"  Omitido por {motivo}.", flush=True)
            omitidos.append(f"{nombre(p)} ({motivo})")
    texto = [f"Muestra aleatoria de Música con FFmpeg ({filtro})",
             f"Vídeos medidos {len(filas)}/{MUESTRA} de {len(archivos)} disponibles. "
             f"Tiempo {time.monotonic() - inicio:.1f} s."]
    if filas:
        texto.extend(informe(filas))
    else:
        texto.append("No se obtuvo ninguna medición válida.")
    if omitidos:
        texto.extend(["", "Omitidos durante el muestreo", *omitidos])
    return texto, len(filas)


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


def main():
    try:
        lineas, correctas = ejecutar()
    except KeyboardInterrupt:
        print("\nPrueba interrumpida. Se conserva el portapapeles.")
        return 130
    except (RuntimeError, OSError, ValueError) as exc:
        lineas, correctas = [f"No se completó la prueba. {exc}"], 0
    resultado = "\n".join(["===== AHtv · PRUEBA DE VOLUMEN =====", *lineas,
                            "Sin cambios en OBS, el puente o los vídeos.", "===== FIN =====", ""])
    print("\n" + resultado, flush=True)
    if sys.platform == "darwin":
        if copiar(resultado):
            print("Informe copiado y verificado en el portapapeles.")
        else:
            print("No pude verificar el portapapeles. Copia el informe que aparece arriba.")
    return 0 if correctas else 1


if __name__ == "__main__":
    sys.exit(main())
