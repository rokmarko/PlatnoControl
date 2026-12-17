# Native:  make
# Cross:   make CC=aarch64-linux-gnu-gcc
CC ?= gcc
splash: splash.c stb_image.h
	$(CC) -O2 -Wall -o $@ splash.c
clean:
	rm -f splash
