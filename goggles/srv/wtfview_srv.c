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
#include <time.h>
#include <unistd.h>

#define TAP_NAME "wtfview_tap"
#define MAX_CLIENTS 4
#define MAX_FRAME (1 << 20)
#define CHUNK 60000

// Per client there are two queues: small OSD/telemetry packets ("ctrl") always go
// out first, at the next packet boundary, so the OSD never waits behind video.
// Video latency is capped: when more than MAX_LAG bytes of video are waiting
// (our queue + the kernel's socket queue, ~150 ms at 21 Mbit/s), frames are
// skipped until the next keyframe instead of letting a delay build up.
#define CTRL_BUF (64 << 10)
#define VIDEO_BUF (2 << 20)
#define MAX_LAG (384 << 10)
#define SOCK_SNDBUF (128 << 10)

#define PORT_VIDEO_END 7660
#define PORT_VIDEO_MORE 7661

typedef struct {
    uint8_t *buf;
    size_t off, len;      // pending bytes are buf[off .. off+len)
    size_t cap;
} queue_t;

typedef struct {
    int fd;
    char addr[16];
    queue_t ctrl, vid;
    queue_t *cur;         // queue whose packet(s) are being sent, NULL at a packet boundary
    size_t left;          // bytes of cur still to send before the next boundary
    int in_flight_end;    // the video packet in flight is the last chunk of its frame
    int wait_sps;         // skip video until a frame that starts with SPS
    unsigned long frames, dropped, ctrl_sent, ctrl_dropped;
} client_t;

static client_t clients[MAX_CLIENTS];
static int tap_fd = -1, tap_listen = -1, tcp_listen = -1, sniff_fd = -1;
static int session_requested;
static uint8_t frame_buf[MAX_FRAME];
static unsigned long tap_frames;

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

// Append one WTFV packet; returns 0 when the queue is full.
static int q_put(queue_t *q, uint16_t port, const uint8_t *p, uint16_t n) {
    if (q->len + 8 + n > q->cap) return 0;
    if (q->off + q->len + 8 + n > q->cap) {   // compact
        memmove(q->buf, q->buf + q->off, q->len);
        q->off = 0;
    }
    uint8_t *w = q->buf + q->off + q->len;
    w[0] = 'W'; w[1] = 'T'; w[2] = 'F'; w[3] = 'V';
    w[4] = port & 0xff; w[5] = port >> 8;
    w[6] = n & 0xff; w[7] = n >> 8;
    memcpy(w + 8, p, n);
    q->len += 8 + (size_t)n;
    return 1;
}

static size_t sock_outq(int fd) {
    int v = 0;
    return ioctl(fd, SIOCOUTQ, &v) == 0 && v > 0 ? (size_t)v : 0;
}

static void close_client(client_t *c, const char *why) {
    logf_("client %s closed (%s): %lu frames sent, %lu skipped, %lu osd/telemetry sent, %lu lost",
          c->addr, why, c->frames, c->dropped, c->ctrl_sent, c->ctrl_dropped);
    close(c->fd);
    c->fd = -1;
    c->ctrl.off = c->ctrl.len = c->vid.off = c->vid.len = 0;
    c->cur = NULL;
    c->left = 0;
}

static void flush_client(client_t *c) {
    while (c->fd >= 0) {
        if (!c->left) {
            if (c->ctrl.len) {                       // OSD first: every whole packet queued
                c->cur = &c->ctrl;
                c->left = c->ctrl.len;
            } else if (c->vid.len) {                 // then one video packet
                const uint8_t *h = c->vid.buf + c->vid.off;
                c->cur = &c->vid;
                c->left = 8 + (size_t)le16(h + 6);
                c->in_flight_end = le16(h + 4) == PORT_VIDEO_END;
            } else {
                c->cur = NULL;
                return;
            }
        }
        queue_t *q = c->cur;
        ssize_t w = send(c->fd, q->buf + q->off, c->left, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
            close_client(c, strerror(errno));
            return;
        }
        q->off += (size_t)w;
        q->len -= (size_t)w;
        c->left -= (size_t)w;
        if (q->len == 0) q->off = 0;
    }
}

static int pending(const client_t *c) { return c->ctrl.len || c->vid.len; }

static void broadcast_small(uint16_t port, const uint8_t *p, uint16_t n) {
    for (int i = 0; i < MAX_CLIENTS; i++) {
        client_t *c = &clients[i];
        if (c->fd < 0) continue;
        if (q_put(&c->ctrl, port, p, n)) c->ctrl_sent++;
        else c->ctrl_dropped++;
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

// Drop queued video that has not started sending, but finish the frame in flight
// so the client never sees half a frame glued to the next one.
static void purge_video(client_t *c) {
    queue_t *q = &c->vid;
    size_t keep = 0;
    if (c->cur == q && c->left) {
        keep = c->left;                             // rest of the packet in flight
        int frame_done = c->in_flight_end;
        while (!frame_done && keep + 8 <= q->len) { // then up to the end of its frame
            const uint8_t *h = q->buf + q->off + keep;
            frame_done = le16(h + 4) == PORT_VIDEO_END;
            keep += 8 + (size_t)le16(h + 6);
        }
    }
    q->len = keep;
    if (!keep) q->off = 0;
}

static void broadcast_frame(const uint8_t *f, size_t n) {
    int sps = starts_with_sps(f, n);
    size_t need = n + 8 * (n / CHUNK + 1);
    for (int i = 0; i < MAX_CLIENTS; i++) {
        client_t *c = &clients[i];
        if (c->fd < 0) continue;
        if (c->wait_sps && !sps) { c->dropped++; continue; }
        if (sps && c->vid.len + sock_outq(c->fd) > MAX_LAG) purge_video(c);   // fresh start
        size_t lag = c->vid.len + sock_outq(c->fd);
        if (lag > MAX_LAG || c->vid.len + need > c->vid.cap) {   // phone behind: skip to next keyframe
            c->dropped++;
            c->wait_sps = 1;
            continue;
        }
        c->wait_sps = 0;
        for (size_t o = 0; o < n; o += CHUNK) {
            size_t k = n - o < CHUNK ? n - o : CHUNK;
            q_put(&c->vid, o + k < n ? PORT_VIDEO_MORE : PORT_VIDEO_END, f + o, (uint16_t)k);
        }
        c->frames++;
        flush_client(c);
    }
}

static int any_client(void) {
    for (int i = 0; i < MAX_CLIENTS; i++) if (clients[i].fd >= 0) return 1;
    return 0;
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
    c->ctrl.off = c->ctrl.len = c->vid.off = c->vid.len = 0;
    c->cur = NULL;
    c->left = 0;
    c->wait_sps = 1;
    c->frames = c->dropped = c->ctrl_sent = c->ctrl_dropped = 0;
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
    broadcast_frame(frame_buf, (size_t)n);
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
        clients[i].ctrl = (queue_t){malloc(CTRL_BUF), 0, 0, CTRL_BUF};
        clients[i].vid = (queue_t){malloc(VIDEO_BUF), 0, 0, VIDEO_BUF};
        if (!clients[i].ctrl.buf || !clients[i].vid.buf) return 1;
    }
    tap_listen = listen_tap();
    tcp_listen = listen_tcp(port);
    sniff_fd = socket(AF_PACKET, SOCK_DGRAM | SOCK_CLOEXEC, htons(ETH_P_IP));
    if (sniff_fd < 0) perror("sniff socket (OSD disabled)");
    logf_("wtfview_srv listening on tcp/%d", port);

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
        poll(p, (nfds_t)np, 200);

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
            if (re & POLLIN) {   // clients don't send anything; detect EOF
                char junk[256];
                ssize_t r = recv(c->fd, junk, sizeof junk, MSG_DONTWAIT);
                if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR)) { close_client(c, "eof"); continue; }
            }
            if (re & (POLLERR | POLLHUP)) { close_client(c, "hup"); continue; }
            if (re & POLLOUT) flush_client(c);
        }

        time_t now = time(NULL);
        if (now != last_telem) { last_telem = now; send_goggles_telemetry(); }
        if (now - last_stats >= 10) {
            logf_("tap %s, video %.1f fps", tap_fd >= 0 ? "up" : "down",
                  (tap_frames - last_frames) / (double)(now - last_stats));
            last_frames = tap_frames;
            last_stats = now;
            for (int i = 0; i < MAX_CLIENTS; i++) {
                client_t *c = &clients[i];
                if (c->fd < 0) continue;
                logf_("  client %s: %lu frames sent, %lu skipped, lag %zu KB, osd/telemetry %lu sent %lu lost",
                      c->addr, c->frames, c->dropped, (c->vid.len + sock_outq(c->fd)) >> 10,
                      c->ctrl_sent, c->ctrl_dropped);
            }
        }
    }
}
