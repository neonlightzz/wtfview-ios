#!/bin/bash
# Builds usb_f_ecm.ko matching the goggles kernel (vermagic, struct module layout,
# DJI's extra field in struct usb_function_instance).
# Run inside WSL (Ubuntu) as root. Needs: gcc-arm-linux-gnueabihf make bc flex bison libssl-dev libelf-dev
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
KVER=4.9.130
KSRC=/opt/kbuild/linux-$KVER
export ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-
mkdir -p /opt/kbuild
if [ ! -d "$KSRC" ]; then
  (cd /opt/kbuild && wget -q https://cdn.kernel.org/pub/linux/kernel/v4.x/linux-$KVER.tar.xz && tar xf linux-$KVER.tar.xz)
fi
cd "$KSRC"
if [ ! -f .wtf_prepared ]; then
  make -s multi_v7_defconfig
  C=scripts/config
  $C --set-str LOCALVERSION "-rt125-647248-g7084ccf23c3c" -d LOCALVERSION_AUTO
  $C -e SMP -d PREEMPT_NONE -d PREEMPT_VOLUNTARY -e PREEMPT
  $C -e MODULES -e MODULE_UNLOAD -d MODVERSIONS -e MODULE_SIG -d MODULE_SIG_FORCE -d MODULE_SIG_ALL
  $C -e ARM_PATCH_PHYS_VIRT -d ARM_LPAE -e HIGHMEM -e AEABI -d THUMB2_KERNEL
  $C -e DEBUG_KERNEL -e DEBUG_SPINLOCK -d DEBUG_MUTEXES -d DEBUG_LOCK_ALLOC -d PROVE_LOCKING -d LOCKDEP -d DEBUG_ATOMIC_SLEEP
  $C -e FTRACE -e FUNCTION_TRACER -e DYNAMIC_FTRACE -e EVENT_TRACING -e TRACEPOINTS -e PERF_EVENTS
  $C -e DYNAMIC_DEBUG -e KPROBES -e DEBUG_KMEMLEAK -e ARM_UNWIND -e GENERIC_BUG -e KALLSYMS
  $C -d JUMP_LABEL -d BPF_SYSCALL -d LIVEPATCH -d GCOV_KERNEL -d KASAN -d UNUSED_SYMBOLS
  $C -e USB_GADGET -e USB_LIBCOMPOSITE -e USB_CONFIGFS -e USB_U_ETHER -e USB_CONFIGFS_RNDIS
  make -s olddefconfig
  # Old kernel vs. new host GCC fixes
  sed -i 's/^YYLTYPE yylloc;/extern YYLTYPE yylloc;/' scripts/dtc/dtc-lexer.lex.c_shipped || true
  make -s -j"$(nproc)" HOSTCFLAGS="-fcommon -std=gnu89 -w" modules_prepare
  touch .wtf_prepared
fi
# DJI's kernel has one extra pointer-sized field in struct usb_function_instance
# between fd and set_inst_name (verified by disassembling function_make /
# usb_put_function_instance on the goggles: set_inst_name @0x60, free_func_inst @0x64).
# GCC 15 fails the kernel's cc-option probe for armv7-a and silently falls back to armv5t.
sed -i 's/^arch-\$(CONFIG_CPU_32v7)[[:space:]]*:\?=.*/arch-$(CONFIG_CPU_32v7)\t=-D__LINUX_ARM_ARCH__=7 -march=armv7-a/' arch/arm/Makefile
grep -n '^arch-$(CONFIG_CPU_32v7)' arch/arm/Makefile
rm -f "$HERE"/out/*.o
H=include/linux/usb/composite.h
grep -q dji_reserved "$H" || sed -i '/^struct usb_function_instance {/,/^};/ s/^\(\tstruct usb_function_driver \*fd;\)$/\1\n\tvoid *dji_reserved;/' "$H"
grep -A8 '^struct usb_function_instance {' "$H"
mkdir -p "$HERE/out"
cp drivers/usb/gadget/function/f_ecm.c "$HERE/out/"
# DJI's struct net_device is 0xc0 bytes bigger than this tree's, so the inline
# netdev_priv() would point 0xc0 short of the kernel's struct eth_dev (crashed in
# gether_connect when a host enabled the data interface). Use the kernel's offset,
# read from its gether_set_gadget(): str r1, [r0, #0x5d8] = priv 0x5c0 + eth_dev.gadget 0x18.
sed -i '/#include "u_ecm.h"/a \
\
/* WTFView: DJI kernel netdev_priv() offset, see build.sh */\
#define WTF_NETDEV_PRIV_OFF 0x5c0\
#define netdev_priv(d) ((void *)((char *)(d) + WTF_NETDEV_PRIV_OFF))' "$HERE/out/f_ecm.c"
cp "$HERE/wtf_ecm_check.h" "$HERE/out/"
sed -i '/#define netdev_priv(d)/a #include "wtf_ecm_check.h"' "$HERE/out/f_ecm.c"
sed -i '/\t\tecm_opts->bound = true;/{n;a \
\tstatus = wtf_check_eth_dev(ecm_opts->net, cdev->gadget);\
\tif (status)\
\t\treturn status;
}' "$HERE/out/f_ecm.c"
# Name the interface wtf0, not usb0: DJI's dji_sys treats any "usb*" network
# interface as a USB device plugged into the goggles, fails to read its modalias,
# asserts and restarts every ~5 s for as long as the interface exists.
sed -i 's/opts->net = gether_setup_default();/opts->net = gether_setup_name_default("wtf");/' "$HERE/out/f_ecm.c"
grep -q WTF_NETDEV_PRIV_OFF "$HERE/out/f_ecm.c" && grep -q 'status = wtf_check_eth_dev' "$HERE/out/f_ecm.c" \
  && grep -q 'gether_setup_name_default("wtf")' "$HERE/out/f_ecm.c" || { echo "f_ecm patch failed"; exit 1; }
cp "$HERE/Kbuild" "$HERE/out/Kbuild"
make -s -C "$KSRC" M="$HERE/out" HOSTCFLAGS="-fcommon -std=gnu89 -w" modules
for k in "$HERE"/out/*.ko; do
  echo "== $(basename "$k")"
  arm-linux-gnueabihf-readelf -S -W "$k" | grep this_module
  arm-linux-gnueabihf-readelf -r -W "$k" | grep -A3 'rel.gnu.linkonce.this_module' | grep -E 'init_module|cleanup_module'
  arm-linux-gnueabihf-readelf -p .modinfo "$k" | grep vermagic
  arm-linux-gnueabihf-readelf -A "$k" | grep Tag_CPU_arch:
done
