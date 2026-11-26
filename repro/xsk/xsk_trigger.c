// SPDX-License-Identifier: GPL-2.0
/*
 * xsk_trigger - bind an AF_XDP zero-copy socket to drive gve's
 * XDP_SETUP_XSK_POOL enable path, which is where gve_xdp() passes an
 * extack that is not valid for that command (the xsk-extack bug).
 *
 * No libbpf or libxdp: raw socket + setsockopt + bind only.
 *
 *   xsk_trigger <ifname> [queue_id [mtu_before_close [cmd_before_close]]]
 *
 * With mtu_before_close, and when the bind succeeds, the interface MTU is
 * set to that value before the socket is closed. That drives the pool
 * *disable* path (XDP_SETUP_XSK_POOL with a NULL pool) in a configuration
 * gve no longer accepts for XDP, which is what patch 1 is about; see
 * pool-after-mtu-raise.sh.
 *
 * With cmd_before_close, that shell command is run instead of the MTU
 * change (pass 0 as the MTU); pool-after-queue-raise.sh uses it.
 *
 * At the default queue counts gve refuses the bind
 * (gve_verify_xdp_configuration() fails the "2 * tx_queues > max_queues"
 * check), so bind() returns -EINVAL on every kernel. With rx == tx <=
 * max/2 the bind succeeds. The bug is what happens
 * *inside* that refusal: NL_SET_ERR_MSG_*(extack, ...) writes through
 * the extack pointer. On a kernel built with CONFIG_INIT_STACK_ALL_ZERO
 * (the distro default) that pointer is NULL and the macro's NULL check
 * skips the write, so nothing is observable. On any other kernel the
 * pointer is leftover stack or a fill pattern, and the write
 * (an snprintf into ->_msg_buf for the mtu/buf-len checks) lands at a
 * stray address. docs/patch-2-extack.md describes a deterministic test kernel.
 *
 * Build: gcc -O2 -Wall -o xsk_trigger xsk_trigger.c
 */
#include <errno.h>
#include <linux/if_xdp.h>
#include <linux/sockios.h>
#include <net/if.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef AF_XDP
#define AF_XDP 44
#endif
#ifndef SOL_XDP
#define SOL_XDP 283
#endif

#define NUM_FRAMES 4096
#define FRAME_SIZE 4096
#define RING_SIZE  2048

int main(int argc, char **argv)
{
	uint32_t ifindex, queue_id = 0;
	struct xdp_umem_reg mr;
	struct sockaddr_xdp sxdp;
	void *umem;
	int fd, ring = RING_SIZE, ret, close_mtu = 0;
	const char *close_cmd = NULL;

	if (argc < 2) {
		fprintf(stderr,
			"usage: %s <ifname> [queue_id [mtu_before_close [cmd_before_close]]]\n",
			argv[0]);
		return 2;
	}
	ifindex = if_nametoindex(argv[1]);
	if (!ifindex) {
		fprintf(stderr, "no such interface %s\n", argv[1]);
		return 2;
	}
	if (argc > 2)
		queue_id = (uint32_t)strtoul(argv[2], NULL, 0);
	if (argc > 3)
		close_mtu = atoi(argv[3]);
	if (argc > 4)
		close_cmd = argv[4];

	fd = socket(AF_XDP, SOCK_RAW, 0);
	if (fd < 0) {
		perror("socket(AF_XDP)");
		return 1;
	}

	umem = mmap(NULL, (size_t)NUM_FRAMES * FRAME_SIZE,
		    PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (umem == MAP_FAILED) {
		perror("mmap umem");
		return 1;
	}

	memset(&mr, 0, sizeof(mr));
	mr.addr = (uint64_t)(uintptr_t)umem;
	mr.len = (uint64_t)NUM_FRAMES * FRAME_SIZE;
	mr.chunk_size = FRAME_SIZE;
	mr.headroom = 0;
	if (setsockopt(fd, SOL_XDP, XDP_UMEM_REG, &mr, sizeof(mr))) {
		perror("XDP_UMEM_REG");
		return 1;
	}
	if (setsockopt(fd, SOL_XDP, XDP_UMEM_FILL_RING, &ring, sizeof(ring)) ||
	    setsockopt(fd, SOL_XDP, XDP_UMEM_COMPLETION_RING, &ring, sizeof(ring)) ||
	    setsockopt(fd, SOL_XDP, XDP_RX_RING, &ring, sizeof(ring)) ||
	    setsockopt(fd, SOL_XDP, XDP_TX_RING, &ring, sizeof(ring))) {
		perror("setsockopt ring");
		return 1;
	}

	memset(&sxdp, 0, sizeof(sxdp));
	sxdp.sxdp_family = AF_XDP;
	sxdp.sxdp_ifindex = ifindex;
	sxdp.sxdp_queue_id = queue_id;
	sxdp.sxdp_flags = XDP_ZEROCOPY;

	printf("binding zero-copy AF_XDP socket to %s queue %u ...\n",
	       argv[1], queue_id);
	fflush(stdout);
	ret = bind(fd, (struct sockaddr *)&sxdp, sizeof(sxdp));
	if (ret == 0 && (close_mtu > 0 || close_cmd)) {
		printf("bind succeeded: zero-copy pool enabled on queue %u\n",
		       queue_id);
		if (close_mtu > 0) {
			struct ifreq ifr;
			int s = socket(AF_INET, SOCK_DGRAM, 0);

			memset(&ifr, 0, sizeof(ifr));
			snprintf(ifr.ifr_name, sizeof(ifr.ifr_name), "%s",
				 argv[1]);
			ifr.ifr_mtu = close_mtu;
			if (s < 0 || ioctl(s, SIOCSIFMTU, &ifr)) {
				perror("SIOCSIFMTU");
				return 3;
			}
			printf("mtu set to %d\n", close_mtu);
		}
		if (close_cmd) {
			printf("running: %s\n", close_cmd);
			fflush(stdout);
			if (system(close_cmd)) {
				printf("command failed\n");
				return 3;
			}
		}
		printf("closing the socket\n");
		close(fd);
		return 0;
	}
	if (ret == 0) {
		printf("bind succeeded\n");
		return 0;
	}
	printf("bind failed: %s (errno %d)\n", strerror(errno), errno);
	printf("the bug is the extack write inside that refusal; check "
	       "dmesg on a CONFIG_INIT_STACK_ALL_PATTERN kernel.\n");
	return (close_mtu > 0 || close_cmd) ? 4 : 0;
}
