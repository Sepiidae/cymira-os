/*
 * cym_win - Cymira guest agent for Windows personalities.
 *
 * Speaks exactly the wire protocol of the POSIX agent in cym.c (see the
 * header comment there; all integers big-endian):
 *
 *   request  := "CYM1" u32 flags u16 rows u16 cols u32 nargs u32 nenv
 *               str cwd  str arg[nargs]  str env[nenv]
 *   str      := u32 len, bytes (UTF-8)
 *   frame    := u8 type, u32 len, payload
 *     'I' stdin  (len 0 => EOF)       client -> agent
 *     'W' winsize u16 rows u16 cols   client -> agent
 *     'S' signal  u8 signo            client -> agent
 *     'O' stdout / 'E' stderr          agent -> client
 *     'X' exit    u32 status          agent -> client (last frame)
 *
 * Only the agent side exists here: clients, portd and trampolines are the
 * POSIX cym in other personalities. This is a separate file, not #ifdefs in
 * cym.c, so cym.c stays plain C99 + POSIX (AGENTS.md principle 4).
 *
 *   cym-agent.exe [-t PORT]            run in the foreground (debugging)
 *   cym-agent.exe --service [-t PORT]  run under the Service Control Manager
 *                                      (installed as service "cymagent")
 *
 * Per session:
 *   - pty flag: a ConPTY (CreatePseudoConsole) sized rows x cols; 'W' frames
 *     call ResizePseudoConsole. VT output is passed through untouched.
 *     Without ConPTY (pre-1809 Windows) the session falls back to pipes.
 *   - otherwise: anonymous pipes for stdin/stdout/stderr, inherited through an
 *     explicit handle list so concurrent sessions never leak handles into each
 *     other's children (which would block EOF).
 *   - argv is re-quoted for CreateProcessW following CommandLineToArgvW /
 *     MSVCRT rules. (cmd.exe has its own, different rules for /c strings.)
 *   - every session's processes run in their own Job Object
 *     (KILL_ON_JOB_CLOSE), so nothing outlives the session.
 *   - 'S' frames: SIGINT -> Ctrl-C (pty: a ^C byte into the ConPTY; pipes:
 *     GenerateConsoleCtrlEvent on the child's console), SIGQUIT -> Ctrl-Break,
 *     anything else -> TerminateJobObject(job, 128 + signo).
 *     Client hang-up terminates the job with 128 + SIGHUP.
 *   - cwd: /home/X -> C:\home\X (CYM_HOME_ROOT overrides C:\home). Anything
 *     else, or a missing directory, falls back to %USERPROFILE% with a
 *     warning on stderr.
 *   - environment: the agent's own Windows environment plus only TERM, LANG,
 *     LC_ALL, COLORTERM and CYMIRA_SESSION from the client. Linux PATH, HOME,
 *     USER... are never forwarded.
 *   - exit status (see map_exit): 0-255 pass through; other values are
 *     truncated to the low byte like POSIX, except that a non-zero code never
 *     becomes 0 (it becomes 1); NTSTATUS crash codes (0xC0000000 and up) map
 *     to 128 + the closest POSIX signal, unknown ones to 255.
 *
 * Build (mingw-w64): scripts/build-cym-win.sh -> out/bin/cym-agent.exe
 */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define CYM_MAGIC "CYM1"
#define CYM_DEFAULT_PORT 5555
#define FLAG_PTY 1u
#define MAX_STR (1u << 20)
#define MAX_ITEMS 4096
#define FRAME_CAP 65536 /* the POSIX client reads frames into a 64 KiB buffer */
#define SERVICE_NAME L"cymagent"

/* POSIX signal numbers as sent by Linux/FreeBSD clients. */
#define CYM_SIGHUP 1
#define CYM_SIGINT 2
#define CYM_SIGQUIT 3
#define CYM_SIGILL 4
#define CYM_SIGABRT 6
#define CYM_SIGFPE 8
#define CYM_SIGSEGV 11

static const char *fwd_env[] = {"TERM", "LANG", "LC_ALL", "COLORTERM", "CYMIRA_SESSION", NULL};

/* ---------- ConPTY, resolved at runtime (Windows 10 1809 / Server 2019+) ---------- */

typedef void *cym_hpcon;
typedef HRESULT(WINAPI *create_pc_fn)(COORD, HANDLE, HANDLE, DWORD, cym_hpcon *);
typedef HRESULT(WINAPI *resize_pc_fn)(cym_hpcon, COORD);
typedef void(WINAPI *close_pc_fn)(cym_hpcon);
static create_pc_fn p_create_pc;
static resize_pc_fn p_resize_pc;
static close_pc_fn p_close_pc;
#ifndef PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
#define PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE 0x00020016
#endif

static void load_conpty(void) {
	HMODULE k = GetModuleHandleW(L"kernel32.dll");
	if (!k) return;
	FARPROC c = GetProcAddress(k, "CreatePseudoConsole");
	FARPROC r = GetProcAddress(k, "ResizePseudoConsole");
	FARPROC x = GetProcAddress(k, "ClosePseudoConsole");
	if (!c || !r || !x) return;
	/* Cast through a generic function pointer type to keep -Wextra quiet. */
	p_create_pc = (create_pc_fn)(void (*)(void))c;
	p_resize_pc = (resize_pc_fn)(void (*)(void))r;
	p_close_pc = (close_pc_fn)(void (*)(void))x;
}

/* ---------- logging ---------- */

static CRITICAL_SECTION log_lock;

static void logf_(const char *fmt, ...) {
	va_list ap;
	SYSTEMTIME t;
	GetLocalTime(&t);
	EnterCriticalSection(&log_lock);
	fprintf(stderr, "%02u:%02u:%02u cym agent: ", t.wHour, t.wMinute, t.wSecond);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	fflush(stderr);
	LeaveCriticalSection(&log_lock);
}

/* ---------- byte order and socket I/O ---------- */

static void put32(unsigned char *p, uint32_t v) {
	p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16);
	p[2] = (unsigned char)(v >> 8);  p[3] = (unsigned char)v;
}
static uint32_t get32(const unsigned char *p) {
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static uint16_t get16(const unsigned char *p) { return (uint16_t)(p[0] << 8 | p[1]); }

static int sock_write_all(SOCKET s, const void *buf, size_t n) {
	const char *p = buf;
	while (n) {
		int chunk = n > 0x40000000 ? 0x40000000 : (int)n;
		int w = send(s, p, chunk, 0);
		if (w <= 0) return -1;
		p += w;
		n -= (size_t)w;
	}
	return 0;
}

static int sock_read_all(SOCKET s, void *buf, size_t n) {
	char *p = buf;
	while (n) {
		int chunk = n > 0x40000000 ? 0x40000000 : (int)n;
		int r = recv(s, p, chunk, 0);
		if (r <= 0) return -1;
		p += r;
		n -= (size_t)r;
	}
	return 0;
}

static char *recv_str(SOCKET s) {
	unsigned char b[4];
	if (sock_read_all(s, b, 4) < 0) return NULL;
	uint32_t n = get32(b);
	if (n > MAX_STR) return NULL;
	char *str = malloc((size_t)n + 1);
	if (!str) return NULL;
	if (n && sock_read_all(s, str, n) < 0) { free(str); return NULL; }
	str[n] = 0;
	return str;
}

/* ---------- strings ---------- */

static wchar_t *utf8_to_wide(const char *s) {
	int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
	if (n <= 0) return NULL;
	wchar_t *w = malloc((size_t)n * sizeof *w);
	if (w && MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) { free(w); return NULL; }
	return w;
}

static char *wide_to_utf8(const wchar_t *w) {
	int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
	if (n <= 0) return NULL;
	char *s = malloc((size_t)n);
	if (s && WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) <= 0) { free(s); return NULL; }
	return s;
}

/* Growable wide-string buffer. */
typedef struct { wchar_t *p; size_t len, cap; int oom; } wbuf;

static void wb_putc(wbuf *b, wchar_t c) {
	if (b->oom) return;
	if (b->len + 2 > b->cap) {
		size_t cap = b->cap ? b->cap * 2 : 256;
		wchar_t *p = realloc(b->p, cap * sizeof *p);
		if (!p) { b->oom = 1; return; }
		b->p = p;
		b->cap = cap;
	}
	b->p[b->len++] = c;
	b->p[b->len] = 0;
}
static void wb_puts(wbuf *b, const wchar_t *s) { while (*s) wb_putc(b, *s++); }
static void wb_putn(wbuf *b, wchar_t c, size_t n) { while (n--) wb_putc(b, c); }

/* Append ARG so that CommandLineToArgvW (and the MSVCRT startup code) parse
 * it back as exactly one argument. */
static void quote_arg(wbuf *b, const wchar_t *arg) {
	if (*arg && !wcspbrk(arg, L" \t\n\v\"")) {
		wb_puts(b, arg);
		return;
	}
	wb_putc(b, L'"');
	for (const wchar_t *p = arg;; p++) {
		size_t bs = 0;
		while (*p == L'\\') { bs++; p++; }
		if (!*p) {             /* backslashes before the closing quote: double */
			wb_putn(b, L'\\', bs * 2);
			break;
		}
		if (*p == L'"') {      /* escape each backslash and the quote */
			wb_putn(b, L'\\', bs * 2 + 1);
			wb_putc(b, L'"');
		} else {               /* backslashes elsewhere are literal */
			wb_putn(b, L'\\', bs);
			wb_putc(b, *p);
		}
	}
	wb_putc(b, L'"');
}

static wchar_t *build_cmdline(char **args, uint32_t nargs) {
	wbuf b = {0};
	for (uint32_t i = 0; i < nargs; i++) {
		wchar_t *w = utf8_to_wide(args[i]);
		if (!w) { free(b.p); return NULL; }
		if (i) wb_putc(&b, L' ');
		quote_arg(&b, w);
		free(w);
	}
	if (b.oom) { free(b.p); return NULL; }
	return b.p;
}

/* ---------- cwd translation ---------- */

static int is_dir(const wchar_t *p) {
	DWORD a = GetFileAttributesW(p);
	return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY);
}

/* /home/u/p -> C:\home\u\p. Returns a malloc'd path; *fell_back is set when
 * the POSIX cwd has no Windows equivalent and the profile dir is used. */
static wchar_t *translate_cwd(const char *cwd, int *fell_back) {
	*fell_back = 0;
	if (!strcmp(cwd, "/home") || !strncmp(cwd, "/home/", 6)) {
		wchar_t root[MAX_PATH];
		DWORD n = GetEnvironmentVariableW(L"CYM_HOME_ROOT", root, MAX_PATH);
		if (!n || n >= MAX_PATH) wcscpy(root, L"C:\\home");
		wchar_t *rest = utf8_to_wide(cwd + 5);
		if (rest) {
			wbuf b = {0};
			wb_puts(&b, root);
			for (wchar_t *p = rest; *p; p++) wb_putc(&b, *p == L'/' ? L'\\' : *p);
			free(rest);
			if (!b.oom && is_dir(b.p)) return b.p;
			free(b.p);
		}
	}
	*fell_back = 1;
	wchar_t prof[MAX_PATH];
	DWORD n = GetEnvironmentVariableW(L"USERPROFILE", prof, MAX_PATH);
	if (!n || n >= MAX_PATH || !is_dir(prof)) {
		n = GetEnvironmentVariableW(L"SystemDrive", prof, MAX_PATH - 1);
		if (!n || n >= MAX_PATH - 1) wcscpy(prof, L"C:");
		wcscat(prof, L"\\");
	}
	return _wcsdup(prof);
}

/* ---------- environment ---------- */

static int env_name_cmp(const void *a, const void *b) {
	const wchar_t *x = *(const wchar_t *const *)a, *y = *(const wchar_t *const *)b;
	for (;; x++, y++) {
		wchar_t cx = *x == L'=' ? 0 : towupper(*x), cy = *y == L'=' ? 0 : towupper(*y);
		if (cx != cy) return cx < cy ? -1 : 1;
		if (!cx) return 0;
	}
}

static int is_forwarded(const char *kv) {
	for (int i = 0; fwd_env[i]; i++) {
		size_t n = strlen(fwd_env[i]);
		if (!strncmp(kv, fwd_env[i], n) && kv[n] == '=') return 1;
	}
	return 0;
}

/* Name of KV (wide) matches any forwarded client variable in ENVS? */
static int overridden(const wchar_t *kv, char **envs, uint32_t nenv) {
	for (uint32_t i = 0; i < nenv; i++) {
		if (!is_forwarded(envs[i])) continue;
		size_t n = strcspn(envs[i], "=");
		size_t j = 0;
		for (; j < n; j++)
			if (!kv[j] || towupper(kv[j]) != towupper((wchar_t)(unsigned char)envs[i][j])) break;
		if (j == n && kv[n] == L'=') return 1;
	}
	return 0;
}

/* Agent environment + allowed client variables, as a sorted Unicode block. */
static wchar_t *build_env(char **envs, uint32_t nenv) {
	wchar_t *base = GetEnvironmentStringsW();
	size_t count = 0;
	for (wchar_t *p = base; p && *p; p += wcslen(p) + 1) count++;
	wchar_t **items = calloc(count + nenv + 1, sizeof *items);
	wchar_t **owned = calloc(nenv + 1, sizeof *owned);
	wchar_t *block = NULL;
	size_t n = 0, no = 0, total = 1;
	if (!items || !owned) goto out;
	for (wchar_t *p = base; p && *p; p += wcslen(p) + 1)
		if (!overridden(p, envs, nenv)) items[n++] = p;
	for (uint32_t i = 0; i < nenv; i++) {
		if (!is_forwarded(envs[i])) continue;
		wchar_t *w = utf8_to_wide(envs[i]);
		if (w) items[n++] = owned[no++] = w;
	}
	/* Entries such as "=C:=C:\x" (per-drive cwd) start with '='; keep them
	 * first, as Windows does, and sort the rest case-insensitively. */
	qsort(items, n, sizeof *items, env_name_cmp);
	for (size_t i = 0; i < n; i++) total += wcslen(items[i]) + 1;
	block = malloc(total * sizeof *block);
	if (block) {
		wchar_t *q = block;
		for (size_t i = 0; i < n; i++) {
			size_t l = wcslen(items[i]) + 1;
			memcpy(q, items[i], l * sizeof *q);
			q += l;
		}
		*q = 0;
	}
out:
	for (size_t i = 0; owned && i < no; i++) free(owned[i]);
	free(owned);
	free(items);
	if (base) FreeEnvironmentStringsW(base);
	return block;
}

/* ---------- exit status ---------- */

/* Map a Windows process exit code onto the 0-255 POSIX range. */
static uint32_t map_exit(DWORD c) {
	if (c <= 255) return c;
	if (c >= 0xC0000000u) {
		switch (c) {
		case 0xC000013Au: return 128 + CYM_SIGINT;   /* STATUS_CONTROL_C_EXIT */
		case 0xC0000005u:                             /* STATUS_ACCESS_VIOLATION */
		case 0xC00000FDu:                             /* STATUS_STACK_OVERFLOW */
		case 0xC0000006u: return 128 + CYM_SIGSEGV;  /* STATUS_IN_PAGE_ERROR */
		case 0xC000001Du:                             /* STATUS_ILLEGAL_INSTRUCTION */
		case 0xC0000096u: return 128 + CYM_SIGILL;   /* STATUS_PRIVILEGED_INSTRUCTION */
		case 0xC0000094u:                             /* STATUS_INTEGER_DIVIDE_BY_ZERO */
		case 0xC0000095u:                             /* STATUS_INTEGER_OVERFLOW */
		case 0xC000008Eu:                             /* STATUS_FLOAT_DIVIDE_BY_ZERO */
		case 0xC0000090u:                             /* STATUS_FLOAT_INVALID_OPERATION */
		case 0xC0000091u: return 128 + CYM_SIGFPE;   /* STATUS_FLOAT_OVERFLOW */
		case 0xC0000409u: return 128 + CYM_SIGABRT;  /* STATUS_STACK_BUFFER_OVERRUN (fail fast, abort()) */
		default: return 255;
		}
	}
	return (c & 0xFF) ? (c & 0xFF) : 1; /* e.g. HRESULT 0x80070002 -> 2; 256 -> 1 */
}

/* ---------- sessions ---------- */

typedef struct {
	SOCKET sock;
	CRITICAL_SECTION send_lock;
	int pty;
	cym_hpcon hpc;
	HANDLE job, process;
	DWORD pid;
	HANDLE in_w;           /* stdin (pipe) or ConPTY input */
	HANDLE out_r, err_r;   /* stdout (pipe or ConPTY output), stderr (pipes only) */
	volatile LONG hung_up;
} session;

static CRITICAL_SECTION console_lock; /* AttachConsole is per process */

static int send_frame(session *s, char type, const void *data, uint32_t len) {
	unsigned char h[5];
	int rc;
	h[0] = (unsigned char)type;
	put32(h + 1, len);
	EnterCriticalSection(&s->send_lock);
	rc = sock_write_all(s->sock, h, 5);
	if (rc == 0 && len) rc = sock_write_all(s->sock, data, len);
	LeaveCriticalSection(&s->send_lock);
	return rc;
}

static void send_err(session *s, const char *fmt, ...) {
	char msg[1024];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(msg, sizeof msg, fmt, ap);
	va_end(ap);
	if (n < 0) return;
	if ((size_t)n >= sizeof msg) n = sizeof msg - 1;
	send_frame(s, 'E', msg, (uint32_t)n);
}

static BOOL WINAPI ignore_ctrl(DWORD ev) { (void)ev; return TRUE; }

/* Deliver Ctrl-C / Ctrl-Break to a pipe-mode child: attach to its console
 * (it was created with CREATE_NO_WINDOW, so it has its own), raise the event
 * for everything on that console, detach. The agent ignores the event itself
 * through a handler registered once in main (a handler, unlike
 * SetConsoleCtrlHandler(NULL, TRUE), is not inherited by children). */
static void console_ctrl(session *s, DWORD ev) {
	EnterCriticalSection(&console_lock);
	int had_console = GetConsoleWindow() != NULL;
	FreeConsole();
	if (AttachConsole(s->pid)) {
		/* ignore_ctrl (registered in main) keeps the agent itself alive. */
		if (!GenerateConsoleCtrlEvent(ev, 0)) logf_("GenerateConsoleCtrlEvent: %lu", GetLastError());
		FreeConsole();
	} else {
		/* No console to signal: behave like an uncaught SIGINT. */
		TerminateJobObject(s->job, 128 + (ev == CTRL_C_EVENT ? CYM_SIGINT : CYM_SIGQUIT));
	}
	if (had_console) AttachConsole(ATTACH_PARENT_PROCESS);
	LeaveCriticalSection(&console_lock);
}

static void deliver_signal(session *s, unsigned sig) {
	if (sig == CYM_SIGINT || sig == CYM_SIGQUIT) {
		if (s->pty) {
			/* ConPTY turns ^C into a Ctrl-C event for its processes. */
			DWORD w;
			char c = sig == CYM_SIGINT ? 0x03 : 0x1c;
			WriteFile(s->in_w, &c, 1, &w, NULL);
		} else {
			console_ctrl(s, sig == CYM_SIGINT ? CTRL_C_EVENT : CTRL_BREAK_EVENT);
		}
		return;
	}
	TerminateJobObject(s->job, 128 + sig);
}

/* Client -> agent: I/W/S frames. Runs until the client goes away. */
static DWORD WINAPI input_thread(LPVOID arg) {
	session *s = arg;
	static __thread unsigned char buf[FRAME_CAP];
	for (;;) {
		unsigned char h[5];
		if (sock_read_all(s->sock, h, 5) < 0) break;
		char type = (char)h[0];
		uint32_t len = get32(h + 1);
		if (len > sizeof buf || (len && sock_read_all(s->sock, buf, len) < 0)) break;
		if (type == 'I') {
			if (len) {
				DWORD w;
				for (uint32_t off = 0; s->in_w && off < len; off += w)
					if (!WriteFile(s->in_w, buf + off, len - off, &w, NULL)) break;
			} else if (!s->pty && s->in_w) {
				CloseHandle(s->in_w);
				s->in_w = NULL;
			}
		} else if (type == 'W' && len == 4 && s->pty && s->hpc) {
			COORD sz = {(SHORT)get16(buf + 2), (SHORT)get16(buf)};
			if (sz.X > 0 && sz.Y > 0) p_resize_pc(s->hpc, sz);
		} else if (type == 'S' && len == 1) {
			deliver_signal(s, buf[0]);
		}
	}
	/* Client went away: hang up the session, as SIGHUP would. */
	InterlockedExchange(&s->hung_up, 1);
	TerminateJobObject(s->job, 128 + CYM_SIGHUP);
	return 0;
}

typedef struct { session *s; HANDLE h; char type; } pump_arg;

/* Agent -> client: one pipe to O or E frames until EOF. */
static DWORD WINAPI output_thread(LPVOID arg) {
	pump_arg *a = arg;
	static __thread unsigned char buf[32768];
	DWORD r;
	while (ReadFile(a->h, buf, sizeof buf, &r, NULL) && r > 0)
		if (send_frame(a->s, a->type, buf, r) < 0) {
			/* client gone; keep draining so the child never blocks */
		}
	return 0;
}

static int make_pipe(HANDLE *r, HANDLE *w) {
	SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, FALSE};
	return CreatePipe(r, w, &sa, 0) ? 0 : -1;
}

/* Spawn the session's process. Returns 0, or a POSIX-style exit status. */
static uint32_t spawn(session *s, uint16_t rows, uint16_t cols, wchar_t *cmdline,
                      const wchar_t *cwd, wchar_t *env) {
	HANDLE child_in = NULL, child_out = NULL, child_err = NULL;
	STARTUPINFOEXW si;
	PROCESS_INFORMATION pi;
	SIZE_T attr_size = 0;
	uint32_t rc = 126;
	ZeroMemory(&si, sizeof si);
	ZeroMemory(&pi, sizeof pi);
	si.StartupInfo.cb = sizeof si;

	if (make_pipe(&child_in, &s->in_w) < 0 || make_pipe(&s->out_r, &child_out) < 0) goto out;
	if (s->pty) {
		COORD sz = {(SHORT)(cols ? cols : 80), (SHORT)(rows ? rows : 24)};
		if (FAILED(p_create_pc(sz, child_in, child_out, 0, &s->hpc))) {
			s->hpc = NULL;
			goto out;
		}
		/* Leave the std handles NULL with USESTDHANDLES set, so the child
		 * binds to the pseudoconsole even when the agent's own stdio is
		 * redirected (as it is under the SCM). */
		si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
	} else {
		if (make_pipe(&s->err_r, &child_err) < 0) goto out;
		SetHandleInformation(child_in, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
		SetHandleInformation(child_out, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
		SetHandleInformation(child_err, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
		si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
		si.StartupInfo.hStdInput = child_in;
		si.StartupInfo.hStdOutput = child_out;
		si.StartupInfo.hStdError = child_err;
	}

	InitializeProcThreadAttributeList(NULL, 1, 0, &attr_size);
	si.lpAttributeList = malloc(attr_size);
	if (!si.lpAttributeList || !InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &attr_size)) {
		free(si.lpAttributeList);
		si.lpAttributeList = NULL;
		goto out;
	}
	HANDLE inherit[3] = {child_in, child_out, child_err};
	BOOL ok = s->pty
		? UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
		                            s->hpc, sizeof s->hpc, NULL, NULL)
		: UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
		                            inherit, sizeof inherit, NULL, NULL);
	if (!ok) goto out;

	DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED;
	if (!s->pty) flags |= CREATE_NO_WINDOW; /* own (hidden) console: isolates Ctrl-C */
	if (!CreateProcessW(NULL, cmdline, NULL, NULL, !s->pty, flags, env, cwd, &si.StartupInfo, &pi)) {
		DWORD e = GetLastError();
		char *prog = wide_to_utf8(cmdline);
		if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND || e == ERROR_INVALID_NAME) {
			rc = 127;
			send_err(s, "cym: %s: command not found\r\n", prog ? prog : "?");
		} else {
			send_err(s, "cym: %s: cannot execute (error %lu)\r\n", prog ? prog : "?", e);
		}
		free(prog);
		goto out;
	}
	if (!AssignProcessToJobObject(s->job, pi.hProcess))
		logf_("AssignProcessToJobObject: %lu", GetLastError());
	ResumeThread(pi.hThread);
	CloseHandle(pi.hThread);
	s->process = pi.hProcess;
	s->pid = pi.dwProcessId;
	rc = 0;
out:
	if (si.lpAttributeList) {
		DeleteProcThreadAttributeList(si.lpAttributeList);
		free(si.lpAttributeList);
	}
	/* The child (or ConPTY) holds its own copies now. */
	if (child_in) CloseHandle(child_in);
	if (child_out) CloseHandle(child_out);
	if (child_err) CloseHandle(child_err);
	return rc;
}

static void free_strv(char **v, uint32_t n) {
	if (!v) return;
	for (uint32_t i = 0; i < n; i++) free(v[i]);
	free(v);
}

static DWORD WINAPI session_thread(LPVOID arg) {
	session *s = arg;
	unsigned char hdr[20];
	char *cwd = NULL, **args = NULL, **envs = NULL;
	wchar_t *cmdline = NULL, *wcwd = NULL, *env = NULL;
	uint32_t nargs = 0, nenv = 0, code = 255;
	HANDLE th_in = NULL, th_out = NULL, th_err = NULL;
	pump_arg pa_out, pa_err;

	InitializeCriticalSection(&s->send_lock);
	/* portd prefixes the caller's verified identity ("CYMU" str user). Windows
	 * sessions run as LocalSystem for now; per-user sessions are #6. */
	if (sock_read_all(s->sock, hdr, 4) < 0) goto done;
	if (!memcmp(hdr, "CYMU", 4)) {
		char *who = recv_str(s->sock);
		if (!who) goto done;
		free(who);
		if (sock_read_all(s->sock, hdr, 4) < 0) goto done;
	}
	if (memcmp(hdr, CYM_MAGIC, 4) || sock_read_all(s->sock, hdr + 4, sizeof hdr - 4) < 0) goto done;
	uint32_t flags = get32(hdr + 4);
	uint16_t rows = get16(hdr + 8), cols = get16(hdr + 10);
	nargs = get32(hdr + 12);
	nenv = get32(hdr + 16);
	if (nargs == 0 || nargs > MAX_ITEMS || nenv > MAX_ITEMS) { nargs = nenv = 0; goto done; }
	args = calloc(nargs + 1, sizeof *args);
	envs = calloc(nenv + 1, sizeof *envs);
	if (!args || !envs || !(cwd = recv_str(s->sock))) goto done;
	for (uint32_t i = 0; i < nargs; i++)
		if (!(args[i] = recv_str(s->sock))) goto done;
	for (uint32_t i = 0; i < nenv; i++)
		if (!(envs[i] = recv_str(s->sock))) goto done;

	s->pty = (flags & FLAG_PTY) && p_create_pc;
	s->job = CreateJobObjectW(NULL, NULL);
	if (!s->job) goto done;
	JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim;
	ZeroMemory(&lim, sizeof lim);
	lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
	SetInformationJobObject(s->job, JobObjectExtendedLimitInformation, &lim, sizeof lim);

	int fell_back = 0;
	cmdline = build_cmdline(args, nargs);
	wcwd = translate_cwd(cwd, &fell_back);
	env = build_env(envs, nenv);
	if (!cmdline || !wcwd || !env) {
		send_err(s, "cym: out of memory\r\n");
		code = 126;
		goto finish;
	}
	if (fell_back) {
		char *w = wide_to_utf8(wcwd);
		send_err(s, "cym: %s has no Windows equivalent; running in %s\r\n", cwd, w ? w : "?");
		free(w);
	}
	if ((code = spawn(s, rows, cols, cmdline, wcwd, env)) != 0) goto finish;

	th_in = CreateThread(NULL, 0, input_thread, s, 0, NULL);
	pa_out = (pump_arg){s, s->out_r, 'O'};
	th_out = CreateThread(NULL, 0, output_thread, &pa_out, 0, NULL);
	if (!s->pty) {
		pa_err = (pump_arg){s, s->err_r, 'E'};
		th_err = CreateThread(NULL, 0, output_thread, &pa_err, 0, NULL);
	}

	WaitForSingleObject(s->process, INFINITE);
	if (s->pty) {
		/* ConPTY keeps its output pipe open until it is closed; closing it
		 * flushes the remaining output to our (still running) pump. */
		p_close_pc(s->hpc);
		s->hpc = NULL;
	}
	/* Pipes: like the POSIX agent, wait for EOF, i.e. for every process that
	 * inherited stdout/stderr to be done with them. */
	if (th_out) WaitForSingleObject(th_out, INFINITE);
	if (th_err) WaitForSingleObject(th_err, INFINITE);
	DWORD xc = 255;
	GetExitCodeProcess(s->process, &xc);
	code = map_exit(xc);

finish:
	if (!s->hung_up) {
		unsigned char c[4];
		put32(c, code);
		send_frame(s, 'X', c, 4);
	}
done:
	/* Unblock and join the input thread before tearing anything down. */
	shutdown(s->sock, SD_BOTH);
	if (th_in) { WaitForSingleObject(th_in, INFINITE); CloseHandle(th_in); }
	if (th_out) CloseHandle(th_out);
	if (th_err) CloseHandle(th_err);
	if (s->hpc) p_close_pc(s->hpc);
	if (s->in_w) CloseHandle(s->in_w);
	if (s->out_r) CloseHandle(s->out_r);
	if (s->err_r) CloseHandle(s->err_r);
	if (s->process) CloseHandle(s->process);
	if (s->job) CloseHandle(s->job); /* KILL_ON_JOB_CLOSE: nothing outlives the session */
	closesocket(s->sock);
	DeleteCriticalSection(&s->send_lock);
	free(cwd);
	free_strv(args, nargs);
	free_strv(envs, nenv);
	free(cmdline);
	free(wcwd);
	free(env);
	free(s);
	return 0;
}

/* ---------- listener and service ---------- */

static SOCKET listener = INVALID_SOCKET;
static unsigned listen_port = CYM_DEFAULT_PORT;

/* The agent runs as LocalSystem, so it serves only the nucleus: the peer must
 * be an allowed address, by default 10.0.2.2 (QEMU slirp's host alias, which
 * hostforwarded connections arrive from and local users can't originate
 * from). Same rule as the POSIX agent in cym.c. */
static struct in_addr allow[8];
static int nallow;

static int agent_run(void) {
	WSADATA wsa;
	if (WSAStartup(MAKEWORD(2, 2), &wsa)) { logf_("WSAStartup failed"); return 1; }
	listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (listener == INVALID_SOCKET) { logf_("socket: %d", WSAGetLastError()); return 1; }
	/* Exclusive bind: no other process may hijack the agent port. */
	BOOL one = TRUE;
	setsockopt(listener, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&one, sizeof one);
	struct sockaddr_in sa;
	ZeroMemory(&sa, sizeof sa);
	sa.sin_family = AF_INET;
	sa.sin_port = htons((u_short)listen_port);
	sa.sin_addr.s_addr = htonl(INADDR_ANY);
	if (bind(listener, (struct sockaddr *)&sa, sizeof sa) == SOCKET_ERROR ||
	    listen(listener, 64) == SOCKET_ERROR) {
		logf_("tcp:%u unavailable: %d", listen_port, WSAGetLastError());
		closesocket(listener);
		return 1;
	}
	logf_("ready (tcp:%u, conpty %s)", listen_port, p_create_pc ? "yes" : "no");
	for (;;) {
		struct sockaddr_in peer;
		int plen = sizeof peer;
		SOCKET c = accept(listener, (struct sockaddr *)&peer, &plen);
		if (c == INVALID_SOCKET) {
			if (listener == INVALID_SOCKET) break; /* service stopping */
			continue;
		}
		int ok = 0;
		for (int i = 0; i < nallow; i++)
			if (peer.sin_family == AF_INET && peer.sin_addr.s_addr == allow[i].s_addr) ok = 1;
		if (!ok) {
			char ip[32];
			InetNtopA(AF_INET, &peer.sin_addr, ip, sizeof ip);
			logf_("refused connection from %s (not the nucleus)", ip);
			closesocket(c);
			continue;
		}
		setsockopt(c, IPPROTO_TCP, TCP_NODELAY, (const char *)&one, sizeof one);
		session *s = calloc(1, sizeof *s);
		if (!s) { closesocket(c); continue; }
		s->sock = c;
		HANDLE t = CreateThread(NULL, 0, session_thread, s, 0, NULL);
		if (t) CloseHandle(t);
		else { closesocket(c); free(s); }
	}
	WSACleanup();
	return 0;
}

static SERVICE_STATUS_HANDLE svc_handle;
static SERVICE_STATUS svc_status;

static void svc_report(DWORD state) {
	svc_status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
	svc_status.dwCurrentState = state;
	svc_status.dwControlsAccepted = state == SERVICE_RUNNING ? SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN : 0;
	SetServiceStatus(svc_handle, &svc_status);
}

static DWORD WINAPI svc_ctrl(DWORD ctrl, DWORD type, LPVOID data, LPVOID ctx) {
	(void)type; (void)data; (void)ctx;
	if (ctrl == SERVICE_CONTROL_STOP || ctrl == SERVICE_CONTROL_SHUTDOWN) {
		svc_report(SERVICE_STOP_PENDING);
		SOCKET l = listener;
		listener = INVALID_SOCKET;
		closesocket(l); /* makes accept() fail; agent_run returns */
	}
	return NO_ERROR;
}

static void WINAPI svc_main(DWORD argc, LPWSTR *argv) {
	(void)argc; (void)argv;
	svc_handle = RegisterServiceCtrlHandlerExW(SERVICE_NAME, svc_ctrl, NULL);
	if (!svc_handle) return;
	svc_report(SERVICE_RUNNING);
	svc_status.dwWin32ExitCode = agent_run() ? ERROR_SERVICE_SPECIFIC_ERROR : NO_ERROR;
	svc_report(SERVICE_STOPPED);
}

/* Under the SCM there is no console: log next to the executable. */
static void log_to_file(void) {
	wchar_t path[MAX_PATH];
	DWORD n = GetModuleFileNameW(NULL, path, MAX_PATH);
	if (!n || n >= MAX_PATH - 16) return;
	wchar_t *slash = wcsrchr(path, L'\\');
	if (!slash) return;
	wcscpy(slash + 1, L"cym-agent.log");
	_wfreopen(path, L"a", stderr);
}

int main(int argc, char **argv) {
	int service = 0;
	InitializeCriticalSection(&log_lock);
	InitializeCriticalSection(&console_lock);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--service")) service = 1;
		else if (!strcmp(argv[i], "-t") && i + 1 < argc) listen_port = (unsigned)atoi(argv[++i]);
		else if (!strcmp(argv[i], "-a") && i + 1 < argc && nallow < 8 &&
		         InetPtonA(AF_INET, argv[i + 1], &allow[nallow]) == 1) { nallow++; i++; }
		else {
			fputs("usage: cym-agent [--service] [-t TCP_PORT] [-a ALLOWED_PEER]...\n", stderr);
			return 2;
		}
	}
	if (nallow == 0) {
		InetPtonA(AF_INET, "10.0.2.2", &allow[0]);
		nallow = 1;
	}
	load_conpty();
	SetConsoleCtrlHandler(ignore_ctrl, TRUE);
	SetConsoleCP(CP_UTF8);
	SetConsoleOutputCP(CP_UTF8);
	SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
	if (service) {
		log_to_file();
		SERVICE_TABLE_ENTRYW table[] = {{(LPWSTR)SERVICE_NAME, svc_main}, {NULL, NULL}};
		if (!StartServiceCtrlDispatcherW(table)) {
			logf_("StartServiceCtrlDispatcher: %lu", GetLastError());
			return 1;
		}
		return 0;
	}
	return agent_run();
}
