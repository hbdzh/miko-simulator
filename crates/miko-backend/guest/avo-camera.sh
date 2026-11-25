# SPDX-License-Identifier: Apache-2.0
# Adapted from Avo's GuestCamera.swift for AOSP Cuttlefish 16644040.
# Mount a verified copy for this boot only. The system image is read-only.
set -e
binary=/apex/com.google.emulated.camera.provider.hal/lib64/camera.device-external-impl.so
directory=/data/local/tmp/avo-camera
staged="$directory/camera.device-external-impl.so"
original=3d76aec205f9103cff796896114af0666ab183b54d091fe5d4a35f5d2a214dd8
patched=2b81a1a1cee8407dbb521271ca9847bc8039ea8abb2fd888e049f6410dd6bd04

digest="$(sha256sum "$binary" | cut -d ' ' -f 1)"
[ "$digest" = "$patched" ] && exit 0
[ "$digest" = "$original" ] || exit 0
[ "$(cat /sys/class/video4linux/video1/name)" = virtio-media ]
[ "$(cat /sys/class/video4linux/video2/name)" = virtio-media ]

mkdir -p "$directory"
cp "$binary" "$staged"
patch() {
    printf "$2" | dd of="$staged" bs=1 seek="$1" conv=notrunc 2>/dev/null
}
patch 208 '\000\320\003\000\000\000\000\000'
patch 216 '\000\320\003\000\000\000\000\000'
patch 409728 '\210\142\102\071\050\001\000\067\010\175\001\123\210\002\010\213\010\141\102\071\010\305\000\121'\
'\037\005\000\161\150\000\000\124\010\001\000\122\300\003\137\326\110\000\200\122\300\003\137\326'
patch 188324 '\067\330\000\224'
patch 106683 '\057\144\141\164\141\057\154\157\143\141\154\057\164\155\160\057\141\166\157\055\143\141\155\145'\
'\162\141\057\143\157\156\146\151\147\056\170\155\154\000\000'

[ "$(sha256sum "$staged" | cut -d ' ' -f 1)" = "$patched" ]
cat > "$directory/config.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<!-- Avo (GuestCamera): the cameras the Mac feeds, through virtio-media. -->
<ExternalCamera>
    <Provider>
        <!-- /dev/video1 is camera 0 (back), /dev/video2 camera 1 (front). -->
        <CameraIdOffset>-1</CameraIdOffset>
        <ignore>
            <!-- v4l2loopback -->
            <id>0</id>
        </ignore>
    </Provider>
    <Device>
        <NumVideoBuffers count="4"/>
        <NumStillBuffers count="2"/>
        <FpsList>
            <Limit width="640" height="480" fpsBound="30.0"/>
            <Limit width="1280" height="720" fpsBound="30.0"/>
            <Limit width="1920" height="1080" fpsBound="30.0"/>
        </FpsList>
    </Device>
</ExternalCamera>
XML
chmod 755 "$directory"
chmod 644 "$staged" "$directory/config.xml"
chcon "$(ls -Z "$binary" | cut -d ' ' -f 1)" "$staged"
mount -o bind "$staged" "$binary"
setprop ctl.restart vendor.camera.provider-ext
setprop ctl.restart cameraserver
