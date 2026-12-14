// wtfview_srv - WTFView stream server for DJI FPV Goggles V2 (rooted, fpv.wtf)
//
// Serves TCP clients (the iOS app) one WTFV-framed stream:
//   'W''T''F''V' | u16 port (LE) | u16 len (LE) | payload
//   port 7660  H.264, last (or only) chunk of a frame
//   port 7661  H.264, frame continues in the next chunk
//   port 7655  air unit telemetry (msp-osd DATA packet)
//   port 7656  LZ4 compressed MSP DisplayPort OSD (msp-osd)
//   port 7650  goggles battery mV (u32) + temperature (s32)
//
// Video comes from libwtfview_tap.so inside dji_gls_wm150 (abstract SEQPACKET
// socket "@wtfview_tap"); OSD/telemetry are sniffed from the goggles' UDP traffic
// exactly like WTFView-Android's wtf_forwarder.
//
// Usage: wtfview_srv [port]   (default 8554, listens on all interfaces)

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/if_ether.h>
#include <linux/if_packet.h>
#include <linux/sockios.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <netinet/udp.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <linux/filter.h>
#include <time.h>
#include <unistd.h>

#define TAP_NAME "wtfview_tap"
#define MAX_CLIENTS 4
#define MAX_FRAME (1 << 20)
#define CHUNK 60000

// Per client, everything goes through ONE ordered queue, so OSD and telemetry stay
// in sync with the video frames around them (for a viewer, DJI Fly style).
// Delay is capped at MAX_QUEUED_FRAMES of video (~33 ms at 60 fps) plus a small
// kernel socket buffer: a client that falls further behind skips video until the
// next keyframe. OSD/telemetry are never thrown away: while video is skipped, the
// newest packet of each kind is held and sent together with that keyframe, so
// video and OSD jump forward together.
#define QUEUE_BUF (2 << 20)
#define MAX_QUEUED_FRAMES 2
#define SOCK_SNDBUF (32 << 10)   // the kernel doubles it: ~64 KB, ~25 ms at 21 Mbit/s
#define SMALL_MAX 4096

#define PORT_VIDEO_END 7660
#define PORT_VIDEO_MORE 7661
// Latency measurement: 7662 (server -> client) comes right before each frame's
// chunks: u64 LE microseconds (CLOCK_MONOTONIC) when the frame left dji_gls.
// 7663 is a clock ping: the client sends u64 LE of its own clock, the server
// echoes it followed by u64 LE of its clock, so the client can map the frame
// stamps onto its own clock (NTP style) and show glass-to-glass delay.
#define PORT_STAMP 7662
#define PORT_PING 7663

static const uint16_t small_ports[] = {7656, 7655, 7650};
#define N_SMALL (sizeof small_ports / sizeof small_ports[0])

typedef struct {
    uint16_t len;          // 0 = empty
    uint8_t data[SMALL_MAX];
} held_t;

typedef struct {
    int fd;
    char addr[16];
    uint8_t *buf;
    size_t off, len;       // pending bytes are buf[off .. off+len), whole WTFV packets
    size_t pkt_left;       // bytes left of the packet being sent (0 = at a packet boundary)
    int pkt_video;         // that packet is a video chunk
    int pkt_vend;          // ... the last chunk of its frame
    int queued_frames;     // video frames not yet completely handed to the kernel
    int wait_sps;          // skip video until a frame that starts with SPS
    held_t held[N_SMALL];  // newest OSD/telemetry while video is skipped
    unsigned long frames, skipped, small_sent, small_merged;
    int max_queued;        // highest queued_frames since the last stats line
    uint8_t rx[64];        // bytes from the client (clock pings)
    size_t rx_len;
} client_t;

static client_t clients[MAX_CLIENTS];
static int tap_fd = -1, tap_listen = -1, tcp_listen = -1, sniff_fd = -1;
static int session_requested;
static uint8_t frame_buf[MAX_FRAME];
static unsigned long tap_frames;
static time_t last_video;  // when the last video frame came in

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...) {
    char ts[16];
    time_t t = time(NULL);
    strftime(ts, sizeof ts, "%H:%M:%S", localtime(&t));
    fprintf(stderr, "%s ", ts);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
}

static int nonblock(int fd) { return fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); }

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

static void put_le64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
}

static int small_index(uint16_t port) {
    for (size_t i = 0; i < N_SMALL; i++) if (small_ports[i] == port) return (int)i;
    return -1;
}

// Append one WTFV packet; returns 0 when the queue is full.
static int q_put(client_t *c, uint16_t port, const uint8_t *p, uint16_t n) {
    if (c->len + 8 + n > QUEUE_BUF) return 0;
    if (c->off + c->len + 8 + n > QUEUE_BUF) {   // compact
        memmove(c->buf, c->buf + c->off, c->len);
        c->off = 0;
    }
    uint8_t *w = c->buf + c->off + c->len;
    w[0] = 'W'; w[1] = 'T'; w[2] = 'F'; w[3] = 'V';
    w[4] = port & 0xff; w[5] = port >> 8;
    w[6] = n & 0xff; w[7] = n >> 8;
    memcpy(w + 8, p, n);
    c->len += 8 + (size_t)n;
    return 1;
}

static size_t sock_outq(int fd) {
    int v = 0;
    return ioctl(fd, SIOCOUTQ, &v) == 0 && v > 0 ? (size_t)v : 0;
}

static void close_client(client_t *c, const char *why) {
    logf_("client %s closed (%s): %lu frames sent, %lu skipped, %lu osd/telemetry sent (%lu merged while skipping)",
          c->addr, why, c->frames, c->skipped, c->small_sent, c->small_merged);
    close(c->fd);
    c->fd = -1;
    c->off = c->len = c->pkt_left = 0;
    c->queued_frames = 0;
}

static void flush_client(client_t *c) {
    while (c->fd >= 0 && c->len) {
        if (!c->pkt_left) {
            const uint8_t *h = c->buf + c->off;
            c->pkt_left = 8 + (size_t)le16(h + 6);
            uint16_t port = le16(h + 4);
            c->pkt_video = port == PORT_VIDEO_END || port == PORT_VIDEO_MORE;
            c->pkt_vend = port == PORT_VIDEO_END;
        }
        ssize_t w = send(c->fd, c->buf + c->off, c->pkt_left, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
            close_client(c, strerror(errno));
            return;
        }
        c->off += (size_t)w;
        c->len -= (size_t)w;
        c->pkt_left -= (size_t)w;
        if (!c->pkt_left && c->pkt_vend && c->queued_frames > 0) c->queued_frames--;
        if (!c->len) c->off = 0;
    }
}

static int pending(const client_t *c) { return c->len != 0; }

// Drop queued video that has not started sending (but finish the frame in flight,
// so the client never sees half a frame glued to the next one). Queued OSD and
// telemetry stay, merged down to the newest packet of each kind.
static void purge_video(client_t *c) {
    uint8_t *q = c->buf + c->off;
    size_t pos = 0, out;
    int kept_frame = 0;
    if (c->pkt_left) {                             // finish the packet in flight
        pos = c->pkt_left;
        if (c->pkt_video) {                        // ... and the rest of its frame
            int done = c->pkt_vend;
            while (!done && pos + 8 <= c->len) {   // a frame's chunks are queued back to back
                done = le16(q + pos + 4) == PORT_VIDEO_END;
                pos += 8 + (size_t)le16(q + pos + 6);
            }
            kept_frame = 1;
        }
    }
    // Find the newest small packet of each kind after pos.
    size_t last[N_SMALL];
    for (size_t i = 0; i < N_SMALL; i++) last[i] = (size_t)-1;
    for (size_t at = pos; at + 8 <= c->len; at += 8 + (size_t)le16(q + at + 6)) {
        int si = small_index(le16(q + at + 4));
        if (si >= 0) {
            if (last[si] != (size_t)-1) c->small_merged++;
            last[si] = at;
        }
    }
    // Compact: keep [0, pos) and those newest small packets, in their original order.
    out = pos;
    for (size_t at = pos; at + 8 <= c->len;) {
        size_t plen = 8 + (size_t)le16(q + at + 6);
        int si = small_index(le16(q + at + 4));
        if (si >= 0 && last[si] == at) {
            memmove(q + out, q + at, plen);
            out += plen;
        }
        at += plen;
    }
    c->len = out;
    c->queued_frames = kept_frame;
}

// Queue a small packet (OSD/telemetry). Never dropped: while the client skips video,
// keep only the newest of each kind and release it with the next keyframe.
static void put_small(client_t *c, uint16_t port, const uint8_t *p, uint16_t n) {
    int si = small_index(port);
    int video_flowing = time(NULL) - last_video <= 1;
    if (c->wait_sps && video_flowing && si >= 0 && n <= SMALL_MAX) {
        if (c->held[si].len) c->small_merged++;
        memcpy(c->held[si].data, p, n);
        c->held[si].len = n;
        return;
    }
    if (!q_put(c, port, p, n)) {   // queue full: make room by dropping video
        purge_video(c);
        c->wait_sps = 1;
        if (!q_put(c, port, p, n)) return;
    }
    c->small_sent++;
}

static void broadcast_small(uint16_t port, const uint8_t *p, uint16_t n) {
    for (int i = 0; i < MAX_CLIENTS; i++) {
        client_t *c = &clients[i];
        if (c->fd < 0) continue;
        put_small(c, port, p, n);
        flush_client(c);
    }
}

static int starts_with_sps(const uint8_t *f, size_t n) {
    // frame = [00 00 00 01 | 00 00 01] NAL ... ; SPS nal_unit_type 7
    for (size_t i = 0; i + 3 < n && i < 64; i++) {
        if (f[i] == 0 && f[i + 1] == 0 && f[i + 2] == 1) return (f[i + 3] & 0x1f) == 7;
    }
    return 0;
}

static void broadcast_frame(const uint8_t *f, size_t n, uint64_t stamp_us) {
    int sps = starts_with_sps(f, n);
    size_t need = n + 8 * (n / CHUNK + 1) + 16;
    uint8_t stamp[8];
    put_le64(stamp, stamp_us);
    last_video = time(NULL);
    for (int i = 0; i < MAX_CLIENTS; i++) {
        client_t *c = &clients[i];
        if (c->fd < 0) continue;
        flush_client(c);
        if (c->fd < 0) continue;
        if (c->queued_frames >= MAX_QUEUED_FRAMES) {
            if (!sps) {                      // too far behind: skip to the next keyframe
                c->skipped++;
                c->wait_sps = 1;
                continue;
            }
            purge_video(c);                  // keyframe: drop the backlog, start fresh
        }
        if (c->wait_sps && !sps) { c->skipped++; continue; }
        if (c->len + need + N_SMALL * (SMALL_MAX + 8) > QUEUE_BUF) purge_video(c);
        if (c->wait_sps) {                   // resume: newest OSD/telemetry go with this keyframe
            c->wait_sps = 0;
            for (size_t k = 0; k < N_SMALL; k++) {
                if (c->held[k].len && q_put(c, small_ports[k], c->held[k].data, c->held[k].len)) c->small_sent++;
                c->held[k].len = 0;
            }
        }
        q_put(c, PORT_STAMP, stamp, sizeof stamp);
        for (size_t o = 0; o < n; o += CHUNK) {
            size_t k = n - o < CHUNK ? n - o : CHUNK;
            q_put(c, o + k < n ? PORT_VIDEO_MORE : PORT_VIDEO_END, f + o, (uint16_t)k);
        }
        c->queued_frames++;
        if (c->queued_frames > c->max_queued) c->max_queued = c->queued_frames;
        c->frames++;
        flush_client(c);
    }
}

// Answer clock pings: 'WTFV' 7663 len 8 | u64 client clock.
static void on_client_data(client_t *c, size_t got) {
    uint64_t t = now_us();
    c->rx_len += got;
    size_t i = 0;
    while (c->rx_len - i >= 8) {
        if (memcmp(c->rx + i, "WTFV", 4) != 0) { i++; continue; }
        size_t n = le16(c->rx + i + 6);
        if (n > sizeof c->rx - 8) { i++; continue; }
        if (c->rx_len - i < 8 + n) break;
        if (le16(c->rx + i + 4) == PORT_PING && n == 8) {
            uint8_t pong[16];
            memcpy(pong, c->rx + i + 8, 8);
            put_le64(pong + 8, t);
            q_put(c, PORT_PING, pong, sizeof pong);
            flush_client(c);
            if (c->fd < 0) return;
        }
        i += 8 + n;
    }
    memmove(c->rx, c->rx + i, c->rx_len - i);
    c->rx_len -= i;
}

static int any_client(void) {
    for (int i = 0; i < MAX_CLIENTS; i++) if (clients[i].fd >= 0) return 1;
    return 0;
}

// Work only while someone watches. With no viewer: the OSD sniffer socket is closed
// (it would otherwise copy every IP packet inside the goggles), the tap is told to
// stop forwarding video ("PAUS"), and the goggles' battery is not read.
static int viewers_on = -1;   // last state applied (-1: not yet)

static void tap_tell_viewers(int on) {
    if (tap_fd >= 0) send(tap_fd, on ? "PLAY" : "PAUS", 4, MSG_DONTWAIT | MSG_NOSIGNAL);
}

// Kernel-side filter for the sniffer: pass only incoming, unfragmented UDP to or
// from port 7655/7656. Without it every IP packet, including our own outgoing
// video stream (~1800 packets/s), would be copied to us and dropped here.
static void attach_sniff_filter(int fd) {
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, (uint32_t)(SKF_AD_OFF + SKF_AD_PKTTYPE)),  // 0
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, PACKET_OUTGOING, 11, 0),                 // 1 -> drop
        BPF_STMT(BPF_LD | BPF_B | BPF_ABS, 9),                                         // 2 protocol
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, IPPROTO_UDP, 0, 9),                        // 3 -> drop
        BPF_STMT(BPF_LD | BPF_H | BPF_ABS, 6),                                         // 4 fragment
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, 0x1fff, 7, 0),                           // 5 -> drop
        BPF_STMT(BPF_LDX | BPF_B | BPF_MSH, 0),                                        // 6 x = IP header len
        BPF_STMT(BPF_LD | BPF_H | BPF_IND, 0),                                         // 7 source port
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 7655, 5, 0),                               // 8 -> accept
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 7656, 4, 0),                               // 9 -> accept
        BPF_STMT(BPF_LD | BPF_H | BPF_IND, 2),                                         // 10 dest port
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 7655, 2, 0),                               // 11 -> accept
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 7656, 1, 0),                               // 12 -> accept
        BPF_STMT(BPF_RET | BPF_K, 0),                                                  // 13 drop
        BPF_STMT(BPF_RET | BPF_K, 0xffff),                                             // 14 accept
    };
    struct sock_fprog prog = {(unsigned short)(sizeof code / sizeof code[0]), code};
    if (setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &prog, sizeof prog) != 0)
        perror("sniff filter (OSD still works, more CPU)");
}

static void apply_viewers(void) {
    int on = any_client();
    if (on == viewers_on) return;
    viewers_on = on;
    if (on && sniff_fd < 0) {
        sniff_fd = socket(AF_PACKET, SOCK_DGRAM | SOCK_CLOEXEC, htons(ETH_P_IP));
        if (sniff_fd < 0) perror("sniff socket (OSD disabled)");
        else attach_sniff_filter(sniff_fd);
    } else if (!on && sniff_fd >= 0) {
        close(sniff_fd);
        sniff_fd = -1;
    }
    tap_tell_viewers(on);
    logf_(on ? "viewer connected: OSD sniffer and video on" : "no viewers: OSD sniffer and video forwarding off");
}

static void maybe_request_session(void) {
    if (tap_fd >= 0 && !session_requested && any_client()) {
        if (send(tap_fd, "RMVT", 4, MSG_NOSIGNAL) == 4) {
            session_requested = 1;
            logf_("asked dji_gls for a liveview session");
        }
    }
}

static int listen_tap(void) {
    int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    struct sockaddr_un sa = {.sun_family = AF_UNIX};
    memcpy(sa.sun_path + 1, TAP_NAME, sizeof(TAP_NAME) - 1);
    socklen_t len = offsetof(struct sockaddr_un, sun_path) + 1 + sizeof(TAP_NAME) - 1;
    if (fd < 0 || bind(fd, (struct sockaddr *)&sa, len) != 0 || listen(fd, 2) != 0) {
        perror("tap listen");
        exit(1);
    }
    return fd;
}

static int listen_tcp(int port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_ANY)};
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0 || listen(fd, 4) != 0) {
        perror("tcp listen");
        exit(1);
    }
    return fd;
}

static void accept_client(void) {
    struct sockaddr_in peer;
    socklen_t pl = sizeof peer;
    int fd = accept(tcp_listen, (struct sockaddr *)&peer, &pl);
    if (fd < 0) return;
    int slot = -1;
    for (int i = 0; i < MAX_CLIENTS; i++) if (clients[i].fd < 0) { slot = i; break; }
    if (slot < 0) { close(fd); return; }
    nonblock(fd);
    int one = 1, sb = SOCK_SNDBUF, idle = 2, intvl = 1, cnt = 3;
    unsigned int user_timeout = 3000;   // ms: a pulled cable sends no FIN, notice it fast
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sb, sizeof sb);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof idle);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof intvl);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof cnt);
    setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &user_timeout, sizeof user_timeout);
    client_t *c = &clients[slot];
    c->fd = fd;
    snprintf(c->addr, sizeof c->addr, "%s", inet_ntoa(peer.sin_addr));
    c->off = c->len = c->pkt_left = 0;
    c->queued_frames = c->max_queued = 0;
    for (size_t k = 0; k < N_SMALL; k++) c->held[k].len = 0;
    c->wait_sps = 1;
    c->frames = c->skipped = c->small_sent = c->small_merged = 0;
    c->rx_len = 0;
    logf_("client %s connected", c->addr);
    maybe_request_session();
}

static void on_tap_message(void) {
    ssize_t n = recv(tap_fd, frame_buf, sizeof frame_buf, MSG_DONTWAIT);
    if (n <= 0) {
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
        logf_("tap disconnected (dji_gls restarted?)");
        close(tap_fd);
        tap_fd = -1;
        session_requested = 0;
        return;
    }
    if (n == 5 && memcmp(frame_buf, "HELO", 4) == 0) {
        session_requested = frame_buf[4] == '1';
        logf_("tap connected, session already running: %d", session_requested);
        tap_tell_viewers(any_client());
        maybe_request_session();
        return;
    }
    if (n == 4 && memcmp(frame_buf, "IDLE", 4) == 0) {
        logf_("dji_gls ended the liveview session");
        session_requested = 0;
        for (int i = 0; i < MAX_CLIENTS; i++) clients[i].wait_sps = 1;
        maybe_request_session();
        return;
    }
    tap_frames++;
    broadcast_frame(frame_buf, (size_t)n, now_us());
}

// ---- OSD / telemetry sniffing (same as WTFView-Android wtf_forwarder) ----
static void on_sniff(void) {
    uint8_t rx[8192];
    struct sockaddr_ll sll;
    socklen_t sl = sizeof sll;
    ssize_t n = recvfrom(sniff_fd, rx, sizeof rx, MSG_DONTWAIT, (struct sockaddr *)&sll, &sl);
    if (n < (ssize_t)sizeof(struct iphdr) || sll.sll_pkttype == PACKET_OUTGOING) return;
    struct iphdr *ip = (struct iphdr *)rx;
    if (ip->version != 4 || ip->protocol != IPPROTO_UDP) return;
    int hl = ip->ihl * 4;
    if (n < hl + (ssize_t)sizeof(struct udphdr)) return;
    struct udphdr *u = (struct udphdr *)(rx + hl);
    uint16_t dp = ntohs(u->uh_dport), sp = ntohs(u->uh_sport);
    uint16_t port = (dp == 7655 || dp == 7656) ? dp : (sp == 7655 || sp == 7656) ? sp : 0;
    if (!port) return;
    int plen = ntohs(u->uh_ulen) - (int)sizeof(struct udphdr);
    if (plen <= 0 || hl + (int)sizeof(struct udphdr) + plen > n) return;
    broadcast_small(port, rx + hl + sizeof(struct udphdr), (uint16_t)plen);
}

static long read_long(const char *path) {
    char b[32];
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    ssize_t n = read(fd, b, sizeof b - 1);
    close(fd);
    if (n <= 0) return 0;
    b[n] = 0;
    return atol(b);
}

static void send_goggles_telemetry(void) {
    long adc = read_long("/sys/devices/platform/soc/f0a00000.apb/f0a71000.omc/voltage5");
    int32_t temp = (int32_t)read_long("/sys/devices/platform/soc/f0a00000.apb/f0a71000.omc/temp1");
    float v = adc > 0 ? adc * 0.0222f - 0.6502f : 0;
    uint32_t mv = v > 0 ? (uint32_t)(v * 1000.0f + 0.5f) : 0;
    uint8_t p[8];
    memcpy(p, &mv, 4);
    memcpy(p + 4, &temp, 4);
    if (mv || temp) broadcast_small(7650, p, sizeof p);
}

int main(int argc, char **argv) {
    int port = argc > 1 ? atoi(argv[1]) : 8554;
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < MAX_CLIENTS; i++) {
        clients[i].fd = -1;
        clients[i].buf = malloc(QUEUE_BUF);
        if (!clients[i].buf) return 1;
    }
    tap_listen = listen_tap();
    tcp_listen = listen_tcp(port);
    logf_("wtfview_srv listening on tcp/%d", port);
    apply_viewers();

    time_t last_telem = 0, last_stats = time(NULL);
    unsigned long last_frames = 0;
    for (;;) {
        struct pollfd p[4 + MAX_CLIENTS];
        int np = 0;
        p[np++] = (struct pollfd){tap_listen, POLLIN, 0};
        p[np++] = (struct pollfd){tcp_listen, POLLIN, 0};
        int tap_i = -1, sniff_i = -1;
        if (tap_fd >= 0) { tap_i = np; p[np++] = (struct pollfd){tap_fd, POLLIN, 0}; }
        if (sniff_fd >= 0) { sniff_i = np; p[np++] = (struct pollfd){sniff_fd, POLLIN, 0}; }
        int ci[MAX_CLIENTS];
        for (int i = 0; i < MAX_CLIENTS; i++) {
            ci[i] = -1;
            if (clients[i].fd < 0) continue;
            ci[i] = np;
            p[np++] = (struct pollfd){clients[i].fd, (short)(POLLIN | (pending(&clients[i]) ? POLLOUT : 0)), 0};
        }
        poll(p, (nfds_t)np, any_client() ? 200 : 1000);

        if (p[0].revents & POLLIN) {
            int fd = accept4(tap_listen, NULL, NULL, SOCK_CLOEXEC);
            if (fd >= 0) {
                if (tap_fd >= 0) close(tap_fd);
                tap_fd = fd;
                int sz = 4 << 20;
                setsockopt(fd, SOL_SOCKET, SO_RCVBUFFORCE, &sz, sizeof sz);
                session_requested = 0;
            }
        }
        if (p[1].revents & POLLIN) accept_client();
        if (tap_i >= 0 && tap_fd >= 0 && p[tap_i].revents) {
            for (int k = 0; k < 8 && tap_fd >= 0; k++) on_tap_message();
        }
        if (sniff_i >= 0 && (p[sniff_i].revents & POLLIN)) {
            for (int k = 0; k < 32; k++) on_sniff();
        }
        for (int i = 0; i < MAX_CLIENTS; i++) {
            client_t *c = &clients[i];
            if (ci[i] < 0 || c->fd < 0) continue;
            short re = p[ci[i]].revents;
            if (re & POLLIN) {   // clock pings; also detects EOF
                ssize_t r = recv(c->fd, c->rx + c->rx_len, sizeof c->rx - c->rx_len, MSG_DONTWAIT);
                if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR)) { close_client(c, "eof"); continue; }
                if (r > 0) on_client_data(c, (size_t)r);
            }
            if (re & (POLLERR | POLLHUP)) { close_client(c, "hup"); continue; }
            if (re & POLLOUT) flush_client(c);
        }

        time_t now = time(NULL);
        apply_viewers();
        if (now != last_telem && viewers_on) { last_telem = now; send_goggles_telemetry(); }
        if (now - last_stats >= 10) {
            logf_("tap %s, video %.1f fps", tap_fd >= 0 ? "up" : "down",
                  (tap_frames - last_frames) / (double)(now - last_stats));
            last_frames = tap_frames;
            last_stats = now;
            for (int i = 0; i < MAX_CLIENTS; i++) {
                client_t *c = &clients[i];
                if (c->fd < 0) continue;
                logf_("  client %s: %lu frames sent, %lu skipped, max %d frames queued, socket %zu KB, osd/telemetry %lu sent (%lu merged)",
                      c->addr, c->frames, c->skipped, c->max_queued, sock_outq(c->fd) >> 10,
                      c->small_sent, c->small_merged);
                c->max_queued = c->queued_frames;
            }
        }
    }
}
