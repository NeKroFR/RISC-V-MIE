TARGET := bitmanip_test
SRCS   := main.c start.s
# The C model must not be compiled into the instructions under test: plain RV32I, whatever
# the core has (the ops themselves are .insn encodings).
override MARCH := rv32i_zicsr
include ../common.mk
