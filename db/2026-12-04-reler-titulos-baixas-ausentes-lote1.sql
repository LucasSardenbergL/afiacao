-- Releitura DIRIGIDA, SÓ LEITURA, das 19 baixas com nCodBaixa que a v1 da ausência removeu do espelho (30/11–02/12)
-- sem confirmação por título (arquivadas em fin_movimentacoes_ausentes; omie_ncodmov < 0). Exclui as 2 BAXP oben do Itaú
-- de set/26 (R$ 26.524,62 e R$ 5.152,69), já provadas mortas no Item 7 (docs/historico/dre-mapa-proprio-nao-resultado.md).
-- + o título 12192160072 da oben (doc 10185): a marca atual -12217918287 (01/12, R$ 482,50) e a suposta refeita
--   -12221619415 (03/12), a pedido da sessão do P0 do sync. Só leitura: a marca não é tocada.
-- Action `reler_titulos` (omie-financeiro v1.35): régua de produção `confirmarAusencias` sem efeito — NÃO grava
-- espelho, marca nem fin_sync_log. Escritas: o enqueue do pg_net e o lease da conta (dentro da edge).
-- LOTE 1/3 — aplique UM lote por vez e leia a resposta antes do próximo: o lease da conta faz duas chamadas
-- simultâneas da mesma empresa voltarem `skipped_busy`, e o lote tem de caber no budget (todo título lido 2×, senão
-- `lote_incompleto`). Resposta em net._http_response (ids no NOTICE). Molde: db/2026-12-02-conferencia-saldo-releitura-ago-out26.sql.
DO $releitura$
DECLARE
  r bigint;
  ids jsonb := '{}'::jsonb;
  segredo text := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1);
BEGIN
  IF segredo IS NULL THEN RAISE EXCEPTION 'RELEITURA_SEM_CRON_SECRET'; END IF;
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'reler_titulos', 'company', 'oben',
      'itens', jsonb_build_array(
        jsonb_build_object('titulo', '12192160072', 'chave', '-12217918287', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '12192160072', 'chave', '-12221619415', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '12195265410', 'chave', '-12200972400', 'grupo', 'CONTA_CORRENTE_PAG'),
        jsonb_build_object('titulo', '12097623252', 'chave', '-12200876371', 'grupo', 'CONTA_CORRENTE_PAG'),
        jsonb_build_object('titulo', '12186734174', 'chave', '-12190711547', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '12199625313', 'chave', '-12202139075', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '12186734174', 'chave', '-12192186963', 'grupo', 'CONTA_CORRENTE_REC'))),
    timeout_milliseconds := 180000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RELEITURA_SEM_REQUEST_ID oben'; END IF;
  ids := ids || jsonb_build_object('oben', r);
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', segredo),
    body := jsonb_build_object('action', 'reler_titulos', 'company', 'colacor',
      'itens', jsonb_build_array(
        jsonb_build_object('titulo', '5167591126', 'chave', '-5190931914', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '5186217463', 'chave', '-5187056789', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '5160344128', 'chave', '-5190932023', 'grupo', 'CONTA_CORRENTE_REC'),
        jsonb_build_object('titulo', '5193147962', 'chave', '-5193147963', 'grupo', 'CONTA_CORRENTE_REC'))),
    timeout_milliseconds := 180000) INTO r;
  IF r IS NULL THEN RAISE EXCEPTION 'RELEITURA_SEM_REQUEST_ID colacor'; END IF;
  ids := ids || jsonb_build_object('colacor', r);
  RAISE NOTICE 'RELEITURA_REQUEST_IDS=%', ids;
END
$releitura$;
