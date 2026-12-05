#!/usr/bin/env bash
# ╔═══════════════════════════════════════════════════════════════════════════════════════╗
# ║  db-aplicar.sh — aplica um .sql do repo em PRODUÇÃO, com trilha atômica.                ║
# ║                                                                                        ║
# ║  Uso:  bun run db:aplicar db/arquivo.sql            (aplica de verdade)                 ║
# ║        bun run db:aplicar db/arquivo.sql --ensaio   (roda e faz ROLLBACK; não grava)    ║
# ║        bun run db:aplicar <migration.sql> --atestar [--autor <nome>] [--pos <prova.sql>]║
# ║          (migration JÁ aplicada fora do envelope: prova read-only e só então recibo)    ║
# ║                                                                                        ║
# ║  Substitui a colagem manual no SQL Editor do Lovable. O que ele garante, e por quê:     ║
# ║                                                                                        ║
# ║  1. SONDA FAIL-CLOSED do wrapper. `command -v` não basta: wrapper presente-porém-       ║
# ║     quebrado esvazia o guard igual (docs/historico/sonda-ausente-em-script-que-apaga).  ║
# ║     Exigimos RESPOSTA POSITIVA do banco antes de qualquer coisa.                        ║
# ║  2. ARQUIVO COMMITADO. O que roda em produção precisa existir na história do repo —     ║
# ║     senão o ledger aponta para bytes que ninguém consegue recuperar depois.             ║
# ║  3. SHA-256 dos bytes EXATOS. É a identidade do que foi aplicado, não o nome do arquivo.║
# ║  4. TENTATIVA gravada FORA da transação; RECIBO gravado DENTRO. Apply que falha deixa   ║
# ║     cicatriz; apply que volta atrás não deixa recibo. As duas metades são o contrato.   ║
# ║  5. ON_ERROR_STOP + MARCADOR POSITIVO DE FIM. Sem os dois, `psql -f` sai 0 com ERROR    ║
# ║     no meio — a armadilha que este repo já pagou                                        ║
# ║     (docs/historico/psql-ro-exit-zero-em-sql-que-falhou.md). Ausência de erro NÃO é     ║
# ║     prova de sucesso: só o marcador é.                                                  ║
# ║  6. NUNCA reaplica resultado DESCONHECIDO. Resposta perdida ≠ falha. Reaplicar por      ║
# ║     reflexo é como se aplica uma migration duas vezes.                                  ║
# ║                                                                                        ║
# ║  7. O 4 exige EVIDÊNCIA DE ABORTO VINDA DO SERVIDOR (`ERROR:`/`ERRO:` respondido a um   ║
# ║     comando). Conexão perdida é 5: o rótulo minúsculo `error:`/`erro:` é o CLIENTE      ║
# ║     falando, e ele não sabe se o COMMIT chegou antes de a resposta morrer.              ║
# ║                                                                                        ║
# ║  Exit codes: 0 aplicado · 2 uso/preflight · 3 já aplicado (no-op) · 4 falhou (rollback  ║
# ║              limpo, PROVADO pelo servidor) · 5 DESCONHECIDO, conexão perdida inclusive  ║
# ║              (exige humano) · 6 não consegui consultar                                  ║
# ╚═══════════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

RW="${AFIACAO_PSQL_RW:-$HOME/.config/afiacao/psql-rw}"
MARCADOR='FIM_APLICACAO_OK'
LOG_DIR="${TMPDIR:-/tmp}"

msg() { printf '%s\n' "$*" >&2; }
# Recibo novo → os caches `recibos-<ar>-<head>` do vigia do Publish (scripts/lovable-vigia.sh) ficam velhos:
# apagá-los faz o PRÓXIMO tick reler o banco, em vez de esperar os LP_CACHE_RECIBO_MIN (5 min) do cache.
# Só os caches (glob hex): o `recibos-ultimo` é a memória do dedup do log. Nunca falha o apply.
invalida_recibos_do_vigia() {
  local v="${LP_VIGIA_ESTADO:-$HOME/.local/state/afiacao/lovable-vigia}"
  [ -d "$v" ] || return 0
  rm -f "$v"/recibos-[0-9a-f]* 2>/dev/null || true
  msg "   cache de recibos do vigia invalidado ($v) — o próximo tick relê o banco"
}
morre() { msg "❌ $2"; exit "$1"; }

# ─────────────────────────────────────────────────────────────────────────────────────────
# 0) Uso
# ─────────────────────────────────────────────────────────────────────────────────────────
ARQUIVO="${1:-}"
MODO="${2:-aplicar}"
[ -n "$ARQUIVO" ] || morre 2 "uso: bun run db:aplicar <arquivo.sql> [--ensaio | --atestar [--autor <nome>] [--pos <prova.sql>]]"
[ -f "$ARQUIVO" ] || morre 2 "arquivo não existe: $ARQUIVO"
case "$MODO" in
  aplicar|--ensaio|--atestar) ;;
  *) morre 2 "modo inválido: '$MODO' (use --ensaio, --atestar ou nada)" ;;
esac
ENSAIO=0
[ "$MODO" = "--ensaio" ] && ENSAIO=1
ATESTAR=0; AUTOR=""; POS=""
if [ "$MODO" = "--atestar" ]; then
  ATESTAR=1
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --autor) AUTOR="${2:-}"; shift 2 || morre 2 "--autor sem valor" ;;
      --pos) POS="${2:-}"; shift 2 || morre 2 "--pos sem valor" ;;
      *) morre 2 "argumento desconhecido no --atestar: '$1'" ;;
    esac
  done
fi

# ─────────────────────────────────────────────────────────────────────────────────────────
# 1) Sonda FAIL-CLOSED do wrapper — resposta POSITIVA, não mera existência
# ─────────────────────────────────────────────────────────────────────────────────────────
if [ ! -x "$RW" ]; then
  morre 2 "wrapper de escrita ausente: $RW
   Monte-o uma vez (não contém segredo; a senha vive no .pgpass):
     1. cole db/claude-rw-bootstrap.sql no SQL Editor (a ÚLTIMA colagem manual)
     2. echo 'aws-1-eu-west-1.pooler.supabase.com:5432:postgres:claude_rw.fzvklzpomgnyikkfkzai:<SENHA>' \\
          > ~/.config/afiacao/claude_rw.pgpass && chmod 600 ~/.config/afiacao/claude_rw.pgpass
     3. cp db/psql-rw.template ~/.config/afiacao/psql-rw && chmod +x ~/.config/afiacao/psql-rw"
fi

SONDA_OUT="$LOG_DIR/db-aplicar-sonda.$$.log"
if ! "$RW" -X -A -t -v ON_ERROR_STOP=1 \
      -c "select 'SONDA_RW_OK:'||current_user; select 'ID_BANCO:'||system_identifier||':'||current_database()||':'||pg_is_in_recovery() from pg_control_system()" > "$SONDA_OUT" 2>&1; then
  msg "$(head -c 600 "$SONDA_OUT")"
  rm -f "$SONDA_OUT"
  morre 6 "não consegui consultar o banco pelo wrapper de escrita (≠ 'está tudo bem')"
fi
grep -q 'SONDA_RW_OK:claude_rw' "$SONDA_OUT" || {
  msg "$(head -c 600 "$SONDA_OUT")"
  rm -f "$SONDA_OUT"
  morre 6 "wrapper respondeu, mas NÃO como claude_rw — não é o canal que eu penso que é"
}
# A identidade do banco que recebe a escrita (o --atestar compara com a do canal read-only): EXATAMENTE uma linha
# bem formada. `system_identifier` sozinho não distingue dois bancos do mesmo cluster; daí o current_database.
# (exigida só no --atestar, que é quem prova por OUTRO canal; o apply prova e grava na mesma transação)
ID_RW="$(grep -E '^ID_BANCO:[0-9]+:[A-Za-z0-9_]+:(true|false)$' "$SONDA_OUT" || true)"
rm -f "$SONDA_OUT"

# ─────────────────────────────────────────────────────────────────────────────────────────
# 2) O arquivo precisa estar COMMITADO e limpo
# ─────────────────────────────────────────────────────────────────────────────────────────
git ls-files --error-unmatch -- "$ARQUIVO" >/dev/null 2>&1 \
  || morre 2 "arquivo não está versionado: $ARQUIVO (commite antes — o ledger guarda o commit)"
[ -z "$(git status --porcelain -- "$ARQUIVO")" ] \
  || morre 2 "arquivo tem alteração não-commitada: $ARQUIVO
   O SHA-256 gravado no ledger precisa apontar para bytes recuperáveis na história."

# UMA leitura, três usos. Hash, checagem da tag e corpo precisam ver os MESMOS bytes: ler o
# arquivo três vezes abre janela para trocar o conteúdo entre a checagem e o envio (o hash
# recusaria uma troca comum, mas inserir o delimitador DEPOIS da checagem romperia o envelope).
SNAP="$LOG_DIR/db-aplicar-corpo.$$.snap"
cp "$ARQUIVO" "$SNAP"
trap 'rm -f "$SNAP"' EXIT

SHA="$(shasum -a 256 "$SNAP" | awk '{print $1}')"
# O commit é resolvido UMA vez (outra sessão no mesmo checkout pode mover o HEAD no meio), e os bytes
# copiados têm de ser O BLOB desse commit. `git status` limpo não basta: skip-worktree/assume-unchanged
# o calam com o arquivo editado, e o recibo apontaria um commit que não contém os bytes do sha gravado.
COMMIT_FULL="$(git rev-parse --verify -q 'HEAD^{commit}' || true)"
case "$COMMIT_FULL" in
  *[!0-9a-f]*|'') morre 2 "não consegui resolver o HEAD para um commit" ;;
esac
COMMIT="$(git rev-parse --short "$COMMIT_FULL")"
# blob_amarrado <arquivo do repo> <cópia lida> → 0 só se a cópia é, byte a byte, o blob do arquivo em $COMMIT_FULL
blob_amarrado() {
  local rel no_commit lido
  rel="$(git ls-files --full-name -- "$1")"
  [ -n "$rel" ] && [ "$(printf '%s\n' "$rel" | grep -c .)" = 1 ] || return 1
  no_commit="$(git rev-parse --verify -q "$COMMIT_FULL:$rel" || true)"
  lido="$(git hash-object --no-filters -- "$2")"
  [ -n "$no_commit" ] && [ "$no_commit" = "$lido" ]
}
blob_amarrado "$ARQUIVO" "$SNAP" \
  || morre 2 "os bytes lidos de $ARQUIVO NÃO são os do commit $COMMIT (skip-worktree/assume-unchanged? HEAD mudou?).
   O SHA-256 gravado no ledger precisa apontar para bytes recuperáveis NESSE commit."

# ── RECUSAR arquivo com envelope de transação ────────────────────────────────────────────────
# A transação é DAQUI: este script abre `BEGIN;`, põe `SET LOCAL` de timeout, grava o recibo
# dentro e fecha com `COMMIT;`/`ROLLBACK;`. Um `BEGIN;` no corpo estoura no `EXECUTE` de
# `aplicar_sql()` (`ERROR: EXECUTE of transaction commands is not implemented`).
#
# ⚠️ NÃO tente desenvolver isso removendo o `BEGIN;`/`COMMIT;` do corpo — eu tentei em 2026-09-09
# (#2421) e o BANCO recusou, com razão: `aplicar_sql()` RE-CALCULA o sha256 do corpo recebido e
# compara com o declarado (`db/claude-rw-bootstrap.sql:106`). Essa comparação é a garantia de que
# o que EXECUTOU é byte a byte o que está no repo — é por isso que o ledger guarda sha + commit.
# Qualquer transformação no cliente quebra a cadeia e vira `APLICAR_SQL: sha divergente`, que é o
# banco fazendo o trabalho dele. O envelope pertence à migration feita para o SQL Editor; o SQL
# feito para cá não leva envelope nenhum.
# (o --atestar NÃO executa o arquivo — lê; a migration de SQL Editor, com envelope, é exatamente o caso dele)
if [ "$ATESTAR" -eq 0 ] && grep -qiE '^[[:space:]]*(BEGIN|COMMIT|ROLLBACK|START TRANSACTION)[[:space:]]*;' "$SNAP"; then
  morre 2 "o arquivo tem controle de transação no corpo (BEGIN/COMMIT/ROLLBACK).
   A transação é DESTE script — o corpo roda dentro dela, via EXECUTE, onde esses comandos são
   proibidos. Remova o envelope: o SQL feito para o \`db:aplicar\` não leva \`BEGIN;\`/\`COMMIT;\`.
   (Migration para colar no SQL Editor leva — são caminhos diferentes.)"
fi

# ── RECUSAR comando que não roda em transação NENHUMA ──────────────────────────────────
# A recusa acima é sobre a MOLDURA do arquivo, e tem conserto: tirar o envelope. Esta é outra
# classe, e não tem — `CREATE INDEX CONCURRENTLY` não roda dentro de transação alguma, nem a
# deste script. Como o recibo SÓ é atômico porque existe uma transação, os dois requisitos são
# mutuamente exclusivos: este arquivo tem de ir pelo SQL Editor/MCP, e ponto.
# Sem o guard, o erro chega cru do Postgres — depois de já ter gravado tentativa no ledger.
#
# Comentários de linha saem ANTES de casar, para não recusar arquivo que só MENCIONA o comando
# num comentário. Remover texto apenas REDUZ casamento, então o engano cai no lado seguro: o
# não-detectado vira o erro do PG, alto e com a transação desfeita.
# E o padrão NÃO pode casar `REFRESH MATERIALIZED VIEW CONCURRENTLY` — 10 migrations do repo o
# usam legitimamente, dentro de função, e ele roda em transação normalmente. Por isso cada
# alternativa é ancorada em CREATE/DROP/REINDEX, nunca no `CONCURRENTLY` solto.
FORA_TX="$(sed 's/--.*$//' "$SNAP" | tr '\n' ' ' | grep -oEi \
  'CREATE[[:space:]]+(UNIQUE[[:space:]]+)?INDEX[[:space:]]+CONCURRENTLY|DROP[[:space:]]+INDEX[[:space:]]+CONCURRENTLY|REINDEX[^;]{0,80}CONCURRENTLY' \
  | head -2 | tr '\n' ' ' || true)"
# o --atestar NÃO executa o arquivo: a migration com CONCURRENTLY (que só vai pelo SQL Editor) é o caso dele.
# Zerado ANTES do `if` (não dentro da condição): a S6 do db/test-db-aplicar.sh sabota esta linha pelo texto.
[ "$ATESTAR" -eq 0 ] || FORA_TX=""
if [ -n "$FORA_TX" ]; then
  morre 2 "RECUSA_FORA_DE_TRANSACAO — comando que não roda dentro de transação nenhuma (nem a
   deste script): $FORA_TX
   Não é ajustável aqui: o recibo só é atômico porque há uma transação, e este comando a proíbe.
   Vá pelo SQL Editor/MCP. Lá a postcondição embutida importa ainda mais — um CREATE INDEX
   CONCURRENTLY que falha DEIXA o índice inválido para trás (é o assert de indisvalid)."
fi
case "$SHA" in
  *[!0-9a-f]*|'') morre 2 "sha256 com formato inesperado para $ARQUIVO" ;;
esac
case "$COMMIT" in
  *[!0-9a-f]*|'') morre 2 "commit com formato inesperado: '$COMMIT'" ;;
esac

# O NOME do arquivo entra em literal SQL. Estar commitado não o torna seguro: um apóstrofo já
# quebra a query, e um nome construído emendaria comandos FORA da transação da migration.
ARQUIVO_SQL="${ARQUIVO//\'/\'\'}"

msg "📄 $ARQUIVO"
msg "🔑 sha256 $SHA · commit $COMMIT"

# ─────────────────────────────────────────────────────────────────────────────────────────
# 3) O ledger decide: já aplicado? desconhecido pendente?
# ─────────────────────────────────────────────────────────────────────────────────────────
EST_OUT="$LOG_DIR/db-aplicar-estado.$$.log"
if ! "$RW" -X -A -t -v ON_ERROR_STOP=1 -c "
  select 'ESTADOS:' || coalesce(string_agg(distinct estado, ',' order by estado), 'inedito')
  from public.db_aplicacoes where sha256 = '$SHA'" > "$EST_OUT" 2>&1; then
  msg "$(head -c 600 "$EST_OUT")"; rm -f "$EST_OUT"
  morre 6 "não consegui LER o ledger (ausência de resposta ≠ 'nunca foi aplicado')"
fi
# Resposta BEM FORMADA ou nada: exatamente UMA linha ESTADOS:, e só estados que o ledger conhece. A leitura
# antiga (`head -1`) tomava a 1ª linha qualquer — um aviso do wrapper virava "estado" e o case caía em "inédito".
EST_LINHAS="$(grep -cE '^ESTADOS:' "$EST_OUT" || true)"
ESTADOS="$(grep -E '^ESTADOS:' "$EST_OUT" | head -1 | sed 's/^ESTADOS://')"; rm -f "$EST_OUT"
[ "$EST_LINHAS" = 1 ] || morre 6 "a leitura do ledger veio ambígua ($EST_LINHAS linhas ESTADOS:) — não decido sobre resposta mal formada"
printf '%s\n' "$ESTADOS" | tr ',' '\n' | grep -qvxE 'inedito|tentativa|aplicada|falhou|desconhecido' \
  && morre 6 "a leitura do ledger trouxe estado desconhecido: '$ESTADOS'"

# As travas valem só para o apply REAL. O ensaio não grava nada: bloqueá-lo por "já aplicado"
# não protege ninguém e empurra quem quer conferir para o caminho que escreve — o inverso do
# que este script existe para fazer. Ensaiar é sempre permitido, inclusive (e principalmente)
# quando há um DESCONHECIDO pendente, que é justamente a hora de investigar sem escrever.
if [ "$ENSAIO" -eq 0 ]; then
  case "$ESTADOS" in
    *desconhecido*)
      morre 5 "há uma aplicação DESCONHECIDA destes mesmos bytes (sha $SHA).
   Resposta perdida NÃO é falha — reaplicar pode aplicar duas vezes.
   Resolva com leitura independente (psql-ro), decida, e atualize a linha à mão.
   Para investigar sem escrever: bun run db:aplicar $ARQUIVO --ensaio" ;;
    *aplicada*)
      msg "✅ já aplicado (sha $SHA) — nada a fazer."; exit 3 ;;
  esac
fi
msg "📋 ledger: $ESTADOS"

# ─────────────────────────────────────────────────────────────────────────────────────────
# 3b) --atestar: migration aplicada FORA do envelope (SQL Editor/MCP) ganha recibo SÓ COM PROVA
# ─────────────────────────────────────────────────────────────────────────────────────────
# Rodada 2 do vigia do Publish (M2, docs/historico/lovable-publish-automatico.md). O vigia libera o front
# por recibo `aplicada`; sem recibo, migration colada no SQL Editor segura o front até um `liberar` à mão.
# Isto NÃO é declaração: o recibo só nasce depois que o banco MOSTRA o efeito da migration, numa sessão
# READ ONLY (três camadas: psqlrc-ro do wrapper + `BEGIN TRANSACTION READ ONLY` + ROLLBACK):
#   · objetos que ela cria/altera, pela DEFINIÇÃO (nunca pelo nome): função pela assinatura exata, argumentos,
#     retorno, corpo e atributos; tabela/coluna/constraint/índice/policy/trigger idem; ACL final
#     (scripts/db-atestar-poscondicao.ts — o que não normaliza no servidor read-only é NAO_PROVAVEL);
#   · tudo num SNAPSHOT só (REPEATABLE READ): duas leituras não podem ver dois estados diferentes do banco;
#   · o que não tem prova automática (DML, DO, VIEW, GRANT em schema, SELECT cron.*…) exige `--pos <prova.sql>`
#     COMMITADO, amarrado aos bytes da migration (linha `-- atesta-sha256: <sha>`), que roda read-only e
#     tem de imprimir POSCONDICAO_OK. Bloco DO NÃO é mais prova: passar em READ ONLY não prova que o ramo rodou.
#   · RO e RW são o MESMO banco (system_identifier + current_database), e ele é o primário.
# Nunca confia no exit do psql sozinho (psql-ro -f sai 0 com ERROR — docs/historico/psql-ro-exit-zero-em-
# sql-que-falhou.md): exige o rc, o marcador positivo E zero linha de erro do servidor.
# Exit: 0 atestado · 2 recusa (sem prova automática e sem --pos) · 3 já aplicado · 4 pós-condição FALHOU
#       (nada gravado) · 5 desconhecido pendente / apply em curso, OU não sei se o recibo foi gravado
#       (o status do xid não fecha) · 6 não consegui consultar (e NADA foi gravado — depois do INSERT,
#       quem responde é o txid_status relido, nunca um 6 sem ele confirmar ABORTADO)
if [ "$ATESTAR" -eq 1 ]; then
  RO="${AFIACAO_PSQL_RO:-$HOME/.config/afiacao/psql-ro}"
  [ -x "$RO" ] || morre 6 "wrapper read-only ausente: $RO (a pós-condição é read-only por desenho)"
  [ -n "$AUTOR" ] || AUTOR="$(git config user.name 2>/dev/null || true)"
  AUTOR="$(printf '%s' "$AUTOR" | tr -cd 'A-Za-z0-9 ._@-' | cut -c1-60)"
  [ -n "$AUTOR" ] || morre 2 "--atestar exige autor (--autor <nome>, ou git config user.name)"
  POS_SNAP=""
  if [ -n "$POS" ]; then
    [ -f "$POS" ] || morre 2 "--pos não existe: $POS"
    git ls-files --error-unmatch -- "$POS" >/dev/null 2>&1 && [ -z "$(git status --porcelain -- "$POS")" ] \
      || morre 2 "--pos precisa estar commitado e limpo: $POS (a prova também é rastreável)"
    # UMA leitura do --pos, como a da migration: o que é checado, o que roda e o blob do commit são os mesmos bytes
    POS_SNAP="$LOG_DIR/db-atestar-pos.$$.snap"
    cp "$POS" "$POS_SNAP"
    trap 'rm -f "$SNAP" "$POS_SNAP"' EXIT
    blob_amarrado "$POS" "$POS_SNAP" \
      || morre 2 "os bytes lidos do --pos $POS NÃO são os do commit $COMMIT (skip-worktree/assume-unchanged? HEAD mudou?)"
    ! grep -qiE '^[[:space:]]*(BEGIN|COMMIT|ROLLBACK|END|START TRANSACTION)[[:space:]]*;' "$POS_SNAP" \
      || morre 2 "--pos com controle de transação no corpo — a transação READ ONLY é deste script"
    # a prova escrita para a migration A não vale para a B: ela declara os bytes que prova
    grep -qxF -- "-- atesta-sha256: $SHA" "$POS_SNAP" \
      || morre 2 "--pos não declara estes bytes: falta a linha '-- atesta-sha256: $SHA' em $POS (a prova é de UMA migration)"
  fi
  # RO e RW têm de ser o MESMO banco, e o primário (réplica atrasada tem o mesmo system_identifier)
  [ "$(printf '%s\n' "$ID_RW" | grep -c .)" = 1 ] || morre 6 "a sonda de escrita não devolveu UMA identidade de banco bem formada (ID_BANCO:…)"
  IDRO_OUT="$LOG_DIR/db-atestar-idro.$$.log"
  "$RO" -A -t -v ON_ERROR_STOP=1 -c "select 'ID_BANCO:'||system_identifier||':'||current_database()||':'||pg_is_in_recovery() from pg_control_system()" > "$IDRO_OUT" 2>&1 || true
  ID_RO="$(grep -E '^ID_BANCO:[0-9]+:[A-Za-z0-9_]+:(true|false)$' "$IDRO_OUT" || true)"; rm -f "$IDRO_OUT"
  [ "$(printf '%s\n' "$ID_RO" | grep -c .)" = 1 ] || morre 6 "o canal read-only não devolveu UMA identidade de banco bem formada (ID_BANCO:…)"
  [ "$ID_RO" = "$ID_RW" ] || morre 6 "RO e RW NÃO são o mesmo banco (RO $ID_RO · RW $ID_RW) — provar num e gravar no outro é verde falso"
  case "$ID_RW" in *:false) ;; *) morre 6 "o banco está em recuperação (réplica?) — a prova tem de ser no primário: $ID_RW" ;; esac
  # `aplicada` (exit 3) e `desconhecido` (exit 5) já saíram na seção 3 — que vale para o --atestar também
  AT_DIR="$(mktemp -d "${LOG_DIR%/}/db-atestar.XXXXXX")"
  RW_PID=""
  # a sessão RW da prova morre com o script: sem ela a transação faz ROLLBACK e a trava de sessão se solta.
  # Cada passo com `|| true`: sob `set -e`, um `kill` num psql que já saiu TROCARIA o exit do script (6 → 1).
  trap 'exec 7>&- 2>/dev/null || true; [ -z "$RW_PID" ] || kill "$RW_PID" 2>/dev/null || true; rm -f "$SNAP" "$POS_SNAP"; rm -rf "$AT_DIR"' EXIT
  set +e
  bun "${DB_ATESTAR_PLANO:-$(dirname "$0")/db-atestar-poscondicao.ts}" "$SNAP" > "$AT_DIR/checagens.sql" 2> "$AT_DIR/plano.err"
  PRC=$?
  set -e
  case "$PRC" in
    0) ;;
    3) if [ -z "$POS" ]; then
         msg "$(sed 's/^/   /' "$AT_DIR/plano.err" | head -20)"
         morre 2 "RECUSA_SEM_PROVA — comando(s) sem pós-condição automática (acima). Escreva a prova read-only
   num .sql commitado que imprima POSCONDICAO_OK e passe --pos <arquivo>. Declaração pura não vira recibo."
       fi
       msg "   sem prova automática (cobertos pelo --pos $POS):"; msg "$(sed 's/^/     /' "$AT_DIR/plano.err" | head -20)" ;;
    *) msg "$(head -c 600 "$AT_DIR/plano.err")"; morre 6 "não consegui planejar a pós-condição (rc $PRC)" ;;
  esac
  # ── A prova e o recibo no MESMO snapshot, sob a trava do envelope ────────────────────────────────────
  # Antes: a prova lia um snapshot (RO) e o INSERT do recibo rodava DEPOIS, noutra sessão (RW) — uma escrita
  # concorrente no meio fazia o recibo afirmar um estado que o banco já não tinha. Agora a sessão RW:
  #   1. pega a trava de SESSÃO do envelope (advisory 20260909,1 — a mesma do aplicar_sql: um apply e um
  #      atestar nunca se cruzam). É de sessão porque a de transação seria pedida DEPOIS do snapshot do
  #      REPEATABLE READ ser tirado (o 1º comando o fixa) — e o snapshot veria o mundo de antes da fila;
  #   2. abre REPEATABLE READ e EXPORTA o snapshot; a prova READ ONLY o IMPORTA (SET TRANSACTION SNAPSHOT):
  #      prova e INSERT leem o MESMO estado. O import também amarra os canais: snapshot de outro banco ou
  #      de outro cluster não importa;
  #   3. relê o ledger sob a trava, faz o INSERT do recibo SEM commitar, roda a prova DE NOVO num snapshot
  #      fresco (passo 4) e só então envia o COMMIT; perdida a resposta, o txid_status decide.
  # Escritor FORA do envelope (SQL Editor) não respeita a trava, e as funções de catálogo leem o catálogo
  # atual, não o snapshot importado: quem cobre os dois é a prova FRESCA antes do COMMIT.
  # A trava de sessão exige o pooler em modo SESSÃO (o wrapper usa a porta 5432): em modo transação ela
  # vazaria para outro backend — por isso o pid da trava tem de ser o mesmo do snapshot.
  RW_FIFO="$AT_DIR/rw.fifo"; RW_OUT="$AT_DIR/rw.out"; RW_ERR="$AT_DIR/rw.err"
  mkfifo "$RW_FIFO"
  "$RW" -X -A -t -q -v ON_ERROR_STOP=1 < "$RW_FIFO" > "$RW_OUT" 2> "$RW_ERR" &
  RW_PID=$!
  exec 7> "$RW_FIFO"
  trap '' PIPE   # psql RW morto não mata o script na escrita: o veredito sai dos marcadores, não do SIGPIPE
  envia() { printf '%s\n' "$@" >&7 2>/dev/null || true; }
  # espera_linha <regex> <teto em décimos> → 0 quando a saída da sessão RW tem a linha; 1 se ela morreu/estourou
  espera_linha() {
    local i=0
    while [ "$i" -lt "$2" ]; do
      grep -qE "$1" "$RW_OUT" 2>/dev/null && return 0
      kill -0 "$RW_PID" 2>/dev/null || { grep -qE "$1" "$RW_OUT" 2>/dev/null; return; }
      sleep 0.1; i=$((i + 1))
    done
    return 1
  }
  fecha_rw() {  # fecha a entrada da sessão RW e colhe o rc do psql — com PRAZO: rede muda depois do COMMIT
    # deixaria o `wait` eterno; estourado, mata o cliente e o rc 124 cai na reconciliação (resultado incerto)
    exec 7>&-
    local i=0
    while kill -0 "$RW_PID" 2>/dev/null && [ "$i" -lt "${DB_ATESTAR_FIM_DS:-600}" ]; do sleep 0.1; i=$((i + 1)); done
    RW_RC=0
    if kill -0 "$RW_PID" 2>/dev/null; then kill "$RW_PID" 2>/dev/null || true; wait "$RW_PID" 2>/dev/null || true; RW_RC=124
    else wait "$RW_PID" || RW_RC=$?; fi
    RW_PID=""
  }
  TRAVA_S="${DB_ATESTAR_TRAVA_S:-15}"
  case "$TRAVA_S" in ''|*[!0-9]*) morre 2 "DB_ATESTAR_TRAVA_S inválido: '$TRAVA_S'" ;; esac
  # Sob a trava e no snapshot dela, o ledger é RELIDO: um apply que terminou entre a seção 3 e a fila pode ter
  # deixado 'aplicada' (→ 3), 'desconhecido' (→ 5) ou uma 'tentativa' recente que o script dele ainda vai fechar
  # (→ 5: o aplicar_sql solta a trava antes de o script marcar 'falhou'/'desconhecido'). O xid da transação é a
  # identidade DESTA operação: perdida a resposta, txid_status() diz se o NOSSO COMMIT chegou — o nome do autor não.
  envia "SET lock_timeout = '${TRAVA_S}s';" "SET statement_timeout = '120s';" \
        "SET idle_in_transaction_session_timeout = '300s';" \
        "SELECT 'TRAVA:' || pg_backend_pid() FROM (SELECT pg_advisory_lock(20260909, 1)) t;" \
        "BEGIN ISOLATION LEVEL REPEATABLE READ;" \
        "SELECT 'SNAP:' || pg_backend_pid() || ':' || pg_export_snapshot() || ':' || txid_current();" \
        "SELECT 'LEDGER:' || coalesce(string_agg(DISTINCT estado, ',' ORDER BY estado), 'inedito') || ':'
                || count(*) FILTER (WHERE estado = 'tentativa' AND iniciado_em > now() - interval '15 minutes')
         FROM public.db_aplicacoes WHERE sha256 = '$SHA';"
  if ! espera_linha '^LEDGER:' $(( (TRAVA_S + 30) * 10 )); then
    msg "$(head -c 600 "$RW_ERR")"
    morre 6 "não peguei a trava do envelope + snapshot na sessão de escrita (trava ocupada por um apply? conexão?) — não gravei nada"
  fi
  TRAVA_PID="$(sed -n 's/^TRAVA:\([0-9][0-9]*\)$/\1/p' "$RW_OUT")"
  SNAP_LINHA="$(grep -E '^SNAP:[0-9]+:[0-9A-F]+-[0-9A-F]+-[0-9]+:[0-9]+$' "$RW_OUT" || true)"
  [ "$(printf '%s\n' "$SNAP_LINHA" | grep -c .)" = 1 ] || morre 6 "a sessão de escrita não devolveu UM snapshot bem formado — não gravei nada"
  SNAP_PID="$(printf '%s' "$SNAP_LINHA" | cut -d: -f2)"; SNAP_ID="$(printf '%s' "$SNAP_LINHA" | cut -d: -f3)"
  XID="$(printf '%s' "$SNAP_LINHA" | cut -d: -f4)"
  [ -n "$TRAVA_PID" ] && [ "$TRAVA_PID" = "$SNAP_PID" ] \
    || morre 6 "a trava ($TRAVA_PID) e o snapshot ($SNAP_PID) vieram de backends diferentes — pooler em modo transação? Não gravei nada"
  LEDGER_LINHA="$(grep -E '^LEDGER:[a-z,]+:[0-9]+$' "$RW_OUT" || true)"
  [ "$(printf '%s\n' "$LEDGER_LINHA" | grep -c .)" = 1 ] || morre 6 "a releitura do ledger sob a trava veio mal formada — não gravei nada"
  case "$(printf '%s' "$LEDGER_LINHA" | cut -d: -f2)" in
    *desconhecido*) morre 5 "sob a trava, o ledger mostra uma aplicação DESCONHECIDA destes bytes (sha $SHA) — resolva-a antes de atestar" ;;
    *aplicada*) msg "✅ já aplicado (sha $SHA) — um recibo nasceu antes de eu pegar a trava. Não gravei o meu."; exit 3 ;;
  esac
  [ "$(printf '%s' "$LEDGER_LINHA" | cut -d: -f3)" = 0 ] \
    || morre 5 "há uma 'tentativa' destes bytes com menos de 15 min (um apply em curso ou que acabou de cair) — espere o script dele fechá-la e releia"

  # ro_prova <corpo.sql> <marcador> <saida> [snapshot] → 0 só com rc 0 + marcador + nenhuma linha de erro do SERVIDOR
  ro_prova() {
    { printf 'BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;\n'
      [ -z "${4:-}" ] || printf "SET TRANSACTION SNAPSHOT '%s';\n" "$4"
      printf "SELECT 'RO_ATIVO:' || current_setting('transaction_read_only');\n"
      cat "$1"; printf "SELECT '%s';\nROLLBACK;\n" "$2"; } > "$1.ro"
    local rc=0
    "$RO" -A -t -v ON_ERROR_STOP=1 < "$1.ro" > "$3" 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || return 1
    grep -qx 'RO_ATIVO:on' "$3" || return 1
    grep -qx "$2" "$3" || return 1
    ! grep -qE '(^|: )(ERROR|ERRO|FATAL):' "$3"
  }
  # avalia_prova <saida> → 0 tudo OK · 4 o banco não mostra o efeito (FALTAS/POS_FALHOU impressos) · 6 incompleta
  avalia_prova() {
    # o que o --pos imprime não conta como checagem do planejador (e vice-versa): separa pelo marcador
    sed '/^POS_INICIO$/,$d' "$1" > "$1.checagens"
    sed -n '/^POS_INICIO$/,$p' "$1" > "$1.pos"
    NOK="$(grep -c '^OK ' "$1.checagens" || true)"
    FALTAS="$(grep '^FALTA ' "$1.checagens" || true)"
    grep -qx "POSCONDICAO_FIM n=$NCH" "$1.checagens" || return 6
    [ -z "$FALTAS" ] && [ "$NOK" = "$NCH" ] || return 4
    [ -z "$POS" ] || grep -qx 'POSCONDICAO_OK' "$1.pos" || { FALTAS="(o --pos não imprimiu POSCONDICAO_OK)"; return 4; }
    return 0
  }
  NCH="$(grep -c '^SELECT CASE' "$AT_DIR/checagens.sql" || true)"
  # checagens e --pos numa SÓ transação (um snapshot): em duas, uma escrita concorrente entre elas faria cada
  # metade ver um estado verdadeiro que nunca coexistiu com o outro (Codex, 2026-12-05)
  cp "$AT_DIR/checagens.sql" "$AT_DIR/prova.sql"
  NPOS=0
  if [ -n "$POS" ]; then { printf "SELECT 'POS_INICIO';\n"; cat "$POS_SNAP"; printf '\n'; } >> "$AT_DIR/prova.sql"; NPOS=1; fi
  [ $((NCH + NPOS)) -gt 0 ] || morre 2 "RECUSA_SEM_PROVA — nada a checar no arquivo (nenhum objeto, sem --pos)"
  if ! ro_prova "$AT_DIR/prova.sql" CHECAGENS_OK "$AT_DIR/prova.out" "$SNAP_ID"; then
    msg "$(head -c 900 "$AT_DIR/prova.out")"
    morre 6 "a pós-condição não rodou inteira em sessão READ ONLY no snapshot da escrita (sem marcador, erro do servidor, RO_ATIVO≠on ou snapshot não importou) — não gravei nada"
  fi
  AV=0; avalia_prova "$AT_DIR/prova.out" || AV=$?
  case "$AV" in
    0) ;;
    6) morre 6 "a pós-condição não confirmou as $NCH checagens (POSCONDICAO_FIM ausente/divergente) — não gravei nada" ;;
    *) msg "$(printf '%s\n' "$FALTAS" | sed 's/^/   /' | head -30)"
       morre 4 "POSCONDICAO_FALHOU — o banco NÃO mostra o efeito da migration ($NOK/$NCH OK${POS:+, --pos $POS}). Não gravei recibo.
   Função com corpo diferente = a versão aplicada não é a do repo: aplique pelo envelope (bun run db:aplicar $ARQUIVO)." ;;
  esac

  ATOR="manual:${AUTOR}"
  ATOR_SQL="${ATOR//\'/\'\'}"
  envia "INSERT INTO public.db_aplicacoes (arquivo, sha256, commit_sha, estado, ator, concluido_em, erro)
         VALUES ('$ARQUIVO_SQL', '$SHA', '$COMMIT', 'aplicada', '$ATOR_SQL', now(), NULL) RETURNING 'ID:' || id;"
  # ── 4) PROVA FRESCA, com o recibo AINDA NÃO commitado ──────────────────────────────────────────────────
  # O snapshot importado fixa as leituras de tabela, mas NÃO as funções de catálogo (to_regclass, ::regclass,
  # pg_get_*, format_type leem o catálogo ATUAL, não o snapshot da transação — Codex, 2026-12-05). E um
  # escritor fora do envelope não respeita a trava. Por isso, com o INSERT pendente (invisível ao vigia), a
  # prova roda DE NOVO num snapshot novo; só se ela passar o COMMIT é enviado. Nunca existe recibo visível
  # que não tenha sido conferido no estado de AGORA.
  REC_OK=0
  if espera_linha '^ID:[0-9]+$' 300; then
    if ro_prova "$AT_DIR/prova.sql" CHECAGENS_OK "$AT_DIR/fresca.out"; then
      AV=0; avalia_prova "$AT_DIR/fresca.out" || AV=$?
      if [ "$AV" -ne 0 ]; then
        envia "ROLLBACK;"; fecha_rw
        msg "$(printf '%s\n' "$FALTAS" | sed 's/^/   /' | head -30)"
        morre 4 "POSCONDICAO_FALHOU no snapshot FRESCO — o efeito estava no snapshot da escrita, mas o banco de AGORA não o
   mostra (alguém mudou o schema no meio). Não gravei recibo ($NOK/$NCH OK)."
      fi
      REC_OK=1
    else
      envia "ROLLBACK;"; fecha_rw
      msg "$(head -c 600 "$AT_DIR/fresca.out")"
      morre 6 "a prova fresca não rodou inteira em sessão READ ONLY — não gravei recibo"
    fi
  fi
  [ "$REC_OK" -eq 1 ] && envia "COMMIT;" "SELECT 'COMMIT_OK';"
  fecha_rw
  ID="$(sed -n 's/^ID:\([0-9][0-9]*\)$/\1/p' "$RW_OUT")"
  if ! { [ "$REC_OK" -eq 1 ] && [ "$RW_RC" -eq 0 ] && grep -qx 'COMMIT_OK' "$RW_OUT" && [ "$(printf '%s\n' "$ID" | grep -c .)" = 1 ]; }; then
    # A resposta não fecha. Quem diz se o NOSSO COMMIT chegou é o status do xid desta transação — não o nome
    # do autor (duas execuções do mesmo operador se confundiriam) nem a ausência de linha (um COMMIT em curso
    # ainda não aparece). Nunca um exit 6 "não consegui" sobre uma escrita que talvez tenha acontecido.
    msg "$(head -c 600 "$RW_ERR")"
    REC_OUT="$AT_DIR/reconcilia.out"
    if ! "$RW" -X -A -t -q -v ON_ERROR_STOP=1 -c "
      select 'XID_STATUS:' || coalesce(txid_status($XID), 'nulo');
      select 'RECIBO:' || id || ':' || arquivo from public.db_aplicacoes where sha256 = '$SHA' and estado = 'aplicada';
      select 'RECIBOS:' || count(*) from public.db_aplicacoes where sha256 = '$SHA' and estado = 'aplicada'" > "$REC_OUT" 2>&1; then
      morre 5 "o recibo pode ter sido gravado (rc $RW_RC) e NÃO consegui reler o ledger — releia por psql-ro antes de qualquer coisa"
    fi
    XST="$(sed -n 's/^XID_STATUS:\([a-z ]*\)$/\1/p' "$REC_OUT")"
    NREC="$(sed -n 's/^RECIBOS:\([0-9][0-9]*\)$/\1/p' "$REC_OUT")"
    REC="$(grep -E '^RECIBO:[0-9]+:' "$REC_OUT" || true)"
    { [ "$(printf '%s\n' "$XST" | grep -c .)" = 1 ] && [ "$(printf '%s\n' "$NREC" | grep -c .)" = 1 ] \
        && [ "$(printf '%s\n' "$REC" | grep -c .)" = "$NREC" ]; } \
      || morre 5 "a releitura do ledger veio mal formada (rc $RW_RC) — o recibo pode ter sido gravado; releia por psql-ro"
    case "$XST" in
      committed)
        [ "$NREC" = 1 ] && [ "$(printf '%s' "$REC" | cut -d: -f3-)" = "$ARQUIVO" ] \
          || morre 5 "o xid $XID consta COMMITADO, mas o ledger não mostra UM recibo deste caminho — confira à mão"
        ID="$(printf '%s' "$REC" | cut -d: -f2)"
        [ "$REC_OK" -eq 1 ] || morre 5 "o recibo #$ID foi commitado SEM a prova fresca ter passado — não devia acontecer; confira à mão"
        msg "⚠️  a resposta do COMMIT se perdeu, mas o xid $XID consta committed: o COMMIT chegou (recibo #$ID)." ;;
      aborted)
        if [ "$NREC" != 0 ]; then
          msg "✅ já aplicado (sha $SHA) — outro recibo nasceu no meio: $(printf '%s' "$REC" | cut -d: -f2-). O meu voltou atrás."
          exit 3
        fi
        morre 6 "não gravei o recibo (rc $RW_RC) — o xid $XID consta ABORTADO e o ledger não tem recibo destes bytes" ;;
      *) morre 5 "não sei se o recibo foi gravado: o xid $XID está '$XST' (rc $RW_RC) — releia por psql-ro em instantes" ;;
    esac
  fi
  invalida_recibos_do_vigia
  msg "✅ ATESTADO — recibo #$ID 'aplicada' (ator $ATOR) após $NOK checagem(ns) OK${POS:+ e o --pos $POS}, no snapshot da escrita e de novo num snapshot fresco antes do COMMIT."
  exit 0
fi

# O corpo viaja como PARÂMETRO dollar-quoted. Se o próprio arquivo contiver a tag, o quoting
# se fecha cedo e o resto do arquivo vira SQL solto — fail-closed antes de qualquer conexão,
# e ANTES da tentativa: uma recusa (exit 2) depois de gravar deixaria a linha órfã no ledger.
TAG="aplicar_${SHA:0:12}"
if grep -qF "\$${TAG}\$" "$SNAP"; then
  morre 2 "o arquivo contém a tag de quoting \$${TAG}\$ — recuso para não quebrar o corpo"
fi

# ─────────────────────────────────────────────────────────────────────────────────────────
# 4) TENTATIVA — fora da transação, para sobreviver ao rollback
# ─────────────────────────────────────────────────────────────────────────────────────────
ID=""
if [ "$ENSAIO" -eq 0 ]; then
  ID_OUT="$LOG_DIR/db-aplicar-id.$$.log"
  ID_ERR="$LOG_DIR/db-aplicar-id.$$.err"
  # `-q` porque psql imprime o TAG do comando junto da linha: sem ele, `1` + `INSERT 0 1`
  # colam e viram o id "1INSERT01". Pego pela prova PG17 na primeira execução.
  TRC=0
  "$RW" -X -A -t -q -v ON_ERROR_STOP=1 -c "
    insert into public.db_aplicacoes (arquivo, sha256, commit_sha, estado)
    values ('$ARQUIVO_SQL', '$SHA', '$COMMIT', 'tentativa') returning id" > "$ID_OUT" 2>"$ID_ERR" || TRC=$?
  if [ "$TRC" -ne 0 ]; then   # (não `if ! cmd; then rc=$?` — depois do `!`, o $? é 0)
    msg "$(head -c 600 "$ID_ERR")"; rm -f "$ID_OUT" "$ID_ERR"
    # rc 2 = a conexão caiu: o autocommit do INSERT pode ter chegado com só a resposta perdida — incerto (5).
    # Nos demais (rc 1/3: o servidor recusou, ou nem conectou) nada foi gravado.
    [ "$TRC" -ne 2 ] || morre 5 "a conexão caiu no INSERT da tentativa (rc 2): ela PODE ter sido gravada. Nada foi aplicado.
   Confira por psql-ro se há uma 'tentativa' destes bytes sem dono e feche-a ('falhou') antes de reaplicar."
    morre 6 "não consegui gravar a tentativa (rc $TRC) — abortei ANTES de tocar no banco"
  fi
  # VALIDAR, não sanear. `tr -dc '0-9'` sobre uma linha que traga aviso junto com número
  # FABRICA outro id — e um id fabricado aponta o recibo para a tentativa errada. Por isso o
  # stderr vai para arquivo próprio e a linha tem de ser inteiramente numérica.
  ID="$(head -1 "$ID_OUT" | tr -d '[:space:]')"
  ID_CRU="$(head -c 120 "$ID_OUT")"; rm -f "$ID_OUT" "$ID_ERR"
  case "$ID" in
    # o psql saiu 0: a linha FOI gravada. "6 não consegui" mentiria — é estado gravado que pede humano (5).
    ''|*[!0-9]*) morre 5 "a tentativa FOI gravada (psql saiu 0), mas o id não veio como uma linha só de dígitos (veio: '$ID_CRU').
   Nada foi aplicado. Há uma linha 'tentativa' destes bytes sem dono no ledger: feche-a à mão ('falhou') antes de reaplicar." ;;
  esac
  msg "🧾 tentativa #$ID registrada"
fi

# ─────────────────────────────────────────────────────────────────────────────────────────
# 5) O APPLY — uma transação, elevação explícita e efêmera, recibo DENTRO
# ─────────────────────────────────────────────────────────────────────────────────────────

FECHO="COMMIT;"
[ "$ENSAIO" -eq 1 ] && FECHO="ROLLBACK;"

# No ensaio não há tentativa commitada lá fora: cria-se uma DENTRO da transação, só para dar
# um id à função, e o ROLLBACK leva tudo embora. `\gset` captura o id sem sair do psql.
ABERTURA="SELECT $ID AS eid"
if [ "$ENSAIO" -eq 1 ]; then
  # sha prefixado: a linha do ensaio também vira 'aplicada' dentro da transação, e colidiria
  # com o índice único de sucesso quando o arquivo JÁ foi aplicado de verdade. O prefixo some
  # no ROLLBACK junto com a linha; o hash conferido pela função continua sendo o real.
  ABERTURA="INSERT INTO public.db_aplicacoes (arquivo, sha256, commit_sha, estado)
     VALUES ('$ARQUIVO_SQL', 'ensaio:$SHA', '$COMMIT', 'tentativa') RETURNING id AS eid"
fi

APPLY_SQL="$LOG_DIR/db-aplicar-corpo.$$.sql"
{
  printf '\\set ON_ERROR_STOP on\nBEGIN;\n'
  # Timeouts via SET LOCAL, não via PGOPTIONS: o pooler do Supabase IGNORA PGOPTIONS
  # (registrado no cabeçalho do psql-ro). Posto aqui, vale — e morre com a transação.
  printf "SET LOCAL statement_timeout = '300s';\nSET LOCAL lock_timeout = '15s';\n"
  printf '%s \\gset\n' "$ABERTURA"
  printf 'SELECT public.aplicar_sql($%s$' "$TAG"
  cat "$SNAP"
  printf '$%s$, %s, :eid) AS controle;\n%s\n' "$TAG" "'$SHA'" "$FECHO"
} > "$APPLY_SQL"

APPLY_OUT="$LOG_DIR/db-aplicar-apply.$$.log"
set +e
"$RW" -X -v ON_ERROR_STOP=1 -f "$APPLY_SQL" > "$APPLY_OUT" 2>&1
RC=$?
set -e
rm -f "$APPLY_SQL"

# ─────────────────────────────────────────────────────────────────────────────────────────
# 6) Veredito — exit 0 SOZINHO não prova nada. O marcador é a prova.
# ─────────────────────────────────────────────────────────────────────────────────────────
TEM_MARCADOR=0
grep -q "$MARCADOR" "$APPLY_OUT" && TEM_MARCADOR=1

if [ "$RC" -eq 0 ] && [ "$TEM_MARCADOR" -eq 1 ]; then
  if [ "$ENSAIO" -eq 1 ]; then
    msg "🧪 ENSAIO ok — rodou inteiro e fez ROLLBACK. Nada foi gravado."
    msg "   log: $APPLY_OUT"
    exit 0
  fi
  msg "✅ APLICADO — tentativa #$ID virou recibo, na mesma transação."
  invalida_recibos_do_vigia
  msg "   log: $APPLY_OUT"
  exit 0
fi

# Falhou. Distinguir rollback LIMPO de resultado DESCONHECIDO é o que evita a dupla aplicação — e
# quem distingue é QUEM FALOU o erro, não a presença de uma palavra. Duas testemunhas, e elas
# dizem coisas diferentes (medido em PG17 pelo db/test-db-aplicar.sh, 2026-09-18):
#
#   • `psql:<arquivo>:<linha>: ERROR:` / `ERRO:` — severidade em CAIXA, no prefixo que o psql
#     escreve. É o SERVIDOR respondendo a um comando: ele processou, recusou, e com ON_ERROR_STOP
#     o psql para ANTES de enviar o COMMIT. É a única evidência de que nada foi aplicado. A
#     palavra vem do `lc_messages` do SERVIDOR (prod: en_US.UTF-8; o cliente do founder é pt_BR) —
#     por isso as duas formas, e por isso SEM `-i`: a caixa é o que separa o servidor do cliente.
#   • `psql:...: error:` / `erro:` em MINÚSCULA, e rc 2 (EXIT_BADCONN) — é o CLIENTE falando por
#     conta própria: a conexão morreu. Morreu QUANDO? Daqui não dá para saber. A tentativa já
#     estava gravada, e o COMMIT pode ter chegado ao servidor com só a resposta se perdendo.
#
# Até 2026-09-18 uma regex só, com `-i`, casava as duas — `ERRO` casa `erro` — e o script
# anunciava exit 4 "a transação voltou atrás" sobre uma conexão que caiu. Veredito FABRICADO: o
# rollback nunca foi observado. `FATAL:` (terminate) e `WARNING:`/`AVISO:` (shutdown imediato)
# ficam de fora do ramo 4 de propósito: são a conexão sendo derrubada, não aborto de comando.
#
# `|| true` NÃO é preguiça: sem ele, `grep` sem match devolve 1, o `pipefail` propaga e o
# `set -e` MATA o script nesta atribuição — matando junto o ramo DESCONHECIDO logo abaixo,
# que existe exatamente para o caso "nenhum erro reconhecível". O ramo ficava inalcançável no
# único cenário que o justifica, e o teste não via porque aceitava "qualquer coisa ≠ 0".
#
# A âncora exige o prefixo inteiro do psql. Ela falha para o lado SEGURO: caminho de log com `:`
# (nenhum TMPDIR real tem) ou formato diferente não casam, e o veredito cai em 5.
ERRO_SERVIDOR="$(grep -E '^psql:[^:]*:[0-9]+: (ERRO|ERROR):' "$APPLY_OUT" | head -3 | tr '\n' ' ' | cut -c1-400 || true)"
ERRO_CLIENTE="$(grep -E '(^|[[:space:]])(erro|error):[[:space:]]' "$APPLY_OUT" | head -2 | tr '\n' ' ' | cut -c1-300 || true)"
# CONEXÃO PERDIDA não é "o cliente falou": é ESTE erro de cliente. `psql:...: error: invalid
# command \` também é do cliente e não tem nada a ver com a conexão — medido pela sabotagem S2,
# que deixa o corpo começando numa barra solta e fazia esta detecção anunciar queda com rc=0.
# O rc 2 (EXIT_BADCONN do psql) é a testemunha exata, e não depende de idioma nenhum; os trechos
# são a rede para um wrapper que engula o rc, em ASCII puro nos dois idiomas em que o cliente fala
# aqui — o acento fica FORA do casamento de propósito (#1483).
CONEXAO_PERDIDA=0
if [ "$RC" -eq 2 ] || grep -qE 'connection to server was lost|server closed the connection|com o servidor foi perdida|servidor fechou a conex' "$APPLY_OUT"; then
  CONEXAO_PERDIDA=1
fi
# O texto que o humano LÊ e que vira cicatriz no ledger — amplo de propósito; ele não decide nada.
ERRO="${ERRO_SERVIDOR:-$ERRO_CLIENTE}"
msg "$(tail -c 900 "$APPLY_OUT")"

if [ "$ENSAIO" -eq 1 ]; then
  morre 4 "ENSAIO falhou (nada gravado, como esperado): ${ERRO:-sem mensagem}"
fi

# RECONCILIAR ANTES DE MARCAR. Um COMMIT que chegou e cuja RESPOSTA se perdeu deixa o recibo
# em 'aplicada'. Sobrescrevê-lo com 'falhou' faria duas coisas ruins de uma vez: apagaria a
# prova de que aplicou, e tiraria a linha do índice único parcial — liberando a REAPLICAÇÃO
# dos mesmos bytes. Ler o estado antes de escrever é o que fecha esse buraco.
EST_POS=""
if "$RW" -X -A -t -q -c "select estado from public.db_aplicacoes where id=$ID" \
     > "$LOG_DIR/db-aplicar-pos.$$.log" 2>/dev/null; then
  EST_POS="$(head -1 "$LOG_DIR/db-aplicar-pos.$$.log" | tr -d '[:space:]')"
fi
rm -f "$LOG_DIR/db-aplicar-pos.$$.log"

if [ "$EST_POS" = "aplicada" ]; then
  msg "⚠️  o recibo #$ID está 'aplicada': o COMMIT CHEGOU e só a resposta se perdeu."
  invalida_recibos_do_vigia
  msg "   Não reescrevi a linha. Confira o efeito por psql-ro antes de qualquer outra coisa."
  msg "   log: $APPLY_OUT"
  exit 0
fi

# `and estado='tentativa'` em AMBOS os updates: nada aqui pode reescrever um recibo já
# fechado. Se o estado não for mais 'tentativa', a linha simplesmente não é tocada.
#
# O 4 exige EVIDÊNCIA POSITIVA vinda do SERVIDOR, e só ela. Um `ERROR:`/`ERRO:` respondido a um
# comando prova o aborto mesmo que a conexão caia logo depois: com ON_ERROR_STOP o psql para ali,
# e o COMMIT nunca chega a ser enviado. Por isso não há veto de conexão perdida nesta condição —
# seria uma camada inalcançável, e camada inalcançável é defeito, não segurança a mais.
if [ "$RC" -ne 0 ] && [ -n "$ERRO_SERVIDOR" ]; then
  # O banco RESPONDEU com erro → a transação abortou → rollback limpo, sem meia-migration.
  ERRO_SQL="${ERRO//\'/\'\'}"
  "$RW" -X -A -t -c "update public.db_aplicacoes
     set estado='falhou', concluido_em=now(), erro='$ERRO_SQL'
     where id=$ID and estado='tentativa'" >/dev/null 2>&1 \
    || msg "⚠️  não consegui marcar #$ID como 'falhou' — corrija a linha à mão"
  morre 4 "APPLY FALHOU e a transação voltou atrás (nada aplicado pela metade): $ERRO"
fi

# Sem evidência de aborto vinda do servidor = não sei o que aconteceu lá dentro. Este é o caso que
# NÃO pode ser reaplicado automaticamente — e ele tem duas caras, que mandam o operador fazer
# coisas diferentes. A conexão perdida ganha nome próprio porque a pergunta dela é outra: não é
# "o que deu errado", é "o COMMIT chegou?", e a resposta está no ledger, não no log.
if [ "$CONEXAO_PERDIDA" -eq 1 ]; then
  MOTIVO="CONEXAO PERDIDA durante o apply; rc=$RC"
  DIAGNOSTICO="CONEXAO PERDIDA durante o apply (rc=$RC) — e daqui NÃO dá para saber se o COMMIT
   chegou: a tentativa #$ID já estava gravada, e o que morreu foi a resposta.
   O ledger é quem responde, porque o recibo vai na MESMA transação. Eu já perguntei, e a linha
   #$ID respondeu '${EST_POS:-NADA (o banco também não respondeu a mim)}' — que NÃO fecha a
   questão: uma leitura de um instante não alcança um COMMIT que ainda estivesse em curso.
   Releia por psql-ro, agora: 'aplicada' = aplicou (apesar deste erro); seguir em 'tentativa'/
   'desconhecido' = não aplicou. Confira também o efeito no schema antes de decidir."
else
  MOTIVO="sem marcador de fim; rc=$RC"
  DIAGNOSTICO="RESULTADO DESCONHECIDO (rc=$RC, marcador '$MARCADOR' ausente)."
fi
"$RW" -X -A -t -c "update public.db_aplicacoes
   set estado='desconhecido', concluido_em=now(),
       erro='$MOTIVO'
   where id=$ID and estado='tentativa'" >/dev/null 2>&1 \
  || msg "⚠️  não consegui marcar #$ID como 'desconhecido' — corrija a linha à mão"
morre 5 "$DIAGNOSTICO
   NÃO reaplique por reflexo. Confira o efeito por leitura independente (psql-ro) e decida.
   log: $APPLY_OUT"
