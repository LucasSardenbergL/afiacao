# Runbook — ligar a 2ª máquina tintométrica (M02) de uma conta

> Giro de corante, Fase 2, PR 6. A capacidade está no banco (migration `20261205200000_tint_prontidao_m02`), na edge `tint-sync-agent` e no conector **≥ 0.3.3**. **Nenhuma M02 nasce sozinha**: este runbook é a decisão do founder, um passo por vez, e cada passo tem uma prova.

## 0. Pré-condições (prova antes de começar)

- A migration está aplicada em prod: psql-ro mostra `preparations_only` em `enum_range(NULL::tint_integration_mode)` e a tabela `tint_corante_origem` existe.
- A edge está servida com a versão do PR 6: `bun run pendencias:deploy` não lista `tint-sync-agent` como pendente.
- A release do conector **0.3.3** está publicada (aba "Integração e Sync"). Um conector 0.3.2 numa loja `preparations_only` não escreve nada errado, porque a edge responde 422 antes de qualquer efeito, mas o heartbeat fica cheio de falhas de catálogo.

## 1. Cadastrar a loja (nasce INATIVA)

Na tela **Integrações tintométricas**, ou pelo envelope:
- `account` = a conta da M01 (ex.: `oben`), `store_code` = o código da M02 (ex.: `M02`);
- `integration_mode = 'preparations_only'`, **`sync_enabled = false`**;
- `sync_token`: gerado na tela (nunca colado no chat). O índice único recusa token repetido.

E, pelo envelope (escrita fora da API, `db:aplicar` ou SQL Editor do founder):
- `tint_estoque_origem (empresa, account, store_code, ativa_desde)`, com `ativa_desde` = o instante a partir do qual a M02 **passa a ser exigida** na cobertura do depósito: o go-live físico, não uma data passada. Até a 1ª extração completa da M02, o depósito fica não coberto a partir desse dia (falha fechada, prova M13). Quando a extração chega, ela traz o histórico desde o piso, e os dias entre a ativação e a 1ª dose contam como zero da M02. Assim a ilha do depósito não recomeça no go-live (A3, prova M11/M12);
- `tint_canister_conversao` da M02 (volume morto e resolução medidos pelo founder), senão a contagem física dela não fecha.

## 2. Mapear os corantes da máquina (antes de qualquer dose)

O id local de corante da M02 **não** herda a ponte do catálogo: a herança vale só para a loja `automatic_primary`. Sem mapa, as doses entram com `tint_corante_id NULL` (fatos sem corante, contados em `itens_sem_ponte` na promoção) e são **recompostas** quando o mapa chegar, sem perder nada.

Valide o mapa com `tint_corante_origem_validar(account, store_code, itens)`, chamada por um master logado ou pelo envelope:
```sql
SELECT public.tint_corante_origem_validar('oben', 'M02',
  '[{"id_corante_origem":"1","tint_corante_id":"<uuid do WP>","codigo_corante_origem":"WP01"}, ...]'::jsonb);
```
- TM001: payload inválido ou id repetido.
- TM002: o id já foi validado com OUTRO corante. **Não há troca silenciosa**: corrigir exige uma decisão explícita.
- TM003: o corante não pertence à conta.

Prova: `SELECT count(*) FROM tint_corante_origem WHERE account='oben' AND store_code='M02'` igual ao número de corantes da máquina, e o recibo em `tint_corante_origem_recomposicao`.

## 3. Instalar o conector na máquina da M02

Instalador do conector 0.3.3 com `store_code = M02` e o token do passo 1. No primeiro ciclo o log mostra `loja em preparations_only — só preparações neste ciclo`.

## 4. Ligar

`sync_enabled = true`. Prova, no dia seguinte:
- `tint_consumo_extracoes` tem extração completa da M02;
- `tint_corante_cobertura_deposito_em('OBEN', now())` cobre até o dia anterior. **Com uma origem esperada sem cobertura, o depósito inteiro fica não coberto**: isso é o desenho, não um bug;
- `tint_corante_consumo_diario_em('OBEN', now())` soma as duas máquinas (M2 da prova: 400 + 600 → 1000).

## 5. Contagem física com duas máquinas

Na contagem de WP, informe o canister de **cada** máquina esperada; a falta de um canister é TC003. O lacrado é contado uma vez por depósito.

## Desligar a M02 (formal)

Antes, confira que a última extração completa da M02 chega até o instante da desativação (`tint_consumo_extracoes.janela_ate`). Se não chegar, o dia da desativação fica descoberto para sempre, e o giro do depósito recomeça no dia seguinte. Depois, pelo envelope: `UPDATE tint_estoque_origem SET desativada_em = <instante>, destino_canister = <destino>` na linha da M02, e `sync_enabled = false` na loja. Informe sempre o destino: a CHECK da tabela aceita `desativada_em` com destino em branco (`NULL IN (...)` não reprova), e o estimador trata o branco como `descartado`. Destinos:
- `descartado`: o líquido do canister sai do total, e o WP fica **desconhecido** até a próxima contagem (uma recarga não registrada antes do descarte faria o total errar sem aviso);
- `transferido`: o líquido vai para a sobra.

Destino em branco conta como `descartado`. As doses anteriores ficam preservadas, e a partir do dia seguinte a M02 deixa de ser exigida na cobertura do depósito (prova M6/M6T).

O destino entrou no estimador pela corretiva `20261205180000` (recibo #1796), e a A2 (`20261206200000`) o mantém. Depois de desativar com `descartado`, faça uma contagem para o WP sair de "desconhecido".

Enquanto a M02 tem menos de 30 dias **ativa** e coberta, ela projeta com a taxa da M01: o WP aparece como **projetado**, com o motivo `taxa_de_outra_origem` (A2). Só conta o tempo desde `ativa_desde`, porque a carga desde o piso cobre dias em que a M02 nem existia (A3, prova M11).

## O que NÃO fazer

- Pôr a M02 em `automatic_primary`: ela passaria a herdar a ponte do catálogo e a mandar catálogo, fórmulas e snapshot sobre a conta.
- Apagar linhas de `tint_corante_origem` "para corrigir": a correção passa pelo validar, e TM002 existe para obrigar a decisão.
- Colar `sync_token` no chat ou em PR.
