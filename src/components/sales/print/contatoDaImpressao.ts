// Contato do cliente na folha de /sales/print, lido NO CLIQUE de imprimir (revisão final /sales, P2-3).
// `contato_cliente_operacional` grava ledger LGPD a cada leitura: antes a tela o lia ao abrir e a cada troca de
// data, DUAS vezes (snapshot do pedido + mapa por cliente), inclusive para pedidos de dias vizinhos da janela da
// query. Agora: UMA leitura por tipo de objeto, só dos pedidos/OS que vão ao papel.
import { supabase } from '@/integrations/supabase/client';
import { lerContatoOperacional, type ContatoOperacional } from '@/lib/contato-cliente';

export interface PedidoParaContato {
  id: string;
  _company: string;
  customer_user_id?: string | null;
  user_id?: string | null;
}

export interface ContatoDoPedido {
  documento: string | null;
  telefone: string | null;
  endereco: string | null;
}

export interface ContatoDaImpressao {
  porPedido: Map<string, ContatoDoPedido>;
  /** Clientes cuja consulta do endereço no Omie FALHOU — a via sai sem endereço e a equipe é avisada. */
  enderecosOmieSemLeitura: number;
}

type Endereco = ContatoOperacional['enderecos'][number];

function enderecoLocal(e: Endereco | undefined): string | null {
  if (!e) return null;
  return `${e.street}, ${e.number}${e.complement ? ' - ' + e.complement : ''} – ${e.neighborhood}, ${e.city}/${e.state} – CEP: ${e.zip_code}`;
}

const clienteDe = (p: PedidoParaContato) => p.customer_user_id || p.user_id || '';

/**
 * Lê o contato dos pedidos que VÃO ao papel. Falha da RPC LANÇA (a folha sem documento/endereço não sai calada);
 * falha do endereço Omie (fallback de quem não tem endereço local) só é CONTADA.
 */
export async function lerContatoDaImpressao(
  pedidos: ReadonlyArray<PedidoParaContato>,
  codigoOmiePorCliente: ReadonlyMap<string, number>,
): Promise<ContatoDaImpressao> {
  const venda = pedidos.filter((p) => p._company !== 'afiacao');
  const os = pedidos.filter((p) => p._company === 'afiacao');
  const [snapVenda, snapOs] = await Promise.all([
    lerContatoOperacional('pedido', venda.map((p) => p.id), 'impressao_pedido'),
    lerContatoOperacional('ordem_servico', os.map((p) => p.id), 'lista_os'),
  ]);
  const doPedido = (p: PedidoParaContato) => (p._company === 'afiacao' ? snapOs : snapVenda).get(p.id);

  // Dado do CLIENTE (documento, telefone, endereços): de qualquer linha lida do mesmo cliente.
  const porCliente = new Map<string, ContatoOperacional>();
  for (const c of [...snapVenda.values(), ...snapOs.values()]) porCliente.set(c.customer_user_id, c);
  const doCliente = (p: PedidoParaContato) => doPedido(p) ?? porCliente.get(clienteDe(p));

  // Endereço do Omie só para quem vai ao papel sem o endereço do pedido nem endereço local.
  const pedidoDeVendaPorCliente = new Map<string, string>();
  for (const p of venda) if (clienteDe(p) && !pedidoDeVendaPorCliente.has(clienteDe(p))) pedidoDeVendaPorCliente.set(clienteDe(p), p.id);
  const faltaEndereco = new Set<string>();
  for (const p of pedidos) {
    const cid = clienteDe(p);
    if (!cid || doPedido(p)?.pedido_endereco) continue;
    if (!enderecoLocal(doCliente(p)?.enderecos[0])) faltaEndereco.add(cid);
  }
  const enderecoOmie = new Map<string, string>();
  let falhas = 0;
  for (const cid of faltaEndereco) {
    const codigoCliente = codigoOmiePorCliente.get(cid);
    if (!codigoCliente) continue;
    // Fora da carteira, a edge mascara o endereço Omie; o pedido impresso abre pela exceção operacional
    // (ledger), e só se o documento do pedido casar com o da Omie.
    const pedidoId = pedidoDeVendaPorCliente.get(cid);
    try {
      const { data, error } = await supabase.functions.invoke('omie-cliente', {
        body: {
          action: 'consultar_cliente',
          codigo_cliente: codigoCliente,
          ...(pedidoId ? { operacional: { objeto_tipo: 'pedido', objeto_id: pedidoId, motivo: 'impressao_pedido' } } : {}),
        },
      });
      if (error) { falhas++; continue; }
      // Resposta mascarada (fora da carteira, sem exceção) não tem rua: não imprime só cidade/UF como se fosse o
      // endereço de entrega (Codex P2) — a via fica "sem endereço".
      if (data?.cliente?.endereco) {
        const c = data.cliente;
        enderecoOmie.set(cid, [
          c.endereco,
          c.endereco_numero ? `nº ${c.endereco_numero}` : '',
          c.complemento,
          c.bairro ? `– ${c.bairro}` : '',
          c.cidade && c.estado ? `${c.cidade}/${c.estado}` : '',
          c.cep ? `CEP: ${c.cep}` : '',
        ].filter(Boolean).join(', '));
      }
    } catch (e) {
      console.warn('[sales/print] endereço do Omie não carregou para', cid, e);
      falhas++;
    }
  }

  const porPedido = new Map<string, ContatoDoPedido>();
  for (const p of pedidos) {
    const proprio = doPedido(p);
    const cli = doCliente(p);
    porPedido.set(p.id, {
      documento: proprio?.pedido_documento || cli?.document || null,
      telefone: proprio?.pedido_telefone || cli?.phone || null,
      endereco: proprio?.pedido_endereco || enderecoLocal(cli?.enderecos[0]) || enderecoOmie.get(clienteDe(p)) || null,
    });
  }
  return { porPedido, enderecosOmieSemLeitura: falhas };
}
