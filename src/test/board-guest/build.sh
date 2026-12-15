#!/bin/bash
set -euo pipefail
here=$(dirname "$(realpath "$0")")
mkdir -p /guest/{bin,dev,proc,sys,run,tmp,etc,root,var,mod}
cd /guest
cp /kernel/usr/bin/busybox bin
ln -sf busybox bin/sh
k=$(ls /kernel/usr/lib/modules)
if [[ ! -e /kernel/lib ]];then ln -s usr/lib /kernel/lib;fi
depmod -b /kernel "$k"
: >modules
for i in ahci nvme sd_mod;do modprobe -d /kernel -S "$k" --show-depends "$i";done |
awk '$1=="insmod"&&!a[$2]++{print $2}' |while read -r m;do
    f=$(basename "$m" .xz)
    xzcat "$m" >mod/"$f"
    echo "insmod /mod/$f" >> modules
done
cd /libtrim
for tool in tools/trim_machine_tool.c "$here/probe.c";do
    name=probe
    if [[ $tool == tools/* ]];then name=trim;fi
    gcc -O1 -static -Iinclude -Iinclude/trim_machine src/*.c src/{machine,ec,battery,backlight}/*.c src/smbios/{smbios,sninfo}.c "$tool" -lm -lpthread -o /guest/$name
done
cd /guest
install -m755 "$here/init" init
find . |cpio -o -H newc >/initrd
