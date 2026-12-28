# Pipeline automático de vídeos (GitHub Actions — Solo MP4)

El renderizado ya **no se hace en local** en la Terminal del Mac y utiliza **EXCLUSIVAMENTE los clips `.mp4` reales de `animacion/assets/`** (`escena1.mp4`, `escena2.mp4`, `escena3.mp4`, `escena4.mp4`). Se ignoran por completo imágenes estáticas (`.jpg`, `.jpeg`, `.png`, `.webp`, etc.) y no existe ningún fallback a plantillas HTML ni a capturas de HyperFrames.

## Cómo generar un vídeo nuevo
1. Asegúrate de tener los clips reales en `animacion/assets/escena1.mp4`, `escena2.mp4`, `escena3.mp4`, `escena4.mp4` (cualquier `.mp4` extra se añade al final en orden numérico).
2. Crea o edita un guion en `guiones/NOMBRE.txt`.
3. Opcional: añade una pista de música de fondo en `animacion/assets/musica.mp3` (o `.wav`/`.m4a`, o usa `MUSIC_FILE=...`); se mezclará a volumen bajo (`MUSIC_VOLUME=0.12`) sin pisar la voz.
4. Haz `git add`, `git commit` y `git push` a `origin/main`.
5. Abre **Actions → Renderizar Video (Reels 9:16)** en GitHub y descarga el artifact **`video-final-NOMBRE-N`**, que contiene:
   - `video_final.mp4` (Reel vertical `1080x1920`, `30 fps`, `yuv420p`, voz y subtítulos quemados)
   - `voz.mp3`
   - `voz.srt`
   - `clips_usados.json` (auditoría de clips `.mp4` reales utilizados, sin imágenes estáticas)

También puedes lanzarlo manualmente desde **Actions → Run workflow** (`workflow_dispatch`) eligiendo el guion, la voz de Edge-TTS (`es-ES-AlvaroNeural`, `es-ES-ElviraNeural`, `es-MX-DaliaNeural`, `es-MX-JorgeNeural`), el modelo de Whisper (`tiny`, `base`, `small`) y si quieres conservar el audio ambiente original de los clips.

## Pasos que ejecuta [`generar_video.sh`](generar_video.sh)
1. **Verificación estricta de clips `.mp4`:**
   Comprueba que existan `escena1.mp4`..`escena4.mp4` en `animacion/assets/`. Si falta alguno, falla con error explícito (sin fallback a fotos).
2. **Voz (Edge-TTS):**
   `python3.12 -m edge_tts --voice "$VOZ" --file guiones/NOMBRE.txt --write-media salida/voz.mp3`
3. **Subtítulos (Whisper):**
   `python3.12 -m whisper salida/voz.mp3 --language Spanish --model "$WHISPER_MODEL" --output_format srt --word_timestamps True --max_line_width 28 --max_line_count 2 --output_dir salida/`
4. **Montaje multi-escena solo-MP4 ([`animacion/montar_clips.py`](animacion/montar_clips.py)):**
   Normaliza cada `.mp4` con FFmpeg a `1080x1920` (manteniendo proporción 9:16 sin deformar), `30 fps`, `yuv420p` y audio estéreo `48 kHz` (o silencio si falta pista válida), y los une con transiciones `xfade` cortas (`0.35 s`) ajustando velocidad/bucle/trim para cubrir la duración exacta de la voz en `salida/animacion.mp4`.
5. **Montaje final (FFmpeg):**
   Une `salida/animacion.mp4` con `salida/voz.mp3` (y música de fondo opcional a bajo volumen con `normalize=0`) y quema `salida/voz.srt` con `MarginV=44` (zona segura de Instagram Reels) en `salida/video_final.mp4`.

## Referencia de escenas
La planificación de los 4 clips reales está documentada en [`animacion/clips_plan.json`](animacion/clips_plan.json).

## Nota histórica — macOS Intel (x86_64)
Si alguna vez se ejecuta `generar_video.sh` en local en macOS Intel:
- `ffprobe` está en `~/bin/ffprobe` (sin cuarentena Gatekeeper).
- El script detecta automáticamente `$HOME/bin/ffprobe` y exporta `HYPERFRAMES_FFPROBE_PATH` / `FFPROBE_BIN`.
