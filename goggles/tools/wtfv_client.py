"""Test client for wtfview_srv: connects, parses WTFV packets, reports per-port
stats, and saves the H.264 elementary stream.

    python wtfv_client.py HOST [PORT] [SECONDS] [out.h264]
"""
import collections
import socket
import struct
import sys
import time

host = sys.argv[1]
port = int(sys.argv[2]) if len(sys.argv) > 2 else 8554
secs = float(sys.argv[3]) if len(sys.argv) > 3 else 10
out = open(sys.argv[4], "wb") if len(sys.argv) > 4 else None

s = socket.create_connection((host, port), timeout=5)
s.settimeout(1)
buf = bytearray()
counts = collections.Counter()
nbytes = collections.Counter()
frames, first_frame_t, t0 = 0, None, time.time()
frame = bytearray()
nal_types = collections.Counter()
while time.time() - t0 < secs:
    try:
        d = s.recv(1 << 20)
    except socket.timeout:
        continue
    if not d:
        print("server closed")
        break
    buf += d
    while len(buf) >= 8:
        if buf[:4] != b"WTFV":
            i = buf.find(b"WTFV", 1)
            print("resync, skipped", i if i > 0 else len(buf))
            del buf[: i if i > 0 else len(buf)]
            continue
        p, n = struct.unpack_from("<HH", buf, 4)
        if len(buf) < 8 + n:
            break
        payload = bytes(buf[8 : 8 + n])
        del buf[: 8 + n]
        counts[p] += 1
        nbytes[p] += n
        if p in (7660, 7661):
            frame += payload
            if p == 7660:
                frames += 1
                if first_frame_t is None:
                    first_frame_t = time.time() - t0
                    print("first frame after %.2fs, starts %s" % (first_frame_t, frame[:8].hex()))
                i = 0
                while True:
                    j = frame.find(b"\x00\x00\x01", i)
                    if j < 0:
                        break
                    nal_types[frame[j + 3] & 0x1F] += 1
                    i = j + 3
                if out:
                    out.write(frame)
                frame = bytearray()
el = time.time() - t0
print("elapsed %.1fs" % el)
for p in sorted(counts):
    print("  port %d: %d pkts, %d bytes" % (p, counts[p], nbytes[p]))
if frames:
    print("  video: %d frames (%.1f fps), %.1f Mbit/s, NAL types %s"
          % (frames, frames / (el - first_frame_t), (nbytes[7660] + nbytes[7661]) * 8 / el / 1e6, dict(nal_types)))
