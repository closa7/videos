#!/usr/bin/env bash
set -euo pipefail

# Pipeline automático de vídeo vertical (Instagram Reels 1080x1920, 9:16) SOLO MP4:
#   1. Edge-TTS                    -> salida/voz.mp3
#   2. Whisper                     -> salida/voz.srt
#   3. animacion/montar_clips.py   -> salida/animacion.mp4 (EXCLUSIVAMENTE .mp4 de animacion/assets/)
#   4. FFmpeg                      -> salida/video_final.mp4 (voz + música opcional + subtítulos Reels)
#
# Sin fallback a imágenes estáticas (.jpg, .jpeg, .png, .webp) ni a plantillas HTML/HyperFrames.
#
# Uso:
#   ./generar_video.sh guiones/reel_maquillaje_lujo.txt
#   VOZ=es-ES-ElviraNeural ./generar_video.sh guiones/reel_maquillaje_lujo.txt
#   MUSIC_FILE=animacion/assets/musica.mp3 ./generar_video.sh guiones/reel_maquillaje_lujo.txt

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

VOZ="${VOZ:-es-ES-AlvaroNeural}"
WHISPER_MODEL="${WHISPER_MODEL:-tiny}"
FPS="${FPS:-30}"
XFADE_SEC="${XFADE_SEC:-0.35}"
REQUIRED_CLIPS="${REQUIRED_CLIPS:-escena1.mp4,escena2.mp4,escena3.mp4,escena4.mp4}"
KEEP_CLIP_AUDIO="${KEEP_CLIP_AUDIO:-0}"
CLIP_AUDIO_VOLUME="${CLIP_AUDIO_VOLUME:-0.15}"
MUSIC_VOLUME="${MUSIC_VOLUME:-0.12}"
SUB_MARGIN_V="${SUB_MARGIN_V:-44}"
SUB_FONT_SIZE="${SUB_FONT_SIZE:-10}"

if command -v python3.12 >/dev/null 2>&1; then
  PYTHON_BIN="${PYTHON_BIN:-python3.12}"
else
  PYTHON_BIN="${PYTHON_BIN:-python3}"
fi

# Soporte opcional para ffprobe en macOS Intel (~/bin/ffprobe)
if [ -z "${HYPERFRAMES_FFPROBE_PATH:-}" ] && [ -x "$HOME/bin/ffprobe" ]; then
  export HYPERFRAMES_FFPROBE_PATH="$HOME/bin/ffprobe"
fi
export FFPROBE_BIN="${HYPERFRAMES_FFPROBE_PATH:-${FFPROBE_BIN:-ffprobe}}"
export FFMPEG_BIN="${FFMPEG_BIN:-ffmpeg}"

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

# Verificación preventiva estricta: ningún clip obligatorio puede faltar.
echo "==> Verificando clips MP4 reales en animacion/assets/ (ignorando cualquier imagen estática)..."
IFS=',' read -r -a REQ_ARRAY <<< "$REQUIRED_CLIPS"
for req_name in "${REQ_ARRAY[@]}"; do
  req_trimmed="$(echo "$req_name" | xargs)"
  if [ ! -f "animacion/assets/$req_trimmed" ]; then
    echo "Error: falta el clip obligatorio 'animacion/assets/$req_trimmed'." >&2
    echo "       Este pipeline usa EXCLUSIVAMENTE archivos .mp4 en animacion/assets/ y no admite fallback a .jpg/.jpeg/.png/.webp ni a HTML." >&2
    exit 1
  fi
done

echo "==> Guion: $GUION"
echo "==> Voz: $VOZ | Whisper: $WHISPER_MODEL | Salida: 1080x1920 @ ${FPS}fps | xfade: ${XFADE_SEC}s"

mkdir -p salida
rm -f salida/voz.mp3 salida/voz.srt salida/animacion.mp4 salida/video_final.mp4 salida/clips_usados.json
rm -rf salida/_hf_build

# 1. Voz (Edge-TTS)
echo "==> [1/4] Generando voz con Edge-TTS..."
"$PYTHON_BIN" -m edge_tts \
  --voice "$VOZ" \
  --file "$GUION" \
  --write-media salida/voz.mp3

DURACION="$("$FFPROBE_BIN" -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 salida/voz.mp3)"
TARGET_DUR="$("$PYTHON_BIN" -c "import sys; print(round(float(sys.argv[1]) + 0.15, 3))" "$DURACION")"
echo "    Duración de voz: ${DURACION}s | Duración objetivo vídeo: ${TARGET_DUR}s"

# 2. Subtítulos (Whisper, ajustados a 2 líneas cortas para Reels 9:16)
echo "==> [2/4] Generando subtítulos SRT con Whisper..."
"$PYTHON_BIN" -m whisper salida/voz.mp3 \
  --language Spanish \
  --model "$WHISPER_MODEL" \
  --output_format srt \
  --word_timestamps True \
  --max_line_width 28 \
  --max_line_count 2 \
  --output_dir salida/

# 3. Montaje estricto solo-MP4 (normalización 1080x1920, 30 fps, yuv420p + xfade)
echo "==> [3/4] Montando clips .mp4 de animacion/assets/ (sin imágenes ni HyperFrames)..."
MONTAR_ARGS=(
  --assets-dir "animacion/assets"
  --output "salida/animacion.mp4"
  --target-duration "$TARGET_DUR"
  --fps "$FPS"
  --xfade "$XFADE_SEC"
  --required-clips "$REQUIRED_CLIPS"
  --manifest "salida/clips_usados.json"
)
if [ "$KEEP_CLIP_AUDIO" = "1" ]; then
  MONTAR_ARGS+=(--keep-clip-audio)
fi
"$PYTHON_BIN" animacion/montar_clips.py "${MONTAR_ARGS[@]}"

# Auditoría automática: confirmar que clips_usados.json solo contiene archivos .mp4 reales.
"$PYTHON_BIN" - salida/clips_usados.json <<'PY'
import json
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
clips = manifest.get("clips_used", [])
if not clips:
    print("Error de auditoría: no se registró ningún clip MP4.", file=sys.stderr)
    sys.exit(1)
for c in clips:
    low = c.lower()
    if not low.endswith(".mp4") or any(low.endswith(ext) for ext in (".jpg", ".jpeg", ".png", ".webp", ".gif")):
        print(f"Error de auditoría: archivo no-MP4 detectado en el montaje: {c}", file=sys.stderr)
        sys.exit(1)
print(f"    Auditoría OK: {len(clips)} clip(s) MP4 reales verificados (0 imágenes estáticas).")
PY

# Detectar música de fondo opcional (nunca obligatoria)
BGM_PATH="${MUSIC_FILE:-}"
if [ -z "$BGM_PATH" ]; then
  for candidate in \
    animacion/assets/musica.mp3 animacion/assets/musica.wav animacion/assets/musica.m4a \
    animacion/assets/bgm.mp3 animacion/assets/bgm.wav animacion/assets/bgm.m4a; do
    if [ -f "$candidate" ]; then
      BGM_PATH="$candidate"
      break
    fi
  done
fi

# 4. Montaje final (FFmpeg): voz Edge-TTS + audio opcional + subtítulos Reels (MarginV alto)
echo "==> [4/4] Generando salida/video_final.mp4 con FFmpeg..."
if [ "$(uname -s)" = "Darwin" ]; then
  SUB_FONT="Arial"
else
  SUB_FONT="DejaVu Sans"
fi

SUB_FILTER="subtitles=salida/voz.srt:force_style='FontName=${SUB_FONT},FontSize=${SUB_FONT_SIZE},Bold=1,PrimaryColour=&H00FFFFFF,OutlineColour=&H000B080B,BackColour=&H990B080B,BorderStyle=3,Outline=1,Shadow=0,MarginV=${SUB_MARGIN_V},MarginL=12,MarginR=12,Alignment=2'"
FADE_OUT_START="$("$PYTHON_BIN" -c "import sys; print(max(0.0, round(float(sys.argv[1]) - 1.2, 3)))" "$DURACION")"

if [ -n "$BGM_PATH" ] && [ -f "$BGM_PATH" ]; then
  echo "    Música de fondo detectada: $BGM_PATH (volumen=${MUSIC_VOLUME}, sin pisar la voz)"
  if [ "$KEEP_CLIP_AUDIO" = "1" ]; then
    AUDIO_FILTER="[0:a]volume=${CLIP_AUDIO_VOLUME}[amb];[1:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=1.0[voz];[2:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=${MUSIC_VOLUME},afade=t=out:st=${FADE_OUT_START}:d=1.2[bgm];[voz][bgm][amb]amix=inputs=3:duration=first:dropout_transition=2:normalize=0,alimiter=limit=0.95[aout]"
  else
    AUDIO_FILTER="[1:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=1.0[voz];[2:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=${MUSIC_VOLUME},afade=t=out:st=${FADE_OUT_START}:d=1.2[bgm];[voz][bgm]amix=inputs=2:duration=first:dropout_transition=2:normalize=0,alimiter=limit=0.95[aout]"
  fi
  "$FFMPEG_BIN" -y -hide_banner \
    -i salida/animacion.mp4 \
    -i salida/voz.mp3 \
    -stream_loop -1 -i "$BGM_PATH" \
    -filter_complex "[0:v]${SUB_FILTER}[vout];${AUDIO_FILTER}" \
    -map "[vout]" -map "[aout]" \
    -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -r "$FPS" \
    -c:a aac -b:a 128k -ar 48000 -ac 2 \
    -t "$TARGET_DUR" \
    -movflags +faststart \
    salida/video_final.mp4
else
  echo "    Sin música de fondo adicional (opcional: añade animacion/assets/musica.mp3 o usa MUSIC_FILE)."
  if [ "$KEEP_CLIP_AUDIO" = "1" ]; then
    AUDIO_FILTER="[0:a]volume=${CLIP_AUDIO_VOLUME}[amb];[1:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=1.0[voz];[voz][amb]amix=inputs=2:duration=first:dropout_transition=2:normalize=0,alimiter=limit=0.95[aout]"
    "$FFMPEG_BIN" -y -hide_banner \
      -i salida/animacion.mp4 \
      -i salida/voz.mp3 \
      -filter_complex "[0:v]${SUB_FILTER}[vout];${AUDIO_FILTER}" \
      -map "[vout]" -map "[aout]" \
      -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -r "$FPS" \
      -c:a aac -b:a 128k -ar 48000 -ac 2 \
      -t "$TARGET_DUR" \
      -movflags +faststart \
      salida/video_final.mp4
  else
    "$FFMPEG_BIN" -y -hide_banner \
      -i salida/animacion.mp4 \
      -i salida/voz.mp3 \
      -vf "$SUB_FILTER" \
      -map 0:v:0 -map 1:a:0 \
      -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -r "$FPS" \
      -c:a aac -b:a 128k -ar 48000 -ac 2 \
      -t "$TARGET_DUR" \
      -movflags +faststart \
      salida/video_final.mp4
  fi
fi

echo "==> Listo: salida/video_final.mp4"
"$FFPROBE_BIN" -v error \
  -show_entries format=duration,size:stream=codec_name,codec_type,width,height,r_frame_rate,pix_fmt \
  -of default=noprint_wrappers=1 \
  salida/video_final.mp4
ls -lh salida/voz.mp3 salida/voz.srt salida/animacion.mp4 salida/video_final.mp4 salida/clips_usados.json
