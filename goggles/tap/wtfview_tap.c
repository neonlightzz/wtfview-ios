// libwtfview_tap.so - wtfos preload module for dji_gls_wm150 (DJI FPV Goggles V2)
//
// Lets a local process (wtfview_srv) receive the goggles' liveview H.264 without a
// USB host sending RMVT on the stock bulk interface (iOS cannot do that).
//
//  * wtfview_srv listens on the abstract SEQPACKET socket "@wtfview_tap".
//  * When it sends "RMVT", the daemon thread blocked in read() on
//    /dev/usb-ffs/bulk/ep1 is interrupted and the read returns "RMVT", so the
//    daemon starts its normal liveview session.
//  * While that virtual session runs, the daemon's write()s to ep2 (one H.264 frame
//    each) go to wtfview_srv (non-blocking: frames are dropped, never queued, so the
//    daemon can't stall) instead of USB.
//  * With no virtual session everything is passed through untouched, so Android/PC
//    hosts using the stock RMVT protocol keep working.

#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>
#include <android/log.h>

#define LOG(...) __android_log_print(ANDROID_LOG_INFO, "wtfview_tap", __VA_ARGS__)
#define TAP_NAME "wtfview_tap"
#define WAKE_SIG SIGURG

static ssize_t (*real_read)(int, void *, size_t);
static ssize_t (*real_write)(int, const void *, size_t);
static ssize_t (*real_read_chk)(int, void *, size_t, size_t);

static dev_t ep1_dev, ep2_dev;
static ino_t ep1_ino, ep2_ino;
static atomic_int have_ids;

static atomic_int tap_fd = -1;          // connection to wtfview_srv
static atomic_int inject_rmvt;          // server asked for a session
static atomic_int virtual_session;      // daemon is streaming to us, not USB
static atomic_int forward = 1;          // send frames to wtfview_srv (off while nobody watches)
static atomic_int reader_tid;           // thread blocked in read(ep1)

static void resolve(void) {
    if (!real_read) real_read = dlsym(RTLD_NEXT, "read");
    if (!real_write) real_write = dlsym(RTLD_NEXT, "write");
    if (!real_read_chk) real_read_chk = dlsym(RTLD_NEXT, "__read_chk");
}

static void load_ids(void) {
    if (atomic_load(&have_ids)) return;
    struct stat a, b;
    if (stat("/dev/usb-ffs/bulk/ep1", &a) == 0 && stat("/dev/usb-ffs/bulk/ep2", &b) == 0) {
        ep1_dev = a.st_dev; ep1_ino = a.st_ino;
        ep2_dev = b.st_dev; ep2_ino = b.st_ino;
        atomic_store(&have_ids, 1);
    }
}

// 1 = ep1 (host->device, RMVT), 2 = ep2 (device->host, video), 0 = anything else
static int classify(int fd) {
    load_ids();
    if (!atomic_load(&have_ids)) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0) return 0;
    if (st.st_dev == ep1_dev && st.st_ino == ep1_ino) return 1;
    if (st.st_dev == ep2_dev && st.st_ino == ep2_ino) return 2;
    return 0;
}

static void drop_tap(int fd) {
    int expected = fd;
    if (fd >= 0 && atomic_compare_exchange_strong(&tap_fd, &expected, -1)) close(fd);
}

static void on_wake(int sig) { (void)sig; }

// Keeps the connection to wtfview_srv and turns its "RMVT" into an injected read.
static void *tap_thread(void *arg) {
    (void)arg;
    for (;;) {
        int fd = atomic_load(&tap_fd);
        if (fd < 0) {
            fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
            struct sockaddr_un sa = {.sun_family = AF_UNIX};
            memcpy(sa.sun_path + 1, TAP_NAME, sizeof(TAP_NAME) - 1);
            socklen_t len = offsetof(struct sockaddr_un, sun_path) + 1 + sizeof(TAP_NAME) - 1;
            if (fd < 0 || connect(fd, (struct sockaddr *)&sa, len) != 0) {
                if (fd >= 0) close(fd);
                sleep(1);
                continue;
            }
            int sz = 4 << 20;
            setsockopt(fd, SOL_SOCKET, SO_SNDBUFFORCE, &sz, sizeof sz);
            // tell the server whether a session is already running
            const char *hello = atomic_load(&virtual_session) ? "HELO1" : "HELO0";
            send(fd, hello, 5, MSG_NOSIGNAL);
            atomic_store(&tap_fd, fd);
            LOG("connected to wtfview_srv (session %d)", atomic_load(&virtual_session));
        }
        char msg[16];
        ssize_t r = recv(fd, msg, sizeof msg, 0);
        if (r <= 0) {
            LOG("wtfview_srv gone");
            drop_tap(fd);
            atomic_store(&forward, 1);
            continue;
        }
        if (r == 4 && memcmp(msg, "PAUS", 4) == 0) { atomic_store(&forward, 0); continue; }
        if (r == 4 && memcmp(msg, "PLAY", 4) == 0) { atomic_store(&forward, 1); continue; }
        if (r == 4 && memcmp(msg, "RMVT", 4) == 0 && !atomic_load(&virtual_session)) {
            atomic_store(&inject_rmvt, 1);
            int tid = atomic_load(&reader_tid);
            LOG("session requested, waking reader tid %d", tid);
            if (tid > 0) syscall(SYS_tgkill, getpid(), tid, WAKE_SIG);
        }
    }
    return NULL;
}

__attribute__((constructor)) static void tap_init(void) {
    resolve();
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_wake;      // no SA_RESTART: the blocked read returns EINTR
    sigemptyset(&sa.sa_mask);
    sigaction(WAKE_SIG, &sa, NULL);
    pthread_t t;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&t, &at, tap_thread, NULL) == 0) LOG("loaded");
}

static ssize_t ep1_read(int fd, void *buf, size_t n, ssize_t (*rd)(int, void *, size_t)) {
    atomic_store(&reader_tid, (int)syscall(SYS_gettid));
    // The daemon only waits on ep1 while idle: any session (ours) has ended,
    // e.g. after a USB re-enumeration. Tell the server so it can ask again.
    if (atomic_exchange(&virtual_session, 0)) {
        int t = atomic_load(&tap_fd);
        LOG("daemon idle again, virtual session off");
        if (t >= 0) send(t, "IDLE", 4, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
    for (;;) {
        if (atomic_exchange(&inject_rmvt, 0) && n >= 4) {
            atomic_store(&virtual_session, 1);
            memcpy(buf, "RMVT", 4);
            LOG("injected RMVT, virtual session on");
            return 4;
        }
        ssize_t r = rd(fd, buf, n);
        if (r < 0 && errno == EINTR) continue;   // our wake-up (or any signal): re-check
        if (r == 4 && memcmp(buf, "RMVT", 4) == 0) atomic_store(&virtual_session, 0);  // a real host took over
        return r;
    }
}

static ssize_t plain_read(int fd, void *buf, size_t n) { return real_read(fd, buf, n); }

ssize_t read(int fd, void *buf, size_t n) {
    resolve();
    if (classify(fd) == 1) return ep1_read(fd, buf, n, plain_read);
    return real_read(fd, buf, n);
}

ssize_t __read_chk(int fd, void *buf, size_t n, size_t buf_size) {
    resolve();
    if (classify(fd) == 1) return ep1_read(fd, buf, n, plain_read);
    return real_read_chk ? real_read_chk(fd, buf, n, buf_size) : real_read(fd, buf, n);
}

ssize_t write(int fd, const void *buf, size_t n) {
    resolve();
    if (atomic_load(&virtual_session) && classify(fd) == 2) {
        int t = atomic_load(&tap_fd);
        if (t >= 0 && atomic_load(&forward) && send(t, buf, n, MSG_DONTWAIT | MSG_NOSIGNAL) < 0 &&
            errno != EAGAIN && errno != EWOULDBLOCK && errno != EMSGSIZE && errno != ENOBUFS) {
            drop_tap(t);
        }
        return (ssize_t)n;   // pretend the USB host took it
    }
    return real_write(fd, buf, n);
}
