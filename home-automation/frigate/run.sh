#!/bin/bash
# Build (if needed) and start Frigate with the Adreno GPU detector.
#
#   ./run.sh            start (builds the image the first time)
#   ./run.sh build      rebuild the image
#   ./run.sh test-video make storage/people.mp4, a moving test scene for the config's test_cam
#
# FRIGATE_HOME (default ~/frigate) holds config/ and storage/.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
IMAGE="${IMAGE:-frigate-adreno}"
FRIGATE_HOME="${FRIGATE_HOME:-$HOME/frigate}"

build() { docker build -t "$IMAGE" "$here"; }

test_video() {
    local tmp; tmp="$(mktemp -d)"
    curl -fsSL -o "$tmp/bus.jpg" https://ultralytics.com/images/bus.jpg
    curl -fsSL -o "$tmp/zidane.jpg" https://ultralytics.com/images/zidane.jpg
    # 15 s of empty scene first: Frigate's motion detector calibrates only while
    # less than 5 % of the frame moves, then the pictures slide in.
    docker run --rm --entrypoint /usr/lib/ffmpeg/7.0/bin/ffmpeg \
        -v "$tmp:/in:ro" -v "$FRIGATE_HOME/storage:/out" "$IMAGE" -hide_banner -loglevel error -y \
        -f lavfi -i color=c=gray:s=640x360:r=5:d=75 \
        -loop 1 -framerate 5 -i /in/bus.jpg -loop 1 -framerate 5 -i /in/zidane.jpg \
        -filter_complex "[1]scale=-2:200[b];[2]scale=-2:130[z];[0][b]overlay=x='(t-15)*14-150':y=40:enable='gte(t,15)'[t];[t][z]overlay=x='640-(t-15)*12':y=200:enable='gte(t,15)',format=yuv420p" \
        -t 75 -c:v libx264 /out/people.mp4
    rm -rf "$tmp"
    echo "wrote $FRIGATE_HOME/storage/people.mp4"
}

start() {
    docker image inspect "$IMAGE" >/dev/null 2>&1 || build
    mkdir -p "$FRIGATE_HOME/config" "$FRIGATE_HOME/storage"
    [ -f "$FRIGATE_HOME/config/config.yml" ] || cp "$here/config/config.yml" "$FRIGATE_HOME/config/"
    docker rm -f frigate >/dev/null 2>&1 || true
    docker run -d --name frigate --restart unless-stopped --shm-size=256m \
        --device /dev/dri/renderD128 --group-add "$(getent group render | cut -d: -f3)" \
        -v /etc/localtime:/etc/localtime:ro \
        -v "$FRIGATE_HOME/config:/config" -v "$FRIGATE_HOME/storage:/media/frigate" \
        --mount type=tmpfs,target=/tmp/cache,tmpfs-size=500000000 \
        -p 8971:8971 -p 5000:5000 -p 8554:8554 -p 8555:8555/tcp -p 8555:8555/udp \
        "$IMAGE"
    echo "Frigate: https://<phone-ip>:8971 (login) or http://<phone-ip>:5000 (no login, keep it on the LAN)"
}

case "${1:-start}" in
    build) build ;;
    test-video) test_video ;;
    start) start ;;
    *) echo "usage: $0 [start|build|test-video]" >&2; exit 1 ;;
esac
