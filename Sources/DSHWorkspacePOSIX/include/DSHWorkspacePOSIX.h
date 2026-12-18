#pragma once

#include <sys/types.h>

int dsh_workspace_openat(int directory, const char *path, int flags, mode_t mode);
