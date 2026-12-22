USE_MYSTDLIB = 1
OBJS = dhry_1.o dhry_2.o stdlib.o
CFLAGS = -MD -O3 -mabi=ilp32 -march=rv32im -DTIME -DRISCV
LDFLAGS  = $(ARCH) -T link.ld -nostartfiles -nostdlib -lgcc
TOOLCHAIN_PREFIX = riscv64-unknown-elf-

CFLAGS += -DUSE_MYSTDLIB -ffreestanding -nostdlib

INCDIR 	 = ../common
LIBDIR	 = ../common
LIB 	 = common

all: dhry.bin

dhry.bin: dhry.elf
	$(TOOLCHAIN_PREFIX)objcopy -O verilog $< $@_tmp
	@python3 byte2wordbin.py $@_tmp $@
	@rm $@_tmp

dhry.elf: $(OBJS) link.ld
	$(TOOLCHAIN_PREFIX)gcc $(CFLAGS) -I$(INCDIR) -L$(LIBDIR) -Wl,-Bstatic,-T,link.ld,-Map,dhry.map,--strip-debug -o $@ $(OBJS) ../common/crt0.o -lgcc -l$(LIB)
	chmod -x $@

%.o: %.c
	$(TOOLCHAIN_PREFIX)gcc -c $(CFLAGS) -I$(INCDIR) $<

%.o: %.S
	$(TOOLCHAIN_PREFIX)gcc -c $(CFLAGS) $<

dhry_1.o dhry_2.o: CFLAGS += -Wno-implicit-int -Wno-implicit-function-declaration

clean:
	rm -rf *.o *.d dhry.elf dhry.map dhry.bin

.PHONY: test clean

-include *.d

