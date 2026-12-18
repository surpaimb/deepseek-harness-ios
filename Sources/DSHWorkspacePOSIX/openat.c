#include "DSHWorkspacePOSIX.h"
#include <fcntl.h>

int dsh_workspace_openat(int directory, const char *path, int flags, mode_t mode)
{
    return openat(directory, path, flags, mode);
}
