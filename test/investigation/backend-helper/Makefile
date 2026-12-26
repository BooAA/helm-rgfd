CC = gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror

all: rgfd-helper

rgfd-helper: rgfd-helper.c
	nice -n19 $(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f rgfd-helper

.PHONY: all clean
