# Giro de corante (WP) — Fase 2: o motor compra pelo consumo dosado

> **Status:** **aprovado pelo founder no chat em 2026-12-05** ("Aprovo, pode seguir"), depois da revisão do Codex (§15:
> devolvido com 3 P0 + 14 P1 + 2 P2, todos incorporados).
> **Domínio:** money-path inteiro (motor de compra × tintométrico). Ler antes: o spec da Fase 1
> (`2026-10-27-giro-corante-reposicao-design.md`, §5, §11 e §11.1), `docs/historico/giro-corante-fase1.md`,
> `docs/agent/reposicao.md`, `docs/agent/money-path.md`, `docs/agent/tintometrico.md`, `docs/agent/database.md` §1/§4.
> **Marcação:** _(founder)_ = decidido pelo Lucas · _(revisão 05/12)_ = convergência Fable + Codex de 05/12, aceita pelo
> founder no briefing · _(minha)_ = decisão do autor, revisável · _(medido)_ = psql-ro em prod, 2026-12-05.

## 0. Decisão do founder que abre esta fase

> **"Resolva os dois achados e faça a fase 2"** — Lucas, 2026-12-05.

Com essa frase, o founder passou por cima de duas travas, e esta fase existe por causa disso _(founder)_:

1. **O gate de entrada do §11 do spec da Fase 1** (≥ 90 dias de cobertura desde 27/10, data mais cedo 25/01/2027, mais a
   reconciliação do critério 2 e o sinal de uso da aba).
2. **A regra do CLAUDE.md "fase N+1 exige sinal da fase N"**, que pedia ≥ 1 sinal positivo de uso da aba com denominador.

O que substitui as travas, para não comprar no escuro: a cobertura já tem 313 dias contínuos (backfill de 26/01/2026); o
critério 2 é redesenhado como sensor **contado × estimado** (§9); a política entra em **piloto por WP, desligável**, e
**todo pedido continua passando por aprovação humana** _(founder)_.

Os "dois achados" eram de operação e já têm diagnóstico (fora do escopo de código, ver §13): o pedido avulso 4955 em
`falha_envio` (item desativado no Omie) e a expiração diária do `sayerlack_rapido` (falta de clique, não falha do fluxo).

## 1. Intenção

Hoje o motor compra os 14 WP por um ponto de pedido e um máximo que saem da **venda Omie de 90 dias**. Essa venda é
disfarçada, aos solavancos e parcial (spec da Fase 1, §1). Resultado medido: só 8 dos 28 SKUs WP têm parâmetro com
demanda; o **WP69 QT tem `ponto_pedido` NULL e nunca dispara**, apesar de a máquina dosar 17 ml/dia; o WP08 e o WP87 estão
subestimados (motor 0,072 e 0,011 L/dia × dosado 0,105 e 0,048).

A Fase 2 troca as duas pontas da decisão para os WP:

- **demanda** = consumo **dosado** pela máquina (SayerSystem), não a venda Omie;
- **estoque** = estoque **total estimado** (latas fechadas + o que está na máquina), não o saldo escritural do Omie, cuja
  baixa de WP é manual, redonda e atrasada (WP01 parado em 6,11 L de 17 a 24/11 com a máquina dosando 3,4 L num dia).

Meta: **nunca faltar** e **o menor caixa parado** que entregue isso. E ficar pronto para somar uma 2ª máquina.

## 2. Objetivos, não-objetivos, anti-objetivos

**Objetivos**
1. **Contagem no balcão** (latas fechadas + altura do canister → ml) e **estoque total estimado** por WP entre contagens.
2. **Política WP no motor**: ponto de pedido e máximo em litros a partir do dosado, por grupo WP (QT+GL), em piloto na M01,
   desligável por WP, com fallback quando o feed para.
3. **Prontidão para a 2ª máquina (M02)**: identidade própria, modo "só preparações", mapa de corantes por origem, soma
   por WP e dia sobre as máquinas ativas, cobertura parcial sinalizada.
4. **Sensor contado × estimado**, que substitui o critério 2 do §11 da Fase 1.

**Não-objetivos**
- Auto-aprovação de pedido de WP. Os pedidos seguem com **aprovação humana** _(founder)_.
- Ler nível ou recarga do canister pela máquina: o conector conhece 15 tabelas e nenhuma traz nível ou recarga
  _(revisão 05/12)_. O nível entra pela contagem.
- Corrigir a baixa manual de WP no Omie, ou separar a venda externa legítima de WP da disfarçada.
- Linha ACAB10 PU (`WFO.6506.*`), outros fornecedores, outros SKUs. O motor fica **idêntico** para tudo que não é WP
  (prova por `EXCEPT ALL`, §11).
- Ligar a M02 de fato (a máquina não existe ainda). A entrega deixa a M02 **pronta** e provada em PG17.

**Anti-objetivos (fracasso mesmo "funcionando")**
- **Demanda zero porque o feed parou** (ausente ≠ zero). Feed parado projeta consumo, nunca deixa de descontar.
- **Contar a mesma lata zero ou duas vezes**: recarga reenviada, NF que já estava na loja na hora da contagem, NF
  efetivada e ainda no pendente do Omie, pedido do app recebido ainda dentro do corte de trânsito.
- **Pedido com WP aprovado sozinho** pelo tick de auto-aprovação.
- **Crédito de canister sem medida**: os 2.300 ml são capacidade, não nível.
- Mudar a sugestão de qualquer SKU não-WP.
- Política nova que salta de magnitude sem freio, ou que entra no motor sem o aceite de um master.

## 3. Fatos medidos (prod, 2026-12-05)

- **Feed:** `tint_consumo_preparacao` 3.408 preparações; `tint_consumo_corante` 9.293 linhas, 100% resolvidas, de
  26/01 a 04/12/2026; cobertura de 313 dias sem lacuna; uma origem só (`oben`/`M01`).
- **Motor** (`gerar_pedidos_sugeridos_ciclo`, última versão `20261118120000_reposicao_acaminho_relogio_do_sync.sql`;
  `20261120100000` só usa o mesmo lock): não lê demanda. Entra quem tem `sp.ponto_pedido` **e** `sp.estoque_maximo` não
  nulos na âncora QT (`sku_base`); gatilho `estoque_grupo ≤ ponto_pedido`; quantidade
  `ceil((estoque_maximo − estoque_efetivo) / conv)` (QT 0,81 · GL 3,24), com troca para GL se o custo por litro do GL for
  **estritamente** menor. `estoque_grupo` = Σ membros de `GREATEST(inv.saldo, sea.estoque_fisico)` + pendente Omie +
  `em_transito × conv`. Grupo WP não recebe teto de cobertura (`cap_teto_ancora` só sem grupo).
- **Parâmetros dos WP (`sku_parametros` OBEN, em L):** QT com pp/máx de 1/2 a 7/12 (WP01). **WP69 QT: pp e máx NULL.**
  **WP71 QT e WP88 QT: `habilitado_reposicao_automatica = false`** (fora do motor por decisão manual). Demanda Omie
  de 0,009 a 0,325 L/dia.
- **Aprovação humana** (Sayerlack OBEN, 180 dias): 228 pedidos aprovados, espera P50 0,01 d · P95 0,18 d; **312 nunca
  aprovados** (expiraram). Intervalo entre dias com disparo: P50 1 d · P90 3,7 d.
- **Recebimento:** `nfe_recebimentos` (99 `efetivado` desde 13/04, 3 `pendente` de 06/11 a 04/12). Itens WP trazem
  `quantidade_nfe` em **L** (0,81 por QT) e `unidade_nfe = 'L'`. `quantidade_conferida = 0` em todas as linhas
  efetivadas desde 01/10, e `quantidade_esperada` não fecha com a NF (4,05 L → 4; 8,10 L → 9): **nenhuma das duas é
  prova de recebimento**. A prova é a NF efetivada (`status = 'efetivado'`, `efetivado_at`), que é quando o app inclui a
  entrada no Omie.
- **Identidade das máquinas:** `tint_integration_settings` tem `UNIQUE(account, store_code)`, um `sync_token` por linha
  e `integration_mode` (`csv_only | shadow_mode | automatic_primary`). A edge (`tint-sync-agent/index.ts:158-163`) busca
  por `store_code` com `.single()`, sem `account`. `/preparations` recusa modo ≠ `automatic_primary` (`index.ts:689`);
  nesse modo o snapshot de catálogo de uma 2ª máquina pode desativar fórmulas da conta (`20261103222838`).
- **Pontos que assumem uma máquina:** `lojas.n = 1` e `account = 'oben'` / `empresa = 'OBEN'` literais em
  `tint_corante_giro_em` e `tint_corante_consumo_diario_em` (`20261028100100:30-33, 78-82, 204, 214`); a ponte
  `UNIQUE(account, id_corante_sayersystem)` supõe os mesmos ids locais em todas as máquinas.
- **Cobertura no instante:** `tint_consumo_cobertura_em(p_agora)` devolve `ilha_ate timestamptz` (fronteira contínua
  promovida), além dos dias cobertos.

## 4. Modelo de estoque: total estimado

### 4.1 Invariante e a conta _(founder; invariante após o P0 do Codex)_

Para comprar, basta o **total** de cada WP no depósito (latas lacradas + sobra de lata aberta + líquido nos canisters).
A recarga é **transferência interna** e não muda o total.

**Invariante de conservação (o que toda prova testa):** cada litro de WP que a Oben comprou está, a cada instante, em
**exatamente um** destes lugares: **(a)** ainda a caminho; **(b)** incorporado ao físico depois da última contagem;
**(c)** dentro da última contagem; **(d)** dosado. Nunca em dois, nunca em nenhum.

```
posição(WP, t) = total(WP, t) + a_caminho_wp(WP, t)
total(WP, t)   = contado(c) + entradas(c, t] − dosado(c, t] − projetado(c, t]
```

- `c` = a última contagem válida do WP; `contado` = lacrado (QT × 810 + GL × 3.240 ml) + sobra + líquido **bruto** de
  cada canister (§4.2).
- `entradas(c, t]` e `a_caminho_wp` saem do **livro de entradas WP** (§4.3), nunca de duas fontes somadas por fora.
- `dosado(c, t]` = Σ `qtd_ml` das preparações `valida` resolvidas para o WP, por origem, **só nos trechos de `(c, t]`
  que aquela origem cobriu** (intervalos completos de extração, não só a fronteira `ilha_ate`).
- `projetado(c, t]` = para cada origem esperada no depósito, `d_origem × duração do complemento` dos trechos cobertos
  dentro de `(c, t]`: inclui **lacunas internas** e atrasos menores que 4 dias, não só o trecho depois da fronteira
  (P0 do Codex: cobertura 1–4 e 7–10 com fronteira no dia 10 escondia os dias 5–6). Quando o lote atrasado chega e é
  promovido, a dose real substitui a projeção daquele trecho. `d_origem` = média diária da origem nos últimos 90 dias
  cobertos, calculada pelo próprio estimador (§10 trata origem sem histórico). **É isto que impede a demanda de cair a
  zero quando o feed para.**

### 4.2 Três saldos em volume bruto e o volume morto contado uma vez

Com as recargas registradas (§6), o estimador mantém **três** saldos em ml bruto, que somam o total:

```
lacrado(t) = lacrado_contado + entradas − Σ latas abertas × volume da lata
sobra(t)   = sobra_contada + Σ (volume da lata aberta − ml despejados) − Σ ml despejados a partir da sobra
canister(t, máquina) = canister_contado + Σ ml despejados na máquina − dosado − projetado
```

- O **volume morto** (o que a bomba não puxa) é descontado **uma vez**, por canister, só na hora de calcular o
  **disponível** para o motor: `indisponível(máquina) = min(volume_morto, max(canister, 0))`;
  `total_útil = total − Σ indisponível`. A contagem guarda o líquido **bruto** (corrige a dupla subtração do §4.1 antigo).
- Recarga não registrada não quebra a compra (o total não depende dela); só deixa `canister` negativo e `lacrado`
  alto, e a tela marca a **divisão** como estimada ("recarga não registrada"). O motor lê só `total_útil`.

### 4.3 Livro de entradas WP: a caminho e recebido na mesma fonte _(P0 do Codex; regra de casamento emendada no PR do estimador)_

O motor de hoje soma o pendente do Omie (`sea.estoque_pendente_entrada`, POs elegíveis no retrato do
`omie-sync-estoque`) e os pedidos do app em trânsito (`em_transito`, inclusive `concluido_recebido` dentro do corte de 7
dias). Somar a isso um "recebido" por NF conta a mesma lata 0× ou 2× (contraexemplos do Codex: NF avulsa efetivada depois
do último sync = 0 L; pedido do app `concluido_recebido` ainda no corte + NF efetivada = 6,48 L por 3,24 L; desconto de
uma NF sem PO consumindo outro pedido a caminho). Por isso, **para os grupos WP com política**, a posição não usa
`estoque_pendente_entrada` nem `em_transito` crus. Usa um livro próprio.

**Emenda de 05/12 (PR do estimador) _(minha, medida)_.** O desenho aprovado pedia vínculo NF-item ↔ pedido-item
"comprovado". Medido em prod, **esse vínculo não existe**: `nfe_recebimentos`/`nfe_recebimento_itens` não têm coluna de
pedido, o `xml_completo` das NFs de WP é NULL e o único elo (`purchase_orders_tracking`) é de cabeçalho e erra o WP (o PO
1292, WP01 × 10, aponta para a NF 000956681, que não tem WP01; as 10 latas vieram na NF 000956019). Exigir vínculo deixaria
todo WP em `desconhecido` para sempre. Em troca, **casar por WP, em ordem (FIFO), com litros fungíveis**: as 5 linhas de NF
de WP que passaram pelo app desde outubro casam exatamente com os 5 pedidos (WP07 1 QT, WP01 5 e 10 QT, WP02 3 QT, WP08
3 QT). A conta, por WP, dentro de um horizonte `H`:

**2ª emenda de 05/12 (revisão adversarial do Codex sobre o PR do estimador, antes de aplicar).** O `max(pedido, nf)` da
1ª emenda fechava a algebra com a lata contada 2×: uma NF avulsa ANTERIOR a um pedido consumia esse pedido, e a lata
dele, contada no balcão sem NF, não podia ser confirmada; quando a NF dele chegava, entrava de novo (P0-1). O livro
passou a ser um **replay cronológico** por WP. Os eventos entram em ordem de tempo e, no empate, primeiro o pedido,
depois a contagem, depois a NF; os dois desempates puxam para o lado seguro:

```
pedido   (app: mesmos status do em_transito do motor, sem o corte de 7 dias, qtde_final × litros da embalagem;
          PO do Omie fora do app: aberto no ÚLTIMO retrato completo, quantidade = contribuição daquele retrato × 1000,
          já em litros pela regra de origem do sync; envio = 1ª vez que o item contou)
         → entra na fila ABERTO
contagem → o "chegou" que sobrou para pedido sem NF (chegou_pedido) CONFIRMA a fila aberta mais antiga (bolsão);
           sem pedido aberto vira ÓRFÃO (pedido fora do horizonte, cancelado depois)
NF       → 1. a parte vista numa contagem enquanto pendente é CONFIRMADA
           2. o resto é primeiro a nota de latas já confirmadas sem NF: ABSORVIDA (bolsão, depois órfão)
           3. o que sobra casa com pedido ABERTO enviado ANTES da NF, em ordem; o que não casa é AVULSA
           4. a avulsa EMITIDA antes de uma contagem do WP e conhecida depois dela é ABSORVIDA (ambígua)
           5. o resto entra pelo efetivado_em ≤ t, ou segue PENDENTE (a caminho)
incorporado = Σ confirmado + Σ chegou_pedido + Σ efetivado      (não depende do conjunto de pedidos)
vencido     = aberto de pedido enviado há mais de 30 dias
a_caminho_wp(t) = Σ pendente + aberto − vencido
entradas(c, t]  = incorporado(t) − incorporado(c)        (no mesmo horizonte H)
```

- **Identidade:** `pedido + avulsa + órfão = incorporado + a_caminho + vencido + ambígua`. Cada litro está em um lugar
  só. A prova não confia nela sozinha: os contraexemplos conferem a **posição física** (`total + a_caminho`) contra o
  valor contado à mão.
- **Os contraexemplos:**
  - A NF avulsa efetivada entra uma vez.
  - O pedido do app `concluido_recebido` com a NF efetivada conta 3,24 L, não 6,48 L.
  - A NF pendente vista na contagem, com pedido do mesmo WP enviado antes, **abate esse pedido**, porque sem vínculo
    não há como separar os dois. A NF que chega depois, emitida depois da contagem, é lata nova e entra.
  - **P0-1:** a NF avulsa anterior ao pedido não o consome. A lata do pedido é confirmada na contagem, e a NF dela é
    absorvida.
  - **P0-2:** o pedido vencido continua **confirmável** na contagem, porque a lata pode estar na loja e a nota chegar
    depois. A resposta é obrigatória quando há a caminho **ou** vencido.
  - **Ambígua:** a NF A, alheia, chega com o pedido P aberto e o abate. A lata de P chega sem NF e é contada sem que a
    tela possa perguntar, porque não há nada a caminho. A NF-e sai **antes** do transporte, então a lata presente na
    contagem tem nota emitida antes dela. Por isso a avulsa emitida antes de uma contagem e registrada depois é
    absorvida. Se eram latas novas em trânsito, a posição fica baixa até a próxima contagem. Alerta
    `nf_absorvida_pela_contagem`.
- **O erro que sobra vai para o lado seguro.** Se a lata confirmada era de outro pedido, ou se uma NF absorvida era
  lata nova, a posição fica **baixa**. O motor então compra antes da hora, gastando caixa, e não deixa faltar corante.
  O sensor do §9 mede esse desvio.
- **Prazo de 30 dias:** o pedido sem NF nem confirmação sai do a caminho depois de 30 dias. Isso também é lado seguro,
  e gera o alerta `pedido_sem_nf`. O maior prazo medido de envio até recebimento foi 22 dias (PO 1337).
- **Horizonte:** `H = max(01/10/2026, min(c, t − 30 d) − 30 d)`, porque as NFs de WP só passam pelo app desde outubro.
  O pedido de antes de `H` cuja NF chega depois conta como NF avulsa, que é a entrada correta. Quando o horizonte
  exclui um pedido já confirmado, a confirmação fica como **órfão**: segue incorporada (o físico não muda) e absorve a
  nota que chegar. Antes, esse caso dava `desconhecido`.
- **PO do Omie que some do retrato** (recebido ou cancelado lá): a NF que casou com ele vira avulsa. Só a absorção
  ambígua pode mudar a conta, e só para baixo.
- **Recebimento divergente (P0-4).** Medido em 05/12: os 443 itens de NF efetivada em prod, os 5 de WP inclusive, têm
  `status_item = 'pendente'` e `quantidade_conferida = 0`. A efetivação chega pela reconciliação com o Omie, sem
  conferência local, e a quantidade recebida no Omie não fica gravada. Por isso:
  - item com `status_item = 'divergencia'` ou `observacao_divergencia` vira litros desconhecidos (`desconhecido`,
    motivo `nf_recebida_diverge`);
  - item `conferido` com quantidade diferente da faturada, nem em litros nem em latas, também vira desconhecido;
  - sem conferência local, vale a faturada.
- **Limite conhecido (P0-4):** uma entrega menor que a nota, efetivada só no Omie, deixa a posição alta pela diferença
  até a próxima contagem, que a zera. O app não tem esse dado; o sensor do §9 o mede.
- Uma NF com unidade ≠ L deixa o WP em `desconhecido` (§4.5).

Achado do levantamento, fora do escopo daqui: o PO 1337 (WP08 × 3) foi entregue na NF 000961540, efetivada em 01/12, mas
continua aberto no Omie (etapa 15). Passados os 7 dias do `dedup_app`, o motor de hoje conta essas latas no físico e no
pendente ao mesmo tempo. O livro acima não lê esse retrato.

### 4.4 Chegada vista na contagem _(P1 do Codex; emendada para o casamento por WP)_

A contagem vê tudo o que está fisicamente na loja, inclusive latas cuja NF ainda está `pendente`, ou que nem passou pelo
app. Ao registrar a contagem, a tela mostra **por WP** o que está a caminho naquele instante (os pedidos e as NFs
pendentes, em litros) e pergunta **quantas latas QT e GL desse a caminho já estão na loja e foram contadas**. A resposta
é obrigatória quando o WP tem a caminho ou pedido vencido, e a RPC recusa um valor maior que os dois somados. A RPC aloca
a resposta primeiro às NFs pendentes, em ordem (`tint_contagem_entrada_vista`), e o resto vira pedido sem NF
(`chegou_pedido_ml`). Tudo vale no instante físico da contagem, inclusive na contagem offline, pelo `contado_em` do
aparelho, que precisa vir com fuso. A NF que chegar depois de uma confirmação sem NF é absorvida e não conta outra vez
(§4.3).

As contagens da empresa são **serializadas** (`pg_advisory_xact_lock`), então duas sessões não leem o mesmo a caminho
antes do commit. A alocação respeita **todas** as contagens já gravadas, inclusive as de instante posterior: na
sincronização offline fora de ordem, a contagem anterior é aceita, mas não confirma de novo a lata que a posterior já
confirmou. Isso não gera recusa, porque a lata é a mesma.

### 4.5 Estado da estimativa por WP (precedência de cima para baixo)

| # | Estado | Quando | O que o motor faz (§8) |
|---|---|---|---|
| 1 | `sem_politica` | WP sem versão válida e aceita (§7.4) | motor de hoje |
| 2 | `sem_contagem` | WP sem contagem | motor de hoje, e o WP aparece na fila de conferência **mesmo sem sugestão** |
| 3 | `desconhecido` | unidade de NF ≠ L, leitura de canister fora da tabela, livro com parcela ambígua aberta no WP | política sobre o **provisório** (`fisico_grupo` do Omie + `a_caminho_wp`, uma vez), marcado, na fila de conferência |
| 4 | `negativo` | `total_útil` < −tolerância do §9 (falta registrar entrada, ou contagem errada) | política sobre `total_útil = 0` (compra), marcado, pede contagem |
| 5 | `vencida` | contagem > 35 dias corridos | política sobre o total útil, marcado, pede contagem |
| 6 | `projetada` | algum trecho de `(c, agora]` projetado por origem sem cobertura ≥ 4 dias | política sobre o total útil, marcado, alerta |
| 7 | `ok` | nenhum dos anteriores | política sobre o total útil |

O piloto só liga um WP que já tenha contagem (§7.5); `sem_contagem` existe para o WP que perder a contagem (ex.: tabela
do canister trocada). Em nenhum estado a demanda é zero.

## 5. Contagem no balcão

### 5.1 O que se conta, por WP _(founder: o nível sai da altura no canister)_

- **Latas lacradas:** nº de QT e nº de GL.
- **Sobra de lata aberta fora da máquina** (GL aberto que não coube no canister): em quartos de lata (0, ¼, ½, ¾ do GL;
  ¼ = 810 ml). A incerteza de ±405 ml por leitura entra na tolerância do §9.
- **Canister, por máquina:** a **altura** do líquido, lida nas marcações. A tela mostra as marcações daquele canister; a
  pessoa escolhe a mais próxima (ou digita a altura em mm, se a tabela for por mm).
- **Itens de NF de WP ainda não incorporados** (§4.4).

A contagem pode ser parcial (alguns WP). Recomendação operacional: contar os 14 a cada 14 dias e sempre depois de feed
parado ≥ 4 dias ou de WP `negativo`/`desconhecido`.

### 5.2 Tabela altura → ml, por canister _(founder mede; desenho meu)_

`tint_canister_conversao`: por (máquina, WP) — ou por **modelo** de canister, se todos forem iguais — pontos
`(altura_mm ou marcação, ml)` medidos pelo founder, `volume_morto_ml`, `vigente_desde` e versão. ml de uma leitura =
interpolação linear entre os pontos vizinhos; leitura fora da faixa medida é **recusada** (nunca extrapolada). Cada item
de contagem guarda a altura lida, a versão da tabela e o ml calculado.

**Pendência do founder:** medir dimensões, marcações e volume morto (§14). Sem a tabela, a tela recusa o canister ("tabela
de conversão do canister não cadastrada") e o WP fica `sem_contagem` (contar só latas e supor canister vazio seria supor
nível).

### 5.3 Escrita e tela

- `tint_contagem` (cabeçalho: empresa/depósito, `contado_em` do aparelho, `contado_por`, `client_uuid` UNIQUE) e
  `tint_contagem_item` (WP, máquina NULL para lacrado/sobra, quantidades, altura, versão da tabela, ml) e
  `tint_contagem_entrada_vista` (item de NF, latas vistas). RLS ligada, SELECT staff, **sem policy de escrita**.
- Escrita só pela RPC `tint_contagem_registrar(payload)`: SECURITY DEFINER, `search_path` fixo, gate de staff na
  fronteira, `REVOKE` de `PUBLIC` e `anon` (conferido por `has_function_privilege` nas duas pontas), idempotente pelo
  `client_uuid` (o reenvio devolve o **mesmo** resultado, inclusive em reenvio concorrente), faixa validada, tudo ou nada.
- Tela de balcão (rota pt-BR em reposição/tintométrico, botões `size="balcao"`), offline pela fila de mutação da PWA. O
  estimado aparece **depois** de salvar (para não ancorar a leitura). Na lente "Ver como" a escrita usa o `useAuth()`
  real. Sensor de uso no ledger (`fase-sem-sinal.md`): contagens por semana.

## 6. Recarga (transferência interna)

- `tint_recarga`: `client_uuid` UNIQUE, WP, máquina, origem (`lata_qt`, `lata_gl`, `sobra`), nº de latas, ml
  despejados, `registrada_em`, `registrada_por`. RPC `tint_recarga_registrar`, mesmo molde da contagem.
- Efeito nos saldos do §4.2: lata aberta sai do lacrado pelo volume inteiro; o que não coube vai para a sobra; o despejado
  vai para o canister. Recarga a partir da sobra: sobra − ml, canister + ml. **Total inalterado.**
- Opcional para a compra; serve à tela e ao diagnóstico. Reenvio pela fila offline conta **uma vez**.

## 7. Política WP (ponto de pedido e máximo em litros)

### 7.1 Janela de proteção _(forma decidida; números a medir no PR da política)_

`W` = `LTc` + `E`, em dias corridos. `LTc` = a regra da Fase 1 (`n + 2·⌈n/5⌉`, `n = ⌈max(LT médio, LT P95)⌉` d.u. do
SKU âncora; cadeia QT → GL → mediana dos WP). **`E` = 4 dias é só o valor da prévia** _(minha)_. O Codex mostrou que
não sustenta 99%: o P90 entre dias com disparo mede a cadência do fornecedor, não a de um WP, e o P95 de 0,18 d exclui os
312 pedidos nunca aprovados. O PR da política **mede episódios por WP**, da primeira travessia do ponto até a mercadoria
utilizável na loja, juntando sugestões regeneradas e expiradas, disparo, calendário e entrega parcial, e a janela que
entra na política sai dessa distribuição pelo replay do §7.2 (não pela soma de percentis marginais).

**Emenda do PR da política (20261205160000) — ✅ decidida (ver "Decisão" no fim do §7.2):** **`E` = 8 dias**, escolhido pelo replay do §7.2 (com
`E` = 4, o cenário com 4 dias de aprovação cai para 92,6%; com `E` = 8, mantém 98,6%). Os parâmetros ficam na
função `tint_politica_wp_regra()` (`versao_regra = 'wp-v1'`), gravados em cada versão.

### 7.2 Fórmulas e o replay que as escolhe _(meta 99% dos ciclos sem ruptura)_

Sobre a série diária do WP (soma das origens esperadas, só dias com cobertura **completa** de todas elas), no horizonte
`H` = os últimos `min(dias cobertos, 365)` dias:

- `d` = Σ ml ÷ dias cobertos.
- `pp` (ml) = `max( P99 das somas em janelas de W dias consecutivos e completos , d·W , maior dosagem única )`.
- `lote` (ml) = `max( 810 , d · R )`, com `R` escolhido pelo replay entre {7, 14, 21, 28} dias: o **menor caixa médio**
  (L e R$) que mantenha o serviço e não deixe lata passar de 365 dias.
- `máx` = `pp + lote`; ao motor vão `pp_l` e `max_l` (÷ 1.000, arredondados para cima em 0,01 L), **na unidade do
  estoque do grupo (L)**.
- **Giro zero coberto** (`d = 0` em `H` completo, como o WP88): `pp = máx = 0`, o motor não compra e a linha mostra a
  faixa "parado" da Fase 1. Transição de/para zero passa sempre pelo fusível.

**Replay (no corpo do PR da política):** simulação **cronológica** dia a dia, com a política calculada só com o passado
(sem usar a cobertura nem os itens de hoje para dias passados — a cobertura atual marca backfills concluídos depois e a
promoção substitui itens editados), decisões do motor, chegadas nas **datas reais** de LT e espera, e ruptura contada
sobre o saldo disponível no dia (um GL que chega depois do esgotamento não atende a dose de amanhã). Reporta por WP: ciclos
de reposição **reais** (não janelas sobrepostas: 313 dias com `W = 25` dão ~12 janelas disjuntas, não 289), rupturas,
caixa médio e a incerteza. A demanda recusada no balcão por falta não aparece na série; o sensor da tela de contagem passa
a perguntar "faltou algum WP desde a última contagem?" para medir isso prospectivamente.

**Emenda do replay (PR da política, `scripts/replay-politica-wp.ts`, série de `db/consultas/replay-politica-wp-serie.sql`,
psql-ro 2026-12-05) — ✅ decidida:**

- **`pp` = `max( P99_W + maior soma diária do horizonte , d·W , maior dosagem única )`** (regra `wp-v1`). O motor decide
  uma vez por dia, às 06:15, antes de a loja abrir. Com isso, um dia forte derruba o saldo abaixo do `pp` **antes** da
  decisão. O P99 puro deu 6 faltas em 67 ciclos (91,0%).
- **`R` = 7 dias**: com a regra acima, é o menor caixa que mantém o serviço.
- Resultado nos 14 WP, simulação de 26/01 a 04/12 com 60 dias de aquecimento e lote em QT:

  | cenário de prazo | `E` | ciclos | ciclos com falta | serviço | estoque médio | caixa médio |
  |---|---|---|---|---|---|---|
  | planejado (LT do SKU) | 4 | 70 | 1 | 98,6% | 26,7 L | ~R$ 4,7 mil |
  | planejado | **8** | 72 | 1 | **98,6%** | 28,8 L | ~R$ 5,0 mil |
  | aprovação em 4 dias | 4 | 68 | 5 | 92,6% | 25,2 L | ~R$ 4,4 mil |
  | aprovação em 4 dias | **8** | 72 | 1 | **98,6%** | 27,1 L | ~R$ 4,7 mil |
  | estresse (4 dias + 6 de atraso) | 8 | 71 | 5 | 93,0% | 24,2 L | ~R$ 4,2 mil |

- A meta de 99% **não fecha com 1 evento em ~72 ciclos**. O evento é o WP02, por volta do dia 213: dois picos dentro do
  mesmo prazo de entrega. Chegar a 0 falta exige `max_w` (a maior soma em W já vista), que custa mais caixa nos rápidos.
  Foi declarado e não adotado.
- **Limitação dos lentos:** nos WP42, WP71 e WP88 (≤ 2 ml/dia), uma QT dura mais que os 252 dias simulados. Por isso, a
  condição "lata ≤ 365 dias" não se fecha no horizonte. O lote mínimo é uma QT, e a política não tem como comprar menos.
  O WP71 e o WP88 seguem desabilitados no `sku_parametros` e ficam fora da política.

**Decisão (2026-12-05, delegada pelo founder ao Fable e ao Codex):** **`p99_mais_dia`, `E` = 8, `R` = 7**, uniforme
nos 14 WP.
- **Fable:** veredito independente, a partir da spec original, do simulador e do CSV, sem ver a escolha anterior.
  Chegou à mesma combinação, com confiança média.
  - Só `p99_mais_dia` sai do patamar de 85–93%. `p99` e `max_w` não passam de 97% nem com `E` = 14.
  - Em "aprovação em 4 dias", `E` = 8 é o joelho: de 6 para 8 caem 2 faltas por R$ 129; de 8 para 10, nenhuma, por
    R$ 203.
  - `R` só mexe em WP01, WP08 e WP87, e o serviço não responde a ele.
- **Codex:** não consultado; a cota estava em 89% e reabre em 10/12. **REVISÃO INDEPENDENTE PENDENTE** antes de ligar
  a chave global.
- **Meta registrada como "≥ 98% observado; 99% não verificável".** Com ~70 ciclos, nem zero falta demonstraria 99%,
  que exigiria ~300 ciclos limpos. A falta do WP02 se repete em todas as combinações (mudança de nível que o
  histórico não continha) e não se conserta com `E`.
- **O cenário que pesa é o de aprovação em 4 dias.** O de estresse serve de sensibilidade: a cauda de prazo se trata
  com alerta de pedido aberto além do LTc, não com estoque.
- **Vieses do replay** (não invertem o ranking, mas o nível absoluto é otimista e incerto):
  - prazo determinístico (a spec pedia as datas reais);
  - "P99" de janelas sobrepostas ≈ máximo;
  - partida fria com 60 dias de histórico;
  - chegada atendendo a dose do mesmo dia;
  - caixa menor quando há falta;
  - demanda recusada fora da série.
- Opção registrada e não adotada: `R` = 14 ou 28 no WP01, para reduzir o número de aprovações humanas (27 pedidos
  em 252 dias com `R` = 7). O replay não modela custo de pedido.

**Prévia com o dosado real** _(medido, psql-ro 2026-12-05; série de 26/01 a 04/12 com zeros nos dias cobertos, só
preparações `valida`, `E` = 4; LT ausente → 10 d.u.; P99 sobre janelas sobrepostas)_. **Não é a política**: o PR da
política refaz com a regra final e o replay. Os `pp`/`máx` de hoje são os de `sku_parametros` da âncora QT, comparados
com o físico Omie; os da prévia se comparam com o **total** (lacrado + sobra + canister).

| WP | LT d.u. | W | d (ml/dia) | P99 em W (ml) | d·W (ml) | maior dose (ml) | pp (L) | máx (L) | pp/máx hoje (L) |
|---|---|---|---|---|---|---|---|---|---|
| WP01 | 9 | 17 | 272,3 | 9.142 | 4.629 | 1.711 | 9,14 | 11,05 | 7 / 12 |
| WP02 | 9 | 17 | 29,9 | 1.825 | 509 | 308 | 1,82 | 2,63 | 2 / 4 |
| WP03 | 9 | 17 | 17,5 | 871 | 298 | 214 | 0,87 | 1,68 | 2 / 4 |
| WP04 | 10 | 18 | 8,9 | 455 | 160 | 100 | 0,45 | 1,26 | 1 / 2 |
| WP06 | 9 | 17 | 5,4 | 618 | 92 | 112 | 0,62 | 1,43 | 1 / 2 |
| WP07 | 9 | 17 | 12,5 | 1.179 | 213 | 791 | 1,18 | 1,99 | 1 / 2 |
| WP08 | 15 | 25 | 94,5 | 3.814 | 2.361 | 219 | 3,81 | 4,62 | 3 / 5 |
| WP12 | 10 | 18 | 14,3 | 1.466 | 258 | 500 | 1,47 | 2,28 | 2 / 4 |
| WP42 | 10 | 18 | 2,1 | 118 | 38 | 65 | 0,12 | 0,93 | 1 / 2 |
| WP53 | 9 | 17 | 3,1 | 184 | 53 | 36 | 0,18 | 0,99 | 2 / 3 |
| WP69 | 11 | 21 | 15,7 | 629 | 329 | 108 | 0,63 | 1,44 | — / — (nunca dispara) |
| WP71 | 10 | 18 | 0,7 | 75 | 13 | 42 | 0,08 | 0,89 | 1 / 2 (desabilitado) |
| WP87 | 7 | 15 | 46,6 | 1.398 | 699 | 182 | 1,40 | 2,21 | 2 / 3 |
| WP88 | 10 | 18 | 0,1 | 14 | 1 | 14 | 0,01 | 0,82 | 1 / 2 (desabilitado) |

Leitura: o P99 domina o `pp` em quase todos (no WP01, P99 ≈ 2 × d·W). Nos lentos o máximo cai para perto de 1 QT; no
WP01 e no WP08 o `pp` sobe. No WP69, 1 QT a 15,7 ml/dia dura ~52 dias: é o `R` do replay que decide se compensa.

### 7.3 Embalagem: o menor desembolso, uma embalagem por linha _(P1 do Codex)_

O motor grava **uma linha por grupo** (âncora QT ou GL escolhido). Assim, a otimização se limita a lotes de **um único
SKU**: combinação GL + QT não é considerada _(minha; declarada)_. Para os WP com política: aplicar primeiro o piso em L
(mínimo forçado manual) para obter `q`; comparar `⌈q/0,81⌉ × preço QT` com `⌈q/3,24⌉ × preço GL` usando preço **da mesma
fonte** para as duas embalagens (preço por embalagem do fornecedor; hoje o QT mantido usa CMC/histórico e o GL usa o
preço capturado, o que não é comparável); empate → QT; sem preço comparável para as duas → a regra de hoje. O preço da
embalagem escolhida vai para o item.

### 7.4 Persistência, aceite e fallback

- `tint_politica_wp`: uma linha por **versão** (empresa, WP, `calculada_em`, `valida`, motivo, `d` por origem e total,
  `W` e componentes, `R`, `pp`, `lote`, `máx`, P99, maior dose, dias cobertos, horizonte, origens consideradas, versão
  da regra, `aceita_por`/`aceita_em`). Append-only. Escritor único: `tint_politica_wp_recalcular(p_agora)` (SECURITY
  DEFINER, `REVOKE` nas duas pontas, roda sem JWT pelo cron SQL), diária depois do `omie-sync-estoque` das 09:05 UTC e
  antes do motor das 09:15 UTC, registrada em `registro-execucao`/`UltimaExecucao`.
- **Fusível de magnitude, em ml, contra a versão aplicada:** `pp` ou `máx` mudando mais de **1,5×** para cima ou para
  baixo (pega o erro de unidade de 1,95×; o 3× não pegava), ou transição de/para zero → a versão nova fica válida mas
  **não aplicada** até um master aceitar **aquela versão** (id exato, auditável). A **primeira** versão de cada WP sempre
  exige aceite: ligar o piloto (§7.5) é aceitar a versão exata mostrada na tela.
- O motor lê **a última versão aplicada** de cada WP, com id, data e origem no rastro do item.
- **Feed parado:** o recálculo grava `valida = false, motivo = 'feed_parado'`; o motor mantém a versão aplicada; a
  estimativa projeta (§4.1, estado `projetada`); o alerta sai pelo canal de alertas de reposição.

### 7.5 Ligar e desligar _(founder: piloto na M01, desligável por WP)_

- `tint_politica_wp_config` (empresa, WP, `ativo`, `versao_aceita`, `ativado_por`, `ativado_em`, motivo). Nasce com os
  14 WP desligados. **Ligar exige:** contagem do WP registrada, versão válida aceita, e o sensor do §9 já em produção.
- Desligador global: `company_config.reposicao_politica_wp_oben_ativo` (ausente = desligado).
- Desligado = o WP volta ao motor de hoje no ciclo seguinte, sem resto.

## 8. Integração no motor

Mudança dentro de `gerar_pedidos_sugeridos_ciclo`, partindo da definição **viva** de prod (pré-flight
`pg_get_functiondef`; a última a recriar vence), **e no tick de aprovação automática**:

1. **Decidir uma vez por âncora QT** (P1 do Codex: o motor decide a mesma linha em vários pontos). Uma CTE nova
   `decisao_wp`, antes de `sku_base`, devolve para cada âncora de WP com piloto ligado: `pp_ef`, `max_ef`, `posicao_ef`
   (§4.5 por estado), `fisico_ef` e `acaminho_ef` (a decomposição que soma `posicao_ef`), `estoque_fonte`, `estado`,
   `politica_wp_id`. **Todos** os pontos do motor que leem ponto, máximo, estoque, físico ou a caminho da âncora passam a
   ler `COALESCE(<efetivo>, <legado>)`: a seleção, o **gatilho do `WHERE`** (`… <= sp.ponto_pedido`, que hoje deixaria o
   WP69 de fora mesmo com a projeção trocada), a quantidade, a supressão, o teto, o rastro e o `INSERT`. O filtro
   `sp.ponto_pedido IS NOT NULL AND sp.estoque_maximo IS NOT NULL` vira "legado não nulo **ou** decisão WP presente".
2. **Preservado:** `habilitado_reposicao_automatica`, `tipo_reposicao`, fornecedor, família, ativo no Omie (**WP71 e WP88
   QT seguem fora**), mínimo forçado manual (piso em L), compra suspensa na âncora **e** no SKU final, `equiv_grupo`
   (sem ele o teto de SKU isolado e a conversão relativa ligariam — o grupo WP segue sem teto de cobertura), gate de
   mínimo de faturamento.
3. **Gate "estoque não confirmado":** continua valendo para o provisório (estado `desconhecido`, que lê o físico Omie).
   Nos estados de estimativa, o físico vem da contagem, e o trânsito vem do livro do §4.3 (não do retrato do Omie).
4. **Anti-dup por grupo WP** (P1 do Codex): uma oportunidade de GL pendente e uma sugestão normal de QT atendem a mesma
   necessidade. Para WP com piloto, a reserva é **do grupo**, nos dois sentidos (normal bloqueia oportunidade e vice-
   versa) e nas duas ordens de execução; oportunidade que expira libera a necessidade no ciclo seguinte.
5. **Embalagem** pelo §7.3, só para linha com decisão WP.
6. **Rastro** (P2 do Codex): `fisico_ef`, `acaminho_ef`, `politica_wp_id`, `estoque_fonte` (`estimado | provisorio`),
   `estimativa_estado` e `estoque_wp_total_l` atravessam todas as CTEs até o `INSERT`; em `pedido_compra_item` entram
   colunas novas **anuláveis** (NULL em histórico, oportunidade e importação). A tabela de itens mostra a decomposição
   que o motor **usou** (`fisico_ef + acaminho_ef = posicao_ef`), não o `fisico_grupo` bruto.
7. **Aprovação humana garantida** (P0 do Codex): o tick `reposicao_alerta_pedido_minimo_tick` (auto-aprovação
   `auto:sayerlack-v2`, chamado pela edge diária depois do motor) passa a **recusar o pedido inteiro** quando contiver item
   de WP com decisão de política (âncora QT ou GL escolhido). Parte da migration de maior timestamp do tick.
8. **Contexto de execução** (P1 do Codex): o motor é INVOKER. Na execução diária quem chama é a edge com
   `service_role`; no botão "Sincronizar e recalcular", o `authenticated` comprador com capacidade de compras. Tudo o que
   `decisao_wp` lê precisa ser legível nos dois, sem ampliar acesso a tokens ou custos; nada lê `v_corante_giro`.

## 9. Sensor contado × estimado (substitui o critério 2 do §11 da Fase 1)

A cada contagem nova `C2` (em `t2`) de um WP com contagem anterior `C1` (em `t1`), com o livro do §4.3:

```
estimado = C1 + entradas(t1, t2] − dosado(t1, t2]
desvio = C2 − estimado
retirada_implicita = C1 + entradas(t1, t2] − C2
```

- `entradas` inclui o que a contagem `C2` viu de NF ainda não efetivada (§4.4): a lata que chegou entre as contagens e
  foi contada em `C2` entra nas duas pontas (corrige o falso vermelho do Codex: `C1 = 0`, chega 1 GL, NF pendente, `C2`
  conta 3,24 L).
- **Não medido** se algum trecho de `(t1, t2]` não tiver cobertura de alguma origem esperada. O par é **reavaliado**
  quando a cobertura do trecho chega, ou quando entra uma contagem offline intermediária (sem isso, um `nao_medido`
  calculado no instante da contagem viraria permanente).
- **Tolerância** por WP: `tol = max(T_abs, 10% × |retirada_implicita|)`, com `T_abs` = soma das incertezas das **duas**
  leituras: por canister, 1 × a resolução da tabela (ml entre marcações) em `C1` e em `C2`, + 405 ml por leitura de
  sobra não vazia em `C1` e em `C2` (podem errar em sentidos opostos), + 50 ml.
- **Veredito por WP:** `coerente` se `|desvio| ≤ tol`; senão `exige_conciliacao` com o lado (`deriva_negativa`:
  contado menor — perda, venda externa, recarga derramada; `deriva_positiva`: contado maior — NF fora do app, erro de
  contagem).
- **Veredito agregado** (o critério 2 novo), com precedência: **(1)** qualquer WP da contagem em `exige_conciliacao` →
  `reprova`; **(2)** qualquer WP do conjunto declarado (os WP com piloto ligado, ou os 14 na medição de entrada) em
  `nao_medido` → `nao_medido`; **(3)** menos de 5 WP com `retirada_implicita ≥ 0,5 L` → `nao_medido`; **(4)**
  `Σ dosado ÷ Σ retirada_implicita` desses WP entre 0,90 e 1,10 → `passa`, senão `reprova`.

**Falsificações obrigatórias** (o vermelho esperado é o **veredito**, não um erro de `CHECK`):
- feed zerado: extração vazia promovida com retirada física positiva, ou sabotar a soma que o sensor lê (um
  `UPDATE qtd_ml = 0` bate no `CHECK` antes) → `reprova`;
- unidade errada: dosado × 1,95 dentro do limite físico do `CHECK` → `reprova`;
- cinco WP coerentes + um com retirada −3 L → `reprova`, **inclusive** quando o sexto tem uma lacuna de cobertura
  (pela precedência (2), no mínimo `nao_medido`, nunca `passa`).

Onde aparece: na aba Corantes (último desvio e veredito por WP) e num aviso agregado; cada par fica em
`tint_contagem_conciliacao`. O sensor não decide a compra: pede conciliação e mostra deriva.
`db/consultas/reconciliacao-corante-fase2.sql` é aposentada com nota apontando para cá.

**Implementado no PR 4** (migration `20261205140000_tint_contagem_conciliacao.sql`): o sensor é calculado no instante
da leitura (`tint_contagem_conciliacao_em` / `_agregado_em`, views `tint_contagem_conciliacao` / `_agregado`), não
gravado, para que a reavaliação do par seja automática. Registro em `docs/historico/giro-corante-fase2.md`.

## 10. Prontidão para a 2ª máquina (M02)

Mesmo estoque da Oben: lacrado e sobra contados **uma vez** por depósito; canister **por máquina**.

- **Identidade:** a M02 ganha linha própria em `tint_integration_settings` (`oben`/`M02`) com token próprio. O token
  passa a ser **vinculado à origem**: a edge localiza o agente pelo token e confere o `store_code` declarado, nunca por
  `store_code` com `.single()` (hoje duas contas com `M01` dariam 401 às duas). A M01 instalada continua funcionando sem
  troca de token.
- **Modo "só preparações"** (`preparations_only` no `tint_integration_mode`), com permissão **por rota e por tipo de run**
  na edge **e no conector**: plano e POST de `/preparations` aceitam e o enfileiramento promove (prova do plano até
  `promovido`); catálogo, fórmulas e snapshot recusam com 422 **antes** de cache, staging ou escrita. O conector precisa
  de versão nova que pule catálogo/snapshot nesse modo (hoje roda catálogo antes das preparações).
- **Mapa de corantes por origem:** `tint_corante_origem` (account, store_code, id local, código local, WP, `validado_em`,
  `validado_por`); a promoção resolve pelo trio. A M01 nasce com o mapa atual, validado. Corante **conhecido fora do
  escopo** (PU) ≠ **id desconhecido**. Validar o mapa da M02 depois **recompõe** os fatos com WP NULL daquela origem (o
  recibo idempotente do run impediria a reaplicação comum: a recomposição é um passo explícito, auditado).
- **Origens esperadas por depósito em cada instante** (`ativa_desde`/`desativada_em`). Feed interrompido de origem ativa
  = cobertura parcial: fora do cálculo da política (não é zero), projetado no estoque com a taxa **daquela** origem.
  Origem **formalmente desativada** encerra a exigência futura, preserva as doses anteriores e registra o destino do
  líquido do canister (transferido, descartado).
- **Taxas por origem:** `d_origem` persistida por origem (nunca o `d` total aplicado a cada máquina, que duplicaria a
  projeção). Origem nova sem histórico: até 30 dias cobertos, projeta com a média das outras origens para o WP e o estado
  fica `projetada`.
- **Views:** `tint_corante_consumo_diario_em` e `tint_corante_giro_em` trocam `lojas.n = 1` pela soma por depósito; o
  estado `mais_de_uma_loja` deixa de existir. Os literais `oben`/`OBEN` viram parâmetro de empresa (a aba continua só OBEN).
- **Edge `tint-sync-agent`:** os seis gates (`test:edges`, `edges:typecheck`, `edges:sintaxe`, vitest, `sonda:bump`,
  `sonda:fingerprint`), `VERSAO` bumpada, deploy decidido por `pendencias:deploy`. Conector: `go test ./...`, release
  pela aba "Integração e Sync".

## 11. PRs e provas, na ordem _(reordenada após o P1 do Codex)_

Cada PR de banco: migration nova (nunca editar existente), envelope `db:aplicar` do commit da **main**, 2ª testemunha
por psql-ro, prova PG17 com falsificação em `LC_ALL=C` **e** `pt_BR.UTF-8`, controle verde na mesma invocação, commit
antes de falsificar, uma camada sabotada por vez, Codex antes do merge.

1. **Este desenho** → Codex (feito, §15) → aprovação do founder no chat.
2. **Estimador** (banco): contrato completo desde já — depósito, origem, `d_origem`, cobertura por intervalos, livro de
   entradas, contagem, recarga, tabela do canister, `tint_estoque_wp_estimado_em(p_empresa, p_agora)`. **Provas:**
   - recarga: 2 QT lacradas, canister vazio; recarga de 1 QT; dose de 200 ml; reenvio da recarga → **mesmo retorno da
     RPC nos dois envios, uma linha de recarga, 810 ml lacrados e 610 ml no canister**; reenvio concorrente. Sabotagem:
     tirar a deduplicação de forma que duplique de fato (não só trocar `23505` por conflito);
   - GL parcial (despeja 1.000 ml, 2.240 ml na sobra) e 2ª recarga a partir da sobra; canister vazio e abaixo do volume
     morto (indisponível = líquido presente);
   - os três contraexemplos do Codex no livro de entradas (NF avulsa depois do sync; pedido do app `concluido_recebido`
     no corte + NF efetivada; NF sem PO vista na contagem com outro pedido a caminho) → a posição correta em cada um;
     entrega parcial;
   - lacuna interna de cobertura projetada (sabotar a projeção do complemento → total alto → vermelho); lote atrasado
     substitui a projeção;
   - leitura fora da tabela recusada com SQLSTATE própria.
3. **Tela de contagem e recarga** (app): rota de balcão, offline, manifesto de módulos, sensor no ledger.
4. **Sensor contado × estimado** (banco + aba): §9 com as três falsificações e a reavaliação do par. Vai a produção
   **antes** de qualquer WP ser ligado.
5. **Política WP + motor + tick** (banco): `tint_politica_wp`, config, recálculo + cron, `decisao_wp` no motor, veto no
   tick. **Provas:**
   - versão válida pelo recálculo real, depois inválida por feed parado: o item usa o id aplicado, com `pp`, máximo,
     estoque e quantidade conferidos (zerar só `d` deixaria o gatilho intacto: a sabotagem do fallback mexe no que o
     motor lê);
   - `gerar_pedidos_sugeridos_ciclo` como `service_role` (edge diária) **e** como `authenticated` comprador com
     capacidade, com o mesmo `politica_wp_id`; recálculo pelo cron sem JWT; perfil sem capacidade recusado;
   - 5 dias sem feed e um GL em trânsito (em **outro** WP, se 3,24 L passarem do ponto do WP69): 3,24 L contados uma
     vez; WP69 com legado nulo dispara; WP71/88 desabilitados seguem fora; membro seed-only com e sem contagem;
     equivalência incompleta; teto B/C ligado; suspensão na âncora e no SKU final;
   - anti-dup normal × oportunidade nos dois sentidos e nas duas ordens;
   - tick com auto-aprovação ligada sobre pedido misto elegível em todo o resto → **não** aprova;
   - paridade: **duas execuções independentes** sobre duas cópias do mesmo estado e relógio (o motor apaga e recria os
     pedidos do dia). Desligador global off → **todos** os SKUs idênticos por `EXCEPT ALL` **nos dois sentidos**
     (linhas de negócio, sem ids e carimbos); piloto ligado → todos os SKUs fora do piloto idênticos, e o cabeçalho misto
     e o mínimo de faturamento conferidos à parte. Sabotar um não-WP em uma unidade para provar que o comparador acusa;
     atualizar a fixture canônica do guard de paridade (`embalagem-motor-paridade.test.ts`);
   - sabotar separadamente a conversão ml→L (÷1.000 → ÷1) e o fallback → vermelho em cada um.
   Replay do §7.2 no corpo do PR.
6. **Prontidão M02** (banco + edge + conector). **Provas:** o mesmo id local apontando para **WP diferentes** nas duas
   origens, com o mesmo `preparacao_id`, saldos por WP corretos após reenvio; caso separado em que as duas máquinas dosam o
   mesmo WP (400 + 600 ml → 1 L no dia); lacrado contado uma vez; mudar a empresa isola; M02 com feed interrompido →
   cobertura parcial com a M01 saudável; M02 desativada formalmente → sem exigência futura, doses anteriores preservadas;
   plano → POST → `promovido` em `preparations_only`; 422 em catálogo/fórmulas/snapshot antes de qualquer escrita.

## 12. Deploy — camadas e quem faz

| Camada | Quem | Como verificar |
|---|---|---|
| Migrations (PRs 2, 4, 5, 6) | sessão, envelope `db:aplicar` a partir da main | psql-ro: tabelas, ACL das RPCs nas duas pontas, cron, pós-condição |
| Tabela altura → ml | founder mede; sessão grava pelo envelope | psql-ro: pontos e volume morto dos canisters |
| Publish (PRs 3 e 4; rastro na tela de pedidos no 5) | founder | `lovable-deploy-verify` |
| Primeira contagem dos 14 WP | balcão / founder | `tint_contagem` com 14 WP |
| Ligar o piloto, WP a WP (aceite da versão) | founder, ou a sessão com o ok dele no chat | `tint_politica_wp_config` + item com `politica_wp_id` no ciclo seguinte |
| Edge `tint-sync-agent` e conector (PR 6) | sessão via MCP Lovable ou founder; release do conector pela aba | `pendencias:deploy` + sonda; heartbeat com a versão nova |

## 13. Riscos e limitações

- **Venda externa legítima e perda** não passam pela máquina: o estimado fica acima do real até a próxima contagem
  (compra a menos). Freio: contagem a cada 14 dias, `vencida` aos 35, deriva negativa no sensor, aprovação humana.
- **NF de WP lançada direto no Omie**, sem o app: o livro vê o PO sumir do retrato sem NF; vai para a fila de
  conferência e o sensor mostra deriva positiva.
- **Volume morto e leitura da altura** dependem da medição do founder; a tolerância do §9 nasce dela.
- **Pedidos expirando sem aprovação** (312 em 180 dias): nenhuma política evita ruptura se ninguém aprova. A janela `W`
  medida por episódio (§7.1) inclui essa espera real, o que encarece a política enquanto ela durar.
- **Replay com 313 dias:** ~12 janelas disjuntas por WP; a cauda de P99 fica incerta. Fusível, aceite por versão e piloto
  por WP limitam o estrago.
- **Achados de operação do briefing (não são código):** o pedido avulso 4955 (protocolo 2157050) segue em `falha_envio`
  até o founder reativar no Omie o item BASE BRIL 30 GOLF TRANSP WFOT.6857GL ou tirá-lo do pedido; a expiração do
  `sayerlack_rapido` é falta de clique (o digest diário sai, nenhuma recusa no servidor, visitas à tela de pedidos caíram
  de 45/semana para 4–5; última aprovação humana em 20/11 14:05).

## 14. Pendências do founder

1. ~~Aprovar este desenho no chat.~~ Aprovado em 2026-12-05.
2. **Medir o canister:** dimensões, posição de cada marcação (altura → ml) e o nível abaixo do qual a máquina não dosa.
   Se os canisters forem iguais, uma tabela só.
3. Depois: Publish das telas, primeira contagem e ligar o piloto WP a WP.

## 15. Revisões incorporadas

**Codex** (`gpt-6.2-astra`, reasoning max, 547 s, 201 mil tokens, 2026-12-05; parecer na pasta de notas da sessão,
`codex-fase2-desenho-2026-12-05.out`). Devolveu o desenho; tudo incorporado:

- P0 relógio da NF e desconto no grupo contavam 0× ou 2× (3 contraexemplos) → invariante de conservação e livro de
  entradas WP com vínculo por item, sem somar pendente Omie + trânsito do app crus (§4.1, §4.3).
- P0 fronteira fresca escondia lacuna interna → dosado por intervalos cobertos, projeção do complemento (§4.1).
- P0 o tick de auto-aprovação podia aprovar pedido com WP → veto no tick para pedido com item de política (§8.7).
- P1 "já na loja" por NF inteira → latas vistas por item, no instante físico, inclusive NF já efetivada (§4.4).
- P1 volume morto descontado 2× e sobra perdida na recarga parcial → três saldos em bruto, indisponível uma vez (§4.2).
- P1 `sem_contagem` sobre o físico Omie escondia ruptura → piloto exige contagem; estados separados com precedência;
  WP sem contagem na fila mesmo sem sugestão (§4.5, §7.5).
- P1 `E = 4` e LT P95 não sustentam 99% → janela medida por episódio por WP (§7.1).
- P1 backtest com janelas sobrepostas e vazamento temporal → replay cronológico, ciclos reais (§7.2).
- P1 `R = 7` e fusível 3× → `R` pelo replay, giro zero, fusível 1,5× em ml contra a versão aplicada e aceite por versão (§7.2, §7.4).
- P1 embalagem por combinação → uma embalagem por linha declarada, piso antes, preço da mesma fonte (§7.3).
- P1 prova INVOKER com identidades reais → `service_role` e comprador `authenticated`, cron sem JWT (§8.8, §11.5).
- P1 decisão espalhada no motor → `decisao_wp` única lida em todos os pontos, inclusive o gatilho (§8.1).
- P1 anti-dup só por SKU → reserva por grupo nos dois sentidos (§8.4).
- P1 sensor com falso verde/vermelho → precedência, entradas vistas nas duas pontas, incerteza das duas leituras,
  reavaliação do par (§9).
- P1 M02 exige conector e fila → permissão por rota e tipo de run, token vinculado à origem (§10).
- P1 M02 sem mapa ou taxa → `d_origem`, recomposição explícita, origem esperada por instante (§10).
- P1 ordem dos PRs → estimador com contrato completo, sensor antes da ativação, prova da posição no PR do motor (§11).
- P2 rastro que não fecha → decomposição usada atravessa as CTEs (§8.6). P2 `EXCEPT ALL` → duas execuções
  independentes, sabotagem do comparador (§11.5).

Não houve 2ª rodada no desenho revisto (cota do Codex em 77%, teto 85%): cada PR de implementação passa pelo Codex antes
do merge.

**Codex sobre o PR do estimador** (`gpt-6.2-astra`, reasoning high, 215 s, 118 mil tokens, 2026-12-05; parecer na pasta
de notas, `codex-estimador-pr4492-2026-12-05.out`). Bloqueou a aplicação; tudo incorporado antes de aplicar:

- P0-1 NF anterior consumia pedido futuro e P0-2 pedido vencido impedia confirmar lata presente → livro cronológico,
  vencido confirmável, absorção da avulsa emitida antes da contagem (§4.3, §4.4).
- P0-3 PO manual do Omie convertido 2× e máximo histórico → contribuição do último retrato completo, já em litros,
  desempate pelo `run_id`, item sem `id_item` pela sequência (§4.3).
- P0-4 entrega menor que a nota virava físico → divergência registrada ou conferência diferente = litros
  desconhecidos; o resto é limite conhecido, medido (§4.3).
- P1 horizonte cortando o pedido confirmado → órfão, sem `desconhecido`. P1 contagens offline e concorrentes → trava
  por empresa e limite com todas as contagens gravadas. P1 RLS de compras master-only → leitura `SECURITY DEFINER`
  com gate (staff ou `service_role`), funções internas só do dono (o motor do PR 5 lê as `_interno`). P1 `tstzrange`
  invertido → janela vazia, fronteira `[ativa_desde, desativada_em)`. P1 repromoção apagando dose → visibilidade só
  pela `completa_em`.
- P2 sobra 0..3, `NaN`/`Infinity`, timestamp sem fuso, `service_role` sem EXECUTE nas RPCs conferido no PÓS.
- Furos de prova → posição física contada à mão nos contraexemplos, total/útil 500/350, horizonte atravessado, PO
  observado, paridade de papéis com pedido/NF/dose, trava observada em `pg_locks`, offline invertido, promoção tardia,
  extrapolação numérica na sabotagem.
