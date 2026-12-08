/*
 * cym - Cymira OS message/port layer.
 *
 * One small static binary with several personalities of its own:
 *
 *   cym agent [-v PORT] [-t PORT]     run inside a guest personality; executes
 *                                     requests arriving over vsock and/or TCP.
 *   cym portd [-v PORT] [-u PATH] [-t PORT]
 *                                     run in the nucleus; the port broker. Clients
 *                                     anywhere (nucleus or guests) connect here and
 *                                     name a personality; portd relays the session.
 *   cym exec NAME [--] CMD [ARGS...]  run CMD inside personality NAME, relaying
 *                                     stdio, tty, signals and exit status.
 *   cym which CMD                     print the personality that provides CMD.
 *   cym ls                            list registered personalities.
 *   <anything else>                   trampoline: when invoked via a symlink
 *                                     named e.g. "pkg", look up the route for
 *                                     "pkg" and exec it in its personality.
 *                                     A GUI route ($CYMIRA_RUN/gui/CMD) run
 *                                     with a screen goes to the local GUI
 *                                     handler instead (see gui_handoff).
 *
 * The registry is the filesystem (Mach's name server, minimally):
 *   $CYMIRA_RUN/personalities/NAME/addr   "vsock:CID:PORT" or "tcp:HOST:PORT"
 *   $CYMIRA_RUN/routes/CMD                personality NAME providing CMD
 * CYMIRA_RUN defaults to /run/cymira.
 *
 * Clients reach portd at $CYMIRA_PORTD, else unix:$CYMIRA_RUN/portd.sock if it
 * exists, else vsock:2:5554 (the nucleus as seen from a guest).
 * CYMIRA_DIRECT=ADDR skips portd and talks to the agent at ADDR (cymd's
 * readiness probe uses it).
 *
 * On-demand personalities (a file $CYMIRA_RUN/personalities/NAME/ondemand
 * exists) are booted by the first session that asks for them: portd writes to
 * the FIFO .../NAME/wake (cymd blocks reading it) and holds the client until
 * .../NAME/state reads "up". The wire protocol is unchanged.
 *
 * Wire protocol (all integers big-endian):
 *   route    := "CYMR" str personality     client -> portd, then request...
 *   request  := "CYM1" u32 flags u16 rows u16 cols u32 nargs u32 nenv
 *               str cwd  str arg[nargs]  str env[nenv]
 *   str      := u32 len, bytes
 *   frame    := u8 type, u32 len, payload
 *     'I' stdin  (len 0 => EOF)       client -> agent
 *     'W' winsize u16 rows u16 cols   client -> agent
 *     'S' signal  u8 signo            client -> agent
 *     'O' stdout / 'E' stderr          agent -> client
 *     'X' exit    u32 status          agent -> client (last frame)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>
#include <fnmatch.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/un.h>
#include <pwd.h>
#include <pthread.h>
#include <grp.h>
#ifdef __linux__
#include <linux/vm_sockets.h>
#endif

#define CYM_MAGIC "CYM1"
#define CYM_DEFAULT_PORT 5555
#define CYM_PORTD_PORT 5554
#define CYM_ROUTE_MAGIC "CYMR"
#define CYM_AUTH_MAGIC "CYMA"   /* relay -> portd: str personality, str token, str user */
#define CYM_USER_MAGIC "CYMU"   /* portd -> agent: str user (verified identity) */
#define CYM_RELAY_PATH "/run/cymira-relay.sock"  /* guest-local, per personality */
#define CYM_TOKEN_PATH "/run/cymira-token"       /* guest-local, root-only */
#define FLAG_PTY 1u
#define MAX_STR (1u << 20)
#define MAX_ITEMS 4096
#define ONDEMAND_WAIT 900 /* seconds portd holds a client while a personality boots */

static const char *run_dir(void) {
	const char *r = getenv("CYMIRA_RUN");
	return r && *r ? r : "/run/cymira";
}

static void die(const char *fmt, ...) {
	va_list ap;
	va_start(ap, fmt);
	fputs("cym: ", stderr);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(127);
}

/* ---------- I/O helpers ---------- */

static int write_all(int fd, const void *buf, size_t n) {
	const char *p = buf;
	while (n) {
		ssize_t w = write(fd, p, n);
		if (w < 0) {
			if (errno == EINTR) continue;
			return -1;
		}
		p += w;
		n -= (size_t)w;
	}
	return 0;
}

static int read_all(int fd, void *buf, size_t n) {
	char *p = buf;
	while (n) {
		ssize_t r = read(fd, p, n);
		if (r < 0) {
			if (errno == EINTR) continue;
			return -1;
		}
		if (r == 0) return -1;
		p += r;
		n -= (size_t)r;
	}
	return 0;
}

static void put32(unsigned char *p, uint32_t v) {
	p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}
static uint32_t get32(const unsigned char *p) {
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static void put16(unsigned char *p, uint16_t v) { p[0] = v >> 8; p[1] = v; }
static uint16_t get16(const unsigned char *p) { return (uint16_t)(p[0] << 8 | p[1]); }

static int send_frame(int fd, char type, const void *data, uint32_t len) {
	unsigned char h[5];
	h[0] = (unsigned char)type;
	put32(h + 1, len);
	if (write_all(fd, h, 5) < 0) return -1;
	return len ? write_all(fd, data, len) : 0;
}

/* Reads a frame header; payload is read by caller into buf (cap bytes). */
static int recv_frame(int fd, char *type, unsigned char *buf, uint32_t cap, uint32_t *len) {
	unsigned char h[5];
	if (read_all(fd, h, 5) < 0) return -1;
	*type = (char)h[0];
	*len = get32(h + 1);
	if (*len > cap) return -1;
	return *len ? read_all(fd, buf, *len) : 0;
}

static int send_u32(int fd, uint32_t v) {
	unsigned char b[4];
	put32(b, v);
	return write_all(fd, b, 4);
}
static int send_str(int fd, const char *s) {
	uint32_t n = (uint32_t)strlen(s);
	if (send_u32(fd, n) < 0) return -1;
	return write_all(fd, s, n);
}
static char *recv_str(int fd) {
	unsigned char b[4];
	if (read_all(fd, b, 4) < 0) return NULL;
	uint32_t n = get32(b);
	if (n > MAX_STR) return NULL;
	char *s = malloc(n + 1);
	if (!s) return NULL;
	if (n && read_all(fd, s, n) < 0) { free(s); return NULL; }
	s[n] = 0;
	return s;
}

/* ---------- addressing ---------- */

/* addr: "vsock:CID:PORT" | "tcp:HOST:PORT" | "unix:PATH" */
static int connect_addr(const char *addr) {
	char buf[256];
	if (!strncmp(addr, "unix:", 5)) {
		struct sockaddr_un su = {0};
		su.sun_family = AF_UNIX;
		snprintf(su.sun_path, sizeof su.sun_path, "%s", addr + 5);
		su.sun_path[strcspn(su.sun_path, "\r\n")] = 0;
		int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
		if (fd < 0) return -1;
		if (connect(fd, (struct sockaddr *)&su, sizeof su) < 0) { close(fd); return -1; }
		return fd;
	}
	snprintf(buf, sizeof buf, "%s", addr);
	buf[strcspn(buf, "\r\n")] = 0;
	char *kind = buf, *host = strchr(buf, ':');
	if (!host) return -1;
	*host++ = 0;
	char *port = strrchr(host, ':');
	if (!port) return -1;
	*port++ = 0;

	if (!strcmp(kind, "vsock")) {
#ifdef AF_VSOCK
		int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
		if (fd < 0) return -1;
		struct sockaddr_vm sa = {0};
		sa.svm_family = AF_VSOCK;
		sa.svm_cid = (unsigned)strtoul(host, NULL, 10);
		sa.svm_port = (unsigned)strtoul(port, NULL, 10);
		if (connect(fd, (struct sockaddr *)&sa, sizeof sa) < 0) { close(fd); return -1; }
		return fd;
#else
		errno = EAFNOSUPPORT;
		return -1;
#endif
	}
	if (!strcmp(kind, "tcp")) {
		struct addrinfo hints = {0}, *res, *ai;
		hints.ai_socktype = SOCK_STREAM;
		if (getaddrinfo(host, port, &hints, &res) != 0) return -1;
		int fd = -1;
		for (ai = res; ai; ai = ai->ai_next) {
			fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, ai->ai_protocol);
			if (fd < 0) continue;
			if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) break;
			close(fd);
			fd = -1;
		}
		freeaddrinfo(res);
		if (fd >= 0) {
			int one = 1;
			setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
		}
		return fd;
	}
	errno = EINVAL;
	return -1;
}

static int read_file(const char *path, char *buf, size_t cap) {
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return -1;
	ssize_t n = read(fd, buf, cap - 1);
	close(fd);
	if (n < 0) return -1;
	buf[n] = 0;
	buf[strcspn(buf, "\r\n")] = 0;
	return 0;
}

static int lookup_personality(const char *name, char *addr, size_t cap) {
	char path[512];
	snprintf(path, sizeof path, "%s/personalities/%s/addr", run_dir(), name);
	return read_file(path, addr, cap);
}

static int lookup_route(const char *cmd, char *name, size_t cap) {
	char path[512];
	if (strchr(cmd, '/')) return -1;
	snprintf(path, sizeof path, "%s/routes/%s", run_dir(), cmd);
	return read_file(path, name, cap);
}

/* ---------- client ---------- */

static struct termios saved_tio;
static int tio_saved;
static volatile sig_atomic_t got_winch, got_sig;

static void restore_tty(void) {
	if (tio_saved) tcsetattr(STDIN_FILENO, TCSANOW, &saved_tio);
}
static void on_winch(int s) { (void)s; got_winch = 1; }
static void on_fwd(int s) { got_sig = s; }

static const char *fwd_env[] = {"TERM", "LANG", "LC_ALL", "USER", "LOGNAME", "HOME",
                                "COLORTERM", "CYMIRA_SESSION",
                                /* the desktop (#8): GUI apps open on it */
                                "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", NULL};

/* Connect to the port broker. Order: $CYMIRA_PORTD, the nucleus-local unix
 * socket, vsock to the nucleus (CID 2), then TCP to the slirp gateway (guests
 * without vsock, e.g. FreeBSD). Inside a guest the unix socket is visible over
 * 9p but not connectable, hence the chain. */
static int connect_portd_ex(const char **used, int via_relay) {
	static char cand[5][600];
	const char *e = getenv("CYMIRA_PORTD");
	int n = 0;
	if (e && *e) snprintf(cand[n++], sizeof cand[0], "%s", e);
	else {
		/* Inside a personality, the local agent relays and vouches for us. */
		if (via_relay) snprintf(cand[n++], sizeof cand[0], "unix:%s", CYM_RELAY_PATH);
		snprintf(cand[n++], sizeof cand[0], "unix:%s/portd.sock", run_dir());
		snprintf(cand[n++], sizeof cand[0], "vsock:2:%d", CYM_PORTD_PORT);
		snprintf(cand[n++], sizeof cand[0], "tcp:10.0.2.2:%d", CYM_PORTD_PORT);
	}
	for (int i = 0; i < n; i++) {
		*used = cand[i];
		int fd = connect_addr(cand[i]);
		if (fd >= 0) return fd;
	}
	return -1;
}
static int connect_portd(const char **used) { return connect_portd_ex(used, 1); }

static pthread_mutex_t send_lock = PTHREAD_MUTEX_INITIALIZER;
static int client_fd = -1;

static int locked_frame(int fd, char type, const void *data, uint32_t len) {
	pthread_mutex_lock(&send_lock);
	int r = send_frame(fd, type, data, len);
	pthread_mutex_unlock(&send_lock);
	return r;
}

static void *stdin_pump(void *arg) {
	static unsigned char ibuf[65536];
	(void)arg;
	for (;;) {
		ssize_t r = read(STDIN_FILENO, ibuf, sizeof ibuf);
		if (r > 0) {
			if (locked_frame(client_fd, 'I', ibuf, (uint32_t)r) < 0) return NULL;
		} else if (r == 0 || errno != EINTR) {
			locked_frame(client_fd, 'I', NULL, 0);
			return NULL;
		}
	}
}

static int client_exec(const char *personality, int argc, char **argv) {
	const char *pa = "", *direct = getenv("CYMIRA_DIRECT");
	int fd;
	if (direct && *direct) {
		if ((fd = connect_addr(direct)) < 0)
			die("cannot reach agent at %s: %s", direct, strerror(errno));
	} else {
		fd = connect_portd(&pa);
		if (fd < 0) die("cannot reach port broker at %s: %s", pa, strerror(errno));
		if (write_all(fd, CYM_ROUTE_MAGIC, 4) < 0 || send_str(fd, personality) < 0)
			die("send failed");
		unsigned char ok;
		if (read_all(fd, &ok, 1) < 0) die("port broker hung up");
		if (ok == 2) die("access to personality '%s' denied by policy", personality);
		if (ok != 0) die("personality '%s' is unknown or unreachable", personality);
	}

	int pty = isatty(STDIN_FILENO) && isatty(STDOUT_FILENO) && !getenv("CYM_NOPTY");
	struct winsize ws = {24, 80, 0, 0};
	if (pty) ioctl(STDIN_FILENO, TIOCGWINSZ, &ws);

	char cwd[4096];
	if (!getcwd(cwd, sizeof cwd)) strcpy(cwd, "/");

	int nenv = 0;
	for (int i = 0; fwd_env[i]; i++)
		if (getenv(fwd_env[i])) nenv++;

	unsigned char hdr[20];
	memcpy(hdr, CYM_MAGIC, 4);
	put32(hdr + 4, pty ? FLAG_PTY : 0);
	put16(hdr + 8, ws.ws_row);
	put16(hdr + 10, ws.ws_col);
	put32(hdr + 12, (uint32_t)argc);
	put32(hdr + 16, (uint32_t)nenv);
	if (write_all(fd, hdr, sizeof hdr) < 0 || send_str(fd, cwd) < 0) die("send failed");
	for (int i = 0; i < argc; i++)
		if (send_str(fd, argv[i]) < 0) die("send failed");
	for (int i = 0; fwd_env[i]; i++) {
		const char *v = getenv(fwd_env[i]);
		if (!v) continue;
		char kv[4096];
		snprintf(kv, sizeof kv, "%s=%s", fwd_env[i], v);
		if (send_str(fd, kv) < 0) die("send failed");
	}

	if (pty) {
		if (tcgetattr(STDIN_FILENO, &saved_tio) == 0) {
			struct termios raw = saved_tio;
			cfmakeraw(&raw);
			tio_saved = 1;
			atexit(restore_tty);
			tcsetattr(STDIN_FILENO, TCSANOW, &raw);
		}
		signal(SIGWINCH, on_winch);
	} else {
		signal(SIGINT, on_fwd);
		signal(SIGTERM, on_fwd);
		signal(SIGHUP, on_fwd);
		signal(SIGQUIT, on_fwd);
	}
	signal(SIGPIPE, SIG_IGN);

	/* Each direction runs independently so neither can block the other:
	 * a thread pumps stdin -> 'I' frames; this thread reads output frames
	 * and forwards window changes and signals. Frame writes share a lock. */
	static unsigned char buf[65536];
	client_fd = fd;
	sigset_t block, old;
	sigfillset(&block);
	pthread_sigmask(SIG_BLOCK, &block, &old); /* signals go to this thread */
	pthread_t pump;
	if (pthread_create(&pump, NULL, stdin_pump, NULL) != 0) die("pthread_create failed");
	pthread_detach(pump);
	pthread_sigmask(SIG_SETMASK, &old, NULL);
	for (;;) {
		if (got_winch) {
			got_winch = 0;
			unsigned char w[4];
			ioctl(STDIN_FILENO, TIOCGWINSZ, &ws);
			put16(w, ws.ws_row);
			put16(w + 2, ws.ws_col);
			locked_frame(fd, 'W', w, 4);
		}
		if (got_sig) {
			unsigned char s = (unsigned char)got_sig;
			got_sig = 0;
			locked_frame(fd, 'S', &s, 1);
		}
		struct pollfd p[1] = {{fd, POLLIN, 0}};
		int n = poll(p, 1, -1);
		if (n < 0) {
			if (errno == EINTR) continue;
			die("poll: %s", strerror(errno));
		}
		if (p[0].revents & (POLLIN | POLLHUP | POLLERR)) {
			char type;
			uint32_t len;
			if (recv_frame(fd, &type, buf, sizeof buf, &len) < 0) break;
			if (type == 'O') write_all(STDOUT_FILENO, buf, len);
			else if (type == 'E') write_all(STDERR_FILENO, buf, len);
			else if (type == 'X' && len == 4) {
				restore_tty();
				close(fd);
				return (int)get32(buf);
			}
		}
	}
	restore_tty();
	fprintf(stderr, "cym: connection to '%s' lost\n", personality);
	return 255;
}

/* ---------- agent ---------- */

struct agent_in {
	int conn, in_w, master, pty;
	pid_t child;
	volatile int conn_open;
};

static void *agent_input(void *arg) {
	struct agent_in *a = arg;
	static unsigned char ibuf[65536];
	for (;;) {
		char type;
		uint32_t len;
		if (recv_frame(a->conn, &type, ibuf, sizeof ibuf, &len) < 0) {
			/* client went away: hang up the session */
			a->conn_open = 0;
			kill(-a->child, SIGHUP);
			return NULL;
		}
		if (type == 'I') {
			if (len) {
				if (a->in_w >= 0 && write_all(a->in_w, ibuf, len) < 0 && !a->pty) {
					close(a->in_w);
					a->in_w = -1;
				}
			} else if (!a->pty && a->in_w >= 0) {
				close(a->in_w);
				a->in_w = -1;
			}
		} else if (type == 'W' && len == 4 && a->pty) {
			struct winsize w = {get16(ibuf), get16(ibuf + 2), 0, 0};
			ioctl(a->master, TIOCSWINSZ, &w);
		} else if (type == 'S' && len == 1) {
			kill(-a->child, ibuf[0]);
		}
	}
}

static void agent_session(int conn) {
	unsigned char hdr[20];
	/* portd prefixes the caller's verified identity. Without it the request
	 * came straight from the nucleus (probes, shutdown): run as root. */
	char *user = NULL;
	if (read_all(conn, hdr, 4) < 0) _exit(1);
	if (!memcmp(hdr, CYM_USER_MAGIC, 4)) {
		if (!(user = recv_str(conn)) || read_all(conn, hdr, 4) < 0) _exit(1);
	}
	if (memcmp(hdr, CYM_MAGIC, 4) || read_all(conn, hdr + 4, sizeof hdr - 4) < 0) _exit(1);
	uint32_t flags = get32(hdr + 4);
	struct winsize ws = {get16(hdr + 8), get16(hdr + 10), 0, 0};
	uint32_t nargs = get32(hdr + 12), nenv = get32(hdr + 16);
	if (nargs == 0 || nargs > MAX_ITEMS || nenv > MAX_ITEMS) _exit(1);
	char *cwd = recv_str(conn);
	char **args = calloc(nargs + 1, sizeof *args);
	char **envs = calloc(nenv + 1, sizeof *envs);
	if (!cwd || !args || !envs) _exit(1);
	for (uint32_t i = 0; i < nargs; i++)
		if (!(args[i] = recv_str(conn))) _exit(1);
	for (uint32_t i = 0; i < nenv; i++)
		if (!(envs[i] = recv_str(conn))) _exit(1);

	int pty = flags & FLAG_PTY;
	int in_w = -1, out_r = -1, err_r = -1, master = -1;
	int pin[2], pout[2], perr[2];

	if (pty) {
		master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
		if (master < 0 || grantpt(master) || unlockpt(master)) _exit(1);
		ioctl(master, TIOCSWINSZ, &ws);
	} else {
		if (pipe2(pin, O_CLOEXEC) || pipe2(pout, O_CLOEXEC) || pipe2(perr, O_CLOEXEC)) _exit(1);
	}

	signal(SIGCHLD, SIG_DFL);
	pid_t child = fork();
	if (child < 0) _exit(1);
	if (child == 0) {
		setsid();
		if (pty) {
			int slave = open(ptsname(master), O_RDWR);
			if (slave < 0) _exit(126);
			ioctl(slave, TIOCSCTTY, 0);
			dup2(slave, 0); dup2(slave, 1); dup2(slave, 2);
			if (slave > 2) close(slave);
		} else {
			dup2(pin[0], 0); dup2(pout[1], 1); dup2(perr[1], 2);
		}
		for (uint32_t i = 0; i < nenv; i++) putenv(envs[i]);
		if (!getenv("PATH")) setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
		if (user && strcmp(user, "root") != 0) {
			struct passwd *pw = getpwnam(user);
			if (!pw) {
				fprintf(stderr, "cym: user '%s' does not exist here (cym useradd?)\n", user);
				_exit(126);
			}
			if (initgroups(pw->pw_name, pw->pw_gid) < 0 || setgid(pw->pw_gid) < 0 ||
			    setuid(pw->pw_uid) < 0 || setuid(0) == 0) {
				fprintf(stderr, "cym: cannot become '%s'\n", user);
				_exit(126);
			}
			setenv("HOME", pw->pw_dir, 1);
			setenv("USER", pw->pw_name, 1);
			setenv("LOGNAME", pw->pw_name, 1);
		}
		if (chdir(cwd) < 0 && chdir(getenv("HOME") ? getenv("HOME") : "/") < 0) (void)chdir("/");
		signal(SIGPIPE, SIG_DFL);
		execvp(args[0], args);
		fprintf(stderr, "cym: %s: %s\n", args[0], strerror(errno));
		_exit(errno == ENOENT ? 127 : 126);
	}

	if (pty) {
		out_r = master;
		in_w = master;
	} else {
		close(pin[0]); close(pout[1]); close(perr[1]);
		in_w = pin[1]; out_r = pout[0]; err_r = perr[0];
	}

	/* The input direction (client -> child) runs in its own thread so a
	 * child that isn't reading its stdin can never stop us from draining its
	 * output, and vice versa. This thread is the only writer to conn. */
	static unsigned char buf[65536];
	struct agent_in ai = {conn, in_w, master, pty, child, 1};
	pthread_t inth;
	if (pthread_create(&inth, NULL, agent_input, &ai) != 0) _exit(1);
	pthread_detach(inth);
	while (out_r >= 0 || err_r >= 0) {
		struct pollfd p[3];
		int np = 0, iout = -1, ierr = -1;
		if (out_r >= 0) { iout = np; p[np++] = (struct pollfd){out_r, POLLIN, 0}; }
		if (err_r >= 0) { ierr = np; p[np++] = (struct pollfd){err_r, POLLIN, 0}; }
		if (poll(p, np, -1) < 0) {
			if (errno == EINTR) continue;
			break;
		}
		if (iout >= 0 && p[iout].revents) {
			ssize_t r = read(out_r, buf, sizeof buf);
			if (r > 0) send_frame(conn, 'O', buf, (uint32_t)r);
			else if (r == 0 || errno != EINTR) {
				if (out_r != master) close(out_r);
				out_r = -1;
			}
		}
		if (ierr >= 0 && p[ierr].revents) {
			ssize_t r = read(err_r, buf, sizeof buf);
			if (r > 0) send_frame(conn, 'E', buf, (uint32_t)r);
			else if (r == 0 || errno != EINTR) { close(err_r); err_r = -1; }
		}
	}

	int st = 0;
	while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
	uint32_t code = WIFEXITED(st) ? (uint32_t)WEXITSTATUS(st)
	                : WIFSIGNALED(st) ? 128u + (uint32_t)WTERMSIG(st) : 255u;
	unsigned char c[4];
	put32(c, code);
	if (ai.conn_open) send_frame(conn, 'X', c, 4);
	_exit(0);
}

static int listen_vsock(unsigned port) {
#ifdef AF_VSOCK
	int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return -1;
	struct sockaddr_vm sa = {0};
	sa.svm_family = AF_VSOCK;
	sa.svm_cid = VMADDR_CID_ANY;
	sa.svm_port = port;
	if (bind(fd, (struct sockaddr *)&sa, sizeof sa) < 0 || listen(fd, 64) < 0) {
		close(fd);
		return -1;
	}
	return fd;
#else
	(void)port;
	errno = EAFNOSUPPORT;
	return -1;
#endif
}

static int listen_tcp_on(unsigned port, uint32_t inaddr) {
	int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return -1;
	int one = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in sa = {0};
	sa.sin_family = AF_INET;
	sa.sin_port = htons((uint16_t)port);
	sa.sin_addr.s_addr = htonl(inaddr);
	if (bind(fd, (struct sockaddr *)&sa, sizeof sa) < 0 || listen(fd, 64) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

static int listen_tcp(unsigned port) { return listen_tcp_on(port, INADDR_ANY); }
static int listen_unix(const char *path);

/* Agents run commands as root, so only the nucleus may talk to them:
 *   vsock: peer CID must be the host (2)
 *   tcp:   peer must be an allowed address, by default 10.0.2.2, the QEMU
 *          slirp host alias that hostfwd connections arrive from (guest users
 *          can't originate from it)
 *   unix:  peer must be root (the nucleus's own agent, reached via portd) */
static struct in_addr agent_allow[8];
static int agent_nallow;

/* Kernel-verified uid of a unix-socket peer, or -1. */
static long peer_uid(int fd) {
#if defined(SO_PEERCRED)
	struct ucred uc;
	socklen_t l = sizeof uc;
	if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &uc, &l) == 0) return (long)uc.uid;
#else
	uid_t u;
	gid_t g;
	if (getpeereid(fd, &u, &g) == 0) return (long)u;
#endif
	return -1;
}

static int peer_is_root(int fd) { return peer_uid(fd) == 0; }

static void uid_name(long uid, char *buf, size_t cap) {
	struct passwd *pw = uid >= 0 ? getpwuid((uid_t)uid) : NULL;
	snprintf(buf, cap, "%s", pw ? pw->pw_name : "nobody");
}

static int agent_peer_ok(int fd) {
	struct sockaddr_storage ss;
	socklen_t l = sizeof ss;
	if (getpeername(fd, (struct sockaddr *)&ss, &l) < 0) return 0;
	switch (ss.ss_family) {
#ifdef AF_VSOCK
	case AF_VSOCK:
		return ((struct sockaddr_vm *)&ss)->svm_cid == VMADDR_CID_HOST;
#endif
	case AF_INET:
		for (int i = 0; i < agent_nallow; i++)
			if (((struct sockaddr_in *)&ss)->sin_addr.s_addr == agent_allow[i].s_addr) return 1;
		return 0;
	case AF_UNIX:
		return peer_is_root(fd);
	default:
		return 0;
	}
}

static int connect_portd_ex(const char **used, int via_relay);
static void splice_fds(int a, int b);

/* Relay: a client inside this personality connects to the agent's local unix
 * socket; the kernel tells us its uid; we vouch for it to portd with this
 * personality's token (delivered by the nucleus, root-only). */
static void relay_session(int c) {
	char user[256], tok[512] = "", name[512] = "", *nl;
	uid_name(peer_uid(c), user, sizeof user);
	int fd = open(CYM_TOKEN_PATH, O_RDONLY | O_CLOEXEC);
	if (fd >= 0) {
		ssize_t r = read(fd, tok, sizeof tok - 1);
		close(fd);
		tok[r > 0 ? r : 0] = 0;
	}
	/* token file: "NAME\nTOKEN\n" */
	if ((nl = strchr(tok, '\n'))) {
		*nl = 0;
		snprintf(name, sizeof name, "%s", tok);
		memmove(tok, nl + 1, strlen(nl + 1) + 1);
		tok[strcspn(tok, "\r\n")] = 0;
	}
	const char *used;
	int p = connect_portd_ex(&used, 0);
	if (p < 0) _exit(1);
	/* Always authenticate: without a valid token portd treats the caller as
	 * "nobody" (never as the relay's own uid, which is root). */
	if (write_all(p, CYM_AUTH_MAGIC, 4) < 0 || send_str(p, name) < 0 || send_str(p, tok) < 0 ||
	    send_str(p, user) < 0)
		_exit(1);
	splice_fds(c, p);
	_exit(0);
}

/* ---------- localhost forwarder: one loopback for the whole machine ----------
 * A server that another personality serves at machine:PORT (registry
 * $RUN/ports/PORT -> owner, kept by the nucleus's portroute) is made
 * reachable at 127.0.0.1:PORT here too: listen on loopback and relay to the
 * machine address (the nucleus, where the port route lives). Ports this
 * personality serves itself, or any port already bound here, are left alone.
 * Runs as a child of the agent and exits when the agent does (pipe EOF). */
#define FWD_MAX 64
static int fwd_listen(unsigned port) {
	int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return -1;
	/* No SO_REUSEADDR: never shadow a local server on the same port. */
	struct sockaddr_in sa = {0};
	sa.sin_family = AF_INET;
	sa.sin_port = htons((uint16_t)port);
	sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	if (bind(fd, (struct sockaddr *)&sa, sizeof sa) < 0 || listen(fd, 64) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

__attribute__((noreturn)) static void localfwd(const char *target, int parent) {
	struct fwd { unsigned port; int fd; } fw[FWD_MAX];
	int nfw = 0;
	char self[256] = "", path[512];
	time_t scanned = 0;
	for (;;) {
		if (time(NULL) - scanned >= 2) {
			scanned = time(NULL);
			/* Our own name: first line of the token cymd delivers. */
			if (!*self && read_file("/run/cymira-token", self, sizeof self) == 0) {
				char *nl = strchr(self, '\n');
				if (nl) *nl = 0;
			}
			unsigned want[FWD_MAX];
			int nw = 0;
			snprintf(path, sizeof path, "%s/ports", run_dir());
			DIR *d = opendir(path);
			struct dirent *e;
			while (d && (e = readdir(d)) && nw < FWD_MAX) {
				char *end, owner[256];
				unsigned long port = strtoul(e->d_name, &end, 10);
				if (*end || !port || port > 65535) continue;
				snprintf(path, sizeof path, "%s/ports/%s", run_dir(), e->d_name);
				if (read_file(path, owner, sizeof owner) < 0) continue;
				char *nl = strchr(owner, '\n');
				if (nl) *nl = 0;
				if (*self && !strcmp(owner, self)) continue;
				want[nw++] = (unsigned)port;
			}
			if (d) closedir(d);
			for (int i = 0; i < nfw; i++) { /* drop routes that went away */
				int keep = 0;
				for (int j = 0; j < nw; j++) keep |= want[j] == fw[i].port;
				if (!keep) {
					close(fw[i].fd);
					fw[i--] = fw[--nfw];
				}
			}
			for (int j = 0; j < nw && nfw < FWD_MAX; j++) { /* add new ones */
				int have = 0;
				for (int i = 0; i < nfw; i++) have |= fw[i].port == want[j];
				if (have) continue;
				int fd = fwd_listen(want[j]);
				if (fd >= 0) fw[nfw++] = (struct fwd){want[j], fd};
			}
		}
		struct pollfd p[FWD_MAX + 1];
		p[0] = (struct pollfd){parent, POLLIN, 0};
		for (int i = 0; i < nfw; i++) p[i + 1] = (struct pollfd){fw[i].fd, POLLIN, 0};
		if (poll(p, (nfds_t)nfw + 1, 1000) < 0) continue;
		if (p[0].revents) _exit(0); /* the agent is gone */
		for (int i = 0; i < nfw; i++) {
			if (!(p[i + 1].revents & POLLIN)) continue;
			int c = accept4(fw[i].fd, NULL, NULL, SOCK_CLOEXEC);
			if (c < 0) continue;
			if (fork() == 0) {
				for (int k = 0; k < nfw; k++) close(fw[k].fd);
				close(parent);
				char addr[300];
				snprintf(addr, sizeof addr, "tcp:%s:%u", target, fw[i].port);
				int t = connect_addr(addr);
				if (t >= 0) splice_fds(c, t);
				_exit(0);
			}
			close(c);
		}
	}
}

__attribute__((noreturn)) static int agent_main(int argc, char **argv) {
	unsigned vport = CYM_DEFAULT_PORT, tport = 0;
	const char *upath = NULL, *rpath = CYM_RELAY_PATH, *fwd = "10.0.2.2";
	int opt;
	while ((opt = getopt(argc, argv, "v:t:u:a:r:l:")) != -1) {
		if (opt == 'r') rpath = strcmp(optarg, "none") ? optarg : NULL;
		else if (opt == 'l') fwd = strcmp(optarg, "none") ? optarg : NULL;
		else if (opt == 'v') vport = (unsigned)atoi(optarg);
		else if (opt == 't') tport = (unsigned)atoi(optarg);
		else if (opt == 'u') upath = optarg;
		else if (opt == 'a' && agent_nallow < 8 && inet_pton(AF_INET, optarg, &agent_allow[agent_nallow]) == 1)
			agent_nallow++;
		else die("usage: cym agent [-v VSOCK_PORT|0] [-t TCP_PORT] [-u UNIX_PATH] [-a ALLOWED_TCP_PEER]... [-r RELAY_PATH|none] [-l MACHINE_ADDR|none]");
	}
	if (agent_nallow == 0) {
		inet_pton(AF_INET, "10.0.2.2", &agent_allow[0]);
		agent_nallow = 1;
	}
	int lfd[4] = {-1, -1, -1, -1}, n = 0, relay_fd = -1;
	if (vport) {
		lfd[n] = listen_vsock(vport);
		if (lfd[n] >= 0) n++;
		else fprintf(stderr, "cym agent: vsock:%u unavailable: %s\n", vport, strerror(errno));
	}
	if (tport) {
		lfd[n] = listen_tcp(tport);
		if (lfd[n] >= 0) n++;
		else fprintf(stderr, "cym agent: tcp:%u unavailable: %s\n", tport, strerror(errno));
	}
	/* unix: the nucleus's own agent ("personality" nucleus), reached via portd */
	if (upath) {
		lfd[n] = listen_unix(upath);
		if (lfd[n] >= 0) {
			chmod(upath, 0600);
			n++;
		} else fprintf(stderr, "cym agent: unix:%s unavailable: %s\n", upath, strerror(errno));
	}
	if (!n) die("agent: no listeners");
	/* Local relay for clients inside this personality (any user may connect;
	 * identity comes from the kernel, not from the client). */
	if (rpath) {
		if ((relay_fd = listen_unix(rpath)) >= 0) {
			chmod(rpath, 0666);
			lfd[n++] = relay_fd;
		} else fprintf(stderr, "cym agent: relay %s unavailable: %s\n", rpath, strerror(errno));
	}
	fprintf(stderr, "cym agent: ready (vsock:%u tcp:%u unix:%s relay:%s)\n", vport, tport,
	        upath ? upath : "-", relay_fd >= 0 ? rpath : "-");

	struct sigaction sa = {0};
	sa.sa_handler = SIG_IGN;
	sa.sa_flags = SA_NOCLDWAIT;
	sigaction(SIGCHLD, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	if (fwd) {
		int pp[2];
		if (pipe(pp) == 0) {
			if (fork() == 0) {
				close(pp[1]);
				for (int j = 0; j < n; j++) close(lfd[j]);
				localfwd(fwd, pp[0]);
			}
			close(pp[0]);
			fcntl(pp[1], F_SETFD, FD_CLOEXEC);
		}
	}

	for (;;) {
		struct pollfd p[4];
		for (int i = 0; i < n; i++) p[i] = (struct pollfd){lfd[i], POLLIN, 0};
		if (poll(p, (nfds_t)n, -1) < 0) continue;
		for (int i = 0; i < n; i++) {
			if (!(p[i].revents & POLLIN)) continue;
			int c = accept4(lfd[i], NULL, NULL, SOCK_CLOEXEC);
			if (c < 0) continue;
			int relay = lfd[i] == relay_fd;
			if (!relay && !agent_peer_ok(c)) {
				close(c);
				continue;
			}
			pid_t pid = fork();
			if (pid == 0) {
				for (int j = 0; j < n; j++) close(lfd[j]);
				if (relay) relay_session(c);
				agent_session(c);
			}
			close(c);
		}
	}
}

/* ---------- portd: the port broker ---------- */

static void splice_fds(int a, int b) {
	static unsigned char buf[65536];
	int open_a = 1, open_b = 1;
	while (open_a || open_b) {
		struct pollfd p[2] = {{open_a ? a : -1, POLLIN, 0}, {open_b ? b : -1, POLLIN, 0}};
		if (poll(p, 2, -1) < 0) {
			if (errno == EINTR) continue;
			break;
		}
		for (int i = 0; i < 2; i++) {
			if (!p[i].revents) continue;
			int from = i ? b : a, to = i ? a : b;
			ssize_t r = read(from, buf, sizeof buf);
			if (r <= 0) {
				if (r < 0 && errno == EINTR) continue;
				shutdown(to, SHUT_WR);
				if (i) open_b = 0; else open_a = 0;
			} else if (write_all(to, buf, (size_t)r) < 0) {
				return;
			}
		}
	}
}

/* If NAME is an on-demand personality that isn't up, wake cymd (FIFO) and wait
 * until it is. Gives up if the client hangs up or after ONDEMAND_WAIT seconds.
 * Returns 0 when the personality may be connected to. */
static int ondemand_wait(int c, const char *name) {
	char path[512], st[64];
	snprintf(path, sizeof path, "%s/personalities/%s/ondemand", run_dir(), name);
	if (access(path, F_OK) < 0) return 0;
	for (int i = 0; i < ONDEMAND_WAIT; i++) {
		snprintf(path, sizeof path, "%s/personalities/%s/state", run_dir(), name);
		if (read_file(path, st, sizeof st) == 0 && !strcmp(st, "up")) return 0;
		if (i % 5 == 0) {
			/* No reader (ENXIO) means cymd is already booting it. */
			snprintf(path, sizeof path, "%s/personalities/%s/wake", run_dir(), name);
			int w = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
			if (w >= 0) {
				(void)!write(w, "\n", 1);
				close(w);
			}
		}
		/* The client sends nothing until it gets the status byte, so
		 * readability here means it hung up. */
		struct pollfd p = {c, POLLIN, 0};
		if (poll(&p, 1, 1000) > 0) return -1;
	}
	return -1;
}

static int valid_username(const char *u) {
	if (!*u || strlen(u) > 64 || *u == '-') return 0;
	for (; *u; u++)
		if (!(*u == '_' || *u == '-' || *u == '.' || (*u >= '0' && *u <= '9') ||
		      (*u >= 'a' && *u <= 'z') || (*u >= 'A' && *u <= 'Z')))
			return 0;
	return 1;
}

/* Is TOKEN the current token of personality NAME? Tokens live in the
 * nucleus only (/run/cymira-priv, never shared with guests). */
static int token_ok(const char *name, const char *tok) {
	char path[512], want[512];
	if (!*name || strchr(name, '/') || name[0] == '.' || !*tok) return 0;
	snprintf(path, sizeof path, "/run/cymira-priv/tokens/%s", name);
	if (read_file(path, want, sizeof want) < 0 || !*want) return 0;
	size_t a = strlen(want), b = strlen(tok);
	unsigned char d = (unsigned char)(a != b);
	for (size_t i = 0; i < a && i < b; i++) d |= (unsigned char)(want[i] ^ tok[i]);
	return d == 0;
}

/* Policy: may caller personality FROM (as USER) open a session in TO?
 * $CYM_POLICY (default /run/cymira-priv/policy, nucleus-only) holds lines
 *     allow|deny FROM TO [USER]
 * with fnmatch(3) patterns; '#' starts a comment. The first matching line
 * wins; with no match (or no file) the session is allowed. FROM is the name
 * the caller's relay authenticated as, "nucleus" for local clients, or
 * "anonymous" for unauthenticated callers. */
static int policy_allows(const char *from, const char *to, const char *user) {
	const char *path = getenv("CYM_POLICY");
	FILE *f = fopen(path && *path ? path : "/run/cymira-priv/policy", "r");
	if (!f) return 1;
	char line[512];
	int allow = 1;
	while (fgets(line, sizeof line, f)) {
		char *h = strchr(line, '#');
		if (h) *h = 0;
		char act[16], pf[128], pt[128], pu[128] = "*";
		int n = sscanf(line, "%15s %127s %127s %127s", act, pf, pt, pu);
		if (n < 3) continue;
		if (fnmatch(pf, from, 0) || fnmatch(pt, to, 0) || fnmatch(pu, user, 0)) continue;
		allow = !strcmp(act, "allow");
		break;
	}
	fclose(f);
	return allow;
}

static void portd_session(int c) {
	unsigned char m[4];
	char addr[256], who[256] = "nobody", from[256] = "anonymous";
	unsigned char fail = 1, ok = 0, denied = 2;
	if (read_all(c, m, 4) < 0) _exit(1);
	/* Identity. A personality's relay vouches with its token; a nucleus-local
	 * unix client is known by its kernel uid; anyone else is "nobody". */
	if (!memcmp(m, CYM_AUTH_MAGIC, 4)) {
		char *pn = recv_str(c), *tk = recv_str(c), *us = recv_str(c);
		if (!pn || !tk || !us) _exit(1);
		if (token_ok(pn, tk)) {
			snprintf(from, sizeof from, "%s", pn);
			if (valid_username(us)) snprintf(who, sizeof who, "%s", us);
		}
		if (read_all(c, m, 4) < 0) _exit(1);
	} else {
		struct sockaddr_storage ss;
		socklen_t l = sizeof ss;
		if (getsockname(c, (struct sockaddr *)&ss, &l) == 0 && ss.ss_family == AF_UNIX) {
			uid_name(peer_uid(c), who, sizeof who);
			strcpy(from, "nucleus");
		}
	}
	if (memcmp(m, CYM_ROUTE_MAGIC, 4)) _exit(1);
	char *name = recv_str(c);
	if (!name || !*name || strchr(name, '/') || name[0] == '.') { write_all(c, &fail, 1); _exit(1); }
	if (lookup_personality(name, addr, sizeof addr) < 0) { write_all(c, &fail, 1); _exit(1); }
	if (!policy_allows(from, name, who)) { write_all(c, &denied, 1); _exit(1); }
	if (ondemand_wait(c, name) < 0) { write_all(c, &fail, 1); _exit(1); }
	int t = connect_addr(addr);
	if (t < 0) { write_all(c, &fail, 1); _exit(1); }
	if (write_all(t, CYM_USER_MAGIC, 4) < 0 || send_str(t, who) < 0) { write_all(c, &fail, 1); _exit(1); }
	write_all(c, &ok, 1);
	splice_fds(c, t);
	_exit(0);
}

static int listen_unix(const char *path) {
	struct sockaddr_un su = {0};
	su.sun_family = AF_UNIX;
	if (strlen(path) >= sizeof su.sun_path) {
		errno = ENAMETOOLONG;
		return -1;
	}
	memcpy(su.sun_path, path, strlen(path) + 1);
	unlink(path);
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return -1;
	if (bind(fd, (struct sockaddr *)&su, sizeof su) < 0 || listen(fd, 64) < 0) {
		close(fd);
		return -1;
	}
	chmod(path, 0666);
	return fd;
}

static int listen_vsock(unsigned port);

__attribute__((noreturn)) static int portd_main(int argc, char **argv) {
	unsigned vport = CYM_PORTD_PORT, tport = 0;
	char upath[512];
	snprintf(upath, sizeof upath, "%s/portd.sock", run_dir());
	int opt;
	while ((opt = getopt(argc, argv, "v:u:t:")) != -1) {
		if (opt == 'v') vport = (unsigned)atoi(optarg);
		else if (opt == 'u') snprintf(upath, sizeof upath, "%s", optarg);
		else if (opt == 't') tport = (unsigned)atoi(optarg);
		else die("usage: cym portd [-v VSOCK_PORT|0] [-u UNIX_PATH] [-t LOOPBACK_TCP_PORT]");
	}
	int lfd[3], n = 0;
	if ((lfd[n] = listen_unix(upath)) >= 0) n++;
	else fprintf(stderr, "cym portd: unix:%s unavailable: %s\n", upath, strerror(errno));
	if (vport) {
		if ((lfd[n] = listen_vsock(vport)) >= 0) n++;
		else fprintf(stderr, "cym portd: vsock:%u unavailable: %s\n", vport, strerror(errno));
	}
	/* Loopback only: reached by non-vsock guests through QEMU slirp (10.0.2.2). */
	if (tport) {
		if ((lfd[n] = listen_tcp_on(tport, INADDR_LOOPBACK)) >= 0) n++;
		else fprintf(stderr, "cym portd: tcp:%u unavailable: %s\n", tport, strerror(errno));
	}
	if (!n) die("portd: no listeners");
	fprintf(stderr, "cym portd: ready (unix:%s vsock:%u tcp:127.0.0.1:%u)\n", upath, vport, tport);

	struct sigaction sa = {0};
	sa.sa_handler = SIG_IGN;
	sa.sa_flags = SA_NOCLDWAIT;
	sigaction(SIGCHLD, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	for (;;) {
		struct pollfd p[3];
		for (int i = 0; i < n; i++) p[i] = (struct pollfd){lfd[i], POLLIN, 0};
		if (poll(p, (nfds_t)n, -1) < 0) continue;
		for (int i = 0; i < n; i++) {
			if (!(p[i].revents & POLLIN)) continue;
			int c = accept4(lfd[i], NULL, NULL, SOCK_CLOEXEC);
			if (c < 0) continue;
			if (fork() == 0) {
				for (int j = 0; j < n; j++) close(lfd[j]);
				portd_session(c);
			}
			close(c);
		}
	}
}

/* ---------- misc commands ---------- */

static int cmd_ls(void) {
	char path[512];
	snprintf(path, sizeof path, "%s/personalities", run_dir());
	DIR *d = opendir(path);
	if (!d) return 1;
	struct dirent *e;
	while ((e = readdir(d))) {
		if (e->d_name[0] == '.') continue;
		char addr[256] = "?", st[64] = "unknown", f[1024];
		snprintf(f, sizeof f, "%s/%s/addr", path, e->d_name);
		read_file(f, addr, sizeof addr);
		snprintf(f, sizeof f, "%s/%s/state", path, e->d_name);
		read_file(f, st, sizeof st);
		printf("%-16s %-10s %s\n", e->d_name, st, addr);
	}
	closedir(d);
	return 0;
}

static void usage(void) {
	fputs("usage: cym agent [-v PORT] [-t PORT]\n"
	      "       cym portd [-v PORT] [-u PATH] [-t PORT]\n"
	      "       cym exec PERSONALITY [--] CMD [ARGS...]\n"
	      "       cym which CMD\n"
	      "       cym ls\n"
	      "       cym ps [-a]                (every process on the machine)\n"
	      "       cym kill [-SIG] GPID...\n"
	      "       cym useradd NAME [GECOS]   (a user on every personality)\n"
	      "       cym snapshot list|create|rollback|delete PERSONALITY [TAG]\n",
	      stderr);
	exit(2);
}

/* GUI routes ($RUN/gui/CMD -> owner; cymd writes them for GUI_ROUTES=, e.g.
 * Windows' notepad). Run from a session with a screen (DISPLAY or
 * WAYLAND_DISPLAY set), a windowed program is handed to this personality's
 * GUI handler, which shows it as its own window on the desktop (Alpine's
 * opens a RemoteApp window over RDP): GUI_HANDLER OWNER CMD [ARGS...].
 * Without a screen or a handler, or with CYM_NOGUI set, it stays an ordinary
 * route (the program runs in its personality, relayed like any command). */
#define GUI_HANDLER "/usr/libexec/cymira/guiapp"
static void gui_handoff(const char *cmd, const char *owner, int argc, char **argv) {
	char path[512], who[256];
	const char *d = getenv("DISPLAY"), *w = getenv("WAYLAND_DISPLAY");
	if (getenv("CYM_NOGUI") || !((d && *d) || (w && *w))) return;
	snprintf(path, sizeof path, "%s/gui/%s", run_dir(), cmd);
	if (read_file(path, who, sizeof who) < 0 || strcmp(who, owner) != 0) return;
	if (access(GUI_HANDLER, X_OK) < 0) return;
	char **nargv = calloc((size_t)argc + 3, sizeof *nargv);
	if (!nargv) return;
	nargv[0] = GUI_HANDLER;
	nargv[1] = (char *)owner;
	nargv[2] = (char *)cmd;
	for (int i = 1; i < argc; i++) nargv[i + 2] = argv[i];
	execv(GUI_HANDLER, nargv);
	free(nargv); /* exec failed: fall back to the plain route */
}

int main(int argc, char **argv) {
	char *self = basename(argv[0]);
	if (strcmp(self, "cym") != 0) {
		/* trampoline mode */
		char name[256];
		if (lookup_route(self, name, sizeof name) < 0) die("%s: no route to any personality", self);
		gui_handoff(self, name, argc, argv);
		argv[0] = self;
		return client_exec(name, argc, argv);
	}
	if (argc < 2) usage();
	if (!strcmp(argv[1], "agent")) return agent_main(argc - 1, argv + 1);
	if (!strcmp(argv[1], "portd")) return portd_main(argc - 1, argv + 1);
	if (!strcmp(argv[1], "ls")) return cmd_ls();
	if (!strcmp(argv[1], "useradd") || !strcmp(argv[1], "snapshot")) {
		/* Machine-wide operations, done by the nucleus (root only):
		 * users everywhere, and personality disk snapshots. */
		char **nargv = calloc((size_t)argc + 1, sizeof *nargv);
		if (!nargv) die("out of memory");
		nargv[0] = argv[1][0] == 'u' ? "/usr/libexec/cymira/useradd" : "/usr/libexec/cymira/snapshot";
		for (int i = 2; i < argc; i++) nargv[i - 1] = argv[i];
		return client_exec("nucleus", argc - 1, nargv);
	}
	if (!strcmp(argv[1], "ps") || !strcmp(argv[1], "kill")) {
		/* Merged process view across personalities: a POSIX sh tool the
		 * nucleus distributes, so it is identical in every personality. */
		char path[512];
		snprintf(path, sizeof path, "%s/lib/cym-ps.sh", run_dir());
		char **nargv = calloc((size_t)argc + 2, sizeof *nargv);
		if (!nargv) die("out of memory");
		nargv[0] = "sh";
		nargv[1] = path;
		for (int i = 1; i < argc; i++) nargv[i + 1] = argv[i];
		execvp("sh", nargv);
		die("cannot run %s: %s", path, strerror(errno));
	}
	if (!strcmp(argv[1], "which")) {
		char name[256];
		if (argc != 3) usage();
		if (lookup_route(argv[2], name, sizeof name) < 0) return 1;
		puts(name);
		return 0;
	}
	if (!strcmp(argv[1], "exec")) {
		if (argc < 4) usage();
		int i = 3;
		if (!strcmp(argv[i], "--")) i++;
		if (i >= argc) usage();
		return client_exec(argv[2], argc - i, argv + i);
	}
	usage();
	return 2;
}
