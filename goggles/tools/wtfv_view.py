"""Live view of the goggles' WTFView stream on a PC (needs ffplay on PATH or at C:/ffmpeg/bin).

    python wtfv_view.py [HOST] [PORT]

HOST defaults to 192.168.42.5 (the goggles over their stock RNDIS USB network on a PC);
on the iPhone link the goggles are 192.168.243.1. Same TCP stream the iOS app reads.
"""
import os
import shutil
import socket
import struct
import subprocess
import sys

host = sys.argv[1] if len(sys.argv) > 1 else "192.168.42.5"
port = int(sys.argv[2]) if len(sys.argv) > 2 else 8554
ffplay = shutil.which("ffplay") or "C:/ffmpeg/bin/ffplay.exe"

player = subprocess.Popen(
    [ffplay, "-hide_banner", "-loglevel", "error", "-window_title", f"WTFView {host}",
     "-fflags", "nobuffer", "-flags", "low_delay", "-framedrop", "-probesize", "32",
     "-analyzeduration", "0", "-sync", "ext", "-framerate", "60", "-f", "h264", "-i", "-",
     # raw H.264 has no timestamps: give every frame pts 0 so ffplay shows it as soon
     # as it is decoded instead of pacing it against a guessed frame rate
     "-vf", "setpts=0"],
    stdin=subprocess.PIPE)

s = socket.create_connection((host, port), timeout=5)
s.settimeout(None)
print(f"connected to {host}:{port}, close the video window to stop")
buf = bytearray()
frames = 0
try:
    while player.poll() is None:
        d = s.recv(1 << 20)
        if not d:
            print("goggles closed the connection")
            break
        buf += d
        while len(buf) >= 8:
            if buf[:4] != b"WTFV":
                i = buf.find(b"WTFV", 1)
                del buf[: i if i > 0 else len(buf)]
                continue
            p, n = struct.unpack_from("<HH", buf, 4)
            if len(buf) < 8 + n:
                break
            if p in (7660, 7661):
                player.stdin.write(buf[8:8 + n])
                if p == 7660:
                    player.stdin.flush()
                    frames += 1
            del buf[:8 + n]
except (BrokenPipeError, OSError):
    pass
finally:
    print(f"{frames} frames")
    s.close()
    try:
        player.stdin.close()
    except OSError:
        pass
    player.wait()
