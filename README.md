# video-encoding-scripts
Scripts that will convert media into other forms of media including transcoding, GPU acceleration, and conversion

# jellyfin-vaapi-encode.sh
Start by checking the hardware and kernel driver, then verify VA-API codec support.

Check hardware & driver: 
```
lspci -nnk | grep -A3 -Ei 'vga|3d|display'
```
Look for an Intel device with Kernel driver in use: i915 or xe.

Check what Plex/Jellyfin/FFmpeg actually open:
```
ls -la /dev/dri/
```
You should see renderD128 (or similar). If you're running as a non-root user or container, make sure that user is in the render (and sometimes video) group.\

Batch convert video files to HEVC using Intel VA-API (not QSV)\
Requires: ffmpeg, ffprobe, and access to /dev/dri/renderD128.
```
Usage:
   ./jellyfin-vaapi-encode.sh movie.mkv
   ./jellyfin-vaapi-encode.sh movie1.mkv movie2.mp4
   ./jellyfin-vaapi-encode.sh /path/to/movies
   ./jellyfin-vaapi-encode.sh -r /path/to/movies
```
Outputs are written to an "hevc" directory beside each source file unless -o specifies a common output directory.
