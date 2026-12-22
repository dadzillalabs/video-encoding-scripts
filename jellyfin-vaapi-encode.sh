#!/usr/bin/env bash
#
# jellyfin-vaapi-encode.sh
#
# Batch convert video files to HEVC using Intel VA-API (not QSV).
# Requires: ffmpeg, ffprobe, and access to /dev/dri/renderD128.
#
# Usage:
#   ./jellyfin-vaapi-encode.sh movie.mkv
#   ./jellyfin-vaapi-encode.sh movie1.mkv movie2.mp4
#   ./jellyfin-vaapi-encode.sh /path/to/movies
#   ./jellyfin-vaapi-encode.sh -r /path/to/movies
#
# Outputs are written to an "hevc" directory beside each source file
# unless -o specifies a common output directory.
#
set -Eeuo pipefail
shopt -s nullglob

DEVICE="/dev/dri/renderD128"
OUTPUT_DIR=""
RECURSIVE=0
RC_MODE="ICQ"        # ICQ or CQP
QUALITY="24"         # ICQ: global_quality; CQP: constant QP
OVERWRITE=0
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage:
  jellyfin-vaapi-encode.sh [options] FILE_OR_DIRECTORY...

Options:
  -d, --device PATH       VA-API render device (default: /dev/dri/renderD128)
  -o, --output DIR        Write all encoded files under DIR
  -r, --recursive         Search directories recursively (default: top-level only)
  -m, --mode MODE         Rate control: ICQ (default) or CQP
  -q, --quality NUMBER    Quality value (default: 24)
      --overwrite         Replace existing output files
      --dry-run           Show files and commands without encoding
  -h, --help              Show this help

Examples:
  ./jellyfin-vaapi-encode.sh "movie.mkv"
  ./jellyfin-vaapi-encode.sh -r "/srv/media/Movies"
  ./jellyfin-vaapi-encode.sh -o "/srv/encoded" -r "/srv/media/Movies"
  ./jellyfin-vaapi-encode.sh -m CQP -q 24 "movie.mkv"

Notes:
  - The source files are never modified or deleted.
  - Output container is MKV; output filename ends in .hevc.mkv.
  - ICQ uses -global_quality; CQP uses -qp.
  - Quality values are encoder/driver dependent, not equivalent to x265 CRF.
EOF
}

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

while (($#)); do
    case "$1" in
        -d|--device) DEVICE="${2:?Missing device path}"; shift 2 ;;
        -o|--output) OUTPUT_DIR="${2:?Missing output directory}"; shift 2 ;;
        -r|--recursive) RECURSIVE=1; shift ;;
        -m|--mode) RC_MODE="${2:?Missing rate-control mode}"; shift 2 ;;
        -q|--quality) QUALITY="${2:?Missing quality value}"; shift 2 ;;
        --overwrite) OVERWRITE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        -*) die "Unknown option: $1" ;;
        *) break ;;
    esac
done

(($#)) || { usage; exit 2; }

command -v ffmpeg >/dev/null 2>&1 || die "ffmpeg not found in PATH."
command -v ffprobe >/dev/null 2>&1 || die "ffprobe not found in PATH."

[[ "$RC_MODE" == "ICQ" || "$RC_MODE" == "CQP" ]] ||
    die "Rate-control mode must be ICQ or CQP."

[[ "$QUALITY" =~ ^[0-9]+$ ]] || die "Quality must be an integer."
if [[ "$RC_MODE" == "CQP" ]] && (( QUALITY > 52 )); then
    die "CQP quality must be between 0 and 52."
fi

if (( ! DRY_RUN )); then
    [[ -e "$DEVICE" ]] || die "VA-API device not found: $DEVICE"
    [[ -r "$DEVICE" && -w "$DEVICE" ]] ||
        die "No read/write access to $DEVICE. Check group membership (usually render/video)."
fi

# Build a unique list of source files. Directories are non-recursive unless -r is set.
declare -a FILES=()
for input in "$@"; do
    if [[ -f "$input" ]]; then
        FILES+=("$input")
    elif [[ -d "$input" ]]; then
        if (( RECURSIVE )); then
            while IFS= read -r -d '' file; do FILES+=("$file"); done \
                < <(find "$input" -type d -name hevc -prune -o -type f \( \
                    -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.m4v' -o \
                    -iname '*.mov' -o -iname '*.avi' -o -iname '*.ts' -o \
                    -iname '*.webm' \) -print0)
        else
            while IFS= read -r -d '' file; do FILES+=("$file"); done \
                < <(find "$input" -maxdepth 1 -type f \( \
                    -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.m4v' -o \
                    -iname '*.mov' -o -iname '*.avi' -o -iname '*.ts' -o \
                    -iname '*.webm' \) -print0)
        fi
    else
        warn "Not a file or directory; skipping: $input"
    fi
done

((${#FILES[@]})) || die "No supported video files found."

# Avoid processing the same path twice.
declare -A SEEN=()
declare -a UNIQUE_FILES=()
for file in "${FILES[@]}"; do
    canonical="$(realpath "$file" 2>/dev/null || printf '%s' "$file")"
    if [[ -z "${SEEN[$canonical]+x}" ]]; then
        SEEN["$canonical"]=1
        UNIQUE_FILES+=("$file")
    fi
done
FILES=("${UNIQUE_FILES[@]}")

total=0
success=0
skipped=0
failed=0
total_before=0
total_after=0
declare -A SKIP_REASONS=()

record_skip() {
    local reason="$1"
    ((skipped+=1))
    SKIP_REASONS["$reason"]=$(( ${SKIP_REASONS["$reason"]:-0} + 1 ))
}

for input in "${FILES[@]}"; do
    ((total+=1))

    if [[ -n "$OUTPUT_DIR" ]]; then
        mkdir -p "$OUTPUT_DIR"
        base="$(basename "$input")"
        stem="${base%.*}"
        output="$OUTPUT_DIR/${stem}.hevc.mkv"
    else
        parent="$(dirname "$input")"
        base="$(basename "$input")"
        stem="${base%.*}"
        output="$parent/hevc/${stem}.hevc.mkv"
        mkdir -p "$parent/hevc"
    fi

    if [[ "$input" == "$output" ]]; then
        warn "Skipping: input and output paths are identical: $input"
        record_skip "Input and output paths are identical"
        continue
    fi

    if [[ -e "$output" && "$OVERWRITE" -eq 0 ]]; then
        warn "Skipping: output already exists: $output (use --overwrite to replace)"
        record_skip "Output already exists"
        continue
    fi

    # Inspect the first video stream and avoid lossy re-encoding of HEVC sources.
    probe_output=""
    if ! probe_output=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$input" 2>&1); then
        if [[ -n "$probe_output" ]]; then
            warn "Skipping: ffprobe could not inspect '$input': $probe_output"
        else
            warn "Skipping: ffprobe could not inspect '$input' (ffprobe returned an error with no diagnostic)"
        fi
        record_skip "ffprobe inspection failed"
        continue
    fi

    source_codec="${probe_output%%$'\n'*}"
    source_codec="${source_codec//$'\r'/}"
    if [[ -z "$source_codec" ]]; then
        warn "Skipping: no video stream was found in: $input"
        record_skip "No video stream found"
        continue
    fi
    if [[ "$source_codec" == "hevc" ]]; then
        log "Skipping: video is already HEVC/H.265 ($source_codec): $input"
        record_skip "Already HEVC/H.265"
        continue
    fi

    input_size=$(stat -c '%s' "$input" 2>/dev/null || echo 0)
    ((total_before+=input_size))

    temp="${output%.mkv}.partial.$$.mkv"
    rm -f "$temp"

    log "[$total/${#FILES[@]}] Encoding: $input"
    log "Output: $output"
    log "VA-API device: $DEVICE | mode: $RC_MODE | quality: $QUALITY"

    cmd=(
        ffmpeg -hide_banner -nostdin -y
        -vaapi_device "$DEVICE"
        -i "$input"
        -map 0:v:0
        -map '0:a?'
        -map '0:s?'
        -map '0:t?'
        -map_metadata 0
        -map_chapters 0
        -vf 'format=nv12,hwupload'
        -c:v hevc_vaapi
        -profile:v main
        -rc_mode "$RC_MODE"
    )

    if [[ "$RC_MODE" == "ICQ" ]]; then
        cmd+=( -global_quality "$QUALITY" )
    else
        cmd+=( -qp "$QUALITY" )
    fi

    cmd+=(
        -c:a copy
        -c:s copy
        -c:t copy
        -max_muxing_queue_size 4096
        -progress pipe:1
        -nostats
        "$temp"
    )

    if (( DRY_RUN )); then
        printf 'DRY RUN:'
        printf ' %q' "${cmd[@]}"
        printf '\n'
        rm -f "$temp"
        continue
    fi

    if "${cmd[@]}" | while IFS='=' read -r key value; do
        case "$key" in
            out_time) printf '\rEncoding time: %s' "$value" >&2 ;;
            progress) [[ "$value" == "end" ]] && printf '\n' >&2 ;;
        esac
    done; then
        if [[ ! -s "$temp" ]]; then
            warn "Encoder returned success but output is empty: $input"
            rm -f "$temp"
            ((failed+=1))
            continue
        fi

        # Confirm output can be probed before promoting it.
        if ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_name -of csv=p=0 "$temp" |
            grep -qx 'hevc'; then
            mv -f "$temp" "$output"
            output_size=$(stat -c '%s' "$output" 2>/dev/null || echo 0)
            ((total_after+=output_size))
            ((success+=1))

            if (( input_size > 0 )); then
                saved=$((input_size - output_size))
                percent=$((saved * 100 / input_size))
                if (( saved >= 0 )); then
                    log "Finished: $output"
                    log "Saved: $((saved / 1024 / 1024)) MiB (${percent}%)"
                else
                    log "Finished: $output (output is $((-saved / 1024 / 1024)) MiB larger)"
                fi
            else
                log "Finished: $output"
            fi
        else
            warn "Output validation failed (expected HEVC): $input"
            rm -f "$temp"
            ((failed+=1))
        fi
    else
        warn "Encoding failed: $input"
        rm -f "$temp"
        ((failed+=1))
    fi
done

log "Batch complete."
log "Files found: ${#FILES[@]} | encoded: $success | skipped: $skipped | failed: $failed"
if (( skipped > 0 )); then
    log "Skip reasons:"
    for reason in "${!SKIP_REASONS[@]}"; do
        log "  - ${reason}: ${SKIP_REASONS[$reason]}"
    done
fi
if (( success > 0 )); then
    log "Input total:  $((total_before / 1024 / 1024)) MiB"
    log "Output total: $((total_after / 1024 / 1024)) MiB"
    net=$((total_before - total_after))
    if (( net >= 0 )); then
        log "Net savings:  $((net / 1024 / 1024)) MiB"
    else
        log "Net increase: $((-net / 1024 / 1024)) MiB"
    fi
fi

(( failed == 0 ))
