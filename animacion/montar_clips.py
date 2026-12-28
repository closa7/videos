#!/usr/bin/env python3
"""Montaje estricto solo-MP4 para Reels verticales (1080x1920, 30 fps, yuv420p).

Reglas:
- Usa EXCLUSIVAMENTE archivos .mp4 ubicados directamente en animacion/assets/.
- Ignora por completo imágenes estáticas (.jpg, .jpeg, .png, .webp, .gif, .bmp, .svg)
  y no realiza ningún fallback a plantillas HTML ni a capturas de HyperFrames.
- Prioriza y exige la secuencia escena1.mp4, escena2.mp4, escena3.mp4, escena4.mp4.
  Si falta alguno o no es un vídeo válido, termina con error claro.
- Normaliza cada clip a 1080x1920 (manteniendo proporción sin deformar), 30 fps,
  yuv420p y audio estéreo 48 kHz (silencio sintético si el clip no trae pista válida).
- Une los clips en secuencia con transiciones xfade cortas (~0.35 s) ajustando
  velocidad/loop/trim para cubrir con exactitud la duración objetivo de la voz.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

REQUIRED_CLIPS = ("escena1.mp4", "escena2.mp4", "escena3.mp4", "escena4.mp4")
IGNORED_IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".svg", ".avif"}
TARGET_W = 1080
TARGET_H = 1920
MAX_SLOWMO_FACTOR = 2.0


def natural_key(name: str) -> list[Any]:
    return [int(part) if part.isdigit() else part.lower() for part in re.split(r"(\d+)", name)]


def run_cmd(cmd: list[str], capture: bool = False) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        cmd,
        check=False,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )
    if result.returncode != 0:
        detail = ""
        if capture:
            detail = f"\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        raise RuntimeError(f"Error ejecutando comando ({result.returncode}): {' '.join(cmd)}{detail}")
    return result


def probe_clip(path: Path, ffprobe_bin: str) -> dict[str, Any]:
    cmd = [
        ffprobe_bin,
        "-v",
        "error",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        str(path),
    ]
    proc = run_cmd(cmd, capture=True)
    data = json.loads(proc.stdout)
    streams = data.get("streams", [])
    fmt = data.get("format", {})

    video_streams = [s for s in streams if s.get("codec_type") == "video"]
    if not video_streams:
        raise RuntimeError(f"El clip '{path.name}' no contiene una pista de vídeo válida.")

    v = video_streams[0]
    width = int(v.get("width") or 0)
    height = int(v.get("height") or 0)
    if width <= 0 or height <= 0:
        raise RuntimeError(f"El clip '{path.name}' tiene dimensiones inválidas ({width}x{height}).")

    duration_raw = v.get("duration") or fmt.get("duration") or 0
    try:
        duration = float(duration_raw)
    except (TypeError, ValueError):
        duration = 0.0
    if duration <= 0.05:
        raise RuntimeError(f"El clip '{path.name}' tiene una duración inválida ({duration}s).")

    has_audio = False
    for s in streams:
        if s.get("codec_type") != "audio":
            continue
        sr = int(s.get("sample_rate") or 0)
        ch = int(s.get("channels") or 0)
        if sr > 0 and ch > 0:
            has_audio = True
            break

    return {
        "path": path,
        "width": width,
        "height": height,
        "duration": duration,
        "has_audio": has_audio,
    }


def discover_clips(assets_dir: Path, required: tuple[str, ...]) -> list[Path]:
    if not assets_dir.is_dir():
        raise RuntimeError(f"No existe el directorio de clips: {assets_dir}")

    ignored_images: list[str] = []
    mp4_by_lower: dict[str, Path] = {}

    for entry in sorted(assets_dir.iterdir(), key=lambda p: natural_key(p.name)):
        if not entry.is_file():
            continue
        suffix = entry.suffix.lower()
        if suffix in IGNORED_IMAGE_EXTS:
            ignored_images.append(entry.name)
            continue
        if suffix == ".mp4":
            mp4_by_lower[entry.name.lower()] = entry

    if ignored_images:
        print(
            f"    Aviso: se ignoran {len(ignored_images)} archivo(s) de imagen estática en "
            f"{assets_dir}: {', '.join(ignored_images)}",
            file=sys.stderr,
        )

    missing = [name for name in required if name.lower() not in mp4_by_lower]
    if missing:
        found = sorted(p.name for p in mp4_by_lower.values())
        raise RuntimeError(
            "Faltan clip(s) MP4 obligatorios en "
            f"{assets_dir}: {', '.join(missing)}. "
            f"Encontrados: {', '.join(found) if found else '(ninguno)'}. "
            "No se permite fallback a imágenes estáticas ni a HTML/HyperFrames."
        )

    ordered: list[Path] = []
    used: set[str] = set()
    for name in required:
        key = name.lower()
        ordered.append(mp4_by_lower[key])
        used.add(key)

    # Cualquier .mp4 adicional en animacion/assets/ se añade al final en orden determinista.
    extras = sorted(
        (p for k, p in mp4_by_lower.items() if k not in used),
        key=lambda p: natural_key(p.name),
    )
    ordered.extend(extras)

    # Verificación estricta final: cero extensiones prohibidas.
    for clip in ordered:
        if clip.suffix.lower() != ".mp4":
            raise RuntimeError(f"Archivo no permitido en el montaje: {clip}")

    return ordered


def atempo_chain(speed: float) -> str:
    """Construye una cadena válida de filtros atempo (cada etapa en [0.5, 2.0])."""
    parts: list[str] = []
    remaining = max(0.05, speed)
    while remaining < 0.5:
        parts.append("atempo=0.5")
        remaining /= 0.5
    while remaining > 2.0:
        parts.append("atempo=2.0")
        remaining /= 2.0
    parts.append(f"atempo={remaining:.6f}")
    return ",".join(parts)


def compute_targets(
    raw_durations: list[float],
    target_total: float,
    fade_dur: float,
) -> tuple[list[float], float]:
    n = len(raw_durations)
    if n == 1:
        return [round(target_total, 4)], 0.0

    # Garantizar que el crossfade cabe holgadamente en todos los clips.
    effective_fade = fade_dur
    min_per_clip = target_total / n
    if min_per_clip <= effective_fade * 2.2:
        effective_fade = max(0.0, round(min_per_clip * 0.25, 3))
    if effective_fade < 0.08:
        effective_fade = 0.0

    required_sum = target_total + (n - 1) * effective_fade
    raw_sum = sum(raw_durations)

    if raw_sum <= 0:
        raise RuntimeError("La suma de duraciones de los clips es 0.")

    # Reparto proporcional respetando la duración relativa de cada escena.
    targets = [round(required_sum * (d / raw_sum), 4) for d in raw_durations]
    # Ajustar error de redondeo en el último clip.
    diff = round(required_sum - sum(targets), 4)
    targets[-1] = round(targets[-1] + diff, 4)

    # Asegurar que ningún clip sea demasiado corto para el xfade elegido.
    if effective_fade > 0 and min(targets) <= effective_fade * 1.5:
        effective_fade = 0.0
        required_sum = target_total
        targets = [round(required_sum * (d / raw_sum), 4) for d in raw_durations]
        targets[-1] = round(targets[-1] + (required_sum - sum(targets)), 4)

    return targets, effective_fade


def normalize_clip(
    info: dict[str, Any],
    target_dur: float,
    fps: int,
    out_path: Path,
    ffmpeg_bin: str,
    keep_audio: bool,
) -> None:
    src: Path = info["path"]
    raw_dur: float = info["duration"]
    has_audio: bool = info["has_audio"] and keep_audio

    stretch = target_dur / raw_dur
    # Si se necesita alargar más allá de MAX_SLOWMO_FACTOR, usamos bucle + recorte limpio.
    if stretch > MAX_SLOWMO_FACTOR:
        loops = max(1, math.ceil(target_dur / raw_dur) - 1)
        pts_factor = 1.0
        audio_speed = 1.0
        loop_args = ["-stream_loop", str(loops)]
        mode = f"loop x{loops + 1} + trim"
    elif stretch > 1.01:
        pts_factor = stretch
        audio_speed = 1.0 / stretch
        loop_args = []
        mode = f"slow-mo {audio_speed:.2f}x"
    elif stretch < 0.99:
        pts_factor = 1.0
        audio_speed = 1.0
        loop_args = []
        mode = f"trim ({raw_dur:.2f}s -> {target_dur:.2f}s)"
    else:
        pts_factor = 1.0
        audio_speed = 1.0
        loop_args = []
        mode = "1.00x"

    print(
        f"    Normalizando {src.name} ({info['width']}x{info['height']}, {raw_dur:.2f}s, "
        f"audio={'sí' if info['has_audio'] else 'no'}) -> {target_dur:.2f}s [{mode}]"
    )

    # Relación 9:16 exacta sin deformar (pad discreto solo si el clip no es 9:16).
    vf_parts = [
        f"setpts={pts_factor:.6f}*PTS",
        f"scale={TARGET_W}:{TARGET_H}:force_original_aspect_ratio=decrease",
        f"pad={TARGET_W}:{TARGET_H}:(ow-iw)/2:(oh-ih)/2:color=0x0b080b",
        "setsar=1",
        f"fps={fps}",
        "format=yuv420p",
        f"trim=duration={target_dur:.4f}",
        "setpts=PTS-STARTPTS",
    ]
    vf = ",".join(vf_parts)

    cmd: list[str] = [ffmpeg_bin, "-y", "-hide_banner", "-loglevel", "error"]
    cmd.extend(loop_args)
    cmd.extend(["-i", str(src)])

    if has_audio:
        af_parts = []
        if abs(audio_speed - 1.0) > 0.01:
            af_parts.append(atempo_chain(audio_speed))
        af_parts.extend(
            [
                "aresample=48000",
                "aformat=sample_fmts=fltp:channel_layouts=stereo",
                f"apad=whole_dur={target_dur:.4f}",
                f"atrim=duration={target_dur:.4f}",
                "asetpts=PTS-STARTPTS",
                "dynaudnorm=f=150:g=15",
            ]
        )
        af = ",".join(af_parts)
        cmd.extend(
            [
                "-map",
                "0:v:0",
                "-map",
                "0:a:0",
                "-vf",
                vf,
                "-af",
                af,
            ]
        )
    else:
        cmd.extend(
            [
                "-f",
                "lavfi",
                "-t",
                f"{target_dur:.4f}",
                "-i",
                "anullsrc=channel_layout=stereo:sample_rate=48000",
                "-map",
                "0:v:0",
                "-map",
                "1:a:0",
                "-vf",
                vf,
            ]
        )

    cmd.extend(
        [
            "-t",
            f"{target_dur:.4f}",
            "-c:v",
            "libx264",
            "-preset",
            "medium",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-c:a",
            "aac",
            "-b:a",
            "128k",
            "-ar",
            "48000",
            "-ac",
            "2",
            "-movflags",
            "+faststart",
            str(out_path),
        ]
    )
    run_cmd(cmd)


def assemble_clips(
    norm_paths: list[Path],
    norm_durations: list[float],
    fade_dur: float,
    fps: int,
    output_path: Path,
    ffmpeg_bin: str,
) -> None:
    n = len(norm_paths)
    if n == 1:
        run_cmd(
            [
                ffmpeg_bin,
                "-y",
                "-hide_banner",
                "-loglevel",
                "error",
                "-i",
                str(norm_paths[0]),
                "-c",
                "copy",
                str(output_path),
            ]
        )
        return

    if fade_dur <= 0:
        print("    Uniendo clips con concat demuxer (corte seco)...")
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as lst:
            list_path = Path(lst.name)
            for p in norm_paths:
                escaped = str(p.resolve()).replace("'", "'\\''")
                lst.write(f"file '{escaped}'\n")
        try:
            run_cmd(
                [
                    ffmpeg_bin,
                    "-y",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-f",
                    "concat",
                    "-safe",
                    "0",
                    "-i",
                    str(list_path),
                    "-c:v",
                    "libx264",
                    "-preset",
                    "medium",
                    "-crf",
                    "18",
                    "-pix_fmt",
                    "yuv420p",
                    "-r",
                    str(fps),
                    "-c:a",
                    "aac",
                    "-b:a",
                    "128k",
                    "-ar",
                    "48000",
                    "-ac",
                    "2",
                    "-movflags",
                    "+faststart",
                    str(output_path),
                ]
            )
        finally:
            list_path.unlink(missing_ok=True)
        return

    print(f"    Uniendo {n} clips con transiciones xfade ({fade_dur:.2f}s fade)...")
    cmd: list[str] = [ffmpeg_bin, "-y", "-hide_banner", "-loglevel", "error"]
    for p in norm_paths:
        cmd.extend(["-i", str(p)])

    filters: list[str] = []
    # Forzar timebase uniforme antes de xfade.
    for i in range(n):
        filters.append(f"[{i}:v]settb=AVTB,fps={fps},format=yuv420p[v{i}]")
        filters.append(f"[{i}:a]aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo[a{i}]")

    cur_v = "v0"
    cur_a = "a0"
    accum_dur = norm_durations[0]
    for i in range(1, n):
        offset = max(0.0, accum_dur - fade_dur)
        next_v = f"vx{i}" if i < n - 1 else "vout"
        next_a = f"ax{i}" if i < n - 1 else "aout"
        filters.append(
            f"[{cur_v}][v{i}]xfade=transition=fade:duration={fade_dur:.3f}:offset={offset:.4f}[{next_v}]"
        )
        filters.append(
            f"[{cur_a}][a{i}]acrossfade=d={fade_dur:.3f}:c1=tri:c2=tri[{next_a}]"
        )
        cur_v = next_v
        cur_a = next_a
        accum_dur = offset + norm_durations[i]

    cmd.extend(
        [
            "-filter_complex",
            ";".join(filters),
            "-map",
            "[vout]",
            "-map",
            "[aout]",
            "-c:v",
            "libx264",
            "-preset",
            "medium",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-c:a",
            "aac",
            "-b:a",
            "128k",
            "-ar",
            "48000",
            "-ac",
            "2",
            "-movflags",
            "+faststart",
            str(output_path),
        ]
    )
    run_cmd(cmd)


def main() -> int:
    parser = argparse.ArgumentParser(description="Montaje estricto solo-MP4 para Reels 9:16.")
    parser.add_argument("--assets-dir", default="animacion/assets", help="Directorio de clips MP4.")
    parser.add_argument("--output", default="salida/animacion.mp4", help="Vídeo montado de salida.")
    parser.add_argument("--target-duration", type=float, required=True, help="Duración objetivo (s).")
    parser.add_argument("--fps", type=int, default=30, help="Frame rate de salida (por defecto 30).")
    parser.add_argument("--xfade", type=float, default=0.35, help="Duración de transición xfade (s).")
    parser.add_argument("--manifest", default="salida/clips_usados.json", help="Manifiesto de auditoría.")
    parser.add_argument(
        "--required-clips",
        default=",".join(REQUIRED_CLIPS),
        help="Lista separada por comas de clips MP4 obligatorios en orden.",
    )
    parser.add_argument(
        "--keep-clip-audio",
        action="store_true",
        help="Conserva la pista de audio original de los clips normalizada.",
    )
    args = parser.parse_args()

    if args.target_duration <= 0.5:
        raise RuntimeError(f"Duración objetivo inválida: {args.target_duration}s")

    ffmpeg_bin = os.environ.get("FFMPEG_BIN", "ffmpeg")
    ffprobe_bin = os.environ.get("HYPERFRAMES_FFPROBE_PATH") or os.environ.get("FFPROBE_BIN", "ffprobe")

    assets_dir = Path(args.assets_dir)
    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    required = tuple(item.strip() for item in args.required_clips.split(",") if item.strip())

    clips = discover_clips(assets_dir, required)
    print(f"    Clips MP4 seleccionados ({len(clips)}): {', '.join(c.name for c in clips)}")

    infos = [probe_clip(c, ffprobe_bin) for c in clips]
    raw_durations = [i["duration"] for i in infos]
    target_durations, effective_fade = compute_targets(raw_durations, args.target_duration, max(0.0, args.xfade))

    with tempfile.TemporaryDirectory(prefix="montaje_mp4_") as tmp:
        tmp_dir = Path(tmp)
        norm_paths: list[Path] = []
        norm_actual_durations: list[float] = []
        for idx, (info, t_dur) in enumerate(zip(infos, target_durations), start=1):
            norm_path = tmp_dir / f"norm_{idx:02d}_{info['path'].stem}.mp4"
            normalize_clip(
                info=info,
                target_dur=t_dur,
                fps=args.fps,
                out_path=norm_path,
                ffmpeg_bin=ffmpeg_bin,
                keep_audio=args.keep_clip_audio,
            )
            norm_info = probe_clip(norm_path, ffprobe_bin)
            norm_paths.append(norm_path)
            norm_actual_durations.append(norm_info["duration"])

        assemble_clips(
            norm_paths=norm_paths,
            norm_durations=norm_actual_durations,
            fade_dur=effective_fade,
            fps=args.fps,
            output_path=output_path,
            ffmpeg_bin=ffmpeg_bin,
        )

    out_info = probe_clip(output_path, ffprobe_bin)
    manifest_data = {
        "mode": "mp4_only",
        "ignored_image_extensions": sorted(IGNORED_IMAGE_EXTS),
        "clips_used": [str(c) for c in clips],
        "raw_durations_sec": [round(d, 3) for d in raw_durations],
        "normalized_durations_sec": [round(d, 3) for d in target_durations],
        "xfade_sec": effective_fade,
        "output": str(output_path),
        "output_width": out_info["width"],
        "output_height": out_info["height"],
        "output_duration_sec": round(out_info["duration"], 3),
    }
    manifest_path = Path(args.manifest)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(manifest_data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    # Comprobación estricta del manifiesto: ningún archivo de imagen permitido.
    for used in manifest_data["clips_used"]:
        if Path(used).suffix.lower() != ".mp4":
            raise RuntimeError(f"Auditoría fallida: archivo no-MP4 registrado: {used}")

    print(
        f"    Montaje MP4 completado: {output_path} "
        f"({out_info['width']}x{out_info['height']}, {out_info['duration']:.2f}s, "
        f"xfade={effective_fade:.2f}s)"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"ERROR [montar_clips.py]: {exc}", file=sys.stderr)
        raise SystemExit(1)
