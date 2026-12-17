Kanardia boot splash for Linux framebuffer (RK3568)

Build (needs stb_image.h, included):
  make CC=aarch64-linux-gnu-gcc

Install on the board:
  cp splash /usr/bin/
  mkdir -p /etc/splash && cp frames/f*.png /etc/splash/

Run early in init (busybox rcS or inittab sysinit):
  /usr/bin/splash &            # 80 frames, 25 fps (~3.2 s), last frame stays
  splash -d /dev/fb0 -r 25 /etc/splash

Handover to Qt: kill the splash after Qt's first frame (the player only
writes fb0, so Qt/eglfs KMS can take over without closing anything).

Frames: 529x166 PNG on black, regenerate with svg2gif.py / the Playwright loop.
