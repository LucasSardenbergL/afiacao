#!/usr/bin/env bash
# PROVA PG17 — db/2026-12-02-fin-movimentos-ausentes-escoar.sql
#   bash db/test-fin-movimentos-ausentes-escoar.sh > /tmp/t.log 2>&1; echo $?
#   LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-ausentes-escoar.sh
# Log (oben): ciclos completos em T1=2026-12-01 16:00, T2=2026-12-02 10:00 (penúltimo) e T3=2026-12-02 16:00
# (último, janela 2026-09-02..2026-12-02). colacor: 1 ciclo só. colacor_sc: 2 ciclos, o último SUSPEITO.
#   e1 oben marcada em T1, intocada            ⇒ SAI (arquivada)
#   k1 oben marcada em T1, tocada depois de T2 ⇒ fica (o último ciclo a viu)
#   k2 oben marcada DEPOIS de T2               ⇒ fica (só 1 falta confirmada antes do último ciclo)
#   k3 oben marcada em T1, data fora da janela ⇒ fica
#   k4 oben marcada em T1, conciliada          ⇒ fica
#   k5 oben NÃO marcada                        ⇒ fica
#   k6 colacor marcada, empresa com 1 ciclo só ⇒ fica
#   k7 colacor_sc marcada, último ciclo suspeito ⇒ fica
# Falsificação na MESMA invocação: CONTROLE (script real) verde; cada sabotagem (cópia em tmpdir) vermelha num assert.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5473}"
TMP="$(mktemp -d "/tmp/pgtest-escoar.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

REAL="$REPO_ROOT/db/2026-12-02-fin-movimentos-ausentes-escoar.sql"
[ -f "$REAL" ] || { echo "script ausente: $REAL"; exit 2; }

DB=""
N=0
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

novo_banco() {
  N=$((N+1)); DB="t$N"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q <<'SQL'
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov bigint, data_movimento date, categoria_descricao text,
  natureza text, valor numeric, ausente_omie_desde timestamptz, updated_at timestamptz NOT NULL);
CREATE TABLE public.fin_conciliacao (id serial PRIMARY KEY, mov_id uuid REFERENCES public.fin_movimentacoes(id));
CREATE TABLE public.fin_movimentacoes_ausentes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov text, data_movimento date, categoria_descricao text,
  natureza text, valor numeric, ausente_omie_desde timestamptz NOT NULL, arquivado_em timestamptz NOT NULL DEFAULT now(),
  ciclo_iniciado_em timestamptz NOT NULL, linha jsonb NOT NULL);
CREATE TABLE public.fin_sync_log (id serial PRIMARY KEY, action text, companies text[], started_at timestamptz, results jsonb);

-- formato real do log: results.<empresa>.ausencia (e invocações sem ausência = null)
INSERT INTO public.fin_sync_log (action, companies, started_at, results) VALUES
 ('sync_movimentacoes','{oben}','2026-12-01 16:00:14+00','{"oben":{"ausencia":{"marcou":true,"vistas":3287,"universo":5544,"janela":{"desde":"2026-09-01","ate":"2026-12-01"}}}}'),
 ('sync_movimentacoes','{oben}','2026-12-02 09:50:00+00','{"oben":{"ausencia":null}}'),
 ('sync_movimentacoes','{oben}','2026-12-02 10:00:13+00','{"oben":{"ausencia":{"marcou":true,"vistas":3275,"universo":5379,"janela":{"desde":"2026-09-02","ate":"2026-12-02"}}}}'),
 ('sync_movimentacoes','{oben}','2026-12-02 12:00:00+00','{"oben":{"ausencia":{"marcou":false,"motivo":"erro_rpc"}}}'),
 ('sync_movimentacoes','{oben}','2026-12-02 16:00:20+00','{"oben":{"ausencia":{"marcou":true,"vistas":3294,"universo":5294,"janela":{"desde":"2026-09-02","ate":"2026-12-02"}}}}'),
 ('sync_movimentacoes','{colacor}','2026-12-02 13:30:09+00','{"colacor":{"ausencia":{"marcou":true,"vistas":1089,"universo":1757,"janela":{"desde":"2026-09-02","ate":"2026-12-02"}}}}'),
 ('sync_movimentacoes','{colacor_sc}','2026-12-02 08:40:03+00','{"colacor_sc":{"ausencia":{"marcou":true,"vistas":838,"universo":1194,"janela":{"desde":"2026-09-02","ate":"2026-12-02"}}}}'),
 ('sync_movimentacoes','{colacor_sc}','2026-12-02 14:40:07+00','{"colacor_sc":{"ausencia":{"marcou":true,"vistas":500,"universo":1172,"janela":{"desde":"2026-09-02","ate":"2026-12-02"}}}}');

INSERT INTO public.fin_movimentacoes VALUES
 ('00000000-0000-0000-0000-0000000000e1','oben',1,'2026-09-15','CC','BAXP',26524.62,'2026-12-01 16:00:36+00','2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a1','oben',2,'2026-09-15','CC','BAXP',100,'2026-12-01 16:00:36+00','2026-12-02 11:00+00'),
 ('00000000-0000-0000-0000-0000000000a2','oben',3,'2026-10-15','CC','VENR',100,'2026-12-02 10:00:30+00','2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a3','oben',4,'2026-09-01','CC','VENR',100,'2026-12-01 16:00:36+00','2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a4','oben',5,'2026-10-01','CC','BAXR',100,'2026-12-01 16:00:36+00','2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a5','oben',6,'2026-10-01','CC','BAXR',100,NULL,'2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a6','colacor',7,'2026-10-01','CC','VENR',100,'2026-11-30 13:30+00','2026-11-20 10:00+00'),
 ('00000000-0000-0000-0000-0000000000a7','colacor_sc',8,'2026-10-01','CC','VENR',100,'2026-11-30 08:40+00','2026-11-20 10:00+00');
INSERT INTO public.fin_conciliacao (mov_id) VALUES ('00000000-0000-0000-0000-0000000000a4');
SQL
}

aplicar() { P -q --single-transaction -f "$1" > "$TMP/apl.log" 2>&1; }

FALHAS=0
ok()  { echo "ok   $1"; }
nok() { echo "FALHOU $1"; FALHAS=$((FALHAS+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 (esperado [$3], veio [$2])"; fi; }
fica() { eq "$1 fica" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE id='00000000-0000-0000-0000-0000000000$2'")" 1; }

suite() {
  local S="$1"
  FALHAS=0
  novo_banco
  if aplicar "$S"; then ok "aplica"; else nok "aplica ($(head -c 300 "$TMP/apl.log"))"; fi
  eq "e1 sai" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes WHERE id='00000000-0000-0000-0000-0000000000e1'")" 0
  eq "e1 arquivada inteira, ciclo = T_prev" "$(Pq -c "SELECT valor||'/'||(linha->>'natureza')||'/'||(ciclo_iniciado_em AT TIME ZONE 'UTC')::text FROM fin_movimentacoes_ausentes WHERE id='00000000-0000-0000-0000-0000000000e1'")" "26524.62/BAXP/2026-12-02 10:00:13"
  eq "so e1 no arquivo" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes_ausentes")" 1
  fica "k1 tocada depois de T_prev" a1
  fica "k2 marcada depois de T_prev" a2
  fica "k3 fora da janela" a3
  fica "k4 conciliada" a4
  fica "k5 nao marcada" a5
  fica "k6 empresa com 1 ciclo" a6
  fica "k7 ultimo ciclo suspeito" a7
  if aplicar "$S"; then ok "re-rodar"; else nok "re-rodar"; fi
  eq "re-rodar sem efeito" "$(Pq -c "SELECT (SELECT count(*) FROM fin_movimentacoes)||'/'||(SELECT count(*) FROM fin_movimentacoes_ausentes)")" "7/1"
  return "$FALHAS"
}

echo "== CONTROLE (script real)"
if suite "$REAL"; then echo "CONTROLE_VERDE"; else echo "CONTROLE VERMELHO — a prova não vale"; exit 1; fi

sabotar() { # $1 nome, $2 expressão sed
  local C="$TMP/sab-$1.sql"
  sed "$2" "$REAL" > "$C"
  if cmp -s "$C" "$REAL"; then echo "SABOTAGEM $1 NAO ALTEROU O SCRIPT"; exit 1; fi
  if suite "$C" > "$TMP/sab-$1.log" 2>&1; then echo "SABOTAGEM $1 FICOU VERDE — assert sem dente"; exit 1; fi
  grep -q "^FALHOU" "$TMP/sab-$1.log" || { echo "SABOTAGEM $1 vermelha SEM assert (crash?)"; exit 1; }
  echo "sabotagem $1: vermelha -> $(grep "^FALHOU" "$TMP/sab-$1.log" | head -1 | cut -c1-90)"
}
sabotar marcada_antes  's/AND m.ausente_omie_desde < r.t_prev/AND true/'
sabotar intocada       's/AND m.updated_at < r.t_prev/AND true/'
sabotar janela         's/AND m.data_movimento BETWEEN r.desde AND r.ate/AND true/'
sabotar conciliacao    's/AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id = m.id);/;/'
sabotar suspeito       's/OR r.vistas \* 2 < r.universo THEN/THEN/'
sabotar penultimo      's/p.n = 2/p.n = 1/'
sabotar so_marcou      "s/AND (a->>'marcou')::boolean//"
sabotar arquivo        's/AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a WHERE a.id = m.id);/AND false;/'

echo "PROVA_ESCOAR_OK"
