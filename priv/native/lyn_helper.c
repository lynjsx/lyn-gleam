/*
 * What Lyn Studio needs of the system and Erlang doesn't have: locks on files, and Linux's sandbox for the demos of its
 * Online Explorer. Shared in large part with lyn-erlang.
 *
 * lyn_native_ffi compiles it once, when a development server needs it, as the SQLite driver:
 *
 *   cc -O2 -o lyn_helper lyn_helper.c
 *
 * Without it (no C compiler) an app runs as always. Studio then doesn't know the last runs of scheduled tasks, and shows
 * no demos on Linux.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static int write_byte(int fd, char c) {
    ssize_t n;
    do n = write(fd, &c, 1); while (n < 0 && errno == EINTR);
    return n == 1 ? 0 : -1;
}

/* 1, or 0 at the end */
static int read_byte(int fd) {
    char c;
    ssize_t n;
    do n = read(fd, &c, 1); while (n < 0 && errno == EINTR);
    return n == 1;
}

/*
 * Locks on files for lyn/activity, which Erlang has none of. The system gives a lock back when the process that holds
 * it is gone, whatever ended it; this program ends when Erlang closes its standard input, or is gone itself.
 *
 *   --lock FILE MS   makes FILE (0600) when it isn't there and locks it, waiting at most MS milliseconds
 *   --mark FILE      makes FILE, which mustn't be there, locks it and writes a byte: an empty one isn't locked yet
 *                    Both answer `1` (locked) or `0`, and hold the lock until they are sent a byte (answer: `2`)
 *   --held FILE...   one letter for each: `h` somebody holds it, `d` nobody does any more, `n` not locked yet, `g` gone
 */
static int answer(char c) {
    return write_byte(STDOUT_FILENO, c) == 0 ? 0 : 1;
}

static int hold(const char *file, int mark, long wait_ms) {
    int fd = open(file, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (mark ? O_EXCL : 0), 0600);
    if (fd < 0) return answer('0');
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        /* (by the clock: on a busy computer a nap takes longer than it says) */
        clock_gettime(CLOCK_MONOTONIC, &now);
        if ((now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000 >= wait_ms) return answer('0');
        struct timespec pause = {0, 5000000};
        nanosleep(&pause, NULL);
    }
    if (mark && write_byte(fd, '1') != 0) return answer('0');
    if (answer('1') != 0) return 1;
    if (!read_byte(STDIN_FILENO)) return 0;
    close(fd);
    return answer('2');
}

static char held(const char *file) {
    struct stat st;
    int fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 'g';
    char state = 'h';
    if (flock(fd, LOCK_SH | LOCK_NB) == 0) {
        state = 'g';
        /* (the file may have been taken away between opening and locking it) */
        if (fstat(fd, &st) == 0 && st.st_nlink > 0) state = st.st_size > 0 ? 'd' : 'n';
    }
    close(fd);
    return state;
}

/*
 * Linux's sandbox for a demo of Lyn Studio's Online Explorer (lyn/sandbox; macOS has sandbox-exec for that):
 *
 *   --confined PATH... -x PROGRAM... -- PROGRAM ARGUMENT...
 *
 * starts PROGRAM so that it, and all it starts, reads only what is below the PATHs, starts only the PROGRAMs, and
 * writes no file (Landlock, Linux 5.13 or newer); and makes no connection of any kind, changes no file's mode or owner,
 * and has no say over other programs (a filter of system calls). There is no way back out of either. Where the system
 * can't do that, nothing is started: exit code CANT_CONFINE, and why.
 */
#define CANT_CONFINE 77

#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))
#include <elf.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

/* (newer than some systems' headers; these have one number everywhere) */
enum { PIDFD_SEND_SIGNAL = 424, IO_URING_SETUP, IO_URING_ENTER, IO_URING_REGISTER, PIDFD_OPEN = 434, OPENAT2 = 437, PIDFD_GETFD,
       LANDLOCK_CREATE_RULESET = 444, LANDLOCK_ADD_RULE, LANDLOCK_RESTRICT_SELF, FCHMODAT2 = 452 };
enum { MAY_EXECUTE = 1 << 0, MAY_WRITE = 1 << 1, MAY_READ = 1 << 2, MAY_LIST = 1 << 3, FIRST_VERSION = (1 << 13) - 1, TRUNCATE = 1 << 14 };
struct handled { uint64_t access; };
struct beneath { uint64_t allowed; int32_t parent; } __attribute__((packed));

/* What isn't there needs no rule */
static int allow(int set, const char *path, uint64_t rights) {
    struct stat st;
    struct beneath one = {rights, open(path, O_PATH | O_CLOEXEC)};
    if (one.parent < 0) return 0;
    if (fstat(one.parent, &st) == 0 && S_ISDIR(st.st_mode)) one.allowed |= MAY_LIST;
    long failed = syscall(LANDLOCK_ADD_RULE, set, 1, &one, 0);
    close(one.parent);
    return failed ? -1 : 0;
}

/* The program and what the system loads it with (ld-linux.so, or musl's) */
static int allow_program(int set, const char *path) {
    Elf64_Ehdr head;
    int fd = open(path, O_RDONLY | O_CLOEXEC), failed = allow(set, path, MAY_READ | MAY_EXECUTE);
    if (fd < 0) return -1;
    if (pread(fd, &head, sizeof(head), 0) == (ssize_t)sizeof(head) && memcmp(head.e_ident, ELFMAG, SELFMAG) == 0) {
        for (int i = 0; i < head.e_phnum; i++) {
            Elf64_Phdr part;
            char loader[4096] = {0};
            if (pread(fd, &part, sizeof(part), (off_t)(head.e_phoff + (uint64_t)i * head.e_phentsize)) != (ssize_t)sizeof(part)) break;
            if (part.p_type != PT_INTERP || part.p_filesz >= sizeof(loader)) continue;
            if (pread(fd, loader, part.p_filesz, (off_t)part.p_offset) == (ssize_t)part.p_filesz)
                failed |= allow(set, loader, MAY_READ | MAY_EXECUTE);
        }
    }
    close(fd);
    return failed;
}

/* System calls that a page needs none of: connections (io_uring makes them too), files' modes and owners (Landlock
 * doesn't look at those), code in memory that is loaded like a file, other programs, and the system itself */
static const int REFUSED[] = {
    SYS_socket, IO_URING_SETUP, IO_URING_ENTER, IO_URING_REGISTER,
    SYS_fchmod, SYS_fchmodat, SYS_fchown, SYS_fchownat, SYS_utimensat, SYS_truncate, SYS_ftruncate,
    SYS_setxattr, SYS_lsetxattr, SYS_fsetxattr, SYS_removexattr, SYS_lremovexattr, SYS_fremovexattr,
    SYS_memfd_create, OPENAT2, SYS_name_to_handle_at, SYS_open_by_handle_at,
    SYS_kill, SYS_tkill, SYS_rt_sigqueueinfo, SYS_rt_tgsigqueueinfo, PIDFD_OPEN, PIDFD_SEND_SIGNAL, PIDFD_GETFD,
    SYS_ptrace, SYS_process_vm_readv, SYS_process_vm_writev, SYS_unshare, SYS_setns, SYS_mount, SYS_umount2, SYS_pivot_root, SYS_chroot,
    SYS_bpf, SYS_perf_event_open, SYS_userfaultfd, SYS_add_key, SYS_request_key, SYS_keyctl, SYS_shmget, SYS_msgget, SYS_semget,
    FCHMODAT2,
#if defined(__x86_64__)
    SYS_chmod, SYS_chown, SYS_lchown, SYS_utime, SYS_utimes, SYS_futimesat, SYS_creat,
#endif
};

/* What fcntl does to other programs: a file can be told to signal one of them. The rest of it is needed. */
#define SET_OWNER 8
#define SET_SIGNAL 10
#define SET_OWNER_EX 15

static int refuse_calls(void) {
    struct sock_filter rules[sizeof(REFUSED) / sizeof(*REFUSED) + 32];
    unsigned short n = 0;
#if defined(__x86_64__)
    const uint32_t here = AUDIT_ARCH_X86_64;
#else
    const uint32_t here = AUDIT_ARCH_AARCH64;
#endif
#define RULE(code, k, yes, no) rules[n++] = (struct sock_filter)BPF_JUMP((code), (uint32_t)(k), (yes), (no))
    const uint8_t left = (uint8_t)(sizeof(REFUSED) / sizeof(*REFUSED));
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, here, 1, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SYS_fcntl, 0, 6);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[1]), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_OWNER, 3, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_SIGNAL, 2, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SET_OWNER_EX, 1, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    /* A signal to a thread of its own (abort, Erlang's schedulers), and to nobody else's. (The program keeps this one's
     * number, as nothing forks between here and it.) */
    RULE(BPF_JMP | BPF_JEQ | BPF_K, SYS_tgkill, 0, 4);
    RULE(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0]), 0, 0);
    RULE(BPF_JMP | BPF_JEQ | BPF_K, getpid(), 0, 1);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
    /* (the same calls under other numbers: x32) */
    RULE(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, left + 1, 0);
    for (uint8_t i = 0; i < left; i++) RULE(BPF_JMP | BPF_JEQ | BPF_K, REFUSED[i], left - i, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ALLOW, 0, 0);
    RULE(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM, 0, 0);
#undef RULE
    struct sock_fprog all = {.len = n, .filter = rules};
    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &all);
}

static const char *confine(int argc, char **argv, int *program) {
    static char why[256];
    long version = syscall(LANDLOCK_CREATE_RULESET, NULL, 0, 1);
    if (version < 1) return "this Linux has no Landlock (it needs 5.13 or newer, with Landlock turned on)";
    struct handled all = {FIRST_VERSION | (version >= 3 ? TRUNCATE : 0)};
    int set = (int)syscall(LANDLOCK_CREATE_RULESET, &all, sizeof(all), 0), failed = set < 0, programs = 0, i = 2;
    for (; i < argc && strcmp(argv[i], "--") != 0; i++) {
        if (strcmp(argv[i], "-x") == 0) programs = 1;
        else failed |= programs ? allow_program(set, argv[i]) : allow(set, argv[i], MAY_READ);
    }
    *program = i + 1;
    failed |= allow(set, "/dev/null", MAY_READ | MAY_WRITE);
    if (failed || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(LANDLOCK_RESTRICT_SELF, set, 0) != 0 || refuse_calls() != 0) {
        snprintf(why, sizeof(why), "Linux says: %s", strerror(errno));
        return why;
    }
    close(set);
    return NULL;
}
#else
static const char *confine(int argc, char **argv, int *program) {
    (void)argc; (void)argv; (void)program;
    return "Lyn knows no way to do that on this system";
}
#endif

static int confined(int argc, char **argv) {
    int program = argc;
    const char *why = confine(argc, argv, &program);
    if (!why && program < argc) {
        execv(argv[program], argv + program);
        why = strerror(errno);
    }
    fprintf(stderr, "Lyn doesn't run this demo, because it can't keep it from your files and the network: %s\n", why ? why : "no program");
    return CANT_CONFINE;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--confined") == 0) return confined(argc, argv);
    if (argc == 4 && strcmp(argv[1], "--lock") == 0) return hold(argv[2], 0, strtol(argv[3], NULL, 10));
    if (argc == 3 && strcmp(argv[1], "--mark") == 0) return hold(argv[2], 1, 500);
    if (argc > 1 && strcmp(argv[1], "--held") == 0) {
        for (int i = 2; i < argc; i++) if (answer(held(argv[i])) != 0) return 1;
        return 0;
    }
    fprintf(stderr, "lyn_helper --lock FILE MS | --mark FILE | --held FILE... | --confined PATH... -x PROGRAM... -- PROGRAM ARGUMENT...\n");
    return 2;
}
