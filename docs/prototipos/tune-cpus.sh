#!/bin/bash
# Protótipo (08/12/2026, desenho do lock tune; não é código do lock): escolhe as CPUs de medição (M), as irmãs a
# desligar (S) e o resto (R) a partir da topologia em /sys. Só lê; não escreve nada.
#
#   SYS=/sys tune-cpus.sh [--cores N | --cpus LISTA] [--sibling off|on] [--min-rest N]
#
# Regras (docs/design-extend-tune.md, 2.1): candidatos são núcleos físicos com todas as CPUs ligadas, sem a CPU 0
# e do tipo mais rápido (/sys/devices/cpu_core/cpus em máquinas híbridas); --cores pega os N de core_id mais alto;
# em cada núcleo a CPU de medição é a menor. R precisa de pelo menos --min-rest CPUs.
# Compatível com bash 3.2 (só vetores indexados) para rodar também no Mac.
set -u
SYS=${SYS:-/sys}
C=$SYS/devices/system/cpu

die() { echo "tune-cpus: $*" >&2; exit 1; }

# "0-2,4,6-7" -> "0 1 2 4 6 7" (sem espaço nas pontas: quem chama usa ${s%% *})
expand() {
    local part a b out="" IFS=,
    for part in $1; do
        case "$part" in
            *-*) a=${part%-*}; b=${part#*-}; while [ "$a" -le "$b" ]; do out="${out:+$out }$a"; a=$((a + 1)); done ;;
            "") ;;
            *) out="${out:+$out }$part" ;;
        esac
    done
    printf '%s\n' "$out"
}

# "0 1 2 4 6 7" (qualquer ordem) -> "0-2,4,6-7"
compress() {
    printf '%s\n' "$@" | sort -n | awk '
        NR == 1 { s = p = $1; next }
        $1 == p + 1 { p = $1; next }
        { printf "%s%s,", s, (p > s ? "-" p : ""); s = p = $1 }
        END { if (NR) printf "%s%s\n", s, (p > s ? "-" p : ""); else print "" }'
}

in_list() { local x; for x in $2; do [ "$x" = "$1" ] && return 0; done; return 1; }

cores="" cpus="" sibling=off min_rest=2
while [ $# -gt 0 ]; do
    case "$1" in
        --cores) [ $# -ge 2 ] || die "--cores precisa de valor"; cores=$2; shift 2 ;;
        --cpus) [ $# -ge 2 ] || die "--cpus precisa de valor"; cpus=$2; shift 2 ;;
        --sibling) [ $# -ge 2 ] || die "--sibling precisa de valor"; sibling=$2; shift 2 ;;
        --min-rest) [ $# -ge 2 ] || die "--min-rest precisa de valor"; min_rest=$2; shift 2 ;;
        *) die "argumento desconhecido: $1" ;;
    esac
done
[ -n "$cores" ] && [ -n "$cpus" ] && die "use --cores ou --cpus, não os dois"
[ -z "$cores" ] && [ -z "$cpus" ] && cores=1
[ -z "$cores" ] || [[ "$cores" =~ ^[1-9][0-9]?$ ]] || die "--cores: número de 1 a 99"
[ -z "$cpus" ] || [[ "$cpus" =~ ^[0-9]{1,4}(,[0-9]{1,4}){0,63}$ ]] || die "--cpus: lista como 5 ou 3,4"
case "$sibling" in off|on) ;; *) die "--sibling: off ou on" ;; esac
[[ "$min_rest" =~ ^[0-9]+$ ]] || die "--min-rest: número"

# --- leitura da topologia
[ -r "$C/online" ] || die "não achei $C/online"
online=$(expand "$(cat "$C/online")")
present=$(expand "$(cat "$C/present" 2>/dev/null || cat "$C/possible")")
fast=""
[ -r "$SYS/devices/cpu_core/cpus" ] && fast=$(expand "$(cat "$SYS/devices/cpu_core/cpus")")

# núcleo de cada CPU ligada: chave = menor CPU da lista de irmãs; core_id[chave] e sibs[chave]
keys="" ; core_id=() ; sibs=()
for n in $online; do
    s=$(expand "$(cat "$C/cpu$n/topology/thread_siblings_list")")
    k=${s%% *}
    if [ -z "${sibs[$k]:-}" ]; then
        sibs[$k]=$s; core_id[$k]=$(cat "$C/cpu$n/topology/core_id"); keys="$keys $k"
    fi
done
core0=""; for k in $keys; do in_list 0 "${sibs[$k]}" && core0=$k; done

eligible() {   # $1 = chave do núcleo; ecoa o motivo se não for elegível
    local k=$1 t
    [ "$k" = "$core0" ] && { echo "é o núcleo 0"; return 1; }
    for t in ${sibs[$k]}; do in_list "$t" "$online" || { echo "CPU $t do núcleo está desligada"; return 1; }; done
    return 0
}

# --- escolha
chosen=""
if [ -n "$cores" ]; then
    cand=$(for k in $keys; do
        eligible "$k" >/dev/null || continue
        [ -n "$fast" ] && ! in_list "$k" "$fast" && continue
        echo "${core_id[$k]} $k"
    done | sort -k1,1n -k2,2n | awk '{print $2}')
    total=$(echo $cand | wc -w | tr -d ' ')
    [ "$cores" -le "$total" ] || die "--cores $cores: só há $total núcleos elegíveis${fast:+ (núcleos P)}"
    chosen=$(echo $cand | tr ' ' '\n' | tail -n "$cores" | tr '\n' ' ')
else
    for n in $(expand "$cpus"); do
        in_list "$n" "$present" || die "CPU $n não existe"
        in_list "$n" "$online" || die "CPU $n está desligada"
        k=""; for kk in $keys; do in_list "$n" "${sibs[$kk]}" && k=$kk; done
        why=$(eligible "$k") || die "CPU $n: $why"
        in_list "$k" "$chosen" && die "CPU $n: duas CPUs do mesmo núcleo (${sibs[$k]})"
        [ -n "$fast" ] && ! in_list "$n" "$fast" && echo "aviso: CPU $n é de um núcleo E" >&2
        chosen="$chosen $k"
    done
fi

M="" S=""
if [ -n "$cpus" ]; then M=$(expand "$cpus"); else for k in $chosen; do M="$M $k"; done; fi
for k in $chosen; do
    for t in ${sibs[$k]}; do
        in_list "$t" "$M" && continue
        if [ "$sibling" = off ]; then S="$S $t"; else M="$M $t"; fi
    done
done
R=""; for n in $online; do in_list "$n" "$M $S" || R="$R $n"; done
nr=$(echo $R | wc -w | tr -d ' ')
[ "$nr" -ge "$min_rest" ] || die "sobrariam só $nr CPUs para o resto (mínimo $min_rest)"
in_list 0 "$R" || die "a CPU 0 tem de ficar no resto"

echo "cpus_medicao=$(compress $M)"
echo "cpus_desligadas=$(compress $S)"
echo "cpus_resto=$(compress $R)"
echo "nucleos=$(for k in $chosen; do printf '%s:%s ' "${core_id[$k]}" "$(compress ${sibs[$k]})"; done | sed 's/ $//')"
