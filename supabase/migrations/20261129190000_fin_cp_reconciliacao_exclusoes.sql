-- Migration: reconciliação de títulos ABERTOS excluídos no Omie em fin_contas_pagar (irmã do CR, 20261102020000, #3525).
-- Prova: db/test-fin-cp-reconciliacao.sh. Diário: docs/historico/cp-fantasma-reconciliacao.md.
-- ⚠️ NÃO auto-aplica (nome custom). Caminho: `bun run db:aplicar <este arquivo> --ensaio`, depois sem --ensaio
-- (a transação vem do executor). Fallback: SQL Editor do Lovable (transação implícita) — por isso sem BEGIN/COMMIT.
-- ADITIVA: 2 colunas nullable, 1 tabela nova (registro), 2 funções novas. Nenhuma linha existente é escrita aqui.
--
-- Por quê: o sync de CP só faz upsert, então título EXCLUÍDO no Omie fica aberto no espelho para sempre. Medido
-- em 2026-11-29: o full de CP lista tudo sem filtro e completa 6–12×/dia (99% dos títulos com updated_at < 1 dia),
-- mas 163 títulos ABERTOS estavam parados há 3+ dias (colacor 34/330, colacor_sc 66/170, oben 63/545). Amostra no
-- Omie (listagem de 1 página por fornecedor, contagem = itens) nas 3 empresas: nenhum dos parados existe mais; todo
-- título fresco do mesmo fornecedor existe. Na colacor_sc, 65 dos 66 são provisões de folha (2.03) excluídas.
-- A1 (projeção/PCO da NCG), aging de CP e DRE somavam esse passivo inexistente.
--
-- Por que soft-mark (status atestado) e não DELETE (≠ CR): título que deixou de vir não é apagado. O status escolhido
-- é 'CANCELADO' porque é o ÚNICO terminal que TODO leitor de fin_contas_pagar já exclui (fin_aging_pagar,
-- v_titulo_encargos_cp, fin_dre_competencia_base, fin-cashflow-engine, titulos-dre…: todos negam 'CANCELADO'); um
-- status novo ('EXCLUIDO') seria contado como aberto pelos leitores que só NEGAM PAGO/CANCELADO. O que distingue do
-- cancelamento do Omie é `excluido_omie_em` + a linha em fin_contas_pagar_excluidos_omie (status original, linha
-- inteira, evidência). Reversível: se o Omie voltar a listar o título, o upsert do sync regrava o status dele e
-- fin_cp_marcar_ausentes limpa as marcas.
--
-- "Visto" = updated_at >= início do ciclo full (o upsert do sync carimba updated_at; é o ÚNICO writer da tabela —
-- grep em 2026-11-29). O ciclo atravessa invocações (cursor de continuação), então não há lista de vistos em
-- memória como no CR: o início do ciclo é o marcador sync_state 'fin_cp_full_inicio', gravado antes da página 1.
-- AUSÊNCIA NÃO BASTA (a paginação desliza): ausência de 1 ciclo só marca; ausência em 2 ciclos vira CANDIDATO;
-- a mudança de status exige a prova que a edge traz (listagem de UMA página do fornecedor — inteira ou na janela
-- de emissão —, com contagem afirmativa, que não contém o título).

ALTER TABLE public.fin_contas_pagar ADD COLUMN IF NOT EXISTS ausente_omie_desde timestamptz;
ALTER TABLE public.fin_contas_pagar ADD COLUMN IF NOT EXISTS excluido_omie_em timestamptz;
COMMENT ON COLUMN public.fin_contas_pagar.ausente_omie_desde IS
  'Início do 1º ciclo full COMPLETO de CP que não trouxe este título aberto. Writer único: fin_cp_marcar_ausentes. NULL = visto no último ciclo. Candidato, NÃO prova de exclusão.';
COMMENT ON COLUMN public.fin_contas_pagar.excluido_omie_em IS
  'Quando a exclusão no Omie foi PROVADA e o status virou CANCELADO por fin_cp_marcar_excluidos_confirmados. NULL = status é o do Omie. Status anterior e evidência em fin_contas_pagar_excluidos_omie.';

CREATE TABLE IF NOT EXISTS public.fin_contas_pagar_excluidos_omie (
  id bigserial PRIMARY KEY,
  company text NOT NULL,
  omie_codigo_lancamento bigint NOT NULL,
  cp_id uuid NOT NULL,
  status_anterior text NOT NULL,
  linha jsonb NOT NULL,
  ausente_omie_desde timestamptz NOT NULL,
  evidencia jsonb NOT NULL,
  marcado_em timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_fin_cp_excluidos_omie_company_codigo
  ON public.fin_contas_pagar_excluidos_omie (company, omie_codigo_lancamento);
ALTER TABLE public.fin_contas_pagar_excluidos_omie ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.fin_contas_pagar_excluidos_omie FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE public.fin_contas_pagar_excluidos_omie_id_seq FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.fin_contas_pagar_excluidos_omie TO service_role;
GRANT USAGE ON SEQUENCE public.fin_contas_pagar_excluidos_omie_id_seq TO service_role;

-- C1. Universo = CP da empresa com status aberto do Omie; visto = updated_at >= p_inicio_ciclo (só chamada ao fim
-- de um ciclo que chegou ao FIM REAL). Limpa as marcas de todo visto (inclusive soft-marcado que o Omie voltou a
-- listar), marca os ausentes sem marca com p_inicio_ciclo, e devolve como CANDIDATOS só os marcados por um ciclo
-- ANTERIOR (o deslize de um ciclo se cura no seguinte e não gasta chamada ao Omie).
-- Teto: ausentes VISTOS DEPOIS DO CORTE (2026-11-29 00:00 UTC, véspera do deploy) > max(5, 10% do universo) →
-- RAISE sem escrever (o Omie parou de listar o que listava: semântica mudou). Só o acervo medido (parado desde
-- antes do corte — 163 em 2026-11-29, 39% na colacor_sc) é isento: é o que a reconciliação veio limpar. Corte
-- FIXO, não janela móvel: com janela, uma ocultação em massa sairia do teto sozinha depois de N dias e seria
-- marcada de uma vez (revisão Caminho B, P1). Com o corte, o RAISE se repete até alguém olhar.
-- Candidato com emissão em período FECHADO não volta como candidato (gastaria prova todo run); é CONTADO.
CREATE OR REPLACE FUNCTION public.fin_cp_marcar_ausentes(
  p_company text,
  p_inicio_ciclo timestamptz
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $fn$
DECLARE
  c_corte CONSTANT timestamptz := '2026-11-29 00:00:00+00';
  v_universo int;
  v_ausentes int;
  v_recentes int;
  v_teto int;
  v_fechado date;
  v_bloqueados int;
  v_novos uuid[];
  v_limpos int;
  v_candidatos jsonb;
BEGIN
  IF p_company IS NULL OR p_inicio_ciclo IS NULL THEN
    RAISE EXCEPTION 'fin_cp_marcar_ausentes: argumento ausente (company=%, inicio nulo=%)', p_company, p_inicio_ciclo IS NULL
      USING ERRCODE = '22023';
  END IF;
  IF p_inicio_ciclo > now() THEN
    RAISE EXCEPTION 'fin_cp_marcar_ausentes: início de ciclo no futuro (%)', p_inicio_ciclo USING ERRCODE = '22023';
  END IF;

  -- Defesa em profundidade sobre o lease da edge: duas reconciliações da mesma empresa não se cruzam.
  PERFORM pg_advisory_xact_lock(hashtext('fin_cp_reconciliacao'), hashtext(p_company));

  SELECT count(*),
         count(*) FILTER (WHERE p.updated_at < p_inicio_ciclo),
         count(*) FILTER (WHERE p.updated_at < p_inicio_ciclo AND p.updated_at >= c_corte),
         coalesce(array_agg(p.id) FILTER (WHERE p.updated_at < p_inicio_ciclo AND p.ausente_omie_desde IS NULL), '{}')
    INTO v_universo, v_ausentes, v_recentes, v_novos
    FROM public.fin_contas_pagar p
   WHERE p.company = p_company
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO');

  v_teto := greatest(5, ceil(v_universo * 0.10)::int);
  IF v_recentes > v_teto THEN
    RAISE EXCEPTION 'fin_cp_marcar_ausentes: TETO — % ausentes recentes de % abertos de % (teto %); nada escrito',
      v_recentes, v_universo, p_company, v_teto
      USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.fin_contas_pagar p
     SET ausente_omie_desde = NULL, excluido_omie_em = NULL
   WHERE p.company = p_company
     AND (p.ausente_omie_desde IS NOT NULL OR p.excluido_omie_em IS NOT NULL)
     AND p.updated_at >= p_inicio_ciclo;
  GET DIAGNOSTICS v_limpos = ROW_COUNT;

  UPDATE public.fin_contas_pagar p
     SET ausente_omie_desde = p_inicio_ciclo
   WHERE p.id = ANY (v_novos);

  -- Último mês fechado e aprovado (mesma regra do fin_period_lock_trigger); NULL = nenhum.
  SELECT (make_date(f.ano, f.mes, 1) + interval '1 month - 1 day')::date
    INTO v_fechado
    FROM public.fin_fechamentos f
   WHERE f.company = p_company AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL
   ORDER BY f.ano DESC, f.mes DESC
   LIMIT 1;

  -- `vistos_fornecedor`: até 5 títulos do MESMO fornecedor regravados neste ciclo (qualquer status) — o controle
  -- positivo da prova pelo fornecedor inteiro: se a listagem-prova não os trouxer, o filtro do Omie não é o que
  -- parece e a prova não vale (revisão Caminho B, P2).
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'codigo', p.omie_codigo_lancamento,
           'fornecedor', p.omie_codigo_cliente_fornecedor,
           'emissao', p.data_emissao,
           'vistos_fornecedor', (SELECT coalesce(jsonb_agg(v.omie_codigo_lancamento), '[]'::jsonb)
                                   FROM (SELECT q.omie_codigo_lancamento FROM public.fin_contas_pagar q
                                          WHERE q.company = p_company
                                            AND q.omie_codigo_cliente_fornecedor = p.omie_codigo_cliente_fornecedor
                                            AND q.updated_at >= p_inicio_ciclo
                                          ORDER BY q.omie_codigo_lancamento LIMIT 5) v))
           ORDER BY p.ausente_omie_desde, p.omie_codigo_lancamento) FILTER (WHERE NOT (v_fechado IS NOT NULL AND p.data_emissao IS NOT NULL AND p.data_emissao <= v_fechado)), '[]'::jsonb),
         count(*) FILTER (WHERE v_fechado IS NOT NULL AND p.data_emissao IS NOT NULL AND p.data_emissao <= v_fechado)
    INTO v_candidatos, v_bloqueados
    FROM public.fin_contas_pagar p
   WHERE p.company = p_company
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;

  RETURN jsonb_build_object(
    'universo', v_universo,
    'ausentes', v_ausentes,
    'recentes', v_recentes,
    'teto', v_teto,
    'marcados', cardinality(v_novos),
    'limpos', v_limpos,
    'bloqueados_fechamento', v_bloqueados,
    'candidatos', v_candidatos
  );
END
$fn$;

-- C3. p_confirmados = [{"codigo": <bigint>, "evidencia": {...}}] — só códigos cuja AUSÊNCIA a edge PROVOU.
-- Muda o status (→ CANCELADO, excluido_omie_em) só de quem ainda está aberto, marcado por um ciclo ANTERIOR, não
-- foi regravado neste ciclo (updated_at < p_inicio_ciclo) e cuja emissão não cai em período FECHADO (o service_role
-- pula o trg_period_lock; a guarda é daqui). Registro ANTES do UPDATE; updated_at NÃO é tocado (senão o próximo
-- ciclo leria o título como "visto" e limparia a marca).
CREATE OR REPLACE FUNCTION public.fin_cp_marcar_excluidos_confirmados(
  p_company text,
  p_confirmados jsonb,
  p_inicio_ciclo timestamptz
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $fn$
DECLARE
  v_ids uuid[];
  v_evid jsonb[];
  v_marcados int;
  v_fechado date;
  v_bloqueados int;
BEGIN
  IF p_company IS NULL OR p_inicio_ciclo IS NULL OR p_confirmados IS NULL OR jsonb_typeof(p_confirmados) <> 'array' THEN
    RAISE EXCEPTION 'fin_cp_marcar_excluidos_confirmados: argumento inválido (company=%)', p_company USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_confirmados) e
              WHERE jsonb_typeof(e->'codigo') IS DISTINCT FROM 'number'
                 OR jsonb_typeof(e->'evidencia') IS DISTINCT FROM 'object') THEN
    RAISE EXCEPTION 'fin_cp_marcar_excluidos_confirmados: item sem codigo numérico ou sem evidencia' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('fin_cp_reconciliacao'), hashtext(p_company));

  -- Último mês fechado e aprovado (mesma regra do fin_period_lock_trigger); NULL = nenhum.
  SELECT (make_date(f.ano, f.mes, 1) + interval '1 month - 1 day')::date
    INTO v_fechado
    FROM public.fin_fechamentos f
   WHERE f.company = p_company AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL
   ORDER BY f.ano DESC, f.mes DESC
   LIMIT 1;

  -- FOR UPDATE: o Postgres espera um writer concorrente e reavalia ESTE WHERE na versão nova — a regravação
  -- (updated_at >= p_inicio_ciclo) tira o título do lote (mesma lição do CR, Codex P0).
  WITH alvo AS (
    SELECT p.id, e.evid,
           (v_fechado IS NOT NULL AND p.data_emissao IS NOT NULL AND p.data_emissao <= v_fechado) AS fechado
      FROM (SELECT DISTINCT ON ((x->>'codigo')::bigint) (x->>'codigo')::bigint AS codigo, x->'evidencia' AS evid
              FROM jsonb_array_elements(p_confirmados) x) e
      JOIN public.fin_contas_pagar p ON p.company = p_company AND p.omie_codigo_lancamento = e.codigo
     WHERE p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
       AND p.ausente_omie_desde < p_inicio_ciclo
       AND p.updated_at < p_inicio_ciclo
       FOR UPDATE OF p
  )
  SELECT coalesce(array_agg(a.id ORDER BY a.id) FILTER (WHERE NOT a.fechado), '{}'),
         coalesce(array_agg(a.evid ORDER BY a.id) FILTER (WHERE NOT a.fechado), '{}'),
         count(*) FILTER (WHERE a.fechado)
    INTO v_ids, v_evid, v_bloqueados
    FROM alvo a;

  INSERT INTO public.fin_contas_pagar_excluidos_omie
         (company, omie_codigo_lancamento, cp_id, status_anterior, linha, ausente_omie_desde, evidencia)
  SELECT p.company, p.omie_codigo_lancamento, p.id, p.status_titulo, to_jsonb(p), p.ausente_omie_desde, v.evid
    FROM unnest(v_ids, v_evid) AS v(id, evid)
    JOIN public.fin_contas_pagar p ON p.id = v.id;

  -- Guardas repetidas (defesa em profundidade: com a linha travada, nada deveria ter mudado).
  UPDATE public.fin_contas_pagar p
     SET status_titulo = 'CANCELADO', excluido_omie_em = now()
   WHERE p.id = ANY (v_ids)
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;
  GET DIAGNOSTICS v_marcados = ROW_COUNT;
  IF v_marcados <> coalesce(array_length(v_ids, 1), 0) THEN
    RAISE EXCEPTION 'fin_cp_marcar_excluidos_confirmados: marcou % de % travados — registro divergente', v_marcados, coalesce(array_length(v_ids, 1), 0)
      USING ERRCODE = 'P0001';
  END IF;

  RETURN jsonb_build_object('pedidos', jsonb_array_length(p_confirmados), 'marcados', v_marcados,
                            'bloqueados_fechamento', v_bloqueados);
END
$fn$;

REVOKE ALL ON FUNCTION public.fin_cp_marcar_ausentes(text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_cp_marcar_ausentes(text, timestamptz) TO service_role;
REVOKE ALL ON FUNCTION public.fin_cp_marcar_excluidos_confirmados(text, jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fin_cp_marcar_excluidos_confirmados(text, jsonb, timestamptz) TO service_role;

DO $post$
DECLARE
  v_marcar regprocedure := to_regprocedure('public.fin_cp_marcar_ausentes(text, timestamptz)');
  v_confirmar regprocedure := to_regprocedure('public.fin_cp_marcar_excluidos_confirmados(text, jsonb, timestamptz)');
  v_fn regprocedure;
BEGIN
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'
       AND table_name = 'fin_contas_pagar' AND column_name IN ('ausente_omie_desde', 'excluido_omie_em')) <> 2 THEN
    RAISE EXCEPTION 'POSTCONDICAO: colunas fin_contas_pagar.ausente_omie_desde/excluido_omie_em ausentes';
  END IF;
  IF to_regclass('public.fin_contas_pagar_excluidos_omie') IS NULL
     OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.fin_contas_pagar_excluidos_omie'::regclass) THEN
    RAISE EXCEPTION 'POSTCONDICAO: registro ausente ou sem RLS';
  END IF;
  IF v_marcar IS NULL OR v_confirmar IS NULL THEN
    RAISE EXCEPTION 'POSTCONDICAO: funções de reconciliação ausentes (marcar=%, confirmar=%)', v_marcar, v_confirmar;
  END IF;
  FOREACH v_fn IN ARRAY ARRAY[v_marcar, v_confirmar] LOOP
    IF has_function_privilege('anon', v_fn, 'EXECUTE') OR has_function_privilege('authenticated', v_fn, 'EXECUTE')
       OR has_function_privilege('public', v_fn, 'EXECUTE') OR NOT has_function_privilege('service_role', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POSTCONDICAO: ACL errada em %', v_fn;
    END IF;
  END LOOP;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_confirmar) NOT LIKE '%p.updated_at < p_inicio_ciclo%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = v_confirmar) NOT LIKE '%FOR UPDATE OF p%'
     OR (SELECT prosrc FROM pg_proc WHERE oid = v_marcar) NOT LIKE '%p.ausente_omie_desde < p_inicio_ciclo%' THEN
    RAISE EXCEPTION 'POSTCONDICAO: corpo das funções sem as guardas de ciclo anterior ou sem a trava de linha';
  END IF;
END
$post$;
