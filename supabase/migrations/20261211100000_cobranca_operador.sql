-- ============================================================
-- Operador de cobrança — login do financeiro com acesso à COBRANÇA sem virar gestão (programa "cobrança
-- HighRadius", PR A).
--
-- Problema: a fila de cobrança (/cobranca, out/2026) tem 0 uso em prod; quem cobra (o financeiro) não tem
-- login. O único jeito de alguém ver a fila de todas as donas era `pode_ver_carteira_completa` (master ou
-- commercial_role gerencial/estratégico/super_admin) — e `gerencial` também faz aprovador de exceção de
-- crédito (useExcecaoCredito.ts) e gestor no Radar. Não se mexe no enum `commercial_role`.
--
-- O que nasce:
--   1) public.cobranca_operador (user_id PK, ativo, concedido_por, nota) — 1 linha = 1 operador. RLS: o
--      próprio lê a sua linha; master lê todas; NINGUÉM escreve pelo PostgREST (único escritor: SQL do
--      master/founder no SQL Editor — passo-a-passo no PR).
--   2) private.cobranca_operador_ativo(uid): linha ativa E papel staff (employee/master). Exigir o papel faz o
--      desligamento (desligar_funcionario remove o employee) revogar o operador sem tocar naquela RPC, e uma
--      linha dada por engano a um customer não abre nada.
--   3) private.cobranca_par_em_cobranca(company, codigo): o par tem título vencido (régua da fila), título
--      D-2 (régua do dia) ou caso aberto. É o ESCOPO do operador — não a carteira toda.
--   4) cobranca_pode_agir: + operador ativo E par em cobrança (o registrar já passa por ela).
--   5) cobranca_fila / cobranca_regua_hoje: o operador vê (e `pode_agir`) os pares com vencido ou caso aberto /
--      a régua da empresa. O gate "exige staff" das RPCs NÃO muda.
--   Não muda: cobranca_caso_registrar (cancelar continua só gestão; a dona do caso segue a carteira, nunca o
--   operador), policies das tabelas cobranca_* (o front lê só pelas RPCs), coorte (só gestão).
--
-- Honestidade de escopo (revisão Fable, 10/12): isto ESCALA o operador dentro da cobrança (age em clientes de
-- qualquer dona); não reduz o que o papel `employee` já lê por RLS no resto do app (292 tabelas, inclusive
-- profiles e fin_contas_receber). Mínimo privilégio do employee é outro projeto.
--
-- Corpos de partida = pg_get_functiondef da PROD em 10/12/2026 (md5 do prosrc no PRE).
-- Caminho de apply: `bun run db:aplicar` (sem envelope — a transação é do executor).
-- Prova PG17: db/test-cobranca-fila.sh (bloco OP).
-- ============================================================

-- TRAVA, antes de ler: ALTER sem efeito (volatilidade VIVA) prende cada função até o COMMIT.
DO $trava$
BEGIN
  IF to_regprocedure('public.cobranca_pode_agir(uuid,text,bigint)') IS NOT NULL THEN
    ALTER FUNCTION public.cobranca_pode_agir(uuid, text, bigint) STABLE;
  END IF;
  IF to_regprocedure('public.cobranca_fila(text)') IS NOT NULL THEN
    ALTER FUNCTION public.cobranca_fila(text) STABLE;
  END IF;
  IF to_regprocedure('public.cobranca_regua_hoje(text)') IS NOT NULL THEN
    ALTER FUNCTION public.cobranca_regua_hoje(text) STABLE;
  END IF;
END
$trava$;

-- PRE anti-deriva: corpo vivo = predecessor lido da prod OU já este (re-run idempotente). Ausente ABORTA.
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.cobranca_pode_agir(uuid,text,bigint)', '7ad012b4b7ee387cdc5fb29f9d53ad93', 'f0311bbe62146d6ca92db4e261362de4'),
      ('public.cobranca_fila(text)',                  'd4a6720501fcc78f795092121c4e1eeb', 'ba716282690039f1d9fd9f0b3a6a9b51'),
      ('public.cobranca_regua_hoje(text)',            '0532f8de8b2c9603a511781ffbb747a7', '6cb742895b22881f09e820532ea3089c')
    ) AS t(fn, antes, depois)
  LOOP
    IF coalesce((SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.fn)), '-')
       NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo não é o predecessor lido da prod nem este — reler a prod antes de recriar', r.fn;
    END IF;
  END LOOP;
END
$pre$;

-- ------------------------------------------------------------
-- 1) Tabela de operadores (1 escritor: SQL do master)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.cobranca_operador (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  ativo boolean NOT NULL DEFAULT true,
  concedido_por uuid REFERENCES auth.users(id),
  nota text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.cobranca_operador ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.cobranca_operador FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.cobranca_operador TO authenticated;
GRANT ALL ON TABLE public.cobranca_operador TO service_role;

DROP POLICY IF EXISTS cobranca_operador_select ON public.cobranca_operador;
CREATE POLICY cobranca_operador_select ON public.cobranca_operador
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid())
         OR EXISTS (SELECT 1 FROM public.user_roles ur
                     WHERE ur.user_id = (SELECT auth.uid()) AND ur.role = 'master'::public.app_role));
DROP POLICY IF EXISTS cobranca_operador_service_all ON public.cobranca_operador;
CREATE POLICY cobranca_operador_service_all ON public.cobranca_operador
  FOR ALL USING ((SELECT auth.role()) = 'service_role');

-- ------------------------------------------------------------
-- 2) Helpers (fechados: só as SECDEF de cobrança os chamam, como dono)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.cobranca_operador_ativo(_uid uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  -- linha ativa E papel staff: o desligamento (remove o employee) revoga o operador junto. uid nulo ⇒ false.
  SELECT coalesce(
    _uid IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.cobranca_operador o WHERE o.user_id = _uid AND o.ativo)
    AND EXISTS (SELECT 1 FROM public.user_roles ur
                 WHERE ur.user_id = _uid AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)),
    false)
$fn$;
REVOKE ALL ON FUNCTION private.cobranca_operador_ativo(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.cobranca_operador_ativo(uuid) TO service_role;

CREATE OR REPLACE FUNCTION private.cobranca_par_em_cobranca(p_company text, p_codigo bigint)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  -- vencido pela régua da fila (ATRASADO, ou a vencer com vencimento passado), D-2 da régua do dia, ou caso aberto
  SELECT coalesce(
    EXISTS (SELECT 1 FROM public.fin_contas_receber r
             WHERE r.company = p_company AND r.omie_codigo_cliente = p_codigo
               AND r.saldo IS NOT NULL AND r.saldo <> 'NaN' AND r.saldo < 'Infinity' AND r.saldo > 0
               AND (r.status_titulo = 'ATRASADO'
                    OR (r.status_titulo IN ('A VENCER', 'VENCE HOJE')
                        AND r.data_vencimento <= (now() AT TIME ZONE 'America/Sao_Paulo')::date + 2)))
    OR EXISTS (SELECT 1 FROM public.cobranca_caso c
                WHERE c.company = p_company AND c.omie_codigo_cliente = p_codigo AND c.fechado_em IS NULL),
    false)
$fn$;
REVOKE ALL ON FUNCTION private.cobranca_par_em_cobranca(text, bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.cobranca_par_em_cobranca(text, bigint) TO service_role;

-- ------------------------------------------------------------
-- 3) Funções vivas recriadas (corpo da prod + o ramo do operador)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cobranca_pode_agir(p_uid uuid, p_company text, p_codigo bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  -- coalesce nos DOIS ramos: cliente sem dona dá `NULL = uid` ⇒ NULL, e `IF NOT NULL` não barra
  -- (fail-open silencioso — pego pela prova C3d). Sem dona ⇒ só a gestão age.
  SELECT p_uid IS NOT NULL AND (
    coalesce(private.pode_ver_carteira_completa(p_uid), false)
    OR coalesce(public.cobranca_dona(p_company, p_codigo) = p_uid, false)
    -- operador de cobrança: qualquer dona, mas SÓ par em cobrança (vencido, D-2 ou caso aberto)
    OR (coalesce(private.cobranca_operador_ativo(p_uid), false)
        AND coalesce(private.cobranca_par_em_cobranca(p_company, p_codigo), false))
  )
$function$;

CREATE OR REPLACE FUNCTION public.cobranca_fila(p_company text)
 RETURNS TABLE(company text, omie_codigo_cliente bigint, nome_cliente text, saldo_vencido numeric, n_vencidas integer, dias_vencido_max integer, faixa text, dona_user_id uuid, dona_nome text, caso_id uuid, estado text, proximo_contato_em date, nota_atual text, atualizado_em timestamp with time zone, promessa_id uuid, promessa_data date, promessa_valor numeric, promessa_situacao text, saldo_inicial_coorte numeric, n_titulos_coorte integer, saldo_atual_coorte numeric, coorte_corte_em date, ultimo_contato_em timestamp with time zone, n_contatos integer, pode_agir boolean, pode_quitar boolean, fechado_motivo text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_gestao boolean;
  v_operador boolean;
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_roles ur
        WHERE ur.user_id = v_uid AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'cobranca_fila: exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_company IS NULL OR p_company NOT IN ('oben', 'colacor', 'colacor_sc') THEN
    RAISE EXCEPTION 'cobranca_fila: empresa invalida' USING ERRCODE = '22023';
  END IF;
  v_gestao := coalesce(private.pode_ver_carteira_completa(v_uid), false);
  -- operador de cobrança (financeiro): vê e age SÓ nos pares com vencido ou caso aberto, de qualquer dona.
  v_operador := private.cobranca_operador_ativo(v_uid);

  RETURN QUERY
  WITH tit AS (
    -- Títulos da EMPRESA no MESMO recorte de `base` de v_ciclo_cr_titulos, filtrados ANTES de agregar
    -- (a view processava as 3 empresas e ~120k movimentações a cada chamada: 1,5 s quente, 13 s frio,
    -- acima do statement_timeout de 8 s — alertas 804–807, 05/12/2026).
    SELECT r.omie_codigo_cliente, r.nome_cliente, r.status_titulo, r.saldo, r.data_vencimento,
           -- `situacao IS NOT NULL` da view sem v_titulo_baixas: ambíguo, RECEBIDO na janela (paga OU
           -- paga_sem_baixa — preenchida com ou sem baixa) ou vencida_aberta. É o recorte do nome em `nomes`.
           (r.status_titulo IS NULL
            OR r.status_titulo NOT IN ('RECEBIDO', 'A VENCER', 'VENCE HOJE', 'ATRASADO', 'CANCELADO')
            OR (r.status_titulo = 'RECEBIDO' AND r.data_vencimento >= v_hoje - 365 AND r.data_vencimento < v_hoje)
            OR (r.saldo IS NOT NULL AND r.saldo <> 'NaN' AND r.saldo < 'Infinity' AND r.saldo > 0
                AND (r.status_titulo = 'ATRASADO'
                     OR (r.status_titulo IN ('A VENCER', 'VENCE HOJE') AND r.data_vencimento < v_hoje)))
           ) AS classificado
      FROM public.fin_contas_receber r
     WHERE r.company = p_company
       AND r.status_titulo IS DISTINCT FROM 'CANCELADO' AND r.valor_documento IS NOT NULL
       AND r.valor_documento <> 'NaN' AND r.valor_documento < 'Infinity' AND r.valor_documento > 0
       AND r.data_emissao IS NOT NULL AND r.data_vencimento IS NOT NULL
       AND r.data_vencimento >= r.data_emissao AND r.omie_codigo_cliente IS NOT NULL
  ),
  venc_agg AS (
    -- = `vencidas` da view (situacao 'vencida_aberta'). O `NOT tem_baixa` dela é sempre verdadeiro aqui:
    -- v_titulo_baixas só tem linha (CR) para status RECEBIDO/LIQUIDADO na MESMA linha (chave única
    -- company+omie_codigo_lancamento), e vencida_aberta exige ATRASADO/A VENCER/VENCE HOJE.
    SELECT t.omie_codigo_cliente, count(*)::integer AS n_vencidas, sum(t.saldo) AS saldo_vencido,
           max(v_hoje - t.data_vencimento) AS dias_vencido_max
      FROM tit t
     WHERE t.saldo IS NOT NULL AND t.saldo <> 'NaN' AND t.saldo < 'Infinity' AND t.saldo > 0
       AND (t.status_titulo = 'ATRASADO'
            OR (t.status_titulo IN ('A VENCER', 'VENCE HOJE') AND t.data_vencimento < v_hoje))
     GROUP BY t.omie_codigo_cliente
  ),
  venc AS (
    -- nome = a cascata de `nomes` da view (título → perfil vinculado → não vinculado)
    SELECT p_company AS company, a.omie_codigo_cliente,
           coalesce(
             (SELECT max(NULLIF(btrim(t2.nome_cliente), '')) FROM tit t2
               WHERE t2.omie_codigo_cliente = a.omie_codigo_cliente AND t2.classificado),
             (SELECT max(NULLIF(btrim(p1.name), '')) FROM public.omie_customer_account_map m
                JOIN public.profiles p1 ON p1.user_id = m.user_id
               WHERE m.account = p_company AND m.omie_codigo_cliente = a.omie_codigo_cliente),
             (SELECT max(coalesce(NULLIF(btrim(u.nome_fantasia), ''), NULLIF(btrim(u.razao_social), '')))
                FROM public.omie_clientes_nao_vinculados u
               WHERE u.empresa = p_company AND u.omie_codigo_cliente = a.omie_codigo_cliente)
           ) AS nome_cliente,
           a.saldo_vencido, a.n_vencidas, a.dias_vencido_max
      FROM venc_agg a
  ),
  casos AS (
    -- o caso ABERTO do par; sem aberto, o último CANCELADO pela gestão (para a fila não reapresentar o mesmo
    -- estoque como `a_contatar` — achado Codex código PR2 #9); quitado não entra (vencido de novo = episódio novo)
    SELECT DISTINCT ON (c.company, c.omie_codigo_cliente) c.*
      FROM public.cobranca_caso c
     WHERE c.company = p_company AND (c.fechado_em IS NULL OR c.fechado_motivo = 'cancelado_gestao')
     ORDER BY c.company, c.omie_codigo_cliente, (c.fechado_em IS NULL) DESC, c.fechado_em DESC
  ),
  pares AS (
    SELECT coalesce(ve.company, ca.company) AS company,
           coalesce(ve.omie_codigo_cliente, ca.omie_codigo_cliente) AS omie_codigo_cliente,
           coalesce(ve.nome_cliente, ca.nome_cliente) AS nome_cliente,
           ve.saldo_vencido, ve.n_vencidas, ve.dias_vencido_max,
           CASE WHEN ca.fechado_em IS NULL THEN ca.id END AS caso_id,
           CASE WHEN ca.fechado_em IS NULL THEN ca.estado END AS estado,
           ca.fechado_motivo,
           ca.proximo_contato_em, ca.nota_atual, ca.atualizado_em
      FROM venc ve
      FULL OUTER JOIN casos ca ON ca.omie_codigo_cliente = ve.omie_codigo_cliente
  ),
  com_dona AS (
    -- dona = carteira de HOJE (a de abertura fica no caso só como auditoria)
    SELECT p.*, public.cobranca_dona(p.company, p.omie_codigo_cliente) AS dona
      FROM pares p
  ),
  prom AS (
    SELECT DISTINCT ON (pr.caso_id) pr.caso_id, pr.id, pr.data_prometida, pr.valor, pr.saldo_na_criacao
      FROM public.cobranca_promessa pr
     WHERE pr.substituida_em IS NULL
     ORDER BY pr.caso_id, pr.criada_em DESC
  ),
  coorte AS (
    -- atual pelos MESMOS títulos congelados (regra vencida_aberta); título que sumiu da fonte ⇒ atual NULL (desconhecido)
    SELECT ct.company, ct.omie_codigo_cliente, sum(ct.saldo_inicial) AS saldo_inicial, count(*)::int AS n_titulos,
           CASE WHEN bool_and(r.id IS NOT NULL) THEN
             coalesce(sum(CASE WHEN r.status_titulo IN ('ATRASADO', 'A VENCER', 'VENCE HOJE') AND r.saldo IS NOT NULL
                                    AND r.saldo <> 'NaN' AND r.saldo < 'Infinity' AND r.saldo > 0
                                    AND r.data_vencimento < v_hoje THEN r.saldo ELSE 0 END), 0)
           END AS saldo_atual,
           min(co.corte_em) AS corte_em
      FROM public.cobranca_coorte_titulo ct
      JOIN public.cobranca_coorte co ON co.id = ct.coorte_id
      LEFT JOIN public.fin_contas_receber r ON r.company = ct.company AND r.omie_codigo_lancamento = ct.omie_codigo_lancamento
     WHERE ct.company = p_company
     GROUP BY ct.company, ct.omie_codigo_cliente
  ),
  contatos AS (
    SELECT e.caso_id, max(e.created_at) AS ultimo, count(*)::int AS n
      FROM public.cobranca_evento e WHERE e.tipo = 'contato'
     GROUP BY e.caso_id
  )
  SELECT d.company, d.omie_codigo_cliente, d.nome_cliente,
         d.saldo_vencido, d.n_vencidas, d.dias_vencido_max,
         CASE WHEN d.dias_vencido_max IS NULL THEN NULL
              WHEN d.dias_vencido_max <= 45 THEN '<=45d'
              WHEN d.dias_vencido_max <= 90 THEN '46-90d'
              ELSE '>90d' END AS faixa,
         d.dona, pf.name AS dona_nome,
         d.caso_id,
         coalesce(d.estado, CASE WHEN d.fechado_motivo = 'cancelado_gestao' THEN 'cancelado_gestao' END, 'a_contatar') AS estado,
         d.proximo_contato_em, d.nota_atual, d.atualizado_em,
         pm.id, pm.data_prometida, pm.valor,
         CASE WHEN pm.id IS NULL THEN NULL
              -- `saldo_caiu` (não "cumprida"): o saldo vencido caiu ≥ o prometido — pode ser recebimento, cancelamento ou
              -- renegociação; recebimento só se afirma com baixa (achado Codex código PR2 #3). Saldo desconhecido ⇒ não afirma.
              WHEN d.saldo_vencido IS NULL THEN CASE WHEN pm.data_prometida < v_hoje THEN 'vencida' ELSE 'aberta' END
              WHEN d.saldo_vencido <= pm.saldo_na_criacao - pm.valor THEN 'saldo_caiu'
              WHEN pm.data_prometida < v_hoje THEN 'vencida'
              ELSE 'aberta' END AS promessa_situacao,
         co.saldo_inicial, co.n_titulos, co.saldo_atual, co.corte_em,
         ct.ultimo, coalesce(ct.n, 0),
         (v_gestao OR d.dona = v_uid OR (v_operador AND (d.saldo_vencido IS NOT NULL OR d.caso_id IS NOT NULL))) AS pode_agir,
         (d.caso_id IS NOT NULL AND public.cobranca_quitacao_ok(d.company, d.omie_codigo_cliente)) AS pode_quitar,
         d.fechado_motivo
    FROM com_dona d
    LEFT JOIN public.profiles pf ON pf.user_id = d.dona
    LEFT JOIN prom pm ON pm.caso_id = d.caso_id
    LEFT JOIN coorte co ON co.omie_codigo_cliente = d.omie_codigo_cliente
    LEFT JOIN contatos ct ON ct.caso_id = d.caso_id
   WHERE v_gestao OR d.dona = v_uid OR (v_operador AND (d.saldo_vencido IS NOT NULL OR d.caso_id IS NOT NULL))
   ORDER BY CASE WHEN d.dias_vencido_max IS NULL THEN 3 WHEN d.dias_vencido_max <= 45 THEN 0 WHEN d.dias_vencido_max <= 90 THEN 1 ELSE 2 END,
            d.saldo_vencido DESC NULLS LAST;
END;
$function$;

CREATE OR REPLACE FUNCTION public.cobranca_regua_hoje(p_company text)
 RETURNS TABLE(marco text, company text, omie_codigo_cliente bigint, nome_cliente text, omie_codigo_lancamento bigint, numero_documento text, data_vencimento date, saldo numeric, telefone text, dona_user_id uuid, caso_id uuid, estado text, pode_agir boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_gestao boolean;
  v_operador boolean;
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_roles ur
        WHERE ur.user_id = v_uid AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'cobranca_regua_hoje: exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_company IS NULL OR p_company NOT IN ('oben', 'colacor', 'colacor_sc') THEN
    RAISE EXCEPTION 'cobranca_regua_hoje: empresa invalida' USING ERRCODE = '22023';
  END IF;
  v_gestao := coalesce(private.pode_ver_carteira_completa(v_uid), false);
  -- operador de cobrança: a régua inteira da empresa (todo marco é vencido ou D-2 — escopo de cobrança).
  v_operador := private.cobranca_operador_ativo(v_uid);

  RETURN QUERY
  WITH tit AS (
    SELECT CASE WHEN r.data_vencimento = v_hoje + 2 THEN 'D-2'
                WHEN r.data_vencimento = v_hoje - 1 THEN 'D+1'
                WHEN r.data_vencimento = v_hoje - 7 THEN 'D+7' END AS marco,
           r.company, r.omie_codigo_cliente, r.nome_cliente, r.omie_codigo_lancamento,
           coalesce(nullif(btrim(r.numero_documento_fiscal), ''), nullif(btrim(r.numero_documento), '')) AS numero_documento,
           r.data_vencimento, r.saldo
      FROM public.fin_contas_receber r
     WHERE r.company = p_company
       AND r.saldo > 0
       AND ((r.data_vencimento = v_hoje + 2 AND r.status_titulo IN ('A VENCER', 'VENCE HOJE'))
            OR (r.data_vencimento < v_hoje AND r.status_titulo IN ('ATRASADO', 'A VENCER', 'VENCE HOJE')))
       AND r.data_vencimento IN (v_hoje + 2, v_hoje - 1, v_hoje - 7)
  ),
  com_dona AS (
    SELECT t.*, public.cobranca_dona(t.company, t.omie_codigo_cliente) AS dona,
           (SELECT nullif(btrim(pf.phone), '') FROM public.omie_customer_account_map m
              JOIN public.profiles pf ON pf.user_id = m.user_id
             WHERE m.account = t.company AND m.omie_codigo_cliente = t.omie_codigo_cliente
             ORDER BY pf.updated_at DESC NULLS LAST LIMIT 1) AS telefone,
           -- nome_resolvido: as MESMAS três fontes de `v_ciclo_cliente_resumo` (fila), na mesma ordem.
           coalesce(
             nullif(btrim(t.nome_cliente), ''),
             (SELECT max(nullif(btrim(p.name), '')) FROM public.omie_customer_account_map m
                JOIN public.profiles p ON p.user_id = m.user_id
               WHERE m.account = t.company AND m.omie_codigo_cliente = t.omie_codigo_cliente),
             (SELECT max(coalesce(nullif(btrim(u.nome_fantasia), ''), nullif(btrim(u.razao_social), '')))
                FROM public.omie_clientes_nao_vinculados u
               WHERE u.empresa = t.company AND u.omie_codigo_cliente = t.omie_codigo_cliente)
           ) AS nome_resolvido
      FROM tit t
  )
  SELECT d.marco, d.company, d.omie_codigo_cliente, d.nome_resolvido, d.omie_codigo_lancamento, d.numero_documento,
         d.data_vencimento, d.saldo, d.telefone, d.dona, c.id, c.estado, (v_gestao OR d.dona = v_uid OR v_operador)
    FROM com_dona d
    LEFT JOIN public.cobranca_caso c ON c.company = d.company AND c.omie_codigo_cliente = d.omie_codigo_cliente AND c.fechado_em IS NULL
   WHERE v_gestao OR d.dona = v_uid OR v_operador
   ORDER BY CASE d.marco WHEN 'D+7' THEN 0 WHEN 'D+1' THEN 1 ELSE 2 END, d.saldo DESC;
END;
$function$;

-- PÓS: corpos = estes, SECDEF + search_path vazio, ACL intacta, helpers fechados, tabela com RLS e sem escrita.
DO $pos$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.cobranca_pode_agir(uuid,text,bigint)', 'f0311bbe62146d6ca92db4e261362de4', false),
      ('public.cobranca_fila(text)',                  'ba716282690039f1d9fd9f0b3a6a9b51', true),
      ('public.cobranca_regua_hoje(text)',            '6cb742895b22881f09e820532ea3089c', true)
    ) AS t(fn, md5, auth_exec)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                    WHERE p.oid = to_regprocedure(r.fn) AND md5(p.prosrc) = r.md5
                      AND p.prosecdef AND p.provolatile = 's' AND p.proconfig = ARRAY['search_path=""']) THEN
      RAISE EXCEPTION 'POS FALHOU: % não é o corpo desta migration (ou perdeu SECDEF/STABLE/search_path)', r.fn;
    END IF;
    IF has_function_privilege('authenticated', to_regprocedure(r.fn), 'EXECUTE') <> r.auth_exec THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de authenticated em % mudou (esperado %)', r.fn, r.auth_exec;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.fn), 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: anon ganhou EXECUTE em %', r.fn;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'private.cobranca_operador_ativo(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.cobranca_operador_ativo(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.cobranca_par_em_cobranca(text,bigint)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.cobranca_par_em_cobranca(text,bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: helper do operador aberto para authenticated/anon (vira oráculo)';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.cobranca_operador'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: cobranca_operador sem RLS';
  END IF;
  IF has_table_privilege('authenticated', 'public.cobranca_operador', 'INSERT')
     OR has_table_privilege('authenticated', 'public.cobranca_operador', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.cobranca_operador', 'DELETE')
     OR has_table_privilege('anon', 'public.cobranca_operador', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: cobranca_operador gravável pelo PostgREST (ou legível por anon) — o escritor único é o SQL do master';
  END IF;
END
$pos$;
