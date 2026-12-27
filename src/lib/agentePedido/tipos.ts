import { z } from 'zod';

// Espelho do jsonb de public.agente_pedido_fila (migration *_agente_pedido_fila.sql). Forma inesperada LANÇA: a tela
// mostra erro, nunca uma fila vazia que pareça "nada a fazer".
// O banco garante > 0; aqui só o tipo, para um valor minúsculo não derrubar a fila inteira (textoQuantidade avisa).
const quantidade = z.number().nullable();
const pendencia = z.enum(['empresa', 'produto', 'sem_candidato', 'quantidade']).nullable();
const empresa = z.enum(['oben', 'colacor', 'colacor_sc']);

const mensagem = z.object({
  id: z.string(),
  type: z.string(),
  body: z.string().nullable(),
  transcript: z.string().nullable(),
  tem_midia: z.boolean(),
  em: z.string(),
});

const linhaRascunho = z.object({
  id: z.string(),
  tipo: z.enum(['produto', 'servico']),
  codigo: z.string().nullable(),
  descricao: z.string().nullable(),
  trecho: z.string().nullable(),
  quantidade,
  quantidade_sugerida: quantidade,
  pendencia,
});

const linhaSemEmpresa = z.object({
  id: z.string(),
  trecho: z.string().nullable(),
  quantidade,
  quantidade_sugerida: quantidade,
  pendencia,
  candidatos: z.array(z.object({ empresa: z.string(), codigo: z.string().nullable(), descricao: z.string().nullable() })),
});

const entrada = z.object({
  id: z.string(),
  estado: z.enum(['coletando', 'processando', 'processada', 'fechada']),
  resultado: z.enum(['pedido', 'incerto', 'nao_pedido', 'nao_lida']).nullable(),
  motivo: z.string().nullable(),
  primeira_mensagem_em: z.string(),
  ultima_mensagem_em: z.string(),
  telefone_final: z.string(),
  contato_nome: z.string().nullable(),
  cliente: z
    .object({ nome: z.string().nullable(), origem: z.enum(['titular_unico', 'escolha_equipe']), escolhido_em: z.string().nullable() })
    .nullable(),
  mensagens: z.array(mensagem),
  rascunhos: z.array(z.object({ empresa, estado: z.enum(['pendente', 'retirado', 'expirado']), linhas: z.array(linhaRascunho) })),
  sem_empresa: z.array(linhaSemEmpresa),
});

export const filaAgentePedidoSchema = z.object({
  config: z.object({ ativo: z.boolean(), modo: z.string() }),
  total: z.number().int(),
  entradas: z.array(entrada),
  sem_destino: z.number().int(),
  paradas: z.number().int(),
  nao_pedido_de_cliente: z.array(
    z.object({ id: z.string(), cliente: z.string().nullable(), telefone_final: z.string(), em: z.string(), texto: z.string().nullable() }),
  ),
  nao_pedido_de_cliente_total: z.number().int(),
  nao_pedido_sem_cliente: z.number().int(),
  antigas: z.object({
    total: z.number().int(),
    por_telefone: z.array(z.object({ telefone_final: z.string(), cliente: z.string().nullable(), mensagens: z.number().int() })),
  }),
  nao_lidas_enquanto_desligado: z.number().int(),
});

export type FilaAgentePedido = z.infer<typeof filaAgentePedidoSchema>;
export type EntradaFila = FilaAgentePedido['entradas'][number];
export type MensagemFila = EntradaFila['mensagens'][number];
export type RascunhoFila = EntradaFila['rascunhos'][number];
export type LinhaRascunhoFila = RascunhoFila['linhas'][number];
export type LinhaSemEmpresaFila = EntradaFila['sem_empresa'][number];

/** Lê a resposta da RPC. Forma inválida lança com o caminho do campo, sem o valor (é conteúdo do cliente). */
export function lerFila(dado: unknown): FilaAgentePedido {
  const r = filaAgentePedidoSchema.safeParse(dado);
  if (r.success) return r.data;
  throw new Error(`Resposta inesperada da fila (${r.error.issues[0]?.path.join('.') || 'raiz'})`);
}
