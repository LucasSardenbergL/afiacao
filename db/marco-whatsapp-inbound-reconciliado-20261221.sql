-- Marco do inbound do PR-6 (#4598), spec §8.3. Idempotente, transacional, com pós-condição.
-- Atestado do founder em 2026-12-21 (~01:20Z): o painel da 360dialog mostra ZERO mensagens recebidas no número
-- até agora (cobre o Publish + 15 min de drenagem).
-- p_edge_publicada_em = 1ª observação da sonda de whatsapp-inbound v1.18-prefixos-reservados
-- (deploy_atestacoes, 2026-12-20 19:50:17.617057Z): limite SUPERIOR do deploy, a escolha pessimista (janela maior).
BEGIN;
DO $$
DECLARE r record;
BEGIN
  IF (SELECT inbound_reconciliado_em FROM public.whatsapp_disparo_rota_config WHERE id) IS NOT NULL THEN
    RAISE NOTICE 'marco já gravado — nada a fazer';
    RETURN;
  END IF;
  SELECT * INTO r FROM public.whatsapp_inbound_reconciliar('2026-12-20 19:50:17.617057+00'::timestamptz, true);
  RAISE NOTICE 'reconciliar: trafego=% paradas=% incoerentes=% pronto=%',
    r.trafego_na_troca, r.paradas_sem_fato, r.linhas_incoerentes, r.pronto;
  IF r.pronto IS NOT TRUE THEN
    RAISE EXCEPTION 'marco NÃO gravado: reconciliação não está pronta';
  END IF;
END $$;
DO $$
BEGIN
  IF (SELECT inbound_reconciliado_em FROM public.whatsapp_disparo_rota_config WHERE id) IS NULL THEN
    RAISE EXCEPTION 'pós-condição falhou: inbound_reconciliado_em segue NULL';
  END IF;
  IF (SELECT envio_ativo FROM public.whatsapp_disparo_rota_config WHERE id) IS NOT FALSE THEN
    RAISE EXCEPTION 'pós-condição falhou: envio_ativo deveria seguir false';
  END IF;
END $$;
COMMIT;
SELECT 'MARCO_INBOUND_OK' AS marcador;
