# Meu dia do CEO — Leva 3: por que o Combinado do dia teve 0 uso (2026-11-29)

Continuação das Levas 1 e 2 (#4025, #4026, #4031, #4038, #4039). Números medidos em prod por `psql-ro`
no dia. As listas nominais (CP/CR antigos) ficaram fora do repo e foram entregues ao founder em arquivo.

## Diagnóstico (antes de construir qualquer coisa)

`combinado_dia` estava com **0 linhas** nove dias depois do merge do #4026. Conferi as quatro hipóteses:

- **Publish: feito.** A varredura por bytes do bundle de `steu.lovable.app` baixou 420/420 chunks. As strings
  de #4025, #4026, #4031 e #4039 estão no chunk `MeuDia-*.js`. Não faltava deploy.
- **Fontes: têm itens.** Reproduzi `cobranca_fila`/`cobranca_dona` nas tabelas base (o `claude_ro` não tem
  EXECUTE nessas RPCs). Deram 41 cobranças de até 45 dias com dona = vendedora principal (Oben 34, Colacor 7).
  A recompra não foi medida, porque `get_venda_sugestoes_for` também não tem EXECUTE para o `claude_ro`.
- **Sensor: não falhou calado.** `combinado_registrar` tem EXECUTE para `authenticated` e não para `anon`.
  Ele só grava no clique "Copiar".
- **Causa: o card estava onde o master não vai.** Ele só renderizava no `/meu-dia` (CommercialDashboard →
  MasterDashboard). A home `/` do master é a Visão do CEO (`resolverHomeStaff` devolve `null` para master).
  No ledger `navegacao.rota_servida` (acervo desde 2026-11-22), o master aparece em `/` em 7 de 8 dias e em
  `/meu-dia` em 1.

**Lição:** antes de medir a adoção de uma superfície, confira se a pessoa-alvo chega à rota onde ela mora. O
ledger de rota responde isso em uma query, e o denominador de qualquer card é "a rota dele foi servida ao
titular".

## Entrega

- O founder escolheu deixar o `CombinadoDoDiaCard` como **primeiro item de "Pedem você"** na Visão do CEO
  (`src/components/dashboard/ceo/CeoVisao.tsx`). Ele continua também no `/meu-dia`.
- **Sensor sem máquina nova:** o denominador é a `/` servida ao master por dia (`navegacao.rota_servida`) e o
  numerador são as linhas de `combinado_dia`. Não houve evento novo no ledger nem migration. `servido ≠ visto`:
  a home servida não prova que o card foi lido.
- Quando medir (≥ 7 dias após o Publish):

```sql
SELECT (SELECT count(DISTINCT ocorrido_em::date) FROM analytics_outbox
         WHERE evento = 'navegacao.rota_servida' AND props->>'rota' = '/'
           AND user_id = '<master>' AND ocorrido_em >= '<data do Publish>') AS dias_home_servida,
       (SELECT count(DISTINCT dia) FROM combinado_dia WHERE dia >= '<data do Publish>') AS dias_com_combinado;
```

## Achados do mesmo dia (fora desta entrega)

- **CP vencido há mais de 180d:** 103 títulos, R$ 389.685. Há dois grupos. No grupo A (69 títulos, R$ 252k),
  o sync reconfirmou o título como aberto nos últimos 7 dias: é pago sem baixa ou dívida real, e o founder
  confere no Omie. No grupo B (34 títulos, R$ 137k), o espelho está congelado (`updated_at` antigo, alguns
  "A VENCER" vencidos há mais de 180d): é o CP fantasma que o #4349 trata. O espelho de CP **não guarda nome
  nem CNPJ do fornecedor** (vazios em todos os 1.045 abertos).
- **CR vencido há mais de 365d:** Colacor 125 títulos (R$ 81,6k), Oben 23 (R$ 20,7k), SC 2 (R$ 0,9k). Todos
  foram reconfirmados pelo Omie. São candidatos a baixa pelo founder no Omie.
- **Execuções órfãs:** há mais de 13 linhas `executando` em `acoes_execucoes` desde julho, não só a da
  análise de carteira.
