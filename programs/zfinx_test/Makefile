TARGET := zfinx_test
SRCS   := main.c start.s
# Standalone builds (make bench) need zfinx; make test passes the build's -march.
MARCH  ?= rv32im_zicsr_zfinx
include ../common.mk
