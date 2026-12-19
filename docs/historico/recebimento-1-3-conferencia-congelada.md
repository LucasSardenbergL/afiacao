# Recebimento · Fase 1 · PR 1.3 + P0.1 — conferência congelada (2026-12-19)

> Plano: `docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md`, linha 1.3 (D5, R13.5).
> Pré-requisito **P0.1** para ligar a escrita no Omie (`docs/historico/recebimento-1-5-lote-nao-bloqueante.md`,
> "Pré-requisitos para LIGAR a escrita"). Programa "ligar a escrita, piloto OB" (autorizado pelo founder em 2026-12-19).
> Camadas: **migration** `db/2026-12-19-recebimento-1-3-conferencia-congelada.sql` · **Publish** (front). Sem edge.

## O problema

A conferência gravava direto nas tabelas: `nfe_recebimento_itens` (contagem, divergência), `nfe_lotes_escaneados` e o
status de `nfe_recebimentos`. Os escritores eram a tela, o front antigo em cache do Service Worker (que só troca de
build quando o usuário clica) e o replay da fila offline. O fim da conferência era um UPDATE com o status que a TELA
calculava sobre o cache. Nada impedia uma unidade contada, um lote ou uma divergência de chegar **depois** de a NF
estar conferida, ou no meio da efetivação. Com a escrita no Omie ligada, o app mandaria ao Omie uma contagem diferente
da que decidiu.

## O que mudou

- **Regra no banco, para qualquer escritor** (trigger, não só RPC). O front antigo e a fila offline caem na mesma regra
  sem depender do Publish.
- `nfe_conferencia_desfecho(nfe)`: a completude num lugar só. `conferido` exige **todo** item conferido com
  contada = esperada (esperada desconhecida nunca completa); algum item em divergência dá `divergencia`; o resto é
  `incompleta: …`.
- **Itens e lotes congelados** (`trg_nfe_conferencia_guarda_item` / `_lote`, todo papel, inclusive service_role): só
  mudam com a NF em `pendente`/`em_conferencia`/`divergencia` **e** sem lock de efetivação vivo (10 min, o TTL do
  claim). O trigger trava a NF com `FOR SHARE`, então contagem e finalização se serializam.
- **NF pelo cliente** (`trg_nfe_conferencia_guarda_nf`, só `authenticated`/`anon`; edge e RPC SECURITY DEFINER passam):
  colunas de efetivação e identidade imutáveis (lock, flags de passo, tentativas, `efetivado_at`, erro, `omie_id_receb`,
  chave, armazém); status só da conferência para a conferência; `conferido` só com o desfecho `conferido`; nada com
  lock vivo; NF congelada não volta pela tela; INSERT só nasce `pendente` e limpo.
- **RPC `finalizar_conferencia(nfe)`**: staff, `FOR UPDATE`, grava o desfecho do banco, conferente e a trilha no ledger
  (`operacao='finalizar_conferencia'`, fora da lista de escrita que a edge lê). Idempotente: o 2º clique devolve
  `conferido` sem mudar nada. O `handleFinalize` usa a RPC (`src/services/recebimento-finalizar.ts`) e só chama a
  efetivação com o desfecho `conferido` vindo do banco.
- Status fora da lista editável é congelado **por omissão**. Um status novo (ex.: `aguardando_confirmacao`, PR C) já
  nasce congelado.

## Decisões

- **P0.1 = o 1.3, no mesmo PR.** O congelamento só fecha a corrida se a finalização for transacional, e a finalização
  sem congelamento não protege nada.
- **O 1.2 (contagem como evento) fica fora.** O trigger já barra a escrita direta, inclusive o replay offline.
- **Reabrir conferência fica fora.** Nenhuma tela reabre hoje. Quando uma NF pode voltar é decisão da resolução de
  intenção (P1-C, com época).
- **Fila offline:** uma unidade enfileirada para NF já congelada falha no flush com `REC20` e **fica** na fila
  (contador visível, `attempts++`), sem gravar nada. É o comportamento seguro. Descartar com evidência fica para
  quando houver sinal de que acontece.

## Provas

- PG17 `db/test-recebimento-1-3-conferencia-congelada.sh`: **42 asserts** em `C` e em `pt_BR.UTF-8`, incluindo três
  provas de duas sessões sincronizadas pela aquisição (contagem → finalização vê a divergência; finalização → contagem
  encontra a NF congelada; o mesmo pela finalização direta do front antigo).
- `--falsificar`: **21 sabotagens vermelhas / 0 falhas**, com controle verde na mesma invocação. O primeiro laço teve
  3 falhas que eram do TESTE: `rpc_sem_for_update` apontava para o assert errado (sem o `FOR UPDATE`, o próprio UPDATE
  da RPC ainda espera; quem expõe o buraco é o desfecho calculado antes da trava, T1), e a mensagem do PÓS era cortada
  pelos NOTICEs do `DROP TRIGGER IF EXISTS` antes do recorte de 300 caracteres.
- Vitest `src/services/__tests__/recebimento-finalizar.test.ts` (nome da RPC e do argumento, SQLSTATE → frase,
  resposta fora do contrato não é sucesso) + os testes da tela de conferência.
