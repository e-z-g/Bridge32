// fscanf and feof: a list read with fscanf until feof() ends (Clandestiny reads its GJD.GJD so, "%s %d" a line),
// whether the file ends in a newline or in the last number.
#include <errno.h>
#include <string.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <stdio.h>

static int readList(const char *text, int *records) {
    FILE *f = tmpfile();
    if (!f) return -1;
    fputs(text, f);
    rewind(f);
    char name[32];
    int value, rounds = 0;
    *records = 0;
    while (!feof(f) && rounds < 20) {
        if (fscanf(f, "%31s %d", name, &value) == 2) ++*records;
        rounds++;
    }
    int ended = feof(f) != 0;
    fclose(f);
    return ended ? rounds : -1;
}

// An extended attribute set, listed, read and removed, by path and through the open file.
static int attributes(void) {
    const char *path = "stdio-attributes.txt", *name = "org.bridge32.test";
    char names[256] = "", value[16] = "";
    FILE *f = fopen(path, "w");
    if (!f) return 0;
    int ok = setxattr(path, name, "twelve bytes", 12, 0, 0) == 0;
    ssize_t size = listxattr(path, NULL, 0, 0), listed = listxattr(path, names, sizeof names, 0);
    int found = 0;
    for (char *n = names; n < names + listed; n += strlen(n) + 1) found |= strcmp(n, name) == 0;
    ok = ok && found && size == listed && flistxattr(fileno(f), names, sizeof names, 0) == listed;
    ok = ok && getxattr(path, name, NULL, 0, 0, 0) == 12 && getxattr(path, name, value, sizeof value, 0, 0) == 12 && strcmp(value, "twelve bytes") == 0;
    ok = ok && removexattr(path, name, 0) == 0 && getxattr(path, name, value, sizeof value, 0, 0) == -1 && errno == ENOATTR;
    ok = ok && fremovexattr(fileno(f), name, 0) == -1 && errno == ENOATTR;
    fclose(f);
    remove(path);
    return ok;
}

int main(void) {
    int records, rounds = readList("a 1\nb 2\nc 3\n", &records);
    if (rounds < 0 || records != 3) {
        printf("stdio failed: a list ending in a newline (%d records, %d rounds)\n", records, rounds);
        return 1;
    }
    rounds = readList("a 1\nb 2", &records);
    if (rounds < 0 || records != 2) {
        printf("stdio failed: a list ending in its last number (%d records, %d rounds)\n", records, rounds);
        return 1;
    }
    if (!attributes()) {
        printf("stdio failed: a file's extended attributes\n");
        return 1;
    }
    printf("stdio passed\n");
    return 0;
}
