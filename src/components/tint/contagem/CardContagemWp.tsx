import { X } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import {
  chaveMaquina,
  conversaoVigente,
  formatarLitros,
  limiteChegouMl,
  marcacoesValidas,
  problemaDaLeitura,
  MAX_LATAS,
  ROTULO_SOBRA,
  type ContextoContagem,
  type ErroCampo,
  type RascunhoWp,
  type WpCatalogo,
} from '@/lib/tint/contagem-wp';
import { Contador } from './Contador';

interface CardContagemWpProps {
  wp: WpCatalogo;
  rascunho: RascunhoWp;
  ctx: ContextoContagem;
  agora: Date;
  erros: ErroCampo[];
  onChange: (r: RascunhoWp) => void;
  onRemover: () => void;
}

/**
 * Um WP na contagem: latas lacradas, sobra em quartos de GL, a leitura do canister de cada máquina (o ml que a
 * máquina mostra, ou a altura, conforme a calibração dela) e o "chegou" (§5.1).
 */
export function CardContagemWp({ wp, rascunho: r, ctx, agora, erros, onChange, onRemover }: CardContagemWpProps) {
  const id = wp.tint_corante_id;
  const livro = ctx.aCaminho?.get(id) ?? null;
  const limite = limiteChegouMl(ctx, id);
  const perguntaChegou = limite === null || limite > 0;
  const set = (parcial: Partial<RascunhoWp>) => onChange({ ...r, ...parcial });

  return (
    <Card data-testid={`contagem-wp-${wp.wp_codigo}`}>
      <CardHeader className="flex flex-row items-center justify-between space-y-0 pb-2">
        <CardTitle className="text-lg">{wp.wp_codigo}</CardTitle>
        <Button type="button" variant="ghost" size="touch" onClick={onRemover} aria-label={`Tirar ${wp.wp_codigo} da contagem`}>
          <X className="h-5 w-5" />
        </Button>
      </CardHeader>
      <CardContent className="space-y-4">
        <div className="flex flex-wrap gap-6">
          <Contador id={`${id}-qt`} rotulo="Latas QT lacradas" valor={r.latasQt} max={MAX_LATAS} onChange={(v) => set({ latasQt: v })} />
          <Contador id={`${id}-gl`} rotulo="Latas GL lacradas" valor={r.latasGl} max={MAX_LATAS} onChange={(v) => set({ latasGl: v })} />
        </div>

        <div className="space-y-1">
          <p className="text-sm text-muted-foreground">Sobra de GL aberto fora da máquina</p>
          <div className="flex flex-wrap gap-2">
            {ROTULO_SOBRA.map((rot, q) => (
              <Button
                key={rot}
                type="button"
                size="balcao"
                variant={r.sobraQuartos === q ? 'default' : 'outline'}
                aria-pressed={r.sobraQuartos === q}
                onClick={() => set({ sobraQuartos: q })}
              >
                {rot}
              </Button>
            ))}
          </div>
        </div>

        {ctx.maquinas.map((m) => {
          const chave = chaveMaquina(m);
          const conv = conversaoVigente(ctx.conversoes, m, id, agora);
          const valor = r.leituras[chave] ?? null;
          const setValor = (v: number | null) => set({ leituras: { ...r.leituras, [chave]: v } });
          const lerDecimal = (bruto: string) => {
            const t = bruto.trim().replace(',', '.');
            if (t === '') setValor(null);
            else if (/^\d+(\.\d+)?$/.test(t)) setValor(Number(t));
          };
          if (conv?.modo === 'ml_maquina') {
            const problema = valor === null ? null : problemaDaLeitura(conv, valor, wp.capacidade_canister_ml);
            return (
              <div key={chave} className="space-y-1">
                <label htmlFor={`${id}-ml-${chave}`} className="text-sm text-muted-foreground">
                  Canister da {m.store_code}: ml que a máquina mostra
                  {wp.capacidade_canister_ml !== null && ` (cabe até ${wp.capacidade_canister_ml} ml)`}
                </label>
                <Input
                  id={`${id}-ml-${chave}`}
                  inputMode="decimal"
                  placeholder="ml na tela da máquina"
                  className="h-14 max-w-xs text-lg"
                  defaultValue={valor === null || !Number.isFinite(valor) ? '' : String(valor)}
                  onChange={(e) => {
                    // Texto que não é número vira leitura INVÁLIDA (recusada), nunca o número anterior calado.
                    const t = e.target.value.trim().replace(',', '.');
                    if (t === '') setValor(null);
                    else setValor(/^\d+(\.\d+)?$/.test(t) ? Number(t) : Number.NaN);
                  }}
                />
                {problema && <p className="text-sm font-medium text-status-warning">{problema}</p>}
              </div>
            );
          }
          const pontos = conv ? marcacoesValidas(conv) : null;
          const altura = valor;
          const problema = problemaDaLeitura(conv, altura, wp.capacidade_canister_ml);
          const setAltura = setValor;
          return (
            <div key={chave} className="space-y-1">
              <p className="text-sm text-muted-foreground">Canister da {m.store_code}: marcação mais próxima do nível</p>
              {!pontos ? (
                <p className="text-sm font-medium text-status-warning">{problema}</p>
              ) : (
                <>
                  <div className="flex flex-wrap gap-2">
                    {pontos.map((p) => (
                      <Button
                        key={p.altura_mm}
                        type="button"
                        size="balcao"
                        variant={altura === p.altura_mm ? 'default' : 'outline'}
                        aria-pressed={altura === p.altura_mm}
                        onClick={() => setAltura(p.altura_mm)}
                      >
                        {p.altura_mm} mm
                      </Button>
                    ))}
                  </div>
                  <Input
                    inputMode="decimal"
                    aria-label={`Altura do canister da ${m.store_code} em mm`}
                    placeholder="ou digite a altura em mm"
                    className="h-14 max-w-xs text-lg"
                    value={altura === null || pontos.some((p) => p.altura_mm === altura) ? '' : String(altura)}
                    onChange={(e) => lerDecimal(e.target.value)}
                  />
                </>
              )}
            </div>
          );
        })}

        {perguntaChegou && (
          <div className="space-y-2 rounded-md border border-border p-3">
            <p className="text-sm">
              {livro === null
                ? 'Não consegui ler o que está a caminho deste WP.'
                : `Há ${formatarLitros(livro.aCaminhoMl)} deste WP a caminho${
                    livro.vencidoMl > 0 ? ` e ${formatarLitros(livro.vencidoMl)} de pedido vencido (sem NF há mais de 30 dias)` : ''
                  }.`}{' '}
              Quantas latas dessa compra já estão na loja e entraram na contagem acima?
            </p>
            <div className="flex flex-wrap items-end gap-6">
              <Contador id={`${id}-cqt`} rotulo="Chegaram (QT)" valor={r.chegouQt} max={MAX_LATAS} onChange={(v) => set({ chegouQt: v })} />
              <Contador id={`${id}-cgl`} rotulo="Chegaram (GL)" valor={r.chegouGl} max={MAX_LATAS} onChange={(v) => set({ chegouGl: v })} />
              <Button type="button" size="balcao" variant="outline" onClick={() => set({ chegouQt: 0, chegouGl: 0 })}>
                Nenhuma chegou
              </Button>
            </div>
          </div>
        )}

        {erros.length > 0 && (
          <ul className="space-y-1" aria-live="polite">
            {erros.map((e) => (
              <li key={e.campo + e.mensagem} className="text-sm text-status-error">
                {e.mensagem}
              </li>
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}
