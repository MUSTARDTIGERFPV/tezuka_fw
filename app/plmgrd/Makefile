CC ?= $(CROSS_COMPILE)gcc
CFLAGS ?= -O2
CFLAGS += -Wall -Wextra -Wno-unused-parameter -Wno-format-truncation

all: plmgrd plctl

plmgrd: plmgrd.c proto.h
	$(CC) $(CFLAGS) $(LDFLAGS) plmgrd.c -o plmgrd

plctl: plctl.c proto.h
	$(CC) $(CFLAGS) $(LDFLAGS) plctl.c -o plctl

clean:
	rm -f plmgrd plctl
