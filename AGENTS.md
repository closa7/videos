# Pipeline automático de vídeos (macOS)

Cuando te pida generar un vídeo desde un guion en `guiones/`, ejecuta SIEMPRE estos comandos en orden desde la terminal sin cambiar de herramientas:

1. **Voz (Edge-TTS):**
   `python3.12 -m edge_tts --voice es-ES-AlvaroNeural --file guiones/NOMBRE.txt --write-media salida/voz.mp3`

2. **Subtítulos (Whisper):**
   `python3.12 -m whisper salida/voz.mp3 --language Spanish --model tiny --output_format srt --output_dir salida/`

3. **Animación (HyperFrames):**
   Crea y renderiza la animación en `salida/animacion.mp4` ajustando la duración a lo que dura `salida/voz.mp3`.

4. **Montaje final (FFmpeg):**
   Une `salida/animacion.mp4` con `salida/voz.mp3` y quema los subtítulos `salida/voz.srt` en `salida/video_final.mp4`.

## macOS Intel (x86_64) - ffprobe
- ffprobe esta en ~/bin/ffprobe (sin cuarentena Gatekeeper).
- Al renderizar con HyperFrames desde animacion/, usar HYPERFRAMES_FFPROBE_PATH="$HOME/bin/ffprobe".
