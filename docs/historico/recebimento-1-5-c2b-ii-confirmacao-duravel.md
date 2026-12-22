# Recebimento 1.5-C2b-ii — confirmação durável, juiz no banco e cron

**Data:** 2026-12-22 · **PR:** #4749 (`530cb7747`), sobre o aceite de divergência (#4744, `698457e18`) · **Edge:** `omie-nfe-recebimento` `v2.7-confirmacao-duravel`, no ar · **Migration:** `db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql`, aplicada (recibo #2026).
**Contexto:** último PR antes do D (`ARMAZENS_COM_ESCRITA`). A lista continua **vazia**: nada aqui escreve no Omie.

## O que mudou

- **NF armada.** Autorizar o Concluir preenche `nfe_recebimentos.confirmacao_intencao_id` e abre uma linha em `nfe_confirmacao`. Daí em diante a guarda RCB31 recusa UPDATE direto de status e data de efetivação.
- **Juiz no banco.** Só `resolver_confirmacao_nfe` efetiva a NF armada, no clique ou no cron, com a mesma régua do aceite (`nfe_confrontar_itens_recebimento`). Campo ausente é inconclusivo, nunca igual.
- **Cron.** Dois jobs a cada 5 min (`recebimento-confirmacao-despachar` e `-coletar`). O modo cron da edge faz uma leitura no Omie por NF, só chama RPCs e nunca escreve no Omie. Sem `CRON_SECRET` a resposta é 401, mesmo com JWT de staff.
- **Aceite.** A oferta segue o desfecho do banco, não o confronto da edge.

## Lições

1. **Duas réguas para a mesma decisão: "falha para o lado seguro" ainda pode prender.** O teste de paridade (29 vetores) achou que `btrim` do Postgres não remove o espaço não separável e o `trim` do JS remove. Tratei como inofensivo, porque o banco dizia "divergente" e nunca confirmaria errado. A revisão do Fable mostrou o resto: a edge achava igual, então não oferecia o aceite, e a NF ficava sem saída. A correção foi fazer a oferta seguir quem decide. Pergunta que faltou: *quem discorda leva a NF para onde?*
2. **Um teste com banco simulado prova a rota, não a aceitação.** O conserto acima só ficou provado com o assert R23 no PG17, com o juiz e a RPC reais na mesma posse.
3. **Parâmetro da consulta faz parte da trégua.** O cron consultava com `{nIdReceb}` e o clique com `{nIdReceb, cChaveNfe}`: hashes diferentes, logo sem serialização entre os dois. O teste dava o desvio como certo.
4. **PRÉ por md5 do predecessor funciona como ordem de deploy.** A migration abortaria sem a do aceite. O md5 da régua mudou duas vezes durante o desenvolvimento; o commit `564a9e5d2` fixa um antigo e não deve ser aplicado.

## Prova

- PG17 em `C` e `pt_BR.UTF-8`: 120/0. Falsificação: 49 de 49 vermelhas nos dois, com controle verde na mesma invocação.
- Edge: 4.500+ testes Deno e os seis gates verdes. App: 19.636 testes verdes, 1 pulado.
- Produção: ensaio verde, corpos conferidos por `psql-ro` depois do apply, dois jobs com ciclos `succeeded` e batimento gravado. Sonda **DEPLOY CONFIRMADO** (HTTP 200, `fonte` igual à da main), recibo #2028. O Lovable não editou arquivos (`SEM_EDICAO`).
- A sonda manda só `x-cron-secret`, sem `Authorization`, e recebeu 200: o gateway não barra esse caminho.
- **Não verificado:** nenhuma NF passou pela confirmação em produção. Havia 0 NFs armadas em 2026-12-22, então o ciclo despacho → edge → coleta só foi exercitado no PG17 e no Deno.

## Runbook

- **Aceite recusado por "menos de 30 min".** Se o banco divergir e o pedido for recente, a RPC recusa e a confirmação fica `divergente`; o cron não tenta mais. Repetir o aceite depois do prazo.
- **Resposta perdida na reserva do cron.** O lock segura a NF por até 10 min e o clique humano recebe 409. Solta sozinho.
- **Rollback da edge.** As NFs que esperavam o cron passam a depender de clique humano.

## Antes de ligar a escrita (PR D)

- Decidir a saída de três casos: NF cancelada no Omie depois do Concluir; leitura que nunca vem completa; diferença provada junto com campo ausente (o aceite recusa por inconclusivo). Nos três, "Já recebida no Omie?" devolve o mesmo resultado.
- ✅ `[functions.omie-nfe-recebimento]` declarada no `supabase/config.toml` com `verify_jwt = false`, o valor que a prod já usa: cron e sonda mandam só `x-cron-secret`, sem `Authorization`. Com o padrão `true`, o gateway recusaria os dois antes de a edge rodar.
- 2ª opinião: o Fable revisou desenho e código, sem P0, no lugar do Codex, por decisão do Lucas.
