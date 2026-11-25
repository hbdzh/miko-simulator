# SPDX-License-Identifier: Apache-2.0
# Adapted from Avo's GuestComposer.swift for AOSP Cuttlefish 16644040.
# Mount a verified copy for this boot only. The system image is read-only.
set -e
binary=/apex/com.android.hardware.graphics.composer/bin/hw/android.hardware.graphics.composer3-service.ranchu
directory=/data/local/tmp/miko-composer
staged="$directory/composer"
original=2eec23c2c515a5fb453cc6bcf246520084733edcba73f4ae42c4b4356dd01215
patched=4f0f3a3fab63976bfa36b95fec67f92b62d70d5075e06094a26c115f61a37404

digest="$(sha256sum "$binary" | cut -d ' ' -f 1)"
[ "$digest" = "$patched" ] && exit 0
[ "$digest" = "$original" ] || exit 0

mkdir -p "$directory"
cp "$binary" "$staged"
patch() {
    printf "$2" | dd of="$staged" bs=1 seek="$1" conv=notrunc 2>/dev/null
}
patch 264 '\000\360\006\000\000\000\000\000'
patch 272 '\000\360\006\000\000\000\000\000'
patch 1003520 '\375\173\275\251\375\003\000\221\366\137\001\251\370\023\000\371\366\003\000\252\367\003\037\252'\
'\370\003\037\252\277\006\000\161\341\000\000\124\010\244\101\251\037\001\011\353\200\000\000\124'\
'\010\001\100\371\027\001\100\371\030\341\100\370\015\034\377\227\277\006\000\161\301\001\000\124'\
'\310\006\100\271\037\005\000\161\141\001\000\124\310\246\101\251\037\001\011\353\000\001\000\124'\
'\010\001\100\371\011\001\100\371\012\341\100\370\077\001\027\353\100\001\130\372\100\000\000\124'\
'\125\000\200\122\370\023\100\371\366\137\101\251\375\173\303\250\300\003\137\326\037\040\003\325'\
'\375\173\275\251\375\003\000\221\363\123\001\251\365\133\002\251\363\003\000\252\364\003\001\252'\
'\365\003\002\052\366\003\003\252\011\100\100\371\211\001\000\264\052\021\100\371\137\001\024\353'\
'\300\000\000\124\153\000\000\124\051\001\100\371\372\377\377\027\051\005\100\371\370\377\377\027'\
'\340\003\023\252\341\003\024\252\234\335\376\227\340\003\023\252\341\003\024\252\342\003\025\052'\
'\343\003\026\252\365\133\102\251\363\123\101\251\375\173\303\250\214\334\376\027'
patch 778328 '\352\333\000\224'
patch 711040 '\304\035\001\224'

[ "$(sha256sum "$staged" | cut -d ' ' -f 1)" = "$patched" ]
chmod 755 "$staged"
chcon "$(ls -Z "$binary" | cut -d ' ' -f 1)" "$staged"
mount -o bind "$staged" "$binary"
previous="$(pidof surfaceflinger)"
setprop ctl.restart vendor.hwcomposer-3
setprop ctl.restart surfaceflinger
for step in 1 2 3 4 5 6 7 8 9 10; do
    current="$(pidof surfaceflinger || true)"
    if [ -n "$current" ] && [ "$current" != "$previous" ] && wm size | grep -q '^Physical size:'; then
        exit 0
    fi
    sleep 0.3
done
exit 1
