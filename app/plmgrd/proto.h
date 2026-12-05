// SPDX-License-Identifier: GPL-2.0-only
/*
 * plmgrd wire protocol helpers, shared by plmgrd and plctl.
 *
 * One JSON object per line in each direction. Objects are flat: string, integer and boolean values only, no nesting,
 * no escapes beyond \" and \\. That is all the protocol needs, and it keeps both ends free of a JSON library.
 */
#ifndef PLMGR_PROTO_H
#define PLMGR_PROTO_H

#include <stdlib.h>
#include <string.h>

#define PLMGR_SOCK "/run/plmgrd.sock"
#define PLMGR_PORT 5700

/* Find "key": in a flat object and return a pointer to the first character of its value, or NULL. */
static inline const char *j_find(const char *s, const char *key)
{
	size_t kl = strlen(key);
	for (const char *p = strchr(s, '"'); p; p = strchr(p + 1, '"')) {
		if (!strncmp(p + 1, key, kl) && p[kl + 1] == '"') {
			const char *q = p + kl + 2;
			while (*q == ' ' || *q == '\t')
				q++;
			if (*q != ':')
				continue;
			q++;
			while (*q == ' ' || *q == '\t')
				q++;
			return q;
		}
	}
	return NULL;
}

/* Copy the string value of key into out. Returns 1 if found. */
static inline int j_str(const char *s, const char *key, char *out, size_t n)
{
	const char *v = j_find(s, key);
	size_t i = 0;
	if (!v || *v != '"' || !n)
		return 0;
	for (v++; *v && *v != '"' && i + 1 < n; v++) {
		if (*v == '\\' && v[1])
			v++;
		out[i++] = *v;
	}
	out[i] = 0;
	return 1;
}

static inline long long j_int(const char *s, const char *key, long long def)
{
	const char *v = j_find(s, key);
	return v && (*v == '-' || (*v >= '0' && *v <= '9')) ? strtoll(v, NULL, 10) : def;
}

static inline int j_bool(const char *s, const char *key, int def)
{
	const char *v = j_find(s, key);
	if (!v)
		return def;
	if (!strncmp(v, "true", 4))
		return 1;
	if (!strncmp(v, "false", 5))
		return 0;
	return def;
}

/* Names that go into JSON strings are restricted to this set, so they never need escaping. */
static inline int name_ok(const char *s)
{
	if (!*s || strlen(s) > 31)
		return 0;
	for (; *s; s++)
		if (!((*s >= 'a' && *s <= 'z') || (*s >= 'A' && *s <= 'Z') || (*s >= '0' && *s <= '9') || *s == '_' ||
		      *s == '-' || *s == '.' || *s == '+'))
			return 0;
	return 1;
}

#endif
