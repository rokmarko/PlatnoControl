// SPDX-License-Identifier: MIT
/*
 * koki-grab: screenshot of what the HDMI output shows right now.
 *
 * Reads the framebuffer the display controller scans out on the primary
 * plane (cog's buffer while the kiosk runs, the fbdev console before), not
 * /dev/fb0, and writes it as a binary PPM. Runs alongside cog and does not
 * disturb it: no DRM master needed, only root (drmModeGetFB2 hands out
 * buffer handles to CAP_SYS_ADMIN).
 *
 * Usage: koki-grab [FILE]     FILE defaults to /tmp/screen.ppm, "-" = stdout
 */
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <drm_fourcc.h>
#include <linux/dma-buf.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

static int open_card(void)
{
    glob_t g;
    int fd = -1;

    if (glob("/dev/dri/card*", 0, NULL, &g) != 0)
        return -1;
    for (size_t i = 0; i < g.gl_pathc && fd < 0; i++) {
        int f = open(g.gl_pathv[i], O_RDWR | O_CLOEXEC);
        if (f < 0)
            continue;
        drmModeRes *res = drmModeGetResources(f);   /* KMS device, not the GPU */
        if (res && res->count_crtcs > 0)
            fd = f;
        else
            close(f);
        drmModeFreeResources(res);
    }
    globfree(&g);
    return fd;
}

static int plane_is_primary(int fd, uint32_t plane_id)
{
    drmModeObjectProperties *props =
        drmModeObjectGetProperties(fd, plane_id, DRM_MODE_OBJECT_PLANE);
    int primary = 0;

    for (uint32_t i = 0; props && i < props->count_props; i++) {
        drmModePropertyRes *p = drmModeGetProperty(fd, props->props[i]);
        if (p && strcmp(p->name, "type") == 0)
            primary = props->prop_values[i] == DRM_PLANE_TYPE_PRIMARY;
        drmModeFreeProperty(p);
    }
    drmModeFreeObjectProperties(props);
    return primary;
}

/* Byte offsets of R, G, B in one pixel, for the formats the VOP2 offers. */
static int layout(uint32_t fmt, int *bpp, int *r, int *g, int *b)
{
    switch (fmt) {
    case DRM_FORMAT_XRGB8888: case DRM_FORMAT_ARGB8888:     /* B G R X */
        *bpp = 4; *b = 0; *g = 1; *r = 2; return 0;
    case DRM_FORMAT_XBGR8888: case DRM_FORMAT_ABGR8888:     /* R G B X */
        *bpp = 4; *r = 0; *g = 1; *b = 2; return 0;
    case DRM_FORMAT_RGB888:                                  /* B G R */
        *bpp = 3; *b = 0; *g = 1; *r = 2; return 0;
    case DRM_FORMAT_BGR888:                                  /* R G B */
        *bpp = 3; *r = 0; *g = 1; *b = 2; return 0;
    case DRM_FORMAT_RGB565:
        *bpp = 2; *r = *g = *b = -1; return 0;
    }
    return -1;
}

int main(int argc, char **argv)
{
    const char *out = argc > 1 ? argv[1] : "/tmp/screen.ppm";
    int fd = open_card();
    if (fd < 0) {
        fprintf(stderr, "koki-grab: no KMS device in /dev/dri\n");
        return 1;
    }
    drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);

    drmModePlaneRes *pres = drmModeGetPlaneResources(fd);
    uint32_t plane_id = 0, fb_id = 0;
    for (uint32_t i = 0; pres && i < pres->count_planes && !fb_id; i++) {
        drmModePlane *pl = drmModeGetPlane(fd, pres->planes[i]);
        if (pl && pl->fb_id && pl->crtc_id && plane_is_primary(fd, pl->plane_id)) {
            plane_id = pl->plane_id;
            fb_id = pl->fb_id;
        }
        drmModeFreePlane(pl);
    }
    drmModeFreePlaneResources(pres);
    if (!fb_id) {
        fprintf(stderr, "koki-grab: no active primary plane (HDMI off?)\n");
        return 1;
    }

    drmModeFB2 *fb = drmModeGetFB2(fd, fb_id);
    if (!fb) {
        fprintf(stderr, "koki-grab: drmModeGetFB2(%" PRIu32 "): %s\n", fb_id, strerror(errno));
        return 1;
    }
    if (!fb->handles[0]) {
        fprintf(stderr, "koki-grab: no buffer handle for fb %" PRIu32 " (needs root)\n", fb_id);
        return 1;
    }

    char fmt[5] = { 0 };
    memcpy(fmt, &fb->pixel_format, 4);
    uint64_t mod = (fb->flags & DRM_MODE_FB_MODIFIERS) ? fb->modifier : DRM_FORMAT_MOD_LINEAR;
    fprintf(stderr, "koki-grab: plane %" PRIu32 " fb %" PRIu32 " %" PRIu32 "x%" PRIu32
            " %s pitch %" PRIu32 " modifier 0x%016" PRIx64 "\n",
            plane_id, fb_id, fb->width, fb->height, fmt, fb->pitches[0], mod);

    int bpp, ro, go, bo;
    if (mod != DRM_FORMAT_MOD_LINEAR) {
        fprintf(stderr, "koki-grab: buffer is not linear (tiled/compressed), cannot read it\n");
        return 2;
    }
    if (layout(fb->pixel_format, &bpp, &ro, &go, &bo) < 0) {
        fprintf(stderr, "koki-grab: pixel format %s not supported\n", fmt);
        return 2;
    }

    int dfd;
    if (drmPrimeHandleToFD(fd, fb->handles[0], DRM_CLOEXEC, &dfd) < 0) {
        fprintf(stderr, "koki-grab: export buffer: %s\n", strerror(errno));
        return 1;
    }
    size_t size = (size_t)fb->offsets[0] + (size_t)fb->pitches[0] * fb->height;
    const uint8_t *map = mmap(NULL, size, PROT_READ, MAP_SHARED, dfd, 0);
    if (map == MAP_FAILED) {
        fprintf(stderr, "koki-grab: mmap: %s\n", strerror(errno));
        return 1;
    }
    struct dma_buf_sync sync = { .flags = DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ };
    ioctl(dfd, DMA_BUF_IOCTL_SYNC, &sync);   /* CPU view of what the GPU wrote */

    /* Copy out first, so the buffer is held as briefly as possible. */
    size_t row = (size_t)fb->width * 3;
    uint8_t *rgb = malloc(row * fb->height);
    if (!rgb) {
        fprintf(stderr, "koki-grab: out of memory\n");
        return 1;
    }
    for (uint32_t y = 0; y < fb->height; y++) {
        const uint8_t *s = map + fb->offsets[0] + (size_t)y * fb->pitches[0];
        uint8_t *d = rgb + y * row;
        for (uint32_t x = 0; x < fb->width; x++, s += bpp, d += 3) {
            if (bpp == 2) {
                uint16_t v = s[0] | s[1] << 8;
                d[0] = (v >> 11 & 0x1f) * 255 / 31;
                d[1] = (v >> 5 & 0x3f) * 255 / 63;
                d[2] = (v & 0x1f) * 255 / 31;
            } else {
                d[0] = s[ro]; d[1] = s[go]; d[2] = s[bo];
            }
        }
    }
    sync.flags = DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ;
    ioctl(dfd, DMA_BUF_IOCTL_SYNC, &sync);
    munmap((void *)map, size);
    close(dfd);
    drmCloseBufferHandle(fd, fb->handles[0]);

    FILE *f = strcmp(out, "-") == 0 ? stdout : fopen(out, "wb");
    if (!f) {
        fprintf(stderr, "koki-grab: %s: %s\n", out, strerror(errno));
        return 1;
    }
    fprintf(f, "P6\n%" PRIu32 " %" PRIu32 "\n255\n", fb->width, fb->height);
    if (fwrite(rgb, row, fb->height, f) != fb->height || fflush(f) != 0) {
        fprintf(stderr, "koki-grab: write %s failed\n", out);
        return 1;
    }
    if (f != stdout)
        fclose(f);
    free(rgb);
    drmModeFreeFB2(fb);
    close(fd);
    return 0;
}
