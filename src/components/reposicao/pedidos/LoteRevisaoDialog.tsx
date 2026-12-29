import { useEffect, useMemo, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, CheckCircle2, Loader2, XCircle } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useMutationComRegistro } from '@/components/execucoes/useMutationComRegistro';
import { exigirEscritaCompras, usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';
import { useAuth } from '@/contexts/AuthContext';
import {
  aprovarLote,
  contarDesfechos,
  lerLote,
  montarRevisao,
  type AvisoAoFornecedor,
  type Desfecho,
  type PedidoRevisado,
  type ResultadoDoLote,
} from './aprovar-lote';
import { rotuloOrigemCondicao } from './condicao-padrao';
import { EMPRESA, formatBRL } from './shared';

const AVISO: Record<AvisoAoFornecedor, string> = {
  portal: 'Vai pelo portal do fornecedor',
  email: 'Fornecedor recebe e-mail',
  equipe: 'A equipe recebe o link do WhatsApp para enviar',
  por_fora: 'Sem e-mail nem WhatsApp cadastrado: você avisa por fora',
};

const DESFECHO: Record<Desfecho, { rotulo: string; cor: string }> = {
  aprovado: { rotulo: 'Aprovado', cor: 'text-status-success' },
  aprovado_conferir: { rotulo: 'Aprovado, confira o envio', cor: 'text-status-warning' },
  recusado: { rotulo: 'Não aprovado', cor: 'text-status-error' },
  incerto: { rotulo: 'Não confirmado', cor: 'text-status-error' },
  nao_processado: { rotulo: 'Não aprovado', cor: 'text-status-error' },
};

/** Ninguém escolheu a condição (o motor grava "à vista" por falta de escolha), ou não há registro de quem escolheu. */
const condicaoSemEscolha = (origem: string | null) => origem === null || origem === 'default_a_vista';

function LinhaResumo({ p, resultado, emCurso }: { p: PedidoRevisado; resultado?: ResultadoDoLote; emCurso: boolean }) {
  return (
    <li className="py-3 space-y-1" data-testid={`lote-pedido-${p.id}`}>
      <div className="flex items-baseline justify-between gap-3">
        <span className="font-medium">
          {p.fornecedor} <span className="text-xs font-normal text-muted-foreground">#{p.id}{p.grupo ? ` · ${p.grupo}` : ''}</span>
        </span>
        <span className="tabular-nums font-medium whitespace-nowrap">{p.total == null ? 'valor indisponível' : formatBRL(p.total)}</span>
      </div>
      {!p.motivoFora && (
        <>
          <div className="text-sm">
            Pagamento: {p.condicaoDescricao ?? p.condicaoCodigo}{' '}
            {condicaoSemEscolha(p.condicaoOrigem) ? (
              <span className="font-medium text-status-warning">(ninguém escolheu esta condição)</span>
            ) : (
              <span className="text-muted-foreground">({rotuloOrigemCondicao(p.condicaoOrigem ?? '')})</span>
            )}
          </div>
          <div className={p.aviso === 'por_fora' ? 'text-sm font-medium text-status-warning' : 'text-sm text-muted-foreground'}>{AVISO[p.aviso]}</div>
          <details className="text-sm">
            <summary className="cursor-pointer text-muted-foreground">
              {p.itens.length} {p.itens.length === 1 ? 'item' : 'itens'}
            </summary>
            <ul className="mt-1 space-y-0.5 pl-4">
              {p.itens.map((i) => (
                <li key={i.id} className="flex justify-between gap-3">
                  <span>{i.descricao}</span>
                  <span className="tabular-nums whitespace-nowrap text-muted-foreground">
                    {i.qtde} × {i.preco == null ? 'sem preço' : formatBRL(i.preco)}
                  </span>
                </li>
              ))}
            </ul>
          </details>
        </>
      )}
      {p.motivoFora && !resultado && <div className="text-sm text-status-error">Fica fora: {p.motivoFora}</div>}
      {emCurso && (
        <div className="text-sm text-muted-foreground">
          <Loader2 className="inline w-3.5 h-3.5 mr-1 animate-spin" />
          Aprovando…
        </div>
      )}
      {resultado && (
        <div className="text-sm" data-desfecho={resultado.desfecho}>
          <span className={`font-medium ${DESFECHO[resultado.desfecho].cor}`}>
            {resultado.desfecho === 'aprovado' ? (
              <CheckCircle2 className="inline w-3.5 h-3.5 mr-1" />
            ) : resultado.desfecho === 'aprovado_conferir' ? (
              <AlertTriangle className="inline w-3.5 h-3.5 mr-1" />
            ) : (
              <XCircle className="inline w-3.5 h-3.5 mr-1" />
            )}
            {DESFECHO[resultado.desfecho].rotulo}
          </span>
          <span className="text-muted-foreground">: {resultado.mensagem}</span>
        </div>
      )}
    </li>
  );
}

/** Montado só enquanto aberto: cada abertura relê tudo, e desmontar para o lote. */
export function LoteRevisaoDialog({
  marcados,
  onFechar,
  onConcluido,
}: {
  marcados: ReadonlyMap<number, string>;
  onFechar: () => void;
  onConcluido: () => void;
}) {
  const { user } = useAuth();
  const podeEscrever = usePodeEscreverCompras();
  const queryClient = useQueryClient();
  // Fotografado ao abrir: a fila atrás do diálogo se atualiza sozinha e não pode trocar o que está sendo revisado.
  const [alvo] = useState(() => new Map(marcados));
  const [resultados, setResultados] = useState<readonly ResultadoDoLote[]>([]);
  // Trava síncrona: dois cliques no mesmo quadro chegam antes de o botão desabilitar.
  const iniciado = useRef(false);
  const aberto = useRef(true);
  useEffect(() => {
    aberto.current = true;
    return () => {
      aberto.current = false;
    };
  }, []);

  const { data: leitura, isError, isFetching, refetch } = useQuery({
    queryKey: ['pedido-lote-revisao', EMPRESA, [...alvo.keys()]],
    queryFn: () => lerLote([...alvo.keys()], EMPRESA),
    // O que está na tela é o que vira token: nada de recarregar sozinho por baixo de quem lê.
    staleTime: Infinity,
    gcTime: 0,
    refetchOnMount: 'always',
  });
  const revisados = useMemo(() => (leitura && !isError && !isFetching ? montarRevisao(alvo, leitura) : null), [alvo, leitura, isError, isFetching]);
  const entram = useMemo(() => (revisados ?? []).filter((p) => !p.motivoFora), [revisados]);
  const total = entram.reduce((s, p) => s + (p.total ?? 0), 0);
  const semEscolha = entram.filter((p) => condicaoSemEscolha(p.condicaoOrigem)).length;
  const porFora = entram.filter((p) => p.aviso === 'por_fora').length;

  const mutation = useMutationComRegistro<ResultadoDoLote[], readonly PedidoRevisado[]>({
    acao: 'reposicao.aprovar_lote',
    mutationFn: async (pedidos) => {
      exigirEscritaCompras(podeEscrever);
      return aprovarLote(pedidos, {
        usuario: user?.email ?? 'sistema',
        continuar: () => aberto.current,
        onResultado: (r) => setResultados((atual) => [...atual, r]),
      });
    },
    resultadoFalhou: (rs) => rs.some((r) => r.desfecho !== 'aprovado'),
    detalhes: (rs) => ({ marcados: alvo.size, ...contarDesfechos(rs) }),
    onSuccess: (rs) => {
      const n = contarDesfechos(rs);
      const aprovados = n.aprovado + n.aprovado_conferir;
      const resumo = `${aprovados} de ${rs.length} ${rs.length === 1 ? 'pedido aprovado' : 'pedidos aprovados'}`;
      if (n.aprovado === rs.length) toast.success(resumo);
      else if (aberto.current) toast.warning(`${resumo}. Veja o resultado de cada um`);
      else {
        // Sem a tela, o aviso é o único lugar onde o desfecho aparece: diz quais conferir.
        const conferir = rs.filter((r) => r.desfecho !== 'aprovado').map((r) => `${r.fornecedor} #${r.id} (${DESFECHO[r.desfecho].rotulo.toLowerCase()})`);
        toast.warning(`${resumo}. A tela foi fechada no meio do lote. Confira: ${conferir.join('; ')}`, { duration: 30000 });
      }
    },
    onError: (e) => toast.error(`Lote não aprovado: ${e.message}`),
    onSettled: () => {
      queryClient.invalidateQueries({ queryKey: ['pedidos-ciclo'] });
      queryClient.invalidateQueries({ queryKey: ['pedido-itens'] });
      onConcluido();
    },
  });

  const confirmar = () => {
    if (iniciado.current || entram.length === 0) return;
    iniciado.current = true;
    mutation.mutate(entram);
  };
  const rodando = mutation.isPending;
  const terminou = mutation.isSuccess || mutation.isError;

  return (
    <Dialog open onOpenChange={(v) => !v && !rodando && onFechar()}>
      <DialogContent className="max-w-2xl max-h-[85vh] flex flex-col">
        <DialogHeader>
          <DialogTitle>{terminou ? 'Resultado do lote' : 'Revisar antes de aprovar'}</DialogTitle>
          <DialogDescription>
            {rodando
              ? `Aprovando ${Math.min(resultados.length + 1, entram.length)} de ${entram.length}. Não feche esta tela.`
              : 'Aprovar cria o pedido de compra no Omie ou inicia o envio ao portal, um pedido por vez.'}
          </DialogDescription>
        </DialogHeader>

        {isError && !isFetching ? (
          <div className="py-6 text-sm space-y-3" role="alert">
            <p className="text-status-error">Não consegui ler os pedidos marcados. Nada foi aprovado.</p>
            <Button size="sm" variant="outline" onClick={() => void refetch()}>Tentar de novo</Button>
          </div>
        ) : !revisados ? (
          <p className="py-6 text-sm text-muted-foreground" role="status">Lendo os pedidos marcados…</p>
        ) : (
          <>
            {!terminou && (
              <div className="text-sm space-y-1" data-testid="lote-totais">
                <p className="font-medium tabular-nums">
                  {entram.length} de {revisados.length} {revisados.length === 1 ? 'pedido entra' : 'pedidos entram'} · {formatBRL(total)}
                </p>
                {semEscolha > 0 && <p className="text-status-warning">{semEscolha} com condição de pagamento que ninguém escolheu</p>}
                {porFora > 0 && <p className="text-status-warning">{porFora} com fornecedor que você terá de avisar por fora</p>}
              </div>
            )}
            <ul className="divide-y overflow-y-auto min-h-0">
              {revisados.map((p) => {
                const resultado = resultados.find((r) => r.id === p.id);
                return <LinhaResumo key={p.id} p={p} resultado={resultado} emCurso={rodando && !resultado && entram[resultados.length]?.id === p.id} />;
              })}
            </ul>
          </>
        )}

        <DialogFooter>
          {terminou ? (
            <Button onClick={onFechar}>Fechar</Button>
          ) : (
            <>
              <Button variant="outline" onClick={onFechar} disabled={rodando}>Voltar</Button>
              <Button onClick={confirmar} disabled={rodando || entram.length === 0}>
                {rodando && <Loader2 className="w-4 h-4 mr-1 animate-spin" />}
                {rodando ? 'Aprovando…' : `Aprovar e disparar ${entram.length}`}
              </Button>
            </>
          )}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
