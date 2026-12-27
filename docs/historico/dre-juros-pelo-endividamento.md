# DRE: juros da parcela de empréstimo pelo cadastro de Endividamento (edge v1.37)

> 2026-12-27. Sem migration. Edge `omie-financeiro` + Publish.

**Problema.** Os 51 snapshots provisórios de 2026 tinham em comum `fora_dre` com composição pendente: o Omie lança a
parcela inteira em "Pagamento de Empréstimos" (`2.05.03`) e não separa os juros. O cadastro de Endividamento já guardava
amortização e juros por parcela, mas nenhuma edge o lia (e estava vazio).

**Regra.** Título e parcela casam por empresa, total em centavos e vencimento a até 7 dias, só quando há exatamente um
candidato de cada lado. O casamento olha TODOS os títulos `2.05.03` da empresa, não só os do mês: um segundo título igual
no mês vizinho também torna o par ambíguo. Casou → juros em `despesas_financeiras`, principal em `nao_resultado`.

**O que fica pendente de propósito:** sem cadastro, ambíguo, parcela `estimado`, amortização + juros ≠ total, valor do mês
diferente da parcela (parcial, desconto, mora) e extrato sem título. Rateio seria número inventado.

**Fora do escopo:** parcelamento de impostos (`2.06.*`). O principal ali é tributo; se ele já foi despesa no mês de origem
é pergunta para o contador. Enquanto isso, meses com esse parcelamento seguem provisórios.

**Limites conhecidos.** Na competência os juros caem no mês da EMISSÃO do título, como todo o resto do DRE; nos contratos
medidos o Omie emite uma parcela por mês, com antecedência de até ~110 dias, e poucas fogem disso. A tela gravava juros em
branco como 0; agora exige o valor (0 explícito quando não há juros). Cadastrar não recalcula: o cron refaz a
competência de 13 meses, mas o caixa só do mês corrente e do anterior.
