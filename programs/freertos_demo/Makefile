TARGET := freertos_demo
# FreeRTOS-Kernel (third_party, unmodified): compiled here, from its own directory (vpath).
K      := ../../third_party/FreeRTOS-Kernel
PORT   := $(K)/portable/GCC/RISC-V
SRCS   := start.s main.c tasks.c list.c queue.c port.c portASM.S
vpath %.c $(K) $(PORT)
vpath %.S $(PORT)
# Standalone builds (make bench) need A; make test passes the build's -march.
MARCH  ?= rv32ima_zicsr
include ../common.mk
CFLAGS += -I. -Ilibc -Ichip -I$(K)/include -I$(PORT)
