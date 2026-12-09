# shellcheck shell=bash disable=SC2154  # $status, $output and $lines come from bats
# Shared setup for the unit tests: a sandbox root (LOCK_TEST_ROOT) with fake /etc, /proc and /run, and the
# test doubles of tests/stubs first in PATH. The script under test never touches the real system.

REPO=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
LOCK=$REPO/src/lock

setup() {
    if [ "$EUID" = 0 ]; then
        echo "run the unit tests as a regular user: the sandbox hook is ignored for root" >&2
        return 1
    fi
    R=$(mktemp -d)
    export LOCK_TEST_ROOT=$R LOCK_TEST_UID=0
    mkdir -p "$R"/etc/ssh/sshd_config.d "$R"/run "$R"/proc "$R"/var/spool/cron/crontabs "$R"/var/log "$R"/dev/pts "$R"/stub
    cat > "$R/etc/lock.conf" <<'EOF'
ADMINS="admin"
CPU_LIMIT=10
MAX_DAYS=14
TIMEZONE=America/Sao_Paulo
TIMEZONE_LABEL="hora de Brasília"
EOF
    cat > "$R/etc/passwd" <<'EOF'
admin:x:1000:1000:Ada Admin,,,:/home/admin:/bin/bash
alice:x:1001:1001:Alice Owner,,,:/home/alice:/bin/bash
bob:x:1002:1002:Bob Other:/home/bob:/bin/bash
carol:x:1003:1003::/home/carol:/bin/bash
EOF
    echo "0.10 0.20 0.30 1/100 123" > "$R/proc/loadavg"
    : > "$R/stub/ps"
    : > "$R/calls.log"
    export PATH="$REPO/tests/stubs:$PATH"
    unset SUDO_USER
}

teardown() {
    [ -n "${R:-}" ] && rm -rf "$R"
}

# GNU date, whatever the platform calls it
gdate() { if command -v gnudate >/dev/null 2>&1; then gnudate "$@"; else date "$@"; fi; }

# "YYYY-MM-DD HH:MM" in São Paulo time, $1 minutes from now
until_in() { TZ=America/Sao_Paulo gdate -d "+$1 min" '+%Y-%m-%d %H:%M'; }

# fake process: proc PID UID USER TICKS
proc() {
    mkdir -p "$R/proc/$1"
    echo "$1 (some cmd) S 1 1 1 0 -1 0 0 0 0 0 $4 0 0 0 20 0 1 0 100 0 0" > "$R/proc/$1/stat"
    echo "$1 $2 $3" >> "$R/stub/ps"
}

# make process $1 use $2 more ticks between the two CPU samples
burn() {
    cat >> "$R/stub/on_sleep" <<EOF
#!/bin/bash
f=$R/proc/$1/stat; read -r l < "\$f"; rest="\${l##*) }"; h="\${l%"\$rest"}"; set -- \$rest
echo "\$h\${*:1:11} \$((\${12} + $2)) \${*:13}" > "\$f"
EOF
    chmod +x "$R/stub/on_sleep"
}

# run lock as if called through sudo by $1
as() { local u=$1; shift; run env SUDO_USER="$u" "$LOCK" "$@"; }

start_reservation() { as "${1:-alice}" start --until "$(until_in 30)"; [ "$status" -eq 0 ]; }

calls() { cat "$R/calls.log"; }

# fails, showing the calls, unless a command matching the regex was called
assert_call() { grep -q "$1" "$R/calls.log" || { echo "no call matching '$1' in:" >&2; cat "$R/calls.log" >&2; return 1; }; }

# fails if a command matching the regex was called (a bare "! cmd" does not fail a bats test)
refute_call() {
    if grep -q "$1" "$R/calls.log"; then echo "unexpected call matching '$1':" >&2; grep "$1" "$R/calls.log" >&2; return 1; fi
}

# a fake /sys of one of the lab servers (see fake-sys.sh) and its memory
fake_sys() {
    bash "$REPO/tests/unit/fake-sys.sh" "$R/sys" "$1"
    case "$1" in
        pegasus) echo "MemTotal: 16310036 kB" ;;
        phoenix) echo "MemTotal: 32794960 kB" ;;
        griffin) echo "MemTotal: 131721552 kB" ;;
    esac > "$R/proc/meminfo"
    fake_kernel_hooks
}

# the kernel refuses writes to the cpufreq files of a CPU that is offline (EBUSY); this hook, run by lock after each
# write to a /sys file, imitates that when an "online" file changes
fake_kernel_hooks() {
    cat > "$R/stub/on_sys_write" <<'EOS'
#!/bin/bash
case "$1" in
    */cpu[0-9]*/online)
        d=${1%/online}/cpufreq
        [ -d "$d" ] || exit 0
        if [ "$(cat "$1")" = 0 ]; then chmod a-w "$d"/*; else chmod u+w "$d"/*; fi ;;
esac
EOS
    chmod +x "$R/stub/on_sys_write"
}

# active systemd timers and services: fake_timers a.timer b.timer ...
fake_timers() {
    local t
    for t in "$@"; do echo "$t loaded active waiting description of $t"; done > "$R/stub/timers"
    printf '%s\n' "$@" > "$R/stub/active"
}

# slices and scopes the fake systemd lists
fake_units() {
    {
        echo "init.scope loaded active running System and Service Manager"
        echo "system.slice loaded active active System Slice"
        echo "user.slice loaded active active User and Session Slice"
        echo "-.slice loaded active active Root Slice"
        echo "machine.slice loaded active active Virtual Machine and Container Slice"
        echo "system-getty.slice loaded active active Slice /system/getty"
    } > "$R/stub/units_top"
    {
        echo "user-1001.slice loaded active active User Slice of UID 1001"
        echo "user-1002.slice loaded active active User Slice of UID 1002"
        echo "user-1003.slice loaded active active User Slice of UID 1003"
        echo "user.slice loaded active active User and Session Slice"
    } > "$R/stub/slices"
}

# every file of the fake /sys with its content, to compare before and after
sys_snapshot() { (cd "$R/sys" && find . -type f | sort | while read -r f; do echo "$f=$(cat "$f")"; done); }

# one key of the tune state file
tstate() { awk -F= -v k="$1" '$1 == k { v = substr($0, length(k) + 2) } END { print v }' "$R/run/lock-tune.state"; }

# the standard scenario of the tune tests: Alice has a reservation on the fake machine $1
tune_setup() {
    fake_sys "${1:-phoenix}"
    fake_units
    fake_timers anacron.timer apt-daily.timer fstrim.timer sysstat-collect.timer logrotate.timer lock-stop.timer
    echo unattended-upgrades.service >> "$R/stub/active"
    start_reservation alice
    : > "$R/calls.log"
}

# fails if the fake systemd reports the unit as active
refute_active() { if grep -qxF "$1" "$R/stub/active"; then echo "$1 is still active" >&2; return 1; fi; }
