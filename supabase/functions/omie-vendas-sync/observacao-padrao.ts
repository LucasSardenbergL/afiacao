// O TEXTO PADRÃO da observação do PV (`obs_venda`) por conta — o que a criação e a edição mandam ao Omie quando o
// vendedor não deu observação (`observacao || obs_prefix`). Na Oben é o recibo fiscal fixo (E-PTA-RE), que o cupom já
// imprime sozinho (`isOben`): voltando do Omie como "nota", ele sairia DUAS vezes no papel.
//
// Separado do index.ts para o texto REAL ser testável no Deno (recibo-da-releitura_test.ts) — o teste com um padrão
// sintético passava verde com o texto da conta errada.

export const OBS_PREFIX = {
  colacor: "Pedido de venda via App Colacor",
  oben: `Pedido de venda via App Oben\n\nRECIBO DE ENTREGA DE VENDA NÃO PRESENCIAL\nE-PTA-RE Nº: 45.000035717-51 / OBEN COMÉRCIO LTDA.\nTRANSPORTADORA: Transporte próprio: Oben Comercio\nDeclaro que recebi as mercadorias constantes dessa Nota Fiscal, e que as mercadorias se destinam a uso e consumo, e que estão em perfeito estado e conferem com pedido feito no âmbito do comércio de telemarketing ou eletrônico e que foram recebidas no local por mim no local indicado acima.\nCPF/CNPJ:___________________________________\nDATA DA ENTREGA:___/__/____\nNome/ASSINATURA:_________________________________________________`,
} as const;

/**
 * Todo texto padrão que já foi ao Omie por esta conta, o vigente primeiro. Na Oben, até 06/04/2026 a 1ª linha dizia
 * "via App ColaCor" (medido em prod 2026-12-01: 5 PVs com o texto exato, 2 com "Cor: …" anexado) — sem ele na lista,
 * liberar um desses PVs gravava o recibo fiscal inteiro como nota (leva 10, P3 da revisão da leva 9).
 */
export function padroesDaConta(account: "oben" | "colacor"): readonly string[] {
  if (account === "colacor") return [OBS_PREFIX.colacor];
  const antigo = OBS_PREFIX.oben.replace(/^Pedido de venda via App Oben/, "Pedido de venda via App ColaCor");
  return [OBS_PREFIX.oben, antigo];
}
