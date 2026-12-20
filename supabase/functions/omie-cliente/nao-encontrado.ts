// "O Omie não achou" — a decisão que separa NÃO ENCONTRADO (resposta normal: cadastro novo,
// pesquisa sem resultado) de ERRO (500).
//
// Por que existe: o `ListarClientes` filtrado que não acha nada responde a faultstring de EOF do
// contrato — `ERROR: Não existem registros para a página [1]!` —, e o texto que esta edge procurava
// ("Nenhum registro"/"não encontrado") não aparece nela. Resultado medido em 2026-12-14 (logs da edge):
// todo CPF/CNPJ fora do Omie da Colacor SC virava 500 no `buscar_por_documento`, e o SignupForm só
// avança de etapa quando a consulta dá certo — o cadastro de cliente NOVO travava na 1ª etapa.
//
// O EOF é reconhecido pelo classificador canônico (`_shared/omie-falha.ts`, classe `fim_de_pagina`),
// o mesmo que o import de clientes usa — o texto não é re-digitado aqui. Os marcadores antigos ficam,
// porque não custam nada e alguma variante da API pode usá-los.
import { classificarFaultstring } from "../_shared/omie-falha.ts";

const MARCADORES_LEGADOS = ["Nenhum registro", "não encontrado", "não localizado"];

export function omieNaoEncontrou(texto: string | null | undefined): boolean {
  if (!texto) return false;
  if (classificarFaultstring(texto) === "fim_de_pagina") return true;
  return MARCADORES_LEGADOS.some((m) => texto.includes(m));
}
