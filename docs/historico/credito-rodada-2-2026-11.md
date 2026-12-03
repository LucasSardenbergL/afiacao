# Crédito-IA rodada 2 (2026-11-29)

Programa: spec `docs/superpowers/specs/2026-11-20-credito-ia-design.md` · plano `docs/superpowers/plans/2026-11-20-credito-ia.md` · PRs 1–8, 5b e 6b em produção. A rodada 2 é o top-5 de um levantamento de 40 melhorias (Fable). O enforcement continua **dormente** atrás da flag do founder.

## PR 1 — os vigentes não vencem juntos (prazo 10/12)

### O problema medido (psql-ro, 2026-11-29)

- 514 vigentes, R$ 496.400. 511 têm `ficha_calculada_em` em 26/11 e 3 em 27/11.
- Só a aprovação do founder grava essa data. A redução 5b a **preserva** de propósito, para não "lavar" o `limite_desatualizado`.
- O laço da IA exclui o vigente íntegro (`credito_raizes_elegiveis`, `ELSE false`).
- Consequência: em 10/12, por volta das 10:45 UTC, os 511 viram 🟡 `limite_desatualizado` juntos no gate. Isso vale para o gate v1 do app e para a sombra.

### A decisão

A regra dos 14 d fica. O spec diz: "limite expira se a ficha ficar > 14 d **sem recálculo bem-sucedido**". Mudou só o que conta como recálculo bem-sucedido.

1. **Reconfirmação determinística**, sem LLM e sem founder:
   - Roda dentro do lote da redução (cron `credito-reducao-auto`). Esse lote já recalcula a ficha de todo vigente a cada ~1,7 h, num snapshot único e sob o lock do grupo.
   - Quando a redução não corta, a mesma ficha decide se o vigente se reconfirma. Para reconfirmar, todas as condições abaixo valem:
     - identidade íntegra;
     - nenhum aviso (sync defasado, piso indeterminado ou exposição indeterminada);
     - nenhum título cruzou 15 d de atraso depois da ficha aprovada;
     - o que o founder viu continua igual: `piso_estado`, `estado_historico`, `risco_forcado`, `evidencia_suficiente` e `situacao_cadastral`;
     - `n_titulos_vencidos_15d` não cresceu;
     - limite e prazo cabem nos tetos de hoje (teto ausente não reconfirma);
     - a origem é uma proposta **aprovada**. O vigente reduzido pela 5b fica fora, porque só o founder o lava.
   - Teto absoluto: 60 d desde a ficha aprovada.
2. **A trilha fica numa tabela lateral**, `credito_limite_reconfirmacao` (`raiz`, `versao`, `reconfirmada_em`, `ficha`, `origem`), com 1 writer.
   - O vigente (`credito_limite`) **não é tocado**. O writer único, o trigger de lastro, a versão e as reservas seguem como estavam.
3. **Frescura no gate**: `GREATEST(ficha_calculada_em, reconfirmada_em da MESMA versão)`.
   - Uma aprovação ou redução nova troca a versão, e a reconfirmação antiga deixa de valer sozinha.
4. **Escalonamento**: a reconfirmação começa quando a frescura passa de 7–10 d, conforme o hash da raiz.
   - A onda de 26/11 se espalha em 4 dias e não volta a sincronizar.
5. **A IA continua com o founder no circuito.** O vigente íntegro volta ao laço em dois casos:
   - não se reconfirmou até 12 d (sobram 2 d antes do 🟡);
   - a ficha aprovada passou de 40–49 d (hash), antes do teto de 60 d, em ~51 raízes/dia. A edge faz ~48/h.
   - A proposta vai para `/credito/limites` como as outras. Nada sobe sem o founder.

Opções descartadas:

- **IA reavalia todo vigente a cada ~10 d.** Faria do founder o gargalo do gate: ~511 aprovações a cada ciclo. Se ele não aprovasse, haveria 🟡 em massa.
- **Renovar `ficha_calculada_em` no vigente.** Escreveria no vigente fora do writer único e lavaria a base do E2 da redução.

### Prova

`db/test-credito-reconfirmacao.sh` roda em PG17 sobre a cadeia **real** de prod: base 7, sombra v2, PR 4 e 5b. A guarda G0 prova que os corpos do repo têm o md5 de prod.

- 51+ asserts e 18 sabotagens mordidas (S1–S16, mais P14/P15 da pós-condição), nos dois locales.
- A falsificação achou um buraco **do próprio harness**. Em prod, `anon`, `authenticated` e `service_role` têm USAGE no schema `private`, e o harness não espelhava isso. O teste de ACL passava pela camada do schema, não pela da função. Corrigido no harness.
- O ACL segue o padrão da 5b: `aclexplode` revoga de todo grantee, inclusive o `sandbox_exec_*` do builder Lovable. Só o `claude_ro` lê a trilha.

### 2ª opinião

O Codex está sem cota até 02/12 às 10:54. O servidor recusou e o token declara o plano "prolite".

- **Desenho**: RÉGUA escrita e conferida na sessão. Está no prompt em `side-session-notes/…/r2-pr1-desenho.md`.
- **Código**: Caminho B, ou seja, PG17 falsificável e auto-challenge. O PR fica em **DRAFT** até o Codex retroativo no diff, em 02/12.
- **Codex retroativo (2026-12-02):** feito. O resultado está em §"Revisão Codex retroativa e conferência" no fim deste arquivo.

### Deploy

Só **migration** `20261129200000_credito_reconfirmacao_vigente.sql`, aplicada pelo founder no SQL Editor. Não há edge nem Publish.

- A guarda aborta se algum dos 5 corpos de prod tiver mudado.
- A pós-condição aborta se o delta ou o ACL não ficarem como devem.
- Depois do apply, o próximo ciclo do lote (≤ 5 min) já começa a reconfirmar. Em ~2 h todos os vigentes foram vistos.
- Precisa estar aplicada **antes de 08/12**. Depois disso, a IA passa a reavaliar os não reconfirmados, e o custo em LLM é inútil.

Validação pós-apply (psql-ro):

```sql
-- por que cada vigente (não) se reconfirmou na última verificação
SELECT detalhes -> 'reconfirmacao' ->> 'reconfirmado' AS reconfirmado,
       detalhes -> 'reconfirmacao' ->> 'motivo' AS motivo, count(*)
  FROM public.credito_reducao_verificacao GROUP BY 1, 2 ORDER BY 3 DESC;
-- frescura efetiva: quantos vigentes viram 🟡 por desatualização em cada dia
SELECT (GREATEST(l.ficha_calculada_em, rc.reconfirmada_em) + interval '14 days')::date AS vence, count(*)
  FROM public.credito_limite l
  LEFT JOIN public.credito_limite_reconfirmacao rc ON rc.raiz = l.grupo_user_id AND rc.versao = l.versao
 GROUP BY 1 ORDER BY 1;
```

## Correções pós-revisão (2026-11-29) — 3 migrations corretivas + bloco 6

A revisão (Fable) das 4 migrations da rodada 2, mergeadas sem Codex e **não aplicadas em prod**
(psql-ro: última em `schema_migrations` = 20261128212140), achou 5 defeitos. Migration committada é
imutável (hook `migration-immutability-guard.sh`; a pasta é DR) ⇒ cada correção é uma migration NOVA
aplicada **logo depois** da original, na mesma ida ao SQL Editor.

| Corretiva | Corrige | O quê |
|---|---|---|
| `20261130090000_credito_r2_reconfirmacao_sem_fk` | 200000 | tira a FK (o upsert tomava `FOR KEY SHARE` no vigente até o fim do lote e travava a aprovação: K4 reproduz) · a frescura casa versão **e** `origem_proposta_id` (substitui o CASCADE na leitura) · chave presente nos dois lados · teto 60 + 0..9 d (mesmo hash do retorno à IA em 40 + 0..9) |
| `20261130091000_credito_r2_sombra_limite_so_sem_limite` | 210000 | decisão sem versão de limite só reavalia quando foi `sem_limite` ou quando o vigente ganhou versão DEPOIS dela (`vigente_desde`): uma vez por versão, sem laço (69 PVs `piso_vencido_60d` reavaliariam a cada 10 min para sempre) |
| `20261130092000_credito_r2_pacote_p_correcoes` | 230000 | prazo honrado ≤ 0: campo NULL, **teto 7** (não o 28 do ausente) + motivo `prazo_honrado_nao_positivo` (141 vigentes à vista) · honrado NULL **com** parcelas pagas (nenhuma dentro de 5 d): teto 7 + motivo `prazo_nunca_honrado` (14 vigentes; 5 com prazo > 7, R$ 2.200, voltam à IA/founder) · `credito_reavaliar_grupo` devolve `fora_da_fila` e desfaz o reset quando a raiz não está em `credito_raizes_elegiveis()` |

**Medições (prod, psql-ro, 2026-11-29, DO read-only com o corpo novo da ficha inline):**
- Reconfirmação simulada (ficha de hoje × ficha de origem, 514 vigentes): **491 reconfirmam**; 23 não
  (6 piso mudou, 5 acima do teto de limite, 4 vencido 15 d novo, 3 estado do histórico, 2 corte E2,
  1 origem não aprovada, 1 risco forçado, 1 evidência).
- 2ª opinião (Codex sem cota até 02/12): revisão adversarial do Fable em 01/12 — 0 P0, 1 P1 (nunca
  honrou ⇒ 28, corrigido) e P2 corrigidos (sombra 1× por versão nova, `lock_timeout` no DROP da FK, ACL das
  corretivas com sabotagem, toast de motivo desconhecido). Fora: `limite_desatualizado` decidido antes da
  reconfirmação fica na sombra até o conteúdo do PV mudar (follow-up; a prova da sombra não monta a 200000).
  Rodada final do Fable (01/12, head 4baf9e70d): APROVA COM RESSALVAS, sem P1 no código. Corrigidos só na prova
  (os corpos das migrations ficaram congelados porque o apply estava iminente): a espera da concorrência agora
  limpa o snapshot de `pg_stat_activity`, a K4b exige 55P03, e há uma prova do ramo `sem_limite` com
  `vigente_desde` antigo. Follow-ups:
  - `prazo_nunca_honrado` rotula também quem pagou em dia com `data_emissao` NULL (0 clientes hoje; o teto
    7 é conservador);
  - decisão de piso/sync gravada durante uma aprovação em voo não ganha a reavaliação "1× por versão"
    (sem laço; impacto baixo);
  - a prova do pacote P ainda não monta a 200000 na cadeia.
- Núcleo da ficha: média 768 ms · p50 772 · p90 829 · p95 890 · p99 1.003 · máx 1.807 ms. Resto da
  leitura da aprovação (assinatura + titularidade por par): p50 0,3 ms · máx 24 ms. ⇒ `TAMANHO_BLOCO_APROVACAO`
  10 → **6** (10 × 0,8 s já encosta nos 8 s do `authenticated`). Vai no próximo Publish, sem migration.
- `credito_raizes_elegiveis()` (chamada 1× pelo botão): parte da carteira ~83 ms para 736 pares.

**A 220000 JÁ está em prod** (`db_aplicacoes` id 1632, `claude_rw`, 30/11 09:34Z; catálogo psql-ro
01/12: `md5(prosrc)` de `credito_aprovar_propostas_lote` = `e91651c24fbf9baea37ced0c02eb8b2d` e de
`credito_ficha` = `a9b7dfc2c5069a92fc88088e5fa6df07`, os corpos "novos" da guarda dela).

**Atualização 01/12 15:02 UTC (psql-ro):** as originais **200000, 210000 e 230000 também foram aplicadas
(~14:2x UTC) SEM as corretivas** — catálogo: `credito_ficha` = `5a51def9…`, `credito_sombra_limite_mudou` =
`c44fbfd7…`, `credito_reconfirmar_limite` = `a1cc3ddf…` com a FK presente. Efeito medido: o laço da sombra
girando (lotes 14:33 → 75, 14:43 → 43, 14:53 → 42 decisões, quase todas `piso_vencido_60d`) e teto 28 para
quem só comprou à vista / nunca honrou na ficha de hoje (dano em propostas: zero até 15:02).

**Ordem de apply das corretivas (todas aceitam o md5 atual de prod):** 20261130091000 (para o laço) →
20261130092000 (fecha o teto 28) → **Publish** (bloco 6 + toast `fora_da_fila`) → 20261130090000 (**antes de 03/12**).
⚠️ **Nunca re-colar uma original depois da corretiva:** a guarda da 200000 não cobre as 2 funções que a
090000 redefine e o `CREATE TABLE IF NOT EXISTS` não recria a FK; a 210000 só guarda `credito_sombra_lote`
e recria o helper do laço. Re-colar reverte a correção em silêncio. Depois do apply, conferir o catálogo:

```sql
SELECT e.fn, COALESCE(md5(p.prosrc) = e.md5, false) AS ok   -- função ausente = false, não some
  FROM (VALUES
    ('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])', '6bc334a59473b2d573e0e86182a47388'),
    ('private.credito_limite_fresco_em(uuid,integer,timestamp with time zone)',            'ba04f6960b2a3544735446f1fa2dc39a'),
    ('private.credito_sombra_limite_mudou(uuid,text,text)',                                '07bfa8932e19e33f567e762906757342'),
    ('public.credito_ficha(uuid)',                                                         '2b710b605f4cdb3841b8d809f3900593'),
    ('public.credito_reavaliar_grupo(uuid)',                                               'f53b23f74eaa0c4ddfe20e431a6c0163')
  ) e(fn, md5) LEFT JOIN pg_proc p ON p.oid = to_regprocedure(e.fn);
-- e: SELECT count(*) = 0 FROM pg_constraint WHERE conrelid = 'public.credito_limite_reconfirmacao'::regclass AND contype = 'f';
```

Provas (PG17, migration original + corretiva, falsificação uma camada por vez, `LC_ALL=C` e `pt_BR.UTF-8`):
`db/test-credito-reconfirmacao.sh` (inclui concorrência com 2 sessões e `lock_timeout`),
`db/test-credito-sombra-limite.sh`, `db/test-credito-pacote-p.sh`.

## Corretiva P2-1 (2026-12-01): a sombra reavalia `limite_desatualizado` quando o vigente se reconfirma

**Achado** (2ª opinião pós-apply, Fable): a sombra grava `limite_desatualizado` com `limite_versao = N`
quando a frescura passa de 14 d. A reconfirmação da redução renova a frescura sem trocar a versão nem
`vigente_desde`. Por isso o ramo (a) de `credito_sombra_limite_mudou` (N = N) nunca reavaliava, e a
decisão ficava congelada, embora o gate já visse o limite fresco. O alcance é só a calibração da sombra,
porque o enforcement está dormente. Em prod, em 01/12, eram 0 reconfirmações e 0 decisões
`limite_desatualizado`: o caso só nasce a partir de ~10/12.

**Correção:** migration `20261201190000_credito_r2_sombra_reavalia_reconfirmado.sql`. A guarda aceita o md5
base `07bfa893…` (091000) e o novo `8a04a1e1…`. No ramo (a), uma decisão `limite_desatualizado` também "mudou"
se o vigente está fresco hoje pelo **mesmo predicado do gate**: `credito_limite_fresco_em(...) >= now() − 14 d`,
o complemento exato do que grava o motivo.
- O casamento raiz + versão + `origem_proposta_id` vem da própria `fresco_em`, então reconfirmação órfã não conta.
- Não há laço: a reavaliação passa pelo mesmo predicado, logo a decisão nova não é `limite_desatualizado`.
- A 1ª versão comparava `rc.atualizado_em > avaliado_em`. A 2ª opinião (Fable) mostrou que ela congelava na
  corrida em que a transação da redução começa antes da sombra e commita depois, porque os dois lados usam o
  `now()` de início de transação. O predicado do gate não depende de relógio.

**Prova:** `db/test-credito-sombra-limite.sh` agora monta a cadeia real até a reconfirmação
(IA-avaliar, 5b, 200000, 090000), e a aprovação de teste passa pelo writer único `credito_limite_gravar`.
- Casos novos:
  - **R1:** reconfirmação ⇒ 1 reavaliação, e o nº de decisões fica estável depois.
  - **R1b:** corrida (reconfirmação com relógio anterior à decisão, commitada depois) ⇒ reavalia.
  - **R2:** reconfirmação que não refresca ⇒ nenhuma reavaliação.
  - **R3:** reconfirmação órfã ⇒ nenhuma reavaliação.
  - **R4:** decisão de outro motivo ⇒ nenhuma reavaliação.
- 8 sabotagens novas. A RN5 recoloca a 1ª versão (a do relógio) e deixa o R1b vermelho.
- Resultado: 50 asserts e 21 sabotagens mordidas, em `LC_ALL=C` e `pt_BR.UTF-8`.

**Deploy:** só a migration. Não há edge nem Publish (o comentário de `useAprovarLote` não muda o
comportamento). **Aplicada em 2026-12-01** via `bun run db:aplicar`, com autorização do founder: ensaio ok,
tentativa #1654 virou recibo (sha256 `a214942f…`, commit `4512d2153`). Validação por fora (psql-ro):
`md5(prosrc)` = `8a04a1e142e1184b286d3b95702a55d5`, EXECUTE negado a anon/authenticated/service_role,
0 decisões `limite_desatualizado` no momento do apply.
⚠️ Não re-colar a 210000 nem a 091000 depois desta: as duas recriam o helper sem a regra.

## Revisão Codex retroativa e conferência (2026-12-02)

O Codex (`gpt-6.2-astra·max`, 805 s) revisou os diffs de #4358, #4359, #4362, #4364, #4365 e #4391 na mesma
consulta do alerta Omie. Para estes PRs ele aponta **0 P0, 7 P1 e 1 P2**. Todos são do motor da ficha e da sombra, e
nenhum foi corrigido nesta entrega:

| Achado | Onde | Leitura |
|---|---|---|
| B1 reconfirma com `em_aberto_brl = null` | writer da reconfirmação (200000/090000) | plausível: E2 só olha exposição com título novo de 15 d; renovar sem exposição medida é decisão de régua |
| B2 frescor arredondado (48 h 02 passa) | `credito_ficha` (092000:111) | real, tolerância de até ~3 min |
| B3 faturamento 0 sem cobertura; exposição 0 com resíduo indeterminado | ficha (092000:187), sombra (200000:495/606) | real como classe (ausente ≠ zero); 0 decisões em prod chegam ao estágio de exposição |
| B4 parcela sem vencimento some do histórico | ficha (092000:164) | a medir |
| B5 baixa sem emissão gera `prazo_nunca_honrado` e teto de 7 dias | ficha (092000:173/273) | a medir |
| B6 PAGTO PARCIAL com exceção validada vira 🔴 | sombra (200000:504) | latente: 0 exceções em prod |
| B7 teto ausente vira proposta 0/0 em memória | edge `credito-ia-avaliar/politica.ts:167` | sem efeito: o writer recusa |
| P2-7 sombra não reavalia quando o limite envelhece | helper 20261201190000 | perda de recall (enforcement dormente) |

Prioridade: B3, depois B2, B5 e B4, com a prova PG17 e a falsificação de cada um. Fica para a sessão de continuação.

**Conferência das reconfirmações:** a primeira leitura (02/12 20:06 UTC, psql-ro) é a linha de base.
`credito_reducao_verificacao`: 513 `ainda_fresco`, 1 sem detalhe. `credito_limite_reconfirmacao`: 0 linhas.
Zero reconfirmações gravadas até ~03/12 é o esperado.

**Leitura de 03/12 (11:05 UTC, psql-ro):** `credito_reducao_verificacao`, por desfecho:
- 511 `sem_mudanca`/`ainda_fresco`;
- 2 `sem_mudanca` com reconfirmação;
- 1 `grupo_mudou` (09:42).

`credito_limite_reconfirmacao`: **2 linhas**, as primeiras. Ambas são de 03/12 (10:47 e 10:57) e posteriores à aplicação do B1
(recibo #1707, ~10:30), portanto passaram pela regra nova. As duas fichas estão limpas: `em_aberto_brl = 0`, piso
`livre` e nenhum motivo bloqueador.
- `01db6815…` v1: 100/7, risco baixo, com `prazo_honrado_nao_positivo`, que não está na lista;
- `023a5dfe…` v1: 0/0, risco alto, com `motivos_ausencia` vazio.

Ambas foram aprovadas em 28/11, e a reconfirmação veio na janela esperada. Cron `credito-reducao-auto` `succeeded` a cada 5 min.


## Bloco B corrigido (2026-12-02) — migration `20261202235000_credito_r2_bloco_b_ficha_sombra.sql`

Uma migration recria `public.credito_ficha` e `private.credito_sombra_avaliar` a partir do corpo de **prod**
(pré-flight `pg_get_functiondef` via psql-ro; md5 prosrc `2b710b60…` e `c9e700ab…`, guardados no `$guarda$`).

| Achado | Correção |
|---|---|
| B3 ficha | faturamento 0 com fonte sem cobertura (CR defasado/nunca sincronizado numa empresa com par) ⇒ `NULL` + motivo `faturamento_sem_cobertura`. Positivo com fonte defasada segue (piso observado). Estado e tetos não mudam (0 e NULL já davam `historico_inconclusivo`) |
| B3 sombra | `exposicao_titulos_brl` ⇒ `NULL` quando `v_indet > 0` (a faixa já era amarelo `exposicao_indeterminada`; coluna NULLable; `usoPosPedido` do front já trata `null`) |
| B2 | frescor do CR compara `now() - max(last_sync_at) <= 48 h` (bruto); `horas` segue arredondado só na exibição |
| B5 | `prazo_nunca_honrado` exige 0 parcela pontual **e** 0 sem vencimento. Pontual sem emissão ⇒ `prazo_honrado_indeterminado`, campo NULL, **teto 7** (desconhecido não ganha o 28 do ausente) |
| B4 | parcela paga sem vencimento entra com atraso NULL: conta em `n_parcelas_pagas_365d` e deixa `pct_valor_atrasado`/p50/p80 NULL (⇒ `valor_pago_indeterminado`, sem evidência) |

**Alcance em prod (psql-ro 02/12 23:4x UTC): 0 caso em cada achado.** 0 baixa 365 d de título RECEBIDO sem
vencimento (B4) · 0 com vencimento e sem emissão (B5) · 0 título aberto com saldo indeterminado (B3 sombra) · CR
das 3 empresas a 9–15 h (B2, B3 ficha) · 686 decisões da sombra, 0 `exposicao_indeterminada`. É correção
**latente**: nenhuma ficha, decisão ou vigente muda hoje. Foi feita mesmo assim porque é barata (as 4 correções da
ficha estão numa função só) e fecha a classe "ausente ≠ zero" antes de o enforcement acordar.

**Guarda do alerta Omie (decisão):** a 20261202120000 e a 20261202210000 conferem `md5(avaliar) = c9e700ab…`.
Esta migration muda o avaliar, então **re-aplicar** aquelas duas depois dela aborta na guarda (provado no A1 da
prova; nada é alterado). Na ordem do repo (DR/replay) elas rodam antes e passam. Aceito e documentado, sem
recriar as funções do alerta aqui.

**Prova:** `db/test-credito-r2-bloco-b.sh` (registrada em `db/nucleo-ci.d/`). Cadeia real (base do alerta-codex +
220000 → 230000 → 092000 + alerta 120000/210000), G0 repo = prod, guarda, idempotência, 15 asserts de cenário e ACL
e 17 sabotagens (uma camada por vez, controle verde na mesma invocação), em `LC_ALL=C` e `pt_BR.UTF-8`.

**Codex no diff** (`gpt-6.2-astra·max`, 864 s): 0 P0, 4 P1, 3 P2. Corrigidos na mesma migration:
- sync com `last_sync_at` no **futuro** passava como fresco (idade negativa ≤ 48 h) e, com as outras empresas
  frescas e sem título, dava `novo_comprovado` com teto R$ 5.000 / 28 d ⇒ agora `0 ≤ idade ≤ 48 h`;
- `exposicao_reservas_brl` numérica com PV do grupo sem reserva da versão corrente (`v_pv_indet`) ⇒ `NULL` (a fila
  mostrava "10%" sem conhecer a exposição);
- baixa com data futura contava nas parcelas pagas ⇒ `data_baixa_final <= hoje`;
- histórico misto (à vista + pontual sem emissão) só registrava `prazo_honrado_nao_positivo` ⇒ registra também
  `prazo_honrado_indeterminado`;
- a prova: manifesto com a contagem real (49), SC2015 no `restaura`, corretiva 090000 na cadeia, faixa da sombra com
  limite vigente (o resíduo segura em amarelo; a sabotagem que libera verde fica vermelha), controle do p80.

**Aceito e documentado (P1):** com B4, um vigente aprovado como `sem_evidencia` (sem baixa) que hoje tem uma baixa
pontual e outra sem vencimento volta a ter ficha `sem_evidencia`, igual à aprovada, e a reconfirmação pode
renovar a frescura (a ficha antiga marcava evidência e recusava por `ficha_mudou:risco_forcado`). Não muda decisão:
a sombra dá amarelo `risco_sem_evidencia` para todo vigente `sem_evidencia`, e nada fica verde. O efeito é adiar a
próxima revisão da IA de um limite que já está sem evidência. Isso entra na mesma régua da proposta B1 (renovar
com dado indeterminado) e fica para a decisão do founder. O redutor não é exercido pela prova (só a ficha e o avaliar).

**Ficou de fora (anotado, sem mudança):**
- O gate dormente `private.credito_avaliar_reservar` grava a mesma soma parcial com `v_indet > 0` em
  `credito_decisao_pedido` (mesma classe do B3; enforcement dormente, 0 linha). Corrigir antes de acordar o enforcement.
- **B1** (renovar com `em_aberto_brl = null`) é régua: proposta abaixo, para o founder decidir.
- **B6** latente (0 exceções de crédito em prod). **P2-7** é perda de recall com o enforcement dormente.
- **B7** sem efeito (o writer recusa teto ausente); não mexido.

**Aplicado em prod (2026-12-03 ~00:45 UTC):** #4424 mergeado (squash `0bc0f3d0`), `bun run db:aplicar` com recibo
**#1705** (sha256 `bbd330d6…`; ensaio ok antes). Validação por fora (psql-ro): `credito_ficha` md5 `2f1be84d…` e
`credito_sombra_avaliar` md5 `f4525db8…`, ACL de prod preservado (ficha: postgres + service_role; avaliar: postgres),
SECURITY DEFINER mantido. Sem edge e sem Publish.

**Proposta B1 (aguardando decisão):** o writer da reconfirmação (`private.credito_reconfirmar_limite`) passaria a
**não** renovar a frescura quando a ficha do dia tem `em_aberto_brl = null` (motivo `exposicao_indeterminada`),
independentemente da regra E2 de 15 d. Efeito: o vigente envelhece e volta à IA/founder em vez de renovar às cegas.

**B1 aprovado pelo founder (2026-12-03 ~01:00 UTC)** — entregue na seção seguinte.


## B1 + gate dormente (2026-12-03) — migration `20261203014000_credito_r2_b1_reconfirmacao_gate.sql`

Uma migration recria `private.credito_reconfirmar_limite` e `private.credito_avaliar_reservar` a partir do corpo de
**prod** (pré-flight `pg_get_functiondef` via psql-ro, 03/12 01:3x UTC; diff vazio contra o repo; md5 prosrc
`6bc334a5…` e `379d2409…`, guardados no `$guarda$`; novos `95f3815c…` e `a7c216ae…`).

| Achado | Correção |
|---|---|
| **B1** (aprovado) | o writer da reconfirmação **não** renova a frescura quando a ficha do dia tem `em_aberto_brl` nulo ou ausente, ou `motivos_ausencia` com `exposicao_indeterminada`, `valor_pago_indeterminado`, `prazo_honrado_indeterminado` ou `faturamento_sem_cobertura` ⇒ motivo `ficha_indeterminada:<lista ordenada>`. `motivos_ausencia` ausente/não-array ⇒ `ficha_sem_chave:motivos_ausencia`. Motivo fora da lista segue reconfirmando (precisão). Fecha também o P1 aceito no #4424 (vigente `sem_evidencia` reconfirmado com B4) |
| Gate dormente | `credito_avaliar_reservar` grava e devolve `exposicao_titulos_brl = NULL` quando `v_indet > 0` (antes a soma parcial). O gate lê reservas de `credito_reserva` (não há PV sem reserva como na sombra) ⇒ sem equivalente a `v_pv_indet`. E a régua de `v_indet` passa a ser a da sombra e do redutor (saldo ausente **ou** `PAGTO PARCIAL` sem saldo positivo): antes o parcial zerado somava 0 e o gate dava verde e reservava; agora amarelo `exposicao_indeterminada` (Codex diff P1) |

**Só o writer muda.** O redutor já entrega a ficha do dia inteira (mesmo snapshot, sob o lock do grupo) e o motivo
da recusa chega à trilha em `credito_reducao_verificacao.detalhes->'reconfirmacao'->>'motivo'`. Medido na prova: no
redutor, `faturamento_sem_cobertura` sempre chega junto do aviso `sync_defasado` (que já barra antes); o writer barra
sozinho quando chamado com essa ficha e sem aviso (defesa em profundidade).

**Alcance em prod (psql-ro 03/12 01:3x UTC, superconjunto global): 0.** 0 título aberto com saldo indeterminado · 0
parcela paga 365 d sem vencimento · 0 pontual sem emissão · CR das 3 empresas dentro de 48 h · 0 linha em
`credito_decisao_pedido` · 0 reconfirmação. Correção **latente**: nenhum vigente nem decisão muda hoje.

**Prova:** `db/test-credito-r2-b1.sh` (registrada em `db/nucleo-ci.d/`, 59 PASS). Cadeia real do bloco B + a
235000, G0 repo = prod, guarda, idempotência; writer direto (controle reconfirma; cada sinal recusa; lista ordenada;
chave ausente, nula ou em texto; precisão), **ficha real pelo redutor** (controle que reconfirma de verdade com
origem = ficha real; o caso P1 do #4424 com origem igual; PAGTO PARCIAL sem saldo; B5; sem cobertura) e o gate
(controle 50 ⇒ NULL na linha e no retorno, sem reserva); 14 sabotagens, uma camada por vez, controle verde na mesma
invocação, erro de SQL invalida a sabotagem, em `LC_ALL=C` e `pt_BR.UTF-8`.

**Codex no diff** (`gpt-6.2-astra·max`, 652 s): REPROVA, com 1 P1, 4 P2 e 2 P3. Corrigidos na mesma migration ou prova:
- **P1** a régua de `v_indet` do gate (só `saldo IS NULL`) deixava um `PAGTO PARCIAL` com saldo zero liberar verde e
  reservar ⇒ régua da sombra;
- **P2** o controle E0 passava com uma recusa real (`ficha_mudou`) ⇒ agora exige `reconfirmado=true` e a linha da
  versão vigente; e a F4 ficava vermelha só pelo texto ⇒ E2 isola `valor_pago_indeterminado` com origem igual;
- **P2** a F7 ficava vermelha por exceção SQL e a chave ausente não tinha teste ⇒ R4c, mutação que só deixa passar a
  chave ausente, e erro de SQL invalida a sabotagem;
- **P3** C1 sem `service_role` no gate e `SECURITY DEFINER` sem sabotagem ⇒ completado (F14, md5 preservado).

**Fora daqui (anotado, sem mudança):**
- **P2** `PAGTO PARCIAL` com `valor_recebido` NULL vira saldo = valor de face na origem (sync/`credito_sinais_grupo`),
  e a ficha sai sem `exposicao_indeterminada`. É o lado conservador para o limite (decisão anterior: "superestima =
  lado seguro"); o dano é certificar exposição como medida e renovar a frescura. Corrigir na ORIGEM do sinal (ficha,
  redutor e avaliadores juntos) é outra entrega.
- **P2 de ativação** no gate: `autorizado` e `reserva_existente` vêm antes de `v_indet` e dão verde com exposição
  desconhecida. Precedência herdada; enforcement dormente. Rever antes de acordar o enforcement.
- **P3** `faturamento_indeterminado` fora da lista B1 aprovada: pode renovar um vigente 0/0 (os tetos impedem valor ou
  prazo positivo). Efeito: adiar a revisão da IA. Fica para o founder se a frescura também deve devolver esse caso.

**Delta do Codex** (2ª rodada, sobre as correções): REPROVA só pela prova, com 2 lacunas fechadas no mesmo PR:
- a F4 ficava vermelha só pela mudança de texto ⇒ `sabota_libera`, que exige `reconfirmado=true` e 1 linha gravada
  com o vigente `sem_evidencia` do caso #4424;
- o detector de erro SQL casava só `ERROR:` e o pt_BR imprime `ERRO:` ⇒ regex `ERRO(R)?:`.
Sem 3ª rodada: a evidência das duas correções é a suíte (59 PASS, 14/14 sabotagens em C e pt_BR).

**Aplicada em prod** em 03/12 por `bun run db:aplicar` (founder autorizou no chat), depois do merge do #4430
(`b3a70ade0`). sha256 `d5a842ba…f9a6aa` = o do ensaio e o da main, tentativa/recibo **#1707**, `exit 0`.
Pré-voo colado: md5 de prod ainda `6bc334a5…`/`379d2409…`. Validação por fora (psql-ro, outra conexão, pós-commit):
`credito_reconfirmar_limite` `95f3815c…` e `credito_avaliar_reservar` `a7c216ae…`, ambas `prosecdef=t`, ACL
`{postgres=X/postgres}`, sem EXECUTE para `anon`/`authenticated`.
