# Directory containing emacs-module.h (the src directory of an Emacs build).
EMACS_SRC_DIR ?= $(error Set EMACS_SRC_DIR to a directory containing emacs-module.h)
CC = gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror -fPIC -pthread -I$(EMACS_SRC_DIR)
LDFLAGS ?= -shared -pthread

all: rgfd_module.so

rgfd_module.so: rgfd_module.c
	nice -n19 $(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

clean:
	rm -f rgfd_module.so *.o *.elc

.PHONY: all clean
