#!/bin/sh
# Install / remove the WTFView iOS goggles side over ADB (run on the PC, goggles on USB).
#
#   sh install.sh            # copy files, enable the dji_gls video tap (needs a reboot once)
#   sh install.sh --boot     # also start the iPhone link automatically at every boot
#   sh install.sh --remove   # remove everything and reboot the goggles
#
# Files on the goggles:
#   /opt/wtfview/{wtfnet.sh,wtfview_srv,usb_f_ecm.ko}
#   /opt/etc/preload.d/libwtfview_tap.so  (+ symlink in preload.d/dji_gls_wm150/)
#   /opt/etc/dinit.d/wtfview              (+ boot.d/wtfview with --boot)
set -e
cd "$(dirname "$0")"
ADB=${ADB:-adb}
export MSYS_NO_PATHCONV=1

if [ "$1" = "--remove" ]; then
  # Don't run "wtfnet.sh stop" here: it detaches USB, which cuts this adb session and
  # kills the script half way (USB left off). Delete the files, then reboot: the
  # reboot drops the USB network function, the module and the video tap.
  $ADB shell "rm -f /opt/etc/dinit.d/boot.d/wtfview /opt/etc/dinit.d/wtfview /opt/etc/preload.d/dji_gls_wm150/libwtfview_tap.so /opt/etc/preload.d/libwtfview_tap.so; rm -rf /opt/wtfview; sync"
  if $ADB shell "ls -d /opt/wtfview /opt/etc/preload.d/libwtfview_tap.so /opt/etc/preload.d/dji_gls_wm150/libwtfview_tap.so /opt/etc/dinit.d/wtfview 2>/dev/null" | grep -q .; then
    echo "Some files could not be removed."; exit 1
  fi
  echo "Removed. Rebooting the goggles."
  $ADB reboot
  exit 0
fi

$ADB shell "mkdir -p /opt/wtfview"
$ADB push wtfnet.sh /opt/wtfview/wtfnet.sh
$ADB push srv/wtfview_srv /opt/wtfview/wtfview_srv
$ADB push kmod/out/usb_f_ecm.ko /opt/wtfview/usb_f_ecm.ko
$ADB push tap/libwtfview_tap.so /opt/etc/preload.d/libwtfview_tap.so
$ADB shell "sed -i 's/\r\$//' /opt/wtfview/wtfnet.sh; chmod 755 /opt/wtfview/wtfnet.sh /opt/wtfview/wtfview_srv /opt/etc/preload.d/libwtfview_tap.so; \
  ln -sf /opt/etc/preload.d/libwtfview_tap.so /opt/etc/preload.d/dji_gls_wm150/libwtfview_tap.so; \
  printf 'type = scripted\ncommand = /system/bin/sh /opt/wtfview/wtfnet.sh start\nstop-command = /system/bin/sh /opt/wtfview/wtfnet.sh stop\n' > /opt/etc/dinit.d/wtfview; sync"

if [ "$1" = "--boot" ]; then
  $ADB shell "ln -sf ../wtfview /opt/etc/dinit.d/boot.d/wtfview; sync"
  echo "Installed; the iPhone link starts at every boot."
else
  echo "Installed. Start the iPhone link with:  adb shell sh /opt/wtfview/wtfnet.sh start"
fi
# (the goggles' adbd doesn't return exit codes, so check the output)
if $ADB shell "busybox grep -c wtfview_tap /proc/\$(busybox pidof dji_gls_wm150_original)/maps" | grep -q '^[1-9]'; then
  echo "Video tap is loaded."
else
  echo "Reboot the goggles once so dji_gls loads the video tap:  adb reboot"
fi
