-- ============================================================
-- cobranca_fila — vencidos lidos DIRETO de fin_contas_receber da empresa (perf, semântica idêntica)
--
-- Incidente: alertas 804–807 (05/12/2026 21:00) "fetchAllPages(cobranca_fila …): página 0 perdida",
-- categoria timeout (57014, statement_timeout=8s do authenticated). PostHog: 89/46/79/16 timeouts por
-- dia em 02–05/12, persistindo DEPOIS do #4462 (nomes MATERIALIZED) e do #4474 (1 chave por empresa).
--
-- Causa (EXPLAIN ANALYZE na prod): o `venc` lia public.v_ciclo_cliente_resumo, cuja CTE `t` é
-- referenciada várias vezes → materializada → o filtro de empresa NÃO desce. Cada chamada processava
-- as 3 empresas inteiras, incluindo v_titulo_baixas sobre ~120k fin_movimentacoes: 1,5 s com cache
-- quente, 13,3 s com cache FRIO (oben). A home dispara as 3 empresas em paralelo.
--
-- Correção: só o CTE `venc` muda; o resto do corpo é o prosrc VIVO da prod (md5
-- 9260d0c342d97e026eb2629231433179). O novo `venc` reproduz `vencidas` + `nomes` da view para UMA
-- empresa. O `NOT tem_baixa` de vencida_aberta é sempre verdadeiro e por isso sai: v_titulo_baixas só
-- tem linha CR para status RECEBIDO/LIQUIDADO na MESMA linha (chave única company+lancamento), e
-- vencida_aberta exige ATRASADO / A VENCER / VENCE HOJE. O nome agrega só as linhas que a view
-- CLASSIFICA (coluna `classificado` = situacao IS NOT NULL sem a baixa: RECEBIDO na janela é paga ou
-- paga_sem_baixa, preenchida nos dois casos) — achado da revisão adversarial (Caminho B, sem Codex).
--
-- Equivalência provada na prod (read-only, 06/12): (novo EXCEPT ALL view) = 0 e (view EXCEPT ALL
-- novo) = 0 nas 204 linhas (oben 101 · colacor 62 · colacor_sc 41), as 6 colunas do `venc`. Tempo
-- do `venc`: 31 ms (oben) / 60 ms (colacor), ~1.500 buffers, contra 1,5 s / 13 s.
-- A view NÃO muda (outros consumidores: cobranca_regua_hoje, cobranca_caso_registrar,
-- fin_ciclo_cliente_resumo). CREATE OR REPLACE preserva ACL/dono; assinatura e RETURNS idênticos.
--
-- Caminho de apply: `bun run db:aplicar` (sem envelope — a transação é do executor).
-- ============================================================

-- TRAVA, antes de ler: ALTER sem efeito (volatilidade VIVA) prende a função até o COMMIT.
DO $trava$
BEGIN
  IF to_regprocedure('public.cobranca_fila(text)') IS NOT NULL THEN
    ALTER FUNCTION public.cobranca_fila(text) STABLE;
  END IF;
END
$trava$;

-- PRE anti-deriva: corpo vivo = predecessor revisado OU já este (re-run idempotente). Ausente ABORTA.
DO $pre$
DECLARE
  v_md5 text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.cobranca_fila(text)'));
BEGIN
  IF v_md5 IS NULL OR v_md5 NOT IN ('9260d0c342d97e026eb2629231433179', 'd4a6720501fcc78f795092121c4e1eeb') THEN
    RAISE EXCEPTION 'PRE FALHOU: cobranca_fila vivo (md5 %) não é o predecessor revisado nem este — reler a prod antes de recriar', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.cobranca_fila(p_company text)
 RETURNS TABLE(company text, omie_codigo_cliente bigint, nome_cliente text, saldo_vencido numeric, n_vencidas integer, dias_vencido_max integer, faixa text, dona_user_id uuid, dona_nome text, caso_id uuid, estado text, proximo_contato_em date, nota_atual text, atualizado_em timestamp with time zone, promessa_id uuid, promessa_data date, promessa_valor numeric, promessa_situacao text, saldo_inicial_coorte numeric, n_titulos_coorte integer, saldo_atual_coorte numeric, coorte_corte_em date, ultimo_contato_em timestamp with time zone, n_contatos integer, pode_agir boolean, pode_quitar boolean, fechado_motivo text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_gestao boolean;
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
         (v_gestao OR d.dona = v_uid) AS pode_agir,
         (d.caso_id IS NOT NULL AND public.cobranca_quitacao_ok(d.company, d.omie_codigo_cliente)) AS pode_quitar,
         d.fechado_motivo
    FROM com_dona d
    LEFT JOIN public.profiles pf ON pf.user_id = d.dona
    LEFT JOIN prom pm ON pm.caso_id = d.caso_id
    LEFT JOIN coorte co ON co.omie_codigo_cliente = d.omie_codigo_cliente
    LEFT JOIN contatos ct ON ct.caso_id = d.caso_id
   WHERE v_gestao OR d.dona = v_uid
   ORDER BY CASE WHEN d.dias_vencido_max IS NULL THEN 3 WHEN d.dias_vencido_max <= 45 THEN 0 WHEN d.dias_vencido_max <= 90 THEN 1 ELSE 2 END,
            d.saldo_vencido DESC NULLS LAST;
END;
$function$;

-- PÓS: corpo = este, SECURITY DEFINER + search_path vazio + STABLE, sem ler a view, ACL intacta.
DO $pos$
DECLARE
  v_oid oid := to_regprocedure('public.cobranca_fila(text)');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND md5(p.prosrc) = 'd4a6720501fcc78f795092121c4e1eeb') THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de cobranca_fila não é o desta migration';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND p.prosecdef AND p.provolatile = 's'
                    AND p.proconfig = ARRAY['search_path=""']) THEN
    RAISE EXCEPTION 'POS FALHOU: cobranca_fila perdeu SECURITY DEFINER / STABLE / search_path vazio';
  END IF;
  IF position('v_ciclo_cliente_resumo' IN (SELECT p.prosrc FROM pg_catalog.pg_proc p WHERE p.oid = v_oid)) > 0 THEN
    RAISE EXCEPTION 'POS FALHOU: cobranca_fila ainda lê v_ciclo_cliente_resumo — o timeout volta';
  END IF;
  IF NOT has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated perdeu EXECUTE em cobranca_fila — a fila some para o staff';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: anon ganhou EXECUTE em cobranca_fila';
  END IF;
END
$pos$;
