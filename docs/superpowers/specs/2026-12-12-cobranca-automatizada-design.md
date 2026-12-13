# Cobrança automatizada — estado da arte → programa de PRs

> **Status:** RASCUNHO para decisão do founder (2026-12-12). Nada implementado.
> **Origem:** benchmark de 3 apps da Omie.Store (OK Negativação+Protesto, Régua de Cobrança, iRecebi) + pesquisa de estado da arte (HighRadius, Sidetrade, Billtrust, Upflow, Versapay, Tesorio, Esker; Asaas/Cora/Omie.Cash; normas BCB/CNJ/STJ) + varredura do repo e do banco de prod. Pesquisa feita por subagentes Fable 5.2; crítica do Codex na §9.
> **Meta do founder:** tirar o trabalho administrativo de cobrança de um ser humano. Humano só na **exceção**.

## 1. Ponto de partida (medido, não lembrado)

O app já tem um módulo de cobrança **manual** (programa "cobrança HighRadius", PRs #3475, #4584–#4586):

| Já existe | Evidência |
|---|---|
| Fila `/cobranca` por cliente × empresa credora, estado, dona, promessa, evento append-only, writer único | `src/App.tsx:404` · `supabase/migrations/20261031210000_cobranca_fila.sql:141,163,175,379` |
| Régua D−2/D+1/D+7 que **só monta o texto** e abre `wa.me` ("nunca automático") | `src/lib/cobranca/cobranca-helpers.ts:209,216` |
| Coorte vencida selada (denominador de recuperação) | `20261031210000_cobranca_fila.sql:67-78` |
| Dívida antiga >180 d à parte; aviso "pode já ter pago" ≤7 d | `20261211100100_cobranca_fila_divida_antiga.sql:10-16` |
| Papel operador de cobrança | `20261211100000_cobranca_operador.sql:72` |
| Espelho do Contas a Receber do Omie (2×/dia) + baixa real via `ListarMovimentos` | `omie-financeiro/index.ts:948,1145` · `docs/agent/financeiro.md:39-42` |
| Gate de crédito: PV não nasce no Omie com vencido ≥60 d | `omie-vendas-sync/gate-credito.ts:66` |
| WhatsApp oficial (360dialog/Meta) + molde de envio transacional com ledger/consentimento (dormente) | `whatsapp-send-template/index.ts` · `20261211140000_whatsapp_status_pedido.sql` |
| Discador WebRTC (piloto, 1 ramal) | `docs/agent/telefonia.md:7-13` |

**Sinal de uso (psql-ro, 2026-12-12, `FIM_OK`):** `cobranca_caso=0`, `cobranca_evento=0`, `cobranca_promessa=0`, `cobranca_operador=0`. A fila manual **nunca foi usada**. Volume a cobrar (medido em 10/12 no PR #4585): **632 títulos vencidos, R$ 394 mil, 201 clientes**.

**Leitura:** a ferramenta manual exige um humano que não existe/não tem tempo. Isso é o argumento a favor da automação — e também o aviso: automação que dependa de "alguém olhar a fila" vai repetir o 0.

### O bloqueador nº 1 (descoberto na varredura)

A **baixa de boleto no Omie é manual** desde que a integração Omie↔Itaú foi suspensa (30/06/2026); p90 de atraso da baixa = **7 dias** (PR #4586). Uma régua automática hoje **cobraria cliente que já pagou** — o dano reputacional mais caro de cobrança B2B, e com cliente recorrente. **Nenhuma mensagem automática sai antes de resolver a verdade do "pago".**

## 2. O que os 3 apps fazem (benchmark)

- **Mesmo fornecedor nos apps 1 e 2** (Number 1 Sistemas; domínio redireciona para `delend.com.br` — rebranding com agente IA no WhatsApp, promessa que pausa a régua, protesto aos 45 d).
- **OK Negativação+Protesto:** seleção automática de elegíveis no CR do Omie; Serasa + ~3.800 cartórios; **retirada automática quando o título baixa no Omie**; cobrança semanal pós-negativação (carta/e-mail/SMS/WhatsApp); trilha de eventos; contrato assinado antes do 1º protesto. R$ 15,60/mês + 1,99% de êxito.
- **Régua de Cobrança:** e-mail/SMS/WhatsApp 1×/dia; regras por tipo de cliente; link do boleto e da NF-e do Omie na mensagem; **resumo diário ao gestor**; indicadores. Cotas baixas (400 disparos/mês no plano PRO).
- **iRecebi:** múltiplas réguas por segmento (tag, categoria, faixa de valor); **grupo econômico**; blocklist; auditoria de entrega de e-mail (bounce + reenvio); tarefas automáticas para cobrador humano; voice bot; portal white-label com acordo; enriquecimento de contato; convite de agenda no vencimento; terceirização. WhatsApp por **QR Code (não-oficial)**; sem protesto.
- **Ninguém documenta escrita de volta no Omie** nem usa comprovadamente a API oficial do WhatsApp.

## 3. Estado da arte (consenso das plataformas + Brasil 2026)

1. **Cobrança por exceção** com autonomia gradual (sugere → copiloto → executa), promovida por evidência.
2. **Conta, não título:** uma conversa por cliente × credor com todos os títulos; pausa só do valor disputado.
3. **Promessa e disputa como objetos de 1ª classe**, que pausam a régua com data de retomada (sem pular etapas na retomada — armadilha do NetSuite).
4. **Agente de IA na caixa de entrada** (e-mail/WhatsApp): classifica promessa / disputa / 2ª via / "já paguei" + comprovante; registra; não responde sem confiança.
5. **Boleto híbrido (bolecode) + Pix cobv** com juros/multa embutidos e **conciliação por webhook** (baixar o boleto quando o Pix liquida, senão paga duas vezes).
6. **Portal do cliente**: títulos, 2ª via, Pix copia-e-cola, contestar, prometer data.
7. **Escalada automática com aprovação humana**: aviso de suspensão de crédito → negativação (Serasa API) → solução negocial prévia/protesto (IEPTB/CRA, sem custas antecipadas — Prov. CNJ 86/2019) → retirada automática em ≤5 dias úteis da quitação (Súmula 548 STJ).
8. **Métricas**: DSO, Best Possible DSO, ADD, CEI (bom ≥80–85%), % recuperado por faixa de aging, promessa cumprida, custo por R$ recuperado.
9. **B2B ≠ B2C**: a alavanca principal é o **bloqueio de pedido**, não a negativação; a causa do atraso costuma ser disputa/processo de contas a pagar do cliente; voz por IA só tem evidência em B2C de massa → fora do escopo.

## 4. Tabela de gaps

| # | Prática | Estado | Persona | Evidência | Nota |
|---|---|---|---|---|---|
| 1 | Verdade do "pago" em ≤1 dia (baixa/conciliação automática) | 🔴 gap | staff | `banco-extrato-importar` é upload manual; baixa Omie manual, p90 7 d | **bloqueador** de toda mensagem automática |
| 2 | Disparo automático (e-mail/WhatsApp) server-side | 🔴 gap | staff→cliente | grep `cobranca` em `supabase/functions` e `cron.schedule` = 0 | régua só monta texto |
| 3 | Link do boleto / linha digitável / Pix na mensagem | 🔴 gap | cliente | grep `ObterBoleto|cLinkBoleto|pix_copia` = 0 | `fin_contas_receber` sem coluna de boleto |
| 4 | Portal do cliente (títulos, 2ª via, contestar, prometer) | 🔴 gap | cliente | rotas de cliente `src/App.tsx:214-248` sem financeiro | |
| 5 | Agente de inbox (classifica resposta → registra caso) | 🔴 gap | staff | `whatsapp-inbound` existe, sem ligação com cobrança | |
| 6 | Acordo/parcelamento formal | 🔴 gap | staff/cliente | só estado `negociado` (`cobranca-helpers.ts:7`) | |
| 7 | Negativação Serasa + retirada automática | 🔴 gap | staff | grep `serasa|negativa` = 0 | |
| 8 | Protesto (IEPTB/CRA) + carta de anuência | 🔴 gap | staff | grep `protest` = 0 | |
| 9 | Higiene de contato (bounce, opt-out, blocklist, contato financeiro) | 🔴 gap | staff | `customer_contacts` sem papel "financeiro"/bounce | |
| 10 | Réguas por segmento (risco, valor, grupo) | 🟡 parcial | staff | marcos fixos no SQL `20261101120000_…:55-57` | |
| 11 | Promessa/disputa que pausa a régua | 🟡 parcial | staff | objetos existem (`cobranca_promessa`, estado `disputa`) mas não há régua automática para pausar | |
| 12 | Bloqueio de crédito integrado à régua (aviso antes de travar) | 🟡 parcial | staff | gate 60 d existe; cliente não é avisado antes | |
| 13 | Métricas CEI/ADD/promessa cumprida + resumo diário | 🟡 parcial | staff | aging/PMR existem; CEI/ADD não | |
| 14 | Cobrança por voz | 🟡 parcial | staff | discador piloto sem vínculo com caso | click-to-call basta; robocall fora |
| 15 | Fila com estado, dona, coorte, evento | 🟢 tem | staff | §1 | base do motor |
| 16 | Gate de pedido para inadimplente | 🟢 tem | staff | `gate-credito.ts:66` | |

## 5. Arquitetura proposta

```
 Omie CR (2×/dia) ─┐                    ┌─> e-mail (Gmail API, já existe)
 Banco webhook ────┼─> verdade do PAGO ─┤
 (Pix/bolecode)    │   (fato por título │   MOTOR DE RÉGUA (cron server-side)
 Extrato/CNAB ─────┘    com confiança)  └─> decide por CONTA (cliente×credor):
                                              estado do caso + pausas + segmento
                                              → plano de ação do dia (ledger)
                                              → envio idempotente (1 escritor)
 whatsapp-inbound ──> AGENTE DE INBOX ──> cobranca_caso_registrar (writer único)
 e-mail resposta      (Claude, tool-use,     promessa / disputa / já-paguei
                       modo sugere→executa)
 Portal do cliente <── link mágico na mensagem (títulos, 2ª via, Pix, contestar, prometer)
 Escalada: aviso de crédito → negativação → protesto  (sempre com aprovação humana 1-clique)
 Humano: só a FILA DE EXCEÇÃO (disputa, sem contato válido, agente sem confiança, escalada)
```

**Invariantes (money-path):**
- **Nenhum envio sem "pago" fresco:** título só entra no plano se a verdade do pago foi atualizada há ≤ N horas **e** não há liquidação candidata (Pix/extrato) sem baixa. Ausente ≠ não-pago → **não envia** (fail-closed).
- **Ledger antes do envio** (reivindicação atômica, chave `conta×marco×dia`), como em `whatsapp_status_pedido`. Reprocessar nunca duplica mensagem.
- **Kill-switch por empresa** + **modo sombra** (gera o plano, não envia) por padrão; liga por empresa só com evidência do sombra.
- **1 escritor por slug** (motor escreve só `cobranca_envio`; caso continua via `cobranca_caso_registrar`).
- **Template WhatsApp categoria utility**, texto neutro, sem promoção (senão vira marketing ~10× mais caro); opt-out respeitado; nunca enviar a contato que não seja do cliente (vexatório/LGPD).
- **3 CNPJs = 3 credores**: remetente, conta bancária, convênio de bureau/protesto por empresa.
- **Sensor nasce com a superfície** (regra "fase sem sinal"): cada fase mede uso com denominador no ledger.

## 6. Programa em fases-PR (ordem revisada após o Codex, §9)

**Princípio:** o MVP é *trabalho humano eliminado com zero cobrança indevida*. Começa pequeno, por e-mail, 1 CNPJ, e só cresce com sinal medido.

### Fase 0 — Verdade do "pago" (bloqueador · NÃO construir motor novo)
A Fase 0 **já tem programa próprio**: `docs/superpowers/specs/2026-11-20-integracao-bancaria-itau-design.md` (extrato F1 já no ar, conciliação F2 com estados `ja_registrado`/`baixa_proposta`). A cobrança **consome** esse programa; não cria um 2º conciliador.
- ⏳ **0.1 — Ativar no Omie a API nativa Itaú (Bolecode)** para títulos novos (carteira 109 + chave Pix por CNPJ) e **retorno CNAB** para o legado. Recomendação do próprio comunicado Omie de 30/06. 🧑 founder/financeiro no Omie — **sem código**. Medir latência real da baixa nos 3 CNPJs.
- ⏳ **0.2 — Conferir os alertas pré-vencimento nativos do Omie** (já existem 2) antes de construir: se servirem, ligá-los; se não, desligar para não haver 2 motores disparando.
- ⏳ **0.3 — Predicado `cobranca_pago_fresco(titulo)`** (SQL, leitura): verdadeiro só se a baixa/extrato foi atualizada há ≤ N h **e** não há liquidação candidata sem baixa (F2 do programa Itaú). Ausente → falso (fail-closed). 🟥 prove-sql + Codex. 🟣.
- ❌ **O app NÃO escreve baixa no Omie no MVP** (evita 2 conciliadores; escrita futura fica no programa bancário).

### Fase 1 — Pré-requisitos em paralelo à Fase 0 (sem envio)
- ⏳ **1.1 — Contato financeiro verificado** por cliente × credor (papel "financeiro" em `customer_contacts`, bounce/opt-out/blocklist). **Sem fallback automático ao Omie** — hoje a régua pega o perfil mais recente (`20261211100000_cobranca_operador.sql:358-361`). Sem contato verificado → exceção ao vendedor (ver 1.3). 🟣 · 🖱️.
- ⏳ **1.2 — Régua em sombra** (`cobranca_plano` = ledger): cron gera o plano do dia (D−3, D+7 no início) **sem enviar**; 1 comunicação por cliente × credor × dia, entre canais; reivindicação atômica; timeout pós-envio = indeterminado, sem retry automático (molde `email-crs-ajuste-lote/index.ts:6-8`). 🟥 prove-sql. 🟣 · 💬.
- ⏳ **1.3 — Exceção entregue ao responsável** (sem tela nova de revisão): sem contato válido, silêncio prolongado ou disputa → push/e-mail à vendedora dona da carteira (próxima visita/pedido) ou ao operador de cobrança. Writer com entrada restrita por ator (o writer atual exige staff autenticado, `20261031210000_cobranca_fila.sql:407-410`).
- ⏳ **1.4 — Conferência documental antes de cobrar**: divergência pedido × NF × entrega × devolução vira exceção ao responsável, não cobrança.

### Fase 2 — MVP de envio (1º CNPJ com pago fresco comprovado)
- ⏳ **2.1 — E-mail consolidado D−3** (Gmail API existente): extrato da conta (todos os títulos do credor), 2ª via funcional (link/linha digitável do Bolecode), **revalidação do pago fresco imediatamente antes do disparo**, kill-switch por empresa. 💬 edge · 🖱️.
- ⏳ **2.2 — Pausa automática por qualquer resposta** (resposta ao e-mail → caso `contatado` + exceção ao humano até classificada).
- ⏳ **2.3 — Medição com grupo de controle**: % pago até D0 e D+7 vs. controle, cobranças indevidas (meta: 0), minutos humanos por cliente. Sensor no ledger desde o 1º envio.
- ⏳ **2.4 — D+7 e D+15** só depois do sinal de 2.3; D0 só com ganho incremental provado.

### Fase 3 — Expansão por sinal
- ⏳ **3.1 — Demais CNPJs** conforme cobertura bancária comprovada.
- ⏳ **3.2 — Lembrete antes do fechamento do financeiro do cliente** (descobrir o dia de corte de contas a pagar de cada cliente e antecipar o aviso).
- ⏳ **3.3 — Pacote de pagamento**: NF + pedido + comprovante de entrega + CSV importável pelo contas a pagar do cliente.
- ⏳ **3.4 — Respostas frequentes sem humano (agente de inbox em modo SUGERE)**: 2ª via, promessa com data, "já paguei" + comprovante lido por visão (casa com liquidação; agendamento ≠ pagamento). Promoção a EXECUTA por classe com acurácia medida; disputa sempre humano.
- ⏳ **3.5 — Aviso de suspensão de crédito** antes do gate de 60 d (`gate-credito.ts:66`).

### Fase 4 — Só se o sinal pedir (adiado de propósito)
- ⏸️ WhatsApp de cobrança — bloqueado até validação formal com BSP/Meta (política lista "cobrança de dívidas" como restrita; consentimento atual só aceita `status_pedido`, `20261211140000_whatsapp_status_pedido.sql:98`).
- ⏸️ Portal do cliente completo; acordo/parcelamento automático.
- ⏸️ Negativação Serasa e protesto IEPTB (aprovação individual, lastro, sem disputa, reconferência bancária; auditar também o protesto automático do Itaú configurável pelo Omie).
- ⏸️ Réguas por segmento, propensão preditiva, CEI/ADD.
- ❌ Cobrança automática da dívida >180 d (31 clientes, R$ 89 mil só antigos — `20261211100100_…:5-8`): fica com humano/jurídico.

## 7. Fora do escopo (por evidência)
- Voz por IA / robocall (só evidência B2C de massa; LGPD/telefonia piloto).
- WhatsApp não-oficial (risco de banimento do número).
- Terceirização para assessoria (decisão comercial, não de sistema).
- Pix Automático (facultativo ao banco do pagador PJ; não serve à venda faturada avulsa).

## 8. Decisões que são do founder
1. **Ativar a API nativa Omie↔Itaú (Bolecode, carteira 109 + chave Pix) nos 3 CNPJs** — ação no Omie/banco, fora do código.
2. **App escrevendo baixa no Omie:** recomendação é NÃO no MVP.
3. **Tom e marcos da régua** padrão; régua diferente por segmento (carteira de vendedora vs. financeiro).
4. **Quem recebe a exceção** (operador de cobrança — hoje 0 cadastrados).
5. **Negativação/protesto**: entram no programa? Contratos Serasa/IEPTB por CNPJ.
6. Validações externas: BSP/Meta (política de cobrança), IEPTB-SC (custas na desistência), Serasa (preço/comunicado PJ), advogado (CDC a PJ pequena, Súmula 548, LGPD).

## 9. Parecer do Codex (gpt-6.3-astra, reasoning max, 2026-12-12)
**Veredito:** aprova o objetivo, muda a ordem — maior ganho vem de automatizar a baixa e prevenir o atraso antes de um motor sofisticado. Integrado na §6:
- **Fase 0 = API nativa Omie↔Itaú (Bolecode) + retorno CNAB**, não conciliador próprio; o app não escreve baixa no MVP; extrato serve para detectar candidato, não para autorizar envio (importador rejeita CNAB240, `banco-extrato-importar/processar.ts:145-147`).
- **Pré-vencimento também depende do pago fresco**: cliente paga antes (`20261101120000_fin_ciclo_coorte_maturacao.sql:44-45`) e o p95 da baixa chega a 16 d (`cobranca-helpers.ts:104-107`). Sombra pode começar já; envio real não.
- **Riscos → invariantes:** revalidar o pago no instante do envio; 1 comunicação/cliente×credor×dia; contato financeiro verificado sem fallback; WhatsApp desligado até validação; zero baixa indevida (mesmo valor, comprovante falso, parcial, webhook repetido); protesto com aprovação individual.
- **P0:** agente e portal não podem chamar o writer atual (exige staff) → entrada restrita por ator.
- **Ideias novas:** dia de fechamento do financeiro do cliente; pacote de pagamento; conferência documental antes de cobrar; vendedora como canal de exceção; comprovante lido por visão; Pix agrupado (adiado).
- **Cortar do 1º ciclo:** portal completo, agente autônomo, segmentação, WhatsApp, Serasa, protesto, parcelamento, propensão, CEI/ADD, tela de revisão diária, dívida >180 d.
- **MVP que o Codex financiaria:** baixa bancária automática + contato financeiro verificado + e-mail consolidado D−3/D+7 + 2ª via + pausa por resposta + exceção ao responsável. Indicador: trabalho humano eliminado com zero cobrança indevida.

## 10. Fontes
Apps: store.omie.com.br/apps/{ok-negativacao-protesto, regua-de-cobranca, irecebi}; irecebi.com; delend.com.br; ajuda.omie.com.br (negativação nativa, Bolecode Omie.Cash). Estado da arte: docs Upflow (agents, pausa), Sidetrade Aimie, HighRadius, Versapay (CEI, portal), NetSuite (pausa de dunning), Dynamics 365 (credit hold), IN BCB 213/2021 e 533/2024 (Pix cobv), FAQ BCB Pix Automático, Lei 9.492/97 art. 11-A, Prov. CNJ 86/2019 e 186/2024, Súmulas STJ 359/404/548, Tema 1.315, Lei 14.905/2024, política WhatsApp Business e pricing Meta, preços Asaas.
