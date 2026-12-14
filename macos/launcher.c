// license:BSD-3-Clause
// macOS app-bundle trampoline that sets the working directory to the
// folder containing ShmupMAME 6.0.app before exec'ing shmupmame-bin.

#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char *argv[])
{
	char raw_exe_path[PATH_MAX];
	uint32_t path_size = sizeof(raw_exe_path);
	if (_NSGetExecutablePath(raw_exe_path, &path_size) != 0)
		return 1;

	char exe_path[PATH_MAX];
	if (realpath(raw_exe_path, exe_path) == NULL)
		return 1;

	char dir_scratch[PATH_MAX];
	snprintf(dir_scratch, sizeof(dir_scratch), "%s", exe_path);
	const char *macos_dir = dirname(dir_scratch); // .../ShmupMAME 6.0.app/Contents/MacOS

	char target_bin[PATH_MAX];
	snprintf(target_bin, sizeof(target_bin), "%s/shmupmame-bin", macos_dir);

	// Always run from the portable folder next to ShmupMAME 6.0.app so relative
	// ini/, roms/, glsl/, ctrlr/, and plugins/ paths resolve reliably.
	char bundle_parent_rel[PATH_MAX];
	char bundle_parent[PATH_MAX];
	snprintf(bundle_parent_rel, sizeof(bundle_parent_rel), "%s/../../..", macos_dir);
	if (realpath(bundle_parent_rel, bundle_parent) != NULL)
		chdir(bundle_parent);

	argv[0] = target_bin;
	execv(target_bin, argv);
	perror("execv");
	return 1;
}
