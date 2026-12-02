/*
 * nxpbsync - pasteboard sync endpoint for OPENSTEP 4.2.
 *
 * Frame protocol, both directions:
 *   "T <n>\n" followed by n bytes of NEXTSTEP-encoded text.
 * A received frame sets the general pasteboard to that text.
 * When the general pasteboard changes and holds NSStringPboardType,
 * nxpbsync sends the text as a frame. Text that nxpbsync set itself
 * is not sent back (no echo loop).
 *
 * Usage:
 *   nxpbsync [-session PID -user NAME] [-token FILE] MODE
 * MODE:
 *   get                  print the pasteboard text and exit
 *   set                  set the pasteboard from stdin and exit
 *   count                print the pasteboard change count and exit
 *   stdio                sync over stdin/stdout
 *   connect HOST PORT    sync over TCP; reconnect every 5 s
 *   supervise USER HOST PORT
 *                        (root) find USER's Workspace, run "connect" in that
 *                        login, and start it again after logout or failure.
 *                        -d detaches it from the caller (fork and setpgrp).
 *
 * The pasteboard server (pbs) of a desktop login is registered only in
 * that login's Mach subset bootstrap. A process from the guest agent,
 * telnet or ssh cannot see it. With -session PID, nxpbsync (run as root)
 * takes the bootstrap port of task PID (use the user's Workspace), then
 * changes to user NAME before it uses the pasteboard.
 *
 * With -token FILE, nxpbsync reads one line from FILE before it changes
 * user, and sends "K <token>\n" first on every TCP connection.
 *
 * Build: cc -O -o nxpbsync nxpbsync.m -framework AppKit -framework Foundation
 */
#import <AppKit/AppKit.h>
#include <mach/mach.h>
#include <sys/types.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <pwd.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <libc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

#define MAX_FRAME (4 * 1024 * 1024)

extern port_t bootstrap_port;

static char token[256];

static int writeAll(int fd, const char *p, int n)
{
    while (n > 0) {
        int w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += w;
        n -= w;
    }
    return 0;
}

/* Return the pasteboard text as NEXTSTEP bytes, or nil if it has no text. */
static NSData *pasteboardText(NSPasteboard *pb)
{
    NSArray *types = [pb types];
    NSString *s;

    if (types == nil || ![types containsObject:NSStringPboardType])
        return nil;
    s = [pb stringForType:NSStringPboardType];
    if (s == nil)
        return nil;
    return [s dataUsingEncoding:NSNEXTSTEPStringEncoding allowLossyConversion:YES];
}

/* Set the pasteboard text from NEXTSTEP bytes. Return the new change count. */
static int setPasteboardText(NSPasteboard *pb, const char *bytes, int n)
{
    NSData *d = [NSData dataWithBytes:bytes length:n];
    NSString *s = [[[NSString alloc] initWithData:d
                    encoding:NSNEXTSTEPStringEncoding] autorelease];

    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:s forType:NSStringPboardType];
    return [pb changeCount];
}

static int sendFrame(int fd, NSData *d)
{
    char head[32];

    sprintf(head, "T %u\n", (unsigned)[d length]);
    if (writeAll(fd, head, strlen(head)) < 0) return -1;
    return writeAll(fd, [d bytes], [d length]);
}

/*
 * Sync until the peer closes the connection (return 0) or an I/O or
 * protocol error occurs (return 1). Pasteboard errors raise an exception.
 */
static int runSync(NSPasteboard *pb, int intervalMs, int in, int out)
{
    int cap = 65536, len = 0;
    char *buf = malloc(cap);
    int lastCount = [pb changeCount];
    int status = -1;

    while (status < 0) {
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        fd_set rd;
        struct timeval tv;
        int r;

        FD_ZERO(&rd);
        FD_SET(in, &rd);
        tv.tv_sec = intervalMs / 1000;
        tv.tv_usec = (intervalMs % 1000) * 1000;
        r = select(in + 1, &rd, NULL, NULL, &tv);
        if (r < 0 && errno != EINTR) {
            perror("nxpbsync: select");
            status = 1;
        } else if (r > 0) {
            int n;
            if (cap - len < 4096) {
                cap *= 2;
                buf = realloc(buf, cap);
            }
            n = read(in, buf + len, cap - len);
            if (n == 0) {
                status = 0;                 /* peer closed the connection */
            } else if (n < 0) {
                if (errno != EINTR) { perror("nxpbsync: read"); status = 1; }
            } else {
                len += n;
                /* Take every complete frame from the buffer. */
                for (;;) {
                    char *nl = memchr(buf, '\n', len);
                    int size, headLen;
                    if (nl == NULL) break;
                    size = atoi(buf + 2);
                    if (buf[0] != 'T' || buf[1] != ' ' || size < 0 || size > MAX_FRAME) {
                        fprintf(stderr, "nxpbsync: bad frame header\n");
                        status = 1;
                        break;
                    }
                    headLen = (nl - buf) + 1;
                    if (len < headLen + size) {
                        if (cap < headLen + size + 1) {
                            cap = headLen + size + 1;
                            buf = realloc(buf, cap);
                        }
                        break;
                    }
                    lastCount = setPasteboardText(pb, buf + headLen, size);
                    memmove(buf, buf + headLen + size, len - headLen - size);
                    len -= headLen + size;
                }
            }
        } else {
            int c = [pb changeCount];
            if (c != lastCount) {
                NSData *d;
                lastCount = c;
                d = pasteboardText(pb);
                if (d != nil && sendFrame(out, d) < 0) status = 0;
            }
        }
        [pool release];
    }
    free(buf);
    return status;
}

static int connectTo(const char *host, int port)
{
    struct sockaddr_in sin;
    struct hostent *he;
    int fd;

    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    sin.sin_addr.s_addr = inet_addr(host);
    if (sin.sin_addr.s_addr == (unsigned long)-1) {
        he = gethostbyname(host);
        if (he == NULL) return -1;
        memcpy(&sin.sin_addr, he->h_addr, sizeof(sin.sin_addr));
    }
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&sin, sizeof(sin)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int runConnect(NSPasteboard *pb, const char *host, int port)
{
    signal(SIGPIPE, SIG_IGN);
    for (;;) {
        int fd = connectTo(host, port);
        if (fd >= 0) {
            char hello[300];
            sprintf(hello, "K %s\n", token);
            if (writeAll(fd, hello, strlen(hello)) == 0) {
                fprintf(stderr, "nxpbsync: connected to %s:%d\n", host, port);
                runSync(pb, 1000, fd, fd);
                fprintf(stderr, "nxpbsync: disconnected\n");
            }
            close(fd);
        }
        sleep(5);
    }
}

/* Take the bootstrap port of task PID, then become user NAME. */
static int joinSession(int pid, const char *user)
{
    task_t task;
    port_t port;
    struct passwd *pw = getpwnam(user);

    if (pw == NULL) {
        fprintf(stderr, "nxpbsync: no user %s\n", user);
        return -1;
    }
    if (task_by_unix_pid(task_self(), pid, &task) != KERN_SUCCESS) {
        fprintf(stderr, "nxpbsync: task_by_unix_pid(%d) failed (need root)\n", pid);
        return -1;
    }
    if (task_get_bootstrap_port(task, &port) != KERN_SUCCESS) {
        fprintf(stderr, "nxpbsync: cannot get bootstrap port of %d\n", pid);
        return -1;
    }
    if (task_set_bootstrap_port(task_self(), port) != KERN_SUCCESS) {
        fprintf(stderr, "nxpbsync: cannot set bootstrap port\n");
        return -1;
    }
    bootstrap_port = port;
    if (setgid(pw->pw_gid) < 0 || setuid(pw->pw_uid) < 0) {
        perror("nxpbsync: setuid");
        return -1;
    }
    return 0;
}

static void readToken(const char *path)
{
    FILE *f = fopen(path, "r");
    char *nl;

    if (f == NULL) { perror(path); exit(1); }
    if (fgets(token, sizeof(token), f) == NULL) token[0] = 0;
    fclose(f);
    nl = strchr(token, '\n');
    if (nl) *nl = 0;
}

static void usage(void)
{
    fprintf(stderr, "usage: nxpbsync [-session PID -user NAME] [-token FILE] "
            "get|set|count|stdio|connect HOST PORT\n"
            "       nxpbsync [-token FILE] [-d] supervise USER HOST PORT\n");
    exit(64);
}

/* Return the pid of USER's Workspace, or 0 if USER has no desktop login. */
static int findWorkspace(const char *user)
{
    FILE *p = popen("/bin/ps -axu", "r");
    char line[1024], name[64];
    int pid, found = 0;

    if (p == NULL) return 0;
    while (fgets(line, sizeof(line), p) != NULL) {
        int n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == ' ')) line[--n] = 0;
        if (sscanf(line, "%63s %d", name, &pid) != 2) continue;
        if (strcmp(name, user) != 0) continue;
        if (n >= 10 && strcmp(line + n - 10, "/Workspace") == 0) found = pid;
    }
    pclose(p);
    return found;
}

/* Sync with USER's desktop login; restart after logout or failure. Root only. */
static int runSupervise(const char *user, const char *host, int port)
{
    for (;;) {
        int pid = findWorkspace(user);
        if (pid > 0) {
            int child = fork();
            if (child == 0) {
                NSAutoreleasePool *pool;
                if (joinSession(pid, user) < 0) _exit(1);
                pool = [[NSAutoreleasePool alloc] init];
                NS_DURING
                    runConnect([NSPasteboard generalPasteboard], host, port);
                NS_HANDLER
                    fprintf(stderr, "nxpbsync: %s: %s\n", [[localException name] cString],
                            [[localException reason] cString]);
                NS_ENDHANDLER
                _exit(2);
            }
            if (child > 0) {
                union wait st;
                fprintf(stderr, "nxpbsync: session of %s (Workspace %d), child %d\n",
                        user, pid, child);
                while (wait4(child, &st, 0, NULL) < 0 && errno == EINTR) ;
            }
        }
        sleep(5);
    }
}

int main(int argc, char **argv)
{
    NSAutoreleasePool *pool;
    NSPasteboard *pb;
    int status = 0, i = 1, pid = 0, daemonize = 0;
    const char *user = NULL, *mode;

    while (i < argc && argv[i][0] == '-') {
        if (strcmp(argv[i], "-d") == 0) daemonize = 1;
        else if (strcmp(argv[i], "-session") == 0 && i + 1 < argc) pid = atoi(argv[++i]);
        else if (strcmp(argv[i], "-user") == 0 && i + 1 < argc) user = argv[++i];
        else if (strcmp(argv[i], "-token") == 0 && i + 1 < argc) readToken(argv[++i]);
        else usage();
        i++;
    }
    if (i >= argc) usage();
    mode = argv[i];
    if (strcmp(mode, "supervise") == 0) {
        if (i + 3 >= argc) usage();
        if (daemonize) {
            /* Leave the caller's session, so the guest agent cannot kill us. */
            if (fork() != 0) exit(0);
            setpgrp(0, getpid());   /* OPENSTEP libc has no setsid() */
            {
                int t = open("/dev/tty", O_RDWR);
                if (t >= 0) { ioctl(t, TIOCNOTTY, 0); close(t); }
            }
            if (fork() != 0) exit(0);
            chdir("/");
        }
        signal(SIGPIPE, SIG_IGN);
        return runSupervise(argv[i + 1], argv[i + 2], atoi(argv[i + 3]));
    }
    if (pid > 0) {
        if (user == NULL) usage();
        if (joinSession(pid, user) < 0) exit(1);
    }

    pool = [[NSAutoreleasePool alloc] init];
    NS_DURING
        pb = [NSPasteboard generalPasteboard];
        if (strcmp(mode, "get") == 0) {
            NSData *d = pasteboardText(pb);
            if (d != nil) writeAll(1, [d bytes], [d length]);
        } else if (strcmp(mode, "set") == 0) {
            NSData *d = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
            setPasteboardText(pb, [d bytes], [d length]);
        } else if (strcmp(mode, "count") == 0) {
            printf("%d\n", [pb changeCount]);
        } else if (strcmp(mode, "stdio") == 0) {
            status = runSync(pb, 1000, 0, 1);
        } else if (strcmp(mode, "connect") == 0 && i + 2 < argc) {
            status = runConnect(pb, argv[i + 1], atoi(argv[i + 2]));
        } else {
            usage();
        }
    NS_HANDLER
        fprintf(stderr, "nxpbsync: %s: %s\n", [[localException name] cString],
                [[localException reason] cString]);
        status = 2;
    NS_ENDHANDLER
    [pool release];
    exit(status);
    return status;
}
