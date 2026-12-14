-- ============================================================================================================
-- K5 · opção A — saldo por lote do Omie (snapshot diário) + view de integridade de lote
-- Desenho: docs/superpowers/specs/2026-12-14-picking-k5-integridade-lote-design.md (§3 invariantes, §4 opção A)
-- Contrato medido do Omie: docs/superpowers/specs/2026-12-13-picking-f1-contrato-lote-omie.md (§2 ListarLotes)
--
-- Migration MANUAL (custom não auto-aplica no Lovable): colar no SQL Editor. Por isso vem com BEGIN/COMMIT —
-- a postcondição no fim aborta o Run inteiro se algo não pegou.
--
-- O QUE CRIA
--   1. omie_lote_captura  — cabeçalho do snapshot, 1 linha por empresa. Distingue "nunca capturado" de
--                           "capturado e vazio" (a Colacor responde 1010 = zero lotes): ausente ≠ zero.
--   2. omie_lote_produto  — os produtos da captura: os que o ListarLotes listou (inclusive os SEM lote: a Oben
--                           lista 60, 43 com lote; `listado = true`) e os que têm flag 'S' no cadastro mas NÃO
--                           foram listados (`listado = false`). Guarda, do MESMO instante, o estoque do produto e
--                           o flag do cadastro: L4, L8 e L10 comparam fotos do mesmo momento.
--   3. omie_lote_saldo    — o saldo por empresa × lote × local. É a fundação do F2.
--   4. omie_lote_snapshot_substituir(...) — o ÚNICO escritor das três tabelas. Troca o snapshot da empresa
--      numa transação só. A edge `omie-sync-lotes` só chama esta função depois que a listagem fechou
--      completa (até a página 1010); listagem parcial nunca chega aqui, então o snapshot anterior fica.
--      O estoque do produto e o carimbo do último sync de estoque são lidos AQUI DENTRO, na mesma
--      transação da gravação — é o "mesmo instante" que o L1 exige.
--   5. estoque_lote_integridade (view, security_invoker=on) — por empresa e invariante (L1..L10):
--      numerador, denominador, incomparáveis, classe e situação.
--   6. cron `omie-sync-lotes-diario` 09:15 UTC (06:15 BRT, fora do expediente: entre o sync de estoque das
--      08:15 UTC e o das 10:15 UTC não há venda, então o saldo do lote e o estoque contam a mesma história).
--
-- REGRAS
--   - Campo que o Omie não mandou fica NULL, nunca 0. Texto vazio ("" em cNumLote/cCodAgregacao/cObs) é
--     "não informado" ⇒ NULL.
--   - Comparação decimal com tolerância de 0,0005 (há saldo fracionário: 1,62 e 0,81).
--   - Frescor (L1, L4, L8): o lote e o estoque vêm de syncs diferentes. Só são comparáveis se a captura do
--     lote e o último sync de estoque LIMPO forem do MESMO DIA em America/Sao_Paulo. "Limpo" = linha de
--     sync_reprocess_log 'inventory' da MESMA empresa com status 'complete', SEM error_message e sem marca de
--     enumeração degradada no metadata (zeramento_pulado/zeramento_nulos_pulado/zeramento_erro/falhas_chunk,
--     itens_ilegiveis > 0): o escritor marca 'complete' mesmo nesses casos. O carimbo é o INÍCIO desse run — é
--     quando o escritor fixa a data da posição, então um run que atravessa a meia-noite conta pelo dia em
--     que começou. Fora disso o
--     item é "incomparável" — nunca "ok". Sem item decidido ⇒ numerador NULL (um "0/43" não medido seria
--     fabricação). Limite conhecido: o carimbo é por empresa, não por produto.
--   - Flag de lote (metadata->>'produto_lote') fora de 'S'/'N' é "não informado": não entra no conjunto com
--     flag nem no sem flag, e conta no L9.
--
-- PRÉ-VOO PROD (psql-ro, 2026-12-14): PG 17.6; as 3 tabelas, a função e a view NÃO existem; omie_products
-- tem UNIQUE (omie_codigo_produto, account) e `estoque numeric NULL`; sync_reprocess_log 'inventory' Oben
-- roda 'complete' a cada 2h nos :15 das horas pares UTC; nenhum cron com nome `omie-sync-lotes%`;
-- omie_products.metadata ainda SEM a chave produto_lote (edges do #4670 não deployadas) ⇒ até elas
-- rodarem, L4/L8/L10 saem incomparáveis e o L9 mostra 0% de cobertura — é o esperado.
--
-- REVISÃO CODEX (2026-12-14, rodada 1, REPROVA → corrigido aqui): guarda monotônica pelo INÍCIO da coleta
-- (edge); frescor só com run limpo, pelo início do run; flag e estoque de L4/L8/L10 capturados no mesmo
-- instante, incluindo flag 'S' não listado; numerador NULL pela contagem explícita de itens decididos;
-- L9 publica a COBERTURA (linhas com flag informado), como no desenho.
-- RODADA 2 (REPROVA → corrigido): UUID da captura para reconciliar; cadastro e carimbo lidos num ÚNICO comando;
-- run de estoque com marca de enumeração degradada não vale como frescor; lock_timeout de 10 s na troca.
-- RODADA 3 (APROVA COM CORREÇÕES → corrigido): CAS recusado / catálogo adiado também não valem como frescor.
-- ============================================================================================================

BEGIN;

-- ── 1. Cabeçalho do snapshot ───────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.omie_lote_captura (
  account                 text        PRIMARY KEY CHECK (account IN ('oben', 'colacor')),
  -- UUID da coleta (gerado pela edge): identifica a execução que gravou, para reconciliar transporte ambíguo.
  id_captura              uuid        NOT NULL,
  capturado_em            timestamptz NOT NULL,
  -- INÍCIO do último sync de estoque LIMPO da empresa no instante da gravação (ver REGRAS). NULL = desconhecido
  -- ⇒ L1/L4/L8 incomparáveis.
  estoque_sincronizado_em timestamptz,
  n_paginas               integer     NOT NULL CHECK (n_paginas >= 1),
  n_produtos              integer     NOT NULL CHECK (n_produtos >= 0),
  n_lotes                 integer     NOT NULL CHECK (n_lotes >= 0),
  versao_edge             text,
  gravado_em              timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.omie_lote_captura IS
  'Cabeçalho do snapshot do ListarLotes por empresa (K5/F2). Linha ausente = nunca capturado (≠ zero lotes). '
  'Único escritor: omie_lote_snapshot_substituir().';

-- ── 2. Produtos listados pelo ListarLotes ──────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.omie_lote_produto (
  account                    text        NOT NULL REFERENCES public.omie_lote_captura(account) ON DELETE CASCADE,
  n_cod_prod                 bigint      NOT NULL,
  c_cod_int_prod             text,
  c_cod_produto              text,
  -- true = listado pelo ListarLotes; false = flag 'S' no cadastro e ausente da listagem (só existe para L4/L8/L10).
  listado                    boolean     NOT NULL,
  -- metadata->>'produto_lote' do cadastro no instante da captura; NULL = não informado ou fora do catálogo.
  flag_na_captura            text        CHECK (flag_na_captura IN ('S', 'N')),
  -- omie_products.estoque no instante da captura (NULL = produto fora do catálogo ou estoque desconhecido).
  estoque_produto_na_captura numeric,
  capturado_em               timestamptz NOT NULL,
  PRIMARY KEY (account, n_cod_prod),
  CHECK (listado OR flag_na_captura = 'S')
);

COMMENT ON TABLE public.omie_lote_produto IS
  'Produtos da última captura completa: listados pelo ListarLotes (listado=true, inclusive sem lote) e flag S '
  'do cadastro não listados (listado=false). Flag e estoque do mesmo instante (K5/F2). '
  'Único escritor: omie_lote_snapshot_substituir().';

-- ── 3. Saldo por empresa × lote × local ────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.omie_lote_saldo (
  account                    text        NOT NULL,
  n_id_lote                  bigint      NOT NULL,
  n_id_local                 bigint      NOT NULL,
  n_cod_prod                 bigint      NOT NULL,
  c_num_lote                 text,
  d_fabricacao               date,
  d_validade                 date,
  n_quant_entrada            numeric,
  n_quant_saida              numeric,
  n_saldo_lote               numeric,
  n_quant_reservada          numeric,
  n_quant_disponivel         numeric,
  c_cod_agregacao            text,
  c_obs                      text,
  estoque_produto_na_captura numeric,
  capturado_em               timestamptz NOT NULL,
  PRIMARY KEY (account, n_id_lote, n_id_local),
  FOREIGN KEY (account, n_cod_prod) REFERENCES public.omie_lote_produto(account, n_cod_prod) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_omie_lote_saldo_produto ON public.omie_lote_saldo (account, n_cod_prod);

COMMENT ON TABLE public.omie_lote_saldo IS
  'Saldo por lote × local do Omie (ListarLotes), snapshot da última captura completa (K5; fundação do F2). '
  'Campo ausente = NULL, nunca 0. Único escritor: omie_lote_snapshot_substituir().';

-- ── RLS: staff lê; escrita só pela função (service_role) ───────────────────────────────────────────────
ALTER TABLE public.omie_lote_captura ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.omie_lote_produto ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.omie_lote_saldo   ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "omie_lote_captura_select_staff" ON public.omie_lote_captura;
CREATE POLICY "omie_lote_captura_select_staff" ON public.omie_lote_captura FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)
              OR public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

DROP POLICY IF EXISTS "omie_lote_produto_select_staff" ON public.omie_lote_produto;
CREATE POLICY "omie_lote_produto_select_staff" ON public.omie_lote_produto FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)
              OR public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

DROP POLICY IF EXISTS "omie_lote_saldo_select_staff" ON public.omie_lote_saldo;
CREATE POLICY "omie_lote_saldo_select_staff" ON public.omie_lote_saldo FOR SELECT TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)
              OR public.has_role((SELECT auth.uid()), 'employee'::public.app_role)));

-- Sem policy de escrita: authenticated não escreve. Os grants de escrita saem também (defesa em
-- profundidade contra uma policy permissiva futura); anon não enxerga nada.
REVOKE ALL ON public.omie_lote_captura, public.omie_lote_produto, public.omie_lote_saldo FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.omie_lote_captura, public.omie_lote_produto, public.omie_lote_saldo FROM authenticated;
GRANT SELECT ON public.omie_lote_captura, public.omie_lote_produto, public.omie_lote_saldo TO authenticated;
GRANT ALL ON public.omie_lote_captura, public.omie_lote_produto, public.omie_lote_saldo TO service_role;

-- ── 4. Escritor único: troca atômica do snapshot da empresa ────────────────────────────────────────────
-- p_id_captura: UUID gerado pela edge por coleta — é como ela reconcilia um desfecho de transporte ambíguo
--               (o carimbo de tempo não identifica uma execução: duas podem começar no mesmo milissegundo).
-- p_capturado_em: INÍCIO da coleta na edge; ordena as capturas (guarda monotônica).
-- p_produtos: [{"n_cod_prod":..,"c_cod_int_prod":..,"c_cod_produto":..}, ...]
-- p_lotes:    [{"n_id_lote":..,"n_id_local":..,"n_cod_prod":..,"c_num_lote":..,"d_fabricacao":"aaaa-mm-dd",
--               "d_validade":..,"n_quant_entrada":..,"n_quant_saida":..,"n_saldo_lote":..,
--               "n_quant_reservada":..,"n_quant_disponivel":..,"c_cod_agregacao":..,"c_obs":..}, ...]
-- A edge já normaliza (ausente/vazio ⇒ null, data dd/mm/aaaa ⇒ ISO). Aqui o cast tipado do
-- jsonb_to_recordset é a 2ª barreira: valor fora do tipo ABORTA a troca e o snapshot anterior fica.
-- lock_timeout: a espera pela troca concorrente da mesma empresa é limitada (55P03), para caber no relógio
-- do cron.
CREATE OR REPLACE FUNCTION public.omie_lote_snapshot_substituir(
  p_account      text,
  p_id_captura   uuid,
  p_capturado_em timestamptz,
  p_paginas      integer,
  p_produtos     jsonb,
  p_lotes        jsonb,
  p_versao_edge  text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
SET lock_timeout = '10s'
AS $fn$
DECLARE
  v_anterior   timestamptz;
  v_estoque_em timestamptz;
  v_produtos   integer;
  v_lotes      integer;
BEGIN
  IF p_account IS NULL OR p_account NOT IN ('oben', 'colacor') THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: empresa inválida (%)', p_account USING ERRCODE = '22023';
  END IF;
  IF p_id_captura IS NULL THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: id_captura ausente' USING ERRCODE = '22023';
  END IF;
  IF p_capturado_em IS NULL OR p_capturado_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: capturado_em inválido (%)', p_capturado_em USING ERRCODE = '22023';
  END IF;
  IF p_paginas IS NULL OR p_paginas < 1 THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: n_paginas inválido (%)', p_paginas USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_produtos) IS DISTINCT FROM 'array' OR jsonb_typeof(p_lotes) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: produtos e lotes precisam ser arrays JSON' USING ERRCODE = '22023';
  END IF;

  -- Uma troca por empresa de cada vez; e um run mais VELHO que termina depois não sobrescreve o mais novo.
  PERFORM pg_advisory_xact_lock(hashtext('omie_lote_snapshot:' || p_account));
  SELECT capturado_em INTO v_anterior FROM public.omie_lote_captura WHERE account = p_account;
  IF v_anterior IS NOT NULL AND v_anterior >= p_capturado_em THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: já existe captura igual ou mais nova (% >= %)', v_anterior, p_capturado_em
      USING ERRCODE = '55000';
  END IF;

  INSERT INTO public.omie_lote_captura AS c (account, id_captura, capturado_em, estoque_sincronizado_em, n_paginas, n_produtos, n_lotes, versao_edge, gravado_em)
  VALUES (p_account, p_id_captura, p_capturado_em, NULL, p_paginas, 0, 0, p_versao_edge, now())
  ON CONFLICT (account) DO UPDATE
     SET id_captura = EXCLUDED.id_captura,
         capturado_em = EXCLUDED.capturado_em,
         estoque_sincronizado_em = NULL,
         n_paginas = EXCLUDED.n_paginas,
         versao_edge = EXCLUDED.versao_edge,
         gravado_em = EXCLUDED.gravado_em;

  DELETE FROM public.omie_lote_saldo   WHERE account = p_account;
  DELETE FROM public.omie_lote_produto WHERE account = p_account;

  -- UM comando só lê o cadastro (flag + estoque dos listados E dos flag 'S' não listados) e o carimbo do
  -- sync de estoque: em READ COMMITTED cada comando tem a sua foto, e dois comandos podiam montar uma
  -- combinação que nunca existiu (Codex, rodada 2). Produto duplicado na listagem ⇒ PK ⇒ a troca aborta.
  -- Carimbo = INÍCIO do último sync de estoque LIMPO da empresa: 'complete', sem error_message e sem marca
  -- de enumeração degradada no metadata (o escritor grava 'complete' com chunk falho, item ilegível ou
  -- confirmação de zeramento pulada).
  WITH listados AS (
    SELECT x.n_cod_prod, nullif(btrim(x.c_cod_int_prod), '') AS c_cod_int_prod, nullif(btrim(x.c_cod_produto), '') AS c_cod_produto
      FROM jsonb_to_recordset(p_produtos) AS x(n_cod_prod bigint, c_cod_int_prod text, c_cod_produto text)
  ),
  conjunto AS (
    SELECT l.n_cod_prod, l.c_cod_int_prod, l.c_cod_produto, true AS listado,
           CASE WHEN op.metadata->>'produto_lote' IN ('S', 'N') THEN op.metadata->>'produto_lote' END AS flag,
           op.estoque
      FROM listados l
      LEFT JOIN public.omie_products op ON op.account = p_account AND op.omie_codigo_produto = l.n_cod_prod
    UNION ALL
    SELECT op.omie_codigo_produto, op.omie_codigo_produto_integracao, op.codigo, false, 'S', op.estoque
      FROM public.omie_products op
     WHERE op.account = p_account AND op.metadata->>'produto_lote' = 'S'
       AND NOT EXISTS (SELECT 1 FROM listados l WHERE l.n_cod_prod = op.omie_codigo_produto)
  ),
  ins AS (
    INSERT INTO public.omie_lote_produto (account, n_cod_prod, c_cod_int_prod, c_cod_produto, listado, flag_na_captura,
                                         estoque_produto_na_captura, capturado_em)
    SELECT p_account, c.n_cod_prod, c.c_cod_int_prod, c.c_cod_produto, c.listado, c.flag, c.estoque, p_capturado_em
      FROM conjunto c
    RETURNING listado
  ),
  carimbo AS (
    SELECT max(l.created_at) AS em
      FROM public.sync_reprocess_log l
     WHERE l.entity_type = 'inventory' AND l.account = p_account AND l.status = 'complete'
       AND l.error_message IS NULL
       AND NOT (coalesce(l.metadata, '{}'::jsonb) ?| ARRAY['zeramento_pulado', 'zeramento_nulos_pulado', 'zeramento_erro', 'falhas_chunk'])
       AND coalesce(l.metadata->>'itens_ilegiveis', '0') = '0'
       -- Rodada 3: CAS recusado / catálogo adiado = a posição mudou e o omie_products.estoque NÃO foi atualizado
       -- (o escritor marca 'complete' sem error_message). As chaves vêm sempre, com 0 no caso limpo.
       AND coalesce(l.metadata->>'zeramento_recusados_cas', '0') = '0'
       AND coalesce(l.metadata->>'zeramento_catalogo_adiado', '0') = '0'
  )
  SELECT (SELECT count(*) FROM ins WHERE listado), (SELECT em FROM carimbo)
    INTO v_produtos, v_estoque_em;

  -- Lote de produto não listado ⇒ violação da FK ou do teste abaixo ⇒ aborta. Chave nula ⇒ NOT NULL ⇒ aborta.
  INSERT INTO public.omie_lote_saldo (
    account, n_id_lote, n_id_local, n_cod_prod, c_num_lote, d_fabricacao, d_validade,
    n_quant_entrada, n_quant_saida, n_saldo_lote, n_quant_reservada, n_quant_disponivel,
    c_cod_agregacao, c_obs, estoque_produto_na_captura, capturado_em)
  SELECT p_account, x.n_id_lote, x.n_id_local, x.n_cod_prod, nullif(btrim(x.c_num_lote), ''), x.d_fabricacao, x.d_validade,
         x.n_quant_entrada, x.n_quant_saida, x.n_saldo_lote, x.n_quant_reservada, x.n_quant_disponivel,
         nullif(btrim(x.c_cod_agregacao), ''), nullif(btrim(x.c_obs), ''), pr.estoque_produto_na_captura, p_capturado_em
    FROM jsonb_to_recordset(p_lotes) AS x(
           n_id_lote bigint, n_id_local bigint, n_cod_prod bigint, c_num_lote text, d_fabricacao date, d_validade date,
           n_quant_entrada numeric, n_quant_saida numeric, n_saldo_lote numeric, n_quant_reservada numeric,
           n_quant_disponivel numeric, c_cod_agregacao text, c_obs text)
    LEFT JOIN public.omie_lote_produto pr ON pr.account = p_account AND pr.n_cod_prod = x.n_cod_prod AND pr.listado;
  GET DIAGNOSTICS v_lotes = ROW_COUNT;

  IF EXISTS (SELECT 1 FROM public.omie_lote_saldo s JOIN public.omie_lote_produto pr USING (account, n_cod_prod)
              WHERE s.account = p_account AND NOT pr.listado) THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: lote de produto não listado' USING ERRCODE = '23503';
  END IF;

  IF v_produtos <> jsonb_array_length(p_produtos) OR v_lotes <> jsonb_array_length(p_lotes) THEN
    RAISE EXCEPTION 'omie_lote_snapshot_substituir: gravou % de % produtos e % de % lotes',
      v_produtos, jsonb_array_length(p_produtos), v_lotes, jsonb_array_length(p_lotes) USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.omie_lote_captura
     SET n_produtos = v_produtos, n_lotes = v_lotes, estoque_sincronizado_em = v_estoque_em
   WHERE account = p_account;

  RETURN jsonb_build_object('account', p_account, 'id_captura', p_id_captura, 'produtos', v_produtos, 'lotes', v_lotes,
                            'estoque_sincronizado_em', v_estoque_em, 'capturado_em', p_capturado_em);
END
$fn$;

COMMENT ON FUNCTION public.omie_lote_snapshot_substituir(text, uuid, timestamptz, integer, jsonb, jsonb, text) IS
  'Escritor único do snapshot de lotes (omie_lote_captura/produto/saldo). Só service_role. Chamada pela edge '
  'omie-sync-lotes depois que o ListarLotes fechou completo.';

REVOKE ALL ON FUNCTION public.omie_lote_snapshot_substituir(text, uuid, timestamptz, integer, jsonb, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.omie_lote_snapshot_substituir(text, uuid, timestamptz, integer, jsonb, jsonb, text) TO service_role;

-- ── 5. View de integridade (L1..L10) ───────────────────────────────────────────────────────────────────
-- Por invariante, quatro contagens:
--   denominador   = tamanho do universo da invariante (no L8, só os itens cuja entrada no universo foi decidida);
--   decididos     = itens do universo que puderam ser verificados (interno);
--   incomparaveis = itens cuja verificação (ou entrada no universo) não pôde ser decidida: dado ausente, flag
--                   não informado, ou lote e estoque de dias diferentes;
--   numerador     = itens decididos que violam (integridade) ou têm a ocorrência (qualidade_dado). NULL quando
--                   nenhum item foi decidido e havia algo a decidir. No L9 (sensor) é a COBERTURA: linhas com
--                   produto_lote informado.
-- situacao = nao_capturado | violacao | incomparavel | vazio | ok (L9: cobertura_parcial | ok | vazio).
-- "ok" exige incomparaveis = 0.
CREATE OR REPLACE VIEW public.estoque_lote_integridade
WITH (security_invoker = on) AS
WITH
params AS (
  SELECT 0.0005::numeric AS tol, (now() AT TIME ZONE 'America/Sao_Paulo')::date AS hoje
),
cap AS (
  SELECT c.account, c.capturado_em, c.estoque_sincronizado_em,
         coalesce((c.capturado_em AT TIME ZONE 'America/Sao_Paulo')::date
                  = (c.estoque_sincronizado_em AT TIME ZONE 'America/Sao_Paulo')::date, false) AS mesmo_dia
    FROM public.omie_lote_captura c
),
contas AS (
  SELECT DISTINCT account FROM public.omie_products
  UNION
  SELECT account FROM public.omie_lote_captura
),
prod AS (
  SELECT pr.account, pr.n_cod_prod, pr.listado, pr.flag_na_captura AS flag, pr.estoque_produto_na_captura AS estoque,
         c.mesmo_dia,
         count(s.n_id_lote) AS n_lotes,
         sum(s.n_saldo_lote) AS soma_saldo,
         coalesce(bool_or(s.n_saldo_lote IS NULL), false) AS saldo_nulo
    FROM public.omie_lote_produto pr
    JOIN cap c ON c.account = pr.account
    LEFT JOIN public.omie_lote_saldo s ON s.account = pr.account AND s.n_cod_prod = pr.n_cod_prod
   GROUP BY pr.account, pr.n_cod_prod, pr.listado, pr.flag_na_captura, pr.estoque_produto_na_captura, c.mesmo_dia
),
r_l1 AS (
  SELECT p.account, count(*) AS den,
         count(*) FILTER (WHERE p.mesmo_dia AND p.estoque IS NOT NULL AND NOT p.saldo_nulo) AS dec,
         count(*) FILTER (WHERE p.mesmo_dia AND p.estoque IS NOT NULL AND NOT p.saldo_nulo
                            AND abs(p.soma_saldo - p.estoque) > (SELECT tol FROM params)) AS num,
         count(*) FILTER (WHERE NOT (p.mesmo_dia AND p.estoque IS NOT NULL AND NOT p.saldo_nulo)) AS inc
    FROM prod p
   WHERE p.n_lotes > 0
   GROUP BY p.account
),
r_l2 AS (
  SELECT s.account, count(*) AS den,
         count(*) FILTER (WHERE s.n_saldo_lote IS NOT NULL AND s.n_quant_entrada IS NOT NULL AND s.n_quant_saida IS NOT NULL) AS dec,
         count(*) FILTER (WHERE abs(s.n_saldo_lote - (s.n_quant_entrada - s.n_quant_saida)) > (SELECT tol FROM params)) AS num,
         count(*) FILTER (WHERE s.n_saldo_lote IS NULL OR s.n_quant_entrada IS NULL OR s.n_quant_saida IS NULL) AS inc
    FROM public.omie_lote_saldo s
   GROUP BY s.account
),
r_l3 AS (
  SELECT s.account, count(*) AS den,
         count(*) FILTER (WHERE s.n_quant_disponivel IS NOT NULL AND s.n_saldo_lote IS NOT NULL AND s.n_quant_reservada IS NOT NULL) AS dec,
         count(*) FILTER (WHERE abs(s.n_quant_disponivel - (s.n_saldo_lote - s.n_quant_reservada)) > (SELECT tol FROM params)) AS num,
         count(*) FILTER (WHERE s.n_quant_disponivel IS NULL OR s.n_saldo_lote IS NULL OR s.n_quant_reservada IS NULL) AS inc
    FROM public.omie_lote_saldo s
   GROUP BY s.account
),
-- L4: universo = sem lote E (flag 'S', ou listado com flag não informado — este último nunca é decidido).
r_l4 AS (
  SELECT p.account, count(*) AS den,
         count(*) FILTER (WHERE p.flag = 'S' AND p.mesmo_dia AND p.estoque IS NOT NULL) AS dec,
         count(*) FILTER (WHERE p.flag = 'S' AND p.mesmo_dia AND p.estoque IS NOT NULL
                            AND abs(p.estoque) > (SELECT tol FROM params)) AS num,
         -- coalesce: com flag NULL, `NOT (flag = 'S' AND …)` é NULL e o incomparável sumiria (pego na prova PG17).
         count(*) FILTER (WHERE NOT coalesce(p.flag = 'S' AND p.mesmo_dia AND p.estoque IS NOT NULL, false)) AS inc
    FROM prod p
   WHERE p.n_lotes = 0 AND (p.flag = 'S' OR (p.listado AND p.flag IS NULL))
   GROUP BY p.account
),
-- L8: a entrada no universo (flag 'S' e estoque > 0) precisa ser decidida; quem não dá para decidir é incomparável.
r_l8 AS (
  SELECT p.account,
         count(*) FILTER (WHERE p.flag = 'S' AND p.mesmo_dia AND p.estoque > (SELECT tol FROM params)) AS den,
         count(*) FILTER (WHERE p.flag = 'S' AND p.mesmo_dia AND p.estoque > (SELECT tol FROM params)) AS dec,
         count(*) FILTER (WHERE p.flag = 'S' AND p.mesmo_dia AND p.estoque > (SELECT tol FROM params) AND p.n_lotes = 0) AS num,
         count(*) FILTER (WHERE (p.flag = 'S' AND NOT (p.mesmo_dia AND p.estoque IS NOT NULL))
                             OR (p.listado AND p.flag IS NULL)) AS inc
    FROM prod p
   GROUP BY p.account
),
-- L10: união do conjunto com flag 'S' e do conjunto listado, ambos do instante da captura.
r_l10 AS (
  SELECT p.account, count(*) AS den,
         count(*) FILTER (WHERE p.flag IS NOT NULL) AS dec,
         count(*) FILTER (WHERE (p.flag = 'S' AND NOT p.listado) OR (p.listado AND p.flag = 'N')) AS num,
         count(*) FILTER (WHERE p.flag IS NULL) AS inc
    FROM prod p
   WHERE p.flag = 'S' OR p.listado
   GROUP BY p.account
),
r_l5 AS (
  SELECT s.account,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params)) AS den,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params)) AS dec,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params)
                            AND (s.c_num_lote IS NULL OR btrim(s.c_num_lote) = '1')) AS num,
         count(*) FILTER (WHERE s.n_saldo_lote IS NULL) AS inc
    FROM public.omie_lote_saldo s
   GROUP BY s.account
),
r_l6 AS (
  SELECT s.account,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params)) AS den,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params) AND s.d_validade IS NOT NULL) AS dec,
         count(*) FILTER (WHERE s.n_saldo_lote > (SELECT tol FROM params) AND s.d_validade <= (SELECT hoje FROM params)) AS num,
         count(*) FILTER (WHERE s.n_saldo_lote IS NULL
                             OR (s.n_saldo_lote > (SELECT tol FROM params) AND s.d_validade IS NULL)) AS inc
    FROM public.omie_lote_saldo s
   GROUP BY s.account
),
r_l7 AS (
  SELECT s.account, count(*) AS den,
         count(*) FILTER (WHERE s.d_validade IS NOT NULL AND s.d_fabricacao IS NOT NULL) AS dec,
         count(*) FILTER (WHERE s.d_validade = s.d_fabricacao) AS num,
         count(*) FILTER (WHERE s.d_validade IS NULL OR s.d_fabricacao IS NULL) AS inc
    FROM public.omie_lote_saldo s
   GROUP BY s.account
),
-- L9 (sensor): cobertura do flag no cadastro de HOJE — não depende de captura.
r_l9 AS (
  SELECT op.account, count(*) AS den, count(*) AS dec,
         count(*) FILTER (WHERE op.metadata->>'produto_lote' IN ('S', 'N')) AS num, 0::bigint AS inc
    FROM public.omie_products op
   GROUP BY op.account
),
resultados AS (
  SELECT 'L1'  AS inv, account, num, den, inc, dec FROM r_l1
  UNION ALL SELECT 'L2',  account, num, den, inc, dec FROM r_l2
  UNION ALL SELECT 'L3',  account, num, den, inc, dec FROM r_l3
  UNION ALL SELECT 'L4',  account, num, den, inc, dec FROM r_l4
  UNION ALL SELECT 'L5',  account, num, den, inc, dec FROM r_l5
  UNION ALL SELECT 'L6',  account, num, den, inc, dec FROM r_l6
  UNION ALL SELECT 'L7',  account, num, den, inc, dec FROM r_l7
  UNION ALL SELECT 'L8',  account, num, den, inc, dec FROM r_l8
  UNION ALL SELECT 'L9',  account, num, den, inc, dec FROM r_l9
  UNION ALL SELECT 'L10', account, num, den, inc, dec FROM r_l10
),
catalogo (ordem, inv, classe, descricao, depende_captura) AS (
  VALUES
    (1,  'L1',  'integridade',     'Σ nSaldoLote do produto ≠ estoque do produto na captura (produtos com ≥ 1 lote)', true),
    (2,  'L2',  'integridade',     'nSaldoLote ≠ nQuantEntrada − nQuantSaida (lotes)', true),
    (3,  'L3',  'integridade',     'nQuantDisponivel ≠ nSaldoLote − nQuantReservada (lotes)', true),
    (4,  'L4',  'integridade',     'flag S, sem lote e estoque ≠ 0 (produtos com flag S sem lote)', true),
    (5,  'L5',  'qualidade_dado',  'cNumLote placeholder ("1" ou vazio) (lotes com saldo > 0)', true),
    (6,  'L6',  'qualidade_dado',  'validade ≤ hoje com saldo > 0 (lotes com saldo > 0)', true),
    (7,  'L7',  'qualidade_dado',  'prazo 0: validade = fabricação (lotes)', true),
    (8,  'L8',  'integridade',     'flag S com estoque > 0 e sem lote (produtos com flag S e estoque > 0)', true),
    (9,  'L9',  'sensor',          'cobertura: linhas de omie_products com produto_lote informado (S/N)', false),
    (10, 'L10', 'integridade',     'divergência flag S × listagem do ListarLotes (união dos dois conjuntos)', true)
),
linhas AS (
  SELECT k.account, cat.ordem, cat.inv, cat.classe, cat.descricao,
         (cat.depende_captura AND c.account IS NULL) AS sem_captura,
         coalesce(r.num, 0) AS num, coalesce(r.den, 0) AS den, coalesce(r.inc, 0) AS inc, coalesce(r.dec, 0) AS dec,
         c.capturado_em, c.estoque_sincronizado_em
    FROM contas k
   CROSS JOIN catalogo cat
    LEFT JOIN cap c ON c.account = k.account
    LEFT JOIN resultados r ON r.account = k.account AND r.inv = cat.inv
)
SELECT
  l.account,
  l.inv AS invariante,
  l.classe,
  l.descricao,
  CASE WHEN l.sem_captura THEN NULL
       WHEN l.dec = 0 AND (l.den > 0 OR l.inc > 0) THEN NULL
       ELSE l.num END                                            AS numerador,
  CASE WHEN l.sem_captura THEN NULL ELSE l.den END               AS denominador,
  CASE WHEN l.sem_captura THEN NULL ELSE l.inc END               AS incomparaveis,
  CASE WHEN l.sem_captura THEN 'nao_capturado'
       WHEN l.inv = 'L9' THEN CASE WHEN l.den = 0 THEN 'vazio' WHEN l.num = l.den THEN 'ok' ELSE 'cobertura_parcial' END
       WHEN l.num > 0 THEN 'violacao'
       WHEN l.inc > 0 THEN 'incomparavel'
       WHEN l.den = 0 THEN 'vazio'
       ELSE 'ok' END                                             AS situacao,
  l.capturado_em,
  l.estoque_sincronizado_em,
  l.ordem
FROM linhas l;

COMMENT ON VIEW public.estoque_lote_integridade IS
  'K5 — integridade de lote por empresa e invariante (L1..L10): numerador/denominador/incomparáveis, classe '
  '(integridade | qualidade_dado | sensor) e situação. "ok" exige zero incomparáveis. L9 = cobertura do flag. '
  'security_invoker=on.';

REVOKE ALL ON public.estoque_lote_integridade FROM PUBLIC, anon;
GRANT SELECT ON public.estoque_lote_integridade TO authenticated, service_role;

-- ── 6. Cron diário ─────────────────────────────────────────────────────────────────────────────────────
-- cron.schedule faz UPSERT por nome ⇒ idempotente. timeout explícito: o default de 5s do net.http_post
-- mataria em silêncio. Hoje é 1 página por empresa (~2 chamadas); 120s é folga larga dentro do relógio
-- do isolate.
SELECT cron.schedule(
  'omie-sync-lotes-diario',
  '15 9 * * *',
  $cron$
SELECT net.http_post(url:='https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-lotes',
  headers:=jsonb_build_object('Content-Type','application/json','x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET')),
  body:='{"accounts":["vendas","colacor_vendas"]}'::jsonb,timeout_milliseconds:=120000);
$cron$
);

-- ── Postcondição: aborta o Run se algo não pegou ou pegou em estado insuficiente ───────────────────────
DO $post$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['omie_lote_captura', 'omie_lote_produto', 'omie_lote_saldo'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = t AND c.relkind = 'r' AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'K5 FALHOU: tabela public.% ausente ou sem RLS — saldo por lote exposto ou inexistente', t;
    END IF;
    IF has_table_privilege('anon', 'public.' || t, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || t, 'INSERT')
       OR has_table_privilege('authenticated', 'public.' || t, 'DELETE') THEN
      RAISE EXCEPTION 'K5 FALHOU: grants de public.% abertos demais (anon lê ou authenticated escreve)', t;
    END IF;
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                  WHERE n.nspname = 'public' AND c.relname = 'estoque_lote_integridade' AND c.relkind = 'v'
                    AND 'security_invoker=on' = ANY (coalesce(c.reloptions, '{}'))) THEN
    RAISE EXCEPTION 'K5 FALHOU: view estoque_lote_integridade ausente ou sem security_invoker=on (leria como OWNER, bypassando RLS)';
  END IF;

  IF to_regprocedure('public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)') IS NULL THEN
    RAISE EXCEPTION 'K5 FALHOU: função omie_lote_snapshot_substituir ausente';
  END IF;
  IF has_function_privilege('anon', 'public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'K5 FALHOU: EXECUTE da função de escrita do snapshot fora do desenho (só service_role)';
  END IF;

  -- Por EXECUÇÃO, não só catálogo: a view tem que rodar (PL/pgSQL e views são late-bound) e devolver
  -- 10 invariantes por empresa.
  IF (SELECT count(*) FROM public.estoque_lote_integridade) <> 10 * (SELECT count(*) FROM (SELECT DISTINCT account FROM public.omie_products UNION SELECT account FROM public.omie_lote_captura) k) THEN
    RAISE EXCEPTION 'K5 FALHOU: estoque_lote_integridade não devolve 10 invariantes por empresa';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'omie-sync-lotes-diario' AND schedule = '15 9 * * *'
                    AND active AND command LIKE '%timeout_milliseconds:=120000%') THEN
    RAISE EXCEPTION 'K5 FALHOU: cron omie-sync-lotes-diario ausente, inativo ou sem timeout explícito';
  END IF;

  RAISE NOTICE 'K5 OK: 3 tabelas com RLS, função só service_role, view security_invoker=on, cron 09:15 UTC';
END
$post$;

COMMIT;
