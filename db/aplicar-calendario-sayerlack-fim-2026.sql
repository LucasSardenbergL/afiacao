-- Sayerlack parada em 24/12 e 31/12/2026 (informado pelo founder em 2026-12-23; 25/12 e 01/01 já estavam na carga).
-- Só dado, 4 linhas: OBEN e COLACOR, como a carga original. Idempotente: não sobrescreve decisão já existente no dia.
-- Transação é do `bun run db:aplicar`.
INSERT INTO public.calendario_operacao_fornecedor (data, empresa, fornecedor_nome, motivo, origem)
SELECT d.data, e.empresa, 'RENNER SAYERLACK S/A', 'Sayerlack não trabalha em ' || to_char(d.data, 'DD/MM'), 'manual'
  FROM (VALUES (date '2026-12-24'), (date '2026-12-31')) d(data)
 CROSS JOIN (VALUES ('OBEN'), ('COLACOR')) e(empresa)
ON CONFLICT (data, empresa, fornecedor_nome) DO NOTHING;

DO $post$
DECLARE v_n int; v_r date; v_n10 date;
BEGIN
  SELECT count(*) INTO v_n FROM public.calendario_operacao_fornecedor
   WHERE fornecedor_nome = 'RENNER SAYERLACK S/A' AND empresa IN ('OBEN', 'COLACOR')
     AND data IN ('2026-12-24', '2026-12-25', '2026-12-31', '2027-01-01');
  IF v_n IS DISTINCT FROM 8 THEN
    RAISE EXCEPTION 'A1 FALHOU: % de 8 dias parados da Sayerlack no fim de 2026', v_n;
  END IF;
  -- O cálculo de prazo enxerga os dias: 1 dia útil depois de 23/12 é 28/12.
  v_r := public.calendario_somar_dias_uteis_fornecedor('OBEN', 'RENNER SAYERLACK S/A', date '2026-12-23', 1);
  IF v_r IS DISTINCT FROM date '2026-12-28' THEN
    RAISE EXCEPTION 'A2 FALHOU: 1 dia útil da Sayerlack depois de 23/12 deu %, esperado 28/12', v_r;
  END IF;
  v_r := public.calendario_proximo_dia_recebimento('OBEN', public.calendario_somar_dias_uteis_fornecedor('OBEN', 'RENNER SAYERLACK S/A', date '2026-12-23', 7));
  v_n10 := public.calendario_proximo_dia_recebimento('OBEN', public.calendario_somar_dias_uteis_fornecedor('OBEN', 'RENNER SAYERLACK S/A', date '2026-12-23', 10));
  RAISE NOTICE 'pedido em 23/12: 7 dias úteis -> %, 10 dias úteis -> %', v_r, v_n10;
END $post$;
