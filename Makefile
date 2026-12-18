CFLAGS = -O2 -Wall -Wextra -D_FILE_OFFSET_BITS=64 $(shell pkg-config --cflags fuse-t libmtp)
LDLIBS = $(shell pkg-config --libs fuse-t libmtp) -framework CoreFoundation
kmtpfs: kmtpfs.c
	$(CC) $(CFLAGS) -o $@ $< $(LDLIBS)
