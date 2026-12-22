# video-encoding-scripts
Scripts that will convert media into other forms of media including transcoding, GPU acceleration, and conversion

# jellyfin-vaapi-encode.sh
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
