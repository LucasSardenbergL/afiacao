-- ============================================================
-- cobranca_fila — idade do vencido por cliente: dívida antiga à parte + parcela recente (programa "cobrança
-- HighRadius", PR B; as colunas da parcela recente servem o PR C).
--
-- Medido na prod em 10/12/2026 (psql-ro): 632 títulos vencidos, R$ 394 mil, 201 clientes. 130 títulos
-- (R$ 86 mil, 22 clientes) têm mais de 2 anos. Pelo vencido MAIS RECENTE de cada cliente, 31 clientes
-- (R$ 89 mil) têm TODO o vencido acima de 180 dias. A fila do dia começava pela faixa do título mais VELHO
-- (dias_vencido_max), então um cliente misto (R$ 20 mil de 2019 + R$ 300 de ontem) caía em ">90d" e subia pelo saldo.
--
-- Colunas novas (no FIM, como pede o RETURNS TABLE):
--   dias_vencido_min        idade do vencido mais recente
--   saldo_vencido_antigo    parcela do saldo vencido há > 180 d (0 calculado quando o cliente tem vencido e nada antigo)
--   dias_vencido_max_ativo  idade do vencido mais velho dentro de 180 d (NULL = tudo é antigo) → faixa da fila do dia
--   saldo_vencido_recente   parcela vencida há ≤ 7 d (p90 do atraso pagamento→baixa no Omie = 7 d; PR C avisa)
--   divida_antiga           todo o vencido > 180 d E sem caso aberto (caso/promessa em curso vence a idade)
-- Corte 180 d = régua fiscal de perda; decidido com a revisão Fable (365 d mudaria só 6 clientes / R$ 1,9 mil).
-- As colunas antigas NÃO mudam de semântica (`faixa` segue por dias_vencido_max: placar da Visão do CEO).
--
-- RETURNS TABLE muda ⇒ DROP + CREATE (CREATE OR REPLACE não troca OUT params). O DROP reseta o ACL e a ACL padrão
-- de `public` na prod dá EXECUTE ao anon em função nova ⇒ REVOKE de PUBLIC e anon e GRANT explícito, conferidos
-- na PÓS por has_function_privilege. Sem dependentes (pg_depend = 0 em 10/12).
-- Corpo de partida = pg_get_functiondef da PROD depois do PR A (#4584, operador de cobrança). A PÓS confere
-- que o ramo do operador sobreviveu.
-- Caminho de apply: `bun run db:aplicar` (sem envelope — a transação é do executor).
-- Prova PG17: db/test-cobranca-fila.sh (bloco DA).
-- ============================================================

-- TRAVA, antes de ler: ALTER sem efeito (volatilidade VIVA) prende a função até o COMMIT.
DO $trava$
BEGIN
  IF to_regprocedure('public.cobranca_fila(text)') IS NOT NULL THEN
    ALTER FUNCTION public.cobranca_fila(text) STABLE;
  END IF;
END
$trava$;

-- PRE anti-deriva: corpo vivo = o do PR A OU já este (re-run idempotente). Ausente ABORTA.
DO $pre$
BEGIN
  IF coalesce((SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.cobranca_fila(text)')), '-')
     NOT IN ('ba716282690039f1d9fd9f0b3a6a9b51', '085a31a939a99465c223f8cdf1b87006') THEN
    RAISE EXCEPTION 'PRE FALHOU: cobranca_fila vivo não é o do PR A (operador) nem este — reler a prod antes de recriar';
  END IF;
END
$pre$;

DROP FUNCTION public.cobranca_fila(text);

CREATE FUNCTION public.cobranca_fila(p_company text)
 RETURNS TABLE(company text, omie_codigo_cliente bigint, nome_cliente text, saldo_vencido numeric, n_vencidas integer, dias_vencido_max integer, faixa text, dona_user_id uuid, dona_nome text, caso_id uuid, estado text, proximo_contato_em date, nota_atual text, atualizado_em timestamp with time zone, promessa_id uuid, promessa_data date, promessa_valor numeric, promessa_situacao text, saldo_inicial_coorte numeric, n_titulos_coorte integer, saldo_atual_coorte numeric, coorte_corte_em date, ultimo_contato_em timestamp with time zone, n_contatos integer, pode_agir boolean, pode_quitar boolean, fechado_motivo text, dias_vencido_min integer, saldo_vencido_antigo numeric, dias_vencido_max_ativo integer, saldo_vencido_recente numeric, divida_antiga boolean)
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
           max(v_hoje - t.data_vencimento) AS dias_vencido_max,
           -- PR B/C do programa "cobrança HighRadius": idade do vencido por cliente. Os 0 abaixo são CALCULADOS
           -- (o cliente tem vencido e nenhum na janela), não ausência — sem vencido a linha nem existe.
           min(v_hoje - t.data_vencimento) AS dias_vencido_min,
           coalesce(sum(t.saldo) FILTER (WHERE v_hoje - t.data_vencimento > 180), 0) AS saldo_antigo,
           max(v_hoje - t.data_vencimento) FILTER (WHERE v_hoje - t.data_vencimento <= 180) AS dias_max_ativo,
           coalesce(sum(t.saldo) FILTER (WHERE v_hoje - t.data_vencimento <= 7), 0) AS saldo_recente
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
           a.saldo_vencido, a.n_vencidas, a.dias_vencido_max,
           a.dias_vencido_min, a.saldo_antigo, a.dias_max_ativo, a.saldo_recente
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
           ve.dias_vencido_min, ve.saldo_antigo, ve.dias_max_ativo, ve.saldo_recente,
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
         d.fechado_motivo,
         d.dias_vencido_min, d.saldo_antigo, d.dias_max_ativo, d.saldo_recente,
         -- dívida antiga = TODO o vencido > 180 d (régua fiscal de perda) e NINGUÉM trabalhando o caso: caso aberto
         -- (inclui promessa) vence a idade e segue na fila do dia (revisão Fable, 10/12/2026).
         coalesce(d.dias_vencido_min > 180 AND d.caso_id IS NULL, false) AS divida_antiga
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

REVOKE ALL ON FUNCTION public.cobranca_fila(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cobranca_fila(text) TO authenticated, service_role;

-- PÓS: corpo = este, SECDEF + STABLE + search_path vazio, ramo do operador vivo, ACL refeita.
DO $pos$
DECLARE
  v_oid oid := to_regprocedure('public.cobranca_fila(text)');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = v_oid AND md5(p.prosrc) = '085a31a939a99465c223f8cdf1b87006'
                    AND p.prosecdef AND p.provolatile = 's' AND p.proconfig = ARRAY['search_path=""']) THEN
    RAISE EXCEPTION 'POS FALHOU: cobranca_fila não é o corpo desta migration (ou perdeu SECDEF/STABLE/search_path)';
  END IF;
  IF position('private.cobranca_operador_ativo(v_uid)' IN (SELECT p.prosrc FROM pg_catalog.pg_proc p WHERE p.oid = v_oid)) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: o ramo do operador de cobrança (PR A) sumiu da fila';
  END IF;
  IF NOT has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated sem EXECUTE em cobranca_fila — a fila some para o staff';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a WHERE p.oid = v_oid AND a.grantee = 0) THEN
    RAISE EXCEPTION 'POS FALHOU: anon/PUBLIC com EXECUTE em cobranca_fila (o DROP reseta o ACL; a ACL padrão dá ao anon)';
  END IF;
END
$pos$;
