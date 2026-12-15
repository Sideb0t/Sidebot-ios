//
//  ISHKernel.m
//  SideBot
//
//  A small host surface over the iSH-ARM64 kernel (OpenMinis/ish-arm64, branch feature-arm64).
//
//  It boots the Alpine fakefs root the way iSH's own `main.c` does — mount_root(fakefs, root/data),
//  become_first_process(), the device nodes, /proc and /dev/pts — and then runs each command as a
//  child of PID 1 with pipes for stdout/stderr, which is what ISHShellExecutor does in nanoMuse.
//  Nothing here is simulated: if the kernel is not linked, the class does not exist and SideBot says so.
//

#import "ISHKernel.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "debug.h"
#include "misc.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/init.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "fs/dev.h"
#include "fs/fd.h"
#include "fs/devices.h"
#include "fs/path.h"
#include "fs/real.h"

// The kernel calls exit_hook from under pids_lock, so the hook only records into this fixed
// table — no allocation, no ObjC — and the waiting thread reads it back afterwards.
#define SB_EXIT_SLOTS 128

struct sb_exit_record {
    volatile int pid;
    volatile int code;
};

static struct sb_exit_record g_exits[SB_EXIT_SLOTS];
static pthread_mutex_t g_exit_lock = PTHREAD_MUTEX_INITIALIZER;

static void sb_exit_hook(struct task *task, int code) {
    if (task == NULL) return;
    pthread_mutex_lock(&g_exit_lock);
    int slot = -1;
    for (int i = 0; i < SB_EXIT_SLOTS; i++) {
        if (g_exits[i].pid == task->pid) { slot = i; break; }
        if (g_exits[i].pid == 0 && slot < 0) slot = i;
    }
    if (slot >= 0) {
        g_exits[slot].pid = task->pid;
        g_exits[slot].code = code;
    }
    pthread_mutex_unlock(&g_exit_lock);
}

static int sb_take_exit_code(int pid, int *code) {
    int found = 0;
    pthread_mutex_lock(&g_exit_lock);
    for (int i = 0; i < SB_EXIT_SLOTS; i++) {
        if (g_exits[i].pid == pid) {
            *code = g_exits[i].code;
            g_exits[i].pid = 0;
            g_exits[i].code = 0;
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&g_exit_lock);
    return found;
}

// Defined in fs/fake.c; declared here so the bridge does not need iSH's internal-only header.
extern const struct fs_ops fakefs;

@interface ISHKernel ()
@property (nonatomic, readwrite) BOOL isBooted;
@property (nonatomic, copy) NSString *rootPath;
@property (nonatomic, strong) dispatch_queue_t shellQueue;
@property (nonatomic, strong) NSError *lastError;
@end

@implementation ISHKernel

+ (ISHKernel *)shared {
    static ISHKernel *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[ISHKernel alloc] init]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _shellQueue = dispatch_queue_create("com.sidebot.ish.shell", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (NSError *)errorWith:(NSString *)message code:(int)code {
    return [NSError errorWithDomain:@"SideBot.iSH" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

#pragma mark - Boot

- (int)bootWithRootPath:(NSString *)rootPath {
    if (self.isBooted) return 0;

    NSString *dataPath = [rootPath stringByAppendingPathComponent:@"data"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:dataPath]) {
        self.lastError = [self errorWith:[NSString stringWithFormat:@"no fakefs data at %@", dataPath] code:-2];
        return -2;
    }

    int err = mount_root(&fakefs, dataPath.fileSystemRepresentation);
    if (err < 0) {
        self.lastError = [self errorWith:[NSString stringWithFormat:@"mount_root failed: %d", err] code:err];
        return err;
    }

    err = become_first_process();
    if (err < 0) {
        self.lastError = [self errorWith:[NSString stringWithFormat:@"become_first_process failed: %d", err] code:err];
        return err;
    }
    current->thread = pthread_self();

    #define SB_MKNOD(path, mode, major, minor) \
        generic_mknodat(AT_PWD, path, (mode), dev_make((major), (minor)))
    SB_MKNOD("/dev/null", S_IFCHR | 0666, MEM_MAJOR, DEV_NULL_MINOR);
    SB_MKNOD("/dev/zero", S_IFCHR | 0666, MEM_MAJOR, DEV_ZERO_MINOR);
    SB_MKNOD("/dev/full", S_IFCHR | 0666, MEM_MAJOR, DEV_FULL_MINOR);
    SB_MKNOD("/dev/random", S_IFCHR | 0666, MEM_MAJOR, DEV_RANDOM_MINOR);
    SB_MKNOD("/dev/urandom", S_IFCHR | 0666, MEM_MAJOR, DEV_URANDOM_MINOR);
    SB_MKNOD("/dev/tty", S_IFCHR | 0666, TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR);
    SB_MKNOD("/dev/ptmx", S_IFCHR | 0666, TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR);
    #undef SB_MKNOD

    do_mount(&procfs, "proc", "/proc", "", 0);
    do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);

    exit_hook = sb_exit_hook;
    self.rootPath = rootPath;
    self.isBooted = YES;
    NSLog(@"ISHKernel: booted Alpine fakefs at %@", dataPath);
    return 0;
}

#pragma mark - Running commands

- (void)executeCommandAndWait:(NSString *)command
                      timeout:(NSTimeInterval)timeout
                   completion:(SBKernelCompletion)completion {
    if (!self.isBooted) {
        if (completion) {
            completion(nil, [self errorWith:@"iSH kernel is not booted" code:-1]);
        }
        return;
    }
    NSString *copy = [command copy];
    dispatch_async(self.shellQueue, ^{
        [self runOnShellQueue:copy timeout:timeout completion:completion];
    });
}

- (void)runOnShellQueue:(NSString *)command
                timeout:(NSTimeInterval)timeout
             completion:(SBKernelCompletion)completion {
    int outPipe[2] = {-1, -1};
    int errPipe[2] = {-1, -1};
    if (pipe(outPipe) < 0 || pipe(errPipe) < 0) {
        if (completion) completion(nil, [self errorWith:@"pipe() failed" code:-3]);
        if (outPipe[0] >= 0) { close(outPipe[0]); close(outPipe[1]); }
        return;
    }
    fcntl(outPipe[0], F_SETFL, O_NONBLOCK);
    fcntl(errPipe[0], F_SETFL, O_NONBLOCK);

    struct task *saved = current;
    int err = become_new_init_child();
    if (err < 0) {
        current = saved;
        close(outPipe[0]); close(outPipe[1]);
        close(errPipe[0]); close(errPipe[1]);
        if (completion) completion(nil, [self errorWith:[NSString stringWithFormat:@"become_new_init_child: %d", err] code:err]);
        return;
    }
    struct task *task = current;

    // stdin: /dev/null
    struct fd *inFD = adhoc_fd_create(&realfs_fdops);
    if (inFD) {
        inFD->real_fd = open("/dev/null", O_RDONLY);
        task->files->files[0] = inFD;
    }
    struct fd *outFD = adhoc_fd_create(&realfs_fdops);
    if (outFD) {
        outFD->real_fd = dup(outPipe[1]);
        task->files->files[1] = outFD;
    }
    struct fd *errFD = adhoc_fd_create(&realfs_fdops);
    if (errFD) {
        errFD->real_fd = dup(errPipe[1]);
        task->files->files[2] = errFD;
    }
    close(outPipe[1]); outPipe[1] = -1;
    close(errPipe[1]); errPipe[1] = -1;

    // /bin/sh -c "<command>", NUL-separated argv.
    char argv[32768];
    size_t pos = 0;
    NSArray<NSString *> *parts = @[@"/bin/sh", @"-c", command];
    for (NSString *part in parts) {
        const char *utf8 = part.UTF8String;
        size_t len = strlen(utf8) + 1;
        if (pos + len >= sizeof(argv)) {
            current = saved;
            close(outPipe[0]); close(errPipe[0]);
            if (completion) completion(nil, [self errorWith:@"command too long" code:-4]);
            return;
        }
        memcpy(argv + pos, utf8, len);
        pos += len;
    }
    argv[pos] = '\0';

    char envp[4096];
    size_t epos = 0;
    #define SB_ENV(s) do { \
        const char *v = (s); size_t l = strlen(v) + 1; \
        if (epos + l < sizeof(envp) - 2) { memcpy(envp + epos, v, l); epos += l; } \
    } while (0)
    SB_ENV("TERM=xterm-256color");
    SB_ENV("HOME=/root");
    SB_ENV("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    SB_ENV("LANG=C.UTF-8");
    SB_ENV("CHARSET=UTF-8");
    SB_ENV("PYTHONMALLOC=malloc");
    SB_ENV("PYTHONDONTWRITEBYTECODE=1");
    #undef SB_ENV
    envp[epos] = '\0';

    err = do_execve("/bin/sh", 3, argv, envp);
    if (err < 0) {
        current = saved;
        close(outPipe[0]); close(errPipe[0]);
        if (completion) completion(nil, [self errorWith:[NSString stringWithFormat:@"/bin/sh: %d", err] code:err]);
        return;
    }

    int pid = task->pid;
    task_start(task);
    current = saved;

    NSMutableData *outData = [NSMutableData data];
    NSMutableData *errData = [NSMutableData data];
    NSDate *deadline = timeout > 0 ? [NSDate dateWithTimeIntervalSinceNow:timeout] : nil;
    BOOL outDone = NO, errDone = NO;
    BOOL killed = NO;
    int exitCode = 0;
    BOOL haveExit = NO;

    char buffer[8192];
    while (!(outDone && errDone)) {
        if (deadline && !killed && [deadline timeIntervalSinceNow] <= 0) {
            killed = YES;
            lock(&pids_lock);
            struct task *victim = pid_get_task((dword_t) pid);
            if (victim) send_signal(victim, SIGKILL_, SIGINFO_NIL);
            unlock(&pids_lock);
        }

        struct pollfd fds[2];
        int count = 0;
        if (!outDone) { fds[count].fd = outPipe[0]; fds[count].events = POLLIN; fds[count].revents = 0; count++; }
        if (!errDone) { fds[count].fd = errPipe[0]; fds[count].events = POLLIN; fds[count].revents = 0; count++; }
        int ready = poll(fds, (nfds_t) count, 100);
        if (ready > 0) {
            for (int i = 0; i < count; i++) {
                if (fds[i].revents == 0) continue;
                ssize_t n = read(fds[i].fd, buffer, sizeof(buffer));
                if (n > 0) {
                    NSMutableData *target = (fds[i].fd == outPipe[0]) ? outData : errData;
                    [target appendBytes:buffer length:(NSUInteger) n];
                } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
                    if (fds[i].fd == outPipe[0]) outDone = YES; else errDone = YES;
                }
            }
        }
        if (killed && [deadline timeIntervalSinceNow] < -2.0) break;
    }
    close(outPipe[0]);
    close(errPipe[0]);

    // Give the exit hook a moment: it runs on the exiting task's thread.
    for (int i = 0; i < 40 && !haveExit; i++) {
        haveExit = sb_take_exit_code(pid, &exitCode) != 0;
        if (!haveExit) usleep(25 * 1000);
    }

    NSString *out = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:outData encoding:NSISOLatin1StringEncoding] ?: @"";
    NSString *errText = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] ?: @"";
    NSString *combined = out;
    if (errText.length > 0) {
        combined = out.length > 0 ? [out stringByAppendingFormat:@"\n%@", errText] : errText;
    }

    NSError *error = nil;
    if (killed) {
        error = [self errorWith:[NSString stringWithFormat:@"timeout after %.0fs", timeout] code:-5];
    } else if (haveExit && exitCode != 0) {
        int status = (exitCode >> 8) & 0xff;
        if (status == 0) status = exitCode & 0x7f;
        error = [self errorWith:[NSString stringWithFormat:@"exit %d", status] code:status];
    }
    if (completion) completion(combined, error);
}

- (void)sendInputString:(NSString *)input { (void) input; }
- (void)setTerminalSize:(int)columns rows:(int)rows { (void) columns; (void) rows; }

#pragma mark - Host directories

- (int)bindMountPath:(NSString *)linuxPath toHostPath:(NSString *)hostPath {
    // Not wired into this bridge: the Files pane reads and writes the same host paths directly.
    (void) linuxPath; (void) hostPath;
    return -1;
}

@end
