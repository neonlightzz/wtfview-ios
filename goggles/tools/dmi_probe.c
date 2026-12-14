// Research probe for the goggles' liveview channel (/dev/dmi_media_video).
// Usage: dmi_probe [start] [frames]
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#define DMI_GET _IOR('B', 7, uint32_t[3])
#define DMI_PUT _IOW('B', 8, uint32_t[3])

int main(int argc, char **argv) {
    int do_start = argc > 1 && strcmp(argv[1], "start") == 0;
    int frames = argc > 2 ? atoi(argv[2]) : 10;
    int ctl = open("/dev/dmi_media_control", O_RDWR);
    printf("control fd=%d (%s)\n", ctl, ctl < 0 ? strerror(errno) : "ok");
    int vid = open("/dev/dmi_media_video", O_RDWR);
    printf("video fd=%d (%s)\n", vid, vid < 0 ? strerror(errno) : "ok");
    if (vid < 0) return 1;
    if (do_start && ctl >= 0) {
        const uint8_t cmd[16] = {'m','d','i','a','l',0,0,0, 0x03,0xfa,0x1f,0x6b, 0,0,0,0};
        printf("start write=%zd\n", write(ctl, cmd, sizeof cmd));
    }
    long page = sysconf(_SC_PAGESIZE);
    int got = 0, again = 0;
    while (got < frames && again < 2000) {
        uint32_t d[3] = {0, 0, 0};
        if (ioctl(vid, DMI_GET, d) < 0) {
            if (errno == EAGAIN) { again++; usleep(5000); continue; }
            printf("GET failed: %s\n", strerror(errno));
            break;
        }
        got++;
        printf("desc %08x %08x %08x", d[0], d[1], d[2]);
        // Try mapping the first word as a physical address and peeking at +0x80
        uint32_t base = d[0] & ~(uint32_t)(page - 1);
        size_t len = (size_t)((d[0] - base) + 0x80 + (d[1] < 0x200000 ? d[1] : 0) + page) & ~(size_t)(page - 1);
        uint8_t *m = mmap(NULL, len, PROT_READ, MAP_SHARED, vid, base);
        if (m != MAP_FAILED) {
            uint8_t *p = m + (d[0] - base);
            printf("  map ok len=%zu  @0: %02x%02x%02x%02x%02x  @0x80: %02x%02x%02x%02x%02x%02x",
                   len, p[0], p[1], p[2], p[3], p[4], p[0x80], p[0x81], p[0x82], p[0x83], p[0x84], p[0x85]);
            munmap(m, len);
        } else {
            printf("  map failed: %s", strerror(errno));
        }
        printf("\n");
        ioctl(vid, DMI_PUT, d);
    }
    printf("frames=%d eagain=%d\n", got, again);
    close(vid);
    if (ctl >= 0) close(ctl);
    return 0;
}
