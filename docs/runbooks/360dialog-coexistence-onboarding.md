# Runbook — Ativar o WhatsApp da empresa na automação (360dialog · modo Coexistência)

> **Objetivo:** conectar o WhatsApp Business do fixo **(37) 3222-1035** à automação (Cloud API via 360dialog) **sem parar o atendimento manual** que já roda no celular. Modo: **Coexistência** (o número funciona no app E na API ao mesmo tempo).
>
> **Status (2026-12-11):** o código do canal já está pronto e em produção: templates, envio, funil e proposta 1-toque com recotação Omie (PR-1 a PR-4 do programa, ver `docs/historico/programa-canal-whatsapp.md`). Os 2 templates estão cadastrados no banco, mas **desligados** (`ativo = false`), e nenhuma mensagem saiu ainda. **O que falta é só este runbook:** ativar o número + aprovar os templates. Travado em 2026-06-16 no erro #2655094 (ver "Problemas que já aconteceram").
>
> **Legenda:** ✅ confirmado na doc da 360dialog · ⚠️ confirmar na hora (a doc detalhada não abriu na pesquisa; valido depois).

---

## 0. Antes de começar — tenha em mãos

- [ ] O **celular** com o WhatsApp Business do (37) 3222-1035, **atualizado** (última versão) e com câmera. ✅
- [ ] Dados da empresa: **razão social, CNPJ, endereço, site**. ✅ (a Meta exige isso no cadastro)
- [ ] Um **cartão** — a 360dialog é paga (plano mensal). ✅
- [ ] Acesso ao **Meta/Facebook Business Manager** da empresa (a "conta empresarial" da Meta/Facebook). Se não tiver, cria no Passo 2. ✅
- ✅ **Já cumprido:** o número usa o WhatsApp Business há mais de 7 dias (requisito da coexistência).

> ⚠️ **Não desinstale o WhatsApp Business do celular em nenhum momento.** A coexistência depende dele continuar ativo (abrir ≥1× a cada 13 dias).

---

## 1. Criar a conta na 360dialog — ✅ JÁ FEITO
A empresa **já tem conta na 360dialog** (confirmado 2026-06-16). Pular direto pro Passo 2 — **adicionar o número** (provavelmente "Add WhatsApp number" / "Add number" no painel).

## 2. Conectar/criar o Meta Business Manager
Durante o cadastro vai abrir uma janela da **Meta (Facebook)**:
1. **Conecte um Business Manager existente** ou **crie um novo** pra Colacor. ✅
2. ⚠️ **ESCOLHA COM CUIDADO — não dá pra trocar depois** que o número é registrado. Use o Business Manager **da própria empresa** (dona do número). ✅
3. Preencha o **Business Info**: razão social, endereço, site e telefone. ✅

## 3. Conectar o número em modo Coexistência
1. No fluxo, escolha **vincular o número que já está no WhatsApp Business app** (coexistência), não "número novo". ✅
2. Vai aparecer um **QR code na tela do computador**. ✅
3. No **celular**: WhatsApp Business → **Configurações → Aparelhos conectados → Conectar aparelho** → **escaneie o QR** (igualzinho ao WhatsApp Web). ✅
4. Valide o **código (OTP)** se pedir. ✅
5. ⚠️ Se em algum momento pedir **PIN de verificação em duas etapas** do app, tenha-o à mão (ou desative temporariamente em Configurações → Conta → Verificação em duas etapas).
6. ⚠️ Se (e só se) pedir verificação por **ligação** no fixo: desligue a URA/atendimento eletrônico durante a chamada, pra conseguir ouvir o código. (No fluxo de coexistência o QR costuma substituir isso — confirmar na hora.)

## 4. Sincronização
- Aceite **sincronizar contatos e histórico** (recomendado — leva alguns minutos, depende do tamanho do histórico). ✅
- O **atendimento no celular continua normal** o tempo todo. ✅

## 5. Pegar a chave + submeter os templates
1. No painel da 360dialog, copie a **API Key** (vira o secret `D360_API_KEY`) e a **base URL** (`D360_BASE_URL`).
2. Submeta os **2 templates** para aprovação da Meta, com o nome **exatamente** igual ao do banco. O texto de referência é o abaixo; dá para ajustar a redação, desde que os 3 campos `{{1}}`, `{{2}}` e `{{3}}` continuem.
   - `colacor_proposta_recompra`, categoria **Marketing**, idioma pt_BR: *"Olá, {{1}}! Preparamos sua reposição para a entrega de {{2}} na sua região: {{3}}. Quer que a gente já separe? Responda SIM ou fale com sua vendedora. Para não receber mais, responda PARAR."*
   - `colacor_status_pedido`, categoria **Utility**, idioma pt_BR: *"Olá, {{1}}! Atualização do seu pedido {{2}}: {{3}}."*
   - ⚠️ A Meta leva de minutos a ~1 dia para aprovar. Se mudar a redação, me avise para eu alinhar o `corpo_referencia` no banco.

## 6. Ligar (quando aprovado)
- [ ] Setar `D360_API_KEY` e `D360_BASE_URL` nos **secrets do Lovable** (as edges `whatsapp-send-template` e `whatsapp-send` leem esses nomes).
- [ ] No SQL Editor do Lovable, para cada template aprovado: `UPDATE public.whatsapp_templates SET ativo = true WHERE nome = '<nome>';`
- [ ] Me avisar. Eu confiro tudo no banco (só leitura), mando a 1ª proposta de teste **para o seu próprio número** pela tela `/rota/propostas` e aí ligamos para clientes.
- O disparo automático na véspera da rota (PR-6) e o aviso de status do pedido (PR-5) são código à parte e não bloqueiam o envio manual 1-toque.

---

## Pontos de atenção (resumo)
- ✅ O atendimento de hoje **não para** (é o ponto da coexistência).
- ✅ Abrir o WhatsApp Business no celular **≥1× a cada 13 dias** (senão inativa).
- ✅ Nesse modo: **sem selo azul** e a **foto de perfil trava** depois de ativar.
- ⚠️ O **Business Manager escolhido é definitivo** — não erre a conta.

## 🔧 Problemas que já aconteceram

### Erro #2655094 — "Desconecte a Plataforma comercial para continuar" (2026-06-16)
- **Sintoma:** no fluxo da Meta (business.facebook.com) aparece o pedido para desconectar a "Plataforma comercial", mas o app do celular **não mostra nada conectado** (não existe botão para desconectar).
- **Causa (confirmada por 2 fontes):** uma **WABA "fantasma"**, ou seja, uma conta de API do WhatsApp esquecida no backend da Meta, que sobrou de alguma integração anterior do número (chatbot, CRM, outro BSP). O app não mostra essa conta, mas a Meta continua bloqueando o número por causa dela.
- **Como resolver (em ordem):**
  1. Se o número já passou por **RD Station, chatbot ou outro provedor de WhatsApp**, desconecte lá (no painel da ferramenta ou no Business Manager → Contas do WhatsApp). Resolve na hora.
  2. Se não souber de onde vem: abra um **ticket no suporte da 360dialog** pedindo que removam a WABA órfã ligada ao número **sem cooldown**. Texto sugerido (em inglês):
     > *Onboarding the number +55 37 3222-1035 in Coexistence mode fails with error #2655094 ("disconnect the business platform"). The WhatsApp Business app shows no connected platform, so we believe there is an orphaned/inactive WABA still linked to this number on Meta's side. Could you help remove/release it without a cooldown period so we can finish the Coexistence onboarding?*
  3. Confira se o WhatsApp Business do celular está na versão **≥ 2.24.17**.
- ❌ **NÃO** apague a conta nem reinstale o WhatsApp Business para "limpar". Isso pode disparar um **cooldown de 1–2 meses** e ainda perder o histórico.

## Fontes
- [360dialog — Coexistence (visão geral)](https://docs.360dialog.com/docs/resources/phone-numbers/coexistence)
- [360dialog — Coexistence Onboarding](https://docs.360dialog.com/docs/waba-management/the-360-client-hub/embedded-signup/whatsapp-coexistence/coexistence-onboarding)
- [360dialog — Embedded Signup](https://docs.360dialog.com/docs/hub/embedded-signup)
