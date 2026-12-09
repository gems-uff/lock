# lock

[![CI](https://github.com/gems-uff/lock/actions/workflows/ci.yml/badge.svg)](https://github.com/gems-uff/lock/actions/workflows/ci.yml)

Exclusive reservations for people who measure running time on shared Linux servers.

Research labs share a few powerful machines. When someone needs to measure how long an experiment takes, anyone
else logging in and starting a job ruins the measurement. A shared calendar helps, but only if everybody checks it.
`lock` turns the calendar rule into something the machine enforces:

```console
$ sudo lock start --until "2026-11-03 18:00"
Reserva feita: Alice Silva (alice) até 03/11/2026 18:00 (hora de Brasília). Logins novos só para: admin alice.
```

While the reservation holds, new SSH logins are accepted only from the administrators and from the person who made
the reservation. Everyone else sees why they cannot get in:

```console
$ ssh bob@server
Alice Silva está medindo tempo em server até 03/11/2026 18:00 (hora de Brasília), conforme a agenda da máquina.
Em caso de urgência, fale com Alice Silva.
bob@server: Permission denied (publickey,password).
```

`lock` has two levels, and the second is optional. The reservation (`start`, `extend`, `stop`) only decides who may
log in. The preparation (`lock tune`) also readies the machine for timing: it reserves cores for the owner, confines
everything else to the remaining cores, turns the turbo off, sets the governor, stops the systemd timers and keeps
the owner's processes out of swap, and undoes all of it at the end. `lock` never runs the experiment itself and does
not touch environment variables: the owner pins each run to the reserved cores with `taskset`.

User-facing messages are in Brazilian Portuguese, the language of the lab where `lock` was born (GEMS, Universidade
Federal Fluminense). Translations are welcome.

## How it works

Any user of the machine can run `sudo lock`, without a password and without being in the `sudo` group. The installer
adds a sudoers rule for this one command (`/etc/sudoers.d/80-lock`); it grants nothing else. Nobody needs to ask an
administrator for permission to reserve the machine.

`sudo lock start --until "YYYY-MM-DD HH:MM"`

1. **Checks, never kills.** It refuses (exit code 1, saying why) if a reservation is already active, or if other
   users are using the CPU right now (sampled over 2 seconds; default limit 10 % of one core), have processes on
   the GPU (`nvidia-smi`, when present), or have Docker containers running. It also reports the load and who has
   sessions open. Open sessions and other users' crontabs are only warnings.
2. **Logins.** It writes `/etc/ssh/sshd_config.d/00-lock.conf` with `AllowUsers <admins> <owner>` and a `Banner`,
   validates it with `sshd -t` and reloads sshd. Sessions already open keep running. It never uses `/etc/nologin`,
   which would lock out the administrators too.
3. **Notice.** The login message (`/etc/update-motd.d/05-lock`) shows the reservation, and `wall` announces it.
4. **Guaranteed undo.** A systemd timer runs `lock stop` at the end time; `lock-cleanup.service` ends any
   reservation at boot, before sshd starts, so no reservation survives a reboot.

`sudo lock extend --until "YYYY-MM-DD HH:MM"` moves the end of the active reservation to a later time (never
earlier; at most `MAX_DAYS` from now, so a long campaign is extended again before each end). It swaps the banner
atomically and recreates the end timer, restoring both if the timer cannot be created; the preparation and the open
sessions are untouched. Only the owner or an administrator.

`sudo lock stop` undoes all of that, including the preparation, and is idempotent. Only the owner or an
administrator can stop a reservation. `lock status` (no sudo needed) shows whether there is a reservation, whose,
until when, how long is left and, if there is one, a summary of the preparation.

**Warning before the end.** When more than 24 h remain, a second transient timer (`lock-warn`) fires 24 h before the
end: it writes to the terminals of the owner's sessions and mails the owner's local account with `mail` (it goes
outside if the owner has a `~/.forward`; administrators get no copy). A failure to send is only logged. `extend`
reschedules it. **History.** Every start, extend, stop, tune apply and tune restore adds a line to `/var/log/lock.log`.

## Preparing the machine: `lock tune`

```console
$ sudo lock tune apply                       # defaults: 1 core, sibling off, confined, no turbo, performance...
$ lock tune status > tune.txt                # what was applied, whether it still holds, frequency and temperature
$ taskset -c "$(lock tune cpus)" python3 programa.py
$ taskset -c "$(lock tune cpus --rest)" ./harness.sh      # the driver of the runs stays outside the measurement CPUs
$ taskset -c "$(lock tune cpus --rest)" tmux new -s campanha   # same for tmux: everything started in it inherits the rest CPUs
$ sudo lock tune restore                     # or lock stop, or the end of the reservation, or a reboot
```

`lock help` is the full manual (in Portuguese). If apt or dpkg is running, `tune apply` waits up to 10 min (without holding the command lock) and then refuses. With a reservation active, `tune apply` (owner or administrator;
always for the owner of the reservation):

| Step | What it does | Options (default first) |
|---|---|---|
| CPUs | picks the highest-numbered fastest physical cores (P cores on hybrid CPUs), never core 0; the measurement CPU is the lower one of each core; at least `TUNE_MIN_REST` CPUs stay for the rest | `--cores N`, `--cpus LIST`; `--sibling off\|on` |
| Timers | stops every active systemd timer (apt, fstrim, logrotate...) and `unattended-upgrades`, except the end-of-reservation timers and `TUNE_KEEP_TIMERS` | `--timers stop\|keep`, `--keep-timer NAME` |
| Turbo | `intel_pstate/no_turbo` = 1 (or `cpufreq/boost` = 0) | `--turbo off\|keep` |
| Governor | `performance` on every CPU (`powersave` is not offered: with `intel_cpufreq` it pins the CPU to its minimum) | `--governor performance\|keep` |
| Confinement | `AllowedCPUs=<rest>` on `init.scope`, `system.slice`, other first-level slices and every user slice **except the owner's**, plus a drop-in so slices created later (new logins) are confined too; kernel workqueues move to the rest. Nothing is stopped or killed | `--confine on\|off` |
| Siblings | switches off the SMT sibling of each measurement CPU | `--sibling off\|on` |
| Memory | `MemorySwapMax=0` (and `MemoryMax`) on the owner's user slice | `--swap off\|on`, `--mem SIZE\|none` |

Every value is validated before any effect (regular expressions and ranges; `--keep-timer` must be an active timer
that systemd itself listed). Every change is written to `/run/lock-tune.state` (readable by all, `key=value`) before it
is made, together with the previous value; `tune restore`, `stop`, the end timer and any reboot (`/run` is volatile)
put everything back, and a failure in the middle of `apply` undoes what was done. Applying again with the same options
only redoes what drifted; with different options it asks for a `restore` first. Hardware controls the machine lacks
are recorded as unavailable and skipped with a warning. `tune status` exits 0 when the preparation is applied and
still holds and 1 otherwise (`-q`: only the exit code; `--load` also samples other users' CPU), which lets a harness
discard runs made without it. If a `restore` cannot finish (an item that has no way back), an administrator can run
`sudo lock tune restore --force`: it tries everything, lists what did not come back and discards the state anyway. A
timer or service that vanished or was masked since the `apply` counts as undone, with a warning in the log.

The owner is exempt from the confinement on purpose: a process cannot leave its cgroup's `cpuset` without root, so
if the owner's own sessions were confined to the rest, `taskset -c <measurement CPUs>` would fail with "Invalid
argument". The guarantee is that only the owner's processes *can* use the measurement CPUs; which ones do is the
owner's choice (`taskset`, `os.sched_setaffinity`). With rootless Docker, use `docker exec ctr taskset -c ...`.

The owner is the user who ran `sudo` (`$SUDO_USER`), never a name typed on the command line; the banner shows the
full name from the GECOS field. `--until` is always read in the configured time zone (default
`America/Sao_Paulo`), whatever the machine's own time zone is.

## Requirements

- Linux with systemd (Ubuntu 26.04 is the target; the end-to-end test also runs on Ubuntu 24.04).
- OpenSSH with `Include /etc/ssh/sshd_config.d/*.conf` at the top of `sshd_config` (the default since Ubuntu
  20.04 and Debian 11), and no other `AllowUsers`, `AllowGroups`, `DenyUsers`, `DenyGroups`, `Banner` or `Match`.
- bash, GNU date (on Ubuntu 26.04 the uutils `date` is the default; `lock` uses `gnudate` when it exists), sudo or
  sudo-rs, `flock`, `loginctl`.
- `pgrep` and `timeout` (procps, coreutils), and for `lock tune` cgroup v2 with systemd.
- Optional: `nvidia-smi`, `docker`, `update-motd` (Ubuntu's dynamic login message), `mail` (the 24 h warning).

## Installation

```sh
git clone https://github.com/gems-uff/lock.git
cd lock
sudo ./install.sh --check                  # preflight only; changes nothing
sudo ./install.sh --admins "alice bob"     # first install
```

The installer checks the requirements and the sshd configuration, then installs:

| File | Purpose |
|---|---|
| `/usr/local/bin/lock` | the command |
| `/etc/lock.conf` | administrators and limits; written on the first install and never overwritten (new keys have defaults in the script) |
| `/var/log/lock.log` | history of reservations and preparations (created empty, readable by all, kept on upgrade) |
| `/etc/sudoers.d/80-lock` | lets every user run `lock`, and only `lock`, as root without a password (validated with `visudo`) |
| `/etc/update-motd.d/05-lock` | shows an active reservation at login |
| `/etc/systemd/system/lock-cleanup.service` | ends any reservation at boot, before sshd |

Upgrade with `git pull && sudo ./install.sh` (keeps `/etc/lock.conf`). Remove with `sudo ./install.sh --uninstall`,
which ends an active reservation first; add `--purge` to remove `/etc/lock.conf` too. `--dry-run` prints what
would be done.

Keep at least one administrator: they can always log in to undo a reservation.

## Configuration

`/etc/lock.conf` is sourced by the script:

| Variable | Default | Meaning |
|---|---|---|
| `ADMINS` | set by `--admins` | always allowed to log in; may stop anyone's reservation |
| `CPU_LIMIT` | `10` | % of one core used by other users, summed, from which `start` refuses |
| `MAX_DAYS` | `14` | longer reservations are rejected as typos |
| `TIMEZONE` | `America/Sao_Paulo` | zone in which `--until` is read and shown |
| `TIMEZONE_LABEL` | `hora de Brasília` | how that zone is named in messages |
| `TUNE_KEEP_TIMERS` | `sysstat-collect.timer` | timers that `tune apply` never stops (space-separated) |
| `TUNE_MIN_REST` | `2` | CPUs that must remain for the rest of the system |
| `TUNE_MEM_RESERVE` | `4G` | memory that `--mem` must leave to the system |

## What lock does not cover

- Sessions that were already open, their `tmux`/`screen` sessions, and crontabs keep running (`start` lists them;
  `tune apply` confines them to the rest of the CPUs).
- Processes started later by the owner or the administrators, and the owner's own processes that are not pinned.
- Cache, memory bandwidth, disk and GPU are shared, and interrupts and kernel threads may still land on the
  measurement CPUs: `tune` does not isolate them.
- Logins that do not go through sshd (local console, display managers).
- Containers or services started by root.
- Root can do anything; `lock` is a coordination tool, not a security boundary against administrators.

## Security notes

- The sudoers rule lets every user run `/usr/local/bin/lock` as root with any arguments. The script parses its
  arguments strictly, accepts `--until` only as `YYYY-MM-DD HH:MM`, and refuses the internal `stop --timer` and
  `stop --boot` modes when called through sudo.
- sudo resets the environment, and the test hook (`LOCK_TEST_ROOT`) is ignored whenever the script really runs as
  root.
- The sshd change is applied only if `sshd -t` accepts it; otherwise it is rolled back.
- `extend` and `tune` run as root for any user, so they never run a command or a path given by the caller: options
  are validated by regular expression and range before any effect, `/sys` paths are built from validated integers,
  unit names come from systemd itself, nothing goes through `eval`, and `tune` launches no process. Stopping or
  restoring someone else's reservation or preparation needs the owner or an administrator. The internal modes
  (`stop --timer`, `stop --boot`, `warn --timer`) are refused through sudo.

## Development

```sh
make test          # unit tests with bats, in a sandbox (regular user; no root, no real sshd)
make lint          # shellcheck
make docker-test   # both, inside an Ubuntu 26.04 container (UBUNTU=24.04 to try another release)
```

The unit tests (`tests/unit`) run `src/lock` against a fake root (`LOCK_TEST_ROOT`) with fake `/etc`, `/proc` and
`/run`, `/sys` (a fake of each of the three lab servers, `tests/unit/fake-sys.sh`) and `/var/log`, and with test
doubles for `sshd`, `systemctl`, `systemd-run`, `docker`, `nvidia-smi`, `ps`, `pgrep`, `mail` and others
(`tests/stubs`). The design of `extend` and `tune`, with the topology of the three servers, is in
`docs/design-extend-tune.md`. The end-to-end test (`tests/integration/run.sh`, `make e2e`) installs `lock` on a disposable VM,
creates users and keys, and checks real SSH logins, sudo, the timers, `extend`, a `tune apply`/`restore` with real
cgroups, the boot cleanup and the uninstall. It refuses
to run unless `LOCK_E2E=1`: **never run it on a real server.** CI runs the unit tests on Ubuntu 26.04 and the end-to-end test on a 24.04 VM, on every push.

## License

MIT; see [LICENSE](LICENSE).
