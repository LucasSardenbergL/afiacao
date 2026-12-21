// Vínculo conversa → cliente pelo telefone do cadastro (whatsapp-send-template, conversa nova).
// Precisão > recall: só vincula quando EXATAMENTE um cliente casa a chave. Dois cadastros com o mesmo telefone
// (o par de aliases fiscais do grupo, um contador comum) é ambíguo — vincular "o primeiro" daria a conversa
// e a carteira ao cliente errado; sem vínculo, o staff concilia.
import { waCandidatosChave } from "../_shared/wa-inbound.ts";

export function casarClienteUnico(chave: string, perfis: Array<{ user_id: string; phone: string | null }>): string | null {
  const cands = waCandidatosChave(chave);
  if (cands.length === 0) return null;
  const achados = new Set<string>();
  for (const p of perfis) {
    if (!p.phone) continue;
    if (waCandidatosChave(p.phone).some((x) => cands.includes(x))) achados.add(p.user_id);
    if (achados.size > 1) return null;
  }
  return achados.size === 1 ? [...achados][0] : null;
}
