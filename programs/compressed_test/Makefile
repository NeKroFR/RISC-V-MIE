TARGET := compressed_test
SRCS   := main.c start.s
# Standalone builds (make bench) need c; make test passes the build's -march.
MARCH  ?= rv32imc_zicsr_zifencei
include ../common.mk
