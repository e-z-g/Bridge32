// QuickTime's atom containers (core/appkit/atoms.mm): the bytes of a container as the QuickTime File Format has them, and the calls
// that add, find, copy, swap, replace and remove atoms. Then the compression component's settings, saved as a container and read back
// (moviewriter.mm), and its sound settings (soundsettings.mm). Bridge32 binds imports by name, so the declarations are this file's.

#include <stdio.h>
#include <string.h>

typedef char **Handle;
typedef long Atom;
typedef unsigned long Type;
typedef struct { double rate; unsigned int type, flags, packet, frames, frame, channels, bits, reserved; } Format;

extern short QTNewAtomContainer(Handle *), QTDisposeAtomContainer(Handle);
extern short QTInsertChild(Handle, Atom, Type, long id, short index, long size, void *, Atom *);
extern short QTInsertChildren(Handle, Atom, Handle), QTRemoveAtom(Handle, Atom), QTRemoveChildren(Handle, Atom);
extern short QTCountChildrenOfType(Handle, Atom, Type), QTNextChildAnyType(Handle, Atom, Atom, Atom *);
extern Type QTGetNextChildType(Handle, Atom, Type);
extern Atom QTFindChildByIndex(Handle, Atom, Type, short, long *), QTFindChildByID(Handle, Atom, Type, long, short *), QTGetAtomParent(Handle, Atom);
extern short QTGetAtomTypeAndID(Handle, Atom, Type *, long *), QTSetAtomID(Handle, Atom, long), QTSetAtomData(Handle, Atom, long, void *);
extern short QTGetAtomDataPtr(Handle, Atom, long *, char **), QTCopyAtomDataToPtr(Handle, Atom, unsigned char, long, void *, long *);
extern short QTCopyAtom(Handle, Atom, Handle *), QTSwapAtoms(Handle, Atom, Atom), QTReplaceAtom(Handle, Atom, Handle, Atom);
extern long GetHandleSize(Handle);
extern short OpenADefaultComponent(Type, Type, void **);
extern int CloseComponent(void *);
extern long SCGetSettingsAsAtomContainer(void *, Handle *), SCSetSettingsFromAtomContainer(void *, Handle), SCGetInfo(void *, Type, void *), SCSetInfo(void *, Type, void *);
extern long QTGetComponentPropertyInfo(void *, Type, Type, Type *, unsigned long *, unsigned long *);
extern long QTGetComponentProperty(void *, Type, Type, unsigned long, void *, unsigned long *), QTSetComponentProperty(void *, Type, Type, unsigned long, const void *);

static int failures;
static void check(int ok, const char *what) {
    printf("%s=%s\n", what, ok ? "ok" : "FAILED");
    if (!ok) failures++;
}
static int holds(Handle h, Atom atom, const char *text) {
    long size = 0;
    char *data = 0;
    return atom && QTGetAtomDataPtr(h, atom, &size, &data) == 0 && size == (long)strlen(text) && memcmp(data, text, size) == 0;
}

int main(void) {
    Handle h = 0, other = 0, copy = 0;
    Atom a = 0, b = 0, p = 0, next = 0;
    long id = 0, size = 0;
    short index = 0;
    Type type = 0;
    char text[8] = {0};

    check(QTNewAtomContainer(&h) == 0 && h && GetHandleSize(h) == 32, "new");
    check(QTInsertChild(h, 0, 'abcd', 1000, 1, 5, "first", &a) == 0 && a == 32, "insert");
    static const unsigned char expected[] = {0,0,0,0,0,0,0,0,0,0, 0,0, 0,0,0,45, 's','e','a','n', 0,0,0,1, 0,0, 0,1, 0,0,0,0,
                                             0,0,0,25, 'a','b','c','d', 0,0,3,0xe8, 0,0, 0,0, 0,0,0,0, 'f','i','r','s','t'};
    check(GetHandleSize(h) == sizeof expected && memcmp(*h, expected, sizeof expected) == 0, "bytes");
    check(QTInsertChild(h, 0, 'abcd', 900, 1, 0, 0, &p) == 0 && p == 32, "insert-before");
    check(QTFindChildByIndex(h, 0, 'abcd', 1, &id) == p && id == 900, "by-index");
    a = QTFindChildByID(h, 0, 'abcd', 1000, &index);
    check(holds(h, a, "first") && index == 2, "by-id");
    check(QTInsertChild(h, 0, 'abcd', 900, 0, 0, 0, 0) == -2105 && QTInsertChild(h, 0, 'abcd', 7, 9, 0, 0, 0) == -2104, "errors");
    check(QTInsertChild(h, a, 'word', 1, 0, 0, 0, 0) == -2109, "leaf-stays-leaf");
    check(QTInsertChild(h, p, 'word', 0, 0, 3, "one", 0) == 0 && QTInsertChild(h, p, 'word', 0, 0, 5, "three", 0) == 0 && QTInsertChild(h, p, 'numb', 0, 0, 1, "2", 0) == 0,
          "children");
    b = QTFindChildByIndex(h, p, 'word', 2, &id);
    check(holds(h, b, "three") && id == 2 && QTGetAtomParent(h, b) == p && QTGetAtomParent(h, p) == 0, "nested");
    check(QTCountChildrenOfType(h, p, 'word') == 2 && QTCountChildrenOfType(h, 0, 'abcd') == 2 && QTCountChildrenOfType(h, 0, 'none') == 0, "count");
    check(QTGetNextChildType(h, p, 0) == 'word' && QTGetNextChildType(h, p, 'word') == 'numb' && QTGetNextChildType(h, p, 'numb') == 0, "types");
    check(holds(h, QTFindChildByID(h, 0, 'abcd', 1000, 0), "first"), "sibling-after-growth");
    check(QTSwapAtoms(h, QTFindChildByIndex(h, p, 'word', 1, 0), b) == 0 && holds(h, QTFindChildByID(h, p, 'word', 1, 0), "three") &&
              holds(h, QTFindChildByID(h, p, 'word', 2, 0), "one"), "swap");
    check(QTSetAtomData(h, QTFindChildByID(h, p, 'word', 1, 0), 7, "longer!") == 0 && holds(h, QTFindChildByID(h, p, 'word', 1, 0), "longer!") &&
              holds(h, QTFindChildByID(h, p, 'numb', 1, 0), "2") && QTSetAtomData(h, p, 1, "x") == -2102, "set-data");
    check(QTCopyAtomDataToPtr(h, QTFindChildByID(h, p, 'word', 1, 0), 0, 4, text, &size) == -50 &&
              QTCopyAtomDataToPtr(h, QTFindChildByID(h, p, 'word', 1, 0), 1, 8, text, &size) == 0 && size == 7 && !strcmp(text, "longer!"), "copy-data");

    int seen = 0;
    for (next = 0; QTNextChildAnyType(h, p, next, &next) == 0 && next;) seen++;
    check(seen == 3, "next-child");
    check(QTCopyAtom(h, p, &copy) == 0 && QTCountChildrenOfType(copy, 0, 'abcd') == 1 && holds(copy, QTFindChildByID(copy, QTFindChildByID(copy, 0, 'abcd', 900, 0), 'word', 2, 0), "one"),
          "copy-atom");
    check(QTNewAtomContainer(&other) == 0 && QTInsertChild(other, 0, 'top ', 1, 0, 0, 0, &a) == 0 && QTInsertChildren(other, a, copy) == 0 &&
              QTCountChildrenOfType(other, QTFindChildByIndex(other, QTFindChildByIndex(other, 0, 'top ', 1, 0), 'abcd', 1, 0), 'word') == 2, "insert-children");
    check(QTSetAtomID(h, p, 1000) == -2105 && QTSetAtomID(h, p, 5) == 0 && QTGetAtomTypeAndID(h, p, &type, &id) == 0 && type == 'abcd' && id == 5, "set-id");
    check(QTReplaceAtom(h, QTFindChildByID(h, 0, 'abcd', 1000, 0), h, p) == 0 && QTCountChildrenOfType(h, QTFindChildByID(h, 0, 'abcd', 1000, 0), 'word') == 2, "replace");
    check(QTRemoveAtom(h, QTFindChildByID(h, p, 'word', 1, 0)) == 0 && QTCountChildrenOfType(h, p, 'word') == 1, "remove");
    check(QTRemoveChildren(h, 0) == 0 && GetHandleSize(h) == 32 && QTFindChildByIndex(h, 0, 'abcd', 1, 0) == 0, "remove-children");

    void *one = 0, *two = 0;
    unsigned int temporal[3] = {0x300, 25 << 16, 50}, back[3] = {0};
    check(OpenADefaultComponent('scdi', 'imag', &one) == 0 && OpenADefaultComponent('scdi', 'imag', &two) == 0, "components");
    SCSetInfo(one, 'tprl', temporal);
    check(SCGetSettingsAsAtomContainer(one, &copy) == 0 && SCSetSettingsFromAtomContainer(two, copy) == 0 && SCGetInfo(two, 'tprl', back) == 0 &&
              !memcmp(temporal, back, sizeof back), "settings");
    CloseComponent(one);
    CloseComponent(two);

    Format format = {48000, 'aac ', 0, 0, 0, 0, 1, 0, 0}, got = {0};
    unsigned long bytes = 0, rate = 0;
    check(OpenADefaultComponent('scdi', 'audi', &one) == 0 && OpenADefaultComponent('scdi', 'audi', &two) == 0, "sound-components");
    check(QTSetComponentProperty(one, 'scda', 'osbd', sizeof format, &format) == 0 && QTGetComponentPropertyInfo(one, 'scda', 'osbd', 0, &bytes, 0) == 0 && bytes == 40, "sound-format");
    check(SCGetSettingsAsAtomContainer(one, &copy) == 0 && SCSetSettingsFromAtomContainer(two, copy) == 0 && QTGetComponentProperty(two, 'scda', 'osbd', sizeof got, &got, 0) == 0 &&
              got.type == 'aac ' && got.rate == 48000 && got.channels == 1 && got.frames == 1024, "sound-settings");
    check(QTGetComponentProperty(two, 'scda', 'brat', 4, &rate, 0) == 0 && rate > 0, "bit-rate");
    check(QTGetComponentPropertyInfo(two, 'scda', 'acf#', 0, &bytes, 0) == 0 && bytes >= 8 && QTGetComponentProperty(two, 'scda', 'none', 4, &rate, 0) == -2195, "lists");

    printf(failures ? "atoms FAILED\n" : "atoms passed\n");
    return failures != 0;
}
