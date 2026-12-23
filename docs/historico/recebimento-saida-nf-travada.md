# Recebimento — saída para NF travada (cancelada ou com leitura incompleta no Omie)

**Data:** 2026-12-22 · **PR:** #4764 (`20a715af7`) · **Edge:** `omie-nfe-recebimento` `v2.8-saida-nf-travada`, no ar (sonda) · **Migrations:** `db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql` e `db/2026-12-24-recebimento-saida-nf-travada.sql`, aplicadas nesta ordem (recibos #2046 e #2048)
**Contexto:** antes do PR D (`ARMAZENS_COM_ESCRITA`). A lista continua **vazia**: nada aqui escreve no Omie. Desenho: `docs/superpowers/specs/2026-12-22-recebimento-saida-nf-travada-design.md`.

## O que mudou

- **NF cancelada no Omie depois de conferida:** o master encerra (`descartado` + `cancelada_encerrada_em`). O estoque de corante a trata como quantidade desconhecida.
- **NF recebida sem todos os campos:** o master aceita com ciência explícita; o que faltou fica `null`, nunca o valor do pedido.
- **As duas exigem 60 min** do Omie mostrando a mesma situação. Quem conta é uma função só, `nfe_leitura_omie_desde`. A tela só avisa o horário; o banco decide.

## Lições

1. **O cenário do teste tem de vir da ordem que o código grava, não da que parece natural.** A edge grava `omie_recebida_vista` antes de `omie_cancelada_vista`; o teste montava o inverso e passava. Resultado: NF recebida e cancelada nunca liberaria o encerramento. Dois revisores independentes acharam o mesmo. A ordem virou contrato, com teste do lado da edge e do lado do banco.
2. **A correção de uma revisão precisa de nova revisão.** O defeito acima nasceu ao consertar um achado da primeira.
3. **`LOCK` num modo e `ALTER` depois é subir o lock:** quem já tinha tocado a tabela cai com 40P01. Pegue o modo final de saída.
4. **`falsificar=<n>` no manifesto exige o idioma `SABOTAGENS="nome:assert"`** (gate R1 a R3). Rode `scripts/falsificar-exige-assert-gate.test.ts` antes do push.

## Limites aceitos

- A contagem confia no `service_role`, que pode datar ou apagar linhas de leitura. Nenhuma edge nem função faz isso.
- Leitura incompleta que muda de números conta como a mesma situação; vale a leitura do clique.
- A resolução do PostgREST entre as assinaturas de 11 e 12 parâmetros do aceite foi conferida pela documentação, não por chamada real.
- **Sem revisão do Codex** (cota até 26/12). Revisão do Fable, em duas frentes. O Codex deve ver este código e o aceite antes do PR D.
