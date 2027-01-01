# Build slotwrite, bootflag, kernelwrite and slotcompose.
#   make            -> static mipsel binaries in build/mipsel/ (for the stock firmware)
#   make host       -> native binaries in build/host/ (for test.sh)
#   make test       -> host build + ./test.sh
#   make files      -> bootflag into the OpenWrt files overlay (/usr/sbin/g2425g-bootflag)
TOP      := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../..)
STAGING_DIR ?= $(TOP)/openwrt/staging_dir
TOOLCHAIN   := $(STAGING_DIR)/toolchain-mipsel_24kc_gcc-15.3.0_musl
CROSS_CC    := $(TOOLCHAIN)/bin/mipsel-openwrt-linux-gcc
export STAGING_DIR

CFLAGS_COMMON := -std=gnu11 -Wall -Wextra -Wno-sign-compare -D_FILE_OFFSET_BITS=64
SRCS_COMMON   := common.c
HDRS          := common.h
PROGS         := slotwrite bootflag kernelwrite slotcompose

all: mipsel
mipsel: $(addprefix build/mipsel/,$(PROGS))
host:   $(addprefix build/host/,$(PROGS)) build/host/rtshim.so

build/mipsel/%: %.c $(SRCS_COMMON) $(HDRS)
	@mkdir -p $(@D)
	$(CROSS_CC) $(CFLAGS_COMMON) -Os -static -s -o $@ $< $(SRCS_COMMON)

build/host/%: %.c $(SRCS_COMMON) $(HDRS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS_COMMON) -O2 -g -fsanitize=address,undefined -o $@ $< $(SRCS_COMMON)

# stands in for musl and the kernel in test-compose.sh
build/host/rtshim.so: rtshim.c
	@mkdir -p $(@D)
	$(CC) -std=gnu11 -Wall -Wextra -O2 -shared -fPIC -o $@ $< -ldl

# slotcompose also needs the LZMA decoder
build/mipsel/slotcompose: slotcompose.c lzmadec.c lzmadec.h $(SRCS_COMMON) $(HDRS)
	@mkdir -p $(@D)
	$(CROSS_CC) $(CFLAGS_COMMON) -Os -static -s -o $@ slotcompose.c lzmadec.c $(SRCS_COMMON)

build/host/slotcompose: slotcompose.c lzmadec.c lzmadec.h $(SRCS_COMMON) $(HDRS)
	@mkdir -p $(@D)
	$(CC) $(CFLAGS_COMMON) -O2 -g -fsanitize=address,undefined -o $@ slotcompose.c lzmadec.c $(SRCS_COMMON)

# bootflag for the OpenWrt image (files overlay; not committed, rebuilt here)
files: build/mipsel/bootflag build/mipsel/kernelwrite
	install -D -m 0755 build/mipsel/bootflag $(TOP)/configs/files/usr/sbin/g2425g-bootflag
	install -D -m 0755 build/mipsel/kernelwrite $(TOP)/configs/files/usr/sbin/g2425g-kernelwrite

test: host
	./test.sh

clean:
	rm -rf build

.PHONY: all mipsel host files test clean
