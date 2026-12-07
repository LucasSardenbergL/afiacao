-- ============================================================================================================
-- Giro de corante, Fase 2: os P2 do parecer do Fable sobre a corretiva do estimador WP (20261205180000, recibo #1796).
--
-- O parecer foi APLICAR, sem P0. Os P2 ficaram registrados sem mudar a migration e esperaram a A2 (20261206200000,
-- recibo #1802), que recriou o estimador. Esta migration NÃO recria o estimador: as correções estão nos helpers que ele
-- lê. Histórico: docs/historico/giro-corante-fase2.md.
-- Prova (PG17, controle + --falsificar, em LC_ALL=C e pt_BR.UTF-8):
--   - db/test-tint-estoque-wp-estimador.sh: corretiva → A2 → esta, cada uma na sua transação, como em prod;
--   - db/test-tint-politica-wp-motor.sh e db/test-tint-contagem-conciliacao.sh: a pilha inteira no template.
--
-- P2-1 · DOSE REDATADA PARA DEPOIS DA DESATIVAÇÃO SUMIA DO DOSADO (tint_estoque_wp_doses).
--   A dose era datada por least(greatest(data atual, maior data vista), p_ate). A janela da origem desativada é aberta
--   na desativação: [.., desativada_em). Com a dose dosada antes e redatada para depois, o clamp caía exatamente em
--   desativada_em, fora da janela, e o dosado perdia a dose: posição ALTA.
--   Agora a data é a MAIS TARDIA entre {data atual, maior vista, menor vista} que cai em [p_desde, p_ate]: uma data real,
--   dentro da janela, que a cobertura também julga direito. O clamp só fica como fallback, quando nenhuma das três cai
--   na janela (o intervalo visto atravessa a janela de ponta a ponta).
--   Limite: com janela aberta, esse fallback ainda cai na borda. Exige uma data intermediária nunca guardada, porque a
--   tabela só tem a menor e a maior. Prod em 06/12: 0 doses redatadas (data_min < data_max).
--   O sensor (tint_contagem_conciliacao_em_interno) lê o mesmo helper e herda a correção.
--
-- P2-2 · A NF ABSORVIDA PELO BOLSÃO FECHAVA OUTRO PEDIDO ABERTO (tint_entrada_wp_livro, casamento FIFO).
--   O 3º Codex fez a nota INTEIRA casar com pedido aberto (caso OV: a NF de B absorvida pela lata de A deixava B aberto
--   com as duas latas na loja). O efeito colateral: a NF de A, absorvida pela própria lata de A, fechava B, que ainda
--   estava em trânsito. A caminho ficava baixo e o motor recomprava B.
--   A NF não precede o pedido dela. Por isso a parte ABSORVIDA só fecha pedido enviado antes do fim do dia da emissão.
--   A parte não absorvida casa como antes. Com todos os pedidos elegíveis, é o mesmo FIFO da nota inteira (OV
--   inalterado). Emissão desconhecida (-infinity) casa com todos, como antes. O envio do PO manual já é datado mais
--   cedo, pelo início do retrato anterior, então nunca perde elegibilidade por isso.
--
-- P2-3 · avulsa_ml NEGATIVA NO WRAPPER PÚBLICO (tint_entrada_wp_em). Decisão: GRAMPEAR em 0 no wrapper.
--   - A avulsa interna é LÍQUIDA (nota − absorvido − casado) e fica < 0 quando a nota absorvida também fechou pedido.
--     É o termo que fecha a identidade do livro, e o interno continua assim.
--   - Na fronteira, a coluna quer dizer "nota sem pedido": litro negativo de nota não existe fisicamente, e a tela não
--     deve mostrar isso.
--   - Ninguém lê avulsa_ml do wrapper: nem src/, nem as edges. A tela de contagem lê a_caminho e vencido.
--   - A identidade já sai pronta no `inconsistente`, calculado com o valor líquido. Documentar em vez de grampear deixaria
--     o número cru exposto a todo consumidor futuro.
--   - O custo: recalcular a identidade por fora com as colunas do wrapper não fecha mais. Isso fica no COMMENT ON FUNCTION.
--
-- P2-4 · A PÓS COBRIA POUCO COM 0 CONTAGENS. A PÓS desta migration semeia, num subbloco desfeito por sentinela, uma
--   tabela de conversão e uma contagem do 1º WP do catálogo (prod tem 0 das duas). Depois EXECUTA:
--   - o estimador em c: valores exatos (dosado 0, entradas 0, total = contado);
--   - o estimador em now(): a contagem é a última; total = contado + entradas − dosado − projetado − descartado;
--   - o livro: a identidade recalculada por fora;
--   - o wrapper público, como service_role: avulsa ≥ 0, igual ao interno grampeado.
--
-- P2-5 · O1, id_item NULL→ID (tint_entrada_wp_pedidos). AINDA MORDIA depois da corretiva: o 1º retrato que viu o item do
--   PO casava por id_item OU pela sequência. Exemplo: o Omie entrega a linha com id_item NULL em dois retratos e com
--   ID no terceiro. O PO era datado pelo retrato anterior ao terceiro, a NF chegada entre o 1º e o 2º virava avulsa, o
--   PO ficava aberto e o a caminho dobrava (lado ALTO). Agora o 1º retrato é o 1º que viu o PO com o mesmo SKU, qualquer
--   que seja a identidade da linha. Mais cedo é o lado seguro. Prod em 06/12: 0 itens com id_item NULL.
--
-- P2-6 · MOLDE TRAVA → PRE → CREATE → PÓS (faltava a TRAVA na corretiva).
--   - TRAVA: um ALTER sem efeito em cada função recriada toma o lock antes de ler.
--   - PRE: o md5 do corpo vivo ∈ {prod, este}. Os de prod foram lidos via psql-ro em 06/12 e batem com a corretiva
--     20261205180000 (doses, pedidos, livro) e a base 20261205110000 (wrapper). Ausente ou outro ABORTA.
--   - PÓS: corpos, atributos e ACL, e o cenário do P2-4.
--   CREATE OR REPLACE preserva ACL e atributos: só o dono executa as internas (e o sandbox_exec da prod); o wrapper
--   segue SECURITY DEFINER para authenticated e service_role.
--
-- Fora do escopo: o P1 do Fable (absorção ambígua em dia de contagem), que é decisão do founder antes de ligar
-- qualquer WP no motor. Nenhum WP é ligado aqui.
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito em cada função viva que a PRE guarda ─────────────────────────────────
DO $trava$
DECLARE
  v_f text;
BEGIN
  FOREACH v_f IN ARRAY ARRAY[
    'public.tint_estoque_wp_doses(text, text, uuid, timestamptz, timestamptz)',
    'public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz)',
    'public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz)',
    'public.tint_entrada_wp_em(text, timestamptz)']
  LOOP
    IF to_regprocedure(v_f) IS NOT NULL THEN
      EXECUTE format('ALTER FUNCTION %s STABLE', to_regprocedure(v_f));
    END IF;
  END LOOP;
END
$trava$;

-- ── PRE: md5 EXATO de cada corpo vivo ∈ {prod medido em 06/12, este}. Ausente ou outro ABORTA ───────────────────
DO $pre$
DECLARE
  r record;
  v_vivo text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.tint_estoque_wp_doses(text, text, uuid, timestamptz, timestamptz)',
       '0e992ad9bed89499fb425aa0d9f49e66', '8db3589aefa3fc25a013e124b739ab0f'),
      ('public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz)',
       '386d2554da99f4a194bfdeac20fb41b4', '2c9631f57806d37a7e9b4f941aba12d6'),
      ('public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz)',
       'be718b768a9cbf5a304292107e1f0193', 'e85d2e9807a0f4acb16204b7471d4d03'),
      ('public.tint_entrada_wp_em(text, timestamptz)',
       '2dfecc28efd25d66dcf1446ce02b01fa', '928285fac3ec4d38b7c40d18607347e2')) AS t(f, prod, este)
  LOOP
    SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_vivo IS NULL OR v_vivo NOT IN (r.prod, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % com prosrc % (esperado %, o de prod): outra migration recriou a função; refaça a base',
        r.f, COALESCE(v_vivo, 'AUSENTE'), r.prod;
    END IF;
  END LOOP;
END
$pre$;

-- ── P2-1 · Doses: a data é a mais tardia data já vista DENTRO de [p_desde, p_ate] ──────────────────────────────
-- (Corpo da corretiva; muda só a 1ª coluna. Ver o cabeçalho.)
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_doses(p_account text, p_store_code text, p_tint_corante_id uuid,
                                                       p_desde timestamptz, p_ate timestamptz)
RETURNS TABLE (data_dosagem timestamptz, ml numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE((SELECT max(v.d) FROM unnest(ARRAY[p.data_dosagem, mx.data_max, mx.data_min]) v(d)
                    WHERE v.d >= p_desde AND v.d <= p_ate),
                  least(greatest(p.data_dosagem, mx.data_max), p_ate)),
         greatest(COALESCE(cur.ml, 0), COALESCE(mx.qtd_ml_max, 0))
    FROM public.tint_consumo_preparacao p
    LEFT JOIN LATERAL (
      SELECT sum(c.qtd_ml) AS ml
        FROM public.tint_consumo_corante c
       WHERE c.account = p.account AND c.store_code = p.store_code AND c.preparacao_id = p.preparacao_id
         AND c.tint_corante_id = p_tint_corante_id) cur ON true
    LEFT JOIN public.tint_consumo_dose_maxima mx
      ON mx.account = p.account AND mx.store_code = p.store_code AND mx.preparacao_id = p.preparacao_id
     AND mx.tint_corante_id = p_tint_corante_id
   WHERE p.account = p_account AND p.store_code = p_store_code
     AND greatest(p.data_dosagem, mx.data_max) >= p_desde      -- greatest/least ignoram o NULL de quem não tem máximo
     AND least(p.data_dosagem, mx.data_min) <= p_ate
     AND ((p.situacao = 'valida' AND cur.ml IS NOT NULL) OR mx.qtd_ml_max IS NOT NULL)
$$;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_doses(text, text, uuid, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- ── P2-5 · Linhas de pedido: o PO manual datado pelo 1º retrato que viu o PO com o mesmo SKU ───────────────────
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_pedidos(p_empresa text, p_tint_corante_id uuid,
                                                          p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (chave text, enviado_em timestamptz, ml numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH cat AS (
    SELECT c.sku_codigo_omie, c.ml_por_embalagem
      FROM public.tint_estoque_wp_catalogo(p_empresa) c
     WHERE c.tint_corante_id = p_tint_corante_id
  ), ultimo AS (
    -- O último retrato COMPLETO até p_agora; empate no concluido_em se desfaz pelo run_id (determinístico).
    SELECT r.run_id
      FROM public.reposicao_po_observado_run r
     WHERE r.empresa = p_empresa AND r.varredura_completa AND r.concluido_em <= p_agora
     ORDER BY r.concluido_em DESC, r.run_id DESC
     LIMIT 1
  )
  SELECT x.chave, x.enviado_em, x.ml FROM (
    -- Pedidos do app: os mesmos status do em_transito do motor (20261118120000), sem o corte de 7 dias.
    -- qtde_final vem em EMBALAGENS → ml pela embalagem do SKU.
    SELECT 'a' || pci.id::text AS chave,
           COALESCE(pcs.horario_disparo_real, pcs.enviado_portal_em, pcs.aprovado_em, pcs.horario_geracao, pcs.criado_em)
             AS enviado_em,
           pci.qtde_final * cat.ml_por_embalagem AS ml
      FROM public.pedido_compra_item pci
      JOIN public.pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
      JOIN cat ON cat.sku_codigo_omie = pci.sku_codigo_omie::text
     WHERE pcs.empresa = p_empresa
       AND pci.qtde_final > 0
       AND (
         (pcs.status IN ('aprovado_aguardando_disparo', 'disparado', 'disparado_simulado', 'concluido_recebido')
          AND NOT (pcs.status = 'aprovado_aguardando_disparo'
                   AND pcs.status_envio_portal IS NOT DISTINCT FROM 'erro_nao_retentavel'
                   AND pcs.portal_protocolo IS NULL
                   AND pcs.omie_pedido_compra_numero IS NULL))
         OR (pcs.status_envio_portal IN ('sucesso_portal', 'enviado_portal') AND pcs.portal_protocolo IS NOT NULL
             AND pcs.omie_pedido_compra_numero IS NULL AND pcs.status NOT IN ('cancelado', 'expirado_sem_aprovacao')))
    UNION ALL
    -- PO do Omie FORA do app, aberto no último retrato completo até p_agora. A quantidade é a CONTRIBUIÇÃO daquele
    -- retrato (o saldo do item já em litros), nunca quantidade × embalagem nem o máximo histórico. O item se
    -- identifica por id_item, ou pela sequência quando id_item é NULL.
    -- Envio (P0 do Codex retroativo): o retrato não traz a data do PO, e o 1º retrato que o viu pode vir DEPOIS da NF
    -- do próprio PO (a NF ficava avulsa e o PO aberto: a caminho em dobro). O PO nasceu depois do último retrato
    -- COMPLETO anterior a esse (ali ele não estava aberto): o INÍCIO desse retrato é o envio (3º Codex: a página é lida
    -- durante a varredura; datar pela conclusão punha depois da NF o PO criado entre a leitura e o fim). Sem retrato
    -- anterior, -infinity (cai fora do horizonte e a NF dele entra como avulsa). Mais cedo só deixa mais NFs casarem:
    -- a caminho mais baixo. Limite documentado: uma contagem que inclui a lata antes do 1º retrato que vê o PO (sem NF)
    -- não o confirma, e o retrato seguinte soma o PO ao a caminho até a NF chegar.
    SELECT 'o' || i.omie_codigo_pedido::text || ':' || COALESCE('i' || i.id_item::text, 's' || i.seq_item::text),
           COALESCE(ant.em, '-infinity'::timestamptz),
           i.contribuicao * 1000
      FROM ultimo u
      JOIN public.reposicao_po_observado_item i ON i.run_id = u.run_id
      JOIN cat ON cat.sku_codigo_omie = i.sku_codigo_omie::text
      -- o 1º retrato (completo ou não) que viu o item: o mesmo PO com o mesmo SKU, qualquer que seja a identidade da
      -- linha (P2 do Fable: o Omie pode trocar id_item NULL→ID, ou o contrário, entre retratos; casar por id_item OU
      -- pela sequência datava o PO pelo retrato da troca, e a NF dele virava avulsa com o PO aberto). Mais cedo = lado
      -- seguro (mais NFs casam; antes do horizonte, o PO sai do a caminho e a NF entra como avulsa).
      CROSS JOIN LATERAL (
        SELECT min(r0.concluido_em) AS em
          FROM public.reposicao_po_observado_item i0
          JOIN public.reposicao_po_observado_run r0 ON r0.run_id = i0.run_id
         WHERE r0.empresa = p_empresa AND r0.concluido_em <= p_agora AND i0.exclusao IS NULL
           AND i0.omie_codigo_pedido = i.omie_codigo_pedido
           AND i0.sku_codigo_omie = i.sku_codigo_omie) prim
      -- o INÍCIO do último retrato COMPLETO antes dele (empate no concluido_em: run_id, como no `ultimo`)
      LEFT JOIN LATERAL (
        SELECT rp.iniciado_em AS em
          FROM public.reposicao_po_observado_run rp
         WHERE rp.empresa = p_empresa AND rp.varredura_completa AND rp.concluido_em < prim.em
         ORDER BY rp.concluido_em DESC, rp.run_id DESC
         LIMIT 1) ant ON true
     WHERE i.exclusao IS NULL AND i.contribuicao > 0
       AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_sugerido a
                        WHERE a.empresa = p_empresa AND a.omie_pedido_compra_id = i.omie_codigo_pedido::text)
  ) x
  WHERE x.enviado_em >= p_desde AND x.enviado_em <= p_agora
$$;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- ── P2-2 · O livro: a parte absorvida só fecha pedido enviado até o fim do dia da emissão ──────────────────────
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_livro(p_empresa text, p_tint_corante_id uuid,
                                                        p_desde timestamptz, p_ate timestamptz,
                                                        p_contagens_ate timestamptz DEFAULT NULL)
RETURNS TABLE (
  tipo text, nfe_item_id uuid, conhecida_em timestamptz, ml numeric, desconhecido text,
  confirmado_ml numeric, absorvido_ml numeric, ambiguo_ml numeric, efetivado_ml numeric, pendente_ml numeric,
  pedido_ml numeric, nf_ml numeric, nf_sem_litros integer, nf_divergente integer, avulsa_ml numeric,
  chegou_pedido_ml numeric, orfao_ml numeric, incorporado_ml numeric, aberto_ml numeric, vencido_ml numeric,
  a_caminho_ml numeric, inconsistente boolean
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_cont_ate timestamptz := COALESCE(p_contagens_ate, p_ate);
  v_ev record;
  v_ped_em timestamptz[] := '{}';
  v_ped_u numeric[] := '{}';     -- aberto: sem NF e sem confirmação
  v_ped_c numeric[] := '{}';     -- confirmado numa contagem, ainda sem a nota
  v_todas timestamptz[];         -- todas as contagens do WP no horizonte até v_cont_ate (absorção ambígua)
  c_folga constant interval := interval '15 minutes';   -- created_at do item antes do COMMIT do importador
  v_orfao numeric := 0;          -- órfão ainda sem nota
  v_i integer;
  v_x numeric; v_take numeric;
  v_n numeric; v_conf numeric; v_abs numeric; v_q numeric; v_match numeric; v_av numeric; v_livre numeric;
  v_amb numeric;
  v_emissao_fim timestamptz;   -- fim do dia da emissão da NF (+infinity se desconhecida)
  s_ped numeric := 0; s_nf numeric := 0; s_sem integer := 0; s_div integer := 0;
  s_conf numeric := 0; s_abs numeric := 0; s_amb numeric := 0; s_ef numeric := 0; s_pend numeric := 0;
  s_av numeric := 0; s_x numeric := 0; s_orfao numeric := 0;
  v_aberto numeric := 0; v_venc numeric := 0;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  v_todas := ARRAY(SELECT tc.contado_em
                     FROM public.tint_contagem_item ti
                     JOIN public.tint_contagem tc ON tc.id = ti.contagem_id
                    WHERE ti.tint_corante_id = p_tint_corante_id AND tc.empresa = p_empresa
                      AND tc.contado_em >= p_desde AND tc.contado_em <= v_cont_ate);

  FOR v_ev IN
    SELECT e.* FROM (
      SELECT 1 AS ord, p.enviado_em AS em, p.chave AS chave, p.ml AS ml, NULL::uuid AS nf_id,
             NULL::timestamptz AS efetivado_em, NULL::timestamptz AS emitida_em, NULL::text AS desconhecido
        FROM public.tint_entrada_wp_pedidos(p_empresa, p_tint_corante_id, p_desde, p_ate) p
      UNION ALL
      SELECT 2, tc.contado_em, tc.id::text, ti.chegou_pedido_ml, NULL, NULL, NULL, NULL
        FROM public.tint_contagem_item ti
        JOIN public.tint_contagem tc ON tc.id = ti.contagem_id
       WHERE ti.tint_corante_id = p_tint_corante_id AND tc.empresa = p_empresa
         AND tc.contado_em >= p_desde AND tc.contado_em <= v_cont_ate
      UNION ALL
      SELECT 3, n.conhecida_em, n.nfe_item_id::text, n.ml, n.nfe_item_id, n.efetivado_em, n.emitida_em, n.desconhecido
        FROM public.tint_entrada_wp_nfs(p_empresa, p_tint_corante_id, p_desde, p_ate) n
    ) e
    ORDER BY e.em, e.ord, e.chave
  LOOP
    IF v_ev.ord = 1 THEN
      v_ped_em := v_ped_em || v_ev.em;
      v_ped_u := v_ped_u || v_ev.ml;
      v_ped_c := v_ped_c || 0::numeric;
      s_ped := s_ped + v_ev.ml;

    ELSIF v_ev.ord = 2 THEN
      v_x := v_ev.ml;
      s_x := s_x + v_x;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
        EXIT WHEN v_x <= 0;
        v_take := least(v_ped_u[v_i], v_x);
        v_ped_u[v_i] := v_ped_u[v_i] - v_take;
        v_ped_c[v_i] := v_ped_c[v_i] + v_take;
        v_x := v_x - v_take;
      END LOOP;
      v_orfao := v_orfao + v_x;
      s_orfao := s_orfao + v_x;

    ELSE
      IF v_ev.desconhecido = 'nf_unidade_desconhecida' THEN
        s_sem := s_sem + 1;
      ELSIF v_ev.desconhecido IS NOT NULL THEN
        s_div := s_div + 1;
      END IF;
      v_n := COALESCE(v_ev.ml, 0);
      s_nf := s_nf + v_n;

      -- 1) nota de latas já confirmadas sem NF: o bolsão em ordem de pedido, depois o órfão
      v_abs := 0;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_c, 1), 0) LOOP
        EXIT WHEN v_n - v_abs <= 0;
        v_take := least(v_ped_c[v_i], v_n - v_abs);
        v_ped_c[v_i] := v_ped_c[v_i] - v_take;
        v_abs := v_abs + v_take;
      END LOOP;
      v_take := least(v_orfao, v_n - v_abs);
      v_orfao := v_orfao - v_take;
      v_abs := v_abs + v_take;

      -- 2) o que resta, visto numa contagem ATÉ p_ate enquanto pendente (a vista futura não credita: 3º Codex)
      SELECT COALESCE(sum(v.ml), 0) INTO v_conf
        FROM public.tint_contagem_entrada_vista v
        JOIN public.tint_contagem tc ON tc.id = v.contagem_id
       WHERE v.nfe_item_id = v_ev.nf_id AND v.tint_corante_id = p_tint_corante_id
         AND tc.empresa = p_empresa AND tc.contado_em <= p_ate;
      v_conf := least(v_conf, v_n - v_abs);
      v_livre := v_n - v_abs - v_conf;

      -- 3) a nota INTEIRA casa com pedido aberto enviado antes dela (absorver não devolve o pedido: 3º Codex), em
      --    ordem. 1º a parte absorvida, só nos pedidos enviados até o fim do dia da emissão (P2 do Fable: a nota da
      --    lata já confirmada não é de pedido feito depois dela); depois o resto, em qualquer pedido aberto. Com
      --    todos os pedidos elegíveis, é o mesmo FIFO da nota inteira. 24 horas, e não '1 day': o fim do dia de São
      --    Paulo (sem horário de verão) sem depender do TimeZone da sessão.
      v_emissao_fim := CASE WHEN v_ev.emitida_em > '-infinity'::timestamptz
                            THEN v_ev.emitida_em + interval '24 hours' ELSE 'infinity'::timestamptz END;
      v_match := 0;
      v_q := v_abs;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
        EXIT WHEN v_q - v_match <= 0;
        CONTINUE WHEN v_ped_em[v_i] >= v_emissao_fim;
        v_take := least(v_ped_u[v_i], v_q - v_match);
        v_ped_u[v_i] := v_ped_u[v_i] - v_take;
        v_match := v_match + v_take;
      END LOOP;
      v_q := v_match + (v_n - v_abs);
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
        EXIT WHEN v_q - v_match <= 0;
        v_take := least(v_ped_u[v_i], v_q - v_match);
        v_ped_u[v_i] := v_ped_u[v_i] - v_take;
        v_match := v_match + v_take;
      END LOOP;
      v_av := (v_n - v_abs) - v_match;   -- líquida: < 0 quando a nota absorvida também fechou pedido

      -- 4) emitida antes de uma contagem do WP e conhecida depois dela (ou até c_folga antes): a parte livre
      v_amb := 0;
      IF v_livre > 0 AND EXISTS (SELECT 1 FROM unnest(v_todas) c(em)
                                  WHERE c.em >= v_ev.emitida_em AND c.em < v_ev.em + c_folga) THEN
        v_amb := v_livre;
      END IF;

      tipo := 'nf';
      nfe_item_id := v_ev.nf_id;
      conhecida_em := v_ev.em;
      ml := v_ev.ml;
      desconhecido := v_ev.desconhecido;
      confirmado_ml := v_conf;
      absorvido_ml := v_abs;
      ambiguo_ml := v_amb;
      IF v_ev.efetivado_em IS NOT NULL AND v_ev.efetivado_em <= p_ate THEN
        efetivado_ml := v_livre - v_amb;
        pendente_ml := 0;
      ELSE
        efetivado_ml := 0;
        pendente_ml := v_livre - v_amb;
      END IF;
      s_conf := s_conf + v_conf; s_abs := s_abs + v_abs; s_amb := s_amb + v_amb; s_av := s_av + v_av;
      s_ef := s_ef + efetivado_ml; s_pend := s_pend + pendente_ml;
      RETURN NEXT;
    END IF;
  END LOOP;

  FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
    v_aberto := v_aberto + v_ped_u[v_i];
    IF v_ped_em[v_i] < p_ate - make_interval(days => k.pedido_validade_dias) THEN
      v_venc := v_venc + v_ped_u[v_i];
    END IF;
  END LOOP;

  tipo := 'saldo';
  nfe_item_id := NULL; conhecida_em := NULL; ml := NULL; desconhecido := NULL;
  confirmado_ml := s_conf; absorvido_ml := s_abs; ambiguo_ml := s_amb; efetivado_ml := s_ef; pendente_ml := s_pend;
  pedido_ml := s_ped;
  nf_ml := s_nf;
  nf_sem_litros := s_sem;
  nf_divergente := s_div;
  avulsa_ml := s_av;
  chegou_pedido_ml := s_x;
  orfao_ml := s_orfao;
  incorporado_ml := s_conf + s_x + s_ef;
  aberto_ml := v_aberto;
  vencido_ml := v_venc;
  a_caminho_ml := s_pend + v_aberto - v_venc;
  inconsistente := abs((s_ped + s_av + s_orfao) - (incorporado_ml + a_caminho_ml + v_venc + s_amb)) > 0.5;
  RETURN NEXT;
END
$$;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

-- ── P2-3 · Wrapper público: avulsa_ml grampeada em 0 (o interno segue líquido) ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, horizonte timestamptz,
  pedido_ml numeric, nf_ml numeric, avulsa_ml numeric, incorporado_ml numeric, pendente_nf_ml numeric,
  aberto_ml numeric, a_caminho_ml numeric, vencido_ml numeric, orfao_ml numeric, ambiguo_ml numeric,
  nf_sem_litros integer, nf_divergente integer,
  ultima_contagem_id uuid, ultima_contagem_em timestamptz, incorporado_na_contagem_ml numeric,
  inconsistente boolean
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false)
          OR COALESCE(public.has_role(auth.uid(), 'employee'::public.app_role), false)) THEN
    RAISE EXCEPTION 'tint_entrada_wp_em: sem permissão' USING ERRCODE = '42501';
  END IF;
  -- avulsa_ml interna é LÍQUIDA e pode ser < 0 (a identidade do livro pede); na fronteira, é a nota sem pedido: ≥ 0.
  RETURN QUERY
  SELECT i.tint_corante_id, i.wp_codigo, i.horizonte, i.pedido_ml, i.nf_ml, greatest(i.avulsa_ml, 0::numeric),
         i.incorporado_ml, i.pendente_nf_ml, i.aberto_ml, i.a_caminho_ml, i.vencido_ml, i.orfao_ml, i.ambiguo_ml,
         i.nf_sem_litros, i.nf_divergente, i.ultima_contagem_id, i.ultima_contagem_em, i.incorporado_na_contagem_ml,
         i.inconsistente
    FROM public.tint_entrada_wp_em_interno(p_empresa, p_agora) i;
END
$$;

COMMENT ON FUNCTION public.tint_entrada_wp_em(text, timestamptz) IS
  'Livro de entradas WP no instante (tela e motor; staff ou service_role). avulsa_ml é a nota sem pedido, grampeada '
  'em 0; o interno a guarda LÍQUIDA (pode ser < 0) para fechar a identidade. A identidade é o `inconsistente`: não a '
  'recalcule por fora com estas colunas.';

-- ── PÓS: corpos = estes, atributos e ACL preservados, e o estimador RODA com contagem (PL/pgSQL é late-bound) ──
DO $pos$
DECLARE
  r record;
  v record;
  v_r text;
  k record;
  v_wp uuid;
  v_c timestamptz;
  v_id uuid := gen_random_uuid();
  v_n integer;
  e record;
  l record;
  v_desc numeric;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.tint_estoque_wp_doses(text, text, uuid, timestamptz, timestamptz)', '8db3589aefa3fc25a013e124b739ab0f', false),
      ('public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz)', '2c9631f57806d37a7e9b4f941aba12d6', false),
      ('public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz)', 'e85d2e9807a0f4acb16204b7471d4d03', false),
      ('public.tint_entrada_wp_em(text, timestamptz)', '928285fac3ec4d38b7c40d18607347e2', true)) AS t(f, md5, definer)
  LOOP
    SELECT p.prosrc, p.prosecdef, p.provolatile, array_to_string(p.proconfig, ';') AS cfg INTO v
      FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF md5(v.prosrc) IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: % não é o corpo desta migration (md5 %)', r.f, md5(v.prosrc);
    END IF;
    IF v.prosecdef IS DISTINCT FROM r.definer OR v.provolatile <> 's'
       OR v.cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
      RAISE EXCEPTION 'POS FALHOU: atributos de % mudaram', r.f;
    END IF;
    FOREACH v_r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
      IF has_function_privilege(v_r, r.f, 'EXECUTE') IS DISTINCT FROM (r.definer AND v_r <> 'anon') THEN
        RAISE EXCEPTION 'POS FALHOU: EXECUTE de % em % mudou', v_r, r.f;
      END IF;
    END LOOP;
  END LOOP;

  -- Cenário com contagem (P2-4), desfeito pela sentinela TPOS0: só ela é engolida; qualquer outra falha SOBE.
  BEGIN
    SELECT * INTO k FROM public.tint_estoque_wp_constantes();
    SELECT c.tint_corante_id INTO v_wp FROM public.tint_estoque_wp_catalogo('OBEN') c ORDER BY c.wp_codigo LIMIT 1;
    IF v_wp IS NULL THEN
      RAISE EXCEPTION 'POS FALHOU: catálogo WP da OBEN vazio (o cenário não roda)';
    END IF;
    -- A contagem é a ÚLTIMA do depósito, ≤ now(): há 2 dias, ou logo depois da última real.
    SELECT greatest(now() - interval '2 days', COALESCE(max(tc.contado_em), '-infinity') + interval '1 millisecond')
      INTO v_c FROM public.tint_contagem tc WHERE tc.empresa = 'OBEN';
    IF v_c > now() THEN
      RAISE EXCEPTION 'POS FALHOU: contagem real no futuro (%)', v_c;
    END IF;
    INSERT INTO public.tint_contagem (id, client_uuid, empresa, contado_em, contado_por, payload_md5, resultado)
    VALUES (v_id, gen_random_uuid(), 'OBEN', v_c, '00000000-0000-0000-0000-000000000000', 'pos', '{}'::jsonb);
    INSERT INTO public.tint_contagem_item (contagem_id, tint_corante_id, latas_qt, latas_gl, sobra_quartos, chegou_qt,
                                           chegou_gl, ml_lacrado, ml_sobra, chegou_ml, chegou_pedido_ml, a_caminho_ml,
                                           vencido_ml)
    VALUES (v_id, v_wp, 1, 0, 0, 0, 0, k.lata_qt_ml, 0, 0, 0, 0, 0);
    -- Uma leitura de 500 ml por origem ativa em c, cada uma com a sua tabela de conversão (prod não tem nenhuma).
    WITH o AS (
      SELECT o.account, o.store_code FROM public.tint_estoque_origem o
       WHERE o.empresa = 'OBEN' AND o.ativa_desde <= v_c AND (o.desativada_em IS NULL OR o.desativada_em > v_c)
    ), cv AS (
      INSERT INTO public.tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde,
                                                  volume_morto_ml, resolucao_ml)
      SELECT o.account, o.store_code, v_wp,
             COALESCE((SELECT max(x.versao) FROM public.tint_canister_conversao x
                        WHERE x.account = o.account AND x.store_code = o.store_code AND x.tint_corante_id = v_wp), 0) + 1,
             '2000-01-01', 150, 25
        FROM o
      RETURNING id, account, store_code
    )
    INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, altura_mm, conversao_id, ml)
    SELECT v_id, v_wp, cv.account, cv.store_code, 50, cv.id, 500 FROM cv;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n < 1 THEN
      RAISE EXCEPTION 'POS FALHOU: nenhuma origem ativa da OBEN em % (o cenário não exercita o canister)', v_c;
    END IF;

    -- 1) No instante da contagem: valores exatos.
    SELECT * INTO e FROM public.tint_estoque_wp_estimado_em_interno('OBEN', v_c) x WHERE x.tint_corante_id = v_wp;
    IF e.contagem_id IS DISTINCT FROM v_id OR e.contado_ml IS DISTINCT FROM k.lata_qt_ml + 500 * v_n
       OR e.entradas_ml IS DISTINCT FROM 0::numeric OR e.dosado_ml IS DISTINCT FROM 0::numeric
       OR e.projetado_ml IS DISTINCT FROM 0::numeric OR e.total_ml IS DISTINCT FROM e.contado_ml THEN
      RAISE EXCEPTION 'POS FALHOU: estimador em c (contagem %, contado %, entradas %, dosado %, projetado %, total %)',
        e.contagem_id, e.contado_ml, e.entradas_ml, e.dosado_ml, e.projetado_ml, e.total_ml;
    END IF;

    -- 2) Agora: a contagem é a última e o total fecha com as parcelas (doses reais desde c, pela dose máxima).
    SELECT * INTO e FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now()) x WHERE x.tint_corante_id = v_wp;
    SELECT COALESCE(sum((j ->> 'descartado_ml')::numeric), 0) INTO v_desc FROM jsonb_array_elements(e.canisters) j;
    IF e.contagem_id IS DISTINCT FROM v_id OR e.estado = 'sem_contagem' OR NOT (e.dosado_ml >= 0)
       OR (e.total_ml IS NOT NULL
           AND abs(e.total_ml - (e.contado_ml + e.entradas_ml - e.dosado_ml - e.projetado_ml - v_desc)) > 0.001) THEN
      RAISE EXCEPTION 'POS FALHOU: estimador agora (contagem %, estado %, total %, contado %, entradas %, dosado %, projetado %)',
        e.contagem_id, e.estado, e.total_ml, e.contado_ml, e.entradas_ml, e.dosado_ml, e.projetado_ml;
    END IF;

    -- 3) O livro do WP fecha a identidade recalculada por fora.
    SELECT * INTO l FROM public.tint_entrada_wp_em_interno('OBEN', now()) x WHERE x.tint_corante_id = v_wp;
    IF l.inconsistente IS DISTINCT FROM false
       OR abs((l.pedido_ml + l.avulsa_ml + l.orfao_ml) - (l.incorporado_ml + l.a_caminho_ml + l.vencido_ml + l.ambiguo_ml)) > 0.5
       OR l.ultima_contagem_id IS DISTINCT FROM v_id THEN
      RAISE EXCEPTION 'POS FALHOU: livro do WP não fecha (pedido %, avulsa %, órfão %, incorporado %, a caminho %, vencido %, ambíguo %)',
        l.pedido_ml, l.avulsa_ml, l.orfao_ml, l.incorporado_ml, l.a_caminho_ml, l.vencido_ml, l.ambiguo_ml;
    END IF;

    -- 4) O wrapper público, como service_role: avulsa ≥ 0 e igual ao interno grampeado, WP a WP.
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
    SELECT count(*) INTO v_n
      FROM public.tint_entrada_wp_em('OBEN', now()) w
      FULL JOIN public.tint_entrada_wp_em_interno('OBEN', now()) i ON i.tint_corante_id = w.tint_corante_id
     WHERE w.tint_corante_id IS NULL OR i.tint_corante_id IS NULL
        OR w.avulsa_ml IS DISTINCT FROM greatest(i.avulsa_ml, 0::numeric) OR NOT (w.avulsa_ml >= 0)
        OR w.a_caminho_ml IS DISTINCT FROM i.a_caminho_ml;
    IF v_n <> 0 THEN
      RAISE EXCEPTION 'POS FALHOU: wrapper público difere do interno grampeado em % WP', v_n;
    END IF;

    RAISE EXCEPTION USING ERRCODE = 'TPOS0', MESSAGE = 'PÓS: desfaz o cenário de contagem';
  EXCEPTION
    WHEN SQLSTATE 'TPOS0' THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.tint_contagem tc WHERE tc.id = v_id) THEN
    RAISE EXCEPTION 'POS FALHOU: o cenário de contagem não foi desfeito';
  END IF;
END
$pos$;
