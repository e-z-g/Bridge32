// shm_open, shared file mappings, socketpair and descriptor passing over sendmsg and recvmsg (what Cider's Wine and
// its wineserver use): a write through one mapping of a shared memory object shows in another, and the object's
// descriptor, sent across a socket pair, maps the same memory again. Then a shell started as LiveCode starts one, its pipes put at 0,
// 1 and 2 with close and dup: its output arrives, the pipe ends, and a variable the child changed is as it was in the parent.
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

static int fail(const char *what) {
    printf("ipc failed: %s\n", what);
    return 1;
}

static int processes = 0;

static int shell(void) {
    int to[2], from[2];
    if (pipe(to) != 0 || pipe(from) != 0) return fail("pipe");
    pid_t pid = fork();
    processes++;
    if (pid < 0) return fail("fork");
    if (pid == 0) {
        close(to[1]);
        close(0);
        if (dup(to[0]) != 0) _exit(2);
        close(to[0]);
        close(from[0]);
        close(1);
        if (dup(from[1]) != 1) _exit(3);
        close(2);
        if (dup(from[1]) != 2) _exit(4);
        close(from[1]);
        execl("/bin/sh", "/bin/sh", "-s", NULL);
        _exit(5);
    }
    if (processes != 1) return fail("the parent sees the child's change of a variable");
    close(to[0]);
    close(from[1]);
    const char command[] = "echo one; echo two >&2\n";
    if (write(to[1], command, sizeof command - 1) != (ssize_t)sizeof command - 1) return fail("write to the shell");
    close(to[1]);
    char text[64] = "";
    size_t length = 0;
    for (ssize_t n; length < sizeof text - 1 && (n = read(from[0], text + length, sizeof text - 1 - length)) > 0;) length += (size_t)n;
    close(from[0]);
    int status = -1;
    if (waitpid(pid, &status, 0) != pid || status != 0) return fail("waitpid");
    if (strcmp(text, "one\ntwo\n") != 0) return fail("the shell's output");
    return 0;
}

int main(void) {
    char name[64];
    snprintf(name, sizeof name, "/b32ipc.%d", (int)getpid());
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return fail("shm_open");
    shm_unlink(name);
    if (ftruncate(fd, 0x10000) != 0) return fail("ftruncate");
    char *a = mmap(0, 0x10000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    char *b = mmap(0, 0x10000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (a == MAP_FAILED || b == MAP_FAILED || a == b) return fail("mmap");
    strcpy(a + 0x8000, "shared");
    if (strcmp(b + 0x8000, "shared") != 0) return fail("a write through one mapping isn't in the other");

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return fail("socketpair");
    char byte = 'x';
    struct iovec iov = {&byte, 1};
    union { struct cmsghdr h; char space[CMSG_SPACE(sizeof(int))]; } control;
    memset(&control, 0, sizeof control);
    struct msghdr out = {0};
    out.msg_iov = &iov;
    out.msg_iovlen = 1;
    out.msg_control = &control;
    out.msg_controllen = CMSG_SPACE(sizeof(int));
    struct cmsghdr *h = CMSG_FIRSTHDR(&out);
    h->cmsg_level = SOL_SOCKET;
    h->cmsg_type = SCM_RIGHTS;
    h->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(h), &fd, sizeof fd);
    if (sendmsg(sv[0], &out, 0) != 1) return fail("sendmsg");

    char got = 0;
    struct iovec in_iov = {&got, 1};
    union { struct cmsghdr h; char space[CMSG_SPACE(sizeof(int))]; } in_control;
    memset(&in_control, 0, sizeof in_control);
    struct msghdr in = {0};
    in.msg_iov = &in_iov;
    in.msg_iovlen = 1;
    in.msg_control = &in_control;
    in.msg_controllen = sizeof in_control;
    if (recvmsg(sv[1], &in, 0) != 1 || got != 'x') return fail("recvmsg");
    struct cmsghdr *r = CMSG_FIRSTHDR(&in);
    if (!r || r->cmsg_type != SCM_RIGHTS) return fail("no descriptor received");
    int passed;
    memcpy(&passed, CMSG_DATA(r), sizeof passed);
    if (passed == fd) return fail("the descriptor wasn't a new one");
    char *c = mmap(0, 0x10000, PROT_READ | PROT_WRITE, MAP_SHARED, passed, 0);
    if (c == MAP_FAILED || strcmp(c + 0x8000, "shared") != 0) return fail("the passed descriptor maps other memory");
    strcpy(c + 0x100, "back");
    if (strcmp(a + 0x100, "back") != 0) return fail("a write through the passed descriptor isn't seen");
    munmap(a, 0x10000);
    munmap(b, 0x10000);
    munmap(c, 0x10000);
    if (shell()) return 1;
    printf("ipc passed\n");
    return 0;
}
