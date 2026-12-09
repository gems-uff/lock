#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031  # single quotes: commands run by failing_step; bats runs each test in a subshell
# Unit tests of lock tune against fake /sys, systemctl and friends of the three lab servers (see helper.bash and
# fake-sys.sh). Run with: make test

load helper

# ---------------------------------------------------------------- refusals before any effect

@test "tune apply needs a reservation" {
    fake_sys phoenix
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"não há reserva ativa"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
}

@test "tune apply and restore need root" {
    tune_setup
    LOCK_TEST_UID=1001 as alice tune apply
    [ "$status" -eq 1 ]; [[ "$output" == *"rode com sudo"* ]]
    LOCK_TEST_UID=1001 as alice tune restore
    [ "$status" -eq 1 ]; [[ "$output" == *"rode com sudo"* ]]
}

@test "tune apply by a third party is refused; by an administrator it prepares the owner's reservation" {
    tune_setup
    as bob tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"a reserva é de Alice Owner (alice)"*"preparar a máquina"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    as admin tune apply
    [ "$status" -eq 0 ]
    [ "$(tstate dono)" = alice ]
    [ "$(tstate aplicado_por)" = admin ]
    [ "$(tstate dono_uid)" = 1001 ]
}

@test "tune apply refuses invalid options and changes nothing" {
    tune_setup
    before=$(sys_snapshot)
    bad() { as alice tune apply "$@"; [ "$status" -eq 1 ] || { echo "accepted: $*" >&2; return 1; }; }
    bad --cores 0;   [[ "$output" == *"--cores: um número de 1 a 99"* ]]
    bad --cores 100; bad --cores abc; bad --cores "1;rm -rf /"
    bad --cpus "5;rm"; [[ "$output" == *"--cpus: uma lista"* ]]
    bad --cpus "4-5"; bad --cpus "5,"; bad --cpus '$(id)'
    bad --sibling maybe; [[ "$output" == *"--sibling: off ou on"* ]]
    bad --confine yes; bad --turbo on; bad --governor powersave; [[ "$output" == *"--governor: performance ou keep"* ]]
    bad --timers pause; bad --swap maybe
    bad --mem 0G; bad --mem 28; bad --mem 28T; bad --mem -1G; bad --mem "1G;id"
    bad --keep-timer "x;rm -rf /"; bad --keep-timer fstrim; bad --keep-timer "../x.timer"
    bad --keep-timer nao-ativo.timer; [[ "$output" == *"não é um timer ativo"* ]]
    bad --cores 1 --cores 2; [[ "$output" == *"--cores repetido"* ]]
    bad --turbo off --turbo keep
    bad --cores 1 --cpus 5; [[ "$output" == *"use --cores ou --cpus, não os dois"* ]]
    bad --frobnicate 1; [[ "$output" == *"opção desconhecida: --frobnicate"* ]]
    bad --cores; [[ "$output" == *"--cores precisa de um valor"* ]]
    bad stop
    [ "$(sys_snapshot)" = "$before" ]
    [ ! -e "$R/run/lock-tune.state" ]
    refute_call "set-property"
    refute_call "systemctl stop"
    refute_call "^wall"
}

@test "tune apply refuses --mem below 512M" {
    tune_setup phoenix
    as alice tune apply --mem 100M
    [ "$status" -eq 1 ]; [[ "$output" == *"--mem: o mínimo é 512M"* ]]
    as alice tune apply --mem 511M
    [ "$status" -eq 1 ]
    [ ! -e "$R/run/lock-tune.state" ]
    as alice tune apply --mem 512M
    [ "$status" -eq 0 ]
}

@test "tune apply refuses --mem above the machine's limit" {
    tune_setup phoenix                       # 32027 MiB, minus 4G for the system: 27G fits, 28G does not
    as alice tune apply --mem 28G
    [ "$status" -eq 1 ]
    [[ "$output" == *"--mem 28G passa do teto desta máquina"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    as alice tune apply --mem 27G
    [ "$status" -eq 0 ]
}

@test "tune apply refuses while apt or dpkg keeps running past the wait" {
    tune_setup
    export LOCK_TEST_APT_WAIT=10
    echo "apt-get|apt-get install foo" > "$R/stub/procs"
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"o apt está rodando (processo apt/dpkg); esperando até 0 min..."* ]]
    [[ "$output" == *"o apt ou o dpkg continua rodando depois de 0 min"* ]]
    [ "$(grep -c '^sleep 5$' "$R/calls.log")" -eq 2 ]             # 10 s limit, one check every 5 s
    echo "unattended-upgr|/usr/bin/python3 /usr/bin/unattended-upgrade" > "$R/stub/procs"
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"o apt ou o dpkg continua rodando"* ]]
    : > "$R/stub/procs"
    echo apt-daily.service >> "$R/stub/active"
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"(apt-daily.service)"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    refute_call "systemctl stop"
}

@test "tune apply waits for apt to go idle, then goes on" {
    tune_setup
    export LOCK_TEST_APT_WAIT=60
    echo "dpkg|/usr/bin/dpkg --configure -a" > "$R/stub/procs"
    cat > "$R/stub/on_sleep" <<EOF
#!/bin/bash
n=\$(cat "$R/nsleep" 2>/dev/null || echo 0); echo \$((n + 1)) > "$R/nsleep"
[ \$((n + 1)) -ge 3 ] && : > "$R/stub/procs"
exit 0
EOF
    chmod +x "$R/stub/on_sleep"
    as alice tune apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"o apt está rodando (processo apt/dpkg); esperando até 1 min..."* ]]
    [ "$(cat "$R/nsleep")" -ge 3 ]       # later sleeps (CPU sampling) count too
    [ -e "$R/run/lock-tune.state" ]
}

@test "tune apply does not hold the command lock while it waits for apt" {
    tune_setup
    export LOCK_TEST_APT_WAIT=15
    echo "apt|apt upgrade" > "$R/stub/procs"
    cat > "$R/stub/on_sleep" <<EOF
#!/bin/bash
if flock -n "$R/run/lock-cmd.lock" true; then echo free >> "$R/lockprobe"; else echo held >> "$R/lockprobe"; fi
exit 0
EOF
    chmod +x "$R/stub/on_sleep"
    as alice tune apply
    [ "$status" -eq 1 ]
    [ "$(grep -c free "$R/lockprobe")" -eq 3 ]
    [ "$(grep -c held "$R/lockprobe")" -eq 0 ]
}

@test "the idle unattended-upgrade-shutdown daemon does not count as a running upgrade" {
    tune_setup
    echo "unattended-upgr|/usr/bin/python3 /usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal" > "$R/stub/procs"
    as alice tune apply
    [ "$status" -eq 0 ]
    [ -e "$R/run/lock-tune.state" ]
}

@test "start refuses while an old preparation was not undone" {
    tune_setup
    as alice tune apply
    rm "$R/etc/lock.state"                   # as if the end of the reservation had lost the restore
    as bob start --until "$(until_in 30)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Sobrou um preparo (tune)"*"sudo lock tune restore"* ]]
}

# ---------------------------------------------------------------- choice of CPUs

cpus_of() { as alice tune apply "$@"; [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }; echo "$(tstate cpus_medicao) | $(tstate cpus_desligadas) | $(tstate cpus_resto)"; }

@test "default choice on the three servers" {
    tune_setup pegasus;  [ "$(cpus_of)" = "3 | 7 | 0-2,4-6" ]
    [ "$(tr -d '\n' < "$R/sys/devices/virtual/workqueue/cpumask")" = 77 ]
    teardown; setup
    tune_setup phoenix;  [ "$(cpus_of)" = "5 | 11 | 0-4,6-10" ]
    [ "$(tr -d '\n' < "$R/sys/devices/virtual/workqueue/cpumask")" = 7df ]
    teardown; setup
    tune_setup griffin;  [ "$(cpus_of)" = "14 | 15 | 0-13,16-31" ]
    [ "$(tr -d '\n' < "$R/sys/devices/virtual/workqueue/cpumask")" = ffff3fff ]
}

@test "--cores picks the highest cores, never core 0, and stops at the number of eligible cores" {
    tune_setup pegasus
    as alice tune apply --cores 4
    [ "$status" -eq 1 ]; [[ "$output" == *"--cores 4: só há 3 núcleos elegíveis"* ]]
    [ "$(cpus_of --cores 3)" = "1-3 | 5-7 | 0,4" ]
}

@test "--cores on the hybrid server uses only P cores, whatever the sparse core_id" {
    tune_setup griffin
    as alice tune apply --cores 8
    [ "$status" -eq 1 ]; [[ "$output" == *"--cores 8: só há 7 núcleos elegíveis (núcleos P)"* ]]
    [ "$(cpus_of --cores 3)" = "10,12,14 | 11,13,15 | 0-9,16-31" ]
}

@test "--sibling on keeps the sibling and gives it to the measurement set" {
    tune_setup phoenix
    [ "$(cpus_of --cores 2 --sibling on)" = "4-5,10-11 |  | 0-3,6-9" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 1 ]
}

@test "--cpus takes a list, one CPU per core, never core 0, and warns about E cores" {
    tune_setup phoenix
    [ "$(cpus_of --cpus 4)" = "4 | 10 | 0-3,5-9,11" ]
    as alice tune restore
    [ "$(cpus_of --cpus 11)" = "11 | 5 | 0-4,6-10" ]
    as alice tune restore
    as alice tune apply --cpus 5,11
    [ "$status" -eq 1 ]; [[ "$output" == *"duas CPUs do mesmo núcleo"* ]]
    as alice tune apply --cpus 0
    [ "$status" -eq 1 ]; [[ "$output" == *"é o núcleo 0"* ]]
    as alice tune apply --cpus 6
    [ "$status" -eq 1 ]; [[ "$output" == *"é o núcleo 0"* ]]
    as alice tune apply --cpus 12
    [ "$status" -eq 1 ]; [[ "$output" == *"a CPU 12 não existe"* ]]
    teardown; setup
    tune_setup griffin
    [ "$(cpus_of --cpus 8,10)" = "8,10 | 9,11 | 0-7,12-31" ]
    as alice tune restore
    as alice tune apply --cpus 20
    [ "$status" -eq 0 ]
    [[ "$output" == *"a CPU 20 é de um núcleo E"* ]]
}

@test "at least TUNE_MIN_REST CPUs stay for the rest of the system" {
    tune_setup phoenix
    as alice tune apply --cores 5 --sibling on
    [ "$status" -eq 0 ]                      # R = 0,6: exactly 2
    as alice tune restore
    echo "TUNE_MIN_REST=3" >> "$R/etc/lock.conf"
    as alice tune apply --cores 5
    [ "$status" -eq 1 ]
    [[ "$output" == *"sobrariam só 2 CPUs para o resto do sistema (mínimo 3)"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
}

@test "a sibling that was already off is not ours: the core stays eligible and restore does not switch it on" {
    tune_setup phoenix
    c=$R/sys/devices/system/cpu
    echo 0 > "$c/cpu11/online"; echo 0-10 > "$c/online"; echo 11 > "$c/offline"
    rm -r "$c/cpu11/topology"; echo 5 > "$c/cpu5/topology/thread_siblings_list"
    [ "$(cpus_of)" = "5 |  | 0-4,6-10" ]
    as alice tune restore
    [ "$status" -eq 0 ]
    [ "$(cat "$c/cpu11/online")" = 0 ]
}

# ---------------------------------------------------------------- effects

@test "apply with the defaults changes exactly what the design says (phoenix)" {
    tune_setup phoenix
    as alice tune apply
    [ "$status" -eq 0 ]
    c=$R/sys/devices/system/cpu
    [ "$(cat "$c/intel_pstate/no_turbo")" = 1 ]
    for n in 0 1 2 3 4 5 6 7 8 9 10 11; do [ "$(cat "$c/cpu$n/cpufreq/scaling_governor")" = performance ]; done
    [ "$(cat "$c/cpu11/online")" = 0 ]
    [ "$(cat "$c/cpu5/online")" = 1 ]
    for u in init.scope system.slice machine.slice user-1002.slice user-1003.slice; do
        assert_call "^systemctl set-property --runtime $u AllowedCPUs=0-4,6-10$"
    done
    refute_call "set-property --runtime user-1001.slice AllowedCPUs"   # the owner is not confined
    refute_call "set-property --runtime user.slice"
    refute_call "set-property --runtime system-getty.slice"
    assert_call "^systemctl set-property --runtime user-1001.slice MemorySwapMax=0$"
    assert_call "^systemctl daemon-reload$"
    grep -qx "AllowedCPUs=0-4,6-10" "$R/run/systemd/system/user-.slice.d/40-lock-tune.conf"
    grep -qx "AllowedCPUs=" "$R/run/systemd/system/user-1001.slice.d/40-lock-tune.conf"
    grep -qx "MemorySwapMax=0" "$R/run/systemd/system/user-1001.slice.d/41-lock-tune-mem.conf"
    for t in anacron.timer apt-daily.timer fstrim.timer logrotate.timer; do assert_call "^systemctl stop $t$"; done
    assert_call "^systemctl stop --no-block unattended-upgrades.service$"     # stopping it can wait 30 min: never block while holding the lock
    refute_call "^systemctl stop unattended-upgrades.service$"
    refute_call "systemctl stop sysstat-collect.timer"                 # TUNE_KEEP_TIMERS default
    refute_call "systemctl stop lock-stop.timer"
    assert_call "^wall Alice Owner preparou testhost para medir tempo; processos de outros usuários ficam nas CPUs 0-4,6-10"
    [[ "$output" == *"CPUs de medição: 5 (CPUs irmãs desligadas: 11)"* ]]
    [[ "$output" == *'taskset -c "$(lock tune cpus)"'* ]]
    [ "$(tstate passo)" = completo ]
    [ "$(tstate versao)" = 1 ]
    [ "$(tstate maquina)" = testhost ]
    [ "$(tstate opcoes)" = "--cores 1 --sibling off --confine on --turbo off --governor performance --timers stop --swap off --mem none" ]
    [ "$(tstate turbo_antes)" = 0 ]
    [ "$(tstate workqueue_antes)" = fff ]
    grep -q "| tune apply | dono=alice reaplicado=0 opcoes=\[--cores 1" "$R/var/log/lock.log"
}

@test "the order of apply is timers, turbo, governor, confinement, siblings" {
    tune_setup phoenix
    as alice tune apply
    [ "$status" -eq 0 ]
    grep -n -E '^(timer_parado|turbo_antes|governor=|confinar|desligada|workqueue_antes|memoria_antes|passo)' "$R/run/lock-tune.state" | cut -d= -f1 | sed 's/^[0-9]*://' | uniq > "$R/order"
    [ "$(tr '\n' ' ' < "$R/order")" = "timer_parado turbo_antes governor confinar desligada workqueue_antes memoria_antes passo " ]
}

@test "--confine off, --timers keep, --turbo keep, --governor keep, --swap on: apply only switches the sibling off" {
    tune_setup phoenix
    before=$(sys_snapshot)
    as alice tune apply --confine off --timers keep --turbo keep --governor keep --swap on
    [ "$status" -eq 0 ]
    refute_call "set-property"
    refute_call "systemctl stop"
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 0 ]
    [ "$(cat "$R/sys/devices/virtual/workqueue/cpumask")" = fff ]
    [ ! -e "$R/run/systemd/system/user-.slice.d" ]
    as alice tune restore
    [ "$(sys_snapshot)" = "$before" ]
}

@test "--keep-timer and TUNE_KEEP_TIMERS keep timers running; the end of the reservation is never stopped" {
    tune_setup phoenix
    echo 'TUNE_KEEP_TIMERS="anacron.timer"' >> "$R/etc/lock.conf"
    as alice tune apply --keep-timer fstrim.timer --keep-timer fstrim.timer
    [ "$status" -eq 0 ]
    refute_call "systemctl stop anacron.timer"
    refute_call "systemctl stop fstrim.timer"
    refute_call "systemctl stop lock-stop.timer"
    assert_call "^systemctl stop logrotate.timer$"
    assert_call "^systemctl stop sysstat-collect.timer$"      # the config replaced the default
    [ "$(tstate opcoes)" = "--cores 1 --sibling off --confine on --turbo off --governor performance --timers stop --swap off --mem none --keep-timer fstrim.timer" ]
}

@test "--mem sets MemoryMax together with the swap limit and drops them again" {
    tune_setup phoenix
    as alice tune apply --mem 20G
    [ "$status" -eq 0 ]
    assert_call "^systemctl set-property --runtime user-1001.slice MemoryMax=20G MemorySwapMax=0$"
    grep -qx "MemoryMax=20G" "$R/run/systemd/system/user-1001.slice.d/41-lock-tune-mem.conf"
    as alice tune restore
    [ "$status" -eq 0 ]
    assert_call "^systemctl set-property --runtime user-1001.slice MemoryMax=infinity MemorySwapMax=infinity$"
    [ ! -e "$R/run/systemd/system/user-1001.slice.d" ]
    [ ! -e "$R/run/systemd/system.control/user-1001.slice.d/50-MemoryMax.conf" ]
}

@test "controls that the machine lacks are recorded and skipped with a warning" {
    tune_setup phoenix
    rm "$R/sys/devices/system/cpu/intel_pstate/no_turbo"
    rm -r "$R"/sys/devices/system/cpu/cpu*/cpufreq
    as alice tune apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"não tem controle de turbo"* ]]
    [[ "$output" == *"sem cpufreq nesta máquina"* ]]
    [ "$(tstate turbo_controle)" = indisponivel ]
    as alice tune restore
    [ "$status" -eq 0 ]
}

@test "turbo is switched through cpufreq/boost where there is no intel_pstate" {
    tune_setup phoenix
    c=$R/sys/devices/system/cpu
    rm "$c/intel_pstate/no_turbo"; mkdir -p "$c/cpufreq"; echo 1 > "$c/cpufreq/boost"
    as alice tune apply
    [ "$status" -eq 0 ]
    [ "$(cat "$c/cpufreq/boost")" = 0 ]
    as alice tune restore
    [ "$(cat "$c/cpufreq/boost")" = 1 ]
}

@test "CPU use and pinned processes of others are warnings, never refusals" {
    tune_setup phoenix
    proc 500 1002 bob 0; burn 500 200
    mkdir -p "$R/proc/600"
    printf 'Name:\tx\nUid:\t1002\t1002\t1002\t1002\nCpus_allowed_list:\t5\n' > "$R/proc/600/status"
    echo "600 1002 bob" >> "$R/stub/ps"
    as alice tune apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"outros usuários estão usando CPU agora (100% de um núcleo: bob=100%); vão para as CPUs 0-4,6-10"* ]]
    [[ "$output" == *"1 processos de outros estão fixados só em CPUs de medição ou desligadas"*"bob(pid 600)"* ]]
}

@test "the pinned-process warning survives a /proc/PID that cannot be read" {
    tune_setup phoenix
    mkdir -p "$R/proc/590" "$R/proc/600"
    printf 'Name:\tx\nUid:\t1002\t1002\t1002\t1002\nCpus_allowed_list:\t5\n' > "$R/proc/590/status"
    chmod 000 "$R/proc/590/status"           # the process vanished (or is unreadable) between the glob and the read
    printf 'Name:\tx\nUid:\t1002\t1002\t1002\t1002\nCpus_allowed_list:\t5\n' > "$R/proc/600/status"
    echo "600 1002 bob" >> "$R/stub/ps"
    as alice tune apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 processos de outros estão fixados só em CPUs de medição ou desligadas"*"bob(pid 600)"* ]]
}

# ---------------------------------------------------------------- restore

@test "restore gives back exactly the previous values (pegasus: schedutil, no EPP)" {
    tune_setup pegasus
    before=$(sys_snapshot)
    active_before=$(sort "$R/stub/active")
    as alice tune apply
    [ "$status" -eq 0 ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu2/cpufreq/scaling_governor")" = performance ]
    [ "$(sys_snapshot)" != "$before" ]
    as alice tune restore
    [ "$status" -eq 0 ]
    [[ "$output" == *"Preparo desfeito"* ]]
    [ "$(sys_snapshot)" = "$before" ]
    [ ! -e "$R/run/lock-tune.state" ]
    [ ! -e "$R/run/systemd/system" ] || [ -z "$(find "$R/run/systemd/system" -type f)" ]
    [ -z "$(find "$R/run/systemd/system.control" -name '50-*.conf' 2>/dev/null)" ]
    [ "$(sort "$R/stub/active")" = "$active_before" ]
    [ "$(systemctl show -p AllowedCPUs --value system.slice)" = "" ]
    [ "$(systemctl show -p MemorySwapMax --value user-1001.slice)" = infinity ]
    assert_call "^systemctl set-property --runtime system.slice AllowedCPUs=$"
    grep -q "| tune restore | dono=alice ok" "$R/var/log/lock.log"
}

@test "restore gives back the governor and the EPP (phoenix)" {
    tune_setup phoenix
    before=$(sys_snapshot)
    as alice tune apply
    as alice tune restore
    [ "$(sys_snapshot)" = "$before" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu7/cpufreq/scaling_governor")" = powersave ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu7/cpufreq/energy_performance_preference")" = balance_performance ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 1 ]
}

@test "restore also restores the governor of the CPU it switched off" {
    tune_setup phoenix
    as alice tune apply
    as alice tune restore
    [ "$status" -eq 0 ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/cpufreq/scaling_governor")" = powersave ]
}

@test "restore twice and restore without a preparation do nothing" {
    tune_setup phoenix
    as alice tune restore
    [ "$status" -eq 0 ]; [ "$output" = "Nenhum preparo aplicado (nada a desfazer)." ]
    as alice tune apply
    as alice tune restore
    as alice tune restore
    [ "$status" -eq 0 ]; [ "$output" = "Nenhum preparo aplicado (nada a desfazer)." ]
}

@test "restore is for the owner or an administrator, also after the reservation ended" {
    tune_setup phoenix
    as alice tune apply
    as bob tune restore
    [ "$status" -eq 1 ]; [[ "$output" == *"o preparo é de alice"* ]]
    [ -e "$R/run/lock-tune.state" ]
    rm "$R/etc/lock.state"                   # a reservation lost without its restore
    as admin tune restore
    [ "$status" -eq 0 ]
    [ ! -e "$R/run/lock-tune.state" ]
}

@test "a restore that fails keeps the state and says what to do; running it again finishes" {
    tune_setup phoenix
    as alice tune apply
    chmod 444 "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    as alice tune restore
    [ "$status" -eq 1 ]
    [[ "$output" == *"não consegui restaurar o governor da CPU 3"* ]]
    [[ "$output" == *"Rode de novo: sudo lock tune restore"* ]]
    [ -e "$R/run/lock-tune.state" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu4/cpufreq/scaling_governor")" = powersave ]   # the others were still restored
    chmod 644 "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    as alice tune restore
    [ "$status" -eq 0 ]
    [ ! -e "$R/run/lock-tune.state" ]
}

@test "restore treats a timer that vanished or was masked as done, with a warning in the log" {
    tune_setup phoenix
    as alice tune apply
    echo not-found > "$R/stub/prop_anacron.timer_LoadState"
    echo masked > "$R/stub/prop_fstrim.timer_LoadState"
    printf '%s\n' "systemctl start anacron.timer" "systemctl start fstrim.timer" > "$R/stub/systemctl_fail"
    as alice tune restore
    [ "$status" -eq 0 ]
    [[ "$output" == *"anacron.timer não existe mais ou foi mascarado"* ]]
    [[ "$output" == *"fstrim.timer não existe mais ou foi mascarado"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    grep -q "| aviso | restore: anacron.timer sumiu" "$R/var/log/lock.log"
}

@test "restore still fails for a timer that exists but does not start" {
    tune_setup phoenix
    as alice tune apply
    echo "systemctl start anacron.timer" > "$R/stub/systemctl_fail"
    as alice tune restore
    [ "$status" -eq 1 ]
    [[ "$output" == *"não consegui religar anacron.timer"* ]]
    [ -e "$R/run/lock-tune.state" ]
}

@test "AllowedCPUs with several ranges (blank separated in systemctl show) is stored with commas and restored" {
    tune_setup phoenix
    echo "0-3 5-7" > "$R/stub/prop_system.slice_AllowedCPUs"
    as alice tune apply
    [ "$status" -eq 0 ]
    grep -qx "confinar=system.slice|0-3,5-7|0" "$R/run/lock-tune.state"
    as alice tune restore
    [ "$status" -eq 0 ]
    [ "$(cat "$R/stub/prop_system.slice_AllowedCPUs")" = "0-3,5-7" ]
    [ ! -e "$R/run/lock-tune.state" ]
}

@test "a state file written with blank separated ranges is still restored and checked" {
    tune_setup phoenix
    as alice tune apply
    sed -i 's/^confinar=system.slice|.*|0$/confinar=system.slice|0-3 5-7|0/' "$R/run/lock-tune.state"
    as alice tune restore
    [ "$status" -eq 0 ]
    [ "$(cat "$R/stub/prop_system.slice_AllowedCPUs")" = "0-3,5-7" ]
}

@test "restore --force tries everything, lists what did not come back and discards the state" {
    tune_setup phoenix
    as alice tune apply
    chmod 444 "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    as alice tune restore --force
    [ "$status" -eq 1 ]; [[ "$output" == *"só para administradores"* ]]
    [ -e "$R/run/lock-tune.state" ]
    as admin tune restore --force
    [ "$status" -eq 1 ]
    [[ "$output" == *"não consegui restaurar o governor da CPU 3"* ]]
    [[ "$output" == *"o estado do preparo foi descartado"*"NÃO voltaram"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu4/cpufreq/scaling_governor")" = powersave ]   # the others came back
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 1 ]
    grep -q "| tune restore | dono=alice --force; NÃO voltaram: .*governor da CPU 3" "$R/var/log/lock.log"
}

@test "restore --force without failures says everything came back; without a preparation it does nothing" {
    tune_setup phoenix
    as admin tune restore --force
    [ "$status" -eq 0 ]; [[ "$output" == *"Nenhum preparo"* ]]
    as alice tune apply
    as admin tune restore --force
    [ "$status" -eq 0 ]; [[ "$output" == *"tudo voltou ao valor anterior"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    as admin tune restore --bogus
    [ "$status" -eq 1 ]; [[ "$output" == *"uso: sudo lock tune restore [--force]"* ]]
}

# ---------------------------------------------------------------- failure in the middle: nothing stays applied

failing_step() {   # failing_step LABEL SETUP-COMMAND
    tune_setup phoenix
    before=$(sys_snapshot); active_before=$(sort "$R/stub/active")
    eval "$2"
    as alice tune apply
    [ "$status" -eq 1 ] || { echo "$1: apply should have failed: $output" >&2; return 1; }
    [[ "$output" == *"nada ficou aplicado"* ]] || { echo "$1: $output" >&2; return 1; }
    [ "$(sys_snapshot)" = "$before" ] || { echo "$1: /sys differs" >&2; return 1; }
    [ ! -e "$R/run/lock-tune.state" ] || { echo "$1: state left" >&2; return 1; }
    [ "$(sort "$R/stub/active")" = "$active_before" ] || { echo "$1: timers differ" >&2; return 1; }
    [ -z "$(find "$R/run/systemd/system" -type f 2>/dev/null)" ] || { echo "$1: drop-ins left" >&2; return 1; }
    [ -z "$(find "$R/run/systemd/system.control" -name '50-*.conf' 2>/dev/null)" ] || { echo "$1: control files left" >&2; return 1; }
}

@test "a failure in the timers step undoes everything" {
    failing_step timers 'echo "systemctl stop fstrim.timer" > "$R/stub/systemctl_fail"'
    [[ "$output" == *"falhou o passo 'timers'"* ]]
}

@test "a failure in the turbo step undoes everything" {
    failing_step turbo 'chmod 444 "$R/sys/devices/system/cpu/intel_pstate/no_turbo"'
    [[ "$output" == *"falhou o passo 'turbo'"* ]]
}

@test "a failure in the governor step undoes everything" {
    failing_step governor 'chmod 444 "$R/sys/devices/system/cpu/cpu8/cpufreq/scaling_governor"'
    [[ "$output" == *"não consegui pôr a CPU 8 em performance"* ]]
}

@test "a failure in the confinement step undoes everything" {
    failing_step confine 'echo "AllowedCPUs=0-4,6-10" > "$R/stub/systemctl_fail"'
    [[ "$output" == *"não consegui confinar"* ]]
}

@test "a failure in the siblings step undoes everything" {
    failing_step siblings 'chmod 444 "$R/sys/devices/system/cpu/cpu11/online"'
    [[ "$output" == *"não consegui desligar a CPU 11"* ]]
}

@test "a failure in the workqueue step undoes everything" {
    failing_step workqueue 'chmod 444 "$R/sys/devices/virtual/workqueue/cpumask"'
    [[ "$output" == *"não consegui restringir as workqueues"* ]]
}

@test "a failure in the memory step undoes everything" {
    failing_step memory 'echo "MemorySwapMax=0" > "$R/stub/systemctl_fail"'
    [[ "$output" == *"não consegui limitar a memória"* ]]
}

@test "if the undo also fails, the state stays and an administrator is told to restore" {
    tune_setup phoenix
    echo "set-property" > "$R/stub/systemctl_fail"
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"o desfazer também falhou; um administrador deve rodar: sudo lock tune restore"* ]]
    [ -e "$R/run/lock-tune.state" ]
    [ "$(tstate passo)" != completo ]
    as alice tune apply
    [ "$status" -eq 1 ]; [[ "$output" == *"preparo incompleto"* ]]
    : > "$R/stub/systemctl_fail"
    as alice tune restore
    [ "$status" -eq 0 ]
    [ ! -e "$R/run/lock-tune.state" ]
}

# ---------------------------------------------------------------- idempotence

@test "apply again with the same options reapplies only what changed and keeps the old values" {
    tune_setup phoenix
    as alice tune apply
    antes=$(tstate governor_antes)
    echo powersave > "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    echo 0 > "$R/sys/devices/system/cpu/intel_pstate/no_turbo"
    echo 1 > "$R/sys/devices/system/cpu/cpu11/online"
    echo anacron.timer >> "$R/stub/active"
    as alice tune apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"Preparo já aplicado com as mesmas opções: conferido (4 itens diferentes reaplicados"* ]]
    [ "$(cat "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor")" = performance ]
    [ "$(cat "$R/sys/devices/system/cpu/intel_pstate/no_turbo")" = 1 ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 0 ]
    refute_active anacron.timer
    [ "$(tstate governor_antes)" = "$antes" ]
    [ "$(tstate turbo_antes)" = 0 ]
    [ "$(grep -c '^confinar=system.slice' "$R/run/lock-tune.state")" -eq 1 ]
    as alice tune status -q
    [ "$status" -eq 0 ]
}

@test "apply again does not touch the cpufreq files of the CPU it switched off (the kernel refuses them)" {
    tune_setup phoenix
    as alice tune apply
    [ "$status" -eq 0 ]
    # the fake kernel now refuses writes to cpu11's cpufreq, as the real one does
    run bash -c "echo powersave > '$R/sys/devices/system/cpu/cpu11/cpufreq/scaling_governor'"
    [ "$status" -ne 0 ]
    echo powersave > "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    as alice tune apply
    [ "$status" -eq 0 ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor")" = performance ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 0 ]
    as alice tune restore
    [ "$status" -eq 0 ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/cpufreq/scaling_governor")" = powersave ]
}

@test "apply with other options while a preparation is applied is refused" {
    tune_setup phoenix
    as alice tune apply
    as alice tune apply --turbo keep
    [ "$status" -eq 1 ]
    [[ "$output" == *"já há um preparo aplicado com outras opções"*"sudo lock tune restore antes"* ]]
    as alice tune restore
    as alice tune apply --turbo keep
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------- stop, timer, boot

@test "stop undoes the preparation first and then ends the reservation" {
    tune_setup phoenix
    before=$(sys_snapshot)
    as alice tune apply
    as alice stop
    [ "$status" -eq 0 ]
    [ "$(sys_snapshot)" = "$before" ]
    [ ! -e "$R/run/lock-tune.state" ]
    [ ! -e "$R/etc/lock.state" ]
    grep -q "| tune restore | pelo stop (pedido)" "$R/var/log/lock.log"
}

@test "stop without a reservation but with a leftover preparation undoes it (owner or administrator)" {
    tune_setup phoenix
    before=$(sys_snapshot)
    as alice tune apply
    rm "$R/etc/lock.state"
    as bob stop
    [ "$status" -eq 1 ]; [[ "$output" == *"a reserva é de Alice Owner (alice)"*"desfazer o preparo"* ]]
    [ -e "$R/run/lock-tune.state" ]
    as alice stop
    [ "$status" -eq 0 ]
    [[ "$output" == *"o preparo (tune) que tinha sobrado foi desfeito"* ]]
    [[ "$output" != *"nada a desfazer"* ]]
    [ ! -e "$R/run/lock-tune.state" ]
    [ "$(sys_snapshot)" = "$before" ]
}

@test "stop without reservation and without a preparation still says there is nothing to undo" {
    tune_setup phoenix
    as alice stop
    as alice stop
    [ "$status" -eq 0 ]; [[ "$output" == *"nada a desfazer"* ]]
}

@test "stop --boot leaves a leftover preparation alone" {
    tune_setup phoenix
    as alice tune apply
    rm "$R/etc/lock.state"
    run "$LOCK" stop --boot
    [ "$status" -eq 0 ]
    [ -e "$R/run/lock-tune.state" ]
}

@test "stop by a third party leaves the preparation alone" {
    tune_setup phoenix
    as alice tune apply
    as bob stop
    [ "$status" -eq 1 ]
    [ -e "$R/run/lock-tune.state" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 0 ]
}

@test "the end of the reservation by the timer undoes the preparation" {
    tune_setup phoenix
    before=$(sys_snapshot)
    as alice tune apply
    run "$LOCK" stop --timer
    [ "$status" -eq 0 ]
    [ "$(sys_snapshot)" = "$before" ]
    [ ! -e "$R/run/lock-tune.state" ]
    grep -q "| tune restore | pelo stop (timer)" "$R/var/log/lock.log"
}

@test "stop --boot does not touch /sys" {
    tune_setup phoenix
    as alice tune apply
    run "$LOCK" stop --boot
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/lock.state" ]
    [ "$(cat "$R/sys/devices/system/cpu/cpu11/online")" = 0 ]
}

@test "a restore that fails does not stop the reservation from ending" {
    tune_setup phoenix
    as alice tune apply
    chmod 444 "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    as alice stop
    [ "$status" -eq 0 ]
    [[ "$output" == *"o preparo (tune) não foi desfeito por completo"*"sudo lock tune restore"* ]]
    [ ! -e "$R/etc/lock.state" ]
    [ ! -e "$R/etc/ssh/sshd_config.d/00-lock.conf" ]
    [ -e "$R/run/lock-tune.state" ]
    grep -q "FALHOU no stop" "$R/var/log/lock.log"
}

@test "extend leaves the preparation alone" {
    tune_setup phoenix
    as alice tune apply
    before=$(cat "$R/run/lock-tune.state"); snap=$(sys_snapshot)
    as alice extend --until "$(until_in 120)"
    [ "$status" -eq 0 ]
    [ "$(cat "$R/run/lock-tune.state")" = "$before" ]
    [ "$(sys_snapshot)" = "$snap" ]
}

@test "a signal PIPE during apply undoes everything, like HUP, INT and TERM" {
    tune_setup phoenix
    before=$(sys_snapshot); active_before=$(sort "$R/stub/active")
    cat > "$R/stub/on_sys_write" <<'EOS'
#!/bin/bash
case "$1" in */intel_pstate/no_turbo) kill -PIPE "$PPID" ;; esac
EOS
    as alice tune apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"interrompido; desfazendo"* ]]
    [ "$(sys_snapshot)" = "$before" ]
    [ ! -e "$R/run/lock-tune.state" ]
    [ "$(sort "$R/stub/active")" = "$active_before" ]
}

@test "the retry timers of a stop that could not get the lock are never stopped by tune apply" {
    tune_setup phoenix
    fake_timers anacron.timer lock-stop.timer "lock-stop-retry-123.timer"
    as alice tune apply
    [ "$status" -eq 0 ]
    refute_call "systemctl stop lock-stop-retry-123.timer"
    assert_call "systemctl stop anacron.timer"
}

@test "a tune apply while another lock command runs is refused" {
    tune_setup phoenix
    exec 8> "$R/run/lock-cmd.lock"
    flock -n 8
    as alice tune apply
    [ "$status" -eq 1 ]; [[ "$output" == *"em andamento"* ]]
    exec 8>&-
}

# ---------------------------------------------------------------- status and cpus

@test "tune status prints the state, checks it and reads the sensors; anyone may run it" {
    tune_setup phoenix
    as alice tune apply
    LOCK_TEST_UID=1002 run "$LOCK" tune status
    [ "$status" -eq 0 ]
    [[ "$output" == *"opcoes=--cores 1 --sibling off"* ]]
    [[ "$output" == *"# conferido em "*": ok"* ]]
    [[ "$output" == *"freq_mhz=5:3700"* ]]
    [[ "$output" == *"temp_pacote_c=41"* ]]
    [[ "$output" == *"throttle_pacote=0"* ]]
    [[ "$output" == *"throttle_nucleo=5:0"* ]]
    [[ "$output" != *"divergencia"* ]]
}

@test "tune status does not abort when the temperature or a frequency cannot be read" {
    tune_setup phoenix
    as alice tune apply
    chmod 000 "$R/sys/class/hwmon/hwmon9/temp1_input"
    : > "$R/sys/devices/system/cpu/cpu5/cpufreq/scaling_cur_freq"      # readable but empty
    as alice tune status
    [ "$status" -eq 0 ]
    [[ "$output" == *"leitura_em="* ]]
    [[ "$output" == *"throttle_nucleo="* ]]
    [[ "$output" != *"temp_pacote_c="* ]]
    rm -f "$R/sys/class/hwmon/hwmon9/temp1_input"
    as alice tune status
    [ "$status" -eq 0 ]; [[ "$output" == *"throttle_nucleo="* ]]
}

@test "tune status -q exits 1, not 0, when there are 256 divergences" {
    tune_setup phoenix
    as alice tune apply
    for _ in $(seq 256); do echo "desligada=5" >> "$R/run/lock-tune.state"; done     # CPU 5 is online: 256 divergences
    as alice tune status -q
    [ "$status" -eq 1 ]
    as alice tune status
    [ "$status" -eq 1 ]; [[ "$output" == *"256 divergencia(s)"* ]]
}

@test "tune status -q only answers with the exit code" {
    tune_setup phoenix
    run "$LOCK" tune status -q
    [ "$status" -eq 1 ]; [ -z "$output" ]
    run "$LOCK" tune status
    [ "$status" -eq 1 ]; [[ "$output" == "# nenhum preparo aplicado em testhost" ]]
    as alice tune apply
    run "$LOCK" tune status -q
    [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "tune status reports each divergence and exits 1" {
    tune_setup phoenix
    as alice tune apply
    echo powersave > "$R/sys/devices/system/cpu/cpu3/cpufreq/scaling_governor"
    echo 0 > "$R/sys/devices/system/cpu/intel_pstate/no_turbo"
    echo 1 > "$R/sys/devices/system/cpu/cpu11/online"
    echo anacron.timer >> "$R/stub/active"
    echo 80 > "$R/sys/devices/system/cpu/intel_pstate/max_perf_pct"
    mkdir -p "$R/sys/fs/cgroup/system.slice" "$R/sys/fs/cgroup/user.slice/user-1002.slice"
    echo 0-11 > "$R/sys/fs/cgroup/system.slice/cpuset.cpus.effective"
    echo "0-4,6-10" > "$R/sys/fs/cgroup/user.slice/user-1002.slice/cpuset.cpus.effective"
    run "$LOCK" tune status
    [ "$status" -eq 1 ]
    [[ "$output" == *"divergencia=governor:cpu3:powersave"* ]]
    [[ "$output" == *"divergencia=turbo:0"* ]]
    [[ "$output" == *"divergencia=cpu_ligada:11"* ]]
    [[ "$output" == *"divergencia=cpuset:system.slice:0-11"* ]]
    [[ "$output" != *"user-1002.slice:0-4"* ]]
    [[ "$output" == *"divergencia=timer_ativo:anacron.timer"* ]]
    [[ "$output" == *"divergencia=max_perf_pct:80"* ]]
    run "$LOCK" tune status -q
    [ "$status" -eq 1 ]
}

@test "tune status flags a reservation that ended behind the preparation's back" {
    tune_setup phoenix
    as alice tune apply
    rm "$R/etc/lock.state"
    run "$LOCK" tune status
    [ "$status" -eq 1 ]
    [[ "$output" == *"divergencia=sem_reserva"* ]]
}

@test "tune status --load measures the CPU of other users" {
    tune_setup phoenix
    as alice tune apply
    proc 500 1002 bob 0; burn 500 100
    run "$LOCK" tune status --load
    [ "$status" -eq 0 ]
    [[ "$output" == *"cpu_outros=50"* ]]
    [[ "$output" == *"cpu_outros_por_usuario=bob:50"* ]]
    run "$LOCK" tune status --wrong
    [ "$status" -eq 1 ]; [[ "$output" == *"uso: lock tune status [-q] [--load]"* ]]
}

@test "tune cpus prints the CPUs in the taskset format" {
    tune_setup phoenix
    run "$LOCK" tune cpus
    [ "$status" -eq 1 ]; [[ "$output" == *"nenhum preparo aplicado"* ]]
    as alice tune apply --cores 2
    run "$LOCK" tune cpus
    [ "$status" -eq 0 ]; [ "$output" = "4-5" ]
    run "$LOCK" tune cpus --rest
    [ "$status" -eq 0 ]; [ "$output" = "0-3,6-9" ]
    run "$LOCK" tune cpus --other
    [ "$status" -eq 1 ]; [[ "$output" == *"uso: lock tune cpus [--rest]"* ]]
}

@test "lock status summarizes the preparation" {
    tune_setup phoenix
    run "$LOCK" status
    [ "${#lines[@]}" -eq 3 ]
    as alice tune apply
    run "$LOCK" status
    [[ "$output" == *"Preparo (tune) aplicado em "*": CPUs de medição 5 (desligadas: 11); resto do sistema em 0-4,6-10."* ]]
    [[ "$output" == *'taskset -c "$(lock tune cpus)"'* ]]
}

@test "unknown tune subcommands are refused" {
    run "$LOCK" tune
    [ "$status" -eq 1 ]; [[ "$output" == *"uso: sudo lock tune apply|restore"* ]]
    run "$LOCK" tune run
    [ "$status" -eq 1 ]
}
