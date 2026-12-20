#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════════════════════
# ║  Prova PG17 do Picking Fase 0 · PR 0.4d — aposenta o picking v1 no banco
# ║    bash db/test-picking-v1-aposentar.sh > log 2>&1; echo $?
# ║    LOCALE_TESTE=pt_BR.UTF-8 bash db/test-picking-v1-aposentar.sh
# ║  (NÃO pipe pra tail — engole o exit≠0.)
# ║
# ║  Base: o setup INTEIRO de db/test-clientes-pii-fatia4b1-servidor.sh até a 4b-1 aplicada (o corpo de
# ║  contato_cliente_operacional que está em PROD: md5 7d8af427…, conferido via psql-ro em 2026-12-13) +
# ║  o v1 no formato de PROD (FKs, triggers, policies, realtime, as 4 RPCs com o ACL medido) + o v2.
# ║  Depois a migration REAL 20261213210000. O que se prova EXECUTANDO:
# ║    A1 pedido/OS seguem devolvendo o MESMO payload (a função é late-bound: um ramo que ainda lesse
# ║       picking_tasks derrubaria TODOS os tipos em runtime, não só 'expedicao');
# ║    A2 'expedicao' agora é 22023 (antes devolvia o contato — controle);
# ║    A3–A6 v1 fora, v2 e a função de trigger compartilhada intactos, ACL fechado, realtime sem v1.
# ║  FALSIFICAÇÃO na MESMA invocação: suíte verde antes, uma sabotagem POR CAMADA com o seu vermelho
# ║  EXATO, suíte verde de novo depois.
# ╚══════════════════════════════════════════════════════════════════════════════════════════════════
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-6610}"
SLUG="pickingv1apos"
LOCALE_TESTE="${LOCALE_TESTE:-C}"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"
export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"

# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  OK  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  XX  $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }


MIG1="$REPO_ROOT/supabase/migrations/20261124120000_clientes_pii_contrato_carteira.sql"
MIG2="$REPO_ROOT/supabase/migrations/20261124130000_clientes_busca_global_like_escapado.sql"
MIGF2="$REPO_ROOT/supabase/migrations/20261124180000_clientes_contato_operacional_ledger.sql"
ANTES="$REPO_ROOT/db/fixtures/clientes-pii-fatia3-prod-antes.sql"
MIGA="$REPO_ROOT/supabase/migrations/20261125120000_clientes_pii_fatia3_leitores_servidor.sql"
MIGB="$REPO_ROOT/supabase/migrations/20261125130000_clientes_pii_fatia3_corte_profiles.sql"

# ── ZONA 1: stubs espelhando a PROD (psql-ro, 2026-11-24) ─────────────────────
P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO authenticated, anon, service_role;
GRANT USAGE ON SCHEMA public  TO authenticated, anon, service_role;
-- DEFAULT PRIVILEGES do Supabase: objeto novo em public NASCE ABERTO (sem isto o harness nasce fechado
-- por acidente e os asserts de ACL ficariam verdes de graça).
ALTER DEFAULT PRIVILEGES IN SCHEMA public  GRANT ALL ON TABLES    TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public  GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TYPE public.commercial_role AS ENUM ('farmer', 'hunter', 'gerencial', 'estrategico', 'super_admin', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE TABLE public.commercial_roles (user_id uuid UNIQUE, commercial_role public.commercial_role);
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
CREATE OR REPLACE FUNCTION public.get_commercial_role(_uid uuid)
 RETURNS public.commercial_role LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $f$ SELECT commercial_role FROM public.commercial_roles WHERE user_id = _uid $f$;
-- corpo de prod de private.pode_ver_carteira_completa
CREATE OR REPLACE FUNCTION private.pode_ver_carteira_completa(_uid uuid)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $f$
  SELECT has_role(_uid, 'master'::app_role)
      OR (has_role(_uid, 'employee'::app_role)
          AND get_commercial_role(_uid) IN ('gerencial'::commercial_role, 'estrategico'::commercial_role, 'super_admin'::commercial_role));
$f$;

-- corpo de prod de private.padrao_like_contem (20260929000234)
CREATE OR REPLACE FUNCTION private.padrao_like_contem(p_termo text)
 RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE STRICT SET search_path TO ''
AS $f$
  SELECT CASE
    WHEN btrim(translate(p_termo, '%_', ''), E' \t\r\n') = '' THEN NULL
    ELSE '%' || replace(replace(replace(p_termo, '\', '\\'), '%', '\%'), '_', '\_') || '%'
  END
$f$;

CREATE TABLE public.profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid UNIQUE, name text, email text, phone text,
  document text, cnpj text, razao_social text, is_employee boolean DEFAULT false
);
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Employees can view all profiles" ON public.profiles FOR SELECT
  USING ((( SELECT has_role(auth.uid(), 'master'::app_role) AS has_role) OR ( SELECT has_role(auth.uid(), 'employee'::app_role) AS has_role)));
CREATE POLICY "Users can view their own profile" ON public.profiles FOR SELECT USING ((auth.uid() = user_id));

CREATE TABLE public.carteira_assignments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, owner_user_id uuid, eligible boolean
);
CREATE TABLE public.customer_canonical_alias (alias_user_id uuid PRIMARY KEY, canonical_user_id uuid, status text);
CREATE TABLE public.carteira_coverage (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), covering_user_id uuid, covered_user_id uuid,
  valid_until timestamptz, active boolean
);
CREATE TABLE public.venda_contato (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), farmer_user_id uuid, comprador_id uuid, dia date,
  resultado text, motivo text, criado_em timestamptz DEFAULT now(), atualizado_em timestamptz DEFAULT now(),
  UNIQUE (farmer_user_id, comprador_id, dia)
);
SQL

# ── seed ──────────────────────────────────────────────────────────────────────
F=f0000000-0000-0000-0000-00000000000f   # farmer (dona de C1, CR)
O=0b000000-0000-0000-0000-00000000000b   # outra dona (C3)
K=c0000000-0000-0000-0000-0000000000c1   # cobre O (vigente)
K2=c0000000-0000-0000-0000-0000000000c2  # cobre O (vencida)
G=9e000000-0000-0000-0000-000000000009   # gestor (employee + gerencial)
M=3a000000-0000-0000-0000-000000000003   # master
B=b0000000-0000-0000-0000-0000000000b0   # back-office sem carteira
# shellcheck disable=SC2034  # persona do setup herdado da fatia 3 (seed de papéis); a 4a não a consulta
X=e0000000-0000-0000-0000-0000000000e0   # ex-employee (sem papel)
E=e1000000-0000-0000-0000-0000000000e1   # employee com profile pendente (nunca é "cliente")
C1=10000000-0000-0000-0000-000000000001  # cliente da F (também é o customer self)
CR=20000000-0000-0000-0000-000000000002  # raiz fiscal da F
CA=21000000-0000-0000-0000-000000000021  # alias (clone eligible=false, sem profiles) → CR
C3=30000000-0000-0000-0000-000000000003  # cliente de O
PN=70000000-0000-0000-0000-000000000007  # cadastro pendente (is_approved=false)
SO1=a1000000-0000-0000-0000-0000000000a1 # pedido de C3
SO2=a2000000-0000-0000-0000-0000000000a2 # pedido de C1
OS1=a3000000-0000-0000-0000-0000000000a3 # OS de afiação de C3
PT1=a4000000-0000-0000-0000-0000000000a4 # tarefa de picking do SO1
RV1=a5000000-0000-0000-0000-0000000000a5 # visita agendada (pela F) a C3
E2=e2000000-0000-0000-0000-0000000000e2  # employee por PAPEL, sem a flag is_employee
EX2=e3000000-0000-0000-0000-0000000000e3 # flag is_employee sem papel
SO3=a6000000-0000-0000-0000-0000000000a6 # pedido do ALIAS CA

# ── ZONA 1b: tabelas dos OBJETOS operacionais (colunas de prod, psql-ro 2026-11-24) ──
P -q <<'SQL'
ALTER TABLE public.profiles ADD COLUMN is_approved boolean DEFAULT true;
CREATE TABLE public.addresses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid, label text, street text, number text,
  complement text, neighborhood text, city text, state text, zip_code text, is_default boolean,
  created_at timestamptz DEFAULT now(), is_from_omie boolean DEFAULT false
);
ALTER TABLE public.addresses ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Employees can view all addresses" ON public.addresses FOR SELECT
  USING ((( SELECT has_role(auth.uid(), 'master'::app_role)) OR ( SELECT has_role(auth.uid(), 'employee'::app_role))));
CREATE POLICY "Users can view their own addresses" ON public.addresses FOR SELECT USING (auth.uid() = user_id);
CREATE TABLE public.customer_contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, phone text, nome text, cargo text,
  email text, is_decision_maker boolean, is_primary boolean, whatsapp_only boolean, birthday date,
  notas text, source text, created_by uuid, created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now()
);
ALTER TABLE public.customer_contacts ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_contacts_select_staff ON public.customer_contacts FOR SELECT
  USING ((( SELECT has_role(auth.uid(), 'employee'::app_role)) OR ( SELECT has_role(auth.uid(), 'master'::app_role))));
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY, customer_user_id uuid, customer_document text, customer_address text, customer_phone text
);
CREATE TABLE public.orders (id uuid PRIMARY KEY, user_id uuid, address jsonb);
CREATE TABLE public.picking_tasks (id uuid PRIMARY KEY, sales_order_id uuid);
CREATE TABLE public.visitas_agendadas (id uuid PRIMARY KEY, customer_user_id uuid, scheduled_by uuid);
SQL

P -q <<SQL
INSERT INTO public.user_roles VALUES
 ('$F','employee'),('$O','employee'),('$K','employee'),('$K2','employee'),('$G','employee'),
 ('$M','master'),('$B','employee'),('$E','employee'),('$E2','employee'),('$C1','customer'),('$PN','customer');
INSERT INTO public.commercial_roles VALUES ('$F','farmer'),('$G','gerencial');
INSERT INTO public.profiles(user_id,name,email,phone,document,cnpj,razao_social,is_employee,is_approved) VALUES
 ('$C1','Cliente Um','um@x.test','fone-c1','doc-c1',NULL,'Um Ltda',false,true),
 ('$CR','Cliente Raiz','raiz@x.test','fone-cr','doc-cr','cnpj-cr','Raiz SA',false,true),
 ('$C3','Cliente Tres','tres@x.test','fone-c3','doc-c3','cnpj-c3','Tres Ltda',false,true),
 ('$PN','Cadastro Pendente','pend@x.test','fone-pn','doc-pn',NULL,NULL,false,false),
 ('$E','Funcionaria Cliente','func@x.test','fone-e','doc-e',NULL,NULL,true,false),
 ('$E2','Funcionario Sem Flag','e2@x.test','fone-e2','doc-e2',NULL,NULL,false,true),
 ('$EX2','Flag Sem Papel','ex2@x.test','fone-ex2','doc-ex2',NULL,NULL,true,true);
INSERT INTO public.carteira_assignments(customer_user_id,owner_user_id,eligible) VALUES
 ('$C1','$F',true),('$CR','$F',true),('$CA','$F',false),('$C3','$O',true),
 (NULL,'$F',true);  -- Codex P1: NULL no conjunto visível não pode apagar a exceção
INSERT INTO public.customer_canonical_alias VALUES ('$CA','$CR','active');
INSERT INTO public.carteira_coverage(covering_user_id,covered_user_id,valid_until,active) VALUES
 ('$K','$O',NULL,true),('$K2','$O',now() - interval '1 day',true);
INSERT INTO public.addresses(user_id,label,street,number,neighborhood,city,state,zip_code,is_default) VALUES
 ('$C1','Sede','rua-c1','1','bairro-c1','Curitiba','PR','cep-c1',true),
 ('$C3','Sede','rua-c3','3','bairro-c3','Joinville','SC','cep-c3',true);
INSERT INTO public.customer_contacts(customer_user_id,phone,nome,cargo) VALUES
 ('$C1','cc-fone-c1','Ana','compras'),('$C3','cc-fone-c3','Beto','dono');
INSERT INTO public.sales_orders VALUES
 ('$SO1','$C3','snap-doc-c3','snap-end-c3','snap-fone-c3'),
 ('$SO2','$C1','snap-doc-c1','snap-end-c1','snap-fone-c1'),
 ('$SO3','$CA','snap-doc-ca','snap-end-ca','snap-fone-ca');  -- pedido no ALIAS (clone sem profiles)
INSERT INTO public.orders VALUES ('$OS1','$C3',NULL);
INSERT INTO public.picking_tasks VALUES ('$PT1','$SO1');
INSERT INTO public.visitas_agendadas VALUES ('$RV1','$C3','$F'),
 ('$SO2','$C3','$B');  -- MESMO uuid do pedido SO2 (de C1), noutra tabela e noutro cliente
SQL
# como <uid|""> <sql> — authenticated com o JWT pela GUC REAL.
como() {
  local claims=''
  [ -n "$1" ] && claims="{\"sub\":\"$1\",\"role\":\"authenticated\"}"
  P -tA -q -c "SELECT pg_catalog.set_config('request.jwt.claims', '$claims', false); SET ROLE authenticated; $2" 2>&1 | tail -n +2
}
# nega <role> <uid|""> <sqlstate-nome> <sql> — MARCA_BARRADO só na condição esperada; outro erro
# RE-LANÇADO (vira "outro:"); sucesso = MARCA_VAZOU.
nega() {
  local claims=''
  [ -n "$2" ] && claims="{\"sub\":\"$2\",\"role\":\"$1\"}"
  P -tA -q 2>&1 <<SQL || true
SELECT pg_catalog.set_config('request.jwt.claims', '$claims', false);
SET ROLE $1;
DO \$neg\$
BEGIN
  BEGIN
    EXECUTE \$q\$ $4 \$q\$;
    RAISE NOTICE 'MARCA_VAZOU_7Q';
  EXCEPTION
    WHEN $3 THEN RAISE NOTICE 'MARCA_BARRADO_7Q';
    WHEN OTHERS THEN RAISE;
  END;
END
\$neg\$;
SQL
}
veredito() { case "$1" in *MARCA_BARRADO_7Q*) echo barrado ;; *MARCA_VAZOU_7Q*) echo vazou ;; *) echo "outro: $1" ;; esac; }

# ── ZONA 2: o que os 6 objetos de prod leem (colunas de prod, psql-ro 2026-11-25) ──
P -q <<'SQL'
-- profiles com TODAS as colunas de prod: a postcondição da 3b confere coluna a coluna o grant.
ALTER TABLE public.profiles
  ADD COLUMN created_at timestamptz DEFAULT now(), ADD COLUMN updated_at timestamptz DEFAULT now(),
  ADD COLUMN customer_type text, ADD COLUMN cnae text, ADD COLUMN avatar_url text, ADD COLUMN employee_code text,
  ADD COLUMN business_hours_open text, ADD COLUMN business_hours_close text, ADD COLUMN lunch_start text,
  ADD COLUMN lunch_end text, ADD COLUMN preferred_delivery_time text, ADD COLUMN requires_po boolean DEFAULT false,
  ADD COLUMN is_prospect boolean DEFAULT false, ADD COLUMN prospect_source text, ADD COLUMN prospect_origin_call_id uuid;
-- policies de escrita de prod (pg_policy, 2026-11-25)
CREATE POLICY "Users can insert own profile" ON public.profiles FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);
CREATE POLICY "Users can update own profile" ON public.profiles FOR UPDATE TO authenticated USING (auth.uid() = user_id);
CREATE OR REPLACE FUNCTION public.normalizar_documento(t text) RETURNS text LANGUAGE sql IMMUTABLE
AS $f$ SELECT regexp_replace(upper(coalesce(t, '')), '[^0-9A-Z]', '', 'g') $f$;
CREATE OR REPLACE FUNCTION private.nome_ordenacao(t text) RETURNS text LANGUAGE sql IMMUTABLE
AS $f$ SELECT lower(t) $f$;
ALTER TABLE public.sales_orders
  ADD COLUMN status text DEFAULT 'faturado', ADD COLUMN deleted_at timestamptz,
  ADD COLUMN order_date_kpi date DEFAULT (current_date - 10), ADD COLUMN total numeric DEFAULT 100,
  ADD COLUMN items jsonb DEFAULT '[]'::jsonb, ADD COLUMN account text DEFAULT 'oben';
CREATE TABLE public.order_items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sales_order_id uuid, product_id uuid,
  omie_codigo_produto text, quantity numeric, unit_price numeric);
CREATE TABLE public.omie_products (id uuid PRIMARY KEY, account text, familia text);
CREATE TABLE public.product_costs (product_id uuid, cmc numeric, custo_producao numeric, custo_producao_status text);
CREATE TABLE public.whatsapp_conversations (customer_user_id uuid, opt_in_status text, phone_e164 text, phone_key text);
CREATE TABLE public.cliente_grupo_membros (grupo_id uuid, documento text);
CREATE TABLE public.omie_customer_account_map_fresco (user_id uuid, account text, omie_codigo_vendedor bigint);
CREATE TABLE public.farmer_client_scores (customer_user_id uuid, priority_score numeric, sales_history_status text, health_class text);
SQL

GR=6a000000-0000-0000-0000-0000000000a6  # grupo comercial com C3 (fora da carteira da F) e C1 (dentro)
PR1=6b000000-0000-0000-0000-0000000000b6
P -q <<SQL
-- documentos com 14 dígitos (a Caça só aceita 11/14) e telefones com ≥ 10 dígitos
UPDATE public.profiles SET document='12345678000199', cnpj=NULL, phone='4733330003' WHERE user_id='$C3';
UPDATE public.profiles SET document='98765432000111', cnpj=NULL, phone='4133330001' WHERE user_id='$C1';
UPDATE public.profiles SET requires_po=true WHERE user_id='$C3';
-- CR: 14 dígitos (entra na Caça) mas com opt-out SÓ pelo telefone — a chave crua do telefone decide a fila
UPDATE public.profiles SET document='11222333000144', cnpj=NULL, phone='48933330002' WHERE user_id='$CR';
INSERT INTO public.whatsapp_conversations VALUES (NULL,'opt_out','+5548933330002',NULL);
UPDATE public.profiles SET created_at = now() - interval '1 day' WHERE user_id='$C1';
INSERT INTO public.omie_products VALUES ('$PR1','oben','lixas');
INSERT INTO public.order_items(sales_order_id,product_id,quantity,unit_price) VALUES ('$SO1','$PR1',2,50),('$SO2','$PR1',1,30);
INSERT INTO public.product_costs VALUES ('$PR1',20,NULL,NULL);
INSERT INTO public.cliente_grupo_membros VALUES ('$GR','12345678000199'),('$GR','98765432000111');
INSERT INTO public.farmer_client_scores VALUES ('$C1',50,'ativo','saudavel'),('$C3',90,'ativo','critico');
SQL

P -q -f "$MIG1"; P -q -f "$MIG2"; P -q -f "$MIGF2"
P -q -f "$ANTES"
# ACL de PROD das duas RPCs (pg_proc.proacl, 2026-11-25): sem PUBLIC e sem anon.
P -q -c "REVOKE ALL ON FUNCTION public.listar_clientes_base(text,text,text,integer,integer), public.resolver_cliente_por_telefone(text) FROM PUBLIC, anon;"
echo "base: fatias 1+2 reais + corpos de PROD de antes da fatia 3"

# ── leituras ──
como_srv() { P -tA -q -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"role\":\"service_role\"}', false); SET ROLE service_role; $1" 2>&1 | tail -n +2; }
fat()    { como "$1" "SELECT coalesce(faturamento_total::text,'(null)') FROM public.v_grupo_comercial WHERE grupo_id='$GR';"; }
cacafone() { como "$1" "SELECT coalesce(telefone,'(null)')||'|'||contato_visivel FROM public.v_caca_candidatos WHERE cliente_user_id='$2' LIMIT 1;"; }
cacadoc() { como "$1" "SELECT count(*) FROM public.v_caca_candidatos WHERE cliente_user_id='$2';"; }
compr()  { $1 "SELECT count(*)||'|'||coalesce(sum(volume)::text,'(null)') FROM public.v_caca_compradores;"; }
# digests linha a linha (Codex P2: contagem/soma deixam passar troca de documento/empresa/lucro)
dig_compr() { como_srv "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),'')) FROM public.v_caca_compradores t;"; }
dig_cand()  { como "$1" "SELECT md5(coalesce(string_agg(concat_ws('|',documento,empresa_alvo,cidade_uf,ramo,ticket_faixa,familias::text,compra_em_outra_empresa,ultima_compra_grupo_dias,nome,cliente_user_id), '§' ORDER BY documento, empresa_alvo),'')) FROM public.v_caca_candidatos;"; }
dig_grupo() { como "$1" "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),'')) FROM public.v_grupo_comercial t;"; }
# v_perfil_contato é RECRIADA pela 3a (só o plano: ctx/visíveis MATERIALIZED) — a linha inteira, por persona.
dig_vpc()   { como "$1" "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),''))||':'||count(*) FROM public.v_perfil_contato t;"; }
dig_lista() { como "$1" "SELECT md5(coalesce(string_agg(user_id::text||':'||total||':'||coalesce(prioridade_ordenacao::text,'-')||':'||coalesce(nome_ordenacao,'-'), ','),'')) FROM public.listar_clientes_base(NULL, NULL, '$2', 100, 0);"; }
gcont()  { como "$1" "SELECT coalesce(phone,'(null)')||'|'||coalesce(email,'(null)')||'|'||contato_visivel||'|'||nome FROM public.v_grupo_contatos WHERE user_id='$2';"; }
lista()  { como "$1" "SELECT coalesce(string_agg(user_id::text||':'||coalesce(email,'(null)'), ',' ORDER BY user_id),'(vazio)') FROM public.listar_clientes_base('$2', NULL, 'nome', 100, 0);"; }
resolve() { como "$1" "SELECT coalesce(customer_user_id::text,'(null)')||'|'||fonte FROM public.resolver_cliente_por_telefone('$2');"; }
pordoc() { como "$1" "SELECT coalesce(public.cliente_por_documento($2)::text,'(null)');"; }
equipe() { como "$1" "SELECT coalesce(string_agg(user_id::text||':'||coalesce(email,'(null)'), ',' ORDER BY user_id),'(vazio)') FROM public.v_perfil_equipe;"; }

# linha de base com os corpos de PROD (antes): o que a 3a NÃO pode mudar
BASE_FAT_F="$(fat $F)"; BASE_COMPR_SRV="$(compr como_srv)"; BASE_CACA_F="$(cacadoc $F $C3)"
echo "linha de base: fat(F)=$BASE_FAT_F compradores(service_role)=$BASE_COMPR_SRV caca(F,C3)=$BASE_CACA_F"
[ "$BASE_FAT_F" = "200" ] || bad "L0 fixture: faturamento do grupo (C1+C3) não é 200 (veio $BASE_FAT_F) — a prova abaixo seria de graça"
[ "${BASE_COMPR_SRV%%|*}" != "0" ] || bad "L0 fixture: service_role não vê compradores — o assert A1 seria de graça"
[ "$BASE_CACA_F" != "0" ] || bad "L0 fixture: F não vê C3 na Caça — o assert A3 seria de graça"
eq "L0b fixture: opt-out SÓ por telefone tira CR da Caça já nos corpos de PROD" "$(cacadoc $F $CR)" "0"
eq "L1 antes do corte: back-office lê o telefone alheio DIRETO de profiles (furo que a 3b fecha)" \
   "$(como $B "SELECT phone FROM public.profiles WHERE user_id='$C3';")" "4733330003"


P -q -f "$MIGA"; P -q -f "$MIGB"
echo "fatia 3 (3a+3b) aplicada — estado de PROD de 2026-11-26"

M4A="$REPO_ROOT/supabase/migrations/20261126160000_clientes_pii_fatia4a_fontes.sql"
M4B="$REPO_ROOT/supabase/migrations/20261126170000_clientes_pii_fatia4a_corte.sql"

# ── ZONA 3: ACL/policies de PROD das 3 superfícies (psql-ro, 2026-11-26) ──────────
P -q <<'SQL'
-- auth.role() lendo o JWT (o stub devolve NULL): a customer_metrics_mv de prod abre a service_role por ele.
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE
AS $f$ SELECT nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role' $f$;
CREATE OR REPLACE FUNCTION private.cap_pedido_escrever(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $f$ SELECT has_role(_uid, 'employee'::app_role) OR has_role(_uid, 'master'::app_role) $f$;

-- sales_orders: RLS + policies de prod (pg_policies) e ACL de prod (relacl authenticated=a; attacl r/rw)
ALTER TABLE public.sales_orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY sales_orders_select_customer ON public.sales_orders FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = customer_user_id);
CREATE POLICY sales_orders_select_staff ON public.sales_orders FOR SELECT TO authenticated
  USING ((SELECT has_role((SELECT auth.uid()), 'master'::app_role)) OR (SELECT has_role((SELECT auth.uid()), 'employee'::app_role)));
CREATE POLICY sales_orders_insert_staff ON public.sales_orders FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.cap_pedido_escrever((SELECT auth.uid()))));
CREATE POLICY sales_orders_update_staff ON public.sales_orders FOR UPDATE TO authenticated
  USING ((SELECT private.cap_pedido_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_pedido_escrever((SELECT auth.uid()))));
REVOKE ALL ON public.sales_orders FROM PUBLIC, anon, authenticated;
GRANT INSERT ON public.sales_orders TO authenticated;
GRANT SELECT (id, customer_user_id, items, total, status, account, deleted_at, order_date_kpi) ON public.sales_orders TO authenticated;
GRANT UPDATE (items, total, status, deleted_at) ON public.sales_orders TO authenticated;
GRANT SELECT (customer_address, customer_phone, customer_document), UPDATE (customer_address, customer_phone, customer_document) ON public.sales_orders TO authenticated;

-- customer_metrics_mv: matview em private (aqui tabela, mesmas colunas) + a view-gate de PROD (pg_get_viewdef)
CREATE TABLE private.customer_metrics_mv (
  customer_user_id uuid, razao_social text, document text, ultima_compra_data timestamptz,
  dias_desde_ultima_compra integer, pedidos_90d bigint, faturamento_90d numeric, ticket_medio_90d numeric,
  faturamento_prev_90d numeric, intervalo_medio_dias numeric, atraso_relativo numeric, is_cold_start boolean,
  calculated_at timestamptz);
REVOKE ALL ON private.customer_metrics_mv FROM PUBLIC, anon, authenticated, service_role;
CREATE VIEW public.customer_metrics_mv WITH (security_invoker = off, security_barrier = true) AS
 SELECT customer_user_id, razao_social, document, ultima_compra_data, dias_desde_ultima_compra, pedidos_90d,
    faturamento_90d, ticket_medio_90d, faturamento_prev_90d, intervalo_medio_dias, atraso_relativo, is_cold_start, calculated_at
   FROM private.customer_metrics_mv
  WHERE (( SELECT auth.role() AS role)) = 'service_role'::text
     OR COALESCE(( SELECT has_role(( SELECT auth.uid() AS uid), 'master'::app_role) AS has_role), false)
     OR COALESCE(( SELECT has_role(( SELECT auth.uid() AS uid), 'employee'::app_role) AS has_role), false);
REVOKE ALL ON public.customer_metrics_mv FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.customer_metrics_mv TO authenticated, service_role;

-- customer_contacts: policies de escrita de prod (a de SELECT já veio do setup) e ACL aberto como em prod
CREATE POLICY customer_contacts_insert_staff ON public.customer_contacts FOR INSERT
  WITH CHECK ((SELECT has_role(auth.uid(), 'employee'::app_role)) OR (SELECT has_role(auth.uid(), 'master'::app_role)));
CREATE POLICY customer_contacts_update_staff ON public.customer_contacts FOR UPDATE
  USING ((SELECT has_role(auth.uid(), 'employee'::app_role)) OR (SELECT has_role(auth.uid(), 'master'::app_role)));
CREATE POLICY customer_contacts_delete_master ON public.customer_contacts FOR DELETE
  USING ((SELECT has_role(auth.uid(), 'master'::app_role)));
GRANT ALL ON public.customer_contacts TO anon, authenticated;
UPDATE public.customer_contacts SET is_primary = false WHERE is_primary IS NULL;
ALTER TABLE public.customer_contacts ALTER COLUMN is_primary SET DEFAULT false, ALTER COLUMN is_primary SET NOT NULL;
CREATE UNIQUE INDEX idx_customer_contacts_one_primary ON public.customer_contacts (customer_user_id) WHERE is_primary = true;
SQL
# estado de PROD das 3 superfícies (para restaurar entre sabotagens)
prod_acl() {
  P -q <<'SQL'
GRANT SELECT (customer_address, customer_phone, customer_document), UPDATE (customer_address, customer_phone, customer_document) ON public.sales_orders TO authenticated;
GRANT SELECT ON public.customer_metrics_mv TO authenticated;
GRANT ALL ON public.customer_contacts TO anon, authenticated;
SQL
}
SO4=a7000000-0000-0000-0000-0000000000a7  # titular = a farmer F (papel staff), snapshot do comprador C3
SO5=a8000000-0000-0000-0000-0000000000a8  # titular = EX2 (só a flag is_employee, sem papel)
P -q <<SQL
INSERT INTO public.sales_orders(id,customer_user_id,customer_document,customer_address,customer_phone) VALUES
 ('$SO4','$F','snap-doc-c3b','snap-end-c3b','snap-fone-c3b'),
 ('$SO5','$EX2','snap-doc-c3c','snap-end-c3c','snap-fone-c3c');
INSERT INTO private.customer_metrics_mv VALUES
 ('$C1','Um Ltda','98765432000111',now() - interval '10 days',10,3,300,100,200,30,0.3,false,now()),
 ('$C3','Tres Ltda','12345678000199',now() - interval '40 days',40,1,90,90,120,20,2.0,false,now());
SQL

# ── leituras ──
SNAP="SELECT coalesce(customer_address,'(null)')||'|'||coalesce(customer_phone,'(null)')||'|'||coalesce(customer_document,'(null)')"
snap_self() { como "$1" "$SNAP FROM public.v_pedido_snapshot_proprio WHERE id='$2';"; }
snap_cru()  { como "$1" "$SNAP FROM public.sales_orders WHERE id='$2';"; }
n_snap()    { como "$1" "SELECT count(*) FROM public.v_pedido_snapshot_proprio;"; }
METR="customer_user_id, razao_social, ultima_compra_data, dias_desde_ultima_compra, pedidos_90d, faturamento_90d, ticket_medio_90d, faturamento_prev_90d, intervalo_medio_dias, atraso_relativo, is_cold_start, calculated_at"
dig_metr()  { como "$1" "SELECT md5(coalesce(string_agg(concat_ws('|',$METR), '§' ORDER BY customer_user_id),''))||':'||count(*) FROM public.customer_metrics_mv;"; }
dig_metr_srv() { como_srv "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),''))||':'||count(*) FROM public.customer_metrics_mv t;"; }
dig_so()    { como "$1" "SELECT md5(coalesce(string_agg(concat_ws('|',id,customer_user_id,items,total,status,account,deleted_at,order_date_kpi), '§' ORDER BY id),''))||':'||count(*) FROM public.sales_orders;"; }
dig_cc_view() { como "$1" "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),''))||':'||count(*) FROM public.v_cliente_contatos t;"; }
cc_view()   { como "$1" "SELECT coalesce(string_agg(phone, ',' ORDER BY phone),'(vazio)') FROM public.v_cliente_contatos WHERE customer_user_id='$2';"; }

# linha de base: estado de PROD de hoje (antes da 4a)
BASE_DIG_METR_SRV="$(dig_metr_srv)"
for _q in F B G M C1; do
  printf -v "BASE_METR_$_q" '%s' "$(dig_metr "${!_q}")"
  printf -v "BASE_SO_$_q" '%s' "$(dig_so "${!_q}")"
  printf -v "BASE_CCV_$_q" '%s' "$(dig_cc_view "${!_q}")"
done
# shellcheck disable=SC2153  # BASE_CCV_* nascem por printf -v no laço acima
echo "linha de base 4a: metr(B)=$BASE_METR_B so(B)=$BASE_SO_B so(C1)=$BASE_SO_C1 ccv(F)=$BASE_CCV_F"
[ "${BASE_METR_B##*:}" = "2" ] || bad "L0 fixture: back-office não vê as 2 métricas (veio $BASE_METR_B) — S7 seria de graça"
[ "${BASE_METR_C1##*:}" = "0" ] || bad "L0 fixture: customer vê métrica (veio $BASE_METR_C1) — a view de prod não é esta"
[ "${BASE_SO_C1##*:}" = "1" ] || bad "L0 fixture: o customer C1 não vê o próprio pedido (veio $BASE_SO_C1)"
[ "${BASE_DIG_METR_SRV##*:}" = "2" ] || bad "L0 fixture: service_role não vê as métricas (veio $BASE_DIG_METR_SRV) — S8 seria de graça"
eq "L2 antes: back-office lê o snapshot de telefone de pedido ALHEIO direto de sales_orders (furo)" \
   "$(como $B "SELECT customer_phone FROM public.sales_orders WHERE id='$SO1';")" "snap-fone-c3"
eq "L3 antes: back-office lê customer_metrics_mv.document de qualquer cliente (furo)" \
   "$(como $B "SELECT document FROM public.customer_metrics_mv WHERE customer_user_id='$C3';")" "12345678000199"
eq "L4 antes: farmer lê o telefone do contato de cliente FORA da carteira direto da tabela (furo)" \
   "$(como $F "SELECT phone FROM public.customer_contacts WHERE customer_user_id='$C3';")" "cc-fone-c3"
P -q -c "DELETE FROM public.contato_acesso_operacional;"
eq "L6 lacuna declarada (4b): a RPC trata pedido com titular=staff como leitura PRÓPRIA — entrega sem ledger" \
   "$(como $F "SELECT pedido_telefone FROM public.contato_cliente_operacional('pedido', '{$SO4}'::uuid[], 'detalhe_pedido');")|$(P -tA -q -c "SELECT count(*) FROM public.contato_acesso_operacional WHERE staff_user_id='$F';")" \
   "snap-fone-c3b|0"
eq "L5 antes: o cliente lê o próprio snapshot cru (o caminho que a 4a-1 substitui)" "$(snap_cru $C1 $SO2)" "snap-end-c1|snap-fone-c1|snap-doc-c1"

P -q -f "$M4A"
echo "4a-1 aplicada (postcondição embutida passou)"
P -q -f "$M4B"
echo "4a-2 aplicada — estado de PROD de 2026-11-26 (antes da 4b-1)"

M4B1="$REPO_ROOT/supabase/migrations/20261126230000_clientes_pii_fatia4b1_servidor.sql"

# ── ZONA 4: o resto do estado de PROD que a 4b-1 toca (psql-ro, 2026-11-26) ──────────────────────────
# cliente_grupos (RLS fin_user_can_access — aqui: staff), a view de CR por documento (invoker) e o ACL
# herdado do default privileges (anon=arwdDxtm; customer_contacts anon=adDxtm depois do corte da 4a).
P -q <<'SQL'
CREATE TABLE public.cliente_grupos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text);
ALTER TABLE public.cliente_grupos ENABLE ROW LEVEL SECURITY;
CREATE POLICY cliente_grupos_fin ON public.cliente_grupos FOR ALL
  USING ((SELECT has_role(auth.uid(), 'employee'::app_role)) OR (SELECT has_role(auth.uid(), 'master'::app_role)));
ALTER TABLE public.cliente_grupo_membros ENABLE ROW LEVEL SECURITY;
CREATE POLICY cliente_grupo_membros_fin ON public.cliente_grupo_membros FOR ALL
  USING ((SELECT has_role(auth.uid(), 'employee'::app_role)) OR (SELECT has_role(auth.uid(), 'master'::app_role)));
CREATE VIEW public.v_grupo_contas_receber_por_doc WITH (security_invoker = true) AS
  SELECT m.grupo_id, m.documento FROM public.cliente_grupo_membros m;
SQL
acl_prod_4b() {
  P -q <<'SQL'
GRANT ALL ON public.addresses, public.cliente_grupos, public.cliente_grupo_membros, public.v_grupo_contas_receber_por_doc TO anon, authenticated;
GRANT INSERT, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.customer_contacts TO anon;
SQL
}
acl_prod_4b
SO6=a9000000-0000-0000-0000-0000000000a9  # titular = a gestora G (papel staff + gestão), snapshot de C3
SO7=aa000000-0000-0000-0000-0000000000aa  # titular = E2 (papel staff) DENTRO da carteira da F, snapshot de comprador
P -q <<SQL
INSERT INTO public.sales_orders(id,customer_user_id,customer_document,customer_address,customer_phone) VALUES
 ('$SO6','$G','snap-doc-g','snap-end-g','snap-fone-g'),
 ('$SO7','$E2','snap-doc-e2','snap-end-e2','snap-fone-e2');
-- Codex P1: um staff dentro de uma carteira (prod: 1 staff, 12 pedidos)
INSERT INTO public.carteira_assignments(customer_user_id,owner_user_id,eligible) VALUES ('$E2','$F',true);
-- Codex P2: membro do grupo SEM endereço (CR, da carteira da F) — o LEFT JOIN não pode descartá-lo
INSERT INTO public.cliente_grupo_membros VALUES ('$GR','11222333000144');
SQL

# ── leituras ──
n_ledger() { P -tA -q -c "SELECT count(*) FROM public.contato_acesso_operacional WHERE staff_user_id='$1' AND objeto_id='$2';"; }
l6() { # <staff> <pedido> → telefone|via_excecao|linhas no ledger
  P -q -c "DELETE FROM public.contato_acesso_operacional;"
  local r; r="$(como "$1" "SELECT coalesce(pedido_telefone,'(null)')||'|'||via_excecao FROM public.contato_cliente_operacional('pedido', '{$2}'::uuid[], 'detalhe_pedido');")"
  echo "$r|$(n_ledger "$1" "$2")"
}
gend() { como "$1" "SELECT coalesce(endereco,'(null)')||'|'||coalesce(cidade,'(null)')||'|'||coalesce(uf,'(null)') FROM public.v_grupo_contatos WHERE user_id='$2';"; }
GC_COLS="grupo_id, documento, user_id, nome, phone, email, cidade, uf, omie_codigo_vendedor, empresa_omie, contato_visivel"
dig_gc() { como "$1" "SELECT md5(coalesce(string_agg(concat_ws('|',$GC_COLS), '§' ORDER BY user_id),''))||':'||count(*) FROM public.v_grupo_contatos;"; }
cco_dig() { # payload inteiro (fora o ledger) de um tipo — o resto da RPC não pode mudar
  como "$1" "SELECT md5(coalesce(string_agg(t::text, '§' ORDER BY t::text),''))||':'||count(*) FROM public.contato_cliente_operacional('$2', '{$3}'::uuid[], '$4') t;"
}

P -q -f "$M4B1"
echo "4b-1 aplicada (corpo de PROD de contato_cliente_operacional)"

# ══ 0.4d ═══════════════════════════════════════════════════════════════════════════════════════════
MIG="$REPO_ROOT/supabase/migrations/20261213210000_picking_v1_aposentar_banco.sql"
FN="public.contato_cliente_operacional(text,uuid[],text)"
PT1_PRE="$(P -tA -q -c "SELECT md5(prosrc) FROM pg_proc WHERE oid='$FN'::regprocedure")"
eq "P0 a 4b-1 do repo = o corpo de PROD (md5 do pré-voo psql-ro)" "$PT1_PRE" "7d8af42792f5f603a597a5ecafea50ff"

# O v2 (stub mínimo: a 0.4d só exige que sobreviva) — criado uma vez, fora do que a sabotagem refaz.
P -q <<'SQL'
CREATE TABLE public.picking_tarefas (id uuid PRIMARY KEY DEFAULT gen_random_uuid());
CREATE TABLE public.picking_linhas  (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tarefa_id uuid REFERENCES public.picking_tarefas(id));
CREATE TABLE public.picking_leituras(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), linha_id uuid REFERENCES public.picking_linhas(id));
CREATE TABLE public.picking_eventos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tarefa_id uuid REFERENCES public.picking_tarefas(id));
INSERT INTO public.picking_tarefas DEFAULT VALUES;
CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS
$f$ BEGIN NEW.updated_at := now(); RETURN NEW; END $f$;
CREATE PUBLICATION supabase_realtime;
SQL

# O v1 no formato de PROD (pg_depend/pg_trigger/pg_policy/pg_publication_tables, psql-ro 2026-12-13).
# A picking_tasks da base (id, sales_order_id) é recriada aqui para ganhar FK, status e índices.
montar_v1() {
  P -q <<SQL
DROP TABLE IF EXISTS public.picking_events, public.picking_task_items, public.picking_tasks;
CREATE TABLE public.picking_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sales_order_id uuid REFERENCES public.sales_orders(id),
  status text NOT NULL DEFAULT 'pendente',
  updated_at timestamptz NOT NULL DEFAULT now());
CREATE UNIQUE INDEX uq_picking_tasks_sales_order ON public.picking_tasks(sales_order_id);
CREATE INDEX idx_picking_tasks_status ON public.picking_tasks(status);
CREATE TABLE public.picking_task_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  picking_task_id uuid NOT NULL REFERENCES public.picking_tasks(id) ON DELETE CASCADE,
  updated_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX idx_picking_task_items_task ON public.picking_task_items(picking_task_id);
CREATE TABLE public.picking_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  picking_task_id uuid REFERENCES public.picking_tasks(id),
  picking_task_item_id uuid REFERENCES public.picking_task_items(id));
CREATE TRIGGER update_picking_tasks_updated_at BEFORE UPDATE ON public.picking_tasks
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
CREATE TRIGGER update_picking_task_items_updated_at BEFORE UPDATE ON public.picking_task_items
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
ALTER TABLE public.picking_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.picking_task_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.picking_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY staff_picking_tasks_all ON public.picking_tasks FOR ALL TO authenticated
  USING (has_role(auth.uid(), 'master'::app_role) OR has_role(auth.uid(), 'employee'::app_role));
CREATE POLICY staff_picking_task_items_all ON public.picking_task_items FOR ALL TO authenticated
  USING (has_role(auth.uid(), 'master'::app_role) OR has_role(auth.uid(), 'employee'::app_role));
CREATE POLICY staff_picking_events_all ON public.picking_events FOR ALL TO authenticated
  USING (has_role(auth.uid(), 'master'::app_role) OR has_role(auth.uid(), 'employee'::app_role));
ALTER PUBLICATION supabase_realtime ADD TABLE public.picking_tasks;
INSERT INTO public.picking_tasks(id, sales_order_id) VALUES ('$PT1', '$SO1');

-- as 4 RPCs v1 (assinaturas e ACL de PROD; o corpo lê o v1, como o de prod)
CREATE OR REPLACE FUNCTION public.recalcular_picking_task(p_task_id uuid) RETURNS jsonb
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS
\$f\$ BEGIN RETURN (SELECT to_jsonb(count(*)) FROM public.picking_task_items WHERE picking_task_id = p_task_id); END \$f\$;
CREATE OR REPLACE FUNCTION public.confirmar_item_picking(uuid, uuid, uuid, integer, text, text, timestamp with time zone)
  RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS
\$f\$ BEGIN INSERT INTO public.picking_events(picking_task_id) VALUES (\$1); RETURN public.recalcular_picking_task(\$1); END \$f\$;
CREATE OR REPLACE FUNCTION public.ensure_picking_task_for_sales_order(p_sales_order_id uuid) RETURNS jsonb
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS
\$f\$ BEGIN INSERT INTO public.picking_tasks(sales_order_id) VALUES (p_sales_order_id) ON CONFLICT DO NOTHING; RETURN '{}'::jsonb; END \$f\$;
CREATE OR REPLACE FUNCTION public.listar_pedidos_a_separar(p_account text) RETURNS SETOF uuid
  LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS
\$f\$ BEGIN RETURN QUERY SELECT so.id FROM public.sales_orders so
  WHERE NOT EXISTS (SELECT 1 FROM public.picking_tasks pt WHERE pt.sales_order_id = so.id); END \$f\$;
REVOKE ALL ON FUNCTION public.recalcular_picking_task(uuid), public.ensure_picking_task_for_sales_order(uuid),
  public.confirmar_item_picking(uuid, uuid, uuid, integer, text, text, timestamp with time zone),
  public.listar_pedidos_a_separar(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.listar_pedidos_a_separar(text) TO authenticated;
SQL
}
montar_v1

# ── leituras da 0.4d ──
existe_rel()  { P -tA -q -c "SELECT string_agg(x || '=' || (to_regclass(x) IS NOT NULL)::text, ' ' ORDER BY x) FROM unnest(string_to_array('$1', ' ')) x;"; }
fns_v1()      { P -tA -q -c "SELECT count(*) FROM pg_proc WHERE proname IN ('confirmar_item_picking','recalcular_picking_task','ensure_picking_task_for_sales_order','listar_pedidos_a_separar');"; }
leem_v1()     { P -tA -q -c "SELECT coalesce(string_agg(oid::regprocedure::text, ',' ORDER BY 1), '-') FROM pg_proc WHERE prosrc ~* '(picking_tasks|picking_task_items|picking_events)';"; }
acl_fn()      { P -tA -q -c "SELECT has_function_privilege('anon', '$FN', 'EXECUTE')::text || '|' || (SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid = '$FN'::regprocedure AND a.grantee = 0) || '|' || has_function_privilege('authenticated', '$FN', 'EXECUTE')::text;"; }
realtime()    { P -tA -q -c "SELECT (SELECT count(*) FROM pg_publication WHERE pubname='supabase_realtime') || '|' || coalesce((SELECT string_agg(tablename, ',') FROM pg_publication_tables WHERE pubname='supabase_realtime'), '-');"; }
# expedição: o veredito pelo NOME da SQLSTATE (22023); outro erro é re-lançado e vira "outro:"
exped() { veredito "$(nega authenticated "$1" invalid_parameter_value "SELECT * FROM public.contato_cliente_operacional('expedicao', '{$PT1}'::uuid[], 'separacao')")"; }
exped_linhas() { como "$1" "SELECT count(*) FROM public.contato_cliente_operacional('expedicao', '{$PT1}'::uuid[], 'separacao');"; }

# ── linha de base (estado de PROD, antes da 0.4d) ──
P -q -c "DELETE FROM public.contato_acesso_operacional;"
for _q in F B; do
  printf -v "BASE_PED_$_q" '%s' "$(cco_dig "${!_q}" pedido "$SO2" detalhe_pedido)"
  printf -v "BASE_OS_$_q"  '%s' "$(cco_dig "${!_q}" ordem_servico "$OS1" detalhe_os)"
done
P -q -c "DELETE FROM public.contato_acesso_operacional;"
# shellcheck disable=SC2153  # BASE_* nascem por printf -v no laço acima
echo "linha de base: ped(F)=$BASE_PED_F os(F)=$BASE_OS_F ped(B)=$BASE_PED_B"
case "$BASE_PED_F$BASE_OS_F$BASE_PED_B$BASE_OS_B" in *:0*|*rror*|*ERRO*) bad "B0 fixture: a linha de base não devolveu linhas — A1 seria de graça";; esac
eq "B1 antes: 'expedicao' devolve o contato do pedido da tarefa (o controle de A2)" "$(exped_linhas "$B")" "1"
eq "B2 antes: o v1 existe no formato de prod" "$(existe_rel "public.picking_events public.picking_task_items public.picking_tasks")" \
   "public.picking_events=true public.picking_task_items=true public.picking_tasks=true"
eq "B3 antes: 4 RPCs v1 + a contato_cliente_operacional leem o v1" "$(fns_v1)|$(P -tA -q -c "SELECT count(*) FROM pg_proc WHERE prosrc ~* '(picking_tasks|picking_task_items|picking_events)'")" "4|5"
eq "B4 antes: picking_tasks está no realtime" "$(realtime)" "1|picking_tasks"

suite() {
  P -q -c "DELETE FROM public.contato_acesso_operacional;"
  eq "A1 farmer: pedido devolve o MESMO payload" "$(cco_dig "$F" pedido "$SO2" detalhe_pedido)" "$BASE_PED_F"
  eq "A1 back-office: pedido devolve o MESMO payload" "$(cco_dig "$B" pedido "$SO2" detalhe_pedido)" "$BASE_PED_B"
  eq "A1 farmer: OS devolve o MESMO payload" "$(cco_dig "$F" ordem_servico "$OS1" detalhe_os)" "$BASE_OS_F"
  eq "A1 back-office: OS devolve o MESMO payload" "$(cco_dig "$B" ordem_servico "$OS1" detalhe_os)" "$BASE_OS_B"
  eq "A2 'expedicao' agora é tipo inválido (22023)" "$(exped "$B")" "barrado"
  eq "A2 nada de 'expedicao' no ledger" "$(P -tA -q -c "SELECT count(*) FROM public.contato_acesso_operacional WHERE objeto_tipo='expedicao'")" "0"
  eq "A3 tabelas v1 fora" "$(existe_rel "public.picking_events public.picking_task_items public.picking_tasks")" \
     "public.picking_events=false public.picking_task_items=false public.picking_tasks=false"
  eq "A3 RPCs v1 fora e nenhuma função lê o v1" "$(fns_v1)|$(leem_v1)" "0|-"
  eq "A4 v2 intacto" "$(existe_rel "public.picking_eventos public.picking_leituras public.picking_linhas public.picking_tarefas")|$(P -tA -q -c "SELECT count(*) FROM public.picking_tarefas")" \
     "public.picking_eventos=true public.picking_leituras=true public.picking_linhas=true public.picking_tarefas=true|1"
  eq "A4 função de trigger compartilhada e sales_orders ficam" \
     "$(P -tA -q -c "SELECT (to_regprocedure('public.update_updated_at_column()') IS NOT NULL)::text || '|' || (SELECT count(*) > 0 FROM public.sales_orders)::text")" "true|true"
  eq "A5 ACL: anon sem EXECUTE, PUBLIC fora do ACL, authenticated com EXECUTE" "$(acl_fn)" "false|0|true"
  eq "A6 realtime: a publicação fica, sem o v1" "$(realtime)" "1|-"
}

P -q -f "$MIG"
echo "0.4d aplicada (PRE e PÓS embutidas passaram)"
echo "-- suíte com a migration REAL --"
suite
if P -q -f "$MIG" >/dev/null 2>"$RODADA/reaplica.err"; then ok "I1 re-aplicar a 0.4d é idempotente (PRE aceita o próprio corpo)"
else bad "I1 re-aplicar a 0.4d falhou: $(head -c 300 "$RODADA/reaplica.err")"; fi

echo "-- FALSIFICAÇÃO: uma sabotagem por camada, cada uma com o SEU vermelho --"
# restaura: o estado de PROD antes da 0.4d (corpo + ACL da 4b-1, o v1 inteiro)
restaura() { acl_prod_4b; P -q -f "$M4B1"; montar_v1; P -q -c "DELETE FROM public.contato_acesso_operacional;"; }
# sabota <perl expr> — aplica a 0.4d sabotada SEM a PÓS (para ver o assert de comportamento morder)
sabota() {
  perl -0pe "$1" "$MIG" > "$RODADA/sabotada.sql"
  if cmp -s "$MIG" "$RODADA/sabotada.sql"; then bad "sabotagem não alterou a 0.4d ($1)"; fi
  perl -0pi -e 's/DO \$pos\$.*?\$pos\$;//s' "$RODADA/sabotada.sql"
  restaura
  P -q -f "$RODADA/sabotada.sql"
}
# sabota_post <perl expr> <marca> <rótulo> — com a PÓS: ela TEM de abortar com a sua marca
sabota_post() {
  perl -0pe "$1" "$MIG" > "$RODADA/sabotada.sql"
  if cmp -s "$MIG" "$RODADA/sabotada.sql"; then bad "sabotagem não alterou a 0.4d ($1)"; fi
  restaura
  if P -q -f "$RODADA/sabotada.sql" >/dev/null 2>"$RODADA/post.err"; then bad "$3 — a PÓS NÃO abortou"
  elif grep -q "$2" "$RODADA/post.err"; then ok "$3 — a PÓS abortou com a sua marca"
  else bad "$3 — abortou por OUTRO motivo: $(head -c 300 "$RODADA/post.err")"; fi
}
# shellcheck disable=SC2254  # $4 é o PADRÃO do vermelho esperado (glob de propósito: "*picking_tasks*")
vermelho() { # <rótulo> <veio> <verde> <vermelho esperado: padrão de case>
  if [ "$2" = "$3" ]; then bad "$1 — sabotado ficou VERDE (assert não pega a camada) [$2]"
  else case "$2" in $4) ok "$1 — sabotado ficou vermelho [$(printf %s "$2" | head -c 120)]" ;;
                    *) bad "$1 — vermelho por OUTRO motivo [$(printf %s "$2" | head -c 200)]" ;; esac; fi
}

# S1 late-bound: a função mantém o ramo 'expedicao' lendo picking_tasks e as tabelas caem
S1_ALLOW="s/(\('ordem_servico', 'roteirizar_entrega'\),\n)/\$1       ('expedicao', 'separacao'),\n/"
S1_RAMO="s/(    SELECT va\.id, va\.customer_user_id)/    SELECT pt.id, so.customer_user_id, NULL, NULL, NULL\n      FROM public.picking_tasks pt\n      JOIN public.sales_orders so ON so.id = pt.sales_order_id\n     WHERE p_objeto_tipo = 'expedicao' AND pt.id = ANY (v_ids)\n    UNION ALL\n\$1/"
sabota "$S1_ALLOW; $S1_RAMO"
vermelho "S1 A1: ramo v1 esquecido derruba o PEDIDO em runtime (late-bound)" \
  "$(cco_dig "$B" pedido "$SO2" detalhe_pedido)" "$BASE_PED_B" "*picking_tasks*"
vermelho "S1 A2: 'expedicao' deixa de ser 22023" "$(exped "$B")" "barrado" "outro:*picking_tasks*"
sabota_post "$S1_ALLOW; $S1_RAMO" "POS FALHOU: contato_cliente_operacional não ficou com o corpo" "S1 PÓS (corpo errado)"

# S2 ACL: anon ganha EXECUTE no lugar do REVOKE
S2="s/REVOKE ALL ON FUNCTION public\.contato_cliente_operacional\(text, uuid\[\], text\) FROM PUBLIC, anon;/GRANT EXECUTE ON FUNCTION public.contato_cliente_operacional(text, uuid[], text) TO PUBLIC, anon;/"
sabota "$S2"
vermelho "S2 A5: anon/PUBLIC com EXECUTE" "$(acl_fn)" "false|0|true" "true|1|true"
sabota_post "$S2" "POS FALHOU: ACL de contato_cliente_operacional" "S2 PÓS (ACL aberto)"

# S3 tabela-raiz esquecida
S3="s/DROP TABLE IF EXISTS public\.picking_tasks;\n//"
sabota "$S3"
vermelho "S3 A3: picking_tasks sobrevive" "$(existe_rel "public.picking_events public.picking_task_items public.picking_tasks")" \
  "public.picking_events=false public.picking_task_items=false public.picking_tasks=false" "*picking_tasks=true"
sabota_post "$S3" "POS FALHOU: tabela v1 ainda existe: public.picking_tasks" "S3 PÓS (tabela v1 viva)"

# S4 RPC v1 esquecida (late-bound: sobreviveria lendo uma tabela que não existe mais)
S4="s/DROP FUNCTION IF EXISTS public\.listar_pedidos_a_separar\(text\);\n//"
sabota "$S4"
vermelho "S4 A3: listar_pedidos_a_separar sobrevive" "$(fns_v1)|$(leem_v1)" "0|-" "1|listar_pedidos_a_separar(text)"
sabota_post "$S4" "POS FALHOU: função v1 ou que lê o v1 ainda existe" "S4 PÓS (RPC v1 viva)"

# S5 função ALHEIA que lê o v1 (o que o pré-voo de prosrc procurou): a PÓS pega pelo prosrc, não pelo nome
S5="s/(-- 2\. Funções v1\.)/CREATE FUNCTION public.alheia_le_v1() RETURNS bigint LANGUAGE sql AS 'SELECT 1 FROM public.picking_events LIMIT 0' ;\n\$1/"
sabota_post "$S5" "alheia_le_v1" "S5 PÓS (função alheia que lê o v1)"

# S6 o v2 cai junto
S6="s/(-- PÓS: o estado inteiro)/DROP TABLE public.picking_leituras;\n\$1/"
sabota "$S6"
vermelho "S6 A4: v2 incompleto" "$(existe_rel "public.picking_eventos public.picking_leituras public.picking_linhas public.picking_tarefas")|$(P -tA -q -c "SELECT count(*) FROM public.picking_tarefas")" \
  "public.picking_eventos=true public.picking_leituras=true public.picking_linhas=true public.picking_tarefas=true|1" "*picking_leituras=false*"
P -q -c "CREATE TABLE IF NOT EXISTS public.picking_leituras(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), linha_id uuid REFERENCES public.picking_linhas(id));"
sabota_post "$S6" "POS FALHOU: tabela do picking v2 ausente: public.picking_leituras" "S6 PÓS (v2 ausente)"

# S7 PRE anti-deriva: outra mudança chegou à função antes desta (corpo vivo ≠ predecessor ≠ este)
restaura
perl -0pe 's/> 200 THEN/> 201 THEN/' "$M4B1" > "$RODADA/deriva.sql"
P -q -f "$RODADA/deriva.sql" >/dev/null 2>&1 || true
if P -q -f "$MIG" >/dev/null 2>"$RODADA/pre.err"; then bad "S7 PRE — aplicou sobre um corpo derivado"
elif grep -q "PRE FALHOU" "$RODADA/pre.err"; then ok "S7 PRE — abortou sobre corpo derivado, sem tocar o v1"
else bad "S7 PRE — abortou por OUTRO motivo: $(head -c 300 "$RODADA/pre.err")"; fi
eq "S7 nada mudou: o v1 continua lá (a transação inteira voltou)" "$(existe_rel "public.picking_tasks")|$(fns_v1)" "public.picking_tasks=true|4"

echo "-- controle: restaura, aplica a 0.4d REAL e a suíte volta a ficar verde --"
restaura
P -q -f "$MIG"
suite

echo
echo "PASS=$PASS FAIL=$FAIL (locale $LOCALE_TESTE)"
[ "$FAIL" -eq 0 ] || exit 1
echo "PROVA_PICKING_V1_APOSENTAR_OK"
