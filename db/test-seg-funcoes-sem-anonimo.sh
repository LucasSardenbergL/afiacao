#!/usr/bin/env bash
# Prova PG17 da migration 20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql
#   bash db/test-seg-funcoes-sem-anonimo.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5595 bash db/test-seg-funcoes-sem-anonimo.sh
#
# O que está sob teste é a PERMISSÃO, não o corpo: as 22 funções são dublês com a assinatura de produção, criadas sob o
# default privilege do Supabase (o mesmo ACL medido em prod). Cada caso CHAMA a função sob o papel; a rodada compara o
# CONJUNTO de casos que divergem do esperado com o que DEVIA divergir (dente e controle na mesma rodada).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/sem-anonimo.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5594}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null

# Assinaturas medidas em produção (psql-ro, 2026-12-27), independentes do texto da migration.
cat > "$RODADA/funcoes.txt" <<'TXT'
public.aplicar_promocoes_no_ciclo(text,date)
public.atualizar_campanha_datas_corte(bigint,date,date)
public.atualizar_classificacao_skus(text)
public.atualizar_descricao_sku_parametros(text)
public.atualizar_estados_eventos_comerciais()
public.atualizar_parametros_numericos_skus(text,uuid)
public.ciclo_oportunidade_do_dia(text,date)
public.classificar_sayerlack_grupo_default()
public.detectar_outliers_empresa(text)
public.expandir_promocao_item(bigint,numeric)
public.fin_refresh_analise_dimensoes()
public.gerar_pedidos_oportunidade_ciclo(text,date,text[])
public.gerar_pedidos_sugeridos_ciclo(text,date)
public.marcar_alerta_notificado(bigint,boolean,text)
public.preencher_parametros_faltantes_skus(text)
public.processar_alertas_pendentes_notificacao(text)
public.registrar_aumento_via_vision(text,text,text,date,date,jsonb,text,text,text,text,timestamp with time zone,numeric,text,text)
public.registrar_polling_resultado(bigint,integer,integer,integer,integer,integer,integer,text,text,jsonb)
public.registrar_substituicao_sku(text,text,text,text,text,text)
public.rodar_bateria_simulacao(text,integer)
public.simular_formula_estoque(text,text,text,integer)
public.validar_sku_para_aplicacao(text,text)
TXT

recriar() {  # as 22 com o ACL de produção de hoje + uma vizinha que a migration não pode tocar
  {
    echo "SET client_min_messages = warning;"
    echo "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;"
    while IFS= read -r f; do
      echo "DROP FUNCTION IF EXISTS $f; CREATE FUNCTION $f RETURNS text LANGUAGE sql VOLATILE AS \$f\$ SELECT 'rodou'::text \$f\$;"
    done < "$RODADA/funcoes.txt"
    echo "DROP FUNCTION IF EXISTS public.vizinha(int); CREATE FUNCTION public.vizinha(int) RETURNS text LANGUAGE sql AS \$f\$ SELECT 'rodou'::text \$f\$;"
  } | P -q >/dev/null
}

P -q >/dev/null <<'SQL'
-- Chama a função sob o papel, com NULL em cada argumento. 'negado' só para 42501; qualquer outro erro sobe.
CREATE FUNCTION public.tenta(papel text, f regprocedure) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text; args text;
BEGIN
  SELECT coalesce(string_agg('NULL::' || format_type(t, NULL), ',' ORDER BY o), '') INTO args
    FROM pg_proc, unnest(proargtypes::oid[]) WITH ORDINALITY AS a(t, o) WHERE oid = f;
  EXECUTE format('SET LOCAL ROLE %I', papel);
  BEGIN
    EXECUTE format('SELECT %s(%s)', f::oid::regproc, args) INTO r;
  EXCEPTION WHEN insufficient_privilege THEN r := 'negado';
  END;
  RESET ROLE;
  RETURN r;
END $f$;
SQL

medir() {  # imprime os casos que divergem do esperado DEPOIS da migration
  {
    echo "CREATE TEMP TABLE alvo (f text, papel text, deve text);"
    while IFS= read -r f; do
      echo "INSERT INTO alvo VALUES ('$f','anon','negado'),('$f','authenticated','rodou'),('$f','service_role','rodou');"
    done < "$RODADA/funcoes.txt"
    echo "INSERT INTO alvo VALUES ('public.vizinha(int)','anon','rodou');"
    echo "SELECT papel || ' ' || f FROM alvo WHERE public.tenta(papel, f::regprocedure) IS DISTINCT FROM deve ORDER BY 1;"
    echo "SELECT 'CASOS=' || count(*) FROM alvo;"
  } | P -qAt
}
FAIL=0; N=0
confere() {  # nome, obtido, esperado
  N=$((N+1))
  if [ "$2" = "$3" ]; then echo "ok $N - $1"; else echo "FALHOU $N - $1"; diff <(echo "$3") <(echo "$2") | head -8 || true; FAIL=$((FAIL+1)); fi
}
todas() { sed "s/^/$1 /" "$RODADA/funcoes.txt" | LC_ALL=C sort; }
divergem() {  # bateria interrompida não pode passar por "nada diverge": exige os 67 casos em TODA medição
  local m; m="$(medir)" || { echo "BATERIA QUEBROU"; return 0; }
  case "$m" in *CASOS=67*) ;; *) echo "BATERIA INCOMPLETA"; return 0 ;; esac
  grep -v '^CASOS=' <<<"$m" | LC_ALL=C sort || true
}

recriar
confere "a bateria tem 67 casos (22 x 3 papeis + vizinha)" "$(medir | grep '^CASOS=')" "CASOS=67"
confere "hoje: so o anonimo diverge, nas 22" "$(divergem)" "$(todas anon)"
P -q -1 -f "$MIG" >/dev/null
confere "depois: nada diverge" "$(divergem)" ""
P -q -1 -f "$MIG" >/dev/null
confere "aplicada de novo: nada diverge" "$(divergem)" ""

# Banco reconstruído sem grant nominal: authenticated/service_role dependiam de PUBLIC.
recriar
while IFS= read -r f; do echo "REVOKE ALL ON FUNCTION $f FROM anon, authenticated, service_role;"; done < "$RODADA/funcoes.txt" | P -q
P -q -1 -f "$MIG" >/dev/null
confere "ACL so por PUBLIC: nada diverge depois" "$(divergem)" ""

# --- Sabotagens: uma por vez, com a PÓS desligada para a BATERIA ter de achar, e com a PÓS ligada para ELA recusar.
sabota() {  # nome, sed, divergencia esperada, [preparo]
  sed "$2" "$MIG" > "$RODADA/sab.sql"
  ! cmp -s "$MIG" "$RODADA/sab.sql" || { echo "HARNESS VERMELHO: sed sem efeito: $1"; exit 1; }
  recriar; [ -z "${4:-}" ] || P -q -c "$4"
  local saida
  if saida="$(P -q -1 -f "$RODADA/sab.sql" 2>&1)"; then saida="ACEITOU"; fi
  case "$saida" in *"POS: permissao diferente"*) saida="POS" ;; esac
  confere "$1: a POS recusa" "$saida" "POS"
  # shellcheck disable=SC2016  # $post$ é o rótulo do bloco SQL, não variável
  sed '/^DO \$post\$/,/^\$post\$;/d' "$RODADA/sab.sql" > "$RODADA/sem-pos.sql"
  P -q -1 -f "$RODADA/sem-pos.sql" >/dev/null
  confere "$1: a bateria acusa" "$(divergem)" "$3"
}
sabota "S1 revoga so de PUBLIC" 's/^FROM PUBLIC, anon;/FROM PUBLIC;/' "$(todas anon)"
sabota "S2 revoga so de anon" 's/^FROM PUBLIC, anon;/FROM anon;/' "$(todas anon)"
MOTOR='public.gerar_pedidos_sugeridos_ciclo(text,date)'
sabota "S3 esquece o motor no REVOKE" "/^REVOKE/,/^FROM/{/gerar_pedidos_sugeridos_ciclo/d;}" "anon $MOTOR"
sabota "S4 fecha tambem a equipe" 's/^FROM PUBLIC, anon;/FROM PUBLIC, anon, authenticated;/;s/^TO authenticated, service_role;/TO service_role;/' "$(todas authenticated)"
sabota "S5 esquece o servidor no GRANT" 's/^TO authenticated, service_role;/TO authenticated;/' "service_role $MOTOR" \
  "REVOKE ALL ON FUNCTION $MOTOR FROM service_role;"

# Função ausente: aborta inteira em vez de fechar pela metade.
recriar; P -q -c "DROP FUNCTION public.validar_sku_para_aplicacao(text,text)"
if ERRO="$(P -q -1 -v VERBOSITY=verbose -f "$MIG" 2>&1)"; then ERRO=ACEITOU; fi
case "$ERRO" in *42883*) ERRO=42883 ;; esac
confere "funcao ausente: recusa com 42883" "$ERRO" "42883"
P -q -c "CREATE FUNCTION public.validar_sku_para_aplicacao(text,text) RETURNS text LANGUAGE sql AS \$f\$ SELECT 'rodou'::text \$f\$"
confere "funcao ausente: nada foi fechado pela metade" "$(divergem)" "$(todas anon)"

echo "RESULTADO: $((N-FAIL)) ok / $FAIL fail"   # formato que o runner do CI conta
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
