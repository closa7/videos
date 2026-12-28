# Pipeline automático de vídeos (GitHub Actions)

El renderizado ya **no se hace en local** en la Terminal del Mac: todo el pipeline se ejecuta automáticamente en **GitHub Actions** cada vez que se hace `push` a `origin/main` con cambios en `guiones/` o `animacion/` (o al modificar `generar_video.sh` / `.github/workflows/render.yml`).

## Cómo generar un vídeo nuevo
1. Crea o edita un guion en `guiones/NOMBRE.txt` (y ajusta `animacion/` si hace falta).
2. Haz `git add`, `git commit` y `git push` a `origin/main`.
3. Abre la pestaña **Actions** del repositorio en GitHub, entra en la ejecución de **Renderizar Video (Reels 9:16)** y descarga el artifact **`video-final-NOMBRE-N`**, que contiene:
   - `video_final.mp4` (Reel vertical `1080x1920`, `9:16`, audio y subtítulos quemados)
   - `voz.mp3`
   - `voz.srt`

También puedes lanzarlo manualmente desde **Actions → Run workflow** (`workflow_dispatch`) para elegir el archivo de `guiones/`, la voz de Edge-TTS (`es-ES-AlvaroNeural`, `es-ES-ElviraNeural`, `es-MX-DaliaNeural`, `es-MX-JorgeNeural`) y el modelo de Whisper (`tiny`, `base`, `small`).

## Pasos que ejecuta [`generar_video.sh`](generar_video.sh)
1. **Voz (Edge-TTS):**
   `python3.12 -m edge_tts --voice "$VOZ" --file guiones/NOMBRE.txt --write-media salida/voz.mp3`
2. **Subtítulos (Whisper):**
   `python3.12 -m whisper salida/voz.mp3 --language Spanish --model "$WHISPER_MODEL" --output_format srt --output_dir salida/`
3. **Animación (HyperFrames, vertical 1080x1920):**
   Ajusta la duración en una copia temporal (`salida/_hf_build`) a la duración de `salida/voz.mp3` y renderiza `salida/animacion.mp4` con `npx --yes hyperframes@0.10.80 render --resolution portrait --fps 30`.
4. **Montaje final (FFmpeg):**
   Une `salida/animacion.mp4` con `salida/voz.mp3` y quema los subtítulos `salida/voz.srt` (zona segura de Reels) en `salida/video_final.mp4`.

## Nota histórica — macOS Intel (x86_64)
Si alguna vez se ejecuta `generar_video.sh` en local en macOS Intel:
- `ffprobe` está en `~/bin/ffprobe` (sin cuarentena Gatekeeper).
- El script detecta automáticamente `$HOME/bin/ffprobe` y exporta `HYPERFRAMES_FFPROBE_PATH`.
