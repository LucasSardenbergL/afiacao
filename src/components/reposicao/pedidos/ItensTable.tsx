// Tabela de itens do pedido (com edição de quantidade e ações de remover/descontinuar).
// Extraída verbatim de src/components/reposicao/pedidos/DetalhesModal.tsx (god-component split).
import { useMemo, useState } from 'react';
import { Ban, Trash2 } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import { Input } from '@/components/ui/input';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { ToggleGroup, ToggleGroupItem } from '@/components/ui/toggle-group';
import { cn } from '@/lib/utils';
import { getEstoqueZoneClass, formatBRL } from './shared';
import { type Linha } from './useDetalhesModal';
import { precoEditavelDaLinha } from './preco-edit';
import { notaPrecoPortal } from './preco-portal';
import { ORDEM_ITENS_PADRAO, ordenarItens, type OrdemItens } from './ordenar-itens';

// Nº de embalagens do portal que a quantidade representa (40 L × 0,2 = 8 BB). round6 mata a poeira
// binária (40 × 0,2 = 8,000000000000002 em IEEE-754) — mesmo helper da edge (qtde-portal.ts).
// Estoque com fração quando ela existe (L/KG; o desconto de 0,4 não pode virar "0", nem o efetivo −0,2 virar "−0"):
// a conta físico + a caminho − vendido tem de FECHAR com o efetivo exibido, que é o que o aprovador confere.
function qtdEstoque(n: number): string {
  return Number.isInteger(n) ? String(n) : n.toLocaleString('pt-BR', { maximumFractionDigits: 2 });
}

function embalagens(qtdeFinal: number | null | undefined, fator: number | null | undefined): number {
  return Math.round(Number(qtdeFinal ?? 0) * Number(fator ?? 0) * 1e6) / 1e6;
}

interface ItensTableProps {
  linhas: Linha[];
  podeEditar: boolean;
  totalAtual: number;
  onEditQty: (id: number, raw: string) => void;
  // blur: commita a quantidade ao múltiplo da embalagem do fornecedor (o hook conhece o fator do item)
  onBlurQty: (id: number) => void;
  podeEditarPreco: boolean;
  onEditPreco: (id: number, raw: string) => void;
  onRemover: (l: Linha) => void;
  onDescontinuar: (l: Linha) => void;
  removerPending: boolean;
  descontinuarPending: boolean;
  // Seleção em massa (só em pedido editável): marcar N itens → "Remover selecionados".
  selecionados: ReadonlySet<number>;
  onToggleSelecionado: (id: number) => void;
  onToggleTodos: () => void;
}

export function ItensTable({
  linhas,
  podeEditar,
  totalAtual,
  onEditQty,
  onBlurQty,
  podeEditarPreco,
  onEditPreco,
  onRemover,
  onDescontinuar,
  removerPending,
  descontinuarPending,
  selecionados,
  onToggleSelecionado,
  onToggleTodos,
}: ItensTableProps) {
  // Estado local de propósito: todo pedido abre no pareto de valor (o modal desmonta ao fechar).
  const [ordem, setOrdem] = useState<OrdemItens>(ORDEM_ITENS_PADRAO);
  const linhasOrdenadas = useMemo(() => ordenarItens(linhas, ordem), [linhas, ordem]);
  const todosSelecionados = linhas.length > 0 && linhas.every((l) => selecionados.has(l.id));
  const algumSelecionado = linhas.some((l) => selecionados.has(l.id));
  return (
    <div className="space-y-2">
      <div className="flex items-center justify-end gap-2">
        <span className="text-xs text-muted-foreground">Ordenar por</span>
        <ToggleGroup
          type="single"
          size="sm"
          variant="outline"
          aria-label="Ordenar itens do pedido"
          value={ordem}
          // Radix manda '' ao clicar na opção já ativa: ignora, sempre há uma ordem escolhida.
          onValueChange={(v) => {
            if (v === 'valor' || v === 'alfabetica') setOrdem(v);
          }}
        >
          <ToggleGroupItem value="valor">Maior valor</ToggleGroupItem>
          <ToggleGroupItem value="alfabetica">A–Z</ToggleGroupItem>
        </ToggleGroup>
      </div>
      <Table>
        <TableHeader>
          <TableRow>
            {podeEditar && (
              <TableHead className="w-8">
                <Checkbox
                  aria-label="Selecionar todos os itens"
                  checked={todosSelecionados ? true : algumSelecionado ? 'indeterminate' : false}
                  onCheckedChange={onToggleTodos}
                />
              </TableHead>
            )}
            <TableHead className="w-[34%] min-w-[300px]">SKU / Descrição</TableHead>
            <TableHead
              className="text-right"
              title="Estoque efetivo = físico (saldo Omie) + a caminho (pendente de entrada + em trânsito) − vendido em pedido aberto no Omie (ainda sem NF) + saldo do código antigo, quando este substituiu outro. É o que o motor compara com o ponto de pedido — por isso pode ser maior que o saldo do Omie, ou negativo."
            >
              Estoque efetivo
            </TableHead>
            <TableHead className="text-right">EM</TableHead>
            <TableHead className="text-right">PP</TableHead>
            <TableHead className="text-right">Emax</TableHead>
            <TableHead className="text-right">Qtde sugerida</TableHead>
            <TableHead className="text-right">Qtde final</TableHead>
            <TableHead className="text-right">Preço</TableHead>
            <TableHead className="text-right">Valor linha</TableHead>
            {podeEditar && <TableHead className="text-right">Ações</TableHead>}
          </TableRow>
        </TableHeader>
        <TableBody>
          {linhasOrdenadas.map((l) => {
            const estoque = Number(l.estoque_atual ?? 0);
            const minimo = Number(l.estoque_minimo ?? 0);
            const pp = Number(l.ponto_pedido ?? 0);
            const zoneClass = getEstoqueZoneClass(estoque, minimo, pp);
            const sugerida = Number(l.qtde_sugerida ?? 0);
            // Snapshot do split (físico + a caminho − vendido em aberto). Só decompõe quando há algo a caminho
            // ou vendido: sem isso o efetivo == físico e a sublinha seria ruído. O vendido em aberto (pedido de
            // venda do Omie ainda sem NF) é o que o motor desconta desde a 20261010210000 — sem mostrá-lo, a conta
            // "físico + a caminho" ficaria falsa justo no item que ele fez comprar.
            const fisico = l.estoque_fisico;
            const aCaminho = l.estoque_a_caminho;
            const comprometido = l.estoque_comprometido;
            const temACaminho = aCaminho != null && Number(aCaminho) > 0;
            const temComprometido = comprometido != null && Number(comprometido) > 0;
            const codigoAntigo = l.estoque_codigo_antigo;
            const temCodigoAntigo = codigoAntigo != null && Number(codigoAntigo) > 0;
            const temSplit = fisico != null && aCaminho != null && (temACaminho || temComprometido || temCodigoAntigo);
            const sublinha = temSplit
              ? `${qtdEstoque(Number(fisico))}` +
                (temACaminho ? ` + ${qtdEstoque(Number(aCaminho))} a caminho` : '') +
                (temComprometido ? ` − ${qtdEstoque(Number(comprometido))} vendido` : '') +
                (temCodigoAntigo ? ` + ${qtdEstoque(Number(codigoAntigo))} do código antigo` : '')
              : null;
            // A nota fala do preço GRAVADO: com outro valor digitado e ainda não salvo, ela atribuiria ao portal o que a pessoa pôs.
            const notaPreco = l.preco_unitario == null || l._preco === Number(l.preco_unitario) ? notaPrecoPortal(l) : null;
            return (
            <TableRow key={l.id} data-state={selecionados.has(l.id) ? 'selected' : undefined}>
              {podeEditar && (
                <TableCell className="align-top">
                  <Checkbox
                    aria-label={`Selecionar item ${l.sku_codigo_omie}`}
                    checked={selecionados.has(l.id)}
                    onCheckedChange={() => onToggleSelecionado(l.id)}
                  />
                </TableCell>
              )}
              <TableCell className="align-top whitespace-normal">
                <div className="font-mono text-xs text-muted-foreground">{l.sku_codigo_omie}</div>
                <div className="text-sm font-medium whitespace-normal break-words leading-snug">
                  {l.sku_descricao ?? '—'}
                </div>
                <div className="flex gap-1 mt-1 flex-wrap">
                  {l.inativo_no_omie && (
                    <Badge
                      variant="destructive"
                      className="text-[10px] h-4"
                      title="Produto inativado no Omie após a geração do pedido. O disparo será bloqueado — reative no Omie ou remova o item."
                    >
                      inativo no Omie
                    </Badge>
                  )}
                  {l.primeira_compra && (
                    <Badge variant="destructive" className="text-[10px] h-4">primeira compra</Badge>
                  )}
                  {l.ajustado_humano && (
                    <Badge variant="outline" className="text-[10px] h-4">ajustado</Badge>
                  )}
                  {/* Frente B — a geração elevou a qtde ao mínimo forçado (final > sugerida natural,
                      sem ajuste humano E sem promoção: com promoção a causa do aumento é o forward_buying,
                      não o mínimo — esconder evita atribuir a causa errada). */}
                  {/* [EMBALAGEM PORTAL] o motor arredondou ao múltiplo da embalagem do fornecedor (litro → balde):
                      a causa do final > sugerida é a EMBALAGEM, não o mínimo forçado — sem isto o badge abaixo
                      atribuiria a causa errada. Nº de embalagens = qtde_final × fator (7,4 = alguém editou a
                      quantidade fora do múltiplo; a edge RECUSA o envio — o blur do input já sobe ao múltiplo). */}
                  {l.fator_embalagem_portal != null && Number(l.fator_embalagem_portal) > 0 && (
                    <Badge
                      variant="outline"
                      className="text-[10px] h-4"
                      title={`Arredondado ao múltiplo da embalagem do fornecedor: ${Number(l.qtde_sugerida ?? 0)} → ${Number(l.qtde_final ?? 0)} (${embalagens(l.qtde_final, l.fator_embalagem_portal)} embalagens no portal)`}
                    >
                      {embalagens(l.qtde_final, l.fator_embalagem_portal)} emb. do fornecedor
                    </Badge>
                  )}
                  {!l.ajustado_humano && !l.modo_promocao && l.fator_embalagem_portal == null && Number(l.qtde_final ?? 0) > Number(l.qtde_sugerida ?? 0) && (
                    <Badge variant="outline" className="text-[10px] h-4 border-status-warning/60 text-status-warning">
                      mínimo forçado
                    </Badge>
                  )}
                </div>
              </TableCell>
              <TableCell
                className={`text-right tabular-nums ${zoneClass}`}
                title={temSplit
                  ? `Estoque efetivo ${qtdEstoque(estoque)} = ${qtdEstoque(Number(fisico))} físico (saldo Omie) + ${qtdEstoque(Number(aCaminho))} a caminho (pendente de entrada + em trânsito)` +
                    (temComprometido
                      ? ` − ${qtdEstoque(Number(comprometido))} vendido em pedido aberto no Omie (ainda sem NF, relido nas últimas 36 h)`
                      : '') +
                    (temCodigoAntigo
                      ? ` + ${qtdEstoque(Number(codigoAntigo))} do código antigo substituído por este (saldo no Omie, sem o já vendido)`
                      : '') +
                    '. O motor compara o efetivo com o ponto de pedido.'
                  : undefined}
              >
                {qtdEstoque(estoque)}
                {sublinha && (
                  <div className="text-[10px] font-normal text-muted-foreground leading-tight">{sublinha}</div>
                )}
              </TableCell>
              <TableCell className="text-right tabular-nums text-muted-foreground">{minimo.toFixed(0)}</TableCell>
              <TableCell className="text-right tabular-nums">{pp.toFixed(0)}</TableCell>
              <TableCell className="text-right tabular-nums">{Number(l.estoque_maximo ?? 0).toFixed(0)}</TableCell>
              <TableCell className="text-right tabular-nums text-muted-foreground">
                {sugerida.toFixed(0)}
                {/* [TETO DE COBERTURA] o motor capou a linha abaixo do "encher até o Emax" (B/C): sem este
                    aviso, final < sugerida parece erro. A conta do cap vive em docs/agent/reposicao.md. */}
                {l.teto_cobertura_aplicado && (
                  <div
                    className="text-[10px] font-normal text-status-info leading-tight cursor-help"
                    title={`Para chegar ao estoque máximo (${Number(l.estoque_maximo ?? 0).toFixed(0)}) seriam ${Number(l.qtde_sem_teto ?? sugerida).toFixed(0)}, mas o teto de cobertura limitou a compra: em itens classe B/C, o pedido não deixa mais estoque do que o limite de dias de venda configurado para a empresa (o produto gira devagar). O ponto de pedido é sempre preservado — nunca falta abaixo dele. Se quiser comprar mais mesmo assim, edite a Qtde final.`}
                  >
                    limitado pelo teto de cobertura
                  </div>
                )}
              </TableCell>
              <TableCell className="text-right">
                {podeEditar ? (
                  <Input
                    type="number"
                    min={0}
                    step="1"
                    className="h-8 w-24 ml-auto text-right tabular-nums"
                    value={l._qtd}
                    onChange={(e) => onEditQty(l.id, e.target.value)}
                    onBlur={() => onBlurQty(l.id)}
                  />
                ) : (
                  <span className={cn(
                    "tabular-nums",
                    l._qtd !== sugerida && "font-semibold text-status-warning",
                  )}>{l._qtd.toFixed(0)}</span>
                )}
              </TableCell>
              <TableCell className="text-right">
                {precoEditavelDaLinha(podeEditarPreco, l) ? (
                  <Input
                    type="number"
                    min={0}
                    step="0.01"
                    placeholder="custo"
                    className="h-8 w-24 ml-auto text-right tabular-nums border-status-warning/60"
                    value={l._preco || ''}
                    onChange={(e) => onEditPreco(l.id, e.target.value)}
                  />
                ) : (
                  <span className="tabular-nums">{formatBRL(l._preco)}</span>
                )}
                {notaPreco && (
                  <div
                    className={cn(
                      'mt-0.5 ml-auto max-w-[180px] whitespace-normal text-[10px] font-normal leading-tight',
                      notaPreco.tipo === 'motivo' ? 'text-status-warning' : 'text-muted-foreground',
                    )}
                  >
                    {notaPreco.texto}
                  </div>
                )}
              </TableCell>
              <TableCell className="text-right tabular-nums font-medium">{formatBRL(l._valor)}</TableCell>
              {podeEditar && (
                <TableCell className="text-right">
                  <div className="flex justify-end gap-1">
                    <Button
                      size="sm"
                      variant="ghost"
                      title="Remover linha deste pedido"
                      onClick={() => onRemover(l)}
                      disabled={removerPending || descontinuarPending}
                    >
                      <Trash2 className="w-4 h-4" />
                    </Button>
                    <Button
                      size="sm"
                      variant="ghost"
                      title="Remover linha + descontinuar SKU"
                      className="text-destructive hover:text-destructive"
                      onClick={() => onDescontinuar(l)}
                      disabled={removerPending || descontinuarPending}
                    >
                      <Ban className="w-4 h-4" />
                    </Button>
                  </div>
                </TableCell>
              )}
            </TableRow>
            );
          })}
          <TableRow>
            <TableCell colSpan={podeEditar ? 9 : 8} className="text-right font-medium">Total</TableCell>
            <TableCell className="text-right font-bold tabular-nums">{formatBRL(totalAtual)}</TableCell>
            {podeEditar && <TableCell />}
          </TableRow>
        </TableBody>
      </Table>
    </div>
  );
}
