EMACS_SRC_DIR ?= $(HOME)/Src/emacs-browser/build-notk/src
CC = gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror -fPIC -pthread -I$(EMACS_SRC_DIR)
LDFLAGS ?= -shared -pthread

all: rgfd_module.so

rgfd_module.so: rgfd_module.c
	nice -n19 $(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

clean:
	rm -f rgfd_module.so *.o *.elc

.PHONY: all clean
