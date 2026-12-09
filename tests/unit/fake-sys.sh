#!/bin/bash
# Builds a fake /sys with the topology and the frequency settings read on the three lab servers (08/12/2026), so
# that the unit tests of lock tune run without root and without hardware. Used by fake_sys in helper.bash.
#
#   fake-sys.sh DIR pegasus|phoenix|griffin
set -eu
D=$1; M=$2
C=$D/devices/system/cpu
mkdir -p "$C/intel_pstate" "$D/devices/virtual/workqueue" "$D/class/hwmon/hwmon9"

cpu() {   # cpu N CORE SIBLINGS MAXKHZ BASEKHZ GOVERNOR EPP   ("-" = file does not exist)
    local d=$C/cpu$1
    mkdir -p "$d/topology" "$d/cpufreq" "$d/thermal_throttle"
    [ "$1" = 0 ] || echo 1 > "$d/online"                      # cpu0 não tem online nas três
    echo "$2" > "$d/topology/core_id"
    echo "$3" > "$d/topology/thread_siblings_list"
    echo 0 > "$d/topology/physical_package_id"
    echo "$4" > "$d/cpufreq/cpuinfo_max_freq"
    echo 800000 > "$d/cpufreq/scaling_min_freq"
    echo "$4" > "$d/cpufreq/scaling_max_freq"
    echo "$6" > "$d/cpufreq/scaling_governor"
    if [ "$5" = - ]; then echo "$4" > "$d/cpufreq/scaling_cur_freq"; else echo "$5" > "$d/cpufreq/scaling_cur_freq"; fi
    [ "$5" = - ] || echo "$5" > "$d/cpufreq/base_frequency"
    [ "$7" = - ] || echo "$7" > "$d/cpufreq/energy_performance_preference"
    echo 0 > "$d/thermal_throttle/core_throttle_count"
    echo 0 > "$d/thermal_throttle/package_throttle_count"
}

case "$M" in
    pegasus)   # i7-4790K, intel_cpufreq passivo, irmãs N e N+4
        for n in 0 1 2 3 4 5 6 7; do cpu $n $((n % 4)) "$((n % 4)),$((n % 4 + 4))" 4400000 - schedutil -; done
        echo 0-7 > "$C/online"; echo 0-7 > "$C/present"; echo ff > "$D/devices/virtual/workqueue/cpumask"
        echo intel_cpufreq > "$C/cpu0/cpufreq/scaling_driver"; echo passive > "$C/intel_pstate/status"
        echo "conservative ondemand userspace powersave performance schedutil" > "$C/cpu0/cpufreq/scaling_available_governors"
        ;;
    phoenix)   # i7-8700K, intel_pstate ativo, irmãs N e N+6
        for n in 0 1 2 3 4 5 6 7 8 9 10 11; do cpu $n $((n % 6)) "$((n % 6)),$((n % 6 + 6))" 4700000 3700000 powersave balance_performance; done
        echo 0-11 > "$C/online"; echo 0-11 > "$C/present"; echo fff > "$D/devices/virtual/workqueue/cpumask"
        echo intel_pstate > "$C/cpu0/cpufreq/scaling_driver"; echo active > "$C/intel_pstate/status"
        echo "performance powersave" > "$C/cpu0/cpufreq/scaling_available_governors"
        ;;
    griffin)   # i9-14900KF: P 0-15 (irmãs adjacentes; core_id 0,4,...,28), E 16-31 (sem irmã; core_id 32-47)
        # o core_id do /sys é o do hardware, esparso; o CORE do lscpu -e renumera (P 0-7, E 8-23)
        for n in $(seq 0 15); do
            k=$((n / 2)); max=5700000; { [ $k = 4 ] || [ $k = 5 ]; } && max=6000000
            cpu "$n" $((4 * k)) "$((2 * k))-$((2 * k + 1))" "$max" 3200000 powersave balance_performance
        done
        for n in $(seq 16 31); do cpu "$n" $((n + 16)) "$n" 4400000 2400000 powersave balance_performance; done
        mkdir -p "$D/devices/cpu_core" "$D/devices/cpu_atom"
        echo 0-15 > "$D/devices/cpu_core/cpus"; echo 16-31 > "$D/devices/cpu_atom/cpus"
        echo 0-31 > "$C/online"; echo 0-31 > "$C/present"; echo ffffffff > "$D/devices/virtual/workqueue/cpumask"
        echo intel_pstate > "$C/cpu0/cpufreq/scaling_driver"; echo active > "$C/intel_pstate/status"
        echo "performance powersave" > "$C/cpu0/cpufreq/scaling_available_governors"
        ;;
    *) echo "máquina desconhecida: $M" >&2; exit 2 ;;
esac
echo 0 > "$C/intel_pstate/no_turbo"; echo 100 > "$C/intel_pstate/max_perf_pct"
: > "$C/offline"
echo coretemp > "$D/class/hwmon/hwmon9/name"
echo "Package id 0" > "$D/class/hwmon/hwmon9/temp1_label"
echo 41000 > "$D/class/hwmon/hwmon9/temp1_input"
