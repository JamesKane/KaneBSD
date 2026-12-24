/*
 * SPDX-License-Identifier: BSD-2-Clause
 * Written by `./kb abi` from contract/abi/headers.txt. Do not edit.
 *
 * C, because FreeBSD's contract is written in C, and this is where it enters.
 */
#pragma once
/* Some layouts depend on this, and nothing warns when it is missing. */
#ifndef __FreeBSD__
#define __FreeBSD__ 16
#endif
/* Declared first, so that plain fields need no `unsafe`. Pointer and union fields still do. */
struct __attribute__((swift_attr("safe"))) kinfo_proc;
struct __attribute__((swift_attr("safe"))) kevent;
struct __attribute__((swift_attr("safe"))) sigaltstack;
struct __attribute__((swift_attr("safe"))) xucred;
#include <sys/param.h>
#include <sys/socket.h>
#include <netlink/netlink.h>
#include <netlink/netlink_generic.h>
#include <netlink/netlink_route.h>
#include <netlink/netlink_sysevent.h>
#include <netlink/route/common.h>
