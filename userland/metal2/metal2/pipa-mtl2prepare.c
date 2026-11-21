// SPDX-License-Identifier: MIT
// Prepare the persistent compositor shader cache and existing Sileo compatibility links.
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static const int directory_flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;

/* HotMetal2 needs a writable shader cache before it can initialize Turnip.
 * The stock backboardd job runs as mobile (501:501). Keep its cache private.
 */
static int
prepare_shader_cache(void)
{
	int local = open("/private/var/local", directory_flags);
	if (local < 0) {
		return errno;
	}
	bool created = mkdirat(local, "m2v-cache", 0755) == 0;
	if (!created && errno != EEXIST) {
		int error = errno;
		close(local);
		return error;
	}
	int parent = openat(local, "m2v-cache", directory_flags);
	int error = parent < 0 ? errno : 0;
	close(local);
	if (parent < 0) {
		return error;
	}
	if ((created && fchmod(parent, 0755) != 0) ||
	    (mkdirat(parent, "backboardd", 0700) != 0 && errno != EEXIST)) {
		error = errno;
		close(parent);
		return error;
	}
	int cache = openat(parent, "backboardd", directory_flags);
	error = cache < 0 ? errno : 0;
	close(parent);
	if (cache < 0) {
		return error;
	}
	/* Set the private mode before transferring ownership. */
	if (fchmod(cache, 0700) != 0 || fchown(cache, 501, 501) != 0) {
		error = errno;
	}
	close(cache);
	return error;
}

static int
prepare_sileo(void)
{
	static char shell[] = "/var/jb/usr/bin/sh";
	static char script[] = "/usr/local/bin/pipa-sileo-binfix";
	if (access(shell, X_OK) != 0 || access(script, X_OK) != 0) {
		return 0;
	}

	char *args[] = {shell, script, NULL};
	char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};
	pid_t child;
	const int error = posix_spawn(&child, shell, NULL, NULL, args, env);
	if (error != 0) {
		return error;
	}
	int status;
	pid_t result;
	do {
		result = waitpid(child, &status, 0);
	} while (result < 0 && errno == EINTR);
	if (result < 0) {
		return errno;
	}
	return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : EIO;
}

int
main(void)
{
	const int cache_error = prepare_shader_cache();
	if (cache_error != 0) {
		fprintf(stderr, "pipa-mtl2prepare: shader cache error %d\n", cache_error);
	}
	const int sileo_error = prepare_sileo();
	if (sileo_error != 0) {
		fprintf(stderr, "pipa-mtl2prepare: Sileo setup error %d\n", sileo_error);
	}
	return cache_error != 0 || sileo_error != 0;
}
