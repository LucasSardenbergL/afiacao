scripts/codex-async.sh: line 130: 92347 Terminated: 15          sleep 1
SALDO_DESCONHECIDO: a leitura mais fresca da cota é de 12h19 atrás (1.0% usado,
  janela de 7 dias reabrindo em 17/12 09:10) — velha demais para sustentar uma recusa:
  a janela pode ter rolado desde então (medido 13/10/2026: 95% → 3% em 9h, janela nova).
  Seguindo sem o sensor. Teto de idade: CODEX_ASYNC_IDADE_MAX_SALDO=120 min (0 desliga só o teto).
=== PARECER CODEX (modelo gpt-6.2-astra · reasoning high · tentativa 1 · 99s · 80.077 tokens) ===
**Eu adiaria o PR-4 e bloquearia o uso deste rascunho para decidir o piloto.** O financeiro permite acompanhar o valor emitido pela Colacor SC. Hoje, porém, o painel pode mostrar ganho mesmo quando o cliente compra exatamente a mesma coisa.

Revisão estática do [SQL](</private/tmp/claude-501/s/107000544505/scratchpad/pr5/para-codex.sql>) e da [prova PG17]. Considerei os 36 PASS, as sabotagens e o retrato de produção informados. Não reexecutei o harness nem alterei arquivos.

### CRÍTICO

- **O painel pode aprovar um piloto que perdeu margem.** `para-codex.sql:119,147–148` · Se a SC emitir uma mensalidade de R$ 119, um assinante com compras idênticas sobe R$ 119 contra o controle. Separar pedidos de títulos na tela ainda deixa a mensalidade dentro de “serviços”. Identifiquem a mensalidade pelo documento ou item, inclusive em cobrança mista. Para a decisão do §6, apurem a variação pré/pós da margem líquida por cliente menos a variação dos controles pareados, incluindo mensalidade e custo dos benefícios em rubricas próprias. O percentual literal de carteira exigiria também gasto fora do grupo. [Spec, §§1.7 e 6]
- **A coorte usa adesão futura para reescrever o passado.** `para-codex.sql:90–102,149` · C3 assina em dezembro e já conta como assinante em novembro. A prova exige esse resultado. Manter cancelados é correto, mas faltam os convidados que recusaram, e excluir quem cruzou de braço quebra a intenção de tratar. Antes do primeiro convite, gravem canônico, braço original, par e data de atribuição. Preservem recusas, churn e cruzamentos no braço original e datem a contaminação. Isso também impede que excluir um controle hoje melhore o histórico inteiro.

### ALTO

- **O zero exige prova de cobertura.** `para-codex.sql:122–134` · Um título sem mapa desaparece antes da soma. Os 579/580 medem casamento por quantidade, sem explicar a passagem de 612 para 580, o valor órfão ou seu possível grupo. O próprio sync de vendas pula pedidos sem cliente e o financeiro pode omitir títulos ilegíveis. Reconciliem quantidade **e R$** por conta/mês, conclusão da carga e identidade dos membros. Usem zero para ausência de compra em período coberto. Se a lacuna puder atingir a coorte, mostrem cobertura parcial e deixem o total comparativo indisponível. [Sync de vendas] · [Sync financeiro]
- **Pedido e título têm competências e valores diferentes.** `para-codex.sql:105–106,118–128` · Um pedido de janeiro pode gerar três parcelas de R$ 100 emitidas em fevereiro. Somá-las dá R$ 300 de face em fevereiro. `PAGTO PARCIAL` continua entrando pela face inteira, e desconto de baixa é desconhecido no título. Conciliem parcelas por NF/OS, validem reemissões, cancelamentos, descontos e natureza do serviço. Confiram também a base líquida dos pedidos históricos. Até lá, rotulem as séries “pedidos por data KPI” e “títulos SC por emissão” e suprimam o total combinado do indicador. [Desconto no financeiro] · [Histórico dos pedidos]
- **O relógio comum distorce entradas escalonadas.** `para-codex.sql:79–85,135–138` · `min(data_inicio)` serve se todos os pares tiverem a mesma atribuição. Com entradas posteriores, meses sem exposição viram pós-piloto. O mês de adesão mistura antes/depois e o corrente ainda está aberto. Alinhem cada par pela data do convite, comparem períodos completos de igual duração e sinalizem o mês parcial. Com controle vazio, exibam “sem comparador”.
- **O controle conserva privilégios além do necessário.** `para-codex.sql:36–50,68–75,157–159` · O gate da RPC precede a leitura, `has_role` usa `EXISTS`, `pg_temp` está por último e `anon` perde `EXECUTE`. A falha concreta está na tabela. Com o `GRANT ALL` reproduzido na prova, revogar só `UPDATE` deixa `TRUNCATE` para `authenticated`, operação fora da RLS. Revoguem os privilégios amplos de `PUBLIC`, `anon` e `authenticated`, concedam explicitamente `SELECT, INSERT, DELETE` a `authenticated` e testem a ACL efetiva. [PostgreSQL 17, RLS] (https://www.postgresql.org/docs/17/ddl-rowsecurity.html)
- **O próprio PR-4 introduziria dupla contagem futura.** `para-codex.sql:107–114` · Falta restringir `sales_orders.account` a `oben` e `colacor`. Ao importar SC, um serviço pode entrar como pedido e como título. Fixem as contas agora. Nos dados atuais, o recibo push/pull fica fora pelo mês KPI nulo, a PK do alias impede multiplicação no join e `UNIQUE(omie_codigo_cliente, account)` impede dois mapas para o mesmo título SC. Dois pedidos distintos de alias e canônico devem somar. [Unicidade do mapa]

### MÉDIO

- **A pós-condição mede contagem de policies, não proteção efetiva.** `para-codex.sql:170–175` · Uma quarta policy restritiva legítima aborta a migration. Três policies com predicados errados passam pela contagem. Validem nomes, comandos, permissões efetivas e ausência de policies permissivas que ampliem acesso. Ensaiem com uma restritiva extra.
- **A prova fixa o viés e deixa casos materiais descobertos.** `db/test-prime-piloto-painel.sh:128–156,168–183` · C3 cruza com o mesmo UUID, todos os assinantes do teste estão ativos e o título órfão some como resultado esperado. Cubram controle pelo alias e adesão pelo canônico, cancelamento, controle vazio, mensalidade, parcelas, mês incompleto e pedido SC coexistindo com o título. Os dois mutantes verdes de `order_date_kpi` são esperados pelo join mensal. Preservem a asserção de que apenas a linha econômica entra no total.

### BAIXO

- **O limite de linhas não é o gargalo do piloto.** `para-codex.sql:84–85,103–130,151–153` · Com dois braços, o teto de 1.000 só trunca a partir de **501 meses**. A consulta, porém, agrega as fontes antes de restringir aos membros. Meçam o corpo com `EXPLAIN (ANALYZE, BUFFERS)` e coorte representativa. Com zero assinaturas, o tempo medido engana. Verifiquem o timeout efetivo da RPC antes de assumir 30 s. [Timeouts do Supabase](https://supabase.com/docs/guides/database/postgres/timeouts)

### Veredito PR-4

**Adiar como pré-requisito do painel descritivo é defensável.** O financeiro já permite acompanhar títulos SC por cliente, e a franquia tem registro manual na v1.  
**As duas fontes cabem no mesmo painel, em séries identificadas.** A soma só deve orientar a decisão após conciliar competência, descontos, mensalidade e cobertura, com os pares congelados.  
Se a conciliação por NF/OS não separar afiação de mensalidade, antecipem do PR-4 os dados necessários para essa atribuição. O matcher automático pode continuar na v2.

(cópia em /var/folders/cz/94l8x0rn6hqfk080j49r247r0000gn/T/codex-async.XXXXXX.vLXT8NIZcH)
