#!/bin/bash
# Protótipo (08/12/2026): casos da escolha de CPUs contra os três /sys falsos. Só usa um diretório temporário.
#   testa-tune-cpus.sh            (sai com 0 se todos passam)
set -u
P=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
for m in pegasus phoenix griffin; do bash "$P/fake-sys.sh" "$T/$m" "$m"; done
fails=0 n=0

ok() {   # ok MÁQUINA "ESPERADO" ARGS...   (esperado: saída inteira, ou "ERRO:trecho")
    local m=$1 exp=$2 out rc; shift 2
    n=$((n + 1))
    out=$(SYS=$T/$m bash "$P/tune-cpus.sh" "$@" 2>"$T/err"); rc=$?
    [ $rc -eq 0 ] || out=$(cat "$T/err")
    case "$exp" in
        ERRO:*) if [ $rc -ne 0 ] && [[ "$out" == *"${exp#ERRO:}"* ]]; then echo "ok $n - $m $*"; return; fi ;;
        *) if [ $rc -eq 0 ] && [ "$(echo "$out" | head -3 | tr '\n' ' ')" = "$exp " ]; then echo "ok $n - $m $*"; return; fi ;;
    esac
    fails=$((fails + 1)); echo "not ok $n - $m $*"; echo "  esperado: $exp"; echo "  obtido (rc=$rc): $(echo "$out" | tr '\n' ' ')"
}

# padrões (tabela 2.1)
ok pegasus "cpus_medicao=3 cpus_desligadas=7 cpus_resto=0-2,4-6"
ok phoenix "cpus_medicao=5 cpus_desligadas=11 cpus_resto=0-4,6-10"
ok griffin "cpus_medicao=14 cpus_desligadas=15 cpus_resto=0-13,16-31"
# vários núcleos e irmãs ligadas
ok pegasus "cpus_medicao=1-3 cpus_desligadas=5-7 cpus_resto=0,4" --cores 3
ok pegasus "ERRO:só há 3 núcleos elegíveis" --cores 4
ok pegasus "cpus_medicao=2-3,6-7 cpus_desligadas= cpus_resto=0-1,4-5" --cores 2 --sibling on
ok phoenix "cpus_medicao=1-5 cpus_desligadas=7-11 cpus_resto=0,6" --cores 5
ok phoenix "ERRO:sobrariam só 2" --cores 5 --min-rest 3 --sibling on
ok griffin "cpus_medicao=2,4,6,8,10,12,14 cpus_desligadas=3,5,7,9,11,13,15 cpus_resto=0-1,16-31" --cores 7
ok griffin "ERRO:só há 7 núcleos elegíveis (núcleos P)" --cores 8
ok griffin "cpus_medicao=12-15 cpus_desligadas= cpus_resto=0-11,16-31" --cores 2 --sibling on
# lista explícita
ok phoenix "cpus_medicao=4 cpus_desligadas=10 cpus_resto=0-3,5-9,11" --cpus 4
ok phoenix "cpus_medicao=11 cpus_desligadas=5 cpus_resto=0-4,6-10" --cpus 11
ok phoenix "ERRO:duas CPUs do mesmo núcleo" --cpus 5,11
ok phoenix "ERRO:é o núcleo 0" --cpus 6
ok phoenix "ERRO:é o núcleo 0" --cpus 0
ok phoenix "ERRO:não existe" --cpus 12
ok griffin "cpus_medicao=20 cpus_desligadas= cpus_resto=0-19,21-31" --cpus 20
n=$((n + 1)); if grep -q "CPU 20 é de um núcleo E" "$T/err"; then echo "ok $n - aviso de núcleo E"; else fails=$((fails + 1)); echo "not ok $n - aviso de núcleo E"; fi
ok griffin "cpus_medicao=8,10 cpus_desligadas=9,11 cpus_resto=0-7,12-31" --cpus 8,10
# validação
ok phoenix "ERRO:use --cores ou --cpus" --cores 1 --cpus 5
ok phoenix "ERRO:--cpus: lista" --cpus "5;rm"
ok phoenix "ERRO:--cpus: lista" --cpus "4-5"
ok phoenix "ERRO:--cores: número" --cores 0
ok phoenix "ERRO:--sibling: off ou on" --sibling no
# CPU já desligada antes, como o kernel mostra: some da lista de irmãs e perde o topology/
c=$T/phoenix/devices/system/cpu
echo 0 > "$c/cpu11/online"; echo 0-10 > "$c/online"; echo 11 > "$c/offline"
rm -r "$c/cpu11/topology"; echo 5 > "$c/cpu5/topology/thread_siblings_list"
ok phoenix "cpus_medicao=5 cpus_desligadas= cpus_resto=0-4,6-10" --cores 1
ok phoenix "cpus_medicao=4-5 cpus_desligadas=10 cpus_resto=0-3,6-9" --cores 2
ok phoenix "ERRO:está desligada" --cpus 11
ok phoenix "cpus_medicao=5 cpus_desligadas= cpus_resto=0-4,6-10" --cpus 5

echo "# $n casos, $fails falhas"
[ "$fails" = 0 ]
