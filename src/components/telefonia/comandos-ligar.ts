import { Phone } from 'lucide-react';
import type { Command } from '@/components/shell/CommandsRegistry';
import { analisarDiscagem } from '@/lib/call/analisar-discagem';

/** Cliente da carteira que dá para discar (E4, Fase 5). */
export interface Discavel {
  customerUserId: string;
  nome: string;
  /** 10/11 dígitos, já validado por `analisarDiscagem`. */
  numero: string;
}

/**
 * Filtra a carteira para o Cmd-K. `phone` nulo = a view mascarada escondeu (fora da carteira ou
 * cobertura), não "sem telefone". O que o discador recusaria também não entra: o comando ofereceria
 * um número que não liga.
 */
export function discaveisDaCarteira(
  clientes: ReadonlyArray<{ user_id: string; name: string; phone: string | null }>,
): Discavel[] {
  const out: Discavel[] = [];
  for (const c of clientes) {
    if (!c.phone) continue;
    const a = analisarDiscagem(c.phone);
    if (a.estado === 'valido' && a.numero) out.push({ customerUserId: c.user_id, nome: c.name, numero: a.numero });
  }
  return out;
}

/**
 * Um "Ligar para <cliente>" por cliente. O texto da paleta leva só o NOME (o telefone é PII e fica
 * no handler). O `perform` preenche o discador: quem liga é a vendedora, depois de conferir.
 */
export function comandosLigar(lista: ReadonlyArray<Discavel>, onEscolher: (d: Discavel) => void): Command[] {
  return lista.map((d) => ({
    id: `telefonia.ligar.${d.customerUserId}`,
    label: `Ligar para ${d.nome}`,
    group: 'Ligar',
    icon: Phone,
    hint: 'Discador',
    perform: (close) => {
      onEscolher(d);
      close();
    },
  }));
}
