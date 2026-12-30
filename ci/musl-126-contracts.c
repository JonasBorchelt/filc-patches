/* SPDX-License-Identifier: BSD-3-Clause */
#define _GNU_SOURCE
#include <aio.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <iconv.h>
#include <limits.h>
#include <locale.h>
#include <pthread.h>
#include <regex.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <mqueue.h>
#include <signal.h>
#include <sys/epoll.h>
#include <sys/membarrier.h>
#include <sys/mman.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <wchar.h>

_Static_assert(sizeof(struct statx) == 256, "statx ABI");
_Static_assert(sizeof(struct statx_timestamp) == 16, "statx timestamp ABI");
_Static_assert(sizeof(struct epoll_params) == 8, "epoll parameters ABI");
_Static_assert(offsetof(struct posix_dent, d_name) == offsetof(struct dirent, d_name),
			   "directory record ABI");

static void require(int condition, const char *description)
{
	if (!condition) {
		fprintf(stderr, "FAIL: %s (errno=%d)\n", description, errno);
		exit(1);
	}
}

static void syscall_checks(void)
{
	errno = 0;
	require(syscall(-1L) == -1 && errno == ENOSYS,
		"unavailable syscall reports ENOSYS");
	puts("SYSCALL: unsupported=ENOSYS");
}

static void temporary_name_checks(void)
{
	char name[L_tmpnam];
	struct stat st;

	errno = EDOM;
	require(tmpnam(name) == name && errno == EDOM, "tmpnam caller buffer");
	require(strncmp(name, "/tmp/tmpnam_", 12) == 0 && strlen(name) == 18,
			"tmpnam format");
	require(lstat(name, &st) == -1 && errno == ENOENT, "tmpnam does not create a file");
	char *internal = tmpnam(NULL);

	require(internal != NULL && lstat(internal, &st) == -1 && errno == ENOENT,
			"tmpnam internal buffer");

	errno = EDOM;
	char *path = tempnam(".", "probe");

	require(path != NULL && errno == EDOM && strncmp(path, "./probe_", 8) == 0,
			"tempnam directory and prefix");
	require(lstat(path, &st) == -1 && errno == ENOENT, "tempnam does not create a file");
	free(path);

	char prefix[PATH_MAX + 1];

	memset(prefix, 'x', PATH_MAX);
	prefix[PATH_MAX] = '\0';
	require(tempnam(".", prefix) == NULL && errno == ENAMETOOLONG,
			"tempnam rejects an oversized prefix");
	puts("TEMPORARY_NAMES: tmpnam=PASS tempnam=PASS");
}

static void process_clock_checks(void)
{
	clockid_t clock;
	struct timespec resolution;

	errno = EDOM;
	require(clock_getcpuclockid(0, &clock) == 0 && errno == EDOM,
			"current process CPU clock");
	require(clock_getres(clock, &resolution) == 0, "current process CPU clock resolution");
	require(clock_getcpuclockid(getpid(), &clock) == 0, "CPU clock by PID");
	require(clock_getres(clock, &resolution) == 0, "CPU clock resolution by PID");

	clockid_t previous = clock;

	errno = EDOM;
	require(clock_getcpuclockid(INT_MAX / 8, &clock) == ESRCH
			&& clock == previous && errno == EDOM, "missing process CPU clock");
	puts("PROCESS_CLOCK: self=PASS pid=PASS missing=ESRCH");
}

enum prlimit_fault {
	SHORT_INPUT,
	SHORT_OUTPUT,
	READ_ONLY_OUTPUT
};

static void expect_prlimit_trap(enum prlimit_fault fault)
{
	pid_t child = fork();

	require(child >= 0, "fork prlimit buffer check");
	if (child == 0) {
		if (fault == READ_ONLY_OUTPUT) {
			static const struct rlimit read_only;

			syscall(SYS_prlimit64, 0, RLIMIT_NOFILE, NULL, &read_only);
			_exit(99);
		}
		/* Keep the pointer aligned, but leave only one rlim_t in bounds. */
		rlim_t *buffer = calloc(2, sizeof(*buffer));

		if (!buffer)
			_exit(10);

		struct rlimit *short_limit = (struct rlimit *)(buffer + 1);

		if (fault == SHORT_INPUT)
			prlimit(0, RLIMIT_NOFILE, short_limit, NULL);
		else
			syscall(SYS_prlimit64, 0, RLIMIT_NOFILE, NULL, short_limit);
		_exit(99);
	}

	int status;

	require(waitpid(child, &status, 0) == child && WIFSIGNALED(status),
			"prlimit rejected a short or read-only buffer");
}

static void prlimit_checks(void)
{
	struct rlimit current, previous, queried;

	require(getrlimit(RLIMIT_NOFILE, &current) == 0, "getrlimit reference");
	require(prlimit(0, RLIMIT_NOFILE, NULL, &queried) == 0
			&& queried.rlim_cur == current.rlim_cur
			&& queried.rlim_max == current.rlim_max,
			"prlimit self query");
	require(prlimit(getpid(), RLIMIT_NOFILE, &current, &previous) == 0
			&& previous.rlim_cur == current.rlim_cur
			&& previous.rlim_max == current.rlim_max,
			"prlimit atomic exchange of unchanged limits");
	require(syscall(SYS_prlimit64, 0, RLIMIT_NOFILE, NULL, &queried) == 0
			&& queried.rlim_cur == current.rlim_cur
			&& queried.rlim_max == current.rlim_max,
			"prlimit64 syscall query");
	errno = 0;
	require(prlimit(0, -1, NULL, &queried) == -1 && errno == EINVAL, "invalid resource");
	expect_prlimit_trap(SHORT_INPUT);
	expect_prlimit_trap(SHORT_OUTPUT);
	expect_prlimit_trap(READ_ONLY_OUTPUT);
	puts("PRLIMIT: self=PASS exchange=PASS syscall=PASS buffers=3/3");
}

static void mq_open_checks(void)
{
	errno = 0;
	require(mq_open("/filc-contract", O_RDONLY) == (mqd_t)-1 && errno == ENOSYS,
			"mq_open reports an unavailable queue interface");
	puts("MQ_OPEN: ENOSYS");
}

static void mq_unlink_checks(void)
{
	errno = 0;
	require(mq_unlink("/filc-contract") == -1 && errno == ENOSYS,
			"mq_unlink reports an unavailable queue interface");
	puts("MQ_UNLINK: ENOSYS");
}

static void mq_setattr_checks(void)
{
	struct mq_attr attr = { .mq_curmsgs = 123 };

	errno = 0;
	require(mq_getattr((mqd_t)-1, &attr) == -1 && errno == ENOSYS
			&& attr.mq_curmsgs == 123, "mq_getattr leaves the output untouched");
	errno = 0;
	require(mq_setattr((mqd_t)-1, &attr, NULL) == -1 && errno == ENOSYS,
			"mq_setattr reports an unavailable queue interface");
	puts("MQ_ATTRIBUTES: ENOSYS");
}

static void mq_close_checks(void)
{
	/* Linux queue descriptors use close, including its error handling. */
	errno = 0;
	require(mq_close((mqd_t)-1) == -1 && errno == EBADF, "mq_close invalid descriptor");
	puts("MQ_CLOSE: EBADF");
}

static void alternate_stack_checks(void)
{
	stack_t stack = { .ss_flags = SS_DISABLE };

	errno = 0;
	require(sigaltstack(NULL, &stack) == -1 && errno == ENOSYS
			&& stack.ss_flags == SS_DISABLE, "sigaltstack query is unavailable");
	errno = 0;
	require(sigaltstack(&stack, NULL) == -1 && errno == ENOSYS,
			"sigaltstack update is unavailable");
	stack.ss_flags = SS_ONSTACK;
	stack.ss_size = (size_t)-1;
	errno = 0;
	require(sigaltstack(&stack, NULL) == -1 && errno == EINVAL,
			"sigaltstack preserves invalid flag handling");
	puts("SIGALTSTACK: query=ENOSYS update=ENOSYS invalid=EINVAL");
}

static void range_sync_checks(void)
{
	char name[] = "range-sync-XXXXXX";
	int fd = mkstemp(name);

	require(fd >= 0 && unlink(name) == 0, "range sync fixture");
	require(write(fd, name, sizeof(name)) == sizeof(name), "range sync data");
	require(sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WRITE) == 0, "range writeback");
	errno = 0;
	require(sync_file_range(fd, -1, 0, SYNC_FILE_RANGE_WRITE) == -1 && errno == EINVAL,
			"range writeback offset");
	require(close(fd) == 0, "range sync close");
	errno = 0;
	require(sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WRITE) == -1 && errno == EBADF,
			"range writeback descriptor");
	puts("RANGE_SYNC: write=PASS invalid=EINVAL closed=EBADF");
}

static void process_vm_checks(void)
{
	errno = 0;
	require(process_vm_readv(getpid(), NULL, 0, NULL, 0, 0) == -1 && errno == ENOSYS,
			"unavailable process_vm_readv");
	puts("PROCESS_VM_READV: ENOSYS");
	errno = 0;
	require(process_vm_writev(getpid(), NULL, 0, NULL, 0, 0) == -1 && errno == ENOSYS,
			"unavailable process_vm_writev");
	puts("PROCESS_VM_WRITEV: ENOSYS");
}

static void queue_operation_checks(void)
{
	const mqd_t queue = (mqd_t)-1;
	const struct timespec deadline = {0};
	struct sigevent event = { .sigev_notify = SIGEV_THREAD };
	char byte = 'a';
	unsigned int priority = 17;

	errno = 0;
	require(mq_timedsend(queue, &byte, 1, 0, &deadline) == -1 && errno == ENOSYS,
			"mq_timedsend unavailable");
	errno = 0;
	require(mq_send(queue, &byte, 1, 0) == -1 && errno == ENOSYS, "mq_send unavailable");
	errno = 0;
	require(mq_timedreceive(queue, &byte, 1, &priority, &deadline) == -1 && errno == ENOSYS
			&& byte == 'a' && priority == 17,
			"mq_timedreceive leaves outputs untouched");
	errno = 0;
	require(mq_receive(queue, &byte, 1, &priority) == -1 && errno == ENOSYS
			&& byte == 'a' && priority == 17, "mq_receive leaves outputs untouched");
	errno = 0;
	require(mq_notify(queue, NULL) == -1 && errno == ENOSYS, "mq_notify unavailable");
	errno = 0;
	require(mq_notify(queue, &event) == -1 && errno == ENOSYS, "mq_notify thread unavailable");
	puts("MQ_OPERATIONS: send=ENOSYS receive=ENOSYS notify=ENOSYS");
}

static void unsupported_interface_checks(void)
{
	errno = 0;
	require(sbrk(0) == (void *)-1 && errno == ENOSYS, "sbrk query unavailable");
	errno = 0;
	require(sbrk(1) == (void *)-1 && errno == ENOMEM, "sbrk growth still unavailable");
	errno = 0;
	require(ptrace(-1) == -1 && errno == ENOSYS, "ptrace unavailable");
#ifdef SYS_arch_prctl
	extern int arch_prctl(int, unsigned long);
	errno = 0;
	require(arch_prctl(-1, 0) == -1 && errno == ENOSYS, "arch_prctl unavailable");
#endif
	puts("UNSUPPORTED_INTERFACES: PASS");
}

static void memory_operation_checks(void)
{
	const size_t size = (size_t)sysconf(_SC_PAGESIZE);
	char *mapping = mmap(NULL, size, PROT_READ | PROT_WRITE,
			MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	require(mapping != MAP_FAILED, "mlock2 mapping");
	errno = 0;
	require(mlock2(mapping, size, ~0U) == -1 && errno == EINVAL, "mlock2 invalid flags");
	errno = 0;
	require(mlock2(mapping, 0, MLOCK_ONFAULT) == 0, "mlock2 empty range");
	errno = 0;
	require(mlock2(mapping, 0, 0) == 0, "mlock2 zero flags");
	char local = 0;

	errno = 0;
	require(mlock2(&local, 1, MLOCK_ONFAULT) == -1 && errno == ENOMEM,
			"mlock2 rejects a non-mapped object");
	pid_t child = fork();

	require(child >= 0, "fork mlock2 range check");
	if (child == 0) {
		syscall(SYS_mlock2, mapping + size - 1, (size_t)2, MLOCK_ONFAULT);
		_exit(99);
	}

	int status;

	require(waitpid(child, &status, 0) == child && WIFSIGNALED(status),
			"mlock2 rejects a range outside the mapping");
	require(munmap(mapping, size) == 0, "mlock2 unmap");
	require(membarrier(MEMBARRIER_CMD_QUERY, 0) >= 0, "membarrier query");
	errno = 0;
	require(membarrier(MEMBARRIER_CMD_QUERY, MEMBARRIER_CMD_FLAG_CPU) == -1
			&& errno == EINVAL, "membarrier invalid flags");
	puts("MEMORY_OPERATIONS: mlock2=PASS membarrier=PASS");
}

static void *scheduled_worker(void *arg)
{
	return arg;
}

static void thread_interface_checks(void)
{
	pthread_attr_t attr;
	pthread_t thread;
	void *result;
	struct sched_param param = { .sched_priority = 0 };

	require(pthread_attr_init(&attr) == 0
			&& pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED) == 0
			&& pthread_attr_setschedpolicy(&attr, SCHED_OTHER) == 0
			&& pthread_attr_setschedparam(&attr, &param) == 0,
			"explicit scheduling attributes");
	/* Thread functions return the error, so show it instead of an old errno. */
	errno = pthread_create(&thread, &attr, scheduled_worker, &param);
	require(errno == 0, "create a thread with explicit scheduling");
	errno = pthread_join(thread, &result);
	require(errno == 0 && result == &param, "join a thread with explicit scheduling");
	require(pthread_attr_destroy(&attr) == 0, "destroy scheduling attributes");
	errno = 0;
	require(pthread_setschedprio(pthread_self(), 0) == 0 && errno == 0,
			"set current scheduling priority");
	require(pthread_setschedprio(pthread_self(), -1) == EINVAL && errno == 0,
			"invalid priority returns a pthread error");
	require(pthread_setschedparam(pthread_self(), SCHED_OTHER, &param) == 0 && errno == 0,
			"set current scheduling policy");
	require(pthread_setschedparam(pthread_self(), 12345, &param) == EINVAL && errno == 0,
			"invalid policy returns a pthread error");

	pthread_mutexattr_t mutex_attr;
	pthread_mutex_t mutex;

	require(pthread_mutexattr_init(&mutex_attr) == 0
			&& pthread_mutexattr_settype(&mutex_attr, PTHREAD_MUTEX_RECURSIVE) == 0
			&& pthread_mutexattr_setpshared(&mutex_attr, PTHREAD_PROCESS_SHARED) == 0
			&& pthread_mutex_init(&mutex, &mutex_attr) == 0,
			"initialize a process-shared recursive mutex");
	require(pthread_mutex_trylock(&mutex) == 0 && pthread_mutex_unlock(&mutex) == 0
			&& pthread_mutex_destroy(&mutex) == 0
			&& pthread_mutexattr_destroy(&mutex_attr) == 0,
			"process-shared recursive mutex");
	puts("THREAD_INTERFACES: scheduling=PASS mutex=PASS");
}

static void aio_notification_checks(void)
{
	char name[] = "aio-notification-XXXXXX";
	int fd = mkstemp(name);

	require(fd >= 0 && unlink(name) == 0 && write(fd, "a", 1) == 1, "AIO fixture");
	sigset_t mask, saved;

	sigemptyset(&mask);
	sigaddset(&mask, SIGUSR1);
	require(pthread_sigmask(SIG_BLOCK, &mask, &saved) == 0, "block AIO signal");

	const struct timespec timeout = { .tv_sec = 5 };
	struct sigevent event = { .sigev_notify = SIGEV_SIGNAL, .sigev_signo = SIGUSR1 };
	char byte = 0;
	struct aiocb cb = { .aio_fildes = fd, .aio_buf = &byte, .aio_nbytes = 1,
			.aio_sigevent = event };
	siginfo_t info;

	require(aio_read(&cb) == 0, "start AIO read");
	require(sigtimedwait(&mask, &info, &timeout) == SIGUSR1 && info.si_code == SI_ASYNCIO,
			"AIO read notification");
	require(aio_error(&cb) == 0 && aio_return(&cb) == 1 && byte == 'a', "AIO read result");

	struct aiocb *list[] = { NULL };

	require(lio_listio(LIO_NOWAIT, list, 1, &event) == 0, "start empty AIO list");
	require(sigtimedwait(&mask, &info, &timeout) == SIGUSR1 && info.si_code == SI_ASYNCIO,
			"AIO list notification");
	require(pthread_sigmask(SIG_SETMASK, &saved, NULL) == 0 && close(fd) == 0, "AIO cleanup");
	puts("AIO_NOTIFICATIONS: read=PASS list=PASS");
}

static void regex_checks(void)
{
	regex_t compiled;
	int rc = regcomp(&compiled, "^[[:alpha:]]+[[:digit:]]+$", REG_EXTENDED);

	require(rc == 0, "regcomp normal ERE");
	require(regexec(&compiled, "abc123", 0, NULL, 0) == 0, "regex match");
	require(regexec(&compiled, "abc", 0, NULL, 0) == REG_NOMATCH, "regex nonmatch");
	regfree(&compiled);
	rc = regcomp(&compiled, "a*", 0);
	require(rc == 0, "regcomp normal BRE");
	require(regexec(&compiled, "aaa", 0, NULL, 0) == 0, "BRE match");
	regfree(&compiled);
	require(regcomp(&compiled, "[", 0) != 0, "invalid regex rejected");

	/* Run the upstream size-limit contract only with the corrected toolchain. */
	const size_t length = 1024 * 1024;
	char *expression = malloc(length + 1);

	require(expression != NULL, "regex fixture allocation");
	memset(expression, 'a', length);
	expression[length] = '\0';
	rc = regcomp(&compiled, expression, REG_EXTENDED);
	free(expression);
	if (rc == 0)
		regfree(&compiled);
	require(rc == REG_ESPACE, "regex size limit");
	puts("REGEX: match=PASS nonmatch=PASS BRE=PASS size_limit=REG_ESPACE");
}

static void convert(const char *encoding, const unsigned char *bytes, size_t count,
					const unsigned char *expected, size_t length)
{
	char inbuf[8];
	char outbuf[16] = {0};

	require(count <= sizeof(inbuf) && length <= sizeof(outbuf), "conversion fixture size");
	memcpy(inbuf, bytes, count);
	iconv_t cd = iconv_open("UTF-8", encoding);

	require(cd != (iconv_t)-1, "iconv_open");
	char *input = inbuf;
	char *output = outbuf;
	size_t input_left = count;
	size_t output_left = sizeof(outbuf);

	require(iconv(cd, &input, &input_left, &output, &output_left) == 0,
			"valid conversion");
	require(input_left == 0 && sizeof(outbuf) - output_left == length,
			"conversion lengths");
	require(memcmp(outbuf, expected, length) == 0, "conversion bytes");
	require(iconv_close(cd) == 0, "iconv_close");
}

static void iconv_checks(void)
{
	const unsigned char common[] = {0xb0, 0xa1};
	const unsigned char common_utf8[] = {0xea, 0xb0, 0x80};
	const unsigned char extension[] = {0xc6, 0x52};
	const unsigned char extension_utf8[] = {0xed, 0x9e, 0xa3};
	const unsigned char gb[] = {0x90, 0x30, 0x81, 0x30};
	const unsigned char gb_utf8[] = {0xf0, 0x90, 0x80, 0x80};

	convert("EUC-KR", common, sizeof(common), common_utf8, sizeof(common_utf8));
	convert("EUC-KR", extension, sizeof(extension), extension_utf8, sizeof(extension_utf8));
	convert("GB18030", gb, sizeof(gb), gb_utf8, sizeof(gb_utf8));

	/* Verify an invalid EUC-KR sequence only on the corrected release. */
	char invalid[] = {(char)0xc8, 0x41};
	char outbuf[16] = {0};
	char *input = invalid;
	char *output = outbuf;
	size_t input_left = sizeof(invalid);
	size_t output_left = sizeof(outbuf);
	iconv_t cd = iconv_open("UTF-8", "EUC-KR");

	require(cd != (iconv_t)-1, "iconv_open invalid-input check");
	errno = 0;
	require(iconv(cd, &input, &input_left, &output, &output_left) == (size_t)-1
			&& errno == EILSEQ && input == invalid && input_left == sizeof(invalid)
			&& output == outbuf && output_left == sizeof(outbuf),
			"invalid EUC-KR rejected without consuming bytes");
	require(iconv_close(cd) == 0, "iconv_close invalid-input check");
	puts("ICONV: common=PASS extension=PASS GB18030=PASS malformed=EILSEQ");
}

#define ARRAY_SIZE(array) (sizeof(array) / sizeof((array)[0]))

static int compare_elements(const void *left, const void *right)
{
	unsigned int a, b;

	memcpy(&a, left, sizeof(a));
	memcpy(&b, right, sizeof(b));
	return (a > b) - (a < b);
}

static void sorting_checks(void)
{
	const size_t counts[] = {0, 1, 2, 7, 32, 257, 4096};
	const size_t widths[] = {8, 255, 256, 257, 1024};
	unsigned int cases = 0;

	for (size_t i = 0; i < ARRAY_SIZE(counts); ++i) {
		for (size_t j = 0; j < ARRAY_SIZE(widths); ++j) {
			size_t count = counts[i], width = widths[j];
			unsigned char *data = malloc((count ? count : 1) * width);

			require(data != NULL, "sort fixture allocation");
			for (size_t k = 0; k < count; ++k) {
				unsigned int key = (unsigned int)(count - 1 - k);

				memcpy(data + k * width, &key, sizeof(key));
				for (size_t b = sizeof(key); b < width; ++b)
					data[k * width + b] = (unsigned char)((key + b) % 251);
			}
			qsort(data, count, width, compare_elements);
			for (size_t k = 0; k < count; ++k) {
				unsigned int key;

				memcpy(&key, data + k * width, sizeof(key));
				require(key == k, "sort order and element completeness");
				for (size_t b = sizeof(key); b < width; ++b) {
					unsigned char expected = (unsigned char)((key + b) % 251);

					require(data[k * width + b] == expected, "sort payload");
				}
			}
			free(data);
			++cases;
		}
	}
	printf("QSORT: %u/%u sorted and complete\n", cases, cases);
}

static void additional_checks(void)
{
	char *end;

	require(strtold("123.5", &end) == 123.5L && *end == '\0', "floating-point conversion");
	char *text = NULL;

	require(setlocale(LC_ALL, "C.UTF-8") != NULL, "UTF-8 locale");
	require(swscanf(L"ABCD", L"%4mc", &text) == 1 && text != NULL
			&& memcmp(text, "ABCD", 4) == 0, "allocated wide formatted input");
	free(text);
	require(fnmatch("file-*.txt", "file-one.txt", 0) == 0, "fnmatch valid match");
	require(fnmatch("file-*.txt", "file-one.bin", 0) == FNM_NOMATCH, "fnmatch nonmatch");
	puts("ADDITIONAL: floatscan=PASS vfwscanf=PASS fnmatch=PASS");
}

static void file_checks(void)
{
	char dirname[] = "musl-126-XXXXXX";

	require(mkdtemp(dirname) != NULL, "create directory fixture");
	int dir = open(dirname, O_RDONLY | O_DIRECTORY);

	require(dir >= 0, "open directory fixture");
	int fd = openat(dir, "source", O_CREAT | O_EXCL | O_RDWR, 0600);

	require(fd >= 0, "create file fixture");
	require(readahead(fd, 0, 1) == 0, "readahead on a regular file");
	require(syscall(SYS_readahead, fd, 0L, (size_t)1) == 0, "readahead syscall");
	errno = 0;
	require(readahead(-1, 0, 1) == -1 && errno == EBADF, "readahead invalid descriptor");
	char a[] = "abc", b[] = "def";
	struct iovec vec[] = {{a, 3}, {b, 3}};

	require(pwritev2(fd, vec, 2, 0, 0) == 6, "pwritev2 normal write");
	char left[3] = {0}, right[3] = {0};
	struct iovec readvec[] = {{left, sizeof(left)}, {right, sizeof(right)}};

	require(preadv2(fd, readvec, 2, 0, 0) == 6
			&& memcmp(left, a, 3) == 0 && memcmp(right, b, 3) == 0,
			"preadv2 normal read");
	struct statx stx;

	require(statx(dir, "source", 0, STATX_BASIC_STATS, &stx) == 0
			&& (stx.stx_mask & STATX_SIZE) && stx.stx_size == 6, "statx size");
	require(fchmodat(dir, "source", 0640, 0) == 0, "fchmodat mode");
	errno = 0;
	int chmod_flags = fchmodat(dir, "source", 0600, AT_SYMLINK_NOFOLLOW);

	require(chmod_flags == 0 || (chmod_flags == -1 && errno == EOPNOTSUPP),
			"fchmodat flags");
	struct stat mode_state;

	require(fstat(fd, &mode_state) == 0
			&& (mode_state.st_mode & 0777) == (chmod_flags == 0 ? 0600 : 0640),
			"fchmodat resulting mode");
	require(renameat2(dir, "source", dir, "target", 0) == 0, "renameat2 normal rename");
	require(close(fd) == 0, "close file fixture");

	union { max_align_t alignment; unsigned char bytes[4096]; } entries;
	ssize_t got = posix_getdents(dir, entries.bytes, sizeof(entries.bytes), 0);

	require(got > 0 && (size_t)got <= sizeof(entries.bytes), "posix_getdents records");
	int found = 0;

	for (size_t offset = 0; offset < (size_t)got;) {
		const struct posix_dent *entry = (const void *)(entries.bytes + offset);
		const size_t name_offset = offsetof(struct posix_dent, d_name);

		require((size_t)got - offset > name_offset, "directory header length");
		require(entry->d_reclen > name_offset && entry->d_reclen <= (size_t)got - offset,
				"directory record length");
		require(memchr(entry->d_name, '\0', entry->d_reclen - name_offset) != NULL,
				"directory name terminator");
		if (strcmp(entry->d_name, "target") == 0)
			found = 1;
		offset += entry->d_reclen;
	}
	require(found, "directory entry target");

	fd = openat(dir, "target", O_RDWR | O_APPEND);
	require(fd >= 0, "open appended file");
	errno = 0;
	ssize_t ret = pwrite(fd, "X", 1, 0);

	require(ret == 1 || (ret == -1 && errno == EOPNOTSUPP), "pwrite append semantics");
	struct stat st;

	require(fstat(fd, &st) == 0 && st.st_size == 6, "pwrite did not append");
	char positioned = 0;

	require(pread(fd, &positioned, 1, 0) == 1 && positioned == (ret == 1 ? 'X' : 'a'),
			"pwrite preserved position semantics");
	char c = 'Y';
	struct iovec one = {&c, 1};

	errno = 0;
	ret = pwritev(fd, &one, 1, 1);
	require(ret == 1 || (ret == -1 && errno == EOPNOTSUPP), "pwritev append semantics");
	require(fstat(fd, &st) == 0 && st.st_size == 6, "pwritev did not append");
	require(pread(fd, &positioned, 1, 1) == 1 && positioned == (ret == 1 ? 'Y' : 'b'),
			"pwritev preserved position semantics");
	require(close(fd) == 0 && unlinkat(dir, "target", 0) == 0
			&& close(dir) == 0 && rmdir(dirname) == 0, "remove file fixtures");
	puts("FILES: preadv2=PASS pwritev2=PASS statx=PASS fchmodat=PASS");
	puts("FILES: renameat2=PASS getdents=PASS pwrite=PASS pwritev=PASS");
}

enum cancel_operation {
	CANCEL_WAIT4,
	CANCEL_WAITPID,
	CANCEL_PAUSE,
	CANCEL_PWRITE,
	CANCEL_PWRITEV,
	CANCEL_WAITID,
};

static const char *const cancel_names[] = {
	[CANCEL_WAIT4] = "wait4",
	[CANCEL_WAITPID] = "waitpid",
	[CANCEL_PAUSE] = "pause",
	[CANCEL_PWRITE] = "pwrite",
	[CANCEL_PWRITEV] = "pwritev",
	[CANCEL_WAITID] = "waitid",
};

struct cancellation {
	atomic_int ready;
	atomic_int go;
	atomic_int completed;
	enum cancel_operation operation;
	int fd;
	pid_t child;
	long call_result;
	int call_errno;
};

static void *cancel_worker(void *arg)
{
	struct cancellation *state = arg;

	atomic_store(&state->ready, 1);
	while (!atomic_load(&state->go))
		;
	char data = 'x';
	struct iovec one = {&data, 1};
	siginfo_t info;

	errno = 0;
	switch (state->operation) {
	case CANCEL_WAIT4:
		state->call_result = wait4(state->child, NULL, 0, NULL);
		break;
	case CANCEL_WAITPID:
		state->call_result = waitpid(state->child, NULL, 0);
		break;
	case CANCEL_PAUSE:
		state->call_result = pause();
		break;
	case CANCEL_PWRITE:
		state->call_result = pwrite(state->fd, &data, 1, 0);
		break;
	case CANCEL_PWRITEV:
		state->call_result = pwritev(state->fd, &one, 1, 0);
		break;
	case CANCEL_WAITID:
		state->call_result = waitid(P_PID, (id_t)state->child, &info, WEXITED);
		break;
	default:
		abort();
	}
	state->call_errno = errno;
	atomic_store(&state->completed, 1);
	return NULL;
}

static void cancel_require(int condition, const char *phase, int rc,
						   const struct cancellation *state)
{
	if (condition)
		return;

	int completed = atomic_load(&state->completed);

	fprintf(stderr, "FAIL: %s %s rc=%d completed=%d", phase,
			cancel_names[state->operation], rc, completed);
	if (completed)
		fprintf(stderr, " call_result=%ld call_errno=%d\n",
				state->call_result, state->call_errno);
	else
		fprintf(stderr, " call_result=not-returned\n");
	exit(1);
}

static void cancellation_checks(void)
{
	char name[] = "musl-cancel-XXXXXX";
	int fd = mkstemp(name);
	const enum cancel_operation pending[] = {
		CANCEL_WAIT4, CANCEL_WAITPID, CANCEL_PAUSE, CANCEL_PWRITE, CANCEL_PWRITEV
	};
	/* Native musl wait4 uses a normal syscall, so an already blocked
	 * wait4 is outside its cancellation-point contract.
	 */
	const enum cancel_operation blocked[] = {
		CANCEL_WAITPID, CANCEL_WAITID, CANCEL_PAUSE
	};

	require(fd >= 0 && unlink(name) == 0, "cancellation fixture");
	for (size_t i = 0; i < ARRAY_SIZE(pending); ++i) {
		struct cancellation state = { .operation = pending[i], .fd = fd, .child = -1 };
		pthread_t thread;
		int rc = pthread_create(&thread, NULL, cancel_worker, &state);

		cancel_require(rc == 0, "pending create", rc, &state);
		while (!atomic_load(&state.ready))
			;
		rc = pthread_cancel(thread);
		cancel_require(rc == 0, "pending request", rc, &state);
		atomic_store(&state.go, 1);
		void *result = NULL;

		rc = pthread_join(thread, &result);
		cancel_require(rc == 0 && result == PTHREAD_CANCELED
				&& !atomic_load(&state.completed),
				"pending join", rc, &state);
	}
	for (size_t i = 0; i < ARRAY_SIZE(blocked); ++i) {
		struct cancellation state = {
			.go = 1, .operation = blocked[i], .fd = fd, .child = -1
		};

		if (state.operation != CANCEL_PAUSE) {
			state.child = fork();
			cancel_require(state.child >= 0, "blocked fork", state.child, &state);
			if (state.child == 0) {
				const struct timespec delay = { .tv_sec = 1 };

				nanosleep(&delay, NULL);
				_exit(0);
			}
		}
		pthread_t thread;

		printf("CANCEL: blocked %s start\n", cancel_names[state.operation]);
		fflush(stdout);
		int rc = pthread_create(&thread, NULL, cancel_worker, &state);

		cancel_require(rc == 0, "blocked create", rc, &state);
		while (!atomic_load(&state.ready))
			;
		const struct timespec delay = { .tv_nsec = 20000000 };

		nanosleep(&delay, NULL);
		rc = pthread_cancel(thread);
		cancel_require(rc == 0, "blocked request", rc, &state);
		void *result = NULL;

		rc = pthread_join(thread, &result);
		cancel_require(rc == 0 && result == PTHREAD_CANCELED
				&& !atomic_load(&state.completed),
				"blocked join", rc, &state);
		if (state.child > 0) {
			pid_t reaped = waitpid(state.child, NULL, 0);

			cancel_require(reaped == state.child, "blocked reap", reaped, &state);
		}
	}
	require(close(fd) == 0, "close cancellation fixture");
	puts("CANCEL: pending wait4/waitpid/pause/pwrite/pwritev=5/5");
	puts("CANCEL: blocked waitpid/waitid/pause=3/3");
}

int main(void)
{
	syscall_checks();
	temporary_name_checks();
	process_clock_checks();
	prlimit_checks();
	mq_open_checks();
	mq_unlink_checks();
	mq_setattr_checks();
	mq_close_checks();
	alternate_stack_checks();
	range_sync_checks();
	process_vm_checks();
	queue_operation_checks();
	unsupported_interface_checks();
	memory_operation_checks();
	thread_interface_checks();
	aio_notification_checks();
	regex_checks();
	iconv_checks();
	sorting_checks();
	additional_checks();
	file_checks();
	cancellation_checks();
	return 0;
}
