-- ============================================================================================
-- APLICAÇÃO via `bun run db:aplicar` — DRE v1.18 (Onda B): mapa das categorias do EXTRATO sem título
--
-- SÓ DEPOIS de a edge omie-financeiro v1.18 (extrato sem título, triagem em extrato-dre.ts) estar
-- SERVIDA e atestada — a precondição confere versão E fingerprint na MESMA transação.
-- Com o motor ≤ v1.17 o mapa é INÓCUO (o motor não lê extrato e nenhum desses 15 códigos tem título
-- CP/CR desde 2024 — medido 2026-11-28, psql-ro), então a reversão da edge não pede reverter o mapa.
--
-- Decisão do founder (2026-11-28): mapa proposto + teto de R$ 1.000 por lançamento em tarifa/rendimento
-- (2.05.04 · 2.05.99 · 1.02.02 em linha financeira — no motor, não aqui) + os dois lançamentos únicos de
-- 31/03/2025 FORA: oben 1.02.02 R$ 337.689,76 (cai no teto) e colacor 1.01.99 "Receitas Diretas"
-- R$ 139.519,33 (segue SEM mapa ⇒ fail-closed). colacor 2.06.93 (R$ 3, sem nome) também segue sem mapa.
-- Proposta e medição: nota item1-proposta-mapa-extrato.md da sessão; diário:
-- docs/historico/dre-mapa-proprio-nao-resultado.md.
--
-- Linhas na MESMA direção do dinheiro (financeiro.md §nao_resultado): EXTR → credora/nao_resultado,
-- EXTP → devedora/nao_resultado. Cheque devolvido (EXTP) e reapresentado (EXTR) = estorno de título,
-- patrimonial ⇒ nao_resultado.
--
-- DEPOIS do script: RECALCULAR a DRE (calcular_dre_year) das 3 empresas, 2024–2026, nos DOIS regimes.
-- Conferir: todo snapshot recalculado tem detalhamento.extrato.versao = 'extrato-v1'.
--
-- Anti-deriva: INSERT só onde o par está SEM mapa (ON CONFLICT DO NOTHING); a POSTCONDIÇÃO exige os 15
-- pares na linha decidida E a descrição do Omie igual à da decisão.
-- ⚠️ `v_fonte_esperada` = hash de `omie-financeiro` em supabase/functions/_shared/sonda-fingerprints.ts
--    no commit que vai para prod. Mudou a edge → regrave o fingerprint E o literal.
-- ============================================================================================

DO $pre$
DECLARE
  v_versao_esperada constant text := 'v1.18-extrato-sem-titulo';
  v_fonte_esperada  constant text := '77b8481d13362d0a2ecd6dbc5b2a1b64432b80b28ccac7deb84c72d124b12994';
  v record;
BEGIN
  SELECT t.versao, t.fonte, t.via, t.observado_em INTO v
    FROM (
      SELECT request_id, observado_em, versao, fonte, via FROM public.deploy_atestacoes WHERE edge = 'omie-financeiro'
      UNION ALL
      SELECT request_id, observado_em, versao, fonte, via FROM public.deploy_atestacoes_janela_viva() WHERE edge = 'omie-financeiro'
    ) t
   ORDER BY t.observado_em DESC, t.request_id DESC
   LIMIT 1;
  IF v.versao IS DISTINCT FROM v_versao_esperada OR v.fonte IS DISTINCT FROM v_fonte_esperada THEN
    RAISE EXCEPTION 'precondicao: omie-financeiro servida = % / % (via %, %) — esperado % / %',
      v.versao, v.fonte, v.via, v.observado_em, v_versao_esperada, v_fonte_esperada;
  END IF;
END
$pre$;

CREATE TEMP TABLE _mapa_extrato (company text, omie_codigo text, dre_linha text, descricao text) ON COMMIT DROP;
INSERT INTO _mapa_extrato VALUES
  ('oben',       '1.02.02', 'receitas_financeiras', 'Rendimentos de Aplicações'),
  ('oben',       '1.02.98', 'nao_resultado',        'Reapresentação do Cheque'),
  ('oben',       '2.05.98', 'nao_resultado',        'Devolução Cheques'),
  ('oben',       '2.05.04', 'despesas_financeiras', 'Despesas Bancárias'),
  ('oben',       '2.05.99', 'despesas_financeiras', 'Tarifa de cartão de credito'),
  ('oben',       '2.05.01', 'despesas_financeiras', 'Juros sobre Empréstimos'),
  ('oben',       '2.08.01', 'nao_resultado',        'Adiantamento a Fornecedores'),
  ('colacor',    '1.04.04', 'nao_resultado',        'Aumento de Capital/Investimentos'),
  ('colacor',    '1.04.01', 'nao_resultado',        'Aplicações Financeiras'),
  ('colacor',    '1.02.02', 'nao_resultado',        'Reapresentação de Cheque'),
  ('colacor',    '2.05.99', 'nao_resultado',        'Devolução Cheques'),
  ('colacor_sc', '2.05.04', 'despesas_financeiras', 'Tarifas Bancárias'),
  ('colacor_sc', '2.05.99', 'despesas_financeiras', 'Despesas Bancárias'),
  ('colacor_sc', '1.04.02', 'outras_receitas',      'Reembolso de Despesas'),
  ('colacor_sc', '1.02.02', 'receitas_financeiras', 'Rendimentos de Aplicações');

INSERT INTO public.fin_categoria_dre_mapping (company, omie_codigo, dre_linha, notas)
SELECT company, omie_codigo, dre_linha,
       'extrato-onda-b 2026-11-28 · desc=' || descricao || ' · lançamento de extrato sem título (edge v1.18)'
  FROM _mapa_extrato
ON CONFLICT (company, omie_codigo) DO NOTHING;

DO $post$
DECLARE
  v_ok int;
  v_desc int;
BEGIN
  SELECT count(*) INTO v_ok
    FROM _mapa_extrato e JOIN public.fin_categoria_dre_mapping m USING (company, omie_codigo)
   WHERE m.dre_linha = e.dre_linha;
  IF v_ok IS DISTINCT FROM 15 THEN
    RAISE EXCEPTION 'postcondicao: % de 15 pares na linha decidida (par ja mapeado por outra mao?)', v_ok;
  END IF;
  SELECT count(*) INTO v_desc
    FROM _mapa_extrato e JOIN public.fin_categorias c USING (company, omie_codigo)
   WHERE c.descricao = e.descricao;
  IF v_desc IS DISTINCT FROM 15 THEN
    RAISE EXCEPTION 'postcondicao: descricao do Omie mudou desde a decisao (% de 15 conferem)', v_desc;
  END IF;
  IF EXISTS (SELECT 1 FROM public.fin_categoria_dre_mapping
              WHERE (company, omie_codigo) IN (('colacor', '1.01.99'), ('colacor', '2.06.93'))) THEN
    RAISE EXCEPTION 'postcondicao: colacor 1.01.99/2.06.93 ganharam mapa — a decisao e mante-los FORA';
  END IF;
END
$post$;
