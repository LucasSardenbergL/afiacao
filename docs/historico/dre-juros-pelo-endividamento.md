# DRE: juros da parcela de empréstimo pelo cadastro de Endividamento (edge v1.37)

> 2026-12-27. Sem migration. Edge `omie-financeiro` + Publish.

**Problema.** Os 51 snapshots provisórios de 2026 tinham em comum `fora_dre` com composição pendente: o Omie lança a
parcela inteira em "Pagamento de Empréstimos" (`2.05.03`) e não separa os juros. O cadastro de Endividamento já guardava
amortização e juros por parcela, mas nenhuma edge o lia (e estava vazio).

**Regra.** Título e parcela casam por empresa, total em centavos e vencimento a até 7 dias, só quando há exatamente um
candidato de cada lado. O casamento olha TODOS os títulos `2.05.03` da empresa, não só os do mês: um segundo título igual
no mês vizinho também torna o par ambíguo. Casou → juros em `despesas_financeiras`, principal em `nao_resultado`.

**O que fica pendente de propósito:** sem cadastro, ambíguo, parcela `estimado`, juros 0, amortização + juros ≠ total, valor
do mês diferente da parcela e extrato sem título. Rateio seria número inventado.

**O que o Codex achou (duas rodadas), tudo corrigido antes do PR:**

- Título ausente do Omie ganhava juros definitivos → vetado, mas segue contando como candidato ambíguo.
- Dívida declarada fora do contas a pagar casava com pagamento avulso igual → vetada.
- **Caixa:** o plano por baixa recompõe o valor de face, então baixa de R$ 950 (desconto) ou R$ 1.015 (mora) chegava como
  R$ 1.000 e abria. Agora só abre se as baixas bancárias somam o documento exato.
- Empréstimo entre empresas do grupo viraria despesa só na devedora, sem receita na credora → vetado.
- O título podia mudar entre a leitura do mês e a do cadastro → vencimento e documento são reconferidos.
- Orçamento: o detalhe por categoria não via os juros (a categoria segue `fora_dre` no mapa) → componente próprio, lido do
  snapshot. Ponto de equilíbrio: o texto dizia "amortização" para o que passou a ser só juros.
- Segunda rodada (3 P1, 3 P2): fornecedor sem código escapava do veto do grupo; mora lançada numa baixa sem `nCodBaixa`
  escapava da soma (agora o líquido da ótica também tem de bater); a emissão podia mudar entre leituras e contar os juros em
  dois meses; `lerDetalhamentoDre` descartava `parcelas_divida` antes de chegar ao orçamento; a visão por fornecedor sai de
  cena quando há juros separados; o percentual do ponto de equilíbrio nomeava a base errada.
- App antigo grava juros em branco como 0 → juros 0 não abre, em qualquer ordem de deploy.

**Fora do escopo:** parcelamento de impostos (`2.06.*`). O principal ali é tributo; se ele já foi despesa no mês de origem
é pergunta para o contador. Enquanto isso, meses com esse parcelamento seguem provisórios.

**Limites conhecidos.** Na competência os juros caem no mês da EMISSÃO do título, como todo o resto do DRE; nos contratos
medidos o Omie emite uma parcela por mês, com antecedência de até ~110 dias, e poucas fogem disso. A tela gravava juros em
branco como 0; agora exige o valor. Empréstimo sem juros de verdade continua provisório. O credor não é conferido: o Omie
não traz o nome, então um avulso de mesmo valor e data casaria se a parcela verdadeira ainda não estivesse no Omie. Cadastrar não recalcula: o cron refaz a
competência de 13 meses, mas o caixa só do mês corrente e do anterior.
