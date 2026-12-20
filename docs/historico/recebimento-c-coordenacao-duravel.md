# Recebimento — PR C: coordenação durável da escrita no Omie (2026-12-20)

> Programa "ligar a escrita do recebimento no Omie (piloto OB)": ✅ A (1.5) · ✅ B (1.5-B, edge defensiva) · ✅ **C (este)** · ⏳ D (ligar o OB — founder libera).
> A escrita **continua DESLIGADA** (`ARMAZENS_COM_ESCRITA = []`). O PR C só põe a coordenação no banco.

## O que entrega

Toda coordenação entre execuções saiu da edge e foi para SQL transacional
(`db/2026-12-20-recebimento-c-coordenacao-duravel.sql`, aplicada via `bun run db:aplicar`):

| Peça | Onde | O que garante |
|---|---|---|
| **Época** (fencing token) | `nfe_recebimentos.efetivacao_epoca` + `reservar_efetivacao_nfe` + trigger `trg_nfe_recebimentos_epoca_guarda` (REC20) | Lock e época nova na MESMA transação; a época só sobe +1 e só pela porta (GUC). Uma escrita de execução velha não vence a nova — inclusive o empate de `lockTs` no mesmo milissegundo do 1.5-B. CHECK de tabela: intenção sem época/execução não existe. |
| **Intenção validada** | `registrar_intencao_escrita_nfe` → jsonb `{ok, motivo}` | Posse do lock (<7 min), época, armazém de quem executa, status que escreve, identidade (conta/nIdReceb/chave, sem NF viva gêmea), itens (conferido, conferida = esperada = nQtdeRecebida, conjunto integral), **conversão revalidada sob `LOCK SHARE`** com o resolver canônico, Concluir = itens do último Alterar, trégua do método — tudo na transação do INSERT. |
| **REDUNDANT no banco** | `omie_chamada_tregua` + `omie_tregua_reservar/liberar` | A trava do Omie é por método+conta entre TODAS as execuções (inclusive diagnóstico). Reserva provisória de 201 s; a liberação marca +61 s; só a dona libera. |
| **Status durável** | `aguardando_confirmacao_desde` / `confirmacao_proxima_em` / `confirmacao_verificacoes` | O Concluir aceito marca "aguardando confirmação" na própria transação da intenção; efetivar limpa (trigger). |
| **Cron que retoma** | `private.recebimento_confirmacao_job` · `recebimento-confirmacao` `*/10 10-23 * * 1-6` | Uma NF por conta por rodada, só `efetivacao_parcial` aguardando, lock livre, ledger < 800 linhas; backoff 10 min·2^k até 6 h; `net.http_post` com `timeout_milliseconds := 150000` e x-cron-secret lido do vault. |
| **Armazém de quem chama** | edge: `recebimento_pode_nfe` com o JWT do usuário (`=== true`); banco: `recebimento_pode_nfe_usuario` na intenção | Mesma regra da RLS do 1.7, nas duas pontas. Vale no diagnóstico. |
| RPC antiga | `registrar_intencao_efetivacao_nfe` | Passa a lançar `0A000` (aposentada). |

Edge `omie-nfe-recebimento` **v2.3-coordenacao-duravel**: só chama as RPCs (nenhum mecanismo novo de
tempo/concorrência). x-cron-secret → só `reconciliar`, sem diagnóstico, `executado_por` nulo (a RPC recusa:
o cron nunca escreve); elegibilidade revalidada sob o lock; recusa no cron não sobrescreve o motivo.
Concluir leva `{itens}` na intenção. Recusa da intenção vira `intencao_recusada` (fora do histórico de
escrita — uma linha `alterar_*` viraria "o app escreveu"). `config.toml`: `verify_jwt = false`, como a
irmã `omie-nfe-reconcile` — o gate é da edge.

## Provas

- **PG17** `db/test-recebimento-c-coordenacao-duravel.sh`: 78 asserts verdes; `--falsificar` com 35
  sabotagens (uma camada por vez, controle verde na mesma invocação) nos dois locales (`LC_ALL=C` e
  `pt_BR.UTF-8`). Fixture do resolver = `pg_get_functiondef` da prod
  (`db/fixtures/recebimento-resolver-conversao-prod.sql`).
- **Deno**: 192 testes (`test:edges`), 13 novos do PR C; 3 ramos sabotados (motivo no cron, itens do
  Concluir, trégua da consulta) ficam vermelhos com controle verde.
- Pré-flight md5 da prod no PRE da migration (claim, resolver, pode_armazem, RPC antiga); PÓS confere md5
  das 8 funções, SECURITY DEFINER/proconfig, EXECUTE por papel, RLS da trégua, CHECK validado, índice
  vitalício intacto, trigger habilitado, cron ativo.

## Decisões (Codex de desenho, `gpt-6.3-astra · max`)

- **Reabertura de época / 2º Concluir ADIADA.** O índice vitalício `uq_nfe_concluir_intencao` fica: a
  época é fencing token, não licença para reenviar o Concluir.
- Cron só para `efetivacao_parcial` — nunca toca divergência nem pendente (o 162 segue com `pendente`).

## Residuais para o PR D (declarados, não corrigidos aqui)

1. "Não enviado" do transporte ainda é reconhecido por substring.
2. Posse operacional no Omie entre a consulta decisora e o Concluir (um humano pode mexer na NF no Omie).
3. Starvation da trégua entre execuções da mesma conta (P2).
4. Reprocessar humano que efetiva a partir de `divergencia` (pré-existente).
5. P2 do 1.5-B: cobertura por comparação da pendência própria; tentativas acumuladas (o cron soma uma
   tentativa por verificação — limitado pelo backoff).

## Deploy

Migration (`db:aplicar`, envelope) → edge (deploy + sonda, `pendencias:deploy`). Sem UI → sem Publish.
