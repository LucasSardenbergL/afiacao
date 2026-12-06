import { useMemo, useState } from 'react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { useOfflineMutation } from '@/hooks/useOfflineMutation';
import { track } from '@/lib/analytics';
import {
  conversaoVigente,
  enviarRegistro,
  gerarClientUuid,
  marcacoesValidas,
  montarContagem,
  rascunhoVazio,
  KIND_CONTAGEM,
  MSG_SEM_TABELA,
  type ContagemPayload,
  type ContextoContagem,
  type ErroCampo,
  type RascunhoWp,
} from '@/lib/tint/contagem-wp';
import { registrarContagem, type ResultadoContagem } from '@/lib/tint/contagem-wp-rpc';
import { CardContagemWp } from './CardContagemWp';
import { EstimadoPosContagem } from './EstimadoPosContagem';

type UltimaContagem =
  | { tipo: 'salva'; contagemId: string; wpIds: string[] }
  | { tipo: 'na_fila'; itens: number };

/** Contagem de balcão (§5): parcial (alguns WP), offline pela fila da PWA, estimado só depois de salvar. */
export function FormContagem({ ctx }: { ctx: ContextoContagem }) {
  const [rascunhos, setRascunhos] = useState<Record<string, RascunhoWp>>({});
  const [clientUuid, setClientUuid] = useState(gerarClientUuid);
  const [erros, setErros] = useState<ErroCampo[]>([]);
  const [ultima, setUltima] = useState<UltimaContagem | null>(null);
  const mut = useOfflineMutation<ResultadoContagem, ContagemPayload>({
    kind: KIND_CONTAGEM,
    mutationFn: (p) => registrarContagem(p),
  });

  const agora = useMemo(() => new Date(), []);
  /** WP contável = toda máquina ativa tem tabela altura→ml válida para ele (sem tabela, nunca supor vazio). */
  const contavel = useMemo(() => {
    const s = new Set<string>();
    for (const w of ctx.catalogo) {
      const ok =
        ctx.maquinas.length > 0 &&
        ctx.maquinas.every((m) => {
          const c = conversaoVigente(ctx.conversoes, m, w.tint_corante_id, agora);
          return c !== null && marcacoesValidas(c) !== null;
        });
      if (ok) s.add(w.tint_corante_id);
    }
    return s;
  }, [ctx, agora]);

  const incluidos = ctx.catalogo.filter((w) => rascunhos[w.tint_corante_id]);
  const alternar = (id: string) => {
    setUltima(null);
    setRascunhos((atual) => {
      const novo = { ...atual };
      if (novo[id]) delete novo[id];
      else novo[id] = rascunhoVazio();
      return novo;
    });
  };
  const incluirContaveis = () => {
    setUltima(null);
    setRascunhos((atual) => {
      const novo = { ...atual };
      for (const id of contavel) if (!novo[id]) novo[id] = rascunhoVazio();
      return novo;
    });
  };

  const salvar = async () => {
    const m = montarContagem(new Map(Object.entries(rascunhos)), ctx, clientUuid, new Date());
    if (!m.ok) {
      setErros(m.erros);
      toast.error(`Contagem não salva: ${m.erros.length} pendência(s) — veja em vermelho em cada WP.`);
      return;
    }
    setErros([]);
    const d = await enviarRegistro(m.payload, mut.mutateAsync, 'contagem');
    setClientUuid(d.proximoUuid);
    if (d.erro) {
      toast.error(d.erro.mensagem);
      return;
    }
    track('tint.contagem_registrada', { itens: m.payload.itens.length, fila: d.desfecho === 'na_fila' });
    if (d.resultado) {
      toast.success(`Contagem registrada (${d.resultado.itens} WP).`);
      setUltima({ tipo: 'salva', contagemId: d.resultado.contagem_id, wpIds: m.payload.itens.map((i) => i.tint_corante_id) });
    } else {
      toast.info('Contagem salva no aparelho — vai sincronizar quando a conexão voltar.');
      setUltima({ tipo: 'na_fila', itens: m.payload.itens.length });
    }
    setRascunhos({});
  };

  const errosGerais = erros.filter((e) => e.tint_corante_id === null);

  return (
    <div className="space-y-4">
      {contavel.size === 0 && (
        <p className="rounded-md border border-border p-3 text-sm text-status-warning" data-testid="aviso-sem-tabela">
          {ctx.maquinas.length === 0
            ? 'Nenhuma máquina ativa no depósito — não há canister para ler, e a contagem fica bloqueada.'
            : `Nenhum canister tem ${MSG_SEM_TABELA} válida. A contagem fica bloqueada até as tabelas serem medidas e cadastradas (o canister nunca é suposto vazio). A recarga funciona.`}
        </p>
      )}

      <Card>
        <CardContent className="space-y-3 pt-6">
          <p className="text-sm text-muted-foreground">Escolha os WP que vai contar agora (pode ser só alguns).</p>
          <div className="flex flex-wrap gap-2">
            {ctx.catalogo.map((w) => (
              <Button
                key={w.tint_corante_id}
                type="button"
                size="balcao"
                variant={rascunhos[w.tint_corante_id] ? 'default' : 'outline'}
                aria-pressed={Boolean(rascunhos[w.tint_corante_id])}
                onClick={() => alternar(w.tint_corante_id)}
              >
                {w.wp_codigo}
                {!contavel.has(w.tint_corante_id) && <span className="ml-1 text-xs opacity-70">(sem tabela)</span>}
              </Button>
            ))}
          </div>
          {contavel.size > 0 && (
            <Button type="button" size="balcao" variant="secondary" onClick={incluirContaveis}>
              Contar todos os contáveis ({contavel.size})
            </Button>
          )}
        </CardContent>
      </Card>

      {incluidos.map((w) => (
        <CardContagemWp
          key={w.tint_corante_id}
          wp={w}
          rascunho={rascunhos[w.tint_corante_id]}
          ctx={ctx}
          agora={agora}
          erros={erros.filter((e) => e.tint_corante_id === w.tint_corante_id)}
          onChange={(nr) => setRascunhos((atual) => ({ ...atual, [w.tint_corante_id]: nr }))}
          onRemover={() => alternar(w.tint_corante_id)}
        />
      ))}

      {errosGerais.map((e) => (
        <p key={e.campo} className="text-sm text-status-error">
          {e.mensagem}
        </p>
      ))}

      {incluidos.length > 0 && (
        <Button type="button" size="balcao" className="w-full sm:w-auto" disabled={mut.isPending} onClick={() => void salvar()}>
          {mut.isPending ? 'Salvando…' : `Salvar contagem (${incluidos.length} WP)`}
        </Button>
      )}

      {ultima?.tipo === 'na_fila' && (
        <p className="rounded-md border border-border p-3 text-sm text-status-info">
          Contagem de {ultima.itens} WP salva no aparelho. Ela vai para o banco quando a conexão voltar; o estimado
          aparece depois do envio.
        </p>
      )}
      {ultima?.tipo === 'salva' && <EstimadoPosContagem contagemId={ultima.contagemId} wpIds={ultima.wpIds} />}
    </div>
  );
}
