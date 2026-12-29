// Energy, instructions and time of a command on macOS, by the kernel's own
// count for its process (work done by the hardware codecs is not in it).
//   clang -O2 energy.c -o /tmp/energy && /tmp/energy <command> [arguments]
#include <fcntl.h>
#include <libproc.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  pid_t child = fork();
  if (child == 0) {
    int quiet = open("/dev/null", O_WRONLY);
    dup2(quiet, 1);
    dup2(quiet, 2);
    execvp(argv[1], argv + 1);
    _exit(127);
  }
  struct timespec from, to;
  clock_gettime(CLOCK_MONOTONIC, &from);
  siginfo_t info;
  // The count is gone once the child is reaped.
  waitid(P_PID, child, &info, WEXITED | WNOWAIT);
  clock_gettime(CLOCK_MONOTONIC, &to);
  struct rusage_info_v6 use;
  if (proc_pid_rusage(child, RUSAGE_INFO_V6, (rusage_info_t *)&use)) {
    perror("proc_pid_rusage");
    return 1;
  }
  int status;
  waitpid(child, &status, 0);
  printf("%.1f mJ, %.2f Gins, %.0f ms, exit %d\n", use.ri_energy_nj / 1e6,
         use.ri_instructions / 1e9,
         (to.tv_sec - from.tv_sec) * 1e3 + (to.tv_nsec - from.tv_nsec) / 1e6,
         WEXITSTATUS(status));
  return WEXITSTATUS(status);
}
