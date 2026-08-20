# Build slice_probe against a Rockchip MPP checkout.
#   make MPP_DIR=$HOME/slicelab/mpp

MPP_DIR ?= $(HOME)/slicelab/mpp
MPP_LIB  = $(MPP_DIR)/build/linux/aarch64/mpp

CFLAGS  += -O2 -Wall -Wextra
CFLAGS  += -I$(MPP_DIR)/inc -I$(MPP_DIR)/osal/inc -I$(MPP_DIR)/mpp/inc
LDFLAGS += -L$(MPP_LIB) -lrockchip_mpp -Wl,-rpath,$(MPP_LIB)

all: slice_probe

slice_probe: slice_probe.c
	@test -d $(MPP_DIR)/inc || { echo "MPP_DIR=$(MPP_DIR) does not look like an MPP checkout"; exit 1; }
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)

clean:
	rm -f slice_probe

.PHONY: all clean
