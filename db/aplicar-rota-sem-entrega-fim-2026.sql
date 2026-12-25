-- Natal (25/12/2026) e Ano-Novo (01/01/2027) caem em sexta, dia de rota: sem esta exceção a tela de propostas e o motor
-- do WhatsApp prometem entrega no feriado. Autorizado pelo founder em 2026-12-24.
-- Só dado, 2 linhas. Idempotente: não sobrescreve decisão já existente no dia. Transação é do `bun run db:aplicar`.
INSERT INTO public.route_calendar_override (data, cancela_rota, motivo)
VALUES (date '2026-12-25', true, 'Natal'),
       (date '2027-01-01', true, 'Ano-Novo')
ON CONFLICT (data) DO NOTHING;

DO $post$
DECLARE v_n int;
BEGIN
  SELECT count(*) INTO v_n FROM public.route_calendar_override
   WHERE data IN (date '2026-12-25', date '2027-01-01') AND cancela_rota IS TRUE;
  IF v_n IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'A1 FALHOU: % de 2 feriados com a rota cancelada', v_n;
  END IF;
END $post$;
