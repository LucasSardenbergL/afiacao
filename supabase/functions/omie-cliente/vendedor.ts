// Consistência do vendedor do cliente entre as contas Omie (ação `validar_vendedor`). Puro (sem rede).
//
// Compara por NOME normalizado (os códigos diferem por conta). Conta SEM vendedor no cadastro
// (codigo_vendedor null) fica FORA: o autocadastro em Colacor/Afiação nasce sem vendedor, e contá-la
// como nome "" bloqueava o pedido com "Vendedor divergente" sem nada a corrigir (2026-12-06).
// Código presente com nome ilegível (falha do ListarVendedores) CONTINUA contando como "" — não dá para
// afirmar consistência sem ler o nome (fail-closed); a mensagem da divergência diz "tente de novo".
export interface VendedorNaConta {
  codigo_vendedor: number | null;
  nome_vendedor: string | null;
}

export function consistenciaVendedores(encontrados: readonly VendedorNaConta[]): boolean {
  const comVendedor = encontrados.filter((r) => r.codigo_vendedor != null && r.codigo_vendedor !== 0);
  const nomes = new Set(comVendedor.map((r) => (r.nome_vendedor || "").trim().toLowerCase()));
  return nomes.size <= 1;
}
