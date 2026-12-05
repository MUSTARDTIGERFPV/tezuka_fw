// SPDX-License-Identifier: GPL-2.0-only
/*
 * plctl - client for plmgrd.
 *
 *   plctl [-s SOCK | -H HOST[:PORT]] status | list
 *   plctl ... load IMAGE|MODULE [-f]          put an image (or a module, in its shell's slot) in place, hold nothing
 *   plctl ... stock [-f]                      load stock
 *   plctl ... hold MODULE [-r] [-w]           hold a lease until interrupted or revoked
 *   plctl ... run -m MODULE [-r] [-w] [-1] [-n NAME] -- CMD [ARGS...]
 *
 * `run` is for programs that don't speak the protocol (maia-httpd, pluto_stream). It holds the lease for its child:
 * acquire (waiting with -w), start CMD, and on a revoke stop CMD (SIGTERM, SIGKILL at the deadline), release, and
 * wait to get the module back, then start CMD again. -1 exits after a revoke instead. If CMD exits by itself,
 * plctl releases and exits with its status: it is a lease holder, not a supervisor. Signals are forwarded to CMD.
 * If plmgrd goes away, CMD keeps running and plctl re-acquires when plmgrd is back.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "proto.h"

static const char *sock_path = PLMGR_SOCK, *host;
static char rbuf[4096];
static int rlen;

static void die(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "plctl: ");
	vfprintf(stderr, fmt, ap);
	fprintf(stderr, "\n");
	va_end(ap);
	exit(1);
}

static long long now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000LL + t.tv_nsec / 1000000;
}

static int conn(void)
{
	int fd;
	rlen = 0;
	if (host) {
		char h[128], *port;
		struct addrinfo hint = {.ai_socktype = SOCK_STREAM}, *ai;
		snprintf(h, sizeof h, "%s", host);
		port = strchr(h, ':');
		if (port)
			*port++ = 0;
		char pd[8];
		snprintf(pd, sizeof pd, "%d", PLMGR_PORT);
		if (getaddrinfo(h, port ? port : pd, &hint, &ai))
			return -1;
		fd = socket(ai->ai_family, SOCK_STREAM | SOCK_CLOEXEC, 0);
		if (fd >= 0 && connect(fd, ai->ai_addr, ai->ai_addrlen)) {
			close(fd);
			fd = -1;
		}
		freeaddrinfo(ai);
		return fd;
	}
	struct sockaddr_un a = {.sun_family = AF_UNIX};
	snprintf(a.sun_path, sizeof a.sun_path, "%s", sock_path);
	fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd >= 0 && connect(fd, (struct sockaddr *)&a, sizeof a)) {
		close(fd);
		fd = -1;
	}
	return fd;
}

static int sendf(int fd, const char *fmt, ...)
{
	char b[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(b, sizeof b - 1, fmt, ap);
	va_end(ap);
	b[n++] = '\n';
	return send(fd, b, n, MSG_NOSIGNAL) == n ? 0 : -1;
}

/* next complete line already buffered: 1, none yet: 0 */
static int take_line(char *out, size_t n)
{
	char *nl = memchr(rbuf, '\n', rlen);
	if (!nl)
		return 0;
	size_t l = nl - rbuf;
	snprintf(out, n, "%.*s", (int)l, rbuf);
	memmove(rbuf, nl + 1, rlen - l - 1);
	rlen -= l + 1;
	return 1;
}

/* read more into the buffer: -1 on EOF/error */
static int fill(int fd)
{
	if (rlen >= (int)sizeof rbuf - 1)
		rlen = 0;
	ssize_t r = recv(fd, rbuf + rlen, sizeof rbuf - 1 - rlen, 0);
	if (r <= 0)
		return -1;
	rlen += r;
	return 0;
}

static int read_line(int fd, char *out, size_t n)
{
	while (!take_line(out, n))
		if (fill(fd))
			return -1;
	return 0;
}

static int simple(const char *req)
{
	char line[2048];
	int fd = conn();
	if (fd < 0)
		die("cannot reach plmgrd (%s)", host ? host : sock_path);
	if (sendf(fd, "%s", req) || read_line(fd, line, sizeof line))
		die("no answer from plmgrd");
	puts(line);
	return j_bool(line, "ok", 0) ? 0 : 1;
}

/* ---------------------------------------------------------------- run / hold */

static int sigpipe_fd[2] = {-1, -1};
static volatile sig_atomic_t got_term;

static void on_sig(int s)
{
	int e = errno;
	if (s != SIGCHLD)
		got_term = s;
	if (write(sigpipe_fd[1], "x", 1) < 0) {
	}
	errno = e;
}

static pid_t spawn(char **cmd)
{
	pid_t p = fork();
	if (p == 0) {
		signal(SIGTERM, SIG_DFL);
		signal(SIGINT, SIG_DFL);
		signal(SIGHUP, SIG_DFL);
		signal(SIGCHLD, SIG_DFL);
		execvp(cmd[0], cmd);
		fprintf(stderr, "plctl: exec %s: %s\n", cmd[0], strerror(errno));
		_exit(127);
	}
	return p;
}

static int run(const char *mod, int rev, int wait, int once, const char *name, char **cmd)
{
	char line[2048];
	int fd = -1, lease = 0, asked = 0, status = 0;
	pid_t child = 0;
	long long kill_at = 0, next_conn = 0;
	int revoking = 0, granted_once = 0;

	if (pipe2(sigpipe_fd, O_CLOEXEC | O_NONBLOCK))
		die("pipe: %s", strerror(errno));
	struct sigaction sa = {.sa_handler = on_sig, .sa_flags = SA_RESTART};
	sigaction(SIGCHLD, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);

	for (;;) {
		if (fd < 0 && now_ms() >= next_conn) {
			fd = conn();
			if (fd < 0) {
				if (!granted_once && !wait)
					die("cannot reach plmgrd");
				next_conn = now_ms() + 1000; /* not up (yet): retry; a running child carries on */
			} else {
				asked = 0;
				lease = 0;
			}
		}
		if (fd >= 0 && !asked && !revoking) {
			/* after the first grant, always wait: we are getting back something we had */
			sendf(fd, "{\"op\":\"acquire\",\"module\":\"%s\",\"client\":\"%s\",\"revocable\":%s,\"wait\":%s}",
			      mod, name, rev ? "true" : "false", (wait || child || granted_once) ? "true" : "false");
			asked = 1;
		}

		struct pollfd p[2] = {{.fd = sigpipe_fd[0], .events = POLLIN}, {.fd = fd, .events = POLLIN}};
		int to = fd < 0 ? 1000 : -1;
		if (kill_at) {
			int k = (int)(kill_at - now_ms());
			to = k < 0 ? 0 : (to < 0 || k < to ? k : to);
		}
		poll(p, fd >= 0 ? 2 : 1, to);

		if (kill_at && now_ms() >= kill_at && child) {
			kill(child, SIGKILL);
			kill_at = 0;
		}
		if (p[0].revents) {
			char b[64];
			while (read(sigpipe_fd[0], b, sizeof b) > 0) {
			}
		}
		if (got_term && child) {
			kill(child, got_term);
			got_term = 0;
			once = 1; /* we were told to stop: no restart after this */
			wait = 0;
		} else if (got_term && !child) {
			return 128 + got_term;
		}
		/* child exit */
		if (child && waitpid(child, &status, WNOHANG) == child) {
			child = 0;
			kill_at = 0;
			if (revoking) {
				if (fd >= 0 && lease)
					sendf(fd, "{\"op\":\"release\",\"lease\":%d}", lease);
				lease = 0;
				revoking = 0;
				asked = 0;
				if (once)
					return 0;
				fprintf(stderr, "plctl: %s stopped for a PL swap, waiting for %s again\n", cmd[0], mod);
				continue;
			}
			if (fd >= 0 && lease)
				sendf(fd, "{\"op\":\"release\",\"lease\":%d}", lease);
			return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
		}
		if (fd < 0 || !(p[1].revents & (POLLIN | POLLHUP | POLLERR)))
			continue;
		if (fill(fd)) {
			close(fd);
			fd = -1; /* plmgrd went away: the lease is gone with it, the child stays, re-acquire later */
			lease = 0;
			if (revoking && child) {
				kill(child, SIGTERM);
				kill_at = now_ms() + 3000;
			}
			continue;
		}
		while (take_line(line, sizeof line)) {
			char ev[32] = "";
			if (j_str(line, "event", ev, sizeof ev)) {
				if (!strcmp(ev, "revoke") && child) {
					revoking = 1;
					kill(child, SIGTERM);
					long long dl = j_int(line, "deadline_ms", 5000);
					kill_at = now_ms() + (dl > 1000 ? dl - 500 : dl / 2);
				} else if (!strcmp(ev, "revoke")) {
					sendf(fd, "{\"op\":\"release\",\"lease\":%d}", lease);
					lease = 0;
					asked = 0;
				} else if (!strcmp(ev, "lost") && child) {
					kill(child, SIGKILL);
				}
				continue;
			}
			if (j_find(line, "lease") && j_bool(line, "ok", 0) && !lease) {
				lease = (int)j_int(line, "lease", 0);
				granted_once = 1;
				if (!child && cmd) {
					child = spawn(cmd);
					if (child < 0)
						die("fork: %s", strerror(errno));
				} else if (!cmd) {
					printf("%s\n", line);
					fflush(stdout);
				}
			} else if (!j_bool(line, "ok", 1) && !j_find(line, "lease")) {
				char err[256] = "";
				j_str(line, "error", err, sizeof err);
				if (!child)
					die("%s: %s", mod, err);
				/* the child keeps running; ask again in a while rather than going quiet */
				fprintf(stderr, "plctl: %s (retrying)\n", err);
				close(fd);
				fd = -1;
				next_conn = now_ms() + 2000;
				break;
			}
		}
		/* hold mode: a revoke ends it */
		if (!cmd && granted_once && !lease)
			return 0;
	}
}

static void usage(void)
{
	fprintf(stderr, "usage: plctl [-s SOCK | -H HOST[:PORT]] status | list | load IMAGE [-f] | stock [-f]\n"
			"       plctl ... hold MODULE [-r] [-w]\n"
			"       plctl ... run -m MODULE [-r] [-w] [-1] [-n NAME] -- CMD [ARGS...]\n");
	exit(2);
}

int main(int argc, char **argv)
{
	int i = 1;
	for (; i < argc && argv[i][0] == '-'; i++) {
		if (!strcmp(argv[i], "-s") && i + 1 < argc)
			sock_path = argv[++i];
		else if (!strcmp(argv[i], "-H") && i + 1 < argc)
			host = argv[++i];
		else
			usage();
	}
	if (i >= argc)
		usage();
	const char *cmd = argv[i++];
	char req[256];

	if (!strcmp(cmd, "status") || !strcmp(cmd, "list")) {
		snprintf(req, sizeof req, "{\"op\":\"%s\",\"client\":\"plctl\"}", cmd);
		return simple(req);
	}
	if (!strcmp(cmd, "load") || !strcmp(cmd, "stock")) {
		const char *img = !strcmp(cmd, "stock") ? "stock" : (i < argc ? argv[i++] : NULL);
		int force = i < argc && !strcmp(argv[i], "-f");
		if (!img || !name_ok(img))
			usage();
		snprintf(req, sizeof req, "{\"op\":\"load\",\"image\":\"%s\",\"force\":%s,\"client\":\"plctl\"}", img,
			 force ? "true" : "false");
		return simple(req);
	}
	if (!strcmp(cmd, "hold") || !strcmp(cmd, "run")) {
		const char *mod = NULL, *name = NULL;
		int rev = 0, wait = 0, once = !strcmp(cmd, "hold");
		if (!strcmp(cmd, "hold") && i < argc && argv[i][0] != '-')
			mod = argv[i++];
		for (; i < argc; i++) {
			if (!strcmp(argv[i], "--")) {
				i++;
				break;
			} else if (!strcmp(argv[i], "-m") && i + 1 < argc)
				mod = argv[++i];
			else if (!strcmp(argv[i], "-n") && i + 1 < argc)
				name = argv[++i];
			else if (!strcmp(argv[i], "-r"))
				rev = 1;
			else if (!strcmp(argv[i], "-w"))
				wait = 1;
			else if (!strcmp(argv[i], "-1"))
				once = 1;
			else
				usage();
		}
		if (!mod || !name_ok(mod))
			usage();
		if (!strcmp(cmd, "run") && i >= argc)
			usage();
		char nb[32];
		if (!name) {
			const char *b = !strcmp(cmd, "run") ? strrchr(argv[i], '/') : NULL;
			snprintf(nb, sizeof nb, "%s", b ? b + 1 : (!strcmp(cmd, "run") ? argv[i] : "plctl-hold"));
			for (char *s = nb; *s; s++)
				if (!name_ok((char[]){*s, 0}))
					*s = '_';
			name = nb;
		}
		if (!name_ok(name))
			usage();
		return run(mod, rev, wait, once, name, !strcmp(cmd, "run") ? argv + i : NULL);
	}
	usage();
	return 2;
}
