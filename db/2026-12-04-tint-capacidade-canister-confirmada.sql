-- Giro de corante, Fase 1: o founder confirmou em 2026-12-04 que uma lata QT (810 ml) cabe
-- inteira no canister de TODOS os 14 corantes WP da OBEN.
--
-- A política usa u = least(810, capacidade_canister_ml): com o canister >= 810 ml, a recarga é a
-- lata QT, e o valor exato da capacidade (o seed de 2.300 ml) não muda nenhuma faixa. Isso também
-- resolve a dúvida do canister que mostrou CanCapacity=400 no Color Link: ele também comporta uma
-- QT. Enquanto capacidade_confirmada = false, a view devolve capacidade_nao_confirmada para todo WP
-- (G6 do plano docs/superpowers/plans/2026-10-27-giro-corante-fase1.md).
--
-- Aplicado pelo envelope `bun run db:aplicar` (a transação é do executor: sem BEGIN/COMMIT aqui).
-- Idempotente: o UPDATE só pega linha ainda não confirmada; re-rodar não acha nada, e a
-- pós-condição confere o estado final (exatamente os 14 WP confirmados, com capacidade >= 810).
--
-- JÁ APLICADO em prod em 2026-12-04 (recibo #1759 do envelope), na versão com `<> 14` nos dois
-- asserts; esta troca por `IS DISTINCT FROM 14` (gate assert-verde-por-ausencia) é equivalente,
-- porque count(*) nunca é NULL. NÃO reaplicar: o sha mudou, mas o efeito já está no banco.

DO $pre$
BEGIN
  IF (SELECT count(*) FROM public.tint_corantes
       WHERE account = 'oben' AND omie_product_id IS NOT NULL) IS DISTINCT FROM 14 THEN
    RAISE EXCEPTION 'PRE: esperava 14 corantes WP na OBEN';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tint_corantes
              WHERE account = 'oben' AND omie_product_id IS NOT NULL
                AND (capacidade_canister_ml IS NULL OR capacidade_canister_ml < 810)) THEN
    RAISE EXCEPTION 'PRE: WP sem capacidade ou com menos de 810 ml — não confirmar às cegas';
  END IF;
END
$pre$;

UPDATE public.tint_corantes
   SET capacidade_confirmada = true
 WHERE account = 'oben'
   AND omie_product_id IS NOT NULL
   AND capacidade_canister_ml >= 810
   AND capacidade_confirmada IS FALSE;

DO $post$
BEGIN
  IF (SELECT count(*) FROM public.tint_corantes
       WHERE account = 'oben' AND omie_product_id IS NOT NULL
         AND capacidade_confirmada AND capacidade_canister_ml >= 810) IS DISTINCT FROM 14 THEN
    RAISE EXCEPTION 'POS: os 14 WP da OBEN não ficaram confirmados';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tint_corantes
              WHERE capacidade_confirmada AND NOT (account = 'oben' AND omie_product_id IS NOT NULL)) THEN
    RAISE EXCEPTION 'POS: confirmação vazou para fora dos 14 WP da OBEN';
  END IF;
END
$post$;
