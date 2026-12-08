#!/bin/sh
# Exercise the udev helper against synthetic sysfs without changing host audio.
set -eu
runtime_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/armsom-default.XXXXXXXX")
trap 'rm -rf -- "$test_dir"' EXIT
cd "$test_dir"
mkdir sound
sed -e 's|^state_dir=.*|state_dir=state|' \
    -e 's|^models=.*|models=models|' \
    -e 's|^model_file=.*|model_file=model|' \
    -e 's|^sound=.*|sound=sound|' "$runtime_dir/update-default" > update
printf '%s\n' 'Test Sige5|rockchip,es8388-codec|es8388-mic-pads' 'Test Sige1|rk3528-acodec|rk3528-lineout' > models
printf 'Test Sige5\0' > model
mkdir -p sound/card3/device/of_node
printf 'rockchipes8388c\n' > sound/card3/id
printf 'rockchip,es8388-codec\0' > 'sound/card3/device/of_node/simple-audio-card,name'
touch sound/pcmC3D0p sound/pcmC3D0c
sh update
grep -Fqx '    playback.pcm "plughw:CARD=rockchipes8388c,DEV=0"' state/route.conf
grep -Fqx '    capture.pcm "plughw:CARD=rockchipes8388c,DEV=0"' state/route.conf

printf 'Test Sige1\0' > model
sh update
test ! -e state/route.conf
printf 'rk3528-acodec\0' > 'sound/card3/device/of_node/simple-audio-card,name'
printf 'rk3528acodec\n' > sound/card3/id
rm sound/pcmC3D0c
sh update
grep -Fqx '    playback.pcm "plughw:CARD=rk3528acodec,DEV=0"' state/route.conf
if grep -q 'capture.pcm' state/route.conf; then exit 1; fi

mkdir -p sound/card7/device snd-usb-audio
ln -s "$(pwd)/snd-usb-audio" sound/card7/device/driver
printf 'USB_MIC\n' > sound/card7/id
touch sound/pcmC7D2c
sh update
grep -Fqx '    capture.pcm "plughw:CARD=USB_MIC,DEV=2"' state/route.conf
rm sound/pcmC7D2c
sh update
if grep -q 'capture.pcm' state/route.conf; then exit 1; fi
rm sound/pcmC3D0p
sh update
test ! -e state/route.conf
echo 'Audio route fixtures passed.'
