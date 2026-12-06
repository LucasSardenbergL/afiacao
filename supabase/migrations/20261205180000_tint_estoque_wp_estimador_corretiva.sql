-- ============================================================================================================
-- Giro de corante, Fase 2: corretiva do estimador WP (20261205110000, aplicado no recibo #1771).
--
-- Fecha o parecer do Codex retroativo de 05/12 (reasoning max): contraexemplos em que a posição física (total + a
-- caminho) ficava ALTA com estado 'ok'. Nenhum WP está ligado ao motor (PR 5, desligado): esta correção vem antes.
-- Prova: db/test-tint-estoque-wp-estimador.sh (PG17, controle + --falsificar, C e pt_BR.UTF-8), que aplica a
-- migration-base e esta por cima; db/test-tint-politica-wp-motor.sh e db/test-tint-contagem-conciliacao.sh também
-- rodam sobre esta.
--
-- Regra que guia tudo: sem vínculo NF↔pedido por item (não existe em prod), o casamento é por WP, FIFO, litros
-- fungíveis, e todo erro residual só pode deixar a posição BAIXA.
--
-- P0 · posição acima da real
--   1. NF CASADA, emitida antes de uma contagem e cadastrada depois dela: a absorção ambígua valia só para a avulsa.
--      Agora vale para a parte livre de QUALQUER NF nessa janela (a lata pode estar na contagem sem que a tela
--      pudesse perguntar; casar com um pedido posterior não muda isso). O pedido casado sai do a caminho do mesmo jeito.
--   2. PO MANUAL datado pelo 1º retrato que o viu: a NF que chegasse entre a criação do PO e esse retrato ficava avulsa
--      e o PO, aberto (a caminho em dobro). O envio passa a ser o último retrato COMPLETO ANTERIOR ao 1º que o viu (o PO
--      não existia, aberto, ali); sem retrato anterior, -infinity (fora do horizonte). Mais cedo = lado seguro.
--   3. REPARO DE CABEÇALHO: o item inserido depois num cabeçalho antigo herdava o created_at antigo. A NF passa a ser
--      conhecida em greatest(cabeçalho, item).
--   4. CONFERÊNCIA PARCIAL: item em 'em_conferencia' (ou qualquer estado fora de pendente/conferido) ou com unidades
--      escaneadas sem estar conferido vira litros desconhecidos. Sem nenhum sinal local (pendente, 0 escaneado) segue
--      a faturada: é o limite conhecido do §4.3 (a efetivação em prod vem da reconciliação com o Omie).
--   5. VOLUME MORTO de origem ativada depois da contagem: a calibração vinha da leitura da contagem (inexistente) e o
--      COALESCE(morto, 0) fazia útil > real. Agora vem da tabela de conversão vigente; sem ela, com líquido no
--      canister, o WP fica 'desconhecido' e o indisponível NULL (ausente ≠ zero). A desativação formal depois da
--      contagem tira o líquido da máquina (descartado sai do total; transferido vai para a sobra) — a mesma semântica
--      da prontidão M02 (PR 6), que recria esta função depois desta.
-- P1
--   6. IDENTIDADE PÚBLICA: a linha 'saldo' publicava o órfão RESTANTE; a identidade usa o CRIADO. Publica o criado.
--   7. CONTAGEM OFFLINE confirmando a mesma lata pela NF e pelo pedido: a NF agora absorve a nota de latas já
--      confirmadas sem NF ANTES de creditar a parte vista numa contagem (a vista redundante não entra 2×); e a leitura
--      no instante usa todas as contagens já gravadas (uma posterior que já confirmou a lata baixa o a caminho de uma
--      leitura histórica). A RPC segue limitando o "chegou" pelo a caminho do PRÓPRIO instante.
--   8. EDIÇÃO DE DOSE (200 → 50) reescrevia o passado: a promoção apaga e reinsere os itens. Nova tabela
--      tint_consumo_dose_maxima (gatilho em tint_consumo_corante) guarda o maior total já visto por preparação e WP; o
--      estimador usa greatest(atual, máximo). Semente com o estado atual.
-- P2
--   9. FUSO: o regex aceitava '2026-11-18' ('-18' parecia offset). Exige data, T, hora e fuso.
--
-- 3º parecer do Codex (06/12), sobre esta mesma migration (ainda não aplicada; as correções entram nela):
--  10. ÓRFÃO/BOLSÃO × VISTA: a NF absorvida por lata já confirmada sem nota deixava o pedido B, enviado antes dela,
--      ABERTO (2.430 para 1.620 reais). A nota casa com pedido aberto pelos litros INTEIROS: absorver não devolve o
--      pedido. A avulsa da 'saldo' passa a ser LÍQUIDA (nota não casada − nota absorvida que fechou pedido; pode ser
--      < 0), o termo que mantém a identidade.
--  11. VISTA FUTURA: a leitura usa todas as contagens (o "chegou" de uma posterior baixa o a caminho histórico), mas a
--      parte VISTA numa contagem posterior a p_ate não credita a NF em p_ate (entrava em dobro: 810 + 810).
--  12. DESTINO NULL: a CHECK da base aceita desativada_em com destino NULL (NULL IN (...) é NULL). NULL é descartado.
--  13. PO MANUAL datado pelo INÍCIO (iniciado_em) do retrato completo anterior, não pela conclusão: a página do Omie é
--      lida durante a varredura, e o PO criado depois da leitura e antes da conclusão saía datado depois da NF dele.
--      Limite documentado: contagem que inclui a lata ANTES do 1º retrato que vê o PO (sem NF) ainda soma o PO ao a
--      caminho até a NF chegar (prod: 0 PO manual de WP aberto; todo pedido passa por aprovação humana).
--  14. CORRIDA DE VISIBILIDADE: o created_at do item é anterior ao COMMIT do importador; uma contagem nesse intervalo
--      não pôde ver a NF. A absorção ambígua vale para contagem até 15 min DEPOIS de a NF ser conhecida (só baixa).
--      A RPC escolhe as NFs que recebem o "chegou" ANTES de gravar o próprio item (a contagem não absorve a si mesma).
--  15. LOTE ESCANEADO sem o UPDATE do item (confirmUnit grava o lote antes, noutra requisição): conferência começada.
--  16. UNIDADE AMBÍGUA: 'conferido' só vale se a conferida bater em LATAS (a tela conta 1 por lata; 81 = 81 L passava
--      com 100 QT faturadas e 81 chegadas).
--  17. DESCARTE depois da última contagem (descartado ou NULL) deixa o WP 'desconhecido' até recontar: a recarga não
--      registrada antes dele some do cálculo (810 úteis para 0). Transferido segue calculando.
--  18. DOSE COM DATA MUDADA na repromoção: tint_consumo_dose_maxima guarda também data_min/data_max já vistas; a dose
--      entra na janela se QUALQUER data vista cai nela (lado seguro: mais dosado).
--
-- Preserva a assinatura e as colunas de retorno de todas as funções recriadas (o motor do PR 5 lê
-- tint_estoque_wp_estimado_em_interno e tint_estoque_wp_catalogo; o sensor do PR 4 lê tint_entrada_wp_livro com 4
-- argumentos). CREATE OR REPLACE preserva o ACL; a PÓS confere. Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT
-- aqui: a transação é do executor).
--
-- Pré-flight (psql-ro, 05/12): o md5 do prosrc das 7 funções recriadas na PROD é igual ao do repo (20261205110000).
-- ============================================================================================================

-- ── PRE anti-deriva: cada função recriada aqui tem de estar EXATAMENTE como o 20261205110000 a deixou ───────────
DO $pre$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.tint_entrada_wp_pedidos(text,uuid,timestamptz,timestamptz)', 'cd57e4951f29d303dac608a2e0d34445'),
      ('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)', 'a906061f1084072198b9b9ce2b23e6b0'),
      ('public.tint_entrada_wp_livro(text,uuid,timestamptz,timestamptz,timestamptz)', '71c3f5ecd0f1db616583604900e4a9af'),
      ('public.tint_entrada_wp_em_interno(text,timestamptz)', 'b210f27fc1c2648d2d75d8d7e0863536'),
      ('public.tint_estoque_wp_estimado_em_interno(text,timestamptz)', 'acf0c49cce4fd75ed0b57844058f5da4'),
      ('public.tint_contagem_registrar(jsonb)', '76091413bbfda5e870122b585a1cd79c'),
      ('public.tint_recarga_registrar(jsonb)', 'f700a1db6163f14ccc503e1e5887c4ee')) AS t(f, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'PRE FALHOU: % com prosrc % (esperado %): outra migration recriou a função; refaça a base',
        r.f, COALESCE(v_md5, 'AUSENTE'), r.md5;
    END IF;
  END LOOP;
END
$pre$;

-- ── Dose máxima já vista por preparação e WP (P1: a edição na origem não reescreve o passado) ───────────────────
CREATE TABLE IF NOT EXISTS public.tint_consumo_dose_maxima (
  account         text NOT NULL,
  store_code      text NOT NULL,
  preparacao_id   text NOT NULL,
  tint_corante_id uuid NOT NULL REFERENCES public.tint_corantes(id),
  qtd_ml_max      numeric NOT NULL CHECK (qtd_ml_max >= 0 AND qtd_ml_max < 'Infinity'),   -- < Infinity recusa NaN
  data_min        timestamptz NOT NULL,   -- a menor e a maior data de dosagem já vistas (a repromoção pode mudá-la)
  data_max        timestamptz NOT NULL,
  atualizado_em   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account, store_code, preparacao_id, tint_corante_id),
  CHECK (data_min <= data_max)
);
ALTER TABLE public.tint_consumo_dose_maxima ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tint_consumo_dose_maxima FROM PUBLIC, anon, authenticated, service_role;

-- O gatilho roda no caminho da promoção do consumo: não pode derrubá-la. Só grava total finito e ≥ 0 (o CHECK de
-- tint_consumo_corante já garante 0 < qtd_ml ≤ 18.000 por item) e só SOBE o máximo e só ALARGA as datas vistas (a do
-- item e a do cabeçalho: a promoção grava o cabeçalho antes de reinserir os itens).
CREATE OR REPLACE FUNCTION public.tint_consumo_dose_maxima_registrar()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO public.tint_consumo_dose_maxima AS m (account, store_code, preparacao_id, tint_corante_id, qtd_ml_max,
                                                    data_min, data_max)
  SELECT c.account, c.store_code, c.preparacao_id, c.tint_corante_id, sum(c.qtd_ml),
         least(min(c.data_dosagem), min(p.data_dosagem)), greatest(max(c.data_dosagem), max(p.data_dosagem))
    FROM public.tint_consumo_corante c
    LEFT JOIN public.tint_consumo_preparacao p
      ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
   WHERE c.account = NEW.account AND c.store_code = NEW.store_code AND c.preparacao_id = NEW.preparacao_id
     AND c.tint_corante_id = NEW.tint_corante_id
   GROUP BY c.account, c.store_code, c.preparacao_id, c.tint_corante_id
  HAVING sum(c.qtd_ml) >= 0 AND sum(c.qtd_ml) < 'Infinity'::numeric
  ON CONFLICT (account, store_code, preparacao_id, tint_corante_id) DO UPDATE
     SET qtd_ml_max = greatest(m.qtd_ml_max, EXCLUDED.qtd_ml_max),
         data_min = least(m.data_min, EXCLUDED.data_min),
         data_max = greatest(m.data_max, EXCLUDED.data_max),
         atualizado_em = now()
   WHERE EXCLUDED.qtd_ml_max > m.qtd_ml_max OR EXCLUDED.data_min < m.data_min OR EXCLUDED.data_max > m.data_max;
  RETURN NULL;
END
$$;
REVOKE ALL ON FUNCTION public.tint_consumo_dose_maxima_registrar() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS tint_consumo_dose_maxima_trg ON public.tint_consumo_corante;
CREATE TRIGGER tint_consumo_dose_maxima_trg
  AFTER INSERT OR UPDATE OF qtd_ml, tint_corante_id, data_dosagem ON public.tint_consumo_corante
  FOR EACH ROW WHEN (NEW.tint_corante_id IS NOT NULL)
  EXECUTE FUNCTION public.tint_consumo_dose_maxima_registrar();

-- Semente: o estado atual (o passado já reescrito não volta; daqui em diante nada desce nem encolhe).
INSERT INTO public.tint_consumo_dose_maxima AS m (account, store_code, preparacao_id, tint_corante_id, qtd_ml_max,
                                                  data_min, data_max)
SELECT c.account, c.store_code, c.preparacao_id, c.tint_corante_id, sum(c.qtd_ml),
       least(min(c.data_dosagem), min(p.data_dosagem)), greatest(max(c.data_dosagem), max(p.data_dosagem))
  FROM public.tint_consumo_corante c
  LEFT JOIN public.tint_consumo_preparacao p
    ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
 WHERE c.tint_corante_id IS NOT NULL
 GROUP BY c.account, c.store_code, c.preparacao_id, c.tint_corante_id
HAVING sum(c.qtd_ml) >= 0 AND sum(c.qtd_ml) < 'Infinity'::numeric
ON CONFLICT (account, store_code, preparacao_id, tint_corante_id) DO UPDATE
   SET qtd_ml_max = greatest(m.qtd_ml_max, EXCLUDED.qtd_ml_max),
       data_min = least(m.data_min, EXCLUDED.data_min),
       data_max = greatest(m.data_max, EXCLUDED.data_max),
       atualizado_em = now()
 WHERE EXCLUDED.qtd_ml_max > m.qtd_ml_max OR EXCLUDED.data_min < m.data_min OR EXCLUDED.data_max > m.data_max;

-- Doses de um WP numa origem, por preparação: greatest(itens atuais, máximo já visto). Uma preparação que já teve
-- dose válida conta mesmo que a origem a rejeite ou apague depois (lado seguro: mais dosado, posição mais baixa).
-- Data (P0 do 3º Codex): a repromoção pode mudar a data de dosagem. A preparação entra na janela se o intervalo das
-- datas já vistas [menor, maior] (com a atual do cabeçalho) a toca, e é datada pela mais TARDIA dentro da janela.
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_doses(p_account text, p_store_code text, p_tint_corante_id uuid,
                                                       p_desde timestamptz, p_ate timestamptz)
RETURNS TABLE (data_dosagem timestamptz, ml numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT least(greatest(p.data_dosagem, mx.data_max), p_ate),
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

-- ── Linhas de pedido (P0-2: o PO manual datado pelo último retrato completo ANTERIOR ao que o viu) ──────────────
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
      -- o 1º retrato (completo ou não) que viu o item
      CROSS JOIN LATERAL (
        SELECT min(r0.concluido_em) AS em
          FROM public.reposicao_po_observado_item i0
          JOIN public.reposicao_po_observado_run r0 ON r0.run_id = i0.run_id
         WHERE r0.empresa = p_empresa AND r0.concluido_em <= p_agora AND i0.exclusao IS NULL
           AND i0.omie_codigo_pedido = i.omie_codigo_pedido
           AND i0.id_item IS NOT DISTINCT FROM i.id_item
           AND (i.id_item IS NOT NULL OR i0.seq_item = i.seq_item)) prim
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

-- ── Linhas de NF (P0-3: conhecida pelo item; P0-4: conferência parcial = litros desconhecidos) ──────────────────
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nfs(p_empresa text, p_tint_corante_id uuid,
                                                      p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (nfe_item_id uuid, ml numeric, conhecida_em timestamptz, efetivado_em timestamptz,
               emitida_em timestamptz, desconhecido text)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT i.id,
         CASE WHEN d.motivo IS NULL THEN i.quantidade_nfe * 1000 END,
         -- O item inserido depois num cabeçalho antigo (reparo da importação) é conhecido quando entrou, não antes.
         greatest(nr.created_at, i.created_at),
         CASE WHEN nr.status = 'efetivado' THEN nr.efetivado_at END,
         -- A NF-e sai antes do transporte: a lata não chega antes do dia da emissão (início do dia, lado seguro).
         COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', '-infinity'::timestamptz),
         d.motivo
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos nr ON nr.id = i.nfe_recebimento_id
    JOIN public.tint_estoque_deposito dep ON dep.empresa = p_empresa
    JOIN public.warehouses w ON w.id = nr.warehouse_id AND w.code = dep.warehouse_code
    JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
      ON cat.sku_codigo_omie = i.produto_omie_id::text AND cat.tint_corante_id = p_tint_corante_id
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN upper(btrim(COALESCE(i.unidade_nfe, ''))) <> 'L' OR i.quantidade_nfe IS NULL
             OR NOT (i.quantidade_nfe >= 0 AND i.quantidade_nfe < 'Infinity') THEN 'nf_unidade_desconhecida'
        WHEN i.status_item = 'divergencia' OR i.observacao_divergencia IS NOT NULL THEN 'nf_recebida_diverge'
        -- Conferido só vale se a conferida bater em LATAS (a tela conta 1 por lata). A igualdade em litros aceitava
        -- 81 conferidas = 81 L faturados com 100 QT na nota e 81 chegadas (3º Codex).
        WHEN i.status_item = 'conferido'
             AND (i.quantidade_conferida * cat.ml_por_embalagem) IS DISTINCT FROM (i.quantidade_nfe * 1000)
          THEN 'nf_recebida_diverge'
        -- Conferência começada e não concluída (unidades escaneadas, 'em_conferencia' ou estado desconhecido): o app
        -- sabe que a contagem física está em curso e pode diferir da faturada (P0-4 do Codex retroativo). O lote
        -- escaneado também é sinal: confirmUnit o grava ANTES de atualizar o item, noutra requisição (3º Codex).
        WHEN i.status_item IS DISTINCT FROM 'conferido'
             AND (i.status_item IS DISTINCT FROM 'pendente' OR i.quantidade_conferida IS DISTINCT FROM 0
                  OR EXISTS (SELECT 1 FROM public.nfe_lotes_escaneados le WHERE le.nfe_recebimento_item_id = i.id))
          THEN 'nf_conferencia_incompleta'
      END AS motivo) d
   WHERE nr.status IS DISTINCT FROM 'descartado'
     AND greatest(nr.created_at, i.created_at) <= p_agora
     AND COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', greatest(nr.created_at, i.created_at))
         >= p_desde
$$;

-- ── O livro de um WP: replay CRONOLÓGICO de pedidos, contagens e NFs no horizonte [p_desde, p_ate] (§4.3) ──────
-- Eventos em ordem de tempo (empate: pedido, depois contagem, depois NF — os dois desempates puxam para o lado seguro):
--   pedido   → entra na fila, ABERTO.
--   contagem → o "chegou" que sobrou para pedido sem NF (chegou_pedido) CONFIRMA a fila aberta mais antiga (vai para o
--              bolsão); sem pedido aberto, vira ÓRFÃO (pedido fora do horizonte, cancelado depois...).
--   NF       → 1) primeiro é a nota de latas já confirmadas sem NF: ABSORVIDA (bolsão, depois órfão). Vem ANTES da
--                 parte vista (P1 do Codex retroativo): uma contagem offline sincronizada depois pode ter confirmado
--                 o pedido enquanto outra, posterior, via a NF pendente — é a mesma lata, e entra uma vez;
--              2) o que resta e foi visto numa contagem ATÉ p_ate enquanto pendente é CONFIRMADO
--                 (tint_contagem_entrada_vista). A vista de uma contagem posterior a p_ate NÃO credita (3º Codex: na
--                 ponta p_ate a lata podia já estar na contagem anterior, e entrava em dobro);
--              3) a nota INTEIRA casa com pedido ABERTO enviado ANTES da NF, em ordem (3º Codex: absorver não devolve
--                 o pedido — a NF de B absorvida pela lata de A, já confirmada, deixava B aberto com as duas latas na
--                 loja). O que não casa da parte não absorvida é AVULSA;
--              4) emitida antes de uma contagem do WP e conhecida depois dela — ou até 15 min ANTES dela (o created_at
--                 do item precede o COMMIT do importador: a contagem pode não ter visto a NF) —, a parte livre (nem
--                 absorvida nem vista) é ABSORVIDA, casada ou avulsa: a lata pode ter entrado naquela contagem sem que
--                 a tela pudesse perguntar. Se era lata nova, a posição fica BAIXA (lado seguro) até a próxima contagem;
--              5) o resto entra pelo efetivado_em ≤ p_ate, ou segue PENDENTE (a caminho).
-- Saldo: incorporado = Σ confirmado + Σ chegou_pedido + Σ efetivado; vencido = aberto de pedido enviado há > 30 d;
--        a_caminho = Σ pendente + aberto − vencido.
-- Identidade (cada litro num lugar só): pedido + avulsa + órfão_criado = incorporado + a_caminho + vencido + ambíguo.
-- avulsa_ml é LÍQUIDA: Σ (nota − absorvido − casado); fica < 0 quando nota absorvida também fechou pedido (o livro
-- sub-incorpora: lado seguro). As parcelas por NF (confirmado, absorvido, ambíguo, efetivado, pendente) são ≥ 0.
-- orfao_ml publica o órfão CRIADO, o termo da identidade (P1: antes publicava o restante e a identidade não se
-- recalculava por fora).
-- p_contagens_ate (default p_ate) inclui contagens POSTERIORES a p_ate: o "chegou" delas (só baixa o a caminho) e a
-- absorção ambígua (só baixa). Linhas: uma 'nf' por item de NF e uma 'saldo' no fim.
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

      -- 3) a nota INTEIRA casa com pedido aberto enviado antes dela (absorver não devolve o pedido: 3º Codex)
      v_q := v_n;
      v_match := 0;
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

-- ── Livro de entradas WP no instante, por WP (§4.3) ────────────────────────────────────────────────────────
-- entradas(c, t] = incorporado(t) − incorporado(c), os dois no MESMO horizonte H = max(01/10, min(c, t − 30 d) − 30 d)
-- e com TODAS as contagens já gravadas (P1 do Codex retroativo): uma contagem posterior a t que já confirmou a lata
-- (offline fora de ordem) tira o pedido do a caminho de uma leitura histórica em t. Em t = agora não há contagem
-- posterior; numa leitura histórica isso só baixa o a caminho ou absorve NF (lado seguro).
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, horizonte timestamptz,
  pedido_ml numeric, nf_ml numeric, avulsa_ml numeric, incorporado_ml numeric, pendente_nf_ml numeric,
  aberto_ml numeric, a_caminho_ml numeric, vencido_ml numeric, orfao_ml numeric, ambiguo_ml numeric,
  nf_sem_litros integer, nf_divergente integer,
  ultima_contagem_id uuid, ultima_contagem_em timestamptz, incorporado_na_contagem_ml numeric,
  inconsistente boolean
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_wp record;
  v_s record;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa) THEN
    RETURN;
  END IF;

  FOR v_wp IN
    SELECT DISTINCT c.tint_corante_id, c.wp_codigo FROM public.tint_estoque_wp_catalogo(p_empresa) c ORDER BY c.wp_codigo
  LOOP
    tint_corante_id := v_wp.tint_corante_id;
    wp_codigo := v_wp.wp_codigo;
    ultima_contagem_id := NULL;
    ultima_contagem_em := NULL;
    SELECT tc.id, tc.contado_em INTO ultima_contagem_id, ultima_contagem_em
      FROM public.tint_contagem tc
      JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id AND ti.tint_corante_id = v_wp.tint_corante_id
     WHERE tc.empresa = p_empresa AND tc.contado_em <= p_agora
     ORDER BY tc.contado_em DESC, tc.criado_em DESC, tc.id DESC
     LIMIT 1;
    horizonte := greatest(k.livro_inicio,
                          least(COALESCE(ultima_contagem_em, 'infinity'::timestamptz),
                                p_agora - make_interval(days => k.pedido_validade_dias))
                            - make_interval(days => k.pedido_validade_dias));

    SELECT * INTO v_s
      FROM public.tint_entrada_wp_livro(p_empresa, v_wp.tint_corante_id, horizonte, p_agora, 'infinity'::timestamptz) l
     WHERE l.tipo = 'saldo';
    pedido_ml := v_s.pedido_ml;
    nf_ml := v_s.nf_ml;
    avulsa_ml := v_s.avulsa_ml;
    incorporado_ml := v_s.incorporado_ml;
    pendente_nf_ml := v_s.pendente_ml;
    aberto_ml := v_s.aberto_ml;
    a_caminho_ml := v_s.a_caminho_ml;
    vencido_ml := v_s.vencido_ml;
    orfao_ml := v_s.orfao_ml;
    ambiguo_ml := v_s.ambiguo_ml;
    nf_sem_litros := v_s.nf_sem_litros;
    nf_divergente := v_s.nf_divergente;
    inconsistente := v_s.inconsistente;
    incorporado_na_contagem_ml := NULL;
    IF ultima_contagem_em IS NOT NULL THEN
      SELECT l.incorporado_ml INTO incorporado_na_contagem_ml
        FROM public.tint_entrada_wp_livro(p_empresa, v_wp.tint_corante_id, horizonte, ultima_contagem_em,
                                          'infinity'::timestamptz) l
       WHERE l.tipo = 'saldo';
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── Estimador (§4.1, §4.2, §4.5) ───────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_estimado_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, estado text, motivos text[],
  contagem_id uuid, contado_em timestamptz,
  contado_ml numeric, entradas_ml numeric, dosado_ml numeric, projetado_ml numeric,
  total_ml numeric, lacrado_ml numeric, sobra_ml numeric, canister_ml numeric,
  indisponivel_ml numeric, total_util_ml numeric, tolerancia_ml numeric,
  a_caminho_ml numeric, vencido_ml numeric, canisters jsonb
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_dep public.tint_estoque_deposito%ROWTYPE;
  v_liv record;
  v_item public.tint_contagem_item%ROWTYPE;
  v_or record;
  v_cob tstzmultirange;
  v_jan tstzrange;
  v_lo timestamptz;
  v_hi timestamptz;
  v_desc tstzmultirange;
  v_dur numeric;
  v_maior numeric;
  v_dos numeric;
  v_d numeric;
  v_can0 numeric;
  v_rec numeric;
  v_morto numeric;
  v_res numeric;
  v_can numeric;
  v_resol numeric;
  v_rec_lata numeric;
  v_rec_sobra_entra numeric;
  v_rec_sobra_sai numeric;
  v_desconhecido boolean;
  v_projetada boolean;
  v_morto_ausente boolean;
  v_taxas jsonb;
  v_fim numeric;
  v_descartado numeric;
  v_transferido numeric;
  v_desc_total numeric;
  v_transf_total numeric;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  SELECT * INTO v_dep FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  -- Taxa diária por origem e WP (d_origem): média nos trechos cobertos dos últimos 90 dias. Com menos de 30 dias
  -- cobertos a origem não tem taxa própria e usa a média das outras origens para o WP (§10); sem nenhuma, NULL.
  -- A visibilidade histórica é só pela completa_em da extração; a dose é a maior já vista (tint_estoque_wp_doses).
  -- (Chave do jsonb: account|store_code|wp.)
  WITH taxa AS (
    SELECT o.account, o.store_code, cat.tint_corante_id,
           CASE WHEN cj.dias >= k.taxa_min_dias THEN
             COALESCE((SELECT sum(ds.ml)
                         FROM public.tint_estoque_wp_doses(o.account, o.store_code, cat.tint_corante_id,
                                                           p_agora - make_interval(days => k.taxa_janela_dias),
                                                           p_agora) ds
                        WHERE cj.cob @> ds.data_dosagem), 0) / cj.dias
           END AS ml_dia
      FROM public.tint_estoque_origem o
      CROSS JOIN LATERAL (
        SELECT x.cob, COALESCE((SELECT sum(extract(epoch FROM upper(r) - lower(r))) FROM unnest(x.cob) r), 0) / 86400 AS dias
          FROM (SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange)
                       * tstzmultirange(tstzrange(p_agora - make_interval(days => k.taxa_janela_dias), p_agora, '[)')) AS cob
                  FROM public.tint_consumo_extracoes e
                 WHERE e.account = o.account AND e.store_code = o.store_code
                   AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora) x
      ) cj
      CROSS JOIN (SELECT DISTINCT c.tint_corante_id FROM public.tint_estoque_wp_catalogo(p_empresa) c) cat
     WHERE o.empresa = p_empresa
  )
  SELECT COALESCE(jsonb_object_agg(t.account || '|' || t.store_code || '|' || t.tint_corante_id::text,
                                   COALESCE(t.ml_dia,
                                            (SELECT avg(t2.ml_dia) FROM taxa t2
                                              WHERE t2.tint_corante_id = t.tint_corante_id AND t2.ml_dia IS NOT NULL
                                                AND (t2.account, t2.store_code) <> (t.account, t.store_code)))),
                  '{}'::jsonb)
    INTO v_taxas
    FROM taxa t;

  FOR v_liv IN SELECT * FROM public.tint_entrada_wp_em_interno(p_empresa, p_agora) ORDER BY 2
  LOOP
    tint_corante_id := v_liv.tint_corante_id;
    wp_codigo := v_liv.wp_codigo;
    a_caminho_ml := v_liv.a_caminho_ml;
    vencido_ml := v_liv.vencido_ml;
    motivos := ARRAY[]::text[];
    contagem_id := v_liv.ultima_contagem_id;
    contado_em := v_liv.ultima_contagem_em;
    contado_ml := NULL; entradas_ml := NULL; dosado_ml := NULL; projetado_ml := NULL; total_ml := NULL;
    lacrado_ml := NULL; sobra_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; total_util_ml := NULL;
    tolerancia_ml := NULL; canisters := NULL;
    v_desconhecido := false;
    v_projetada := false;
    v_morto_ausente := false;

    IF v_liv.nf_sem_litros > 0 THEN
      motivos := array_append(motivos, 'nf_unidade_desconhecida'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.nf_divergente > 0 THEN
      motivos := array_append(motivos, 'nf_recebida_diverge'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.inconsistente THEN
      motivos := array_append(motivos, 'livro_inconsistente'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.vencido_ml > 0 THEN
      motivos := array_append(motivos, 'pedido_sem_nf'::text);
    END IF;
    IF v_liv.ambiguo_ml > 0 THEN
      motivos := array_append(motivos, 'nf_absorvida_pela_contagem'::text);
    END IF;

    IF contagem_id IS NULL THEN
      estado := 'sem_contagem';
      motivos := array_append(motivos, 'sem_contagem'::text);
      RETURN NEXT;
      CONTINUE;
    END IF;

    SELECT * INTO v_item FROM public.tint_contagem_item ti
     WHERE ti.contagem_id = v_liv.ultima_contagem_id AND ti.tint_corante_id = v_liv.tint_corante_id;

    entradas_ml := v_liv.incorporado_ml - v_liv.incorporado_na_contagem_ml;

    -- Recargas depois da contagem (§4.2): lata aberta sai do lacrado inteira; o que não coube vai para a sobra.
    SELECT COALESCE(sum(r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml WHEN 'lata_gl' THEN k.lata_gl_ml ELSE 0 END), 0),
           COALESCE(sum(CASE WHEN r.origem <> 'sobra'
                             THEN r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml ELSE k.lata_gl_ml END - r.ml_despejado
                             ELSE 0 END), 0),
           COALESCE(sum(r.ml_despejado) FILTER (WHERE r.origem = 'sobra'), 0)
      INTO v_rec_lata, v_rec_sobra_entra, v_rec_sobra_sai
      FROM public.tint_recarga r
     WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
       AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

    -- Canister por origem: contado + despejado − dosado (só nos trechos cobertos) − projetado (o complemento).
    dosado_ml := 0; projetado_ml := 0; canister_ml := 0; indisponivel_ml := 0; v_resol := 0; canisters := '[]'::jsonb;
    v_desc_total := 0; v_transf_total := 0;
    FOR v_or IN
      SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em, o.destino_canister
        FROM public.tint_estoque_origem o
       WHERE o.empresa = p_empresa
       ORDER BY o.account, o.store_code
    LOOP
      SELECT cc.ml, cv.volume_morto_ml, cv.resolucao_ml INTO v_can0, v_morto, v_res
        FROM public.tint_contagem_canister cc
        JOIN public.tint_canister_conversao cv ON cv.id = cc.conversao_id
       WHERE cc.contagem_id = v_liv.ultima_contagem_id AND cc.tint_corante_id = v_liv.tint_corante_id
         AND cc.account = v_or.account AND cc.store_code = v_or.store_code;
      IF NOT FOUND THEN
        v_can0 := NULL; v_morto := NULL; v_res := 0;
      END IF;

      -- Janela da origem dentro de (c, agora]: a origem vale em [ativa_desde, desativada_em). Origem futura ou já
      -- encerrada dá janela VAZIA, nunca um tstzrange invertido (que lançaria exceção e derrubaria o depósito).
      v_lo := greatest(v_liv.ultima_contagem_em, v_or.ativa_desde);
      v_hi := least(p_agora, COALESCE(v_or.desativada_em, p_agora));
      IF v_hi < v_lo THEN
        v_jan := 'empty'::tstzrange;
      ELSE
        v_jan := tstzrange(v_lo, v_hi,
                           CASE WHEN v_or.ativa_desde > v_liv.ultima_contagem_em THEN '[' ELSE '(' END
                           || CASE WHEN v_or.desativada_em IS NOT NULL AND v_or.desativada_em <= p_agora THEN ')' ELSE ']' END);
      END IF;
      IF v_can0 IS NULL AND (isempty(v_jan) OR v_or.ativa_desde > p_agora) THEN
        CONTINUE;   -- origem que não existia na contagem nem depois dela
      END IF;
      IF v_can0 IS NULL AND v_or.ativa_desde <= v_liv.ultima_contagem_em
         AND (v_or.desativada_em IS NULL OR v_or.desativada_em > v_liv.ultima_contagem_em) THEN
        -- Ativa na hora da contagem e sem leitura: a RPC recusa isto; se aparecer, não se supõe canister vazio.
        motivos := array_append(motivos, 'canister_sem_leitura'::text);
        v_desconhecido := true;
      ELSIF v_can0 IS NULL THEN
        -- Ativada DEPOIS da contagem (P0 do Codex retroativo): o volume morto vem da tabela de conversão vigente em
        -- p_agora (a mesma escolha da leitura: a do WP vence a do modelo), nunca da contagem, em que ela não existia.
        SELECT cv.volume_morto_ml, cv.resolucao_ml INTO v_morto, v_res
          FROM public.tint_canister_conversao cv
         WHERE cv.account = v_or.account AND cv.store_code = v_or.store_code
           AND (cv.tint_corante_id = v_liv.tint_corante_id OR cv.tint_corante_id IS NULL)
           AND cv.vigente_desde <= p_agora
         ORDER BY (cv.tint_corante_id IS NULL), cv.vigente_desde DESC, cv.versao DESC
         LIMIT 1;
        IF NOT FOUND THEN
          v_morto := NULL; v_res := 0;
        END IF;
      END IF;

      SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange) INTO v_cob
        FROM public.tint_consumo_extracoes e
       WHERE e.account = v_or.account AND e.store_code = v_or.store_code
         AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora;

      IF isempty(v_jan) THEN
        v_dos := 0; v_dur := 0; v_maior := 0;
      ELSE
        SELECT COALESCE(sum(ds.ml), 0) INTO v_dos
          FROM public.tint_estoque_wp_doses(v_or.account, v_or.store_code, v_liv.tint_corante_id, v_lo, v_hi) ds
         WHERE v_jan @> ds.data_dosagem AND v_cob @> ds.data_dosagem;
        v_desc := tstzmultirange(v_jan) - v_cob;
        SELECT COALESCE(sum(extract(epoch FROM upper(r) - lower(r))), 0) / 86400,
               COALESCE(max(extract(epoch FROM upper(r) - lower(r))), 0) / 86400
          INTO v_dur, v_maior
          FROM unnest(v_desc) r;
      END IF;

      v_d := (v_taxas ->> (v_or.account || '|' || v_or.store_code || '|' || v_liv.tint_corante_id::text))::numeric;
      IF v_dur > 0 AND v_d IS NULL THEN
        motivos := array_append(motivos, 'sem_taxa_para_projetar'::text);
        v_desconhecido := true;
      END IF;
      IF v_maior >= k.lacuna_alerta_dias THEN
        v_projetada := true;
      END IF;

      SELECT COALESCE(sum(r.ml_despejado), 0) INTO v_rec
        FROM public.tint_recarga r
       WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
         AND r.account = v_or.account AND r.store_code = v_or.store_code
         AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

      v_can := COALESCE(v_can0, 0) + v_rec - v_dos - CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      -- Desativação formal DEPOIS da contagem (§10): o líquido que restava no canister sai da máquina. Descartado
      -- sai do total; transferido continua no depósito, fora de máquina (vai para a sobra e não tem volume morto).
      -- Canister negativo (recarga não registrada) não tem líquido a mover: fica como está.
      -- Destino NULL (a CHECK da base o aceita: NULL IN (...) é NULL) é descartado, nunca transferido (3º Codex).
      -- Descarte depois da contagem deixa o WP DESCONHECIDO até recontar: uma recarga não registrada antes dele (§10)
      -- faria o descarte levar zero e o lacrado já despejado seguir no total (810 úteis para 0). Transferido não:
      -- o líquido continua no depósito.
      v_descartado := 0; v_transferido := 0;
      IF v_or.desativada_em IS NOT NULL AND v_or.desativada_em > v_liv.ultima_contagem_em
         AND v_or.desativada_em <= p_agora THEN
        v_fim := greatest(v_can, 0);
        IF v_or.destino_canister = 'transferido' THEN
          v_transferido := v_fim;
        ELSE
          v_descartado := v_fim;
          IF NOT ('canister_descartado' = ANY (motivos)) THEN
            motivos := array_append(motivos, 'canister_descartado'::text);
          END IF;
          v_desconhecido := true;
        END IF;
        v_can := v_can - v_fim;
        v_desc_total := v_desc_total + v_descartado;
        v_transf_total := v_transf_total + v_transferido;
      END IF;
      -- Volume morto ausente com líquido no canister: desconhecido, nunca zero (P0 do Codex retroativo).
      IF v_morto IS NULL AND v_can > 0 THEN
        v_morto_ausente := true;
        IF NOT ('canister_sem_leitura' = ANY (motivos)) THEN
          motivos := array_append(motivos, 'canister_sem_calibracao'::text);
        END IF;
        v_desconhecido := true;
      END IF;
      dosado_ml := dosado_ml + v_dos;
      projetado_ml := projetado_ml + CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      canister_ml := canister_ml + v_can;
      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));
      v_resol := v_resol + COALESCE(v_res, 0);
      canisters := canisters || jsonb_build_object(
        'account', v_or.account, 'store_code', v_or.store_code,
        'contado_ml', v_can0, 'despejado_ml', v_rec, 'dosado_ml', v_dos,
        'dias_projetados', round(v_dur, 4), 'taxa_ml_dia', v_d, 'canister_ml', v_can,
        'volume_morto_ml', v_morto, 'destino', v_or.destino_canister,
        'descartado_ml', v_descartado, 'transferido_ml', v_transferido);
    END LOOP;

    contado_ml := v_item.ml_lacrado + v_item.ml_sobra
                  + COALESCE((SELECT sum(cc.ml) FROM public.tint_contagem_canister cc
                               WHERE cc.contagem_id = v_liv.ultima_contagem_id
                                 AND cc.tint_corante_id = v_liv.tint_corante_id), 0);
    lacrado_ml := v_item.ml_lacrado + entradas_ml - v_rec_lata;
    sobra_ml := v_item.ml_sobra + v_rec_sobra_entra - v_rec_sobra_sai + v_transf_total;
    total_ml := contado_ml + entradas_ml - dosado_ml - projetado_ml - v_desc_total;
    tolerancia_ml := greatest(k.tol_base_ml + CASE WHEN v_item.sobra_quartos > 0 THEN k.tol_sobra_ml ELSE 0 END + v_resol,
                              k.tol_frac * abs(entradas_ml - dosado_ml - projetado_ml));

    IF v_desconhecido THEN
      -- Sem taxa para projetar não há total honesto: NULL (ausente ≠ zero). O motor usa o provisório (§4.5).
      IF 'sem_taxa_para_projetar' = ANY (motivos) THEN
        total_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; projetado_ml := NULL;
      END IF;
    END IF;
    IF v_morto_ausente THEN
      indisponivel_ml := NULL;
    END IF;
    total_util_ml := total_ml - indisponivel_ml;

    IF total_util_ml < -tolerancia_ml THEN
      motivos := array_append(motivos, 'negativo'::text);
    END IF;
    IF v_liv.ultima_contagem_em < p_agora - make_interval(days => k.contagem_validade_dias) THEN
      motivos := array_append(motivos, 'vencida'::text);
    END IF;
    IF v_projetada THEN
      motivos := array_append(motivos, 'projetada'::text);
    END IF;

    estado := CASE
      WHEN v_desconhecido THEN 'desconhecido'
      WHEN 'negativo' = ANY (motivos) THEN 'negativo'
      WHEN 'vencida' = ANY (motivos) THEN 'vencida'
      WHEN v_projetada THEN 'projetada'
      ELSE 'ok' END;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── RPC: registrar contagem (§5.3) ─────────────────────────────────────────────────────────────────────────
-- payload: { client_uuid, empresa, contado_em (ISO com T, hora e fuso), itens: [ { tint_corante_id, latas_qt,
--            latas_gl, sobra_quartos (0..3), chegou_qt, chegou_gl, canisters: [ { account, store_code, altura_mm } ] } ] }
-- Idempotente pelo client_uuid: o reenvio (inclusive concorrente) devolve o MESMO resultado; o mesmo client_uuid com
-- outro conteúdo é recusado (TC004). Tudo ou nada. As contagens da empresa são serializadas (advisory lock): o limite
-- do "chegou" lê as contagens já gravadas, inclusive as de instante POSTERIOR (sincronização offline fora de ordem).
-- O a caminho que a tela perguntou é o do PRÓPRIO instante, só com as contagens até ele (o livro direto, no horizonte
-- da leitura: a leitura pública usa todas as contagens e recusaria a contagem offline anterior).
CREATE OR REPLACE FUNCTION public.tint_contagem_registrar(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_uid uuid := auth.uid();
  v_client uuid;
  v_empresa text;
  v_em timestamptz;
  v_md5 text;
  v_id uuid;
  v_exist public.tint_contagem%ROWTYPE;
  v_it jsonb;
  v_can jsonb;
  v_wp uuid;
  v_qt integer; v_gl integer; v_sobra integer; v_cqt integer; v_cgl integer;
  v_altura numeric;
  v_caminho numeric;
  v_vencido numeric;
  v_limite numeric;
  v_limite_todas numeric;
  v_chegou numeric;
  v_aloca numeric;
  v_resto numeric;
  v_h timestamptz;
  v_ult timestamptz;
  v_nf_ids uuid[];
  v_nf_pend numeric[];
  v_i integer;
  v_leit record;
  v_n integer := 0;
  v_res jsonb;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'master'::public.app_role)
                           OR public.has_role(v_uid, 'employee'::public.app_role)) THEN
    RAISE EXCEPTION 'tint_contagem_registrar: sem permissão' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();

  -- O instante físico precisa de data, T, hora e fuso (P2 do Codex retroativo: '2026-11-18' passava, porque '-18'
  -- parecia offset, e o cast usava a meia-noite da sessão).
  IF jsonb_typeof(p_payload -> 'contado_em') IS DISTINCT FROM 'string'
     OR (p_payload ->> 'contado_em')
        !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION 'contagem: contado_em precisa ser texto ISO com hora e fuso' USING ERRCODE = 'TC003';
  END IF;
  BEGIN
    v_client := (p_payload ->> 'client_uuid')::uuid;
    v_em := (p_payload ->> 'contado_em')::timestamptz;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
    RAISE EXCEPTION 'contagem: client_uuid ou contado_em inválido' USING ERRCODE = 'TC003';
  END;
  v_empresa := p_payload ->> 'empresa';
  IF v_client IS NULL OR v_em IS NULL OR v_empresa IS NULL OR NOT isfinite(v_em) THEN
    RAISE EXCEPTION 'contagem: client_uuid, empresa e contado_em são obrigatórios' USING ERRCODE = 'TC003';
  END IF;
  v_md5 := md5(p_payload::text);

  -- Uma contagem por vez na empresa (P1 do Codex): duas sessões não leem o mesmo a caminho antes do commit.
  PERFORM pg_advisory_xact_lock(hashtextextended('tint_contagem|' || v_empresa, 0));

  SELECT * INTO v_exist FROM public.tint_contagem c WHERE c.client_uuid = v_client;
  IF FOUND THEN
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'contagem: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = v_empresa) THEN
    RAISE EXCEPTION 'contagem: depósito % não cadastrado', v_empresa USING ERRCODE = 'TC003';
  END IF;
  IF v_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'contagem: contado_em no futuro (%)', v_em USING ERRCODE = 'TC003';
  END IF;
  IF jsonb_typeof(p_payload -> 'itens') IS DISTINCT FROM 'array' OR jsonb_array_length(p_payload -> 'itens') = 0 THEN
    RAISE EXCEPTION 'contagem: itens vazios' USING ERRCODE = 'TC003';
  END IF;

  INSERT INTO public.tint_contagem (client_uuid, empresa, contado_em, contado_por, payload_md5, resultado)
  VALUES (v_client, v_empresa, v_em, v_uid, v_md5, '{}'::jsonb)
  ON CONFLICT (client_uuid) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- Reenvio concorrente com outra empresa no payload (a trava é por empresa): o outro já gravou e comitou.
    SELECT * INTO v_exist FROM public.tint_contagem c WHERE c.client_uuid = v_client;
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'contagem: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  FOR v_it IN SELECT * FROM jsonb_array_elements(p_payload -> 'itens')
  LOOP
    BEGIN
      v_wp := (v_it ->> 'tint_corante_id')::uuid;
      v_qt := (v_it ->> 'latas_qt')::integer;
      v_gl := (v_it ->> 'latas_gl')::integer;
      v_sobra := (v_it ->> 'sobra_quartos')::integer;
      v_cqt := (v_it ->> 'chegou_qt')::integer;
      v_cgl := (v_it ->> 'chegou_gl')::integer;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'contagem: item com número ou id inválido' USING ERRCODE = 'TC003';
    END;
    IF v_wp IS NULL OR NOT EXISTS (SELECT 1 FROM public.tint_estoque_wp_catalogo(v_empresa) c WHERE c.tint_corante_id = v_wp) THEN
      RAISE EXCEPTION 'contagem: corante % não é WP do depósito %', v_wp, v_empresa USING ERRCODE = 'TC003';
    END IF;
    IF v_qt IS NULL OR v_gl IS NULL OR v_sobra IS NULL OR v_qt < 0 OR v_gl < 0 OR v_sobra NOT BETWEEN 0 AND 3 THEN
      RAISE EXCEPTION 'contagem: latas ≥ 0 e sobra em quartos (0 a 3) do corante % são obrigatórias', v_wp
        USING ERRCODE = 'TC003';
    END IF;

    -- O a caminho do WP no instante da contagem, só com as contagens até ele, no horizonte da leitura. O pedido
    -- VENCIDO (sem NF há > 30 d) também é confirmável; a resposta é obrigatória quando há qualquer um dos dois.
    SELECT max(tc.contado_em) INTO v_ult
      FROM public.tint_contagem tc
      JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id AND ti.tint_corante_id = v_wp
     WHERE tc.empresa = v_empresa AND tc.contado_em <= v_em;
    v_h := greatest(k.livro_inicio,
                    least(COALESCE(v_ult, 'infinity'::timestamptz), v_em - make_interval(days => k.pedido_validade_dias))
                      - make_interval(days => k.pedido_validade_dias));
    SELECT l.a_caminho_ml, l.vencido_ml INTO v_caminho, v_vencido
      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em) l WHERE l.tipo = 'saldo';
    v_caminho := COALESCE(v_caminho, 0);
    v_vencido := COALESCE(v_vencido, 0);
    v_limite := v_caminho + v_vencido;
    IF v_limite > 0 AND (v_cqt IS NULL OR v_cgl IS NULL) THEN
      RAISE EXCEPTION 'contagem: corante % tem % ml a caminho (% ml vencidos); informe quantas latas já chegaram',
        v_wp, v_caminho, v_vencido USING ERRCODE = 'TC003';
    END IF;
    v_cqt := COALESCE(v_cqt, 0);
    v_cgl := COALESCE(v_cgl, 0);
    IF v_cqt < 0 OR v_cgl < 0 THEN
      RAISE EXCEPTION 'contagem: latas chegadas ≥ 0' USING ERRCODE = 'TC003';
    END IF;
    v_chegou := v_cqt * k.lata_qt_ml + v_cgl * k.lata_gl_ml;
    IF v_chegou > v_limite + 0.5 THEN
      RAISE EXCEPTION 'contagem: corante % com % ml chegados, mas só % ml a caminho', v_wp, v_chegou, v_limite
        USING ERRCODE = 'TC003';
    END IF;
    v_chegou := least(v_chegou, v_limite);

    -- O limite com TODAS as contagens já gravadas (P1 do Codex): o que outra contagem já confirmou — inclusive uma de
    -- instante posterior, sincronizada antes — não se confirma de novo. A diferença não é recusa: a lata é a mesma.
    -- As NFs pendentes que recebem o "chegou" saem da MESMA leitura, ANTES de gravar o item: a própria contagem, já
    -- gravada, tornaria ambígua a NF conhecida nos 15 min anteriores e a tiraria da alocação (3º Codex).
    SELECT max(l.pendente_ml + l.aberto_ml) FILTER (WHERE l.tipo = 'saldo'),
           COALESCE(array_agg(l.nfe_item_id ORDER BY l.conhecida_em, l.nfe_item_id)
                      FILTER (WHERE l.tipo = 'nf' AND l.pendente_ml > 0), '{}'),
           COALESCE(array_agg(l.pendente_ml ORDER BY l.conhecida_em, l.nfe_item_id)
                      FILTER (WHERE l.tipo = 'nf' AND l.pendente_ml > 0), '{}')
      INTO v_limite_todas, v_nf_ids, v_nf_pend
      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz) l;
    v_aloca := least(v_chegou, COALESCE(v_limite_todas, 0));

    BEGIN
      INSERT INTO public.tint_contagem_item (contagem_id, tint_corante_id, latas_qt, latas_gl, sobra_quartos,
                                             chegou_qt, chegou_gl, ml_lacrado, ml_sobra, chegou_ml, chegou_pedido_ml,
                                             a_caminho_ml, vencido_ml)
      VALUES (v_id, v_wp, v_qt, v_gl, v_sobra, v_cqt, v_cgl,
              v_qt * k.lata_qt_ml + v_gl * k.lata_gl_ml, v_sobra * k.quarto_ml, v_chegou, 0, v_caminho, v_vencido);
    EXCEPTION WHEN unique_violation THEN
      RAISE EXCEPTION 'contagem: corante % repetido', v_wp USING ERRCODE = 'TC003';
    END;

    -- Aloca o "chegou": primeiro às NFs pendentes, em ordem; o resto é pedido sem NF (o bolsão do §4.3).
    v_resto := v_aloca;
    FOR v_i IN 1 .. COALESCE(array_length(v_nf_ids, 1), 0) LOOP
      EXIT WHEN v_resto <= 0;
      INSERT INTO public.tint_contagem_entrada_vista (contagem_id, tint_corante_id, nfe_item_id, ml)
      VALUES (v_id, v_wp, v_nf_ids[v_i], least(v_resto, v_nf_pend[v_i]));
      v_resto := v_resto - least(v_resto, v_nf_pend[v_i]);
    END LOOP;
    UPDATE public.tint_contagem_item SET chegou_pedido_ml = v_resto
     WHERE contagem_id = v_id AND tint_corante_id = v_wp;

    -- Uma leitura por origem ativa no instante da contagem; nenhuma de origem inativa ou desconhecida.
    IF jsonb_typeof(COALESCE(v_it -> 'canisters', '[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'contagem: canisters do corante % não é lista', v_wp USING ERRCODE = 'TC003';
    END IF;
    FOR v_can IN SELECT * FROM jsonb_array_elements(COALESCE(v_it -> 'canisters', '[]'::jsonb))
    LOOP
      IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                      WHERE o.empresa = v_empresa AND o.account = v_can ->> 'account'
                        AND o.store_code = v_can ->> 'store_code'
                        AND o.ativa_desde <= v_em AND (o.desativada_em IS NULL OR o.desativada_em > v_em)) THEN
        RAISE EXCEPTION 'contagem: máquina %/% não está ativa no depósito', v_can ->> 'account', v_can ->> 'store_code'
          USING ERRCODE = 'TC003';
      END IF;
      BEGIN
        v_altura := (v_can ->> 'altura_mm')::numeric;
      EXCEPTION WHEN invalid_text_representation THEN
        RAISE EXCEPTION 'contagem: altura inválida no corante %', v_wp USING ERRCODE = 'TC003';
      END;
      IF v_altura IS NULL OR NOT (v_altura >= 0 AND v_altura < 'Infinity'::numeric) THEN
        RAISE EXCEPTION 'contagem: altura % fora do domínio no corante %', v_altura, v_wp USING ERRCODE = 'TC003';
      END IF;
      SELECT * INTO v_leit FROM public.tint_canister_ml(v_can ->> 'account', v_can ->> 'store_code', v_wp, v_altura, v_em);
      BEGIN
        INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, altura_mm, conversao_id, ml)
        VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', v_altura, v_leit.conversao_id, v_leit.ml);
      EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'contagem: canister repetido no corante %', v_wp USING ERRCODE = 'TC003';
      END;
    END LOOP;
    IF EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                WHERE o.empresa = v_empresa AND o.ativa_desde <= v_em
                  AND (o.desativada_em IS NULL OR o.desativada_em > v_em)
                  AND NOT EXISTS (SELECT 1 FROM public.tint_contagem_canister cc
                                   WHERE cc.contagem_id = v_id AND cc.tint_corante_id = v_wp
                                     AND cc.account = o.account AND cc.store_code = o.store_code)) THEN
      RAISE EXCEPTION 'contagem: falta a leitura do canister de alguma máquina ativa no corante %', v_wp
        USING ERRCODE = 'TC003';
    END IF;
    v_n := v_n + 1;
  END LOOP;

  v_res := jsonb_build_object('contagem_id', v_id, 'client_uuid', v_client, 'empresa', v_empresa,
                              'contado_em', v_em, 'itens', v_n);
  UPDATE public.tint_contagem SET resultado = v_res WHERE id = v_id;
  RETURN v_res;
END
$$;

-- ── RPC: registrar recarga (§6) ────────────────────────────────────────────────────────────────────────────
-- payload: { client_uuid, empresa, tint_corante_id, account, store_code, origem, latas, ml_despejado,
--            registrada_em (ISO com T, hora e fuso) }
CREATE OR REPLACE FUNCTION public.tint_recarga_registrar(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_client uuid;
  v_empresa text;
  v_wp uuid;
  v_em timestamptz;
  v_origem text;
  v_latas integer;
  v_ml numeric;
  v_md5 text;
  v_id uuid;
  v_exist public.tint_recarga%ROWTYPE;
  v_res jsonb;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'master'::public.app_role)
                           OR public.has_role(v_uid, 'employee'::public.app_role)) THEN
    RAISE EXCEPTION 'tint_recarga_registrar: sem permissão' USING ERRCODE = '42501';
  END IF;

  IF jsonb_typeof(p_payload -> 'registrada_em') IS DISTINCT FROM 'string'
     OR (p_payload ->> 'registrada_em')
        !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION 'recarga: registrada_em precisa ser texto ISO com hora e fuso' USING ERRCODE = 'TC003';
  END IF;
  BEGIN
    v_client := (p_payload ->> 'client_uuid')::uuid;
    v_wp := (p_payload ->> 'tint_corante_id')::uuid;
    v_em := (p_payload ->> 'registrada_em')::timestamptz;
    v_latas := (p_payload ->> 'latas')::integer;
    v_ml := (p_payload ->> 'ml_despejado')::numeric;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow
                 OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'recarga: campo inválido' USING ERRCODE = 'TC003';
  END;
  v_empresa := p_payload ->> 'empresa';
  v_origem := p_payload ->> 'origem';
  IF v_client IS NULL OR v_wp IS NULL OR v_em IS NULL OR v_empresa IS NULL OR v_origem IS NULL
     OR v_latas IS NULL OR v_ml IS NULL OR NOT isfinite(v_em) THEN
    RAISE EXCEPTION 'recarga: campos obrigatórios ausentes' USING ERRCODE = 'TC003';
  END IF;
  -- numeric aceita o texto 'NaN' e 'Infinity' (P2 do Codex): recusados aqui, não só na constraint.
  IF NOT (v_ml > 0 AND v_ml < 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'recarga: ml_despejado % fora do domínio', v_ml USING ERRCODE = 'TC003';
  END IF;
  v_md5 := md5(p_payload::text);

  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
  IF FOUND THEN
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'recarga: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_wp_catalogo(v_empresa) c WHERE c.tint_corante_id = v_wp) THEN
    RAISE EXCEPTION 'recarga: corante % não é WP do depósito %', v_wp, v_empresa USING ERRCODE = 'TC003';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                  WHERE o.empresa = v_empresa AND o.account = p_payload ->> 'account'
                    AND o.store_code = p_payload ->> 'store_code'
                    AND o.ativa_desde <= v_em AND (o.desativada_em IS NULL OR o.desativada_em > v_em)) THEN
    RAISE EXCEPTION 'recarga: máquina não está ativa no depósito' USING ERRCODE = 'TC003';
  END IF;
  IF v_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'recarga: registrada_em no futuro' USING ERRCODE = 'TC003';
  END IF;

  BEGIN
    INSERT INTO public.tint_recarga (client_uuid, empresa, tint_corante_id, account, store_code, origem, latas,
                                     ml_despejado, registrada_em, registrada_por, payload_md5, resultado)
    VALUES (v_client, v_empresa, v_wp, p_payload ->> 'account', p_payload ->> 'store_code', v_origem, v_latas,
            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)
    ON CONFLICT (client_uuid) DO NOTHING
    RETURNING id INTO v_id;
  EXCEPTION WHEN check_violation THEN
    RAISE EXCEPTION 'recarga: origem, latas ou ml incompatíveis' USING ERRCODE = 'TC003';
  END;
  IF v_id IS NULL THEN
    SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'recarga: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  v_res := jsonb_build_object('recarga_id', v_id, 'client_uuid', v_client, 'empresa', v_empresa,
                              'tint_corante_id', v_wp, 'ml_despejado', v_ml);
  UPDATE public.tint_recarga SET resultado = v_res WHERE id = v_id;
  RETURN v_res;
END
$$;

-- ── PÓS ────────────────────────────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  v_f text;
  v_n bigint;
BEGIN
  -- Escrita: DEFINER, só authenticated (nem anon, nem PUBLIC, nem service_role).
  FOREACH v_f IN ARRAY ARRAY['public.tint_contagem_registrar(jsonb)', 'public.tint_recarga_registrar(jsonb)']
  LOOP
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR has_function_privilege('service_role', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: ACL errada em %', v_f;
    END IF;
    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY DEFINER', v_f;
    END IF;
  END LOOP;

  -- Por dentro: INVOKER e só o dono.
  FOREACH v_f IN ARRAY ARRAY['public.tint_estoque_wp_estimado_em_interno(text,timestamptz)',
                             'public.tint_entrada_wp_em_interno(text,timestamptz)',
                             'public.tint_entrada_wp_livro(text,uuid,timestamptz,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_pedidos(text,uuid,timestamptz,timestamptz)',
                             'public.tint_estoque_wp_doses(text,text,uuid,timestamptz,timestamptz)']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR has_function_privilege('authenticated', v_f, 'EXECUTE')
       OR has_function_privilege('service_role', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: % executável fora do dono', v_f;
    END IF;
    IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY INVOKER', v_f;
    END IF;
  END LOOP;

  -- Gatilho: DEFINER, ninguém executa direto; a tabela fechada (só o gatilho e o dono escrevem/leem).
  v_f := 'public.tint_consumo_dose_maxima_registrar()';
  IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
     OR has_function_privilege('authenticated', v_f, 'EXECUTE')
     OR has_function_privilege('service_role', v_f, 'EXECUTE')
     OR NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
    RAISE EXCEPTION 'PÓS: ACL ou modo errado em %', v_f;
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = 'public.tint_consumo_dose_maxima'::regclass)
     OR has_table_privilege('anon', 'public.tint_consumo_dose_maxima', 'SELECT')
     OR has_table_privilege('authenticated', 'public.tint_consumo_dose_maxima', 'SELECT')
     OR has_table_privilege('authenticated', 'public.tint_consumo_dose_maxima', 'INSERT')
     OR has_table_privilege('service_role', 'public.tint_consumo_dose_maxima', 'INSERT')
     OR has_table_privilege('service_role', 'public.tint_consumo_dose_maxima', 'UPDATE') THEN
    RAISE EXCEPTION 'PÓS: tint_consumo_dose_maxima sem RLS ou com privilégio aberto';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                  WHERE t.tgrelid = 'public.tint_consumo_corante'::regclass
                    AND t.tgname = 'tint_consumo_dose_maxima_trg' AND NOT t.tgisinternal AND t.tgenabled = 'O') THEN
    RAISE EXCEPTION 'PÓS: gatilho tint_consumo_dose_maxima_trg ausente ou desligado';
  END IF;
  -- Semente: toda (preparação, WP) com itens tem o seu máximo, nenhum máximo fica abaixo do total atual e o intervalo
  -- de datas vistas contém a data atual dos itens e do cabeçalho.
  SELECT count(*) INTO v_n
    FROM (SELECT c.account, c.store_code, c.preparacao_id, c.tint_corante_id, sum(c.qtd_ml) AS ml,
                 least(min(c.data_dosagem), min(p.data_dosagem)) AS dmin,
                 greatest(max(c.data_dosagem), max(p.data_dosagem)) AS dmax
            FROM public.tint_consumo_corante c
            LEFT JOIN public.tint_consumo_preparacao p
              ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
           WHERE c.tint_corante_id IS NOT NULL
           GROUP BY 1, 2, 3, 4) a
    LEFT JOIN public.tint_consumo_dose_maxima m
      ON (m.account, m.store_code, m.preparacao_id, m.tint_corante_id) = (a.account, a.store_code, a.preparacao_id, a.tint_corante_id)
   WHERE m.qtd_ml_max IS NULL OR m.qtd_ml_max < a.ml OR m.data_min > a.dmin OR m.data_max < a.dmax;
  IF v_n > 0 THEN
    RAISE EXCEPTION 'PÓS: % (preparação, WP) sem dose máxima, com máximo abaixo do atual ou datas fora', v_n;
  END IF;

  -- PL/pgSQL é late-bound: EXECUTAR o estimador e o livro aqui pega erro de runtime antes do COMMIT.
  PERFORM count(*) FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now());
  PERFORM count(*) FROM public.tint_entrada_wp_em_interno('OBEN', now());
END
$post$;
