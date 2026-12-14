#!/system/bin/sh
# WTFView iOS - goggles side (DJI FPV Goggles V2, rooted with fpv.wtf)
#
# Adds a CDC-ECM USB Ethernet function (which iOS supports) next to the stock
# USB functions and runs wtfview_srv, which streams H.264 + OSD + telemetry
# over TCP port 8554 (video via libwtfview_tap.so inside dji_gls_wm150).
#
#   sh wtfnet.sh start    # add ECM, DHCP, stream server
#   sh wtfnet.sh start debug   # same, plus a Safari test page (:8080) and a link
#                              # log every second (sh wtfnet.sh diag)
#   sh wtfnet.sh stop     # remove ECM, stop services (stock USB layout)
#   sh wtfnet.sh status
#
# Stock functions keep their slots and interface numbers (rndis 0-1, msc 2,
# bulk 3, acm 4-5, adb 6); ECM is appended as interfaces 7-8.
# Nothing here is persistent: rebooting the goggles restores stock USB.

ACTION=${1:-start}
DEBUG=$2
DIR=$(cd "$(dirname "$0")" && pwd)
RUN=/tmp/wtfview
G=/sys/kernel/config/usb_gadget/g1
C=$G/configs/c.1
FUNC=ecm.usb0
IP=192.168.243.1
PORT=8554
mkdir -p $RUN
LOG=$RUN/wtfnet.log

log() { echo "$(date +%T) $*" | tee -a "$LOG"; }

# start/stop briefly detach USB, which drops an adb session running this script and
# would kill it half way (USB left off until a reboot). So always finish detached.
if [ "$ACTION" = start -o "$ACTION" = stop ] && [ -z "$WTFNET_DETACHED" ]; then
  WTFNET_DETACHED=1 busybox setsid sh "$0" "$ACTION" $DEBUG > /dev/null 2>&1 < /dev/null &
  echo "wtfnet $ACTION running in the background (USB reconnects in a few seconds)."
  echo "Check with: sh $0 status   (log: $LOG)"
  exit 0
fi

stop_services() {
  for p in udhcpd srv httpd diag; do
    [ -f "$RUN/$p.pid" ] && kill "$(cat "$RUN/$p.pid")" 2>/dev/null
    rm -f "$RUN/$p.pid"
  done
}

# Detach the gadget, apply a change, re-attach. After a detach, adbd and DJI's
# bulk process re-initialise their FunctionFS endpoints, and the kernel refuses
# to bind until they are ready, so retry and verify (DJI's own init waits too).
# If it never binds, hand USB back to DJI's init so the goggles stay reachable.
# DJI's dwc3 driver crashes the kernel (NULL deref in dwc3_gadget_ep_dequeue)
# if the gadget is detached while a USB control request is in flight, which
# happens while a host is still enumerating us. So only detach once the USB
# state has been unchanged for 4 s (and never within 4 s of our own attach).
wait_usb_quiet() {
  S=/sys/class/udc/f0100000.usb/state
  last=$(cat $S); quiet=0; n=0
  while [ $quiet -lt 8 ] && [ $n -lt 60 ]; do
    busybox sleep 0.5; n=$((n+1))
    now=$(cat $S)
    if [ "$now" = "$last" ]; then quiet=$((quiet+1)); else quiet=0; last=$now; fi
  done
  if [ -f "$RUN/attached_at" ]; then
    left=$(( $(cat "$RUN/attached_at") + 4 - $(date +%s) ))
    [ $left -gt 0 ] && sleep $left
  fi
}

rebind() {
  wait_usb_quiet
  echo "" > $G/UDC
  "$@"
  i=0
  while [ $i -lt 15 ]; do
    i=$((i+1))
    sleep 1
    echo f0100000.usb > $G/UDC 2>/dev/null
    if [ "$(cat $G/UDC)" = "f0100000.usb" ]; then
      date +%s > "$RUN/attached_at"
      log "USB re-attached (try $i)"
      sleep 1
      return 0
    fi
  done
  log "USB re-attach failed, restoring stock USB through init"
  rm -f "$C/f6"
  setprop sys.usb.config none
  sleep 2
  setprop sys.usb.config rndis,mass_storage,bulk,acm,adb
  return 1
}

case "$ACTION" in
start)
  # at boot, wait for DJI's init to finish configuring the stock gadget
  n=0
  while [ "$(cat $G/UDC 2>/dev/null)" = "" ] || [ ! -L "$C/f5" ]; do
    n=$((n+1)); [ $n -gt 60 ] && { log "gadget not ready"; exit 1; }
    sleep 1
  done
  grep -q '^usb_f_ecm ' /proc/modules || insmod "$DIR/usb_f_ecm.ko" || { log "insmod failed"; exit 1; }
  [ -d "$G/functions/$FUNC" ] || mkdir "$G/functions/$FUNC" || { log "mkdir $FUNC failed"; exit 1; }
  stop_services
  if [ ! -L "$C/f6" ]; then
    log "adding ECM (USB reconnects for a moment)"
    rebind ln -s "$G/functions/$FUNC" "$C/f6" || exit 1
  fi
  IFACE=$(cat "$G/functions/$FUNC/ifname")
  ifconfig "$IFACE" $IP netmask 255.255.255.0 up

  # DHCP: an address only. No router/DNS, so the phone keeps Wi-Fi/cellular for internet.
  cat > "$RUN/udhcpd.conf" <<EOF
start 192.168.243.10
end 192.168.243.20
interface $IFACE
max_leases 10
option subnet 255.255.255.0
option lease 86400
lease_file $RUN/udhcpd.leases
pidfile $RUN/udhcpd.pid
EOF
  touch "$RUN/udhcpd.leases"
  busybox udhcpd "$RUN/udhcpd.conf"

  grep -q wtfview_tap /proc/$(busybox pidof dji_gls_wm150_original)/maps 2>/dev/null ||
    log "WARNING: libwtfview_tap.so is not loaded in dji_gls (install it, then reboot): no video, OSD only"
  chmod 755 "$DIR/wtfview_srv"
  busybox setsid "$DIR/wtfview_srv" $PORT >> "$RUN/srv.log" 2>&1 < /dev/null &
  echo $! > "$RUN/srv.pid"

  if [ "$DEBUG" != debug ]; then
    log "ready: $IFACE $IP, stream tcp/$PORT"
    exit 0
  fi

  # Debug extras. Link test page: open http://192.168.243.1:8080 in Safari on the phone
  mkdir -p "$RUN/www"
  echo "<html><meta name=viewport content='width=device-width'><body style='font:20px -apple-system,sans-serif;padding:20px'><h2>WTFView: goggles link OK</h2><p>Goggles $IP, stream on tcp port $PORT.</p></body></html>" > "$RUN/www/index.html"
  busybox setsid busybox httpd -f -p $IP:8080 -h "$RUN/www" > /dev/null 2>&1 < /dev/null &
  echo $! > "$RUN/httpd.pid"

  # Link diagnostics: one line per change in USB state, ECM traffic, DHCP leases or
  # stream clients, so a phone session can be checked afterwards (sh wtfnet.sh diag).
  busybox setsid sh -c '
    prev=""
    while true; do
      st=$(cat /sys/class/udc/f0100000.usb/state)
      cfg=$(cat '"$G"'/configs/c.1/strings/0x409/configuration 2>/dev/null)
      rx=$(cat /sys/class/net/'"$IFACE"'/statistics/rx_packets)
      tx=$(cat /sys/class/net/'"$IFACE"'/statistics/tx_packets)
      car=$(cat /sys/class/net/'"$IFACE"'/carrier 2>/dev/null)
      lease=$(busybox dumpleases -f '"$RUN"'/udhcpd.leases 2>/dev/null | busybox tail -n +2 | busybox awk "{print \$2}" | busybox tr "\n" " ")
      cl=$(busybox netstat -tn 2>/dev/null | busybox grep -c ":'"$PORT"' .*ESTABLISHED")
      cur="usb=$st carrier=$car rx=$rx tx=$tx leases=[$lease] clients=$cl"
      # traffic counters alone change constantly: log them at most every 10 s
      key="usb=$st carrier=$car leases=[$lease] clients=$cl"
      now=$(date +%s)
      if [ "$key" != "$prev" ] || [ $((now - last)) -ge 10 -a "$rx" != "$lastrx" ]; then
        echo "$(date +%T) $cur" >> '"$RUN"'/diag.log
        prev=$key; last=$now; lastrx=$rx
      fi
      sleep 1
    done' > /dev/null 2>&1 < /dev/null &
  echo $! > "$RUN/diag.pid"

  log "ready: $IFACE $IP, stream tcp/$PORT, test page http://$IP:8080, link log on (debug)"
  ;;
stop)
  stop_services
  if [ -L "$C/f6" ]; then
    log "removing ECM (USB reconnects for a moment)"
    rebind rm -f "$C/f6"
  fi
  log "stopped"
  ;;
diag)
  cat "$RUN/diag.log" 2>/dev/null
  echo "--- kernel"
  dmesg | busybox grep -i -E 'ecm|usb0|configfs-gadget|USB_STATE|dwc3' | busybox tail -25
  ;;
status)
  ls -l $C | grep ' f[0-9]'
  ifconfig usb0 2>/dev/null | grep -E 'inet|RX bytes'
  busybox ps | grep -E 'udhcpd|wtfview_srv|httpd' | grep -v grep
  tail -5 "$RUN/srv.log" 2>/dev/null
  ;;
*) echo "usage: $0 start|stop|status|diag"; exit 1 ;;
esac
