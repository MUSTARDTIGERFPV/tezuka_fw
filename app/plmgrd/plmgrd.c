// SPDX-License-Identifier: GPL-2.0-only
/*
 * plmgrd - PL (FPGA) image manager for tezuka on the PlutoSky R2.
 *
 *   plmgrd [-L LIBDIR] [-S STOCK_FILE] [-M STOCK_MODULES] [-s SOCK] [-p PORT] [-D] [-n]
 *
 * Programs that need something in the PL ask for it by module name ("maia", "dvb", "lte") and hold a lease while they
 * use it. plmgrd loads the smallest library image that contains the module, or does nothing if the running image
 * already has it. It never starts or stops the programs themselves: a full-bitstream swap pulls the PL from under
 * every holder, so it revokes their leases first and swaps once they have let go (plctl run stops its child for it).
 *
 * The only processes plmgrd touches are the iiod side, which belongs to the PL shell rather than to a module:
 * piiod is quiesced and resumed through its control socket, stock iiod is stopped and started through S23udc.
 *
 * Library: one directory per image under LIBDIR (default /boot/plmods), each with a `manifest` of key=value words:
 *   name=lte kind=profile modules=maia,dvb,lte file=lte.bit.bin
 * A `kind=shell` image is a full bitstream with a reconfigurable slot; `kind=module` items are partial bitstreams for
 * one shell's slot, loaded with fpga_manager flags=1 while everything else keeps running. The boot bitstream is
 * always item "stock". The manifest keys and the protocol are in README.md.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <syslog.h>
#include <time.h>
#include <unistd.h>

#include "proto.h"

#define MAXMOD 8
#define MAXITEMS 32
#define MAXCLI 32
#define MAXLEASE 64
#define NAMELEN 32
#define REVOKE_MS 5000
#define PIIOD_CTL "/run/piiod.ctl"
#define STATE_FILE "/run/plmgrd.state"
#define FW_NAME "plmgrd.bit.bin"
#define FPGA "/sys/class/fpga_manager/fpga0"
#define PLAT "/sys/bus/platform/drivers"

enum { K_PROFILE, K_SHELL, K_MODULE };

struct item {
	char name[NAMELEN];
	char file[256];
	char mods[MAXMOD][NAMELEN]; /* shell: the static part's modules; module: what it puts in the slot */
	int nmod;
	int kind;
	/* shell */
	unsigned long slot_ctrl, slot_magic; /* CTRL register (bit 0 decouple, bit 1 slot reset), magic at CTRL+4 */
	char slot_init[NAMELEN];	      /* module in the slot right after the full bitstream is loaded */
	char blank[NAMELEN];		      /* module to fall back to when a partial load fails */
	/* module */
	char shell[NAMELEN];
	unsigned long id_reg, id_val;
	int has_id;
};

/* what a swap leads to: a full bitstream (-1 = keep the running one), then a module in its slot (-1 = none) */
struct target {
	int full, mod;
};

struct client {
	int fd; /* -1 = free slot */
	int tcp;
	pid_t pid; /* SO_PEERCRED, unix clients only */
	char name[NAMELEN];
	char in[1024];
	int inlen;
	/* a queued acquire (wait:true) */
	int waiting;
	char wmod[NAMELEN];
	int wrev;
	long long wseq;
};

struct lease {
	int id; /* 0 = free slot */
	int cli;
	char mod[NAMELEN];
	int rev;
	int revoked; /* revoke sent, waiting for release */
};

/* the one swap in progress: waiting for revoked leases, then swapping */
struct job {
	int active;
	struct target t;
	int cli; /* requester to grant to, -1 for an admin load */
	char mod[NAMELEN];
	int rev;
	int force;
	long long deadline;
};

static struct item items[MAXITEMS];
static int nitems, cur = -1, slot = -1; /* slot: module item in the running shell's slot, -1 none/unknown */
static struct client cl[MAXCLI];
static struct lease ls[MAXLEASE];
static struct job job;
static int next_lease = 1;
static long long seq;
static int dry_run, foreground;
static const char *libdir = "/boot/plmods", *stock_file, *stock_mods = "maia,dvb", *sock_path = PLMGR_SOCK;
static int tcp_port = PLMGR_PORT;
static char phy[300]; /* ad9361-phy sysfs dir */
static unsigned swaps, swap_fail, tune_fail, partials, partial_fail;
static unsigned last_partial_ms;
static char last_err[160];

/* ---------------------------------------------------------------- utilities */

static void logm(int pri, const char *fmt, ...)
{
	va_list ap;
	char b[512];
	va_start(ap, fmt);
	vsnprintf(b, sizeof b, fmt, ap);
	va_end(ap);
	syslog(pri, "%s", b);
	if (foreground)
		fprintf(stderr, "plmgrd: %s\n", b);
}

static long long now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000LL + t.tv_nsec / 1000000;
}

static int rd(const char *path, char *buf, size_t n)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	ssize_t r = read(fd, buf, n - 1);
	close(fd);
	if (r < 0)
		return -1;
	buf[r] = 0;
	while (r && (buf[r - 1] == '\n' || buf[r - 1] == ' '))
		buf[--r] = 0;
	return 0;
}

static int wr(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	ssize_t r = write(fd, val, strlen(val));
	close(fd);
	return r == (ssize_t)strlen(val) ? 0 : -1;
}

/* what plmgrd loaded, for a restarted plmgrd (/run is tmpfs: gone at reboot, when u-boot has loaded stock again) */
static void write_state(const char *name)
{
	int fd = open(STATE_FILE ".tmp", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (fd < 0 || write(fd, name, strlen(name)) != (ssize_t)strlen(name) || close(fd) ||
	    rename(STATE_FILE ".tmp", STATE_FILE))
		logm(LOG_WARNING, "cannot write " STATE_FILE ": %s", strerror(errno));
}

static int attr_rd(const char *a, char *buf, size_t n)
{
	char p[160];
	snprintf(p, sizeof p, "%s/%s", phy, a);
	return rd(p, buf, n);
}

static int attr_wr(const char *a, const char *v)
{
	char p[160];
	snprintf(p, sizeof p, "%s/%s", phy, a);
	int r = wr(p, v);
	if (r)
		logm(LOG_WARNING, "write %s=%s failed: %s", a, v, strerror(errno));
	return r;
}

static int find_phy(void)
{
	DIR *d = opendir("/sys/bus/iio/devices");
	struct dirent *e;
	char p[300], n[64];
	if (!d)
		return -1;
	while ((e = readdir(d))) {
		snprintf(p, sizeof p, "/sys/bus/iio/devices/%s/name", e->d_name);
		if (!rd(p, n, sizeof n) && !strcmp(n, "ad9361-phy")) {
			snprintf(phy, sizeof phy, "/sys/bus/iio/devices/%s", e->d_name);
			closedir(d);
			return 0;
		}
	}
	closedir(d);
	return -1;
}

static int sh(const char *cmd)
{
	int r = system(cmd);
	return r == -1 ? -1 : WEXITSTATUS(r);
}

/* first line of a command's output */
static int sh_line(const char *cmd, char *out, size_t n)
{
	FILE *f = popen(cmd, "r");
	if (!f)
		return -1;
	out[0] = 0;
	if (!fgets(out, n, f))
		out[0] = 0;
	pclose(f);
	out[strcspn(out, "\n")] = 0;
	return 0;
}

/* ---------------------------------------------------------------- library */

static void set_mods(struct item *it, const char *list)
{
	char b[256], *save, *t;
	snprintf(b, sizeof b, "%s", list);
	it->nmod = 0;
	for (t = strtok_r(b, ",", &save); t && it->nmod < MAXMOD; t = strtok_r(NULL, ",", &save))
		if (name_ok(t))
			snprintf(it->mods[it->nmod++], NAMELEN, "%s", t);
}

static int item_has(int i, const char *mod)
{
	if (i < 0)
		return 0;
	for (int k = 0; k < items[i].nmod; k++)
		if (!strcmp(items[i].mods[k], mod))
			return 1;
	return 0;
}

static int find_item(const char *name)
{
	for (int i = 0; i < nitems; i++)
		if (!strcmp(items[i].name, name))
			return i;
	return -1;
}

static int is_shell(int i) { return i >= 0 && items[i].kind == K_SHELL; }

/* the module that is in a shell's slot right after its full bitstream loads */
static int init_module(int shell) { return is_shell(shell) ? find_item(items[shell].slot_init) : -1; }

/* "lte", or "shell/module" when a shell is running */
static const char *desc(int full, int mod)
{
	static char b[2][2 * NAMELEN + 2];
	static int k;
	k ^= 1;
	snprintf(b[k], sizeof b[k], "%s%s%s", full >= 0 ? items[full].name : "unknown", is_shell(full) ? "/" : "",
		 is_shell(full) ? (mod >= 0 ? items[mod].name : "?") : "");
	return b[k];
}

static int covers_now(const char *mod)
{
	return item_has(cur, mod) || (is_shell(cur) && item_has(slot, mod));
}

static void load_manifest(const char *dir)
{
	char p[300], buf[2048], *save, *t, *c;
	struct item it = {0};
	snprintf(p, sizeof p, "%s/%s/manifest", libdir, dir);
	if (rd(p, buf, sizeof buf))
		return;
	/* blank out comments: '#' to end of line */
	for (c = buf; (c = strchr(c, '#'));)
		while (*c && *c != '\n')
			*c++ = ' ';
	for (t = strtok_r(buf, " \t\r\n", &save); t; t = strtok_r(NULL, " \t\r\n", &save)) {
		char *eq = strchr(t, '=');
		if (!eq)
			continue;
		*eq = 0;
		if (!strcmp(t, "name"))
			snprintf(it.name, NAMELEN, "%s", eq + 1);
		else if (!strcmp(t, "modules"))
			set_mods(&it, eq + 1);
		else if (!strcmp(t, "file"))
			snprintf(it.file, sizeof it.file, "%s/%s/%s", libdir, dir, eq + 1);
		else if (!strcmp(t, "kind")) {
			if (!strcmp(eq + 1, "profile"))
				it.kind = K_PROFILE;
			else if (!strcmp(eq + 1, "shell"))
				it.kind = K_SHELL;
			else if (!strcmp(eq + 1, "module"))
				it.kind = K_MODULE;
			else
				return logm(LOG_WARNING, "%s: kind=%s not supported, skipped", dir, eq + 1);
		} else if (!strcmp(t, "shell") && name_ok(eq + 1))
			snprintf(it.shell, NAMELEN, "%s", eq + 1);
		else if (!strcmp(t, "slot_module") && name_ok(eq + 1))
			snprintf(it.slot_init, NAMELEN, "%s", eq + 1);
		else if (!strcmp(t, "blank") && name_ok(eq + 1))
			snprintf(it.blank, NAMELEN, "%s", eq + 1);
		else if (!strcmp(t, "slot_ctrl"))
			it.slot_ctrl = strtoul(eq + 1, NULL, 0);
		else if (!strcmp(t, "slot_magic"))
			it.slot_magic = strtoul(eq + 1, NULL, 0);
		else if (!strcmp(t, "id_reg"))
			it.id_reg = strtoul(eq + 1, NULL, 0);
		else if (!strcmp(t, "id"))
			it.id_val = strtoul(eq + 1, NULL, 0), it.has_id = 1;
	}
	/* a module may provide nothing (the blank one); a shell needs its CTRL register, a module its shell */
	int bad = !name_ok(it.name) || !it.file[0] || access(it.file, R_OK) || find_item(it.name) >= 0 ||
		  nitems >= MAXITEMS || (it.kind != K_MODULE && !it.nmod) || (it.kind == K_SHELL && !it.slot_ctrl) ||
		  (it.kind == K_MODULE && !it.shell[0]) || (it.has_id && !it.id_reg);
	if (bad)
		return logm(LOG_WARNING, "%s: bad or duplicate manifest, skipped", dir);
	items[nitems++] = it;
}

static void load_library(void)
{
	char b[128];
	nitems = 0;
	struct item *s = &items[nitems++];
	memset(s, 0, sizeof *s);
	strcpy(s->name, "stock");
	if (stock_file)
		snprintf(s->file, sizeof s->file, "%s", stock_file);
	else {
		/* the file u-boot loads at boot: SD boot imports /uEnv.txt, which overrides the flash env */
		static const char *src[] = {"sed -n 's/^bitstream_image=//p' /boot/uEnv.txt 2>/dev/null | tail -1",
					    "fw_printenv -n bitstream_image 2>/dev/null"};
		snprintf(s->file, sizeof s->file, "/boot/system_top.bin");
		for (unsigned i = 0; i < sizeof src / sizeof src[0]; i++) {
			char f[300];
			sh_line(src[i], b, sizeof b);
			snprintf(f, sizeof f, "/boot/%s", b);
			if (b[0] && !strchr(b, '/') && !access(f, R_OK)) {
				snprintf(s->file, sizeof s->file, "%s", f);
				break;
			}
		}
	}
	set_mods(s, stock_mods);
	DIR *d = opendir(libdir);
	struct dirent *e;
	while (d && (e = readdir(d)))
		if (e->d_name[0] != '.')
			load_manifest(e->d_name);
	if (d)
		closedir(d);
	for (int i = 0; i < nitems; i++) {
		char m[256] = "";
		for (int k = 0; k < items[i].nmod; k++)
			snprintf(m + strlen(m), sizeof m - strlen(m), "%s%s", k ? "," : "", items[i].mods[k]);
		static const char *kinds[] = {"profile", "shell", "module"};
		logm(LOG_INFO, "library: %s %s modules=%s file=%s", kinds[items[i].kind], items[i].name, m, items[i].file);
	}
	for (int i = 0; i < nitems; i++) {
		int s = find_item(items[i].shell);
		if (items[i].kind == K_MODULE && !is_shell(s))
			logm(LOG_WARNING, "module %s: shell %s is not in the library", items[i].name, items[i].shell);
	}
}

/* What is loaded now: our own record if we wrote one since boot, else the last bitstream the kernel says it wrote
 * (a pl_reload.sh from before plmgrd), else what u-boot loaded. */
static void detect_current(void)
{
	char b[256], *base;
	slot = -1;
	if (!rd(STATE_FILE, b, sizeof b)) {
		char *sl = strchr(b, '/');
		if (sl)
			*sl++ = 0;
		cur = find_item(b);
		if (is_shell(cur) && sl)
			slot = find_item(sl);
		logm(LOG_INFO, "running image (state file): %s", desc(cur, slot));
		return;
	}
	sh_line("dmesg | sed -n 's/.*fpga_manager fpga0: writing \\([^ ]*\\) to .*/\\1/p' | tail -1", b, sizeof b);
	if (!b[0]) {
		cur = 0;
		logm(LOG_INFO, "running image: stock (nothing loaded since boot)");
		return;
	}
	cur = -1;
	for (int i = 0; i < nitems; i++)
		if (items[i].kind != K_MODULE && (base = strrchr(items[i].file, '/')) && !strcmp(base + 1, b))
			cur = i;
	slot = init_module(cur); /* a guess: a partial load after it would have left a state file */
	logm(LOG_INFO, "running image: %s (dmesg says %s was written last)", cur >= 0 ? items[cur].name : "unknown",
	     b);
}

/* ---------------------------------------------------------------- clients and leases */

static void cli_send(int c, const char *fmt, ...)
{
	char b[1024];
	va_list ap;
	if (c < 0 || cl[c].fd < 0)
		return;
	va_start(ap, fmt);
	int n = vsnprintf(b, sizeof b - 1, fmt, ap);
	va_end(ap);
	if (n < 0 || n > (int)sizeof b - 2)
		n = sizeof b - 2;
	b[n++] = '\n';
	if (send(cl[c].fd, b, n, MSG_NOSIGNAL | MSG_DONTWAIT) != n)
		logm(LOG_WARNING, "client %s: short send", cl[c].name);
}

static void drop_lease(int i, const char *why)
{
	logm(LOG_INFO, "lease %d (%s, %s) %s", ls[i].id, cl[ls[i].cli].name, ls[i].mod, why);
	ls[i].id = 0;
}

static int new_lease(int c, const char *mod, int rev)
{
	for (int i = 0; i < MAXLEASE; i++)
		if (!ls[i].id) {
			ls[i] = (struct lease){.id = next_lease++, .cli = c, .rev = rev};
			snprintf(ls[i].mod, NAMELEN, "%s", mod);
			logm(LOG_INFO, "lease %d granted: %s holds %s on %s%s", ls[i].id, cl[c].name, mod, desc(cur, slot),
			     rev ? " (revocable)" : "");
			return ls[i].id;
		}
	return 0;
}

static void grant(int c, const char *mod, int rev)
{
	int id = new_lease(c, mod, rev);
	if (id)
		cli_send(c, "{\"ok\":true,\"lease\":%d,\"module\":\"%s\",\"image\":\"%s\"}", id, mod, desc(cur, slot));
	else
		cli_send(c, "{\"ok\":false,\"error\":\"too many leases\"}");
}

static void holders(char *out, size_t n, int only_unrevocable)
{
	out[0] = 0;
	for (int i = 0; i < MAXLEASE; i++)
		if (ls[i].id && (!only_unrevocable || !ls[i].rev))
			snprintf(out + strlen(out), n - strlen(out), "%s%s:%s", out[0] ? "," : "", cl[ls[i].cli].name,
				 ls[i].mod);
}

/* does the configuration t lead to (full image, then slot module) have mod */
static int target_has(struct target t, const char *mod)
{
	int full = t.full >= 0 ? t.full : cur;
	int m = t.mod >= 0 ? t.mod : (t.full >= 0 ? init_module(t.full) : slot);
	return item_has(full, mod) || (is_shell(full) && item_has(m, mod));
}

static void consider(struct target t, struct target *best, int *best_score)
{
	/* a partial load into the running shell beats any full swap; then keep the most current holders; then fewer
	 * modules in total (the smallest image that does the job) */
	int keep = 0, size = (t.full >= 0 ? items[t.full].nmod : 0) + (t.mod >= 0 ? items[t.mod].nmod : 0);
	for (int l = 0; l < MAXLEASE; l++)
		keep += ls[l].id && target_has(t, ls[l].mod);
	int score = (t.full < 0) * 100000 + keep * 100 - size;
	if (best->full == -2 || score > *best_score)
		*best = t, *best_score = score;
}

/* how to get mod into the PL; best.full == -2 means no library item has it */
static struct target pick(const char *mod)
{
	struct target best = {-2, -1};
	int score = 0;
	for (int i = 0; i < nitems; i++) {
		if (items[i].kind == K_MODULE) {
			int s = find_item(items[i].shell);
			if (item_has(i, mod) && is_shell(s))
				consider((struct target){s == cur ? -1 : s, i}, &best, &score);
		} else if (item_has(i, mod) || item_has(init_module(i), mod)) {
			consider((struct target){i, -1}, &best, &score);
		}
	}
	return best;
}

static const char *target_name(struct target t)
{
	return t.full >= 0 ? desc(t.full, t.mod >= 0 ? t.mod : init_module(t.full)) : desc(cur, t.mod);
}

static int unleased_users(char *out, size_t n, int skip_iiod, int skip_clients);

/* Returns -1 (err filled) when something outside any lease holds the PL: then nobody is revoked for nothing. */
/* Is lease i affected by the swap to t? A full swap reloads the whole PL, so every holder has to let go, even of
 * modules the new image also has. A partial load only touches the slot: holders of the static part stay. */
static int affected(int i, struct target t)
{
	return t.full >= 0 || !item_has(cur, ls[i].mod);
}

/* Returns -1 (err filled) when something outside any lease holds the PL: then nobody is revoked for nothing. */
static int start_job(struct target t, int c, const char *mod, int rev, int force, char *err, size_t en)
{
	char users[512];
	int n = 0;
	if (t.full >= 0 && !dry_run && !force && unleased_users(users, sizeof users, 1, 1)) {
		snprintf(err, en, "busy: unleased PL users %s", users);
		return -1;
	}
	job = (struct job){.active = 1, .t = t, .cli = c, .rev = rev, .force = force, .deadline = now_ms() + REVOKE_MS};
	snprintf(job.mod, NAMELEN, "%s", mod);
	for (int i = 0; i < MAXLEASE; i++)
		if (ls[i].id && !ls[i].revoked && affected(i, t)) {
			ls[i].revoked = 1;
			n++;
			cli_send(ls[i].cli, "{\"event\":\"revoke\",\"lease\":%d,\"module\":\"%s\",\"deadline_ms\":%d,"
					    "\"for\":\"%s\"}",
				 ls[i].id, ls[i].mod, REVOKE_MS, target_name(t));
		}
	logm(LOG_INFO, "%s to %s requested by %s; %d lease(s) revoked", t.full >= 0 ? "swap" : "partial load",
	     target_name(t), c >= 0 ? cl[c].name : "admin", n);
	return 0;
}

/* A fresh acquire may preempt revocable holders. A queued one does only if it is not revocable itself; a revocable
 * waiter is granted only when the running image already has its module, or when nobody holds anything. That stops
 * two revocable clients that need different images (plctl run -r -w) from taking turns forever, while a queued
 * non-revocable session (LTE, a host) still gets past a background service like maia-httpd. */
static int try_acquire(int c, const char *mod, int rev, int wait, int queued)
{
	char h[256], err[600] = "";
	if (covers_now(mod) && !job.active) {
		grant(c, mod, rev);
		return 1;
	}
	struct target t = pick(mod);
	if (t.full == -2) {
		cli_send(c, "{\"ok\":false,\"error\":\"no image has module %s\"}", mod);
		return -1;
	}
	int touched = 0;
	for (int i = 0; i < MAXLEASE; i++)
		touched += ls[i].id && affected(i, t);
	if (job.active || (queued && rev && touched)) {
		/* busy for now */
	} else {
		/* only the holders the swap would touch count: a partial load leaves the static part's holders alone */
		h[0] = 0;
		for (int i = 0; i < MAXLEASE; i++)
			if (ls[i].id && !ls[i].rev && affected(i, t))
				snprintf(h + strlen(h), sizeof h - strlen(h), "%s%s:%s", h[0] ? "," : "", cl[ls[i].cli].name,
					 ls[i].mod);
		if (!h[0]) {
			if (!start_job(t, c, mod, rev, 0, err, sizeof err))
				return 0; /* answered when the swap is done */
			if (!wait) {
				cli_send(c, "{\"ok\":false,\"error\":\"%s\"}", err);
				return -1;
			}
		}
	}
	if (wait) {
		if (!queued) {
			cl[c].waiting = 1;
			snprintf(cl[c].wmod, NAMELEN, "%s", mod);
			cl[c].wrev = rev;
			cl[c].wseq = ++seq;
			logm(LOG_INFO, "%s queued for %s", cl[c].name, mod);
		}
		return 0;
	}
	holders(h, sizeof h, 1);
	cli_send(c, "{\"ok\":false,\"error\":\"busy\",\"holders\":\"%s\"}", job.active ? "swap in progress" : h);
	return -1;
}

static void process_queue(void)
{
	for (;;) {
		int best = -1;
		for (int c = 0; c < MAXCLI; c++)
			if (cl[c].fd >= 0 && cl[c].waiting && (best < 0 || cl[c].wseq < cl[best].wseq))
				best = c;
		if (best < 0 || job.active)
			return;
		int r = try_acquire(best, cl[best].wmod, cl[best].wrev, 1, 1);
		if (r == 0 && !job.active && cl[best].waiting)
			return; /* still blocked: keep order */
		cl[best].waiting = 0;
		if (job.active)
			return;
	}
}

static void drop_client(int c)
{
	for (int i = 0; i < MAXLEASE; i++)
		if (ls[i].id && ls[i].cli == c)
			drop_lease(i, "released (client gone)");
	if (job.active && job.cli == c)
		job.cli = -1; /* still swap: the image was asked for, the requester just will not see it */
	close(cl[c].fd);
	cl[c].fd = -1;
	cl[c].waiting = 0;
}

/* ---------------------------------------------------------------- the swap */

struct dev {
	const char *drv, *dev;
	int unbound;
};

static int bound(const struct dev *d)
{
	char p[200];
	snprintf(p, sizeof p, PLAT "/%s/%s", d->drv, d->dev);
	return access(p, F_OK) == 0;
}

static int piiod(const char *cmd, char *reply, size_t n)
{
	struct sockaddr_un a = {.sun_family = AF_UNIX};
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	snprintf(a.sun_path, sizeof a.sun_path, "%s", PIIOD_CTL);
	reply[0] = 0;
	if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof a)) {
		if (fd >= 0)
			close(fd);
		return -1;
	}
	struct timeval tv = {.tv_sec = 6};
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	dprintf(fd, "%s\n", cmd);
	ssize_t r = read(fd, reply, n - 1);
	close(fd);
	reply[r > 0 ? r : 0] = 0;
	reply[strcspn(reply, "\n")] = 0;
	return strncmp(reply, "ok", 2) ? -2 : 0;
}

static int iiod_running(void)
{
	char b[32], p[64];
	if (rd("/var/run/iiod.pid", b, sizeof b))
		return 0;
	snprintf(p, sizeof p, "/proc/%d", atoi(b));
	return access(p, F_OK) == 0;
}

static void park_tx(void)
{
	attr_wr("out_voltage0_hardwaregain", "-89.75");
	attr_wr("out_voltage1_hardwaregain", "-89.75");
	attr_wr("out_altvoltage1_TX_LO_powerdown", "1");
}

/* Is pid a connected unix client of ours, or a descendant of one (plctl run's child)? */
static int under_client(pid_t pid)
{
	char p[64], b[256];
	for (int depth = 0; pid > 1 && depth < 16; depth++) {
		for (int c = 0; c < MAXCLI; c++)
			if (cl[c].fd >= 0 && !cl[c].tcp && cl[c].pid == pid)
				return 1;
		snprintf(p, sizeof p, "/proc/%d/stat", (int)pid);
		if (rd(p, b, sizeof b))
			return 0;
		char *r = strrchr(b, ')'); /* comm may contain spaces */
		if (!r || sscanf(r + 2, "%*c %d", &pid) != 1)
			return 0;
	}
	return 0;
}

/* Anything still using the PL that plmgrd cannot ask to stop: an open /dev/uio* or a converter IIO device.
 * skip_iiod leaves iiod and piiod out (for the check before they are stopped); skip_clients leaves out processes
 * under a connected client (for the check before their leases are revoked). */
static int unleased_users(char *out, size_t n, int skip_iiod, int skip_clients)
{
	DIR *d = opendir("/proc"), *fdd;
	struct dirent *e, *f;
	char p[300], l[128];
	out[0] = 0;
	while (d && (e = readdir(d))) {
		if (e->d_name[0] < '1' || e->d_name[0] > '9' || atoi(e->d_name) == getpid())
			continue;
		if (skip_clients && under_client(atoi(e->d_name)))
			continue;
		if (skip_iiod) {
			char comm[32] = "";
			snprintf(p, sizeof p, "/proc/%s/comm", e->d_name);
			rd(p, comm, sizeof comm);
			if (!strcmp(comm, "iiod") || !strcmp(comm, "piiod"))
				continue;
		}
		snprintf(p, sizeof p, "/proc/%s/fd", e->d_name);
		if (!(fdd = opendir(p)))
			continue;
		while ((f = readdir(fdd))) {
			snprintf(p, sizeof p, "/proc/%s/fd/%s", e->d_name, f->d_name);
			ssize_t r = readlink(p, l, sizeof l - 1);
			if (r <= 0)
				continue;
			l[r] = 0;
			if (!strncmp(l, "/dev/iio:device", 15)) {
				/* the phy and the XADC are not in the PL and stay bound; only the converter cores count */
				char nm[64] = "";
				snprintf(p, sizeof p, "/sys/bus/iio/devices/%s/name", l + 5);
				rd(p, nm, sizeof nm);
				if (!strcmp(nm, "ad9361-phy") || !strcmp(nm, "xadc"))
					continue;
			}
			if (!strncmp(l, "/dev/uio", 8) || !strncmp(l, "/dev/iio:device", 15)) {
				char comm[32] = "?";
				snprintf(p, sizeof p, "/proc/%s/comm", e->d_name);
				rd(p, comm, sizeof comm);
				snprintf(out + strlen(out), n - strlen(out), "%s%s(%s):%s", out[0] ? "," : "", comm,
					 e->d_name, l + 5);
				break;
			}
		}
		closedir(fdd);
	}
	if (d)
		closedir(d);
	return out[0] != 0;
}

static int copy_file(const char *src, const char *dst)
{
	char b[65536];
	int i = open(src, O_RDONLY | O_CLOEXEC), o = open(dst, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	ssize_t r;
	int ok = i >= 0 && o >= 0;
	while (ok && (r = read(i, b, sizeof b)) > 0)
		ok = write(o, b, r) == r;
	if (i >= 0)
		close(i);
	if (o >= 0 && close(o))
		ok = 0;
	return ok ? 0 : -1;
}

/* The copy in /lib/firmware keeps the library file's name: the kernel logs it, and that is how a plmgrd started
 * without its state file tells what is loaded. */
static int fpga_load(const char *file, int partial)
{
	char st[64], fw[300];
	const char *base = strrchr(file, '/') ? strrchr(file, '/') + 1 : file;
	if (!name_ok(base))
		base = FW_NAME;
	snprintf(fw, sizeof fw, "/lib/firmware/%s", base);
	mkdir("/lib/firmware", 0755);
	if (copy_file(file, fw))
		return logm(LOG_ERR, "copy %s failed: %s", file, strerror(errno)), -1;
	wr(FPGA "/flags", partial ? "1" : "0"); /* bit 0: partial reconfiguration */
	int r = wr(FPGA "/firmware", base);
	if (partial)
		wr(FPGA "/flags", "0");
	unlink(fw);
	rd(FPGA "/state", st, sizeof st);
	logm(r ? LOG_ERR : LOG_INFO, "fpga_manager: wrote %s%s, state %s", file, partial ? " (partial)" : "", st);
	return !r && !strcmp(st, "operating") ? 0 : -1;
}

static int dmesg_lines(void)
{
	char b[32];
	sh_line("dmesg | wc -l", b, sizeof b);
	return atoi(b);
}

/*
 * Full-bitstream swap. Order matters:
 *  - TX parked first and again at the end: rebinding the ADC runs the AD9361 interface tune, which un-mutes TX.
 *  - AD9361 FIR off and 30.72 MS/s during the rebind, so that tune can reach 25/40/61.44 MS/s and passes; with the
 *    FIR on it fails every delay and falls back to fixed defaults (DESIGN.md 2.2, measured on the board).
 *  - piiod quiesced / stock iiod stopped before anything is unbound, and nothing else may hold a PL device.
 *  - ad9361-phy (SPI) stays bound: rebinding it powers the TX LO up at 2.45 GHz.
 */
static int swap_to(int it, int force, char *err, size_t en)
{
	static struct dev devs[] = {
		{"uio_pdrv_genirq", "7c460000.maia-sdr", 0},
		{"cf_axi_dds", "79024000.cf-ad9361-dds-core-lpc", 0},
		{"cf_axi_adc", "79020000.cf-ad9361-lpc", 0},
		{"dma-axi-dmac", "7c420000.dma", 0},
		{"dma-axi-dmac", "7c400000.dma", 0},
	};
	const int nd = sizeof devs / sizeof devs[0];
	char rate[32] = "", fir_rx[8] = "", fir_tx[8] = "", reply[128], users[512], p[200], b[64];
	int have_piiod = 0, had_iiod = 0, rc = -1, loaded = -1;

	logm(LOG_INFO, "swap: %s -> %s (%s)", cur >= 0 ? items[cur].name : "unknown", items[it].name, items[it].file);
	if (dry_run) {
		cur = it;
		slot = init_module(it);
		write_state(desc(cur, slot));
		return 0;
	}
	if (access(items[it].file, R_OK))
		return snprintf(err, en, "cannot read %s", items[it].file), -1;
	if (!phy[0] && find_phy())
		return snprintf(err, en, "ad9361-phy not found"), -1;

	/* refuse before touching anything: a refused swap must not bounce iiod (and the USB gadget with it) */
	if (unleased_users(users, sizeof users, 1, 0) && !force)
		return snprintf(err, en, "busy: unleased PL users %s", users), -1;

	park_tx();
	attr_rd("in_voltage_sampling_frequency", rate, sizeof rate);
	attr_rd("in_voltage_filter_fir_en", fir_rx, sizeof fir_rx);
	attr_rd("out_voltage_filter_fir_en", fir_tx, sizeof fir_tx);
	attr_wr("in_out_voltage_filter_fir_en", "0");
	attr_wr("in_voltage_sampling_frequency", "30720000");

	if (!access(PIIOD_CTL, F_OK)) {
		int r = piiod("quiesce", reply, sizeof reply);
		if (r == -2) {
			snprintf(err, en, "piiod quiesce: %s", reply);
			piiod("resume", reply, sizeof reply);
			goto restore_rate;
		}
		have_piiod = r == 0;
	}
	if ((had_iiod = iiod_running()))
		sh("/etc/init.d/S23udc stop >/dev/null 2>&1");
	usleep(200000);
	if (unleased_users(users, sizeof users, 0, 0) && !force) {
		snprintf(err, en, "busy: unleased PL users %s", users);
		goto restart_iiod;
	}
	if (users[0])
		logm(LOG_WARNING, "forced past unleased PL users %s", users);

	int mark = dmesg_lines();
	for (int i = 0; i < nd; i++) {
		devs[i].unbound = 0;
		if (bound(&devs[i])) {
			snprintf(p, sizeof p, PLAT "/%s/unbind", devs[i].drv);
			devs[i].unbound = !wr(p, devs[i].dev);
		}
	}
	loaded = fpga_load(items[it].file, 0) ? -1 : it;
	if (loaded < 0 && it != 0) {
		logm(LOG_ERR, "load of %s failed, falling back to stock", items[it].name);
		loaded = fpga_load(items[0].file, 0) ? -1 : 0;
	}
	for (int i = nd - 1; i >= 0; i--)
		if (devs[i].unbound) {
			snprintf(p, sizeof p, PLAT "/%s/bind", devs[i].drv);
			if (wr(p, devs[i].dev))
				logm(LOG_ERR, "rebind %s failed: %s", devs[i].dev, strerror(errno));
		}
	park_tx();
	snprintf(p, sizeof p, "dmesg | tail -n +%d | grep -c 'Tuning .* FAILED'", mark + 1);
	sh_line(p, b, sizeof b);
	if (atoi(b)) {
		tune_fail++;
		logm(LOG_WARNING, "AD9361 interface tune FAILED %d time(s) after the rebind", atoi(b));
	}
	cur = loaded;
	slot = init_module(loaded);
	write_state(loaded >= 0 ? desc(cur, slot) : "unknown");
	if (loaded == it)
		rc = 0;
	else
		snprintf(err, en, loaded == 0 ? "load failed, back on stock" : "load failed, PL state unknown");

restart_iiod:
	if (had_iiod)
		sh("/etc/init.d/S23udc start >/dev/null 2>&1");
	if (have_piiod && piiod("resume", reply, sizeof reply))
		logm(LOG_ERR, "piiod resume: %s", reply);
restore_rate:
	/* FIR first: a low rate is only reachable with the FIR decimating */
	if (fir_rx[0] && !strcmp(fir_rx, fir_tx))
		attr_wr("in_out_voltage_filter_fir_en", fir_rx);
	else {
		if (fir_rx[0])
			attr_wr("in_voltage_filter_fir_en", fir_rx);
		if (fir_tx[0])
			attr_wr("out_voltage_filter_fir_en", fir_tx);
	}
	if (rate[0])
		attr_wr("in_voltage_sampling_frequency", rate);
	park_tx();
	return rc;
}

/* ---------------------------------------------------------------- the slot (partial reconfiguration) */

/* /dev/mem access to the shell's registers. A wrong guess about what is loaded must not kill the daemon: an access
 * nothing decodes is a bus error (SIGBUS), so it is caught and turned into an error. */
static sigjmp_buf bus_jmp;
static volatile sig_atomic_t bus_armed;
static void on_bus(int s)
{
	if (bus_armed)
		siglongjmp(bus_jmp, 1);
	signal(s, SIG_DFL);
	raise(s);
}

static int devmem(unsigned long addr, uint32_t *val, int write)
{
	long pg = sysconf(_SC_PAGESIZE);
	unsigned long base = addr & ~(unsigned long)(pg - 1);
	int fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC), rc = -1;
	if (fd < 0)
		return -1;
	void *m = mmap(NULL, pg, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
	close(fd);
	if (m == MAP_FAILED)
		return -1;
	volatile uint32_t *r = (volatile uint32_t *)((char *)m + (addr - base));
	if (!sigsetjmp(bus_jmp, 1)) {
		bus_armed = 1;
		if (write)
			*r = *val;
		else
			*val = *r;
		rc = 0;
	} else {
		logm(LOG_ERR, "bus error at 0x%08lx", addr);
	}
	bus_armed = 0;
	munmap(m, pg);
	return rc;
}

static int reg_wr(unsigned long a, uint32_t v) { return devmem(a, &v, 1); }

/*
 * Load module m into the running shell's slot: decouple and hold the slot in reset, write the partial bitstream
 * (fpga_manager flags=1), release reset and decouple, check the module's ID. Drivers, iiod and the static part's
 * users are not touched. Measured on the R2 with the DFX spike: 20-55 ms in all, during a 30.72 MS/s RX stream.
 */
static int partial_load(int m, char *err, size_t en)
{
	struct item *M = &items[m], *S = &items[cur >= 0 ? cur : 0];
	uint32_t v = 0;
	if (!is_shell(cur) || strcmp(M->shell, S->name))
		return snprintf(err, en, "%s is for shell %s, running %s", M->name, M->shell, desc(cur, slot)), -1;
	logm(LOG_INFO, "partial: %s -> %s (%s)", desc(cur, slot), desc(cur, m), M->file);
	if (dry_run) {
		slot = m;
		write_state(desc(cur, slot));
		return 0;
	}
	if (access(M->file, R_OK))
		return snprintf(err, en, "cannot read %s", M->file), -1;
	if (S->slot_magic && (devmem(S->slot_ctrl + 4, &v, 0) || v != S->slot_magic))
		return snprintf(err, en, "shell %s not answering (magic 0x%08x)", S->name, v), -1;
	if (!phy[0])
		find_phy();
	park_tx(); /* a module may drive the DAC; it starts with TX parked, the holder un-parks */
	long long t0 = now_ms();
	reg_wr(S->slot_ctrl, 3); /* decouple + slot reset; error mode 0: cut accesses read 0, not a bus error */
	slot = -1;
	write_state(desc(cur, slot));
	int r = fpga_load(M->file, 1);
	reg_wr(S->slot_ctrl, 1); /* out of reset while still fenced off */
	reg_wr(S->slot_ctrl, 0);
	last_partial_ms = (unsigned)(now_ms() - t0);
	if (!r && M->has_id && (devmem(M->id_reg, &v, 0) || v != M->id_val)) {
		snprintf(err, en, "%s loaded but its ID reads 0x%08x, expected 0x%08lx", M->name, v, M->id_val);
		r = -1;
	} else if (r) {
		snprintf(err, en, "partial load of %s failed", M->name);
	}
	if (r) {
		reg_wr(S->slot_ctrl, 3); /* fence it off */
		int b = find_item(S->blank);
		if (b >= 0 && b != m && !fpga_load(items[b].file, 1)) {
			reg_wr(S->slot_ctrl, 1);
			reg_wr(S->slot_ctrl, 0);
			slot = b;
		}
		write_state(desc(cur, slot));
		return -1;
	}
	slot = m;
	write_state(desc(cur, slot));
	logm(LOG_INFO, "partial: %s in the slot after %u ms", M->name, last_partial_ms);
	return 0;
}

static void job_step(void)
{
	char err[300] = "";
	if (!job.active)
		return;
	int pending = 0;
	for (int i = 0; i < MAXLEASE; i++)
		pending += ls[i].id && ls[i].revoked;
	if (pending && now_ms() < job.deadline)
		return;
	for (int i = 0; i < MAXLEASE; i++)
		if (ls[i].id && ls[i].revoked) {
			cli_send(ls[i].cli, "{\"event\":\"lost\",\"lease\":%d}", ls[i].id);
			drop_lease(i, "expired (not released before the swap)");
		}
	int r = 0;
	if (job.t.full >= 0) {
		swaps++;
		r = swap_to(job.t.full, job.force, err, sizeof err);
		if (r)
			swap_fail++;
	}
	if (!r && job.t.mod >= 0 && job.t.mod != slot) {
		partials++;
		r = partial_load(job.t.mod, err, sizeof err);
		if (r)
			partial_fail++;
	}
	for (char *s = err; *s; s++) /* free text that goes into JSON strings */
		if (*s == '"' || *s == '\\')
			*s = '\'';
	if (r) {
		snprintf(last_err, sizeof last_err, "%s", err);
		logm(LOG_ERR, "swap to %s failed: %s", target_name(job.t), err);
	}
	int c = job.cli;
	job.active = 0;
	if (c >= 0 && cl[c].fd >= 0) {
		if (job.mod[0] && covers_now(job.mod))
			grant(c, job.mod, job.rev);
		else if (job.mod[0])
			cli_send(c, "{\"ok\":false,\"error\":\"%s\"}", err[0] ? err : "swap failed");
		else
			cli_send(c, r ? "{\"ok\":false,\"error\":\"%s\"}" : "{\"ok\":true,\"image\":\"%s\"}",
				 r ? err : desc(cur, slot));
	}
	process_queue();
}

/* ---------------------------------------------------------------- requests */

static void op_status(int c)
{
	char b[900], h[400] = "", q[200] = "";
	for (int i = 0; i < MAXLEASE; i++)
		if (ls[i].id)
			snprintf(h + strlen(h), sizeof h - strlen(h), "%s%d:%s:%s%s%s", h[0] ? "," : "", ls[i].id,
				 cl[ls[i].cli].name, ls[i].mod, ls[i].rev ? ":rev" : "", ls[i].revoked ? ":revoked" : "");
	for (int i = 0; i < MAXCLI; i++)
		if (cl[i].fd >= 0 && cl[i].waiting)
			snprintf(q + strlen(q), sizeof q - strlen(q), "%s%s:%s", q[0] ? "," : "", cl[i].name, cl[i].wmod);
	snprintf(b, sizeof b,
		 "{\"ok\":true,\"image\":\"%s\",\"swapping\":%s,\"target\":\"%s\",\"leases\":\"%s\",\"queue\":\"%s\","
		 "\"swaps\":%u,\"swap_failures\":%u,\"tune_failures\":%u,\"partials\":%u,\"partial_failures\":%u,"
		 "\"last_partial_ms\":%u,\"last_error\":\"%s\",\"dry_run\":%s}",
		 desc(cur, slot), job.active ? "true" : "false", job.active ? target_name(job.t) : "", h, q, swaps,
		 swap_fail, tune_fail, partials, partial_fail, last_partial_ms, last_err, dry_run ? "true" : "false");
	cli_send(c, "%s", b);
}

static void op_list(int c)
{
	char b[1000] = "";
	for (int i = 0; i < nitems; i++) {
		snprintf(b + strlen(b), sizeof b - strlen(b), "%s%s%s%s=", i ? ";" : "", items[i].kind == K_MODULE ? items[i].shell : "",
			 items[i].kind == K_MODULE ? "/" : "", items[i].name);
		for (int k = 0; k < items[i].nmod; k++)
			snprintf(b + strlen(b), sizeof b - strlen(b), "%s%s", k ? "," : "", items[i].mods[k]);
	}
	cli_send(c, "{\"ok\":true,\"items\":\"%s\",\"current\":\"%s\"}", b, desc(cur, slot));
}

static void handle_line(int c, const char *line)
{
	char op[32] = "", mod[NAMELEN] = "", name[NAMELEN] = "", h[256];
	j_str(line, "op", op, sizeof op);
	if (j_str(line, "client", name, sizeof name) && name_ok(name))
		snprintf(cl[c].name, NAMELEN, "%s", name);

	if (!strcmp(op, "acquire")) {
		if (!j_str(line, "module", mod, sizeof mod) || !name_ok(mod))
			return cli_send(c, "{\"ok\":false,\"error\":\"bad module\"}");
		if (cl[c].waiting)
			return cli_send(c, "{\"ok\":false,\"error\":\"already waiting\"}");
		try_acquire(c, mod, j_bool(line, "revocable", 0), j_bool(line, "wait", 0), 0);
	} else if (!strcmp(op, "release")) {
		int id = (int)j_int(line, "lease", 0);
		for (int i = 0; i < MAXLEASE; i++)
			if (ls[i].id && ls[i].id == id && ls[i].cli == c) {
				drop_lease(i, "released");
				cli_send(c, "{\"ok\":true}");
				job_step();
				process_queue();
				return;
			}
		cli_send(c, "{\"ok\":false,\"error\":\"no such lease\"}");
	} else if (!strcmp(op, "status")) {
		op_status(c);
	} else if (!strcmp(op, "list")) {
		if (!job.active) { /* rescan: items may have been added; indexes change, so re-find the current one */
			load_library();
			detect_current();
		}
		op_list(c);
	} else if (!strcmp(op, "load")) {
		/* admin: put an image in place without holding anything (no churn afterwards: nothing unloads it) */
		if (!j_str(line, "image", name, sizeof name) || find_item(name) < 0)
			return cli_send(c, "{\"ok\":false,\"error\":\"no such image\"}");
		int it = find_item(name), force = j_bool(line, "force", 0);
		struct target t = {it, -1};
		if (items[it].kind == K_MODULE) { /* a module: into its shell's slot, loading the shell first if needed */
			int s = find_item(items[it].shell);
			if (!is_shell(s))
				return cli_send(c, "{\"ok\":false,\"error\":\"shell %s not in the library\"}", items[it].shell);
			t = (struct target){s == cur ? -1 : s, it};
		}
		if ((t.full < 0 && t.mod == slot) || (t.full == cur && t.mod < 0))
			return cli_send(c, "{\"ok\":true,\"image\":\"%s\"}", desc(cur, slot));
		h[0] = 0;
		for (int i = 0; i < MAXLEASE; i++)
			if (ls[i].id && !ls[i].rev && affected(i, t))
				snprintf(h + strlen(h), sizeof h - strlen(h), "%s%s:%s", h[0] ? "," : "", cl[ls[i].cli].name,
					 ls[i].mod);
		if (job.active || (h[0] && !force))
			return cli_send(c, "{\"ok\":false,\"error\":\"busy\",\"holders\":\"%s\"}",
					job.active ? "swap in progress" : h);
		char err[600];
		if (start_job(t, c, "", 0, force, err, sizeof err))
			return cli_send(c, "{\"ok\":false,\"error\":\"%s\"}", err);
		job_step();
	} else {
		cli_send(c, "{\"ok\":false,\"error\":\"unknown op\"}");
	}
}

/* ---------------------------------------------------------------- main loop */

static int listen_unix(void)
{
	struct sockaddr_un a = {.sun_family = AF_UNIX};
	snprintf(a.sun_path, sizeof a.sun_path, "%s", sock_path);
	int probe = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
	if (probe >= 0) {
		int rc = connect(probe, (struct sockaddr *)&a, sizeof a);
		int e = errno;
		close(probe);
		if (rc == 0 || e == EAGAIN || e == EINPROGRESS) {
			logm(LOG_ERR, "unix socket %s: already active", sock_path);
			exit(1);
		}
	}
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	unlink(sock_path);
	mode_t old = umask(0077);
	if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 8)) {
		umask(old);
		logm(LOG_ERR, "unix socket %s: %s", sock_path, strerror(errno));
		exit(1);
	}
	umask(old);
	return fd;
}

static int listen_tcp(void)
{
	struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(tcp_port)};
	int one = 1, fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 8)) {
		logm(LOG_ERR, "tcp port %d: %s", tcp_port, strerror(errno));
		exit(1);
	}
	return fd;
}

static void accept_on(int lfd, int tcp)
{
	int fd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
	if (fd < 0)
		return;
	for (int c = 0; c < MAXCLI; c++)
		if (cl[c].fd < 0) {
			cl[c] = (struct client){.fd = fd, .tcp = tcp};
			if (!tcp) {
				struct ucred u;
				socklen_t ul = sizeof u;
				if (!getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &u, &ul))
					cl[c].pid = u.pid;
			}
			snprintf(cl[c].name, NAMELEN, "%s%d", tcp ? "tcp" : "pid", tcp ? c : (int)cl[c].pid);
			return;
		}
	close(fd);
}

static void read_client(int c)
{
	ssize_t r = recv(cl[c].fd, cl[c].in + cl[c].inlen, sizeof cl[c].in - 1 - cl[c].inlen, 0);
	if (r <= 0) {
		drop_client(c);
		job_step();
		process_queue();
		return;
	}
	cl[c].inlen += r;
	cl[c].in[cl[c].inlen] = 0;
	char *nl;
	while (cl[c].fd >= 0 && (nl = strchr(cl[c].in, '\n'))) {
		*nl = 0;
		if (nl > cl[c].in)
			handle_line(c, cl[c].in);
		if (cl[c].fd < 0)
			return;
		int used = nl + 1 - cl[c].in;
		memmove(cl[c].in, nl + 1, cl[c].inlen - used + 1);
		cl[c].inlen -= used;
	}
	if (cl[c].inlen >= (int)sizeof cl[c].in - 1)
		drop_client(c); /* line too long */
}

static volatile sig_atomic_t quit;
static void on_sig(int s) { (void)s; quit = 1; }

int main(int argc, char **argv)
{
	int o;
	while ((o = getopt(argc, argv, "L:S:M:s:p:Dn")) != -1)
		switch (o) {
		case 'L': libdir = optarg; break;
		case 'S': stock_file = optarg; break;
		case 'M': stock_mods = optarg; break;
		case 's': sock_path = optarg; break;
		case 'p': tcp_port = atoi(optarg); break;
		case 'D': foreground = 1; break;
		case 'n': dry_run = 1; break;
		default:
			fprintf(stderr, "usage: plmgrd [-L libdir] [-S stock.bin] [-M stock,modules] [-s sock] [-p port|0] "
					"[-D foreground] [-n dry run]\n");
			return 2;
		}
	openlog("plmgrd", LOG_PID, LOG_DAEMON);
	signal(SIGPIPE, SIG_IGN);
	signal(SIGBUS, on_bus);
	signal(SIGTERM, on_sig);
	signal(SIGINT, on_sig);
	for (int c = 0; c < MAXCLI; c++)
		cl[c].fd = -1;
	if (find_phy())
		logm(LOG_WARNING, "ad9361-phy not found yet");
	load_library();
	detect_current();
	int tfd = tcp_port ? listen_tcp() : -1, ufd = listen_unix();
	if (tcp_port)
		logm(LOG_INFO, "listening on %s and tcp %d%s", sock_path, tcp_port, dry_run ? " (dry run: no PL changes)" : "");
	else
		logm(LOG_INFO, "listening on %s%s", sock_path, dry_run ? " (dry run: no PL changes)" : "");

	while (!quit) {
		struct pollfd p[MAXCLI + 2];
		int map[MAXCLI + 2], n = 0;
		p[n] = (struct pollfd){.fd = ufd, .events = POLLIN}, map[n++] = -1;
		if (tfd >= 0)
			p[n] = (struct pollfd){.fd = tfd, .events = POLLIN}, map[n++] = -2;
		for (int c = 0; c < MAXCLI; c++)
			if (cl[c].fd >= 0)
				p[n] = (struct pollfd){.fd = cl[c].fd, .events = POLLIN}, map[n++] = c;
		int to = job.active ? (int)(job.deadline - now_ms()) : -1, waiting = 0;
		if (job.active && to < 0)
			to = 0;
		for (int c = 0; c < MAXCLI; c++)
			waiting |= cl[c].fd >= 0 && cl[c].waiting;
		if (!job.active && waiting)
			to = 2000; /* a waiter may be blocked by a process we get no event for */
		if (poll(p, n, to) < 0 && errno != EINTR)
			break;
		for (int i = 0; i < n; i++) {
			if (!p[i].revents)
				continue;
			if (map[i] == -1)
				accept_on(ufd, 0);
			else if (map[i] == -2)
				accept_on(tfd, 1);
			else if (cl[map[i]].fd == p[i].fd)
				read_client(map[i]);
		}
		job_step();
		process_queue();
	}
	unlink(sock_path);
	logm(LOG_INFO, "exiting");
	return 0;
}
