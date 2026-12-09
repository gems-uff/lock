# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org/).

## 1.1.0 (2026-12-09)

- `lock extend --until`: moves the end of the active reservation to a later time (owner or administrator; only
  later, at most `MAX_DAYS` from now). Banner and end timer are swapped together and restored if the timer fails.
- `lock tune apply|restore|status|cpus`: optional preparation of the machine for timing, valid during a reservation:
  measurement cores chosen from the real topology (hybrid CPUs, sparse core ids), SMT sibling off, everything else
  (system, other users, new logins) confined with `AllowedCPUs`, turbo off, governor `performance`, timers and
  unattended-upgrades stopped, owner's processes out of swap, optional memory cap. Every change is recorded with its
  previous value in `/run/lock-tune.state` before it is made and undone by `restore`, `stop`, the end timer, a failure
  in the middle of `apply`, or a reboot. `tune status` checks that it still holds and reads frequency, temperature
  and throttling counters; `tune cpus` prints the CPUs in the `taskset` format.
- `lock tune apply` waits up to 10 min (checking every 5 s) for a running apt/dpkg instead of refusing at once, then
  refuses. The wait happens before the command lock is taken, so `start`, `stop` and the end timer are never blocked;
  once it holds the lock it checks again and refuses if apt came back. Ctrl-C during the wait leaves nothing changed.
- Warning 24 h before the end: `wall` to the owner's sessions and a mail to the owner's local account (a second
  transient timer, rescheduled by `extend`; a failure to send is only logged). `lock status` shows the time left and a
  summary of the preparation.
- `/var/log/lock.log`: one line per start, extend, stop, tune apply and tune restore.
- `lock help` is now the full manual (Portuguese); new settings `TUNE_KEEP_TIMERS`, `TUNE_MIN_REST`,
  `TUNE_MEM_RESERVE` (defaults in the script, so an existing `/etc/lock.conf` keeps working).
- The internal `stop --timer` and `stop --boot` now wait for the command lock (up to 120 s) instead of giving up, so
  a reservation always ends; user commands still refuse when another one is running.
- `start` refuses while a previous preparation was not undone. `install.sh` creates `/var/log/lock.log` and, on
  `--uninstall`, undoes an active preparation first.
- `lock tune restore --force` (administrators only): tries every item, lists what did not come back and discards the
  state. A plain restore treats a stopped timer or service that no longer exists or was masked as done (warning in
  the log) and handles `AllowedCPUs` with several ranges (systemd prints them separated by blanks).
- `extend` also needs the new end to be more than 1 min away (as `start` does); `stop` without a reservation but
  with a leftover preparation undoes it (owner or administrator); `--mem` has a floor of 512M.
- `tune status` no longer aborts when the temperature or a frequency cannot be read, and its exit code cannot wrap
  to 0 with 256 divergences; the pinned-process warning tolerates processes that vanish and forks once per process
  at most. The help and the example tell to start `tmux` pinned to the rest CPUs.
- `start` now does its slow checks (the 2 s CPU sample, `docker info`) before it takes the command lock and checks
  the essentials again once it has it, so a suspended `sudo` cannot hold the lock; if `stop --timer` still cannot
  get the lock in 120 s it schedules a new attempt in 1 min (`lock-stop-retry-*`, logged) instead of giving up. The
  `tune apply` traps also cover `SIGPIPE`, and `unattended-upgrades.service` is stopped with `--no-block`, so the
  lock is never held while systemd waits for an upgrade to finish.
- Not done, and why: confining the owner's own sessions to the rest by default is impossible without root (a process
  cannot leave its cgroup's cpuset, so `taskset` on the measurement CPUs would fail); the help tells the owner to
  pin the harness to the rest and each run to the measurement CPUs.

## 1.0.0 (2026-10-25)

First public release, in production on one lab server (Ubuntu 26.04) since 2026-10-25.

- `lock start --until`, `lock stop`, `lock status`, `lock --version`.
- Refuses to start when another reservation is active, or when other users are using CPU now, the GPU or Docker.
- sshd drop-in with `AllowUsers` and `Banner`, validated by `sshd -t`; motd and `wall` notices.
- Automatic end by a transient systemd timer (1 s accuracy) and cleanup at boot before sshd.
- Only the owner or an administrator may stop a reservation.
- `install.sh` with preflight checks, idempotent upgrades, `--uninstall`, `--purge` and `--dry-run`.
- Unit tests (bats, sandboxed), shellcheck, and an end-to-end test on the CI VM.
