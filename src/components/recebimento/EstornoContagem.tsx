import { useEffect, useRef, useState } from 'react';
import { SearchCheck, Undo2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';

/** Um grupo estornável: um lote (ou o grupo sem lote) com o saldo que o banco devolveu. */
export interface OpcaoEstorno {
  lote: string | null;
  saldo: number;
}

interface Props {
  opcoes: OpcaoEstorno[];
  /** Saldos por lote ainda não confirmados pelo banco: não se escolhe grupo sobre número provisório. */
  carregando: boolean;
  desabilitado: boolean;
  /** Estorno já enviado sem resposta conhecida: verifica-se no banco, nunca se reenvia. */
  pendente: { quantidade: number; lote: string | null } | null;
  /** Há estorno incerto em OUTRO item: nenhum estorno sai até ele ser verificado. */
  bloqueadoPorOutro: boolean;
  /** `revisao` = a revisão de quando o formulário ABRIU (o banco recusa se ela já mudou). */
  onEstornar: (quantidade: number, lote: string | null, revisao: number | null) => void;
  onVerificarPendente: () => void;
  /** Revisão do item (nº de eventos) que a tela mostra; mudou com o formulário aberto → fecha e avisa. */
  revisao?: number | null;
}

// Chaves DISJUNTAS para o <select>: um lote real nunca colide com o grupo sem lote (Codex review P2 — o
// sentinela antigo `__sem_lote__` era um lote aceitável pelo banco).
const chaveDe = (o: { lote: string | null }) => (o.lote === null ? 'sem' : `lote:${o.lote}`);
// Lote SEMPRE escapado de forma uniforme (JSON): "A" e "\tA" são grupos distintos no banco, e um escape só
// para alguns lotes deixava 'A<TAB>B' e '"A\tB"' com o mesmo rótulo (Codex reviews 3 e 5).
// JSON não escapa espaço repetido/nas pontas nem caracteres de largura zero: esses viram \uXXXX (review 6).
const rotuloDe = (lote: string | null) =>
  lote === null
    ? 'sem lote'
    : `lote ${JSON.stringify(lote).replace(/[\s\p{Default_Ignorable_Code_Point}]/gu, (c, i: number, t: string) =>
        c === ' ' && t[i - 1] !== ' ' && t[i + 1] !== ' ' && t[i - 1] !== '"' && t[i + 1] !== '"'
          ? c
          : `\\u{${(c.codePointAt(0) ?? 0).toString(16)}}`)}`;

/**
 * Estorno = evento de quantidade NEGATIVA no mesmo lote (Recebimento 1.2). O banco recusa saldo negativo
 * por lote (REC30); aqui só se oferece o que tem saldo. Só online (quem chama confere): um estorno recusado
 * na fila poderia ser aceito depois e consumir uma contagem posterior.
 *
 * A escolha do grupo é EXPLÍCITA: se o grupo escolhido some (saldo zerado por outro coletor), a tela pede
 * nova escolha em vez de cair no primeiro que sobrou (Codex review P1 — o estorno saía de outro lote).
 */
export function EstornoContagem({ opcoes, carregando, desabilitado, pendente, bloqueadoPorOutro, onEstornar, onVerificarPendente, revisao = null }: Props) {
  const comSaldo = opcoes.filter((o) => o.saldo > 0);
  const [aberto, setAberto] = useState(false);
  const [texto, setTexto] = useState('1');
  // O grupo fica FIXO a partir da abertura do formulário: pré-selecionado só se for o único, com os saldos
  // confirmados. Nunca troca sozinho depois — se o fixado some, pede nova escolha (Codex reviews 2 e 3).
  const [escolha, setEscolha] = useState<string>('');
  // A contagem do item mudou com o formulário aberto (releitura, outra aba): o que o conferente decidiu
  // olhando já não é o que vale — fecha e avisa, em vez de enviar a revisão nova em silêncio (Codex review 7).
  const [aviso, setAviso] = useState<string | null>(null);
  const revisaoNaAbertura = useRef<number | null | undefined>(undefined);
  useEffect(() => {
    if (!aberto) return;
    if (revisaoNaAbertura.current !== revisao) {
      setAberto(false);
      setEscolha('');
      setAviso('A contagem deste item mudou enquanto o estorno estava aberto. Confira o total e abra de novo.');
    }
  }, [revisao, aberto]);

  if (pendente) {
    return (
      <div className="space-y-2 rounded-md border border-status-warning p-3" data-testid="estorno-pendente">
        <p className="text-xs text-status-warning">
          Estorno de {pendente.quantidade} ({rotuloDe(pendente.lote)}) sem confirmação do banco. Resolva antes de continuar: o banco diz se ele valeu ou o anula de vez.
        </p>
        <Button type="button" variant="outline" size="sm" className="w-full" onClick={onVerificarPendente} disabled={desabilitado}>
          <SearchCheck className="h-3 w-3 mr-1" /> Resolver estorno
        </Button>
      </div>
    );
  }
  if (comSaldo.length === 0) return null;

  const efetiva = escolha;
  const opcao = comSaldo.find((o) => chaveDe(o) === efetiva);
  const escolhaSumiu = escolha !== '' && !opcao;
  const n = /^\d+$/.test(texto.trim()) ? Number(texto.trim()) : NaN;
  const valido = !carregando && !bloqueadoPorOutro && opcao !== undefined && Number.isSafeInteger(n) && n > 0 && n <= opcao.saldo;

  if (!aberto) {
    return (
      <>
      {aviso && <p className="text-xs text-status-warning mb-1">{aviso}</p>}
      <Button type="button" variant="ghost" size="sm" className="w-full text-xs" onClick={() => {
          revisaoNaAbertura.current = revisao;
          setAviso(null);
          setAberto(true);
          setEscolha(!carregando && comSaldo.length === 1 ? chaveDe(comSaldo[0]) : '');
        }} disabled={desabilitado}>
        <Undo2 className="h-3 w-3 mr-1" /> Contei a mais? Estornar
      </Button>
      </>
    );
  }
  return (
    <div className="space-y-2 rounded-md border border-border p-3" data-testid="estorno-contagem">
      <p className="text-xs text-muted-foreground">O estorno fica registrado (não apaga a contagem anterior). Exige conexão.</p>
      <div className="grid grid-cols-2 gap-2">
        <div className="space-y-1">
          <Label htmlFor="estorno-n" className="text-xs">Tirar</Label>
          <Input id="estorno-n" inputMode="numeric" value={texto} onChange={(e) => setTexto(e.target.value)} className="h-10" />
        </div>
        <div className="space-y-1">
          <Label htmlFor="estorno-lote" className="text-xs">De</Label>
          <select
            id="estorno-lote" value={opcao ? efetiva : ''} onChange={(e) => setEscolha(e.target.value)}
            disabled={carregando}
            className="h-10 w-full rounded-md border border-input bg-background px-2 text-sm"
          >
            <option value="" disabled>escolha</option>
            {comSaldo.map((o) => (
              <option key={chaveDe(o)} value={chaveDe(o)}>
                {rotuloDe(o.lote)} ({o.saldo})
              </option>
            ))}
          </select>
        </div>
      </div>
      {carregando && <p className="text-xs text-muted-foreground">Conferindo os saldos por lote…</p>}
      {bloqueadoPorOutro && <p className="text-xs text-status-warning">Há um estorno sem confirmação noutro item. Verifique aquele antes.</p>}
      {escolhaSumiu && <p className="text-xs text-status-warning">O grupo escolhido não tem mais saldo. Escolha de novo.</p>}
      <div className="flex gap-2">
        <Button type="button" variant="outline" size="sm" className="flex-1" onClick={() => setAberto(false)}>Cancelar</Button>
        <Button
          type="button" variant="destructive" size="sm" className="flex-1"
          disabled={desabilitado || !valido}
          onClick={() => {
            if (!opcao) return;
            // Guarda NO CLIQUE: o efeito que fecha o formulário roda depois do render, e um clique nessa
            // janela enviaria sobre a contagem nova (Codex review 8).
            const naAbertura = revisaoNaAbertura.current ?? null;
            if (naAbertura !== revisao) {
              setAberto(false);
              setEscolha('');
              setAviso('A contagem deste item mudou enquanto o estorno estava aberto. Confira o total e abra de novo.');
              return;
            }
            onEstornar(n, opcao.lote, naAbertura);
            setAberto(false);
            setTexto('1');
          }}
        >
          Estornar {valido ? n : ''}
        </Button>
      </div>
    </div>
  );
}
