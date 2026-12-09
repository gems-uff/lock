# Desenho: `lock extend` e `lock tune`

Proposta de 08/12/2026, para o Leo decidir antes da implementação. Nada foi implementado nem alterado nas máquinas;
as leituras citadas foram feitas por `ssh` sem `sudo` em 08/12/2026, às 22h. Versão proposta: 1.1.0.

Origem: pedido do João Pedro (avaliação do SpeeduPy na phoenix, cerca de 1 mês de execução contínua, protocolo do
noWorkflow) e decisão do Leo de trazer o preparo da máquina para dentro do `lock`, genérico e para qualquer usuário.
Base: seção 2 de `noWorkflow/claude/griffin-bench-plan.md`. O `release-gate/prepare.py` não tem clone local (procurei
em `~/workspace` e em `~/Dropbox/Documents/publicacoes/noWorkflow`), então não foi lido.

## 0. Pontos em que o pedido precisa mudar (ler primeiro)

1. **`systemd-run --user` com `AllowedCPUs=` não funciona nestas máquinas.** O `user@.service` delega ao gerenciador
   do usuário só `cpu memory pids` (`DelegateControllers`, conferido nas três): o controlador `cpuset` não chega ao
   usuário, e `AllowedCPUs` numa unidade `--user` não tem efeito. O teto de memória (`MemoryMax`, `MemorySwapMax`)
   funciona, porque `memory` é delegado.
2. **Uma slice do sistema com `Delegate=` não recebe processos da sessão do usuário.** No cgroup v2, mover um
   processo exige permissão de escrita no `cgroup.procs` do ancestral comum entre origem e destino; entre
   `user.slice/...` e uma slice do sistema, o ancestral é a raiz, que só o root escreve. Para o processo do aluno ir
   para uma slice do sistema, o `lock` teria de lançá-lo (como root, com `--uid`), o que esbarra em "nada de
   executar comando arbitrário como root" e quebra com o Docker sem root (o contêiner nasce no gerenciador do
   usuário, não onde o `docker` foi chamado).
3. **O plano do noWorkflow confina a `user.slice` inteira; aqui não dá.** Com a `user.slice` presa ao resto, nem o
   dono alcança as CPUs de medição, e só um administrador lançando o processo resolveria (era o modelo do portão da
   2.2.0, com Vanessa e Leo administradores). Proposta: confinar cada `user-UID.slice`, **menos a do dono**, e o dono
   fixa as execuções com `taskset` (ou `os.sched_setaffinity`), sem `sudo`. O `lock` garante que só os processos do
   dono **podem** usar as CPUs de medição; quais deles vão para lá é escolha do dono.
4. **"Governor só com nomes comuns às três" não basta: o mesmo nome faz coisas diferentes.** `powersave` existe nas
   três, mas na pegasus (`intel_cpufreq`, modo passivo) é o governor genérico, que prende a CPU na frequência mínima
   (800 MHz); na phoenix e na griffin (`intel_pstate` ativo) é o controle dinâmico do HWP. Proposta: só
   `performance|keep`.
5. **"Parar o unattended-upgrades"**: o `unattended-upgrades.service` é só o ajudante de desligamento
   (`unattended-upgrade-shutdown --wait-for-signal`); quem instala é o `apt-daily-upgrade.timer`, que já está entre os
   timers parados. O serviço também é parado, por clareza, sem efeito prático.

## 1. Texto do `lock help`

O texto abaixo é a especificação para o aluno e entra no código igual (num heredoc; os números 14, 10 e "hora de
Brasília" saem de `MAX_DAYS`, `CPU_LIMIT` e `TIMEZONE_LABEL` do `/etc/lock.conf`; 2 e 4G saem de `TUNE_MIN_REST` e
`TUNE_MEM_RESERVE`). Trechos que dependem das perguntas abertas: `/var/log/lock.log` (❓7) e o aviso antes do fim
(❓5, ainda fora do texto). Linhas com até 100 colunas.

```text
LOCK(1)                               Comandos do laboratório                               LOCK(1)

NOME
    lock - reserva exclusiva da máquina e preparo dela para quem mede tempo

SINOPSE
    sudo lock start --until "AAAA-MM-DD HH:MM"
    sudo lock extend --until "AAAA-MM-DD HH:MM"
    sudo lock stop
    lock status
    sudo lock tune apply [--cores <n> | --cpus <lista>] [--sibling off|on] [--confine on|off]
                         [--turbo off|keep] [--governor performance|keep] [--timers stop|keep]
                         [--keep-timer <timer>]... [--swap off|on] [--mem <tamanho>|none]
    sudo lock tune restore
    lock tune status [-q] [--load]
    lock tune cpus [--rest]
    lock help
    lock --version

DESCRIÇÃO
    O lock tem dois níveis; o segundo é opcional.

    A reserva (start, extend, stop): enquanto ela vale, o ssh só aceita logins novos dos
    administradores e de quem reservou; os outros veem quem está medindo e até quando. Sessões já
    abertas continuam. A reserva termina sozinha na hora marcada e em qualquer reboot.

    O preparo (tune): com a reserva ativa, separa núcleos só para os processos de quem reservou,
    desliga a irmã de hyperthreading (SMT) desses núcleos, confina o resto do sistema e os outros
    usuários nos demais núcleos, desliga o turbo, põe o governor em performance, para os timers do
    systemd e o unattended-upgrades e tira o swap dos processos de quem reservou. O que muda fica
    registrado, com o valor anterior, e é desfeito pelo tune restore, pelo stop, pelo fim da
    reserva e por qualquer reboot.

    Datas e horas são sempre lidas e mostradas na hora de Brasília, qualquer que seja o fuso da
    máquina. Quem reserva é quem rodou o sudo, nunca um nome digitado. A agenda da máquina continua
    valendo: marque nela "Nome (MEDE TEMPO)" no período da reserva.

COMANDOS
    start --until "AAAA-MM-DD HH:MM"
        Reserva a máquina para você até a hora dada, no máximo 14 dias a partir de agora. Recusa,
        dizendo por quê, se já houver reserva, se outros usuários estiverem usando CPU agora (10%
        de um núcleo, somados, medidos por 2 s), tiverem processos na GPU ou contêineres Docker
        rodando. Não mata nada. Sessões abertas e crontabs de outros só geram aviso.

    extend --until "AAAA-MM-DD HH:MM"
        Muda o fim da reserva ativa para mais tarde, sem interrompê-la: o preparo e as sessões
        continuam como estão. O novo fim tem de ser depois do atual e no máximo 14 dias a partir
        de agora; numa campanha mais longa, estenda de novo antes do fim. Só quem reservou ou um
        administrador. Atualiza o aviso do ssh, a mensagem de login e o fim automático, e avisa
        quem está conectado.

    stop
        Encerra a reserva: desfaz o preparo, se houver, libera os logins e cancela o fim
        automático. Só quem reservou ou um administrador. Sem reserva, não faz nada.

    status
        Mostra a reserva ativa (de quem, até quando, quanto falta) e, se houver, um resumo do
        preparo. Não precisa de sudo.

    tune apply [opções]
        Prepara a máquina (ver OPÇÕES DO TUNE). Exige reserva ativa; só quem reservou ou um
        administrador, e o preparo vale sempre para quem reservou. Recusa se o apt ou o dpkg
        estiver rodando. Se um passo falhar, desfaz os anteriores e nada fica aplicado. Rodar de
        novo com as mesmas opções só reaplica o que tiver mudado desde então; com opções
        diferentes, recusa (rode tune restore antes).

    tune restore
        Volta ao valor anterior tudo o que o tune apply mudou. Quem reservou ou um administrador.
        Sem preparo aplicado, não faz nada.

    tune status [-q] [--load]
        Mostra o que foi aplicado e o estado anterior, confere se a máquina continua assim e lê
        agora a frequência e os contadores de throttling das CPUs de medição e a temperatura do
        processador. As linhas são "chave=valor" (comentários começam com #), para guardar junto
        dos resultados. Sai com 0 se o preparo está aplicado e conferido; com 1 se não está
        aplicado ou se algo mudou. -q: só o código de saída. --load: mede também, por 2 s, a CPU
        usada por outros usuários. Não precisa de sudo.

    tune cpus [--rest]
        Escreve as CPUs de medição (com --rest, as do resto do sistema) no formato do taskset,
        por exemplo 5 ou 0-4,6-10. Sai com 1 se não há preparo aplicado. Não precisa de sudo.

    help, --version
        Este texto; a versão.

OPÇÕES DO TUNE
    --cores <n>
        Quantos núcleos físicos separar para a medição. Padrão: 1. O lock escolhe os núcleos de
        número mais alto entre os mais rápidos (os núcleos P, nas máquinas com núcleos P e E),
        nunca o núcleo 0; em cada um, a CPU de medição é a de número menor (numeração da coluna
        CPU do lscpu -e). Pelo menos 2 CPUs ficam para o resto do sistema.
    --cpus <lista>
        Em vez de --cores: as CPUs de medição, separadas por vírgula (ex.: 5 ou 3,4), cada uma
        num núcleo físico diferente e nenhuma no núcleo 0.
    --sibling off|on
        off (padrão): desliga a irmã SMT de cada CPU de medição (a outra CPU do mesmo núcleo).
        on: a irmã fica ligada e entra nas CPUs de medição (para programas com várias threads).
    --confine on|off
        on (padrão): o systemd, os serviços e os processos de todos os outros usuários, inclusive
        sessões já abertas e logins novos, ficam só nas CPUs do resto; os seus podem usar as do
        resto e as de medição. Nada é parado nem morto. off: ninguém é confinado.
    --turbo off|keep
        off (padrão): desliga o turbo; nenhum núcleo passa da frequência base. keep: não mexe.
    --governor performance|keep
        performance (padrão): governor performance em todas as CPUs. keep: não mexe. Não há
        powersave: em algumas máquinas ele prende a CPU na frequência mínima.
    --timers stop|keep
        stop (padrão): para todos os timers ativos do systemd (atualizações do apt, fstrim,
        logrotate, man-db, anacron e outros) e o unattended-upgrades. O fim automático da reserva
        nunca é parado. No restore, os que estavam ativos voltam, e os que perderam a hora rodam
        logo em seguida (inclusive as atualizações de segurança). keep: não mexe.
    --keep-timer <timer>
        Não para este timer (nome exato de um timer ativo, ex.: sysstat-collect.timer). Pode
        repetir.
    --swap off|on
        off (padrão): nenhum processo seu vai para o swap; se a memória acabar, o kernel mata o
        seu maior processo, em vez de deixar o tempo medido inválido. on: não mexe.
    --mem <tamanho>|none
        Teto de memória para o conjunto dos seus processos, em G ou M (ex.: 28G). Padrão: none.
        Pelo menos 4G ficam para o sistema.

COMO RODAR O EXPERIMENTO NAS CPUs DE MEDIÇÃO
    O lock não roda o seu programa. Depois do tune apply, só processos seus podem usar as CPUs
    de medição, mas um processo só fica nelas se você mandar, com o taskset (sem sudo):

        taskset -c "$(lock tune cpus)" python3 programa.py

    O que você rodar sem taskset pode cair em qualquer CPU, inclusive nas de medição. Fixe o
    harness (o script que dispara as execuções) nas CPUs do resto: os filhos herdam essa
    afinidade, e cada execução é fixada nas de medição com o taskset.

        taskset -c "$(lock tune cpus --rest)" ./harness.sh

    Em Python, os.sched_setaffinity faz o mesmo. Variáveis como OMP_NUM_THREADS ficam com o
    experimento. Teto de memória só para uma execução (sem sudo):

        systemd-run --user --scope -p MemoryMax=20G -p MemorySwapMax=0 -- \
            taskset -c "$(lock tune cpus)" python3 programa.py

    No Docker sem root, o contêiner herda as suas CPUs; use o taskset dentro dele (a opção
    --cpuset-cpus do docker não funciona no Docker sem root):

        docker exec meu_conteiner taskset -c 5 python3 programa.py

    Antes e depois de cada execução, lock tune status -q diz se a máquina continua preparada;
    descarte as execuções em que não estiver (por exemplo, se a reserva acabou no meio).

O QUE O lock NÃO COBRE
    Sessões abertas antes da reserva, tmux e crontabs continuam rodando (o preparo os confina nas
    CPUs do resto). Logins sem ssh (console). Processos que você ou um administrador iniciarem.
    Cache L3, banda de memória, disco e GPU são compartilhados, e nenhum preparo os isola.
    Interrupções e threads do kernel ainda podem usar as CPUs de medição. Root pode tudo: o lock
    coordena, não é uma barreira de segurança.

ARQUIVOS
    /etc/lock.conf         administradores e limites (ADMINS, CPU_LIMIT, MAX_DAYS, TUNE_KEEP_TIMERS)
    /etc/lock.state        a reserva ativa
    /run/lock-tune.state   o preparo: o que foi aplicado e o valor anterior (legível por todos)
    /var/log/lock.log      histórico de reservas e preparos, com os valores aplicados

CÓDIGOS DE SAÍDA
    0  feito, ou nada a fazer
    1  recusado ou falhou (a mensagem diz por quê); em tune status, preparo ausente ou alterado
    2  comando desconhecido

EXEMPLOS
    Reserva curta, sem preparo:
        sudo lock start --until "2026-12-10 18:00"
        lock status
        sudo lock stop

    Preparo com os padrões e uma execução medida:
        sudo lock tune apply
        lock tune status > tune.txt
        taskset -c "$(lock tune cpus)" python3 programa.py

    Dois núcleos com as irmãs ligadas (programa com 4 threads), sem mexer no turbo:
        sudo lock tune apply --cores 2 --sibling on --turbo keep
        OMP_NUM_THREADS=4 taskset -c "$(lock tune cpus)" ./programa

    Campanha de cerca de 1 mês, de 10/12/2026 a 07/01/2027, com renovações:
        # agenda da máquina: "Nome (MEDE TEMPO)" de 10/12 a 07/01
        sudo lock start --until "2026-12-24 09:00"        # em 10/12: até 14 dias
        sudo lock tune apply
        lock tune status > ~/resultados/tune-2026-12-10.txt
        tmux new -s campanha
        taskset -c "$(lock tune cpus --rest)" ./harness.sh
        sudo lock extend --until "2027-01-03 09:00"       # em 20/12, antes do fim
        sudo lock extend --until "2027-01-07 18:00"       # em 30/12
        sudo lock stop                                    # em 07/01, ao terminar
        grep tune /var/log/lock.log                       # o preparo ficou aplicado o tempo todo?

    Um administrador encerra a reserva de outra pessoa (o preparo é desfeito junto):
        sudo lock stop
```

## 2. Notas de desenho

### 2.1 Conjuntos de CPUs

- **M** (medição): uma CPU lógica por núcleo físico escolhido; com `--sibling on`, as duas CPUs de cada núcleo.
- **S** (irmãs desligadas): com `--sibling off`, as outras CPUs dos núcleos de M.
- **R** (resto): todas as CPUs ligadas, menos M e S. Precisa ter pelo menos `TUNE_MIN_REST` CPUs (padrão 2) e
  sempre contém a CPU 0.

Escolha automática (`--cores n`): candidatos são os núcleos físicos (as CPUs ligadas agrupadas por
`topology/thread_siblings_list`) que não contêm a CPU 0 e são do tipo mais rápido (`/sys/devices/cpu_core/cpus`
quando existe, isto é, máquina híbrida; senão todos). Ordena por `topology/core_id` e pega os `n` maiores. Em cada
núcleo, a CPU de medição é a menor da lista de irmãs. Leio a topologia direto do `/sys`, o que permite testar com um
`/sys` falso; o `lscpu -e` fica para conferência humana. Atenção: o `core_id` do `/sys` é o identificador do
hardware e, na griffin, é esparso (núcleos P 0, 4, …, 28; núcleos E 32–47); a coluna `CORE` do `lscpu -e` renumera
(P 0–7, E 8–23). A ordem é a mesma; o estado e as mensagens usam as CPUs, nunca o `core_id`.

Uma CPU desligada some da `thread_siblings_list` das irmãs e perde o diretório `topology/` (o kernel remove os
atributos no hotplug). Consequências: (a) um núcleo cuja irmã já estava desligada antes do apply parece um núcleo sem
SMT e continua elegível (a irmã já está parada; o restore não a liga, porque não foi o lock que a desligou); (b) depois
do apply, a conferência, o apply repetido e o restore usam as listas gravadas no estado (`cpus_desligadas`), nunca a
topologia relida. O caso está no protótipo; o teste real confere.

Por que não o núcleo 0: a CPU 0 não pode ser desligada (não tem `cpu0/online` nas três) e concentra trabalho do
kernel. Por que o núcleo de número mais alto: regra determinística, a mesma em toda campanha.

| Padrão (`--cores 1 --sibling off`) | pegasus | phoenix | griffin |
|---|---|---|---|
| CPUs / núcleos | 8 / 4 | 12 / 6 | 32 / 24 (8 P com SMT + 16 E) |
| Irmãs | N e N+4 | N e N+6 | 2k e 2k+1 nos P; E sem irmã |
| Núcleos elegíveis (`--cores` máx.) | 1–3 (3) | 1–5 (5) | P 1–7 (7) |
| M | 3 | 5 | 14 (núcleo P 7) |
| S | 7 | 11 | 15 |
| R | 0-2,4-6 | 0-4,6-10 | 0-13,16-31 |

Na griffin, os núcleos P 4 e 5 (CPUs 8–11) são os "favoritos" (máx. 6,0 GHz contra 5,7 GHz): só faz diferença com
`--turbo keep`. O plano do noWorkflow punha o resto só nos núcleos E; com `--cores 7` isso acontece (R = 0,1,16-31),
mas o padrão deixa os outros núcleos P no resto, o que não afeta M.

### 2.2 O que cada opção faz, como guarda e como restaura

| Opção | Ação (root) | Guardado antes | Restore |
|---|---|---|---|
| `--sibling off` | `echo 0 > /sys/devices/system/cpu/cpuS/online` para cada S | quais estavam ligadas | `echo 1` só nas que o lock desligou, **antes** de restaurar governors |
| `--confine on` | `systemctl set-property --runtime <u> AllowedCPUs=R` em `init.scope`, `system.slice`, toda slice de primeiro nível que não seja `user.slice` (ex.: `machine.slice`) e cada `user-UID.slice` carregada que não seja a do dono; drop-in `/run/systemd/system/user-.slice.d/40-lock-tune.conf` (`AllowedCPUs=R`) para fatias criadas depois; drop-in de mesmo nome em `user-<UIDdono>.slice.d/` com `AllowedCPUs=` vazio, que anula o modelo para o dono; `systemctl daemon-reload`; `/sys/devices/virtual/workqueue/cpumask` = R | valor de `AllowedCPUs` de cada unidade (`systemctl show -p AllowedCPUs --value`), se o `/run/systemd/system.control/<u>.d/50-AllowedCPUs.conf` já existia, a máscara das workqueues | `set-property --runtime` com o valor anterior; apaga os drop-ins que o lock criou (o modelo, o do dono e os `50-AllowedCPUs.conf` que não existiam); `daemon-reload`; máscara anterior |
| `--turbo off` | `intel_pstate/no_turbo` = 1 (ou `cpufreq/boost` = 0 onde não houver `intel_pstate`) | valor anterior | valor anterior; depois confere `scaling_max_freq` de cada CPU e reescreve o anterior se não voltou sozinho |
| `--governor performance` | `cpuN/cpufreq/scaling_governor` = performance em todas as CPUs ligadas | governor, `energy_performance_preference` (onde existe), `scaling_min_freq` e `scaling_max_freq` de cada CPU | governor de cada CPU; depois EPP (só aceita escrita fora do performance); depois min/max se divergirem |
| `--timers stop` | `systemctl stop` em cada timer de `systemctl list-units --type=timer --state=active --plain --no-legend`, menos `lock-stop.timer`, `TUNE_KEEP_TIMERS` e `--keep-timer`; `systemctl stop unattended-upgrades.service` | lista dos parados; se o u-u estava ativo | `systemctl start` de cada um (os `Persistent=yes` que perderam a hora disparam já) |
| `--swap off` / `--mem X` | `set-property --runtime user-<UIDdono>.slice MemorySwapMax=0 [MemoryMax=X]` e as mesmas linhas no drop-in do dono (vale se a slice for recriada) | valores anteriores | valores anteriores; apaga o drop-in |

Ordem do apply: conferências → estado inicial gravado → timers → turbo → governor → confinamento → irmãs →
workqueues → memória → `passo=completo`. O restore faz o inverso. Desligar as irmãs depois do confinamento deixa
nelas só processos do dono e threads do kernel por CPU.

O apply recusa se: não há reserva; quem chama não é o dono nem administrador; já há preparo com outras opções;
`apt-daily.service`, `apt-daily-upgrade.service` ou processo `apt`, `apt-get`, `dpkg` ou `unattended-upgr` está
rodando (parar no meio deixaria o dpkg quebrado); a escolha deixa R com menos de `TUNE_MIN_REST` CPUs; `--mem` passa
da memória total menos `TUNE_MEM_RESERVE`. Avisa, sem recusar: CPU de outros usuários agora (amostra de 2 s, a mesma
do `start`), processos de outros cuja afinidade está toda em M ∪ S (o kernel a desfaz) e serviços de timers parados
que ainda estão rodando (terminam sozinhos). Avisa os conectados com `wall`: "<Nome> preparou <máquina> para medir
tempo; processos de outros usuários ficam nas CPUs <R> até o fim da reserva."

Controle ausente (VM sem `cpufreq`, máquina sem `no_turbo`): o item fica registrado como `indisponivel` e o apply
segue com aviso; o `tune status` mostra.

### 2.3 Estado e registro

`/run/lock-tune.state` (root, 0644). Em `/run` porque tudo o que o tune muda é volátil (sysfs, `set-property
--runtime`, drop-ins em `/run`, timers parados): depois de um reboot a máquina volta sozinha ao estado de antes, e o
estado some junto. Formato `chave=valor`, uma por linha, comentários com `#`, gravado antes de cada mudança
(write-ahead): o apply anota o valor anterior, muda, e anota o passo feito. Se o processo morrer no meio, o restore
desfaz o que está anotado. Exemplo (phoenix, padrões):

```text
# lock tune: preparo aplicado e estado anterior; apagado pelo restore
versao=1
maquina=phoenix
cpu_modelo=Intel(R) Core(TM) i7-8700K CPU @ 3.70GHz
kernel=7.0.0-44-generic
aplicado_em=2026-12-10 09:06:12 -03
aplicado_por=joaopedrolopez
dono=joaopedrolopez
dono_uid=1006
opcoes=--cores 1 --sibling off --confine on --turbo off --governor performance --timers stop --swap off --mem none
cpus_medicao=5
cpus_desligadas=11
cpus_resto=0-4,6-10
turbo_controle=/sys/devices/system/cpu/intel_pstate/no_turbo
turbo_antes=0
turbo=1
governor_antes=0:powersave 1:powersave 2:powersave 3:powersave 4:powersave 5:powersave 6:powersave 7:powersave 8:powersave 9:powersave 10:powersave 11:powersave
epp_antes=0:balance_performance 1:balance_performance ... 11:balance_performance
freq_antes=0:800000-4700000 1:800000-4700000 ... 11:800000-4700000
governor=performance
confinado_antes=init.scope: system.slice: user-1000.slice: user-1032.slice:
confinado=init.scope system.slice user-1000.slice user-1032.slice user-.slice
dropins_criados=/run/systemd/system/user-.slice.d/40-lock-tune.conf /run/systemd/system/user-1006.slice.d/40-lock-tune.conf ...
workqueue_antes=fff
workqueue=7df
timers_parados=anacron.timer apt-daily-upgrade.timer apt-daily.timer ... (os 18 de 4.4)
timers_mantidos=lock-stop.timer
servicos_parados=unattended-upgrades.service
memoria_dono_antes=MemoryMax=infinity MemorySwapMax=infinity
memoria_dono=MemoryMax=infinity MemorySwapMax=0
passo=completo
```

O `tune status` imprime esse arquivo, uma linha `# conferido em <hora>: ok` (ou uma linha `divergencia=...` por
item que mudou: governor, `no_turbo`, CPU religada, `cpuset.cpus.effective` de cada cgroup, timer ativo de novo,
`max_perf_pct` mexido pelo `thermald`) e a leitura do momento: `freq_mhz=5:3700`, `temp_pacote_c=41`
(`coretemp`, `temp1_input`), `throttle_pacote=<n>` e `throttle_nucleo=5:<n>`
(`cpuN/thermal_throttle/{package,core}_throttle_count`). O harness compara os contadores antes e depois de cada
execução. `--load` acrescenta `cpu_outros=<n>` e `cpu_outros_por_usuario=bob:12 ...`.

`/var/log/lock.log` (root, 0644, só acrescenta; ❓7): uma linha por evento — `start`, `extend`, `stop` (com o modo:
pedido, `timer`, `boot`), `tune apply` (com as chaves do estado), `tune restore` (com o resultado de cada item). É o
que mostra ao aluno, no fim, se houve um intervalo sem preparo (reserva que acabou, reboot). Poucas linhas por
reserva: não precisa de `logrotate`.

### 2.4 Ciclo de vida e interação com stop, timer, boot e extend

- `stop` (pedido, `--timer`): se há `/run/lock-tune.state`, roda o restore primeiro; se algum item falhar, segue
  encerrando a reserva, avisa, registra e deixa o estado com o que faltou, para um administrador rodar `tune restore`.
- `stop --boot`: o estado do tune já sumiu com o `/run`, e o kernel e o systemd subiram no padrão; só a reserva é
  encerrada, como hoje.
- `extend`: não mexe no preparo.
- `start` com `/run/lock-tune.state` presente (restore anterior falhou): recusa e pede `sudo lock tune restore` a um
  administrador.
- `tune restore` sem reserva ativa: permitido (é o caminho para limpar um restore que falhou), para o dono registrado
  ou um administrador.
- Exclusão mútua: `start`, `stop`, `extend`, `tune apply` e `tune restore` usam o mesmo `flock` de hoje
  (`/run/lock-cmd.lock`). Hoje o `stop --timer` usa `flock -n` e, se o lock estiver ocupado naquele segundo, a
  reserva não termina. Proposta: os modos internos (`--timer`, `--boot`) esperam (`flock -w 120`); os comandos do
  usuário continuam com `-n`.
- O `tune apply` nunca para o `lock-stop.timer` (exceção fixa, pelo nome): sem ele a reserva não acabaria.
- Sinais: durante apply e restore, `HUP`, `INT` e `TERM` disparam o desfazer do que já foi feito (apply) ou são
  ignorados até o fim (restore). Queda do ssh no meio do apply não deixa preparo pela metade.

### 2.5 Idempotência e falha no meio

- `tune apply` com preparo já aplicado e as mesmas opções: confere item a item e reaplica só o que divergiu, sem
  reescrever os valores `_antes`. Opções diferentes: recusa.
- `tune apply` que falha num passo: desfaz em ordem inversa os passos anotados, apaga o estado, sai com 1 e diz qual
  passo falhou ("nada ficou aplicado"). Se o desfazer também falhar, deixa o estado e diz que um administrador tem
  de rodar `tune restore`.
- `tune restore` sem preparo: "Nenhum preparo aplicado (nada a desfazer)", sai com 0.
- Cada escrita em `/sys` é conferida relendo o arquivo (o kernel pode aceitar e ajustar o valor).

### 2.6 Sessões e processos de outros usuários já abertos

- Os processos deles continuam; o `set-property` muda o cpuset dos cgroups na hora e o kernel os migra para R. Nada
  é morto nem parado.
- Afinidade fixada por eles (`taskset`) é preservada como interseção com R e volta inteira quando o cpuset se abre
  de novo (kernel ≥ 6.2 guarda a máscara pedida pelo usuário; as três estão no 7.0). Se a máscara deles estiver toda
  em M ∪ S, a interseção é vazia e o kernel usa R; o apply avisa quem são.
- Processo fixado só numa CPU que vai ser desligada: o kernel quebra a afinidade ("no longer affine to cpuN") e não
  a devolve depois. O apply avisa.
- Gerenciadores de usuário com linger (Docker sem root: joaopedrolopez e allangst na phoenix; heleno e allangst na
  griffin; helenocampos, marialuiza e allangst na pegasus) ficam na `user-UID.slice` de cada um: confinados em R,
  com os contêineres.
- Login novo de administrador durante a reserva: cai no modelo `user-.slice.d`, confinado em R.
- Jobs de cron de qualquer usuário rodam no `cron.service`: confinados em R.

### 2.7 `extend`

- Exige reserva ativa; dono ou administrador; `--until` no mesmo formato e fuso do `start`; novo fim estritamente
  depois do atual (❓4) e até `agora + MAX_DAYS`.
- Ordem: grava o banner novo num temporário e troca com `mv` (atômico); troca o timer (`systemctl stop
  lock-stop.timer`, `reset-failed`, `systemd-run` com o novo fim); se a criação falhar, recria o timer do fim antigo
  e devolve o banner antigo, e sai com 1 ("nada mudou"); grava o estado; `wall`; registro. O drop-in do sshd não
  muda (o `AllowUsers` é o mesmo); o sshd relê o arquivo do `Banner` a cada conexão, então não há reload (o teste
  real confere).
- Mensagem: "Reserva de <Nome> (<login>) estendida até <data> (hora de Brasília). Atualize a agenda da máquina."

### 2.8 Segurança

- Tudo continua rodando como root para qualquer usuário (regra `sudoers` atual, sem mudança). O `lock` nunca executa
  comando nem caminho vindo do usuário; o `tune` não lança processo nenhum.
- Cada valor é validado por expressão regular e faixa antes de qualquer efeito: `--cores` `^[1-9][0-9]?$` e no
  máximo o número de núcleos elegíveis; `--cpus` `^[0-9]{1,4}(,[0-9]{1,4}){0,63}$`, cada CPU existente, ligada, fora
  do núcleo 0, uma por núcleo; enumerações (`off|on`, `stop|keep`...) por `case`; `--mem` `^[1-9][0-9]{0,6}[MG]$` e
  o teto; `--keep-timer` `^[A-Za-z0-9@_.:-]{1,128}\.timer$` **e** presente na lista de timers ativos (o lock só usa
  nomes que o próprio systemd listou). Opção repetida (que não `--keep-timer`) ou desconhecida: erro.
- Caminhos do `/sys` são montados só com inteiros validados. Nada passa por `eval`.
- `LOCK_TEST_ROOT` continua ignorado quando o processo é root de verdade; os caminhos novos (`$ROOT/sys`,
  `$ROOT/run/...`) entram no mesmo prefixo.
- Restore e stop por terceiros: só dono ou administrador. `tune status` e `tune cpus` só leem.

### 2.9 Diferenças entre as máquinas

| | pegasus | phoenix | griffin |
|---|---|---|---|
| Driver de frequência | `intel_cpufreq` (intel_pstate passivo) | `intel_pstate` ativo, HWP | `intel_pstate` ativo, HWP, híbrido |
| Governor hoje | schedutil (8) | powersave (12) | powersave (32) |
| EPP | não existe | balance_performance | balance_performance |
| Turbo hoje (`no_turbo`) | 0 (ligado) | 0 | 0 |
| Base → máximo | 4,0 → 4,4 GHz | 3,7 → 4,7 GHz | P 3,2 → 5,7/6,0; E 2,4 → 4,4 GHz |
| `irqbalance` | ativo | ativo | inativo |
| `thermald` | ativo | ativo | ativo |
| Swap | 16 GB (partição no RAID) | 64 GB (arquivo; 3,9 GB em uso) | 8 GB (arquivo) |
| RAM / `--mem` máx. | 16 GB / 11G | 32 GB / 27G | 128 GB / 121G |
| Serviços a notar | `nvidia-persistenced` | NUT, `nvidia-persistenced` (failed) | Ollama, `nvidia-persistenced` |

Comuns: kernel 7.0.0-44, systemd 259, cgroup v2 com `cpu memory pids` na raiz (o `cpuset` só é ligado pelo systemd
quando alguma unidade usa `AllowedCPUs`), os mesmos 18 timers ativos, `smt/control=on`, CPU 0 sem `online`.

### 2.10 Riscos

1. **Desligar CPU com processos de outros**: migram; afinidade exclusiva é quebrada (2.6). Threads do kernel por CPU
   estacionam. O driver NVIDIA convive com hotplug, mas não foi testado aqui: o teste real confere `nvidia-smi` e
   `journalctl -k` depois de desligar e religar.
2. **Ollama (griffin)**: fica no `system.slice`, confinado em R; inferência na CPU fica mais lenta, a GPU segue
   livre para ele. O `tune` não para serviços além do u-u (❓6).
3. **Um mês sem timers**: sem atualizações de segurança, `logrotate`, `fstrim`, `tmpfiles-clean`, `man-db`. No
   restore, os `Persistent=yes` disparam juntos; o `apt-daily-upgrade` pode trazer um driver NVIDIA novo pelo
   `-security` e deixar a GPU em "Driver/library version mismatch" até recarregar o módulo (como em 05/12 na phoenix).
   Durante a campanha isso não acontece, o que é bom para a medição.
4. **Aluno esquece de estender**: o timer encerra a reserva e desfaz o preparo no meio da campanha; o experimento
   segue rodando sem preparo. Defesas: `tune status -q` antes e depois de cada execução, "faltam ..." no `status` e
   no motd, registro em `/var/log/lock.log`, aviso antes do fim (❓5).
5. **Processos do dono fora do `taskset`** (o tmux, o dockerd sem root dele, um `htop`) podem cair em M. É escolha do
   dono; o help manda fixar o harness em R.
6. **`thermald`** pode baixar `max_perf_pct` sob calor; o `tune status` confere e mostra os contadores de
   throttling. Com o turbo desligado, a temperatura cai bastante.
7. **`daemon-reload`** no apply e no restore: operação corriqueira (o apt faz a toda hora), sem efeito em serviços
   rodando.
8. **Reboot**: desfaz tudo e mata o experimento. Na phoenix, reinício a quente pode travar no POST.
9. **Outro administrador mexendo à mão** durante o preparo: o `tune status` acusa divergência; o restore volta ao
   valor anotado antes, não ao que ele pôs.

### 2.11 O que fica de fora, e por quê

- **Lançar o experimento** (`lock tune run`): exigiria root lançando comando do usuário, não funciona com Docker sem
  root e perde o ambiente da sessão (conda, variáveis). O `taskset` resolve sem privilégio.
- **Confinar as sessões do próprio dono** em R (e deixar M só para `systemd-run --user`): o `taskset -c M` direto no
  terminal falharia com "Invalid argument", e dependeria de drop-ins de prefixo para escopos transitórios
  (`session-.scope.d`), comportamento que não conferi. Fica a disciplina do `taskset`.
- **Afinidade das interrupções** (`/proc/irq/*/smp_affinity`): exige parar o `irqbalance` (ativo na pegasus e na
  phoenix), e as IRQs gerenciadas do NVMe são por CPU e não se movem. Medir antes no teste real (❓8).
- **`isolcpus`, `nohz_full`, `rcu_nocbs`**: parâmetros de boot; reboot encerra a reserva e, na phoenix, arrisca o
  POST.
- **Partições `isolated` do cpuset**: o systemd 259 não as gerencia, e escrever no cgroupfs por fora do systemd
  conflita com ele.
- **Fixar a frequência** (`scaling_min_freq = scaling_max_freq`): com turbo desligado e `performance`, os núcleos
  ficam na base; dá para acrescentar depois.
- **GPU** (clocks, persistence mode, `nvidia-smi -lgc`) e **`drop_caches`** entre execuções (seria um `sudo` por
  execução): não pedidos.
- **Desligar o SMT da máquina inteira** (`smt/control=off`): tira metade das CPUs dos outros sem ganho para M.
- **Parar o cron ou outros serviços**: o que roda neles fica em R; parar serviços é decisão de administrador.
- **Monitoramento contínuo**: é do harness; o `lock` dá o `tune status` (com `--load`) para ele chamar.
- **Timers `--user`** dos outros usuários: rodam nos gerenciadores deles, confinados em R.

### 2.12 Arquivos que mudam

- `src/lock`: `cmd_extend`, `cmd_tune` (`apply`, `restore`, `status`, `cpus`), integração com `cmd_stop` e
  `cmd_status`, `help` longo, `flock -w` nos modos internos, registro; `VERSION=1.1.0`.
- `etc/lock.conf`: `TUNE_KEEP_TIMERS=""`, `TUNE_MIN_REST=2`, `TUNE_MEM_RESERVE=4G` (com comentários). O
  `install.sh` não sobrescreve o `/etc/lock.conf`: nas máquinas, as variáveis novas valem pelo padrão do script até
  alguém editá-lo.
- `etc/update-motd.d/05-lock`: nada (já chama `lock status`, que passa a mostrar o preparo).
- `README.md` (o outro agente está nele): tirar "does not touch CPU frequency, cores, services", documentar o tune e
  o extend. `CHANGELOG.md`: 1.1.0.
- `install.sh`: criar `/var/log/lock.log` (0644) e, no `--uninstall`, rodar `tune restore` antes do `stop`.
- `tests/`: ver 2.13.

### 2.13 Plano de testes e de implementação

**Testes de unidade** (bats, `LOCK_TEST_ROOT`, como os de hoje): o `helper.bash` ganha `fake_sys pegasus|phoenix|
griffin`, que monta `$R/sys/devices/system/cpu/...` (topologia, `online`, `cpufreq`, `intel_pstate`), `cpu_core` e
`cpu_atom`, `workqueue/cpumask`, `thermal_throttle`, `hwmon` e `$R/proc/meminfo` com os valores conferidos nas três
(ver a seção 3); o stub `systemctl` passa a responder `list-units --type=timer`, `show -p ... --value`, `is-active`
a partir de arquivos em `$R/stub/` e a registrar `set-property`, `stop`, `start`, `daemon-reload`; stub novo para
`pgrep`. Falha de escrita simulada com `chmod 444` no arquivo do `/sys` falso (o teste roda sem root). Casos:

1. `extend`: sem reserva; por terceiro (recusa) e por admin (aceita); formato; fim anterior ao atual; mais de
   `MAX_DAYS` a partir de agora (e aceito quando o total passa de 14 dias desde o `start`); timer recriado com a
   hora certa; falha no `systemd-run` devolve timer e banner antigos; banner e estado atualizados; `wall`.
2. `tune apply`, validação: sem reserva; terceiro; cada opção com valor inválido; `--cores 0`, `--cores` acima do
   máximo; `--cpus 0`; `--cpus 5,11` (mesmo núcleo); CPU inexistente; `--keep-timer "x;rm -rf /"` e timer não ativo;
   `--mem` acima do teto; opção repetida; `--cores` com `--cpus`.
3. Escolha de CPUs nas três topologias (a tabela de 2.1), com `--cores 1..máx` e `--sibling on`.
4. Efeitos: valores escritos no `/sys` falso; chamadas `set-property` esperadas (inclusive a ausência para a slice do
   dono); drop-ins criados; timers parados sem o `lock-stop.timer`; estado gravado.
5. Restore devolve exatamente os valores anteriores (pegasus: `schedutil`; phoenix: `powersave` + EPP); religa só as
   CPUs que desligou; apaga só os drop-ins que criou.
6. Falha no meio (cada passo): rollback completo, estado apagado, saída 1.
7. Idempotência: apply duas vezes com as mesmas opções (segunda reaplica só o divergente); com opções diferentes
   recusa; restore duas vezes.
8. `stop`, `stop --timer`: restore antes; `stop --boot`: não toca em `/sys`; restore que falha não impede o `stop`.
9. `tune status`: conferido (0), divergências (1), `-q` sem saída; `tune cpus` e `--rest`; sem preparo (1).
10. Apt rodando: recusa.

**Ponta a ponta** (CI, VM descartável): `tune apply --turbo keep --governor keep` (a VM não tem `cpufreq`), conferir
`cpuset.cpus.effective` de `system.slice` e de uma slice de outro usuário, timers parados e religados, `systemctl
show` idêntico depois do restore; `extend` move o `lock-stop.timer`. Se a VM permitir hotplug, desligar e religar uma
CPU.

**Teste real** (com o ok do Leo a cada passo, numa janela livre na agenda da máquina e sem carga de outros; ordem:
pegasus, griffin, phoenix):

1. Foto antes (só leitura): todos os valores do `/sys` acima, `systemctl show` das unidades, `list-timers`,
   `cpuset.cpus.effective` de cada cgroup de primeiro e segundo nível; guardada no `registro.md` da máquina.
2. `lock start` (+40 min), `tune apply` com os padrões; conferir o estado contra a foto.
3. Como o dono, `taskset -c M` funciona; um laço ocupado em `systemd-run --uid=nobody --slice=user-65534.slice`
   (fatia criada depois do apply: testa o modelo) e outro em `systemd-run` (system.slice) ficam em R
   (`Cpus_allowed_list` e `/proc/stat` por CPU durante 60 s).
4. `nvidia-smi`, `journalctl -k` sem erro; na griffin, uma consulta ao Ollama; na phoenix, `upsc PhoenixUPS`.
5. Mexer no governor à mão → `tune status -q` sai com 1 → `tune apply` reaplica.
6. `tune restore` → foto depois idêntica à de antes (diff vazio).
7. `tune apply` + `lock stop` → foto idêntica; `tune apply` + reserva de 3 min sem `stop` → o timer desfaz.
8. `extend` → `list-timers` mostra o fim novo; login de terceiro recusado com o banner novo, sem reload do sshd.
9. Reboot com preparo aplicado: só na pegasus (risco do POST na phoenix, usuários na griffin).
10. Contar interrupções em M (`/proc/interrupts`) durante o passo 3, para a ❓8.

**Implementação**, passo a passo (regra dos modelos: forte para desenho e revisão, mais fraco para implementar):

1. `extend` + testes. Modelo/esforço: Sonnet, effort high (pequeno, mas mexe no timer da reserva).
2. Topologia, validação e arquivo de estado (funções puras) + testes com os três `/sys` falsos. Modelo/esforço:
   Sonnet, effort high (lógica com casos de borda; o protótipo em `docs/prototipos/` é o ponto de partida).
3. `tune apply`/`restore` com write-ahead e rollback, integração com `stop`, `flock -w`. Modelo/esforço: Sonnet,
   effort xhigh (é o trecho de risco: root, falha no meio).
4. `tune status`/`cpus`, `status`, help, `lock.conf`, `install.sh`, CHANGELOG (README depois do ramo do outro agente).
   Modelo/esforço: Sonnet, effort medium (mecânico, com o texto já pronto).
5. Revisão: um agente despachado abre o `/code-review` em Opus, nível `high`. Modelo/esforço: Opus, effort high.
6. Ponta a ponta no CI. Modelo/esforço: Sonnet, effort medium.
7. Teste real nas três (regra 1 da pasta `servidores`). Modelo/esforço: Opus, effort high (intervenção em máquina
   multiusuário).

### 2.14 Achados laterais

- **O `start` não vê o Docker sem root.** Ele pergunta ao `docker` do root, e o Docker do sistema foi desligado nas
  três em 05/12; os contêineres dos usuários (ex.: os 2 do João Pedro na phoenix, em
  `user@1006.service/user.slice/docker-*.scope`) só aparecem se estiverem gastando CPU na amostra de 2 s. Fora do
  escopo desta mudança (❓9).
- **griffin quente**: com 30 processos `python` do heleno a 100% (carga 30), uma leitura deu 100 °C no pacote
  (TjMax) e a seguinte 67 °C; `package_throttle_count` = 2.610.263 em 3 dias e 7 h de uptime; núcleos P a 3,6 GHz
  (abaixo da base de turbo). Para medir tempo na griffin, o turbo desligado e a comparação dos contadores de
  throttling por execução são obrigatórios.
- O `nvidia-persistenced` está `failed` na phoenix (não afeta o desenho).

## 3. Perguntas abertas

❓1. Colocar o experimento nas CPUs de medição pelo `taskset` do próprio dono (o `lock` só garante que ninguém mais
usa essas CPUs), em vez de um `sudo lock tune run` que lança o programa?
➡️ `taskset`: sem root lançando comando de usuário, funciona com Docker sem root e com conda.

❓2. Padrões do `tune apply`: 1 núcleo, irmã desligada, resto confinado, turbo desligado, `performance`, timers
parados, sem swap para o dono, sem teto de memória?
➡️ Sim, como no protocolo do noWorkflow.

❓3. Exceções fixas de timers no `/etc/lock.conf` das três (`TUNE_KEEP_TIMERS`)?
➡️ `sysstat-collect.timer`: amostra a cada 10 min, custo desprezível em R, e o `sar -P ALL` vira o registro da
carga da máquina durante a campanha inteira.

❓4. O `extend` pode encurtar a reserva?
➡️ Não: só estende; para acabar antes, `stop` na hora.

❓5. Avisar o dono antes do fim da reserva, para ele não esquecer de estender?
➡️ Sim, sem e-mail: `wall` às sessões do dono 24 h antes (um segundo timer transitório) e "faltam ..." no `status` e
no motd.

❓6. Oferecer parada de serviços além do u-u (ex.: Ollama na griffin), por lista fechada no `/etc/lock.conf`?
➡️ Não agora: o Ollama fica confinado em R; se um experimento de GPU precisar, o dono pede ao administrador.

❓7. Criar o `/var/log/lock.log` (histórico de reservas e preparos, legível por todos)?
➡️ Sim: é a prova, para o aluno, de que o preparo valeu a campanha toda.

❓8. Mover interrupções (IRQs) para fora das CPUs de medição, parando o `irqbalance` durante o preparo?
➡️ Não na 1.1.0; contar as interrupções em M no teste real e decidir com o número.

❓9. Ensinar o `start` a ver contêineres do Docker sem root de outros usuários?
➡️ Sim, numa mudança separada (o check de CPU já pega os que estão trabalhando).

❓10. Ordem do teste real?
➡️ pegasus primeiro (menos usuários, 4 núcleos), depois griffin (híbrida; esperar o heleno terminar), por último a
phoenix, antes da campanha do João Pedro.

## 4. Notas para a implementação

Tudo o que foi conferido em 08/12/2026 (por `ssh NOME`, como `leomurta`, sem `sudo`), para não ter de repetir.

### 4.1 Topologia (`lscpu -e=CPU,CORE,SOCKET,NODE,ONLINE,MAXMHZ,MINMHZ` e `/sys`)

pegasus (i7-4790K):

```text
CPU CORE SOCKET NODE ONLINE    MAXMHZ   MINMHZ
  0    0      0    0    yes 4400.0000 800.0000
  1    1      0    0    yes 4400.0000 800.0000
  2    2      0    0    yes 4400.0000 800.0000
  3    3      0    0    yes 4400.0000 800.0000
  4    0      0    0    yes 4400.0000 800.0000
  5    1      0    0    yes 4400.0000 800.0000
  6    2      0    0    yes 4400.0000 800.0000
  7    3      0    0    yes 4400.0000 800.0000
thread_siblings_list: cpu0:0,4 cpu1:1,5 cpu2:2,6 cpu3:3,7 (e simétricos)
```

phoenix (i7-8700K):

```text
CPU CORE ... MAXMHZ     (CPUs 0-5 = núcleos 0-5; CPUs 6-11 = núcleos 0-5 de novo)
  0    0     4700.0000
  ...
  5    5     4700.0000
  6    0     4700.0000
  ...
 11    5     4700.0000
thread_siblings_list: cpu0:0,6 cpu1:1,7 cpu2:2,8 cpu3:3,9 cpu4:4,10 cpu5:5,11
```

griffin (i9-14900KF, híbrido):

```text
CPU CORE MAXMHZ
 0,1    0  5700      2,3    1  5700      4,5    2  5700      6,7    3  5700
 8,9    4  6000     10,11   5  6000     12,13   6  5700     14,15   7  5700
16..31  8..23  4400   (um núcleo E por CPU, sem irmã)
/sys/devices/cpu_core/cpus: 0-15
/sys/devices/cpu_atom/cpus: 16-31
thread_siblings_list: cpu0:0-1 cpu2:2-3 ... cpu14:14-15; cpu16:16 ... cpu31:31
base_frequency: cpu14 3200000 (P), cpu16 2400000 (E); cpuinfo_max_freq: cpu14 5700000, cpu16 4400000
```

`topology/core_id` (lido de cada `cpuN`):

```text
pegasus: 0:0 1:1 2:2 3:3 4:0 5:1 6:2 7:3                       (igual ao CORE do lscpu -e)
phoenix: 0:0 1:1 2:2 3:3 4:4 5:5 6:0 7:1 8:2 9:3 10:4 11:5      (igual ao CORE do lscpu -e)
griffin: 0:0 1:0 2:4 3:4 4:8 5:8 6:12 7:12 8:16 9:16 10:20 11:20 12:24 13:24 14:28 15:28
         16:32 17:33 ... 31:47                                  (esparso; o lscpu -e mostra 0-7 e 8-23)
griffin cpu0:  die_id=0 cluster_id=0  cluster_cpus_list=0-1   core_cpus_list=0-1
griffin cpu16: die_id=0 cluster_id=64 cluster_cpus_list=16-19 core_cpus_list=16   (E em grupos de 4 com L2 comum)
```

Os rótulos do `coretemp` seguem o `core_id` (`Core_0`, `Core_4`, …, `Core_28`, `Core_32` … `Core_47` na griffin).

Comum às três: `/sys/devices/system/cpu/cpu0/online` **não existe** (CPU 0 não desliga); `smt/control` = on,
`smt/active` = 1; `online` = todas, `offline` vazio. Atenção ao formato: `thread_siblings_list` vem com vírgula na
pegasus e na phoenix (`0,4`) e com hífen na griffin (`0-1`); o parser tem de aceitar listas com faixas. Uma CPU
desligada sai da `thread_siblings_list` das irmãs e perde `topology/` (ver 2.1); o `cpufreq/` dela também não deve ser
lido enquanto estiver desligada: gravar governor, EPP e limites **antes** de desligar.

### 4.2 Frequência

| | pegasus | phoenix | griffin |
|---|---|---|---|
| `cpu0/cpufreq/scaling_driver` | intel_cpufreq | intel_pstate | intel_pstate |
| `intel_pstate/status` | passive | active | active |
| `intel_pstate/no_turbo` | 0 | 0 | 0 |
| `cpufreq/boost` | não existe | não existe | não existe |
| `intel_pstate/hwp_dynamic_boost` | não existe | 0 | 0 |
| `intel_pstate/min_perf_pct` / `max_perf_pct` | 18 / 100 | 17 / 100 | 15 / 100 |
| `scaling_available_governors` | conservative ondemand userspace powersave performance schedutil | performance powersave | performance powersave |
| governor atual | 8× schedutil | 12× powersave | 32× powersave |
| `energy_performance_preference` | não existe | 12× balance_performance | 32× balance_performance |
| `energy_performance_available_preferences` | — | default performance balance_performance balance_power power | igual |
| `cpu0` `scaling_min_freq` / `scaling_max_freq` | 800000 / 4400000 | 800000 / 4700000 | 800000 / 5700000 |
| `base_frequency` | não existe (modelo diz "@ 4.00GHz") | 3700000 | 3200000 |
| `cpufreq/policy*` | 8 | 12 | 32 |
| `cpu0/power/energy_perf_bias` | 6 | 6 | não existe |
| `cpuidle/current_driver` | intel_idle | intel_idle | intel_idle |

Armadilhas: (a) `powersave` no `intel_cpufreq` é o governor genérico (frequência mínima); (b) a pegasus não tem EPP
nem `base_frequency`: o código não pode supor esses arquivos; (c) ao trocar `performance` → `powersave` no
`intel_pstate` ativo, o driver restaura o EPP guardado, mas escrever o EPP com o governor em `performance` falha
(EBUSY): restaurar o governor antes; (d) depois de `no_turbo` 1 → 0, conferir se `scaling_max_freq` voltou ao valor
anterior.

### 4.3 cgroups e systemd

```text
systemd 259 (259.9-0ubuntu0.1); kernel 7.0.0-44-generic nas três
/sys/fs/cgroup/cgroup.subtree_control: cpu memory pids      (cpuset ainda não ligado)
cgroups de primeiro nível: init.scope system.slice user.slice + *.mount (sem processos); sem machine.slice
user.slice/cgroup.subtree_control: cpu memory pids
systemctl show user@1000.service -p Delegate -p DelegateControllers: Delegate=yes DelegateControllers=cpu memory pids
init.scope / system.slice / user.slice: AllowedCPUs=[] EffectiveCPUs=[] MemoryMax=infinity
/run/systemd/system.control/: não existe (ninguém usou set-property --runtime)
/usr/lib/systemd/system/user-.slice.d/10-defaults.conf: [Slice] TasksMax=33%   (o modelo de fatia de usuário existe)
linger (loginctl list-users): pegasus helenocampos marialuiza allangst; phoenix joaopedrolopez allangst;
                              griffin heleno allangst
Docker sem root (phoenix, joaopedrolopez):
  /sys/fs/cgroup/user.slice/user-1006.slice/user@1006.service/app.slice/docker.service
  /sys/fs/cgroup/user.slice/user-1006.slice/user@1006.service/user.slice/docker-<id>.scope   (2 contêineres)
  user@1006.service/cgroup.subtree_control: cpu memory pids; memory.swap.max e memory.zswap.* presentes
```

Comandos a usar (não testados com escrita, por regra):

```sh
systemctl show -p AllowedCPUs --value system.slice           # vazio = sem restrição
systemctl set-property --runtime system.slice AllowedCPUs=0-4,6-10
systemctl set-property --runtime system.slice AllowedCPUs=   # volta a "sem restrição"
cat /sys/fs/cgroup/system.slice/cpuset.cpus.effective        # conferência depois de cada set-property
systemctl list-units --type=slice --plain --no-legend        # user-UID.slice carregadas
systemctl set-property --runtime user-1006.slice MemorySwapMax=0
systemctl list-units --type=timer --state=active --plain --no-legend | awk '{print $1}'
```

O `set-property --runtime` grava `/run/systemd/system.control/<unidade>.d/50-<Propriedade>.conf`. Os drop-ins de
todos os diretórios e do modelo por prefixo (`user-.slice.d`) são aplicados em ordem do nome do arquivo; arquivo de
mesmo nome num diretório mais específico (`user-1006.slice.d/40-lock-tune.conf`) substitui o do modelo. Não conferi
se o `daemon-reload` reaplica `AllowedCPUs` em fatias já em execução: por isso as existentes recebem
`set-property`, e o modelo cobre só as novas; o teste real confere `cpuset.cpus.effective` de cada uma.

### 4.4 Timers e serviços

```text
Timers ativos (os mesmos 18 nas três):
anacron.timer apt-daily-upgrade.timer apt-daily.timer dpkg-db-backup.timer e2scrub_all.timer exim4-base.timer
fstrim.timer fwupd-refresh.timer logrotate.timer man-db.timer motd-news.timer sysstat-collect.timer
sysstat-rotate.timer sysstat-summary.timer systemd-tmpfiles-clean.timer ua-timer.timer
update-notifier-download.timer update-notifier-motd.timer
(o lock-stop.timer aparece aqui durante uma reserva)

apt-daily-upgrade.timer: OnCalendar=*-*-* 06:00:00, Persistent=yes
unattended-upgrades.service: ativo, enabled; Description=Unattended Upgrades Shutdown;
  ExecStart=/usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal
cron ativo; anacron.service inativo (o anacron.timer, de hora em hora, é quem roda cron.daily/weekly)
/etc/cron.d: anacron e2scrub_all
/var/spool/cron/crontabs: ilegível sem root (o lock roda como root; o teste usa o diretório falso)
irqbalance: pegasus ativo, phoenix ativo, griffin inativo
thermald: ativo nas três; tuned, power-profiles-daemon, cpufrequtils, ondemand: inativos
ollama: ativo só na griffin; nvidia-persistenced: ativo na pegasus e na griffin, failed na phoenix
```

### 4.5 Memória, sensores e afins

```text
MemTotal: pegasus 16310036 kB; phoenix 32794960 kB; griffin 131721552 kB
swapon: pegasus /dev/md126p3 15,9G (0 usado); phoenix /swapfile 64G (3,9G usado); griffin /swap.img 8G (14M)
hwmon coretemp: pegasus hwmon2, phoenix hwmon4, griffin hwmon4 (o número muda: procurar por name = coretemp)
  temp1_label = "Package id 0"; griffin: temp1_crit 100000, temp1_max 80000
/sys/devices/virtual/workqueue/cpumask: pegasus ff, phoenix fff, griffin ffffffff (hexadecimal, sem 0x)
/proc/irq/default_smp_affinity: igual à máscara acima
cpuN/thermal_throttle/{package,core}_throttle_count: existem (griffin cpu0: 2610263 / 0)
taskset, chrt, pgrep: /usr/bin (util-linux e procps, não uutils)
```

### 4.6 Armadilhas do ambiente

- **uutils**: o `date` não serve (`gnudate`, já tratado). `who` não vê sessões (sem `/run/utmp`): usar `loginctl`.
  O `join` do uutils quebrou o `tiger`; evitar `join`, `numfmt` e opções GNU pouco comuns de `sort`, `cut`, `tr`;
  fazer as contas de lista de CPUs e máscaras hexadecimais em bash/awk.
- **sudo-rs**: zera o ambiente (as variáveis `OMP_*` do aluno não chegam ao `lock`, e nem devem); `SUDO_USER` é
  confiável; `secure_path` define o `PATH`. Conferir no teste real que `sudo lock tune apply` com opções longas e
  aspas chega intacto.
- **`intel_cpufreq` × `intel_pstate`**: ver 4.2.
- **NVIDIA**: o driver chega pelo `-security` e, atualizado sozinho, deixa "Driver/library version mismatch" até
  recarregar o módulo; parar os timers evita isso durante a campanha e concentra o risco no restore. O `start` conta
  processo do usuário `ollama` na GPU como "de outros" e recusa: na griffin, reservar quando o Ollama tiver modelo
  carregado (ele descarrega depois de 5 min parado) falha.
- **Ollama** (griffin): `ollama.service` no `system.slice`, 127.0.0.1:11434, modelos no `/nvme`.
- **Numeração**: irmãs N/N+k na pegasus e na phoenix, adjacentes na griffin; nunca deduzir uma da outra.
- **CPU 0** sem `online`.
- **`cpuset` desligado na raiz** até a primeira unidade com `AllowedCPUs`; depois disso fica ligado até o reboot
  (inofensivo).

### 4.7 Protótipos (`docs/prototipos/`, sem commit)

- `tune-cpus.sh`: a escolha de M, S e R (2.1) com a validação de `--cores`, `--cpus`, `--sibling` e o mínimo do
  resto; lê um `/sys` real ou falso (`SYS=/caminho`); só lê. Compatível com bash 3.2 (o Mac não tem bash 4) e com o
  bash 5 das máquinas. As funções `expand` (lista com faixas → números) e `compress` (números → `0-4,6-10`, o formato
  do `taskset -c` e do `AllowedCPUs=`) podem ir direto para o `src/lock`.
- `fake-sys.sh DIR pegasus|phoenix|griffin`: monta um `/sys` falso com a topologia, a frequência, o `no_turbo`, a
  máscara das workqueues e o `coretemp` conferidos (com os `core_id` reais). Base para o `fake_sys` do `helper.bash`.
- `testa-tune-cpus.sh`: 29 casos (padrões das três, `--cores` até o máximo e além, `--sibling on`, listas
  explícitas, núcleo 0, CPU inexistente, mesmo núcleo duas vezes, injeção em `--cpus`, CPU já desligada como o kernel
  a mostra, aviso de núcleo E). Resultado no Mac: 29 casos, 0 falhas.

Defeito achado e corrigido no protótipo: `expand` devolvia a lista com espaço no começo, e `${s%% *}` (primeira CPU
da lista de irmãs) saía vazio; todos os núcleos viravam "núcleo 0". Vale para o código final: listas sem espaço nas
pontas, ou ler a primeira com `read -r first _ <<< "$s"`.

### 4.8 Protótipo rodado nas máquinas (só leitura, `ssh NOME 'bash -s -- ARGS' < tune-cpus.sh`)

```text
pegasus (padrão)              cpus_medicao=3         cpus_desligadas=7      cpus_resto=0-2,4-6   nucleos=3:3,7
pegasus --cores 3             cpus_medicao=1-3       cpus_desligadas=5-7    cpus_resto=0,4
pegasus --cores 2 --sibling on cpus_medicao=2-3,6-7  cpus_desligadas=       cpus_resto=0-1,4-5
phoenix (padrão)              cpus_medicao=5         cpus_desligadas=11     cpus_resto=0-4,6-10  nucleos=5:5,11
phoenix --cores 3             cpus_medicao=3-5       cpus_desligadas=9-11   cpus_resto=0-2,6-8
phoenix --cores 2 --sibling on cpus_medicao=4-5,10-11 cpus_desligadas=      cpus_resto=0-3,6-9
griffin (padrão)              cpus_medicao=14        cpus_desligadas=15     cpus_resto=0-13,16-31 nucleos=28:14-15
griffin --cores 3             cpus_medicao=10,12,14  cpus_desligadas=11,13,15 cpus_resto=0-9,16-31
griffin --cores 2 --sibling on cpus_medicao=12-15    cpus_desligadas=       cpus_resto=0-11,16-31
```

Iguais à tabela de 2.1 e aos `/sys` falsos.

### 4.9 Esboços para o código (não testados)

Leitura dos timers a parar (nomes só do systemd; exceções comparadas por igualdade exata):

```bash
tune_timers_to_stop() {   # $1 = exceções separadas por espaço
    local t
    systemctl list-units --type=timer --state=active --plain --no-legend 2>/dev/null | awk '{print $1}' |
    while read -r t; do
        case " lock-stop.timer $1 " in *" $t "*) continue ;; esac
        printf '%s\n' "$t"
    done
}
```

Apt rodando (o dpkg usa trava `fcntl`, então `flock` não a vê):

```bash
apt_busy() {
    systemctl is-active -q apt-daily.service apt-daily-upgrade.service && return 0
    pgrep -x 'apt|apt-get|aptitude|dpkg|unattended-upgr' >/dev/null
}
```

Gravação write-ahead do estado (uma linha por fato, antes de mudar):

```bash
st() { printf '%s=%s\n' "$1" "$2" >> "$TUNE_STATE"; }          # TUNE_STATE=$ROOT/run/lock-tune.state
st turbo_antes "$(cat "$NO_TURBO")"; echo 1 > "$NO_TURBO"; [ "$(cat "$NO_TURBO")" = 1 ] || fail turbo; st passo turbo
```

Máscara hexadecimal das workqueues a partir de uma lista (até 64 CPUs, aritmética do bash):

```bash
mask_of() { local m=0 c; for c in $(expand "$1"); do m=$(( m | (1 << c) )); done; printf '%x\n' "$m"; }
# conferido no Mac: pegasus R = 0-2,4-6 -> 77 ; phoenix R = 0-4,6-10 -> 7df ; griffin R = 0-13,16-31 -> ffff3fff
```

Unidades de primeiro nível a confinar (tudo, menos `user.slice` e `-.slice`), e fatias de usuário carregadas:

```bash
systemctl list-units --type=slice,scope --plain --no-legend --all | awk '{print $1}' |
    grep -E '^(init\.scope|[a-z0-9]+\.slice)$' | grep -vx -e user.slice -e -.slice
systemctl list-units --type=slice --plain --no-legend | awk '{print $1}' | grep -E '^user-[0-9]+\.slice$'
```

## 5. Decisões do Leo (08/12/2026, 22:50) — valem sobre o resto deste documento

- Perguntas 1–10 da seção 3: todas aprovadas com a recomendação. Na 1 (`taskset`), o help tem de ensinar o uso
  com exemplos (já ensina; manter).
- Pergunta 5 (aviso antes do fim): além do `wall` e do "faltam ..." no `status`/login, **e-mail para a conta do
  dono na máquina** (`mail -s ... LOGIN`, pelo `/usr/bin/mail` que existe nas três): se ele tem `~/.forward`,
  sai para fora; senão fica na entrega local. **Sem cópia para os administradores** ("se ele não renovar, azar
  é o dele"). Falha no envio não pode quebrar nada (só registra no log).
- Melhoria a avaliar na implementação: com `--confine on`, as sessões do próprio dono (ssh, tmux, htop) também
  caírem por padrão nas CPUs do resto, e só o que ele lançar com `taskset -c "$(lock tune cpus)"` ir para as de
  medição. Se a hierarquia de cgroups não permitir isso sem root (o `taskset` não ultrapassa o cpuset da
  unidade), manter como está (o help já manda fixar harness e tmux no resto) e documentar o motivo.
- Teste real: pegasus numa janela livre; phoenix na janela do João Pedro (o Leo reserva antes dele, instala,
  testa, encerra); griffin depois que o heleno terminar.

## 6. Estado da implementação (09/12/2026, 01:30)

- Ramo `feat/extend-tune`: implementação (7 commits), revisão `/code-review high` (Opus) com 7 achados
  confirmados e 4 plausíveis, todos corrigidos (6 commits, 124 testes bats, shellcheck limpo); CI verde nos dois
  jobs (lint/unit e e2e com sshd, systemd e sudo reais). Sem PR nem merge no `main`.
- Teste real na **pegasus** (09/12 00:38–01:10): ciclo completo (start, tune apply com padrões, apply repetido,
  taskset, extend, tune restore, apply + stop) passou; o estado da máquina voltou idêntico ao de referência. O
  `lock` da pegasus voltou à 1.0.0 (a 1.1.0 só fica instalada depois de testada também na phoenix); ficou o
  `/var/log/lock.log` com o histórico do teste e as cópias em `/root/lock-1.0-backup` e `/root/lock.conf-backup`.
- **phoenix** não testada: agenda com "João Pedro (MEDE TEMPO)" de 07/12 a 25/12. **griffin** não testada (em uso).
- Não testado ainda: fim natural pelo timer, opções fora do padrão (`--sibling on`, `--cores N`, `--mem`),
  login de outro usuário barrado, aviso de 24 h (reserva de teste tinha menos de 24 h, então não há
  `lock-warn.timer`: comportamento previsto), comportamento depois de reboot.
- Observação do teste: o `apt-daily.service` disparou logo depois do `start` e o primeiro `tune apply` foi
  recusado por ~4 min (apt baixando pacotes). Recusa correta; avaliar esperar com limite de tempo.
- **phoenix** (09/12, ~13:00): mesmo ciclo, já com a espera pelo apt; passou, estado idêntico depois. Ficou
  instalada a 1.1.0 (cópias da 1.0.0 em `/root/`). Merge no `main` e instalação na pegasus em seguida.
