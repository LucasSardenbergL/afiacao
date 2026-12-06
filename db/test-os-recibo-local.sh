#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — 20261204141359_os_recibo_registro_local.sql (registro local da OS por recibo, PR-A2 do 2.2)
# ║             + 20261204223000_os_recibo_exclusao_provada.sql (exclusão PROVADA, fatia A3a do 2.2 — ligada, sem
# ║               ExcluirOS: a lápide só nasce com a ausência provada de todo PID/chave, medida contra consultado_desde)
# ║      bash db/test-os-recibo-local.sh > /tmp/t.log 2>&1; echo "exit=$?"
# ║      bash db/test-os-recibo-local.sh --falsificar > /tmp/f.log 2>&1; echo "exit=$?"
# ║      HARNESS_LOCALE=pt_BR.UTF-8 bash db/test-os-recibo-local.sh   (2º idioma)
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║   M  aplica, idempotente, nasce DESLIGADA (55000 + marca); com a flag false nada grava lápide.
# ║   G  gravar_local_os_recibo: espelho + reserva + orders do RECIBO (PID, número, total, dono), carimbo
# ║      (seq, versao): resposta velha não regride, ajuste posterior não é desfeito; recusas (PID, dono, OS, vínculo).
# ║   X  registrar_exclusao_os: só service, só OS de recibo, lápide idempotente; gravar depois da lápide recusa.
# ║   S  duas conexões com BARREIRA: exclusão × reenvio (#3); gravar × gravar; exclusão × aba legada (trigger).
# ║   V  confirmar_recibo_na_versao: leitura velha de recibo pendente recusa; terminal delega.
# ║   L  registrar_exclusao_os_legado: no-op desligada; lápide sem recibo; recusa com recibo; recibo novo recusado.
# ║   P  (A3/B1) lápide do recibo só com a PROVA: despacho novo ou PID não provado recusa (40001 + marca); janela de
# ║      voo medida contra consultado_desde; prova vencida; reserva adquirida fora de um despacho do recibo.
# ║   Q  (A3/B2) lápide do legado só com a ausência provada do PID do espelho E da reserva, da chave sem PID e da
# ║      chave do espelho sem PID; R corridas da reserva (sem esperar o advisory, sem 40P01).
# ║   T  (A3/B3) lápide gravada recusa o INSERT mesmo sem recibo; corrida com a exclusão legada (S6).
# ║   D  (A3/B6) DELETE de pedido com recibo exige a lápide; corrida com o preparar_envio em voo (S7).
# ║   W  (A3/B7) a postcondição pega trigger desabilitado ou com outra função.
# ║   A  ACL/RLS.
# ╚══════════════════════════════════════════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5961}"
SLUG="os-recibo-local"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C; o idioma do SERVIDOR vem de $LOC
SAB="${SABOTAGEM:-}"

MIG_REAL="$REPO_ROOT/supabase/migrations/20261204141359_os_recibo_registro_local.sql"
MIG3_REAL="$REPO_ROOT/supabase/migrations/20261204223000_os_recibo_exclusao_provada.sql"
MIG4_REAL="$REPO_ROOT/supabase/migrations/20261206140000_os_recibo_b4pre_vinculo_preco_alteracao.sql"
MIG_A1="$REPO_ROOT/supabase/migrations/20261203230000_pedido_recibo_por_conta.sql"
MIG_F1="$REPO_ROOT/supabase/migrations/20261203000000_valor_da_linha_dono_unico.sql"
MIG_OS="$REPO_ROOT/supabase/migrations/20261121120002_afiacao_os_envio_reserva.sql"
FIX_ATP="$REPO_ROOT/db/fixtures/atp-confirmar-pv-prod-20261203.sql"
for f in "$MIG_REAL" "$MIG3_REAL" "$MIG4_REAL" "$MIG_A1" "$MIG_F1" "$MIG_OS" "$FIX_ATP"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

# ══════════════════════════════════════════════════════════════════
# MODO --falsificar — controle VERDE primeiro na MESMA invocação (vermelho aborta antes de sabotar), e cada
# sabotagem só conta se (1) aplicou, (2) a suíte rodou INTEIRA, (3) o assert declarado estava verde no controle e
# virou vermelho. Uma camada por vez.
# ══════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--falsificar" ]; then
  SABOTAGENS="nasce_ligado:M3 sem_lapide_no_gravar:X4,S1 exclusao_sem_lapide:X3,X4,S1 gravar_sem_locks:S1
              sem_carimbo:G6,G6b carimbo_so_versao:G6b sem_outro_pid:G7 sem_dono:G8 sem_outra_os:G9
              sem_vinculo:G10 total_do_chamador:G2 numero_da_chave:G2,G3
              exclusao_aberta:X1 gravar_aberto:G1 carimbo_no_jsonb:G5b trigger_inerte:X6,S3 trigger_sem_lock:S3
              versao_ignorada:V1 terminal_recusa:V3 acl_sem_laco:A3 adocao_reescreve:G6c,G11,G11b,G12 total_sem_dono:G6c
              exclusao_sem_em_voo:X7 despacho_sem_lapide:X8 recibo_sem_lapide:L2 legado_sem_checar_recibo:L3,S4
              legado_ignora_flag:M6 legado_aberto:L4 wrapper_sem_advisory:S5
              prova_sem_despachos:P1 prova_sem_pid:P2,P2b,Q1,Q2 prova_recibos_sem_forma:P3b ausentes_sem_forma:P3a
              antiga_sem_recusa:P5 legado2_ignora_flag:M6b
              trigger_inerte_sem_recibo:M5,T1,S6 trigger_sem_advisory:S6 delete_sem_lapide:D1,S7
              delete_sem_advisory:S7 post_sem_tgenabled:W1 post_sem_funcao:W2
              prova_sem_versao:P1b prova_sem_chave:P6,Q2b sem_voo_legado:P7,P7b,P7c,Q5,Q12 voo_isenta_despacho:P7c
              reserva_sem_lapide:Q0b apagar_sem_lapide:D3
              acl_funcoes_sem_laco:A5 post_sem_tgqual:W3 desligado_sem_checar_recibo:Q8 apagar_sem_prova_ligada:D8
              reserva_insert_sem_advisory:R1 reserva_insert_espera:R2 voo_sem_erro_transporte:P8 voo_no_relogio:P8b
              desde_sem_validade:P9 desde_sem_formato:P9 espelho_sem_chave:Q10 espelho_chave_ignorada:Q10,Q13
              voo_reserva_so_sem_pid:Q12 chave_res_so_sem_pid:Q13 chave_esp_so_sem_pid:Q13 confirmada_sem_janela:CN1
              espelho_sem_flag:D9 chave_esp_so_payload:Q14 id_update_passa:D10
              confirmacao_sem_lapide:V5 post_sem_tgattr:W4
              vinculo_aberto:B1,B1b,B1c,B1d,B1e vinculo_sem_pid:B1d controlada_guc_null:B1b,B2c controlada_sem_papel:B1c
              dinheiro_aberto:B2,B2b,B2c,B2f dinheiro_sem_dono:B2b dinheiro_insert_recusa_existente:B2g
              preparar_sem_base:B3a conta_muda_alem_do_preco:B3b conta_fracao_de_centavo:B3c preparar_sem_total:B3d
              preparar_sem_pendente:B3f gravar_sem_pendente:B3f,B5 resolver_sem_carencia:B3g resolver_vaza_guc:B3i
              resolver_sem_base:B3k gravar_sem_conferir_itens:B4 reescreve_sem_recibo_itens:B4d
              reescreve_ignora_itens_atuais:B4h reescreve_sem_itens:B4b adocao_sem_desconto:B4e
              adocao_grupo_ambiguo:B4g adocao_desconto_divergente:B4g post_b4_sem_tgenabled:B6a post_b4_acl_tabela:B6b
              acl_b4_sem_laco:B6c"
  if [ -n "${SABOTAGENS_SO:-}" ]; then   # iteração: só as nomeadas (o controle verde continua obrigatório antes)
    filtradas=""
    for item in $SABOTAGENS; do
      case " $SABOTAGENS_SO " in *" ${item%%:*} "*) filtradas="$filtradas $item" ;; esac
    done
    SABOTAGENS="$filtradas"
  fi
  LOGDIR="$(mktemp -d "/tmp/falsifica-${SLUG}.XXXXXX")"
  porta=$PORT
  executados() { sed -n 's/^PASS=\([0-9][0-9]*\)  FAIL=\([0-9][0-9]*\)$/\1 \2/p' "$1" | awk '{ print $1 + $2 }'; }

  echo "══ CONTROLE (migration real, sem sabotagem) — tem de ficar VERDE ══"
  if PGPORT_TEST=$porta SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    asserts_controle="$(executados "$LOGDIR/controle.log")"
    echo "  ✅ controle VERDE (${asserts_controle:-?} asserts) — a suíte sabe passar"
  else
    echo "  ❌ CONTROLE VERMELHO — abortando ANTES de sabotar."
    tail -25 "$LOGDIR/controle.log"; exit 1
  fi
  case "$asserts_controle" in
    ''|0|*[!0-9]*) echo "  ❌ controle verde SEM recibo PASS/FAIL legível [$asserts_controle] — abortando."; exit 1 ;;
  esac

  falhas=0
  for item in $SABOTAGENS; do
    sab="${item%%:*}"; exigidos="${item#*:}"
    porta=$((porta+1)); log="$LOGDIR/$sab.log"
    if PGPORT_TEST=$porta SABOTAGEM="$sab" bash "$0" > "$log" 2>&1; then
      echo "  ❌ $sab — suíte ficou VERDE com a sabotagem ativa: o assert NÃO tem dente"
      falhas=$((falhas+1)); continue
    fi
    vermelhos="$(grep -Eo '^  ❌ [A-Z][0-9]+[a-z]? ' "$log" | grep -Eo '[A-Z][0-9]+[a-z]?' | tr '\n' ' ' || true)"
    faltam=""
    for exigido in ${exigidos//,/ }; do
      if ! grep -Eq "^  ✅ ($exigido) " "$LOGDIR/controle.log" || ! grep -Eq "^  ❌ ($exigido) " "$log"; then
        faltam="$faltam $exigido"
      fi
    done
    if ! grep -q 'SABOTAGEM ATIVA em ' "$log"; then
      echo "  ❌ $sab — vermelha SEM a sabotagem aplicada (padrão derivou?)"
      { grep -m3 -E 'SABOTAGEM|padrão ocorre|ERROR' "$log" || true; } | sed 's/^/       /'
      falhas=$((falhas+1))
    elif [ "$(executados "$log")" != "$asserts_controle" ]; then
      echo "  ❌ $sab — a suíte NÃO rodou inteira ($(executados "$log") de $asserts_controle asserts): vermelho de aborto"
      tail -3 "$log" | sed 's/^/       /'
      falhas=$((falhas+1))
    elif [ -n "$faltam" ]; then
      echo "  ❌ $sab — vermelha, mas o assert declarado não virou:$faltam · vermelhos: ${vermelhos:-nenhum}"
      falhas=$((falhas+1))
    else
      echo "  ✅ $sab — vermelha no assert certo ($exigidos) · vermelhos: $vermelhos"
    fi
  done

  total="$(wc -w <<<"$SABOTAGENS" | tr -d ' ')"
  echo "SABOTAGENS: $((total - falhas)) vermelhas / $falhas falhas"
  if [ "$falhas" -eq 0 ]; then
    echo "═══ falsificação OK: controle verde + $total sabotagens vermelhas no assert declarado ═══"
    rm -rf "$LOGDIR"; exit 0
  fi
  echo "═══ falsificação REPROVOU: $falhas sabotagem(ns) sem o vermelho certo (logs em $LOGDIR) ═══"
  exit 1
fi

# ══════════════════════════════════════════════════════════════════
# SETUP
# ══════════════════════════════════════════════════════════════════
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-${SLUG}.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h "$SOCK" -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d postgres -q -c "ALTER DATABASE prove SET TimeZone='UTC';" >/dev/null
P()  { "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA -q -v VERBOSITY=verbose "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
# val: roda SQL e devolve a saída, ou "ERRO:<SQLSTATE>" — a SQLSTATE é o veredito do negativo (nunca "deu algum erro").
val() {
  local out rc=0
  out="$("$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -v VERBOSITY=verbose -c "$1" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then printf '%s' "$out"
  else printf 'ERRO:%s' "$(printf '%s\n' "$out" | grep -Eo '^(ERROR|ERRO):  [0-9A-Z]{5}' | head -1 | grep -Eo '[0-9A-Z]{5}$' || true)"; fi   # idioma do servidor: C ou pt_BR
}
# recusa: $1 comando (PL/pgSQL) que TEM de lançar a SQLSTATE $2 com a marca $3 (prefixo da mensagem); qualquer outro
# erro é re-lançado e vira ERRO:<sqlstate>. Devolve 'ok' só no ramo certo — nunca "lançou algo".
recusa() {
  val "DO \$r\$ BEGIN $1; RAISE EXCEPTION 'SEM_RECUSA' USING ERRCODE = 'XX000'; EXCEPTION WHEN OTHERS THEN IF SQLSTATE <> '$2' OR NOT starts_with(SQLERRM, '$3: ') THEN RAISE; END IF; END \$r\$; SELECT 'ok'"
}
trocar() {  # $1 arquivo, $2 de, $3 para — o padrão tem de ocorrer exatamente 1×
  python3 -I - "$1" "$2" "$3" <<'PYSAB'
import sys
p, de, para = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(de)
if n != 1:
    print(f"   padrão ocorre {n}x, esperado 1: {de[:70]!r}", file=sys.stderr)
    sys.exit(1)
open(p, 'w', encoding='utf-8').write(s.replace(de, para))
PYSAB
}
# Barreira: a sessão $1 (application_name) está comprovadamente ESPERANDO lock (não só "começou").
esperar_bloqueada() {
  local n
  for _ in $(seq 1 200); do
    n="$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND wait_event_type = 'Lock'")"
    [ "$n" = "1" ] && return 0
    sleep 0.05
  done
  return 1
}
# A sessão $1 chegou ao pg_sleep (já detém o que pegou antes dele).
esperar_dormindo() {
  local n
  for _ in $(seq 1 200); do
    n="$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND wait_event = 'PgSleep'")"
    [ "$n" = "1" ] && return 0
    sleep 0.05
  done
  return 1
}

# ── Sabotagem (no modo normal, SABOTAGEM vazia = a migration real) ──
MIG="$TMP/migration.sql"
cp "$MIG_REAL" "$MIG"
MIG3="$TMP/migration-a3.sql"
cp "$MIG3_REAL" "$MIG3"
MIG4="$TMP/migration-b4pre.sql"
cp "$MIG4_REAL" "$MIG4"
case "$SAB" in
  "") ;;
  nasce_ligado)
    trocar "$MIG4" "  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_DESLIGADO" "  IF false THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_DESLIGADO" ;;
  sem_lapide_no_gravar)
    trocar "$MIG4" "  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_EXCLUIDA:" \
      "  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id AND false) THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_EXCLUIDA:" ;;
  gravar_sem_locks)
    trocar "$MIG4" "  -- Ordem do PR-A1: reserva → recibo.
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;" \
      "  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id;" ;;
  sem_carimbo)
    trocar "$MIG4" "  v_avancou := v_ins_esp = 1 OR" "  v_avancou := true OR v_ins_esp = 1 OR" ;;
  carimbo_so_versao)
    trocar "$MIG4" "OR (v_o.seq, v_o.versao) > (v_esp_seq, v_esp_versao);" "OR v_o.versao > v_esp_versao;" ;;
  sem_outro_pid)
    trocar "$MIG4" "  IF v_esp_pid IS DISTINCT FROM v_o.erp_id THEN" "  IF v_esp_pid IS DISTINCT FROM v_o.erp_id AND false THEN" ;;
  sem_dono)
    trocar "$MIG4" "  IF v_dono IS DISTINCT FROM v_titular THEN" "  IF v_dono IS DISTINCT FROM v_titular AND false THEN" ;;
  sem_outra_os)
    trocar "$MIG4" "OR v_o.os_order_id IS DISTINCT FROM p_order_id THEN" "THEN" ;;
  sem_vinculo)
    trocar "$MIG4" "  IF v_o.erp_id IS NULL OR v_o.estado NOT IN ('despachada', 'confirmada', 'divergente') THEN" \
      "  IF v_o.erp_id IS NULL AND false THEN" ;;
  total_do_chamador)
    trocar "$MIG4" "  v_total := coalesce(v_o.valor_observado," "  v_total := coalesce((p_pedido ->> 'total')::numeric, v_o.valor_observado," ;;
  numero_da_chave)
    trocar "$MIG4" "  v_numero := coalesce(nullif(btrim(v_o.erp_numero), ''), v_o.chave_externa);" "  v_numero := v_o.chave_externa;" ;;
  gravar_aberto)
    trocar "$MIG4" "  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_ACESSO" "  IF false THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_ACESSO" ;;
  carimbo_no_jsonb)
    trocar "$MIG4" "  SELECT s.omie_codigo_os, s.recibo_seq, s.recibo_versao" \
      "  SELECT s.omie_codigo_os, (s.resposta_omie ->> 'recibo_seq')::int, (s.resposta_omie ->> 'recibo_versao')::int" ;;
  trigger_inerte)
    trocar "$MIG3" "  IF v_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' THEN" "  IF true THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' THEN" ;;
  trigger_sem_lock)
    trocar "$MIG3" "  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = v_id FOR SHARE;" "" ;;
  versao_ignorada)
    trocar "$MIG" "  IF FOUND AND v_estado = 'despachada' AND v_versao IS DISTINCT FROM p_versao_esperada THEN" "  IF false THEN" ;;
  terminal_recusa)
    trocar "$MIG" "  IF FOUND AND v_estado = 'despachada' AND v_versao IS DISTINCT FROM p_versao_esperada THEN" \
      "  IF FOUND AND v_versao IS DISTINCT FROM p_versao_esperada THEN" ;;
  acl_sem_laco)   # o laço E a postcondição que o vigia (senão o M1 aborta a suíte e o A3 nunca roda)
    trocar "$MIG" "    EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.afiacao_os_exclusao FROM %s', g);" "    NULL;"
    trocar "$MIG" "    RAISE EXCEPTION 'A7 FALHOU" "    RAISE NOTICE 'A7 FALHOU" ;;
  adocao_reescreve)
    trocar "$MIG4" "OR (v_avancou AND v_ins_esp = 0 AND v_esp_total IS NOT NULL AND v_total_atual = v_esp_total
                     AND v_esp_itens IS NOT NULL AND v_itens_atual = v_esp_itens);" \
      "OR v_avancou;" ;;
  total_sem_dono)
    trocar "$MIG4" "AND v_esp_total IS NOT NULL AND v_total_atual = v_esp_total
                     AND v_esp_itens" "AND v_esp_seq IS NOT NULL
                     AND v_esp_itens" ;;
  despacho_sem_lapide)   # o trigger da reserva (A3) cobre a mesma porta: sozinha, esta camada fica verde (redundante)
    trocar "$MIG" "    SELECT o.os_order_id INTO v_os FROM public.pedido_recibo_conta o WHERE o.id = NEW.recibo_id;" "    v_os := NULL;"
    trocar "$MIG3" "     AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = NEW.order_id) THEN" "     AND false THEN" ;;
  recibo_sem_lapide)     # idem
    trocar "$MIG" "    v_os := NEW.os_order_id;" "    v_os := NULL;"
    trocar "$MIG3" "     AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = NEW.order_id) THEN" "     AND false THEN" ;;
  prova_sem_versao)
    trocar "$MIG3" "::int, o.versao
          FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id
        EXCEPT
        SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, (x ->> 'versao')::int FROM" "::int, 0
          FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id
        EXCEPT
        SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, 0 FROM"
    trocar "$MIG3" "(SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, (x ->> 'versao')::int FROM jsonb_array_elements(p_prova -> 'recibos') x
        EXCEPT
        SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int, o.versao" "(SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, 0 FROM jsonb_array_elements(p_prova -> 'recibos') x
        EXCEPT
        SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int, 0" ;;
  reserva_sem_lapide)
    trocar "$MIG3" "     AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = NEW.order_id) THEN" "     AND false THEN" ;;
  acl_funcoes_sem_laco)
    trocar "$MIG3" "      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);" "      NULL;"
    trocar "$MIG3" "      RAISE EXCEPTION 'B2 FALHOU: ACL de % com EXECUTE" "      RAISE NOTICE 'B2 FALHOU: ACL de % com EXECUTE" ;;
  apagar_sem_prova_ligada)
    trocar "$MIG3" "  IF private.recibo_por_conta_habilitado() IS TRUE
     AND NOT EXISTS" "  IF false
     AND NOT EXISTS" ;;
  post_sem_tgattr)
    trocar "$MIG3" "
            AND cardinality(g.tgattr::int2[]) = 0" "" ;;
  post_sem_tgqual)
    trocar "$MIG3" "AND g.tgtype = t.tipo AND g.tgqual IS NULL" "AND g.tgtype = t.tipo" ;;
  legado_ignora_flag)   # a assinatura ANTIGA (1 argumento), recriada pela A3
    trocar "$MIG3" "    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false, 'motivo', 'desligado');
  END IF;
  RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_SEM_PROVA" "    NULL;
  END IF;
  RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_SEM_PROVA" ;;
  prova_sem_despachos)
    trocar "$MIG3" "  IF EXISTS (
       (SELECT o.id," "  IF false AND EXISTS (
       (SELECT o.id," ;;
  prova_sem_pid)
    trocar "$MIG3" "   WHERE p IS NOT NULL AND NOT (p = ANY (v_ausentes))
   LIMIT 1;" "   WHERE false
   LIMIT 1;" ;;
  prova_recibos_sem_forma)
    trocar "$MIG3" "                    OR jsonb_typeof(x -> 'despachos') IS DISTINCT FROM 'number' OR (x -> 'despachos')::text !~ '^[0-9]{1,9}\$'
" "                    OR false
" ;;
  ausentes_sem_forma)
    trocar "$MIG3" "                 WHERE jsonb_typeof(x) <> 'number' OR x::text !~ '^[1-9][0-9]{0,17}\$') THEN" "                 WHERE false) THEN" ;;
  antiga_sem_recusa)
    trocar "$MIG3" "  RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_PROVA: a lapide de % exige a prova de ausencia (edge desatualizada)', p_order_id
    USING ERRCODE = '22023';" "  INSERT INTO public.afiacao_os_exclusao (order_id) VALUES (p_order_id) ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id);" ;;
  trigger_inerte_sem_recibo)   # o desenho do PR-A2: sem recibo, o trigger não olhava a lápide
    trocar "$MIG3" "  ELSE
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || v_id::text, 0));
  END IF;" "  ELSE
    RETURN NEW;
  END IF;" ;;
  trigger_sem_advisory)
    trocar "$MIG3" "  ELSE
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || v_id::text, 0));
  END IF;" "  END IF;" ;;
  delete_sem_advisory)
    trocar "$MIG3" "    RETURN OLD;
  END IF;
  PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || v_id::text, 0));" "    RETURN OLD;
  END IF;" ;;
  post_sem_tgenabled)
    trocar "$MIG3" "            AND g.tgenabled = 'O' AND g.tgfoid" "            AND g.tgfoid" ;;
  post_sem_funcao)
    trocar "$MIG3" "AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype" "AND g.tgtype" ;;
  wrapper_sem_advisory)
    trocar "$MIG" "  IF v_ras IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock" "  IF false THEN
    PERFORM pg_advisory_xact_lock" ;;
  exclusao_sem_lapide)
    trocar "$MIG3" "  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, (v_c ->> 'omie_codigo_os')::bigint)
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'omie_codigo_os'" "  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  SELECT p_order_id, NULL WHERE false
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'omie_codigo_os'" ;;
  exclusao_aberta)
    trocar "$MIG3" "  v_c jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO" "  v_c jsonb;
BEGIN
  IF false THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO" ;;
  legado_aberto)
    trocar "$MIG3" "  v_c jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO" "  v_c jsonb;
BEGIN
  IF false THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO" ;;
  exclusao_sem_em_voo)
    trocar "$MIG3" "AND ((d.concluido_em IS NULL AND d.despachado_em > v_desde - interval '10 minutes')" "AND ((d.concluido_em IS NULL AND false)" ;;
  voo_sem_erro_transporte)
    trocar "$MIG3" "OR (d.desfecho = 'erro_transporte' AND d.concluido_em > v_desde - interval '10 minutes'))) THEN" "OR false)) THEN" ;;
  voo_no_relogio)   # a janela medida no relógio da RPC, não no início da consulta (o desenho do r3)
    trocar "$MIG3" "OR (d.desfecho = 'erro_transporte' AND d.concluido_em > v_desde - interval '10 minutes'))) THEN" \
      "OR (d.desfecho = 'erro_transporte' AND d.concluido_em > clock_timestamp() - interval '10 minutes'))) THEN" ;;
  legado_sem_checar_recibo)
    trocar "$MIG3" "  IF NOT p_com_recibo AND v_n > 0 THEN" "  IF false THEN" ;;
  desligado_sem_checar_recibo)
    trocar "$MIG3" "    IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
      RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % tem recibo" "    IF false THEN
      RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % tem recibo" ;;
  prova_sem_chave)
    trocar "$MIG3" "    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(p_prova -> 'chaves') c WHERE c = v_chave) THEN" "    IF false THEN" ;;
  sem_voo_legado)
    trocar "$MIG3" "  IF v_tem_res AND v_reservado > v_desde - interval '5 minutes'" "  IF false" ;;
  voo_reserva_so_sem_pid)   # o desenho do r3: reserva com PID ficava fora da janela (r4 P0 #3)
    trocar "$MIG3" "  IF v_tem_res AND v_reservado > v_desde - interval '5 minutes'" "  IF v_tem_res AND v_pid_res IS NULL AND v_reservado > v_desde - interval '5 minutes'" ;;
  chave_res_so_sem_pid)     # o desenho do r3: a chave da reserva só sem PID (r4 P0 #1)
    trocar "$MIG3" "      SELECT CASE WHEN v_tem_res THEN v_chave_res END AS k" "      SELECT CASE WHEN v_tem_res AND v_pid_res IS NULL THEN v_chave_res END AS k" ;;
  chave_esp_so_sem_pid)     # idem, a do espelho
    trocar "$MIG3" "      UNION ALL SELECT CASE WHEN v_tem_esp THEN v_chave_esp END" "      UNION ALL SELECT CASE WHEN v_tem_esp AND v_pid_esp IS NULL THEN v_chave_esp END" ;;
  confirmada_sem_janela)    # r4 P0 #2
    trocar "$MIG3" "WHERE o.os_order_id = p_order_id AND o.confirmada_em > v_desde - interval '10 minutes') THEN" "WHERE false) THEN" ;;
  espelho_sem_flag)         # r4 P0 #6: o espelho de pedido sem recibo sai sem lápide com a flag ligada
    trocar "$MIG3" "      OR (TG_TABLE_NAME = 'omie_ordens_servico' AND private.recibo_por_conta_habilitado()))" "      OR false)" ;;
  voo_isenta_despacho)      # o desenho do r3/r4: o despacho que renovou a reserva a isentava (r5 P0 #1)
    trocar "$MIG3" "  IF v_tem_res AND v_reservado > v_desde - interval '5 minutes' THEN" "  IF v_tem_res AND v_reservado > v_desde - interval '5 minutes'
     AND NOT EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
                      WHERE o.os_order_id = p_order_id AND d.despachado_em >= v_reservado) THEN" ;;
  chave_esp_so_payload)     # a chave do espelho só do payload (r5 P0 #4)
    trocar "$MIG3" "                  CASE WHEN s.omie_numero_os <> '' AND s.omie_numero_os !~ '^[0-9]+\$' THEN s.omie_numero_os END)" "                  NULL)" ;;
  id_update_passa)          # o trigger trataria todo UPDATE como sem troca de identidade (r5 P0 #6)
    trocar "$MIG3" "  IF TG_OP = 'UPDATE' THEN
    IF v_id IS NOT DISTINCT FROM" "  IF TG_OP = 'UPDATE' THEN
    IF true OR v_id IS NOT DISTINCT FROM" ;;
  legado2_ignora_flag)
    trocar "$MIG3" "    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false, 'motivo', 'desligado');
  END IF;
  v_c := private.os_exclusao_conferir" "    NULL;
  END IF;
  v_c := private.os_exclusao_conferir" ;;
  apagar_sem_lapide)
    trocar "$MIG3" "     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION 'OS_RECIBO_SEM_LAPIDE" "     AND false THEN
    RAISE EXCEPTION 'OS_RECIBO_SEM_LAPIDE"
    trocar "$MIG3" "     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_id) THEN" "     AND false THEN" ;;
  delete_sem_lapide)
    trocar "$MIG3" "     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_id) THEN" "     AND false THEN" ;;
  reserva_insert_sem_advisory)
    trocar "$MIG3" "    IF NOT pg_try_advisory_xact_lock_shared(hashtextextended('rascunho:' || NEW.order_id::text, 0)) THEN" "    IF false THEN" ;;
  reserva_insert_espera)   # o desenho do r2/r3: o INSERT ESPERA o advisory, também quando a linha já existe (40P01)
    trocar "$MIG3" "  IF TG_OP = 'INSERT' AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e WHERE e.order_id = NEW.order_id) THEN
    IF NOT pg_try_advisory_xact_lock_shared(hashtextextended('rascunho:' || NEW.order_id::text, 0)) THEN" "  IF TG_OP = 'INSERT' THEN
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || NEW.order_id::text, 0));
    IF false THEN" ;;
  desde_sem_validade)
    trocar "$MIG3" "  IF v_desde > clock_timestamp() OR v_desde < clock_timestamp() - interval '10 minutes' THEN" "  IF false THEN" ;;
  desde_sem_formato)
    trocar "$MIG3" "     OR (p_prova ->> 'consultado_desde') !~ '^[0-9]{4}" "     OR false AND (p_prova ->> 'consultado_desde') !~ '^[0-9]{4}" ;;
  espelho_sem_chave)
    trocar "$MIG3" "  IF v_tem_esp AND v_pid_esp IS NULL AND v_chave_esp IS NULL THEN" "  IF false THEN" ;;
  espelho_chave_ignorada)
    trocar "$MIG3" "      UNION ALL SELECT CASE WHEN v_tem_esp THEN v_chave_esp END" "      UNION ALL SELECT NULL::text" ;;
  confirmacao_sem_lapide)
    trocar "$MIG3" "  IF NEW.os_order_id IS NOT NULL AND NEW.estado = 'confirmada' AND OLD.estado IS DISTINCT FROM 'confirmada'
     AND EXISTS" "  IF false
     AND EXISTS" ;;
  # ── B4-pré (20261206140000) — uma camada por vez ──
  vinculo_aberto)
    trocar "$MIG4" "  RAISE EXCEPTION 'OS_RECIBO_VINCULO_PROTEGIDO:" "  RETURN NEW;
  RAISE EXCEPTION 'OS_RECIBO_VINCULO_PROTEGIDO:" ;;
  vinculo_sem_pid)
    trocar "$MIG4" " AND NEW.omie_codigo_os IS NOT DISTINCT FROM OLD.omie_codigo_os)) THEN" ")) THEN" ;;
  controlada_guc_null)
    trocar "$MIG4" "  IF coalesce(current_setting('afiacao.os_recibo_escrita', true), '') = 'on' THEN" \
      "  IF current_setting('afiacao.os_recibo_escrita', true) IS DISTINCT FROM 'off' THEN" ;;
  controlada_sem_papel)
    trocar "$MIG4" "  IF v_role IN ('authenticated', 'anon') OR v_jwt IN ('authenticated', 'anon') THEN
    RETURN false;" "  IF false THEN
    RETURN false;" ;;
  dinheiro_aberto)
    trocar "$MIG4" "  RAISE EXCEPTION 'OS_RECIBO_DINHEIRO_PROTEGIDO:" "  RETURN NEW;
  RAISE EXCEPTION 'OS_RECIBO_DINHEIRO_PROTEGIDO:" ;;
  dinheiro_sem_dono)
    trocar "$MIG4" " AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id THEN" " THEN" ;;
  dinheiro_insert_recusa_existente)
    trocar "$MIG4" " OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = NEW.id) THEN" " THEN" ;;
  preparar_sem_base)
    trocar "$MIG4" "  IF p_itens_base IS NULL OR p_itens_base IS DISTINCT FROM v_atual THEN" "  IF false THEN" ;;
  conta_muda_alem_do_preco)
    trocar "$MIG4" " OR (r.it - 'unitPrice') <> (r.base - 'unitPrice') THEN" " THEN" ;;
  conta_fracao_de_centavo)
    trocar "$MIG4" "    IF v_u <> round(v_u, 2) THEN" "    IF false THEN" ;;
  preparar_sem_total)
    trocar "$MIG4" "  IF p_total IS DISTINCT FROM v_conta[2] THEN" "  IF false THEN" ;;
  preparar_sem_pendente)
    trocar "$MIG4" "  IF v_pend IS NOT NULL THEN" "  IF false THEN" ;;
  gravar_sem_pendente)
    trocar "$MIG4" "  IF EXISTS (SELECT 1 FROM public.os_recibo_alteracao a WHERE a.order_id = p_order_id AND a.estado = 'preparada') THEN" \
      "  IF false THEN" ;;
  resolver_sem_carencia)
    trocar "$MIG4" "  IF p_reconciliacao AND v_a.criada_em > clock_timestamp() - interval '15 minutes' THEN" "  IF false THEN" ;;
  resolver_vaza_guc)
    trocar "$MIG4" "    UPDATE public.orders SET items = v_a.itens, subtotal = v_a.subtotal, total = v_a.total WHERE id = v_a.order_id;
    PERFORM set_config('afiacao.os_recibo_escrita', 'off', true);" "    UPDATE public.orders SET items = v_a.itens, subtotal = v_a.subtotal, total = v_a.total WHERE id = v_a.order_id;" ;;
  resolver_sem_base)
    trocar "$MIG4" "    IF NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.id = v_a.order_id AND o.items = v_a.itens_base) THEN" "    IF false THEN" ;;
  gravar_sem_conferir_itens)
    trocar "$MIG4" "  IF NOT private.os_recibo_itens_conferem(v_itens, v_o.linhas) THEN" "  IF false THEN" ;;
  reescreve_sem_recibo_itens)
    trocar "$MIG4" "AND v_esp_itens IS NOT NULL AND v_itens_atual = v_esp_itens);" "AND (v_esp_itens IS NULL OR v_itens_atual = v_esp_itens));" ;;
  reescreve_ignora_itens_atuais)
    trocar "$MIG4" "AND v_esp_itens IS NOT NULL AND v_itens_atual = v_esp_itens);" "AND v_esp_itens IS NOT NULL);" ;;
  reescreve_sem_itens)
    trocar "$MIG4" "    UPDATE public.orders SET total = v_total, subtotal = v_total, items = v_itens WHERE id = p_order_id;" \
      "    UPDATE public.orders SET total = v_total, subtotal = v_total WHERE id = p_order_id;" ;;
  adocao_sem_desconto)
    trocar "$MIG4" "  IF v_adotou AND NOT v_reescreve THEN" "  IF false THEN" ;;
  adocao_grupo_ambiguo)
    trocar "$MIG4" " OR g.nd IS DISTINCT FROM 1) THEN NULL" ") THEN NULL" ;;
  adocao_desconto_divergente)
    trocar "$MIG4" "                         WHERE ik.e ? 'desconto' AND (ik.e ->> 'desconto')::numeric IS DISTINCT FROM g.d) THEN NULL" \
      "                         WHERE false) THEN NULL" ;;
  post_b4_sem_tgenabled)
    trocar "$MIG4" "NOT g.tgisinternal AND g.tgenabled = 'O'
            AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype = 23" "NOT g.tgisinternal
            AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype = 23" ;;
  post_b4_acl_tabela)
    trocar "$MIG4" " OR a.privilege_type <> 'SELECT')) THEN" ")) THEN" ;;
  acl_b4_sem_laco)   # o laço E a postcondição que o vigia (senão o M1 aborta a suíte e o B6c nunca roda)
    trocar "$MIG4" "      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);" "      NULL;"
    trocar "$MIG4" "      RAISE EXCEPTION 'B4P2 FALHOU" "      RAISE NOTICE 'B4P2 FALHOU" ;;
  *) echo "INFRA: sabotagem desconhecida: $SAB"; exit 1 ;;
esac
[ -n "$SAB" ] && echo "  SABOTAGEM ATIVA em migration: $SAB"

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — pré-requisitos (stubs do que as migrations leem e não criam) + PR-A1 REAL
# ══════════════════════════════════════════════════════════════════
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL' >/dev/null
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('test.uid', true), '')::uuid $$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('test.role', true), '') $$;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid(), auth.role() TO PUBLIC;
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
GRANT SELECT ON public.user_roles TO authenticated;
CREATE FUNCTION public.has_role(_uid uuid, _r public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path = public AS $$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _uid AND role = _r) $$;
CREATE SCHEMA private;
GRANT USAGE ON SCHEMA private TO authenticated, service_role;
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY, account text NOT NULL, checkout_id uuid, deleted_at timestamptz,
  items jsonb NOT NULL DEFAULT '[]', total numeric NOT NULL DEFAULT 0, status text NOT NULL DEFAULT 'rascunho',
  omie_pedido_id bigint, omie_numero_pedido text, omie_payload jsonb, omie_response jsonb);
CREATE TABLE public.estoque_reservas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pool text NOT NULL, omie_codigo_produto bigint NOT NULL,
  quantidade numeric NOT NULL, checkout_id uuid NOT NULL, sales_order_id uuid, status text NOT NULL DEFAULT 'ativa',
  expira_em timestamptz NOT NULL, motivo text, created_by uuid, created_at timestamptz NOT NULL DEFAULT now(),
  atualizado_em timestamptz NOT NULL DEFAULT now(), faturamento_observado_em timestamptz, omie_pedido_id bigint,
  omie_account text);
CREATE TABLE public.atp_decisoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sales_order_id uuid, checkout_id uuid NOT NULL, pool text NOT NULL,
  account text NOT NULL, decisao text NOT NULL, contexto text NOT NULL DEFAULT 'criacao', enforcement boolean NOT NULL,
  recusas jsonb, atp_snapshot jsonb, itens_fingerprint text, motivo_backorder text, actor_user_id uuid,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.omie_customer_account_map (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, account text NOT NULL,
  omie_codigo_cliente bigint NOT NULL, UNIQUE (user_id, account), UNIQUE (omie_codigo_cliente, account));
-- Espelho e orders com as colunas da PROD (pré-voo psql-ro 2026-12-04).
CREATE TABLE public.omie_ordens_servico (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid NOT NULL, omie_numero_os text NOT NULL,
  omie_codigo_os bigint, status text NOT NULL DEFAULT 'enviado', payload_enviado jsonb, resposta_omie jsonb,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, status text NOT NULL DEFAULT 'pedido_recebido',
  items jsonb NOT NULL DEFAULT '[]', service_type text NOT NULL, delivery_option text NOT NULL, address jsonb,
  time_slot text, subtotal numeric NOT NULL DEFAULT 0, delivery_fee numeric NOT NULL DEFAULT 0,
  total numeric NOT NULL DEFAULT 0, notes text, created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now());
SQL
P -q -f "$MIG_F1" >/dev/null 2>&1
P -q -f "$MIG_OS" >/dev/null 2>&1
P -q -1 -f "$FIX_ATP" >/dev/null
P -q -c "REVOKE ALL ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) FROM PUBLIC, anon, authenticated;
         GRANT EXECUTE ON FUNCTION public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb) TO service_role;" >/dev/null
if ! P -q -1 -f "$MIG_A1" >"$TMP/a1.log" 2>&1; then
  echo "INFRA: a migration do PR-A1 não aplicou"; head -20 "$TMP/a1.log"; exit 1
fi
# Default ACL como na PROD (pré-voo psql-ro): tabela nova nasce com INSERT para sandbox_exec e DML para service_role.
P -q -c "CREATE ROLE sandbox_exec NOLOGIN BYPASSRLS;
         ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO sandbox_exec;
         ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role;
         ALTER DEFAULT PRIVILEGES GRANT ALL ON FUNCTIONS TO sandbox_exec;" >/dev/null
# Filhas de orders com as FKs da PROD (pré-voo psql-ro): NO ACTION nas 3 primeiras, CASCADE na última.
P -q -c "CREATE TABLE public.order_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid REFERENCES public.orders(id));
         CREATE TABLE public.order_reviews (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid REFERENCES public.orders(id));
         CREATE TABLE public.loyalty_points (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid REFERENCES public.orders(id));
         CREATE TABLE public.sending_quality_logs (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_id uuid REFERENCES public.orders(id) ON DELETE CASCADE);" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — a MIGRATION REAL (transação do executor, como o db:aplicar)
# ══════════════════════════════════════════════════════════════════
if P -q -1 -f "$MIG" >"$TMP/mig.log" 2>&1 && P -q -1 -f "$MIG3" >>"$TMP/mig.log" 2>&1 && P -q -1 -f "$MIG4" >>"$TMP/mig.log" 2>&1; then ok "M1 migrations A2 + A3 + B4-pré aplicam (postcondições verdes)"
else bad "M1 migration NÃO aplicou"; sed 's/^/     /' "$TMP/mig.log" | head -20; echo "PASS=$PASS  FAIL=$FAIL"; exit 1; fi
if P -q -1 -f "$MIG" >"$TMP/mig2.log" 2>&1 && P -q -1 -f "$MIG3" >>"$TMP/mig2.log" 2>&1 && P -q -1 -f "$MIG4" >>"$TMP/mig2.log" 2>&1; then ok "M2 re-aplicar (A2, A3 e depois B4-pré) é idempotente"
else bad "M2 re-aplicar falhou"; sed 's/^/     /' "$TMP/mig2.log" | head -10; fi
SS="SET test.role='service_role'; SET ROLE service_role;"
M3G="$(recusa "$SS PERFORM public.gravar_local_os_recibo(gen_random_uuid(), gen_random_uuid(), '{}'::jsonb)" 55000 GRAVAR_LOCAL_OS_DESLIGADO)"
M3X="$(recusa "$SS PERFORM public.registrar_exclusao_os(gen_random_uuid())" 55000 REGISTRAR_EXCLUSAO_OS_DESLIGADO)"
M3X="$M3X$(recusa "$SS PERFORM public.registrar_exclusao_os(gen_random_uuid(), '{\"recibos\":[],\"ausentes\":[],\"chaves\":[]}'::jsonb)" 55000 REGISTRAR_EXCLUSAO_OS_DESLIGADO)"
M3V="$(recusa "$SS PERFORM public.confirmar_recibo_na_versao(gen_random_uuid(), gen_random_uuid(), 1, 'x', 1, '[]', '{}', 'criado', NULL, NULL, 1)" 55000 CONFIRMAR_RECIBO_NA_VERSAO_DESLIGADO)"
if [ "$M3G/$M3X/$M3V" = "ok/okok/ok" ]; then ok "M3 nasce desligado: gravar_local_os_recibo, registrar_exclusao_os (1 e 2 args) e confirmar_recibo_na_versao recusam (55000 + marca)"
else bad "M3 nasce desligado — veio [$M3G/$M3X/$M3V]"; fi
# Desligado, o delete_order legado apaga espelho e orders como sempre: nada grava lápide (não há trigger nem writer).
LO=00000000-0000-0000-0000-00000000e001
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$LO', gen_random_uuid(), 'padrao', 'retirada');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$LO', 'L1', 1);
         DELETE FROM public.omie_ordens_servico WHERE order_id = '$LO'; DELETE FROM public.orders WHERE id = '$LO';" >/dev/null
eq "M4 desligado: o delete legado apaga (orders some) e não grava lápide (afiacao_os_exclusao vazia)" \
  "$(val "SELECT count(*) FROM public.orders WHERE id = '$LO'")/$(val "SELECT count(*) FROM public.afiacao_os_exclusao")" "0/0"
LO2=00000000-0000-0000-0000-00000000e002
P -q -c "INSERT INTO public.afiacao_os_exclusao (order_id) VALUES ('$LO2')" >/dev/null
# A3/B3: a lápide gravada recusa o INSERT também em pedido SEM recibo (a aba legada não recria o pedido excluído).
eq "M5 pedido SEM recibo com lápide: o trigger recusa o INSERT legado em orders e no espelho (55000 + marca)" \
  "$(recusa "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$LO2', gen_random_uuid(), 'padrao', 'retirada')" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$LO2', 'L2', 2)" 55000 OS_RECIBO_EXCLUIDA)" "ok/ok"
P -q -c "DELETE FROM public.afiacao_os_exclusao WHERE order_id = '$LO2'" >/dev/null
eq "M6 desligado: a lápide do legado é no-op SEM erro (o delete_order legado segue igual) e nada grava" \
  "$(val "$SS SELECT public.registrar_exclusao_os_legado(gen_random_uuid()) ->> 'gravada'")/$(val "SELECT count(*) FROM public.afiacao_os_exclusao")" "false/0"
eq "M6b desligado: a lápide do legado COM prova (2 args) também é no-op, sem conferir a prova (NULL passa)" \
  "$(val "$SS SELECT public.registrar_exclusao_os_legado(gen_random_uuid(), NULL) ->> 'gravada'")/$(val "SELECT count(*) FROM public.afiacao_os_exclusao")" "false/0"
eq "M7 exclusao_os_modo: desligado (habilitado=false) com o relógio do banco; o GATE barra JWT authenticated (42501 + marca)" \
  "$(val "$SS SELECT (public.exclusao_os_modo() ->> 'habilitado') || '/' || ((public.exclusao_os_modo() ->> 'agora')::timestamptz <= clock_timestamp())")/$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.exclusao_os_modo()" 42501 EXCLUSAO_OS_MODO_ACESSO)" "false/true/ok"
# teste.prova(pedido): a prova que a edge mandaria se lesse o estado AGORA, começasse a consultar AGORA
# (consultado_desde = relógio do banco) e provasse ausentes todos os PIDs e chaves que o banco conhece (recibos,
# reserva, espelho e a chave do payload do espelho). Só do teste — os cenários a envelhecem ou a podam de propósito.
P -q <<'SQL' >/dev/null
CREATE SCHEMA teste;
CREATE FUNCTION teste.prova(p uuid) RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = public AS $f$
  SELECT jsonb_build_object(
    'recibos', coalesce((SELECT jsonb_agg(jsonb_build_object('id', o.id, 'versao', o.versao, 'despachos',
                           (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)))
                           FROM public.pedido_recibo_conta o WHERE o.os_order_id = p), '[]'::jsonb),
    'ausentes', coalesce((SELECT jsonb_agg(DISTINCT x) FROM (
                           SELECT erp_id AS x FROM public.pedido_recibo_conta WHERE os_order_id = p
                           UNION SELECT omie_codigo_os FROM public.afiacao_os_envio WHERE order_id = p
                           UNION SELECT omie_codigo_os FROM public.omie_ordens_servico WHERE order_id = p) u
                          WHERE x IS NOT NULL), '[]'::jsonb),
    'chaves', coalesce((SELECT jsonb_agg(DISTINCT k) FROM (
                         SELECT chave_integracao AS k FROM public.afiacao_os_envio WHERE order_id = p
                         UNION SELECT coalesce(nullif(payload_enviado -> 'Cabecalho' ->> 'cCodIntOS', ''),
                                               CASE WHEN omie_numero_os <> '' AND omie_numero_os !~ '^[0-9]+$' THEN omie_numero_os END)
                                 FROM public.omie_ordens_servico WHERE order_id = p   -- = chaveDoEspelho da edge (r5 P0 #4)
                         UNION SELECT chave_externa FROM public.pedido_recibo_conta WHERE os_order_id = p) c
                        WHERE k IS NOT NULL), '[]'::jsonb),
    'consultado_desde', to_jsonb(clock_timestamp()))
$f$;
GRANT USAGE ON SCHEMA teste TO PUBLIC;
GRANT EXECUTE ON FUNCTION teste.prova(uuid) TO PUBLIC;
SQL
# Daqui em diante a prova exercita o caminho LIGADO (o que o PR-B habilita).
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT true \$\$" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — seeds: OS por recibo pelo fluxo REAL do PR-A1 (preparar → despachar → confirmar)
# ══════════════════════════════════════════════════════════════════
V=00000000-0000-0000-0000-0000000000a1     # vendedor (employee)
T=00000000-0000-0000-0000-0000000000b1     # titular (colacor_sc 3001)
T9=00000000-0000-0000-0000-0000000000b9    # outro cliente
P -q -c "INSERT INTO public.user_roles VALUES ('$V','employee');
         INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES ('$T','colacor_sc',3001);" >/dev/null
SV="SET test.uid='$V'; SET test.role='authenticated'; SET ROLE authenticated;"
SSG="SET test.role='service_role';"   # corridas: postgres com o papel do JWT (a ACL é provada à parte, em A)
campo() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("null" if v is None else (json.dumps(v) if isinstance(v,(dict,list,bool)) else v))' "$1" "$2" 2>/dev/null || printf '%s' "$1"; }
OS1='[{"codigo":501,"quantidade":1,"unitario":30}]'
PED='{"items":[{"category":"faca","quantity":1,"omie_codigo_servico":501,"unitPrice":30,"desconto":0}],"service_type":"padrao","delivery_option":"retirada","notes":"n"}'
# os_confirmada <cmd> <pid> → "<order_id> <recibo_id>" (OS confirmada no PID, número N<pid>, valor 30)
os_confirmada() {
  local r rec d
  r="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, '$1')")" rascunho_id)"
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
  d="$(campo "$(val "$SS SELECT public.registrar_despacho('$rec')")" despacho_id)"
  val "$SS SELECT public.confirmar_recibo('$rec','$d',$2,'N$2',30,'$OS1'::jsonb,'{}','criado')" >/dev/null
  # Confirmação ANTERIOR a qualquer exclusão (fora da janela de 10 min do r4 P0 #2 — o CN1 prova a recente).
  # Idem a aquisição da reserva pelo despacho (fora da janela de 5 min — r5 P0 #1: o despacho não isenta mais).
  P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_conta SET confirmada_em = confirmada_em - interval '12 minutes' WHERE id='$rec';
           UPDATE public.afiacao_os_envio SET reservado_em = reservado_em - interval '12 minutes' WHERE order_id='$r'" >/dev/null
  printf '%s %s' "$r" "$rec"
}
gravar() { val "$SS SELECT public.gravar_local_os_recibo('$1','$2','${3:-$PED}'::jsonb, '{\"p\":1}'::jsonb)"; }

echo "── G: gravar_local_os_recibo ──"
read -r O1 R1 <<<"$(os_confirmada cmd-g1-0001 9001)"
eq "G0 seed: recibo confirmado com PID 9001" "$(val "SELECT estado || '/' || erp_id FROM public.pedido_recibo_conta WHERE id='$R1'")" "confirmada/9001"
eq "G1 o GATE barra JWT authenticated mesmo com EXECUTE (42501 + marca)" "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.gravar_local_os_recibo('$O1','$R1','$PED'::jsonb)" 42501 GRAVAR_LOCAL_OS_ACESSO)" "ok"
G2="$(gravar "$O1" "$R1" '{"items":[{"category":"faca","quantity":1,"omie_codigo_servico":501,"unitPrice":30,"desconto":0}],"service_type":"padrao","delivery_option":"retirada","total":1}')"
eq "G2 1ª gravação: espelho N9001/9001 e orders do TITULAR com o total OBSERVADO (nunca o do chamador)" \
  "$(campo "$G2" atualizou)/$(val "SELECT omie_numero_os || '/' || omie_codigo_os FROM public.omie_ordens_servico WHERE order_id='$O1'")/$(val "SELECT (user_id = '$T') || '/' || trim_scale(total) || '/' || trim_scale(subtotal) FROM public.orders WHERE id='$O1'")" \
  "true/N9001/9001/true/30/30"
eq "G3 número da reserva = o do ERP" "$(val "SELECT omie_numero_os FROM public.afiacao_os_envio WHERE order_id='$O1'")" "N9001"
eq "G4 repetir é idempotente: não atualiza, 1 espelho e 1 orders" \
  "$(campo "$(gravar "$O1" "$R1")" atualizou)/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O1'")/$(val "SELECT count(*) FROM public.orders WHERE id='$O1'")" "false/1/1"
P -q -c "UPDATE public.orders SET total = 99, subtotal = 99 WHERE id='$O1'" >/dev/null
eq "G5 recomposição do MESMO (seq, versao) não desfaz ajuste posterior do total (Codex r1 #7)" \
  "$(campo "$(gravar "$O1" "$R1")" total)/$(val "SELECT total FROM public.orders WHERE id='$O1'")" "99/99"
# O update_order do admin reescreve o resposta_omie INTEIRO (Codex pós-migration #2): o carimbo vive em colunas.
P -q -c "UPDATE public.omie_ordens_servico SET resposta_omie = '{\"etapa\":\"admin\"}' WHERE order_id='$O1'" >/dev/null
eq "G5b update_order reescreve o resposta_omie: a recomposição continua sem regredir o total" \
  "$(campo "$(gravar "$O1" "$R1")" atualizou)/$(val "SELECT total FROM public.orders WHERE id='$O1'")" "false/99"
# Resposta velha: o espelho já foi carimbado por uma gravação MAIS NOVA (versão acima da deste recibo).
P -q -c "UPDATE public.omie_ordens_servico SET omie_numero_os='NOVO', recibo_versao = 999 WHERE order_id='$O1'" >/dev/null
eq "G6 carimbo mais novo no espelho: a gravação velha não regride número nem total" \
  "$(campo "$(gravar "$O1" "$R1")" atualizou)/$(val "SELECT omie_numero_os FROM public.omie_ordens_servico WHERE order_id='$O1'")/$(val "SELECT total FROM public.orders WHERE id='$O1'")" "false/NOVO/99"
# seq mais novo com versão menor também vence a gravação velha (o carimbo é o PAR, não só a versão).
P -q -c "UPDATE public.omie_ordens_servico SET recibo_seq = 2, recibo_versao = 1 WHERE order_id='$O1'" >/dev/null
eq "G6b carimbo (seq 2, versao 1) > recibo (seq 1, versao ≥1): continua sem regredir" \
  "$(campo "$(gravar "$O1" "$R1")" atualizou)/$(val "SELECT omie_numero_os FROM public.omie_ordens_servico WHERE order_id='$O1'")" "false/NOVO"
P -q -c "UPDATE public.omie_ordens_servico SET recibo_seq = 0, recibo_versao = 0 WHERE order_id='$O1'" >/dev/null
eq "G6c carimbo mais velho: avança o número, mas o total REAJUSTADO no app (99 ≠ o que o recibo gravou) fica" \
  "$(campo "$(gravar "$O1" "$R1")" atualizou)/$(val "SELECT omie_numero_os FROM public.omie_ordens_servico WHERE order_id='$O1'")/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$O1'")" "true/N9001/99"
# Sem reajuste (o total de orders é o que o recibo gravou por último), o recibo mais novo reescreve.
P -q -c "UPDATE public.omie_ordens_servico SET recibo_seq = 0, recibo_versao = 0, recibo_total = 99 WHERE order_id='$O1'" >/dev/null
eq "G6d total ainda é o do recibo (sem reajuste): a versão nova reescreve total e subtotal" \
  "$(campo "$(gravar "$O1" "$R1")" reescreveu_total)/$(val "SELECT trim_scale(total) || '/' || trim_scale(subtotal) FROM public.orders WHERE id='$O1'")/$(val "SELECT trim_scale(recibo_total) FROM public.omie_ordens_servico WHERE order_id='$O1'")" "true/30/30/30"
read -r O2 R2 <<<"$(os_confirmada cmd-g7-0001 9002)"
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$O2', '7777', 7777)" >/dev/null
eq "G7 espelho de OUTRO PID → 23514 + marca, nada gravado em orders" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$O2','$R2','$PED'::jsonb)" 23514 GRAVAR_LOCAL_OS_OUTRO_PID)/$(val "SELECT count(*) FROM public.orders WHERE id='$O2'")" "ok/0"
read -r O3 R3 <<<"$(os_confirmada cmd-g8-0001 9003)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$O3', '$T9', 'padrao', 'retirada')" >/dev/null
eq "G8 orders de OUTRO cliente → 23514 + marca (e o espelho criado na mesma transação volta)" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$O3','$R3','$PED'::jsonb)" 23514 GRAVAR_LOCAL_OS_OUTRO_CLIENTE)/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O3'")" "ok/0"
eq "G9 recibo de outra OS → 22023 + marca" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$O2','$R1','$PED'::jsonb)" 22023 GRAVAR_LOCAL_OS_OUTRA_OS)" "ok"
R_AB="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-g10-0001')")" rascunho_id)"
REC_AB="$(campo "$(val "$SV SELECT public.preparar_envio('$R_AB','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
eq "G10 recibo sem OS vinculada (aberta) → 55000 + marca" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$R_AB','$REC_AB','$PED'::jsonb)" 55000 GRAVAR_LOCAL_OS_SEM_VINCULO)" "ok"
# 1ª adoção (Codex r3 #4): `orders` e espelho do LEGADO já existem (o admin reajustou o total para 77) e o recibo
# adota a mesma OS — carimba o espelho, mas não reescreve o total.
read -r O11 R11 <<<"$(os_confirmada cmd-g11-0001 9011)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option, total, subtotal) VALUES ('$O11', '$T', 'padrao', 'retirada', 77, 77);
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$O11', '9011', 9011)" >/dev/null
G11="$(gravar "$O11" "$R11")"
eq "G11 1ª adoção sobre espelho legado SEM carimbo: carimba, mas o total reajustado (77) fica" \
  "$(campo "$G11" adotou)/$(val "SELECT (recibo_seq IS NOT NULL) || '/' || omie_numero_os FROM public.omie_ordens_servico WHERE order_id='$O11'")/$(val "SELECT trim_scale(total) || '/' || trim_scale(subtotal) FROM public.orders WHERE id='$O11'")" \
  "true/true/N9011/77/77"
# Codex r4 #4: depois da adoção, a 2ª leitura do mesmo recibo sobe a versão — o total do app continua (77).
P -q -c "UPDATE public.omie_ordens_servico SET recibo_versao = 0 WHERE order_id='$O11'" >/dev/null
eq "G12 versão nova depois da adoção: avança o carimbo e o total adotado (77) continua" \
  "$(campo "$(gravar "$O11" "$R11")" atualizou)/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$O11'")" "true/77"
read -r O12 R12 <<<"$(os_confirmada cmd-g11b-0001 9013)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option, total, subtotal) VALUES ('$O12', '$T', 'padrao', 'retirada', 55, 55)" >/dev/null
eq "G11b orders legado SEM espelho: o espelho nasce carimbado e o total do app (55) fica" \
  "$(campo "$(gravar "$O12" "$R12")" adotou)/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O12' AND recibo_seq IS NOT NULL")/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$O12'")" \
  "true/1/55"

echo "── X: registrar_exclusao_os ──"
eq "X1 o GATE barra JWT authenticated mesmo com EXECUTE (42501 + marca)" "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.registrar_exclusao_os('$O1', teste.prova('$O1'))" 42501 REGISTRAR_EXCLUSAO_OS_ACESSO)" "ok"
eq "X2 pedido sem recibo → P0002 + marca" "$(recusa "$SS PERFORM public.registrar_exclusao_os('00000000-0000-0000-0000-00000000e0f2', teste.prova('00000000-0000-0000-0000-00000000e0f2'))" P0002 REGISTRAR_EXCLUSAO_OS_SEM_RECIBO)" "ok"
X3A="$(val "$SS SELECT public.registrar_exclusao_os('$O1', teste.prova('$O1'))")"; X3B="$(val "$SS SELECT public.registrar_exclusao_os('$O1', teste.prova('$O1'))")"
eq "X3 lápide com o PID do recibo; repetir é idempotente" \
  "$(campo "$X3A" omie_codigo_os)/$(campo "$X3B" omie_codigo_os)/$(val "SELECT count(*) || '/' || omie_codigo_os FROM public.afiacao_os_exclusao WHERE order_id='$O1' GROUP BY omie_codigo_os")" "9001/9001/1/9001"
P -q -c "DELETE FROM public.omie_ordens_servico WHERE order_id='$O1'; DELETE FROM public.orders WHERE id='$O1';" >/dev/null 2>&1 || true
eq "X4 depois da lápide, gravar recusa (55000 + marca) e nada ressuscita" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$O1','$R1','$PED'::jsonb)" 55000 GRAVAR_LOCAL_OS_EXCLUIDA)/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O1'")/$(val "SELECT count(*) FROM public.orders WHERE id='$O1'")" "ok/0/0"
eq "X6 aba LEGADA (INSERT direto, fora da RPC) depois da lápide → 55000 + marca do trigger, em orders e no espelho" \
  "$(recusa "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$O1', '$T', 'padrao', 'retirada') ON CONFLICT (id) DO NOTHING" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$O1', 'N9001', 9001) ON CONFLICT (order_id) DO NOTHING" 55000 OS_RECIBO_EXCLUIDA)" "ok/ok"
# X7 (Codex r2 P1): despacho ABERTO e recente = IncluirOS possivelmente em voo → a lápide recusa; aberto há mais de
# 10 min (edge morta) não prende a exclusão.
R_X7="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-x7-0001')")" rascunho_id)"
REC_X7="$(campo "$(val "$SV SELECT public.preparar_envio('$R_X7','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
val "$SS SELECT public.registrar_despacho('$REC_X7')" >/dev/null
# A reserva fora da janela de 5 min (desde o r5 qualquer aquisição recente já é EM_VOO): isola a camada do despacho.
P -q -c "SET session_replication_role = replica; UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_X7'" >/dev/null
X7A="$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_X7', teste.prova('$R_X7'))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_X7'")"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '11 minutes' WHERE recibo_id='$REC_X7';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_X7'" >/dev/null
eq "X7 envio em voo recusa a lápide (55000 + marca, sem lápide); despacho velho (edge morta) não prende" \
  "$X7A/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_X7', teste.prova('$R_X7'))")" order_id)" "ok/0/$R_X7"
eq "X8 depois da lápide, registrar_despacho recusa (trigger: 55000 + marca) — nenhum IncluirOS novo sai" \
  "$(recusa "$SS PERFORM public.registrar_despacho('$REC_X7')" 55000 OS_RECIBO_EXCLUIDA)/$(val "SELECT count(*) FROM public.pedido_recibo_despacho WHERE recibo_id='$REC_X7'")" "ok/1"

echo "── L: registrar_exclusao_os_legado ──"
R_L="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-l1-0001')")" rascunho_id)"
eq "L1 pedido sem recibo: grava a lápide (o pedido legado vai sair)" \
  "$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$R_L', teste.prova('$R_L'))")" gravada)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_L'")" "true/1"
eq "L2 depois da lápide do legado, preparar_envio não cria recibo (trigger: 55000 + marca) nem reserva" \
  "$(recusa "$SV PERFORM public.preparar_envio('$R_L','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" 55000 OS_RECIBO_EXCLUIDA)/$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE os_order_id='$R_L'")/$(val "SELECT count(*) FROM public.afiacao_os_envio WHERE order_id='$R_L'")" "ok/0/0"
eq "L3 pedido que JÁ tem recibo → 55000 + marca, sem lápide (a exclusão relê pelo ramo do recibo)" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$O2', teste.prova('$O2'))" 55000 REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$O2'")" "ok/0"
eq "L4 o GATE barra JWT authenticated mesmo com EXECUTE (42501 + marca)" \
  "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.registrar_exclusao_os_legado(gen_random_uuid(), '{\"ausentes\":[],\"chaves\":[]}'::jsonb)" 42501 REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO)" "ok"

echo "── S: duas conexões com barreira ──"
# S1 (#3): delete_order (lápide + apagar o local) segura os locks; o reenvio terminal chega no meio e ESPERA. Ao
# soltar, o reenvio vê a lápide e recusa — o pedido NÃO ressuscita.
read -r O6 R6 <<<"$(os_confirmada cmd-s1-0001 9006)"
gravar "$O6" "$R6" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s1_exclusao'; $SSG BEGIN; SELECT public.registrar_exclusao_os('$O6', teste.prova('$O6'));
     DELETE FROM public.omie_ordens_servico WHERE order_id='$O6'; DELETE FROM public.orders WHERE id='$O6';
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s1a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s1_exclusao; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s1_reenvio'; $SSG SELECT public.gravar_local_os_recibo('$O6','$R6','$PED'::jsonb)" > "$TMP/s1b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s1_reenvio && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S1B="$(grep -Eo 'GRAVAR_LOCAL_OS_[A-Z_]+' "$TMP/s1b.out" | head -1 || true)"
eq "S1 exclusão × reenvio: o reenvio ESPEROU, recusou pela lápide e o pedido não ressuscitou" \
  "$BAR/${S1B:-sem_recusa}/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O6'")/$(val "SELECT count(*) FROM public.orders WHERE id='$O6'")" \
  "ok/GRAVAR_LOCAL_OS_EXCLUIDA/0/0"
# S2: duas gravações da MESMA OS ao mesmo tempo — a 2ª espera e vê o que a 1ª gravou (1 espelho, 1 orders).
read -r O7 R7 <<<"$(os_confirmada cmd-s2-0001 9007)"
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s2_a'; $SSG BEGIN; SELECT public.gravar_local_os_recibo('$O7','$R7','$PED'::jsonb); SELECT pg_sleep(1.5); COMMIT;" \
    > "$TMP/s2a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s2_a; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s2_b'; $SSG SELECT public.gravar_local_os_recibo('$O7','$R7','$PED'::jsonb)" > "$TMP/s2b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s2_b && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S2B="$(campo "$(grep -E '^\{' "$TMP/s2b.out" | head -1 || true)" atualizou)"
eq "S2 gravar × gravar: a 2ª ESPEROU, não atualizou nada, 1 espelho e 1 orders" \
  "$BAR/$S2B/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O7'")/$(val "SELECT count(*) FROM public.orders WHERE id='$O7'")" "ok/false/1/1"

# S3 (Codex pós-migration #5): aba LEGADA (upsert direto de orders, fora da RPC) chega no meio da exclusão e ESPERA
# o lock da reserva no trigger; ao soltar, vê a lápide e recusa — sem ressurreição pelo caminho antigo.
read -r O8 R8 <<<"$(os_confirmada cmd-s3-0001 9008)"
gravar "$O8" "$R8" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s3_exclusao'; $SSG BEGIN; SELECT public.registrar_exclusao_os('$O8', teste.prova('$O8'));
     DELETE FROM public.omie_ordens_servico WHERE order_id='$O8'; DELETE FROM public.orders WHERE id='$O8';
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s3a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s3_exclusao; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s3_legado'; INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$O8', '$T', 'padrao', 'retirada') ON CONFLICT (id) DO NOTHING" > "$TMP/s3b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s3_legado && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S3B="$(grep -Eo 'OS_RECIBO_EXCLUIDA' "$TMP/s3b.out" | head -1 || true)"
eq "S3 exclusão × aba legada: o INSERT direto ESPEROU, recusou pela lápide e o pedido não ressuscitou" \
  "$BAR/${S3B:-sem_recusa}/$(val "SELECT count(*) FROM public.orders WHERE id='$O8'")" "ok/OS_RECIBO_EXCLUIDA/0"

# S4: a aba que ADOTA a reserva (preparar_envio) segura o advisory do rascunho; a lápide legada chega no meio e
# ESPERA. Ao soltar, vê o recibo e recusa — sem lápide errada, e a exclusão relê pelo ramo do recibo.
R_S4="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-s4-0001')")" rascunho_id)"
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s4_adocao'; $SV BEGIN; SELECT public.preparar_envio('$R_S4','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL);
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s4a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s4_adocao; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s4_legado'; $SSG SELECT public.registrar_exclusao_os_legado('$R_S4', teste.prova('$R_S4'))" > "$TMP/s4b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s4_legado && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S4B="$(grep -Eo 'REGISTRAR_EXCLUSAO_OS_LEGADO_[A-Z_]+' "$TMP/s4b.out" | head -1 || true)"
eq "S4 adoção × lápide legada: a lápide ESPEROU, recusou pelo recibo e não gravou lápide" \
  "$BAR/${S4B:-sem_recusa}/$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE os_order_id='$R_S4'")/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_S4'")" \
  "ok/REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO/1/0"

echo "── V: confirmar_recibo_na_versao ──"
L_ORCAR='[{"codigo":501,"quantidade":2,"unitario":10.121},{"descricao":"Faca especial","quantidade":1}]'
ERP_ORCAR='[{"codigo":501,"quantidade":2,"unitario":10.121},{"descricao":"Faca especial","quantidade":1,"unitario":0}]'
R_V="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-v-0001')")" rascunho_id)"
REC_V="$(campo "$(val "$SV SELECT public.preparar_envio('$R_V','afiacao',ARRAY['afiacao'],'$L_ORCAR'::jsonb,NULL)")" recibo_id)"
DSP_V="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_V')")" despacho_id)"
val "$SS SELECT public.confirmar_recibo('$REC_V','$DSP_V',9010,'N9010',20.24,'$ERP_ORCAR'::jsonb,'{}','criado')" >/dev/null
VV="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$REC_V'")"
conf_v() { # $1 versão esperada $2 valor lido
  echo "$SS SELECT public.confirmar_recibo_na_versao('$REC_V','$DSP_V',9010,'N9010',$2,'$ERP_ORCAR'::jsonb,'{}','duplicidade',NULL,NULL,$1)"; }
eq "V0 seed: OS a orçar pendente (despachada) com PID" "$(val "SELECT estado || '/' || erp_id FROM public.pedido_recibo_conta WHERE id='$REC_V'")" "despachada/9010"
eq "V1 leitura feita numa versão VELHA de recibo pendente → 55000 + marca, recibo intacto (valor e versão)" \
  "$(recusa "$SS PERFORM public.confirmar_recibo_na_versao('$REC_V','$DSP_V',9010,'N9010',40,'$ERP_ORCAR'::jsonb,'{}','duplicidade',NULL,NULL,$((VV-1)))" 55000 CONFIRMAR_RECIBO_VERSAO_MUDOU)/$(val "SELECT trim_scale(valor_observado) || '/' || versao FROM public.pedido_recibo_conta WHERE id='$REC_V'")" \
  "ok/20.24/$VV"
V2="$(val "$(conf_v "$VV" 80)")"
eq "V2 versão certa → delega ao confirmar_recibo (pendente com o valor lido, versão +1)" \
  "$(campo "$V2" estado)/$(val "SELECT trim_scale(valor_observado) || '/' || versao FROM public.pedido_recibo_conta WHERE id='$REC_V'")" "despachada/80/$((VV+1))"
DSP7="$(val "SELECT id FROM public.pedido_recibo_despacho WHERE recibo_id='$R7' ORDER BY despachado_em DESC LIMIT 1")"
V3="$(val "$SS SELECT public.confirmar_recibo_na_versao('$R7','$DSP7',9007,'N9007',30,'$OS1'::jsonb,'{}','duplicidade',NULL,NULL,-5)")"
eq "V3 recibo TERMINAL com versão velha: delega (a reentrada é do confirmar_recibo), não recusa" "$(campo "$V3" estado)" "confirmada"
eq "V4 o GATE barra JWT authenticated mesmo com EXECUTE (42501 + marca)" \
  "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.confirmar_recibo_na_versao('$REC_V','$DSP_V',9010,'N9010',1,'[]','{}','criado',NULL,NULL,1)" 42501 CONFIRMAR_RECIBO_NA_VERSAO_ACESSO)" "ok"

# S5 (Codex r3 P1): quem segura o advisory do rascunho e depois pede a reserva (o preparar_envio) contra a
# confirmação na versão: o wrapper pega o advisory PRIMEIRO e espera — sem 40P01.
VS5="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$REC_V'")"
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -tA -q -c \
    "SET application_name='s5_preparo'; BEGIN; SELECT pg_advisory_xact_lock(hashtextextended('rascunho:$R_V', 0));
     SELECT pg_sleep(1.5); SELECT 1 FROM public.afiacao_os_envio WHERE order_id='$R_V' FOR UPDATE; COMMIT;" > "$TMP/s5a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s5_preparo; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v VERBOSITY=verbose -tA -q -c \
      "SET application_name='s5_confirma'; $(conf_v "$VS5" 80)" > "$TMP/s5b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s5_confirma && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S5D="$(cat "$TMP/s5a.out" "$TMP/s5b.out" | grep -Eo '40P01' | head -1 || true)"   # SQLSTATE: igual em C e pt_BR
eq "S5 preparo (advisory → reserva) × confirmação na versão: a confirmação ESPEROU, sem deadlock, e confirmou" \
  "$BAR/${S5D:-sem_deadlock}/$(campo "$(grep -E '^\{' "$TMP/s5b.out" | head -1 || true)" estado)" "ok/sem_deadlock/despachada"
# V5 (Codex r3 P1 #2): reconfirmação que releu a OS viva ANTES de o operador excluí-la no Omie chega DEPOIS da lápide —
# não marca o recibo `confirmada` (nem encerra o rascunho).
R_V5="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-v5-0001')")" rascunho_id)"
REC_V5="$(campo "$(val "$SV SELECT public.preparar_envio('$R_V5','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)")" recibo_id)"
DSP_V5="$(campo "$(val "$SS SELECT public.registrar_despacho('$REC_V5')")" despacho_id)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '11 minutes' WHERE id='$DSP_V5';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_V5'" >/dev/null
VV5="$(val "SELECT versao FROM public.pedido_recibo_conta WHERE id='$REC_V5'")"
V5L="$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_V5', teste.prova('$R_V5'))")" order_id)"
eq "V5 lápide gravada: a confirmação na versão recusa (55000 + marca) e o recibo não vira confirmada" \
  "$V5L/$(recusa "$SS PERFORM public.confirmar_recibo_na_versao('$REC_V5','$DSP_V5',9501,'N9501',30,'$OS1'::jsonb,'{}','criado',NULL,NULL,$VV5)" 55000 OS_RECIBO_EXCLUIDA)/$(val "SELECT estado FROM public.pedido_recibo_conta WHERE id='$REC_V5'")" \
  "$R_V5/ok/despachada"

echo "── P: lápide do recibo com a PROVA (A3/B1) ──"
# P1: a prova viu o recibo SEM despacho; outra aba despacha e o IncluirOS termina sem PID (erro de transporte) antes da
# lápide — a consulta da chave não cobriu esse despacho. Recusa; a prova nova (relida) grava.
R_P1="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p1-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P1','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
P1_PROVA="$(val "SELECT teste.prova('$R_P1')")"
D_P1="$(campo "$(val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P1'))")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_P1', 'erro_transporte')" >/dev/null
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '12 minutes', concluido_em = now() - interval '11 minutes' WHERE id='$D_P1';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P1'" >/dev/null
eq "P1 despacho novo DEPOIS da prova → 40001 + marca, sem lápide; a prova relida grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P1', '$P1_PROVA'::jsonb)" 40001 REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P1'")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P1', teste.prova('$R_P1'))")" order_id)" \
  "ok/0/$R_P1"
# P2: o recibo tem PID e a prova não o provou ausente (a OS segue no Omie até prova em contrário).
read -r O_P2 _ <<<"$(os_confirmada cmd-p2-0001 9201)"
eq "P2 PID do recibo fora dos ausentes provados → 40001 + marca, sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_P2', jsonb_set(teste.prova('$O_P2'), '{ausentes}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$O_P2'")" "ok/0"
read -r O_P2B _ <<<"$(os_confirmada cmd-p2b-0001 9202)"
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$O_P2B', '7779', 7779)" >/dev/null
eq "P2b PID do ESPELHO (≠ recibo) não provado → 40001 + marca, sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_P2B', jsonb_set(teste.prova('$O_P2B'), '{ausentes}', '[9202]'))" 40001 REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$O_P2B'")" "ok/0"
eq "P3a prova com ausentes ilegível → 22023 + marca" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_P2', jsonb_set(teste.prova('$O_P2'), '{ausentes}', '[\"x\"]'))" 22023 REGISTRAR_EXCLUSAO_OS_PROVA)" "ok"
eq "P3b prova com despachos ilegível → 22023 + marca (nunca o cast estourando com outra SQLSTATE)" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_P2', jsonb_set(teste.prova('$O_P2'), '{recibos,0,despachos}', '\"x\"'))" 22023 REGISTRAR_EXCLUSAO_OS_PROVA)" "ok"
eq "P5 ligada, as assinaturas ANTIGAS (sem prova) recusam: recibo e legado (22023 + marca), sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_P2')" 22023 REGISTRAR_EXCLUSAO_OS_SEM_PROVA)/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado(gen_random_uuid())" 22023 REGISTRAR_EXCLUSAO_OS_LEGADO_SEM_PROVA)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$O_P2'")" "ok/ok/0"
# P1b (Codex r1 P0 #1): a prova viu o despacho ABERTO (contado) e velho; ele fecha como erro_transporte depois da
# consulta — a contagem não muda, a VERSÃO sobe. Recusa; a prova relida grava.
R_P1B="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p1b-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P1B','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
D_P1B="$(campo "$(val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P1B'))")" despacho_id)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '11 minutes' WHERE id='$D_P1B';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P1B'" >/dev/null
P1B_PROVA="$(val "SELECT teste.prova('$R_P1B')")"
val "$SS SELECT public.concluir_despacho('$D_P1B', 'erro_transporte')" >/dev/null
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET concluido_em = now() - interval '11 minutes' WHERE id='$D_P1B'" >/dev/null
eq "P1b despacho JÁ contado fecha depois da prova (versão sobe) → 40001 + marca, sem lápide; a prova relida grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P1B', '$P1B_PROVA'::jsonb)" 40001 REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P1B'")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P1B', teste.prova('$R_P1B'))")" order_id)" \
  "ok/0/$R_P1B"
# P6 (Codex r1 P0 #2): reserva SEM PID — a chave pode ter OS criada cujo PID nunca voltou. Sem a chave consultada, recusa.
R_P6="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p6-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P6','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
P -q -c "UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '6 minutes' WHERE order_id='$R_P6'" >/dev/null
eq "P6 reserva sem PID e chave NÃO consultada → 40001 + marca, sem lápide; com a chave consultada grava" \
  "$(val "SELECT count(*) FROM public.afiacao_os_envio WHERE order_id='$R_P6' AND omie_codigo_os IS NULL")/$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P6', jsonb_set(teste.prova('$R_P6'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P6'")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P6', teste.prova('$R_P6'))")" order_id)" \
  "1/ok/0/$R_P6"
# P7 (Codex r3 P0 #6): reserva sem PID adquirida há pouco FORA de um despacho do recibo — mesmo com a assinatura
# forjada 'recibo:' (o legado aceita o texto do chamador): um IncluirOS pode estar em voo. Recusa; fora da janela grava.
R_P7="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p7-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P7','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
P -q -c "UPDATE public.afiacao_os_envio SET assinatura = 'recibo:forjada', reservado_em = now() WHERE order_id='$R_P7'" >/dev/null
P7A="$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P7', teste.prova('$R_P7'))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P7'")"
P -q -c "UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '6 minutes' WHERE order_id='$R_P7'" >/dev/null
eq "P7 reserva adquirida há < 5 min sem despacho do recibo (assinatura 'recibo:' forjada) → 55000 + marca (em voo), sem lápide; fora da janela grava" \
  "$P7A/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P7', teste.prova('$R_P7'))")" order_id)" "ok/0/$R_P7"
# P8 (Codex r2 P0 #6): despacho fechado como erro_transporte há < 10 min = escrita indeterminada no Omie (a OS pode
# nascer depois da consulta da chave). Recusa EM_VOO; passada a janela, grava.
R_P8="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p8-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P8','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
D_P8="$(campo "$(val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P8'))")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_P8', 'erro_transporte')" >/dev/null
# A reserva fora da janela de 5 min: isola a camada do erro_transporte (r5 P0 #1 tornou a reserva recente EM_VOO por si).
P -q -c "SET session_replication_role = replica; UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P8'" >/dev/null
P8A="$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P8', teste.prova('$R_P8'))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P8'")"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '12 minutes', concluido_em = now() - interval '11 minutes' WHERE id='$D_P8';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P8'" >/dev/null
eq "P8 erro_transporte há < 10 min → 55000 + marca (escrita indeterminada), sem lápide; fora da janela grava" \
  "$P8A/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P8', teste.prova('$R_P8'))")" order_id)" "ok/0/$R_P8"
# P7b (Codex r3 P0 #6): o recibo despachou há muito; DEPOIS o legado adquiriu a reserva — o despacho anterior não isenta.
R_P7B="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p7b-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P7B','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P7B'))" >/dev/null
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '11 minutes' WHERE recibo_id=(SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P7B')" >/dev/null
P -q -c "UPDATE public.afiacao_os_envio SET assinatura = 'legado#p7b', reservado_em = now() WHERE order_id='$R_P7B'" >/dev/null
P7BA="$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P7B', teste.prova('$R_P7B'))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P7B'")"
P -q -c "UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '6 minutes' WHERE order_id='$R_P7B'" >/dev/null
eq "P7b aquisição legada DEPOIS de um despacho antigo do recibo → 55000 + marca, sem lápide; fora da janela grava" \
  "$P7BA/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P7B', teste.prova('$R_P7B'))")" order_id)" "ok/0/$R_P7B"
# P7c (Codex r5 P0 #1): o despacho do recibo RENOVOU a reserva há < 5 min e fechou (recusado — fora da regra dos
# despachos). Uma aquisição legada anterior pode ainda aterrissar: o despacho não isenta. Fora da janela, grava.
R_P7C="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p7c-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P7C','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
D_P7C="$(campo "$(val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P7C'))")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_P7C', 'recusado')" >/dev/null
P7CA="$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P7C', teste.prova('$R_P7C'))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P7C'")"
P -q -c "SET session_replication_role = replica; UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P7C'" >/dev/null
eq "P7c reserva renovada pelo despacho do recibo há < 5 min → 55000 + marca, sem lápide; fora da janela grava (r5 P0 #1)" \
  "$P7CA/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P7C', teste.prova('$R_P7C'))")" order_id)" "ok/0/$R_P7C"
# P8b (Codex r3 P0 #3): a consulta COMEÇOU dentro da janela do erro_transporte (consultado_desde 2 min atrás, o despacho
# fechou há 11) — a janela venceu no relógio, não no início da consulta. Recusa; a prova que começa agora grava.
R_P8B="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-p8b-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_P8B','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
D_P8B="$(campo "$(val "$SS SELECT public.registrar_despacho((SELECT id FROM public.pedido_recibo_conta WHERE os_order_id='$R_P8B'))")" despacho_id)"
val "$SS SELECT public.concluir_despacho('$D_P8B', 'erro_transporte')" >/dev/null
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_despacho SET despachado_em = now() - interval '12 minutes', concluido_em = now() - interval '11 minutes' WHERE id='$D_P8B';
         UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$R_P8B'" >/dev/null
eq "P8b consulta iniciada dentro da janela do erro_transporte → 55000 + marca, sem lápide; a prova nova grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$R_P8B', jsonb_set(teste.prova('$R_P8B'), '{consultado_desde}', to_jsonb(now() - interval '2 minutes')))" 55000 REGISTRAR_EXCLUSAO_OS_EM_VOO)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$R_P8B'")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os('$R_P8B', teste.prova('$R_P8B'))")" order_id)" \
  "ok/0/$R_P8B"
# P9: consultado_desde vencido (> 10 min) ou no futuro = não é desta tentativa (40001); 'now' (timestamptz válido) é
# ilegível (22023) — só o ISO do exclusao_os_modo vale.
P9O=00000000-0000-0000-0000-00000000e201
eq "P9 consultado_desde vencido e futuro → 40001 + marca; 'now' → 22023 + marca; nada gravado; a prova fresca grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$P9O', jsonb_set(teste.prova('$P9O'), '{consultado_desde}', to_jsonb(now() - interval '11 minutes')))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$P9O', jsonb_set(teste.prova('$P9O'), '{consultado_desde}', to_jsonb(now() + interval '1 minute')))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$P9O', jsonb_set(teste.prova('$P9O'), '{consultado_desde}', '\"now\"'))" 22023 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$P9O'")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$P9O', teste.prova('$P9O'))")" gravada)" \
  "ok/ok/ok/0/true"

echo "── Q: lápide do legado com a PROVA (A3/B2) ──"
QO1=00000000-0000-0000-0000-00000000e101
QO2=00000000-0000-0000-0000-00000000e102
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO1', '$T', 'padrao', 'retirada'), ('$QO2', '$T', 'padrao', 'retirada');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO1', '8801', 8801);
         INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, omie_codigo_os, omie_numero_os, desfecho, confirmado_em, reservado_em)
         VALUES ('$QO2', 'leg-q2', 3001, 8802, 'L8802', 'incluida', now(), now() - interval '12 minutes');" >/dev/null
cnt() { val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$1'"; }
eq "Q1 PID do espelho NÃO provado ausente → 40001 + marca, sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO1', jsonb_set(teste.prova('$QO1'), '{ausentes}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO1")" "ok/0"
eq "Q2 PID só na RESERVA (sem espelho) não provado (outro PID provado não basta) → 40001 + marca, sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO2', jsonb_set(teste.prova('$QO2'), '{ausentes}', '[8899]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO2")" "ok/0"
# Q13 (Codex r4 P0 #1): a chave entra MESMO com PID — o PID ausente não prova nada sobre a OS que um reenvio criou sob
# a mesma chave. Reserva com PID e espelho com PID: sem a chave provada, recusa.
QO17=00000000-0000-0000-0000-00000000e117
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, payload_enviado)
         VALUES ('$QO17', 'L8817', 8817, '{\"Cabecalho\":{\"cCodIntOS\":\"leg-q17\"}}'::jsonb);" >/dev/null
eq "Q13 PID provado mas a CHAVE da reserva/do espelho não → 40001 + marca, sem lápide (r4 P0 #1)" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO2', jsonb_set(teste.prova('$QO2'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO2")/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO17', jsonb_set(teste.prova('$QO17'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO17")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO17', teste.prova('$QO17'))")" gravada)" \
  "ok/0/ok/0/true"
# Q14 (Codex r5 P0 #4): o legado sem reserva gravava a CHAVE em omie_numero_os e o update_order antigo trocava o payload
# por um AlterarOS sem chave. Número não numérico = chave a provar, mesmo com PID; número só de dígitos não é chave.
QO20=00000000-0000-0000-0000-00000000e120
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, payload_enviado)
         VALUES ('$QO20', 'OS_e120_1700000000000', 8820, '{\"Cabecalho\":{\"nCodOS\":8820}}'::jsonb);" >/dev/null
eq "Q14 chave em omie_numero_os (payload sem chave): sem a chave provada → 40001 + marca, sem lápide; provada → grava (r5 P0 #4)" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO20', jsonb_set(teste.prova('$QO20'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO20")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO20', teste.prova('$QO20'))")" gravada)" \
  "ok/0/true"
# Q12 (Codex r4 P0 #3): reserva COM PID adquirida há < 5 min — um 2º IncluirOS legado autorizado antes de o 1º gravar
# o PID ainda pode aterrissar: recusa (EM_VOO) mesmo com o PID e a chave provados; fora da janela, grava.
QO19=00000000-0000-0000-0000-00000000e119
P -q -c "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, omie_codigo_os, omie_numero_os, assinatura, desfecho, confirmado_em, reservado_em)
         VALUES ('$QO19', 'leg-q16', 3001, 8816, 'L8816', 'legado#q16', 'incluida', now(), now() - interval '2 minutes');" >/dev/null
Q12A="$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO19', teste.prova('$QO19'))" 55000 REGISTRAR_EXCLUSAO_OS_LEGADO_EM_VOO)/$(cnt "$QO19")"
P -q -c "UPDATE public.afiacao_os_envio SET reservado_em = now() - interval '12 minutes' WHERE order_id='$QO19'" >/dev/null
eq "Q12 reserva COM PID adquirida há 2 min → 55000 + marca, sem lápide; envelhecida, grava (r4 P0 #3)" \
  "$Q12A/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO19', teste.prova('$QO19'))")" gravada)" "ok/0/true"
QO5=00000000-0000-0000-0000-00000000e105
P -q -c "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, assinatura, reservado_em)
         VALUES ('$QO5', 'leg-q5', 3001, 'legado#q5', now() - interval '10 minutes');" >/dev/null
eq "Q2b reserva SEM PID e a chave NÃO provada → 40001 + marca, sem lápide; com a chave provada grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO5', jsonb_set(teste.prova('$QO5'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO5")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO5', teste.prova('$QO5'))")" gravada)" \
  "ok/0/true"
eq "Q3 PID provado ausente → lápide com o PID do espelho" \
  "$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO1', teste.prova('$QO1'))")" gravada)/$(val "SELECT omie_codigo_os FROM public.afiacao_os_exclusao WHERE order_id='$QO1'")" "true/8801"
eq "Q4 prova ilegível (ausentes ou sem chaves) → 22023 + marca" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO2', jsonb_set(teste.prova('$QO2'), '{ausentes}', '\"8802\"'))" 22023 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA)/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO2', teste.prova('$QO2') - 'chaves')" 22023 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA)" "ok/ok"
# Q0b: com a lápide, a reserva não é adquirida nem criada — o legado não começa um IncluirOS sobre um pedido que saiu;
# gravar o PID de uma inclusão que já estava em voo passa.
QO6=00000000-0000-0000-0000-00000000e106
QO7=00000000-0000-0000-0000-00000000e107
P -q -c "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, assinatura, reservado_em)
         VALUES ('$QO6', 'leg-q6', 3001, 'legado#q6', now() - interval '10 minutes');" >/dev/null
val "$SS SELECT public.registrar_exclusao_os_legado('$QO6', teste.prova('$QO6'))" >/dev/null
val "$SS SELECT public.registrar_exclusao_os_legado('$QO7', teste.prova('$QO7'))" >/dev/null
eq "Q0b lápide: adquirir (reservado_em/chave) e criar reserva recusam (55000 + marca); gravar só o PID passa" \
  "$(recusa "UPDATE public.afiacao_os_envio SET reservado_em = now() WHERE order_id='$QO6'" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "UPDATE public.afiacao_os_envio SET chave_integracao = 'leg-q6b' WHERE order_id='$QO6'" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente) VALUES ('$QO7', 'leg-q7', 3001)" 55000 OS_RECIBO_EXCLUIDA)/$(val "UPDATE public.afiacao_os_envio SET omie_codigo_os = 8806, omie_numero_os = 'L8806', desfecho = 'incluida', confirmado_em = now() WHERE order_id='$QO6'; SELECT omie_codigo_os FROM public.afiacao_os_envio WHERE order_id='$QO6'")" \
  "ok/ok/ok/8806"
QO8=00000000-0000-0000-0000-00000000e108
P -q -c "INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, assinatura, reservado_em)
         VALUES ('$QO8', 'leg-q8', 3001, 'legado#q8', now());" >/dev/null
eq "Q5 reserva legada adquirida agora (IncluirOS possivelmente em voo) → 55000 + marca, sem lápide" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO8', teste.prova('$QO8'))" 55000 REGISTRAR_EXCLUSAO_OS_LEGADO_EM_VOO)/$(cnt "$QO8")" "ok/0"
# Q10 (Codex r3 P0 #5): espelho com linha e PID NULO. Sem chave no payload = ninguém prova nada (55000); com a chave,
# ela tem de estar provada (40001 sem ela); provada, grava — e o espelho só sai depois.
QO15=00000000-0000-0000-0000-00000000e115
QO16=00000000-0000-0000-0000-00000000e116
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO15', '15', NULL);
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, payload_enviado)
         VALUES ('$QO16', 'sem-pid', NULL, '{\"Cabecalho\":{\"cCodIntOS\":\"leg-q16\"}}');" >/dev/null
eq "Q10 espelho sem PID: sem chave → 55000 + marca; chave do payload não provada → 40001 + marca; provada → grava" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO15', teste.prova('$QO15'))" 55000 REGISTRAR_EXCLUSAO_OS_LEGADO_SEM_CHAVE)/$(cnt "$QO15")/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$QO16', jsonb_set(teste.prova('$QO16'), '{chaves}', '[]'))" 40001 REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA_MUDOU)/$(cnt "$QO16")/$(campo "$(val "$SS SELECT public.registrar_exclusao_os_legado('$QO16', teste.prova('$QO16'))")" gravada)" \
  "ok/0/ok/0/true"
# Q8: desligada, a lápide do legado é no-op (o delete_order segue a main) — mas pedido COM recibo (rollback da flag)
# recusa antes de qualquer efeito no Omie.
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT false \$\$" >/dev/null
Q8R="$(val "$SS SELECT public.registrar_exclusao_os_legado('00000000-0000-0000-0000-00000000e112', NULL) ->> 'motivo'")/$(recusa "$SS PERFORM public.registrar_exclusao_os_legado('$O2', NULL)" 55000 REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO)"
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT true \$\$" >/dev/null
eq "Q8 desligada: sem recibo → desligado (no-op); com recibo (rollback) → 55000 + marca" "$Q8R" "desligado/ok"
eq "Q11 ligada: exclusao_os_modo devolve habilitado=true" "$(val "$SS SELECT public.exclusao_os_modo() ->> 'habilitado'")" "true"
# R1 (Codex r2 P0 #4 + r3 P1 #1): a lápide segura o advisory; a 1ª reserva do pedido nasce no meio — o INSERT NÃO
# espera (esperar o advisory segurando outra linha fecha ciclo): recusa na hora, e nenhum IncluirOS começa.
QO13=00000000-0000-0000-0000-00000000e113
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='r1_lapide'; $SSG BEGIN; SELECT public.registrar_exclusao_os_legado('$QO13', teste.prova('$QO13'));
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/r1a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo r1_lapide; then
  "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
    "SET application_name='r1_reserva'; INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente, assinatura) VALUES ('$QO13', 'leg-q13', 3001, 'legado#q13')" > "$TMP/r1b.out" 2>&1 || true
  BAR=ok
fi
wait "$PA" || true
R1B="$(grep -Eo 'OS_EXCLUSAO_EM_CURSO|OS_RECIBO_EXCLUIDA' "$TMP/r1b.out" | head -1 || true)"
eq "R1 lápide em curso × 1ª reserva: o INSERT recusou NA HORA (55000 + marca) e nenhuma reserva nasceu" \
  "$BAR/${R1B:-sem_recusa}/$(val "SELECT count(*) FROM public.afiacao_os_envio WHERE order_id='$QO13'")" "ok/OS_EXCLUSAO_EM_CURSO/0"
# R2 (Codex r3 P1 #1): o despacho segura a reserva e repete o INSERT ... ON CONFLICT; a lápide pegou o advisory e espera
# a reserva. O trigger não pede o advisory quando a linha já existe — sem 40P01, o despacho segue.
R_R2="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-r2-0001')")" rascunho_id)"
val "$SV SELECT public.preparar_envio('$R_R2','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL)" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -tA -q -c \
    "SET application_name='r2_despacho'; BEGIN; SELECT 1 FROM public.afiacao_os_envio WHERE order_id='$R_R2' FOR UPDATE; SELECT pg_sleep(1.5);
     INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, omie_codigo_cliente) VALUES ('$R_R2', 'x', 3001) ON CONFLICT (order_id) DO NOTHING;
     SELECT 'A_OK'; COMMIT;" > "$TMP/r2a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo r2_despacho; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v VERBOSITY=verbose -tA -q -c \
      "SET application_name='r2_lapide'; $SSG SELECT public.registrar_exclusao_os('$R_R2', teste.prova('$R_R2'))" > "$TMP/r2b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada r2_lapide && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
R2D="$(cat "$TMP/r2a.out" "$TMP/r2b.out" | grep -Eo '40P01' | head -1 || true)"
eq "R2 despacho (reserva → INSERT ON CONFLICT) × lápide (advisory → reserva): a lápide ESPEROU, sem 40P01, o despacho seguiu" \
  "$BAR/${R2D:-sem_deadlock}/$(grep -c '^A_OK$' "$TMP/r2a.out" || true)" "ok/sem_deadlock/1"

echo "── T: lápide recusa o INSERT mesmo sem recibo (A3/B3) ──"
P -q -c "DELETE FROM public.omie_ordens_servico WHERE order_id='$QO1'; DELETE FROM public.orders WHERE id='$QO1';" >/dev/null 2>&1 || true
eq "T1 depois da exclusão legada (lápide + deletes), a aba legada NÃO recria o pedido: orders e espelho recusam" \
  "$(recusa "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO1', '$T', 'padrao', 'retirada') ON CONFLICT (id) DO NOTHING" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO1', '8801', 8801)" 55000 OS_RECIBO_EXCLUIDA)/$(val "SELECT count(*) FROM public.orders WHERE id='$QO1'")" "ok/ok/0"
# S6: a exclusão legada segura o advisory (lápide em voo, ainda não commitada); a aba legada insere no meio, ESPERA e,
# ao soltar, vê a lápide e recusa.
QO3=00000000-0000-0000-0000-00000000e103
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s6_exclusao'; $SSG BEGIN; SELECT public.registrar_exclusao_os_legado('$QO3', teste.prova('$QO3'));
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s6a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s6_exclusao; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s6_legado'; INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO3', '$T', 'padrao', 'retirada')" > "$TMP/s6b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s6_legado && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S6B="$(grep -Eo 'OS_RECIBO_EXCLUIDA' "$TMP/s6b.out" | head -1 || true)"
eq "S6 lápide legada em curso × aba legada: o INSERT ESPEROU, recusou pela lápide e o pedido não nasceu" \
  "$BAR/${S6B:-sem_recusa}/$(val "SELECT count(*) FROM public.orders WHERE id='$QO3'")" "ok/OS_RECIBO_EXCLUIDA/0"

echo "── D: DELETE de pedido com recibo exige a lápide (A3/B6) ──"
read -r O_D1 R_D1 <<<"$(os_confirmada cmd-d1-0001 9301)"
gravar "$O_D1" "$R_D1" >/dev/null
eq "D1 pedido COM recibo e sem lápide: DELETE em orders e no espelho recusa (55000 + marca) e nada some" \
  "$(recusa "DELETE FROM public.orders WHERE id='$O_D1'" 55000 OS_RECIBO_SEM_LAPIDE)/$(recusa "DELETE FROM public.omie_ordens_servico WHERE order_id='$O_D1'" 55000 OS_RECIBO_SEM_LAPIDE)/$(val "SELECT count(*) FROM public.orders WHERE id='$O_D1'")/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$O_D1'")" "ok/ok/1/1"
QO4=00000000-0000-0000-0000-00000000e104
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO4', '$T', 'padrao', 'retirada')" >/dev/null
eq "D2 pedido SEM recibo (legado), ligado: o DELETE passa como sempre" \
  "$(val "DELETE FROM public.orders WHERE id='$QO4'; SELECT count(*) FROM public.orders WHERE id='$QO4'")" "0"
# D9 (Codex r4 P0 #6): ligada, o ESPELHO não sai sem lápide nem num pedido sem recibo — num pedido histórico ele é o
# único vínculo com a OS. Desligada, passa como na main.
QO18=00000000-0000-0000-0000-00000000e118
P -q -c "INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO18', '8818', 8818)" >/dev/null
D9A="$(recusa "DELETE FROM public.omie_ordens_servico WHERE order_id='$QO18'" 55000 OS_RECIBO_SEM_LAPIDE)/$(val "SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$QO18'")"
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT false \$\$" >/dev/null
D9B="$(val "DELETE FROM public.omie_ordens_servico WHERE order_id='$QO18'; SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$QO18'")"
P -q -c "CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado() RETURNS boolean LANGUAGE sql STABLE AS \$\$ SELECT true \$\$" >/dev/null
eq "D9 ligada: DELETE direto do espelho SEM recibo e sem lápide → 55000 + marca; desligada passa (r4 P0 #6)" "$D9A/$D9B" "ok/1/0"
# D10 (Codex r5 P0 #6): UPDATE que TROCA o id para o de um pedido excluído (lápide) = inserção sob a lápide — recusa,
# em orders e no espelho; UPDATE que não troca a identidade passa.
QO21=00000000-0000-0000-0000-00000000e121
QO22=00000000-0000-0000-0000-00000000e122
P -q -c "INSERT INTO public.afiacao_os_exclusao (order_id) VALUES ('$QO21');
         INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO22', '$T', 'padrao', 'retirada');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO22', '8822', 8822);" >/dev/null
eq "D10 troca de id para o de um pedido excluído → 55000 + marca (orders e espelho), nada muda; UPDATE sem troca passa (r5 P0 #6)" \
  "$(recusa "UPDATE public.orders SET id = '$QO21' WHERE id = '$QO22'" 55000 OS_RECIBO_EXCLUIDA)/$(recusa "UPDATE public.omie_ordens_servico SET order_id = '$QO21' WHERE order_id = '$QO22'" 55000 OS_RECIBO_EXCLUIDA)/$(val "SELECT count(*) FROM public.orders WHERE id = '$QO21'")/$(val "UPDATE public.orders SET delivery_option = 'entrega' WHERE id = '$QO22'; UPDATE public.omie_ordens_servico SET omie_numero_os = '8823' WHERE order_id = '$QO22'; SELECT delivery_option FROM public.orders WHERE id = '$QO22'")" \
  "ok/ok/0/entrega"
# CN1 (Codex r4 P0 #2): recibo confirmado a menos de 10 min do consultado_desde — a confirmação releu o PID antes do
# lock e pode ter vencido a corrida com a exclusão no Omie: recusa (55000 + marca), sem lápide.
read -r O_CN R_CN <<<"$(os_confirmada cmd-cn1-0001 9301)"
P -q -c "SET session_replication_role = replica; UPDATE public.pedido_recibo_conta SET confirmada_em = clock_timestamp() WHERE id='$R_CN'" >/dev/null
eq "CN1 recibo confirmado DURANTE a exclusão → 55000 + marca, sem lápide (r4 P0 #2)" \
  "$(recusa "$SS PERFORM public.registrar_exclusao_os('$O_CN', teste.prova('$O_CN'))" 55000 REGISTRAR_EXCLUSAO_OS_CONFIRMADA)/$(val "SELECT count(*) FROM public.afiacao_os_exclusao WHERE order_id='$O_CN'")" "ok/0"
# S7: a 1ª adoção habilitada (preparar_envio) está em voo sobre um pedido legado; a exclusão que recebeu o no-op antes
# da virada apaga o local no meio — o DELETE ESPERA o advisory e, ao soltar, vê o recibo sem lápide e recusa.
R_S7="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, 'cmd-s7-0001')")" rascunho_id)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$R_S7', '$T', 'padrao', 'retirada')" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='s7_adocao'; $SV BEGIN; SELECT public.preparar_envio('$R_S7','afiacao',ARRAY['afiacao'],'$OS1'::jsonb,NULL);
     SELECT pg_sleep(1.5); COMMIT;" > "$TMP/s7a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo s7_adocao; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='s7_delete'; DELETE FROM public.orders WHERE id='$R_S7'" > "$TMP/s7b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada s7_delete && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
S7B="$(grep -Eo 'OS_RECIBO_SEM_LAPIDE' "$TMP/s7b.out" | head -1 || true)"
eq "S7 adoção em voo × delete legado: o DELETE ESPEROU, recusou (recibo sem lápide) e o pedido ficou" \
  "$BAR/${S7B:-sem_recusa}/$(val "SELECT count(*) FROM public.pedido_recibo_conta WHERE os_order_id='$R_S7'")/$(val "SELECT count(*) FROM public.orders WHERE id='$R_S7'")" \
  "ok/OS_RECIBO_SEM_LAPIDE/1/1"

echo "── D: apagar_registro_local_os — uma transação (Codex r1 P0 #5 / P1 #1) ──"
read -r O_D3 R_D3 <<<"$(os_confirmada cmd-d3-0001 9303)"
gravar "$O_D3" "$R_D3" >/dev/null
P -q -c "INSERT INTO public.order_messages (order_id) VALUES ('$O_D3'); INSERT INTO public.order_reviews (order_id) VALUES ('$O_D3');
         INSERT INTO public.loyalty_points (order_id) VALUES ('$O_D3'); INSERT INTO public.sending_quality_logs (order_id) VALUES ('$O_D3');" >/dev/null
filhas() { val "SELECT (SELECT count(*) FROM public.omie_ordens_servico WHERE order_id='$1') || '/' || (SELECT count(*) FROM public.order_messages WHERE order_id='$1') || '/' || (SELECT count(*) FROM public.order_reviews WHERE order_id='$1') || '/' || (SELECT count(*) FROM public.loyalty_points WHERE order_id='$1') || '/' || (SELECT count(*) FROM public.sending_quality_logs WHERE order_id='$1') || '/' || (SELECT count(*) FROM public.orders WHERE id='$1')"; }
eq "D3 pedido com recibo SEM lápide → 55000 + marca e NADA sai (espelho, filhas e orders)" \
  "$(recusa "$SS PERFORM public.apagar_registro_local_os('$O_D3')" 55000 OS_RECIBO_SEM_LAPIDE)/$(filhas "$O_D3")" "ok/1/1/1/1/1/1"
val "$SS SELECT public.registrar_exclusao_os('$O_D3', teste.prova('$O_D3'))" >/dev/null
eq "D4 com a lápide: as 6 tabelas saem juntas (orders=1)" \
  "$(campo "$(val "$SS SELECT public.apagar_registro_local_os('$O_D3')")" orders)/$(filhas "$O_D3")" "1/0/0/0/0/0/0"
# D5: uma filha que a RPC não conhece (FK NO ACTION) faz o DELETE final de orders falhar — nada pode ter saído antes.
QO9=00000000-0000-0000-0000-00000000e109
P -q -c "CREATE TABLE teste.trava (order_id uuid REFERENCES public.orders(id));
         INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO9', '$T', 'padrao', 'retirada');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO9', '8809', 8809);
         INSERT INTO public.order_messages (order_id) VALUES ('$QO9'); INSERT INTO teste.trava VALUES ('$QO9');
         INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os) VALUES ('$QO9', 8809);" >/dev/null
eq "D5 falha no último DELETE (FK) → 23503 e NADA sai: o espelho e as filhas continuam (atômico)" \
  "$(val "$SS SELECT public.apagar_registro_local_os('$QO9')")/$(filhas "$QO9")" "ERRO:23503/1/1/0/0/0/1"
QO14=00000000-0000-0000-0000-00000000e114
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option) VALUES ('$QO14', '$T', 'padrao', 'retirada');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$QO14', '8814', 8814);" >/dev/null
eq "D8 ligada, pedido SEM recibo e sem lápide (a flag virou no meio da exclusão) → 55000 + marca e nada sai" \
  "$(recusa "$SS PERFORM public.apagar_registro_local_os('$QO14')" 55000 APAGAR_REGISTRO_LOCAL_OS_SEM_PROVA)/$(filhas "$QO14")" "ok/1/0/0/0/0/1"
eq "D7 o GATE barra JWT authenticated (42501 + marca)" \
  "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.apagar_registro_local_os(gen_random_uuid())" 42501 APAGAR_REGISTRO_LOCAL_OS_ACESSO)" "ok"

echo "── B: B4-pré — vínculo, dinheiro e troca de preço de OS de recibo (20261206140000) ──"
# A RLS da prod (staff FOR ALL no espelho; titular e staff UPDATE em orders) vira GRANT aqui: o harness não tem as
# policies, e o que se prova é que o TRIGGER segura mesmo com o privilégio de tabela concedido.
P -q -c "GRANT SELECT, INSERT, UPDATE ON public.orders, public.omie_ordens_servico TO authenticated, service_role" >/dev/null
ST="SET test.uid='$T'; SET test.role='authenticated'; SET ROLE authenticated;"
I30='[{"category":"faca","quantity":1,"omie_codigo_servico":501,"unitPrice":30,"desconto":0}]'
I40='[{"category":"faca","quantity":1,"omie_codigo_servico":501,"unitPrice":40,"desconto":0}]'
I50='[{"category":"faca","quantity":1,"omie_codigo_servico":501,"unitPrice":50,"desconto":0}]'
preparar() { val "$SS SELECT public.os_recibo_preparar_alteracao('$1', '$2'::jsonb, '$3'::jsonb, $4)"; }
resolver() { val "$SS SELECT public.os_recibo_resolver_alteracao('$1', '$2', ${3:-false})"; }
read -r OB RB <<<"$(os_confirmada cmd-b4p-0001 9101)"
gravar "$OB" "$RB" >/dev/null
eq "B0 seed: OS de recibo registrada (espelho carimbado, recibo_itens = itens do recibo, orders 30)" \
  "$(val "SELECT (recibo_id = '$RB') || '/' || (recibo_itens = '$I30'::jsonb) FROM public.omie_ordens_servico WHERE order_id='$OB'")/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OB'")" "true/true/30"

# ── B1 vínculo protegido ──
eq "B1 staff (policy FOR ALL) apaga o recibo_id → 42501 + marca; o vínculo fica" \
  "$(recusa "$SV UPDATE public.omie_ordens_servico SET recibo_id = NULL WHERE order_id='$OB'" 42501 OS_RECIBO_VINCULO_PROTEGIDO)/$(val "SELECT recibo_id = '$RB' FROM public.omie_ordens_servico WHERE order_id='$OB'")" "ok/t"
eq "B1b service_role DIRETA (sessão nova, GUC nunca definido) mexe no carimbo → 42501 + marca (fail-closed com NULL)" \
  "$(recusa "$SS UPDATE public.omie_ordens_servico SET recibo_seq = 0 WHERE order_id='$OB'" 42501 OS_RECIBO_VINCULO_PROTEGIDO)" "ok"
eq "B1c staff FORJANDO o GUC da RPC continua barrado (o papel de cliente decide)" \
  "$(recusa "$SV PERFORM set_config('afiacao.os_recibo_escrita', 'on', true); UPDATE public.omie_ordens_servico SET recibo_total = 1 WHERE order_id='$OB'" 42501 OS_RECIBO_VINCULO_PROTEGIDO)" "ok"
eq "B1d linha carimbada: trocar order_id ou o PID → 42501 + marca" \
  "$(recusa "$SV UPDATE public.omie_ordens_servico SET order_id = gen_random_uuid() WHERE order_id='$OB'" 42501 OS_RECIBO_VINCULO_PROTEGIDO)/$(recusa "$SV UPDATE public.omie_ordens_servico SET omie_codigo_os = 1 WHERE order_id='$OB'" 42501 OS_RECIBO_VINCULO_PROTEGIDO)" "ok/ok"
eq "B1e staff cria espelho JÁ carimbado (vínculo forjado) → 42501 + marca" \
  "$(recusa "$SV INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, recibo_id) VALUES (gen_random_uuid(), 'F', 1, '$RB')" 42501 OS_RECIBO_VINCULO_PROTEGIDO)" "ok"
eq "B1f o que a edge legada escreve no espelho carimbado (status/payload/resposta) segue passando" \
  "$(val "$SV UPDATE public.omie_ordens_servico SET status = 'atualizado', resposta_omie = '{\"x\":1}' WHERE order_id='$OB' RETURNING status")" "atualizado"
LB=00000000-0000-0000-0000-00000000b4f1
eq "B1g legado (espelho SEM recibo): staff insere e reescreve à vontade, como na main" \
  "$(val "$SV INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$LB', 'L', 5) RETURNING omie_codigo_os")/$(val "$SV UPDATE public.omie_ordens_servico SET omie_codigo_os = 6, order_id = '$LB' WHERE order_id='$LB' RETURNING omie_codigo_os")" "5/6"

# ── B2 dinheiro do pedido de recibo ──
eq "B2 titular (RLS 'update own') reescreve o unitário do próprio pedido de recibo → 42501 + marca" \
  "$(recusa "$ST UPDATE public.orders SET items = '$I50'::jsonb WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)/$(val "SELECT items = '$I30'::jsonb FROM public.orders WHERE id='$OB'")" "ok/t"
eq "B2b staff reescreve total, subtotal, taxa ou dono → 42501 + marca (cada coluna)" \
  "$(recusa "$SV UPDATE public.orders SET total = 1 WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)/$(recusa "$SV UPDATE public.orders SET subtotal = 1 WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)/$(recusa "$SV UPDATE public.orders SET delivery_fee = 1 WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)/$(recusa "$SV UPDATE public.orders SET user_id = '$T9' WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)" "ok/ok/ok/ok"
eq "B2c service_role DIRETA (edge fora da RPC) também não grava dinheiro do recibo" \
  "$(recusa "$SS UPDATE public.orders SET total = 1 WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)" "ok"
eq "B2d status segue livre (save de status do admin, aprovação do cliente)" \
  "$(val "$SV UPDATE public.orders SET status = 'em_triagem' WHERE id='$OB' RETURNING status")/$(val "$ST UPDATE public.orders SET status = 'aprovado' WHERE id='$OB' RETURNING status")" "em_triagem/aprovado"
LO3=00000000-0000-0000-0000-00000000b4f2
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option, total) VALUES ('$LO3', '$T', 'padrao', 'retirada', 10)" >/dev/null
eq "B2e legado (pedido SEM recibo): titular e staff reescrevem itens e total como na main" \
  "$(val "$ST UPDATE public.orders SET items = '$I50'::jsonb WHERE id='$LO3' RETURNING jsonb_array_length(items)")/$(val "$SV UPDATE public.orders SET total = 50, subtotal = 50 WHERE id='$LO3' RETURNING trim_scale(total)")" "1/50"
read -r OBI RBI <<<"$(os_confirmada cmd-b4p-ins1 9102)"
eq "B2f pedido que já tem recibo e ainda não existe no app: INSERT direto do staff → 42501 (só o registro local cria)" \
  "$(recusa "$SV INSERT INTO public.orders (id, user_id, service_type, delivery_option, total) VALUES ('$OBI', '$T', 'padrao', 'retirada', 1)" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)" "ok"
eq "B2g upsert legado ignoreDuplicates sobre pedido de recibo existente = no-op (sem erro, nada muda)" \
  "$(val "$SS INSERT INTO public.orders (id, user_id, service_type, delivery_option, total) VALUES ('$OB', '$T', 'padrao', 'retirada', 1) ON CONFLICT (id) DO NOTHING RETURNING id")/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OB'")" "/30"

# ── B3 troca de preço por intenção ──
eq "B3 preparar: o GATE barra JWT authenticated (42501 + marca); pedido sem recibo → P0002 + marca" \
  "$(recusa "SET LOCAL test.role='authenticated'; PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '$I40'::jsonb, 40)" 42501 ALTERACAO_ACESSO)/$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$LO3', '$I50'::jsonb, '$I40'::jsonb, 40)" P0002 ALTERACAO_SEM_RECIBO)" "ok/ok"
eq "B3a base que não é a do servidor (aba velha / orders.items reescrito) → 40001 + marca, nada preparado" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I50'::jsonb, '$I40'::jsonb, 40)" 40001 ALTERACAO_BASE_MUDOU)/$(val "SELECT count(*) FROM public.os_recibo_alteracao WHERE order_id='$OB'")" "ok/0"
eq "B3b itens que mudam além do preço (quantidade, desconto, serviço) → 22023 + marca" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":2,\"omie_codigo_servico\":501,\"unitPrice\":30,\"desconto\":0}]'::jsonb, 60)" 22023 ALTERACAO_ITENS)/$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":30,\"desconto\":5}]'::jsonb, 25)" 22023 ALTERACAO_ITENS)/$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":777,\"unitPrice\":30,\"desconto\":0}]'::jsonb, 30)" 22023 ALTERACAO_ITENS)" "ok/ok/ok"
eq "B3c preço ilegível, negativo ou em fração de centavo → 22023 + marca" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":\"40\",\"desconto\":0}]'::jsonb, 40)" 22023 ALTERACAO_ITENS)/$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":-1,\"desconto\":0}]'::jsonb, -1)" 22023 ALTERACAO_ITENS)/$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":40.005,\"desconto\":0}]'::jsonb, 40.01)" 22023 ALTERACAO_ITENS)" "ok/ok/ok"
eq "B3d total do chamador ≠ Σ valor_da_linha + taxa → 22023 + marca" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '$I40'::jsonb, 39.99)" 22023 ALTERACAO_TOTAL)" "ok"
A1="$(preparar "$OB" "$I30" "$I40" 40)"
A1ID="$(campo "$A1" alteracao_id)"
eq "B3e preparar grava a intenção (40) e NÃO toca orders (30 até o Omie aceitar)" \
  "$(campo "$A1" total)/$(val "SELECT estado FROM public.os_recibo_alteracao WHERE id='$A1ID'")/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OB'")" "40/preparada/30"
eq "B3f intenção pendente bloqueia a próxima troca (55000) e o registro local (55000)" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I30'::jsonb, '$I50'::jsonb, 50)" 55000 ALTERACAO_PENDENTE)/$(recusa "$SS PERFORM public.gravar_local_os_recibo('$OB','$RB','$PED'::jsonb)" 55000 GRAVAR_LOCAL_OS_ALTERACAO_PENDENTE)" "ok/ok"
eq "B3g reconciliação de OUTRA requisição com a intenção recente (< 15 min) → 55000 EM_VOO" \
  "$(recusa "$SS PERFORM public.os_recibo_resolver_alteracao('$A1ID', 'descartada', true)" 55000 ALTERACAO_EM_VOO)/$(val "SELECT estado FROM public.os_recibo_alteracao WHERE id='$A1ID'")" "ok/preparada"
eq "B3h resolver aplicada grava orders (itens e total 40) em escrita controlada; repetir é idempotente" \
  "$(campo "$(resolver "$A1ID" aplicada)" estado)/$(val "SELECT trim_scale(total) || '/' || trim_scale(subtotal) || '/' || (items = '$I40'::jsonb) FROM public.orders WHERE id='$OB'")/$(campo "$(resolver "$A1ID" aplicada)" repetida)" \
  "aplicada/40/40/true/true"
eq "B3i a intenção resolvida não muda de desfecho (55000) e a escrita controlada NÃO vaza da RPC" \
  "$(recusa "$SS PERFORM public.os_recibo_resolver_alteracao('$A1ID', 'descartada', false)" 55000 ALTERACAO_JA_RESOLVIDA)/$(recusa "$SS PERFORM public.os_recibo_resolver_alteracao((public.os_recibo_preparar_alteracao('$OB', '$I40'::jsonb, '$I50'::jsonb, 50) ->> 'alteracao_id')::uuid, 'aplicada', false); UPDATE public.orders SET total = 1 WHERE id='$OB'" 42501 OS_RECIBO_DINHEIRO_PROTEGIDO)" "ok/ok"
A2ID="$(campo "$(preparar "$OB" "$I40" "$I50" 50)" alteracao_id)"
eq "B3j descartada: orders fica com o preço vigente (40) e a próxima troca já pode ser preparada" \
  "$(campo "$(resolver "$A2ID" descartada)" estado)/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OB'")/$(campo "$(preparar "$OB" "$I40" "$I50" 50)" total)" "descartada/40/50"
A3ID="$(val "SELECT id FROM public.os_recibo_alteracao WHERE order_id='$OB' AND estado='preparada'")"
P -q -c "UPDATE public.os_recibo_alteracao SET criada_em = criada_em - interval '16 minutes' WHERE id='$A3ID'" >/dev/null
P -q -c "UPDATE public.orders SET items = '$I30'::jsonb WHERE id='$OB'" >/dev/null   # o dono (SQL Editor) mexeu nos itens
eq "B3k aplicar sobre itens que mudaram desde o preparar → 40001 + marca, intenção segue preparada" \
  "$(recusa "$SS PERFORM public.os_recibo_resolver_alteracao('$A3ID', 'aplicada', true)" 40001 ALTERACAO_BASE_MUDOU)/$(val "SELECT estado FROM public.os_recibo_alteracao WHERE id='$A3ID'")" "ok/preparada"
eq "B3l reconciliação depois da carência (16 min): descartada passa e fica marcada como reconciliada" \
  "$(campo "$(resolver "$A3ID" descartada true)" estado)/$(val "SELECT reconciliada FROM public.os_recibo_alteracao WHERE id='$A3ID'")" "descartada/t"
P -q -c "UPDATE public.orders SET items = '$I40'::jsonb, delivery_fee = 5.005 WHERE id='$OB'" >/dev/null
eq "B3m taxa do PRÓPRIO pedido entra arredondada (5.005 → 5.01): 50 + 5.01 = 55.01; outro total recusa" \
  "$(recusa "$SS PERFORM public.os_recibo_preparar_alteracao('$OB', '$I40'::jsonb, '$I50'::jsonb, 50)" 22023 ALTERACAO_TOTAL)/$(campo "$(preparar "$OB" "$I40" "$I50" 55.01)" subtotal)" "ok/50"
A4ID="$(val "SELECT id FROM public.os_recibo_alteracao WHERE order_id='$OB' AND estado='preparada'")"
resolver "$A4ID" descartada >/dev/null
P -q -c "UPDATE public.orders SET delivery_fee = 0 WHERE id='$OB'" >/dev/null

# ── B4 registro local: itens do recibo e ON CONFLICT controlado ──
eq "B4 itens que NÃO conferem com o recibo (unitário do chamador, sem desconto, outro serviço) → 22023 + marca" \
  "$(recusa "$SS PERFORM public.gravar_local_os_recibo('$OBI','$RBI','{\"items\":[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":99,\"desconto\":0}],\"delivery_option\":\"retirada\"}'::jsonb)" 22023 GRAVAR_LOCAL_OS_ITENS)/$(recusa "$SS PERFORM public.gravar_local_os_recibo('$OBI','$RBI','{\"items\":[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":501,\"unitPrice\":30}],\"delivery_option\":\"retirada\"}'::jsonb)" 22023 GRAVAR_LOCAL_OS_ITENS)/$(recusa "$SS PERFORM public.gravar_local_os_recibo('$OBI','$RBI','{\"items\":[{\"category\":\"faca\",\"quantity\":1,\"omie_codigo_servico\":502,\"unitPrice\":30,\"desconto\":0}],\"delivery_option\":\"retirada\"}'::jsonb)" 22023 GRAVAR_LOCAL_OS_ITENS)/$(val "SELECT count(*) FROM public.orders WHERE id='$OBI'")" "ok/ok/ok/0"
# Recibo com DESCONTO (2 × 15 − 1 = 29) para os casos de itens.
OSD='[{"codigo":502,"quantidade":2,"unitario":15,"desconto":1}]'
ID29='[{"category":"lixa","quantity":2,"omie_codigo_servico":502,"unitPrice":15,"desconto":1}]'
os_conf_d() {
  local r rec d
  r="$(campo "$(val "$SV SELECT public.abrir_ou_retomar_rascunho('$T', true, NULL, '$1')")" rascunho_id)"
  rec="$(campo "$(val "$SV SELECT public.preparar_envio('$r','afiacao',ARRAY['afiacao'],'$OSD'::jsonb,NULL)")" recibo_id)"
  d="$(campo "$(val "$SS SELECT public.registrar_despacho('$rec')")" despacho_id)"
  val "$SS SELECT public.confirmar_recibo('$rec','$d',$2,'N$2',29,'$OSD'::jsonb,'{}','criado')" >/dev/null
  printf '%s %s' "$r" "$rec"
}
PEDD="{\"items\":$ID29,\"service_type\":\"padrao\",\"delivery_option\":\"retirada\"}"
read -r OD RD <<<"$(os_conf_d cmd-b4p-d001 9103)"
eq "B4a 1ª gravação com desconto: itens do recibo (desconto 1 materializado), total 29, recibo_itens carimbado" \
  "$(campo "$(gravar "$OD" "$RD" "$PEDD")" adotou)/$(val "SELECT trim_scale(total) || '/' || (items = '$ID29'::jsonb) FROM public.orders WHERE id='$OD'")/$(val "SELECT recibo_itens = '$ID29'::jsonb FROM public.omie_ordens_servico WHERE order_id='$OD'")" "false/29/true/t"
# Versão mais nova do recibo com o app INTOCADO desde a última gravação (orders = recibo_itens/recibo_total): reescreve itens.
VELHO='[{"category":"lixa","quantity":2,"omie_codigo_servico":502,"unitPrice":15,"desconto":0}]'
P -q -c "UPDATE public.orders SET items = '$VELHO'::jsonb WHERE id='$OD';
         UPDATE public.omie_ordens_servico SET recibo_itens = '$VELHO'::jsonb, recibo_versao = 0 WHERE order_id='$OD'" >/dev/null
eq "B4b versão nova e app intocado: o ON CONFLICT reescreve os ITENS (o desconto chega ao orders que já existia)" \
  "$(campo "$(gravar "$OD" "$RD" "$PEDD")" reescreveu_total)/$(val "SELECT items = '$ID29'::jsonb FROM public.orders WHERE id='$OD'")/$(val "SELECT recibo_itens = '$ID29'::jsonb FROM public.omie_ordens_servico WHERE order_id='$OD'")" "true/t/t"
# Troca de preço aplicada depois (unitário 20 → 39): a versão nova do recibo NÃO a desfaz.
ID39='[{"category":"lixa","quantity":2,"omie_codigo_servico":502,"unitPrice":20,"desconto":1}]'
resolver "$(campo "$(preparar "$OD" "$ID29" "$ID39" 39)" alteracao_id)" aplicada >/dev/null
P -q -c "UPDATE public.omie_ordens_servico SET recibo_versao = 0 WHERE order_id='$OD'" >/dev/null
eq "B4c troca de preço aplicada (39): versão nova do recibo avança o carimbo mas não reescreve itens nem total" \
  "$(campo "$(gravar "$OD" "$RD" "$PEDD")" atualizou)/$(val "SELECT trim_scale(total) || '/' || (items = '$ID39'::jsonb) FROM public.orders WHERE id='$OD'")" "true/39/true"
P -q -c "UPDATE public.omie_ordens_servico SET recibo_versao = 0, recibo_itens = NULL, recibo_total = 39 WHERE order_id='$OD';
         UPDATE public.orders SET items = '$ID29'::jsonb WHERE id='$OD'" >/dev/null
eq "B4d carimbo SEM recibo_itens (anterior a esta migration): nada é reescrito (precisão > recall)" \
  "$(campo "$(gravar "$OD" "$RD" "$PEDD")" reescreveu_total)/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OD'")" "false/39"
# Total = o que o recibo gravou, mas os ITENS mudaram (troca que manteve o total): a versão nova não reescreve.
P -q -c "UPDATE public.omie_ordens_servico SET recibo_versao = 0, recibo_itens = '$ID29'::jsonb, recibo_total = 39 WHERE order_id='$OD';
         UPDATE public.orders SET items = '$ID39'::jsonb, total = 39, subtotal = 39 WHERE id='$OD'" >/dev/null
eq "B4h itens ≠ recibo_itens com o total igual ao do recibo: nada é reescrito (itens e total da troca ficam)" \
  "$(campo "$(gravar "$OD" "$RD" "$PEDD")" reescreveu_total)/$(val "SELECT trim_scale(total) || '/' || (items = '$ID39'::jsonb) FROM public.orders WHERE id='$OD'")" "false/39/true"
# 1ª adoção: orders + espelho do LEGADO já existem, itens SEM a chave desconto, total reajustado (77).
read -r OA RA <<<"$(os_conf_d cmd-b4p-a001 9104)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option, total, subtotal, items) VALUES ('$OA', '$T', 'padrao', 'retirada', 77, 77, '[{\"category\":\"Lixa\",\"quantity\":2,\"omie_codigo_servico\":502,\"unitPrice\":18,\"foto\":\"f1\"}]');
         INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os) VALUES ('$OA', '9104', 9104)" >/dev/null
GA="$(gravar "$OA" "$RA" "$PEDD")"
eq "B4e 1ª adoção: desconto do recibo materializado no item (unitário 18 e foto do app ficam), total 77 fica" \
  "$(campo "$GA" adotou)/$(campo "$GA" itens_conferidos)/$(val "SELECT (items -> 0 ->> 'desconto') || '/' || (items -> 0 ->> 'unitPrice') || '/' || (items -> 0 ->> 'foto') || '/' || trim_scale(total) FROM public.orders WHERE id='$OA'")" \
  "true/true/1/18/f1/77"
read -r OA2 RA2 <<<"$(os_conf_d cmd-b4p-a002 9105)"
P -q -c "INSERT INTO public.orders (id, user_id, service_type, delivery_option, total, subtotal, items) VALUES ('$OA2', '$T', 'padrao', 'retirada', 45, 45, '[{\"category\":\"Lixa\",\"quantity\":3,\"omie_codigo_servico\":502,\"unitPrice\":15}]')" >/dev/null
GA2="$(gravar "$OA2" "$RA2" "$PEDD")"
eq "B4f adoção que NÃO pareia (quantidade 3 × recibo 2): itens intocados e itens_conferidos=false" \
  "$(campo "$GA2" adotou)/$(campo "$GA2" itens_conferidos)/$(val "SELECT (items -> 0 ? 'desconto') || '/' || trim_scale(total) FROM public.orders WHERE id='$OA2'")" "true/false/false/45"
eq "B4g grupo com descontos DIFERENTES (ambíguo) ou item com desconto que não bate → não materializa (NULL)" \
  "$(val "SELECT private.os_recibo_itens_com_desconto('[{\"category\":\"a\",\"quantity\":1,\"omie_codigo_servico\":7},{\"category\":\"a\",\"quantity\":1,\"omie_codigo_servico\":7}]', '[{\"codigo\":\"7\",\"quantidade\":1,\"desconto\":1},{\"codigo\":\"7\",\"quantidade\":1,\"desconto\":2}]') IS NULL")/$(val "SELECT private.os_recibo_itens_com_desconto('[{\"category\":\"a\",\"quantity\":1,\"omie_codigo_servico\":7,\"desconto\":3}]', '[{\"codigo\":\"7\",\"quantidade\":1,\"desconto\":1}]') IS NULL")/$(val "SELECT private.os_recibo_itens_com_desconto('[{\"category\":\"Avulso X\",\"quantity\":1}]', '[{\"codigo\":null,\"descricao\":\"Avulso X\",\"quantidade\":1,\"desconto\":2}]') -> 0 ->> 'desconto'")" \
  "t/t/2"

# ── B5 corridas com barreira ──
# B5: o preparar segura reserva → recibo → espelho → orders; o registro local chega no meio, ESPERA e, ao soltar,
# vê a intenção pendente e recusa — nunca dois escritores de orders.
read -r OR1 RR1 <<<"$(os_confirmada cmd-b4p-r001 9106)"
gravar "$OR1" "$RR1" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='b5_prep'; $SSG BEGIN; SELECT public.os_recibo_preparar_alteracao('$OR1', '$I30'::jsonb, '$I40'::jsonb, 40); SELECT pg_sleep(1.5); COMMIT;" \
    > "$TMP/b5a.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo b5_prep; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='b5_grav'; $SSG SELECT public.gravar_local_os_recibo('$OR1','$RR1','$PED'::jsonb)" > "$TMP/b5b.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada b5_grav && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
B5B="$(grep -Eo 'GRAVAR_LOCAL_OS_[A-Z_]+' "$TMP/b5b.out" | head -1 || true)"
eq "B5 preparar × registro local: o registro ESPEROU e recusou pela intenção pendente; orders segue 30" \
  "$BAR/${B5B:-sem_recusa}/$(val "SELECT trim_scale(total) FROM public.orders WHERE id='$OR1'")" "ok/GRAVAR_LOCAL_OS_ALTERACAO_PENDENTE/30"
# B5b: dois preparar da MESMA OS ao mesmo tempo — o 2º espera e recusa com a marca (nunca 23505 cru, nunca 2 intenções).
read -r OR2 RR2 <<<"$(os_confirmada cmd-b4p-r002 9107)"
gravar "$OR2" "$RR2" >/dev/null
( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -v ON_ERROR_STOP=1 -tA -q -c \
    "SET application_name='b5b_a'; $SSG BEGIN; SELECT public.os_recibo_preparar_alteracao('$OR2', '$I30'::jsonb, '$I40'::jsonb, 40); SELECT pg_sleep(1.5); COMMIT;" \
    > "$TMP/b5ba.out" 2>&1 ) &
PA=$!
BAR=bar_falhou
if esperar_dormindo b5b_a; then
  ( "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d prove -tA -q -c \
      "SET application_name='b5b_b'; $SSG SELECT public.os_recibo_preparar_alteracao('$OR2', '$I30'::jsonb, '$I50'::jsonb, 50)" > "$TMP/b5bb.out" 2>&1 ) &
  PB=$!
  esperar_bloqueada b5b_b && BAR=ok
  wait "$PB" || true
fi
wait "$PA" || true
B5BB="$(grep -Eo 'ALTERACAO_[A-Z_]+' "$TMP/b5bb.out" | head -1 || true)"
eq "B5b preparar × preparar: o 2º ESPEROU e recusou com ALTERACAO_PENDENTE; 1 intenção só" \
  "$BAR/${B5BB:-sem_recusa}/$(val "SELECT count(*) FROM public.os_recibo_alteracao WHERE order_id='$OR2'")" "ok/ALTERACAO_PENDENTE/1"

# ── B6 postcondição e ACL ──
POST4="$TMP/post-b4.sql"
# shellcheck disable=SC2016  # o $post$ é o delimitador literal do bloco DO no SQL, lido pelo Python — não é expansão do shell
python3 -I -c 'import sys; s=open(sys.argv[1],encoding="utf-8").read(); i=s.index("DO $post$"); open(sys.argv[2],"w",encoding="utf-8").write(s[i:])' "$MIG4" "$POST4"
post_b4() {
  local out
  if out="$(P -q -f "$POST4" 2>&1)"; then printf 'verde'; return; fi
  printf '%s' "$out" | grep -Eo 'B4P[0-9] FALHOU' | head -1 || printf 'outro_erro'
}
eq "B6 controle: a postcondição do B4-pré passa" "$(post_b4)" "verde"
P -q -c "ALTER TABLE public.orders DISABLE TRIGGER os_recibo_dinheiro_protegido" >/dev/null
B6A="$(post_b4)"
P -q -c "ALTER TABLE public.orders ENABLE TRIGGER os_recibo_dinheiro_protegido" >/dev/null
eq "B6a trigger de dinheiro DESABILITADO → a postcondição reprova (B4P4)" "$B6A" "B4P4 FALHOU"
P -q -c "GRANT INSERT ON public.os_recibo_alteracao TO service_role" >/dev/null
B6B="$(post_b4)"
P -q -c "REVOKE INSERT ON public.os_recibo_alteracao FROM service_role" >/dev/null
eq "B6b intenção gravável direto pela service_role → a postcondição reprova (B4P3)" "$B6B" "B4P3 FALHOU"
eq "B6c RPCs novas: anon/authenticated/sandbox_exec não executam; service_role executa; intenção ilegível para authenticated" \
  "$(val "SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated','sandbox_exec']) r, unnest(ARRAY['public.os_recibo_preparar_alteracao(uuid,jsonb,jsonb,numeric)','public.os_recibo_resolver_alteracao(uuid,text,boolean)','private.os_recibo_escrita_controlada()']) f")/$(val "SELECT bool_and(has_function_privilege('service_role', f, 'EXECUTE')) FROM unnest(ARRAY['public.os_recibo_preparar_alteracao(uuid,jsonb,jsonb,numeric)','public.os_recibo_resolver_alteracao(uuid,text,boolean)']) f")/$(val "SELECT has_table_privilege('authenticated','public.os_recibo_alteracao','SELECT') OR has_table_privilege('sandbox_exec','public.os_recibo_alteracao','INSERT')")" \
  "f/t/f"

echo "── W: postcondição dos triggers (A3/B7) ──"
POST="$TMP/post-a3.sql"
# shellcheck disable=SC2016  # o $post$ é o delimitador literal do bloco DO no SQL, lido pelo Python — não é expansão do shell
python3 -I -c 'import sys; s=open(sys.argv[1],encoding="utf-8").read(); i=s.index("DO $post$"); open(sys.argv[2],"w",encoding="utf-8").write(s[i:])' "$MIG3" "$POST"
post_a3() {
  local out
  if out="$(P -q -f "$POST" 2>&1)"; then printf 'verde'; return; fi
  printf '%s' "$out" | grep -Eo 'B5 FALHOU' | head -1 || printf 'outro_erro'
}
eq "W0 controle: a postcondição passa com os triggers do desenho" "$(post_a3)" "verde"
P -q -c "ALTER TABLE public.orders DISABLE TRIGGER os_recibo_exige_lapide" >/dev/null
W1="$(post_a3)"
P -q -c "ALTER TABLE public.orders ENABLE TRIGGER os_recibo_exige_lapide" >/dev/null
eq "W1 trigger DESABILITADO (existe, nome e tabela certos) → a postcondição reprova (B5)" "$W1" "B5 FALHOU"
P -q -c "DROP TRIGGER os_recibo_exige_lapide ON public.orders;
         CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.orders FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida('id');" >/dev/null
W2="$(post_a3)"
P -q -c "DROP TRIGGER os_recibo_exige_lapide ON public.orders;
         CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.orders FOR EACH ROW EXECUTE FUNCTION private.os_recibo_exige_lapide('id');" >/dev/null
eq "W2 trigger com OUTRA função (mesmo nome, tabela e tipo) → a postcondição reprova (B5)" "$W2" "B5 FALHOU"
P -q -c "DROP TRIGGER os_recibo_exige_lapide ON public.orders;
         CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.orders FOR EACH ROW WHEN (OLD.status = 'nunca') EXECUTE FUNCTION private.os_recibo_exige_lapide('id');" >/dev/null
W3="$(post_a3)"
P -q -c "DROP TRIGGER os_recibo_exige_lapide ON public.orders;
         CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.orders FOR EACH ROW EXECUTE FUNCTION private.os_recibo_exige_lapide('id');" >/dev/null
P -q -c "DROP TRIGGER os_reserva_respeita_lapide ON public.afiacao_os_envio;
         CREATE TRIGGER os_reserva_respeita_lapide BEFORE INSERT OR UPDATE OF omie_codigo_os ON public.afiacao_os_envio FOR EACH ROW EXECUTE FUNCTION private.os_reserva_respeita_lapide();" >/dev/null
W4="$(post_a3)"
P -q -c "DROP TRIGGER os_reserva_respeita_lapide ON public.afiacao_os_envio;
         CREATE TRIGGER os_reserva_respeita_lapide BEFORE INSERT OR UPDATE ON public.afiacao_os_envio FOR EACH ROW EXECUTE FUNCTION private.os_reserva_respeita_lapide();" >/dev/null
eq "W4 trigger da reserva restrito a UMA coluna (mesmo tipo 23 — a aquisição por reservado_em passaria) → reprova (B5)" "$W4" "B5 FALHOU"
eq "W3 trigger com WHEN (mesma função, tipo e arg — inerte na prática) → a postcondição reprova (B5)" "$W3" "B5 FALHOU"

echo "── A: ACL/RLS ──"
eq "A1 lápide com RLS e fechada para anon/authenticated" \
  "$(val "SELECT relrowsecurity FROM pg_class WHERE oid='public.afiacao_os_exclusao'::regclass")/$(val "SELECT has_table_privilege('anon','public.afiacao_os_exclusao','SELECT') OR has_table_privilege('authenticated','public.afiacao_os_exclusao','SELECT')")" "t/f"
eq "A2 RPCs: anon e authenticated não executam; service_role executa" \
  "$(val "SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated']) r, unnest(ARRAY['public.registrar_exclusao_os(uuid)','public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)','public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)']) f")/$(val "SELECT bool_and(has_function_privilege('service_role', f, 'EXECUTE')) FROM unnest(ARRAY['public.registrar_exclusao_os(uuid)','public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)','public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)']) f")" "f/t"
eq "A4 RPCs da A3 (com prova): anon e authenticated não executam; service_role executa; o validador privado fechado" \
  "$(val "SELECT bool_or(has_function_privilege(r, f, 'EXECUTE')) FROM unnest(ARRAY['anon','authenticated']) r, unnest(ARRAY['public.registrar_exclusao_os(uuid,jsonb)','public.registrar_exclusao_os_legado(uuid,jsonb)','public.exclusao_os_modo()','public.apagar_registro_local_os(uuid)','private.os_exclusao_ausentes(jsonb,text)','private.os_exclusao_conferir(uuid,jsonb,text,boolean)']) f")/$(val "SELECT bool_and(has_function_privilege('service_role', f, 'EXECUTE')) FROM unnest(ARRAY['public.registrar_exclusao_os(uuid,jsonb)','public.registrar_exclusao_os_legado(uuid,jsonb)','public.exclusao_os_modo()','public.apagar_registro_local_os(uuid)']) f")" "f/t"
eq "A5 default ACL da prod (EXECUTE para sandbox_exec em função nova): nenhuma função da A3 nem da A2 executável por ele" \
  "$(val "SELECT bool_or(has_function_privilege('sandbox_exec', f, 'EXECUTE')) FROM unnest(ARRAY['public.registrar_exclusao_os(uuid,jsonb)','public.registrar_exclusao_os_legado(uuid,jsonb)','public.exclusao_os_modo()','public.apagar_registro_local_os(uuid)','private.os_exclusao_ausentes(jsonb,text)','private.os_exclusao_conferir(uuid,jsonb,text,boolean)','private.os_reserva_respeita_lapide()','private.os_recibo_confirmacao_respeita_lapide()','public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)','public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)','private.os_recibo_recusa_excluida_recibo()']) f")" "f"
eq "A3 escrita direta na lápide fechada para TODO papel além do dono (sandbox_exec e service_role do default ACL)" \
  "$(val "SELECT has_table_privilege('sandbox_exec','public.afiacao_os_exclusao','INSERT') OR has_table_privilege('service_role','public.afiacao_os_exclusao','INSERT') OR has_table_privilege('service_role','public.afiacao_os_exclusao','DELETE')")/$(val "SELECT has_table_privilege('service_role','public.afiacao_os_exclusao','SELECT')")" "f/t"

echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
