// SPDX-License-Identifier: GPL-2.0
/*
 * xdp-hold: tiny helper for reproduce.sh. Uses only the raw bpf(2) syscall, so it
 * needs a C compiler and kernel uapi headers, nothing else (no clang BPF
 * target, no libbpf, no bpftool).
 *
 *   xdp-hold pin   PROG_PIN MAP_PIN  load a counting XDP_PASS program, pin it and its map
 *   xdp-hold link  IFNAME PROG_PIN   attach the pinned program with a bpf_link (driver mode),
 *                                    hold it until SIGTERM/SIGINT, then close the link fd
 *   xdp-hold count MAP_PIN           print the packet counter
 */
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <net/if.h>
#include <sys/syscall.h>
#include <linux/bpf.h>
#include <linux/if_link.h>

static int sys_bpf(int cmd, union bpf_attr *attr)
{
	return syscall(__NR_bpf, cmd, attr, sizeof(*attr));
}

static uint64_t ptr(const void *p) { return (uint64_t)(unsigned long)p; }

static int die(const char *what)
{
	fprintf(stderr, "xdp-hold: %s: %s\n", what, strerror(errno));
	return 1;
}

static int obj_get(const char *path)
{
	union bpf_attr a;

	memset(&a, 0, sizeof(a));
	a.pathname = ptr(path);
	return sys_bpf(BPF_OBJ_GET, &a);
}

static int obj_pin(int fd, const char *path)
{
	union bpf_attr a;

	memset(&a, 0, sizeof(a));
	a.pathname = ptr(path);
	a.bpf_fd = fd;
	return sys_bpf(BPF_OBJ_PIN, &a);
}

/* The whole XDP program: counter[0]++ (atomic), return XDP_PASS. */
static int do_pin(const char *prog_pin, const char *map_pin)
{
	static char log[4096];
	union bpf_attr a;
	int map_fd, prog_fd;

	memset(&a, 0, sizeof(a));
	a.map_type = BPF_MAP_TYPE_ARRAY;
	a.key_size = 4;
	a.value_size = 8;
	a.max_entries = 1;
	map_fd = sys_bpf(BPF_MAP_CREATE, &a);
	if (map_fd < 0)
		return die("BPF_MAP_CREATE");

	struct bpf_insn insns[] = {
		/* r1 = map */
		{ BPF_LD | BPF_DW | BPF_IMM, 1, BPF_PSEUDO_MAP_FD, 0, map_fd },
		{ 0, 0, 0, 0, 0 },
		/* key at fp-4 = 0; r2 = &key */
		{ BPF_ST | BPF_MEM | BPF_W, 10, 0, -4, 0 },
		{ BPF_ALU64 | BPF_MOV | BPF_X, 2, 10, 0, 0 },
		{ BPF_ALU64 | BPF_ADD | BPF_K, 2, 0, 0, -4 },
		/* r0 = bpf_map_lookup_elem(r1, r2) */
		{ BPF_JMP | BPF_CALL, 0, 0, 0, BPF_FUNC_map_lookup_elem },
		/* if (!r0) skip the increment */
		{ BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 2, 0 },
		/* lock *(u64 *)r0 += 1 */
		{ BPF_ALU64 | BPF_MOV | BPF_K, 1, 0, 0, 1 },
		{ BPF_STX | BPF_XADD | BPF_DW, 0, 1, 0, 0 },
		/* return XDP_PASS */
		{ BPF_ALU64 | BPF_MOV | BPF_K, 0, 0, 0, XDP_PASS },
		{ BPF_JMP | BPF_EXIT, 0, 0, 0, 0 },
	};

	memset(&a, 0, sizeof(a));
	a.prog_type = BPF_PROG_TYPE_XDP;
	a.insns = ptr(insns);
	a.insn_cnt = sizeof(insns) / sizeof(insns[0]);
	a.license = ptr("GPL");
	a.log_buf = ptr(log);
	a.log_size = sizeof(log);
	a.log_level = 1;
	memcpy(a.prog_name, "xdp_hold_count", sizeof("xdp_hold_count"));
	prog_fd = sys_bpf(BPF_PROG_LOAD, &a);
	if (prog_fd < 0) {
		fprintf(stderr, "%s", log);
		return die("BPF_PROG_LOAD");
	}
	if (obj_pin(prog_fd, prog_pin))
		return die(prog_pin);
	if (obj_pin(map_fd, map_pin))
		return die(map_pin);
	return 0;
}

static int do_link(const char *ifname, const char *prog_pin)
{
	union bpf_attr a;
	sigset_t set;
	int prog_fd, link_fd, sig, ifindex = if_nametoindex(ifname);

	if (!ifindex)
		return die(ifname);
	prog_fd = obj_get(prog_pin);
	if (prog_fd < 0)
		return die(prog_pin);

	sigemptyset(&set);
	sigaddset(&set, SIGTERM);
	sigaddset(&set, SIGINT);
	sigprocmask(SIG_BLOCK, &set, NULL);

	memset(&a, 0, sizeof(a));
	a.link_create.prog_fd = prog_fd;
	a.link_create.target_ifindex = ifindex;
	a.link_create.attach_type = BPF_XDP;
	a.link_create.flags = XDP_FLAGS_DRV_MODE;
	link_fd = sys_bpf(BPF_LINK_CREATE, &a);
	if (link_fd < 0)
		return die("BPF_LINK_CREATE");
	printf("link attached\n");
	fflush(stdout);

	sigwait(&set, &sig);
	/* Last reference to the link: the kernel detaches the program here. */
	printf("close(link fd) returned %d\n", close(link_fd));
	return 0;
}

static int do_count(const char *map_pin)
{
	union bpf_attr a;
	uint32_t key = 0;
	uint64_t val = 0;
	int fd = obj_get(map_pin);

	if (fd < 0)
		return die(map_pin);
	memset(&a, 0, sizeof(a));
	a.map_fd = fd;
	a.key = ptr(&key);
	a.value = ptr(&val);
	if (sys_bpf(BPF_MAP_LOOKUP_ELEM, &a))
		return die("BPF_MAP_LOOKUP_ELEM");
	printf("%llu\n", (unsigned long long)val);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 4 && !strcmp(argv[1], "pin"))
		return do_pin(argv[2], argv[3]);
	if (argc == 4 && !strcmp(argv[1], "link"))
		return do_link(argv[2], argv[3]);
	if (argc == 3 && !strcmp(argv[1], "count"))
		return do_count(argv[2]);
	fprintf(stderr, "usage: xdp-hold pin PROG_PIN MAP_PIN | link IFNAME PROG_PIN | count MAP_PIN\n");
	return 2;
}
