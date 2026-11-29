-- ============================================================
-- fin_projecao_snapshots.passivo_parcelamento_tributario — o parcelamento de impostos que SAIU da NCG
-- (A1 fin-cashflow-engine v2.11, decisão de 28/11/2026).
--
-- O parcelamento é dívida fiscal renegociada, não passivo do ciclo operacional: até a v2.10 ele caía em
-- `ncg_cp_fornecedor` e entrava no total da NCG. Da v2.11 em diante ele sai do PCO e o snapshot o grava
-- nesta coluna, com 1 writer (o cron diário da A1, `save_snapshot`).
--
-- Leitura:
--   - NULL = snapshot da regra ANTIGA (parcelamento dentro de `ncg_cp_fornecedor` e do `ncg`) ou não medido.
--     As linhas existentes ficam NULL — não há como separar o parcelamento delas depois do fato.
--   - 0 = MEDIDO: nenhum título aberto de `op_impostos_parcelamento` no mapa da empresa.
--   - O fin-valor-engine usa NULL × não-NULL para comparar o ROIC incremental na MESMA base.
--
-- Aditiva e idempotente (ADD COLUMN IF NOT EXISTS + CHECK só se ausente). Sem BEGIN/COMMIT: roda pelo
-- `bun run db:aplicar`, que é dono da transação.
-- ============================================================

ALTER TABLE public.fin_projecao_snapshots
  ADD COLUMN IF NOT EXISTS passivo_parcelamento_tributario numeric NULL;

DO $ck$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fin_projecao_snapshots'::regclass
      AND conname = 'fin_projecao_snapshots_parcelamento_faixa_ck'
  ) THEN
    ALTER TABLE public.fin_projecao_snapshots
      ADD CONSTRAINT fin_projecao_snapshots_parcelamento_faixa_ck CHECK (
        passivo_parcelamento_tributario IS NULL OR (
          passivo_parcelamento_tributario <> 'NaN'::numeric
          AND passivo_parcelamento_tributario >= 0
          AND passivo_parcelamento_tributario < 10000000000
        )
      );
  END IF;
END
$ck$;

COMMENT ON COLUMN public.fin_projecao_snapshots.passivo_parcelamento_tributario IS
  'A1 v2.11: parcelamento de impostos aberto, FORA da NCG (dívida fiscal). NULL = snapshot da regra antiga (parcelamento dentro de ncg_cp_fornecedor) ou não medido; 0 = medido sem parcelamento.';

-- Postcondição: a coluna existe com o tipo certo e o CHECK existe VALIDADO e com o limite inferior.
DO $post$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'fin_projecao_snapshots'
      AND column_name = 'passivo_parcelamento_tributario' AND data_type = 'numeric' AND is_nullable = 'YES'
  ) THEN
    RAISE EXCEPTION 'PARCELAMENTO FALHOU: coluna passivo_parcelamento_tributario ausente ou com tipo errado — a A1 v2.11 não grava o snapshot';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fin_projecao_snapshots'::regclass
      AND conname = 'fin_projecao_snapshots_parcelamento_faixa_ck'
      AND convalidated
      AND pg_get_constraintdef(oid) LIKE '%passivo_parcelamento_tributario >= (0)%'
  ) THEN
    RAISE EXCEPTION 'PARCELAMENTO FALHOU: CHECK de faixa ausente, não validado ou sem o limite inferior — a coluna aceitaria valor negativo';
  END IF;
  RAISE NOTICE 'parcelamento: coluna + CHECK de faixa validados';
END
$post$;
