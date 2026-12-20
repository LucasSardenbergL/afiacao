# Conciliação bancária — F2: fila de leitura (2026-12-12)

> Entrega: migration `20261212220000_banco_conciliacao_f2.sql` + prova `db/test-banco-conciliacao-f2.sh`.
> Origem: [diagnóstico](../conciliacao-diagnostico.md) (§4.3 regras, §5 esquema, §7 regra R1) e a F2 do
> [spec](../superpowers/specs/2026-11-20-integracao-bancaria-itau-design.md) (§4b invariantes).
> **Fora do escopo:** UI, qualquer escrita no Omie (F3) e LLM.

## O que existe

| Objeto | Papel |
|---|---|
| `banco_conciliacao` | estado por linha do extrato (UNIQUE por linha). Escritor único: a RPC. `decidido_*` congela a linha (a fila humana vem depois) |
| `banco_conciliacao_baixa` | vínculo linha ↔ `omie_ncodbaixa`, **UNIQUE (company, omie_ncodbaixa)**: a mesma baixa nunca sustenta duas linhas (spec §4b.3). É a 5ª tabela, fora das 4 do §5 do diagnóstico, porque o grupo-soma tem N baixas por linha e a exclusividade precisa ser estrutural |
| `banco_contraparte_apelido` | CPF/CNPJ (só dígitos) → `socio` / `intragrupo` / `cliente` / `fornecedor` / `banco`. Leitura só para **master**. Nenhuma role da API escreve: o seed é do founder |
| `banco_regra` | regras de padrão versionadas (uma versão ativa por código). Seed v1: `R1_SOCIO_RETIRADA`, `R1_SOCIO_ENTRADA`, `DESCONTO_DUPLICATAS`, `TARIFA`, `IOF`, `DARF_ESTORNO`, `CAPITAL_GIRO` |
| `banco_conciliacao_evento` | log append-only (trigger barra UPDATE/DELETE/TRUNCATE): uma linha por mudança de estado, regra ou alvo |
| `banco_conciliacao_classificar(company, banco_conta_id, inicio, fim)` | SECURITY DEFINER, gate `fin_user_can_access` (ou `service_role`, ou `postgres` no SQL Editor). Lê só tabelas locais |

**Ordem por linha (a primeira que casar vence):** contraparte (R1) → antes_busca (desconto, tarifa, IOF) →
par DARF/estorno → baixa existente (exata; ±3 dias; grupo de 2–3 baixas com combinação **única**) → título
em aberto **único** com referência verificável → depois_busca (giro) → aproximado (só sugestão) → sem candidato.
O CPF do sócio (qualquer documento do texto, não só o único) sai de toda busca. Baixa candidata = a mesma regra v1 do realizado de `banco_extrato_omie_dia`
(ótica `CONTA_CORRENTE_*`, versão vencedora por `nCodBaixa` antes do filtro de valor, sem título cancelado,
sem ausente do Omie), mais duas exclusões: baixa que o título vigente não sustenta (a regra do DFC realizado:
`nValPago` 0, ou ≥ 2 baixas somando mais que o líquido) e baixa de título já comprometido por `baixa_proposta`
de outra linha. A gravação apaga e regrava as linhas não decididas (troca de título entre linhas não viola o
UNIQUE parcial); `classificado_em` é a última rodada que avaliou a linha.

## Prova

- PG17, migration real aplicada 2× (idempotente): **60 asserts** verdes em `C` e `pt_BR.UTF-8`.
- `--falsificar`: **36 sabotagens**, todas vermelhas no assert certo, com controle verde na mesma invocação.
  Três camadas redundantes apareceram e viraram sabotagem própria: a exclusão do sócio também protege a ordem
  da R1 (só desligando as duas a busca aparece), e o gate da RPC mascara o REVOKE de anon (o ACL é provado
  pelo catálogo); e, sem a exclusão da linha decidida, a rodada aborta no UNIQUE por linha (falha fechada) —
  o congelamento em si é provado desligando as duas camadas juntas.
- **2ª opinião (Codex, 2026-12-13, reasoning high):** 3 P1 + 2 P2, todos procedentes e corrigidos com
  contraexemplo na prova: sócio com dois documentos escapava da exclusão; baixa cancelada que fica no espelho
  voltava a ser candidata; a baixa nascida de uma `baixa_proposta` decidida podia sustentar outra linha; troca
  de título entre duas linhas abortava a rodada (23505); gate aceitava `NULL`, teste ignorava o exit da 3ª
  rodada e a POS quebraria o re-apply depois de uma regra v2. Sem achado sobre vazamento do CPF.
- Entrou no núcleo do CI: `db/nucleo-ci.d/test-banco-conciliacao-f2.txt`.

## Comparação com a prod (Oben, out/2026, 214 linhas reais, rodada no PG17 local)

| Estado / regra | Linhas | R$ | Diagnóstico |
|---|---:|---:|---|
| `ja_registrado` exata | 31 | 200.722 | 32 (uma era R1 por coincidência de valor) |
| `ja_registrado` ±3 dias | 8 | 16.563 | 8 |
| `ja_registrado` grupo | 1 | 1.640 | 10: o motor nativo aceita qualquer subconjunto; aqui só 2–3 baixas com combinação única (precisão > recall) |
| R1 retirada / entrada | 16 / 5 | 97.288 / 32.757 | 16 / 5, idêntico ao §7 |
| tarifa · giro · DARF (pares) · IOF | 23 · 10 · 10 · 2 | 992 · 28.359 · 7.882 · 525 | 23 · 10 · 10 · — |
| desconto não modelado | 78 | 254.798 | 76 (+ estorno de desconto e baixa a crédito) |
| aproximado / grupo ambíguo / sem candidato | 13 / 1 / 16 | 28.915 / 1.310 / 66.157 | — |

As exclusões novas não mudaram nenhum número do piloto (rodado de novo depois da correção). A 2ª rodada
sobre as 214 linhas leva ~180 ms. O `sem_candidato` restante é dominado por `BOLETOS RECEBIDOS`
(15 linhas, R$ 70,7 mil), que só fecha depois de modelar o desconto de duplicatas (diagnóstico §4.3).

## Limites conhecidos

- **Título em aberto quase nunca vira `baixa_proposta` hoje:** `cnpj_cpf` do espelho está vazio em 100% dos
  títulos (diagnóstico §4.4.5). A referência verificável hoje é o apelido `cliente`/`fornecedor` → código do
  cadastro Omie. Sem ele, o título fica de fora: valor sozinho não é evidência.
- **Lançamento de CC avulso (`IncluirLancCC`) não está no espelho:** uma tarifa já lançada à mão no Omie ainda
  aparece como `lancamento_proposto`.
- Juros de conta (`JUROS LIMITE`, `JUROS EXCESSO`) e rendimentos ainda não têm regra: ficam `sem_candidato`.

## Pendências (founder / contabilidade)

1. 🟣 Aplicar a migration (`db:aplicar` em envelope ou SQL Editor). Merge ≠ produção.
2. Seed da linha do sócio em `banco_contraparte_apelido` (CPF real, `tipo='socio'`, fora do repo).
3. Criar no Omie a categoria "Retirada do sócio" nas 3 empresas.
4. Modelagem do desconto de duplicatas; CNPJ dos PIX "OB* CO*"; OFX de Colacor e Colacor SC.

## Depois do merge (2026-12-13)

- F2 aplicada em prod via `db:aplicar` (recibo #1910), validada por psql-ro.
- Apelido do sócio gravado nas 3 empresas sem o CPF literal em SQL/log: o documento veio do próprio extrato,
  identificado por hash. Fila de out/2026 da Oben classificada em prod: 40 / 66 / 108, igual à prova local.
- **R1_SOCIO_RETIRADA v2** (`20261213120000`): a categoria proposta passa a ser **"Distribuição de Lucros"**
  (decisão do founder; nome que já existe no Omie da Colacor, 2.03.76). A v1 fica desativada no histórico.
  Provado no PG17 com as 214 linhas reais (re-apply das duas migrations ok; 16 retiradas → v2) e com
  sabotagem da categoria derrubando a POS. A entrada do sócio segue "Conta corrente do sócio – entrada".
