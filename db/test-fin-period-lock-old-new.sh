#!/usr/bin/env bash
# Prova PG17 da migration 20261225130000_fin_period_lock_confere_old_e_new.sql (issue #4806).
#   bash db/test-fin-period-lock-old-new.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5497 bash db/test-fin-period-lock-old-new.sh
#
# Roteiro: corpo de PRODUÇÃO (fixture) → a bateria mostra o furo → migration 2x → bateria toda verde →
# sabotagens, uma camada por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o
# conjunto que DEVIA divergir: o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/fin-period-lock.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5496}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261225130000_fin_period_lock_confere_old_e_new.sql"
ANTES="$REPO_ROOT/db/fixtures/fin-period-lock-prod-antes.sql"

U=00000000-0000-0000-0000-0000000000a1   # quem edita e abre override
V=00000000-0000-0000-0000-0000000000a2   # outro usuário (override dele não vale para U)

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;

-- Colunas que a função lê (nomes conferidos em prod por psql-ro, 2026-12-25).
CREATE TABLE public.fin_fechamentos (id serial PRIMARY KEY, company text, ano int, mes int, status text, aprovado_em timestamptz);
CREATE TABLE public.fin_period_overrides (id serial PRIMARY KEY, company text, ano int, mes int, opened_by uuid,
  expires_at timestamptz, closed_at timestamptz);
CREATE TABLE public.fin_orcamento (id int PRIMARY KEY, company text, ano int, mes int, valor_orcado numeric);
CREATE TABLE public.fin_eventos_eventuais (id int PRIMARY KEY, company text, data_prevista date, valor numeric);
CREATE TABLE public.fin_contas_pagar (id int PRIMARY KEY, company text, data_emissao date, valor numeric);
GRANT ALL ON public.fin_orcamento, public.fin_eventos_eventuais, public.fin_contas_pagar TO authenticated, service_role;
SQL
P -q -f "$ANTES" >/dev/null
P -q <<'SQL'
-- ACL de prod: {postgres, service_role}. Triggers como em prod (pg_get_triggerdef, 2026-12-25).
REVOKE ALL ON FUNCTION public.fin_period_lock_trigger() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO service_role;
CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_orcamento FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_eventuais FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_contas_pagar FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();

-- Empresa A fechada até 03/2026 · C fechada até 01/2026 · B sem fechamento · D com fechamento NÃO aprovado (não trava).
INSERT INTO public.fin_fechamentos (company, ano, mes, status, aprovado_em) VALUES
  ('A', 2026, 2, 'fechado', now()), ('A', 2026, 3, 'fechado', now()),
  ('C', 2026, 1, 'fechado', now()), ('D', 2026, 6, 'fechado', NULL), ('B', 2026, 6, 'aberto', now());
SET test.role = 'service_role';
INSERT INTO public.fin_orcamento VALUES (1,'A',2026,2,10), (2,'A',2026,5,10), (3,'B',2026,2,10), (4,'C',2026,1,10), (5,'D',2026,2,10);
INSERT INTO public.fin_eventos_eventuais VALUES (1,'A','2026-02-10',10), (2,'A','2026-05-10',10), (3,'A',NULL,10);
INSERT INTO public.fin_contas_pagar VALUES (1,'A','2026-02-10',10);
RESET test.role;

-- Tenta a escrita e devolve o que aconteceu. Só reconhece a recusa DA TRAVA (P0001 + prefixo); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM LIKE 'PERIOD\_LOCKED: %' THEN
    RETURN 'recusou ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[1] || ' ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[2];
  END IF;
  RAISE;
END $f$;
SQL

# caso <nome> <uid|-> <override: "emp:mes[,emp:mes]"|-|outro|vencido> <sql>  → acrescenta "nome|resultado" em $SAIDA.
# Cada caso roda numa transação desfeita: um não suja o outro.
caso() {
  local nome="$1" uid="$2" ovr="$3" sql="$4" prep="" out papel=authenticated
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  case "$ovr" in
    -) ;;
    bypass)  prep="SET LOCAL fin.bypass_lock = 'true';" ;;
    outro)   prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('A',2026,2,'$V', now() + interval '1 hour');" ;;
    vencido) prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('A',2026,2,'$U', now() - interval '1 hour');" ;;
    fechado) prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at,closed_at) VALUES ('A',2026,2,'$U', now() + interval '1 hour', now());" ;;
    *) local par; for par in ${ovr//,/ }; do
         prep="$prep INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('${par%%:*}',2026,${par##*:},'$U', now() + interval '1 hour');"
       done ;;
  esac
  [ "$uid" = "-" ] && uid=""
  out="$(P -qtA <<SQL
BEGIN;
$prep
SET LOCAL test.uid = '$uid';
SET LOCAL test.role = '$papel';
SET LOCAL ROLE $papel;
SELECT public.t_tenta(\$caso\$$sql\$caso\$);
ROLLBACK;
SQL
)"
  echo "$nome|$out" >> "$SAIDA"
}

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── o furo da issue: a linha SAI de um mês fechado ──
  caso orc_fechado_para_aberto        "$U" -       "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso orc_fechado_troca_empresa      "$U" -       "UPDATE public.fin_orcamento SET company = 'B' WHERE id = 1"
  caso evt_fechado_para_aberto        "$U" -       "UPDATE public.fin_eventos_eventuais SET data_prevista = '2026-05-10' WHERE id = 1"
  caso evt_fechado_data_zerada        "$U" -       "UPDATE public.fin_eventos_eventuais SET data_prevista = NULL WHERE id = 1"
  caso cp_fechado_para_aberto         "$U" -       "UPDATE public.fin_contas_pagar SET data_emissao = '2026-05-10' WHERE id = 1"
  caso orc_fechado_empresa_zerada     "$U" -       "UPDATE public.fin_orcamento SET company = NULL WHERE id = 1"
  # ── o que já travava e tem de seguir travando ──
  caso orc_aberto_para_fechado        "$U" -       "UPDATE public.fin_orcamento SET mes = 2 WHERE id = 2"
  caso orc_aberta_entra_em_fechada    "$U" -       "UPDATE public.fin_orcamento SET company = 'A' WHERE id = 3"
  caso evt_sem_data_entra_em_fechado  "$U" -       "UPDATE public.fin_eventos_eventuais SET data_prevista = '2026-02-10' WHERE id = 3"
  caso orc_edita_dentro_do_fechado    "$U" -       "UPDATE public.fin_orcamento SET valor_orcado = 99 WHERE id = 1"
  caso orc_insert_em_fechado          "$U" -       "INSERT INTO public.fin_orcamento VALUES (90,'A',2026,3,1)"
  caso orc_delete_em_fechado          "$U" -       "DELETE FROM public.fin_orcamento WHERE id = 1"
  caso evt_delete_em_fechado          "$U" -       "DELETE FROM public.fin_eventos_eventuais WHERE id = 1"
  # ── controles: mês aberto e escrita legítima continuam passando ──
  caso orc_aberto_para_aberto         "$U" -       "UPDATE public.fin_orcamento SET mes = 6 WHERE id = 2"
  caso orc_edita_dentro_do_aberto     "$U" -       "UPDATE public.fin_orcamento SET valor_orcado = 99 WHERE id = 2"
  caso orc_empresa_sem_fechamento     "$U" -       "UPDATE public.fin_orcamento SET mes = 1 WHERE id = 3"
  caso orc_fechamento_nao_aprovado    "$U" -       "UPDATE public.fin_orcamento SET mes = 3 WHERE id = 5"
  caso orc_insert_em_aberto           "$U" -       "INSERT INTO public.fin_orcamento VALUES (91,'A',2026,4,1)"
  caso orc_delete_em_aberto           "$U" -       "DELETE FROM public.fin_orcamento WHERE id = 2"
  caso evt_insert_nunca_trava         "$U" -       "INSERT INTO public.fin_eventos_eventuais VALUES (92,'A','2026-02-01',1)"
  caso evt_aberto_para_aberto         "$U" -       "UPDATE public.fin_eventos_eventuais SET data_prevista = '2026-06-01' WHERE id = 2"
  # ── bypass por desenho: os syncs (service_role) e a GUC de manutenção passam mesmo em mês fechado ──
  caso svc_tira_de_fechado            svc  -       "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso svc_edita_dentro_do_fechado    svc  -       "UPDATE public.fin_contas_pagar SET valor = 99 WHERE id = 1"
  caso guc_bypass_tira_de_fechado     "$U" bypass  "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  # ── override: vale para o mês e a empresa dele, e só para quem abriu ──
  caso ovr_edita_dentro_do_fechado    "$U" A:2     "UPDATE public.fin_orcamento SET valor_orcado = 99 WHERE id = 1"
  caso ovr_origem_libera_ir_p_aberto  "$U" A:2     "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso ovr_origem_nao_libera_destino  "$U" A:2     "UPDATE public.fin_orcamento SET company = 'C', mes = 1 WHERE id = 1"
  caso ovr_destino_nao_libera_origem  "$U" C:1     "UPDATE public.fin_orcamento SET company = 'C', mes = 1 WHERE id = 1"
  caso ovr_dos_dois_libera            "$U" A:2,C:1 "UPDATE public.fin_orcamento SET company = 'C', mes = 1 WHERE id = 1"
  caso ovr_destino_libera_entrar      "$U" A:2     "UPDATE public.fin_orcamento SET mes = 2 WHERE id = 2"
  caso ovr_de_outro_mes_nao_vale      "$U" A:3     "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso ovr_de_outro_usuario_nao_vale  "$U" outro   "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso ovr_vencido_nao_vale           "$U" vencido "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso ovr_encerrado_nao_vale         "$U" fechado "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
  caso sem_usuario_trava              -    A:2     "UPDATE public.fin_orcamento SET mes = 5 WHERE id = 1"
}

cat > "$RODADA/esperado.txt" <<'EOF'
orc_fechado_para_aberto|recusou 02/2026 A
orc_fechado_troca_empresa|recusou 02/2026 A
evt_fechado_para_aberto|recusou 02/2026 A
evt_fechado_data_zerada|recusou 02/2026 A
cp_fechado_para_aberto|recusou 02/2026 A
orc_fechado_empresa_zerada|recusou 02/2026 A
orc_aberto_para_fechado|recusou 02/2026 A
orc_aberta_entra_em_fechada|recusou 02/2026 A
evt_sem_data_entra_em_fechado|recusou 02/2026 A
orc_edita_dentro_do_fechado|recusou 02/2026 A
orc_insert_em_fechado|recusou 03/2026 A
orc_delete_em_fechado|recusou 02/2026 A
evt_delete_em_fechado|recusou 02/2026 A
orc_aberto_para_aberto|gravou:1
orc_edita_dentro_do_aberto|gravou:1
orc_empresa_sem_fechamento|gravou:1
orc_fechamento_nao_aprovado|gravou:1
orc_insert_em_aberto|gravou:1
orc_delete_em_aberto|gravou:1
evt_insert_nunca_trava|gravou:1
evt_aberto_para_aberto|gravou:1
svc_tira_de_fechado|gravou:1
svc_edita_dentro_do_fechado|gravou:1
guc_bypass_tira_de_fechado|gravou:1
ovr_edita_dentro_do_fechado|gravou:1
ovr_origem_libera_ir_p_aberto|gravou:1
ovr_origem_nao_libera_destino|recusou 01/2026 C
ovr_destino_nao_libera_origem|recusou 02/2026 A
ovr_dos_dois_libera|gravou:1
ovr_destino_libera_entrar|gravou:1
ovr_de_outro_mes_nao_vale|recusou 02/2026 A
ovr_de_outro_usuario_nao_vale|recusou 02/2026 A
ovr_vencido_nao_vale|recusou 02/2026 A
ovr_encerrado_nao_vale|recusou 02/2026 A
sem_usuario_trava|recusou 02/2026 A
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$arq" | tr -d ' ')" = "$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')" ] || { echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    diff "$RODADA/esperado.txt" "$arq" | sed 's/^/      /' || true
    FAIL=$((FAIL+1))
  fi
}

# Os casos que o corpo de produção deixa passar (ou recusa pelo motivo errado): é o furo da issue.
FURO="orc_fechado_para_aberto orc_fechado_troca_empresa evt_fechado_para_aberto evt_fechado_data_zerada cp_fechado_para_aberto orc_fechado_empresa_zerada ovr_destino_nao_libera_origem ovr_de_outro_mes_nao_vale ovr_de_outro_usuario_nao_vale ovr_vencido_nao_vale ovr_encerrado_nao_vale sem_usuario_trava"

echo "── ANTES: corpo de produção (o furo existe) ──"
bateria "$RODADA/antes.txt"; confere "corpo de producao" "$RODADA/antes.txt" "$FURO"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 do corpo novo: $(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# A PRE recusa um corpo vivo desconhecido (anti-deriva): troca o corpo por um estranho e exige a recusa certa.
echo "── PRE anti-deriva ──"
P -q -c "CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ BEGIN RETURN COALESCE(NEW, OLD); END \$f\$"
if P -q --single-transaction -f "$MIG" > "$RODADA/pre.log" 2>&1; then
  echo "  ❌ a migration aplicou por cima de um corpo desconhecido"; FAIL=$((FAIL+1))
elif grep -q "PRE: fin_period_lock_trigger viva nao e a revisada" "$RODADA/pre.log"; then
  echo "  ✅ corpo desconhecido: a PRE recusou"; PASS=$((PASS+1))
else
  echo "  ❌ falhou por outro motivo:"; sed 's/^/      /' "$RODADA/pre.log"; FAIL=$((FAIL+1))
fi

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# sabota <rótulo> <expressão sed> <casos que devem ficar vermelhos>
sabota() {
  local rotulo="$1" expr="$2" devem="$3" arq="$RODADA/sab.sql"
  # shellcheck disable=SC2016  # o $function$ é texto do SQL, não variável do shell: aspas simples de propósito
  sed -n '/^CREATE OR REPLACE FUNCTION/,/^END \$function\$;/p' "$MIG" > "$RODADA/orig.sql"
  sed "$expr" "$RODADA/orig.sql" > "$arq"
  if cmp -s "$RODADA/orig.sql" "$arq"; then
    echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return
  fi
  P -q -f "$arq" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota "S1 so confere NEW (o bug original)" 's/ARRAY\[to_jsonb(OLD), to_jsonb(NEW)\]/ARRAY[to_jsonb(NEW)]/' \
  "$FURO"
sabota "S2 so confere OLD" 's/ARRAY\[to_jsonb(OLD), to_jsonb(NEW)\]/ARRAY[to_jsonb(OLD)]/' \
  "orc_aberto_para_fechado orc_aberta_entra_em_fechada evt_sem_data_entra_em_fechado ovr_origem_nao_libera_destino"
sabota "S3 um override libera as duas versoes" 's/CONTINUE WHEN v_has_override;/IF v_has_override THEN RETURN COALESCE(NEW, OLD); END IF;/' \
  "ovr_origem_nao_libera_destino"
sabota "S4 versao sem data encerra a conferencia" 's/CONTINUE WHEN v_target_date IS NULL OR v_target_company IS NULL;/IF v_target_date IS NULL OR v_target_company IS NULL THEN RETURN COALESCE(NEW, OLD); END IF;/' \
  "evt_sem_data_entra_em_fechado"
sabota "S5 override de qualquer usuario vale" 's/AND opened_by = auth.uid()//' \
  "ovr_de_outro_usuario_nao_vale sem_usuario_trava"
sabota "S6 sem o bypass do service_role (os syncs travariam)" "s/IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;//" \
  "svc_tira_de_fechado svc_edita_dentro_do_fechado"
sabota "S7 sem o bypass da GUC fin.bypass_lock" "s/IF v_bypass = 'true' THEN RETURN COALESCE(NEW, OLD); END IF;//" \
  "guc_bypass_tira_de_fechado"

echo "── restaura a migration verdadeira e reconfere ──"
P -q -f "$ANTES" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
