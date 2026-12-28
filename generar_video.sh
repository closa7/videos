#!/usr/bin/env bash
set -euo pipefail

# Pipeline automático de vídeo vertical (Instagram Reels 1080x1920, 9:16):
#   1. Edge-TTS    -> salida/voz.mp3
#   2. Whisper     -> salida/voz.srt
#   3. HyperFrames -> salida/animacion.mp4
#   4. FFmpeg      -> salida/video_final.mp4
#
# Uso:
#   ./generar_video.sh guiones/guion2.txt
#   VOZ=es-ES-ElviraNeural ./generar_video.sh guiones/guion2.txt

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

VOZ="${VOZ:-es-ES-AlvaroNeural}"
WHISPER_MODEL="${WHISPER_MODEL:-tiny}"
FPS="${FPS:-30}"
RESOLUTION="${RESOLUTION:-portrait}"
HYPERFRAMES_VERSION="${HYPERFRAMES_VERSION:-0.10.80}"

if command -v python3.12 >/dev/null 2>&1; then
  PYTHON_BIN="${PYTHON_BIN:-python3.12}"
else
  PYTHON_BIN="${PYTHON_BIN:-python3}"
fi

# Soporte opcional para ffprobe en macOS Intel (~/bin/ffprobe)
if [ -z "${HYPERFRAMES_FFPROBE_PATH:-}" ] && [ -x "$HOME/bin/ffprobe" ]; then
  export HYPERFRAMES_FFPROBE_PATH="$HOME/bin/ffprobe"
fi
FFPROBE_BIN="${HYPERFRAMES_FFPROBE_PATH:-ffprobe}"

# Determinar el guion de entrada
if [ "${1:-}" != "" ]; then
  GUION="$1"
else
  GUION="$(ls -t guiones/*.txt 2>/dev/null | head -n 1 || true)"
fi

if [ -z "$GUION" ] || [ ! -f "$GUION" ]; then
  echo "Error: no se encontró el guion '${GUION:-guiones/*.txt}'." >&2
  exit 1
fi

echo "==> Guion: $GUION"
echo "==> Voz: $VOZ | Whisper: $WHISPER_MODEL | Formato: $RESOLUTION (${FPS}fps)"

mkdir -p salida
rm -f salida/voz.mp3 salida/voz.srt salida/animacion.mp4 salida/video_final.mp4
rm -rf salida/_hf_build

# 1. Voz (Edge-TTS)
echo "==> [1/4] Generando voz con Edge-TTS..."
"$PYTHON_BIN" -m edge_tts \
  --voice "$VOZ" \
  --file "$GUION" \
  --write-media salida/voz.mp3

DURACION="$("$FFPROBE_BIN" -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 salida/voz.mp3)"
echo "    Duración del audio: ${DURACION}s"

# 2. Subtítulos (Whisper)
echo "==> [2/4] Generando subtítulos SRT con Whisper..."
"$PYTHON_BIN" -m whisper salida/voz.mp3 \
  --language Spanish \
  --model "$WHISPER_MODEL" \
  --output_format srt \
  --output_dir salida/

# 3. Preparar copia temporal de animacion/ ajustando duración al audio (sin ensuciar git)
echo "==> [3/4] Renderizando animación vertical (1080x1920) con HyperFrames..."
mkdir -p salida/_hf_build
for item in index.html hyperframes.json meta.json package.json assets compositions; do
  if [ -e "animacion/$item" ]; then
    cp -R "animacion/$item" "salida/_hf_build/$item"
  fi
done

# Si el audio dura más que la duración base de animacion/index.html, extender #root y
# los clips que llegaban al final para que no se corte la locución al unir con FFmpeg.
"$PYTHON_BIN" - "$DURACION" "salida/_hf_build/index.html" <<'PY'
import re
import sys
from pathlib import Path

audio_dur = float(sys.argv[1])
target_dur = round(audio_dur + 0.05, 3)
index_path = Path(sys.argv[2])
html = index_path.read_text(encoding="utf-8")

root_match = re.search(r'(id="root"[^>]*data-duration=")([0-9.]+)(")', html)
if not root_match:
    print("    Aviso: no se encontró data-duration en #root; se conserva la duración original.")
    sys.exit(0)

orig_dur = float(root_match.group(2))
print(f"    Duración base HTML: {orig_dur}s -> Duración objetivo: {target_dur}s")

if target_dur > orig_dur:
    def extend_clip(match):
        prefix, start_s, mid, dur_s, suffix = match.groups()
        start = float(start_s)
        dur = float(dur_s)
        if abs((start + dur) - orig_dur) < 0.25:
            new_dur = round(target_dur - start, 3)
            return f"{prefix}{start_s}{mid}{new_dur}{suffix}"
        return match.group(0)

    # Extender #root
    html = re.sub(
        r'(id="root"[^>]*data-duration=")([0-9.]+)(")',
        lambda m: f"{m.group(1)}{target_dur}{m.group(3)}",
        html,
        count=1,
    )
    # Extender clips que terminaban al final del timeline
    html = re.sub(
        r'(data-start=")([0-9.]+)("\s+data-duration=")([0-9.]+)(")',
        extend_clip,
        html,
    )
    # Mantener viva la línea de tiempo GSAP hasta target_dur
    hold_snippet = (
        f'tl.to({{}}, {{ duration: {round(target_dur - orig_dur, 3)} }}, {orig_dur});\n'
        '      window.__timelines["main"] = tl;'
    )
    html = html.replace('window.__timelines["main"] = tl;', hold_snippet, 1)
    index_path.write_text(html, encoding="utf-8")
PY

RENDER_ARGS=(
  --resolution "$RESOLUTION"
  --fps "$FPS"
  --output ../animacion.mp4
)
if [ "${NO_BROWSER_GPU:-0}" = "1" ] || [ "$(uname -s)" = "Linux" ]; then
  RENDER_ARGS+=(--no-browser-gpu)
fi

(
  cd salida/_hf_build
  npx --yes "hyperframes@${HYPERFRAMES_VERSION}" render "${RENDER_ARGS[@]}"
)

# 4. Montaje final (FFmpeg) con subtítulos quemados en zona segura de Reels
echo "==> [4/4] Montando salida/video_final.mp4 con FFmpeg..."
if [ "$(uname -s)" = "Darwin" ]; then
  SUB_FONT="Arial"
else
  SUB_FONT="DejaVu Sans"
fi

ffmpeg -y \
  -i salida/animacion.mp4 \
  -i salida/voz.mp3 \
  -vf "subtitles=salida/voz.srt:force_style='FontName=${SUB_FONT},FontSize=11,Bold=1,PrimaryColour=&H00FFFFFF,OutlineColour=&H000B080B,BackColour=&HAA0B080B,BorderStyle=3,Outline=1,Shadow=0,MarginV=34,MarginL=22,MarginR=22,Alignment=2'" \
  -c:v libx264 \
  -preset medium \
  -crf 18 \
  -pix_fmt yuv420p \
  -c:a aac \
  -b:a 128k \
  -ar 48000 \
  -shortest \
  -movflags +faststart \
  salida/video_final.mp4

rm -rf salida/_hf_build

echo "==> Listo: salida/video_final.mp4"
"$FFPROBE_BIN" -v error \
  -show_entries format=duration,size:stream=codec_name,codec_type,width,height,r_frame_rate \
  -of default=noprint_wrappers=1 \
  salida/video_final.mp4
ls -lh salida/voz.mp3 salida/voz.srt salida/animacion.mp4 salida/video_final.mp4
