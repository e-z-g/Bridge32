// fscanf and feof: a list read with fscanf until feof() ends (Clandestiny reads its GJD.GJD so, "%s %d" a line),
// whether the file ends in a newline or in the last number.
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
    printf("stdio passed\n");
    return 0;
}
