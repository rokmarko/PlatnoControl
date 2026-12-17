/*
 * splash.c - play a PNG frame sequence on the Linux framebuffer.
 *
 * Frames: <dir>/f001.png, f002.png, ... (as written by ffmpeg "f%03d.png").
 * Playback stops after the last frame; that frame stays on screen.
 * The image is centred on a black screen.
 *
 * Usage: splash [-d fbdev] [-r fps] [-b] [dir]
 *   -d fbdev  framebuffer device           (default /dev/fb0)
 *   -r fps    frame rate                   (default 25)
 *   -b        do not clear the screen first
 *   dir       frame directory              (default /etc/splash)
 *
 * Handles 32, 24 and 16 bpp using the channel offsets reported by the kernel.
 * Build: gcc -O2 -o splash splash.c        (needs stb_image.h next to it)
 *

 * Test without a framebuffer (touch the file first; it receives the final screen):
 *   touch /tmp/fake.raw; SPLASH_FAKE=1280,720,32 splash -d /tmp/fake.raw frames
 */
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_NO_STDIO_FAILURE_MSG
#include "stb_image.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static void add_ns(struct timespec *t, long ns)
{
    t->tv_nsec += ns;
    while (t->tv_nsec >= 1000000000L) { t->tv_nsec -= 1000000000L; t->tv_sec++; }
}

/* Pack 8-bit r,g,b into a pixel using the fb channel layout. */
static inline uint32_t pack(const struct fb_var_screeninfo *v,
                            unsigned r, unsigned g, unsigned b)
{
    return ((r >> (8 - v->red.length))   << v->red.offset)   |
           ((g >> (8 - v->green.length)) << v->green.offset) |
           ((b >> (8 - v->blue.length))  << v->blue.offset);
}

int main(int argc, char **argv)
{
    const char *fbdev = "/dev/fb0", *dir = "/etc/splash";
    int fps = 25, clear = 1, opt;

    while ((opt = getopt(argc, argv, "d:r:b")) != -1) {
        switch (opt) {
        case 'd': fbdev = optarg; break;
        case 'r': fps = atoi(optarg); break;
        case 'b': clear = 0; break;
        default:
            fprintf(stderr, "usage: %s [-d fbdev] [-r fps] [-b] [dir]\n", argv[0]);
            return 2;
        }
    }
    if (optind < argc) dir = argv[optind];
    if (fps < 1) fps = 25;

    int fb = open(fbdev, O_RDWR);
    if (fb < 0) { perror(fbdev); return 1; }

    struct fb_var_screeninfo v;
    struct fb_fix_screeninfo f;
    const char *fake = getenv("SPLASH_FAKE");

    if (fake) {                       /* test mode: plain file as framebuffer */
        unsigned w, h, bpp;
        if (sscanf(fake, "%u,%u,%u", &w, &h, &bpp) != 3) return 2;
        memset(&v, 0, sizeof v); memset(&f, 0, sizeof f);
        v.xres = v.xres_virtual = w; v.yres = v.yres_virtual = h;
        v.bits_per_pixel = bpp;
        if (bpp == 16) { v.red = (struct fb_bitfield){11,5,0}; v.green = (struct fb_bitfield){5,6,0}; v.blue = (struct fb_bitfield){0,5,0}; }
        else           { v.red = (struct fb_bitfield){16,8,0}; v.green = (struct fb_bitfield){8,8,0}; v.blue = (struct fb_bitfield){0,8,0}; }
        f.line_length = w * bpp / 8;
        f.smem_len = f.line_length * h;
        if (ftruncate(fb, f.smem_len) < 0) { perror("ftruncate"); return 1; }
    } else {
        if (ioctl(fb, FBIOGET_VSCREENINFO, &v) < 0 ||
            ioctl(fb, FBIOGET_FSCREENINFO, &f) < 0) { perror("ioctl"); return 1; }
        ioctl(fb, FBIOBLANK, FB_BLANK_UNBLANK);
    }

    unsigned bytespp = v.bits_per_pixel / 8;
    if (bytespp < 2 || bytespp > 4) {
        fprintf(stderr, "unsupported depth: %u bpp\n", v.bits_per_pixel);
        return 1;
    }

    uint8_t *mem = mmap(NULL, f.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fb, 0);
    if (mem == MAP_FAILED) { perror("mmap"); return 1; }

    /* Visible part of the (possibly larger) virtual framebuffer. */
    uint8_t *screen = mem + (size_t)v.yoffset * f.line_length + (size_t)v.xoffset * bytespp;
    if (clear) {
        for (unsigned y = 0; y < v.yres; y++)
            memset(screen + (size_t)y * f.line_length, 0, (size_t)v.xres * bytespp);
    }

    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
    long frame_ns = 1000000000L / fps;
    int shown = 0;

    for (int n = 1; ; n++) {
        char path[512];
        snprintf(path, sizeof path, "%s/f%03d.png", dir, n);

        int w, h, c;
        uint8_t *px = stbi_load(path, &w, &h, &c, 4);          /* force RGBA */
        if (!px) break;                                         /* end of sequence */

        int x0 = ((int)v.xres - w) / 2, y0 = ((int)v.yres - h) / 2;
        int sx = x0 < 0 ? -x0 : 0, sy = y0 < 0 ? -y0 : 0;       /* crop if image > screen */
        int dx = x0 < 0 ? 0 : x0,  dy = y0 < 0 ? 0 : y0;
        int cw = w - sx; if (dx + cw > (int)v.xres) cw = v.xres - dx;
        int ch = h - sy; if (dy + ch > (int)v.yres) ch = v.yres - dy;

        for (int y = 0; y < ch; y++) {
            const uint8_t *s = px + ((size_t)(sy + y) * w + sx) * 4;
            uint8_t *d = screen + (size_t)(dy + y) * f.line_length + (size_t)dx * bytespp;
            for (int x = 0; x < cw; x++, s += 4, d += bytespp) {
                /* frames are on black, so just drop alpha */
                uint32_t p = pack(&v, s[0], s[1], s[2]);
                switch (bytespp) {
                case 4: *(uint32_t *)d = p; break;
                case 3: d[0] = p; d[1] = p >> 8; d[2] = p >> 16; break;
                case 2: *(uint16_t *)d = (uint16_t)p; break;
                }
            }
        }
        stbi_image_free(px);
        shown++;

        add_ns(&next, frame_ns);                                /* drift-free pacing */
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
    }

    if (!shown) { fprintf(stderr, "no frames found in %s\n", dir); return 1; }
    if (fake) msync(mem, f.smem_len, MS_SYNC);
    return 0;                                                   /* last frame stays */
}
